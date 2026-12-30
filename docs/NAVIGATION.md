# Navigation

Agents that find their own way: the ground they can walk on is found from what is solid in the level,
and a `NavAgent` walks over it to a place, to somebody, or from point to point. It goes round walls,
up stairs and hills, over jumps and through doors, and round the other agents. `src/nav/`, pure Zig,
the same to the last bit on every machine.

The flat grid of `zigame.nav.find_path` ([SCRIPTING.md](SCRIPTING.md)) is another thing and stays as it
is: a small level of cells that a script describes itself.

A guard on patrol, whole:

```json
{ "id": 4, "name": "Guard", "parent": null, "components": {
  "Transform": { "position": [0, 0.95, 0] },
  "CharacterBody": {},
  "NavAgent": { "points": [ { "position": [8, 0, 0] }, { "position": [8, 0, 12] } ], "wait": 1 } } }
```

No script, and nothing to bake: the ground is built while the level plays, round whoever walks on it.
To send somebody from Lua: `zigame.nav.go_to(guard, player)`.

**When somebody does not get there, ask `nav_report`** ("Seeing it"). It says who is stuck, where the
way ends and what would make one: `the way needs a jump at (9.8, 0.0, 5.2): a jump_far of 2.5 (it has
0.0)`.

## Agents

`NavAgent` on an entity with a `CharacterBody` moves that body, as a `PlayerController` does: gravity,
pushing and being pushed are physics' own. On any other entity it moves the `Transform` along the
ground, which costs less: for a crowd far off, or things without a body.

| Field | What it does |
| --- | --- |
| `target` | an entity to follow; before `points` when both are set. Empty again once that entity is gone, also when a new one gets its id |
| `points` | one is "go there", several (8 at most) are a patrol: `loop` (`loop`, `ping_pong`, `once`), `wait` seconds at each, `next_point` where it is in it |
| `speed`, `acceleration`, `turn_speed` | metres and degrees a second |
| `facing` | `travel` the way it walks, and whom it follows once it stands; `target` whom it follows all the time (also while backing off); `none` leaves it to you |
| `stop_distance` | how near is there, with no wall in between. Give a follower the room it keeps; at the least it stops where the two bodies meet |
| `radius`, `height` | its size; 0 takes the body's, crouched while that crouches |
| `over_ground` | without a body: how high its origin is over its feet. As it comes, −1, it is taken from where the agent first stands, and kept here. A drone is given 2, and put there |
| `jump_far`, `jump_up`, `drop`, `ladders`, `doors` | what it can do beside walking ("Links") |
| `avoid`, `priority` | whether it steps round others, and who gives way: the lower number does |
| `costs` | what ground costs it, over what the `NavArea` says: `mud=5, water=0` |

An agent beside a `Mover` that walks waypoints takes the Mover's points, speed, wait and loop, and walks
round what is in the way instead of straight through it.

**What it tells.** Rows under `reactions` ([PROJECT_FORMAT.md](PROJECT_FORMAT.md)) run on `arrived` (`number`
is the point) and on `loop`, when a patrol starts over or turns round. Two more events go by their names, as
`{"on": "custom", "event": "stuck", …}`: `stuck`, once, when it can't get there or stopped getting on, and
`link` when it leaves the ground: a jump, a ladder, a door. A script hears all four with `zigame.on`. `stuck`
is not the end: it goes on trying, and looks again when the level changes.

**What it is about** (`zigame.nav.state(agent)`, `nav_report`): `idle`, `finding`, `walking`, `crossing` a
link, `arrived` or `stuck`, with a reason: `ground` (still being built), `off_ground` (none is under it, or it
falls), `no_way`, `doorway` (it lets others through, or on or off a link), `blocked`, `waiting` (at a point of
its patrol), `halted` (its `speed` is 0, or it speaks in a conversation).

A target that moves is followed without looking for a new way every tick: only once it is far enough
from where it was. To move an agent yourself for a while (a knock-back) turn `enabled` off; one
without a body is back on the ground as soon as it is on again. A film does that by itself for whoever it
moves ([STORY.md](STORY.md)), and the agent takes up afterwards what it was about: it has not arrived or got
stuck a second time where it had, unless the film put it more than a metre from there, and on a ladder or in a
jump it goes on.

**A character that falls** ([PHYSICS.md](PHYSICS.md)) lies where it fell and is not `stuck`; the others step
over it. Once it stands it goes on in the same way, but from the ground: a fall lets go of the ladder.

