# Swarmfall

A valley, a base, and a swarm that behaves like a liquid. Waves come through two gates in the
west, grow every 25 seconds, flood through the gap in the wall (and, where they pile up, over
it) and attack the base. One to four players fly builder drones over the valley, place turrets
on a 4 m grid with the team's credits and fire into the swarm. Every unit destroyed pays a
quarter of a credit. Ten waves; hold the base until the last one is gone.

- `scenes/main.json` — the siege: the title, ten growing waves (about 92,000 units in all).
- `scenes/drill.json` — the short one: no title, one wave of 300, a small base, 400 credits.

## Controls

| | Keyboard | Gamepad |
| --- | --- | --- |
| fly | W A S D | left stick, d-pad |
| build a turret (100 credits) | Space | A |
| fire | F | X, right trigger |
| start / play again | Enter | Start |
| the menu, with your own controls and accessibility | Esc | Back |
| player two on the same keyboard | arrows, keypad 0 builds, keypad Enter fires | a second pad is player two's own slot |

## Playing together

The swarm is never sent over the network: every machine simulates the same swarm from the same
inputs (deterministic lockstep, docs/NETWORKING.md). On one machine:

```
zigame net host . --players 2
```

and on the other, with its own copy of this example:

```
zigame net join . <host-address>:4242
```

Each machine's keyboard and pad drive its own builder. `zigame net simulate . --model lockstep
--latency 150 --loss 5` plays two machines in one process and says whether they stayed in sync,
and how many bytes a second each sent: the lockstep here runs at 30 Hz, as the swarm steps
(`project.json` → `"net": { "tick_rate": 30 }`), about 1.6 KB/s a machine with two players.

## How it is made

Nothing about the swarm is a script. The `Swarm` entity's `Crowd` component walks every unit to
the entity tagged `base` (a flow field over the valley that routes round the walls and every
turret), and its `attack_damage` hurts the base and the turrets (tagged `turret`) its units
reach. Each gate is a `CrowdWaves` spawn point. `scripts/game.lua` keeps score and decides when
it is over, `scripts/builder.lua` flies a builder, `scripts/turret.lua` fires a turret
(`zigame.crowd.nearest` and `zigame.crowd.damage`). Tune any number in the drawer, or ask.

## The swarmling

Every unit is a **swarmling**: a dog-sized six-legged drone with a gunmetal body under a
burnt-orange shell, a glowing visor, a glowing seam down its back and a tail light
(`assets/creatures/swarmling.glb`, 734 triangles). It was made by the engine's art pipeline in
Blender from a description, and the recipe ships with the example: `art/swarmling.json` says what
it is (its parts, legs, materials, paint and clips) and `art/creature.py` builds it, rigs it and
keys its `walk`, `idle`, `attack` and `climb` (a scramble: nose up, front claws reaching and
hooking in turn). Change a number and make it again:

```
zigame blender . run art/creature.py --file art/swarmling.blend --params '{"creature": "swarmling"}' --background
zigame blender . check mesh art/swarmling.blend
zigame blender . check rig art/swarmling.blend
zigame blender . check animation art/swarmling.blend
zigame blender . export art/swarmling.blend
```

The same description makes its **mid-distance level** (`assets/creatures/swarmling_lod.glb`, 308
triangles: the description's `lods.mid` — fewer sides per part, each widened to cover what the
full part covers, one mitred ring at each knee instead of a knob, no mandibles, its twelve parts
kept as closed pieces), with the same rig and the same four clips: from above, the side and the
front its silhouette is within 4 % of the full creature's. Give it the full creature's walk travel (the full build reports it as
`model_metres_per_cycle`) so both walk one set of frames:

```
zigame blender . run art/creature.py --file art/swarmling_lod.blend --params '{"creature": "swarmling", "lod": "mid", "model_metres_per_cycle": 1.1656}' --background
zigame blender . export art/swarmling_lod.blend
```

(docs/ASSETS.md; Blender is set up with `zigame blender .
setup`.)

## A note on drawing

The units are drawn GPU-driven, one draw call for the whole swarm (docs/SCALE.md -> "Drawing"):
the rows go up once a frame and a compute pass culls them. Every field that changes the picture and
not the game is draw-only, so none of it reaches the digest and lockstep is unchanged:
`model: assets/creatures/swarmling.glb` with `walk_clip: walk` and `idle_clip: idle` bakes the two
clips to vertex animation once — a unit walks while it moves, at its own phase, and idles at rest;
`look: model` dresses every unit in the model's own colours and glow (the bloom in the camera's
`PostProcess` makes the accents glow); `attack_clip: attack` makes a unit standing within
`attack_range` of the base or a turret strike at it, and `climb_clip: climb` makes one high on the
pile scramble — both decided on the GPU from where the unit stands, never simulated; past
`lod_distance: 24` m a unit is the mid level (`lod_model`, the same frames at a third of the
triangles), which is what keeps a camera down in the swarm at frame rate; `followers: 3` draws four
units for every one simulated (they trail it out of step, placed on the GPU from its id); and past
`impostor_distance: 140` m a unit is a card baked from the same pose and look.
