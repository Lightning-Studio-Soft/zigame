-- tests/enemy.lua -- the play test that guards "the enemy sometimes falls
-- through the floor" (src/ops/gate13_tests.zig).
-- Run it with `zigame test .` or the `run_tests` tool.
--
-- "Sometimes" is when the player walks up to it: the guard only moves while
-- it chases, so the frame it steps off what it is standing on is the frame the
-- player came within range. The test walks the player there, then watches the
-- guard every frame and names the first one it is below the walkway's top.

local floor_top = 0.0     -- the walkway's surface, level with the ground's
local standing  = 0.5     -- a 1 m capsule standing on it has its centre here

test("the enemy stays on the floor while it chases the player", function(t)
  t.load("scenes/main.json")
  t.expect(t.entity("Enemy") ~= nil, "the scene has an Enemy")
  -- Run east for two seconds and stop at the edge of the ground: close enough
  -- for the guard to notice, and never onto the walkway itself.
  t.press("right", 2.0)
  for _ = 1, 150 do
    t.step(1)
    local enemy = t.entity("Enemy")
    t.expect(enemy.y > floor_top, "the enemy fell through the floor at x = "
      .. string.format("%.2f", enemy.x) .. ": y = " .. string.format("%.2f", enemy.y))
  end
  local enemy = t.entity("Enemy")
  t.expect_near(enemy.y, standing, 0.1, "the enemy is standing on the floor")
  t.expect(enemy.x < 17.5, "and it walked over to the player, got x = " .. enemy.x)
end)

test("the enemy stays where it is while the player is far away", function(t)
  t.load("scenes/main.json")
  t.press("right", 0.5)
  t.step(150)
  local enemy = t.entity("Enemy")
  t.expect_near(enemy.x, 19.5, 0.05, "out of range, the guard does not move")
  t.expect_near(enemy.y, standing, 0.1, "and it stands on the walkway")
end)
