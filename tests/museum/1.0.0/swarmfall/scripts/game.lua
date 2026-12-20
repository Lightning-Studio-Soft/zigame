-- scripts/game.lua -- Swarmfall's rules, on the Game entity: the title, the
-- waves, the team's credits, winning and losing, and playing again.
--
-- The swarm itself is engine data (docs/SCALE.md): the Swarm entity's Crowd
-- walks every unit to the Base and hurts what it reaches; each gate's
-- CrowdWaves sends the waves. This script only switches the gates on and off,
-- keeps score in the scene's Variables (the HUD binds to them) and decides
-- when the game is over. Everything here runs on every machine of a lockstep
-- match from the same inputs, so it reads ACTIONS and keeps its state in plain
-- numbers and strings (docs/NETWORKING.md).

zigame.fields {
  auto_start = { false, desc = "Start at once, with no title screen (the drill)" },
  start_credits = { 300, min = 0, max = 100000, desc = "Credits a game starts with" },
  kill_reward = { 0.25, min = 0, max = 100, desc = "Credits per unit killed" },
}

local players = 4

local function swarm() return zigame.world.find("Swarm") end
local function base() return zigame.world.find("Base") end

-- Every spawn point, in entity order.
local function gates()
  local found = {}
  for _, entity in ipairs(zigame.world.entities()) do
    if entity:has("CrowdWaves") then found[#found + 1] = entity end
  end
  return found
end

-- Whether any player pressed `action` this frame (player two on the same
-- keyboard presses the p2_ keys).
local function anyone_pressed(action)
  for slot = 1, players do
    if zigame.input.player(slot).pressed(action) then return true end
  end
  return false
end

local function set_text(name, value) zigame.vars.set(name, value) end

-- The gates back to their first wave, running or held.
local function reset_gates(self, running)
  for _, gate in ipairs(gates()) do
    local first = self.state.first_delay[gate.id] or 5
    gate:set("CrowdWaves", { enabled = running, wave = 0, next_in = first })
  end
end

local function hold_gates()
  for _, gate in ipairs(gates()) do gate:set("CrowdWaves", { enabled = false }) end
end

-- Units the swarm has lost since this game began.
local function kills(self)
  return zigame.crowd.stats(swarm()).died - self.state.died_before
end

local function begin(self)
  self.state.mode = "playing"
  self.state.died_before = zigame.crowd.stats(swarm()).died
  zigame.vars.set("spent", 0)
  reset_gates(self, true)
  set_text("state", "playing")
  zigame.ui.hide("title")
  zigame.ui.hide("game_over")
  zigame.ui.show("hud")
end

-- Over: the gates stop, the screen says how it went.
local function finish(self, won)
  self.state.mode = won and "won" or "lost"
  hold_gates()
  set_text("state", self.state.mode)
  local wave = zigame.vars.get("wave")
  if won then
    set_text("result", "The valley held")
    set_text("summary", wave .. " waves beaten, " .. kills(self) .. " of the swarm destroyed")
  else
    set_text("result", "The base fell")
    set_text("summary", "Overrun on wave " .. wave .. " after " .. kills(self) .. " kills")
  end
  zigame.ui.show("game_over")
end

-- Play again: every unit and turret gone, the base whole, the gates at wave 0.
local function restart(self)
  zigame.crowd.damage(swarm(), { x = 0, y = 0, z = 0 }, 100000)
  for _, entity in ipairs(zigame.world.entities()) do
    local name = entity.name or ""
    if name == "Turret" or name:sub(1, 7) == "Turret " then zigame.world.destroy(entity) end
  end
  -- A fresh Health (a fallen one stays fallen, by design: docs/SCRIPTING.md).
  local keep = self.state.base_health
  local fort = base()
  fort:remove("Health")
  fort:add("Health", { max = keep, current = keep, invulnerable = 0, destroy_on_death = false })
  zigame.emit("swarmfall:restart")
  begin(self)
end

function on_start(self)
  self.state.mode = "title"
  self.state.died_before = 0
  self.state.first_delay = {}
  for _, gate in ipairs(gates()) do
    self.state.first_delay[gate.id] = gate:get("CrowdWaves").next_in
  end
  self.state.base_health = base():get("Health").max
  hold_gates()
  set_text("state", "title")
  zigame.vars.set("base_max", self.state.base_health)
  if self.fields.auto_start then
    begin(self)
  else
    zigame.ui.show("title")
  end
end

function on_update(self, dt)
  local mode = self.state.mode
  if mode == "title" then
    if anyone_pressed("start") or zigame.input.pressed("p2_build") then begin(self) end
    return
  end
  if mode ~= "playing" then
    if anyone_pressed("start") then restart(self) end
    return
  end

  -- The numbers the HUD shows.
  local stats = zigame.crowd.stats(swarm())
  local wave, total, next_in = 0, 0, nil
  local finished = true
  for _, gate in ipairs(gates()) do
    local waves = gate:get("CrowdWaves")
    if waves.wave > wave then wave = waves.wave end
    if waves.waves > total then total = waves.waves end
    if waves.waves == 0 or waves.wave < waves.waves then
      finished = false
      if next_in == nil or waves.next_in < next_in then next_in = waves.next_in end
    end
  end
  local killed = kills(self)
  local health = base():get("Health").current
  local turrets = 0
  for _, entity in ipairs(zigame.world.entities()) do
    local name = entity.name or ""
    if name == "Turret" or name:sub(1, 7) == "Turret " then turrets = turrets + 1 end
  end
  zigame.vars.set("turrets", turrets)
  zigame.vars.set("wave", wave)
  zigame.vars.set("waves_total", total)
  zigame.vars.set("next_wave", next_in and math.ceil(next_in) or 0)
  zigame.vars.set("alive", stats.alive)
  zigame.vars.set("kills", killed)
  zigame.vars.set("base_health", math.ceil(health))
  zigame.vars.set("credits", math.floor(self.fields.start_credits + killed * self.fields.kill_reward) - zigame.vars.get("spent"))

  if health <= 0 then
    finish(self, false)
  elseif finished and stats.alive == 0 then
    finish(self, true)
  end
end
