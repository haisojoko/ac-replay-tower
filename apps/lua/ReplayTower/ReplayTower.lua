--[[
  ReplayTower — broadcast position/delta tower for AC replays (M3 MVP).

  The app is a dumb renderer: it loads a precomputed <race>.tower.json (built offline by tools/)
  and every frame maps the replay clock to a sample and draws it. Because state is a pure
  function of sim.replayCurrentFrame, pause / scrub / rewind / fast-forward are correct for free.

  M3 scope: load + match a timeline (roster + track + length + position fingerprint), refuse a
  wrong/ambiguous one, render order/gaps synced to the clock, and click-a-row-to-focus keeping
  the camera mode. Crossing-flash purple/green, fonts and the full visual pass are M4.

  Every CSP field read goes through the same guarded accessors the M0 probe used, so a missing
  API degrades to a message instead of crashing.
]]

local sim = ac.getSim()

--------------------------------------------------------------------------------
-- guarded access (identical idiom to ReplayProbe)
--------------------------------------------------------------------------------

local MISSING = nil

local function field(obj, key)
  if obj == nil then return MISSING end
  local ok, v = pcall(function() return obj[key] end)
  if not ok then return MISSING end
  return v
end

local function call(fn, ...)
  -- ac.getCar is a callable table, not a plain function, so it must be invoked via pcall
  -- directly rather than type-checked (the bug M0 uncovered in the probe).
  local ok, v = pcall(fn, ...)
  if not ok then return MISSING end
  return v
end

local function isNum(v) return type(v) == 'number' end

--------------------------------------------------------------------------------
-- colours / settings
--------------------------------------------------------------------------------

local WHITE = rgbm(1, 1, 1, 1)
local DIM = rgbm(0.62, 0.68, 0.75, 1)
local LEAD = rgbm(1, 0.82, 0.25, 1)
local AMBER = rgbm(1, 0.82, 0.35, 1)
local RED = rgbm(1, 0.5, 0.5, 1)
local GREEN = rgbm(0.35, 0.85, 0.4, 1)

local settings = ac.storage({ gapLeader = false, rows = 16 })

--------------------------------------------------------------------------------
-- timeline state
--------------------------------------------------------------------------------

local FRAME_TOL = 4          -- replayFrames may differ from frameCount by a frame or two
local FP_TOL_M = 5.0         -- fingerprint world-position match tolerance
local FP_FRAME_TOL = 1       -- how close the playhead must be to a fingerprint frame to test it

local discovered = nil       -- list of { path, file, meta } found in timelines/
local scanErr = nil
local active = nil           -- selected + indexed timeline, or nil
local status = 'init'        -- 'init' | 'ok' | 'none' | 'ambiguous' | 'mismatch' | 'notreplay'
local statusDetail = nil
local candidates = {}        -- when ambiguous, the timelines to choose between

--------------------------------------------------------------------------------
-- loading + indexing
--------------------------------------------------------------------------------

local function timelinesDir()
  local origin = call(ac.getFolder, ac.FolderID.ScriptOrigin)
  if type(origin) ~= 'string' then return nil end
  return origin .. '/timelines'
end

--- Parse a file and keep both its meta (for matching) and the full parse (reused on activate,
--- so a selected timeline is parsed once, not twice). Returns { path, file, meta, parsed } or nil.
local function peek(dir, file)
  local data = call(io.load, dir .. '/' .. file)
  if type(data) ~= 'string' then return nil end
  local parsed = call(JSON.parse, data)
  if type(parsed) ~= 'table' or type(parsed.meta) ~= 'table' then return nil end
  return { path = dir .. '/' .. file, file = file, meta = parsed.meta, parsed = parsed }
end

