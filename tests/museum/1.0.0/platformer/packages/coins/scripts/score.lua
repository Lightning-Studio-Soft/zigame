-- packages/coins/scripts/score.lua -- the HUD. It lives on the
-- "Score" Label entity, counts the coins in the scene at start (every entity
-- tagged "coin"), and listens for "coin:collected". The "Hint" label carries
-- the win message and the fall notice.
--
-- Knobs: the two messages are fields of this entity's Script component; the
-- two Labels themselves (text, size, colour, anchor) are in the scene file and
-- the inspector. To score something else, emit "coin:collected" from your own
-- script -- this file belongs to the package and is not edited.

zigame.fields {
  win_text = { "You found every coin!", desc = "the hint once every coin is taken" },
  fell_text = { "Whoops! Back to the start.", desc = "the hint for two seconds after a fall" },
}

local function count_coins()
  local n = 0
  for _, e in ipairs(zigame.world.entities()) do
    if e:has("Tag") and e:get("Tag").value == "coin" then n = n + 1 end
  end
  return n
end

local function refresh(self)
  local s = self.state
  self:set("Label", { text = "Coins: " .. s.collected .. " / " .. s.total })
end

local function set_hint(text)
  local hint = zigame.world.find("Hint")
  if hint and hint:has("Label") then hint:set("Label", { text = text }) end
end

-- Subscriptions do not survive a hot reload, so both on_start and on_reload
-- go through here.
local function subscribe(self)
  zigame.on("coin:collected", function(event)
    local s = self.state
    s.collected = s.collected + 1
    s.score = s.score + ((event and event.value) or 1)
    refresh(self)
    if s.collected >= s.total and not s.won then
      s.won = true
      set_hint(self.fields.win_text)
      self:set("Label", { color = { r = 0.6, g = 1, b = 0.6 } })
      zigame.log("all coins collected, score", s.score)
    end
  end)

  zigame.on("player:fell", function()
    local s = self.state
    if s.won then return end
    set_hint(self.fields.fell_text)
    if s.hint_timer then s.hint_timer:cancel() end
    s.hint_timer = zigame.after(2, function()
      if not s.won then set_hint(s.hint_text) end
    end)
  end)
end

function on_start(self)
  local s = self.state
  s.total = count_coins()
  s.collected = 0
  s.score = 0
  s.won = false
  local hint = zigame.world.find("Hint")
  s.hint_text = (hint and hint:has("Label")) and hint:get("Label").text or ""
  refresh(self)
  subscribe(self)
end

function on_reload(self)
  subscribe(self)
end
