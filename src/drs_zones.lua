-- MHGC DRS: zone definitions and track-position geometry.
-- Pure Lua 5.1 / LuaJIT. No CSP calls, so it runs in tests, in the online script and in tools.
--
-- Track positions are AC spline positions in [0, 1). The finish line is at 0.
-- A zone is { detection = d, start = s, finish = e }: the detection point, then the
-- activation area from s to e, always measured forward along the track (it may wrap past 0).

local M = {}

local function wrap(x)
  x = x % 1
  if x < 0 then x = x + 1 end
  return x
end
M.wrap = wrap

-- Forward distance (in spline units) from a to b, in [0, 1).
function M.forward(a, b)
  return wrap(b - a)
end

-- True if pos lies in the forward range [from, to).
function M.inRange(pos, from, to)
  return M.forward(from, pos) < M.forward(from, to)
end

-- True if pos is inside the activation area of the zone.
function M.inActivation(zone, pos)
  return M.inRange(pos, zone.start, zone.finish)
end

-- Time at which a car moving from p0 (time t0) to p1 (time t1) crossed point x,
-- or nil if it did not. Motion is assumed forward; a step longer than maxStep
-- (teleport, reset, reverse driving) is not a crossing. The point counts as crossed
-- when it lies after p0 and at or before p1.
function M.crossingTime(p0, t0, p1, t1, x, maxStep)
  maxStep = maxStep or 0.1
  local step = M.forward(p0, p1)
  if step <= 0 or step > maxStep then return nil end
  local d = M.forward(p0, x)
  if d <= 0 or d > step then return nil end
  return t0 + (t1 - t0) * (d / step)
end

local function trim(s)
  return (s:gsub('^%s+', ''):gsub('%s+$', ''))
end

-- Parses the text of a track's data/drs_zones.ini.
-- Returns a list of zones ordered by section number ([ZONE_0], [ZONE_1], ...), plus a list of warnings.
function M.parseIni(text)
  local sections, order, current = {}, {}, nil
  for raw in (text .. '\n'):gmatch('([^\r\n]*)\r?\n') do
    local line = raw:gsub('//.*$', ''):gsub(';.*$', '')
    line = trim(line)
    local name = line:match('^%[(.-)%]$')
    if name then
      current = trim(name):upper()
      if not sections[current] then
        sections[current] = {}
        order[#order + 1] = current
      end
    elseif current and line ~= '' then
      local k, v = line:match('^([^=]+)=(.*)$')
      if k then sections[current][trim(k):upper()] = trim(v) end
    end
  end

  local zones, warnings = {}, {}
  local named = {}
  for _, name in ipairs(order) do
    local n = name:match('^ZONE_(%d+)$')
    if n then named[#named + 1] = { idx = tonumber(n), name = name } end
  end
  table.sort(named, function(a, b) return a.idx < b.idx end)
  for _, item in ipairs(named) do
    local s = sections[item.name]
    local d, st, e = tonumber(s.DETECTION), tonumber(s.START), tonumber(s.END)
    if d and st and e then
      zones[#zones + 1] = M.zone(d, st, e, item.name)
    else
      warnings[#warnings + 1] = item.name .. ': DETECTION, START and END must all be numbers'
    end
  end
  -- A zone that fails the checks is left out (and reported), so one bad entry in a track's
  -- file never breaks the others. Example: zandvoort_euroracers ZONE_0 = 0 / 0 / 0.028.
  local valid = {}
  for _, z in ipairs(zones) do
    local problems = M.check(z)
    for _, w in ipairs(problems) do warnings[#warnings + 1] = z.name .. ': ' .. w .. ' (zone skipped)' end
    if #problems == 0 then valid[#valid + 1] = z end
  end
  for i = 1, #valid do
    for j = i + 1, #valid do
      local a, b = valid[i], valid[j]
      if M.inActivation(a, b.start) or M.inActivation(b, a.start) then
        warnings[#warnings + 1] = a.name .. ' and ' .. b.name .. ': activation areas overlap'
      end
    end
  end
  return valid, warnings
end

function M.zone(detection, start, finish, name)
  return { detection = wrap(detection), start = wrap(start), finish = wrap(finish), name = name or 'ZONE' }
end

-- Sanity checks for one zone. Returns a list of problems (empty if fine).
function M.check(z)
  local out = {}
  if M.forward(z.start, z.finish) == 0 then out[#out + 1] = 'START equals END' end
  -- Detection should come before the activation area and not inside it.
  if M.inActivation(z, z.detection) then out[#out + 1] = 'DETECTION lies inside the activation area' end
  if M.forward(z.detection, z.start) > 0.5 then out[#out + 1] = 'DETECTION is more than half a lap before START' end
  return out
end

-- Index of the zone whose activation area contains pos, or nil.
function M.activeZoneAt(zones, pos)
  for i, z in ipairs(zones) do
    if M.inActivation(z, pos) then return i end
  end
  return nil
end

return M
