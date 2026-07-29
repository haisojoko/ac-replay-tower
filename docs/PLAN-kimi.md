# AC Replay Tower — Implementation Plan

**Chosen approach:** Proposal A (CMRT-fork replay tower app driven by offline-parsed replay data) + Proposal B (`ac.ReplayStream` recorder for future races).

**Goal:** a broadcast-quality position/delta tower that works during AC replay playback — for recording YouTube videos and streaming — that is accurate, scrub-proof, and clickable (click a driver → camera focuses that car).

---

## 1. Requirements traceability

| # | Requirement | Solution component | Section |
|---|-------------|--------------------|---------|
| 1 | Working delta/position tower in replays | Sidecar timeline + Lua tower app | §5, §6 |
| 2 | Names, deltas, ordered by position | Precomputed per-frame ordering & interval gaps | §5.4, §6.5 |
| 3 | Click driver → focus camera | `ac.focusCar()` on row click (proven in CMRT/ACTV) | §6.6 |
| 4 | Hide top banner on driver/camera change | CSP GUI "hide certain components" preset (+fallback) | §7 |
| 5 | Tower updates lap time as driver crosses line | Lap-cross events in sidecar, flash animation | §5.5, §6.5 |
| 6 | Purple (session best) / green (PB) lap times | Offline classification "as of that moment in the race" | §5.5 |
| 7 | Reuse ACTV/CMRT UI | Fork CMRT leaderboard module (Lua, CSP-native) | §6.4 |

---

## 2. Research summary (evidence base)

- **ACTV** is a classic Python app; its tower already implements click-to-focus via `ac.focusCar()` (`references/extracted/actv/apps/python/prunn/apps/driver.py:195`). It reads live shared memory; per-car timing in replays is unreliable.
- **CMRT** is a CSP Lua app; its leaderboard orders cars by `lapCount + splinePosition` and estimates intervals from self-recorded spline→time traces (`references/extracted/cmrt/.../leaderboard/first.lua:483`). Its own comments confirm AC's timing APIs return 0 for non-player cars online (`common/players.lua:20`) — the same class of breakage hits replays, and its stateful reconstruction corrupts when the user scrubs the replay. CMRT also has click-to-focus (`leaderboard/first.lua:1857`).
- **The `.acreplay` file contains full ground truth.** Verified on `references/Season22Round3Race4.acreplay`: format v16, track `acu_barcelona-city`, **28 cars**, 21,610 frames at 30 ms intervals (~33 Hz), CSP extension block present. Every frame of every car stores `currentLap`, `currentLapTime`, `lastLapTime`, `bestLapTime`, world position, velocity (`acreplay-parser/Replay Parser/include/ACReplayParser.hpp:64`). The existing `acreplay-parser` (C++) already decodes all of it.
- **CSP Lua API (verified against official SDK):**
  - `sim.isReplayActive` / `sim.isReplayOnlyMode` exist → app can gate itself to replay mode.
  - `ac.ReplayStream(layout, callback)` (`references/csp-api/ac_gameplay_replaystream.lua:70`) lets an app write custom per-frame data during a live session and read it back in replay mode, auto-interpolated and perfectly synced. Returns `nil` if the replay was recorded without the app → cannot help with already-recorded replays (hence Proposal A first).
  - `ac.focusCar(index)` is available in Lua apps (used by CMRT).
  - No public replay playback clock was found → sidecar sync is done by **position matching** (§6.3), which is robust by construction.
- **Banner:** CSP can hide the top replay overlay via Content Manager → Settings → Custom Shaders Patch → GUI → "hide certain components" (community-confirmed). Exact INI key to be pinned down in §7 so it ships as a preset.

---

## 3. Architecture overview

```
OFFLINE (per replay, one-time, ~seconds)                IN GAME (every replay playback)
──────────────────────────────────────────────          ──────────────────────────────────
Season22Round3Race4.acreplay ─┐                          AC replay mode (CSP)
                              ├─► tower-parse (Python) ─► Season22Round3Race4.tower.bin ─► ac-replay-tower Lua app
server JSON (optional)    ────┘      │                                          ▲            ├─ sync: live car positions → frame index t
track fast_lane.ai (spline) ─────────┘                                          │            ├─ render: CMRT-style tower from frame t
                                                                     ac.getCar(i).position ──┘            └─ click row → ac.focusCar(carIndex)
```

