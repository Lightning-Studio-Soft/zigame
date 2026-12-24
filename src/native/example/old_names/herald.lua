function on_start(self)
  self.knight = zigame.world.find("Knight")
end
function on_update(self, dt)
  local team = self.knight:get("Team")
  if team.score == 5 then self.knight:set("Team", { score = 20 }) end
  self:set("Transform", { position = { x = team.side, y = team.score, z = self:get("Room").number } })
end