To hold one where it is (a stun, a freeze) set its `speed` to 0: it keeps its way, stays on the ladder it is
on, is not `stuck`, and the others go round it. What a script turns while it stands looks that way until it
goes on.

**A game that is loaded** goes on with the patrol at `next_point`, the way round it was going, and who had
arrived or was stuck when it was saved does not say so again. The rest is worked out again: who was on a ladder
or in the air begins on the ground by it. An agent without `Persist` stays where it is, or begins where the
scene has it in a game started anew: what it had told counts only while it stands where it did then, for the
same goal. Somewhere else it says so again, so a quest that waits for it can be done after any load.

## What counts as ground

What is solid, by the rules physics makes its bodies with:

- every `Collider` with a static or kinematic `RigidBody`. A `mesh` is its triangles; a `convex` is the hull
  physics wraps it in, so an arch in the model is filled and nobody walks under it. A `Collider` without a
  `RigidBody` is scenery, to physics and to this.
- a `Terrain`, made by its numbers or from a height map
- the trunks and the rocks a `TerrainScatter` grows on a height map where its rule says `solid`: all of them, whether
  physics has a body stand for one at the moment or not. One whose ground was dug away is gone.
- the copies of a solid `ModelScatter`, and the models a rule grows `whole`: the simpler shape that physics has
  ([PHYSICS.md](PHYSICS.md) → "Solid copies of a model"), so a flat rock is stepped on and a tall one gone round
- the voxels of a `Planet` or a `TerrainVolume` with collision, caves and tunnels included, as fine as bodies stand
  on them wherever the camera is. Where one is set into a height map (`cuts_terrain`), it is the ground there.
- the solid cells of a `Tilemap`, standing up or lying down as the entity does
- a dynamic body, once it lies still: a crate pushed before a door shuts it. One less than 25 cm across is
  stepped over.

Not ground: triggers, whatever has a `CharacterBody` or a `NavAgent`, and what a `Mover` drives. A lift is
no floor to find a way over; place a `custom` link where it goes.

`NavMesh.ignore_layers` names collision layers that are neither ground nor obstacle. A layer a body does
not collide with (`collision.ignore` in `project.json`) is left out for that body.

### When the level changes

A door that opens, a wall that falls, a tunnel that is dug: the tiles that touch it are built again,
nothing else. What moves is taken in once it has stood still for a moment and taken out once it has
left; a door on its way open counts as shut until half a second before it is. Land that a script makes anew
(another seed, height map or rule for what grows there) is the new land for whatever is asked or built from that
moment on. It all goes by ticks, never by the clock, so replays and peers have the same ground at the same tick.
Agents on their way look again when what changed is on it.

## Sizes

A mesh is made for one size of body: `radius`, `height`, how high it steps and how steep it walks. The
last two are the `CharacterBody`'s (`step_height`, `max_slope_deg`) or the level's `NavMesh`. Agents of the
same size share a mesh; a level has eight at most at one time, and a ninth size walks on the mesh of the next
bigger one until one of them has not been needed for ten seconds. A level needs few sizes: round them. A size may
change on the way: a character that crouches (`CharacterBody.crouch`) goes under what it then fits beneath, and
round it once it stands.

One entity with a `NavMesh` says it for the level: the size questions without an agent are about, and

- `cell`: the side of a cell. 0 is a third of the radius, which finds any doorway a quarter wider than the
  body whichever way it is turned. Smaller finds narrower ways and takes longer.
- `ahead`: metres round this entity that are built when the scene starts, before anybody walks there.
- `links`: whether jumps, drops and ledges are found by rule.

Without one everything is at its default.

## Tiles

The ground is built in squares of 64 × 64 cells (8.5 m for a radius of 0.4 m), each on its own: on the
job pool, with the same bytes on any number of threads. A tile is built when an agent comes near or a way
is looked for across it, four a tick, and up to 512 in the first tick of a level. 2,048 are kept for each
size; past that those nobody needed for ten seconds go. So a level may be kilometres across, and memory
goes by where its agents are ("Far goals"): some 10 KB a tile.

Under a floating origin ([PROCGEN.md](PROCGEN.md)) the mesh stays where it is, and nothing is built again
when the origin moves. Agents walk 500 km out as they do at home. Past that they get stuck at walls and steps, as
places on the ground are rounded by 3 cm there, and the log says so once. Without a floating origin every position is
rounded as well, to 8 mm at 100 km: keep a level well within that.

## Links

A link is a way between two places that is not walked. By rule, from every edge of the ground, for the
agents that can take it:

