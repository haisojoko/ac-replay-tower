#!/usr/bin/env python3
"""M2: turn a parsed replay (+ optional server JSON) into a compact <race>.tower.json.

Pipeline: centerline -> per-car windowed progress (geometric unwrap, off-line aware) ->
running order with swap hysteresis -> time gaps (backward-looking, binary search on the
progress-vs-time curve) -> row states -> pb/rb lap flags -> compact positional-array schema.

    python tools/timeline.py "<file.acreplay>" [--json "<RACE.json>"] [--config "<config.json>"]
                             [-o out.tower.json] [--hz 10]

The Lua app is a dumb renderer: everything order/gap/flag related is precomputed per sample so
the in-game tower is a pure function of the replay clock (scrub/pause/rewind correct for free).
"""

from __future__ import annotations

import bisect
import json
import sys
from dataclasses import dataclass, field
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from acreplay import Car, Replay, parse_replay  # noqa: E402
from centerline import OFFLINE_DIST_M, Centerline, build_from_lap  # noqa: E402
from laps import (  # noqa: E402
    detect_race_start,
    load_server,
    map_slots_to_names,
    reconstruct,
    server_laps_by_name,
)

# state codes (kept in meta.states so the app/preview can label them)
GRID, RACING, PIT, OUT, FIN = 0, 1, 2, 3, 4
STATE_NAMES = {"0": "GRID", "1": "RACING", "2": "PIT", "3": "OUT", "4": "FIN"}

BLANK = -1                # gap column: nothing to show
LAPPED_BASE = -1000       # gapLeader <= LAPPED_BASE-n encodes "+n L" (n = LAPPED_BASE - value)


class IncompleteReplay(Exception):
    """Replay has no complete flying lap to reconstruct the centerline from — a restarted race
    (recording stops seconds in) or a CM auto-save truncation (recording cut off mid-race). The
    laps simply aren't in the file, so there's nothing to build; callers should skip, not crash."""

HYST_M = 2.0              # a swap needs the challenger >2 m ahead ...
HYST_SUSTAIN_S = 1.0      # ... held for ~1 s ...
FORCE_CLEAR_M = 15.0      # ... but a >15 m separation reorders immediately (not a battle)
MOVE_EPS_M = 0.5          # progress per sample that still counts as "moving"
RETIRE_TAIL_S = 30.0      # must be parked this long, through to the end, to count as retired (OUT)
LATE_LAP_TOL_MS = 4000    # how close a car's trailing lap timer must be to the server's final
                          # lap time to credit a crossing the recording stopped just short of
REJOIN_LAP_LOOKAHEAD = 40 # frames after a rejoin a genuine S/F crossing may still register


@dataclass
class CarTrack:
    """Per-sample derived data for one occupied car."""
    slot: int
    name: str
    raw: str
    model: str
    u: list[float] = field(default_factory=list)          # unwrapped progress (m), per sample
    online: list[bool] = field(default_factory=list)
    crossings: list[int] = field(default_factory=list)     # crossing frame indices
    moving: list[bool] = field(default_factory=list)       # progress advancing, per sample
    laps_at: list[int] = field(default_factory=list)       # crossings completed, per sample
    disp_laps: list[int] = field(default_factory=list)     # displayed lap times (ms), in order
    fin_sample: int | None = None                          # sample index of final crossing
    retired_from: int | None = None                        # sample it parked for good (never OUT if None)


def _pick_centerline_lap(replay: Replay, race_start_ms: float):
    """Fastest reconstructed lap (>=2) across all cars = a clean flying lap; use its frames."""
    iv = replay.header.recording_interval_ms
    best = None  # (lap_ms, car, start_frame, end_frame)
    for car in replay.occupied_cars:
        laps = reconstruct(car, iv, race_start_ms)
        for k in range(1, len(laps)):
            if best is None or laps[k].time_ms < best[0]:
                best = (laps[k].time_ms, car, laps[k - 1].frame, laps[k].frame)
    if best is None:
        raise IncompleteReplay(
            "no complete lap in replay (restarted or truncated recording)")
    _, car, a, b = best
    return car, a, b


