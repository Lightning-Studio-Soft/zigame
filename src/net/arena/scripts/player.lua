-- One player of the arena. They walk, look where they walk and fire (the
-- Shooter on them), pull levers and take coins with nothing to write, and have
-- two skills of their own: a blast around them and a heal for whoever is near.
-- What a skill does is all in its handler, which runs on the player's machine
-- at once and on the host for good (docs/NETWORKING.md, Predicted actions).
local SPEED = 4
local BLAST = { cost = 25, wait = 90, reach = 3, damage = 40, push = 30 }
local HEAL = { cost = 30, wait = 120, reach = 6, amount = 25 }

local function distance(one, other)
  local a, b = one:get("Transform").position, other:get("Transform").position
  return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

-- Pays for a skill, or says why it can't be: the same lines on both machines.
local function pay(self, action, skill)
  if self:get("Health").current <= 0 then return "down" end
  if action.tick < self.ready then return "not ready" end
  if zigame.vars.get(self.mana) < skill.cost then return "no mana" end
  self.ready = action.tick + skill.wait
  zigame.vars.add(self.mana, -skill.cost)
end

function on_start(self)
  self.slot = self:get("PlayerSlot").slot
  self.mana = "mana" .. self.slot
  self.ready = 0

  zigame.net.on_action("blast", function(action)
    local why = pay(self, action, BLAST)
    if why then return false, why end
    zigame.vars.add("blasts", 1)
    zigame.cue("blast")
    local at = self:get("Transform").position
    -- Whoever stood in it on this player's screen; crates where they are.
    for _, hit in ipairs(zigame.physics.overlap_sphere(at, BLAST.reach, { ignore = self.id, as_seen_by = self.slot })) do
      local health = hit:get("Health")
      if health and health.current > 0 then hit:set("Health", { current = math.max(0, health.current - BLAST.damage) }) end
    end
    for _, crate in ipairs(zigame.world.find_in_radius(at, BLAST.reach, "crate")) do
      local p = crate:get("Transform").position
      zigame.physics.apply_impulse(crate, { x = (p.x - at.x) * BLAST.push, y = BLAST.push, z = (p.z - at.z) * BLAST.push })
    end
  end)

  zigame.net.on_action("heal", function(action)
    local friend = action.target
    if not friend or not friend:has("PlayerSlot") or not friend:has("Health") then return false, "nobody" end
    if distance(self, friend) > HEAL.reach + 1 then return false, "too far" end
    local why = pay(self, action, HEAL)
    if why then return false, why end
    local health = friend:get("Health")
    friend:set("Health", { current = math.min(health.max, health.current + HEAL.amount) })
    zigame.vars.add("heals", 1)
    zigame.cue("glow", friend)
  end)
end

local function nearest_player(self)
  local best, nearest = nil, HEAL.reach
  for _, other in ipairs(zigame.world.find_with("PlayerSlot")) do
    if other.id ~= self.id and distance(self, other) < nearest then best, nearest = other, distance(self, other) end
  end
  return best
end

function on_update(self, dt)
  local keys = zigame.input.player(self.slot)
  local x = (keys.action("right") and 1 or 0) - (keys.action("left") and 1 or 0)
  local z = (keys.action("down") and 1 or 0) - (keys.action("up") and 1 or 0)
  local up = self:get("Health").current > 0
  if not up then x, z = 0, 0 end
  zigame.physics.move(self.id, { x = x * SPEED, y = 0, z = z * SPEED })
  if x ~= 0 or z ~= 0 then
    local half = math.atan(-x, -z) / 2
    self:set_rotation(0, math.sin(half), 0, math.cos(half))
  end
  if keys.pressed("blast") then zigame.net.act("blast") end
  if keys.pressed("heal") then zigame.net.act("heal", nearest_player(self)) end
end
