-- packages/pickups/scripts/pickup.lua -- one pickup. It bobs and turns,
-- and takes itself when the entity named "Player" comes within reach: it emits
-- "pickup:taken" (counter.lua counts those) and removes itself.
--
-- Every knob is a field of this entity's Script component -- a slider in the
-- drawer, a value in the scene file -- so tuning one never edits this file,
-- which belongs to the package. Every pickup runs its own copy, so one you
-- duplicate works with no further wiring: give it the "pickup" Tag and the
-- counter finds it too.

zigame.fields {
  pickup_range = { 1.0, min = 0.1, max = 10, desc = "metres, centre to centre: how forgiving the grab is" },
  bob_height = { 0.15, min = 0, max = 2, step = 0.01, desc = "metres up and down" },
  bob_speed = { 2.5, min = 0, max = 20, desc = "radians per second" },
  spin_speed = { 90, min = 0, max = 1440, step = 10, desc = "degrees per second" },
  value = { 1, min = 0, max = 1000, step = 1, desc = "what one pickup is worth" },
}

function on_start(self)
  local s = self.state
  s.base_y = self:get("Transform").position.y
  s.t = self.id * 0.7  -- phase offset, so they do not bob in lockstep
  s.taken = false
end

function on_update(self, dt)
  local s = self.state
  if s.taken then return end
  local knobs = self.fields
  s.t = s.t + dt

  local pos = self:get("Transform").position
  local y = s.base_y + math.sin(s.t * knobs.bob_speed) * knobs.bob_height
  local yaw = math.rad(s.t * knobs.spin_speed)
  self:set("Transform", {
    position = { x = pos.x, y = y, z = pos.z },
    rotation = { x = 0, y = math.sin(yaw / 2), z = 0, w = math.cos(yaw / 2) },
  })

  -- Flat distance: the bob must not decide whether you are close enough.
  local player = zigame.world.find("Player")
  if not player or not player:has("Transform") then return end
  local pp = player:get("Transform").position
  local dx, dz = pos.x - pp.x, pos.z - pp.z
  if dx * dx + dz * dz < knobs.pickup_range * knobs.pickup_range then
    s.taken = true
    zigame.emit("pickup:taken", { id = self.id, value = knobs.value })
    zigame.world.destroy(self)
  end
end
