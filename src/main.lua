-- MHGC DRS: CSP online script (entry point).
-- Delivered by the server in the welcome message's CSP extra options:
--   [SCRIPT_MHGC_DRS]
--   SCRIPT = 'https://.../mhgc_drs.lua'
--   REQUIRED = 0
-- Every function of the CSP API used here was checked against CSP 0.2.11's
-- extension/internal/lua-sdk/ac_online_script/lib.lua. Anything that may be missing is
-- called through `has()` so an older CSP falls back instead of crashing.

local VERSION = '0.2.0'

local Z = require('drs_zones')
local R = require('drs_rules')
local P = require('drs_policy')

-- ------------------------------------------------------------------ config
-- Keys in the [SCRIPT_...] section (lowerCamelCase as the CSP docs advise).
local cfg = ac.configValues({
  gapS = 1.0,             -- right when < gapS behind the car ahead at detection
  startAfterLaps = 2,     -- race: DRS enabled when the leader has completed this many laps
  lappedCounts = true,    -- a lapped car counts as the car ahead
  freeInPractice = true,
  freeInQuali = true,
  disabled = false,       -- organiser switch: DRS off for the whole event
  mode = 'block',         -- block | penalty | notify
  warnings = 1,           -- violations that only warn before penalties start
  penalty = 'slowdown',   -- slowdown | pits | blackflag | none
  penaltySeconds = 5,     -- slowdown: seconds of gas cut
  graceS = 0.3,
  lockPolarity = 'auto',  -- auto | true | false : value of physics.allowCarDRS() that blocks DRS
  zones = '',             -- override: 'det,start,end;det,start,end' (spline 0..1); empty = drs_zones.ini
  skipZones = '',         -- names to ignore, e.g. 'ZONE_0'
  hudY = 0.06,            -- HUD vertical position as share of screen height
  debug = false,          -- extra HUD lines and log
})

local function has(t, k) return t ~= nil and type(t[k]) == 'function' end
local function log(...) ac.log('[MHGC DRS] ' .. string.format(...)) end
local function warn(...) ac.warn('[MHGC DRS] ' .. string.format(...)) end

