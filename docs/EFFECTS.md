# Effects

An effect is **one file**: `effects/<name>.effect.json`. A campfire is flames, embers, smoke, a
light that flickers and a crackle; an explosion is a flash, a fireball, debris, a mark on the
floor, a boom and a camera that shakes. The file holds all of it on one time line, with a few
**settings** (a colour, a strength) that a game sets by name.

```json
{
  "about": "A campfire: flames, embers, a warm light and its crackle.",
  "length": 2, "loop": true, "warm": 1,
  "settings": [
    {"name": "strength", "number": 1, "drives": ["flames.rate", "embers.rate", "glow.strength"]},
    {"name": "color", "color": "#ff7a1a", "drives": ["flames.color", "embers.color", "glow.color"]}
  ],
  "emitters": [
    {"name": "flames", "rate": 26, "life": [0.6, 1], "sprite": "fire", "blend": "additive",
     "shape": {"kind": "disc", "radius": 0.22}, "speed": [0.6, 1.1], "size": [0.5, 0.8],
     "color": ["#ff7a1a", "#ff7a1a00"], "glow": 3, "soft": 0.2},
    {"name": "embers", "rate": 9, "life": [1, 2], "sprite": "spark", "blend": "additive",
     "shape": {"kind": "disc", "radius": 0.2}, "speed": [1, 2], "size": 0.03, "stretch": 0.05,
     "color": "#ff7a1a", "glow": 8,
     "forces": [{"kind": "noise", "strength": 5, "scale": 0.6}, {"kind": "push", "to": [0, 1, 0], "strength": 1.5}]}
  ],
  "lights": [{"name": "glow", "offset": [0, 0.5, 0], "color": "#ff7a1a", "strength": 6, "range": 7, "flicker": 0.3}],
  "sounds": [{"name": "crackle", "clip": "made:crackle", "loop": true, "reach": 14}]
}
```


Effects are for the eye and the ear. No particle is part of the game's state: nothing is saved,
hashed or sent but which effect plays, since when and with which seed, and every machine makes the
same particles from that. A game that uses none pays nothing for them.

`ParticleEmitter` (docs/RENDERING.md -> "Particles") is still there and unchanged: one emitter, set
up field by field on an entity. An effect file is the better home for anything with more than one
part, anything played in several places, and anything started from a script.

## Where an effect comes from

