-- scripts/turret.lua -- a turret a builder placed: it fires at the nearest unit
-- of the swarm in range and clears a splash round it (docs/SCALE.md ->
-- "Gameplay queries"). It is also a wall to the swarm (its Collider; the
-- flow field goes round it) and something to attack (its Health, tagged
-- `turret`): overrun, it falls and the swarm flows on.
--
-- The beam is a child it makes: a thin glowing bar from the turret to what it
-- hit, shown for a moment. Its turn is a quaternion from the direction alone
-- (square roots, no angle), so every machine draws the same beam.

zigame.fields {
  range = { 22, min = 1, max = 200, desc = "Metres it can see" },
  rate = { 0.25, min = 0.02, max = 10, desc = "Seconds between two shots" },
  splash = { 2.5, min = 0.1, max = 20, desc = "Metres of swarm one shot clears round its target" },
}

local beam_time = 0.12

local function aim(self, target)
  local here = self:get("Transform").position
  local dx, dz = target.x - here.x, target.z - here.z
  local length = math.sqrt(dx * dx + dz * dz)
  if length < 0.01 then return end
  local ux, uz = dx / length, dz / length
  -- The rotation about +Y that turns +X onto (ux, 0, uz): cos = ux, sin = -uz.
  local half_cos = math.sqrt(math.max((1 + ux) * 0.5, 0))
  local half_sin = math.sqrt(math.max((1 - ux) * 0.5, 0))
  if uz > 0 then half_sin = -half_sin end
  self.state.beam:set("Transform", {
    position = { x = here.x + dx * 0.5, y = 2.2, z = here.z + dz * 0.5 },
    rotation = { x = 0, y = half_sin, z = 0, w = half_cos },
    scale = { x = length, y = 0.35, z = 0.35 },
  })
  self.state.beam:set("MeshRenderer", { visible = true })
  self.state.shown = beam_time
end

function on_start(self)
  self.state.cool = 0
  self.state.shown = 0
  self.state.swarm = zigame.world.find("Swarm")
  local beam = zigame.world.spawn("Beam")
  beam:add("Transform", { position = { x = 0, y = -10, z = 0 } })
  beam:add("MeshRenderer", { mesh = "cube", material = "#ffffff", visible = false })
  beam:add("Material", { emissive = { r = 0.4, g = 0.9, b = 1 }, emissive_strength = 6, unlit = true })
  self.state.beam = beam
end

function on_update(self, dt)
  if self.state.shown > 0 then
    self.state.shown = self.state.shown - dt
    if self.state.shown <= 0 then self.state.beam:set("MeshRenderer", { visible = false }) end
  end
  self.state.cool = self.state.cool - dt
  if self.state.cool > 0 then return end
  local swarm = self.state.swarm
  if not swarm then return end
  local target = zigame.crowd.nearest(swarm, self:get("Transform").position, self.fields.range)
  if not target then
    self.state.cool = 0.1
    return
  end
  zigame.crowd.damage(swarm, target, self.fields.splash)
  aim(self, target)
  self.state.cool = self.fields.rate
end

function on_destroy(self)
  if self.state.beam then zigame.world.destroy(self.state.beam) end
end
