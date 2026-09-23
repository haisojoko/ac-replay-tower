--[[
  ReplayTower — broadcast position/delta tower for AC replays (M4: production look).

  Loads a precomputed <race>.tower.json (tools/), matches it to the running replay, and every
  frame maps the replay clock to a sample and draws it. State is a pure function of
  sim.replayCurrentFrame, so pause / scrub / rewind stay correct.

  M4 adds the production layer over the M3 core: a clean CMRT-inspired theme (Archivo via DWrite,
  flat rows, a 3px state rail), purple(fastest)/green(personal-best) crossing flash, a lock =
  broadcast-overlay mode, master scale, and a delta-refresh hold on the gap numbers.

  All CSP field reads are guarded (M0 idiom); tower drawing is wrapped in pcall so an API mismatch
  surfaces as a visible message rather than a blank window.
]]

local sim = ac.getSim()

--------------------------------------------------------------------------------
-- guarded access
--------------------------------------------------------------------------------

local function field(obj, key)
  if obj == nil then return nil end
  local ok, v = pcall(function() return obj[key] end)
  if not ok then return nil end
  return v
end

local function call(fn, ...)
  local ok, v = pcall(fn, ...)
  if not ok then return nil end
  return v
end

local function isNum(v) return type(v) == 'number' end

--------------------------------------------------------------------------------
-- theme (approved palette; hex -> rgbm)
--------------------------------------------------------------------------------

local function hex(r, g, b, a) return rgbm(r / 255, g / 255, b / 255, a or 1) end

-- Palette follows CMRT's broadcast look: translucent-black rows (read cleanly over footage),
-- Archivo, and bright accents — leader yellow, fastest-lap purple, personal-best green.
local C = {
  row      = rgbm(0, 0, 0, 0.58),
  rowAlt   = rgbm(0, 0, 0, 0.68),
  rowFocus = hex(12, 42, 56, 0.82),
  header   = rgbm(0, 0, 0, 0.85),
  posBox   = rgbm(1, 1, 1, 0.10),
  ink      = hex(255, 255, 255),
  ink2     = hex(209, 209, 209),
  ink3     = rgbm(1, 1, 1, 0.42),
  gold     = hex(255, 204, 49),
  cyan     = hex(74, 198, 245),
  purple   = hex(253, 56, 255),
  green    = hex(9, 207, 46),
  amber    = hex(255, 158, 61),
  red      = hex(237, 58, 39),
  dark     = rgbm(0, 0, 0, 1),
}

--------------------------------------------------------------------------------
-- settings
--------------------------------------------------------------------------------

local settings = ac.storage({
  gapLeader = false,   -- gap column shows gap-to-leader instead of interval
  scale = 1.0,         -- master scale
  refreshMs = 500,     -- delta-refresh hold for the gap numbers
  maxRows = 24,        -- max rows shown (24 = a full AC grid; renamed from `rows`, whose stored
                       -- value capped existing installs at 16 and hid the back of a big field)
  locked = false,      -- broadcast-overlay lock
})

local FLASH_MS = 2500  -- crossing flash: single colored appearance, this long

--------------------------------------------------------------------------------
-- font (Archivo if present, else a graceful fallback chain; never fatal)
--------------------------------------------------------------------------------

