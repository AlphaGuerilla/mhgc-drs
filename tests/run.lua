-- Test runner: luajit tests/run.lua (from the repo root)
package.path = './src/?.lua;' .. package.path

local Z = require('drs_zones')
local R = require('drs_rules')
local P = require('drs_policy')

local passed, failed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1 else failed = failed + 1; print('FAIL ' .. name .. ': ' .. tostring(err)) end
end
local function eq(a, b, msg)
  if a ~= b then error((msg or '') .. ' expected ' .. tostring(b) .. ', got ' .. tostring(a), 2) end
end
local function near(a, b, msg)
  if a == nil or math.abs(a - b) > 1e-9 then error((msg or '') .. ' expected ' .. tostring(b) .. ', got ' .. tostring(a), 2) end
end

-- ---------------------------------------------------------------- geometry
test('forward and wrap', function()
  near(Z.forward(0.9, 0.1), 0.2)
  near(Z.forward(0.1, 0.9), 0.8)
  eq(Z.inRange(0.02, 0.95, 0.05), true)
  eq(Z.inRange(0.5, 0.95, 0.05), false)
  eq(Z.inRange(0.05, 0.95, 0.05), false, 'end is exclusive')
end)

test('crossing time interpolates', function()
  near(Z.crossingTime(0.40, 10, 0.42, 11, 0.41), 10.5)
  near(Z.crossingTime(0.40, 10, 0.42, 11, 0.42), 11, 'point at p1 counts')
  eq(Z.crossingTime(0.40, 10, 0.42, 11, 0.40), nil, 'point at p0 does not count')
  eq(Z.crossingTime(0.40, 10, 0.42, 11, 0.43), nil)
end)

test('crossing across the finish line', function()
  near(Z.crossingTime(0.99, 20, 0.01, 21, 0.0), 20.5)
  near(Z.crossingTime(0.99, 20, 0.01, 21, 0.995), 20.25)
end)

test('teleport and reverse are not crossings', function()
  eq(Z.crossingTime(0.10, 0, 0.60, 1, 0.3), nil, 'teleport')
  eq(Z.crossingTime(0.42, 0, 0.40, 1, 0.41), nil, 'reverse')
end)

