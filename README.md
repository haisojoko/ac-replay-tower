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

## Development

The probe can be smoke-tested off the gaming PC against mocked CSP APIs:

```sh
luajit tests/probe_mock.lua          # add VERBOSE=1 to dump the log summary
```

Regenerate the benchmark timeline fixture:

```sh
python3 tools/make_sample_timeline.py apps/lua/ReplayProbe/timelines/sample.tower.json
```
