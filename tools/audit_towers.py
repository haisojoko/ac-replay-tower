#!/usr/bin/env python3
"""Regression check over every built <race>.tower.json — no replay parsing, so it runs in seconds.

    python tools/audit_towers.py                     # audit the installed timelines folder
    python tools/audit_towers.py --match "Season19*" # just some of them
    python tools/audit_towers.py --max-finish 9      # exit 1 if more races are wrong at the finish

validate.py proves ONE race against its server JSON in depth; this sweeps all of them for the
display faults that have actually shipped here, and is the cheap gate to run after any change to
the progress maths. Each number is printed so a regression is visible rather than just pass/fail.

Checks per race:

  wrong "+N L"   a row flagged lapped (gapLeader <= LAPPED_BASE) while its OWN lap counter equals
                 the leader's. The lap counter comes from genuine S/F crossings and the flag from
                 geometric progress, so the two disagreeing means the progress frames are off.
                 Needs no server JSON, which is why it covers replay-only races too.
  at the finish  the same fault present in the LAST sample — the finishing screen, so the most
                 visible kind. This is the number to watch; it was 70/332 before the lap-frame
                 work and 9/336 after.
  pit over race  a PIT/OUT car ranked above a RACING car. A stopped car keeps its last progress
                 value, which once held a parked car at P1 for 87 s — and since the leader is just
                 order[0], that also skewed every gapLeader in the race.

A small residue is expected and not a bug: cars genuinely a lap down sit right at the one-lap
boundary, and "pit over race" legitimately fires on the pre-green grid (nothing has moved yet) and
whenever a stopped car really is a lap up on the cars behind it.
"""

from __future__ import annotations

import argparse
import collections
import json
import re
import sys
from fnmatch import fnmatch
from pathlib import Path

CONFIG_PATH = Path(__file__).resolve().parent / "generate.local.json"
LAPPED_BASE = -1000
PIT, OUT, RACING = 2, 3, 1
SEASON_RE = re.compile(r"(Season\d+[ab]?)", re.I)


def _default_dir() -> Path | None:
    """The installed timelines folder that generate_timelines.py last wrote to."""
    if CONFIG_PATH.exists():
        try:
            out = json.loads(CONFIG_PATH.read_text(encoding="utf-8")).get("out")
            if out:
                return Path(out)
        except Exception:
            pass
    repo = Path(__file__).resolve().parent.parent / "apps" / "lua" / "ReplayTower" / "timelines"
    return repo if repo.exists() else None


def audit_one(path: Path) -> dict | None:
    d = json.loads(path.read_text(encoding="utf-8"))
    samples = d.get("samples") or []
    if not samples:
        return None
    by_slot = {int(c["slot"]): c.get("name", c["slot"]) for c in d.get("meta", {}).get("cars", [])}
    lapped_s = pit_s = 0
    at_finish: set[str] = set()
    who: collections.Counter = collections.Counter()
    last = len(samples) - 1
    for i, (_t, rows) in enumerate(samples):
        if not rows:
            continue
        leader_lap = rows[0][4]
        hit = False
        for r in rows[1:]:
            gl, lap = r[3], r[4]
            if isinstance(gl, (int, float)) and gl <= LAPPED_BASE and lap == leader_lap:
                hit = True
                who[by_slot.get(int(r[0]), r[0])] += 1
                if i == last:
                    at_finish.add(by_slot.get(int(r[0]), str(r[0])))
        if hit:
            lapped_s += 1
        for rank, r in enumerate(rows):                       # a stopped car held above a racing one
            if r[1] in (PIT, OUT) and any(x[1] == RACING for x in rows[rank + 1:]):
                pit_s += 1
                break
    n = len(samples)
    return {"race": path.name[:-len(".tower.json")], "samples": n,
            "lapped_pct": lapped_s / n * 100, "pit_pct": pit_s / n * 100,
            "at_finish": sorted(at_finish), "who": who}


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="Audit built tower.json files for display faults.")
    ap.add_argument("--dir", help="timelines folder (default: the one last built into)")
    ap.add_argument("--match", help="only races matching this glob, e.g. \"Season19*\"")
    ap.add_argument("--max-finish", type=int, help="exit 1 if more races than this are wrong at the finish")
    ap.add_argument("--top", type=int, default=10, help="how many worst races to list (default 10)")
    a = ap.parse_args(argv[1:])

    tdir = Path(a.dir) if a.dir else _default_dir()
    if not tdir or not tdir.exists():
        print("error: timelines folder not found; pass --dir \"<...>/ReplayTower/timelines\"")
        return 2
    files = sorted(tdir.glob("*.tower.json"))
    if a.match:
        pat = a.match.lower()
        files = [f for f in files if fnmatch(f.name.lower(), pat)]
    if not files:
        print(f"no tower.json found in {tdir}" + (f" matching {a.match!r}" if a.match else ""))
        return 2

    print(f"timelines: {tdir}  ({len(files)} races"
          f"{f', matching {a.match!r}' if a.match else ''})\n")

    rows, per = [], collections.defaultdict(lambda: [0, 0])
    drivers: collections.Counter = collections.Counter()
    n_lapped = n_finish = 0
    pit_total = 0.0
    for f in files:
        r = audit_one(f)
        if r is None:
            continue
        rows.append(r)
        m = SEASON_RE.match(r["race"])
        key = m.group(1) if m else "?"
        per[key][1] += 1
        pit_total += r["pit_pct"]
        if r["lapped_pct"] > 0:
            n_lapped += 1
            per[key][0] += 1
            drivers.update(r["who"])
        if r["at_finish"]:
            n_finish += 1

    tot = len(rows)
    print(f"races audited        : {tot}")
    print(f"any wrong '+N L'     : {n_lapped} ({n_lapped / tot * 100:.0f}%)")
    print(f"WRONG AT THE FINISH  : {n_finish} ({n_finish / tot * 100:.0f}%)")
    print(f"avg pit-over-racing  : {pit_total / tot:.1f}% of race")

    bad_seasons = {k: v for k, v in per.items() if v[0]}
    if bad_seasons:
        print("\nby season (races with a wrong '+N L'):")
        for k in sorted(bad_seasons, key=lambda x: (len(x), x)):
            b, t = per[k]
            print(f"  {k:<10} {b:>3}/{t}")

    finish = [r for r in rows if r["at_finish"]]
    if finish:
        print("\nwrong at the finish:")
        for r in sorted(finish, key=lambda r: r["race"]):
            print(f"  {r['race']:<26} {', '.join(r['at_finish'])}")

    worst = sorted(rows, key=lambda r: -r["lapped_pct"])[:a.top]
    worst = [r for r in worst if r["lapped_pct"] > 0]
    if worst:
        print(f"\nworst {len(worst)} by share of race showing a wrong '+N L':")
        for r in worst:
            names = ", ".join(n for n, _ in r["who"].most_common(4))
            print(f"  {r['lapped_pct']:>5.1f}%  {r['race']:<26} {names}")

    if drivers:
        print("\nmost-affected drivers:")
        for n, c in drivers.most_common(8):
            print(f"  {n:<14} {c} samples")

    if a.max_finish is not None and n_finish > a.max_finish:
        print(f"\nFAIL: {n_finish} races wrong at the finish, limit {a.max_finish}")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
