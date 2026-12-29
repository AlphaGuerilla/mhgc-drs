-- MHGC DRS: CSP online script (entry point).
-- Delivered by the server in the welcome message's CSP extra options:
--   [SCRIPT_...]          (literally "...": CSP numbers these sections SCRIPT_0, SCRIPT_1, ...)
--   SCRIPT = 'https://.../mhgc_drs.lua'
--   REQUIRED = 0
-- Every function of the CSP API used here was checked against CSP 0.2.11's
-- extension/internal/lua-sdk/ac_online_script/lib.lua. Anything that may be missing is
-- called through `has()` so an older CSP falls back instead of crashing.

local VERSION = '0.3.7'

local Z = require('drs_zones')
local R = require('drs_rules')
local P = require('drs_policy')
local G = require('start_guard')
local A = require('auto_drs')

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
  lockPolarity = 'true',  -- true | false : value of physics.allowCarDRS() that blocks DRS
  zones = '',             -- override: 'det,start,end;det,start,end' (spline 0..1); empty = drs_zones.ini
  skipZones = '',         -- names to ignore, e.g. 'ZONE_0'
  hudY = 0.0,             -- HUD vertical position as share of screen height (0 = right below the game clock)
  jumpGuard = true,       -- warn before an accidental jump start (race start)
  jumpWarnKmh = 1.0,      -- speed before the start that triggers the warning
  autoDrs = true,         -- drivers may switch on automatic opening for themselves (off until they do)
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
local guard = G.new({ warnKmh = tonumber(cfg.jumpWarnKmh) or 1.0 })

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
-- to block. The lock is only a first line: it needs physics permission from the track, which
-- the cup tracks do not give (test 10.12.: physics.allowed = false). The block that always
-- works is closing DRS with ac.setDRS(false) the moment it opens without a right.
local blockValue = true
if cfg.lockPolarity == 'false' or cfg.lockPolarity == false then blockValue = false end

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

-- A driver who joins in the middle of a race gets a session clock that is off by a whole number
-- of seconds (club race 29.12.: 180.0 s behind everyone else). A message is under a second old
-- when it arrives, so a bigger difference is the sender's clock, not the network.
local function senderTime(tMs)
  local t = tMs / 1000
  local off = nowS() - t
  if math.abs(off) > 10 then t = t + math.floor(off + 0.5) end
  return t
end

-- Laps completed by the leader. The sim's own count is capped by the laps seen in this race, so a
-- count left over from the previous race cannot enable DRS too early.
local lapsSeen = 0
local function leaderLaps()
  if (tonumber(sim.timeToSessionStart) or 0) > 0 then lapsSeen = 0; return 0 end   -- still on the grid
  local own = ac.getCar(0)
  if own ~= nil and (own.lapCount or 0) > lapsSeen then lapsSeen = own.lapCount end
  return math.min(sim.leaderLapCount, lapsSeen)
end

-- ------------------------------------------------------------------ decision trace (log only)
-- Every client logs every car's crossings and decisions, so two drivers' logs can be compared.
-- Cars are named by server slot (sessionID): car indices differ between clients (own car = 0).
local function slot(carIndex)
  if carIndex == nil then return '-' end
  local ok, id = pcall(function() return ac.getCar(carIndex).sessionID end)
  return (ok and id ~= nil) and ('s' .. tostring(id)) or ('i' .. tostring(carIndex))
end

local traced = {}   -- [car index] = last logged decision
local message, messageUntil = nil, 0   -- short HUD message
local function traceDecisions(carIndex, zone, lap, src, t)
  log('crossing %s zone %d lap %d src %s t %.3f', slot(carIndex), zone, lap, src, t)
  -- One crossing can change the decision of a car behind it, so check them all.
  for idx = 0, sim.carsCount - 1 do
    local r = engine:right(idx)
    if r then
      local text = ('zone %d lap %d gap %s ahead %s -> %s (%s)'):format(r.zone, r.lap,
        r.gap and ('%.3f'):format(r.gap) or '-', slot(r.ahead), r.granted and 'RIGHT' or 'no right', r.reason or '')
      if traced[idx] ~= text then
        traced[idx] = text
        log('decision %s %s', slot(idx), text)
      end
    end
  end
