-- tests/play.lua -- the whole game, from the title and back: Play, a level won,
-- the next one opened, game over and Retry, the pause menu's Quit to menu,
-- the options kept. Run them with
--   zigame test .
-- or ask the agent to (`run_tests`). A play test starts with no progress and
-- what it earns is never kept, so these pass whatever the person has played.
--
-- `t.start_game()` is what the game does at launch (the title comes up);
-- `t.press("ui_accept")` presses the focused button, `ui_down` walks the focus;
-- `t.level()`, `t.screen(name)` and `t.progress()` read where the game is
-- (docs/TESTING.md).

-- The title, as a player sees it at launch.
local function title(t)
  t.load("scenes/main.json")
  t.start_game()
  t.step(1)
  t.expect(t.screen("title") ~= nil, "the game starts at its title")
end

-- Play, from the title: the focus starts on it.
local function play(t)
  title(t)
  t.expect(t.screen("title").focus == "PlayButton", "the focus starts on Play, got " .. t.screen("title").focus)
  t.press("ui_accept")
  t.step(2)
end

-- Walk the focus down `count` buttons and press the one it lands on.
local function pick(t, count)
  for _ = 1, count do
    t.press("ui_down")
    t.step(1)
  end
  t.press("ui_accept")
  t.step(2)
end

-- Level 1 is a run to the right: three coins on the way, the flag at 12 m.
local function win_first_level(t)
  t.press("right", 2.6)
  t.step(10)
end

test("Play starts the first level with the HUD up", function(t)
  play(t)
  local level = t.level()
  t.expect(level ~= nil and level.number == 1, "Play starts level 1")
  t.expect(level.name == "First Steps", "level 1 is First Steps, got " .. tostring(level.name))
  t.expect(t.screen("hud") ~= nil, "the HUD is up")
  t.expect(t.screen("title") == nil, "the title is down")
  t.expect(t.var("lives") == 3, "a level starts with three lives")
end)

test("the flag completes the level: the coins and the time are kept, and level 2 opens", function(t)
  play(t)
  t.expect(not t.progress().levels[2].unlocked, "level 2 starts locked")
  win_first_level(t)
  local level = t.level()
  t.expect(level.finished, "the flag completes the level")
  t.expect(t.screen("level_complete") ~= nil, "the complete screen is up")
  local progress = t.progress()
  t.expect(progress.levels[1].completed, "level 1 is completed")
  t.expect(progress.levels[1].best_score == 3, "three coins on the way, got " .. tostring(progress.levels[1].best_score))
  t.expect(progress.levels[1].best_time > 1, "a time is kept, got " .. tostring(progress.levels[1].best_time))
  t.expect(progress.levels[2].unlocked, "level 2 is open")
  t.expect_event("level")

  -- Next level, the first button.
  t.press("ui_accept")
  t.step(2)
  t.expect(t.level().number == 2, "Next starts level 2")
  t.expect(t.var("coins") == 0, "a level starts with no coins")
end)

test("Menu goes back to the title, and Play continues at the first unfinished level", function(t)
  play(t)
  win_first_level(t)
  pick(t, 2) -- Next, Retry, Menu
  t.expect(t.level() == nil, "no level is being played")
  t.expect(t.screen("title") ~= nil, "the title is back")
  t.press("ui_accept")
  t.step(2)
  t.expect(t.level().number == 2, "Play continues at level 2")
end)

test("the pause menu's Quit to menu leaves the level", function(t)
  play(t)
  t.press("pause")
  t.step(2)
  t.expect(t.screen("pause") ~= nil, "Esc or Start pauses")
  pick(t, 3) -- Resume, Restart, Options, Quit to menu
  t.expect(t.level() == nil, "the level is gone")
  t.expect(t.screen("title") ~= nil, "the title is up")
  t.expect(t.screen("pause") == nil and t.screen("hud") == nil, "nothing else is")
end)

test("three falls are game over, and Retry starts the level again", function(t)
  play(t)
  for fall = 1, 3 do
    t.press("left", 1.5)
    t.step(90)
    t.expect(t.var("lives") == 3 - fall, "a fall costs a life, got " .. tostring(t.var("lives")))
  end
  t.expect(t.screen("game_over") ~= nil, "the third fall is game over")
  t.press("ui_accept")
  t.step(3)
  t.expect(t.screen("game_over") == nil, "Retry takes game over down")
  t.expect(t.level().number == 1 and t.var("lives") == 3, "and starts the level again")
end)

test("the level select shows level 2 locked until level 1 is won", function(t)
  title(t)
  pick(t, 1) -- Levels
  t.expect(t.screen("levels") ~= nil, "Levels opens the level select")
  t.expect(t.screen("levels").focus == "Level 1", "the focus is on the first level, got " .. t.screen("levels").focus)
  t.expect(not t.progress().levels[2].unlocked, "level 2 is locked")
  t.press("ui_back")
  t.step(2)
  t.expect(t.screen("levels") == nil and t.screen("title") ~= nil, "back goes back to the title")
end)

test("the options keep the music volume the player chose", function(t)
  title(t)
  pick(t, 2) -- Levels, Options
  t.expect(t.screen("options") ~= nil, "Options opens")
  t.press("ui_down") -- from Volume to Music
  t.step(1)
  t.expect(t.screen("options").focus == "Music.value", "the focus is on Music, got " .. t.screen("options").focus)
  t.press("ui_left")
  t.step(1)
  t.press("ui_left")
  t.step(1)
  local volume = t.progress().volume.music
  t.expect_near(volume, 0.8, 0.001, "two steps down")
  t.expect(t.screen("options").focus == "Music.value", "left changes the volume, not the focus")
end)

test("the same input always ends in the same state", function(t)
  play(t)
  t.press("right", 0.5)
  t.press("jump", 0.1)
  t.step(60)
  local first = t.digest()

  play(t)
  t.press("right", 0.5)
  t.press("jump", 0.1)
  t.step(60)
  t.expect(t.digest() == first, "two identical runs digest the same: " .. first .. " vs " .. t.digest())
end)
