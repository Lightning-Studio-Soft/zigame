-- scripts/explorer.lua -- Seedworld's explorer (docs/PROCGEN.md, docs/TEMPLATES.md).
--
-- The explorer starts in orbit and drops to the ground with no loading screen
-- (the chunks stream as it falls), then walks the round planet: "up" is away
-- from the planet's centre wherever it stands, so W/S walk along the ground,
-- A/D turn, and E digs a hole in front of it. Ruins stand where the seed
-- placed them (assets/ruins.wfc.json): walk into one to find it.
--
-- Everything here is plain numbers and tables in self.state, and the only
-- maths is + - * / and math.sqrt, so the same inputs make the same walk on
-- every machine -- which is what `zigame net host/join` and a replay need.

zigame.fields {
  orbit_seconds = { 2, min = 0, max = 30, desc = "seconds in orbit before the drop" },
  walk_speed = { 7, min = 0, max = 60, desc = "metres per second on foot" },
  turn_speed = { 2.4, min = 0, max = 10, desc = "how fast A and D turn the heading" },
  dig_radius = { 1.8, min = 0.5, max = 6, desc = "metres: the size of a hole" },
  find_distance = { 14, min = 2, max = 100, desc = "metres from a ruin's centre that count as finding it" },
}

-- Half the explorer's height: its centre stands this far above the ground.
local stand_height = 0.95

local function add(a, b) return { x = a.x + b.x, y = a.y + b.y, z = a.z + b.z } end
local function sub(a, b) return { x = a.x - b.x, y = a.y - b.y, z = a.z - b.z } end
local function scale(a, s) return { x = a.x * s, y = a.y * s, z = a.z * s } end
local function dot(a, b) return a.x * b.x + a.y * b.y + a.z * b.z end
local function cross(a, b)
  return { x = a.y * b.z - a.z * b.y, y = a.z * b.x - a.x * b.z, z = a.x * b.y - a.y * b.x }
end
local function length(a) return math.sqrt(dot(a, a)) end
local function normalize(a, fallback)
  local len = length(a)
  if len < 1e-6 then return fallback end
  return scale(a, 1 / len)
end

-- The rotation whose local x, y and z axes are `x`, `y` and `z` (a unit,
-- right-handed basis), as the {x, y, z, w} quaternion a Transform holds.
local function rotation_of(x, y, z)
  local trace = x.x + y.y + z.z
  if trace > 0 then
    local s = math.sqrt(trace + 1) * 2
    return { x = (y.z - z.y) / s, y = (z.x - x.z) / s, z = (x.y - y.x) / s, w = s / 4 }
  elseif x.x > y.y and x.x > z.z then
    local s = math.sqrt(1 + x.x - y.y - z.z) * 2
    return { x = s / 4, y = (y.x + x.y) / s, z = (z.x + x.z) / s, w = (y.z - z.y) / s }
  elseif y.y > z.z then
    local s = math.sqrt(1 + y.y - x.x - z.z) * 2
    return { x = (y.x + x.y) / s, y = s / 4, z = (z.y + y.z) / s, w = (z.x - x.z) / s }
  end
  local s = math.sqrt(1 + z.z - x.x - y.y) * 2
  return { x = (z.x + x.z) / s, y = (z.y + y.z) / s, z = s / 4, w = (x.y - y.x) / s }
end

local function two_digits(n)
  if n < 10 then return "0" .. n end
  return tostring(n)
end

-- The heading kept flat on the ground: its part along `up` taken away.
local function flatten(heading, up)
  local flat = sub(heading, scale(up, dot(heading, up)))
  local fallback = normalize(cross(up, { x = 1, y = 0, z = 0 }), { x = 0, y = 0, z = -1 })
  return normalize(flat, fallback)
end

-- How far from the first ruin the explorer comes down, and how high it starts.
local landing_offset = 36
local orbit_height = 1150

