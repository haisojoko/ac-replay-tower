#!/usr/bin/env python3
"""AC .acreplay v16 binary parser — stdlib only, runnable on the Windows gaming PC.

Ported from the verified C++ reference (acreplay-parser/Replay Parser/src/ACReplayParser.cpp)
and cross-checked against docs/research/acreplay-format.md. Extracts, for every occupied car
slot, the per-frame world position and the timing fields needed to reconstruct lap crossings.

    python tools/acreplay.py "<path to .acreplay>"        # header + occupied-car summary

Only version 16 is supported (the format the league's replays use); anything else is rejected
with a clear error rather than mis-parsed.
"""

from __future__ import annotations

import struct
import sys
from dataclasses import dataclass, field
from pathlib import Path

VERSION_REQUIRED = 16
CARFRAME_SIZE = 256
FRAME_GAP = 20          # unknown bytes recorded between consecutive car frames
CAR_PREAMBLE = 20       # unknown bytes before a car's first frame

# CarFrame field offsets, verified empirically (docs/research/acreplay-format.md — the C++
# struct's own padding comment is wrong, so these are the source of truth).
OFF_POS = 0             # <3f  world x, y(up), z
OFF_CUR_LAP_TIME = 220  # <I   ms, ticks 30 ms/frame, resets to ~0 at each S/F crossing
OFF_LAST_LAP_TIME = 224 # <I   ms, populated for the recording car (slot 0) only
OFF_BEST_LAP_TIME = 228 # <I   ms, slot 0 only
OFF_GAS = 244           # B
OFF_BRAKE = 245         # B
OFF_CUR_LAP = 246       # B    0-based, slot 0 only

_F3 = struct.Struct("<3f")
_U32 = struct.Struct("<I")


@dataclass
class Header:
    version: int
    recording_interval_ms: float
    weather: str
    track: str
    track_config: str
    num_cars: int
    current_recording_index: int
    num_frames: int
    num_track_objects: int


@dataclass
class Car:
    slot: int
    car_id: str
    driver_name: str
    nation: str
    team: str
    skin: str
    num_frames: int
    num_wings: int
    # per-frame arrays, length == num_frames (only filled for occupied cars)
    x: list[float] = field(default_factory=list)
    y: list[float] = field(default_factory=list)
    z: list[float] = field(default_factory=list)
    cur_lap_time: list[int] = field(default_factory=list)
    cur_lap: list[int] = field(default_factory=list)

    @property
    def occupied(self) -> bool:
        return bool(self.driver_name.strip())


@dataclass
class Replay:
    header: Header
    cars: list[Car]

    @property
    def occupied_cars(self) -> list[Car]:
        return [c for c in self.cars if c.occupied]


class _Cursor:
    """Minimal forward cursor over an in-memory buffer, mirroring the C++ ifstream reads."""

    __slots__ = ("buf", "off")

    def __init__(self, buf: bytes, off: int = 0):
        self.buf = buf
        self.off = off

    def u32(self) -> int:
        v = _U32.unpack_from(self.buf, self.off)[0]
        self.off += 4
        return v

    def f64(self) -> float:
        v = struct.unpack_from("<d", self.buf, self.off)[0]
        self.off += 8
        return v

    def string(self) -> str:
        n = self.u32()
        s = self.buf[self.off:self.off + n].decode("utf-8", "replace")
        self.off += n
        return s

    def skip(self, n: int) -> None:
        self.off += n