| Kind | Taken by | Needs |
| --- | --- | --- |
| `jump` over a gap | `jump_far` | the metres between the two edges |
| `drop` off an edge | `drop` | the metres down, and `jump_far` when there is a gap |
| `climb` onto a ledge higher than a step | `jump_up` | the metres up |
| `door` | `doors` | a `Door` that is an upright box |

What an agent can do is a number and not a tick box: a cat with `jump_up` 2 and a guard with 0 share a
house, and each finds its own way. A leap found by rule ends at most one tile away: about 7 m.

**Placed**, with a `NavLink`: from `start` to `end`, in metres from the entity, turned with it. Its `kind`
says what the agent does: any of the four above, `ladder`, or `custom`, where the agent stands at the start,
sends the named event `link`, and goes on from the end once the game has taken it there: a portal, a rope, a
lift. It steps off a lift that stops within 2 m of the end, at the same height. A leap that was placed may be
longer than what the agent's number says: whoever placed it knows better. Both ends are places to stand, on or
near walkable ground and not in the face of a wall; `nav_mesh` draws one that leads nowhere dashed red.

**Doors.** An agent opens a shut `Door` in its way and waits for it to be out of the way, as do those behind; one with
a `link` name waits for its switch and is walked through only while it is open. With `doors` off an agent only goes through
open ones. A door that is not an upright box needs a `NavLink` of kind `door`.

**Taking turns.** Nobody passes anybody on a ladder, or in the air over a gap. Whoever comes to one while another
agent is on it the other way waits a step before it (`doorway`), and once somebody has waited for 4 s that end is
next, however many still come to the other one. At one end the nearest gets on first and the others leave it room:
where many go to and fro all the time, one can wait there for minutes. Where somebody comes out through a corridor
for one, the wait is before that, until they are out of it. Whoever is in there already goes first, for 5 s and twice
the time the way to the link takes. On a ladder they stay a body's height apart. With such a corridor at both ends a
crowd can jam, and says `stuck`: `enabled` off for a moment, for the first that says it, frees them all. The player is
no agent: nobody waits for one who is on a ladder.

A `CharacterBody` that jumps is thrown: the speed upward is worked out from its gravity so that it lands
where the link ends. Play the animation on the `link` event.

## Areas

A `NavArea` says what a kind of ground costs a metre: plain ground is 1, a road 0.5, mud 4. A way is the
cheapest, not the shortest. It covers all ground in its box, or with `covers` `own_ground` what this entity's
own `Collider` or `Terrain` gives. `blocked` is ground nobody walks on, and goes before all. Where two others
overlap the smaller one counts.

An agent's own `costs` go before the area's by its `name`: `water=0` never sets foot in the water, `mud=1` does
not mind the mud. Changed while it walks, it takes the better way from there. 62 kinds of ground at most at one
time, a name with two prices being two of them.

## Paths

A way is looked for from polygon to polygon (A*), with what the ground costs, and pulled straight
round the corners it turns at. When none leads there it goes as near as it gets, and the agent says `stuck`
with `no_way` once it is there. Ground that was not built yet is built as the search reaches it. The agent
sets out meanwhile by the best way there is, and goes over to a cheaper one, such as a road to one side, when
the ground for that is there.

The goal is the ground nearest to the `target` that no wall hides it from: a switch is reached in its own room,
across a counter as well. What is solid itself, such as a chest, a closed door or a tower, is reached from every
side, and the agent goes to the one that takes least. Ground is at the goal when it is no farther from it than a
metre and the agent's radius, or than its `stop_distance` where that is more (4 m at most); from a solid thing it
is measured from the sides, up to 12 m from its place. The place of a house can be inside of it: send them by a
point in front of its door.

### Far goals

The way to a goal more than 19 tiles off (160 m for a radius of 0.4 m) is found in stretches of 15 tiles, the
next one while the agent still walks the last. Only a strip of ground along its way is built, however large the
level is. Each stretch ends nearer to the goal than it ever was before: out of a dead end it comes back once, and
at the shore of a sea it stops and says `stuck`.

The way round can be far longer than the goal is off: the only gate is at the other end of the wall. A search
gives up after some 2,000 polygons that brought it no nearer. The agent then goes as near as it knows how to,
and one long look goes on meanwhile, over 65,536 polygons and 1,920 tiles at most: for one agent at a time, a
little every tick. Many who all have such a way to go wait for each other there. Give them `points` at the gate.

## Stepping round each other

