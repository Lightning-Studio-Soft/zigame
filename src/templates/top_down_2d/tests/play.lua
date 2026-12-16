-- tests/play.lua -- the top-down template's play tests (docs/TESTING.md).
-- Run them with `zigame test .`, or ask the agent to.
--
-- The player is a `PlayerController` on a `CharacterBody`: no movement script
-- at all. Everything below presses an ACTION, never a key, so the tests keep
-- passing when the input map in project.json is rebound -- and the same
-- actions are what a gamepad presses.

test("the player walks around the plane with no script at all", function(t)
  t.load("scenes/main.json")
  local start = t.entity("Player")
  t.expect(start ~= nil, "the scene has a Player")
  t.expect_near(start.x, 0, 0.001, "it starts at the centre")

  t.press("right", 0.5)
  local moved = t.entity("Player")
  t.expect(moved.x > 1.5, "half a second of right covers real ground, got " .. moved.x)
  t.expect_near(moved.z, start.z, 0.1, "and does not drift on the other axis")
end)

test("up and down move along z, the way the camera looks", function(t)
  t.load("scenes/main.json")
  t.press("up", 0.4)
  local up = t.entity("Player")
  -- The camera looks straight down with -z up the screen.
  t.expect(up.z < -1, "up moves towards -z, got " .. up.z)

  t.press("down", 0.8)
  local down = t.entity("Player")
  t.expect(down.z > up.z, "down comes back the other way")
end)

test("a gamepad stick drives the player through the same action", function(t)
  t.load("scenes/main.json")
  -- `leftx` is a raw axis a controller reports; project.json's input map binds
  -- it to `Horizontal`, which is what the PlayerController reads. Nothing on
  -- the player mentions a key, a stick or a device.
  t.gamepad("leftx", 1)
  t.step(30)
  local moved = t.entity("Player")
  t.expect(moved.x > 1.5, "half a second of stick covers the same ground, got " .. moved.x)

  -- A stick is analogue: half over is about half the distance.
  t.load("scenes/main.json")
  t.gamepad("leftx", 0.5)
  t.step(30)
  local half = t.entity("Player")
  t.expect(half.x > 0.4 and half.x < moved.x * 0.75,
    "half a stick is about half the ground: " .. half.x .. " vs " .. moved.x)
end)

test("walking onto a pickup collects it", function(t)
  t.load("scenes/main.json")
  t.expect(t.var("coins") == 0, "no pickups taken yet")
  t.expect(t.var("total") == 3, "three to find")
  -- The nearest pickup is at (0, 0.4, 4): straight "down" the screen.
  t.press("down", 1.0)
  t.step(20)
  -- The Counter label reads "Pickups: {coins} / {total}" -- a binding onto these two
  -- game variables, so the counter is the variable (docs/PROJECT_FORMAT.md).
  t.expect(t.var("coins") == 1, "one pickup taken, got " .. tostring(t.var("coins")))
end)

test("the walls keep the player on the plane", function(t)
  t.load("scenes/main.json")
  t.press("right", 4.0)
  local player = t.entity("Player")
  -- The wall's inner face is at x = 6.5 and the capsule is 0.3 wide, so it
  -- stops just short of it. Physics does this now, not a clamp in a script.
  t.expect(player.x <= 6.3, "the wall holds at 6.5 metres, got " .. player.x)
  t.expect(player.x > 5.5, "and it did get all the way there, got " .. player.x)
end)

test("nothing errors over two seconds of play", function(t)
  t.load("scenes/main.json")
  t.press("right", 1.0)
  t.press("up", 1.0)
  local errors = t.events({ kind = "script_error" })
  t.expect(#errors == 0, "no script errors, got " .. #errors)
end)

test("the three enemies walk their own paths, with no script at all", function(t)
  t.load("scenes/main.json")
  local before = t.entity("Enemy")
  t.expect(before ~= nil, "the scene has an Enemy")
  t.step(60)
  local after = t.entity("Enemy")
  t.expect(math.abs(after.x - before.x) > 0.5,
    "a Mover on waypoints covers ground: " .. before.x .. " -> " .. after.x)
  -- It stays on its own row: a waypoint path is a path, not a wander.
  t.expect_near(after.z, before.z, 0.001, "and never leaves its row")
end)

test("walking into the way out opens the win scene, after its fade", function(t)
  t.load("scenes/main.json")
  -- The exit is at (5.5, -5.5): right and up the screen (-z).
  t.press("right", 1.2)
  t.press("up", 1.2)
  -- The fade is 0.6 s, so the swap has not happened the moment it is touched:
  -- a SceneLoader is a transition, not a cut.
  t.expect(t.entity("Finish") ~= nil, "still in the level while the screen fades")
  t.step(60)
  t.expect(t.entity("You win") ~= nil, "the win scene is open")
end)