end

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
  local t = senderTime(msg.t)
  if msg.lap > lapsSeen then lapsSeen = msg.lap end
  engine:onDetection(sender.index, msg.zone, t, { lap = msg.lap, src = 'self',
    enabled = leaderLaps() >= cfg.startAfterLaps })
  traceDecisions(sender.index, msg.zone, msg.lap, 'self', t)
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

local sendStartWarn = ac.OnlineEvent({
  ac.StructItem.key('mhgcDrsJ1'),
  speed = ac.StructItem.uint16(),   -- km/h x 10
  before = ac.StructItem.uint16(),  -- seconds before the start x 10
  jumped = ac.StructItem.boolean(),
}, function(sender, msg)
  if sender ~= nil and sender.index ~= 0 then
    log('JUMP START %s car %d (%s): %.1f km/h, %.1f s before the start', msg.jumped and 'likely' or 'warning',
      sender.index, ac.getDriverName(sender.index) or '?', msg.speed / 10, msg.before / 10)
  end
end)

sendHello({ version = VERSION }, true)

-- ------------------------------------------------------------------ crossings
local function onCrossing(carIndex, zone, sessionS)
  local c = ac.getCar(carIndex)
  if c == nil then return end
  local enabled = leaderLaps() >= cfg.startAfterLaps
  local info = { lap = c.lapCount, inPit = c.isInPitlane, enabled = enabled,
                 src = carIndex == 0 and 'self' or 'observed' }
  local r = engine:onDetection(carIndex, zone, sessionS, info)
  traceDecisions(carIndex, zone, c.lapCount, info.src, sessionS)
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

-- Session changes: the session type is polled every frame, because at the moment
-- ac.onSessionStart fires the sim can still report the previous session (seen 10.12.:
-- practice -> race was logged as "practice").
-- The second race of an event is the same session with the same type: only the session clock
-- starts again. Without a reset the rights of race 1 stay in force until the clock passes the
-- end of race 1 (club race 29.12.: DRS was dead for almost all of race 2).
local sessionType = sim.raceSessionType
local lastClock = sim.currentSessionTime
local function checkSession()
  local clock = sim.currentSessionTime
  local restarted = clock < lastClock - 5000
  lastClock = clock
  if sim.raceSessionType ~= sessionType or restarted then
    sessionType = sim.raceSessionType
    engine:setSession(sessionKind())
    policy:reset()
    guard:reset()
    lapsSeen, traced = 0, {}
    messageUntil = 0
    log('session: %s (type %d)%s', engine.session, sessionType, restarted and ', clock started again' or '')
  end
end

-- ------------------------------------------------------------------ enforcement
local lockSent = nil
local lockedSince = nil
local function applyLock(lock)
  if not (api.lock and api.physicsAllowed) then lockSent = lock; return end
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
  return pcall(physics.setCarPenalty, ac.PenaltyType[name], param)
end

-- Close own DRS now. ac.setDRS is a car-control call that works without physics permission;
-- physics.setCarDRS only where the track allows scripted physics.
local function closeDRS()
  if api.setDRS then pcall(ac.setDRS, false) end
  if api.setCarDRS and api.physicsAllowed then pcall(physics.setCarDRS, 0, false) end
end

local function show(text, seconds) message, messageUntil = text, nowS() + (seconds or 4) end

-- Automatic DRS: each driver's own switch, off by default, remembered on that driver's PC.
local auto = A.new()
local autoStore = nil
pcall(function() autoStore = ac.storage('mhgcAutoDrs', false) end)
local autoOn = false
pcall(function() autoOn = cfg.autoDrs and autoStore ~= nil and autoStore:get() == true end)
local function setAuto(on)
  autoOn = on
  pcall(function() autoStore:set(on) end)
  log('automatic DRS switched %s by the driver', on and 'on' or 'off')
end

local prevZone = nil
local prevOpen = false
local jumpWarning = false
local violationsLog = {}
local pitLogged = false

