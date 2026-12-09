-- MHGC DRS: rules engine.
-- Pure Lua 5.1 / LuaJIT. Decides which car may use DRS in which zone, from detection-point
-- crossing times. It knows nothing about CSP: the caller feeds events and asks questions.
--
-- Rules (defaults follow F1/F2/F3):
--   * Race: DRS is enabled once the leader has completed START_AFTER_LAPS laps.
--   * A car gets the right for one zone when, at that zone's detection point, it is less than
--     GAP_S behind the car directly ahead on track (the last other car to cross that point).
--   * The right is valid only in the activation area that follows that detection point.
--   * Lapped cars count as the car ahead unless LAPPED_COUNTS is false.
--   * Cars in the pit lane neither get a right nor count as the car ahead.
--   * Practice and qualifying: free use in the zones (configurable).
--   * DISABLED switches DRS off everywhere; suspend() switches it off for a while (yellow, SC).
--
-- Crossing times may arrive late and in any order (network). The engine re-evaluates, and a
-- right once granted for a zone pass is kept: late information can only grant, never take away.
-- This is the "favourable to the driver" rule of the plan.
--
-- Time is seconds on one shared clock (session time). Laps are completed laps of that car
-- at the moment of the crossing.

local M = {}

M.defaults = {
  gapS = 1.0,
  startAfterLaps = 2,
  lappedCounts = true,
  freeInPractice = true,
  freeInQuali = true,
  disabled = false,
  samePassWindowS = 5.0,  -- two crossings of one point by one car closer than this are the same pass
  keepS = 120.0,          -- crossings older than this (relative to the newest) are forgotten
}

-- Source ranks: a better source replaces the time of the same pass.
M.SOURCE_RANK = { observed = 1, self = 2, server = 3 }

local Engine = {}
Engine.__index = Engine

function M.new(cfg, zones)
  local c = {}
  for k, v in pairs(M.defaults) do c[k] = v end
  for k, v in pairs(cfg or {}) do c[k] = v end
  local e = setmetatable({
    cfg = c,
    zones = zones or {},
    session = 'race',      -- 'race' | 'qualify' | 'practice'
    leaderLaps = 0,
    suspended = false,
    crossings = {},        -- [zone] = list of { car, t, lap, src }
    rights = {},           -- [car] = { zone, t, lap, granted, gap, ahead, reason }
    newest = -math.huge,
  }, Engine)
  for i = 1, #e.zones do e.crossings[i] = {} end
  return e
end

function Engine:setSession(kind)
  self.session = kind
  self.leaderLaps = 0
  self.rights = {}
  for i = 1, #self.zones do self.crossings[i] = {} end
end

function Engine:suspend(on) self.suspended = on and true or false end

-- Report completed laps of a car (any car). The leader's count is the maximum seen.
function Engine:onLap(car, completedLaps)
  if completedLaps > self.leaderLaps then self.leaderLaps = completedLaps end
end

-- Set the leader's completed laps directly (from the sim's leader lap count).
function Engine:setLeaderLaps(n)
  if n and n > self.leaderLaps then self.leaderLaps = n end
end

function Engine:drsEnabled()
  if self.cfg.disabled or self.suspended then return false end
  if self.session == 'practice' then return self.cfg.freeInPractice end
  if self.session == 'qualify' then return self.cfg.freeInQuali end
  return self.leaderLaps >= self.cfg.startAfterLaps
end

local function isFreeSession(self)
  return (self.session == 'practice' and self.cfg.freeInPractice)
      or (self.session == 'qualify' and self.cfg.freeInQuali)
end

-- Find the crossing that is directly ahead of `rec` at the same point.
local function findAhead(self, list, rec)
  local best
  for _, o in ipairs(list) do
    if o.car ~= rec.car and not o.inPit and o.t <= rec.t then
      local counts = self.cfg.lappedCounts or (o.lap >= rec.lap)
      if counts and (not best or o.t > best.t) then best = o end
    end
  end
  return best
end

