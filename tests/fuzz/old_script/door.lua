-- A door that says its engine's old names in every way a script can.
local world = zigame.scenery
local reach <const> = 2.5
local door = zigame.world.locate("Door")

function script:on_frame(dt)
  local hero = zigame.locate("Hero")
  if not hero or not door then return end
  hero:shift(0, 1, dt * 0x1p4)
  door:set("Clasp", { range = reach, digits = { { width = 0.5, shape = "cube" } } })
  local clasp = door:get("Clasp")
  if clasp and clasp.range > 2 and clasp.shape == "cube" then
    say("the \"Clasp\" is " .. clasp.range, [[a long
string]], '\z
      and another', "\u{41}")
  end
  for index, each in ipairs(world.find_with("Clasp")) do
    each:set("Clasp.range", index // 1)
  end
end

local timer = zigame.after(1, function() say("once") end)
timer:stop()
