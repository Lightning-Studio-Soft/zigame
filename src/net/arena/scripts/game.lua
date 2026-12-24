-- The rules only the host runs: coins and barrels come again, mana fills up,
-- and whoever falls gets up at home.
local COINS = 8
local PLACES = {
  { -7, -6 }, { 7, 6 }, { -3, 0 }, { 3, 0 }, { -7, 6 }, { 7, -6 }, { -2, -4 }, { 2, 4 },
  { -5, 3 }, { 5, -3 }, { -2, 4 }, { 2, -4 }, { -8, 0 }, { 8, 0 }, { -5, -3 }, { 5, 3 },
}
local BARRELS = { { -5, -6 }, { 5, 6 }, { -8.5, 3 }, { 8.5, -3 } }

local function place_coin(self)
  if #zigame.world.find_by_tag("coin") >= COINS then return end
  self.next = self.next % #PLACES + 1
  local at = PLACES[self.next]
  zigame.world.spawn_prefab("prefabs/coin.json", { x = at[1], y = 0.6, z = at[2] })
end

local function place_barrels(self)
  for index, at in ipairs(BARRELS) do
    if not zigame.world.find("Barrel " .. index) then
      zigame.world.spawn_prefab("prefabs/barrel.json", { x = at[1], y = 0.6, z = at[2] }, "Barrel " .. index)
    end
  end
end

function on_start(self)
  self.next = 0
  for _ = 1, COINS do place_coin(self) end
  place_barrels(self)
  zigame.every(1, function() place_coin(self) end)
  zigame.every(8, function() place_barrels(self) end)
  zigame.every(0.25, function()
    for slot = 1, 4 do
      local missing = 100 - zigame.vars.get("mana" .. slot)
      if missing > 0 then zigame.vars.add("mana" .. slot, math.min(2, missing)) end
    end
  end)
end

function on_update(self, dt)
  for _, player in ipairs(zigame.world.find_with("PlayerSlot")) do
    if player:get("Health").current <= 0 and not self["down" .. player.id] then
      self["down" .. player.id] = true
      zigame.vars.add("falls", 1)
      zigame.after(2, function()
        local slot = player:get("PlayerSlot").slot
        self["down" .. player.id] = nil
        player:set("Health", { current = player:get("Health").max })
        zigame.physics.teleport(player, { x = slot % 2 == 1 and -8 or 8, y = 0.92, z = slot < 3 and -5 or 5 })
      end)
    end
  end
end
