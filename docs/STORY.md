# Stories: scenes on a time line, talk and quests

A **time line** plays a scene: the camera goes here, the gate opens, somebody
speaks, a sound is heard, then the player has the game back. It is one JSON file,
`timelines/<name>.timeline.json`, and an entity's `Timeline` component plays it.

**What a time line does to the world is worked out from its file and its clock,
and from nothing else.** So the same moment is the same picture whether it was
played, scrubbed to, loaded from a save or joined late, and a skipped scene leaves
the world exactly as if it had been watched.

## Time lines

```json
{
  "length": 12,
  "bars": 2.39,
  "shots": [
    { "at": 0, "name": "yard", "position": [0, 6, 14], "look_at": "Gate", "handheld": 0.4 },
    { "at": 4, "name": "close", "frame": ["Guard"], "size": "close" },
    { "at": 10, "camera": "game", "blend": 2 }
  ],
  "keys": [
    { "at": 2, "entity": "Gate", "field": "Transform.position", "value": [0, 0, 0] },
    { "at": 4, "entity": "Gate", "field": "Transform.position", "value": [0, 3, 0], "ease": "overshoot" }
  ],
  "clips":  [ { "at": 4, "entity": "Guard", "clip": "Wave" } ],
  "sounds": [ { "at": 2, "sound": "assets/sfx/gate.wav", "entity": "Gate" } ],
  "lines":  [ { "at": 5, "for": 3, "who": "@guard", "text": "@guard.welcome" } ],
  "events": [ { "at": 4, "event": "gate_open" } ],
  "fades":  [ { "at": 0, "for": 1, "from": 1, "to": 0 } ]
}
```

Every list holds one kind of thing and every row says when it happens (`at`), in
any order. Times are seconds; a file with `"fps": 24` counts all of its times in
frames. A track holds its first value before its first key and its last one after
its last. Whatever is on a row (`ease`, `blend`, `fade`) says how the picture gets
**into** that row.

| list | what a row is | the fields that matter most |
| --- | --- | --- |
| `shots` | a camera set-up, on until the next | see "Cameras" |
| `keys` | a field of an entity has this value | `entity`, `field`, `value`, `ease` or `curve` |
| `clips` | a character plays a clip | `entity`, `clip`, `layer`, `fade`, `speed`, `loop`, `from` |
| `sounds` | a sound, once | `sound`, `volume`, `pitch`, `bus`, `entity` (heard from there) |
| `music` | music from here on; none for silence | `music`, `volume`, `fade`, `for` |
| `effects` | an `Effect` or a particle emitter is on for a while | `entity`, `for`, `burst` |
| `events` | the game is told | `event`, `number`, `entity` |
| `shakes` | the picture shakes and settles | `strength` (metres), `for` |
| `screens` | a screen of the project is up | `screen`, `for` |
| `lines` | somebody says something | `who`, `text` (`@key` from `strings.json`), `voice`, `for`, `entity` |
| `fades` | the picture goes to or from a colour | `from`, `to` (how much is covered), `color`, `for` |
| `actors` | a prefab that is there for the time line alone | `name`, `prefab`, `position`, `rotation`, `for`, `keep` |
| `timelines` | another time line inside this one | `timeline`, `speed`, `from`, `for`, `loop` |
| `talks` | a conversation starts | `talk`, `wait` |

A file is at most 1 MiB, 20,000 rows and an hour long. `length` is when the last
thing in it is over, unless the file says otherwise. An inner time line is unrolled
into the outer one: its shots are the picture while it plays, and its keys have
their fields from its start on. Its rows count with those of the outer one, once more for
every turn of one that loops, and each turn is a row itself. Of the actors at most 256 of
one time line and 1,024 of all are there at once, and nobody comes whose own `Timeline`
plays the one that brings them.

### Names

A row names an entity. That is somebody the time line brought itself (`actors`)
first, then an entity in the same tree as the time line's own (so a prefab with a
time line in it works wherever it is placed), then anybody in the scene; among
equals the one that has been there longest. A name nobody has is logged once and
its row does nothing.

### Places

`position`, `points`, `look_point` and a key of `Transform.position` are the numbers
of the scene's file, as the editor shows them; for an entity with a parent they are
from the parent. They stay right in a big world: when a `FloatingOrigin` moves the
world back near zero (docs/PROCGEN.md → "The floating origin"), the film goes with it.

### Keys

`field` is `Component.field`, spelled as in a scene file: `Transform.position`,
`Light.intensity`, `Material.base_color`. A field of a row is
`AnimationLayers.layers.wave.weight`, with the row's number from 0 or its name.
What a script declares with `zigame.fields` is `Script.<field>`. A rotation takes
three degrees or a quaternion; numbers, vectors, colours and rotations glide, and
everything else (a word, a yes or no, another entity) jumps at its key.

