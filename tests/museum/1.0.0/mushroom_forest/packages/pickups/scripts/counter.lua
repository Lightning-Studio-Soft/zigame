-- packages/pickups/scripts/counter.lua -- the HUD counter. It lives on
-- the "Counter" Label entity, counts the entities tagged "pickup" at start,
-- and listens for "pickup:taken". The Label itself shows the numbers: its text
-- is "Pickups: {coins} / {total}", a binding onto the game's Variables (the
-- "Game" entity), so this script only has to write the variables.
--
-- Knobs: win_text is a field of this entity's Script component; the Labels
-- (text, size, colour, anchor) are in the scene file and the inspector. To
-- count something else, emit "pickup:taken" from your own script -- this file
-- belongs to the package and is not edited.

zigame.fields {
  win_text = { "That is all of them!", desc = "the hint once every pickup is taken" },
}

local function count_pickups()
  local n = 0
  for _, e in ipairs(zigame.world.entities()) do
    if e:has("Tag") and e:get("Tag").value == "pickup" then n = n + 1 end
  end
  return n
end

local function set_hint(text)
  local hint = zigame.world.find("Hint")
  if hint and hint:has("Label") then hint:set("Label", { text = text }) end
end

-- Subscriptions do not survive a hot reload (the closure came from the old
-- version of the file), so on_start and on_reload both come through here.
local function subscribe(self)
  zigame.on("pickup:taken", function(event)
    local s = self.state
    -- Count on from the GAME's number, not this script's own tally: loading a
    -- saved game (the title's Continue) puts `coins` and the pickups back, and
    -- the next pickup must count from there.
    s.taken = (zigame.vars.get("coins") or s.taken) + 1
    s.score = s.score + ((event and event.value) or 1)
    zigame.vars.set("coins", s.taken)
    if s.taken >= s.total and not s.won then
      s.won = true
      set_hint(self.fields.win_text)
      self:set("Label", { color = { r = 0.6, g = 1, b = 0.6 } })
      zigame.log("every pickup taken, score", s.score)
    end
  end)
end

function on_start(self)
  local s = self.state
  s.total = count_pickups()
  s.taken = 0
  s.score = 0
  s.won = false
  -- The Label reads {coins} / {total}; both live in the Game entity's
  -- Variables, so the HUD needs no text written to it at all.
  zigame.vars.set("coins", s.taken)
  zigame.vars.set("total", s.total)
  subscribe(self)
end

function on_reload(self)
  subscribe(self)
end
