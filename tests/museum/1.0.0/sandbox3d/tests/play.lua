-- tests/play.lua -- the 3D sandbox's play tests (docs/TESTING.md).
-- Run them with `zigame test .`, or ask the agent to.
--
-- The sphere is the interesting one: it is a real rigid body, so these
-- assertions are the physics engine's numbers, and they are stable because
-- Jolt is stepped at a fixed 1/60 with cross-platform determinism on.

test("the sphere falls and bounces off the ground", function(t)
  t.load("scenes/main.json")
  local start = t.entity("Sphere")
  t.expect_near(start.y, 3.0, 0.001, "it starts three metres up")

  -- Falling: 0.5 s of gravity is about 1.2 m.
  t.step(30)
  local falling = t.entity("Sphere")
  t.expect(falling.y < start.y - 1.0, "it is falling, y = " .. falling.y)

  -- By a second and a half it has hit the ground at least once and is on its
  -- way back up: never below the radius, never still at the start height.
  t.step(60)
  local bounced = t.entity("Sphere")
  t.expect(bounced.y >= 0.45, "it never sinks through the floor, y = " .. bounced.y)
  t.expect(bounced.y < 2.0, "and it does not go back to where it started")
  t.expect_event("collision_begin", 90)
end)

test("the cube spins and the ground never moves", function(t)
  t.load("scenes/main.json")
  local before = t.component("Cube", "Transform")
  t.step(30)
  local after = t.component("Cube", "Transform")
  t.expect(before ~= after, "the Mover turned the cube")

  local ground = t.entity("Ground")
  t.step(60)
  local later = t.entity("Ground")
  t.expect_near(later.x, ground.x, 0.0001, "the ground is static")
  t.expect_near(later.y, ground.y, 0.0001, "in every axis")
end)

test("two runs of the same scene agree frame for frame", function(t)
  t.load("scenes/main.json")
  t.step(120)
  local first = t.digest()
  t.load("scenes/main.json")
  t.step(120)
  t.expect(t.digest() == first, "the simulation is deterministic: " .. first .. " vs " .. t.digest())
end)

test("nothing errors in the first two seconds", function(t)
  t.load("scenes/main.json")
  t.step(120)
  local errors = t.events({ kind = "script_error" })
  t.expect(#errors == 0, "no script errors, got " .. #errors)
end)

test("the frame is not black", function(t)
  -- Skipped automatically on a machine with no GPU (CI's Linux runner), so the
  -- rest of the file still runs there.
  t.load("scenes/main.json")
  t.step(10)
  t.expect_pixels({}, { luma_min = 0.02 })
end)

test("the sky is up and the metal crate reflects it", function(t)
  -- Skipped on a machine with no GPU, like the test above. The numbers are
  -- 0..1 means over a strip of the 640x360 frame the probe renders.
  t.load("scenes/main.json")
  t.step(1)
  -- Above the ground's far edge is the Environment's sky, not the plain
  -- background (which would read under 0.12 in every channel).
  t.expect_pixels({ x = 100, y = 0, w = 150, h = 16 }, { blue_min = 0.6, red_max = 0.75 })
  -- The metal crate on the left shows the sky's light on its faces instead
  -- of reading black.
  t.expect_pixels({ x = 195, y = 165, w = 40, h = 30 }, { luma_min = 0.3 })
end)