A key on a body moves it by hand: physics gives it no speed of its own while the
time line holds it. `Transform` is put back after physics and scripts have run, so
a keyed actor is where the file says. One that finds its own way (`NavAgent`,
[NAVIGATION.md](NAVIGATION.md)) does not try to meanwhile, and goes on from where the
film left it. Whoever has no key goes on with what they were doing.

### Curves

How a value gets from one key to the next is the `ease` of the second: `smooth`
(the default, one line through several keys with no stop at each), `linear`,
`step`, `in`, `out`, `in_out` (stops at every key), `overshoot`, `bounce`. Or it is
drawn: `"curve": [x1, y1, x2, y2]`, the two handles of a curve from 0,0 to 1,1.

### Clips

A clip goes to the character's `Animator`, to the `AnimationLayers` row `layer`
names, or to a 2D character's `SpriteAnimator`. It fades in from the clip before,
over the row's `fade`: the `fade` the character has of their own stays as it is.
A character with `AnimationStates` is played by the time line while its clip is on,
and goes back to its own states afterwards.

### Effects

A row of `effects` turns on the `Effect` of its entity ([EFFECTS.md](EFFECTS.md)) or its `ParticleEmitter`,
and off again after `for` seconds or with the film. With `"for": 0, "burst": 1` an `Effect` plays once, to
its own end, whatever becomes of the film. A blast at a place of its own is an event of the film, and a
reaction row that answers it with `play_effect`.

### Somebody who falls

An actor with a `Ragdoll` ([PHYSICS.md](PHYSICS.md) → "A character that falls") is on
their feet for as long as the film moves them or gives them a clip: whoever lay is up at
once (put that behind a cut), and neither a push nor a script fells them, though a push
still rocks them. When the film is over or stopped they are the game's again, standing
where it left them.

A film has somebody fall with keys of its own, on the model that has the `Ragdoll`:

```json
{ "at": 0, "entity": "Guard Model", "field": "Ragdoll.state", "value": "animated" },
{ "at": 3, "entity": "Guard Model", "field": "Ragdoll.state", "value": "limp" }
```

They fall from where the film has them in that moment. From then on the body goes its own
way, and the keys of their place wait until the film says `animated` again, which is a cut
to where those have them by then; `getting_up` has them get up where they lie. The first
row is needed, as a track holds its first value from the start. After a skip that jumps
they fall at its end, from the same spot.

Whom the film neither moves nor gives a clip falls and lies as in the game, also with a
clip on one of their layers (a face that speaks), and a shot that frames them looks for
the face where it lies.

## Cameras

A time line with shots films through its own entity: give it one of its own, and the
engine adds the `Transform` and the `Camera`. That camera is over every other one
while a shot is on (`priority`), and off when the picture goes back.

**A place.** `position`, and `look_at` an entity (its head, or its middle),
`look_point` a place, or `rotation` in degrees. `points` travels through places in a
smooth line, `seconds` long, `travel` saying how it starts and stops; `fov_end` or
`zoom_end` zooms meanwhile. With `on`, `position`, `points` and `rotation` are from an
entity and turn with it; `on` alone is where that entity is, looking its way.

**A framing.** `frame` names one actor or several, and the camera finds its own
place: `size` is `wide`, `full`, `medium`, `close` or `detail`; `side` walks round
them (0 is the face, 90 their left side, 180 the back; with two actors 0 looks from
the second towards the first); `over` looks past somebody's shoulder; `height` lifts
the camera. It stays in front of walls and out of faces.

The face is on the side a model file calls its front (+Z, as glTF has it). A gate or a
crate built of cubes has its front there too, so a model may take its place and the
picture stays; a character or a car without a model faces where it goes, −Z.
`medium`, `close` and `detail` are of the face wherever it is: the
model's head bone says (any with the word `head` in its name), so somebody who sits or
crouches is as high in the picture as somebody who stands. The camera does not bob with
their breath: it takes the middle of a clip that goes round, and goes along gently with
one that plays once.

**A camera of the scene.** `"camera": "Tower View"` is what that entity's `Camera`
sees, and `"camera": "game"` is the player's own.

On any of them: `blend` glides over from the shot before (0 cuts), `handheld` sways
as if somebody held it (1 is a steady person), `roll` tilts, `zoom` shows less (2 is
half as much), `focus` or `focus_distance` keeps one depth sharp and `blur` says how
soft the rest is. On a glide, what was sharp stays so while the blur goes. A player who
asked for less shake (docs/CONTROLS.md → "The options") sees less of `shakes` and of
`handheld`; the camera stands where it does for everybody.

End on `"camera": "game"` with a `blend`, and the picture arrives on the player's
camera wherever it is by then, without a jump.

