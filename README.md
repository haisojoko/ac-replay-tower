# ac-replay-tower

A broadcast-quality position/delta tower for Assetto Corsa **replays**, for recording race
videos and streams.

AC's own timing data is dead for other cars during replay playback, so the tower can't read
lap times live. Instead an offline tool extracts exact timing from the `.acreplay` file
(cross-checked against the AC server results JSON) into a timeline file, and a CSP Lua app
renders that timeline in-game, synced to the replay clock. Because the app is a pure function
of the replay position, pausing, scrubbing and fast-forwarding stay correct.

Features being built, in order of priority:

- position/delta tower during replay: driver names, running order, gaps
- click a driver row to focus the camera on that car, keeping the current camera mode
- the top-of-screen banner on driver/camera change suppressed
- lap time shown on the row as a driver crosses the line
- purple for the fastest lap of the race so far, green for a driver's personal best so far
- CMRT/ACTV-style presentation

## Layout

| Path | What |
|---|---|
| [docs/PLAN.md](docs/PLAN.md) | The implementation plan: architecture, milestones, validation |
| [docs/M0-RUNBOOK.md](docs/M0-RUNBOOK.md) | How to run the M0 probe in-game and what to send back |
| [docs/research/](docs/research/) | Verified findings on the replay format, CSP replay APIs, server data, and the CMRT/ACTV apps |
| [apps/lua/ReplayProbe/](apps/lua/ReplayProbe/) | M0 diagnostic app (not the tower) |
| [tools/](tools/) | Offline timeline builder |
| [tests/](tests/) | Offline test harnesses |
| `references/` | Local inputs — replay file and app zips, not in git |

## Status

M0 (in-game probe) is ready to run. The offline pipeline (M1–M2) comes next; the tower app
itself is M3–M4.

## Building timelines for the tower

Run this once per race week on the gaming PC — it builds a `<race>.tower.json` for every replay
that doesn't have one yet, drops it into the installed app's `timelines/` folder, and updates the
`index.json` the app uses to match a replay to its timeline:

```sh
# This week's races only — scope by filename so the messy replay folder's junk
# (loose Race1/2/3, CM auto-saves like AC_040826-*) is ignored:
python tools/generate_timelines.py --match "Season24aRound1*" --races "<...>/inbox" --config "<...>/config.json"

# Preview first (no writes) — shows each replay and the RACE.json it matched:
python tools/generate_timelines.py --match "Season24aRound1*" --dry-run
```

- **`--match "<glob>"`** builds only replays whose filename matches (case-insensitive). AC saves
  replays loose in one folder — often with duplicates (a named `Season24aRound1Race1` **and** a
  CM auto-saved `AC_040826-*` of the same session) — so scoping to the round you just ran keeps the
  `timelines/` folder clean. Without it, the whole replay tree is scanned.
- The replay folder and installed-app `timelines/` folder are auto-detected (AC's Documents replay
  dir; the app via your Steam library). Override with `--replays` / `--out` if needed. Paths you
  pass are remembered in `tools/generate.local.json`.
- `--races` points at the whole `inbox/` (all seasons): each replay is auto-matched to its server
  `RACE.json` (track + roster + closest session time) for exact lap times and league names; without
  it, a replay still builds **replay-only** (raw names, lap times accurate to ~30 ms). Not every
  replay needs a server JSON.
- Already-built timelines are skipped, so re-running is cheap. `--dry-run` previews, `--force`
  rebuilds. A restarted/truncated replay with no complete lap is reported as a clean `skip`, not a
  failure. Building 4 timed races takes ~2 min; shorter sprint rounds are quicker.

> Future idea: have the CSP app generate a missing timeline itself on load (either by shelling out
> to this tool or porting the builder to Lua), so no pre-pass is needed. Deferred for now — the
> builder is Python and parsing the ~190 MB replay in-app is a large, slow job; this one-command
> pre-pass is the reliable path. See `docs/PLAN.md`.

## Making changes later

The driver names and lap data you see in the tower are **baked into each `tower.json` when it is
built** — the app just draws them. So any change means: edit, then re-build, then reload the app.

### Rename a driver

1. Open `cup-racing-race-processor/config.json` and add the driver to `driverAliases` — their
   **replay name** on the left, the **name to show** on the right:

   ```json
   "driverAliases": {
     "Sol": "Ben"
   }
   ```

   The replay name is the `raw` value in a `tower.json`'s `meta.cars` (it's their in-game handle).
   This override wins over everything else.

2. Re-build the races that driver appears in (next section) with `--force`.

### Re-build the tower files

Every command writes into the installed app's `timelines/` folder and refreshes its `index.json`.
Add **`--force`** to rebuild files that already exist (e.g. after a name change); without it,
races that are already built are skipped. Add **`--dry-run`** to preview without writing anything.

```sh
# A new race week — build just the round you ran (--races/--config are remembered after the first run):
python tools/generate_timelines.py --replays "<AC replay folder>" --match "Season25Round1*"

# After a name/config change — rebuild the affected races:
python tools/generate_timelines.py --replays "<AC replay folder>" --match "Season24a*" --force
```

To rebuild **every** season (e.g. after a change that affects all races), loop the season folders,
then the loose top-level replays:

```sh
for S in Season4 Season5 Season6 ... Season23; do
  python tools/generate_timelines.py --replays "<AC replay folder>/$S" --force
done
python tools/generate_timelines.py --replays "<AC replay folder>" --match "Season24a*" --force
```

When it finishes, **reload the ReplayTower app in-game** (or restart AC) to pick up the changes.

## Development

The probe can be smoke-tested off the gaming PC against mocked CSP APIs:

```sh
luajit tests/probe_mock.lua          # add VERBOSE=1 to dump the log summary
```

Regenerate the benchmark timeline fixture:

```sh
python3 tools/make_sample_timeline.py apps/lua/ReplayProbe/timelines/sample.tower.json
```