-- Pit limiter diagnostics (server extra option [PITS_SPEED_LIMITER] SPEED_KMH).
local function pitInfo(car)
  local ok, r = pcall(function()
    return ('pits limit %s km/h, forced %s, car limiter %s, in action %s'):format(
      tostring(sim.pitsSpeedLimit), tostring(sim.isPitsSpeedLimiterForced),
      tostring(car and car.speedLimiter), tostring(car and car.speedLimiterInAction))
  end)
  return ok and r or ('pits info error: ' .. tostring(r))
end

function script.update(dt)
  if sim.isReplayActive or sim.isInMainMenu then return end
  local car = ac.getCar(0)
  if car == nil then return end
  checkSession()
  if car.isInPitlane and not pitLogged then
    pitLogged = true
    log('pit lane: %s, speed %.1f km/h', pitInfo(car), car.speedKmh)
  elseif not car.isInPitlane then
    pitLogged = false
  end
  local ll = leaderLaps()
  if (tonumber(sim.timeToSessionStart) or 0) > 0 then engine.leaderLaps = 0 end
  engine:setLeaderLaps(ll)
  if not api.crossing then pollCrossings() end

  -- Jump-start guard (race start only). The server's START_RULE still decides the penalty.
  if cfg.jumpGuard then
    local tts = sim.timeToSessionStart
    local ttsS = (tts ~= nil and tts >= 0) and tts / 1000 or -1
    for _, a in ipairs(guard:update(sim.time / 1000, ttsS, car.speedKmh, engine.session == 'race')) do
      if a == 'warn_on' then
        jumpWarning = true
        warn('jump start warning #%d: moving %.1f km/h, %.1f s before the start', guard.warnings, car.speedKmh, ttsS)
        sendStartWarn({ speed = math.floor(car.speedKmh * 10 + 0.5), before = math.floor(ttsS * 10 + 0.5), jumped = false })
      elseif a == 'warn_off' then
        jumpWarning = false
      elseif a == 'jump' then
        warn('still moving at the start after a warning: likely jump start (server decides the penalty)')
        sendStartWarn({ speed = math.floor(car.speedKmh * 10 + 0.5), before = 0, jumped = true })
      end
    end
  end

  local zone = Z.activeZoneAt(zones, car.splinePosition)
  if prevZone and zone ~= prevZone then engine:onZoneExit(0, prevZone) end
  prevZone = zone

  local allowed = (zone ~= nil) and not car.isInPitlane and engine:allowed(0, zone)
  local open = car.drsActive
  if cfg.autoDrs and api.setDRS then
    local before = auto.count
    local press = auto:update({ t = sim.time / 1000, on = autoOn, zone = not car.isInPitlane and zone or nil, allowed = allowed, open = open,
      gas = car.gas or 0, brake = car.brake or 0, sideG = car.acceleration and car.acceleration.x or 99, kmh = car.speedKmh or 0 })
    if press == 'open' then pcall(ac.setDRS, true)
    elseif press == 'close' then pcall(ac.setDRS, false) end
    if auto.count ~= before then
      log('automatic DRS opened: zone %s, lap %d, spline %.3f, %.0f km/h, %.2f g, press %d', tostring(zone), car.lapCount, car.splinePosition,
        car.speedKmh or 0, car.acceleration and car.acceleration.x or 0, auto.presses)
    end
  end
  if open ~= prevOpen then
    if cfg.debug then
      log('DRS %s: zone %s, allowed %s, session %s, lap %d', open and 'opened' or 'closed',
        tostring(zone), tostring(allowed), engine.session, car.lapCount)
    end
    prevOpen = open
  end

  for _, a in ipairs(policy:update(nowS(), allowed, open)) do
    if a.kind == 'lock' then applyLock(true)
    elseif a.kind == 'unlock' then applyLock(false)
    elseif a.kind == 'close' then
      closeDRS()
      if not a.repeat_ then
        show('DRS NOT ALLOWED', 2)
        log('blocked DRS attempt #%d (zone %s, lap %d)', a.n, tostring(zone), car.lapCount)
      end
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
  if car.isInPitlane then return 'off', 'DRS' end
  local zone = Z.activeZoneAt(zones, car.splinePosition)
  if zone and engine:allowed(0, zone) then return 'ready', 'DRS AVAILABLE' end
  local r = engine:right(0)
  if r and r.granted and not r.used then return 'ready', 'DRS NEXT ZONE' end
  return 'off', 'DRS'
