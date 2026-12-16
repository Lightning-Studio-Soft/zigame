-- scripts/enemy.lua -- a guard that stands on the east walkway and walks at
-- the player when the player comes within `range` metres, stopping just short
-- of them. It moves a CharacterBody, so gravity and the floor are the physics
-- engine's business: if there is no collider under its feet, it falls.
--
-- The Phase 13 gate's bug lives in the SCENE, not here (src/ops/gate13_tests.zig).

local speed = 2.5   -- metres per second while it chases
local range = 8     -- how close the player has to be before it notices
local stop  = 0.9   -- how close it walks before it stops

function on_update(self, dt)
  local player = zigame.world.find("Player")
  if not player then return end
  local here = self:get("Transform").position
  local there = player:get("Transform").position
  local dx, dz = there.x - here.x, there.z - here.z
  local distance = math.sqrt(dx * dx + dz * dz)
  if distance < range and distance > stop then
    zigame.physics.move(self.id, { x = dx / distance * speed, y = 0, z = dz / distance * speed })
  else
    zigame.physics.move(self.id, { x = 0, y = 0, z = 0 })
  end
end
