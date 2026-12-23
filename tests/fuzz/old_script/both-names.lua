return function(entity)
  entity:set("Clasp", { range = 1, reach = 2, distance = 3 })
  entity:set("Grip", { distance = 1, range = 2 })
  zigame.world.set_many(zigame.world.find_with("Clasp"), "Clasp", "range", 4)
end
