-- tests/play.lua -- Seedworld's play tests (docs/TESTING.md, docs/PROCGEN.md).
-- Run them with `zigame test .`, or ask the agent to.
--
-- The explorer drops from orbit beside the first ruin the seed placed, facing
-- it: W walks, A/D turn, E digs. The planet is assets/seedworld.gen.json, the
-- ruins assets/ruins.wfc.json, the sky the scene's Environment.

local function landed(t)
  t.load("scenes/main.json")
  for _ = 1, 40 do
    t.step(30)
    if t.var("altitude") == 0 and t.var("nearest_ruin") > 0 then break end
  end
  t.step(2)
end

local function distance(a, b)
  local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
  return math.sqrt(dx * dx + dy * dy + dz * dz)
end

-- The explorer's distance from the planet's centre. Both are roots, so the
-- floating origin moves them together and the difference is the truth.
local function radius_of(t)
  return distance(t.entity("Explorer"), t.entity("Seedworld"))
end

test("the explorer drops from orbit and stands on the ground", function(t)
  t.load("scenes/main.json")
  t.step(2)
  t.expect(t.var("altitude") > 500, "it starts in orbit, got " .. t.var("altitude") .. " m up")
  local start = radius_of(t)
  for _ = 1, 40 do
    t.step(30)
    if t.var("altitude") == 0 then break end
  end
  t.expect(t.var("altitude") == 0, "on the ground after the drop, got " .. t.var("altitude") .. " m")
  -- The planet is 240 m with 20 m of relief: the explorer stands on it.
  local standing = radius_of(t)
  t.expect(standing < start - 500, "it came down from " .. start .. " m to " .. standing .. " m")
  t.expect(standing > 215 and standing < 262, "standing on the surface, " .. standing .. " m from the centre")
end)

test("walking carries the explorer along the ground toward the ruin", function(t)
  landed(t)
  local before = t.entity("Explorer")
  local ruin_before = t.var("nearest_ruin")
  t.hold("Vertical")
  t.step(90)
  t.release("Vertical")
  t.step(1)
  local after = t.entity("Explorer")
  t.expect(distance(before, after) > 10, "a second and a half of walking moves it, got " .. distance(before, after) .. " m")
  t.expect(t.var("nearest_ruin") < ruin_before, "and closer to the ruin it faces: " .. ruin_before .. " -> " .. t.var("nearest_ruin"))
  t.expect(t.var("altitude") == 0, "still on the ground, not floating")
end)

test("walking into the ruin finds it", function(t)
  landed(t)
  t.expect(t.var("ruins_total") >= 3, "the seed placed ruins: " .. t.var("ruins_total"))
  t.expect(t.var("ruins_found") == 0, "none found before walking")
  t.hold("Vertical")
  for _ = 1, 12 do
    t.step(30)
    if t.var("ruins_found") > 0 then break end
  end
  t.release("Vertical")
  t.expect(t.var("ruins_found") == 1, "the ruin ahead is found, got " .. t.var("ruins_found"))
end)

test("digging makes a hole, and the explorer steps down into it", function(t)
  landed(t)
  local before = radius_of(t)
  t.press("dig")
  t.step(2)
  t.expect(t.var("digs") == 1, "the dig is counted, got " .. t.var("digs"))
  -- The hole is dug 2.4 m ahead: walk into it.
  t.hold("Vertical")
  t.step(20)
  t.release("Vertical")
  t.step(1)
  t.expect(radius_of(t) < before - 0.5, "the ground ahead dropped: " .. before .. " -> " .. radius_of(t))
end)

test("the day passes: ten seconds of a six-minute day is forty minutes", function(t)
  t.load("scenes/main.json")
  t.step(1)
  local sky = t.component("Sky", "Environment")
  local start = tonumber(sky:match('"time_of_day":%s*([%d%.]+)'))
  t.wait(10)
  local later = tonumber(t.component("Sky", "Environment"):match('"time_of_day":%s*([%d%.]+)'))
  t.expect_near(later - start, 10 * 24 / 360, 0.02, "hours passed in ten seconds")
end)

test("from orbit the world re-centres on the explorer: the floating origin moved", function(t)
  t.load("scenes/main.json")
  t.step(2)
  local origin = t.component("Origin", "FloatingOrigin")
  local shifts = tonumber(origin:match('"shifts":%s*(%d+)'))
  t.expect(shifts >= 1, "the origin moved off zero, shifts " .. tostring(shifts))
  local explorer = t.entity("Explorer")
  t.expect(math.abs(explorer.x) <= 1024 and math.abs(explorer.y) <= 1024 and math.abs(explorer.z) <= 1024,
    "the explorer is near zero after the re-centre: " .. explorer.x .. ", " .. explorer.y .. ", " .. explorer.z)
end)