local function scan()
  discovered, scanErr, candidates = {}, nil, {}
  local dir = timelinesDir()
  if not dir or not call(io.dirExists, dir) then
    scanErr = 'no timelines/ folder next to the app'
    return
  end
  local files = call(io.scanDir, dir, '*.json')
  if type(files) ~= 'table' then scanErr = 'could not scan timelines/'; return end
  for _, f in ipairs(files) do
    local t = peek(dir, f)
    if t then discovered[#discovered + 1] = t end
  end
end

--- Fully parse + index one timeline for rendering.
local function activate(entry)
  local parsed = entry.parsed
  if type(parsed) ~= 'table' then
    local data = call(io.load, entry.path)
    parsed = type(data) == 'string' and call(JSON.parse, data) or nil
  end
  if type(parsed) ~= 'table' or type(parsed.samples) ~= 'table' then
    status, statusDetail = 'mismatch', 'timeline failed to parse'
    return
  end
  local times = {}
  for i = 1, #parsed.samples do times[i] = parsed.samples[i][1] end
  local carInfo = {}
  for _, c in ipairs(parsed.meta.cars or {}) do carInfo[math.floor(c.slot)] = c end
  active = {
    path = entry.path, file = entry.file, meta = parsed.meta,
    samples = parsed.samples, times = times, states = parsed.states or {},
    carInfo = carInfo, fingerprint = parsed.meta.fingerprint or {},
    fpConfirmed = false, fpFailed = false,
  }
  status, statusDetail = 'ok', entry.file
end

--------------------------------------------------------------------------------
-- matching
--------------------------------------------------------------------------------

local function liveRoster()
  local roster, n = {}, field(sim, 'carsCount')
  if isNum(n) then
    for i = 0, n - 1 do
      local nm = call(ac.getDriverName, i)
      if type(nm) == 'string' and nm ~= '' then roster[nm] = i end
    end
  end
  return roster
end

local function rosterMatches(meta, roster)
  for _, c in ipairs(meta.cars or {}) do
    if c.raw and roster[c.raw] == nil then return false end
  end
  return true
end

local function match()
  if not field(sim, 'isReplayActive') then status = 'notreplay'; return end
  if discovered == nil then scan() end

  local liveTrack = call(ac.getTrackID)
  local liveFrames = field(sim, 'replayFrames')
  local roster = liveRoster()

  candidates = {}
  for _, t in ipairs(discovered or {}) do
    local m = t.meta
    local trackOk = (m.track == liveTrack)
    local framesOk = isNum(liveFrames) and isNum(m.frameCount)
        and math.abs(m.frameCount - liveFrames) <= FRAME_TOL
    if trackOk and framesOk and rosterMatches(m, roster) then
      candidates[#candidates + 1] = t
    end
  end

  if #candidates == 0 then
    status, statusDetail = 'none', 'no timeline matches this replay'
  elseif #candidates == 1 then
    activate(candidates[1])
  else
    status, statusDetail = 'ambiguous', (#candidates .. ' timelines match — pick one')
  end
end

--- Position fingerprint: as the playhead passes a fingerprint frame, confirm (or reject) the
--- selected timeline against the live car position. This is what makes "wrong timeline refused"
--- robust even when roster+track+length collide (the four same-night races).
local function verifyFingerprint(frame)
  if not active or active.fpConfirmed or active.fpFailed then return end
  for _, fp in ipairs(active.fingerprint) do
    if isNum(fp.frame) and math.abs(frame - fp.frame) <= FP_FRAME_TOL then
      local car = call(ac.getCar, math.floor(fp.car))
      local pos = car and field(car, 'position')
      if pos and isNum(field(pos, 'x')) and type(fp.pos) == 'table' then
        local dx, dy, dz = pos.x - fp.pos[1], pos.y - fp.pos[2], pos.z - fp.pos[3]
        local d = math.sqrt(dx * dx + dy * dy + dz * dz)
        if d <= FP_TOL_M then active.fpConfirmed = true
        else active.fpFailed = true; status, statusDetail = 'mismatch',
          string.format('fingerprint off by %.0f m — wrong timeline', d) end
        return
      end
    end
  end
end

--------------------------------------------------------------------------------
-- clock -> sample
--------------------------------------------------------------------------------

--- Last sample whose time <= t (binary search; no accumulated state, so scrubbing is exact).
local function sampleIndex(times, t)
  local lo, hi, ans = 1, #times, 1
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)   -- CSP is LuaJIT (5.1): no // operator
    if times[mid] <= t then ans = mid; lo = mid + 1 else hi = mid - 1 end
  end
  return ans
end

--------------------------------------------------------------------------------
-- focus + camera preserve
--------------------------------------------------------------------------------

--- Click-to-focus. M0 verified ac.focusCar keeps the current camera mode on its own (CMRT
--- relies on the same), so we deliberately do NOT touch ac.setCurrentCamera here: an extra
--- per-frame camera write was re-seating the camera on the mode's default car and fighting the
--- focus, which made the switch intermittent (and re-clicking just re-armed the fight).
local function focusOn(car)
  call(ac.focusCar, math.floor(car))
end

--------------------------------------------------------------------------------
-- rendering
--------------------------------------------------------------------------------

local function fmtGap(v)
  if not isNum(v) or v == -1 then return '' end
  if v <= -1000 then return '+' .. (-1000 - v) .. 'L' end
  return string.format('+%.2f', v / 100)
end

local function drawPicker()
  ui.textColored('Pick the matching timeline:', AMBER)
  for _, t in ipairs(candidates) do
    if ui.button(t.file .. '##pick', vec2(-0.1, 0)) then activate(t) end
  end
  ui.separator()
  if ui.button('Rescan timelines/') then discovered = nil; match() end
end

local function drawNoTimeline(msg)
  ui.textColored(msg or 'No timeline loaded.', RED)
  ui.textWrapped('Drop a <race>.tower.json into the app\'s timelines/ folder, then rescan.')
  if ui.button('Rescan timelines/') then discovered = nil; match() end
end

local function drawTower()
  local frame = field(sim, 'replayCurrentFrame')
  local frameMs = field(sim, 'replayFrameMs')
  if not (isNum(frame) and isNum(frameMs)) then
    ui.textColored('replay clock unavailable', RED); return
  end
  verifyFingerprint(frame)
  if active.fpFailed then drawNoTimeline(statusDetail); return end

  local timeMs = frame * frameMs
  local si = sampleIndex(active.times, timeMs)
  local rows = active.samples[si] and active.samples[si][2] or {}
  local focused = field(sim, 'focusedCar')

  -- header
  local leadLap = rows[1] and rows[1][5] or 0
  ui.text(string.format('Lap %s/%s', leadLap or '-', active.meta.raceLaps or '-'))
  ui.sameLine(0, 12)
  ui.textColored(string.format('%.1fs', timeMs / 1000), DIM)
  ui.sameLine(0, 12)
  if not active.fpConfirmed and #active.fingerprint > 0 then
    ui.textColored('(matching...)', AMBER)
  end
  ui.separator()

  -- Manual hit-test (CMRT's pattern for a live leaderboard). ui.selectable was dropping clicks
  -- in-race: its widget identity is derived from the label, which changes every frame as gaps
  -- tick, so a press and release landing on different frames didn't match. Detecting the click
  -- against each row's own screen bounds instead is immune to that — the row content is irrelevant.
  local shown = math.min(#rows, settings.rows)
  local mouse = ui.mouseLocalPos()
  local clicked = ui.mouseClicked(ui.MouseButton.Left)
  for rank = 1, shown do
    local row = rows[rank]
    local car = math.floor(row[1])
    local st, ga, gl, lap = row[2], row[3], row[4], row[5]
    local info = active.carInfo[car]
    local name = info and info.name or ('#' .. car)
    local gapv = settings.gapLeader and gl or ga
    local stateName = tostring(active.states[tostring(math.floor(st))] or '')
    local suffix = (stateName ~= '' and stateName ~= 'RACING') and ('  ' .. stateName) or ''
    local label = string.format('%2d  %-16s %8s%s', rank, name, fmtGap(gapv), suffix)
    local isFocused = isNum(focused) and focused == car

    local y0 = ui.getCursor().y
    ui.textColored(label, isFocused and LEAD or WHITE)
    local y1 = ui.getCursor().y
    if clicked and mouse.x >= 0 and mouse.y >= y0 and mouse.y < y1 then focusOn(car) end
  end
end

--------------------------------------------------------------------------------
-- entry point
--------------------------------------------------------------------------------

function script.windowMain()
  if status == 'init' then match() end
  if not field(sim, 'isReplayActive') then
    ui.textColored('Not in a replay. The tower renders during replay playback.', DIM)
    if ui.button('Re-check') then status = 'init' end
    return
  end
  if status == 'notreplay' then status = 'init'; match() end

  -- top controls
  if ui.checkbox('gap: to leader', settings.gapLeader) then settings.gapLeader = not settings.gapLeader end
  ui.separator()

  if status == 'ok' and active then drawTower()
  elseif status == 'ambiguous' then drawPicker()
  else drawNoTimeline(statusDetail) end
end
