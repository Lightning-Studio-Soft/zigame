-- tests/gate.lua -- "The evening before" (scenes/gate.json), played as a person
-- plays it: a film brings Rei to the gate, Kai asks what she wants, the gate
-- opens and the yard is hers. docs/STORY.md takes the scene apart.

local function talk(t, field)
  return t.component("Kai", "Talk"):match('"' .. field .. '":%s*"?([%w%-]+)')
end

-- Read each line for a second and go on; what is asked gets the answer counted
-- from the top. Answers how many lines there were.
local function hear_him_out(t, answer)
  for lines = 0, 12 do
    if talk(t, "state") ~= "on" then return lines end
    t.step(60)
    if talk(t, "offered") ~= "0" then
      for _ = 2, answer do t.press("ui_down") t.step(1) end
    end
    t.press("ui_accept")
    t.step(1)
  end
  error("he never stops talking")
end

-- How often the game heard `name`.
local function heard(t, name)
  local count = 0
  for _, event in ipairs(t.events{ kind = "script_event", max = 200 }) do
    if event.detail:find('"' .. name .. '"', 1, true) then count = count + 1 end
  end
  return count
end

test("she comes up to the gate, says what she wants, and it opens", function(t)
  t.load("scenes/gate.json")
  t.step(60 * 14)
  t.expect(math.abs(t.entity("Rei").z - 3.5) < 0.1, "she stands before the gate, at z " .. t.entity("Rei").z)
  t.expect(t.screen("talk") ~= nil, "Kai speaks")
  t.expect(hear_him_out(t, 1) == 6, "four lines, her answer, two more")
  t.expect(t.var("bold") == 1, "she came to fight")
  t.expect(t.var("gate_open") == 0, "the gate is still shut")
  t.step(60 * 8)
  t.expect(t.var("gate_open") == 1 and heard(t, "gate_open") == 1, "the gate is open, and the game heard it once")

  t.press("up", 3.5)
  t.expect(t.entity("Rei").z < -3, "she walks into the yard, z " .. t.entity("Rei").z)
  t.expect(heard(t, "quest_step") == 1, "the quest's first step is done")
end)

test("the players' keys are the film's until it is over", function(t)
  t.load("scenes/gate.json")
  t.step(10)
  t.press("up", 1)
  t.expect(t.entity("Rei").z == 15, "she has not moved, z " .. t.entity("Rei").z)
end)

test("skipped, the question is still asked, and the evening is where it would have been", function(t)
  t.load("scenes/gate.json")
  t.step(30)
  t.press("ui_back", 1)
  t.step(30)
  t.expect(talk(t, "offered") == "3", "nobody answers for her")
  hear_him_out(t, 2)
  t.expect(t.var("bold") == 0, "she came to look")
  t.press("ui_back", 1)
  t.step(30)
  t.expect(t.var("gate_open") == 1, "the gate is open")

  -- Whoever comes back to him hears something else.
  t.press("right", 1.1)
  t.press("up", 0.4)
  t.press("light")
  t.step(2)
  t.expect(hear_him_out(t, 1) == 1, "one line, and no question")

  t.press("left", 0.9)
  t.press("up", 3.5)
  t.expect(t.entity("Rei").z < -3, "she walks into the yard, z " .. t.entity("Rei").z)
end)