Every agent chooses the velocity nearest to the one it wants among those that touch nobody within the
next moment, and both do half of what it takes (reciprocal velocity obstacles: van den Berg, Guy, Lin and
Manocha, *Reciprocal n-body collision avoidance*, 2011). It never steps where there is no ground. What is no agent,
such as the player, is stepped round too, and the agent does all of it.

`priority`: the lower number gives way. A guard captain at 10 walks straight through a crowd of 0, and waits its
turn at a doorway or a ladder like everybody. Standing at its post it lets by who can't get past, and goes back
there. With `avoid` off an agent sees nobody, and nobody it.

### In a crowd

Many sent to one place stand round it: who comes later has arrived when it comes to rest behind those already
there, and moves up when they go. Where nobody gets to the place, a player on a roof, they stand round the
nearest ground to it in the same way, each of them `stuck` with `no_way`, and let through whoever has a way up.
Who is pushed off its place goes back to it. Nobody is ever thrown through a wall by the crowd.

A place somebody else stands on, such as the player on a point of a patrol, is reached beside them: the patrol
goes on, and who was sent there moves up once they are gone.

### Doorways

A doorway for one belongs to one direction at a time. Those who come to it when it is not their turn stand
clear, beside it, and the others come out one by one; then it is their turn, and the more of them wait the
longer it lasts. In a gate wide enough for two they keep to the right when people come both ways, and use all
of it when they don't. To wait for a turn is not to be stuck; when nobody has got through for five seconds it is, and those
who wait say so. A place right before a door is where the others wait: send nobody to stand there.

## A 2D project

With `"physics": "2d"` a level is a side view, and all of this holds in it, with these differences:

- The ground is the top of what is solid: a platform, a step, a slope, the solid cells of a `Tilemap`. How far to
  the front a thing is and how deep do not matter, and an agent keeps its own `z`.
- Colliders are what 2D physics makes of them: turned about `z` alone, and a `mesh` or a `convex` is its box.
  There is no `Terrain` and no voxel ground.
- Jumps, drops and ledges are found to the left and to the right. An enemy with no `jump_far`, `jump_up` or `drop`
  keeps to its own platform.
- Agents go through each other, as there is no way round, bodies or not. Who walks into the player pushes them, unless
  `collide_characters` is off on one of the two.
- Nobody is turned: flip a `Sprite` by the way it moves.
- `nav_report` and `nav_route` draw their map from the side. A metre of floor counts as a square metre.

A game seen from above is not this one: it lies between `x` and `z` with 3D physics, as in the template
`top_down_2d`, and everything holds for it as it is.

## Asking

From Lua, about the ground and the ways on it: `zigame.nav.nearest`, `route`, `distance`, `can_reach`, `random`
and `best_spot`; `go_to`, `stop` and `state` are about one agent ([SCRIPTING.md](SCRIPTING.md) → "Navigation" has
each with what it takes and answers). A place is `{ x =, y =, z = }` or an entity. A way from something solid, such as
a chest, begins on the side of it that takes least, and `random` and `best_spot` look all round it.

`opts` says whose way it is about: `entity` (when `from` is one, it is that), or `radius`, `height`, `jump_far`,
`jump_up` and `drop` for somebody who is not there.

`best_spot` looks round a place for one that is true to all of: `hidden_from` (a place or an array of them,
that must not see it), `sees` (what must be seen from it), `range` (`{ least, most }` metres from the one it is about),
`apart` (metres from the other agents and where they go, 1), within `radius` metres of way (20). `prefer` is
`near` the shortest way, `far` from them, or `close` to them. `height` is how high it will be there: 1 for cover
to crouch behind.

```lua
-- into cover from the player when hurt
function on_start(self)
  zigame.on("hit", function(event)
    if event.source.id ~= self.id then return end
    local player = zigame.world.find("Player")
    local spot = zigame.nav.best_spot(self, { hidden_from = player, radius = 15 })
    if spot then zigame.nav.go_to(self, spot) end
  end)
end
```

What a script asks while the game plays is part of the game: the ground it needs is built there and then (128
tiles a tick), and `random` draws from `math.random`, so a replay is answered alike. Where that is not enough
`can_reach` is `false` for now, and `distance` is `nil` or that of a way round: ask again a tick later, or send
the agent without asking. `can_reach` needs the least ground, as any way will do.
A watch, the console's read-only line and the tools below look at ground of their own, and the game plays on as if
nobody had asked.

`Mover`, `NavAgent.target` and `points` are the way without a script. A point of the patrol is a place like any
other: set it, and the agent goes there.

## Seeing it