Design principles:

1. **Never trust live timing APIs in replay mode.** Everything timing-related (laps, lap times, gaps, purple/green) comes from data derived from the replay file itself.
2. **The tower is a pure function of the replay instant.** Find "which replay frame is on screen", render that frame's precomputed row. Pausing, slow motion, fast-forward and scrubbing are all automatically correct.
3. **Live game data is used only for:** (a) locating the current replay instant (position matching), (b) camera control (`ac.focusCar`), (c) optional live spline fallback.
4. **Stream-first for future replays (Proposal B):** if an `ac.ReplayStream` recorded by our companion app exists, prefer it over the sidecar; otherwise fall back to the sidecar file.

---

## 4. Repository layout

```
ac-replay-tower/
├── docs/
│   └── PLAN-kimi.md                  ← this document
├── references/                       ← (existing) apps, demo replay, CSP API excerpt
├── tools/
│   └── tower_parse/                  ← Python offline tool (Proposal A data pipeline)
│       ├── pyproject.toml
│       ├── tower_parse/
│       │   ├── __init__.py
│       │   ├── cli.py                ← `tower-parse <file.acreplay> [--server-json dir] [--track-dir dir]`
│       │   ├── acreplay.py           ← .acreplay reader (Python port of acreplay-parser)
│       │   ├── spline.py             ← fast_lane.ai reader + projection
│       │   ├── timeline.py           ← per-frame progress, ordering, gaps
│       │   ├── events.py             ← lap-cross events, purple/green classification
│       │   ├── server_json.py        ← optional server results cross-check/merge
│       │   └── sidecar.py            ← .tower.bin writer
│       └── tests/
│           ├── test_acreplay.py
│           ├── test_timeline.py
│           └── fixtures/             ← small synthetic replay blobs
├── app/
│   └── ac-replay-tower/              ← CSP Lua app (installs to assettocorsa/apps/lua/ac-replay-tower)
│       ├── manifest.ini
│       ├── ac-replay-tower.lua       ← entry point
│       ├── src/
│       │   ├── data.lua              ← sidecar loader (ffi/binary reader)
│       │   ├── sync.lua              ← replay-instant tracking (position matching)
│       │   ├── stream.lua            ← ac.ReplayStream reader/recorder (Proposal B)
│       │   ├── tower.lua             ← UI: tower rendering (CMRT-forked visuals)
│       │   ├── focus.lua             ← click-to-focus + camera helpers
│       │   └── settings.lua          ← app settings (position, scale, columns, gap mode)
│       ├── fonts/                    ← CMRT fonts (Archivo family) — see licensing note §10
│       └── assets/
├── recorder/
│   └── ac-replay-tower-recorder/     ← tiny CSP Lua app for live sessions (Proposal B)
│       ├── manifest.ini
│       └── recorder.lua
├── presets/
│   └── README.md                     ← CSP GUI hide-components preset instructions (+ ini snippet)
└── README.md                         ← user-facing install/usage
```

Why a Python port of the parser instead of the existing C++ one: single tool that also reads `fast_lane.ai` and server JSON, trivial to run on macOS (dev) and Windows (game PC) without a C++23 toolchain. The C++ sources in `acreplay-parser/` remain the format reference. If the Python port ever drifts, the C++ parser is the oracle for tests.

---

## 5. Offline pipeline — `tower-parse` (Proposal A data)

### 5.1 `.acreplay` reader (`acreplay.py`)

Python port of `acreplay-parser/Replay Parser/src/ACReplayParser.cpp`:

