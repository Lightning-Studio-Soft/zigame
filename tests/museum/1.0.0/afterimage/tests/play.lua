-- tests/play.lua -- Afterimage's play tests (docs/TESTING.md, docs/FIGHTING.md).
-- Run them with `zigame test .`, or ask the agent to.
--
-- Two fighters on a stage: Rei (player one, WASD + J K L I) and Kai (player
-- two, the arrows + the keypad). Every rule is in assets/fighters/*.moves.json
-- and the FightStage; `zigame fighter . frames assets/fighters/rei.moves.json`
-- prints each move's frame data from the file and as the game plays it.

local function after_intro(t)
  t.load("scenes/main.json")
  t.step(62) -- the round's 60-frame intro, and a frame to act on
end

-- A text variable, read from the Variables component (t.var answers numbers).
local function banner(t)
  local vars = t.component("Stage", "Variables")
  return vars:match('"name":%s*"banner".-"text":%s*"([^"]*)"')
end

local function close_in(t)
  t.hold("right")
  t.step(60) -- walk in until the push boxes meet
  t.release("right")
  t.step(2)
end

local function health(t, name)
  local fighter = t.component(name, "Fighter")
  return tonumber(fighter:match('"health":%s*(%-?%d+)'))
end

test("the round opens on its banner, then the fighters walk", function(t)
  t.load("scenes/main.json")
  t.step(2)
  t.expect(banner(t) == "ROUND 1", "the intro shows the round, got " .. tostring(banner(t)))
  t.expect(t.var("time") == 99, "a 99-second round")
  local start = t.entity("Rei").x
  t.step(60)
  t.press("right", 0.5)
  t.expect(t.entity("Rei").x > start + 0.3, "half a second of forward walks Rei toward Kai")
  t.expect(banner(t) == "", "no banner while fighting, got " .. tostring(banner(t)))
end)

test("a jab that reaches hits for its damage, and the trace names the move", function(t)
  after_intro(t)
  close_in(t)
  local before = health(t, "Kai")
  t.press("light")
  t.step(12)
  t.expect(health(t, "Kai") == before - 30, "a 5L deals 30, Kai went from " .. before .. " to " .. health(t, "Kai"))
  local hits = t.events{ kind = "fight" }
  t.expect(#hits >= 1, "the hit is in the event trace")
  t.expect(hits[#hits].detail:find('"move":"5L"') ~= nil, "and it names the move: " .. hits[#hits].detail)
end)

test("holding back blocks, and a block deals no damage", function(t)
  after_intro(t)
  close_in(t)
  t.hold("p2_right") -- back, for Kai who faces left
  t.step(2)
  local before = health(t, "Kai")
  t.press("medium")
  t.step(20)
  t.release("p2_right")
  t.expect(health(t, "Kai") == before, "a blocked 5M does no damage")
  local blocks = t.events{ kind = "fight" }
  t.expect(#blocks >= 1 and blocks[#blocks].detail:find('"kind":"block"') ~= nil, "the trace calls it a block")
end)

test("a quarter circle forward and heavy is Rei's Dash Strike", function(t)
  after_intro(t)
  t.hold("right")
  t.step(30) -- into the dash's reach
  t.release("right")
  t.press("down")
  t.hold("down"); t.hold("right"); t.step(1); t.release("down")
  t.press("heavy")
  t.release("right")
  t.step(40)
  local hits = t.events{ kind = "fight" }
  t.expect(#hits >= 1 and hits[#hits].detail:find('"move":"Dash Strike"') ~= nil, "236H came out and connected")
end)

test("light and medium together, up close, is a throw that lands after the tech window", function(t)
  after_intro(t)
  close_in(t)
  local before = health(t, "Kai")
  t.hold("light")
  t.hold("medium")
  t.step(1)
  t.release("light")
  t.release("medium")
  t.step(30)
  local rows = t.events{ kind = "fight" }
  local grabbed = false
  for _, row in ipairs(rows) do grabbed = grabbed or row.detail:find('"kind":"throw"') ~= nil end
  t.expect(grabbed, "the trace has the grab")
  t.expect(health(t, "Kai") == before - 120, "the throw deals 120, Kai went from " .. before .. " to " .. health(t, "Kai"))
end)

test("two controllers: each fights for its own fighter", function(t)
  t.plug_in("First pad")
  t.plug_in("Second pad")
  after_intro(t)
  local rei, kai = t.entity("Rei").x, t.entity("Kai").x
  t.player(2).gamepad("leftx", -1)
  t.step(20)
  t.player(2).gamepad("leftx", 0)
  t.expect(t.entity("Kai").x < kai - 0.2, "the second one's stick walks Kai in")
  t.expect(t.entity("Rei").x == rei, "and leaves Rei where he stood")
  t.player(1).gamepad("leftx", 1)
  t.step(60)
  t.player(1).gamepad("leftx", 0)
  t.step(2)
  t.expect(t.entity("Rei").x > rei + 0.2, "the first one's walks Rei in")
  local before = health(t, "Rei")
  t.player(2).key("west")
  t.step(20)
  t.expect(health(t, "Rei") == before - 30, "Kai's jab, from the second one, lands on Rei")
end)

-- A person's Play begins on the join screen (D50); a play test is dealt its
-- seats unless it asks for the screen, as this one does.
test("the join screen: each pad takes a seat, the round waits, then the fight begins", function(t)
  t.load("scenes/main.json")
  t.plug_in("First pad")
  t.plug_in("Second pad")
  t.join_screen()
  t.step(1)
  t.expect(t.screen("join") ~= nil, "a two-player match begins on the join screen")
  local time = t.var("time")
  t.join_press(2) -- the second pad first: it takes seat 1, Rei
  t.step(30)
  t.expect(t.screen("join") ~= nil, "one seat of two: still picking")
  t.expect(t.var("time") == time, "the world waits while seats are picked")
  t.join_press(1) -- then the first: seat 2, Kai
  t.step(1)
  t.expect(t.screen("join") == nil, "every seat taken: the fight begins")
end)

test("the timer counts down a second at a time once the round starts", function(t)
  after_intro(t)
  t.expect(t.var("time") == 99, "a full timer at the start, got " .. tostring(t.var("time")))
  t.step(60)
  t.expect(t.var("time") == 98, "a second later it reads 98, got " .. tostring(t.var("time")))
end)

test("the same inputs make the same fight: one digest, twice", function(t)
  local function exchange()
    after_intro(t)
    close_in(t)
    t.press("light")
    t.step(10)
    t.hold("p2_down")
    t.press("p2_heavy")
    t.release("p2_down")
    t.step(40)
    return t.digest()
  end
  local first = exchange()
  local second = exchange()
  t.expect(first == second, "the exchange replays to the same digest: " .. first .. " vs " .. second)
end)