- **`nav_report`** (`zigame nav <dir> report`, `/nav_report`): the ground for each size of agent, in how many pieces
  it is, its links by kind, and every agent that has something in its way, with the reason and what would help.
  In a level that does not play it tries every way of every agent and says `ready` or `cut off`: ask it after you
  build a level, before you play it. A way too long for one question counts as `ready`, and the place says so. Looking
  for a reason takes long, so where many can't get there the first are told theirs and the rest are counted
  (`unexplained`): `entity` (`--entity`) asks about one of them. `out` draws a map from above; `floor` picks the storey.
- **`nav_route`** (`zigame nav <dir> route`, `/nav_route`): the way from one place to another, corner by corner, for
  an agent or a size you name, or why there is none.
- **`play_look`** with `"until": "arrived"` (or `stuck`) plays until somebody gets there and shows what it looked like
  ([TESTING.md](TESTING.md) → "Play and look in one call").
- **The `nav_mesh` debug layer** (`set_debug_draw`, `zigame screenshot --debug nav_mesh`, the editor's debug
  menu): the ground in blue, each `NavArea` in its own colour, a bright line where the ground ends, the links, and
  while the level plays each agent (green, amber while it waits, red when stuck) with the way it takes. Where the blue
  stops without a line nobody has needed the ground yet and it is not built, or the picture has no room for more: the
  nearest is drawn first. Ground that was built for an earlier look is drawn too. Over hills the editor draws it a little
  at a time, so the far part can follow a moment later. A screenshot always waits for all of it.

## A level to copy

Two rooms with a door between them, a ramp up to a gallery, a gap to a ledge, and a puddle of mud. The guard
walks round the mud, opens the door, goes up the ramp and comes back; the dog keeps two metres behind; the
climber jumps to the ledge and back. No script.

```json
{ "zigame_scene": 1, "entities": [
  { "id": 0, "name": "Camera", "parent": null, "components": { "Transform": { "position": [0, 16, 17], "rotation": [-0.383, 0, 0, 0.924] }, "Camera": {} } },
  { "id": 1, "name": "Sun", "parent": null, "components": { "Transform": { "position": [0, 10, 0], "rotation": [-0.5, 0.2, 0.1, 0.836] }, "Light": {} } },
  { "id": 2, "name": "Ground", "parent": null, "components": { "Transform": { "position": [0, -0.5, 0], "scale": [24, 1, 14] }, "MeshRenderer": { "mesh": "cube" }, "Collider": { "scaled": true }, "RigidBody": { "motion": "static" } } },
  { "id": 3, "name": "Wall 1", "parent": null, "components": { "Transform": { "position": [0, 1.5, -3.8], "scale": [0.2, 3, 6.4] }, "MeshRenderer": { "mesh": "cube" }, "Collider": { "scaled": true }, "RigidBody": { "motion": "static" } } },
  { "id": 4, "name": "Wall 2", "parent": null, "components": { "Transform": { "position": [0, 1.5, 3.8], "scale": [0.2, 3, 6.4] }, "MeshRenderer": { "mesh": "cube" }, "Collider": { "scaled": true }, "RigidBody": { "motion": "static" } } },
  { "id": 5, "name": "Door", "parent": null, "components": { "Transform": { "position": [0, 1.5, 0], "scale": [0.1, 3, 1.2] }, "MeshRenderer": { "mesh": "cube" }, "Collider": { "scaled": true }, "RigidBody": { "motion": "kinematic" }, "Door": {} } },
  { "id": 6, "name": "Gallery", "parent": null, "components": { "Transform": { "position": [9, 1.2, -4.5], "scale": [6, 2.4, 5] }, "MeshRenderer": { "mesh": "cube" }, "Collider": { "scaled": true }, "RigidBody": { "motion": "static" } } },
  { "id": 7, "name": "Ramp", "parent": null, "components": { "Transform": { "position": [11, 1.107, 0.963], "rotation": [0.189, 0, 0, 0.982], "scale": [2, 0.2, 6.46] }, "MeshRenderer": { "mesh": "cube" }, "Collider": { "scaled": true }, "RigidBody": { "motion": "static" } } },
  { "id": 8, "name": "Ledge", "parent": null, "components": { "Transform": { "position": [2.75, 1.2, -5.5], "scale": [2.5, 2.4, 3] }, "MeshRenderer": { "mesh": "cube" }, "Collider": { "scaled": true }, "RigidBody": { "motion": "static" } } },
  { "id": 9, "name": "Mud", "parent": null, "components": { "Transform": { "position": [-5, 0, 0] }, "NavArea": { "name": "mud", "size": [1.5, 0.5, 3], "cost": 4 } } },
  { "id": 10, "name": "Guard", "parent": null, "components": { "Transform": { "position": [-10, 0.95, 0], "scale": [0.7, 1.9, 0.7] }, "MeshRenderer": { "mesh": "cylinder" }, "CharacterBody": {}, "NavAgent": { "points": [ { "position": [9, 2.4, -4] }, { "position": [-10, 0, 0] } ], "wait": 1 } } },
  { "id": 11, "name": "Dog", "parent": null, "components": { "Transform": { "position": [-9, 0.3, 3], "scale": [0.4, 0.6, 0.4] }, "MeshRenderer": { "mesh": "cube" }, "NavAgent": { "target": 10, "stop_distance": 2, "speed": 4, "radius": 0.3, "height": 0.6 } } },
  { "id": 12, "name": "Climber", "parent": null, "components": { "Transform": { "position": [8, 3.35, -5.5], "scale": [0.7, 1.9, 0.7] }, "MeshRenderer": { "mesh": "cylinder" }, "CharacterBody": {}, "NavAgent": { "points": [ { "position": [2.75, 2.4, -5.5] }, { "position": [8, 2.4, -5.5] } ], "jump_far": 2.5, "wait": 1 } } }
] }
```