- Header: `version u32`, `recordingInterval f64` (observed 30.0 — treated as **milliseconds**; validate against wall-clock sanity and document), `weather/track/trackConfig` (u32-length-prefixed strings), `numCars`, `currentRecordingIndex`, `numFrames`, `numTrackObjects`.
- Per car: `CarHeader` (carID, driverName, nationCode, team, skin, numFrames, numWings) then `numFrames × CarFrame` (see `ACReplayParser.hpp:64`) — we need only: `position` (3×f32), `velocity` (3×f16), `currentLapTime u32`, `lastLapTime u32`, `bestLapTime u32`, `currentLap u8`. Skip wheel/aero/damage payloads by byte-offset math per version (frame sizes from the C++ source).
- CSP trailer: locate `__AC_SHADERS_PATCH_v1__` postfix (8-byte tail: offset u32 + version u32), read `EXT_PERCAR` version (v6/v7 = 108 B/frame) and the embedded ini block for authoritative `DRIVER_NAME=` entries (handles exotic name encodings better than `CarHeader`).
- Output (in memory): `cars: [{carId, name, team, frames: ndarray (N, fields)}]`.

**Verification task (M1):** parse the reference replay; assert 28 cars, 21,610 frames, monotonic `currentLap` per car, and spot-check `lastLapTime` values against the server JSON results for a few drivers.

### 5.2 Track spline (`spline.py`)

The replay stores world positions, not spline coordinates. To order cars within a lap and compute true time gaps, project positions onto the track spline:

- Read the track's `data/ai/fast_lane.ai` (binary: header + point list with positions and cumulative distances; well-documented format — write a minimal reader). Track dir is located via CM's AC root detection; `tower-parse --track-dir` override for portability. `acu_barcelona-city` ships an AI line; if a track lacks one, fall back to §5.6.
- Build a polyline with cumulative arc length `S ∈ [0, L)`; total length `L`.
- For every car frame, nearest-point projection → `s = arc_length / L ∈ [0, 1)`. Optimization: temporal coherence (search near previous projection), KD-tree for cold starts (first frame / pit teleports).
- Edge cases: pit lane deviation from the racing line (clamp to nearest racing-line point; gaps through pits are inherently fuzzy — acceptable), reversed tracks, multi-layout tracks (use `trackConfig` from header to pick the right `fast_lane.ai`).

### 5.3 Progress & ordering (`timeline.py`)

- Per car per frame: `progress = currentLap + s` (monotonic except line-crossing wrap; unwrap `s` discontinuities using `currentLap` from the frame — no guesswork needed since the replay tells us the lap).
- Per frame: sort cars by `progress` desc → `position[i]` (1..28).
- Race-start subtlety: before the green flag, cars sit on the grid; ordering by `progress` reproduces grid order naturally.

### 5.4 Interval gaps (`timeline.py`)

For each frame `t` and each adjacent pair (`car[i-1]` ahead, `car[i]`):

- Find the latest frame `u ≤ t` where `car[i-1].progress[u] ≥ car[i].progress[t]` (two-pointer walk per car pair, O(frames) amortized per pair).
- `gap[i][t] = (t - u) × frameDt`, interpolated between frames `u-1, u` for sub-frame precision.
- Store gap-to-car-ahead (interval) per position slot; gap-to-leader derived at render time by summation or stored additionally if cheap.
- Cars more than a lap down: show lap deficit (`+1 LAP`) instead of time — computed from `currentLap` deltas.

### 5.5 Lap-cross events & colors (`events.py`)

- Detect crossings: `lastLapTime` transitions from the frames (or `currentLap` increments) → event list per car: `{frame, lapNumber, lapTimeMs}`.
- Classification **as of that moment in the race** (matches the requirement precisely):
  - **Purple:** `lapTimeMs < min(all completed laps by all cars up to and including this event)`.
  - **Green:** not purple, and `lapTimeMs < car's own best so far in this session`.
  - Recompute running minima in frame order — a lap that was purple at lap 5 stays recorded as "was purple when set"; the tower's current *session-best highlight* follows the running minimum, so colors always reflect "fastest so far in the race", not final results.
- Merge/validate against server JSON when provided (`server_json.py`): lap counts must match; on mismatch, trust the replay frames (they are what the viewer sees) and log a warning. If server JSON has sector times, keep them for a future "sectors" column.

### 5.6 No-spline fallback