local function evaluate(self, zone, rec)
  local r = { zone = zone, t = rec.t, lap = rec.lap, granted = false }
  if rec.inPit then r.reason = 'pit lane'; return r end
  if self.cfg.disabled then r.reason = 'disabled'; return r end
  if self.session ~= 'race' then r.reason = 'not a race'; return r end
  if rec.enabledAtCrossing == false then r.reason = 'not enabled yet'; return r end
  local a = findAhead(self, self.crossings[zone], rec)
  if not a then r.reason = 'no car ahead'; return r end
  r.ahead, r.gap = a.car, rec.t - a.t
  if r.gap < self.cfg.gapS then
    r.granted, r.reason = true, 'gap'
  else
    r.reason = 'gap too big'
  end
  return r
end

local function prune(self)
  local limit = self.newest - self.cfg.keepS
  for z = 1, #self.zones do
    local list, keep = self.crossings[z], {}
    for _, o in ipairs(list) do if o.t >= limit then keep[#keep + 1] = o end end
    self.crossings[z] = keep
  end
end

-- Report that `car` crossed the detection point of `zone` at time t.
-- info: { lap = completed laps, inPit = bool, src = 'self'|'observed'|'server' }
-- Returns the car's right for that zone after this event.
function Engine:onDetection(car, zone, t, info)
  info = info or {}
  local list = self.crossings[zone]
  if not list then error('unknown zone ' .. tostring(zone)) end
  local src = info.src or 'observed'
  local rank = M.SOURCE_RANK[src] or 1

  -- Same pass already known? Keep the better source.
  local rec
  for _, o in ipairs(list) do
    if o.car == car and math.abs(o.t - t) < self.cfg.samePassWindowS then rec = o break end
  end
  if rec then
    if rank <= (M.SOURCE_RANK[rec.src] or 1) then
      return self.rights[car]
    end
    rec.t, rec.src = t, src
    if info.lap then rec.lap = info.lap end
    if info.inPit ~= nil then rec.inPit = info.inPit end
  else
    rec = {
      car = car, t = t, lap = info.lap or 0, inPit = info.inPit or false, src = src,
      -- Whether DRS was enabled for the race when this car crossed. The caller knows the
      -- leader's laps at that moment; if it does not say, use the engine's current view.
      enabledAtCrossing = info.enabled,
    }
    if rec.enabledAtCrossing == nil then
      rec.enabledAtCrossing = (self.leaderLaps >= self.cfg.startAfterLaps)
    end
    list[#list + 1] = rec
  end
  if t > self.newest then self.newest = t; prune(self) end

  -- Re-evaluate this crossing and every crossing that this one can now be "ahead" of:
  -- those at or after it by less than the gap limit. Older ones cannot change.
  local w = self.cfg.samePassWindowS
  for _, o in ipairs(self.crossings[zone]) do
    if o == rec or (o.t >= rec.t and o.t - rec.t < self.cfg.gapS) then
      local cur = self.rights[o.car]
      local samePass = cur and cur.zone == zone and math.abs(cur.t - o.t) < w
      local newerPass = cur and cur.t > o.t + w
      if not newerPass then
        local new = evaluate(self, zone, o)
        if samePass and cur.granted then
          -- A granted right is kept; refresh details only if still granted.
          if new.granted then new.used = cur.used; self.rights[o.car] = new end
        else
          if samePass then new.used = cur.used end
          self.rights[o.car] = new
        end
      end
    end
  end
  return self.rights[car]
end

-- The car has left the activation area of `zone`: its right for that zone is used up.
function Engine:onZoneExit(car, zone)
  local r = self.rights[car]
  if r and r.zone == zone then r.used = true end
end

-- May `car` open DRS now, being inside the activation area of `zone`?
function Engine:allowed(car, zone)
  if self.cfg.disabled or self.suspended then return false end
  if zone == nil then return false end
  if isFreeSession(self) then return true end
  if self.session ~= 'race' then return false end
  local r = self.rights[car]
  return (r ~= nil and r.zone == zone and r.granted and not r.used) and true or false
end

function Engine:right(car) return self.rights[car] end

return M
