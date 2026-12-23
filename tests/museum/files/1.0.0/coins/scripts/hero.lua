-- Version 1 of the game: seven coins, then it is saved.
function on_start(self)
  self.state.coins = 0
end
function on_update(self, dt)
  if self.state.coins < 7 then
    self.state.coins = self.state.coins + 1
    if self.state.coins == 7 then zigame.save.write("one") end
  end
end
