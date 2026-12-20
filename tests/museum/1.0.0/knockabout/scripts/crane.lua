-- scripts/crane.lua -- the tower crane lowers its crate, then lets it go.
--
-- On the crane's hook, which carries the Rope. Two seconds in, the rope pays
-- out (the Rope's winch does the rest); once the crate is down on the ground
-- the rope is let go of, and the crate is cargo like any other. Replicated
-- (Rope.length, Rope.enabled): a client's own rope follows the host's.

local LOWERED = 6.6

function on_start(self)
  self.state.t = 0
  self.state.released = false
end

function on_update(self, dt)
  self.state.t = self.state.t + dt
  if self.state.released or self.state.t < 2 then return end
  if self:get("Rope").length < LOWERED then self:set("Rope", { length = LOWERED }) end
  local crate = zigame.world.find("Cargo 7")
  if crate and crate:get("Transform").position.y < 0.45 then
    self:set("Rope", { enabled = false })
    self.state.released = true
    zigame.emit("crane:released", {})
  end
end
