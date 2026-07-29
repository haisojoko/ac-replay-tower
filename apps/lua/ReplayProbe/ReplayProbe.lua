--[[
  ReplayTower — M0 probe.

  Answers, in one replay session, every CSP behaviour docs/PLAN.md depends on, and writes
  a machine-readable log to send back:

    A  does a Lua app run at all in replay-only mode
    B  is the replay clock live and scrub-aware (the tower's whole sync design)
    C  which per-car fields are populated in replay (positions vs timing)
    D  does ac.focusCar work, and does the camera mode survive it
    E  does the banner appear on driver/camera change with the CSP hide setting on (human)
    F  file I/O: log writing, timelines folder scan, JSON parse cost at real size

  Every field read goes through a guarded accessor. The probe has to survive the exact
  API gaps it is testing for — a crash here would tell us nothing.
]]

local PROBE_VERSION = '1.0.0'

local SNAPSHOT_INTERVAL = 1.0     -- seconds between samples
local CAR_DETAIL_INTERVAL = 10.0  -- seconds between full per-car dumps
local AUTOSAVE_INTERVAL = 10.0    -- seconds between automatic log writes
local MAX_SNAPSHOTS = 900         -- sim-level rows: ~15 min at 1 Hz, a few hundred KB
local MAX_CAR_SNAPSHOTS = 40      -- full per-car dumps are ~12 KB each with 28 cars
local FOCUS_SETTLE = 0.4          -- seconds to wait before reading post-focusCar state

local GREEN = rgbm(0.45, 0.95, 0.5, 1)
local RED = rgbm(1, 0.45, 0.45, 1)
local AMBER = rgbm(1, 0.82, 0.35, 1)
local GREY = rgbm(0.65, 0.65, 0.65, 1)
local WHITE = rgbm(1, 1, 1, 1)

local sim = ac.getSim()

--------------------------------------------------------------------------------
-- guarded access
--------------------------------------------------------------------------------

local MISSING = '<unavailable>'

--- Reads obj[key] without ever throwing. Returns MISSING if the field does not exist.
local function field(obj, key)
  if obj == nil then return MISSING end
  local ok, v = pcall(function() return obj[key] end)
  if not ok then return MISSING end
  if v == nil then return '<nil>' end
  return v
end

local function call(fn, ...)
  if type(fn) ~= 'function' then return MISSING end
  local ok, v = pcall(fn, ...)
  if not ok then return MISSING end
  if v == nil then return '<nil>' end
  return v
end

local function isNum(v) return type(v) == 'number' end

local function num(v, digits)
  if type(v) ~= 'number' then return v end
  if v ~= v then return 'NaN' end
  if v == math.huge then return 'Inf' end
  if v == -math.huge then return '-Inf' end
  local m = 10 ^ (digits or 3)
  return math.floor(v * m + 0.5) / m
end

local function str(v)
  if v == nil then return '<nil>' end
  if type(v) == 'boolean' then return v and 'true' or 'false' end
  return tostring(v)
end

--------------------------------------------------------------------------------
-- log
--------------------------------------------------------------------------------

local log = {
  probeVersion = PROBE_VERSION,
  startedAt = call(os.date, '%Y-%m-%d %H:%M:%S'),
  env = {},
  observations = {},
  focusTests = {},
  ioTests = {},
  snapshots = {},      -- sim-level, 1 Hz
  carSnapshots = {},   -- full per-car detail, every CAR_DETAIL_INTERVAL
  resets = {},         -- stats cleared when a replay starts, so verdicts describe one replay
}

local stats = { cars = {} }
--- Set when a verdict first flips, so the finding is written out immediately rather than
--- waiting for the next autosave — the session may end seconds later.
local pendingImportantSave = false
local snapshotSources = { update = 0, window = 0 }
local latest = nil
local envCaptured = false

local CAR_NUM_FIELDS = {
  'splinePosition', 'speedKmh', 'lapCount', 'lapTimeMs', 'previousLapTimeMs',
  'bestLapTimeMs', 'racePosition', 'currentSector', 'drivenInRace', 'sessionLapCount',
}
local CAR_BOOL_FIELDS = {
  'isActive', 'isConnected', 'isRetired', 'isInPitlane', 'isInPit', 'physicsAvailable',
}
-- Fields whose min/max across the session decide "is this live in replay?"
local TRACKED = {
  'splinePosition', 'lapCount', 'lapTimeMs', 'previousLapTimeMs',
  'bestLapTimeMs', 'racePosition', 'drivenInRace',
}

--------------------------------------------------------------------------------
-- capture
--------------------------------------------------------------------------------

local function readHideBannerSetting()
  local ok, v = pcall(function()
    return ac.INIConfig.cspModule(ac.CSPModuleID.GUI):get('HIDE', 'HIDE_DRIVER_STATUS_MESSAGE', 0)
  end)
  if not ok then return MISSING end
  return v
end

local function captureEnv()
  local drivers = {}
  local n = field(sim, 'carsCount')
  if isNum(n) then
    for i = 0, math.min(n, 64) - 1 do
      drivers[#drivers + 1] = {
        i = i,
        driver = call(ac.getDriverName, i),
        car = call(ac.getCarID, i),
      }
    end
  end
  log.env = {
    cspVersion = call(ac.getPatchVersion),
    cspVersionCode = call(ac.getPatchVersionCode),
    track = call(ac.getTrackID),
    trackFull = call(ac.getTrackFullID, '/'),
    carsCount = n,
    connectedCars = field(sim, 'connectedCars'),
    isReplayActive = field(sim, 'isReplayActive'),
    isReplayOnlyMode = field(sim, 'isReplayOnlyMode'),
    isLive = field(sim, 'isLive'),
    isOnlineRace = field(sim, 'isOnlineRace'),
    replayFrames = field(sim, 'replayFrames'),
    replayFrameMs = num(field(sim, 'replayFrameMs'), 4),
    trackLengthM = num(field(sim, 'trackLengthM'), 2),
    leaderLapCount = field(sim, 'leaderLapCount'),
    hideDriverStatusMessage = readHideBannerSetting(),
    drivers = drivers,
  }
end

local function captureCar(i)
  -- ac.getCar is a callable table (it also carries ac.getCar.leaderboard), so type() reports
  -- it as 'table'/'cdata', never 'function'. It must be invoked directly rather than through
  -- call(), whose type(fn) == 'function' guard would reject it and mark every car
  -- <unavailable> without ever reading the engine.
  local ok, car = pcall(ac.getCar, i)
  if not ok then return { i = i, err = 'getCar error: ' .. tostring(car) } end
  if type(car) ~= 'cdata' and type(car) ~= 'table' then
    return { i = i, err = str(car) }
  end
  local out = { i = i }
  local p = field(car, 'position')
  if type(p) == 'cdata' or type(p) == 'table' then
    out.pos = { num(field(p, 'x'), 2), num(field(p, 'y'), 2), num(field(p, 'z'), 2) }
  else
    out.pos = p
  end
  for _, k in ipairs(CAR_NUM_FIELDS) do out[k] = num(field(car, k), 4) end
  for _, k in ipairs(CAR_BOOL_FIELDS) do out[k] = field(car, k) end
  return out
end

local function updateStats(s)
  if isNum(s.frame) then
    if stats.frameMin == nil or s.frame < stats.frameMin then stats.frameMin = s.frame end
    if stats.frameMax == nil or s.frame > stats.frameMax then stats.frameMax = s.frame end
    if stats.lastFrame ~= nil then
      if s.frame > stats.lastFrame and not stats.frameAdvanced then
        stats.frameAdvanced, pendingImportantSave = true, true
      elseif s.frame < stats.lastFrame and not stats.frameWentBackwards then
        stats.frameWentBackwards, pendingImportantSave = true, true
      end
    end
    stats.lastFrame = s.frame
  end
  if isNum(s.focusedCar) then
    stats.focusSeen = stats.focusSeen or {}
    stats.focusSeen[s.focusedCar] = true
  end
  for _, c in ipairs(s.cars) do
    local st = stats.cars[c.i]
    if st == nil then st = { posDelta = 0 }; stats.cars[c.i] = st end
    if type(c.pos) == 'table' and isNum(c.pos[1]) and isNum(c.pos[2]) and isNum(c.pos[3]) then
      st.posValid = true
      if st.firstPos == nil then st.firstPos = c.pos end
      local dx = c.pos[1] - st.firstPos[1]
      local dy = c.pos[2] - st.firstPos[2]
      local dz = c.pos[3] - st.firstPos[3]
      local d = math.sqrt(dx * dx + dy * dy + dz * dz)
      if d > st.posDelta then st.posDelta = d end
    end
    for _, k in ipairs(TRACKED) do
      local v = c[k]
      if isNum(v) then
        st[k] = st[k] or { min = v, max = v }
        if v < st[k].min then st[k].min = v end
        if v > st[k].max then st[k].max = v end
      end
    end
  end
end

--- Menu time before the replay starts would poison every verdict, so the aggregates are
--- cleared when a replay begins (or when a different replay is loaded).
local lastReplayActive = nil
local lastReplayFrames = nil

local function maybeResetForNewReplay()
  local active = field(sim, 'isReplayActive')
  local frames = field(sim, 'replayFrames')
  local entered = active == true and lastReplayActive ~= true
  local changed = isNum(frames) and isNum(lastReplayFrames) and frames ~= lastReplayFrames
  lastReplayActive, lastReplayFrames = active, frames
  if not (entered or changed) then return end
  log.resets[#log.resets + 1] = {
    at = call(os.date, '%H:%M:%S'),
    reason = entered and 'replay became active' or 'replay changed',
    discardedSnapshots = #log.snapshots,
    replayFrames = frames,
  }
  stats = { cars = {} }
  log.snapshots = {}
  log.carSnapshots = {}
  envCaptured = false
end

local lastCarDetailAt = -1e9

local function takeSnapshot(source)
  snapshotSources[source] = (snapshotSources[source] or 0) + 1
  maybeResetForNewReplay()
  if not envCaptured then
    captureEnv()
    envCaptured = true
  end
  local s = {
    t = num(os.preciseClock(), 2),
    src = source,
    frame = field(sim, 'replayCurrentFrame'),
    frames = field(sim, 'replayFrames'),
    frameMs = num(field(sim, 'replayFrameMs'), 4),
    rate = num(field(sim, 'replayPlaybackRate'), 3),
    isReplayActive = field(sim, 'isReplayActive'),
    isPaused = field(sim, 'isPaused'),
    focusedCar = field(sim, 'focusedCar'),
    closelyFocusedCar = field(sim, 'closelyFocusedCar'),
    cameraMode = field(sim, 'cameraMode'),
    driveableCameraMode = field(sim, 'driveableCameraMode'),
    carCameraIndex = field(sim, 'carCameraIndex'),
    trackCamerasSet = field(sim, 'trackCamerasSet'),
    cars = {},
  }
  local n = field(sim, 'carsCount')
  if isNum(n) then
    for i = 0, math.min(n, 64) - 1 do
      s.cars[#s.cars + 1] = captureCar(i)
    end
  end
  updateStats(s)
  latest = s

  -- Store the per-car detail only occasionally: 28 cars is ~12 KB a dump.
  local now = os.preciseClock()
  if now - lastCarDetailAt >= CAR_DETAIL_INTERVAL then
    lastCarDetailAt = now
    if #log.carSnapshots < MAX_CAR_SNAPSHOTS then
      log.carSnapshots[#log.carSnapshots + 1] = s
    else
      log.carSnapshotsTruncated = true
    end
  end

  -- The frequent row is sim-level only, so the log stays a few hundred KB.
  local light = {}
  for k, v in pairs(s) do
    if k ~= 'cars' then light[k] = v end
  end
  if #log.snapshots < MAX_SNAPSHOTS then
    log.snapshots[#log.snapshots + 1] = light
  else
    log.snapshotsTruncated = true
  end
end

--- The part worth reading first: one verdict per open question.
local function summarise()
  local cars = {
    total = 0, positionValid = 0, moved = 0,
    splineValid = 0, splineChanged = 0,
    lapCountNonZero = 0, lapTimeNonZero = 0, prevLapNonZero = 0,
    bestLapNonZero = 0, racePositionNonZero = 0, drivenInRaceNonZero = 0,
  }
  for _, st in pairs(stats.cars) do
    cars.total = cars.total + 1
    if st.posValid then cars.positionValid = cars.positionValid + 1 end
    if st.posDelta > 1 then cars.moved = cars.moved + 1 end
    if st.splinePosition then
      cars.splineValid = cars.splineValid + 1
      if st.splinePosition.max - st.splinePosition.min > 0.0001 then
        cars.splineChanged = cars.splineChanged + 1
      end
    end
    if st.lapCount and st.lapCount.max > 0 then cars.lapCountNonZero = cars.lapCountNonZero + 1 end
    if st.lapTimeMs and st.lapTimeMs.max > 0 then cars.lapTimeNonZero = cars.lapTimeNonZero + 1 end
    if st.previousLapTimeMs and st.previousLapTimeMs.max > 0 then cars.prevLapNonZero = cars.prevLapNonZero + 1 end
    if st.bestLapTimeMs and st.bestLapTimeMs.max > 0 then cars.bestLapNonZero = cars.bestLapNonZero + 1 end
    if st.racePosition and st.racePosition.max > 0 then cars.racePositionNonZero = cars.racePositionNonZero + 1 end
    if st.drivenInRace and st.drivenInRace.max > 0 then cars.drivenInRaceNonZero = cars.drivenInRaceNonZero + 1 end
  end
  return {
    snapshots = #log.snapshots,
    carSnapshots = #log.carSnapshots,
    statsResets = #log.resets,
    snapshotSources = snapshotSources,
    scriptUpdateRuns = snapshotSources.update > 0,
    replayClock = {
      framesField = log.env.replayFrames,
      frameMsField = log.env.replayFrameMs,
      observedFrameMin = stats.frameMin,
      observedFrameMax = stats.frameMax,
      advanced = stats.frameAdvanced == true,
      wentBackwards = stats.frameWentBackwards == true,
    },
    cars = cars,
    focusTestCount = #log.focusTests,
    observationKeys = (function()
      local t = {}
      for k in pairs(log.observations) do t[#t + 1] = k end
      table.sort(t)
      return t
    end)(),
  }
end

--------------------------------------------------------------------------------
-- log file
--------------------------------------------------------------------------------

local logPath = nil
local saveState = { ok = nil, at = nil, bytes = 0, err = nil }

local function initPaths()
  local docs = call(ac.getFolder, ac.FolderID.ACDocuments)
  if type(docs) ~= 'string' then docs = call(ac.getFolder, ac.FolderID.Documents) end
  if type(docs) ~= 'string' then return end
  local dir = docs .. '/ReplayProbe'
  pcall(io.createDir, dir)
  logPath = dir .. '/probe-log.json'
end

local function saveLog(async)
  if logPath == nil then initPaths() end
  if logPath == nil then
    saveState.ok, saveState.err = false, 'could not resolve a writable folder'
    return
  end
  log.summary = summarise()
  log.savedAt = call(os.date, '%Y-%m-%d %H:%M:%S')
  local ok, data = pcall(JSON.stringify, log)
  if not ok or type(data) ~= 'string' then
    saveState.ok, saveState.err = false, 'stringify failed: ' .. str(data)
    return
  end
  saveState.bytes = #data
  saveState.at = os.preciseClock()
  if async and type(io.saveAsync) == 'function' then
    local pok = pcall(io.saveAsync, logPath, data, function (err)
      saveState.ok = err == nil
      saveState.err = err and ('io.saveAsync failed: ' .. str(err)) or nil
    end, true)
    if pok then return end
  end
  local pok, written = pcall(io.save, logPath, data, true)
  saveState.ok = pok and written ~= false
  saveState.err = saveState.ok and nil or ('io.save failed: ' .. str(written))
end

--- Small enough to paste into a chat message: everything except the raw snapshots.
local function copySummaryToClipboard()
  local compact = {
    probeVersion = PROBE_VERSION,
    startedAt = log.startedAt,
    env = log.env,
    summary = summarise(),
    observations = log.observations,
    focusTests = log.focusTests,
    ioTests = log.ioTests,
    latestSnapshot = latest,
  }
  local ok, data = pcall(JSON.stringify, compact)
  if ok and type(data) == 'string' then
    pcall(ac.setClipboardText, data)
    return #data
  end
  return nil
end

--------------------------------------------------------------------------------
-- tests
--------------------------------------------------------------------------------

local pendingFocus = nil
local lastFocusTest = nil
local restoreCamera = false

local function cameraState()
  return {
    focusedCar = field(sim, 'focusedCar'),
    cameraMode = field(sim, 'cameraMode'),
    driveableCameraMode = field(sim, 'driveableCameraMode'),
    carCameraIndex = field(sim, 'carCameraIndex'),
    trackCamerasSet = field(sim, 'trackCamerasSet'),
  }
end

local function startFocusTest(delta)
  local before = cameraState()
  local n = field(sim, 'carsCount')
  if not isNum(n) or n < 1 then n = 1 end
  local cur = isNum(before.focusedCar) and before.focusedCar or 0
  local target = (cur + delta) % n
  local ok, err = pcall(ac.focusCar, target)
  pendingFocus = {
    stage = 'settle',
    at = os.preciseClock(),
    before = before,
    target = target,
    callOk = ok,
    callErr = ok and nil or str(err),
  }
end

local function resolveFocusTest()
  if pendingFocus == nil then return end
  if os.preciseClock() - pendingFocus.at < FOCUS_SETTLE then return end

  if pendingFocus.stage == 'settle' then
    local after = cameraState()
    local t = {
      target = pendingFocus.target,
      callOk = pendingFocus.callOk,
      callErr = pendingFocus.callErr,
      before = pendingFocus.before,
      after = after,
      focusChanged = after.focusedCar == pendingFocus.target,
      cameraKept = after.cameraMode == pendingFocus.before.cameraMode,
      carCameraKept = after.carCameraIndex == pendingFocus.before.carCameraIndex,
    }
    pendingFocus.result = t
    if restoreCamera and not t.cameraKept and isNum(pendingFocus.before.cameraMode) then
      t.restoreAttempted = true
      pcall(ac.setCurrentCamera, pendingFocus.before.cameraMode)
      pendingFocus.stage = 'restored'
      pendingFocus.at = os.preciseClock()
      return
    end
    log.focusTests[#log.focusTests + 1] = t
    lastFocusTest = t
    pendingFocus = nil
    saveLog()
    return
  end

  local t = pendingFocus.result
  t.cameraAfterRestore = field(sim, 'cameraMode')
  t.restoreWorked = t.cameraAfterRestore == t.before.cameraMode
  log.focusTests[#log.focusTests + 1] = t
  lastFocusTest = t
  pendingFocus = nil
  saveLog()
end

local function observe(key, value)
  log.observations[key] = {
    value = value,
    at = call(os.date, '%H:%M:%S'),
    hideSettingAtTime = log.env.hideDriverStatusMessage,
    cameraMode = field(sim, 'cameraMode'),
    focusedCar = field(sim, 'focusedCar'),
  }
  saveLog()
end

local lastIOTest = nil

local function runIOTest()
  local res = {}
  local origin = call(ac.getFolder, ac.FolderID.ScriptOrigin)
  res.scriptOrigin = origin
  if type(origin) == 'string' then
    local dir = origin .. '/timelines'
    res.timelinesDir = dir
    res.dirExists = call(io.dirExists, dir)
    local ok, files = pcall(io.scanDir, dir, '*.json')
    res.scanOk = ok
    if ok and type(files) == 'table' then
      res.files = files
      if #files > 0 then
        local path = dir .. '/' .. files[1]
        res.file = files[1]
        local t0 = os.preciseClock()
        local lok, data = pcall(io.load, path)
        local t1 = os.preciseClock()
        res.loadOk = lok and type(data) == 'string'
        res.loadMs = num((t1 - t0) * 1000, 1)
        if res.loadOk then
          res.bytes = #data
          local t2 = os.preciseClock()
          local pok, parsed = pcall(JSON.parse, data)
          local t3 = os.preciseClock()
          res.parseOk = pok and type(parsed) == 'table'
          res.parseMs = num((t3 - t2) * 1000, 1)
          if res.parseOk then
            res.samples = type(parsed.samples) == 'table' and #parsed.samples or nil
            res.laps = type(parsed.laps) == 'table' and #parsed.laps or nil
            res.metaTrack = type(parsed.meta) == 'table' and parsed.meta.track or nil
          else
            res.parseErr = str(parsed)
          end
        end
      end
    else
      res.scanErr = str(files)
    end
  end
  log.ioTests[#log.ioTests + 1] = res
  lastIOTest = res
  saveLog()
end

--------------------------------------------------------------------------------
-- driver loop
--------------------------------------------------------------------------------

local lastSnapshotAt = -1e9
local lastAutosaveAt = 0

local function tick(source)
  local now = os.preciseClock()
  resolveFocusTest()
  if now - lastSnapshotAt >= SNAPSHOT_INTERVAL then
    lastSnapshotAt = now
    takeSnapshot(source)
    if pendingImportantSave then
      pendingImportantSave = false
      lastAutosaveAt = now
      saveLog(true)
    end
  end
  if now - lastAutosaveAt >= AUTOSAVE_INTERVAL then
    lastAutosaveAt = now
    saveLog(true)
  end
end

function script.update()
  tick('update')
end

--------------------------------------------------------------------------------
-- UI
--------------------------------------------------------------------------------

local function verdict(label, ok, detail)
  local mark, colour
  if ok == true then mark, colour = 'PASS', GREEN
  elseif ok == false then mark, colour = 'FAIL', RED
  else mark, colour = ' ?  ', AMBER end
  ui.textColored(mark .. '  ' .. label, colour)
  if detail ~= nil and detail ~= '' then
    ui.sameLine(0, 8)
    ui.textColored(detail, GREY)
  end
end

local function kv(label, value)
  ui.text(label .. ': ')
  ui.sameLine(0, 4)
  ui.textColored(str(value), WHITE)
end

local function yesNoRow(question, key)
  ui.textWrapped(question)
  local recorded = log.observations[key]
  if ui.button('Yes##' .. key, vec2(70, 0)) then observe(key, true) end
  ui.sameLine(0, 6)
  if ui.button('No##' .. key, vec2(70, 0)) then observe(key, false) end
  ui.sameLine(0, 10)
  if recorded == nil then
    ui.textColored('not answered', AMBER)
  else
    ui.textColored('recorded: ' .. (recorded.value and 'YES' or 'NO') .. ' at ' .. str(recorded.at), GREEN)
  end
end

local function drawEnv()
  ui.header('Environment')
  kv('CSP', str(log.env.cspVersion) .. '  (code ' .. str(log.env.cspVersionCode) .. ')')
  kv('Track', str(log.env.track))
  kv('Cars', str(log.env.carsCount))
  ui.text(string.format('isReplayActive %s | isReplayOnlyMode %s | isLive %s | isPaused %s',
    str(field(sim, 'isReplayActive')), str(field(sim, 'isReplayOnlyMode')),
    str(field(sim, 'isLive')), str(field(sim, 'isPaused'))))
  verdict('script.update() runs in replay', snapshotSources.update > 0,
    string.format('update %d / window %d snapshots', snapshotSources.update, snapshotSources.window))
end

local function drawReplayClock()
  ui.header('Replay clock  (the tower syncs on this)')
  local frame = field(sim, 'replayCurrentFrame')
  local frames = field(sim, 'replayFrames')
  local frameMs = field(sim, 'replayFrameMs')
  ui.text(string.format('frame %s / %s   frameMs %s   rate %s',
    str(frame), str(frames), str(num(frameMs, 3)), str(num(field(sim, 'replayPlaybackRate'), 2))))
  if isNum(frame) and isNum(frameMs) then
    ui.textColored(string.format('=> replay time %.2f s', frame * frameMs / 1000), WHITE)
  end
  verdict('replayFrames readable', isNum(frames), str(frames))
  verdict('replayFrameMs readable', isNum(frameMs), str(num(frameMs, 4)))
  verdict('frame advances during playback', stats.frameAdvanced == true,
    string.format('seen %s .. %s', str(stats.frameMin), str(stats.frameMax)))
  verdict('frame goes backwards when scrubbing', stats.frameWentBackwards == true,
    stats.frameWentBackwards and '' or 'drag the replay bar backwards to test')
end

local function drawCars()
  ui.header('Per-car data in replay')
  local sum = summarise().cars
  ui.text(string.format('%d cars sampled', sum.total))
  verdict('position valid', sum.positionValid > 0, string.format('%d cars, %d moved >1 m', sum.positionValid, sum.moved))
  verdict('splinePosition live', sum.splineChanged > 0, string.format('%d valid, %d changing', sum.splineValid, sum.splineChanged))
  ui.separator()
  ui.text('Timing fields (expected DEAD in replay — this is what precompute replaces):')
  verdict('lapCount > 0', sum.lapCountNonZero > 0, string.format('%d cars', sum.lapCountNonZero))
  verdict('lapTimeMs > 0', sum.lapTimeNonZero > 0, string.format('%d cars', sum.lapTimeNonZero))
  verdict('previousLapTimeMs > 0', sum.prevLapNonZero > 0, string.format('%d cars', sum.prevLapNonZero))
  verdict('bestLapTimeMs > 0', sum.bestLapNonZero > 0, string.format('%d cars', sum.bestLapNonZero))
  verdict('racePosition > 0', sum.racePositionNonZero > 0, string.format('%d cars', sum.racePositionNonZero))
  verdict('drivenInRace > 0', sum.drivenInRaceNonZero > 0, string.format('%d cars', sum.drivenInRaceNonZero))
  ui.textColored('(FAIL on the timing rows is the expected result and confirms the plan.)', GREY)

  ui.separator()
  ui.childWindow('cars', vec2(-0.1, 190), function ()
    if latest == nil then
      ui.text('no snapshot yet')
      return
    end
    for _, c in ipairs(latest.cars) do
      local name = call(ac.getDriverName, c.i)
      local pos = '-'
      if type(c.pos) == 'table' and isNum(c.pos[1]) then
        pos = string.format('%.0f,%.0f', c.pos[1], c.pos[3])
      end
      local line = string.format('%2d %-14s xz(%-12s) spl %-7s v %-6s lap %-3s last %-7s pos# %-3s',
        c.i, string.sub(str(name), 1, 14), pos, str(c.splinePosition), str(c.speedKmh),
        str(c.lapCount), str(c.previousLapTimeMs), str(c.racePosition))
      local st = stats.cars[c.i]
      ui.textColored(line, (st and st.posDelta > 1) and WHITE or GREY)
    end
  end)
end

local function drawCamera()
  ui.header('Camera focus  (requirement 2)')
  ui.text(string.format('focusedCar %s | cameraMode %s | drivable %s | carCam %s | trackCamSet %s',
    str(field(sim, 'focusedCar')), str(field(sim, 'cameraMode')),
    str(field(sim, 'driveableCameraMode')), str(field(sim, 'carCameraIndex')),
    str(field(sim, 'trackCamerasSet'))))
  ui.textColored('cameraMode: 0 cockpit, 1 car(F6), 2 chase, 3 track(replay), 4 helicopter, 5 F5, 6 free(F7)', GREY)
  if ui.button('Focus next car', vec2(130, 0)) then startFocusTest(1) end
  ui.sameLine(0, 6)
  if ui.button('Focus previous car', vec2(150, 0)) then startFocusTest(-1) end
  ui.sameLine(0, 10)
  if ui.checkbox('re-apply camera mode after focus', restoreCamera) then
    restoreCamera = not restoreCamera
  end
  if pendingFocus ~= nil then
    ui.textColored('testing...', AMBER)
  elseif lastFocusTest ~= nil then
    local t = lastFocusTest
    verdict('ac.focusCar did not error', t.callOk == true, str(t.callErr))
    verdict('focus actually changed', t.focusChanged == true,
      string.format('target %s, focusedCar %s -> %s', str(t.target), str(t.before.focusedCar), str(t.after.focusedCar)))
    verdict('camera mode survived', t.cameraKept == true,
      string.format('%s -> %s', str(t.before.cameraMode), str(t.after.cameraMode)))
    if t.restoreAttempted then
      verdict('setCurrentCamera restored it', t.restoreWorked == true, str(t.cameraAfterRestore))
    end
  else
    ui.textColored('no focus test run yet', AMBER)
  end
end

local function drawBanner()
  ui.header('Banner  (requirement 3)')
  kv('CSP gui.ini HIDE / HIDE_DRIVER_STATUS_MESSAGE', log.env.hideDriverStatusMessage)
  ui.textColored('Set it in Content Manager > Settings > Custom Shaders Patch > GUI, then restart the replay.', GREY)
  ui.separator()
  yesNoRow('1. With the setting ON, click "Focus next car" above. Did a driver-name banner appear at the top of the screen?',
    'bannerOnDriverChange')
  ui.separator()
  yesNoRow('2. Now press F1/F3/F5/F6 to change camera. Did a banner appear at the top?',
    'bannerOnCameraChange')
  ui.separator()
  yesNoRow('3. Move the mouse. Does AC\'s replay control bar pop up over the picture?',
    'replayOsdOnMouseMove')
end

local function drawIO()
  ui.header('File I/O  (log + timeline loading)')
  if logPath == nil then initPaths() end
  ui.textWrapped('log file: ' .. str(logPath))
  if saveState.ok == true then
    ui.textColored(string.format('saved OK, %.0f KB', saveState.bytes / 1024), GREEN)
  elseif saveState.ok == false then
    ui.textColored('SAVE FAILED: ' .. str(saveState.err), RED)
  else
    ui.textColored('not saved yet', AMBER)
  end
  if ui.button('Save log now', vec2(120, 0)) then saveLog() end
  ui.sameLine(0, 6)
  if ui.button('Copy summary to clipboard', vec2(200, 0)) then copySummaryToClipboard() end
  ui.separator()
  if ui.button('Test timelines folder + JSON parse', vec2(260, 0)) then runIOTest() end
  if lastIOTest ~= nil then
    local r = lastIOTest
    verdict('timelines folder found', r.dirExists == true, str(r.timelinesDir))
    verdict('io.scanDir works', r.scanOk == true,
      (type(r.files) == 'table' and (#r.files .. ' json file(s)') or str(r.scanErr)))
    if r.file ~= nil then
      verdict('io.load works', r.loadOk == true,
        string.format('%s, %.2f MB in %s ms', str(r.file), (r.bytes or 0) / 1048576, str(r.loadMs)))
      verdict('JSON.parse works', r.parseOk == true,
        string.format('%s ms, %s samples, %s laps, track %s',
          str(r.parseMs), str(r.samples), str(r.laps), str(r.metaTrack)))
    end
  end
end

function script.windowMain()
  tick('window')

  ui.textColored('ReplayTower probe v' .. PROBE_VERSION, WHITE)
  ui.sameLine(0, 10)
  ui.textColored(string.format('%d snapshots', #log.snapshots), GREY)
  ui.separator()

  drawEnv()
  ui.separator()
  drawReplayClock()
  ui.separator()
  drawCars()
  ui.separator()
  drawCamera()
  ui.separator()
  drawBanner()
  ui.separator()
  drawIO()
end
