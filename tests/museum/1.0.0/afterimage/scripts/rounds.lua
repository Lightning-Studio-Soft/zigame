-- scripts/rounds.lua -- Afterimage's HUD lines, from the fight (docs/FIGHTING.md).
-- The FightStage runs the rounds; this only turns its live fields into the
-- game variables the HUD's texts show ({time}, {banner}, the wins).

function on_update(self, dt)
  local stage = self:get("FightStage")
  zigame.vars.set("time", stage.time_left)
  zigame.vars.set("wins_a", stage.wins_a)
  zigame.vars.set("wins_b", stage.wins_b)
  local banner = ""
  if stage.phase == "intro" then
    banner = "ROUND " .. stage.round
  elseif stage.phase == "round_over" then
    local rei = zigame.world.find("Rei"):get("Fighter")
    local kai = zigame.world.find("Kai"):get("Fighter")
    if rei.action == "ko" or kai.action == "ko" then banner = "K.O." else banner = "TIME" end
  elseif stage.phase == "match_over" then
    if stage.wins_a > stage.wins_b then banner = "REI WINS"
    elseif stage.wins_b > stage.wins_a then banner = "KAI WINS"
    else banner = "DRAW" end
  end
  zigame.vars.set("banner", banner)
end
