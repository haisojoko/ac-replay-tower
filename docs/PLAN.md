# AC Replay Tower — Implementation Plan (Approach A: Precompute + CSP Lua app)

Goal: broadcast-quality delta/position tower for Assetto Corsa replays, for recording YouTube
videos and streams. An offline tool extracts exact timing from the `.acreplay` file (cross-checked
against the AC server results JSON) into a timeline file; a purpose-built CSP Lua app renders the
tower in-game, synced to replay playback.

Research backing: `docs/research/` (replay format verified byte-level against
`references/Season22Round3Race4.acreplay`; CSP APIs verified against the 0.2.8 SDK stubs; CMRT and
ACTV internals read line-by-line). This plan additionally incorporates an adversarial review pass
that verified several claims empirically against the reference files; corrections from that pass
are baked in below (car-slot mapping, race-start geometry, projection performance, and others).

## Requirements coverage

| # | Requirement | How it's met |
|---|-------------|--------------|
| 1 | Position/delta tower in replay: names, deltas, order | Precomputed timeline (order + gaps at 10 Hz, hysteresis-smoothed) rendered by Lua app, synced via `sim.replayCurrentFrame × sim.replayFrameMs` |
| 2 | Click driver name → focus camera, keep camera mode | `ac.focusCar(carIndex)` on row click (pattern proven in CSP's own Unbound replay UI and CMRT); camera mode is separate sim state and untouched |
| 3 | Disable top banner on driver/camera change | CSP GUI setting `gui.ini [HIDE] HIDE_DRIVER_STATUS_MESSAGE=1` (Content Manager → CSP → GUI). CSP documents it for camera changes (F3/F5); whether it also covers the change-driver banner is **verified at M0**, with `HIDE_SYSTEM_MESSAGES` in the same section as fallback |
| 4 | Laptime shown as driver crosses the line | Crossing frames are known exactly from the replay parse; app flashes the lap time at that frame for ~6 s, then reverts to gap |
| 5 | Purple = race-fastest-so-far, green = personal-best-so-far | Flags precomputed from running minimums **over the displayed (JSON-merged) lap times**; exact by construction |
| 6 | ACTV/CMRT-style UI | New lean app styled on CMRT: same DWrite font family approach (bundle OFL-licensed Archivo), row layout, colors. CMRT's own code stays untouched (no license to fork it wholesale) |

## Architecture

```
.acreplay file ──┐
                 ├─→ tools/ (Python 3, stdlib only) ─→ <race>.tower.json ─→ apps/lua/ReplayTower/
server RACE.json ┘    parse → laps → centerline →                           timelines/  (in AC on
                      progress → order/gaps → validate                      the gaming PC)
```

Design principle: the Lua app is a dumb renderer. All ordering, gaps, lap times, and color flags
are precomputed per time-sample; the app's state is a pure function of the replay clock. That makes
pause, scrub, rewind, and fast-forward correct by construction.

The tool is stdlib-only Python precisely so it can run **on the Windows gaming PC** where replays
are saved — no 190 MB per-race file transfers. Dev and validation run on the Mac against the
reference files.

## Component 1: timeline builder (`tools/`)

### 1a. Replay parser (`tools/acreplay.py`)
Port of the verified v16 format (see `docs/research/acreplay-format.md`):
- Header: version(u32), recordingInterval(f64 ms), weather/track/trackConfig (length-prefixed
  strings), numCars(u32), currentRecordingIndex(u32), numFrames(u32), numTrackObjects(u32); then a
  global block of `(2+2+12·numTrackObjects)·numFrames` bytes to skip.
- Per car: carID, driverName, nationCode, driverTeam, carSkinID strings; numFrames(u32),
  numWings(u32); 20 unknown bytes; frames with stride `256 + 20 + numWings·4` (last frame omits
  the 20); **then a trailing u32 count + count×8 bytes** before the next car's header.
- Per 256-byte frame, at empirically verified offsets: position f32 x/y/z at 0; currentLapTime u32
  at 220; lastLapTime at 224; bestLapTime at 228; gas u8 244; brake u8 245; currentLap u8 246.
  (The C++ header's padding comment is wrong; trust these offsets.)
- Reject version ≠ 16 with a clear error. Filter unoccupied slots (empty driverName, constant
  position).

### 1b. Race start, crossings, lap times
Two separate concerns — **lap timing** comes from `currentLapTime`; **lap counting/ordering** comes
from geometry (1d). Reference-file facts driving this: at frame 0 cars sit in their pit boxes and
teleport to the grid before the green (~frame 1133, 34 s in); the grid is *behind* the S/F line;
`currentLapTime` does not reset when cars first roll across the line — lap 1 runs green→first reset.
- Race start frame: the frame where all occupied, non-pit cars transition stationary→moving within
  a short window. Car 0's `currentLapTime` beginning to tick from 0 is corroboration only (a future
  replay recorded by a pit-parked spectator car breaks that anchor; one car here — the93owner —
  already pit-starts with its timer ticking). Cross-check against JSON lap-1 times.
- Crossing = `currentLapTime` reset, with sub-frame refinement: crossing time =
  `frameTime − newCurrentLapTime`; lap time = `prevCLT + frameInterval − newCLT`. Validated to
  ≤15 ms vs the server JSON for laps ≥2.
- Lap 1 per car = first crossing time − race start time. Each remote car's first reset *value* is
  garbage (time since server join) and is discarded. Lap-1 accuracy is bounded by the server's own
  per-driver start-anchor spread (measured 86 ms), hence the separate validation tolerance in 1g.

### 1c. Server JSON merge (optional input, strongly recommended)
- **Map by driver name** (replay per-car header `driverName` ↔ JSON `Cars[].Driver.Name`; verified
  exact for all 14 occupied slots), falling back to GUID via the race-processor `config.json` on
  collision. **Never map by index**: AC's client replay swaps the recording player into slot 0
  (verified: JSON CarId 0 = Jammy / 1 = haisojoko, replay slot 0 = haisojoko / 1 = Jammy; the swap
  moves between races of the same night).
- JSON lap times become the *displayed* values (exact ms); replay crossings give the *frame* at
  which to show them. pb/rb flags are computed over the displayed values (see 1e).
- Display names: league names via `config.json` GUID map (thriftywalnut → Walnut), raw names as
  fallback; overrides settable in tool config.
- No JSON? Tool still works replay-only: lap times accurate to ~30 ms, raw driver names.

### 1d. Track centerline and progress
- Centerline from one clean flying lap of one car in this replay (winner's lap 2, ~3,900 points),
  resampled to ~1 m arc spacing (track ≈ 5,030 m). No external track files needed. (Measured: no
  two points >40 m apart in arc are closer than ~39 m in world space on this track, so projection
  ambiguity is not a hazard — but windowed search below removes the class anyway.)
- **Windowed projection**: per car, search only ±50 m of arc around the previous frame's result,
  seeded at the car's first on-line frame; global re-search only when off-line beyond a threshold
  (pit lane, teleports). This is ~100× faster than global nearest-point (seconds, not tens of
  minutes, for the 302k car-frames) and structurally prevents wrong-branch snaps; the
  backward-jump guard becomes a diagnostic, not the correctness mechanism.
- **Unwrapped cumulative progress**: accumulate per-frame arc deltas, incrementing a wrap counter
  when the delta jumps by ~−L (forward wrap). Anchor so that a car's first S/F crossing = 0;
  before it, grid cars sit at *negative* progress (grid is behind the line). `currentLapTime`
  resets play no role in ordering. Off-line cars (pit box, pit lane, teleport segment): progress
  frozen, `PIT` flag.
- Grid order = projected order at `startFrame − ε` (not frame 0 — that's pit boxes).

### 1e. Order, gaps, states, flags
- Running order at time t = sort by unwrapped progress. **Swap hysteresis** (offline): commit a
  position swap only when the overtaker holds >2 m (or >0.05 s) of lead for ~1 s of samples;
  otherwise keep prior order — prevents side-by-side battles from flickering rows at 10 Hz.
- Gap follower→ahead (broadcast standard, backward-looking): `t − (time the ahead car was at the
  follower's progress)`, binary search on the ahead car's non-decreasing progress-vs-time curve
  (flat pit segments resolve to earliest time). Defined fallbacks: while the ahead car's curve
  does not yet cover the follower's progress (opening seconds, pit starters), show blank or a
  distance/speed estimate. Also gap-to-leader; lapped cars `+N L`.
- Row states: `GRID` (before green: static grid order, gap column blank), `RACING`, `PIT`, `OUT`
  (no progress >60 s and stationary; replay-only cars with no JSON entry default to hidden once
  stationary), `FIN`.
- **Finish phase**: once the leader finishes, still-racing cars' gaps freeze at their last
  pre-finish value (or blank, configurable); each car reveals its final gap-to-winner (`+12.3`)
  at its own crossing, then the row freezes with final classification (JSON `Result` when
  present). No gap math against a cooldown-lap leader.
- Per lap record: `{car, lap, crossingFrame, lapTimeMs, pb, rb}` — running minimums per car and
  global, in crossing order, computed over displayed lap times. Purple (rb) overrides green (pb).

### 1f. Output: `<name>.tower.json`
```json
{
  "meta": { "track": "acu_barcelona-city", "frameCount": 21610, "frameMs": 30.0,
             "raceStartFrame": 1133,
             "fingerprint": [ { "frame": 3000, "car": 15, "pos": [343.1, 12.0, 498.2] } ],
             "cars": [ { "slot": 0, "name": "Josie", "raw": "haisojoko",
                         "model": "gt4_panoz_avezzano" } ] },
  "columns": ["car", "state", "gapAhead", "gapLeader", "lap"],
  "samples": [ [0, [[15, 1, -1, -1, 0], [10, 1, -1, -1, 0]]] ],
  "laps":    [ { "car": 15, "lap": 1, "frame": 3822, "timeMs": 115878, "pb": true, "rb": true } ]
}
```
- Rows are positional arrays (documented column order, integer state codes, gaps in centiseconds,
  −1 = blank) — this keeps ~6,500 samples × ≤14 rows at ~1–2 MB; the naive keyed-object form
  measured ~7–8 MB. One `JSON.parse` at load (native in CSP); `io.loadAsync` if the hitch matters.
- `meta.fingerprint`: world positions of 2–3 cars at fixed frames, for unambiguous replay matching
  (see Component 2) — roster + track + frame count alone cannot distinguish the four same-night,
  same-roster races if replay lengths collide.

### 1g. Validation harness (`tools/validate.py` + pytest)
Hard assertions, run on every build against the reference race:
- Mapping sanity: every active JSON driver resolves to exactly one replay slot; per-car
  reconstructed lap times agree with JSON (catches any future slot permutation).
- Laps ≥2 reconstructed vs JSON `LapTime`: ≤ 35 ms (measured ≤15). Lap 1: ≤ 150 ms (server's own
  anchor spread is 86 ms; measured worst case ~97 ms).
- Order at each crossing = order of JSON `Timestamp`s; final order = JSON `Result`.
- Gaps at crossings (laps ≥2) vs JSON `Timestamp` diffs: ≤ 60 ms.
- Unwrapped progress non-decreasing from race start, per car.
- pb/rb flags recomputed independently from displayed values match emitted flags; exactly one
  rb chain, ending at the race's fastest lap (114385 ms, Walnut).
- Churn metric: order swaps per car pair — flag any pair swapping >2×/minute (hysteresis check).
- Grid order at startFrame−ε is stable for ≥3 s of samples before the green.

### 1h. HTML preview (`tools/preview.html`)
Standalone page: loads a `.tower.json`, plays the tower against a time slider. Verifies data and
look on the Mac before any in-game session; doubles as the visual design mock. M2/M4 acceptance
runs here first (e.g. scrub to all 49 crossings, check value + color).

## Component 2: `apps/lua/ReplayTower/` (CSP Lua app)

- `manifest.ini` + single `ReplayTower.lua`; one movable/pinnable window (CM handles placement).
- Timeline loading: `io.scanDir(ac.getFolder(ac.FolderID.ScriptOrigin) .. '/timelines')` →
  `JSON.parse(io.load(...))`. Match by roster (`ac.getDriverName(i)`), track, `sim.replayFrames`,
  **and** the position fingerprint (compare `ac.getCar(i).position` at the fingerprint frames
  during playback). Ambiguous or failed match → refuse to render, show "no timeline" state, open
  manual picker. Rescan button (folder is read once at init; files copied while AC runs must be
  discoverable without restarting the game).
- Sync: every frame, `timeMs = sim.replayCurrentFrame × sim.replayFrameMs`; binary search into
  `samples`. No accumulated state → scrub-proof. Gate rendering on `sim.isReplayActive`.
- Row rendering (immediate-mode `ui.*`, CMRT-style): position box, league name, gap column
  (interval or to-leader, toggle), all rows (count configurable). DWrite via bundled Archivo
  (`ui.DWriteFont('Archivo SemiExpanded:/fonts;Weight=Bold')` pattern). Focused row highlighted
  (`sim.focusedCar`).
- Crossing flash: when `timeMs` is within [crossing, crossing + 6 s] of a lap record, the row's
  gap column shows the lap time — purple if `rb`, green if `pb`, white otherwise. Window-based, so
  scrubbing far past a crossing shows no stale flash.
- Click-to-focus: hover via `ui.mouseLocalPos()` bounds + `ui.mouseClicked(ui.MouseButton.Left)` →
  `ac.focusCar(row.car)` (CMRT leaderboard/first.lua:1840-1861 pattern). Safeguard: cache
  `sim.cameraMode` before the call, re-apply via `ac.setCurrentCamera` if it changed. Optional
  mouse-free alternative: hotkey cycling via `ac.trySimKeyPressCommand('Next Car')` (mouse
  movement pops AC's replay OSD, which would appear in a recording — see M5).
- Settings (`ac.storage`): gap mode, scale, rows shown, show/hide OUT cars, flash duration.

## Milestones

**M0 — CSP probe + rig setup (first in-game session).** Self-reporting probe app: displays and
**logs to a JSON file** (`io.save`, 1 snapshot/s) `sim.isReplayActive`,
`replayCurrentFrame/replayFrames/replayFrameMs`, per-car position/splinePosition, plus outcomes of
scripted tests: an `ac.focusCar` button (does camera mode survive?), banner behavior on camera
change *and* driver change with `HIDE_DRIVER_STATUS_MESSAGE=1`. Ships with a one-page run script
(install path, which replay, what to click); the log file comes back for analysis — no screenshots
of transient values. Same session sets up the iteration loop: synced folder into
`assettocorsa/apps/lua/` (Syncthing/SMB/git-pull script), CSP Lua dev mode hot-reload verified,
CM's "hide apps in replays" option OFF.
*Acceptance: log shows live replay-clock fields; focusCar works keeping camera; banner outcome
known (primary or fallback chosen); hot-reload demonstrated.*

**M1 — Parser + laps (Mac).** `tools/acreplay.py`, start detection, crossing extraction,
name-based JSON merge. *Acceptance: 1g mapping + lap-time assertions green.*

**M2 — Full timeline + preview.** Windowed projection, unwrapped progress, order + hysteresis,
gaps with fallbacks, states incl. GRID and finish phase, flags, compact `.tower.json`, HTML
preview. *Acceptance: full 1g suite green; preview plays start (first 10 s sane), mid-race, and
finish phase cleanly; grid order correct at the green; build runs in seconds, one command.*

**M3 — Lua app MVP (in-game).** Load + fingerprint-match timeline, synced tower, click-to-focus.
*Acceptance: scrub anywhere → tower correct within one sample (100 ms); clicking any row focuses
that car with camera mode kept; wrong/ambiguous timeline refused.*

**M4 — Broadcast polish.** Crossing flash with purple/green, focused-row highlight, OUT/FIN
handling, settings, CMRT-style visual pass (in preview first).
*Acceptance: all 49 crossings show correct time and color when scrubbed to, in preview and
in-game; a full-race recording pass has no visual glitches, including start and finish phases.*

**M5 — Packaging + recording workflow.** Install zip; timeline build as one command **run on the
gaming PC** (tool + replay + JSON all local; Mac remains the dev/validation environment).
Recording checklist: **save the replay after every race** (AC's buffer is per-session — an unsaved
race is unrecoverable), banner setting, CM hide-apps-in-replays OFF, hide other apps, click-then-
wait for AC's replay OSD to auto-hide before recording resumes (or use the hotkey cycle), capture
settings.

## Future work

- **In-app timeline generation.** Today timelines are built by a one-command pre-pass
  (`tools/generate_timelines.py`, run per race week) that writes a `.tower.json` for every replay,
  with or without a server JSON. A future step could have the CSP app build a missing timeline
  itself on load — either by shelling out to the Python tool (if CSP permits `os.execute` and
  exposes the replay path) or by porting the parser + builder to Lua. Deferred: parsing the ~190 MB
  replay in-app is a large, slow job and the pre-pass is reliable, so it's not worth the complexity
  yet.

## Risks and mitigations

- **CSP build differences on the gaming PC** — M0 probe first; replay-clock fields and `focusCar`
  are the only hard dependencies. Banner setting has a named fallback.
- **Centerline/projection artifacts** — windowed search prevents branch snaps; off-line threshold
  handles pits/teleports; 1g churn + monotonicity assertions catch regressions.
- **Timeline/replay mismatch** — fingerprint matching; refuse rather than render wrong data.
- **Cars in replay but not in JSON** (the93owner: drives, zero crossings) — replay-only rows,
  hidden once stationary by default; configurable.
- **Future replays starting mid-session / multi-session** — start-detection failure → fall back to
  first-valid-crossing anchoring with a warning; fully solving is out of scope now.
- **Lua perf** — compact schema, one parse at init (async if needed); per-frame work is one binary
  search + ≤14 row draws.
- **Licensing** — no CMRT code/assets copied beyond published API patterns; Archivo fonts are OFL
  from Google Fonts, not CMRT's copies.

## Repo layout

```
ac-replay-tower/
  references/                # inputs (existing)
  docs/PLAN.md               # this file
  docs/research/             # verified findings (existing)
  tools/                     # acreplay.py, timeline.py, validate.py, preview.html
  tests/                     # pytest vs references + inbox JSON
  apps/lua/ReplayTower/      # manifest.ini, ReplayTower.lua, fonts/, timelines/
  apps/lua/ReplayProbe/      # M0 probe app
```
