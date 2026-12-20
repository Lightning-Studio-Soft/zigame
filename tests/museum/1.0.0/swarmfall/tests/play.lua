-- tests/play.lua -- Swarmfall's play tests (docs/TESTING.md, docs/SCALE.md).
-- Run them with `zigame test .`, or ask the agent to.
--
-- scenes/main.json is the siege: a title, ten growing waves from two gates.
-- scenes/drill.json is the short one the tests mostly play: no title, one
-- wave of 300 from the west, a base of 250 and 400 credits to spend. Builder 1
-- starts 12 m west of the base; W flies north (-z), S south, A west, D east.

-- A text variable (`t.var` answers numbers): read from the Variables JSON.
local function text_var(t, name)
  local json = t.component("Game", "Variables") or ""
  return json:match('"name":%s*"' .. name .. '".-"text":%s*"(.-)"') or ""
end

local function wait_for_state(t, wanted, seconds)
  for _ = 1, seconds * 2 do
    if text_var(t, "state") == wanted then return true end
    t.wait(0.5)
  end
  return text_var(t, "state") == wanted
end

-- Builder 1 from its start to the gap in the wall (x 8, z 0), facing it.
local function fly_to_gap(t)
  t.key("A", 1.4)
  t.key("S", 0.5)
end

test("the title waits for start, and start opens the gates", function(t)
  t.load("scenes/main.json")
  t.step(2)
  t.expect(text_var(t, "state") == "title", "the siege opens on its title, got " .. text_var(t, "state"))
  t.wait(8)
  t.expect(t.var("alive") == 0, "no wave before start, got " .. t.var("alive"))
  t.press("start")
  t.step(2)
  t.expect(text_var(t, "state") == "playing", "start begins the defence")
  t.wait(7)
  t.expect(t.var("wave") >= 1, "the west gate sent its first wave, wave " .. t.var("wave"))
  t.expect(t.var("alive") >= 1000, "a wave is a thousand and more, got " .. t.var("alive"))
end)

test("the swarm floods through the gap to the base and hurts it", function(t)
  t.load("scenes/drill.json")
  t.step(2)
  t.expect(t.var("base_health") == t.var("base_max"), "the base starts whole")
  t.wait(26)
  t.expect(t.var("base_health") < t.var("base_max"), "the swarm reached the base: " .. t.var("base_health") .. " of " .. t.var("base_max"))
  local hits = t.events { kind = "script_event", max = 400 }
  local from_swarm = 0
  for _, row in ipairs(hits) do
    if row.name == "Base" and row.detail:find('"event":"hit"', 1, true) then from_swarm = from_swarm + 1 end
  end
  t.expect(from_swarm > 0, "each attack is a hit about the base, got " .. from_swarm)
end)

test("a builder flies and builds a turret on the grid, paid from the team's credits", function(t)
  t.load("scenes/drill.json")
  t.step(2)
  t.expect(t.var("credits") == 400, "the drill starts with 400 credits, got " .. t.var("credits"))
  local before = t.entity("Builder 1")
  t.key("A", 0.5)
  local after = t.entity("Builder 1")
  t.expect(before.x - after.x > 7, "half a second west moves it 9 m, got " .. (before.x - after.x))
  t.press("build")
  t.step(2)
  t.expect(t.var("turrets") == 1, "one turret standing, got " .. t.var("turrets"))
  t.expect(t.var("credits") == 300, "it cost 100, credits " .. t.var("credits"))
  local turret = t.entity("Turret")
  t.expect(turret ~= nil, "the turret is in the world")
  t.expect(turret.x % 4 == 0 and turret.z % 4 == 0, "on the 4 m grid: " .. turret.x .. ", " .. turret.z)
  -- The same cell again is refused, and costs nothing.
  t.press("build")
  t.step(2)
  t.expect(t.var("turrets") == 1 and t.var("credits") == 300, "one turret per cell")
end)

test("a turret at the gap kills what comes through, and every kill pays", function(t)
  t.load("scenes/drill.json")
  t.step(2)
  fly_to_gap(t)
  t.press("build")
  t.step(2)
  t.expect(t.var("turrets") == 1, "a turret at the gap")
  t.wait(16)
  t.expect(t.var("kills") > 20, "the turret cut the wave down, kills " .. t.var("kills"))
  t.expect(t.var("credits") > 300, "kills paid: credits " .. t.var("credits"))
end)

test("player two joins by pressing a button, and builds too", function(t)
  t.load("scenes/drill.json")
  t.step(2)
  t.expect(t.var("players") == 1, "one builder to begin with")
  t.player(2).press("build")
  t.step(2)
  t.expect(t.var("players") == 2, "slot 2 joined, players " .. t.var("players"))
  t.expect(t.entity("Turret 2") ~= nil, "player two's turret is in the world")
  -- On one keyboard player two flies with the arrows.
  local before = t.entity("Builder 2")
  t.key("Left", 0.5)
  t.expect(before.x - t.entity("Builder 2").x > 7, "the arrows fly builder 2")
end)

test("with no defence the base falls, and start plays again from wave 0", function(t)
  t.load("scenes/drill.json")
  t.step(2)
  -- A turret far off the swarm's way (north of the base): no defence at all.
  t.key("W", 1.5)
  t.press("build")
  t.step(2)
  t.expect(t.var("turrets") == 1, "a turret off the swarm's way")
  t.expect(wait_for_state(t, "lost", 60), "the undefended base fell, state " .. text_var(t, "state"))
  t.expect(text_var(t, "result") == "The base fell", "game over says so: " .. text_var(t, "result"))
  t.press("start")
  t.step(3)
  t.expect(text_var(t, "state") == "playing", "start plays again")
  t.expect(t.var("base_health") == t.var("base_max"), "the base is whole again: " .. t.var("base_health"))
  t.expect(t.var("alive") == 0, "the old swarm is gone, " .. t.var("alive") .. " left")
  t.expect(t.var("wave") == 0, "and the gates start over")
  t.expect(t.var("turrets") == 0, "and the turrets went with it")
  -- Clearing a turret mid-frame is not an error in its own script.
  local errors = t.events { kind = "script_error", max = 10 }
  t.expect(#errors == 0, "no script failed on the restart: " .. (errors[1] and errors[1].detail or ""))
end)

test("four turrets at the gap hold the drill: the last wave cleared is a win", function(t)
  t.load("scenes/drill.json")
  t.step(2)
  fly_to_gap(t)
  t.press("build")
  t.key("S", 0.25)
  t.press("build")
  t.key("W", 0.5)
  t.press("build")
  t.key("A", 0.25)
  t.press("build")
  t.step(2)
  t.expect(t.var("turrets") == 4, "four turrets, got " .. t.var("turrets"))
  t.expect(wait_for_state(t, "won", 60), "the wave was cleared, state " .. text_var(t, "state") .. ", alive " .. t.var("alive"))
  t.expect(text_var(t, "result") == "The valley held", "game over says so: " .. text_var(t, "result"))
  t.expect(t.var("base_health") > 0, "with the base standing")
end)
