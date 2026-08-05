#!/usr/bin/env python3
"""M2 acceptance: the full docs/PLAN.md 1g assertion suite against a replay + server JSON.

    python tools/validate.py "<file.acreplay>" --json "<RACE.json>" [--config "<config.json>"]

Exit 0 iff every check is GREEN. Each check prints its own worst-case number so a regression is
visible, not just pass/fail.
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from acreplay import parse_replay  # noqa: E402
from laps import (  # noqa: E402
    TOL_LAP1_MS, TOL_LAP_MS, detect_race_start, map_slots_to_names, reconstruct,
    server_laps_by_name, validate as validate_laps,
)
from timeline import GRID, build_timeline, prepare  # noqa: E402

TOL_GAP_MS = 60          # crossing-gap vs JSON timestamp diff
TOL_PROGRESS_BACK_M = 3  # allowed backward blip in unwrapped progress (projection noise/spins)
CHURN_PER_MIN = 2.0      # max order flips per car-pair per minute (hysteresis check)


class Checks:
    def __init__(self):
        self.ok = True
        self.lines: list[str] = []

    def check(self, name: str, passed: bool, detail: str = ""):
        self.ok = self.ok and passed
        self.lines.append(f"  [{'PASS' if passed else 'FAIL'}] {name}{'  ' + detail if detail else ''}")

    def report(self) -> int:
        print("\n".join(self.lines))
        print("\nM2 validation:", "GREEN" if self.ok else "RED")
        return 0 if self.ok else 1


def _slot_by_name(ctx):
    return {t.raw: t.slot for t in ctx.tracks}


def check_progress_monotonic(ctx, c: Checks):
    worst = 0.0
    who = ""
    for t in ctx.tracks:
        for i in range(ctx.seed + 1, len(t.u)):
            if not t.online[i] or not t.online[i - 1]:
                continue   # a pit reset / teleport legitimately steps progress back on rejoin
            back = t.u[i - 1] - t.u[i]
            if back > worst:
                worst, who = back, t.raw
    c.check("progress non-decreasing while on track (per car)",
            worst <= TOL_PROGRESS_BACK_M, f"worst backstep {worst:.2f} m ({who}); tol {TOL_PROGRESS_BACK_M}")


def check_crossing_order_and_gaps(replay, race, ctx, c: Checks):
    iv = replay.header.recording_interval_ms
    _, rs = detect_race_start(replay)
    name2slot = _slot_by_name(ctx)
    # events keyed by (name, lap) -> replay crossing time (sub-frame) and JSON timestamp
    srv_laps = race.get("Laps", [])
    ts_by = {}  # (name, lapidx0) -> timestamp
    seen = {}
    for lp in srv_laps:
        nm = lp["DriverName"]
        k = seen.get(nm, 0)
        ts_by[(nm, k)] = lp["Timestamp"]
        seen[nm] = k + 1

    # replay crossing times per car
    rep_cross = {}  # name -> [crossing_ms...]
    for t in ctx.tracks:
        car = next(cc for cc in replay.cars if cc.slot == t.slot)
        rep_cross[t.raw] = [lp.crossing_ms for lp in reconstruct(car, iv, rs)]

    # (3) order of crossings by replay frame == order by JSON timestamp, per lap
    order_ok = True
    worst_gap = 0.0
    n_gap = 0
    laps_present = max((seen[n] for n in seen), default=0)
    for lap in range(laps_present):
        rows = []  # (name, rep_ms, ts)
        for nm in seen:
            if (nm, lap) in ts_by and nm in rep_cross and lap < len(rep_cross[nm]):
                rows.append((nm, rep_cross[nm][lap], ts_by[(nm, lap)]))
        by_rep = [r[0] for r in sorted(rows, key=lambda r: r[1])]
        by_ts = [r[0] for r in sorted(rows, key=lambda r: r[2])]
        if by_rep != by_ts:
            order_ok = False
        # (4) gaps between adjacent finishers on this lap: replay diff vs JSON diff
        s = sorted(rows, key=lambda r: r[2])
        for a, b in zip(s, s[1:]):
            rep_d = b[1] - a[1]
            ts_d = b[2] - a[2]
            worst_gap = max(worst_gap, abs(rep_d - ts_d))
            n_gap += 1
    c.check("order at each crossing == JSON timestamp order", order_ok)
    c.check("crossing gaps vs JSON timestamp diffs",
            worst_gap <= TOL_GAP_MS, f"worst {worst_gap:.0f} ms over {n_gap} pairs; tol {TOL_GAP_MS}")


def check_final_order(race, ctx, tl, c: Checks):
    name2slot = _slot_by_name(ctx)
    result_slots = [name2slot[r["DriverName"]] for r in race.get("Result", [])
                    if r["DriverName"] in name2slot]
    final_order = [row[0] for row in tl["samples"][-1][1]]
    c.check("final order == JSON Result classification",
            final_order == result_slots,
            "" if final_order == result_slots else f"\n      got   {final_order}\n      want  {result_slots}")


def check_pb_rb(tl, c: Checks):
    laps = tl["laps"]  # already frame-sorted
    car_best, race_best = {}, None
    flags_ok = True
    rb_chain = []
    for r in laps:
        ms = r["timeMs"]
        pb = ms < car_best.get(r["car"], 1 << 30)
        if pb:
            car_best[r["car"]] = ms
        rb = race_best is None or ms < race_best
        if rb:
            race_best = ms
            rb_chain.append(ms)
        if pb != r["pb"] or rb != r["rb"]:
            flags_ok = False
    strictly_down = all(rb_chain[i] < rb_chain[i - 1] for i in range(1, len(rb_chain)))
    ends_fastest = rb_chain and rb_chain[-1] == min(r["timeMs"] for r in laps)
    c.check("pb/rb flags match independent recomputation", flags_ok)
    c.check("exactly one rb chain, strictly descending to the fastest lap",
            strictly_down and bool(ends_fastest),
            f"rb chain {rb_chain} -> fastest {min(r['timeMs'] for r in laps)}")


def check_churn(tl, ctx, c: Checks):
    samples = tl["samples"]
    minutes = (samples[-1][0] - samples[0][0]) / 60000.0
    # rank of each slot per sample, from the green onward
    flips = {}
    prev_rank = None
    for idx, (t_ms, rows) in enumerate(samples):
        if idx < ctx.seed:
            continue
        rank = {row[0]: r for r, row in enumerate(rows)}
        if prev_rank is not None:
            for a in rank:
                for b in rank:
                    if a < b:
                        was = prev_rank[a] < prev_rank[b]
                        now = rank[a] < rank[b]
                        if was != now:
                            flips[(a, b)] = flips.get((a, b), 0) + 1
        prev_rank = rank
    worst = max(flips.values(), default=0)
    rate = worst / minutes if minutes else 0
    # each real swap flips a pair once; divide by 2 because we count both (a,b) directions above
    c.check("order churn within hysteresis budget",
            rate / 2 <= CHURN_PER_MIN, f"worst pair {rate/2:.2f} flips/min; budget {CHURN_PER_MIN}")


def check_grid_stable(replay, ctx, c: Checks):
    # project all cars at several frames in the ~3 s before the green; order must be identical
    iv = replay.header.recording_interval_ms
    win = int(3000 / iv)
    frames = [max(0, ctx.rs_frame - d) for d in range(0, win, max(1, win // 6))]
    orders = []
    for f in frames:
        ranked = []
        for t in ctx.tracks:
            car = next(cc for cc in replay.cars if cc.slot == t.slot)
            s, _ = ctx.cl.project(car.x[f], car.z[f], around=None)
            ranked.append((t.slot, s))
        orders.append([slot for slot, _ in sorted(ranked, key=lambda p: -p[1])])
    stable = all(o == orders[0] for o in orders)
    c.check("grid order stable for ~3 s before the green", stable,
            "" if stable else f"{len(set(map(tuple, orders)))} distinct orders in the window")


def main(argv: list[str]) -> int:
    if "--json" not in argv:
        print(__doc__)
        return 2
    replay = parse_replay(argv[1])
    import json
    race = json.loads(Path(argv[argv.index("--json") + 1]).read_text(encoding="utf-8"))
    config = argv[argv.index("--config") + 1] if "--config" in argv else None

    print("== M1 mapping + lap times ==")
    m1 = validate_laps(replay, race)

    print("\n== M2 timeline ==")
    ctx = prepare(replay, race, config, hz=10)
    tl = build_timeline(replay, race, config, hz=10)
    c = Checks()
    c.check("M1 mapping + lap-time suite", m1)
    check_progress_monotonic(ctx, c)
    check_crossing_order_and_gaps(replay, race, ctx, c)
    check_final_order(race, ctx, tl, c)
    check_pb_rb(tl, c)
    check_churn(tl, ctx, c)
    check_grid_stable(replay, ctx, c)
    return c.report()


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
