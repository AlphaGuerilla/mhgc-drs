-- Runs dist/mhgc_drs.lua against a stub of the CSP online-script API and simulates a race.
-- luajit tests/csp_sim.lua   (after python3 tools/bundle.py)
-- Checks: the script loads, locks DRS without a right, unlocks with one, and counts violations.

local failures = 0
local function check(cond, msg) if not cond then failures = failures + 1; print('FAIL ' .. msg) else print('ok   ' .. msg) end end

local function run(opts)
  opts = opts or {}
  local logs = {}
  local zonesIni = opts.zones or { ZONE_0 = { 0.855, 0.901, 0.116 } }   -- Imola
  local cars, simState = {}, nil
  local crossingCbs, eventCbs, sessionCbs = {}, {}, {}
  local lockCalls, penalties, sent = {}, {}, {}
  local closes, opens = 0, 0
  local lastPress = -1e9
  -- physical DRS model for car 0: available in a zone unless locked; polarity per opts.blockValue
  local blockValue = opts.blockValue
  if blockValue == nil then blockValue = true end
  local locked = false

  for i = 0, (opts.cars or 3) - 1 do
    cars[i] = { index = i, splinePosition = 0.5, lapCount = 3, isInPitlane = false, isConnected = true,
                isRemote = i ~= 0, drsActive = false, drsAvailable = false, sessionID = i }
  end
  simState = { raceSessionType = 3, leaderLapCount = opts.leaderLaps or 3, time = 100000, currentSessionTime = 600000,
               carsCount = opts.cars or 3, isReplayActive = false, isInMainMenu = false }

  local env = setmetatable({}, { __index = _G })
  env.vec2 = function(x, y) return { x = x, y = y } end
  env.rgbm = function(r, g, b, m) return { r, g, b, m } end
  env.ui = setmetatable({ Font = { Title = 6 } }, { __index = function() return function() end end })
  local texts = {}
  env.ui.drawTextClipped = function(s) texts[#texts + 1] = s end
  local mouse = { x = -1, y = -1, click = false }
  env.ui.mousePos = function() return mouse end
  env.ui.mouseClicked = function() local c = mouse.click; mouse.click = false; return c end
  env.script = {}
  local ini = { get = function(_, s, k, d)
    local z = zonesIni[s]; if not z then return d end
    return ({ DETECTION = z[1], START = z[2], END = z[3] })[k] or d end }
  env.ac = {
    SessionType = { Practice = 1, Qualify = 2, Race = 3 },
    FlagType = { None = 0, ReturnToPits = 8 },
    PenaltyType = { None = 0, MandatoryPits = 1, SlowDown = 3, TeleportToPits = 2, BlackFlag = 4 },
    StructItem = setmetatable({}, { __index = function() return function() return 'x' end end }),
    configValues = function(layout)
      local out = {}
      for k, v in pairs(layout) do out[k] = v end
      for k, v in pairs(opts.cfg or {}) do out[k] = v end
      return out
    end,
    storage = function(key, default) local store = opts.store or {}; opts.store = store
      return { get = function() if store[key] == nil then return default end return store[key] end, set = function(_, v) store[key] = v end } end,
    log = function(s) logs[#logs + 1] = s end,
    warn = function(s) logs[#logs + 1] = 'W ' .. s end,
    getSim = function() return simState end,
    getCar = function(i) return cars[i] end,
    getUI = function() return { windowSize = { x = 1920, y = 1080 } } end,
    getDriverName = function(i) return 'Driver' .. i end,
    getTrackFullID = function() return 'imola' end,
    INIConfig = { trackData = function() return ini end },
    onTrackPointCrossed = function(_, p, cb) crossingCbs[#crossingCbs + 1] = { p = p, cb = cb } end,
    onSessionStart = function(cb) sessionCbs[#sessionCbs + 1] = cb end,
    OnlineEvent = function(layout, cb) local key = layout[1]; eventCbs[#eventCbs + 1] = cb
      return function(msg) sent[#sent + 1] = msg; return true end end,
    sendChatMessage = function() return true end,
  }
  if not opts.noClose then
    env.ac.setDRS = function(v) if not v then cars[0].drsActive = false; closes = closes + 1 elseif cars[0].drsAvailable then cars[0].drsActive = true; opens = opens + 1 end end
  end
  if opts.noLock then
    env.physics = { allowed = function() return true end, setCarPenalty = function(t, p) penalties[#penalties + 1] = { t, p } end }
  else
    env.physics = {
      allowed = function() return opts.physicsAllowed ~= false end,
      allowCarDRS = function(i, v) lockCalls[#lockCalls + 1] = v; if not opts.lockNoop then locked = (v == blockValue) end end,
      setCarDRS = function(i, v) if not v then cars[0].drsActive = false end end,
      setCarPenalty = function(t, p) penalties[#penalties + 1] = { t, p } end,
    }
  end

  local f = assert(loadfile(os.getenv('SCRIPT') or 'dist/mhgc_drs.lua'))
  setfenv(f, env)
  f()
  local S = env.script

  local function inZone(p)
    for _, z in pairs(zonesIni) do
      local a, b = z[2], z[3]
      local d = (p - a) % 1
      if d < (b - a) % 1 then return true end
    end
    return false
  end

  -- step the world: dt seconds; positions given as functions of session time
  local function step(dt, wantOpen)
    simState.time = simState.time + dt * 1000
    simState.currentSessionTime = simState.currentSessionTime + dt * 1000
    for i = 0, simState.carsCount - 1 do
      local c = cars[i]
      local p0 = c.splinePosition
      local p1 = (opts.pos(i, simState.currentSessionTime / 1000)) % 1
      for _, x in ipairs(crossingCbs) do
        local d = (x.p - p0) % 1
        local s = (p1 - p0) % 1
        if s > 0 and s < 0.05 and d > 0 and d <= s then
          x.cb(i, simState.time - dt * 1000 * (1 - d / s))
        end
      end
      c.splinePosition = p1
    end
    local car = cars[0]
    car.drsAvailable = inZone(car.splinePosition) and not locked
    -- The DRS button is a press, not a hold: one press per second while wanting DRS.
    if wantOpen and car.drsAvailable and simState.time - lastPress >= 1000 then
      car.drsActive = true; lastPress = simState.time
    end
    if not inZone(car.splinePosition) then car.drsActive = false end   -- closes after the zone (braking)
    if locked then car.drsActive = false end
    S.update(dt)
    S.drawUI()
  end

  return { mouse = mouse, opens = function() return opens end, closes = function() return closes end, step = step, cars = cars, logs = logs, lockCalls = lockCalls, penalties = penalties,
           sent = sent, texts = texts, ui = function() for i = #texts, 1, -1 do texts[i] = nil end; env.script.drawUI(); return table.concat(texts, '|') end, eventCbs = eventCbs, crossingCbs = crossingCbs, update = S.update, sim = simState, sessionCbs = sessionCbs }
end

-- Imola lap ≈ 90 s: spline speed 1/90 per s. Car 0 follows car 1 by `gap` seconds.
local function racePos(gap0)
  return function(i, t)
    local offsets = { [0] = gap0, [1] = 0, [2] = -3 }
    return (t - (offsets[i] or 0)) / 90
  end
end

-- 1) within 1 s: right granted, DRS opens in the zone, no violation
do
  local w = run({ pos = racePos(0.6) })
  local opened = false
  for k = 1, 90 * 60 do w.step(1 / 60, true); if w.cars[0].drsActive then opened = true end end
  check(opened, 'gap 0.6 s: DRS opened in the zone')
  local v = 0; for _, l in ipairs(w.logs) do if l:find('violation', 1, true) then v = v + 1 end end
  check(v == 0, 'gap 0.6 s: 0 violations')
  local own = false; for _, l in ipairs(w.logs) do if l:find('own detection', 1, true) and l:find('RIGHT', 1, true) then own = true end end
  check(own, 'gap 0.6 s: log shows own detection with right')
end

-- 2) gap 1.5 s: DRS stays shut for the whole lap, with 10 tries per zone pass
do
  local w = run({ pos = racePos(1.5) })
  local opened = false
  for k = 1, 90 * 60 * 2 do w.step(1 / 60, true); if w.cars[0].drsActive then opened = true end end
  check(not opened, 'gap 1.5 s: DRS never opened over 2 laps (lock works)')
  check(#w.lockCalls >= 1 and w.lockCalls[1] == true, 'first lock call uses allowCarDRS(0, true)')
end

-- 3) wrong lock polarity: closing still keeps DRS shut in the race
do
  local w = run({ pos = racePos(1.5), blockValue = false })
  local openFrames = 0
  for k = 1, 90 * 60 * 2 do w.step(1 / 60, true); if w.cars[0].drsActive then openFrames = openFrames + 1 end end
  check(openFrames == 0, ('wrong polarity: DRS never stays open (%d frames)'):format(openFrames))
end

-- 4) no lock API: penalty mode, warning then penalty
do
  local w = run({ pos = racePos(1.5), noLock = true, noClose = true })
  for k = 1, 90 * 60 * 3 do w.step(1 / 60, true) end
  check(#w.penalties >= 1, ('no lock api: penalty after warning (%d penalties)'):format(#w.penalties))
  local warned = false; for _, l in ipairs(w.logs) do if l:find('warning', 1, true) then warned = true end end
  check(warned, 'no lock api: first violation is a warning')
end

-- 5) before lap 2 of the leader: no right even inside 1 s
do
  local w = run({ pos = racePos(0.5), leaderLaps = 1 })
  local opened = false
  for k = 1, 90 * 60 do w.step(1 / 60, true); if w.cars[0].drsActive then opened = true end end
  check(not opened, 'leader on lap 1: DRS stays shut')
end

-- 6) practice: free in the zone
do
  local w = run({ pos = racePos(5) })
  w.sim.raceSessionType = 1
  for _, cb in ipairs(w.sessionCbs) do cb(0, false) end
  local opened = false
  for k = 1, 90 * 60 do w.step(1 / 60, true); if w.cars[0].drsActive then opened = true end end
  check(opened, 'practice: DRS free in the zone')
end

-- 7) Zandvoort file with the broken ZONE_0: loads 2 zones and warns
do
  local w = run({ pos = racePos(0.6), zones = { ZONE_0 = { 0, 0, 0.0284631 }, ZONE_1 = { 0.534509, 0.608524, 0.715244 }, ZONE_2 = { 0.78029, 0.904444, 0.0648246 } } })
  local loaded, warned = false, false
  for _, l in ipairs(w.logs) do
    if l:find('2 zones from drs_zones.ini', 1, true) then loaded = true end
    if l:find('ZONE_0', 1, true) and l:find('skipped', 1, true) then warned = true end
  end
  check(loaded, 'zandvoort: 2 zones loaded'); check(warned, 'zandvoort: ZONE_0 skipped with a warning')
end

-- 8) the 10.12. test: lock is a no-op (no physics permission), the session changes from practice
--    to race and the sim still reports practice when the change is announced. DRS must stay
--    shut in the race through ac.setDRS(false), with no violations.
do
  local w = run({ pos = racePos(5), physicsAllowed = false, lockNoop = true })
  w.sim.raceSessionType = 1
  for k = 1, 90 * 60 do w.step(1 / 60, true) end
  local practiceOpen = false
  for k = 1, 90 * 60 do w.step(1 / 60, true); if w.cars[0].drsActive then practiceOpen = true end end
  for _, cb in ipairs(w.sessionCbs) do cb(0, false) end      -- announced while type is still 1
  w.sim.raceSessionType = 3                                  -- sim catches up a moment later
  local raceOpenFrames = 0
  for k = 1, 90 * 60 * 2 do w.step(1 / 60, true); if w.cars[0].drsActive then raceOpenFrames = raceOpenFrames + 1 end end
  local switched, blocked, viol = false, 0, 0
  for _, l in ipairs(w.logs) do
    if l:find('session: race', 1, true) then switched = true end
    if l:find('blocked DRS attempt', 1, true) then blocked = blocked + 1 end
    if l:find('violation', 1, true) then viol = viol + 1 end
  end
  check(practiceOpen, 'no physics permission: practice DRS still free')
  check(switched, 'session change to race detected by polling')
  check(raceOpenFrames == 0, ('race: DRS never stays open (%d frames)'):format(raceOpenFrames))
  check(blocked >= 2, ('race: attempts blocked via ac.setDRS (%d)'):format(blocked))
  check(viol == 0, 'race: blocked attempts are not violations')
  if os.getenv('DBG') then for _, l in ipairs(w.logs) do print('  ' .. l) end end
end

-- 9) jump-start guard: rolling 20 s before the start warns; a clean start stays quiet
do
  local w = run({ pos = function(i, t) return 0.5 end })
  w.sim.timeToSessionStart = 60000
  local function tick(n, speed)
    for k = 1, n do
      w.sim.timeToSessionStart = w.sim.timeToSessionStart - 1000 / 60
      w.cars[0].speedKmh = speed
      w.step(1 / 60, false)
    end
  end
  tick(60 * 10, 0)            -- 10 s parked
  tick(60 * 2, 3)             -- creeping at 3 km/h
  tick(60 * 3, 0)             -- stops
  tick(60 * 44, 0)            -- waits for the lights (until ~1 s before)
  w.sim.timeToSessionStart = -500
  tick(60, 40)                -- clean start after the lights
  local warns, jumps = 0, 0
  for _, l in ipairs(w.logs) do
    if l:find('jump start warning', 1, true) then warns = warns + 1 end
    if l:find('likely jump start', 1, true) then jumps = jumps + 1 end
  end
  check(warns == 1, ('jump guard: one warning for creeping (%d)'):format(warns))
  check(jumps == 0, 'jump guard: clean start is not a jump')
end

-- 10) decision trace: two clients of the same race (own car = index 0 on both) log the same
--     final decision for the same car, also when the crossing time sent by the car ahead moves
--     a borderline gap from 1.02 s (as observed) to 0.98 s (exact).
do
  local function client(followerIsOwn)
    local lead, follow = followerIsOwn and 1 or 0, followerIsOwn and 0 or 1
    local w = run({ cars = 2, pos = function(i, t) return (t - (i == follow and 1.02 or 0)) / 90 end })
    w.cars[lead].sessionID, w.cars[follow].sessionID = 4, 7
    for k = 1, 90 * 60 do w.step(1 / 60, false) end
    return w
  end
  local function last(w, who)
    local out; for _, l in ipairs(w.logs) do if l:find('decision ' .. who, 1, true) then out = l end end
    return out or ''
  end
  local a, b = client(true), client(false)
  check(last(a, 's7'):find('gap 1.020 ahead s4 -> no right', 1, true), 'trace: follower logs its own decision by slot')
  check(last(a, 's7') == last(b, 's7'), 'trace: both clients log the same decision')
  local t
  for _, l in ipairs(a.logs) do t = tonumber(l:match('crossing s4 zone 1 lap 3 src observed t ([%d.]+)')) or t end
  a.sim.currentSessionTime = t * 1000 + 200          -- it arrives 0.2 s after the crossing
  a.eventCbs[1](a.cars[1], { zone = 1, lap = 3, t = math.floor((t + 0.04) * 1000 + 0.5) })
  check(last(a, 's7'):find('gap 0.980 ahead s4 -> RIGHT', 1, true), 'trace: a late exact time that flips the decision is logged')
end

-- 11) penalty banner, replaying what the club server did on 28.12.: 2/3 at the jump start, one
--     less at every line, 2/0 when crossing the line in the pit lane, and 2/0 for good after it.
do
  local w = run({ cars = 2 })
  local c = w.cars[0]
  local function at(kind, param, lane, speed)
    c.currentPenaltyType, c.currentPenaltyParameter, c.isInPitlane, c.speedKmh = kind, param, lane or false, speed or 150
    w.sim.time = w.sim.time + 100
    return w.ui()
  end
  local function has(text, what) return text:find(what, 1, true) ~= nil end
  check(not has(w.ui(), 'DRIVE-THROUGH'), 'penalty: nothing shown without the car fields')
  at(0, 0)
  check(has(at(2, 3), 'DRIVE-THROUGH: 2 LAPS LEFT'), 'penalty: same number as the game (parameter 3 = 2 laps left)')
  check(has(at(2, 2), 'DRIVE-THROUGH: 1 LAP LEFT'), 'penalty: counts down')
  check(has(at(2, 1), 'PIT THIS LAP'), 'penalty: last lap')
  check(has(at(2, 1, true, 80), 'DO NOT STOP'), 'penalty: in the pit lane')
  check(has(at(2, 0, true, 80), 'DO NOT STOP'), 'penalty: line crossed in the pit lane')
  check(has(at(2, 0, false, 90), 'PENALTY SERVED'), 'penalty: served on leaving the pit lane')
  w.sim.time = w.sim.time + 6000
  check(not has(at(2, 0), 'PENALTY') and not has(at(2, 0), 'DRIVE-THROUGH'), 'penalty: text goes away although the game stays at 2/0')
  check(has(at(2, 3), '2 LAPS LEFT'), 'penalty: a new one after serving is shown')
  at(2, 3, true, 80); at(2, 3, true, 0)
  check(has(at(2, 3, false, 80), '2 LAPS LEFT'), 'penalty: a pit stop does not count as serving')
  check(not has(at(2, 0), 'DRIVE-THROUGH'), 'penalty: nothing asked at 0')
  check(not has(at(0, 0), 'DRIVE-THROUGH'), 'penalty: cleared by the game')
end

-- 12) automatic DRS: off by default, the driver's own click switches it on, it never opens without
--     a right, it is remembered, and the organiser can forbid it.
do
  local function flat(w) local c = w.cars[0]; c.gas, c.brake, c.speedKmh, c.acceleration = 1, 0, 220, { x = 0.3, y = 0, z = 0 } end
  local function lap(w, laps) flat(w); for k = 1, 90 * 60 * laps do w.step(1 / 60, false) end end
  local store = {}
  local w = run({ api = 'club', pos = racePos(0.6), store = store }); lap(w, 2)
  check(w.opens() == 0, 'auto: off by default, nothing opens by itself')
  check(not w.ui():find('AUTO', 1, true), 'auto: switch hidden while driving')
  w.cars[0].speedKmh = 0
  check(w.ui():find('AUTO DRS: OFF', 1, true), 'auto: switch shown when standing still')
  w.mouse.x, w.mouse.y, w.mouse.click = 960, 85, true; w.ui()
  check(w.ui():find('AUTO DRS: ON', 1, true) and store.mhgcAutoDrs == true, 'auto: a click switches it on and is stored')
  lap(w, 2); check(w.opens() >= 1 and w.opens() <= 3, ('auto: right < 1 s opens once per zone (%d)'):format(w.opens()))
  local w2 = run({ api = 'club', pos = racePos(2.5), store = store }); lap(w2, 2)
  check(w2.opens() == 0 and w2.closes() == 0, 'auto: no right, no attempt at all')
  local w3 = run({ api = 'club', pos = racePos(0.6), store = store, cfg = { autoDrs = false } }); lap(w3, 2); w3.cars[0].speedKmh = 0
  check(w3.opens() == 0 and not w3.ui():find('AUTO', 1, true), 'auto: organiser can forbid it')
end

-- 13) replay of a real club evening (29.12., two races of 11 laps, 9 cars, slots only): race 2 is the
--     same session, only the clock starts again, and slot 6 joined again in the middle of it with a
--     clock 180 s behind. File: race, slot, zone, lap, time sent (ms), time received (ms).
do
  local ZANDVOORT = { ZONE_1 = { 0.534509, 0.608524, 0.715244 }, ZONE_2 = { 0.78029, 0.904444, 0.0648246 } }
  local rows = {}
  for l in io.lines('tests/data/two_races.csv') do
    local r = {}; for n in l:gmatch('%-?%d+') do r[#r + 1] = tonumber(n) end; rows[#rows + 1] = r
  end
  local function replay(me, staleLeader)
    local w = run({ cars = 9, zones = ZANDVOORT, physicsAllowed = false, lockNoop = true, pos = function() return 0.5 end })
    local swap = { [0] = me, [me] = 0 }           -- own car is always index 0
    for i = 0, 8 do w.cars[i].sessionID = swap[i] or i; w.cars[i].lapCount, w.cars[i].speedKmh = 0, 0 end
    local base, race = 0, 0
    for _, r in ipairs(rows) do
      if r[1] ~= race then
        race, base = r[1], w.sim.time + 60000
        w.logs[#w.logs + 1] = 'RACE ' .. race
        w.sim.time, w.sim.currentSessionTime, w.sim.timeToSessionStart = base, 0, 180000
        w.update(0.01)                                -- the grid; own lap count and leader count still old
        for i = 0, 8 do w.cars[i].lapCount = 0 end
        if not staleLeader then w.sim.leaderLapCount = 0 end
        w.update(0.01)
        w.sim.timeToSessionStart = -1
      end
      w.sim.time, w.sim.currentSessionTime = base + r[6], r[6]
      local idx = swap[r[2]] or r[2]
      if not staleLeader and r[4] > w.sim.leaderLapCount then w.sim.leaderLapCount = r[4] end
      w.cars[idx].lapCount = r[4]
      w.update(0.01)
      if idx == 0 then w.crossingCbs[r[3]].cb(0, w.sim.time - (r[6] - r[5]))
      else w.eventCbs[1](w.cars[idx], { zone = r[3], lap = r[4], t = r[5] }) end
    end
    local n, rc, seen = { 0, 0 }, 0, {}
    for _, l in ipairs(w.logs) do
      rc = tonumber(l:match('^RACE (%d)')) or rc
      if rc > 0 then
        local z, lap = l:match('decision s' .. me .. ' zone (%d) lap (%d+) gap %S+ ahead %S+ %-> RIGHT')
        local k = z and (rc .. '/' .. z .. '/' .. lap)
        if k and not seen[k] then seen[k] = true; n[rc] = n[rc] + 1 end
      end
    end
    return n, w
  end
  -- What the times themselves say: < 1 s behind the car ahead, leader at 2 laps, clocks lined up.
  local function truth(me, race)
    local n = 0
    for _, r in ipairs(rows) do
      if r[1] == race and r[2] == me and r[4] >= 0 then
        local function t(x) return x[5] + (x[6] - x[5] > 10000 and 180000 or 0) end
        local best, lead
        for _, o in ipairs(rows) do
          if o[1] == race and t(o) <= t(r) then
            if o[4] >= 2 then lead = true end
            if o[2] ~= me and o[3] == r[3] and (not best or t(o) > best) then best = t(o) end
          end
        end
        if lead and best and t(r) - best < 1000 then n = n + 1 end
      end
    end
    return n
  end
  local total = 0
  for me = 0, 8 do
    if me ~= 6 then                                   -- slot 6's own log is not ours: its clock changed
      local n = replay(me)
      local want1, want2 = truth(me, 1), truth(me, 2)
      total = total + want2
      check(n[1] == want1 and n[2] == want2, ('two races, slot %d: rights %d and %d (expected %d and %d)'):format(me, n[1], n[2], want1, want2))
    end
  end
  check(truth(0, 2) == 18 and total >= 40, ('two races: race 2 has rights to lose (slot 0: %d, all: %d)'):format(truth(0, 2), total))
  local s = replay(0, true)
  check(s[2] == 18, ('two races: a stale leader lap count does not change race 2 (%d)'):format(s[2]))
end

print(failures == 0 and 'ALL OK' or (failures .. ' FAILED'))
os.exit(failures == 0 and 0 or 1)
