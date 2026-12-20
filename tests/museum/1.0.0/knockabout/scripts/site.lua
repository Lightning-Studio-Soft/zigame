-- scripts/site.lua -- the job: every piece of cargo on the truck's flatbed.
--
-- On the Game entity. Counts the cargo whose centre is over the flatbed into
-- the `delivered` variable (the HUD shows it), and says so when all of it is
-- there. In a networked match this runs on the host alone and the Variables
-- reach every client with the snapshots (the Game entity is Replicated).

local CARGO = 7
local TRUCK = { min_x = 6.4, max_x = 9.6, min_z = -2.0, max_z = 2.0 }

local function on_flatbed(p)
  return p.x > TRUCK.min_x and p.x < TRUCK.max_x and p.z > TRUCK.min_z and p.z < TRUCK.max_z and p.y < 2.5
end

function on_start(self)
  self.state.done = false
  zigame.vars.set("total", CARGO)
end

function on_update(self, dt)
  local count = 0
  for index = 1, CARGO do
    local cargo = zigame.world.find("Cargo " .. index)
    if cargo and cargo:has("Transform") and on_flatbed(cargo:get("Transform").position) then
      count = count + 1
    end
  end
  if zigame.vars.get("delivered") ~= count then zigame.vars.set("delivered", count) end
  if count == CARGO and not self.state.done then
    self.state.done = true
    zigame.vars.set("message", "Site cleared! Every crate is on the truck.")
    zigame.emit("site:cleared", { cargo = count })
  end
end