If `fast_lane.ai` is unavailable: ordering = `currentLap` + live `splinePosition` read in-game (works in replays — CMRT relies on it), gaps estimated as `(Δprogress_distance) / reference_speed` from the velocity channel. Degraded but functional. The sidecar records a flag so the app knows which mode to use.

### 5.7 Sidecar format (`.tower.bin`)

Compact binary, read in Lua via `ffi` (CSP apps have `ffi` + file IO through `io`):

```
Header:  magic "ACTW", version u32, frameDt f32, frameCount u32, carCount u32,
         trackId string, flags u32 (HAS_SPLINE, HAS_SERVER_JSON, ...)
Cars:    carCount × { name[32], team[32], carId[32] }
Index:   frameCount × u64 offsets  (random access for scrubbing)
Frame t: carCount × { position u8, lap u8, gapAheadMs u16 (0xFFFF = lapped/unknown),
                      lastLapMs u32, lastLapColor u8 (0 none,1 green,2 purple),
                      lastLapFrame u32 }   → 12 B × 28 cars ≈ 336 B/frame
```

~7 MB for the reference race, pre-deflate; store zlib-compressed with a per-frame index into decompressed blocks (block per 60 frames) for scrub random access. Keep a JSON sidecar variant (`.tower.json`, uncompressed, debug/development builds) to eyeball values during development.

Car-identity mapping into the live session: match by driver name against `ac.getDriverName(i)`; fallback by index order with a logged warning. The sidecar stores the car slot order from the replay file.

---

## 6. In-game app — `ac-replay-tower` (Lua, CSP)

### 6.1 Lifecycle & gating

- `script.update(dt)` runs always; app self-hides unless `ac.getSim().isReplayActive` (gate everything; zero overhead in live sessions — important so it never interferes with racing).
- On becoming active: locate sidecar next to the loaded replay (AC exposes the replay dir via `ac.getFolder(ac.FolderID.Replays)`; match by track + car count + driver-name set intersection ≥ 80% — robust filename-free matching, since replay filenames are user-renamed).

### 6.2 Data layer (`data.lua`)

- Load `.tower.bin` header + car table + block index at replay start; decompress blocks lazily (LRU of ~8 blocks) to keep memory tiny; expose `getFrame(t) -> rows[]` and `getInterpolatedFrame(tFloat)`.

### 6.3 Sync engine (`sync.lua`) — the heart of Proposal A

No public replay clock exists, so derive it:

- Each rendered frame, read live world positions of up to 4 reference cars (prefer the focused car + 3 spread across the field) via `ac.getCar(i).position`.
- **Local tracking:** search sidecar frames in `[t - 2s, t + 5s]` for the index minimizing summed squared position error. Frame cost: ~250 candidate frames × 4 cars — trivial.
- **Scrub/jump detection:** if best local error exceeds a threshold (or focused-car teleport detected), run a **global search** (coarse: every 10th frame, then refine locally). With 21,610 frames this is still cheap done hierarchically; run at most once per second.
- **Sub-frame interpolation:** between sidecar frames `t` and `t+1` using fractional advancement estimated from local search refinement — smooth gaps at 60–144 fps render from 33 Hz data.
- Handles all playback states by construction: pause (index freezes), slow-mo (index creeps), fast-forward (index jumps within window), scrub (global re-acquire), loop (global re-acquire at wrap).
- Diagnostics mode (`settings.debugSync = true`): overlay showing current index, error, acquisition state — invaluable during development and for user bug reports.

### 6.4 Tower UI (`tower.lua`) — CMRT fork strategy

