-- MHGC DRS: optional automatic opening for drivers who switch it on. Pure Lua, no CSP calls.
-- It presses the button only where the driver could: DRS allowed, inside a zone, throttle flat,
-- car nearly straight. One opening per zone: if it closes (brake, or the driver's own button),
-- it stays closed until the next zone.
-- Limits from 44 manual openings at Zandvoort (25.-28.12.): throttle always 1.0, sideways
-- acceleration at most 0.99 g, median 0.53 g.
local M = {}

M.defaults = {
  gasMin = 0.98,
  sideG = 0.9,
  brakeMax = 0.02,
  minKmh = 80,
  holdS = 0.1,      -- conditions must hold this long
  retryS = 0.3,     -- no response: press again
  tries = 5,
}

local Auto = {}
Auto.__index = Auto

function M.new(cfg)
  local c = {}
  for k, v in pairs(M.defaults) do c[k] = v end
  for k, v in pairs(cfg or {}) do c[k] = v end
  return setmetatable({ cfg = c, zone = nil, done = false, okSince = nil, presses = 0, lastPress = -math.huge, opened = false, count = 0 }, Auto)
end

-- s = { t, on, zone, allowed, open, gas, brake, sideG, kmh }
-- Returns 'open', 'close' or nil.
function Auto:update(s)
  local c = self.cfg
  if s.zone ~= self.zone then
    local mine = self.opened
    self.zone, self.done, self.okSince, self.presses, self.opened = s.zone, false, nil, 0, false
    self.lastPress = -math.huge
    if mine and s.open then return 'close' end      -- never leave our own opening on after the zone
  end
  if s.zone == nil then return nil end

  if s.open then
    if not self.done then
      self.done = true
      self.opened = self.presses > 0
      if self.opened then self.count = self.count + 1 end
    end
    if self.opened and s.brake > c.brakeMax then self.opened = false; return 'close' end
    return nil
  end
  if self.opened then self.opened = false; return 'close' end   -- closed by the game: release our request too
  if self.done or not s.on or not s.allowed then self.okSince = nil; return nil end

  if s.gas >= c.gasMin and s.brake <= c.brakeMax and math.abs(s.sideG) <= c.sideG and s.kmh >= c.minKmh then
    self.okSince = self.okSince or s.t
    if s.t - self.okSince >= c.holdS and s.t - self.lastPress >= c.retryS and self.presses < c.tries then
      self.presses, self.lastPress = self.presses + 1, s.t
      return 'open'
    end
  else
    self.okSince = nil
  end
  return nil
end

return M
