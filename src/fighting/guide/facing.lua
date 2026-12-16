-- A fighter's mirrored clips while it faces left: this script on its model, the child
-- with the Animator.
--
-- The fight turns a model to face its opponent and never mirrors it, so one that
-- holds its guard to one side shows its back to the camera from the other. Export
-- each clip twice, the second mirrored in Blender and named "<clip>_m".
function on_update(self, dt)
  local fighter = zigame.fight.state(self:parent())
  if not fighter or fighter.facing == 1 then return end
  local animator = self:get("Animator") -- the fight has just set its clip for this frame
  self:set("Animator", { clip = animator.clip .. "_m" })
end
