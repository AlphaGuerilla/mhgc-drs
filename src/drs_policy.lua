-- MHGC DRS: enforcement policy for the player's own car.
-- Pure Lua 5.1 / LuaJIT. Feed it, every frame, whether DRS is allowed and whether it is open;
-- it returns what to do. The caller turns actions into CSP calls (lock, close, chat, penalty).
--
-- Modes:
--   block   - keep DRS locked whenever it is not allowed, and close it at once if it opens anyway
--             ('close' action). A blocked attempt is not a violation; only DRS that stays open
--             longer than BLOCK_FAIL_S without a right counts (the block failed).
--   penalty - never lock; an unallowed opening is a violation.
--   notify  - like penalty, but violations only warn and are logged, never penalised.
-- Violations: the first WARNINGS ones only warn; after that each one gets a penalty
-- (in notify mode: a warning and a log line only).
-- An opening within GRACE_S after the right ended is not a violation (frame and network lag).
-- DRS that was opened legally may stay open after the zone (it closes on braking, as in AC).

local M = {}

M.defaults = {
  mode = 'block',
  warnings = 1,
  graceS = 0.3,
  blockFailS = 0.5,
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
    lastAllowedT = -math.huge,
    locked = nil,          -- last lock state sent (nil = unknown, forces the first send)
    legalOpen = false,
    openSince = nil,       -- time an unallowed opening started
    counted = false,       -- this unallowed opening already counted as a violation
    violations = 0,
    blocked = 0,           -- unallowed openings closed by the script (block mode)
  }, Policy)
end

local function violation(self, actions)
  self.violations = self.violations + 1
  local n = self.violations
  if n <= self.cfg.warnings or self.cfg.mode == 'notify' then
    actions[#actions + 1] = { kind = 'warn', n = n }
  else
    actions[#actions + 1] = { kind = 'penalty', n = n }
  end
end

-- t: time in seconds; allowed: bool; open: bool (car's DRS is open now).
-- Returns a list of actions: { kind = 'lock' | 'unlock' | 'close' | 'warn' | 'penalty', n = number }
function Policy:update(t, allowed, open)
  local actions = {}
  if allowed then self.lastAllowedT = t end

  -- Opened with a right, or within the grace time after it ended: legal until DRS closes.
  if open and (allowed or (not self.wasOpen and (t - self.lastAllowedT) <= self.cfg.graceS)) then
    self.legalOpen = true
  end
  if not open then self.legalOpen = false end

  local illegal = open and not allowed and not self.legalOpen
    and (t - self.lastAllowedT) > self.cfg.graceS
  if illegal then
    if not self.openSince then self.openSince = t; self.counted = false end
  else
    self.openSince = nil
  end

  if self.cfg.mode == 'block' then
    local wantLock = not allowed and not self.legalOpen
    if wantLock ~= self.locked then
      actions[#actions + 1] = { kind = wantLock and 'lock' or 'unlock' }
      self.locked = wantLock
    end
    if illegal then
      if t == self.openSince then
        self.blocked = self.blocked + 1
        actions[#actions + 1] = { kind = 'close', n = self.blocked }
      elseif t - self.openSince > self.cfg.blockFailS and not self.counted then
        self.counted = true
        violation(self, actions)
      else
        actions[#actions + 1] = { kind = 'close', n = self.blocked, repeat_ = true }
      end
    end
  elseif illegal and not self.counted then
    self.counted = true
    violation(self, actions)
  end

  self.wasOpen = open and true or false
  return actions
end

function Policy:reset()
  self.violations = 0
  self.blocked = 0
  self.wasOpen = false
  self.legalOpen = false
  self.openSince = nil
  self.lastAllowedT = -math.huge
  self.locked = nil
end

return M