end

-- The game shows a penalty only as a black and white flag. Say in words what it wants.
-- Read only: the server gives and clears the penalty.
-- Measured on the club server 28.12. (START_RULE 2): a drive-through reads as type 2 (the SDK
-- calls 2 TeleportToPits). The parameter counts the current lap too: at 3 the game itself says
-- "2 laps remaining", at 1 it says 0, so the text here is parameter - 1. On leaving the pit
-- lane after serving it drops to 0 and the type stays at 2 for the rest of the race.
local pen = { key = nil, active = false, laps = 0, served = false, servedUntil = 0, inLane = nil, stopped = false, flag = nil }

local function watchPenalty()
  local car = ac.getCar(0)
  if car == nil then return end
  local ok, kind, param = pcall(function() return car.currentPenaltyType, car.currentPenaltyParameter end)
  kind, param = ok and tonumber(kind) or 0, ok and tonumber(param) or 0
  local flag
  pcall(function() flag = sim.raceFlagType end)
  local key = kind .. '/' .. param
  if pen.key ~= nil and (key ~= pen.key or flag ~= pen.flag) then
    log('penalty: type %d, parameter %d, flag %s, lap %d, %.1f km/h, to start %.1f s, pit lane %s (was %s, flag %s)', kind, param, tostring(flag),
      car.lapCount, tonumber(car.speedKmh) or -1, (tonumber(sim.timeToSessionStart) or 0) / 1000, tostring(car.isInPitlane), pen.key, tostring(pen.flag))
  end
  pen.key, pen.flag = key, flag

  local drive = engine.session == 'race' and (kind == 1 or kind == 2)
  if not drive then
    pen.active, pen.served, pen.laps = false, false, 0
  elseif not pen.active or param > pen.laps then       -- a new penalty
    pen.active, pen.served = true, false
  end
  if drive then pen.laps = param end

  local lane = car.isInPitlane and true or false
  if pen.inLane ~= nil and lane and not pen.inLane then pen.stopped, pen.entered = false, pen.active end
  if lane and (tonumber(car.speedKmh) or 99) < 1 then pen.stopped = true end
  if pen.inLane and not lane then
    if pen.active and pen.entered and not pen.stopped and not pen.served then
      pen.served, pen.servedUntil = true, sim.time / 1000 + 5
      log('penalty: drive-through served')
    end
    pen.entered = false
  end
  pen.inLane = lane
end

local function penaltyText()
  if not pen.active then return nil end
  if pen.served then return sim.time / 1000 < pen.servedUntil and 'PENALTY SERVED' or nil end
  if pen.inLane and pen.entered and not pen.stopped then return 'DRIVE-THROUGH: DO NOT STOP' end
  if pen.laps > 2 then return ('DRIVE-THROUGH: %d LAPS LEFT'):format(pen.laps - 1) end
  if pen.laps == 2 then return 'DRIVE-THROUGH: 1 LAP LEFT' end
  if pen.laps == 1 then return 'DRIVE-THROUGH: PIT THIS LAP' end
  return nil   -- 0: the game no longer asks for it
end

local function drawPenalty(size)
  local text = penaltyText()
  if text == nil then return end
  local w, h = 560, 54
  local x, y = (size.x - w) / 2, size.y * 0.2
  ui.drawRectFilled(vec2(x, y), vec2(x + w, y + h), pen.served and rgbm(0.1, 0.55, 0.2, 0.95) or rgbm(0.8, 0.15, 0.1, 0.95), 8)
  ui.pushFont(ui.Font.Title)
  ui.drawTextClipped(text, vec2(x, y), vec2(x + w, y + h), rgbm(1, 1, 1, 1), vec2(0.5, 0.5))
  ui.popFont()
end

