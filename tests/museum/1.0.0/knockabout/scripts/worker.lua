-- scripts/worker.lua -- one Knockabout worker (docs/NETWORKING.md -> "State sync").
--
-- On the root of a ragdoll whose eleven parts are named "<root name> Pelvis",
-- "<root name> ForearmLeft" and so on. The worker glides where its player
-- pushes it (every part is nudged toward the walking velocity; the
-- ActiveRagdoll keeps it upright and wobbling) and, while grab is held, both
-- hands reach for the nearest cargo and hold on (Grab).
--
-- Controls: WASD or the left stick walks, Space (A) grabs. Player two on the
-- same keyboard walks with the arrows and grabs with Enter. A slot nobody has
-- pressed anything on is a bot: it hauls the nearest loose cargo to the truck.

local SPEED = 2.6         -- metres a second it pushes toward (friction keeps it nearer 1.8)
local PUSH = 0.25         -- how much of the difference one tick takes
local REACH = 1.7         -- grab cargo this close to the pelvis
local CARGO = 7           -- "Cargo 1" ... "Cargo 7"
local TRUCK = { min_x = 6.4, max_x = 9.6, min_z = -2.0, max_z = 2.0 }
local DROP_X = 8.2        -- a bot lets go once its pelvis is this far in
local PARTS = { "Pelvis", "Chest", "Head", "UpperArmLeft", "UpperArmRight",
  "ForearmLeft", "ForearmRight", "ThighLeft", "ThighRight", "ShinLeft", "ShinRight" }
local HANDS = { "ForearmLeft", "ForearmRight" }

local function in_truck(p)
  return p.x > TRUCK.min_x and p.x < TRUCK.max_x and p.z > TRUCK.min_z and p.z < TRUCK.max_z
end

-- Where a part is in the world: the root does not move, the parts under it do.
local function where(self, name)
  local root = self:get("Transform").position
  local at = self.state.parts[name]:get("Transform").position
  return { x = root.x + at.x, y = root.y + at.y, z = root.z + at.z }
end

-- The nearest cargo on the ground to `from`: loose ones only (not on the truck) when asked,
-- and those whose number matches `prefer` (a bot's slot, so four bots spread
-- over the pile) before the rest.
local function nearest_cargo(from, loose_only, prefer)
  local best, best_distance, best_rank = nil, math.huge, 2
  for index = 1, CARGO do
    local cargo = zigame.world.find("Cargo " .. index)
    if cargo and cargo:has("Transform") then
      local p = cargo:get("Transform").position
      -- Not one still hanging from the crane (out of reach), nor one already loaded.
      if p.y < 1.2 and not (loose_only and in_truck(p)) then
        local dx, dz = p.x - from.x, p.z - from.z
        local distance = math.sqrt(dx * dx + dz * dz)
        local rank = (prefer and index % 4 == prefer % 4) and 1 or 2
        if rank < best_rank or (rank == best_rank and distance < best_distance) then
          best, best_distance, best_rank = cargo, distance, rank
        end
      end
    end
  end
  return best, best_distance
end

local function stick(input, prefix)
  local x, z = 0, 0
  if input.action(prefix .. "right") then x = x + 1 end
  if input.action(prefix .. "left") then x = x - 1 end
  if input.action(prefix .. "down") then z = z + 1 end
  if input.action(prefix .. "up") then z = z - 1 end
  return x, z, input.action(prefix .. "grab")
end

-- A slot's own actions. Every key of one keyboard reaches slot 1, so player
-- two on the same keyboard is the arrows and Enter (the p2_ actions) read from
-- slot 1 -- until slot 2 presses something of its own, which only a second
-- machine in a networked match does: from then on worker 2 is that player's
-- alone, and the arrows at the host's keyboard leave it be.
local function read(self, slot)
  local x, z, grab = stick(zigame.input.player(slot), "")
  if x ~= 0 or z ~= 0 or grab then self.state.own_input = true end
  if slot == 2 and not self.state.own_input then
    local x2, z2, grab2 = stick(zigame.input.player(1), "p2_")
    x, z, grab = x + x2, z + z2, grab or grab2
  end
  return x, z, grab
end

