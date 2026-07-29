#!/usr/bin/env python3
"""Generate a synthetic .tower.json at the real scale of the reference race.

Used by the M0 probe to measure JSON.parse cost in-game before the real timeline
builder exists, and to check that the compact schema in docs/PLAN.md actually lands
in the 1-2 MB range. Values are plausible but meaningless.

    python3 tools/make_sample_timeline.py apps/lua/ReplayProbe/timelines/sample.tower.json
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

# Reference race: Season22Round3Race4.acreplay
FRAME_COUNT = 21610
FRAME_MS = 30.0
RACE_START_FRAME = 1133
SAMPLE_HZ = 10
LAP_COUNT = 4

CARS = [
    (0, "Josie", "haisojoko", "gt4_panoz_avezzano"),
    (1, "James", "Jammy", "gt4_alpine_a110"),
    (5, "Ghin", "Player", "gt4_bmw_m4_g82"),
    (6, "the93owner", "the93owner", "gt4_bmw_m4_g82"),
    (8, "Green Kyle", "Green The Gamer", "gt4_bmw_m4_g82"),
    (9, "Arren", "Arren", "gt4_bmw_m4_g82"),
    (10, "Cheese", "Cheese", "gt4_bmw_m4_g82"),
    (11, "Sonny Boy", "Sonny Boy", "gt4_bmw_m4_g82"),
    (12, "NamSayin", "NamSayin", "gt4_mercedes_amg"),
    (15, "Walnut", "thriftywalnut", "gt4_mercedes_amg_evo"),
    (21, "voth", "voth", "gt4_toyota_supra"),
    (22, "TILTY", "TILTY", "gt4_bmw_m4_g82"),
    (24, "Prinnystar", "Prinnystar", "gt4_ford_mustang"),
    (25, "Toby", "Oby", "gt4_camaro"),
]

STATE_RACING = 1


def build() -> dict:
    total_ms = int(FRAME_COUNT * FRAME_MS)
    step_ms = 1000 // SAMPLE_HZ

    samples = []
    for t in range(0, total_ms, step_ms):
        rows = []
        gap_leader = 0
        for order, (slot, *_rest) in enumerate(CARS):
            # plausible spread: gaps grow down the order and wobble over time
            gap_ahead = 0 if order == 0 else 40 + (order * 17 + t // 900) % 260
            gap_leader += gap_ahead
            lap = min(LAP_COUNT, max(0, (t - int(RACE_START_FRAME * FRAME_MS)) // 118000 + 1))
            rows.append([slot, STATE_RACING, gap_ahead, gap_leader, lap])
        samples.append([t, rows])

    laps = []
    for lap in range(1, LAP_COUNT + 1):
        for order, (slot, *_rest) in enumerate(CARS):
            laps.append(
                {
                    "car": slot,
                    "lap": lap,
                    "frame": RACE_START_FRAME + int(lap * 118000 / FRAME_MS) + order * 20,
                    "timeMs": 114385 + order * 400 + (lap - 1) * 120,
                    "pb": lap == 1 or order % 3 == 0,
                    "rb": lap == 2 and order == 0,
                }
            )

    return {
        "meta": {
            "track": "acu_barcelona-city",
            "trackConfig": "normal",
            "frameCount": FRAME_COUNT,
            "frameMs": FRAME_MS,
            "raceStartFrame": RACE_START_FRAME,
            "sampleHz": SAMPLE_HZ,
            "synthetic": True,
            "fingerprint": [
                {"frame": 3000, "car": 15, "pos": [343.12, 12.04, 498.21]},
                {"frame": 9000, "car": 10, "pos": [-120.55, 11.87, 233.4]},
            ],
            "cars": [
                {"slot": slot, "name": name, "raw": raw, "model": model}
                for slot, name, raw, model in CARS
            ],
        },
        "columns": ["car", "state", "gapAhead", "gapLeader", "lap"],
        "states": {"0": "GRID", "1": "RACING", "2": "PIT", "3": "OUT", "4": "FIN"},
        "samples": samples,
        "laps": laps,
    }


def main() -> int:
    out = Path(sys.argv[1] if len(sys.argv) > 1 else "sample.tower.json")
    out.parent.mkdir(parents=True, exist_ok=True)
    data = json.dumps(build(), separators=(",", ":"))
    out.write_text(data, encoding="utf-8")
    print(f"{out}: {len(data) / 1048576:.2f} MB, {len(build()['samples'])} samples")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
