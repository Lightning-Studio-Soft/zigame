-- scripts/builder.lua -- one player's builder drone: it flies over the valley,
-- builds turrets on the grid under it and fires its blaster into the swarm.
--
-- Which player drives it is its PlayerSlot (1 ... 4): over the network every
-- machine's keyboard is its own slot (docs/NETWORKING.md -> "Players"), and on
-- one keyboard player two presses the p2_ keys. A builder past the first
-- joins the game the first time its player presses anything.

zigame.fields {
  speed = { 18, min = 1, max = 80, desc = "Metres per second" },
  grid = { 4, min = 1, max = 16, desc = "The turret grid, in metres" },
  cost = { 100, min = 0, max = 100000, desc = "Credits a turret costs" },
  blast_reach = { 7, min = 0, max = 50, desc = "Metres ahead the blaster's shot lands" },
  blast_radius = { 3, min = 0.5, max = 20, desc = "Metres of swarm one shot clears" },
  cooldown = { 0.3, min = 0.05, max = 5, desc = "Seconds between two shots" },
}

-- Where a builder may fly: the valley, short of its edges.
local limit = 112
-- Nothing is built this close to the base's centre, or on the walls' line.
local base_clearance = 9
local wall_x = 3
local gap_half = 10

local function input_of(self)
  return zigame.input.player(self.state.slot)
end

-- One axis: the slot's own action, and on slot 2 also the p2_ keys of the
-- first keyboard (player two beside player one).
local function axis(self, name)
  local value = input_of(self).axis(name)
  if self.state.slot ~= 2 or value ~= 0 then return value end
  local function down(action) return zigame.input.action(action) and 1 or 0 end
  if name == "move_x" then return down("p2_right") - down("p2_left") end
  return down("p2_up") - down("p2_down")
end

local function pressed(self, name)
  if input_of(self).pressed(name) then return true end
  return self.state.slot == 2 and name == "build" and zigame.input.pressed("p2_build")
end

local function held(self, name)
  if input_of(self).action(name) then return true end
  if self.state.slot ~= 2 then return false end
  if name == "build" then return zigame.input.action("p2_build") end
  return zigame.input.action("p2_fire")
end

local function show(self, visible)
  self:set("MeshRenderer", { visible = visible })
end

local function turret_name(self)
  if self.state.slot == 1 then return "Turret" end
  return "Turret " .. self.state.slot
end

-- Is a grid cell free to build on?
local function free(self, x, z)
  local base = zigame.world.find("Base")
  if base then
    local at = base:get("Transform").position
    if math.abs(x - at.x) < base_clearance and math.abs(z - at.z) < base_clearance then return false end
  end
  if math.abs(x) < wall_x and math.abs(z) > gap_half then return false end
  for _, entity in ipairs(zigame.world.entities()) do
    local name = entity.name or ""
    if name == "Turret" or name:sub(1, 7) == "Turret " then
      local at = entity:get("Transform").position
      if math.abs(at.x - x) < 0.5 and math.abs(at.z - z) < 0.5 then return false end
    end
  end
  return true
end

local function build(self)
  local credits = zigame.vars.get("credits") or 0
  if credits < self.fields.cost then return end
  local here = self:get("Transform").position
  local grid = self.fields.grid
  local x = math.floor(here.x / grid + 0.5) * grid
  local z = math.floor(here.z / grid + 0.5) * grid
  if not free(self, x, z) then return end
  zigame.vars.add("spent", self.fields.cost)
  zigame.vars.set("credits", credits - self.fields.cost)
  local turret = zigame.world.spawn(turret_name(self))
  turret:add("Transform", { position = { x = x, y = 1.25, z = z }, scale = { x = 1.6, y = 2.5, z = 1.6 } })
  turret:add("MeshRenderer", { mesh = "cylinder", material = "#1b2433" })
  turret:add("Material", { emissive = self.state.glow, emissive_strength = 2.5, metallic = 0.6, roughness = 0.35 })
  -- Taller than a step and wider than a cell: the swarm's field goes round it.
  turret:add("Collider", { shape = "box", size = { x = 1.3, y = 1.25, z = 1.3 } })
  turret:add("Tag", { value = "turret" })
  turret:add("Health", { max = 150, current = 150, invulnerable = 0, destroy_on_death = true })
  turret:add("Script", { path = "scripts/turret.lua" })
end

local function fire(self)
  local swarm = zigame.world.find("Swarm")
  if not swarm then return end
  local here = self:get("Transform").position
  local face = self.state.face
  local at = { x = here.x + face.x * self.fields.blast_reach, y = 0, z = here.z + face.z * self.fields.blast_reach }
  zigame.crowd.damage(swarm, at, self.fields.blast_radius)
  self.state.cool = self.fields.cooldown
end

function on_start(self)
  self.state.slot = self:get("PlayerSlot").slot
  self.state.joined = self.state.slot == 1
  self.state.face = { x = 1, z = 0 }
  self.state.cool = 0
  local renderer = self:get("Material")
  self.state.glow = renderer and renderer.emissive or { r = 0.2, g = 0.8, b = 1 }
  local start = self:get("Transform").position
  self.state.home = { x = start.x, y = start.y, z = start.z }
  show(self, self.state.joined)
  zigame.on("swarmfall:restart", function()
    self:set("Transform", { position = self.state.home })
  end)
end

function on_update(self, dt)
  if zigame.vars.get("state") ~= "playing" then return end
  local move_x, move_y = axis(self, "move_x"), axis(self, "move_y")
  if not self.state.joined then
    if move_x == 0 and move_y == 0 and not held(self, "build") and not held(self, "fire") then return end
    self.state.joined = true
    zigame.vars.add("players", 1)
    show(self, true)
  end
  self.state.cool = math.max(self.state.cool - dt, 0)

  -- North is -Z on the map (the camera looks north).
  local dx, dz = move_x, -move_y
  local length = math.sqrt(dx * dx + dz * dz)
  if length > 0 then
    if length > 1 then dx, dz, length = dx / length, dz / length, 1 end
    self.state.face = { x = dx / length, z = dz / length }
    local here = self:get("Transform").position
    local step = self.fields.speed * dt
    self:set("Transform", { position = {
      x = math.max(-limit, math.min(limit, here.x + dx * step)),
      z = math.max(-limit, math.min(limit, here.z + dz * step)),
    } })
  end
  if pressed(self, "build") then build(self) end
  if held(self, "fire") and self.state.cool <= 0 then fire(self) end
end
