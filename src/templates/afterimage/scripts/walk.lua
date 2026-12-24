-- scripts/walk.lua -- Rei on foot, the evening before the fight (docs/STORY.md).
--
-- WASD or the left stick. The film that opens the scene walks her in by itself;
-- while a film or a conversation is on, the players' actions read as up, so
-- there is nothing to ask here about either.

local SPEED = 2.1        -- metres a second: what her walk's feet are made for

-- Where she may stand. The film says when the gate is open ("gate_open").
local function free(x, z)
  if z > 0.9 then return math.abs(x) < 4.4 and z < 16 end          -- the way up
  if z > -1.2 then return zigame.vars.get("gate_open") and math.abs(x) < 1.7 end
  return math.abs(x) < 9 and z > -16                               -- the yard
end

function on_update(self, dt)
  local input = zigame.input
  local x, z = 0, 0
  if input.action("right") then x = x + 1 end
  if input.action("left") then x = x - 1 end
  if input.action("down") then z = z + 1 end
  if input.action("up") then z = z - 1 end

  local walking = x ~= 0 or z ~= 0
  if walking ~= (self.state.walking or false) then
    self.state.walking = walking
    self:set("Animator", { clip = walking and "walk_forward" or "idle", time = 0, speed = 1, loop = true, playing = true })
  end
  if not walking then return end

  local length = math.sqrt(x * x + z * z)
  x, z = x / length, z / length
  local at = self:get("Transform").position
  local to_x, to_z = at.x + x * SPEED * dt, at.z + z * SPEED * dt
  if not free(to_x, at.z) then to_x = at.x end
  if not free(to_x, to_z) then to_z = at.z end
  -- A model's front is +Z: turned round Y until that looks where she goes.
  local half = math.atan(x, z) / 2
  self:set("Transform", {
    position = { x = to_x, z = to_z },
    rotation = { x = 0, y = math.sin(half), z = 0, w = math.cos(half) },
  })
end