test('parse drs_zones.ini', function()
  local text = [[
; comment
[ZONE_1]
DETECTION=0.62 ; trailing
START=0.66
END=0.80
[zone_0]
detection = 0.95
start=0.02
END=0.18 // other comment
[ZONE_2]
DETECTION=abc
START=0.3
END=0.4
[OTHER]
X=1
]]
  local zones, warnings = Z.parseIni(text)
  eq(#zones, 2)
  near(zones[1].detection, 0.95); near(zones[1].start, 0.02); near(zones[1].finish, 0.18)
  near(zones[2].detection, 0.62)
  eq(#warnings, 1)
  eq(warnings[1]:find('ZONE_2', 1, true) ~= nil, true)
end)

local function readZones(name)
  local f = assert(io.open('tests/zones/' .. name .. '.ini'))
  local zones, warnings = Z.parseIni(f:read('*a'))
  f:close()
  return zones, warnings
end

test('cup tracks: zone files from the game (10.12.)', function()
  local z, w = readZones('zandvoort_euroracers')
  eq(#z, 2, 'broken ZONE_0 skipped'); eq(z[1].name, 'ZONE_1'); eq(z[2].name, 'ZONE_2')
  eq(#w, 1); eq(w[1]:find('ZONE_0', 1, true) ~= nil, true)
  eq(Z.activeZoneAt(z, 0.95), 2); eq(Z.activeZoneAt(z, 0.01), 2, 'main straight wraps the line')
  eq(Z.activeZoneAt(z, 0.65), 1); eq(Z.activeZoneAt(z, 0.30), nil)
  local i, wi = readZones('imola'); eq(#i, 1); eq(#wi, 0)
  local s, ws = readZones('spa'); eq(#s, 2); eq(#ws, 0)
end)

test('zone checks', function()
  eq(#Z.check(Z.zone(0.95, 0.02, 0.18)), 0)
  eq(#Z.check(Z.zone(0.10, 0.05, 0.20)) > 0, true, 'detection inside activation')
  eq(#Z.check(Z.zone(0.3, 0.3, 0.3)) > 0, true)
end)

test('active zone with wrap', function()
  local zones = { Z.zone(0.90, 0.95, 0.05), Z.zone(0.40, 0.45, 0.60) }
  eq(Z.activeZoneAt(zones, 0.99), 1)
  eq(Z.activeZoneAt(zones, 0.01), 1)
  eq(Z.activeZoneAt(zones, 0.50), 2)
  eq(Z.activeZoneAt(zones, 0.30), nil)
end)

-- ---------------------------------------------------------------- rules
local zones2 = { Z.zone(0.10, 0.15, 0.30), Z.zone(0.60, 0.65, 0.80) }
local function raceEngine(cfg)
  local e = R.new(cfg, zones2)
  e:onLap('A', 2)
  return e
end

test('not enabled before the leader has 2 laps', function()
  local e = R.new({}, zones2)
  e:onLap('A', 1)
  e:onDetection('A', 1, 100, { lap = 1 })
  local r = e:onDetection('B', 1, 100.5, { lap = 1 })
  eq(r.granted, false); eq(r.reason, 'not enabled yet')
  eq(e:allowed('B', 1), false)
end)

test('gap under 1 s grants, 1.000 s does not', function()
  local e = raceEngine()
  e:onDetection('A', 1, 100, { lap = 2 })
  eq(e:onDetection('B', 1, 100.999, { lap = 2 }).granted, true)
  local e2 = raceEngine()
  e2:onDetection('A', 1, 100, { lap = 2 })
  eq(e2:onDetection('B', 1, 101.0, { lap = 2 }).granted, false)
end)

test('no car ahead', function()
  local e = raceEngine()
  local r = e:onDetection('A', 1, 100, { lap = 2 })
  eq(r.granted, false); eq(r.reason, 'no car ahead')
end)

test('car ahead is the last one through', function()
  local e = raceEngine()
  e:onDetection('A', 1, 100.0, { lap = 2 })
  e:onDetection('B', 1, 100.5, { lap = 2 })
  local r = e:onDetection('C', 1, 101.2, { lap = 2 })
  eq(r.ahead, 'B'); near(r.gap, 0.7); eq(r.granted, true)
  eq(e:right('B').granted, true); eq(e:right('A').granted, false)
end)

test('right is for the next zone only', function()
  local e = raceEngine()
  e:onDetection('A', 1, 100.0, { lap = 2 })
  e:onDetection('B', 1, 100.5, { lap = 2 })
  eq(e:allowed('B', 1), true)
  eq(e:allowed('B', 2), false)
  e:onZoneExit('B', 1)
  eq(e:allowed('B', 1), false, 'used up after the zone')
  -- next detection replaces the right
  e:onDetection('A', 2, 130.0, { lap = 2 })
  e:onDetection('B', 2, 131.5, { lap = 2 })
  eq(e:allowed('B', 2), false)
  eq(e:allowed('B', 1), false)
end)

test('pit lane', function()
  local e = raceEngine()
  e:onDetection('A', 1, 100.0, { lap = 2, inPit = true })
  eq(e:onDetection('B', 1, 100.5, { lap = 2 }).granted, false, 'car in pits is not the car ahead')
  local r = e:onDetection('C', 1, 100.8, { lap = 2, inPit = true })
  eq(r.granted, false); eq(r.reason, 'pit lane')
end)

test('lapped cars', function()
  local e = raceEngine()
  e:onDetection('L', 1, 100.0, { lap = 5 })
  e:onDetection('X', 1, 100.6, { lap = 3 })   -- X is lapped, physically ahead of L2
  local r = e:onDetection('L2', 1, 101.0, { lap = 5 })
  eq(r.ahead, 'X'); eq(r.granted, true)
  local e2 = raceEngine({ lappedCounts = false })
  e2:onDetection('L', 1, 100.0, { lap = 5 })
  e2:onDetection('X', 1, 100.6, { lap = 3 })
  local r2 = e2:onDetection('L2', 1, 101.0, { lap = 5 })
  eq(r2.ahead, 'L'); eq(r2.granted, false)
end)

test('practice and qualifying are free; disabled and suspend win', function()
  local e = R.new({}, zones2)
  e:setSession('qualify')
  eq(e:allowed('A', 1), true)
  e:setSession('practice')
  eq(e:allowed('A', 2), true)
  eq(e:allowed('A', nil), false, 'outside zones')
  e:suspend(true); eq(e:allowed('A', 1), false); e:suspend(false)
  local d = R.new({ disabled = true }, zones2)
  d:setSession('practice')
  eq(d:allowed('A', 1), false)
  local q = R.new({ freeInQuali = false }, zones2)
  q:setSession('qualify')
  eq(q:allowed('A', 1), false)
end)

test('late crossing of the car ahead grants', function()
  local e = raceEngine()
  e:onDetection('A', 1, 100.0, { lap = 2 })
  eq(e:onDetection('C', 1, 101.2, { lap = 2 }).granted, false)
  e:onDetection('B', 1, 100.5, { lap = 2 })   -- arrives late over the network
  eq(e:right('C').granted, true); eq(e:right('C').ahead, 'B')
end)

test('better source keeps a granted right (favourable rule)', function()
  local e = raceEngine()
  e:onDetection('B', 1, 100.5, { lap = 2, src = 'observed' })
  eq(e:onDetection('C', 1, 101.2, { lap = 2, src = 'self' }).granted, true)
  e:onDetection('B', 1, 100.1, { lap = 2, src = 'self' })   -- B's own time: gap now 1.1
  eq(e:right('C').granted, true)
  -- but a worse source never replaces a better one
  e:onDetection('B', 1, 100.9, { lap = 2, src = 'observed' })
  local list = e.crossings[1]
  for _, o in ipairs(list) do if o.car == 'B' then near(o.t, 100.1) end end
end)

test('side by side at the line counts as gap 0', function()
  local e = raceEngine()
  e:onDetection('A', 1, 100.0, { lap = 2 })
  local r = e:onDetection('B', 1, 100.0, { lap = 2 })
  eq(r.ahead, 'A'); near(r.gap, 0); eq(r.granted, true)
end)

test('late pit flag of the car ahead keeps a granted right', function()
  local e = raceEngine()
  e:onDetection('A', 1, 100.0, { lap = 2, src = 'observed' })
  e:onDetection('B', 1, 100.5, { lap = 2, src = 'observed' })
  eq(e:onDetection('C', 1, 101.2, { lap = 2, src = 'self' }).granted, true)
  e:onDetection('B', 1, 100.5, { lap = 2, src = 'self', inPit = true })
  eq(e:right('C').granted, true, 'favourable rule')
  local e2 = raceEngine()   -- with full information from the start, no right
  e2:onDetection('A', 1, 100.0, { lap = 2 })
  e2:onDetection('B', 1, 100.5, { lap = 2, inPit = true })
  eq(e2:onDetection('C', 1, 101.2, { lap = 2 }).granted, false)
end)

test('better source can grant', function()
  local e = raceEngine()
  e:onDetection('B', 1, 100.0, { lap = 2, src = 'observed' })
  eq(e:onDetection('C', 1, 101.1, { lap = 2, src = 'self' }).granted, false)
  e:onDetection('B', 1, 100.3, { lap = 2, src = 'self' })
  eq(e:right('C').granted, true)
end)

test('old own crossing arriving late does not replace a newer right', function()
  local e = raceEngine()
  e:onDetection('A', 2, 130.0, { lap = 2 })
  e:onDetection('B', 2, 130.4, { lap = 2 })
  eq(e:allowed('B', 2), true)
  e:onDetection('A', 1, 100.0, { lap = 2 })
  e:onDetection('B', 1, 103.0, { lap = 2 })   -- old pass, gap 3.0, arrives late
  eq(e:allowed('B', 2), true)
end)

-- Property: result does not depend on the order in which crossings arrive, and equals a
-- brute-force oracle computed with full information.
test('order independence and oracle (2000 random races)', function()
  math.randomseed(20261209)
  local cars = { 'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H' }
  for trial = 1, 2000 do
    local events = {}
    local t = 100
    for _, c in ipairs(cars) do
      t = t + math.random() * 1.6
      events[#events + 1] = { car = c, t = t, lap = 3 + (math.random() < 0.15 and -1 or 0), inPit = math.random() < 0.05 }
    end
    -- oracle
    local oracle = {}
    for _, ev in ipairs(events) do
      local best
      for _, o in ipairs(events) do
        if o.car ~= ev.car and not o.inPit and o.t <= ev.t and (not best or o.t > best.t) then best = o end
      end
      oracle[ev.car] = (not ev.inPit) and best ~= nil and (ev.t - best.t) < 1.0
    end
    -- shuffled arrival
    local order = {}
    for i = 1, #events do order[i] = events[i] end
    for i = #order, 2, -1 do local j = math.random(i); order[i], order[j] = order[j], order[i] end
    local e = raceEngine()
    for _, ev in ipairs(order) do e:onDetection(ev.car, 1, ev.t, { lap = ev.lap, inPit = ev.inPit, enabled = true }) end
    for _, c in ipairs(cars) do
      local got = e:right(c) and e:right(c).granted or false
      if got ~= oracle[c] then error(('trial %d car %s: got %s, oracle %s'):format(trial, c, tostring(got), tostring(oracle[c]))) end
    end
  end
end)

-- ---------------------------------------------------------------- policy
local function kinds(actions)
  local out = {}
  for _, a in ipairs(actions) do out[#out + 1] = a.kind end
  return table.concat(out, ',')
end

test('block mode locks and unlocks', function()
  local p = P.new({ mode = 'block' })
  eq(kinds(p:update(0, false, false)), 'lock')
  eq(kinds(p:update(1, false, false)), '')
  eq(kinds(p:update(2, true, false)), 'unlock')
  eq(kinds(p:update(3, true, true)), '')
  eq(kinds(p:update(4, false, true)), '', 'legal opening is not force-closed after the zone')
  eq(kinds(p:update(5, false, false)), 'lock', 'locked once closed')
  eq(p.violations, 0)
end)

test('violations: warn first, then penalty', function()
  local p = P.new({ mode = 'penalty', warnings = 1 })
  eq(kinds(p:update(0, false, true)), 'warn')
  eq(kinds(p:update(1, false, false)), '')
  eq(kinds(p:update(2, false, true)), 'penalty')
  eq(p.violations, 2)
end)

test('grace after the right ends', function()
  local p = P.new({ mode = 'penalty', graceS = 0.3 })
  p:update(10.0, true, false)
  eq(kinds(p:update(10.2, false, true)), '', 'within grace')
  p:update(10.3, false, false)
  eq(kinds(p:update(10.6, false, true)), 'warn', 'after grace')
end)

test('block mode: an opening is closed at once and is not a violation', function()
  local p = P.new({ mode = 'block', blockFailS = 0.5 })
  eq(kinds(p:update(0, false, false)), 'lock')
  eq(kinds(p:update(1.0, false, true)), 'close', 'first frame open: close')
  eq(kinds(p:update(1.1, false, true)), 'close', 'still open: close again')
  eq(kinds(p:update(1.2, false, false)), '')
  eq(p.violations, 0); eq(p.blocked, 1)
end)

test('block mode: DRS that stays open despite closing is a violation', function()
  local p = P.new({ mode = 'block', blockFailS = 0.5, warnings = 1 })
  p:update(0, false, false)
  p:update(1.0, false, true)
  eq(kinds(p:update(1.6, false, true)), 'warn', 'open 0.6 s: block failed')
  eq(kinds(p:update(1.7, false, true)), 'close', 'counted once per opening')
  p:update(2, false, false)
  p:update(3, false, true)
  eq(kinds(p:update(3.6, false, true)), 'penalty')
end)

test('opening within grace stays legal while open', function()
  local p = P.new({ mode = 'penalty', graceS = 0.3 })
  p:update(10.0, true, false)
  p:update(10.2, false, true)
  eq(kinds(p:update(11.5, false, true)), '', 'still open later: legal')
end)

-- ---------------------------------------------------------------- start guard
local G = require('start_guard')
local function acts(a) return table.concat(a, ',') end

test('start guard: spawn settle is ignored', function()
  local g = G.new()
  eq(acts(g:update(0.0, 60, 0.5, true)), '', 'settle wobble at spawn')
  eq(acts(g:update(1.0, 59, 0.48, true)), '')
  eq(g.warnings, 0)
end)

test('start guard: rolling before the start warns, stopping clears', function()
  local g = G.new()
  g:update(0, 60, 0, true)
  eq(acts(g:update(10, 50, 0.8, true)), '', 'below 1 km/h')
  eq(acts(g:update(11, 49, 1.5, true)), 'warn_on')
  eq(acts(g:update(11.1, 48.9, 2.0, true)), '', 'once')
  eq(acts(g:update(12, 48, 0.1, true)), 'warn_off')
  eq(g.warnings, 1); eq(g.jumped, false)
end)

test('start guard: still moving at the start = jump', function()
  local g = G.new()
  g:update(0, 60, 0, true)
  g:update(55, 0.5, 3, true)
  eq(acts(g:update(55.6, -0.1, 10, true)), 'warn_off,jump')
  eq(acts(g:update(56, -0.5, 30, true)), '', 'after the start: nothing')
end)

test('start guard: normal start and other sessions stay quiet', function()
  local g = G.new()
  g:update(0, 60, 0, true)
  eq(acts(g:update(59.9, 0.1, 0, true)), '')
  eq(acts(g:update(60.3, -0.3, 0.3, true)), '')
  eq(acts(g:update(61, -1, 20, true)), '')
  local q = G.new()
  eq(acts(q:update(10, 30, 50, false)), '', 'practice')
end)

test('notify mode never penalises and never locks', function()
  local p = P.new({ mode = 'notify', warnings = 0 })
  for i = 1, 3 do
    eq(kinds(p:update(i * 2, false, true)), 'warn')
    p:update(i * 2 + 1, false, false)
  end
end)

-- ---------------------------------------------------------------- automatic DRS
local A = require('auto_drs')
local function feed(a, o)
  local s = { t = 0, on = true, zone = 1, allowed = true, open = false, gas = 1, brake = 0, sideG = 0.3, kmh = 200 }
  for k, v in pairs(o) do s[k] = v end
  return a:update(s)
end

test('auto: opens once the conditions have held', function()
  local a = A.new()
  eq(feed(a, { t = 1 }), nil); eq(feed(a, { t = 1.05 }), nil)
  eq(feed(a, { t = 1.11 }), 'open')
  eq(feed(a, { t = 1.12 }), nil, 'one press'); eq(feed(a, { t = 1.13, open = true }), nil)
  eq(a.count, 1)
end)

test('auto: off, no right, cornering, part throttle, braking or slow = no press', function()
  for _, o in ipairs({ { on = false }, { allowed = false }, { sideG = -1.2 }, { gas = 0.9 }, { brake = 0.1 }, { kmh = 40 }, { zone = false } }) do
    local a = A.new()
    for i = 0, 200 do
      local s = { t = i * 0.02 }; for k, v in pairs(o) do s[k] = v end
      local z = s.zone; if z == false then s.zone = nil end
      local r
      if z == false then r = a:update({ t = s.t, on = true, zone = nil, allowed = true, open = false, gas = 1, brake = 0, sideG = 0, kmh = 200 }) else r = feed(a, s) end
      eq(r, nil)
    end
  end
end)

test('auto: waits until the car is straight', function()
  local a = A.new()
  for i = 0, 20 do eq(feed(a, { t = i * 0.05, sideG = -2.0 }), nil) end
  eq(feed(a, { t = 1.1, sideG = -0.8 }), nil); eq(feed(a, { t = 1.21, sideG = -0.7 }), 'open')
end)

test('auto: closes on the brake and does not reopen in the same zone', function()
  local a = A.new()
  feed(a, { t = 0 }); feed(a, { t = 0.2 }); feed(a, { t = 0.25, open = true })
  eq(feed(a, { t = 5, open = true, brake = 0.3 }), 'close')
  for i = 0, 50 do eq(feed(a, { t = 6 + i * 0.1 }), nil, 'same zone') end
  feed(a, { t = 20, zone = 2 }); eq(feed(a, { t = 20.2, zone = 2 }), 'open', 'next zone')
end)

test('auto: respects the driver closing it, and closes its own opening after the zone', function()
  local a = A.new()
  feed(a, { t = 0 }); feed(a, { t = 0.2 }); feed(a, { t = 0.25, open = true })
  eq(feed(a, { t = 2 }), 'close', 'request released'); eq(feed(a, { t = 3 }), nil)
  local b = A.new()
  feed(b, { t = 0 }); feed(b, { t = 0.2 }); feed(b, { t = 0.25, open = true })
  eq(b:update({ t = 4, on = true, zone = nil, allowed = false, open = true, gas = 1, brake = 0, sideG = 0, kmh = 250 }), 'close')
end)

test('auto: a manual opening is left alone', function()
  local a = A.new()
  feed(a, { t = 0, open = true })
  eq(feed(a, { t = 1, open = true, brake = 0.5 }), nil); eq(a.count, 0)
end)

test('auto: gives up after five presses without a response', function()
  local a, n = A.new(), 0
  for i = 0, 500 do if feed(a, { t = i * 0.02 }) == 'open' then n = n + 1 end end
  eq(n, 5)
end)

print(('%d passed, %d failed'):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