local FONT = nil
local function loadFont()
  -- Only reference the app-dir font collection when TTFs are actually present — an empty
  -- collection throws ("Failed to create custom collection"). Otherwise use a system font,
  -- which needs no custom collection and can't fail that way.
  local list = {}
  local origin = call(ac.getFolder, ac.FolderID.ScriptOrigin)
  if type(origin) == 'string' then
    local ttf = call(io.scanDir, origin .. '/fonts', '*.ttf')
    if type(ttf) == 'table' and #ttf > 0 then                                     -- bundled Archivo
      list[#list + 1] = function() return ui.DWriteFont('Archivo SemiExpanded:/fonts;Weight=Bold') end
      list[#list + 1] = function() return ui.DWriteFont('Archivo:/fonts;Weight=Bold') end
    end
  end
  list[#list + 1] = function() return ui.DWriteFont('Bahnschrift;Weight=SemiBold') end
  list[#list + 1] = function() return ui.DWriteFont('Bahnschrift') end
  list[#list + 1] = function() return ui.DWriteFont('Segoe UI;Weight=SemiBold') end
  list[#list + 1] = function() return ui.DWriteFont('Segoe UI') end             -- always present
  for _, make in ipairs(list) do
    local ok, f = pcall(make)
    if ok and f ~= nil then return f end
  end
  return nil
end

--------------------------------------------------------------------------------
-- timeline state
--------------------------------------------------------------------------------

local FRAME_TOL = 4
local FP_TOL_M = 5.0
local FP_FRAME_TOL = 1
local ROSTER_MIN = 0.7         -- a timeline needs this fraction of its drivers in the live roster;
                               -- a driver who retired/left early may not surface a name in playback,
                               -- and frameCount (±FRAME_TOL) already nearly-uniquely IDs the replay

local discovered = nil
local active = nil
local status = 'init'          -- init | ok | none | ambiguous | mismatch | notreplay
local statusDetail = nil
local candidates = {}
local lockApplied = nil        -- last locked-state we pushed to the window

--------------------------------------------------------------------------------
-- loading + indexing
--------------------------------------------------------------------------------

local function timelinesDir()
  local origin = call(ac.getFolder, ac.FolderID.ScriptOrigin)
  if type(origin) ~= 'string' then return nil end
  return origin .. '/timelines'
end

local function peek(dir, file)
  local data = call(io.load, dir .. '/' .. file)
  if type(data) ~= 'string' then return nil end
  local parsed = call(JSON.parse, data)
  if type(parsed) ~= 'table' or type(parsed.meta) ~= 'table' then return nil end
  return { path = dir .. '/' .. file, file = file, meta = parsed.meta, parsed = parsed }
end

local function scan()
  discovered, candidates = {}, {}
  local dir = timelinesDir()
  if not dir or not call(io.dirExists, dir) then return end
  -- Prefer the lightweight index (built by tools/generate_timelines.py): one small parse to match
  -- against, instead of loading every full timeline — essential when hundreds are installed.
  local idxData = call(io.load, dir .. '/index.json')
  if type(idxData) == 'string' then
    local idx = call(JSON.parse, idxData)
    if type(idx) == 'table' and type(idx.timelines) == 'table' then
      for _, e in ipairs(idx.timelines) do
        if type(e) == 'table' and e.file then
          discovered[#discovered + 1] = { path = dir .. '/' .. e.file, file = e.file, meta = e }
        end
      end
      return
    end
  end
  -- Fallback (no index): parse each timeline's meta directly.
  local files = call(io.scanDir, dir, '*.json')
  if type(files) ~= 'table' then return end
  for _, f in ipairs(files) do
    if f ~= 'index.json' then
      local t = peek(dir, f)
      if t then discovered[#discovered + 1] = t end
    end
  end
end

--- Index a timeline for rendering: sample-time array, car info, and a per-car lap-flash list.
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
  local frameMs = parsed.meta.frameMs or 30
  local flash = {}
  for _, lp in ipairs(parsed.laps or {}) do
    local car = math.floor(lp.car)
    flash[car] = flash[car] or {}
    flash[car][#flash[car] + 1] = { t0 = lp.frame * frameMs, ms = lp.timeMs, pb = lp.pb, rb = lp.rb }
  end
  active = {
    path = entry.path, file = entry.file, meta = parsed.meta, samples = parsed.samples,
    times = times, states = parsed.states or {}, carInfo = carInfo, frameMs = frameMs,
    flash = flash, fingerprint = parsed.meta.fingerprint or {}, fpConfirmed = false, fpFailed = false,
  }
  status, statusDetail = 'ok', entry.file
end

--------------------------------------------------------------------------------
-- matching (unchanged from M3)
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

local function rosterFraction(meta, roster)
  local total, hit = 0, 0
  for _, c in ipairs(meta.cars or {}) do
    if c.raw then
      total = total + 1
      if roster[c.raw] ~= nil then hit = hit + 1 end
    end
  end
  if total == 0 then return 1 end
  return hit / total
end

local function match()
  if not field(sim, 'isReplayActive') then status = 'notreplay'; return end
  if discovered == nil then scan() end
  local liveTrack = call(ac.getTrackID)
  local liveFrames = field(sim, 'replayFrames')
  local roster = liveRoster()
  candidates = {}
  local closest = nil            -- best same-track near-miss, for a useful "no match" message
  for _, t in ipairs(discovered or {}) do
    local m = t.meta
    if m.track == liveTrack and isNum(liveFrames) and isNum(m.frameCount) then
      local dframe = math.abs(m.frameCount - liveFrames)
      local frac = rosterFraction(m, roster)
      if dframe <= FRAME_TOL and frac >= ROSTER_MIN then
        candidates[#candidates + 1] = t
      elseif closest == nil or dframe < closest.dframe then
        closest = { dframe = dframe, frac = frac }
      end
    end
  end
  if #candidates == 0 then
    local detail = 'no timeline matches this replay'
    if isNum(liveFrames) and closest then
      detail = string.format('closest on this track: frames off by %d, roster %d%% (need %d%%)',
        closest.dframe, math.floor(closest.frac * 100 + 0.5), math.floor(ROSTER_MIN * 100 + 0.5))
    elseif not isNum(liveFrames) then
      detail = 'replay frame count unavailable yet — press Re-check'
    end
    status, statusDetail = 'none', detail
  elseif #candidates == 1 then activate(candidates[1])
  else status, statusDetail = 'ambiguous', (#candidates .. ' timelines match — pick one') end
end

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
-- clock -> sample, gaps, flash
--------------------------------------------------------------------------------

local function sampleIndex(times, t)
  local lo, hi, ans = 1, #times, 1
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    if times[mid] <= t then ans = mid; lo = mid + 1 else hi = mid - 1 end
  end
  return ans
end

--- Gap value for each car at a delta-refresh-quantised replay time (numbers hold, order stays live).
local function gapSnapshot(timeMs)
  local q = math.max(1, settings.refreshMs)
  local gt = math.floor(timeMs / q) * q
  local rows = active.samples[sampleIndex(active.times, gt)]
  local by = {}
  if rows then
    for _, r in ipairs(rows[2]) do by[math.floor(r[1])] = r end
  end
  return by
end

--- If the clock is inside a car's crossing-flash window, return (lapMs, isRaceBest, isPersonalBest).
local function flashFor(car, timeMs)
  local list = active.flash[car]
  if not list then return nil end
  for _, f in ipairs(list) do
    if timeMs >= f.t0 and timeMs <= f.t0 + FLASH_MS then return f.ms, f.rb, f.pb end
  end
  return nil
end

local function fmtGap(v)
  if not isNum(v) or v == -1 then return '' end
  if v <= -1000 then return '+' .. (-1000 - v) .. ' L' end
  return string.format('+%.2f', v / 100)
end

local function fmtLap(ms)
  local m = math.floor(ms / 60000)
  local s = (ms % 60000) / 1000
  return string.format('%d:%06.3f', m, s)
end

--------------------------------------------------------------------------------
-- focus + lock
--------------------------------------------------------------------------------

local function focusOn(car)
  call(ac.focusCar, math.floor(car))   -- camera mode survives on its own (M0); nothing else touched
end

--- Broadcast lock. The window has no title bar, so ImGui drags it by its body — and the tower is
--- drawn with raw draw-calls, not interactive items, so the whole body is a drag handle. The freeze
--- is done in drawTower (lockCover): an invisible full-window item leaves no empty area to grab, so
--- the window can't be dragged. Here we just best-effort pin it (stays put across app-bar toggles).
local lockWin = nil

local function windowObj()
  if lockWin == nil then lockWin = call(ac.accessAppWindow, 'main') or false end
  return lockWin or nil
end

local function freezeTick()
  if lockApplied == settings.locked then return end
  lockApplied = settings.locked
  local win = windowObj()
  if win then pcall(function() win:setPinned(settings.locked) end) end
end

--------------------------------------------------------------------------------
-- rendering
--------------------------------------------------------------------------------

local function contentWidth()
  local w = call(ui.availableSpaceX)
  if isNum(w) and w > 40 then return w end
  return 330 * settings.scale
end

local function text(s, size, x, y, colour)
  ui.dwriteDrawText(s, size, vec2(x, y), colour)
end

-- Track ID -> display name. Strip a leading numeric mod prefix (00_) and known vendor codes
-- (acu_, ks_, ...) only — never the track's own name (e.g. charlotte_motor_speedway).
local VENDOR_PREFIX = { acu = true, ks = true, rt = true, rss = true, pyr = true, acf = true, tc = true }
local function cleanTrack(id)
  id = tostring(id or ''):gsub('^%d+_', '')
  local pre, rest = id:match('^(%a+)_(.+)$')
  if pre and VENDOR_PREFIX[pre:lower()] then id = rest end
  return (id:gsub('[-_]', ' ')):upper()
end

local function drawTower()
  local frame = field(sim, 'replayCurrentFrame')
  local frameMs = field(sim, 'replayFrameMs')
  if not (isNum(frame) and isNum(frameMs)) then ui.textColored('replay clock unavailable', C.red); return end
  verifyFingerprint(frame)
  if active.fpFailed then ui.textColored(statusDetail, C.red); return end

  local timeMs = frame * frameMs
  local rows = active.samples[sampleIndex(active.times, timeMs)]
  rows = rows and rows[2] or {}
  local gaps = gapSnapshot(timeMs)
  local focused = field(sim, 'focusedCar')

  local sc = settings.scale
  local fs = 15 * sc
  local rowH = math.floor(24 * sc + 0.5)
  local W = contentWidth()
  local mouse = ui.mouseLocalPos()
  local clicked = ui.mouseClicked(ui.MouseButton.Left)

  -- While locked, cover the window with an invisible item so ImGui can't drag-move it by the
  -- (item-less) body. Row clicks / right-click still work — they read the mouse globally.
  if settings.locked then
    local c0 = ui.getCursor()
    local h = call(ui.availableSpaceY)
    pcall(ui.invisibleButton, '##lockcover', vec2(W, (isNum(h) and h > 20) and h or 600))
    ui.setCursor(c0)
  end

  if FONT then ui.pushDWriteFont(FONT) end
  local hfs = fs * 0.86

  -- header: translucent black bar with a thin gold accent underline
  local o = ui.getCursor()
  local hx, hy = o.x, o.y
  local headH = math.floor(rowH * 1.35 + 0.5)
  ui.drawRectFilled(vec2(0, hy), vec2(W, hy + headH), C.header)
  ui.drawRectFilled(vec2(0, hy + headH - math.max(2, 2 * sc)), vec2(W, hy + headH), C.gold)
  local m = active.meta
  text(cleanTrack(m.track), hfs, hx + 8 * sc, hy + (headH - hfs) / 2, C.ink)
  local leadLap = rows[1] and rows[1][5] or 0
  local lapStr = m.timed and string.format('LAP %s', leadLap or '-')
    or string.format('LAP %s / %s', leadLap or '-', m.raceLaps or '-')
  local lw = call(ui.measureDWriteText, lapStr, hfs)
  text(lapStr, hfs, W - (lw and lw.x or 70) - 8 * sc, hy + (headH - hfs) / 2, C.gold)
  local y = hy + headH + 2 * sc

  -- rows
  local posX, posW = 5 * sc, 26 * sc
  local nameX = posX + posW + 9 * sc
  local shown = math.min(#rows, settings.maxRows)
  for rank = 1, shown do
    local row = rows[rank]
    local car = math.floor(row[1])
    local st = row[2]
    local info = active.carInfo[car]
    local name = info and info.name or ('#' .. car)
    local stateName = tostring(active.states[tostring(math.floor(st))] or '')
    local isFocused = isNum(focused) and focused == car
    local isLeader = rank == 1
    local ty = y + (rowH - fs) / 2 + sc

    -- row background (translucent black; focused tinted)
    local bg = (rank % 2 == 1) and C.row or C.rowAlt
    if isFocused then bg = C.rowFocus end
    ui.drawRectFilled(vec2(0, y), vec2(W, y + rowH), bg)

    -- position box: yellow for the leader, cyan for the on-camera car, dark otherwise
    local boxCol, numCol = C.posBox, C.ink
    if isLeader then boxCol, numCol = C.gold, C.dark
    elseif isFocused then boxCol, numCol = C.cyan, C.dark end
    ui.drawRectFilled(vec2(posX, y + 3 * sc), vec2(posX + posW, y + rowH - 3 * sc), boxCol)
    local numStr = tostring(rank)
    local nw = call(ui.measureDWriteText, numStr, fs)
    text(numStr, fs, posX + (posW - (nw and nw.x or 8)) / 2, ty, numCol)

    -- name
    local nameCol = C.ink
    if isFocused then nameCol = C.cyan elseif stateName == 'OUT' then nameCol = C.ink3 end
    text(name, fs, nameX, ty, nameCol)

    -- gap column: a crossing flash overrides the gap with the lap time
    local gapStr, gapCol
    local lapMs, rb, pb = flashFor(car, timeMs)
    if lapMs then
      gapStr, gapCol = fmtLap(lapMs), (rb and C.purple or (pb and C.green or C.ink))
    else
      local g = gaps[car]
      local glv = g and g[4] or -1
      if isNum(glv) and glv <= -1000 then
        -- genuinely lapped (progress-based, from the builder): laps-down to the leader, then the
        -- time interval to the car directly ahead. "+1 L  +3.45" = a lap down, 3.45s off the car ahead.
        local ivStr = fmtGap(g and g[3] or -1)
        gapStr = '+' .. (-1000 - glv) .. ' L' .. (ivStr ~= '' and ('  ' .. ivStr) or '')
        gapCol = C.ink3
      else
        local v = g and (settings.gapLeader and g[4] or g[3]) or -1
        if isLeader and not (g and v ~= -1) then gapStr, gapCol = '', C.ink3
        else gapStr, gapCol = fmtGap(v), C.ink2 end
      end
      if stateName == 'PIT' then gapStr, gapCol = 'PIT', C.amber
      elseif stateName == 'OUT' then gapStr, gapCol = 'OUT', C.red end
    end
    local gw = call(ui.measureDWriteText, gapStr, fs)
    text(gapStr, fs, W - (gw and gw.x or 50) - 10 * sc, ty, gapCol)

    if clicked and mouse.x >= 0 and mouse.x <= W and mouse.y >= y and mouse.y < y + rowH then
      focusOn(car)
    end
    y = y + rowH
  end

  if FONT then ui.popDWriteFont() end
  ui.setCursor(vec2(hx, y + 2))   -- leave the layout cursor below the tower
end

--------------------------------------------------------------------------------
-- non-tower states + controls
--------------------------------------------------------------------------------

local function drawPicker()
  ui.textColored('Pick the matching timeline:', C.amber)
  for _, t in ipairs(candidates) do
    if ui.button(t.file .. '##pick', vec2(-0.1, 0)) then activate(t) end
  end
  if ui.button('Rescan timelines/') then discovered = nil; match() end
end

local function drawNoTimeline(msg)
  ui.textColored(msg or 'No timeline loaded.', C.red)
  ui.textWrapped("Drop a <race>.tower.json into the app's timelines/ folder, then rescan.")
  if ui.button('Rescan timelines/') then discovered = nil; match() end
end

local function drawControls()
  if ui.checkbox('gap: to leader', settings.gapLeader) then settings.gapLeader = not settings.gapLeader end
  ui.sameLine(0, 12)
  if ui.checkbox('lock (broadcast)', settings.locked) then settings.locked = not settings.locked end
  -- scale
  ui.text(string.format('scale %.2f', settings.scale))
  ui.sameLine(0, 6)
  if ui.button('-##s') then settings.scale = math.max(0.8, settings.scale - 0.1) end
  ui.sameLine(0, 4)
  if ui.button('+##s') then settings.scale = math.min(2.0, settings.scale + 0.1) end
  ui.sameLine(0, 14)
  -- delta refresh
  ui.text(string.format('delta %.1fs', settings.refreshMs / 1000))
  ui.sameLine(0, 6)
  if ui.button('-##d') then settings.refreshMs = math.max(200, settings.refreshMs - 200) end
  ui.sameLine(0, 4)
  if ui.button('+##d') then settings.refreshMs = math.min(2000, settings.refreshMs + 200) end
  ui.sameLine(0, 14)
  -- rows shown (a full grid can exceed the window; lower this for a top-N broadcast look)
  ui.text(string.format('rows %d', settings.maxRows))
  ui.sameLine(0, 6)
  if ui.button('-##r') then settings.maxRows = math.max(5, settings.maxRows - 1) end
  ui.sameLine(0, 4)
  if ui.button('+##r') then settings.maxRows = math.min(32, settings.maxRows + 1) end
  ui.sameLine(0, 14)
  ui.textColored('right-click: lock', C.ink3)
  ui.separator()
end

--------------------------------------------------------------------------------
-- entry point
--------------------------------------------------------------------------------

--- Is the mouse over the app window? Uses the proven ui.mouseLocalPos (negative/out-of-range when
--- the mouse is off the window). Fails safe to TRUE so the locked unlock button is never unreachable.
local function windowHovered()
  local m = call(ui.mouseLocalPos)
  if m and isNum(m.x) then
    return m.x >= 0 and m.x <= contentWidth() and m.y >= 0 and m.y <= 4000
  end
  return true
end

function script.windowMain()
  if FONT == nil then FONT = loadFont() or false end   -- once; false = tried and using default
  freezeTick()

  if status == 'init' then match() end
  if not field(sim, 'isReplayActive') then
    ui.textColored('Not in a replay. The tower renders during replay playback.', C.ink2)
    if ui.button('Re-check') then status = 'init' end
    return
  end
  if status == 'notreplay' then status = 'init'; match() end

  -- Right-click the window toggles the broadcast lock (CMRT-style) — no on-screen button to
  -- catch your mouse. Locked = clean overlay with no controls.
  if windowHovered() and call(ui.mouseClicked, ui.MouseButton.Right) then
    settings.locked = not settings.locked
  end
  if not settings.locked then drawControls() end

  if status == 'ok' and active then
    local ok, err = pcall(drawTower)
    if not ok then ui.textColored('render error: ' .. tostring(err), C.red) end
  elseif status == 'ambiguous' then drawPicker()
  else drawNoTimeline(statusDetail) end
end