### The picture

**A window of any shape has all of a shot in it.** `bars` is the shape of the picture:
2.39 puts dark bars above and below it, or at the sides of a wider window. `fov` is
the angle of what is between them, top to bottom. Without bars, a window narrower
than 4 by 3 (a phone held upright) shows more above and below instead of less beside,
so two people in a frame are in it on every machine. The player's own camera shows
what it always did.

**A film has the picture for itself.** The game's HUD (the screens that were up when it
began, take no input and pause nothing), the quests' tracker and every `Label` are not
drawn while it has the camera. They go on unseen, and are back with the player's
camera; `"hud": true` in the file keeps them. What comes up meanwhile is shown.

**Words on black are read.** From the back to the front there are the world and its
labels, the HUD, the bars, the colour of the `fades`; then whoever speaks, the
film's own `screens` and every menu; and over all of it a change of scene. A fade that
comes and is gone again within half a second is a flash, as strong as the player wants
flashes.

**Its `lines` are subtitles** (docs/AUDIO.md → "Subtitles"), and so is what somebody says
in passing: on, off, as large, with the name and the box as the player chose, in the dark
bar below the picture when they have room there, and whole above it when not. The words
`subtitles.json` has for a sound of the film are seen as well, so a line whose recording
has words there needs none in the film. `t.events({ kind = "subtitle" })` finds them all.

**It looks like the game it is in**: the picture has the `PostProcess` of the player's
own camera. A shot through a camera of the scene that has one has that one's. The
focus of a shot is on top of either.

**In a flat game**, whose own camera is `orthographic`, a shot slides and is not
turned: `position`, `points` and `look_at` say what is in the middle, `frame` and
`size` how much is seen, and `zoom` shows less of it. `side`, `over` and `fov` are for
deep ones. A conversation leaves such a camera where it is, but for a `shot` on a line.

## Playing one

Put a `Timeline` on an entity of its own:

```json
{ "id": 40, "name": "Opening", "components": {
    "Timeline": { "file": "timelines/opening.timeline.json", "state": "playing" } } }
```

`playing` in a scene starts it with the game. From a reaction row it is
`play_timeline`, `stop_timeline` and `skip_timeline`, with the entity's name or the
file's as the target (`opening`; a file nobody plays yet gets an entity). From Lua
it is `zigame.timeline.*` (docs/SCRIPTING.md → "Time lines"). `state`, `time` and
`speed` are fields like any other: a script or `set_component` may set them. No key
of a time line does: it would hold them, and begin again and again.

- `paused` keeps the picture; `stopped` takes the camera, the screens, the sounds
  and the actors away and leaves what the keys set.
- `loop` starts again at the end (one with a `length` of 0 plays once); `hold` stays on
  the last picture until it is stopped, which is what to use before a scene change.
- `speed` below 0 plays it back to the start.

The game hears `timeline_start`, the file's own events, and `timeline_end` (its
number is 1 when it was skipped).

While it films, the players' own actions read as up, as under a menu
(`takes_input`), and the picture and the sound are the film camera's. Of two that film
at once the one that began last is seen, and the other again when it is over; one with
a higher `priority` is over both.

### Skipping

