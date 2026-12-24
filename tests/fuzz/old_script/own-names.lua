--[==[ A script with names of its own that are the engine's old ones: a
rewrite leaves every one of them. ]==]
local say = print
local handle = { stop = function(self) return self end }
local zigame_too = zigame

local function shift(entity, by)
  ::again::
  by = by - 1
  if by > 0 then goto again end
  return entity.shift and entity:shift(by, 0, 0)
end

function script:on_update(dt)
  local entity = { shift = shift, get = function(_, name) return { range = name } end }
  handle:stop()
  say(entity:shift(3), entity:get("Clasp").range)
  local range = zigame_too.world["locate"]
  repeat
    local each <close> = nil
  until range ~= nil or dt
  return { range = 1, ["Clasp"] = { digits = {} }, say = say }
end
