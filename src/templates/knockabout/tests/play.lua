-- tests/play.lua -- Knockabout's play tests (docs/TESTING.md, docs/NETWORKING.md).
-- Run them with `zigame test .`, or ask the agent to.
--
-- A construction site: four wobbly workers (ragdolls that stand on their own),
-- seven pieces of cargo, a truck to load, a wall in the way, a crane lowering
-- the last crate. Player one walks with WASD and grabs with Space; player two
-- on the same keyboard with the arrows and Enter; a slot nobody presses on is
-- a bot that hauls cargo to the truck. Online it is state sync:
-- `zigame net host . --model state_sync`, and `zigame net simulate . --model
-- state_sync` checks it with no second machine.

local function grab_of(t, n, hand)
  return t.component("Worker " .. n .. " " .. hand, "Grab")
end

test("four workers stand up on the site and stay standing", function(t)
  t.load("scenes/main.json")
  t.step(90)
  for n = 1, 4 do
    local p = t.entity("Worker " .. n .. " Pelvis")
    t.expect(p ~= nil, "worker " .. n .. " has a pelvis")
    t.expect(p.y > 0.6, "worker " .. n .. " stands: its pelvis is at " .. p.y)
  end
  local head = t.entity("Worker 1 Head")
  t.expect(head.y > 1.1, "and holds its head up: " .. head.y)
end)

test("WASD walks player one's worker, and the arrows player two's on the same keyboard", function(t)
  t.load("scenes/main.json")
  t.step(30)
  local one = t.entity("Worker 1 Pelvis").x
  local two = t.entity("Worker 2 Pelvis").x
  t.hold("right")
  t.hold("p2_right")
  t.step(60)
  t.release("right")
  t.release("p2_right")
  t.expect(t.entity("Worker 1 Pelvis").x > one + 1.0, "a second of D walks worker one over a metre: " .. one .. " to " .. t.entity("Worker 1 Pelvis").x)
  t.expect(t.entity("Worker 2 Pelvis").x > two + 1.0, "a second of the right arrow walks worker two: " .. two .. " to " .. t.entity("Worker 2 Pelvis").x)
  t.expect(t.entity("Worker 1 Pelvis").y > 0.6, "and it is still on its feet")
end)

test("holding grab near a crate steps up to it and grabs it, and walking away carries it along", function(t)
  t.load("scenes/main.json")
  t.step(20)
  -- Worker one stands 2.5 m right of Cargo 2: walk part of the way, then
  -- grab from where it stands, out of arm's reach (the live drive's finding).
  t.hold("left")
  t.step(8)
  t.release("left")
  t.step(30)
  local start = t.entity("Worker 1 Pelvis").x - 5.5
  local crate = t.entity("Cargo 2").x
  t.expect(start - crate > 1.4, "it stands 1.4 m or more from the crate: " .. (start - crate))
  t.hold("grab")
  t.step(90)
  local held = grab_of(t, 1, "ForearmLeft"):find('"grab":%s*true') ~= nil
  t.expect(held, "grab is on while Space is held")
  local before = t.entity("Cargo 2").x
  t.hold("right")
  t.step(90)
  t.release("right")
  local after = t.entity("Cargo 2").x
  t.expect(after > before + 0.8, "the crate came along: " .. before .. " to " .. after)
  t.release("grab")
  t.step(2)
  t.expect(grab_of(t, 1, "ForearmLeft"):find('"grab":%s*false') ~= nil, "letting go of Space lets go of the crate")
end)

test("a player who grabs out of arm's reach steps up to the crate, then carries it (the live drive's finding)", function(t)
  t.load("scenes/main.json")
  -- Slot 2 is a bot for three seconds (it walks to the pile), then its own
  -- player -- a second machine in a networked match -- takes over: left past
  -- the pile, grab where it stands, then right with grab held.
  t.step(180)
  local p2 = t.player(2)
  p2.hold("left"); t.step(90); p2.release("left")
  p2.hold("grab"); t.step(54)
  p2.hold("right"); t.step(150); p2.release("right")
  local pelvis = t.entity("Worker 2 Pelvis")
  local px, pz = pelvis.x - 5.5, pelvis.z + 1.5
  local nearest = math.huge
  for i = 1, 7 do
    local c = t.entity("Cargo " .. i)
    nearest = math.min(nearest, math.sqrt((c.x - px) ^ 2 + (c.z - pz) ^ 2))
  end
  t.expect(px > -6, "worker 2 walked right: x = " .. px)
  t.expect(nearest < 1.2, "and a crate came with it: the nearest is " .. nearest .. " m away")
  p2.release("grab")
end)

test("a worker who runs into the wall knocks it down", function(t)
  t.load("scenes/main.json")
  t.step(20)
  -- Worker one stands 7 m left of the wall (its parts' x is from its root, at -5.5).
  t.hold("right")
  t.step(480)
  t.release("right")
  -- A broken Breakable is its pieces, each a body of its own ("Wall Piece0" ...).
  t.expect(t.entity("Wall Piece0") ~= nil and t.entity("Wall Piece7") ~= nil, "the wall is rubble: its eight pieces are there")
  local x = t.entity("Worker 1 Pelvis").x - 5.5
  t.expect(x > 1.5, "and worker one went through it: its pelvis is at x = " .. x)
end)

test("the crane lowers its crate to the ground and lets it go", function(t)
  t.load("scenes/main.json")
  t.step(60)
  t.expect(t.entity("Cargo 7").y > 3, "the crate hangs from the crane at first: " .. t.entity("Cargo 7").y)
  t.wait(10)
  t.expect(t.entity("Cargo 7").y < 0.6, "and is on the ground ten seconds later: " .. t.entity("Cargo 7").y)
  local rope = t.component("Crane Hook", "Rope")
  t.expect(rope:find('"enabled":%s*false') ~= nil, "the rope let go of it")
end)

test("with nobody at the controls, the bots load cargo onto the truck and the HUD counts it", function(t)
  t.load("scenes/main.json")
  t.expect(t.var("delivered") == 0 and t.var("total") == 7, "nothing is on the truck at the start")
  t.wait(40)
  t.expect(t.var("delivered") >= 1, "forty seconds of four bots put cargo on the truck: " .. t.var("delivered"))
end)