def _load_jsonc(path: Path) -> dict:
    """Parse a JSON file that may carry the race-processor's // and # full-line comments."""
    lines = [ln for ln in path.read_text(encoding="utf-8").splitlines()
             if not ln.lstrip().startswith(("//", "#"))]
    return json.loads("\n".join(lines))


def _display_names(config_path: str | None, race: dict | None):
    """raw replay name -> league display name, via the server JSON's GUID and the league config:
    replay name -> JSON Cars[].Driver.Guid -> config.driverNames[guid]. driverAliases (raw->display)
    override. Falls back to the raw name when unmapped."""
    if not config_path or not Path(config_path).exists():
        return {}
    cfg = _load_jsonc(Path(config_path))
    guid_display = cfg.get("driverNames") or {}     # guid -> display
    aliases = cfg.get("driverAliases") or {}        # raw name -> display
    out = {}
    for car in (race or {}).get("Cars", []):
        drv = car.get("Driver", {})
        nm, guid = drv.get("Name"), str(drv.get("Guid", ""))
        if nm and guid in guid_display:
            out[nm] = guid_display[guid]
    for raw, disp in aliases.items():
        if isinstance(disp, str):
            out[raw] = disp
    return out


def _car_progress(car: Car, cl: Centerline, samples_frames: list[int], seed_sample: int,
                  crossings: list[int] | None = None):
    """Windowed projection + geometric unwrap across the sample frames. Off-line samples
    (pit/teleport, from a large jump off the racing line) freeze progress.

    While a car is off-line we drop the stale arc reference, so rejoining at the pit exit isn't
    read as completing a lap, and progress may step *back* to where the car actually rejoined
    (a reset moves it earlier on the lap). What the geometric unwrap CANNOT see is a lap boundary
    crossed while the car was off-line: it resumes on a stale `wraps` and silently loses a lap.
    Where the reference line makes cars drop off once a lap that compounds, until a car with five
    genuine laps reads 0.1. So on rejoin, advance `wraps` by the number of real S/F crossings
    recorded during the gap. It is a *relative* correction, so the car keeps whatever frame it was
    already in (the absolute frame is settled afterwards by _rebase_to_lap_frame), and a pit reset
    -- which records no crossing -- still steps back inside the same lap.

    Returns (u_list, online_list); pre-seed samples share the seed value for the grid."""
    L = cl.length
    n = len(samples_frames)
    u = [0.0] * n
    online = [True] * n
    prev_s = None
    last_s = None                             # last ON-LINE arc, survives an off-line gap
    wraps = 0
    last_u = 0.0
    laps_at_drop = None                       # crossing count when the car went off-line
    nf = len(car.x)

    def _laps_by(frame: int) -> int:
        return bisect.bisect_right(crossings, frame) if crossings else 0

    for i in range(seed_sample, n):
        f = samples_frames[i]
        if f >= nf:                      # car left the session before the replay ended
            online[i] = False
            u[i] = last_u
            if prev_s is not None:
                laps_at_drop = _laps_by(f)
            prev_s = None
            continue
        x, z = car.x[f], car.z[f]
        s, dist = cl.project(x, z, around=prev_s, window=40.0)
        if dist > 5.0:                        # window lost lock (or off-line): re-acquire globally
            gs, gd = cl.project(x, z, around=None)
            if gd < dist:
                s, dist = gs, gd
        if dist > OFFLINE_DIST_M:
            online[i] = False
            u[i] = last_u                     # pit/teleport: freeze progress, drop the stale ref
            if prev_s is not None:
                laps_at_drop = _laps_by(f)
            prev_s = None
            continue
        rejoin = prev_s is None               # grid, or first sample back from off-line
        if rejoin and laps_at_drop is not None:
            wraps += _laps_by(f) - laps_at_drop    # laps completed while the car was unseen
            laps_at_drop = None
            # A car can also rejoin having just wrapped the arc: it ran wide approaching the line,
            # dropped off, and came back at s~0. The wrap check below is skipped on a rejoin, so
            # `wraps` would stay stale and progress collapse by a lap. Trust it only when a genuine
            # crossing lands right about now -- the detector registers it a few frames AFTER the
            # rejoin -- which a pit reset (teleport, no crossing) never produces.
            if last_s is not None and s < last_s - L / 2 and crossings:
                j = bisect.bisect_left(crossings, f)
                if j < len(crossings) and crossings[j] - f <= REJOIN_LAP_LOOKAHEAD:
                    wraps += 1
        if not rejoin and s < prev_s - L / 2:
            wraps += 1                         # forward wrap across S/F
        elif not rejoin and s > prev_s + L / 2:
            wraps -= 1                         # backward blip (rare); undo
        val = wraps * L + s
        if not rejoin and val < last_u:        # clamp sub-metre noise / spins, but NOT a pit rejoin
            val = last_u
        prev_s = s
        last_s = s
        last_u = val
        u[i] = val
    for i in range(seed_sample):
        u[i] = u[seed_sample] if n > seed_sample else 0.0
    return u, online