local function drawJumpWarning(size)
  local w, h = 520, 90
  local x, y = (size.x - w) / 2, size.y * 0.32
  local blink = (math.floor(os.clock() * 4) % 2 == 0)
  ui.drawRectFilled(vec2(x, y), vec2(x + w, y + h), blink and rgbm(0.85, 0.05, 0.05, 0.95) or rgbm(0.5, 0.0, 0.0, 0.95), 8)
  ui.pushFont(ui.Font.Huge)
  ui.drawTextClipped('STOP - JUMP START', vec2(x, y), vec2(x + w, y + h), rgbm(1, 1, 1, 1), vec2(0.5, 0.5))
  ui.popFont()
end

-- The switch shows only while the car stands still, so it is never in the way when driving.
local function drawAutoSwitch(x, y, w)
  local car = ac.getCar(0)
  if not cfg.autoDrs or not api.setDRS or #zones == 0 or car == nil or (car.speedKmh or 0) > 2 then return y end
  local tts = tonumber(sim.timeToSessionStart) or 0
  if engine.session == 'race' and tts > 0 and tts < 15000 then return y end      -- lights soon: nothing to click
  local p1, p2 = vec2(x, y), vec2(x + w, y + 26)
  local m = ui.mousePos()
  local over = m ~= nil and m.x >= p1.x and m.x <= p2.x and m.y >= p1.y and m.y <= p2.y
  ui.drawRectFilled(p1, p2, over and COLORS.open or COLORS.off, 4)
  ui.drawTextClipped(autoOn and 'AUTO DRS: ON  (click)' or 'AUTO DRS: OFF  (click)', p1, p2, COLORS.text, vec2(0.5, 0.5))
  if over and ui.mouseClicked() then setAuto(not autoOn) end
  return y + 30
end

function script.drawUI()
  local size = ac.getUI().windowSize
  if jumpWarning then drawJumpWarning(size) end
  watchPenalty()
  drawPenalty(size)
  local w, h = 230, 40
  -- The game clock ends 25 px from the top (measured 28.12. at 5120 x 1440), so never higher than 31 px.
  local x, y = (size.x - w) / 2, math.max(31, size.y * cfg.hudY)
  local state, label = hudState()
  ui.drawRectFilled(vec2(x, y), vec2(x + w, y + h), COLORS[state], 6)
  ui.pushFont(ui.Font.Title)
  ui.drawTextClipped(label, vec2(x, y), vec2(x + w, y + h), COLORS.text, vec2(0.5, 0.5))
  ui.popFont()
  if autoOn then ui.drawTextClipped('AUTO', vec2(x + w + 6, y), vec2(x + w + 60, y + h), COLORS.text, vec2(0, 0.5)) end
  local line = y + h + 4
  line = drawAutoSwitch(x, line, w)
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
      ('lock api %s  value %s  physics.allowed %s  blocked %d'):format(tostring(api.lock), tostring(blockValue), tostring(api.physicsAllowed), policy.blocked),
      ('drsAvailable %s  drsActive %s  violations %d'):format(tostring(ac.getCar(0).drsAvailable), tostring(ac.getCar(0).drsActive), policy.violations),
      pitInfo(ac.getCar(0)),
    }
    for _, s in ipairs(lines) do
      ui.drawTextClipped(s, vec2(x - 120, line), vec2(x + w + 120, line + 16), COLORS.dim, vec2(0.5, 0))
      line = line + 16
    end
  end
end

-- ------------------------------------------------------------------ startup log
log('MHGC DRS %s loaded: track %s, %d zones from %s, session %s', VERSION, ac.getTrackFullID('/'), #zones, zoneSource, engine.session)
log('startup: %s', pitInfo(ac.getCar(0)))
for _, w in ipairs(zoneWarnings) do warn('zone: %s', w) end
log('api: lock=%s setCarDRS=%s setDRS=%s crossing=%s penalty=%s chat=%s physics.allowed=%s; mode=%s polarity=%s',
  tostring(api.lock), tostring(api.setCarDRS), tostring(api.setDRS), tostring(api.crossing), tostring(api.penalty),
  tostring(api.chat), tostring(api.physicsAllowed), tostring(cfg.mode), tostring(cfg.lockPolarity))
if #zones == 0 then warn('no DRS zones: script idle') end
if not api.lock and not api.setDRS and cfg.mode == 'block' then warn('no way to lock or close DRS: falling back to penalty mode'); policy.cfg.mode = 'penalty' end
