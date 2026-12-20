-- tests/play.lua -- Mushroom Forest's play tests (docs/TESTING.md).
-- Run them with `zigame test .`, or ask the agent to.
--
-- The example grew out of the top-down template: the same PlayerController on
-- a CharacterBody and the same pickup and counter scripts, with a forest of
-- solid trees, five mushrooms, three wolves that bite and a den to reach.
-- Everything below presses an ACTION, never a key.

test("the fox walks through the forest with no script at all", function(t)
  t.load("scenes/main.json")
  local start = t.entity("Player")
  t.expect(start ~= nil, "the scene has the fox (the entity named Player)")
  t.press("right", 0.5)
  local moved = t.entity("Player")
  t.expect(moved.x > 1.5, "half a second of right covers real ground, got " .. moved.x)
  t.expect_near(moved.z, start.z, 0.1, "and does not drift on the other axis")
end)

test("five mushrooms grow here, and walking onto one picks it", function(t)
  t.load("scenes/main.json")
  t.expect(t.var("coins") == 0, "none picked yet")
  t.expect(t.var("total") == 5, "five to find, got " .. tostring(t.var("total")))
  -- The nearest mushroom is at (0, 0.35, 3): straight "down" the screen.
  t.press("down", 1.0)
  t.step(20)
  t.expect(t.var("coins") == 1, "one mushroom picked, got " .. tostring(t.var("coins")))
end)

test("the trees are solid: the fox stops at the old oak", function(t)
  t.load("scenes/main.json")
  -- The oak stands at x = -3, 0.6 m in radius; the fox is 0.3 m. Nothing
  -- clamps the fox: the physics engine stops it.
  t.press("left", 2.0)
  local fox = t.entity("Player")
  t.expect(fox.x > -2.2, "the oak holds at about -2.1, got " .. fox.x)
  t.expect(fox.x < -1.5, "and the fox did walk up to it, got " .. fox.x)
end)

test("a wolf's bite sends the fox back to the start", function(t)
  t.load("scenes/main.json")
  -- Straight up the screen is the wolf that paces the row at z = -3.
  t.press("up", 0.7)
  t.step(60)
  local bites = t.events({ kind = "script_event" })
  local respawned = false
  for _, event in ipairs(bites) do
    if tostring(event.detail or ""):find("respawn") then respawned = true end
  end
  t.expect(respawned, "the fox was bitten and came back")
  local fox = t.entity("Player")
  t.expect_near(fox.x, 0, 0.5, "back at the start on x")
  t.expect_near(fox.z, 0, 0.5, "and on z")
end)

test("the wolves pace their own paths, with no script at all", function(t)
  t.load("scenes/main.json")
  local before = t.entity("Wolf")
  t.expect(before ~= nil, "the forest has wolves")
  t.step(60)
  local after = t.entity("Wolf")
  t.expect(math.abs(after.x - before.x) > 0.5,
    "a Mover on waypoints covers ground: " .. before.x .. " -> " .. after.x)
  t.expect_near(after.z, before.z, 0.001, "and never leaves its row")
end)

test("walking into the den opens the win scene, after its fade", function(t)
  t.load("scenes/main.json")
  -- The den is at (5.5, -5.5): right along the clearing, then up the screen.
  t.press("right", 1.2)
  t.press("up", 1.2)
  t.expect(t.entity("Den") ~= nil, "still in the forest while the screen fades")
  t.step(60)
  t.expect(t.entity("You win") ~= nil, "the win scene is open")
end)

test("nothing errors over two seconds of play", function(t)
  t.load("scenes/main.json")
  t.press("right", 1.0)
  t.press("down", 1.0)
  local errors = t.events({ kind = "script_error" })
  t.expect(#errors == 0, "no script errors, got " .. #errors)
end)