local function walk(self, x, z)
  local length = math.sqrt(x * x + z * z)
  if length > 1 then x, z = x / length, z / length end
  for _, name in ipairs(PARTS) do
    local part = self.state.parts[name]
    local v = zigame.physics.get_velocity(part.id)
    if v then
      local mass = part:get("RigidBody").mass
      zigame.physics.apply_impulse(part.id, {
        x = (x * SPEED - v.x) * mass * PUSH,
        y = 0,
        z = (z * SPEED - v.z) * mass * PUSH,
      })
    end
  end
end

local function hold(self, cargo)
  for _, name in ipairs(HANDS) do
    local hand = self.state.parts[name]
    if cargo then
      hand:set("Grab", { grab = true, target = cargo })
    else
      hand:set("Grab", { grab = false })
    end
  end
  self.state.holding = cargo
end

-- A bot: walk up to a loose crate (fetch), close both hands on it while
-- leaning in (grip), carry it onto the flatbed (haul) -- back to fetch when it
-- slipped away -- let go once it is over the bed, step back, again.
local function bot(self, dt)
  local s = self.state
  local pelvis = where(self, "Pelvis")
  if s.rest > 0 then
    s.rest = s.rest - dt
    walk(self, -1, 0)
    return
  end
  if s.target and not s.target:has("Transform") then
    s.target, s.phase = nil, "fetch"
    hold(self, nil)
  end
  if s.phase == "haul" then
    local p = s.target:get("Transform").position
    local dx, dz = p.x - pelvis.x, p.z - pelvis.z
    if dx * dx + dz * dz > 1.6 * 1.6 then
      hold(self, nil)
      s.phase = "fetch"
      return
    end
    walk(self, DROP_X - pelvis.x, -pelvis.z)
    if in_truck(p) and (p.x > DROP_X - 0.6 or pelvis.x > DROP_X) then
      hold(self, nil)
      s.target, s.phase, s.rest = nil, "fetch", 1.2
    end
    return
  end
  if not s.target or in_truck(s.target:get("Transform").position) then
    s.target = nearest_cargo(pelvis, true, s.slot)
    s.phase = "fetch"
  end
  if not s.target then
    walk(self, 0, 0)
    return
  end
  local p = s.target:get("Transform").position
  local dx, dz = p.x - pelvis.x, p.z - pelvis.z
  if s.phase == "grip" then
    s.grip = s.grip + dt
    walk(self, dx * 0.5, dz * 0.5)
    if s.grip > 0.6 then s.phase = "haul" end
    return
  end
  walk(self, dx, dz)
  if math.sqrt(dx * dx + dz * dz) < 0.75 then
    hold(self, s.target)
    s.phase, s.grip = "grip", 0
  end
end

function on_start(self)
  self.state.slot = self:get("PlayerSlot").slot
  self.state.human = false
  self.state.own_input = false
  self.state.rest = 0
  self.state.holding = nil
  self.state.phase = "fetch"
  self.state.grip = 0
  self.state.parts = {}
  for _, name in ipairs(PARTS) do
    self.state.parts[name] = zigame.world.find(self.name .. " " .. name)
  end
end

function on_update(self, dt)
  local x, z, grab = read(self, self.state.slot)
  if x ~= 0 or z ~= 0 or grab then self.state.human = true end
  if not self.state.human then
    bot(self, dt)
    return
  end
  local pelvis = where(self, "Pelvis")
  if grab and self.state.holding then
    local p = self.state.holding:get("Transform").position
    local dx, dz = p.x - pelvis.x, p.z - pelvis.z
    local distance = math.sqrt(dx * dx + dz * dz)
    if distance > REACH + 0.4 then
      -- Walked away from it without closing a hand on it: look again.
      hold(self, nil)
    elseif x == 0 and z == 0 and distance > 0.7 then
      -- Out of arm's reach and nobody steering: step up to it.
      x, z = dx * 0.6, dz * 0.6
    end
  end
  walk(self, x, z)
  if grab and not self.state.holding then
    local cargo, distance = nearest_cargo(pelvis, false)
    if cargo and distance < REACH then hold(self, cargo) end
  elseif not grab and self.state.holding then
    hold(self, nil)
  end
end
