-- A player's script: some of it is the host's, some of it is said as it comes.
local SPEED <const> = 4.5
function on_start(self)
  self.slot = self:get("PlayerSlot").slot
  zigame.net.on_action("throw", function(action)
    local force, at = tonumber(action.data.force) or 0, action.data.at
    if force > 10 then return false, "too far" end
    zigame.world.spawn_prefab("prefabs/ball.json", { x = at.x, y = 1, z = force })
    action.target:set("Health", { current = 3 })
    zigame.cue("whoosh")
  end)
  zigame.on("net_message", function(message) zigame.vars.set("title", message.data) end)
end
function on_update(self, dt)
  local keys = zigame.input.player(self.slot)
  if keys.pressed("fire") then zigame.net.act("throw", nil, { force = 5 }) end
  if zigame.net.is_host() and self.fallen then zigame.vars.add("lives", -1)
  elseif not self.fallen then self:set("MeshRenderer", { visible = true }) end
  zigame.vars.add("steps", 1) -- net-ok: only for the screen
end