-- ------------------------------------------------------------------ zones
local function loadZones()
  local zones, warnings = {}, {}
  if cfg.zones ~= nil and cfg.zones ~= '' then
    local i = 0
    for part in tostring(cfg.zones):gmatch('[^;]+') do
      local d, s, e = part:match('^%s*([%d%.]+)%s*,%s*([%d%.]+)%s*,%s*([%d%.]+)%s*$')
      if d then
        local z = Z.zone(tonumber(d), tonumber(s), tonumber(e), 'CFG_' .. i)
        local problems = Z.check(z)
        if #problems == 0 then zones[#zones + 1] = z else warnings[#warnings + 1] = z.name .. ': ' .. problems[1] end
      else
        warnings[#warnings + 1] = 'bad zones entry: ' .. part
      end
      i = i + 1
    end
    return zones, warnings, 'config'
  end
  -- Rebuild the ini text from the parsed file so the pure parser does the checking.
  local ok, ini = pcall(ac.INIConfig.trackData, 'drs_zones.ini')
  if not ok or ini == nil then return {}, { 'drs_zones.ini not readable' }, 'none' end
  local lines = {}
  for idx = 0, 15 do
    local name = 'ZONE_' .. idx
    local d = ini:get(name, 'DETECTION', -1)
    if d >= 0 then
      lines[#lines + 1] = ('[%s]\nDETECTION=%s\nSTART=%s\nEND=%s'):format(
        name, tostring(d), tostring(ini:get(name, 'START', -1)), tostring(ini:get(name, 'END', -1)))
    end
  end
  zones, warnings = Z.parseIni(table.concat(lines, '\n'))
  return zones, warnings, 'drs_zones.ini'
end

local zones, zoneWarnings, zoneSource = loadZones()
if cfg.skipZones ~= '' then
  local keep = {}
  for _, z in ipairs(zones) do
    if not tostring(cfg.skipZones):find(z.name, 1, true) then keep[#keep + 1] = z end
  end
  zones = keep
end

-- ------------------------------------------------------------------ state
local sim = ac.getSim()
local engine = R.new({
  gapS = cfg.gapS, startAfterLaps = cfg.startAfterLaps, lappedCounts = cfg.lappedCounts,
  freeInPractice = cfg.freeInPractice, freeInQuali = cfg.freeInQuali, disabled = cfg.disabled,
}, zones)
local policy = P.new({ mode = cfg.mode, warnings = cfg.warnings, graceS = cfg.graceS })

local api = {
  lock = has(physics, 'allowCarDRS'),
  setCarDRS = has(physics, 'setCarDRS'),
  setDRS = has(ac, 'setDRS'),
  crossing = has(ac, 'onTrackPointCrossed'),
  penalty = has(physics, 'setCarPenalty'),
  chat = has(ac, 'sendChatMessage'),
  physicsAllowed = has(physics, 'allowed') and physics.allowed() or false,
}

-- Lock polarity: which value of allowCarDRS() blocks DRS. The 0.2.11 docs say `false`
-- disallows; CSP 0.3.0p649 notes a bug in that argument and public server scripts pass `true`
-- to block. 'auto' starts with `true` and flips once if DRS stays usable while locked.
local blockValue = true
if cfg.lockPolarity == 'false' or cfg.lockPolarity == false then blockValue = false end
local polarityChecked = (cfg.lockPolarity ~= 'auto')

local function sessionKind()
  local t = sim.raceSessionType
  if t == ac.SessionType.Race then return 'race' end
  if t == ac.SessionType.Qualify then return 'qualify' end
  return 'practice'
end
engine:setSession(sessionKind())

-- Shared clock: session time in ms, synced between clients. Crossing callbacks give
-- `timeMs` on the local ac.SimState.time clock, so convert.
local function toSessionS(localMs)
  return (sim.currentSessionTime - (sim.time - localMs)) / 1000
end
local function nowS() return sim.currentSessionTime / 1000 end

-- ------------------------------------------------------------------ online events
local scriptCars = {}   -- [car index] = version string (cars that run this script)

local sendCrossing = ac.OnlineEvent({
  ac.StructItem.key('mhgcDrsX1'),
  zone = ac.StructItem.uint8(),
  lap = ac.StructItem.uint16(),
  t = ac.StructItem.int32(),   -- session time, ms
}, function(sender, msg)
  if sender == nil or sender.index == 0 then return end
  scriptCars[sender.index] = scriptCars[sender.index] or '?'
  engine:onDetection(sender.index, msg.zone, msg.t / 1000, { lap = msg.lap, src = 'self',
    enabled = sim.leaderLapCount >= cfg.startAfterLaps })
end)

local sendHello = ac.OnlineEvent({
  ac.StructItem.key('mhgcDrsH1'),
  version = ac.StructItem.string(8),
}, function(sender, msg)
  if sender ~= nil and sender.index ~= 0 then
    scriptCars[sender.index] = msg.version
    log('car %d (%s) runs MHGC DRS %s', sender.index, ac.getDriverName(sender.index) or '?', msg.version)
  end
end)

local sendViolation = ac.OnlineEvent({
  ac.StructItem.key('mhgcDrsV1'),
  zone = ac.StructItem.uint8(),
  lap = ac.StructItem.uint16(),
  n = ac.StructItem.uint8(),
  penalised = ac.StructItem.boolean(),
}, function(sender, msg)
  if sender ~= nil then
    log('VIOLATION car %d (%s) zone %d lap %d #%d %s', sender.index, ac.getDriverName(sender.index) or '?',
      msg.zone, msg.lap, msg.n, msg.penalised and 'penalty' or 'warning')
  end
end)

sendHello({ version = VERSION }, true)

-- ------------------------------------------------------------------ crossings
local function onCrossing(carIndex, zone, sessionS)
  local c = ac.getCar(carIndex)
  if c == nil then return end
  local enabled = sim.leaderLapCount >= cfg.startAfterLaps
  local info = { lap = c.lapCount, inPit = c.isInPitlane, enabled = enabled,
                 src = carIndex == 0 and 'self' or 'observed' }
  local r = engine:onDetection(carIndex, zone, sessionS, info)
  if carIndex == 0 then
    sendCrossing({ zone = zone, lap = c.lapCount, t = math.floor(sessionS * 1000 + 0.5) })
    if r then
      log('own detection zone %d lap %d gap %s ahead %s -> %s (%s)', zone, c.lapCount,
        r.gap and string.format('%.3f', r.gap) or '-', tostring(r.ahead), r.granted and 'RIGHT' or 'no right', r.reason or '')
    end
  end
end

if api.crossing then
  for i, z in ipairs(zones) do
    ac.onTrackPointCrossed(-1, z.detection, function(carIndex, timeMs)
      onCrossing(carIndex, i, toSessionS(timeMs))
    end)
  end
end

-- Fallback when onTrackPointCrossed is missing: interpolate from per-frame spline positions.
local lastPos = {}
local function pollCrossings()
  for idx = 0, sim.carsCount - 1 do
    local c = ac.getCar(idx)
    if c ~= nil and c.isConnected then
      local p, t = c.splinePosition, nowS()
      local prev = lastPos[idx]
      if prev and not c.isInPitlane then
        for i, z in ipairs(zones) do
          local tc = Z.crossingTime(prev.p, prev.t, p, t, z.detection, 0.05)
          if tc then onCrossing(idx, i, tc) end
        end
      end
      lastPos[idx] = { p = p, t = t }
    end
  end
end

if ac.onSessionStart then
  ac.onSessionStart(function()
    engine:setSession(sessionKind())
    policy:reset()
    log('session start: %s', engine.session)
  end)
end

-- ------------------------------------------------------------------ enforcement
local lockSent = nil
local lockedSince = nil
local function applyLock(lock)
  if not api.lock then return end
  local value = lock and blockValue or (not blockValue)
  physics.allowCarDRS(0, value)
  lockSent = lock
  lockedSince = lock and nowS() or nil
  if cfg.debug then log('allowCarDRS(0, %s) -> %s', tostring(value), lock and 'lock' or 'unlock') end
end

local PENALTY = { slowdown = 'SlowDown', pits = 'TeleportToPits', blackflag = 'BlackFlag' }
local function penalise()
  local name = PENALTY[tostring(cfg.penalty)]
  if not (api.penalty and name and ac.PenaltyType[name]) then return false end
  local param = (name == 'SlowDown') and tonumber(cfg.penaltySeconds) or -1
  physics.setCarPenalty(ac.PenaltyType[name], param)
  return true
end

local message, messageUntil = nil, 0
local function show(text, seconds) message, messageUntil = text, nowS() + (seconds or 4) end

local prevZone = nil
local violationsLog = {}

function script.update(dt)
  if sim.isReplayActive or sim.isInMainMenu then return end
  local car = ac.getCar(0)
  if car == nil then return end
  engine:setLeaderLaps(sim.leaderLapCount)
  if not api.crossing then pollCrossings() end

  local zone = Z.activeZoneAt(zones, car.splinePosition)
  if prevZone and zone ~= prevZone then engine:onZoneExit(0, prevZone) end
  prevZone = zone

  local allowed = (zone ~= nil) and engine:allowed(0, zone)
  local open = car.drsActive

  -- Auto polarity: DRS actually opened while locked for over 0.5 s -> the lock value is wrong.
  -- (Based on drsActive, not drsAvailable, because what drsAvailable reports under a lock is unverified.)
  if not polarityChecked and lockSent == true and open and not policy.legalOpen and lockedSince
      and nowS() - lockedSince > 0.5 then
    blockValue = not blockValue
    polarityChecked = true
    warn('lock had no effect, switching polarity: allowCarDRS(0, %s) now blocks', tostring(blockValue))
    applyLock(true)
  end

  for _, a in ipairs(policy:update(nowS(), allowed, open)) do
    if a.kind == 'lock' then applyLock(true)
    elseif a.kind == 'unlock' then applyLock(false)
    else
      local penalised = false
      if a.kind == 'penalty' then penalised = penalise() end
      local text = penalised and ('DRS violation #%d: penalty'):format(a.n) or ('DRS violation #%d: warning'):format(a.n)
      show(text, 5)
      warn('%s (zone %s, lap %d)', text, tostring(zone), car.lapCount)
      violationsLog[#violationsLog + 1] = { lap = car.lapCount, zone = zone or 0, n = a.n, penalised = penalised }
      sendViolation({ zone = zone or 0, lap = car.lapCount, n = math.min(a.n, 255), penalised = penalised })
      if api.chat then pcall(ac.sendChatMessage, ('[MHGC DRS] %s'):format(text)) end
    end
  end

  -- Belt and braces: if DRS is open while it should be locked (lock failed or lagged), close it.
  if cfg.mode == 'block' and open and lockSent == true and not policy.legalOpen then
    if api.setCarDRS then physics.setCarDRS(0, false) elseif api.setDRS then ac.setDRS(false) end
  end
end

-- ------------------------------------------------------------------ HUD
local COLORS = {
  off = rgbm(0.25, 0.25, 0.25, 0.75),
  ready = rgbm(0.1, 0.55, 0.2, 0.85),
  open = rgbm(0.1, 0.45, 0.95, 0.9),
  bad = rgbm(0.8, 0.15, 0.1, 0.9),
  text = rgbm(1, 1, 1, 1),
  dim = rgbm(1, 1, 1, 0.7),
}

local function hudState()
  local car = ac.getCar(0)
  if car == nil then return 'off', 'DRS' end
  if not engine:drsEnabled() then
    if engine.session == 'race' and not engine.cfg.disabled then
      return 'off', ('DRS ENABLED AFTER LAP %d'):format(cfg.startAfterLaps)
    end
    return 'off', 'DRS DISABLED'
  end
  if car.drsActive then return 'open', 'DRS OPEN' end
  local zone = Z.activeZoneAt(zones, car.splinePosition)
  if zone and engine:allowed(0, zone) then return 'ready', 'DRS AVAILABLE' end
  local r = engine:right(0)
  if r and r.granted and not r.used then return 'ready', 'DRS NEXT ZONE' end
  return 'off', 'DRS'
end

function script.drawUI()
  local size = ac.getUI().windowSize
  local w, h = 230, 40
  local x, y = (size.x - w) / 2, size.y * cfg.hudY
  local state, label = hudState()
  ui.drawRectFilled(vec2(x, y), vec2(x + w, y + h), COLORS[state], 6)
  ui.pushFont(ui.Font.Title)
  ui.drawTextClipped(label, vec2(x, y), vec2(x + w, y + h), COLORS.text, vec2(0.5, 0.5))
  ui.popFont()
  local line = y + h + 4
  local r = engine:right(0)
  if r and r.gap and engine.session == 'race' then
    ui.drawTextClipped(('gap %+.3f s at detection'):format(r.gap), vec2(x, line), vec2(x + w, line + 16), COLORS.dim, vec2(0.5, 0))
    line = line + 18
  end
  if message and nowS() < messageUntil then
    ui.drawRectFilled(vec2(x, line), vec2(x + w, line + 24), COLORS.bad, 4)
    ui.drawTextClipped(message, vec2(x, line), vec2(x + w, line + 24), COLORS.text, vec2(0.5, 0.5))
    line = line + 28
  end
  if cfg.debug then
    local n, total = 1, 0
    for idx = 1, sim.carsCount - 1 do
      local c = ac.getCar(idx)
      if c and c.isConnected and c.isRemote then
        total = total + 1
        if scriptCars[idx] then n = n + 1 end
      end
    end
    local lines = {
      ('MHGC DRS %s  zones %d (%s)  session %s'):format(VERSION, #zones, zoneSource, engine.session),
      ('leader laps %d  enabled %s  scripts %d/%d'):format(engine.leaderLaps, tostring(engine:drsEnabled()), n, total + 1),
      ('lock api %s  value %s  checked %s  physics.allowed %s'):format(tostring(api.lock), tostring(blockValue), tostring(polarityChecked), tostring(api.physicsAllowed)),
      ('drsAvailable %s  drsActive %s  violations %d'):format(tostring(ac.getCar(0).drsAvailable), tostring(ac.getCar(0).drsActive), policy.violations),
    }
    for _, s in ipairs(lines) do
      ui.drawTextClipped(s, vec2(x - 120, line), vec2(x + w + 120, line + 16), COLORS.dim, vec2(0.5, 0))
      line = line + 16
    end
  end
end

-- ------------------------------------------------------------------ startup log
log('MHGC DRS %s loaded: track %s, %d zones from %s, session %s', VERSION, ac.getTrackFullID('/'), #zones, zoneSource, engine.session)
for _, w in ipairs(zoneWarnings) do warn('zone: %s', w) end
log('api: lock=%s setCarDRS=%s setDRS=%s crossing=%s penalty=%s chat=%s physics.allowed=%s; mode=%s polarity=%s',
  tostring(api.lock), tostring(api.setCarDRS), tostring(api.setDRS), tostring(api.crossing), tostring(api.penalty),
  tostring(api.chat), tostring(api.physicsAllowed), tostring(cfg.mode), tostring(cfg.lockPolarity))
if #zones == 0 then warn('no DRS zones: script idle') end
if not api.lock and cfg.mode == 'block' then warn('physics.allowCarDRS missing: falling back to penalty mode'); policy.cfg.mode = 'penalty' end
