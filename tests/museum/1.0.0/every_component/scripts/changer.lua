-- scripts/changer.lua -- twice a second: a flash, a hop, a colour and a count.
local COLOURS = { "#06d6a0", "#118ab2", "#ef476f" }

function on_start(self)
  self.state.t = 0
  self.state.n = 0
end

function on_update(self, dt)
  self.state.t = self.state.t + dt
  if self.state.t < 0.5 then return end
  self.state.t = 0
  self.state.n = self.state.n + 1
  self:set("HitFlash", { strength = 1 })
  local p = self:get("Transform").position
  self:set("Transform", { position = { x = p.x, y = 1 + (self.state.n % 3) * 0.25, z = p.z } })
  self:set("MeshRenderer", { material = COLOURS[self.state.n % 3 + 1] })
  zigame.vars.add("gems", 1)
end
