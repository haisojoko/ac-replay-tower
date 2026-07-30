#!/usr/bin/env python3
"""M2 step 1d: track centerline + windowed world-position -> arc-progress projection.

The centerline is built from one clean flying lap in the replay itself (no external track
files), resampled to ~1 m arc spacing so an arc position doubles as an array index. Projection
is windowed around the previous result: O(1) per frame, and structurally unable to snap to the
wrong side of a hairpin. stdlib only.
"""

from __future__ import annotations

import math
from dataclasses import dataclass

OFFLINE_DIST_M = 15.0   # farther than this from the racing line => pit/teleport (off-line)


@dataclass
class Centerline:
    cx: list[float]
    cz: list[float]
    cum_s: list[float]   # arc distance at each point; cum_s[i] ~= i with 1 m spacing
    length: float        # total loop length L

    @classmethod
    def from_trajectory(cls, xs: list[float], zs: list[float], step: float = 1.0) -> "Centerline":
        """Resample a raw lap trajectory (one loop, origin at the S/F line) to `step`-metre arc
        spacing. The input's first point becomes arc 0 = the S/F line."""
        cx, cz, cum = [xs[0]], [zs[0]], [0.0]
        acc = 0.0          # distance carried past the last emitted point
        s_total = 0.0
        for i in range(1, len(xs)):
            x0, z0, x1, z1 = xs[i - 1], zs[i - 1], xs[i], zs[i]
            seg = math.hypot(x1 - x0, z1 - z0)
            if seg == 0:
                continue
            dist_from_prev = acc + seg
            while dist_from_prev >= step:
                t = (step - acc) / seg
                px, pz = x0 + (x1 - x0) * t, z0 + (z1 - z0) * t
                s_total += math.hypot(px - cx[-1], pz - cz[-1])
                cx.append(px); cz.append(pz); cum.append(s_total)
                x0, z0 = px, pz
                acc = 0.0
                seg = math.hypot(x1 - x0, z1 - z0)
                dist_from_prev = seg
            acc = dist_from_prev
        # close the loop distance without duplicating the origin point
        L = cum[-1] + math.hypot(xs[0] - cx[-1], zs[0] - cz[-1])
        return cls(cx=cx, cz=cz, cum_s=cum, length=L)

    def project(self, x: float, z: float, around: float | None = None,
                window: float = 25.0) -> tuple[float, float]:
        """Return (arc_s in [0, L), perpendicular_distance). `around` (previous arc s) restricts
        the search to +/- `window` metres of arc; None does a full global search (seed / recovery)."""
        cx, cz, n = self.cx, self.cz, len(self.cx)
        if around is None:
            best_i, best_d2 = 0, math.inf
            for i in range(n):
                dx, dz = x - cx[i], z - cz[i]
                d2 = dx * dx + dz * dz
                if d2 < best_d2:
                    best_d2, best_i = d2, i
        else:
            c = int(around) % n
            w = int(window)
            best_i, best_d2 = c, math.inf
            for d in range(-w, w + 1):
                i = (c + d) % n
                dx, dz = x - cx[i], z - cz[i]
                d2 = dx * dx + dz * dz
                if d2 < best_d2:
                    best_d2, best_i = d2, i
        return self._refine(x, z, best_i)

    def _refine(self, x: float, z: float, i: int) -> tuple[float, float]:
        """Foot-of-perpendicular onto the better of the two segments meeting at point i."""
        n = len(self.cx)
        best_s, best_d = self.cum_s[i], math.hypot(x - self.cx[i], z - self.cz[i])
        for a, b in ((i - 1, i), (i, (i + 1) % n)):
            ax, az, bx, bz = self.cx[a % n], self.cz[a % n], self.cx[b], self.cz[b]
            dx, dz = bx - ax, bz - az
            seg2 = dx * dx + dz * dz
            if seg2 == 0:
                continue
            t = max(0.0, min(1.0, ((x - ax) * dx + (z - az) * dz) / seg2))
            fx, fz = ax + dx * t, az + dz * t
            d = math.hypot(x - fx, z - fz)
            if d < best_d:
                s = self.cum_s[a % n] + t * math.sqrt(seg2)
                best_d, best_s = d, s % self.length
        return best_s, best_d


def build_from_lap(car, start_frame: int, end_frame: int, step: float = 1.0) -> Centerline:
    """Centerline from a car's trajectory between two S/F crossings (one full clean lap)."""
    xs = car.x[start_frame:end_frame]
    zs = car.z[start_frame:end_frame]
    return Centerline.from_trajectory(xs, zs, step=step)


if __name__ == "__main__":
    import sys
    from pathlib import Path
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from acreplay import parse_replay
    from laps import detect_race_start, reconstruct

    rep = parse_replay(sys.argv[1])
    iv = rep.header.recording_interval_ms
    _, rs = detect_race_start(rep)
    win = next(c for c in rep.cars if c.slot == 15)  # thriftywalnut
    laps = reconstruct(win, iv, rs)
    c0, c1 = laps[0].frame, laps[1].frame
    cl = build_from_lap(win, c0, c1)
    print(f"centerline: {len(cl.cx)} points, L={cl.length:.1f} m")

    # Re-project the winner's own lap 2: s must climb 0->L monotonically, distance tiny.
    prev, wraps, max_d, non_mono = None, 0, 0.0, 0
    for f in range(c0, c1):
        s, d = cl.project(win.x[f], win.z[f], around=prev, window=25.0)
        max_d = max(max_d, d)
        if prev is not None and s < prev - cl.length / 2:
            wraps += 1
        elif prev is not None and s < prev - 1.0:
            non_mono += 1
        prev = s
    print(f"self-projection: max perp dist={max_d:.2f} m, wraps={wraps}, backward steps={non_mono}")
    for lp in laps:
        s, d = cl.project(win.x[lp.frame], win.z[lp.frame], around=None)
        print(f"  crossing frame {lp.frame}: s={s:.1f} (expect ~0 or ~L), dist={d:.2f}")
