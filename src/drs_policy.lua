-- MHGC DRS: enforcement policy for the player's own car.
-- Pure Lua 5.1 / LuaJIT. Feed it, every frame, whether DRS is allowed and whether it is open;
-- it returns what to do. The caller turns actions into CSP calls (lock, chat, penalty).
--
-- Modes:
--   block   - keep DRS locked whenever it is not allowed. An opening that still gets through
--             counts as a violation (the lock failed or lagged).
--   penalty - never lock; an unallowed opening is a violation.
--   notify  - like penalty, but violations only warn and are logged, never penalised.
-- Violations: the first WARNINGS ones only warn; after that each one gets a penalty
-- (in notify mode: a warning and a log line only).
-- An opening within GRACE_S after the right ended is not a violation (frame and network lag).
-- DRS that was opened legally and stays open after the zone is not a violation.

local M = {}

M.defaults = {
  mode = 'block',
  warnings = 1,
  graceS = 0.3,
}

local Policy = {}
Policy.__index = Policy

function M.new(cfg)
  local c = {}
  for k, v in pairs(M.defaults) do c[k] = v end
  for k, v in pairs(cfg or {}) do c[k] = v end
  return setmetatable({
    cfg = c,
    wasOpen = false,
    wasAllowed = false,
    lastAllowedT = -math.huge,
    locked = nil,          -- last lock state sent (nil = unknown, forces the first send)
    violations = 0,
  }, Policy)
end

-- t: time in seconds; allowed: bool; open: bool (car's DRS is open now).
-- Returns a list of actions: { kind = 'lock' | 'unlock' | 'warn' | 'penalty', n = violation number }
function Policy:update(t, allowed, open)
  local actions = {}
  if allowed then self.lastAllowedT = t end

  -- DRS opened legally may stay open after the right ends (it closes on braking, as in AC).
  if open and allowed then self.legalOpen = true end
  if not open then self.legalOpen = false end

  if self.cfg.mode == 'block' then
    local wantLock = not allowed and not self.legalOpen
    if wantLock ~= self.locked then
      actions[#actions + 1] = { kind = wantLock and 'lock' or 'unlock' }
      self.locked = wantLock
    end
  end

  local opened = open and not self.wasOpen
  if opened and not allowed and (t - self.lastAllowedT) > self.cfg.graceS then
    self.violations = self.violations + 1
    local n = self.violations
    if n <= self.cfg.warnings or self.cfg.mode == 'notify' then
      actions[#actions + 1] = { kind = 'warn', n = n }
    else
      actions[#actions + 1] = { kind = 'penalty', n = n }
    end
  end

  self.wasOpen = open and true or false
  self.wasAllowed = allowed and true or false
  return actions
end

function Policy:reset()
  self.violations = 0
  self.wasOpen = false
  self.lastAllowedT = -math.huge
  self.locked = nil
end

return M
