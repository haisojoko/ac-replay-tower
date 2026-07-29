--[[
  Offline smoke test for apps/lua/ReplayProbe/ReplayProbe.lua.

  Stubs just enough of the CSP Lua API to run the probe outside the game, then drives it
  through the whole interaction sequence twice: once with every field present ("full"),
  once with the fields we are unsure about removed ("degraded"). Car and sim state are
  backed by metatables that RAISE on unknown keys, the way FFI cdata does in CSP — so a
  missing guard fails here instead of on the gaming PC.

  Run: luajit tests/probe_mock.lua
]]

local failures = {}
local function check(cond, msg)
  if not cond then failures[#failures + 1] = msg end
end

--------------------------------------------------------------------------------
-- clock
--------------------------------------------------------------------------------

local clock = 0
os.preciseClock = function() return clock end

--------------------------------------------------------------------------------
-- value types
--------------------------------------------------------------------------------

function rgbm(r, g, b, a) return { r = r, g = g, b = b, mult = a } end
function vec2(x, y) return { x = x, y = y } end
local function vec3(x, y, z) return { x = x, y = y, z = z } end

--- Table that errors on unknown key access, like an FFI struct.
local function strict(t, name)
  return setmetatable({}, {
    __index = function(_, k)
      local v = rawget(t, k)
      if v == nil then error(('%s has no field %q'):format(name, tostring(k)), 2) end
      return v
    end,
    __newindex = function(_, k, v) rawset(t, k, v) end,
  })
end

--------------------------------------------------------------------------------
-- JSON
--------------------------------------------------------------------------------

JSON = {}

local function jsonEncode(v, out)
  local tv = type(v)
  if v == nil then out[#out + 1] = 'null'
  elseif tv == 'boolean' then out[#out + 1] = tostring(v)
  elseif tv == 'number' then
    if v ~= v or v == math.huge or v == -math.huge then out[#out + 1] = 'null'
    else out[#out + 1] = string.format('%.10g', v) end
  elseif tv == 'string' then out[#out + 1] = '"' .. v:gsub('[%c"\\]', '?') .. '"'
  elseif tv == 'table' then
    local n = #v
    local isArray = n > 0
    if isArray then
      out[#out + 1] = '['
      for i = 1, n do
        if i > 1 then out[#out + 1] = ',' end
        jsonEncode(v[i], out)
      end
      out[#out + 1] = ']'
    else
      local keys = {}
      for k in pairs(v) do keys[#keys + 1] = k end
      table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
      out[#out + 1] = '{'
      for i, k in ipairs(keys) do
        if i > 1 then out[#out + 1] = ',' end
        out[#out + 1] = '"' .. tostring(k) .. '":'
        jsonEncode(v[k], out)
      end
      out[#out + 1] = '}'
    end
  else
    error('cannot encode ' .. tv)
  end
end

function JSON.stringify(data)
  local out = {}
  jsonEncode(data, out)
  return table.concat(out)
end

function JSON.parse(_)
  return { meta = { track = 'acu_barcelona-city' }, samples = { 1, 2, 3 }, laps = { 1, 2 } }
end

--------------------------------------------------------------------------------
-- io
--------------------------------------------------------------------------------

local savedFiles = {}
io.createDir = function() return true end
io.dirExists = function() return true end
io.save = function(path, data) savedFiles[path] = data; return true end
io.saveAsync = function(path, data, cb) savedFiles[path] = data; cb(nil); return true end
io.load = function() return string.rep('x', 1600000) end
io.scanDir = function() return { 'sample.tower.json' } end

--------------------------------------------------------------------------------
-- ac
--------------------------------------------------------------------------------

local scenarioDegraded = false
local simBack, cars

local CAR_COUNT = tonumber(os.getenv('CARS') or '28')

local function buildState()
  simBack = {
    carsCount = CAR_COUNT,
    connectedCars = CAR_COUNT,
    isReplayActive = true,
    isReplayOnlyMode = true,
    isLive = false,
    isPaused = false,
    isOnlineRace = false,
    replayFrames = 21610,
    replayCurrentFrame = 100,
    replayFrameMs = 30,
    replayPlaybackRate = 1,
    trackLengthM = 5033,
    leaderLapCount = 0,
    focusedCar = 0,
    closelyFocusedCar = 0,
    cameraMode = 3,
    driveableCameraMode = 0,
    carCameraIndex = 0,
    trackCamerasSet = 1,
  }
  if scenarioDegraded then
    -- the fields the plan is least sure about
    simBack.replayFrameMs = nil
    simBack.replayPlaybackRate = nil
    simBack.closelyFocusedCar = nil
    simBack.leaderLapCount = nil
  end
  cars = {}
  for i = 0, simBack.carsCount - 1 do
    local c = {
      position = vec3(340 + i * 3, 12, 500),
      splinePosition = 0.1 * i,
      speedKmh = 180,
      lapTimeMs = 0,
      lapCount = 0,
      previousLapTimeMs = 0,
      bestLapTimeMs = 0,
      racePosition = i + 1,
      currentSector = 0,
      drivenInRace = 0,
      sessionLapCount = 0,
      isActive = true,
      isConnected = true,
      isRetired = false,
      isInPitlane = false,
      isInPit = false,
      physicsAvailable = false,
    }
    if scenarioDegraded then
      c.previousLapTimeMs = nil
      c.bestLapTimeMs = nil
      c.racePosition = nil
      c.sessionLapCount = nil
      c.isInPit = nil
    end
    cars[i] = c
  end
end

ac = {
  FolderID = { ACDocuments = 1, Documents = 2, ScriptOrigin = 3 },
  CSPModuleID = { GUI = 'gui' },
  getSim = function() return strict(simBack, 'sim') end,
  -- Real CSP ac.getCar is a callable table (it also exposes ac.getCar.leaderboard), NOT a
  -- plain function. Model it as one so the harness rejects probe code that assumes a function.
  getCar = setmetatable({
    leaderboard = function(i)
      if cars[i] == nil then return nil end
      return strict(cars[i], 'car' .. i)
    end,
  }, {
    __call = function(_, i)
      if cars[i] == nil then return nil end
      return strict(cars[i], 'car' .. i)
    end,
  }),
  getDriverName = function(i)
    return ({ [0] = 'haisojoko', 'Jammy', 'Cheese', 'thriftywalnut' })[i] or ('driver' .. i)
  end,
  getCarID = function() return 'gt4_bmw_m4_g82' end,
  getPatchVersion = function() return '0.2.8' end,
  getPatchVersionCode = function() return 2651 end,
  getTrackID = function() return 'acu_barcelona-city' end,
  getTrackFullID = function() return 'acu_barcelona-city/normal' end,
  getFolder = function() return '/mock/Documents/Assetto Corsa' end,
  focusCar = function(i) simBack.focusedCar = i end,
  setCurrentCamera = function(m) simBack.cameraMode = m end,
  setClipboardText = function() return true end,
  INIConfig = {
    cspModule = function()
      return { get = function(_, _, _, default) return default end }
    end,
  },
}

--------------------------------------------------------------------------------
-- ui
--------------------------------------------------------------------------------

local clickQueue = {}
local drawCalls = 0

local function assertString(v, fn)
  check(type(v) == 'string', ('ui.%s got %s, expected string'):format(fn, type(v)))
end

ui = {
  text = function(t) assertString(t, 'text'); drawCalls = drawCalls + 1 end,
  textWrapped = function(t) assertString(t, 'textWrapped') end,
  textColored = function(t, c)
    assertString(t, 'textColored')
    check(type(c) == 'table', 'ui.textColored got a non-colour second argument')
  end,
  header = function(t) assertString(t, 'header') end,
  separator = function() end,
  sameLine = function() end,
  button = function(label) assertString(label, 'button'); return clickQueue[label] == true end,
  checkbox = function(label) assertString(label, 'checkbox'); return clickQueue[label] == true end,
  childWindow = function(id, size, content)
    assertString(id, 'childWindow')
    check(type(size) == 'table', 'ui.childWindow size must be vec2')
    check(type(content) == 'function', 'ui.childWindow needs a content function')
    content()
  end,
}

script = {}

--------------------------------------------------------------------------------
-- driver
--------------------------------------------------------------------------------

local function frame(dt, clicks)
  clock = clock + (dt or 0.05)
  clickQueue = clicks or {}
  local ok, err = pcall(script.update)
  check(ok, 'script.update error: ' .. tostring(err))
  ok, err = pcall(script.windowMain)
  check(ok, 'script.windowMain error: ' .. tostring(err))
end

local function advanceReplay(frames)
  if simBack.replayCurrentFrame ~= nil then
    simBack.replayCurrentFrame = simBack.replayCurrentFrame + frames
  end
  for i = 0, simBack.carsCount - 1 do
    local p = cars[i].position
    p.x = p.x + frames * 0.5
    cars[i].splinePosition = (cars[i].splinePosition + frames * 0.001) % 1
  end
end

local function runScenario(name, degraded)
  scenarioDegraded = degraded
  clock = 0
  buildState()
  package.loaded.ReplayProbe = nil
  script = {}
  local chunk = assert(loadfile('apps/lua/ReplayProbe/ReplayProbe.lua'))
  local ok, err = pcall(chunk)
  check(ok, name .. ': load error: ' .. tostring(err))
  if not ok then return end

  -- menu time before the replay starts: these samples must be discarded, otherwise
  -- every verdict is polluted by state from outside the replay
  simBack.isReplayActive = false
  for _ = 1, 3 do frame(1.1) end
  simBack.isReplayActive = true

  -- normal playback
  for _ = 1, 6 do
    advanceReplay(20)
    frame(1.1)
  end

  -- focus test, no camera restore
  frame(0.2, { ['Focus next car'] = true })
  frame(0.6)
  frame(0.2)

  -- focus test where the camera mode changes under us, with restore enabled
  frame(0.1, { ['re-apply camera mode after focus'] = true })
  frame(0.1, { ['Focus previous car'] = true })
  simBack.cameraMode = 6
  frame(0.6)
  frame(0.6)

  -- human observations
  frame(0.1, { ['Yes##bannerOnDriverChange'] = true })
  frame(0.1, { ['No##bannerOnCameraChange'] = true })
  frame(0.1, { ['Yes##replayOsdOnMouseMove'] = true })

  -- io tests
  frame(0.1, { ['Test timelines folder + JSON parse'] = true })
  frame(0.1, { ['Save log now'] = true })
  frame(0.1, { ['Copy summary to clipboard'] = true })

  -- scrub backwards
  if simBack.replayCurrentFrame ~= nil then simBack.replayCurrentFrame = 50 end
  frame(1.1)
  advanceReplay(10)
  frame(1.1)

  -- report
  local saved = savedFiles['/mock/Documents/Assetto Corsa/ReplayProbe/probe-log.json']
  check(saved ~= nil, name .. ': no log file written')
  if saved then
    check(saved:find('"summary"', 1, true) ~= nil, name .. ': log has no summary')
    check(saved:find('"bannerOnDriverChange"', 1, true) ~= nil, name .. ': observation missing from log')
    check(saved:find('"focusTests"', 1, true) ~= nil, name .. ': focus tests missing from log')
    check(saved:find('"reason":"replay became active"', 1, true) ~= nil,
      name .. ': pre-replay samples were not discarded')
    check(#saved < 2 * 1024 * 1024,
      ('%s: log is %.1f MB, too big to send back'):format(name, #saved / 1048576))
    print(('%-9s log %6.1f KB   frameAdvanced=%s wentBackwards=%s focusOK=%s'):format(
      name, #saved / 1024,
      tostring(saved:find('"advanced":true', 1, true) ~= nil),
      tostring(saved:find('"wentBackwards":true', 1, true) ~= nil),
      tostring(saved:find('"focusChanged":true', 1, true) ~= nil)))
    if os.getenv('VERBOSE') then
      print('  summary: ' .. (saved:match('"summary":(%b{})') or '?'))
      print('  env: ' .. (saved:match('"env":(%b{})') or '?'))
    end
  end
end

runScenario('full', false)
runScenario('degraded', true)

print(('draw calls: %d'):format(drawCalls))
if #failures == 0 then
  print('ALL CHECKS PASSED')
else
  print(('%d FAILURE(S):'):format(#failures))
  for _, f in ipairs(failures) do print('  - ' .. f) end
  os.exit(1)
end