A name is looked up in the project first (`effects/<name>.effect.json`, folders allowed:
`traps/spikes`), then in [the ready set](#the-ready-set) every project has. So `fire` plays in a new
project with no file at all, and a file called `fire` takes its place everywhere at once.

By hand, `+` at the top of the drawer ("Add an entity") has **Effect**: a fire that burns at once, until its
`Effect` field names another. A reaction's **play effect** starts one when something happens, and the row says
under itself what `zigame check` would: a name nobody has, or a setting the effect does not know.

## Making one

```
zigame effect <project> make "a small blue campfire without smoke, with violet sparks"
```

(`make_effect` for the agent.) It copies the ready effect nearest to the sentence into
`effects/`, changes what the sentence says is different, draws a [strip](#looking-at-one) of it and
answers what it changed. The same sentence makes the same file every time; to go on from one of the
project's own, name it with `--like`. A name Windows keeps for itself (`con`, `aux`, `nul`) is refused, and
`zigame check` warns of a file that has one. It understands:

| In the sentence | What it does |
| --- | --- |
| what it is: `fire`, `portal`, `a bullet hits a stone wall` | picks the ready effect. What stands before the first `with`, `that` or place says it, and in `a fire portal` the last word does. Where nothing is called by its name, what happens says it: `the ball hits the player`. A word that only hints at one (`warm`, `soft`) picks nothing. `a fire portal` and `a nova of lightning` have the colour of fire and of lightning too |
| where it is and when it plays: `on a stone wall`, `by the water`, `when a heavy monster lands`, `from a burning car` | nothing, not even with a colour in it: the game puts it there and starts it |
| a colour, `dark` or `pale` before it, or stuff with a colour (`ice`, `poison`, `lava`, `a fire portal`) | the file's main colour; a second one its second. Two side by side are one: `navy blue` is navy, `an evil red` red, and `blue-white` lies between; only opposites, as in `red blue`, are two. In `a slash of fire and lightning` the lightning keeps its own |
| `from blue to red` | what it is made of begins in the one colour and ends in the other |
| `tiny`, `large`, `huge`, `3 times as big`; `slow`, `gentle`, `rapid`, `3 times faster`; `faint`, `strong`, `dense`, `heavy rain`, `light rain` | its size, its speed, and how much of it there is |
| `without smoke`, `no light or sound`, `doesn't smoke`, `silent` | takes those parts out |
| `with sparks`, `with thick black smoke`, `and then smoke`, `surrounded by flames`, `less smoke` | changes that part if it has one, else adds it from another ready effect, fitted to this one: its place, its size, as many of it at once, there from the start and over when this one is. What shines takes this one's colour. Fire and lightning keep their own, and so do dust, leaves and drops unless the sentence gives all of it a colour. A part keeps a colour that is said of it (`with violet sparks`), whatever colour the rest is given, here or by a game. Rain, snow and leaves are all round, so nothing small is added at their middle; and what a meteor or a firework plays where it bursts is another effect's file, which stays as it is |
| `rising leaves`, `falling sparks` | which way that part goes |
| `for 3 seconds`, `once`, `endless` | how long it is seen: what ends by itself goes as much faster or slower, what goes on burns for so long and then dies down |

It guesses nothing: a word it has no use for comes back as **not used**, and what is no matter of the
game is left to do in the file. `--like portal` names the effect to start from, `--set "size=2
color=#3388ff"` settles its settings (`size=-1` is refused, as every number no file may have),
`--file whole.json` checks and writes a file you wrote yourself.

It never writes over a file that is there without `--replace`, and a name it finds itself is never that
of a ready effect: `a fire with no smoke` becomes `fire_2`, since a file called `fire` takes the place of
the ready one wherever the project plays it. `--name fire` does just that, and the answer says so.

The ready set is the best place to learn the format: `zigame effect <project> show explosion` prints
the whole file.

## Looking at one

```
zigame effect <project> strip explosion --frames 8 --set "color=#33ff66" --light night
```

(`effect_strip` for the agent.) A row of pictures from the start of the effect until nothing of it
shows any more, or for `--seconds`, on a small stage: a floor, a wall behind it and a post as high as a
person. The camera stands as near as it can with all of the effect in the picture. The light is dusk for
what shines and day for the rest, or `--light day|dusk|night`. A setting the effect does not have is
refused, with those it has. A weapon's
trail is swung and a fireball is thrown (`--motion still|swing|fly`); rain, snow and leaves are seen from
inside. `--simple` draws it as a browser does ([below](#in-a-browser)). The sheet is written to
`.zigame/captures/effects/<name>.png`.

What its numbers show to be wrong is said in words: nothing shows, or only after a while; it is faint;
its colour is lost in white; it never ends; it loops with a hole. (`--json` has the numbers: how much of
each picture the effect covers, how much it changes it there, how much is burnt out to plain white.)
Look at the picture as well: no number says whether it is beautiful, whole or too short.

`zigame effect <project> check` reads every effect file and opens every picture it names. It says the
line and the column where a file breaks off and what is wrong there, the field that has a wrong value,
the nearest name for one that is misspelt, and a picture that is torn or larger than any use. `zigame
check` says the same, and looks at who plays them too: at each `Effect` and `play_effect` row of the
scenes with the settings it gives, and at the effect and the bone in the name of each animation's event.

## Playing one

| From | How |
| --- | --- |
| an entity | the `Effect` component ([below](#on-an-entity)) |
| a script | `zigame.effects.play("fire", self)` (docs/SCRIPTING.md -> "Effects") |
| a reaction row (`Trigger`, `Timer`, `Health`...) | `do: play_effect`, `target`: the effect's name, `value`: `size=2 color=#66ccff`. An empty `target` plays the entity's own `Effect` again |
| an animation's event | an event called `effect:<name>`, or `effect:<name>@<bone>`: `effect:dust@foot.L` |
| the engine's own code | `effects.play(world, &.{ .name = "slash", .entity = caster, .bone = "hand.R" })` |

In a game made with 1.0 an animation's event plays nothing until you turn `animations_play_effects` on
("Behaviour" in docs/PROJECT_FORMAT.md). An event's name has room for 95 plain letters. One that is
longer is left out of its state machine, and the character moves all the same; the log and
`zigame check` say which. An effect whose bone the model does not have plays at the entity's own place,
and both say that too.

### On an entity

```json
{"Transform": {"position": [0, 0, 0]}, "Effect": {"effect": "fire", "size": 1.5, "color": [0.2, 0.5, 1, 1]}}
```

`playing` turns off by itself when an effect that ends has ended, and turning it on plays it again: also
while the last one is still fading, which then finishes beside the new one. `age` is how long it has
played, so a save, a rollback and a player who joins late see an explosion half over. `starts` counts how
often it began; the engine sets it. `target` is the entity a beam ends at. The rows of `settings` set what
the file declares. The whole component: docs/PROJECT_FORMAT.md -> "Components".

## Settings a game sets

Every effect has `size`, `speed`, `target`, `seed` and `weather_wind` without declaring them. The file adds up to
eight of its own, each a number or a colour, and says what each one **drives**:

- A **number** multiplies what it drives by *value / its own number*: with `"number": 1`, setting 2
  doubles the rate, the radius or the brightness it drives.
- A **colour** recolours what it drives: the colour the file calls the main one becomes exactly the
  new one, and every other turns with it, so a white core stays white and a dark edge stays dark.

Call the main ones `color` and `strength`: the component's fields of those names, a skill and a
time line all set them.

What the effect's particles play ([below](#an-effect-that-plays-another)) has each of these settings too,
when its own file declares one of that name. So a setting may drive nothing in the file itself.

## Numbers, curves and colours

| | Written as |
| --- | --- |
| **range** | `1.5`, or `[1, 2]`: each particle picks its own |
| **curve** | `1`; `[0, 1, 0]`, values spread evenly from birth to death; or `[[0, 0], [0.2, 1], [1, 0]]`, each at its moment. It runs smoothly between them and never past them |
| **colour** | `"#ff7a1a"`, `"#ff7a1a80"` (the last two digits are how solid it is), or light as `[r, g, b]` |
| **colours** | a colour, colours spread evenly, or `[[0, "#ffffff"], [0.3, "#ff8800"], [1, "#00000000"]]` |

`glow` is how bright the light is: past 1 it blooms where the camera has a `PostProcess`, and a `mesh`
particle, which is lit like the world up to there, begins to shine by itself.

**Over life, and by speed.** `color`, `size_over_life`, `glow_over_life` and `heat_over_life` go by a
particle's age. `by_speed` multiplies them by how fast it is:

```json
"by_speed": {"speed": [1, 9], "color": ["#ff3a08", "#ffffff"], "glow": [0.2, 1]}
```

is white and bright at nine metres a second, red and dim at one. So a spark darkens where it strikes the
floor, not at an age set beforehand, and what whirls is brightest where it is fastest. The speed counts
at the effect's own size: played twice as large, it looks the same.

## Where particles start

An emitter makes `rate` particles a second, a `burst` at once (again every `burst_every`) and
`per_metre` for each metre it is moved, inside its `shape`: a point, a line, a disc, a ring, a ball, a
box, a cone, or

- `mesh`: all over the skin of a model, the entity's own when the shape names none. It follows the
  entity and its size, not its animation;
- `skeleton`: along the bones of the character the effect is on, as they are now: a burning man.
  `"bones": "arm"` takes only the bones with that in their name.

`"where": "target"` starts them where the game aims the effect: the sparks at the end of a ray.

An emitter can live off another's particles instead: `"parent": {"emitter": "rocket", "on": "death",
"count": 60}` bursts where each one dies, `hit` where it lands, `birth` where it starts, and `alive`
leaves a trail of `rate` a second behind each.

A particle is a `sprite` that faces the camera (or lies flat with `"facing": "up"`, or stands the way
the effect looks with `front`), a small `mesh` lit like the world, or a `trail`: the line it leaves.

## An effect that plays another

A particle can start a whole effect where it lands:

```json
{"name": "rock", "burst": 1, "life": 1.5, "offset": [-6, 15, -4], "direction": [6, -15, 4], "speed": 20,
 "draw": "mesh", "mesh": "sphere", "collide": "ground", "on_hit": "die",
 "plays": {"effect": "explosion", "size": 1.7}}
```

At the moment this rock strikes the ground `explosion` begins there, standing on what was struck, with
everything it has: fire, light, bang, scorch and jolt. `on` says when: `hit` each time a particle lands,
`death` where it ends (a rocket that bursts), `birth` where it appears. An emitter that draws nothing
(`"size": 0`) and plays on `birth` strews an effect about: `meteor_shower` is no more than that, with
`meteor`.

- **It goes with the effect it came from.** It plays at that effect's size times `size`, at its speed and
  with its target. A setting both files have is handed on: a colour as it is, a number turned up or down
  by as much as the game turned it. So a blue meteor ends in a blue blast.
- **One that loops goes once through.**
- **There are limits**, and what is over them is left out: `most` at once for an emitter (8 unless the file
  says otherwise), 256 in all, and three from one another: a rock's blast, the stones that throws, the dust
  those raise. A scorch that still lies there is in nobody's way: it does not count for `most`, and the
  oldest one goes when all 256 are taken.
- **Nothing of the game may hang on it.** Where a stone of an effect lands is a matter of the picture. So no
  script is told when what it plays begins or ends, and `zigame.effects.count()` leaves it out. A blast that
  hurts somebody is played by the game. Stopping the effect at once takes what its particles played along;
  when it ends by itself, they finish.

An emitter with `plays` runs on the processor ([how it runs](#how-it-runs)): it is for the few that deserve
an effect of their own. A hundred thousand sparks that each leave smoke are a `parent`'s.

## Forces

`push` and `pull` add speed; `wind`, `vortex` and `noise` are **air** that carries what floats in
it. `noise` is air that curls and never runs together, so smoke in it folds without clumping. A
`vortex` holds what it carries on its circle, and its `inward` and `lift` make a funnel. `grip` is
how firmly the air holds: 1 is a stone, 10 a feather. A `pull` with `"toward": "target"` draws
particles to whatever the game aims the effect at.

**The weather's wind** (`Weather`, docs/RENDERING.md -> "Weather") takes along what has a `drift`: smoke
trails off, sparks fly, leaves blow past. What keeps its place leans instead, with its foot where it was:
a flame (`"space": "effect"`) and a live box of fire or smoke. What has no `drift` minds no wind, so
magic about a hero is not blown away. The ready fires, smokes, dust, snow and leaves have one.
`weather_wind` on the `Effect` component, or among what a script or a row gives, is the share of the wind
an effect is in: 0 is indoors. Rain, snow and storms over a whole scene are the `Weather`'s own; the ready
`rain` and `snow` fall on one place, under a magic cloud or in a snow globe.

`collide` stops particles at the `ground` (the height the effect stands at), at the game's own
colliders (`physics`), or at whatever the camera sees (`screen`: a hundred thousand of them, for sparks
that jump down a stair the game never told it about).

## Lit smoke

`"lit": 1` shades a sprite by the scene: its sun with its shadows, its lamps, its sky. The built-in
`smoke` and `blast` hold six pictures of each frame, lit from six sides, so a puff has a bright and a
dark side that turn with the light, and a lamp inside it shines through. A PNG of your own gets its
shape from a `normal` map. An effect shows 1,024 pixels a side of a picture at most; one of more than
8,192 is not opened.

**A cloud shades itself.** What one emitter has in the air counts as one soft cloud, so a puff on the
far side of a thick column gets less of the sun, one near the floor less of the sky, and a lamp in the
smoke lights what is round it. Pale smoke passes more of the light on than black smoke does. It hides
what lies behind it in the same way: a beam, lightning or a trail shines through as far as the smoke
before it lets it. A single puff and a thin haze are left as they are. There is nothing to set: how
thick it is follows from how many puffs there are, how large and how solid.

`fire` and `blast` also hold **heat**: how hot each point is, which `heat` turns into colour, from the
coolest to the hottest, while `color` stays the colour of the cold smoke. `heat_over_life` lets it burn
out.

**It stands in the scene's air and shade.** Fog, haze, light shafts and the sky's own air lie before a
puff, a spark or a beam as they do before a wall as far off, and what stands between it and the sun, a
lamp or a spot shades it. A lamp that throws no shadow (docs/RENDERING.md -> "More lights with shadows")
shines through walls on smoke as it does on the floor.

**Where light bounces** (`bounced_light`, docs/RENDERING.md -> "Bounced light") smoke and live fire take
what comes from all around from the light there, as the walls do, and not from the sky: in a closed room
they are as dark as the room.

A picture with many frames is a `sheet`: `columns`, `rows`, and how it is played (`once` over a life,
`loop`, or one `random` frame each). Frames flow into each other.

**No wall or floor cuts it in a line.** What turns to the camera stands for something round: a glow or a
puff for a ball as large as its picture, a beam or a trail for a round rod. Where a floor, a table or a
post is inside that ball it fades, from all of it at its middle to nothing where the ball ends. So what is
half in the floor shows its upper half and a soft foot, what stands behind its middle takes nothing of it,
and it never lies over anything the ball does not reach. What hides its middle hides it as it hides
anything flat, and what a wall hides altogether costs nothing to draw. A middle a hand's breadth in the
wall, as that of a flash where a bullet hit is, is still seen. What does not turn to the camera (`facing`
front or out, a ribbon) ends at the floor, and fades over 0.15 of its own size before that line. What lies
along a wall is cut nowhere and does not fade. With `"soft": 0.4` any of them fades over the last 40 cm
before the wall instead, as a dome that ends at the ground does; `"soft": 0` is cut hard. What is `facing`
up lies on the ground, and is cut where the ground rises through it. Its picture, like that of a mark, is
read along the slant it is seen at, so the lines of a circle stay apart from a person's height too.

## Beams

A beam runs from the effect to its target: a ray, or lightning with `jagged` (how far it jumps off the
straight line), `strikes` a second and side `branches`. `scroll` moves its picture along it. With
`"blend": "alpha"` and `sag` it is a rope or a tentacle.

Its ends are round, as its sides are soft: the light goes on past each by half the width, so a beam
begins half its width before `from`. A side branch ends in a point. With another picture as `sprite` it
ends where the file says, in a straight line, and the picture is seen to its end.

## Ribbons

A ribbon is the band between two points of what moves, `from` the root of a blade `to` its tip, for the
last `seconds` of its path. Put the effect on the weapon or on the hand (`bone`), and the band follows
the swing however fast it is. With `"sprite": "beam"` it is a band of light, whose oldest end is round, and
so is its newest once what drew it has stopped: within what the blade swept, never past it.

## Heat and shock waves

`distort` bends the picture behind a particle or a ribbon instead of covering it: the air over a fire,
the edge of a blast. The sprite's shape says where and which way. What is nearer than the particle
stays as it is.

## Shakes

A shake moves the camera by up to `strength` metres when it is right beside the effect, less with
distance, and nothing past `reach`. All shakes together stay under a metre and 14 degrees, however
many bombs go off. It moves only the picture: the game's own camera, and what a click hits, stay where
they are.

Some players cannot bear a shaking or flashing picture. Every effect follows what they chose for
themselves (docs/CONTROLS.md → "The options"): `shake`, and `flash` for the light over the whole
picture, for the large white star at the start of a blast, and for the lights an effect puts into the
world. With no flash at all the light of a shot is gone, that of an explosion swells and fades weakly, a
flame's no longer flickers, and a light that stays on for three seconds or more is what it was. A game
with a slider of its own calls `zigame.effects.shake_share(0.3)` and `zigame.effects.flash_share(0)`: the
two shares multiply.

## Screen effects

`screens` change the whole picture for a moment: a `flash`, a coloured `edge`, a `tint`, a `blur` away
from the effect, colours that `split`, `grey`. They weaken with distance (`reach`). The strongest four
show at once.

## Smoke and fire

A part of `fluids` is a box of air with smoke and fire in it that really flow: the graphics card moves
the air cell by cell, heat rises, fuel burns and swells, smoke folds and thins. It is lit by the scene
and hides what stands behind it.

```json
{
  "length": 4, "loop": true,
  "fluids": [{
    "name": "flames", "size": [2, 3.2, 2], "cells": 96, "instead": "far_flames",
    "pours": [{"place": [0, 0.12, 0], "radius": 0.42, "disc": true, "fuel": 16, "ragged": 1.2, "flicker": 5}],
    "burn_smoke": 0.12, "swirl": 8
  }],
  "emitters": [{"name": "far_flames", "sprite": "fire", "rate": 3.4, "life": [1.3, 1.9], "offset": [0, 0.95, 0],
    "size": [1.9, 2.4], "aspect": 0.8, "color": "#33302e80", "heat": ["#20040000", "#ff5a0a", "#ffd890"], "glow": 3}]
}
```

- **What comes in** is a list of `pours`: a ball or a `disc` that adds `smoke`, `heat` and `fuel` every
  second and blows the air about, for good or for a moment. `ragged` tears its edge, which is what makes a
  flame a flame.
- **The box** stands upright where the effect is, turns with it, and its floor is the effect's place. Leave
  room: smoke thins out before the walls. The smoke itself stays in the world, so a torch that is
  carried trails its flame.
- **`cells`** is its fineness along the longest side: 48 is quick, 72 usual, 128 for one hero's fire. Twice
  the cells cost eight times as much.
- **`flat`** makes it one cell deep on a card that turns to the camera: a torch or a candle for almost
  nothing.
- **At most four are live at once**, the nearest ones in sight that are more than a twentieth of the
  picture high. Everything else is drawn by the emitter named in `instead`, a sprite with the `fire`,
  `smoke` or `blast` sheet of about the same size and colour; it hands over softly as you come near. A
  browser always draws `instead`. An effect without one shows nothing there: `zigame check` says so.
- It takes one step a picture and none while the game is paused. What is seen late is run up to its moment
  first: a fire behind you as you turn round, an explosion after a rollback or for a player who joined.
  That stays within the budget, the nearest first, and `instead` is there meanwhile.

`bonfire`, `plume` and `fuel_blast` of the ready set are made this way.

## Baking a sheet

A sheet of frames costs next to nothing to draw a hundred times. This runs a `fluids` part of an effect
once and writes its frames, lit from six sides, with their heat:

```
zigame effect <project> bake my_fire --sheet 8x8 --side 128 --seconds 2
```

(`bake_effect` for the agent.) It writes `assets/effects/my_fire-<fluid>.six.jpg` and answers with the
emitter that plays it. For a loop the last frames flow into the first, so there is no seam. The camera
looks from the front and fits the smoke; keep it inside its box, or its edge shows. `--out` with a name
that ends in `.six.png` writes the same exactly, in a larger file. When the graphics card refuses a part
of the work, the answer says so and no file is written. The emitter of a loop plays one
puff that flows into the next, so a baked fire is as wide and as bright as the live one. Raise its `rate`
for a thicker one.

## Sounds

A `clip` is a file of the project or `made:<name>`: one the engine makes when it is first heard
([the list](#sounds-the-engine-makes)). A looping one goes on until the effect stops. `volume` and
`pitch` are ranges, picked anew each time, so ten hits do not sound like one. A sound for each thing that
lands or bursts belongs to an effect those things [play](#an-effect-that-plays-another): each rocket has
its own bang. At most 64 looping sounds go on at once, and one more takes the place of another: with
that many torches in earshot, leave the sound to one in every few. What a player who does not hear it reads instead is in `subtitles.json`, under the same
name (docs/AUDIO.md → "Subtitles").

## The same every time

Everything random about a particle follows from the effect's seed, the particle's number and what
the number is for, never from what was rolled before. So the same seed gives the same picture, a
time line can jump to any moment of an effect, and a rollback plays the same sparks again. `seed` 0
gives every start its own, and every machine the same.

## Online

Everyone sees the same effect, and no particle is ever sent. In a match where every machine runs the
whole game (`lockstep`, `rollback`) nothing is sent for one at all. A rollback takes what plays back
together with the world: a script may ask whether something still plays and act on it, a spell that only a
wrong guess had cast is gone, and a blast that the frames set off again goes on from the one on the
screen and is heard once. Where the host decides (`state_sync`), its entity says what the others are told
(docs/NETWORKING.md -> "`Replicated`"):

```json
{"Effect": {"effect": "explosion", "playing": false}, "Replicated": {"fields": "Effect.playing"}}
```

| `fields` | For | Costs |
| --- | --- | --- |
| `Effect.playing` | a hit, a blast, a burst: when it starts and when it is over | 45 bytes a hit with the ready `hit_stone`, 80 with an effect of 0.7 seconds |
| `Effect` | what goes on, such as a fire: its size, its colour and its settings follow the host's | 208 bytes once, then only what changes |
| `Effect` | one that ends by itself but goes on so long that who joins must find it half over | 490 and 468 bytes for each of those same hits, because its `age` is sent while it plays |

(Measured with one client, 150 ms away, at 5 % loss: 216 hits, every one of them seen and heard by both.)
Turn `playing` on for each hit, however soon after the last.

What happens at a moment and belongs to nobody is cheapest as a **cue** (docs/NETWORKING.md -> "Cues"):
`cues/slam.cue.json` with `{"effect": "explosion"}`, played with `zigame.cue("slam", {at = point})`,
costs nine bytes and looks the same on every screen. Three things to know:

- An effect a script starts with `zigame.effects.play` is on the machine that ran the script, and nowhere
  else: in `state_sync` what everyone must see is a cue, or on an entity.
- What the host decides is seen by a client when the host's word arrives, its own hits too. What a player
  must see at the press of a button is played by an action (docs/NETWORKING.md -> "Predicted actions"): with a
  cue, with `zigame.effects.play`, or on what the action makes. It is seen at once, and not a second
  time when the host's own arrives.
- When the host refuses the action, all of that is gone in the next picture.

How an effect is drawn, whole or the simple way, thinned or not, is each machine's own affair and moves
no digest.

## How it runs

An effect has a clock of its own, in steps of a sixtieth of a second, that `speed` runs faster or
slower and `seek` moves. For its last steps it keeps where it was and how many particles each
emitter had made; whoever draws brings the particles up from that. So a server, which draws
nothing, never moves one (but for those of an effect that plays others), and an effect that comes into
view is there as if it had been watched all along.

Particles run on the graphics card. Four things need the processor, and an emitter that uses one of
them (with the ones its particles come from, and those that come from it) runs there, at most 4,096
particles: `collide: physics`, which asks the game's own colliders, `draw: mesh` or `trail`, particles
that carry a `light`, and `plays`, so that what begins, begins where the particle is seen.

Effects are drawn after the world, sorted among themselves, all of them at once. Only what stands behind
glass or water (a mesh or a `Water` with an opacity below 1) is drawn ahead of that, so it is seen through
it. Which pane is met first on the way to an effect decides, not how far off the two are: a fire on the
far shore of a lake is not in the lake. What that leaves:

- An effect a pane goes right through is drawn wholly behind it or wholly before it, wherever more of it is.
- A picture is cut in six at most. With more panes than that among the effects, the farthest effects also
  lie behind panes that they stand before.
- Glass that shows a bent copy of what is behind it (`transmission`: docs/RENDERING.md -> "Surface layers")
  shows no effects in it.
- `screens` lie over the whole picture, panes and all.

When the graphics card has no room for what a picture's effects need, they are left out of it and asked for
again twice a second; their light, their marks and their sounds go on, and so does the game. A screenshot has
them or is an error (docs/RENDERING.md -> "GPU errors").

### Fewer pixels

What an effect costs is mostly the pixels it covers, again and again, one puff over the other. Two things
follow, and nothing has to be set for either:

- **Many large, soft particles** over one another (four deep, smoke that fills the picture) are drawn at
  half the resolution and laid back along the edges of what stands in them: a quarter of the work, and the
  eye does not find the difference. Particles of six pixels and less stay out of that: a spark within such
  smoke is as bright as the smoke before it lets it be.
- **Where the scene is drawn smaller than the window**, or a picture is rebuilt over time (docs/RENDERING.md
  -> "Render scale"), effects are drawn with it, all but the small particles. A spark two pixels wide would
  be one there, and another one in the next picture. So what is six pixels of the scene wide or less is
  drawn onto the whole picture, sharp, never thinner than one of its pixels, and behind whatever stands or
  drifts before it. Between six and ten a particle passes from the one to the other.

## Ready before the first one

The first time anything of a kind is drawn, the graphics driver makes a program for it, and a sheet of
smoke has to be unpacked: together up to half a second, which no fight wants at its first blow. So what
an effect is drawn with is made while the level loads, when the engine can see that it may play:

- an `Effect` component names it, turned on or not;
- a `play_effect` row names it, or an animation's event;
- a script plays it by a name written there: `zigame.effects.play("dust", self)`. `"hit_" .. surface`
  reads every effect whose name begins so;
- a cue has it, and a row or a script plays that cue: `zigame.cue("slam")`;
- a prefab has it, and a component (a `Spawner`, a `Shooter`), a script or a cue names that prefab. What
  that prefab makes in turn counts too, four files deep.

Each of those files is read once in a level, however many bullets run the same script, and once more when
you save it. While a game plays, nothing is read for a script that was looked through before.

For a name that comes from a variable, `zigame.effects.load(name)` in `on_start` does the same. What the
particles of an effect play is made ready with it, and the models it throws are loaded.

## Budgets

All effects of a picture together have a share of the graphics card's time, and stay within it: a
quarter of the frame, or what the project says (`0` is no limit; docs/PROJECT_FORMAT.md ->
"Performance budget"):

```json
"perf": { "budget_ms": 16.6, "effects_ms": 6 }
```

The engine times its own passes in one picture out of seven, and in the next few as well when one took
much longer than it thought. So it knows what a particle, a pixel and a cell of air take on the card the
game runs on. The middle of the last eight times counts: a slow picture now and then changes nothing, and
a card that slows down is followed at once. (Until the first pictures of a program have been timed, its
card is taken to be a slow one.) Then it draws what fits:

- What fits is drawn whole. What does not is drawn with **fewer particles**, each a little larger and
  thicker for those left out, so a cloud stays a cloud. The far and the small give first, then
  `importance` decides: `low` gives most, `high` least.
- An eighth of its particles is the least. When that is still too much, the small and unimportant are
  left out. A burst of a few particles, such as a flash, is never thinned.
- An effect less than a seventh as high as the picture has fewer particles with or without a full
  budget, down to a quarter of them: nobody can count them there. Past `far` it is not drawn at all.
- Boxes of smoke and fire have 60 % of the budget, or all that the rest leaves of it. The one there is no
  room for is drawn by its `instead`, and tried again unseen now and then: a slow moment, such as a level
  that loads, does not take a live fire away for good. A step of one is not cut in two, so a picture may
  go over the budget by what the picture before it left; the two together do not.
- It changes the picture and nothing else. Who plays, its lights, sounds and shakes are the same on
  every machine, and a picture taken by itself (`zigame screenshot`, a strip) has everything.
- What the lights of effects take is not part of it: they light the scene, in its `main` pass. In a long
  row of torches one light for every three is enough.

The card also has room for so many particles and no more: 262,144 at once, of all the effects a picture
shows. One that finds no room is not drawn, and the log says so once; `zigame check` warns of a file
that wants more than there is.

A game that is slow because of its effects is told which one, by its file, what to lower in it, and how
much of all effects the budget leaves (docs/TESTING.md -> "Why is it slow?"). What each effect takes
also stands under the graphics card's passes in a bench that renders, and in `effects` of the `bench`
and `get_perf` tools:

```
zigame bench <project> --scene scenes/battle.json --render 1920x1080
  effects 3.98 ms of 4.2: bonfire x3 1.87, plume x2 1.05, smoke x20 0.41 (11.8 M pixels, 8486 particles, 819 k cells of air)
```

Pixels cost most: a few hundred large puffs right before the camera take longer than a hundred
thousand sparks. So prefer one large sheet to ten small layers, keep smoke short-lived where the
camera walks through it, and give dust and leaves `"importance": "low"`.

## In a browser

A browser draws effects **the simple way**: it does not say how strong the graphics card is, and its
passes cannot be timed.

- Smoke and fire that flow are drawn by the emitter named in their `instead`.
- Nothing bends the picture: hot air and shock waves are left out. So let no effect be made of them alone.
- The sixteen strongest lights of effects light a picture, instead of sixty-four.
- The budget reckons with a small card, so a crowded picture is thinned sooner.

Everything else is the same picture. `zigame effect <project> strip boom --simple` (`simple` for the
agent) shows any effect as a player in a browser sees it. A game can offer the same to a player with a
small card: `zigame.effects.simple(true)` in its options.

**What a page downloads.** The built-in moving pictures (`smoke`, `fire`, `blast`) are 1.6 MB that no zip
makes smaller, so the engine a browser game runs on does not hold them. `zigame build --web` packs the
ones your game may need with it, and says which: those your own effect files are drawn with, and those
of every ready effect that a scene, a prefab, a row, an animation's event, a script or another effect
names. A game without effects gets none: it has some when a script says `zigame.effects`, or when a
scene, a prefab, a state machine or an effect file has an `Effect` or names an effect. What your own
scripts and data call `effects` does not count. Of a name a script puts together, how it begins is enough
(`"hit_" .. surface` is every ready effect that begins so). One it ends with (`what .. "_metal"`) is not
found: write the whole name out once, in `zigame.effects.load("hit_metal")` for one. A picture that is
missing is drawn as a soft dot.

## While you edit

A saved file is taken up at once by everything that plays it. A file that does not read keeps the
last good one playing and says what is wrong; `zigame check` says it too.

## Every field

<!-- generated: effects (zigame docs effects) -->

### The file

The whole effect. Every list below holds at most 16 parts (8 settings), and every part has a name of its own.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `about` | text | empty | One sentence on what it looks like, for lists and for the agent. |
| `length` | number, 0.01 to 600 | `1` | Seconds of its time line: how long it goes on starting things. |
| `loop` | true or false | `false` | Starts its time line again at the end, until it is stopped (a fire, a portal). |
| `warm` | number, 0 to 30 | `0` | Seconds it has already run when it appears, so a fire is there at once. |
| `size` | number, 0.001 to 1000 | `1` | All of it this many times as large as the file says, before the size a game gives it. |
| `speed` | number, 0.01 to 32 | `1` | All of it this many times as fast, before the speed a game gives it: 0.5 is slow motion. |
| `far` | number, 1 to 100000 | `90` | Metres from the camera past which it is not drawn; its detail thins out on the way. |
| `importance` | `low`, `normal`, `high` | `"normal"` | What a full budget keeps: low goes first (dust), high last (the boss's attack). |
| `target` | `[x, y, z]` | `[0, 0, 4]` | Where its target is when the game sets none, in metres from the effect. |
| `settings` | list | `[]` | The numbers and colours a game sets by name. |
| `emitters` | list | `[]` | Flames, sparks, smoke, rain: many small things. |
| `beams` | list | `[]` | Rays and lightning between two places. |
| `ribbons` | list | `[]` | The band a blade or a wing leaves. |
| `fluids` | list | `[]` | Smoke and fire that flow, moved cell by cell on the graphics card. |
| `lights` | list | `[]` | Lights it throws on the world. |
| `decals` | list | `[]` | Marks it leaves on the ground and the walls. |
| `sounds` | list | `[]` | Sounds, each at its moment. |
| `shakes` | list | `[]` | Camera shake. |
| `screens` | list | `[]` | What the whole picture does: flash, dark edges, blur, tint. |

### `emitters`

Many small things that are born, move and go.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `name` | text | empty | What the file calls it; each part of a file has its own name. |
| `at` | number, 0 to 600 | `0` | Seconds into the effect it starts. |
| `lasts` | number, 0 to 600 | `0` | Seconds it goes on making particles; 0 is to the end of the effect. |
| `rate` | number, 0 to 200000 | `0` | Particles a second. |
| `rate_over_time` | curve | `1` | Multiplies `rate` from its start to its end. |
| `burst` | range, 0 to 200000 | `0` | How many appear at once when it starts. |
| `burst_every` | number, 0 to 600 | `0` | Seconds between bursts; 0 is one burst. |
| `per_metre` | number, 0 to 1000 | `0` | Particles for each metre the effect moves. |
| `most` | whole number, 0 to 262144 | `0` | The most alive at once; 0 is worked out from the rate, the bursts and the life. |
| `parent` | block | none | Its particles come from another emitter's: `{"emitter": "rocket", "on": "death", "count": 60}`. |
| `plays` | block | none | Its particles play another effect where they land, die or appear: `{"effect": "explosion", "on": "hit"}`. |
| `life` | range, 0.01 to 120 | `1` | Seconds one lives. |
| `where` | `place`, `target` | `"place"` | place (it is where the effect is) or target (where the effect's target is: the sparks at the end of a ray). |
| `offset` | `[x, y, z]` | `[0, 0, 0]` | Where it is, in metres from the effect, or from its target. |
| `shape` | block | its own | Where its particles appear. |
| `direction` | `[x, y, z]` | `[0, 1, 0]` | Which way they start, turned with the effect. |
| `speed` | range, -1000 to 1000 | `0` | Metres per second they start with. |
| `spread` | number, 0 to 180 | `0` | Degrees they may start off `direction`: 0 a straight jet, 90 half a ball, 180 every way. |
| `outward` | number, 0 to 1 | `0` | How much of the speed goes away from the shape's middle instead of along `direction`. |
| `inherit` | number, -4 to 4 | `0` | How much of the effect's own movement (or of the parent particle's) they start with. |
| `space` | `world`, `effect` | `"world"` | world (they stay where they were left) or effect (they move with it). |
| `gravity` | number, -100 to 100 | `0` | How much they fall: 1 is a stone, 0 floats, below 0 rises. |
| `drag` | number, 0 to 60 | `0` | How fast the air stops them, per second. |
| `drift` | number, 0 to 60 | `0` | How firmly the wind of the scene's `Weather` takes them along, per second: 0 not at all, 0.3 smoke, 1.5 a snowflake. A sprite that keeps its place (`space`: `effect`) leans in it instead: 1 for a flame. |
| `forces` | list | `[]` | What pushes them about; at most six. |
| `collide` | `none`, `ground`, `physics`, `screen` | `"none"` | none; ground (the level of the effect's place); physics (the game's colliders; for a few hundred); screen (whatever the camera sees, for thousands). |
| `bounce` | number, 0 to 1 | `0.35` | How much speed a hit gives back. |
| `slide` | number, 0 to 1 | `0.7` | How much speed along the surface a hit leaves. |
| `on_hit` | `bounce`, `stick`, `die` | `"bounce"` | bounce, stick (stay there) or die. |
| `draw` | `sprite`, `mesh`, `trail` | `"sprite"` | sprite (a picture that faces the camera), mesh (`mesh`, lit like the world, for up to a few hundred), trail (the line each one leaves). |
| `sprite` | text | `"soft"` | A built-in picture (soft, glow, spark, smoke, fire, ... `zigame effect <project> sprites` lists them) or a PNG of the project. |
| `sheet` | block | its own | How a picture that holds many frames is cut and played; the built-in ones know their own. |
| `facing` | `camera`, `up`, `out`, `front` | `"camera"` | camera, up (flat on the ground, turned with the effect: a ring, a circle of light), front (upright, the way the effect faces: a portal) or out (away from the shape's middle). |
| `size` | range, 0 to 1000 | `0.2` | Metres across. |
| `size_over_life` | curve | `1` | Multiplies `size` from birth to death. |
| `aspect` | number, 0.01 to 100 | `1` | Width over height: 1 is square, 0.2 a needle. |
| `stretch` | number, 0 to 10 | `0` | Metres of length for each metre per second, along its movement: a spark, a raindrop. |
| `turn` | range, -3600 to 3600 | `0` | Degrees it is turned when it appears. |
| `spin` | range, -3600 to 3600 | `0` | Degrees a second it turns. |
| `color` | colours | `"#ffffff"` | One colour, or colours from birth to death; the last two digits of `#rrggbbaa` are how solid it is. |
| `vary` | number, 0 to 1 | `0` | How much brightness differs from one to the next. |
| `heat` | colours | none | The light of a sprite's hot parts (`fire`, `blast`), from the coolest to the hottest; the cold parts keep `color`. |
| `heat_over_life` | curve | `1` | How hot it is from birth to death: 1 as drawn, 0 burnt out. |
| `glow` | number, 0 to 1000 | `1` | How bright its light is; past 1 it blooms. |
| `glow_over_life` | curve | `1` | Multiplies `glow` from birth to death. |
| `by_speed` | block | none | Its size, colour and light by how fast it moves: `{"speed": [1, 8], "color": ["#ff3a08", "#ffffff"]}`. |
| `blend` | `alpha`, `additive` | `"alpha"` | alpha (it covers what is behind: smoke, dust) or additive (it adds light: fire, sparks, magic). |
| `lit` | number, 0 to 1 | `0` | How much the scene's lights and shadows shade it: 0 its own colour, 1 like the world. |
| `normal` | text | empty | The normal map of a sprite of your own, for `lit`; the built-in smoke has its own. |
| `soft` | number, 0 to 100 | none | Metres over which it fades where it meets a wall or the ground. Without it, what turns to the camera meets it as a ball would, what does not fades over 0.15 of its own size, and what lies flat (`facing` up) is cut; 0 cuts hard. |
| `nearer` | number, -100 to 100 | `0` | Metres nearer to the camera it is drawn, to settle what covers what. |
| `distort` | number, 0 to 4 | `0` | How much it bends the picture behind it instead of covering it: heat over a fire, the edge of a shock wave. |
| `mesh` | text | empty | The model each one is, for `draw: mesh`: cube, sphere or a model of the project. |
| `trail` | number, 0.02 to 10 | `0.3` | Seconds of its path a `draw: trail` particle shows. |
| `light` | block | its own | Small lights some of them carry, so sparks light the floor. |

### `shape` of an emitter

Where its particles appear.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `kind` | `point`, `line`, `disc`, `ring`, `sphere`, `shell`, `box`, `cone`, `mesh`, `skeleton` | `"point"` | point; line (to `to`); disc, ring (flat, facing `direction`); sphere, shell (its skin); box; cone (a disc that opens by `spread`); mesh (the surface of `mesh`, or of what the effect is on); skeleton (along the bones of the character it is on). |
| `radius` | number, 0 to 1000 | `0.5` | Metres, for disc, ring, sphere, shell and cone; how far off the bone for skeleton. |
| `inner` | number, 0 to 1 | `0` | The hole in a disc, a sphere or a ring's width inwards, as a share of `radius`. |
| `size` | `[x, y, z]` | `[1, 1, 1]` | A box's width, height and depth in metres. |
| `to` | `[x, y, z]` | `[0, 0, 1]` | Where a line ends, in metres from the emitter. |
| `arc` | number, 0 to 360 | `360` | How much of a disc or a ring is used, in degrees. |
| `mesh` | text | empty | A model of the project (`assets/rock.glb`) or cube, sphere, plane; empty takes the model of the entity the effect is on. |
| `bones` | text | empty | Only the bones whose name holds this text; empty is every bone. |

### `forces` of an emitter

What pushes its particles about: at most six.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `name` | text | empty | What a setting's `drives` calls it; its kind when empty. |
| `kind` | `push`, `wind`, `vortex`, `noise`, `pull` | `"noise"` | push (one steady direction, `to`); wind (air moving at `to`); vortex (air turning about `axis`); noise (air that curls and never piles up); pull (towards `at` or the target, or away with a negative strength). |
| `strength` | number, -10000 to 10000 | `1` | Metres per second squared for push, noise and pull; the turning speed in metres per second for vortex; a multiplier of `to` for wind. |
| `grip` | number, 0 to 60 | `4` | How firmly wind and a vortex carry a particle, per second: 1 is a stone, 10 is a feather. |
| `at` | `[x, y, z]` | `[0, 0, 0]` | Its middle, in metres from the effect. |
| `axis` | `[x, y, z]` | `[0, 1, 0]` | What a vortex turns about. |
| `to` | `[x, y, z]` | `[0, 0, 0]` | The direction of a push, or the air's velocity in metres per second for wind. |
| `toward` | `place`, `target` | `"place"` | place (its own `at`) or target (the effect's target, which the game sets). |
| `radius` | number, 0 to 10000 | `0` | It fades out this far from its middle, in metres; 0 reaches everywhere. |
| `scale` | number, 0.01 to 1000 | `1` | How wide one curl of the noise is, in metres. |
| `speed` | number, 0 to 100 | `0.5` | How fast the noise changes, in curls a second. |
| `octaves` | whole number, 1 to 3 | `1` | Finer curls inside the big ones: 1, 2 or 3. |
| `inward` | number, -1000 to 1000 | `0` | Metres per second towards a vortex's axis (negative: outwards). |
| `lift` | number, -1000 to 1000 | `0` | Metres per second along a vortex's axis. |
| `gust` | number, 0 to 1 | `0` | How much of the wind comes and goes: 0 steady, 1 in gusts. |
| `arrive` | number, 0 to 100 | `0` | A particle a pull brings this close, in metres, is done; 0 never. |
| `over_life` | curve | `1` | How strong it is over a particle's life. |

### `parent` of an emitter

Its particles come from another emitter's particles.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `emitter` | text | empty | The emitter of this file whose particles start these. |
| `on` | `birth`, `death`, `hit`, `alive` | `"death"` | birth, death, hit (it ran into something) or alive (all the time it lives, `rate` a second: smoke behind a spark). |
| `count` | whole number, 1 to 1024 | `8` | How many each birth, death or hit starts. |
| `rate` | number, 0 to 1000 | `20` | How many a second each living one leaves behind, for `alive`. |

### `plays` of an emitter

Another effect that begins where one of its particles lands, dies or appears.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `effect` | text | empty | The effect that begins there: `explosion`, `hit_stone`, a file of the project. One that loops goes once through. |
| `on` | `birth`, `death`, `hit` | `"hit"` | hit (it ran into something: what it plays stands on that), death or birth. |
| `size` | range, 0.01 to 100 | `1` | How large it plays, as a share of this effect's own size. |
| `most` | whole number, 1 to 64 | `8` | How many of them this emitter has going at once; one more is left out. A mark that still lies there does not count. |

### `sheet` of an emitter

How a picture of many frames is cut and played.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `columns` | whole number, 1 to 16 | `1` | Frames across the sprite's picture. |
| `rows` | whole number, 1 to 16 | `1` | Frames down it. |
| `play` | `once`, `loop`, `random` | `"once"` | once (over the particle's life), loop (at `fps`), random (each keeps one frame). |
| `fps` | number, 0 to 120 | `12` | Frames a second, for loop. |
| `blend` | true or false | `true` | Fade between frames, so few frames still move smoothly. |

### `by_speed` of an emitter

What a particle looks like by how fast it is, on top of what it looks like by its age.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `speed` | range, 0 to 1000 | `[0, 10]` | The slow end and the fast end of the curves, in metres per second; what is slower or faster than that looks like the nearer end. |
| `size` | curve | `1` | Multiplies its size, from slow to fast. |
| `color` | colours | `"#ffffff"` | Multiplies its colour, from slow to fast: `["#ff3a08", "#ffffff"]` is red when it is slow and its own colour when it is fast. |
| `glow` | curve | `1` | Multiplies `glow`, from slow to fast. |
| `heat` | curve | `1` | Multiplies how hot its hot parts are, from slow to fast. |

### `light` of an emitter

Small lights some of its particles carry.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `strength` | number, 0 to 1000 | `0` | How bright a particle's own light is; 0 is none. |
| `range` | number, 0.01 to 100 | `2` | How far it reaches, in metres. |
| `one_in` | whole number, 1 to 1000 | `4` | One particle in this many carries a light; at most eight an emitter. |

### `beams`

A line of light between two places: a ray, a laser, lightning, a rope.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `name` | text | empty | What the file calls it. |
| `at` | number, 0 to 600 | `0` | Seconds into the effect it appears. |
| `lasts` | number, 0 to 600 | `0` | Seconds it shows; 0 is to the end of the effect. |
| `from` | `[x, y, z]` | `[0, 0, 0]` | Where it starts, in metres from the effect. |
| `to` | `[x, y, z]` | `[0, 0, 5]` | Where it ends when it has no target, in metres from the effect. |
| `toward` | `place`, `target` | `"target"` | target (it ends at the target the game sets) or place (always at `to`). |
| `strands` | whole number, 1 to 8 | `1` | How many run side by side, each with its own kinks. |
| `width` | number, 0.001 to 100 | `0.1` | Metres across. |
| `width_along` | curve | `1` | Multiplies the width from one end to the other. |
| `width_over_time` | curve | `1` | Multiplies the width from its start to its end in time. |
| `color` | colours | `"#ffffff"` | Its colour from one end to the other. |
| `fade_over_time` | curve | `1` | How solid it is from its start to its end in time. |
| `glow` | number, 0 to 1000 | `4` | How bright its light is; past 1 it blooms. |
| `blend` | `alpha`, `additive` | `"additive"` | additive (light) or alpha (a rope, a tentacle). |
| `sprite` | text | `"beam"` | The picture along it: `beam`, or one of the project. |
| `repeat` | number, 0 to 1000 | `0` | Metres one copy of the picture covers; 0 stretches one over the whole of it. |
| `scroll` | number, -1000 to 1000 | `0` | Metres a second the picture runs along it. |
| `jagged` | number, 0 to 1 | `0` | How far lightning jumps off the straight line, as a share of its length; 0 is a straight ray. |
| `kinks` | whole number, 1 to 64 | `16` | How many pieces it has: more follow a sag or a jump more closely. |
| `strikes` | number, 0 to 60 | `18` | How many times a second lightning takes a new path; 0 keeps one. |
| `branches` | whole number, 0 to 8 | `0` | How many side branches lightning throws. |
| `sag` | number, -100 to 100 | `0` | Metres its middle hangs down. |
| `soft` | number, 0 to 100 | none | Metres over which it fades where it meets something. Without it, it meets it as a round rod would; 0 cuts hard. |

### `ribbons`

The band a blade, a wing or a wheel leaves behind it.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `name` | text | empty | What the file calls it. |
| `at` | number, 0 to 600 | `0` | Seconds into the effect it starts to draw. |
| `lasts` | number, 0 to 600 | `0` | Seconds it goes on; 0 is to the end of the effect. |
| `from` | `[x, y, z]` | `[0, 0, 0]` | One edge, in metres from what it follows (a blade's root). |
| `to` | `[x, y, z]` | `[0, 1, 0]` | The other edge (the blade's tip). |
| `seconds` | number, 0.02 to 5 | `0.25` | How long the path stays. |
| `width_over_age` | curve | `1` | How much of the band is left, from its newest end to its oldest: `[1, 0]` closes on the tip. |
| `color` | colours | `"#ffffff"` | Its colour from the newest end to the oldest. |
| `glow` | number, 0 to 1000 | `2` | How bright its light is; past 1 it blooms. |
| `blend` | `alpha`, `additive` | `"additive"` | additive (light) or alpha. |
| `sprite` | text | `"slash"` | The picture along it: `slash`, or one of the project. |
| `smooth` | whole number, 1 to 8 | `4` | Pieces between two steps of the path, so a fast swing is round. |
| `soft` | number, 0 to 100 | none | Metres over which it fades where it meets something. Without it, 0.15 of its own width; 0 cuts hard. |
| `distort` | number, 0 to 4 | `0` | How much it bends the picture behind it. |

### `fluids`

Smoke and fire that flow: a small box of air, moved cell by cell on the graphics card. At most four are live at once; past that, far away and in a browser the emitter named by `instead` is drawn.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `name` | text | empty | What the file calls it. |
| `at` | number, 0 to 600 | `0` | Seconds into the effect it appears. |
| `lasts` | number, 0 to 600 | `0` | Seconds it stays; 0 is to the end of the effect. |
| `offset` | `[x, y, z]` | `[0, 0, 0]` | Where the middle of its floor is, in metres from the effect. |
| `size` | `[x, y, z]` | `[1.6, 2.4, 1.6]` | The box's width, height and depth in metres. Smoke thins out before its walls: leave room. |
| `cells` | whole number, 8 to 160 | `72` | Cells along its longest side: 48 is quick, 72 usual, 128 for a hero's fire or for baking. |
| `flat` | true or false | `false` | One cell deep, on a card that turns to the camera: far cheaper. |
| `floor` | true or false | `true` | Whether air stops at the bottom of the box; turn it off in mid-air. |
| `pours` | list | `[]` | Where smoke, heat and fuel come in: up to 4. |
| `lift` | number, -200 to 200 | `12` | How fast heat rises. |
| `sink` | number, -200 to 200 | `0.6` | How heavy smoke is. |
| `drag` | number, 0 to 60 | `0.2` | How fast moving air slows down. |
| `burning` | number, 0 to 60 | `6` | How fast fuel burns: 3 lazy, 9 a blast. |
| `burn_heat` | number, 0 to 20 | `1` | How hot it burns. |
| `burn_smoke` | number, 0 to 20 | `0.1` | How much smoke it leaves: 0.05 gas, 0.9 oil. |
| `burn_room` | number, 0 to 20 | `0.4` | How much it swells while it burns: 1 is an explosion. |
| `cooling` | number, 0 to 60 | `3` | How fast heat goes: more is a shorter flame. |
| `fading` | number, 0 to 60 | `1` | How fast smoke goes. |
| `swirl` | number, 0 to 60 | `6` | How lively its curls are kept. |
| `stir` | number, 0 to 200 | `8` | How strongly it is stirred, so that no two flames are alike. |
| `stir_size` | number, 0.01 to 100 | `0.3` | How wide the stirring's clumps are, in metres. |
| `stir_speed` | number, 0 to 60 | `1` | How fast the stirring changes. |
| `wind` | `[x, y, z]` | `[0, 0, 0]` | Wind through the box, in metres a second. |
| `grip` | number, 0 to 60 | `0` | How firmly the wind takes it along; 0 is no wind. |
| `drift` | number, 0 to 60 | `0` | How much it leans in the wind of the scene's `Weather`, its foot where it is: 1 for a fire, 3 for smoke. |
| `color` | colour | `[0.55, 0.53, 0.5]` | The smoke's own colour: near white is steam, near black is soot. |
| `thick` | number, 0 to 1000 | `6` | How much light a metre of it stops. |
| `flame` | colours | `[[0.005, 0.0006, 0], [0.195, 0.006, 0.0003], [0.745, 0.045, 0.0018], [1, 0.254, 0.0116], [1, 0.578, 0.117]]` | The fire's colour from cool to hot. |
| `glow` | number, 0 to 1000 | `2.4` | How bright the fire is; past 1 it blooms. |
| `lit` | true or false | `true` | Whether the world's lights fall on the smoke. |
| `soft` | number, 0 to 100 | `0.1` | Metres over which it fades where it meets something. |
| `instead` | text | empty | An emitter of the file that is drawn where the box is not: far away, in a browser, or when four boxes are live already. |

### `pours` of a fluid

Where smoke, heat and fuel come into the box: at most four.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `at` | number, 0 to 600 | `0` | Seconds after the box appears it begins. |
| `lasts` | number, 0 to 600 | `0` | Seconds it goes on; 0 is for good. A blast lasts 0.08, a puff 0.3. |
| `place` | `[x, y, z]` | `[0, 0.1, 0]` | Where, in metres from the middle of the box's floor. |
| `radius` | number, 0.01 to 100 | `0.25` | How far it reaches, in metres. |
| `disc` | true or false | `false` | Flat, as a burner or a puddle is, not a ball. |
| `fuel` | number, 0 to 1000 | `0` | What burns, a second: 15 a camp fire, 40 for a moment a blast. |
| `heat` | number, 0 to 1000 | `0` | Heat a second, for smoke that is hot by itself and rises. |
| `smoke` | number, 0 to 1000 | `0` | Smoke a second. |
| `speed` | `[x, y, z]` | `[0, 0, 0]` | How fast the air there moves, in metres a second: a jet, a breath. |
| `outward` | number, -200 to 200 | `0` | How fast it is blown away from the middle, in metres a second. |
| `ragged` | number, 0 to 4 | `0.6` | How uneven its edge is: 0 a clean ball, 1 torn. |
| `rags` | number, 0.005 to 100 | `0.15` | How wide the uneven bits are, in metres. |
| `flicker` | number, 0 to 60 | `3` | How many times a second they change. |

### `lights`

A light the effect throws on the world.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `name` | text | empty | What the file calls it. |
| `at` | number, 0 to 600 | `0` | Seconds into the effect it comes on. |
| `lasts` | number, 0 to 600 | `0` | Seconds it shines; 0 is to the end of the effect. |
| `where` | `place`, `target` | `"place"` | place (it is where the effect is) or target (where its target is). |
| `offset` | `[x, y, z]` | `[0, 0, 0]` | Where it is, in metres from the effect, or from its target. |
| `color` | colours | `"#ffffff"` | Its colour, from its start to its end. |
| `strength` | number, 0 to 10000 | `4` | How bright it is, on the scale of a `Light` component. |
| `strength_over_time` | curve | `1` | Multiplies `strength` from its start to its end: `[1, 0]` is a flash. |
| `range` | number, 0.01 to 1000 | `6` | How far it reaches, in metres. |
| `flicker` | number, 0 to 1 | `0` | How much it flickers: 0 steady, 0.3 a fire, 1 on and off. |
| `flicker_speed` | number, 0 to 60 | `8` | How fast it flickers, in times a second. |
| `shadows` | true or false | `false` | Whether it casts shadows (at most eight such lights in a scene do). |

### `decals`

A mark on the ground or the wall, or a circle of light.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `name` | text | empty | What the file calls it. |
| `at` | number, 0 to 600 | `0` | Seconds into the effect it appears. |
| `stays` | number, 0 to 600 | `6` | Seconds it stays; 0 is to the end of the effect. |
| `fade_in` | number, 0 to 60 | `0.05` | Seconds it takes to appear. |
| `fade_out` | number, 0 to 60 | `1.5` | Seconds it takes to go, at the end of `stays`. |
| `where` | `place`, `target` | `"place"` | place (it is where the effect is) or target (where its target is). |
| `offset` | `[x, y, z]` | `[0, 0, 0]` | Where it is, in metres from the effect, or from its target. It falls on what is below, or on the surface the effect was given. |
| `sprite` | text | `"scorch"` | A built-in mark (scorch, crack, circle, splash) or a PNG of the project. |
| `size` | range, 0.001 to 1000 | `1` | Metres across. |
| `depth` | number, 0.01 to 100 | `0.5` | How deep it reaches, in metres: more follows rougher ground. |
| `turn` | range, -3600 to 3600 | `[0, 360]` | Degrees it is turned. |
| `spin` | number, -3600 to 3600 | `0` | Degrees a second it turns (a magic circle). |
| `color` | colours | `"#ffffff"` | Its colour while it stays, from its start to its end. |
| `glow` | number, 0 to 1000 | `0` | How much it shines by itself: 0 is a stain that darkens what it lies on, 2 a circle of light. |

### `sounds`

A sound at a moment of the effect.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `name` | text | empty | What the file calls it. |
| `at` | number, 0 to 600 | `0` | Seconds into the effect it plays. |
| `clip` | text | empty | A sound file of the project (`assets/audio/boom.wav`), or `made:<name>` for one the engine makes (explosion, hit, laser, magic, portal, ...). |
| `volume` | range, 0 to 4 | `1` | How loud, picked anew each time. |
| `pitch` | range, 0.1 to 8 | `1` | How high, picked anew each time: 1 is as recorded. |
| `bus` | text | `"sfx"` | The mixer bus it goes through. |
| `reach` | number, 0.1 to 10000 | `40` | How far it is heard, in metres. |
| `loop` | true or false | `false` | Goes on until the effect stops (a fire's crackle). |

### `shakes`

The camera shakes, less the further away it is.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `name` | text | empty | What the file calls it. |
| `at` | number, 0 to 600 | `0` | Seconds into the effect it starts. |
| `lasts` | number, 0.01 to 10 | `0.35` | Seconds it takes to settle. |
| `strength` | number, 0 to 5 | `0.1` | Metres the camera moves when the effect is right beside it. |
| `reach` | number, 0.1 to 10000 | `25` | A camera further away than this, in metres, does not shake. |

### `screens`

The whole picture answers: a flash, dark edges, a blur, a tint.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `name` | text | empty | What the file calls it. |
| `at` | number, 0 to 600 | `0` | Seconds into the effect it starts. |
| `lasts` | number, 0 to 600 | `0.3` | Seconds it shows; 0 is to the end of the effect. |
| `over_time` | curve | `[1, 0]` | How strong all of it is, from its start to its end. |
| `color` | colour | `"#ffffff"` | The colour of the flash, the edge and the tint. |
| `flash` | number, 0 to 1 | `0` | How much of the picture turns into the colour. |
| `edge` | number, 0 to 1 | `0` | How much of the colour comes in from the picture's edges. |
| `tint` | number, 0 to 1 | `0` | How much the picture is multiplied by the colour. |
| `blur` | number, 0 to 1 | `0` | How far the picture smears away from the effect. |
| `split` | number, 0 to 1 | `0` | How far red and blue come apart at the edges. |
| `grey` | number, 0 to 1 | `0` | How much of the picture's colour goes. |
| `reach` | number, 0.1 to 100000 | `20` | It is weaker the further the camera is, and gone at this many metres. |

### `settings`

A number or a colour the game sets by name.

| Field | Takes | Default | What it does |
| --- | --- | --- | --- |
| `name` | text | empty | What the game calls it: `color`, `strength`, `density`. `size`, `speed`, `target`, `seed` and `weather_wind` are every effect's own and need no entry. |
| `about` | text | empty | One line on what it changes. |
| `number` | number | none | Its value when nobody sets it. What it drives is multiplied by (value / this): twice this number doubles the rate, the size or the brightness it drives. |
| `color` | colour | none | The effect's main colour, instead of `number`. Setting another turns every colour it drives the same way: the main one becomes exactly that colour, a white core stays white. |
| `least` | number | `0` | The least a game may set `number` to. |
| `most` | number | `100` | The most a game may set `number` to. |
| `drives` | list | `[]` | The fields it changes, as `part.field`: `flames.rate`, `glow.strength`, `sparks.shape.radius`, `sparks.forces.noise.strength`. What a particle `plays` has it too, when its file has one of that name. |

### Built-in pictures

| Name | What it is | For |
| --- | --- | --- |
| `soft` | a round, soft dot | emitters |
| `glow` | a bright middle with a wide, faint halo | emitters |
| `spark` | a thin, hot streak; give it `stretch` | emitters |
| `star` | a four-pointed glint | emitters |
| `flare` | a burst of many thin rays | emitters |
| `ring` | a thin, soft ring | emitters |
| `wave` | a ring with a sharp front and a soft trail inside: a shock wave | emitters |
| `dust` | ragged puffs, four kinds | emitters |
| `drop` | a falling drop; give it `stretch` | emitters |
| `flake` | a snowflake | emitters |
| `shard` | sharp splinters, four kinds | emitters |
| `leaf` | a leaf | emitters |
| `bubble` | a bubble with a bright rim | emitters |
| `rune` | sixteen invented signs | emitters |
| `swirl` | a spiral of light: the inside of a portal | emitters |
| `hexes` | a round shield of six-sided cells | emitters |
| `smoke` | rolling smoke, 64 frames, lit | emitters |
| `fire` | a licking flame, 64 frames, with heat | emitters |
| `blast` | a bursting fireball that turns to smoke, 64 frames, with heat, lit | emitters |
| `beam` | a bright line with soft sides | beams, ribbons |
| `slash` | the streaks of a swung blade | beams, ribbons |
| `scorch` | a burnt patch | decals |
| `crack` | cracks running out from the middle | decals |
| `splash` | a wet splash | decals |
| `circle` | a magic circle | decals |

### Sounds the engine makes

`made:` and one of these; the first five go on without a seam, for `"loop": true`: `crackle`, `rain`, `wind`, `hum`, `fizz`, `jump`, `coin`, `pickup`, `powerup`, `hit`, `hurt`, `explosion`, `laser`, `shoot`, `blip`, `select`, `land`, `step`, `spring`, `portal`, `magic`, `win`, `lose`.

### The ready set

| Name | What it looks like | Settings besides `size`, `speed`, `target`, `seed` |
| --- | --- | --- |
| `fire` | A camp fire: licking flames, sparks that drift up, thin smoke and a warm, restless light. | `color`, `strength` |
| `bonfire` | A bonfire whose flames flow: they roll, lick and tear off as real ones do, over sparks and a restless light. | `color`, `strength` |
| `torch` | The flame of a torch or a candle: one small, restless flame and the light it throws. | `color`, `strength` |
| `smoke` | A column of smoke that billows up, spreads and thins. | `color`, `density` |
| `plume` | A plume of thick smoke that flows: it billows up from something that smoulders, and the light falls into its folds. | `color`, `strength` |
| `explosion` | An explosion: a flash, a ball of fire that turns to smoke, sparks, flying pieces, a scorched floor and a shaken camera. | `color`, `strength` |
| `fuel_blast` | A fuel tank goes up: one great ball of fire that flows, rolls into itself and chokes in black smoke. | `color`, `strength` |
| `meteor` | A meteor: one burning rock falls out of the sky with fire and smoke behind it, and explodes where the effect is. | `color`, `strength` |
| `meteor_shower` | A meteor shower: burning rocks streak out of the sky one after another and explode where they land. | `color`, `amount` |
| `magic` | A spell being cast: motes of light are drawn into the hand, it flashes, and glitter drifts away. | `color`, `strength` |
| `heal` | Healing: a ring of light opens at the feet, and soft lights and small crosses rise round the body. | `color`, `strength` |
| `portal` | A standing portal: a slow whirl of light in a burning ring, sparks that spin off its rim, and a low hum. | `color`, `strength` |
| `vortex` | A whirl of stars round a dark eye that draws them in: white where they are fastest, deep violet at the rim. | `color`, `strength` |
| `aura` | Power that burns round a body: streaks of light that rush up, small lightning, and a glow on the ground. | `color`, `strength` |
| `summon` | A summoning: a circle of signs burns itself into the ground, runes rise from it, and a pillar of light calls something here. | `color`, `strength` |
| `shield` | A force field: a round shield of six-sided cells that shimmers, with a bright rim and light that runs over it. | `color`, `strength` |
| `nova` | A nova: a ring of force bursts outwards along the ground, throws up dust and bends the air. | `color`, `strength` |
| `fireball` | A ball of fire that flies: a white-hot heart, flames that stream off it, sparks and a trail of smoke. | `color`, `strength` |
| `lightning` | Lightning strikes from the sky: a branching bolt, a white flash, sparks and a burnt spot where it hits. | `color`, `strength` |
| `laser` | A laser: a steady beam from here to its target, with a hot spot and sparks where it burns in. | `color`, `strength` |
| `zap` | An electric shock that jumps from here to its target: crackling arcs, a glow in the hand and sparks where it lands. | `color`, `strength` |
| `muzzle` | The muzzle flash of a gun, fired forwards: a burst of flame, a few sparks and a wisp of smoke. | `color`, `strength` |
| `slash` | The bright trail of a swung blade, with a few sparks off its tip. Put it on the hand or the weapon that swings. | `color`, `strength` |
| `hit` | A blow that lands: a bright star, a quick ring and a few streaks. It fits any surface. | `color`, `strength` |
| `hit_metal` | Metal struck by metal: a white flash and a shower of hot sparks that bounce off the ground. | `color`, `strength` |
| `hit_stone` | Stone or concrete that is hit: chips fly off, a puff of grey dust hangs in the air and a crack stays. | `color`, `strength` |
| `hit_wood` | Wood that is hit: long splinters and pale dust burst out of it. | `color`, `strength` |
| `hit_body` | A body that is wounded: a spray of blood drops, a fine mist and spots on the ground. | `color`, `strength` |
| `hit_ice` | Ice or glass that breaks: clear shards with a cold glint, a puff of frost and glitter. | `color`, `strength` |
| `splash` | Something falls into water: a crown of drops, a jet in the middle, foam and rings that run out over the surface. | `color`, `strength` |
| `dust` | Dust kicked up from the ground: a low ring of it rolls outwards, for landings, stomps and skids. | `color`, `strength` |
| `rain` | Rain: slanting streaks round the middle, rings and small splashes where they hit the ground, and a wet haze. | `amount` |
| `snow` | Snow: large, soft flakes that drift down and lie for a moment. | `amount`, `wind` |
| `leaves` | Leaves that blow by, turn over in the wind and settle on the ground. | `color`, `amount`, `wind` |
| `tornado` | A tornado: a tall, turning funnel of dust with things that fly round it. | `color`, `strength` |
| `bubbles` | Bubbles that wobble upwards and burst with a tiny ring. | `color`, `amount` |
| `confetti` | Confetti: bright paper in five colours shoots up and flutters down. | `amount` |
| `fireworks` | Fireworks: rockets climb with a tail of sparks, and each of them bursts into slow, falling stars. | `color`, `amount` |
| `starburst` | One firework bursts: a flash, a shell of stars that slow down, fall and glitter as they go out, and its bang. | `color`, `strength` |
| `pickup` | Something is picked up: a quick ring, a glint and a few stars that shoot upwards. | `color`, `strength` |
<!-- /generated -->
