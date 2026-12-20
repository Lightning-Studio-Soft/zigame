-- packages/camera/scripts/camera.lua -- follows the entity named
-- "Player" from behind and above. Only the position moves; the camera's angle
-- is whatever the scene gives it, so re-aim the shot by rotating the Camera.
--
-- Knobs (fields of this entity's Script component): offset (how far back and
-- how high), stiffness (how hard the camera chases) and stiffness_y (softer on
-- purpose, so a jump does not bounce the whole view).

zigame.fields {
  offset = { { 0, 6, 9 }, desc = "metres from the Player: x, up, back" },
  stiffness = { 8, min = 0, max = 60, desc = "how fast the camera catches up across" },
  stiffness_y = { 3, min = 0, max = 60, desc = "how fast it catches up vertically" },
}

function on_update(self, dt)
  local player = zigame.world.find("Player")
  if not player or not player:has("Transform") then return end
  local knobs = self.fields
  local offset = knobs.offset
  local target = player:get("Transform").position
  local pos = self:get("Transform").position
  local k  = 1 - math.exp(-knobs.stiffness * dt)
  local ky = 1 - math.exp(-knobs.stiffness_y * dt)
  self:set("Transform", { position = {
    x = pos.x + (target.x + offset.x - pos.x) * k,
    y = pos.y + (target.y + offset.y - pos.y) * ky,
    z = pos.z + (target.z + offset.z - pos.z) * k,
  } })
end
