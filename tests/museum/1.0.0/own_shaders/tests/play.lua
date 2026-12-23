-- tests/play.lua -- a coast whose every surface is drawn by the game's own shader, and a test
-- card (scenes/card.json) whose shaders call the engine's functions one by one.
test("the crates fall and come to rest", function(t)
  t.load("scenes/main.json")
  local before = t.entity("Crate 3")
  t.step(300)
  local resting = t.entity("Crate 3")
  t.expect(resting.y < before.y - 1, "the highest one falls, from " .. before.y .. " to " .. resting.y)
  t.step(60)
  t.expect_near(t.entity("Crate 3").y, resting.y, 0.02, "and lies still")
  t.expect(t.entity("Crate 1").y > 0, "none sinks into the sand")
end)

test("a held key moves the walker", function(t)
  t.load("scenes/main.json")
  t.step(30)
  local start = t.entity("Walker")
  t.key("D", 1)
  local now = t.entity("Walker")
  local moved = math.sqrt((now.x - start.x) ^ 2 + (now.z - start.z) ^ 2)
  t.expect(moved > 1, "a second of D walks it, " .. moved .. " metres")
  t.expect(now.y > 0, "on the sand, at y " .. now.y)
end)

test("the shaders compile and no script errs", function(t)
  for _, scene in ipairs({ "scenes/main.json", "scenes/card.json" }) do
    t.load(scene)
    t.step(10)
    -- One that does not compile is unlit magenta: far more red and blue than green.
    t.expect_pixels({ x = 160, y = 200, w = 320, h = 100 }, { green_min = 0.15 })
    local errors = t.events({ kind = "script_error" })
    t.expect(#errors == 0, "no script errors, got " .. #errors)
  end
end)
