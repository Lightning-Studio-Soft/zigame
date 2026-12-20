-- packages/coins/scripts/coin.lua -- one coin. It spins, bobs, and
-- collects itself when the entity named "Player" comes within reach: it plays
-- its sound, emits "coin:collected" (score.lua counts those) and removes itself.
--
-- Every knob is a field of this entity's Script component -- a slider in the
-- drawer, a value in the scene file -- so tuning a coin never edits this file
-- (which belongs to the package: `zigame check` says so if it changes). Every
-- coin runs its own copy, so a coin you duplicate works with no further wiring.

zigame.fields {
  pickup_range = { 1.0, min = 0.1, max = 10, desc = "metres, centre to centre: how forgiving the grab is" },
  spin_speed = { 160, min = 0, max = 1440, step = 10, desc = "degrees per second" },
  bob_height = { 0.12, min = 0, max = 2, step = 0.01, desc = "metres up and down" },
  bob_speed = { 2.5, min = 0, max = 20, desc = "radians per second" },
  value = { 1, min = 0, max = 1000, step = 1, desc = "what one coin is worth" },
  sound = { "", desc = "a wav or ogg in the project played on pickup; empty is a silent coin" },
}

-- 90 degrees about X: the torus stands upright like a coin on its edge.
local tilt = { x = math.sin(math.rad(45)), y = 0, z = 0, w = math.cos(math.rad(45)) }

local function quat_mul(a, b)
  return {
    x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
    y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
    z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
    w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
  }
end

function on_start(self)
  local s = self.state
  s.base_y = self:get("Transform").position.y
  s.t = self.id * 0.7  -- phase offset so coins do not bob in lockstep
  s.collected = false
end

function on_update(self, dt)
  local s = self.state
  if s.collected then return end
  local knobs = self.fields
  s.t = s.t + dt

  local pos = self:get("Transform").position
  local y = s.base_y + math.sin(s.t * knobs.bob_speed) * knobs.bob_height
  local yaw = math.rad(s.t * knobs.spin_speed)
  local spin = { x = 0, y = math.sin(yaw / 2), z = 0, w = math.cos(yaw / 2) }
  self:set("Transform", {
    position = { x = pos.x, y = y, z = pos.z },
    rotation = quat_mul(spin, tilt),
  })

  local player = zigame.world.find("Player")
  if not player or not player:has("Transform") then return end
  local pp = player:get("Transform").position
  local dx, dy, dz = pos.x - pp.x, y - pp.y, pos.z - pp.z
  if dx * dx + dy * dy + dz * dz < knobs.pickup_range * knobs.pickup_range then
    s.collected = true
    if knobs.sound ~= "" then zigame.audio.play(knobs.sound) end
    zigame.emit("coin:collected", { id = self.id, value = knobs.value })
    zigame.world.destroy(self)
  end
end
