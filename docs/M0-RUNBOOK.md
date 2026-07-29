# M0 runbook — ReplayTower probe

One ~15 minute session in Assetto Corsa on the gaming PC. It answers every question the
tower's design rests on and writes a log file to send back. Nothing here changes your AC
install beyond adding one app folder and one setting.

If something in these steps doesn't match what you see, **do the rest anyway and note what
differed** — a partial log is still useful, and "the app didn't appear" is itself an answer.

## What it settles

| | Question | Why it matters |
|---|---|---|
| A | Does a Lua app run at all during replay playback? | Everything depends on this |
| B | Is the replay clock (`replayCurrentFrame` / `replayFrameMs`) live and scrub-aware? | The tower syncs on it. If it's dead we fall back to matching car positions, which is more fragile |
| C | Which per-car fields are alive in replay? | Confirms lap times must be precomputed rather than read live |
| D | Does clicking focus a car, and does the camera mode survive? | Requirement 2 |
| E | Does the banner still appear with the CSP setting on? | Requirement 3 |
| F | Log writing, timelines folder scan, JSON parse cost at real size | Confirms how the tower will load its data |

## 1. Install

Copy the whole folder

```
apps/lua/ReplayProbe/
```

into your AC install so it lands at

```
...\steamapps\common\assettocorsa\apps\lua\ReplayProbe\
```

It must keep the `timelines\sample.tower.json` file inside it — that's the 1.5 MB benchmark
file for test F.

## 2. Settings to set first

**a. The banner setting** (this is what test E measures).
In Content Manager: Settings → Custom Shaders Patch → GUI, look for the option about hiding
the camera / driver status message that appears at the top of the screen when you press
F3/F5. Turn it **on**.

If you can't find it, set it by hand — open (creating it if missing)
`Documents\Assetto Corsa\cfg\extension\gui.ini` and add:

```ini
[HIDE]
HIDE_DRIVER_STATUS_MESSAGE=1
```

The probe reads this value back and records it, so we'll know which state you tested in.

**b. Make sure apps aren't auto-hidden in replays.**
Search Content Manager's settings for "replay" and make sure any "hide apps in replays" /
"auto-hide apps" option is **off**. Otherwise the probe window vanishes when the replay plays.

**c. Optional, for later milestones:** if CM/CSP has a "reload Lua apps on change" or Lua
developer-mode option, turn it on. Not needed for M0, but it makes M3/M4 much faster and
this is a good moment to confirm it works.

## 3. Run

1. Load **Season22Round3Race4** (the Barcelona-city one) from your replays.
2. Once it's playing, open the app sidebar and enable **ReplayTower Probe**.
3. Let it play for **at least 60 seconds** without touching anything. It samples once a
   second; the readings need a bit of history to judge "is this changing?".

Then work down the app window:

4. **Replay clock section** — check the frame number is climbing. Then drag the replay
   position bar **backwards** and confirm the "goes backwards when scrubbing" row flips to
   PASS. Also try pause and fast-forward.
5. **Camera section** — click **Focus next car** a few times. The app judges by itself
   whether focus changed and whether the camera mode survived.
   - Do this once in a track/TV camera (F3) and once in a chase or onboard camera, so we
     learn whether the answer depends on camera type.
   - Then tick **re-apply camera mode after focus** and click again — that tests the
     fallback we'd use if the camera doesn't survive on its own.
6. **Banner section** — three yes/no questions, answer each with the buttons:
   - Click "Focus next car" and watch the **top of the screen**: did a driver-name banner
     appear? (This is the one requirement 3 is really about.)
   - Press F1/F3/F5/F6 to change camera: banner?
   - Move the mouse: does AC's own replay control bar pop up over the picture?
7. **File I/O section** — click **Test timelines folder + JSON parse**. This measures how
   long a real-sized timeline takes to load. Then click **Save log now**.

## 4. Send back

The log auto-saves every 10 seconds to:

```
Documents\Assetto Corsa\ReplayProbe\probe-log.json
```

Send that file back (drop it in the repo and push, or attach it). If it's easier, the
**Copy summary to clipboard** button puts everything except the raw snapshots on the
clipboard — small enough to paste into a message, and it contains all the verdicts.

## 5. What a good result looks like

- Environment: `isReplayActive true`, and "script.update() runs in replay" **PASS**.
- Replay clock: `replayFrames` around **21610**, `frameMs` **30**, frame advancing **PASS**,
  goes backwards on scrub **PASS**. This is the important one.
- Per-car: position and splinePosition **PASS**; the timing rows (lapCount, previousLapTimeMs,
  bestLapTimeMs, racePosition) **FAIL**. Those FAILs are the *expected* result — they confirm
  why lap times get precomputed instead of read live. If any of them unexpectedly PASS, that's
  interesting and worth knowing, not a problem.
- Camera: focus changed **PASS**, camera mode survived **PASS**.
- Banner: "no banner on driver change" is the outcome we want. If a banner still appears,
  we'll try `HIDE_SYSTEM_MESSAGES=1` in the same `[HIDE]` section next.
- File I/O: parse of the 1.5 MB sample well under a second.

Anything red that isn't in the "expected FAIL" list above changes the plan — which is exactly
what this session is for.
