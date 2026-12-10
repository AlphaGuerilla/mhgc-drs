-- MHGC DRS: jump-start guard for the player's own car.
-- Pure Lua 5.1 / LuaJIT. The server's START_RULE still decides the penalty (drive-through
-- on Assetto Hosting); this only warns the driver early enough to stop an accidental jump
-- start (car rolling or clutch let go before the lights go out).
--
-- Feed it every frame: t (seconds, any clock), timeToStartS (seconds until the start;
-- <= 0 once the race has started), speedKmh, and whether it is a race session.
-- It returns 'warn_on' / 'warn_off' transitions and 'jump' once if the car is still
-- moving when the start comes (likely penalised by the server).
--
-- Tested 10.12.: a car settling after spawn reads up to 0.5 km/h for ~0.4 s, so the
-- threshold is 1.0 km/h and the guard arms only SETTLE_S after the countdown is first seen.

local M = {}

M.defaults = {
  warnKmh = 1.0,    -- warn above this speed before the start
  clearKmh = 0.3,   -- clear the warning below this speed
  settleS = 3.0,    -- ignore movement for this long after the countdown is first seen
}

local Guard = {}
Guard.__index = Guard

function M.new(cfg)
  local c = {}
  for k, v in pairs(M.defaults) do c[k] = v end
  for k, v in pairs(cfg or {}) do c[k] = v end
  return setmetatable({ cfg = c, armedAt = nil, warning = false, jumped = false, warnings = 0 }, Guard)
end

function Guard:reset()
  self.armedAt, self.warning, self.jumped, self.warnings = nil, false, false, 0
end

function Guard:update(t, timeToStartS, speedKmh, isRace)
  local out = {}
  local before = isRace and timeToStartS ~= nil and timeToStartS > 0
  if not before then
    if self.warning then
      self.warning = false
      out[#out + 1] = 'warn_off'
      -- Still moving at the start after a warning: the server has most likely seen it.
      if isRace and not self.jumped then self.jumped = true; out[#out + 1] = 'jump' end
    end
    if not isRace then self.armedAt = nil end
    return out
  end
  if not self.armedAt then self.armedAt = t end
  if t - self.armedAt < self.cfg.settleS then return out end
  if not self.warning and speedKmh > self.cfg.warnKmh then
    self.warning = true
    self.warnings = self.warnings + 1
    out[#out + 1] = 'warn_on'
  elseif self.warning and speedKmh < self.cfg.clearKmh then
    self.warning = false
    out[#out + 1] = 'warn_off'
  end
  return out
end

return M
