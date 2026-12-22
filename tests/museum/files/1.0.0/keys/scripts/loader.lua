-- Loads a player's save, then saves again, so what the load made of it can be read.
function on_update(self, dt)
  self.state.frames = (self.state.frames or 0) + 1
  if self.state.frames == 2 then zigame.save.read("before") end
  if self.state.frames == 4 then zigame.save.write("after") end
end
