#!/usr/bin/env python3
"""M1 step 1b/1c: race-start detection, S/F crossings, lap-time reconstruction, and the
name-based server-JSON merge — with a validation harness that is the M1 acceptance gate.

    python tools/laps.py "<file.acreplay>"                       # reconstruct + print laps
    python tools/laps.py "<file.acreplay>" --json "<RACE.json>"  # + validate vs server JSON

Lap timing comes from currentLapTime (the per-frame ms timer that resets at each S/F crossing);
lap counting/ordering is a separate concern handled by the timeline builder (M2). Crossing time
is sub-frame refined: crossingTime = frame*interval - currentLapTime_after_reset.
"""

from __future__ import annotations

import sys
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from acreplay import Car, Replay, parse_replay  # noqa: E402

# A genuine S/F reset: the timer must have accumulated a real lap and then drop to near zero.
_MIN_LAP_MS = 30_000      # no Barcelona-city lap is under 30 s; filters telemetry noise
_RESET_FLOOR_MS = 2_000   # first frame after a crossing reads ~0 (sub-frame residual)

# Lap-time agreement tolerances vs server JSON (docs/PLAN.md §1g).
TOL_LAP_MS = 35           # laps >= 2
TOL_LAP1_MS = 150         # lap 1 bounded by the server's own start-anchor spread (~86 ms)


@dataclass
class Lap:
    lap: int              # 1-based
    frame: int            # frame of the crossing that ENDS this lap
    crossing_ms: float    # replay time of that crossing (sub-frame refined)
    time_ms: int          # reconstructed lap duration


def _crossings(car: Car, interval: float) -> list[int]:
    """Frame indices where currentLapTime resets at the S/F line."""
    clt = car.cur_lap_time
    out: list[int] = []
    for i in range(1, len(clt)):
        if clt[i - 1] >= _MIN_LAP_MS and clt[i] <= _RESET_FLOOR_MS and clt[i] < clt[i - 1]:
            out.append(i)
    return out


def detect_race_start(replay: Replay) -> tuple[int, float]:
    """Green-flag frame/time from slot 0's currentLapTime onset (0 -> ticking). Corroboration
    only per the plan; the timeline builder cross-checks against pack motion and the JSON."""
    interval = replay.header.recording_interval_ms
    c0 = replay.cars[0]
    clt = c0.cur_lap_time
    for i in range(1, len(clt)):
        if clt[i] > 0 and clt[i - 1] == 0:
            return i, i * interval - clt[i]
    return 0, 0.0


def reconstruct(car: Car, interval: float, race_start_ms: float) -> list[Lap]:
    """Per-car laps. Lap 1 = firstCrossingTime - raceStart (each remote car's first reset value
    is garbage — time since server join — so it is never used as a duration). Laps >= 2 come
    from the timer delta across the crossing, which is accurate to a couple of ms."""
    clt = car.cur_lap_time
    crossings = _crossings(car, interval)
    laps: list[Lap] = []
    for k, fr in enumerate(crossings):
        crossing_ms = fr * interval - clt[fr]
        if k == 0:
            time_ms = int(round(crossing_ms - race_start_ms))
        else:
            time_ms = int(round(clt[fr - 1] + interval - clt[fr]))
        laps.append(Lap(lap=k + 1, frame=fr, crossing_ms=crossing_ms, time_ms=time_ms))
    return laps


# --- server JSON merge (map by driver name; GUID left as a documented fallback) --------------

def load_server(json_path: str | Path) -> dict:
    import json
    return json.loads(Path(json_path).read_text(encoding="utf-8"))


def server_laps_by_name(race: dict) -> dict[str, list[int]]:
    by_name: dict[str, list[int]] = {}
    for lap in race.get("Laps", []):
        by_name.setdefault(lap["DriverName"], []).append(int(lap["LapTime"]))
    return by_name


def map_slots_to_names(replay: Replay, race: dict) -> dict[int, str]:
    """replay slot -> JSON driver name, matched on the native replay header name."""
    json_names = {c["Driver"]["Name"] for c in race.get("Cars", [])}
    return {c.slot: c.driver_name for c in replay.occupied_cars if c.driver_name in json_names}


def validate(replay: Replay, race: dict) -> bool:
    interval = replay.header.recording_interval_ms
    _, race_start_ms = detect_race_start(replay)
    slot_names = map_slots_to_names(replay, race)
    srv = server_laps_by_name(race)

    # Mapping sanity: every active JSON driver (has >=1 lap) resolves to exactly one replay slot.
    mapped_names = set(slot_names.values())
    unresolved = [n for n in srv if n not in mapped_names]
    ok = True
    print(f"race start: frame {detect_race_start(replay)[0]}  t={race_start_ms:.0f} ms")
    print(f"mapping: {len(slot_names)} replay slots -> JSON names; "
          f"{len(srv)} JSON drivers with laps; unresolved: {unresolved or 'none'}")
    if unresolved:
        ok = False

    worst_lap = worst_lap1 = 0.0
    n_lap = 0
    print(f"\n  {'driver':<18} {'laps':>4} {'lap1d':>7} {'maxd>=2':>7}  status")
    for slot, name in sorted(slot_names.items()):
        car = next(c for c in replay.cars if c.slot == slot)
        got = reconstruct(car, interval, race_start_ms)
        want = srv.get(name, [])
        n = min(len(got), len(want))
        d1 = abs(got[0].time_ms - want[0]) if n >= 1 else 0
        dmax = max((abs(got[k].time_ms - want[k]) for k in range(1, n)), default=0)
        worst_lap1 = max(worst_lap1, d1)
        worst_lap = max(worst_lap, dmax)
        n_lap += max(0, n - 1)
        bad = (n >= 1 and d1 > TOL_LAP1_MS) or (dmax > TOL_LAP_MS) or (len(got) != len(want))
        ok = ok and not bad
        cnt = f"{len(got)}/{len(want)}"
        print(f"  {name:<18} {cnt:>4} {d1:>7.0f} {dmax:>7.0f}  {'FAIL' if bad else 'ok'}")

    print(f"\nworst lap1 delta = {worst_lap1:.0f} ms (tol {TOL_LAP1_MS}); "
          f"worst lap>=2 delta = {worst_lap:.0f} ms (tol {TOL_LAP_MS}); {n_lap} laps>=2 checked")
    print("M1 lap validation:", "GREEN" if ok else "RED")
    return ok


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print(__doc__)
        return 2
    replay = parse_replay(argv[1])
    interval = replay.header.recording_interval_ms
    _, race_start_ms = detect_race_start(replay)

    if "--json" in argv:
        race = load_server(argv[argv.index("--json") + 1])
        return 0 if validate(replay, race) else 1

    print(f"race start t={race_start_ms:.0f} ms")
    for car in replay.occupied_cars:
        laps = reconstruct(car, interval, race_start_ms)
        times = ", ".join(str(lp.time_ms) for lp in laps)
        print(f"  slot {car.slot:>2} {car.driver_name:<18} {len(laps)} laps: {times}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
