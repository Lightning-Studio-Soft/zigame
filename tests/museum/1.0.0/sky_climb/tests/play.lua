-- tests/play.lua -- Sky Climb's play tests (docs/TESTING.md).
-- Run them with `zigame test .`, or ask the agent to.
--
-- The example grew out of the platformer template: the same PlayerController
-- and coin scripts, with fifteen coins, spikes on the ground that send you
-- back to the last flag you touched, a camp flag halfway up and a goal on the
-- summit that ends the climb.

test("the player runs right and stays on the ground, with no script at all", function(t)
  t.load("scenes/main.json")
  t.press("right", 0.5)
  local player = t.entity("Player")
  t.expect_near(player.x, 2.3, 1.2, "half a second of right moves about two metres")
  t.expect_near(player.y, 0.5, 0.3, "and never leaves the ground while running")
end)

test("jump goes up and gravity brings it back", function(t)
  t.load("scenes/main.json")
  t.step(20)
  local ground_y = t.entity("Player").y
  t.press("jump", 0.1)
  t.step(12)
  t.expect(t.entity("Player").y > ground_y + 0.5, "the jump lifts the player off the floor")
  t.step(90)
  t.expect_near(t.entity("Player").y, ground_y, 0.2, "gravity brings the player back down")
end)

test("fifteen coins to find, and running into one collects it", function(t)
  t.load("scenes/main.json")
  t.step(1)
  local score = t.component("Score", "Label")
  t.expect(score:find("Coins: 0 / 15") ~= nil, "fifteen coins in the level, got " .. score)
  -- The nearest coin is at (2, 0.6, -0.5), as in the platformer.
  t.hold("right")
  t.hold("up")
  t.step(40)
  t.release("right")
  t.release("up")
  t.step(10)
  score = t.component("Score", "Label")
  t.expect(score:find("Coins: 1 / 15") ~= nil, "one coin collected, got " .. score)
end)

test("the spikes send the player back to the start flag", function(t)
  t.load("scenes/main.json")
  -- The spikes lie across the ground at x = 5.5, right of the start.
  t.press("right", 1.2)
  t.step(60)
  local respawned = false
  for _, event in ipairs(t.events({ kind = "script_event" })) do
    if tostring(event.detail or ""):find("respawn") then respawned = true end
  end
  t.expect(respawned, "the spikes killed the player and it came back")
  local player = t.entity("Player")
  t.expect_near(player.x, 0, 0.6, "back at the start flag")
end)

test("the summit's flag leads to the win scene", function(t)
  t.load("scenes/main.json")
  t.expect(t.entity("Goal") ~= nil, "a goal on the summit")
  t.expect(t.entity("Camp Flag") ~= nil, "a camp flag halfway up")
  local loader = t.component("Goal", "SceneLoader")
  t.expect(loader:find("scenes/win.json") ~= nil, "the goal opens the win scene, got " .. loader)
end)

test("nothing errors, and the same input always ends in the same state", function(t)
  t.load("scenes/main.json")
  t.press("right", 0.5)
  t.press("jump", 0.1)
  t.step(60)
  local errors = t.events({ kind = "script_error" })
  t.expect(#errors == 0, "no script errors, got " .. #errors)
  local first = t.digest()

  t.load("scenes/main.json")
  t.press("right", 0.5)
  t.press("jump", 0.1)
  t.step(60)
  t.expect(t.digest() == first, "two identical runs digest the same: " .. first .. " vs " .. t.digest())
end)
