-- tests/play.lua -- the platformer's play tests. Run them with
--   zigame test .
-- or ask the agent to (`run_tests`). Every one of them is the same shape:
-- load, inject input, step frames, assert a number. No wall-clock waiting and
-- no randomness, so a pass here means the same thing on every machine.
--
-- The DSL is documented in docs/TESTING.md; `t.press(action, seconds)` presses
-- AND steps through the press, `t.step(frames)` advances without input.

test("the player runs right and stays on the ground, with no script at all", function(t)
  t.load("scenes/main.json")
  local start = t.entity("Player")
  t.expect(start ~= nil, "the scene has a Player")

  -- The player is a `PlayerController` on a `CharacterBody`: every number of
  -- the feel is a field in the drawer, and the physics engine resolves the
  -- platforms. Half a second of acceleration towards 6 m/s is about 2.5 m.
  t.press("right", 0.5)
  local player = t.entity("Player")
  t.expect_near(player.x, 2.3, 1.2, "half a second of right moves about two metres")
  t.expect_near(player.y, 0.5, 0.3, "and never leaves the ground while running")
end)

test("a gamepad stick runs and the A button jumps, through the same actions", function(t)
  t.load("scenes/main.json")
  local ground_y = t.entity("Player").y
  -- Nothing on the player mentions a key or a stick: it reads `Horizontal`
  -- and `jump`, and project.json says what presses those.
  t.gamepad("leftx", 1)
  t.step(30)
  t.expect(t.entity("Player").x > 1.5, "the stick runs it right, got " .. t.entity("Player").x)

  t.gamepad("leftx", 0)
  t.hold("south")
  t.step(2)
  t.release("south")
  t.step(12)
  t.expect(t.entity("Player").y > ground_y + 0.3, "the A button jumps, got " .. t.entity("Player").y)
end)

test("jump goes up and gravity brings it back", function(t)
  t.load("scenes/main.json")
  -- Let it settle onto the floor first: the scene puts it slightly above one.
  t.step(20)
  local ground_y = t.entity("Player").y

  t.press("jump", 0.1)
  t.step(12)
  local rising = t.entity("Player")
  t.expect(rising.y > ground_y + 0.5, "the jump lifts the player off the floor")
  -- The controller says so itself: `jumped` is on the event bus, so a sound or
  -- a dust puff is one reaction row and not a line of Lua.
  t.expect_event("script_event", 30)

  -- Long enough for the whole arc: back on the floor, not through it.
  t.step(90)
  local landed = t.entity("Player")
  t.expect_near(landed.y, ground_y, 0.2, "gravity brings the player back down")
end)

test("running into a coin collects exactly one", function(t)
  t.load("scenes/main.json")
  -- The nearest coin is at (2, 0.6, -0.5); the player starts at (0, 0.5, 2),
  -- so it takes both axes to reach it.
  t.hold("right")
  t.hold("up")
  t.step(40)
  t.release("right")
  t.release("up")
  t.step(10)

  local score = t.component("Score", "Label")
  t.expect(score:find("Coins: 1 /") ~= nil, "one coin collected, got " .. score)
  t.expect_event("script_event", 60)
end)

test("nothing errors and the frame stays inside its budget", function(t)
  t.load("scenes/main.json")
  t.press("right", 1.0)
  t.step(120)
  local errors = t.events({ kind = "script_error" })
  t.expect(#errors == 0, "no script errors, got " .. #errors)

  -- A canary for something going quadratic, not a benchmark: `zigame bench` is
  -- where frame time is actually measured. The budget is generous because the
  -- worst frame is nearly always the first one (scripts loading, physics
  -- bodies being built), and it is MEASURED everywhere but only ASSERTED where
  -- the clock means something -- never on a shared CI runner, whose scheduling
  -- stalls land inside whichever frame was unlucky. The number is logged
  -- either way; t.expect_frame_ms returns it.
  local worst = t.expect_frame_ms(50)
  t.expect(worst > 0, "a frame was measured, got " .. worst)
end)

test("the same input always ends in the same state", function(t)
  t.load("scenes/main.json")
  t.press("right", 0.5)
  t.press("jump", 0.1)
  t.step(60)
  local first = t.digest()

  t.load("scenes/main.json")
  t.press("right", 0.5)
  t.press("jump", 0.1)
  t.step(60)
  t.expect(t.digest() == first, "two identical runs digest the same: " .. first .. " vs " .. t.digest())
end)
