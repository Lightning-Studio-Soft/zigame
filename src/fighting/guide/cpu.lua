-- A CPU opponent: this script on its fighter presses what a person would press.
-- Change its ideas and its odds to your own fighter's moves.

-- A command, frame by frame: "236L" is each direction, then the button with the last.
local function press(queue, command)
  for dir, button in command:gmatch("(%d)(%u?)") do
    queue[#queue + 1] = { dir = tonumber(dir) } -- every button let go, so the next is a fresh press
    queue[#queue + 1] = { dir = tonumber(dir), buttons = button ~= "" and { button } or {} }
  end
end

-- The other fighter: the one on the same stage that is not this one.
local function foe_of(self)
  for _, stage in ipairs(zigame.world.find_with("FightStage")) do
    local fight = zigame.fight.stage(stage)
    if fight.fighter_a == self then return fight.fighter_b end
    if fight.fighter_b == self then return fight.fighter_a end
  end
end

function on_update(self, dt)
  local me, foe = zigame.fight.state(self), zigame.fight.state(foe_of(self))
  if not me or not foe or me.round_state ~= "fight" then return end -- no input counts outside it
  local queue = self.state.queue or {}
  self.state.queue = queue
  if #queue == 0 then
    local gap, roll = math.abs(foe.x - me.x), math.random(90) -- 90 frames: each number comes up about every 1.5 s
    if foe.state == "attack" and gap < 1.6 and roll > 30 then queue[1] = { dir = 4 } -- hold back: block
    elseif gap > 2 and roll == 1 then press(queue, "236L")                          -- from far: a projectile
    elseif gap > 0.9 then queue[1] = { dir = 6 }                                    -- walk in
    elseif roll <= 2 then press(queue, "5L5M")                                      -- two hits that combo
    elseif roll == 3 then press(queue, "2M")                                        -- a sweep
    elseif roll == 4 and me.meter == me.max_meter then press(queue, "236H") end     -- the super
  end
  zigame.fight.set_input(self, table.remove(queue, 1) or {}) -- for the next frame only
end