def _rebase_to_lap_frame(tracks: list[CarTrack], frames: list[int], L: float, seed: int) -> None:
    """Put every car's progress on ONE absolute scale: u = laps_completed * L + arc.

    `_car_progress` unwraps geometrically from wraps=0 at each car's first tracked sample, so two
    cars' `u` are only comparable if both were on the same side of the centerline's origin when
    tracking began. On a rolling start — or any grid that straddles s=0 — they are not: cars a few
    metres apart take a different number of lap-1 wraps and end up a full L apart in `u` for the
    rest of the race. The lapped test then reports the cars that did NOT take the extra wrap as
    "+1 L" the whole way, even though their own crossing-based lap count matches the leader's.

    The anchor is a majority vote, not a single sample: at every tracked sample the car's whole-lap
    index (u // L) should equal its completed-crossing count, so the offset between them is the
    correction. A single-sample anchor is fragile because the geometric S/F crossing and the
    centerline's own s=0 are metres apart, so samples right at a crossing disagree by one; taking
    the most common offset across the whole race ignores those boundary blips. Only integer
    multiples of L are applied, so within-lap shape and ordering are untouched.
    """
    for t in tracks:
        if not t.u or not t.crossings:
            continue                                   # no completed lap: handled in the pass below
        votes: dict[int, int] = {}
        for i in range(seed, len(frames)):             # from the green; pre-seed is padding
            if not t.online[i]:
                continue
            laps_done = bisect.bisect_right(t.crossings, frames[i])
            k = laps_done - int(t.u[i] // L)
            votes[k] = votes.get(k, 0) + 1
        if not votes:
            continue
        k = max(votes.items(), key=lambda kv: kv[1])[0]
        if k:
            t.u = [x + k * L for x in t.u]

    # Cars whose S/F crossings never reconstructed (detection can fail on a car that pits early or
    # leaves the racing line at the line) have no anchor above, so they keep whatever frame the
    # geometric unwrap gave them. Left alone, such a car can sit a full lap ahead in `u` and rank as
    # a phantom leader — which reports the entire rest of the field as "+1 L". Align it to the pack
    # at its first tracked sample: with no completed lap it cannot genuinely be a lap clear of the
    # anchored cars, so any whole-lap difference there is a frame error.
    anchored = [t for t in tracks if t.u and t.crossings]
    for t in tracks:
        if not t.u or t.crossings:
            continue
        i0 = next((i for i in range(seed, len(frames)) if t.online[i]), None)
        if i0 is None:
            continue
        peers = sorted(o.u[i0] for o in anchored if o.online[i0])
        if not peers:
            continue
        ref = peers[len(peers) // 2]                   # median: robust to a strung-out field
        k = -round((t.u[i0] - ref) / L)
        if k:
            t.u = [x + k * L for x in t.u]


def _gap_ms(ahead: CarTrack, times_ms: list[float], i: int, target_u: float):
    """Backward-looking time gap: now - (time the ahead car was at target_u). Blank until the
    ahead car's progress curve covers target_u (opening seconds / just-lapped fallbacks)."""
    u = ahead.u
    if target_u > u[i]:
        return 0.0     # follower is level with / just ahead of this car (a live overtake) — show 0
    if target_u <= u[0]:
        return None    # this car's tracked history doesn't reach that far back yet (opening laps)
    lo = bisect.bisect_left(u, target_u, 0, i + 1)  # u is non-decreasing except at pit resets
    if lo <= 0 or lo > i:
        return None
    if not (u[lo - 1] <= target_u <= u[lo]):
        # a pit reset stepped this car back, so u isn't globally sorted and the bisect landed in a
        # stale segment — walk back from now to the most recent forward crossing of target_u
        j = i
        while j > 0 and u[j] >= target_u:
            j -= 1
        lo = j + 1
        if lo <= 0 or lo > i:
            return None
    u0, u1 = u[lo - 1], u[lo]
    t0, t1 = times_ms[lo - 1], times_ms[lo]
    frac = 0.0 if u1 == u0 else (target_u - u0) / (u1 - u0)
    t_at = t0 + (t1 - t0) * frac
    return times_ms[i] - t_at


@dataclass
class Context:
    """Everything the per-sample builder and the validator need — computed once."""
    replay: Replay
    tracks: list[CarTrack]
    by_slot: dict[int, CarTrack]
    times_ms: list[float]
    frames: list[int]
    frame_count: int
    seed: int
    cl: Centerline
    rs_frame: int
    rs_ms: float
    race_laps: int
    leader_fin: int | None
    grid_order: list[int]
    result_order: list[int] | None   # final classification (slots), from JSON Result
    hz: int


def prepare(replay: Replay, race: dict | None, config_path: str | None, hz: int) -> Context:
    h = replay.header
    iv = h.recording_interval_ms
    # The header's num_frames is unreliable: on a restarted/truncated recording (CM auto-save)
    # it stays inflated past the frames that actually exist in the car streams. The sim only plays
    # — and reports replayFrames for — the frames that exist, so match on the real playable length
    # (max across cars; a mid-race leaver has fewer). Using it also drops the dead frozen tail.
    actual_frames = max((len(c.x) for c in replay.occupied_cars), default=h.num_frames)
    frame_count = min(h.num_frames, actual_frames)
    total_ms = frame_count * iv
    rs_frame, rs_ms = detect_race_start(replay)

    step_ms = 1000 // hz
    times_ms = [float(t) for t in range(0, int(total_ms), step_ms)]
    frames = [min(int(round(t / iv)), frame_count - 1) for t in times_ms]
    seed = bisect.bisect_left(times_ms, rs_ms)   # start racing progress at the green

    # centerline from the fastest clean lap in this replay
    cl_car, ca, cb = _pick_centerline_lap(replay, rs_ms)
    cl = build_from_lap(cl_car, ca, cb)

    # merge inputs
    disp = server_laps_by_name(race) if race else {}
    slot_names = map_slots_to_names(replay, race) if race else {}
    name_map = _display_names(config_path, race)

    tracks: list[CarTrack] = []
    for car in replay.occupied_cars:
        name = slot_names.get(car.slot, car.driver_name)
        laps = reconstruct(car, iv, rs_ms)
        crossings = [lp.frame for lp in laps]
        srv = disp.get(name, [])
        # A crossing is only visible when the lap timer RESETS, so a car that takes the flag after
        # the last recorded frame loses that lap entirely -- its timer is still climbing when the
        # recording stops. The server knows the lap happened, so credit it at the car's last frame
        # instead of showing the car a lap short all race (which also cost it a place and left it
        # flagged a lap down). Deliberately narrow: the server must claim exactly one lap more, the
        # car must still be present at the end, and its trailing timer must have all but reached
        # that lap's server time -- a car that merely left the session early matches none of this.
        nf = len(car.x)
        if (srv and len(srv) == len(crossings) + 1 and nf >= frame_count - 2
                and nf <= len(car.cur_lap_time)
                and car.cur_lap_time[nf - 1] >= srv[-1] - LATE_LAP_TOL_MS):
            crossings.append(nf - 1)
        # displayed lap times: server JSON exact when present, else reconstructed
        disp_laps = [srv[k] if k < len(srv) else laps[k].time_ms
                     for k in range(min(len(crossings), max(len(laps), len(srv))))]
        t = CarTrack(
            slot=car.slot, name=name_map.get(car.driver_name, car.driver_name),
            raw=car.driver_name, model=car.car_id, crossings=crossings, disp_laps=disp_laps,
        )
        t.u, t.online = _car_progress(car, cl, frames, seed, crossings)
        tracks.append(t)

    # _car_progress unwraps each car from wraps=0 independently, which is NOT a shared scale when
    # the grid straddles the centerline origin. Re-base everyone onto u = laps*L + arc so the
    # lapped test compares like with like. Whole-lap shifts only — ordering within a lap is intact.
    _rebase_to_lap_frame(tracks, frames, cl.length, seed)

    by_slot = {t.slot: t for t in tracks}
    race_laps = (race or {}).get("RaceLaps") or max((len(t.crossings) for t in tracks), default=0)

    # fin_sample = the sample at which a car completes the race distance (finishers only)
    leader_fin = None
    for t in tracks:
        if race_laps and len(t.crossings) >= race_laps:
            t.fin_sample = bisect.bisect_left(frames, t.crossings[race_laps - 1])
            if leader_fin is None or t.fin_sample < leader_fin:
                leader_fin = t.fin_sample

    # retired_from = the sample a non-finisher parks and never moves again through to the end.
    # This is the ONLY source of OUT: a car off the racing line (frozen progress) or still
    # circulating after the leader finishes is NOT out.
    n = len(times_ms)
    tail = int(RETIRE_TAIL_S * hz)
    for t in tracks:
        if t.fin_sample is not None:
            continue                       # finishers are handled by FIN
        last_move = seed
        for i in range(seed + 1, n):
            if t.u[i] - t.u[i - 1] > MOVE_EPS_M:
                last_move = i
        if last_move < n - tail:           # stopped, and stayed stopped to the end
            t.retired_from = last_move + 1

    # Per-sample lap count and "is it actually moving", for the ordering rule below. A car that
    # pits, spins or parks keeps its last progress value, and that stale number otherwise holds it
    # ahead of cars on the same lap visibly driving past -- in one race a car sat in the pits as the
    # tower's LEADER for 87 s, which also made every gapLeader measure from a stopped car.
    mv_win = max(1, int(0.8 * hz))
    for t in tracks:
        t.laps_at = [bisect.bisect_right(t.crossings, f) for f in frames]
        mv = [False] * n
        for i in range(seed, n):
            mv[i] = (t.u[i] - t.u[max(seed, i - mv_win)]) > MOVE_EPS_M
        t.moving = mv

    grid_order = _grid_order(tracks, seed)
    result_order = None
    if race and race.get("Result"):
        slot_of = {t.raw: t.slot for t in tracks}
        result_order = [slot_of[r["DriverName"]] for r in race["Result"]
                        if r.get("DriverName") in slot_of]
        if sorted(result_order) != sorted(by_slot):   # incomplete/duff Result -> ignore
            result_order = None
    return Context(replay, tracks, by_slot, times_ms, frames, frame_count, seed, cl, rs_frame,
                   rs_ms, race_laps, leader_fin, grid_order, result_order, hz)


def sample_order(ctx: Context, i: int, committed: list[int], challenge: dict) -> list[int]:
    """Running order at sample i: grid order before the green, live progress order (hysteresis-
    smoothed) during the race, then the frozen final classification once the leader finishes."""
    if i < ctx.seed:
        return ctx.grid_order
    if ctx.leader_fin is not None and ctx.result_order is not None and i >= ctx.leader_fin:
        return ctx.result_order
    sustain = max(1, int(HYST_SUSTAIN_S * ctx.hz))
    return _order_with_hysteresis(ctx.tracks, ctx.by_slot, committed, challenge, i, sustain)


def build_timeline(replay: Replay, race: dict | None, config_path: str | None, hz: int) -> dict:
    ctx = prepare(replay, race, config_path, hz)
    times_ms, frames, by_slot = ctx.times_ms, ctx.frames, ctx.by_slot

    committed = list(ctx.grid_order)
    challenge: dict[tuple[int, int], int] = {}
    frozen_gl: dict[int, int] | None = None   # gapLeader per slot, snapshotted when leader finishes
    samples = []
    for i in range(len(times_ms)):
        racing = i >= ctx.seed
        finishing = ctx.leader_fin is not None and i >= ctx.leader_fin
        order = sample_order(ctx, i, committed, challenge)
        committed = order

        leader = by_slot[order[0]]
        rows = []
        for rank, slot in enumerate(order):
            t = by_slot[slot]
            state = _state(t, i, racing)
            lap = _laps_done(t, frames[i])
            if not racing or state == GRID:
                ga = gl = BLANK
            elif finishing and frozen_gl is not None:
                # once the leader is home, freeze gaps to the classification deficits so nothing
                # balloons as cars slow on the cooldown lap (final polish is M4's job).
                gl = frozen_gl.get(slot, BLANK)
                a = frozen_gl.get(order[rank - 1], BLANK) if rank else 0
                ga = 0 if rank == 0 else (gl - a if gl >= 0 and a >= 0 else BLANK)
            else:
                # gapLeader: a car a full lap+ behind on progress is "+n L" (progress-based, so it
                # doesn't flicker at the S/F line the way a crossing-count deficit would); otherwise
                # the backward time gap to the leader.
                du = leader.u[i] - t.u[i]
                laps_behind = int(du // ctx.cl.length) if du > 0 else 0
                if laps_behind >= 1:
                    gl = LAPPED_BASE - laps_behind
                else:
                    gl = _encode_gap(_gap_ms(leader, times_ms, i, t.u[i]), leader, t, i)
                if rank == 0:
                    ga = 0
                else:
                    ahead = by_slot[order[rank - 1]]
                    ga = _encode_gap(_gap_ms(ahead, times_ms, i, t.u[i]), ahead, t, i)
            rows.append([slot, state, ga, gl, lap])
        if finishing and frozen_gl is None:       # capture the moment the leader takes the flag
            frozen_gl = {row[0]: row[3] for row in rows}
        samples.append([int(times_ms[i]), rows])

    laps_out = _lap_records(ctx.tracks)
    fingerprint = _fingerprint(replay, frames)
    h = replay.header
    cl = ctx.cl
    rs_frame = ctx.rs_frame
    race_laps = ctx.race_laps
    return {
        "meta": {
            "track": h.track, "trackConfig": h.track_config,
            "frameCount": ctx.frame_count, "frameMs": h.recording_interval_ms,
            "raceStartFrame": rs_frame, "sampleHz": hz, "raceLaps": race_laps,
            "timed": not (race and race.get("RaceLaps")),   # timed race: no fixed lap target
            "trackLengthM": round(cl.length, 1), "gapUnits": "centiseconds",
            "lappedEncoding": "gapLeader <= -1000 means +(-1000 - v) L",
            "fingerprint": fingerprint,
            "cars": [{"slot": t.slot, "name": t.name, "raw": t.raw, "model": t.model}
                     for t in ctx.tracks],
        },
        "columns": ["car", "state", "gapAhead", "gapLeader", "lap"],
        "states": STATE_NAMES,
        "samples": samples,
        "laps": laps_out,
    }


def _grid_order(tracks: list[CarTrack], seed: int) -> list[int]:
    """Order at the green: most progress (closest to the line) first."""
    return [t.slot for t in sorted(tracks, key=lambda t: -t.u[seed])]


def _order_with_hysteresis(tracks, by_slot, committed, challenge, i, sustain) -> list[int]:
    order = list(committed)
    changed = True
    while changed:
        changed = False
        for k in range(len(order) - 1):
            a, b = order[k], order[k + 1]
            ta, tb = by_slot[a], by_slot[b]
            ua, ub = ta.u[i], tb.u[i]
            # Same lap, one stopped and one driving: the driver takes the place regardless of the
            # stopped car's stale progress. Lap count still wins, so a car stopped a lap up keeps
            # its position; this only reorders cars that are level on laps.
            if ta.laps_at[i] == tb.laps_at[i] and ta.moving[i] != tb.moving[i]:
                if tb.moving[i]:                            # b is driving, a is not -> b ahead
                    order[k], order[k + 1] = b, a
                    challenge[(a, b)] = 0
                    changed = True
                else:
                    challenge[(a, b)] = 0                   # never drop a moving car behind a stopped one
                continue
            if ub > ua + FORCE_CLEAR_M:                     # decisive: swap now
                order[k], order[k + 1] = b, a
                challenge[(a, b)] = 0
                changed = True
            elif ub > ua + HYST_M:                          # contested: require sustain
                challenge[(a, b)] = challenge.get((a, b), 0) + 1
                if challenge[(a, b)] >= sustain:
                    order[k], order[k + 1] = b, a
                    challenge[(a, b)] = 0
                    changed = True
            else:
                challenge[(a, b)] = 0
    return order


def _laps_done(t: CarTrack, frame: int) -> int:
    return bisect.bisect_right(t.crossings, frame)


def _state(t: CarTrack, i: int, racing: bool) -> int:
    if not racing:
        return GRID
    if t.fin_sample is not None and i >= t.fin_sample:
        return FIN
    if t.retired_from is not None and i >= t.retired_from:
        return OUT          # parked and stayed parked to the end
    if not t.online[i]:
        return PIT
    return RACING


def _encode_gap(gap_ms, ahead: CarTrack, follower: CarTrack, i: int):
    if gap_ms is None:
        # maybe lapped: express lap deficit if the follower is >=1 lap behind on progress
        du = ahead.u[i] - follower.u[i]
        # (only meaningful vs leader; caller passes leader for gapLeader)
        return BLANK
    return int(round(gap_ms / 10.0))


def _lap_records(tracks: list[CarTrack]) -> list[dict]:
    records = []
    for t in tracks:
        for k, fr in enumerate(t.crossings):
            if k < len(t.disp_laps):
                records.append({"car": t.slot, "lap": k + 1, "frame": fr,
                                "timeMs": t.disp_laps[k]})
    records.sort(key=lambda r: r["frame"])
    car_best: dict[int, int] = {}
    race_best = None
    for r in records:
        ms = r["timeMs"]
        pb = ms < car_best.get(r["car"], 1 << 30)
        if pb:
            car_best[r["car"]] = ms
        rb = race_best is None or ms < race_best
        if rb:
            race_best = ms
        r["pb"], r["rb"] = pb, rb
    return records


def _fingerprint(replay: Replay, frames: list[int]) -> list[dict]:
    """A few cars' world positions at fixed frames, for unambiguous replay<->timeline matching."""
    out = []
    occ = replay.occupied_cars
    for fr, car in ((3000, occ[len(occ) // 2]), (9000, occ[-1])):
        if fr < len(car.x):
            out.append({"frame": fr, "car": car.slot,
                        "pos": [round(car.x[fr], 2), round(car.y[fr], 2), round(car.z[fr], 2)]})
    return out


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print(__doc__)
        return 2
    replay_path = argv[1]
    race = load_server(argv[argv.index("--json") + 1]) if "--json" in argv else None
    config = argv[argv.index("--config") + 1] if "--config" in argv else None
    hz = int(argv[argv.index("--hz") + 1]) if "--hz" in argv else 10
    out = argv[argv.index("-o") + 1] if "-o" in argv else "out.tower.json"

    replay = parse_replay(replay_path)
    tl = build_timeline(replay, race, config, hz)
    data = json.dumps(tl, separators=(",", ":"))
    Path(out).write_text(data, encoding="utf-8")
    mb = len(data) / 1048576
    print(f"{out}: {mb:.2f} MB  samples={len(tl['samples'])}  laps={len(tl['laps'])}  "
          f"cars={len(tl['meta']['cars'])}  L={tl['meta']['trackLengthM']} m")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