- Start from CMRT's leaderboard drawing approach (DWrite text, per-row highlight, smooth position-change animation hooks) but as a **new standalone app** — do not patch CMRT in place; we reuse its visual language (fonts, colors, row anatomy) so it looks familiar and professional. Copy only the drawing idioms we need (~a focused subset: row layout, `ui.dwriteDrawText` usage, color constants), keeping the codebase small and replay-specific. See licensing note §10.
- Default layout (race mode): `Pos | Driver | Gap (interval) | Last lap`. Settings allow: gap mode interval/leader, driver count, scale, opacity, corner anchor, hide-when-paused option.
- Row anatomy: position number (with gain/loss tint optional later), 3-letter or full name setting, gap in `+0.843` format, last lap `1:42.318` colored per `lastLapColor`.
- **Lap-cross flash:** when `lastLapFrame` is within the last ~5 replay-seconds of the current index, highlight the lap-time cell (reuse CMRT's gradient flash idiom) — satisfies "updates as they cross the line" with broadcast-style emphasis.
- Focused-car row highlight (tint the row of the car the camera follows).

### 6.5 Positions/gaps/lap times at render time

All from `getFrame(t)` — ordering, `gapAheadMs`, `lastLapMs`, color class. No live API reads for timing data at all. Rendering is a pure function of the synced index → deterministic under scrubbing.

### 6.6 Click-to-focus (`focus.lua`)

- Row hit-testing with `ui.mouseClicked()` / invisible hot-row items (same pattern CMRT uses at `leaderboard/first.lua:1856`): click a row → `ac.focusCar(carIndex)`; click the currently focused row → `ac.focusCar(0)` toggle-off behavior (configurable; in replays "back to player" is less meaningful — consider cycling or staying; decide in M5 with a quick in-game test).
- Works with whichever camera is active — `ac.focusCar` keeps the current camera mode (verified behavior in both reference apps).
- Mouse ergonomics for recording: add a setting to auto-hide the cursor after N seconds idle and a keybind to toggle tower visibility (so you can frame clean shots without the tower when needed).

### 6.7 Settings (`settings.lua`)

Persist via `ac.storage`/INI: window position & scale, rows shown, gap mode, name format, flash duration, debug overlay, opacity. Ship a broadcast-oriented default preset.

---

## 7. Banner hiding

1. **Primary (no code):** Content Manager → Settings → Custom Shaders Patch → GUI → "hide certain components" — disable the replay top overlay. Task: identify the exact INI key written (inspect `cfg/extension/` before/after toggling on the game PC) and ship it in `presets/` with a README so it's one copy-paste for any machine.
2. **Verify scope:** confirm the toggle kills the driver-name banner on camera/car switching but keeps any elements you want (e.g., the bottom timeline is reportedly not hidable — you keep using it for scrubbing, which is desirable while recording).
3. **Fallback (only if the CSP toggle proves insufficient):** (a) draw an opaque strip matching the video crop area over the banner zone from our app — ugly, last resort; or (b) transparent-texture override of the replay OSD textures in `content/gui` — invasive, avoid unless necessary.

---

## 8. Proposal B — `ac-replay-tower-recorder` (future replays)

Purpose: after the first race recorded with the recorder present, no offline step is needed.

- Tiny CSP Lua app active during **live sessions** (works on a spectator/client too — it only reads session state).
- Uses `ac.ReplayStream(layout)` (`references/csp-api/ac_gameplay_replaystream.lua:70`):
  - Budget: 256 B/frame/stream, 128 streams/session. Design a single stream: per car `{ lap u8, position u8, gapAheadMs u16, lastLapMs u32, lastLapColor u8 }` = 9 B × 28 cars = 252 B — fits. If the grid ever exceeds 28, shard into two streams (same layout per 16-car shard, distinct by array size → distinct stream entries; the API keys streams by layout checksum, so shard layouts must differ).
  - The recorder computes positions/gaps/lap-colors live during the race (it can — live timing APIs work for the session itself, and CMRT's reconstruction techniques cover online quirks) and writes the struct each frame; CSP interpolates on playback.
- Tower app playback priority: **ReplayStream data if present → sidecar if present → live-only fallback** (positions from live spline, no lap times).
- The recorder is deliberately minimal (no UI) so it can run on a race client permanently without side effects.

---

## 9. Milestones

| M | Deliverable | Verification |
|---|-------------|--------------|
| M1 | `acreplay.py` parses reference replay; unit tests vs known values (28 cars, frame count, lap monotonicity, spot lap times vs server JSON) | `pytest` green; CLI prints race summary |
| M2 | `spline.py` + `timeline.py`: ordering & interval gaps for the reference race; sanity tables (gaps plausible, no NaNs, leader gap 0) | Fixture tests + rendered CSV diff eyeball; known-winner check vs server results |
| M3 | `events.py` + `sidecar.py`: full `.tower.bin` + `.tower.json`; purple/green matches "so far in race" semantics on a handcrafted fixture | Fixture test: scripted lap sequence asserts color classes |
| M4 | Lua skeleton: detects replay mode, finds & loads sidecar, **sync engine with debug overlay** | In-game: debug index tracks playback through pause/slow-mo/scrub with <100 ms position error |
| M5 | Tower UI rendering full grid from synced frames; click-to-focus; focused-row highlight | In-game checklist: order correct vs replay HUD, gaps plausible, click each row focuses car with active camera preserved |
| M6 | Banner preset identified & documented; lap-cross flash; settings UI; name-format & gap-mode options | Fresh PC install following README only |
| M7 | Polish pass: interpolation smoothness, colors/fonts vs CMRT reference, performance (script.update budget <0.5 ms) | Record a full-race video; frame-by-frame review |
| M8 | Recorder app (Proposal B) + stream-first playback path | Record a short live session locally (AI race), replay it with no sidecar → tower fully functional |

Order note: M4's sync engine is the main technical risk — it's scheduled before UI polish so a fallback (e.g., manual frame-step keybinds for recording sessions) can be added if matching ever misbehaves on exotic content.

---

## 10. Risks & mitigations

| Risk | Impact | Mitigation |
|------|--------|------------|
| `recordingInterval` semantics misread (observed 30.0) | All times scale wrong | M1: validate against server JSON total race time & lap times; unit-test both hypotheses (ms vs s) — only one yields sane lap times |
| Mod track lacks/altered `fast_lane.ai` | Gap quality degrades | §5.6 fallback (live spline + speed estimate); warn in CLI output |
| Position matching confused (huge packs, pit teleports) | Sync jitter | Multi-car matching + hierarchical global search + hysteresis; debug overlay to diagnose; manual nudge keybinds as last resort |
| Driver-name mismatches (replay vs live session) | Rows map to wrong cars | Name-set intersection matching with normalization (case/whitespace/unicode), index-order fallback + warning |
| CMRT licensing/attribution for forked visuals | Legal/social | CMRT is distributed as a free HUD; keep attribution header, link original, reuse idioms/fonts only (verify font licenses — Archivo is OFL). If in doubt, restyle slightly while keeping layout language |
| CSP version differences (`ac.ReplayStream` availability, `sim.isReplayActive`) | App fails on user's CSP | Version-gate features (`ac.ReplayStream and ...`), document minimum CSP version in README, test on user's CSP build early (M4) |
| Replay format versions other than v16 | Parser breaks | Version table from C++ source; loud error listing supported versions; C++ parser as oracle |
| 28+ car grids (recorder stream budget) | Proposal B overflow | Sharded streams (§8); sidecar path unaffected |
| Replay recorded at different quality (interval ≠ 30 ms) | Frame math off | All timing derives from header `recordingInterval`, never hardcoded |

---

## 11. Testing & QA strategy

- **Headless (CI-able):** pytest suite for parser/timeline/events/sidecar with synthetic fixtures (scripted mini-races: known lap times, overtakes, lap-down cars, purple→green transitions) + the real reference replay as an integration fixture (assert invariants, not exact values).
- **In-game manual checklist** (docs/QA.md, run per release): replay detect, sidecar match, scrub forward/back, pause 60 s, slow-mo, fast-forward, click every row, camera modes (chase/TV/cockpit/heli), banner absence, flash animation, purple/green correctness on known laps from server results.
- **Recording dry run** (M7): capture one full race with OBS exactly as you would for YouTube; review at 0.25× for jitter, sync drift, color correctness.

---

## 12. Future considerations (explicitly out of scope now)

- Sector times / mini-sectors column (server JSON or spline segmentation enables it).
- Driver/team branding (logos, liveries-colored rows) — server JSON or CM car data.
- `acc-obs-plugin` (official CSP OBS plugin found during research) for richer streaming integration.
- Battle/relative tower modes, pit-stop tracking, penalty badges.
- Broadcast lower-third "now battling" graphic fed by the same sidecar (Proposal C territory).