The players hold `skip_action` (Esc, Backspace or a pad's B) for `skip_seconds`;
`skip_by` says whether one player is enough, all have to want it, or the host's
does (on a server nobody plays at, the first player who is there; the others are not
shown how). The same key tapped still pauses the game. On a phone the touch controls
have a button for it while a film is on (`touch.skip` in `strings.json` is what it says).

- `run`, the default, plays the rest at once, unseen and unheard: every step it
  would have taken, physics and scripts included. The state digest afterwards is the
  one of the scene watched to its end. A play test that skips it (`t.press("ui_back", 1)`)
  is past it when the press is over, and so is a `play_look`; `step` counts every step of it.
- `jump` puts the clock at the end in one step: everything the file does is done,
  in its order, and the rest of the world has not moved on meanwhile.
- `no` is for a scene nobody may skip. The game itself still can.

### Saved, rolled back, joined late

The clock is the state. A save needs only the `Timeline` (give its entity a
`Persist`); a rollback and a rewind bring back the rest with the world. In a game
saved after a film, whoever the save holds themselves (`Persist`) is where the save
says; what only the film moved is where the film left it.

In a match everybody sees it, by the host's clock, and nothing has to be set up for that:
start it by its name, or have it in the scene. A skip is always a `jump` there, and
leaves the same world on every machine. Somebody who joins late sees the film from where
it is, or the world it left (docs/NETWORKING.md → "Stories in a match").

## Talk

A **conversation** is a file too, `talks/<name>.talk.json`, and an entity's `Talk`
component speaks it:

```json
{
  "speakers": [
    { "id": "guard", "name": "@guard", "entity": "Guard", "speaking": "Talk", "listening": "Idle" },
    { "id": "hero", "name": "Mira", "entity": "Hero", "color": [0.6, 0.85, 1] }
  ],
  "lines": [
    { "if": "met_guard", "who": "guard", "say": "You again.", "go": "ask" },
    { "who": "guard", "say": "@guard.halt", "voice": "assets/voice/halt.wav", "do": "met_guard = true" },
    { "id": "ask", "who": "guard", "say": "What is it you want?", "choices": [
      { "say": "Here is the key.", "if": "has_key", "do": ["has_key = false", "emit gate_open"], "go": "thanks" },
      { "say": "What key?", "once": true },
      { "say": "Nothing.", "go": "end" }
    ] },
    { "who": "guard", "say": "The one in the well.", "go": "ask" },
    { "id": "thanks", "who": "guard", "say": "Go through." }
  ]
}
```

It is read from the top, like a script. A line whose `if` does not hold is passed
over; one with no `go` goes on to the next in the file; `"go": "end"` ends the
conversation, and so does the end of the file. An answer leads to its own `go`, or
to the line after the question.

| a line has | |
| --- | --- |
| `id` | what a `go` calls it |
| `who`, `say` | a speaker's `id` and the words (`@key` from `strings.json`; `{coins}` shows a variable), at most 191 bytes: about what is read in one go. A line without `say` only does something |
| `if`, `once` | said only when this holds ("Conditions"), or the first time only |
| `voice`, `volume` | the recording, heard from the speaker |
| `clip` | a clip the speaker plays once, before the one they speak with |
| `do` | what saying it does ("What a line does") |
| `for` | it goes on by itself after so many seconds |
| `choices` | at most 8 answers, each with `say`, `if`, `once`, `do`, `go` |
| `shot` | the picture while it is said, a shot as in a time line |

With `for` on a question the players have that long to answer; then its own `go` is
taken. For the whole file: `waits_for`, `aside`, `camera`, `blend`, `hud`, `reveal`,
`skip`, all below.

### Starting one

The usual way is a `Switch` on whoever is spoken to, and a row on it (the player
carries the tag `player`, as for any `Switch`):

```json
{ "id": 12, "name": "Guard", "components": {
    "Talk": { "file": "talks/gate.talk.json" },
    "Switch": { "trigger": "interact", "size": [1.5, 1, 1.5], "reactions": [ { "on": "enter", "do": "start_talk" } ] } } }
```

`start_talk` and `stop_talk` take a name as the target (the entity's, or the file's:
`gate`), or none for the entity's own. From Lua it is `zigame.talk.*`
(docs/SCRIPTING.md → "Conversations"), from a time line its `talks` list, and
`"state": "on"` in a scene speaks it from the start. One that is on goes on when it
is started again; two at once are both spoken, and the players answer the first.

The game hears `talk_start`, `talk_line` (its number is the line's, from 1),
`talk_choice` (the answer's, from 1) and `talk_end` (1 when it was hurried or
stopped), about the entity that speaks, besides whatever the lines tell it.

### What the players do

`ui_accept` (Enter, Space, a pad's A) or a click goes on; the first press while the
words are still coming shows them all. `ui_up` and `ui_down`, or the mouse, walk the
answers; a game that locks the cursor has it back while there are any to pick. Holding
`ui_back` hurries on to the next question, everything on the way done; `"skip": false`
refuses that. While it is on, the players' own actions read as up.

`"aside": true` is for what is said in passing: nobody's input is taken, no camera
moves, every line goes on by itself after its `for` seconds or the time it takes to
read, and the words are a subtitle.

### Who is filmed

Whoever speaks is filmed over the shoulder of whom they speak to, always from the
same side of the two; a question stays on the one who asks. Give a line a `shot` for
a picture of its own, `"camera": false` for none at all, and `blend` for the seconds
the way there and back takes. While it films, the game's HUD is away, as under a time
line ("The picture"); `"hud": true` keeps it. The speakers turn no heads and take no
steps: a clip, `LimbIK`'s look or a time line does that. A guard on patrol (`NavAgent`)
stands until it is over and then goes on; what is said in passing stops nobody.

A conversation in a film has the picture from the very moment it begins at. Whatever else
the file has for that moment comes with its first words: a key jumps, a sound is heard,
and a new shot is seen once the last word is said, or under the words with
`"camera": false`.

### The words on the screen

They are on the engine's own screen, `talk`, in the game's theme: a box as big as
what is in it, in a window of any shape. The letters are as large as the player wants
(`text.size`), as far as all of it has room; where it has none, a long question with
eight answers in a phone held upright, they are smaller, down to half. An answer too long
for a line is a taller button. The box is over the game's HUD and its windows and under
every menu that takes the input, and subtitles stand above it. The styles it names are
`talk` (the box),
`heading` (the name) and `hint`. What it says itself is English until
`strings.json` has these lines: `talk.go_on` (`{keys}: go on`), `talk.waiting`
(`Waiting for {count} more`) and `talk.hold` (`Hold {keys} to skip`). `{keys}` is the
button of what the player has in hand.

A game that lists a screen called `talk` in its `Screens` gets that one instead. The
engine fills the widgets it names as its own, of any kind, and leaves the rest. While
nothing is said the screen is the game's, to show and to hide like any other:

| widget | what it is |
| --- | --- |
| `TalkBox` | shown while a conversation says something |
| `TalkName`, `TalkText` | who says it, in their `color`, and the words |
| `TalkChoices` | shown while there is something to answer |
| `TalkChoice1` … `TalkChoice8` | the answers that are offered, from the top; the one a player is on has the focus. The words are on the widget, or on a `TalkChoice1Words` … if there is one |
| `TalkTime` | a `Bar`: the time left to answer |
| `TalkHint` | what goes on, or who is waited for |
| `SkipPrompt`, `SkipText`, `SkipHold` | how to skip a film, shown for a while after any press, and how much of the hold is done |

`zigame screen <p> layout talk --size 800x600` measures it with a question on it.

### For several players

`waits_for` says who has to be done with a line before the next: `any`, the first who
presses (the default); `all`, the slowest of them too, and an answer is the one most
of them gave (as many for each: the first player's); `host`, the host's own player, or on a
server nobody plays at the first who is there. Who is waited for is on the screen: with
`all`, a player who is done reads how many are not; with `host`, the others read that
somebody is waited for, see the answers, and have no key to press and none to pick. In a
match only the players who are there count, each answers at their own machine, and the
host says which line is on (docs/NETWORKING.md → "Stories in a match").

### Conditions

| written | holds when |
| --- | --- |
| `has_key` | it is true, or a number that is not 0, or a word |
| `not has_key` | the opposite |
| `coins >= 3` | compared: `<` `<=` `>` `>=` `==` `!=` |
| `hero == "Mira"` | the word is this one |
| `coins >= 3 and has_key` | both |
| `has_key or strength > 5` | either; `and` binds closer |

A name is a variable the scene's `Variables` declares, or a quest: `quest.harbour`
once it was started, `quest.harbour == done` (`off`, `on`, `done`, `failed`), and
`quest.harbour.key` once that step is done. A name nobody knows makes its part
false, whichever way it is asked.

### What a line does

| `do` | |
| --- | --- |
| `coins += 5`, `coins -= 5` | add to a number, or take from it |
| `coins = 0`, `has_key = true`, `hero = "Mira"` | set a variable |
| `emit gate_open`, `emit gate_open 3` | tell the game: `zigame.on`, a `custom` reaction row |
| `play intro`, `stop intro`, `skip intro` | a time line |
| `start harbour`, `done harbour`, `fail harbour`, `done harbour.key` | a quest, or a step of it |

One of them, or a list, done in order. It is done when the line comes up, and once.

## Quests

A **quest** is a file, `quests/<name>.quest.json`: what there is to do, and what in
the game says that it is done.

```json
{
  "title": "The way to the harbour",
  "text": "The gate is shut after dark. Somebody has the key.",
  "when": "met_guard",
  "steps": [
    { "id": "key", "text": "Find the key", "when": "has_key" },
    { "id": "coins", "text": "Pick up three coins", "on": "collect Coin", "times": 3 },
    { "id": "gate", "text": "Open the gate", "on": "gate_open", "do": "coins -= 3" },
    { "id": "quiet", "text": "Wake nobody", "fail_on": "alarm", "optional": true }
  ],
  "do": "emit harbour_open"
}
```

The steps are taken in the file's order, each once those before it are done. What happens
in one step of the game is one thing after the other: what starts the quest, what its
first step waits for and what the second does may all come at one moment. Once it is over
nothing finishes it a second time, so what it gives is given once.

| a step has | |
| --- | --- |
| `id` | what a condition, a line and a script call it: letters, digits and `_` |
| `text` | what the player reads (`@key` from `strings.json`; `{coins}` shows a variable) |
| `when` | done when this holds ("Conditions") |
| `on`, `times` | done when this happened, so many times: an event of the game and whose it is, by name or tag (`collect Coin`, `death Merchant`, `enter Harbour`, `arrived Guard`), or one the game tells itself (`gate_open`). With `when`, it counts only while that holds. A variable that changes is no event: `when` and `count` ask for it |
| `count`, `to` | done when a variable has reached a number |
| `do` | what finishing it does ("What a line does") |
| `fail`, `fail_on` | it is lost when this holds, or happens, and the quest with it |
| `optional` | the quest is done without it, and is not lost with it |
| `hidden` | nobody is told of it before it is over |

A step that names nothing is done when somebody says so: `done harbour.key`. One with
only `fail` or `fail_on` is something not to do: it is watched from the start, and
kept once the quest is done. A quest has `do` for its reward, `fail` and `fail_on`
that lose all of it, `any_order` for steps that are all there from the start, and
`repeats` when it can be started again.

### Starting one

- By itself, when its `when` holds or its `on` happens: the scene's `Quests` has to
  list it.
- With a row, `start_quest` and its name as the target; with `"do": "start harbour"`
  on a line of a conversation or a step of another quest; from Lua,
  `zigame.quest.start("harbour")` (docs/SCRIPTING.md → "Quests").
- With `"state": "on"` in the scene's `Quests`: it is on from the start, and on the
  tracker when the same `Quests` has it as `"tracked": "harbour"`. One that an update of
  the game adds this way is on in older saves too, and on the tracker when nothing else is.

```json
{ "id": 2, "name": "Game", "components": {
    "Variables": { "vars": [ { "name": "has_key", "kind": "flag" } ] },
    "Quests": { "quests": [ { "name": "harbour" } ] } } }
```

`Quests` is what the game knows of them: the state of each and how far its steps are,
one per scene, at most 64 quests of 32 steps. A scene without one gets it with the
first quest somebody starts, on an entity called `Quests`. It is saved with the game:
a save keeps a step by its place in the file, so in a game that is out, new steps go
to the end. A quest that is new to a save is as the scene has it: on, when a new game
begins with it. Like the variables, it belongs to its scene.

Conditions are asked every step of the game, so it does not matter who writes a
variable, or how. The game hears `quest_start`, `quest_step`, `quest_done` and
`quest_fail`, about the entity with the `Quests`; the number is the quest's row,
from 1.

### The tracker

The quest that was started last is on the engine's own screen, `tracker`: its title,
up to six steps with what they have counted, and for four seconds how it ended.
It gives way to a menu, a film and a conversation. The game turns it to another
quest with `zigame.quest.track`, and `"tracker": false` in `Quests` shows none. The
styles it names are `quest` (the box) and `heading`; what it says itself is `(optional)`,
`Done` and `Failed`, or what `strings.json` has for `quest.optional`, `quest.done` and
`quest.failed`.

A game that lists a screen called `tracker` gets that one instead, with these widgets
filled, of any kind:

| widget | what it is |
| --- | --- |
| `QuestTracker` | shown while there is a quest to show |
| `QuestTitle`, `QuestResult` | its title, and how it ended |
| `QuestStep1` … `QuestStep6` | the steps; the words are on the widget, or on a `QuestStep1Words` … if there is one |
| `QuestStep1On`, `QuestStep1Done`, `QuestStep1Failed` | shown while the step is there to do, done or lost |
| `QuestStep1Count` | `2/3`, while it counts |

### Names on a screen

Any other screen may say as much as it likes, a page of all quests for one:

| written in a `Text` or a `Bar` | |
| --- | --- |
| `{quest.title}`, `{quest.text}`, `{quest.state}` | of the tracked quest |
| `{quest.progress}` | `2/4`: how many of the steps it waits for are done; a `Bar` is that full |
| `{quest.step}`, `{quest.step.progress}` | the first step there is to do, and how far it is |
| `{quest.steps.2}`, `{quest.steps.2.state}` | the second step a player knows of |
| `{quest.harbour.title}`, `{quest.3.title}` | of the quest called so, or in that row of the list; all of the above work this way |

A variable the game itself declares by such a name is what is shown. `zigame check` names
a screen that asks for a quest there is no file for, or for something a quest does not
have.

## From the command line and the agent

A time line can be made, read, changed and looked at without opening the editor. The
chat has the same four under `/`. It is written in `timelines/` itself and nowhere else:
in another folder nobody would find it again.

| `zigame timeline <project> …` | the agent's tool | |
| --- | --- | --- |
| `ls` | `get_timeline` | every time line, conversation and quest, and who plays each |
| `show <name>`, `show <name> 2.5`, `show <name> keys` | `get_timeline` | its rows, what is on at 2.5 s, one list |
| `fields`, `fields shots` | `get_timeline` | what the file, or a row of a list, can hold |
| `shots <name> <words>…` | `set_timeline` | make the pictures from words |
| `set`, `add`, `rm` | `set_timeline` | change it |
| `strip <name>` | `timeline_strip` | play it and look at pictures of it |
| `play <name>` | `timeline_strip` | play it and only say what happened |
| | `play_timeline` | play, pause, resume, skip, stop or seek it in the running game |

`<name>` is the file's own (`intro` for `timelines/intro.timeline.json`), its path, or
the entity that plays it, whichever scene that one is in. A change is one `edit:` checkpoint from the command line and
from `/`; the agent's is kept by its own. Every answer ends with what `zigame check`
would say of this time line, asked of the scene that plays it.

### Reading one

`show` gives the rows in the order of time, each after the name a change calls it by:

```
timelines/intro.timeline.json: 4 s, bars 2.39: 2 shots, 2 keys, 1 line
"Film" in scenes/main.json plays it
shots[0] { "at": 0, "name": "yard", "position": [0, 2, 9], "look_at": "Gate" }
keys[0] { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [0, 1, 0] }
lines[0] { "at": 1.5, "for": 1, "who": "Guard", "text": "Halt!" }
keys[1] { "at": 3, "entity": "Gate", "field": "Transform.position", "value": [0, 4, 0] }
shots[1] { "at": 3.5, "camera": "game", "blend": 0.4 }
```

A long one is given in parts (`--from 40` for the next, `--detail` for all of it).
With a second it says what is on then, every key's field with the value it has:

```
timelines/intro.timeline.json. At 2 s of 4:
  shots[0] "yard" is the picture, from 0 to 3.5 s
  Gate Transform.position = [0, 2.5, 0]
  lines[0] { "at": 1.5, "for": 1, "who": "Guard", "text": "Halt!" }
```

### Changing one

```bash
zigame timeline . set intro 'keys[1].at' 2.5 'shots[yard].fov' 35
zigame timeline . add intro keys '{"at": 0, "entity": "Gate", "field": "Transform.position"}'
zigame timeline . rm  intro 'keys[0]' 'lines[0]' bars
```

- A row is called by its place in its list or, where it has a name, by that
  (`shots[yard]`). `keys.1.at` is the same as `keys[1].at`, for a shell that takes the
  brackets for its own.
- In one call every row is called what it was before the call. Either all of it is
  done or none, and the file is put in the order of time again.
- `null` takes a setting off. Everything else is JSON, or a word.
- A key added **without a value** holds what its field has now in the open scene: put
  the gate where it has to be, and key it.
- A game that runs goes on with the changed file at once, from where it is. So it does
  with one saved by hand, a conversation or a quest too (docs/PROJECT_FORMAT.md → "Hot
  reload"). One that will not read goes on as it was, and the log says what is wrong.

### Shots in words

```bash
zigame timeline . shots intro \
  'Wide of the gate from above, slow push in, 4 s. Fade in.' \
  'Two-shot of Guard and Hero, handheld. Guard: "Nobody goes through here after dark."' \
  'Over Hero'"'"'s shoulder on Guard, focus on Guard, 3 s' \
  'Back to the player over 1.5 s'
```

A line is a shot, and the shots take the place of the ones the file had; its keys,
sounds and events stay. `-` reads them from the standard input. What comes out is a
file like any other: change it by hand from there.

| say | for example |
| --- | --- |
| how much is seen | wide, full, medium, close, detail; close-up, waist up, head to toe, establishing |
| of whom | anybody and anything in the scene by name, both, a camera of the scene |
| from where | from the left (their left, and the face still seen), in profile, three-quarter, from behind, from above, low angle, overhead, over Hero's shoulder |
| how it moves | push in, pull out, slowly, quickly, slightly, handheld |
| what is sharp | focus on Guard, blurred background |
| how it follows the one before | cut to, glide to, glide to Hero over 2 s |
| how long | 4 s, for 4 seconds, 0–4 s; without one, as long as its words take to read, or three seconds |
| what is said | Guard: "Halt!", or on a line of its own below the shot |
| the dark | fade in, fade out, fade to white |
| the whole | bars 2.39 |
| the way back | back to the player |

Each shot keeps its words as its `note`. The answer names what came to nothing ("nobody
and nothing here is called …"); a line that says nothing of a picture is refused.

### Seeing one

`strip` plays the time line from its start, in a copy of the open scene and with nobody
else's hand on it, and puts pictures of it on one sheet,
`.zigame/timelines/<name>.png` or `--out`. Without seconds it takes every shot as it
begins (or while its first words are on the screen) and as it ends, never in the dark
of a fade; `--frames 8` takes eight, evenly. Beside the pictures it says what is in
them, and what was said and heard:

```
1: 0.80 s, "yard" from 0.0, 2.0, 9.0, 20 % covered; in it Gate middle (10 % tall), Crate right (9 % tall)
2: 1.90 s, "yard" from 0.0, 2.0, 9.0; in it Gate middle (10 % tall), Crate right (10 % tall)
heard:
  0.02 s Film: event timeline_start
  1.02 s Film: sound assets/sfx/gate.wav
  2.02 s Film: event gate_open 7
  2.50 s Guard: "Who left it open?", to 4.75 s
over at 5.00 s; the picture went back to the player
```

So a shot that has nobody in it, a script that fails when the gate opens, and a film
that cuts back without a glide are all found without looking. What is heard again and
again is counted, and a variable that goes on changing, a clock, is told by what it came
to (`Game: variable clock went on to 5`). A conversation inside it is read along with, at
the pace of a reader, and a question gets its first answer. The game that is open is as it
was, and so is the player's progress.

## Checking

A row that names nobody does nothing, and a film that is missing half of itself
still plays. So `zigame check` holds every story file against every scene that plays
it (by a component, by a reaction row, or because another story file starts it) and
says where in the file, what, and the nearest there is:

```
timelines/gate.timeline.json: the key at 2 s for "Gate": Light has no field "intensty" (did you mean "intensity"?)
talks/guard.talk.json: lines[3].if names "has_kye", which scenes/main.json declares no variable for (did you mean "has_key"?)
```

A scene that is open is asked as it is there, saved or not; while the game plays, as it
was when Play began.

A story file that nothing in a scene plays, because a script does, is said to be one,
and held against the start scene: what it names wrong is a warning then, since the
script may play it in another. So is what a prefab plays, whose own names are good too:
whoever comes from it may come into any scene.

| it looks at | and finds |
| --- | --- |
| names | nobody in the scene is called that: a warning, since a script may make them later |
| cameras, clips, effects | one with no `Camera`, no `Animator`, no such clip or layer, no `Effect` and no `ParticleEmitter` |
| who plays it | a time line with shots on something that is seen, run into or has a `Camera` of its own: it is the film's camera, and goes where each shot is seen from |
| `field` and `value` | no such component, field, row or field of the script; a value of another kind or out of range; somebody who falls and has no key that says they stood before |
| files | a sound, a voice, a prefab or an inner file that is not there; a screen the scene's `Screens` does not list |
| keys | a film's `skip_action`, or a `Switch`'s `action`, that the project's input map does not have |
| conditions and doings | a variable the scene does not declare, a word held against a number, a quest or a step there is none of, a time line or a conversation nobody has |
| words | a `{name}` nothing answers, an `@key` that `strings.json` does not have; once the game speaks another language, words written without a key |
| ways | a line nothing leads to, and a conversation that has no way to its end (one with `aside` may go round) |
| quests | two `Quests` in one scene, a listed quest with no file, one that starts by itself and is in no list |

What is wrong in the file itself, a key it does not have or a time that is no
number, is told once, whoever plays it, and nothing of it plays until it is put right.

## One to take apart

The example `afterimage` has the evening before its fight in `scenes/gate.json`: 38
seconds with four cameras of its own, two people who talk, a question, a gate with its
creak and its dust, and then the player walks through it to the ring.

```bash
zigame new Evening --example afterimage
zigame timeline Evening strip evening --out evening.png   # its pictures on one sheet, and what is heard
zigame test Evening tests/gate.lua                        # watched, and skipped
```

In the editor, open `scenes/gate.json` and press Play.

| file | what it shows |
| --- | --- |
| `timelines/evening.timeline.json` | A camera on a path, one that keeps Rei in frame, one that keeps both, one on the ground, and the glide back to the player's own. Rei walks by two `keys` and one `clips` row whose `speed` fits the ground she covers. The gate's two leaves turn on empty parents at their hinges. |
| `talks/gate.talk.json` | Starts at 13.8 s, where a shot does, and the film waits for it: so the gate opens when the players are done reading, not at a second of the clock. Two answers, `bold = true` and `bold = false`, which the game keeps. The first line is for later: it is said only once the quest is on. |
| `quests/evening.quest.json` | The conversation's last line starts it. A `Trigger` in the yard, a bell nobody has to strike and the ring's `SceneLoader` are its steps, by their entities' names. |
| `scripts/walk.lua` | The player's own movement. It asks nothing about the film: while one is on, the players' actions read as up. The way through is `gate_open`, a flag the film keys. |
| `cues/bell.cue.json` | The bell in the yard, as every machine of a match hears it when she strikes it. |
| `tests/gate.lua` | How a play test reads a conversation, answers it and skips a film. |

`Film` holds the `Timeline`, set to `playing`, so the scene opens with it. `Kai` holds the
`Talk`, and a `Switch` that starts it again: its `action` is `light`, because this project has
an `input` of its own and no `interact` in it. `Game` holds the `Variables` and the `Quests`.

For a match the scene has two `Replicated`, `Game`'s for its variables and Rei's for where she
is and what she plays (`Transform,Animator`), and the bell's row is a `cue`. The film, the
conversation and the quest need none: a guest sees the same evening, from the start or from the
middle (`evening_scene_tests.zig`).
