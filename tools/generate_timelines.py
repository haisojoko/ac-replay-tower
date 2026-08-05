#!/usr/bin/env python3
"""Batch-build a <race>.tower.json for every replay that doesn't have one yet.

Run once per race week on the gaming PC (it skips replays already done, so re-running is cheap):

    python tools/generate_timelines.py                       # uses tools/generate.local.json + defaults
    python tools/generate_timelines.py --dry-run             # show what it WOULD build/match, fast
    python tools/generate_timelines.py --replays "<dir>" --out "<dir>" --races "<inbox>" --config "<config.json>"

- Scans --replays recursively for *.acreplay.
- Skips any replay that already has a timeline in --out (unless --force).
- With --races set, auto-matches each replay to its server RACE.json by track + driver roster +
  the closest session time (parsed from the json's filename) to the replay file's timestamp;
  otherwise builds replay-only (raw names, lap times accurate to ~30 ms).
- --out auto-detects the installed app's timelines folder via Steam; override if needed.

The paths you pass are remembered in tools/generate.local.json (gitignored) so next time it's
just `python tools/generate_timelines.py`.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from fnmatch import fnmatch
from datetime import datetime, timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from acreplay import parse_replay  # noqa: E402
from timeline import IncompleteReplay, build_timeline  # noqa: E402

CONFIG_PATH = Path(__file__).resolve().parent / "generate.local.json"
JSON_TIME_RE = re.compile(r"(\d{4})_(\d{1,2})_(\d{1,2})_(\d{1,2})_(\d{1,2})_RACE", re.I)
MATCH_WINDOW = timedelta(minutes=6)    # replay file time vs json session time (they align closely;
                                       # tight enough that a race with no json of its own falls back
                                       # to replay-only instead of stealing a neighbour's)
ROSTER_MIN = 0.7                       # fraction of replay drivers that must appear in the json


def _default_replays() -> Path | None:
    p = Path.home() / "Documents" / "Assetto Corsa" / "replay"
    return p if p.exists() else None


def _steam_libraries() -> list[Path]:
    roots = []
    for vdf in (Path(r"C:/Program Files (x86)/Steam/steamapps/libraryfolders.vdf"),
                Path(r"C:/Program Files/Steam/steamapps/libraryfolders.vdf")):
        if vdf.exists():
            for m in re.finditer(r'"path"\s*"([^"]+)"', vdf.read_text(encoding="utf-8", errors="ignore")):
                roots.append(Path(m.group(1).replace("\\\\", "\\")))
    return roots


def _default_out() -> Path | None:
    for lib in _steam_libraries():
        app = lib / "steamapps" / "common" / "assettocorsa" / "apps" / "lua" / "ReplayTower" / "timelines"
        if app.parent.exists():
            return app
    repo = Path(__file__).resolve().parent.parent / "apps" / "lua" / "ReplayTower" / "timelines"
    return repo if repo.exists() else None


def _json_datetime(name: str) -> datetime | None:
    m = JSON_TIME_RE.search(name)
    if not m:
        return None
    y, mo, d, h, mi = (int(x) for x in m.groups())
    try:
        return datetime(y, mo, d, h, mi)
    except ValueError:
        return None


def _index_jsons(races_dir: Path) -> list[dict]:
    """Parse every RACE.json once into {dt, track, names, path} so matching is in-memory."""
    idx = []
    for jp in races_dir.rglob("*RACE.json"):
        dt = _json_datetime(jp.name)
        if dt is None:
            continue
        try:
            race = json.loads(jp.read_text(encoding="utf-8"))
        except Exception:
            continue
        names = {c.get("Driver", {}).get("Name") for c in race.get("Cars", [])}
        idx.append({"dt": dt, "track": str(race.get("TrackName", "")), "names": names, "path": jp})
    return idx


def _match_json(replay, replay_path: Path, jindex: list[dict]):
    """Best server RACE.json for this replay from the pre-built index, or None."""
    track = replay.header.track
    names = {c.driver_name for c in replay.occupied_cars}
    if not names:
        return None
    r_time = datetime.fromtimestamp(replay_path.stat().st_mtime)
    best = None  # (time_delta, path)
    for j in jindex:
        if abs(j["dt"] - r_time) > MATCH_WINDOW or track not in j["track"]:
            continue
        if len(names & j["names"]) / len(names) < ROSTER_MIN:
            continue
        delta = abs(j["dt"] - r_time)
        if best is None or delta < best[0]:
            best = (delta, j["path"])
    return best[1] if best else None


def _meta_summary(meta: dict, file: str) -> dict:
    """Compact entry for index.json — enough for the app to match a replay without loading the
    full timeline (it loads the one matching file afterwards)."""
    return {
        "file": file, "track": meta["track"], "frameCount": meta["frameCount"],
        "raceLaps": meta.get("raceLaps"),
        "cars": [{"slot": c["slot"], "raw": c["raw"], "name": c["name"]} for c in meta.get("cars", [])],
        "fingerprint": meta.get("fingerprint", []),
    }


def _write_index(out: Path, index: dict) -> None:
    """(Re)write index.json, filling entries for any tower.json not already covered."""
    for f in sorted(out.glob("*.tower.json")):
        if f.name not in index:
            try:
                meta = json.loads(f.read_text(encoding="utf-8"))["meta"]
                index[f.name] = _meta_summary(meta, f.name)
            except Exception:
                pass
    (out / "index.json").write_text(
        json.dumps({"version": 1, "timelines": list(index.values())}, separators=(",", ":")),
        encoding="utf-8")


def _load_config() -> dict:
    if CONFIG_PATH.exists():
        try:
            return json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
        except Exception:
            pass
    return {}


def _save_config(cfg: dict):
    CONFIG_PATH.write_text(json.dumps(cfg, indent=2), encoding="utf-8")


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="Batch-build tower.json timelines for replays.")
    ap.add_argument("--replays")
    ap.add_argument("--out")
    ap.add_argument("--races")
    ap.add_argument("--config")
    ap.add_argument("--hz", type=int, default=10)
    ap.add_argument("--match", help="only replays whose filename matches this glob, "
                                    "e.g. --match \"Season24a*\" (case-insensitive)")
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args(argv[1:])

    cfg = _load_config()
    replays = Path(a.replays or cfg.get("replays") or _default_replays() or "")
    out = Path(a.out or cfg.get("out") or _default_out() or "")
    races = a.races or cfg.get("races")
    config = a.config or cfg.get("config")

    if not replays.exists():
        print(f"error: replay folder not found: {replays}\n"
              f"       pass --replays \"<your AC replay folder>\"")
        return 2
    if not out:
        print("error: could not find the app's timelines folder; pass --out \"<...>/ReplayTower/timelines\"")
        return 2
    out.mkdir(parents=True, exist_ok=True)
    races_dir = Path(races) if races else None

    # remember the resolved paths for next time
    _save_config({"replays": str(replays), "out": str(out),
                  "races": str(races_dir) if races_dir else None, "config": config})

    jindex = _index_jsons(races_dir) if races_dir else []
    index: dict[str, dict] = {}
    idx_existing = out / "index.json"
    if idx_existing.exists():
        try:
            for e in json.loads(idx_existing.read_text(encoding="utf-8")).get("timelines", []):
                index[e["file"]] = e
        except Exception:
            pass

    files = sorted(replays.rglob("*.acreplay"))
    if a.match:
        pat = a.match.lower()
        files = [f for f in files if fnmatch(f.name.lower(), pat)]
    print(f"replays: {replays}  ({len(files)} found"
          f"{f', matching {a.match!r}' if a.match else ''})")
    print(f"out:     {out}")
    print(f"races:   {races_dir or '(none — replay-only)'}"
          f"{f' ({len(jindex)} RACE.json indexed)' if races_dir else ''}\n")

    built = skipped = failed = incomplete = 0
    for rp in files:
        target = out / (rp.stem + ".tower.json")
        if target.exists() and not a.force:
            skipped += 1
            continue
        try:
            if a.dry_run:
                replay = parse_replay(rp, positions=False)
                jp = _match_json(replay, rp, jindex) if jindex else None
                print(f"  build  {rp.name}  ->  {target.name}"
                      f"   json={jp.name if jp else '(replay-only)'}")
                built += 1
                continue
            replay = parse_replay(rp)
            jp = _match_json(replay, rp, jindex) if jindex else None
            race = json.loads(jp.read_text(encoding="utf-8")) if jp else None
            tl = build_timeline(replay, race, config, a.hz)
            target.write_text(json.dumps(tl, separators=(",", ":")), encoding="utf-8")
            index[target.name] = _meta_summary(tl["meta"], target.name)
            built += 1
            print(f"  built  {rp.name}  ({len(tl['samples'])} samples, "
                  f"json={jp.name if jp else 'no'})")
        except IncompleteReplay as e:
            incomplete += 1
            print(f"  skip   {rp.name}: {e}")
        except Exception as e:
            failed += 1
            print(f"  FAIL   {rp.name}: {e}")

    if not a.dry_run:
        _write_index(out, index)
        print(f"  index.json: {len(index)} timelines")

    verb = "would build" if a.dry_run else "built"
    inc = f", incomplete {incomplete}" if incomplete else ""
    print(f"\n{verb} {built}, skipped {skipped}{inc}, failed {failed}")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