`zigame nav . report` (`nav_report`) says `3 agent(s): 3 ready` before anybody plays it. Without the ramp the guard is `cut off`,
because `the way needs a climb`, and so is the climber without its `jump_far`: `a jump_far of 2.0 (it has 0.0)`.

## How the ground is found

The published method of voxel navigation meshes, from the papers and talks on it; the code is our own.

1. **Voxels.** Every solid shape is drawn into columns of cells, each with the exact height of its top: a step
   of 0.30 m is a step of 0.30 m wherever the grid falls.
2. **Open ground.** A cell stays when the middle of the body may be there: a whole radius from what it can't step
   over or walk under, half a radius from the edge of a drop, on ground no steeper than it walks. A slope or a
   stair is a wall to who is beside or under it, and none to who walks up it.
3. **Regions.** The watershed of the distance to the nearest wall, so that a room is one region and a doorway is
   where it ends. No region lies over itself: a spiral stair is several.
4. **Outlines** of the regions, straightened, with the same corners seen from both sides.
5. **Polygons**: a Delaunay triangulation in whole numbers, merged into convex polygons of six corners at most.
6. **Heights** beside them, a number for every cell where the ground is not flat: a polygon over a hill does not
   cut through it.

Storeys lie above each other in one tile. Only additions, products, divisions and square roots are used, and
nothing goes by the clock or by the order of threads: a level, its ground, twenty agents and what is asked about
them are one number, checked on every system and in the browser's build (`src/nav/golden_tests.zig`).

## Over a network

- **Lockstep**: every peer walks the same agents to the same places; nothing is sent.
- **State sync**: the host walks them. A client gets their bodies (`Replicated`) and no `NavAgent`, so a changed
  client can't send one anywhere. One that walks costs a client some 400 bytes a second, one that stands
  nothing. A player who walks by pointing has a `NavAgent` under their `PlayerSlot`: their own game walks it at
  once, the same way as the host, and at a door it waits until it sees the host's open.
- **Rollback**: every peer walks them, as in lockstep. A tick that guessed a player's keys wrong is taken back:
  every way, every turn at a door or a ladder and the ground under them are what they were, and the tick runs again.
  More than 64 MB of agents and of what changes about their ground is refused in a sentence.

## Limits

- One level, one ground: a scene added to another is part of it. Down is −y, as for physics: of a planet its top is ground.
- Under a floating origin give agents points of their own: the waypoints of a `Mover` do not move with it.
- Only what has a `Collider` hides a goal: a `Terrain` and what grows on it do not, nor does rock that can be dug.
- A tile takes a million pieces, one for every body in every cell of it: a tower of 150 floors. Where there is more, such
  as a model of millions of triangles that is its own collider, there is no ground, and the log says where.
- The tiles in work at one time share two million pieces, about a gigabyte, so where they are high fewer are built side
  by side, and that takes longer. On eight threads it begins at 46 floors, or at 12 where agents leap four metres; in a
  running game, which builds four tiles a tick, at 91 or 24. Eight tiles of 140 floors take 6 s that way and 0.8 GB, and
  all at once they would take 1.5 s and 3.7 GB.