function on_start(self)
  self.state.phase = "landing"
  self.state.orbit_left = self.fields.orbit_seconds
  self.state.heading = { x = 0, y = 0, z = -1 }
  self.state.found = {}
  local sites = zigame.planet.structures()
  zigame.vars.set("ruins_total", #sites)
  zigame.vars.set("status", "In orbit")
  -- Drop from orbit a short walk from the northernmost ruin the seed
  -- placed (the top of the world, where the scene's morning sun is), facing it.
  local ruin, best = nil, -2
  for _, site in ipairs(sites) do
    local up = zigame.planet.up(site)
    if up and up.y > best then ruin, best = site, up.y end
  end
  if ruin then
    local up = zigame.planet.up(ruin)
    local aside = normalize(cross(up, { x = 0, y = 0, z = 1 }), { x = 1, y = 0, z = 0 })
    local beside = add(ruin, scale(aside, landing_offset))
    local land_up = zigame.planet.up(beside) or up
    self.state.heading = flatten(sub(ruin, beside), land_up)
    self:set("Transform", { position = add(beside, scale(land_up, orbit_height)) })
  end
end

local function land(self, position, up, dt)
  -- A moment in orbit first: the whole planet in view, then the drop.
  if self.state.orbit_left > 0 then
    self.state.orbit_left = self.state.orbit_left - dt
    if self.state.orbit_left <= 0 then zigame.vars.set("status", "Landing") end
    return position
  end
  local ground = zigame.planet.ground(position)
  local altitude = 1000
  if ground then altitude = length(sub(position, ground)) end
  -- Fast in orbit, gentle near the ground: a tenth of a second from
  -- anywhere to "almost there", then a soft touch-down.
  local speed = math.max(4, math.min(altitude * 1.6, 480))
  local step = speed * dt
  if ground and altitude - step <= stand_height then
    self.state.phase = "walking"
    zigame.vars.set("status", "Exploring")
    zigame.emit("landed")
    return add(ground, scale(up, stand_height))
  end
  return sub(position, scale(up, step))
end

local function walk(self, position, up, heading, dt)
  local input = zigame.input.player(self:get("PlayerSlot").slot)
  local right = cross(heading, up)
  local turn = input.axis("Horizontal") * self.fields.turn_speed * dt
  heading = flatten(add(heading, scale(right, turn)), up)
  local moved = add(position, scale(heading, input.axis("Vertical") * self.fields.walk_speed * dt))
  local ground = zigame.planet.ground(moved)
  if ground then
    local ground_up = zigame.planet.up(ground) or up
    moved = add(ground, scale(ground_up, stand_height))
  end
  if input.pressed("dig") then
    local spot = add(moved, scale(heading, 2.4))
    local target = zigame.planet.ground(spot) or spot
    zigame.planet.dig(target, self.fields.dig_radius)
    zigame.vars.add("digs", 1)
    zigame.emit("dug")
  end
  return moved, heading
end

local function look_for_ruins(self, position)
  local sites = zigame.planet.structures()
  local nearest_open = nil
  for index, site in ipairs(sites) do
    local distance = length(sub(site, position))
    if not self.state.found[index] then
      if distance <= self.fields.find_distance then
        self.state.found[index] = true
        zigame.vars.add("ruins_found", 1)
        zigame.emit("ruin_found", { index = index })
      elseif nearest_open == nil or distance < nearest_open then
        nearest_open = distance
      end
    end
  end
  zigame.vars.set("nearest_ruin", math.floor(nearest_open or 0))
end

local function follow_camera(position, up, heading, altitude)
  local camera = zigame.world.find("Camera")
  if not camera then return end
  -- Behind and above; far and high from orbit, close on the ground.
  local back = 7 + altitude * 0.25
  local lift = 3 + altitude * 0.45
  local eye = add(sub(position, scale(heading, back)), scale(up, lift))
  local target = add(position, scale(up, 1.2))
  local forward = normalize(sub(target, eye), scale(up, -1))
  local z = scale(forward, -1)
  local x = normalize(cross(up, z), { x = 1, y = 0, z = 0 })
  local y = cross(z, x)
  camera:set("Transform", { position = eye, rotation = rotation_of(x, y, z) })
end

function on_update(self, dt)
  local position = self:get("Transform").position
  local up = zigame.planet.up(position)
  if not up then return end
  local heading = flatten(self.state.heading, up)
  if self.state.phase == "landing" then
    position = land(self, position, up, dt)
  else
    position, heading = walk(self, position, up, heading, dt)
    up = zigame.planet.up(position) or up
    heading = flatten(heading, up)
  end
  self.state.heading = heading
  -- Upright on the planet, facing the heading (-Z forward).
  local right = cross(heading, up)
  self:set("Transform", { position = position, rotation = rotation_of(right, up, scale(heading, -1)) })

  local ground = zigame.planet.ground(position)
  local altitude = 0
  if ground then altitude = math.max(length(sub(position, ground)) - stand_height, 0) end
  -- 0 means standing on the ground: rounded up until the explorer lands.
  if self.state.phase == "landing" then
    zigame.vars.set("altitude", math.max(math.ceil(altitude), 1))
  else
    zigame.vars.set("altitude", math.floor(altitude))
  end
  look_for_ruins(self, position)
  follow_camera(position, up, heading, altitude)

  local sky = zigame.world.find("Sky")
  if sky then
    local hours = sky:get("Environment").time_of_day
    local whole = math.floor(hours)
    local minutes = math.floor((hours - whole) * 60)
    zigame.vars.set("clock", two_digits(whole) .. ":" .. two_digits(minutes))
  end
end