def parse_replay(path: str | Path, *, positions: bool = True) -> Replay:
    """Parse an .acreplay v16 file. With positions=False, skip per-frame extraction (headers
    only) — useful for a fast roster/fingerprint peek without touching 300k frames."""
    buf = Path(path).read_bytes()
    file_size = len(buf)
    c = _Cursor(buf)

    version = c.u32()
    if version != VERSION_REQUIRED:
        raise ValueError(
            f"Unsupported .acreplay version {version}; only version {VERSION_REQUIRED} is supported."
        )
    header = Header(
        version=version,
        recording_interval_ms=c.f64(),
        weather=c.string(),
        track=c.string(),
        track_config=c.string(),
        num_cars=c.u32(),
        current_recording_index=c.u32(),
        num_frames=c.u32(),
        num_track_objects=c.u32(),
    )

    # Global per-frame block (sun angles + track objects): (2+2+12*numTrackObjects) bytes/frame.
    c.skip((2 + 2 + 12 * header.num_track_objects) * header.num_frames)

    cars: list[Car] = []
    for slot in range(header.num_cars):
        if c.off > file_size:
            raise ValueError("Attempted to read beyond end of file — format mismatch.")
        car = Car(
            slot=slot,
            car_id=c.string(),
            driver_name=c.string(),
            nation=c.string(),
            team=c.string(),
            skin=c.string(),
            num_frames=c.u32(),
            num_wings=c.u32(),
        )
        c.skip(CAR_PREAMBLE)

        n = car.num_frames
        stride = CARFRAME_SIZE + FRAME_GAP + car.num_wings * 4  # frame-to-frame stride
        base = c.off
        if positions and car.occupied and n > 0:
            buf_ = buf
            xs, ys, zs, clts, laps = [], [], [], [], []
            for i in range(n):
                fo = base + i * stride
                px, py, pz = _F3.unpack_from(buf_, fo + OFF_POS)
                xs.append(px); ys.append(py); zs.append(pz)
                clts.append(_U32.unpack_from(buf_, fo + OFF_CUR_LAP_TIME)[0])
                laps.append(buf_[fo + OFF_CUR_LAP])
            car.x, car.y, car.z, car.cur_lap_time, car.cur_lap = xs, ys, zs, clts, laps

        # Advance past the whole frame block: (n-1) full strides + last frame (no trailing gap),
        # then a trailing uint32 count and count*8 bytes.
        after_frames = base + (n - 1) * stride + CARFRAME_SIZE + car.num_wings * 4 if n > 0 else base
        c.off = after_frames
        count = c.u32()
        c.skip(count * 8)
        cars.append(car)

    return Replay(header=header, cars=cars)


def _reconstruct_lap_times(car: Car, interval_ms: float) -> list[tuple[int, int]]:
    """Rough crossing detector for the CLI sanity check only (real logic lives in M1 step 1b):
    a crossing is a currentLapTime reset (value drops sharply). Returns (frame, lapTimeMs),
    with lapTimeMs = prevCLT + interval - newCLT. First reset per car is dropped (garbage)."""
    out: list[tuple[int, int]] = []
    clt = car.cur_lap_time
    for i in range(1, len(clt)):
        if clt[i] < clt[i - 1] - 1000:  # reset (drop of >1 s)
            lap_ms = int(clt[i - 1] + interval_ms - clt[i])
            out.append((i, lap_ms))
    return out[1:] if out else out  # drop the garbage first reset


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print(__doc__)
        return 2
    replay = parse_replay(argv[1])
    h = replay.header
    print(f"{argv[1]}")
    print(f"  version={h.version}  interval={h.recording_interval_ms} ms  "
          f"frames={h.num_frames}  cars={h.num_cars}  trackObjects={h.num_track_objects}")
    print(f"  track={h.track}/{h.track_config}")
    occ = replay.occupied_cars
    print(f"  occupied slots: {len(occ)}")
    print(f"  {'slot':>4} {'driver':<20} {'model':<26} {'frames':>7} {'wings':>5}  sample-laps(ms)")
    for car in occ:
        laps = _reconstruct_lap_times(car, h.recording_interval_ms)
        lap_str = ", ".join(str(ms) for _, ms in laps[:4])
        print(f"  {car.slot:>4} {car.driver_name:<20} {car.car_id:<26} "
              f"{car.num_frames:>7} {car.num_wings:>5}  {lap_str}")
    # Offset sanity: how often does slot-0 currentLapTime advance by exactly the interval?
    if occ:
        c0 = replay.cars[0]
        if c0.occupied and len(c0.cur_lap_time) > 2:
            deltas = [c0.cur_lap_time[i] - c0.cur_lap_time[i - 1] for i in range(1, len(c0.cur_lap_time))]
            step = int(round(h.recording_interval_ms))
            hits = sum(1 for d in deltas if d == step)
            print(f"  slot0 currentLapTime deltas == {step} ms: {hits}/{len(deltas)} "
                  f"({100 * hits / len(deltas):.1f}%)  lastLap/bestLap fields are slot-0-only")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
