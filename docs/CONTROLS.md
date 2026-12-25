# Controls the player can change, and options for everybody

`project.json` says what the game's buttons are (docs/PROJECT_FORMAT.md → "Input map"). This page is
the other half: what a **player** makes of them, on their own machine, without the project changing at
all. Another key for Jump, the stick the other way up, larger words, colours they can tell apart, less
shaking. A game has all of it without doing anything.

## The player's own settings

They are one file beside the saves, `player settings.json`, and never in the project:

```json
{ "zigame_player_settings": 1, "players": [
  { "controls": { "jump": { "keyboard": ["J", "Mouse2"], "pad": ["west"] },
                  "Horizontal": { "negative_keyboard": ["Q"] },
                  "sprint": { "once": true } },
    "options": { "look.mouse": 1.5, "colors": "deutan" } } ] }
```

- `players` has a row for each player at this machine, the first is player 1. Only what is changed is
  written: an action the file does not name, and a device it leaves out, are the project's own. A
  later version of the game that adds an action, or gives one another button, reaches everybody who had
  not changed that one.
- `keyboard` is keys and mouse buttons, `pad` a controller's buttons, triggers and stick directions
  (`-lefty`); an axis has the other end's in `negative_keyboard` and `negative_pad`. A list is what the
  action has on that device, first the one a prompt shows. `[]` is nothing: cleared.
- `once` presses an action once instead of holding it.
- A name the game does not know is kept and passed over, and so is all that a later version of the
  engine wrote there: its options, its buttons, its number. A value out of its limits is held to them,
  and a file that does not read is one line of warning: the player has the game as it is.
- Every change is in the file at once, over what stands there by then, so two games that run at the
  same time keep each other's, and nobody ever reads half of it. If it cannot be written, the change
  holds until the game ends, and whoever made it is told: the page says *Not saved*, `zigame player`
  gives the reason and exit code 1, and the tool gives it in `kept`. A browser that refuses to keep it
  says so in its console only ([Saves](WEB.md#saves)).

**Whose settings count.** The file is a person's: read and written where a person plays, which is the
editor's own Play, `zigame run` in a window, a packaged game and the browser. A play test, a replay, a
headless run and the agent's own play have settings of their own that start with nothing changed and are
forgotten at the end, so no test passes or fails by what somebody likes.

**A changed key changes nothing else.** The player's inputs go behind the project's actions before
anything reads them, so a script, a match and a recording see `jump`, whatever was pressed: two people
in a match may have two sets of keys, and a recording plays the same after its player changed theirs.
The recording's header holds what the players had changed when it began, and whoever plays it again,
watches it in the editor or makes a video of it gets the game with those. Only what is there to be seen,
heard or felt goes, in a window, by the settings of whoever watches ("Larger words, less shaking, more time").

### The options

| Option | What it is | Can be | Unless changed |
| --- | --- | --- | --- |
| `look.mouse`, `look.stick` | how fast looking turns | 0.1 to 5 | 1 |
| `look.invert_y`, `look.invert_x` | looking the other way round | on, off | off |
| `sticks.swapped` | each stick does what the other did; one the player picked for a control stays | on, off | off |
| `sticks.dead_zone` | how far a stick moves before it counts, when that is more than the game's own | 0 to 0.6 | 0 |
| `touch.size`, `touch.opacity`, `touch.mirrored` | the buttons on the glass: how large, how clear, on the other side | 0.6 to 2, 0.2 to 1, on or off | 1, 1, off |
| `pad.rumble`, `pad.triggers`, `pad.light` | how strongly the controller shakes, triggers that push back, its light | 0 to 1, on or off | 1, on, on |
| `gyro.aim`, `gyro.speed` | looking by turning the controller | off, aiming, always; 0.1 to 5 | off, 1 |
| `hold.once` | what has to be held stays on from one press to the next | on, off | off |
| `hold.timing` | how long a tap, a double tap or a series of buttons may take | 1 to 4 | 1 |
| `one_hand` | the whole game on one side | off, left, right | off |
| `game.speed` | the whole game slower | 0.5 to 1 | 1 |
| `text.size` | words and pictures on every screen | 1 to 2 | 1 |
| `colors`, `colors.strength` | moves colours that look alike apart | off, protan, deutan, tritan, contrast; 0 to 1 | off, 1 |
| `shake`, `flash` | how much the picture shakes and flashes | 0 to 1 | 1 |
| `subtitles`, `subtitles.size`, `subtitles.background`, `subtitles.speaker`, `subtitles.direction` | what is said, in words | on or off, 1 to 2, 0 to 1, on or off, on or off | on, 1, 0.6, on, on |
| `read_aloud` | what a menu says and what is chosen in it, spoken by the system | on, off | off |

The rows down to `one_hand` are each player's own; the rest, the clock, the picture and the sound, are
one for everybody at the machine, and player 1's.

- An action's value never leaves −1 to 1. A look speed over 1 therefore gets to the game's own top
  speed sooner and stops there, on the mouse and on the stick.
- `hold.once` is for actions that are held: those the project marks `"held": true`, and without the
  mark those called sprint, run, aim, crouch, block, sneak or the like. One action alone is `once`.
- `gyro.aim` works in every game with a look action: whatever looks with the mouse or a stick then
  looks with the controller too, a real turn of 90 degrees a second as the stick half way over, times
  `gyro.speed`. `aiming` is only while the game's aim, scope or zoom action is on, or while the left
  trigger is held in a game without one. It is for a controller that feels itself turn (DualShock 4,
  DualSense, Switch Pro, Steam Deck). It finds its own rest while the controller lies still, so
  there is nothing to calibrate, and a reversed view does not reverse the hands.

### Changing them

A person does it on a page in the game. The same thing from outside:

```
zigame player <dir> ls                          what is changed, and everything that can be
zigame player <dir> bind Jump K                 another key; swap, take or both when it is somebody's
zigame player <dir> bind Jump west player=2     a controller's button, for player 2
zigame player <dir> clear Jump keyboard         nothing on it
zigame player <dir> once sprint on              pressed once instead of held
zigame player <dir> set text.size 1.5           an option
zigame player <dir> reset [controls|options|Jump]
```

An agent has the `player_settings` tool with the same words, and `/bind Jump K` and
`/player_settings text.size 1.5` do it in the editor. While nothing plays and in a person's own game they
change the person's file, so a tool call asks first; in the agent's own play they change that run alone.
While the game runs its answer also says, under `now`, what each control is doing at this frame and why one
does not come (docs/PROJECT_FORMAT.md → "Input map").

A key another control has is refused with whose it is, until the call says which way: `swap` (it gets
the one this control had), `take` (it goes without) or `both` (one press does both). Some inputs are
nobody's to give away: the key that opens the menu, keys the system keeps, half a stick for one end of
an axis.

## The controls page

A game has two screens ready, whether it lists them or not: `controls` and `accessibility`. Any button
shows one, and a script does with `zigame.ui.show("controls")`:

```json
{ "Button": { "label": "Controls", "reactions": [ { "on": "click", "do": "show_screen", "target": "controls" } ] } }
```

Each is a page of rows in the game's own theme, words and font. A control's row has its keys, or the
controller's buttons, drawn as they are printed: press one, press the new key, and it is changed. What
another control already has is asked about, *Swap*, *Take it* or *Both*, and until it is settled both
are in the danger colour. Delete or a controller's left button clears one, *Reset this page* asks
twice, Back goes to the menu behind. All of it works with the keyboard alone, a controller alone and
the mouse, in a small window and in an upright one. In a network match the others play on meanwhile
(docs/NETWORKING.md → "A menu in a match").

`controls` has the pages keyboard, controller, looking and touch; `accessibility` has timing, seeing
and hearing. What nothing in the game hears of is left out, and a page with nothing on it is not there:
no touch page where nothing is touched, no looking page in a game that never looks, no *Time for a
press* where every press counts at once.

**A page of the game's own** is one component on a screen, `SettingsPage`: it makes its rows, tabs and
buttons when the screen is shown, and the file keeps the one component.

```json
{ "id": 4, "name": "Options", "parent": 1, "components": { "SettingsPage": {
  "pages": "keyboard,controller", "rows": 6, "size": [900, 0],
  "reactions": [ { "on": "focus", "do": "play_sound", "target": "tick" }, { "on": "click", "do": "play_sound", "target": "press" } ] } } }
```

`pages` says which and in what order (`keyboard`, `controller`, `looking`, `touch`, `timing`, `seeing`,
`hearing`), `player` whose settings, `rows` how many are in view before the list moves; its rows of
reactions hear `click` and `focus`. A screen in the scene's `Screens` list that is called `controls` or
`accessibility` is shown instead of the engine's.

- Two people at one machine choose whose settings they change on the first row.
- A control is called by its action's `label` in `project.json` (an axis has both ends in it,
  `Left / Right`), or by its name made readable (`throw_far` is "Throw far", `p2_jump` of a second
  person at the same keyboard "Jump (Player 2)"), and stands under the context it belongs to.
- **Which controls it has** is the game's to say: `"controls": ["Horizontal", "jump"]` in `project.json`'s
  `input` names them, or `"player": false` leaves one action out (docs/PROJECT_FORMAT.md → "Which
  controls a player has"). A game on the engine's own actions that says neither lists all seven.
- **Its words in other languages** are lines of `strings.json`, each with a name of its own:
  `settings.keyboard`, `settings.reset`, `options.look.mouse`, `controls.jump` (an action, before its
  `label`), `contexts.driving`, `buttons.space`. What is not there is said in English.

## Button prompts

`{action:jump}` in any text shows the button a player presses for it, drawn as it is on what they hold:

```json
{ "Label": { "text": "{action:jump} jumps, {action:Horizontal} walks" } }
```

On a keyboard that is a key with *Space* on it, on an Xbox controller a round A, on a
PlayStation controller the cross; a Switch controller's A and B are the other way round, as printed. On
a phone it is the button drawn on the glass, with the words that are on it, or the stick.
It works in a HUD `Label`, a screen's `Text` and `Button`, a line of `strings.json` and what a script
puts on the screen, in the size, font and colour of the words around it, and it changes by itself: when
the player picks up another device, when they give the action another key.

| In the text | Shows |
| --- | --- |
| `{action:jump}` | the first button of `jump` on the device in the player's hands; the other device's when it has none there; a dash when it is on nothing |
| `{action:jump 2}` | what player 2 presses |
| `{action:Horizontal}` | an axis: its stick, or the keys of both ends |
| `{action:Horizontal-}`, `{action:Horizontal+}` | one end of it |
| `{action:Horizontal,Vertical}` | two axes as one: a stick, or W A S D |
| `{action:special}` | a combo: every button of it in order |

- **What is drawn is the engine's own**, simple shapes in the colour of the text: no maker's picture
  files, and nothing to add to a project.
- **Whose controller it is** comes from its name. One the engine does not know shows an Xbox
  controller's letters.
- **A key shows what is printed on it.** A native game names its keys by their print. In a browser a
  key is a place (W, A, S and D stay under the left hand on every keyboard), and the prompt still says
  what this keyboard has there: Z, Q, S and D on a French one, as soon as the browser or a first press
  has told it.
- `zigame check` names an `{action:…}` that no action answers, and the closest name.
- `zigame screen <dir> layout`, `get_screens` and the other lists in words write a drawn button as
  `[Space]`.
- **A script reads what was written.** `zigame.ui.get_text` answers `{action:jump} jumps` and never the
  button: which one that is differs from one machine to the next, and a match and a recording must
  not. `zigame.input.device()` says what the player holds, to show something else for it.

## One hand

`one_hand`, an option on the page `accessibility`, puts the whole game on one side of the controller, and
of the keyboard, for somebody who plays with one hand. A game needs nothing for it.

**On a controller** one side has a stick and seven buttons, which is less than most games ask for, and
the thumb is on the stick. So the shoulder and the trigger do what is pressed most, and the game has two
halves: a tap of the stick goes from one to the other.

| The left hand | First | After the tap |
| --- | --- | --- |
| the stick | moves (the left stick) | looks (the right stick) |
| shoulder, trigger | A, right trigger | left shoulder, left trigger |
| the cross: down, right, left, up | right shoulder, B, X, Y | the cross itself |
| the small button | Start | Back |

The right hand has the same on its own side: its shoulder is A in the first half and the left shoulder in
the second, and its stick walks before it looks.

- **Kept down, the stick is the button it is in the game**: a prompt says *hold* before it. A tap is at
  most a quarter of a second, longer with `hold.timing`.
- **Nothing is left out.** A button nobody wants in one half keeps what it does in the other, and a
  control that finds no place takes a free one, firing and aiming first. A small game therefore has all
  its buttons in both halves, and one that never looks around has only one half: its stick is an
  ordinary button.
- What is on stays on over a tap, a sprint that is pressed once for instance. A button that is
  another control's in the new half is let go first.
- **A prompt says where a button is now**: `[LS][LB]` is a tap of the stick, then the shoulder.
- In a menu the left hand walks with its stick, presses with the shoulder and goes back with the
  trigger. The right hand walks with its stick and has A and B as ever.

**On a keyboard** there is room for everything on either side. Each control gets one more key near the
hand and keeps those it had: the arrows walk and I J K L look for the right hand, W A S D and T F G H for
the left, and the keys round them do the rest. Keys a player chose themselves stay as they are.

**The controls page shows this hand's own buttons**, and a press on it gives a control the button that is
there in the game for two hands. What somebody changed is therefore still theirs when they turn the
option off, or when somebody else plays. `zigame player <dir> ls`, the tool and the rows of
`zigame.player.controls` say the way to press each control in `one_hand`.

## Larger words, less shaking, more time

- **`text.size` enlarges every screen as a whole**: the words, the pictures and the room round them grow
  together and stay where the game put them. It goes as far as everything on the screen is still
  whole, so a screen that is full already grows less than one with room, or not at all. HUD labels and name
  tags grow by themselves, each as far as the window has room.
- **`shake`** is the player's share of every camera shake, and **`flash`** of what blinks by itself: a body
  that lights up when it is hit, the flash over the whole picture at a hard one or from an effect and the
  sudden light of that effect (docs/EFFECTS.md → "Shakes"), and a storm's lightning. At 0 the picture
  holds still and nothing blinks: a strike is a weak light that comes and goes slowly.
- **`game.speed`** makes the whole game slower, its clocks and its enemies too, so nothing in it changes
  but the time there is to act. Music and sounds keep their own speed. Never in a network match, where
  everybody has the same time.

None of it is in a save or a match, and no script can tell the difference in the game's world: it is one
pair of eyes at one machine. **A recording that is watched in a window** therefore shakes, flashes and
rumbles, and has the colours, the subtitles and the voice, as whoever watches it wants them. Its words are
as large as they were for whoever played, because where a click landed depends on it. A video made of it
shakes and flashes as it did for them, with their subtitles, in the game's own colours.

## Colours

`colors` moves colours that look alike apart, over the finished picture: the world, its labels and the
screens. `protan`, `deutan` and `tritan` are for eyes that see less red, less green or less blue; what
they lose of a colour is given to the light they do see. `contrast` parts light from dark. `colors.strength`
is how far. With the option off not a byte of the picture is another. It is the player's window alone: a
`screenshot`, a capture and a video have the game's own colours.

It helps with a game that has red against green in it. A game that never needs it is better: say with a
shape, a mark or how light it is whatever the colour says.

**`check_colorblind` finds the places in a picture of the game**, a screenshot or any other in the project. It
takes the picture apart into its few large colours and names each two that everybody else tells apart and
these eyes do not, how much of the picture they are and where:

```bash
zigame screenshot . --out shot.png
zigame colorblind . shot.png
# shot.png: 1280 x 720, 7 colour(s)
# alike to somebody who sees less green (deutan):
#   #5c8228 (41.0 %, around 640,540) and #aa5a28 (2.0 %, around 1024,504): 57 apart, 4 to them, 35 with their option on
zigame colorblind . shot.png see=deutan          # also writes the picture as they see it
zigame colorblind . shot.png see=deutan helped   # ...with their own option on
```

Under 10 apart is hard to tell, over 22 anybody sees two. A pair that means nothing, a roof and a tree, can
stay; an enemy and a friend cannot. An agent asks the same with the tool `check_colorblind`.

## Read aloud

`read_aloud` reads the game's menus with the system's own voice, for somebody who cannot see them. It
works on every screen of every game:

- **A screen that comes up** says its lines from the top, then what has the focus. A message box asks its
  question first.
- **Walking says what is new**: what this is called, what it is set to and, for an option, what it does.
  Down a list that is names and values alone. A value that changes is said where it stops.
- **A line that changes is said once it holds still.** A clock, a counter and text that is typed out
  letter by letter are not.
- **A button with only a picture is called by its entity's name**: give it one that says what it does.

The world, HUD labels and subtitles are not read. What matters there a script says, and only those who
asked for it hear it:

```lua
zigame.player.read_aloud("Two minutes left")                  -- after what is being said
zigame.player.read_aloud("Danger behind you", { now = true }) -- instead of it
```

Four lines wait at most, on every system: what is older by then is no news any more, and is not said.

The voice, its language and its speed are the ones this person chose for their system: Windows' speech,
macOS' `say`, and on Linux `spd-say` (speech-dispatcher) or eSpeak. A game in the browser uses the
browser's own, and only one that works on this machine (docs/PRIVACY.md). A machine with no voice says so in
the log.

A test hears nothing and reads it instead: every line is a `read_aloud` row of the trace
(`zigame events <dir> --kind read_aloud`), in a run nobody plays too.

## What a game lacks

`zigame check` ends with what a game lacks for the people who play it, each with what to do about it.
Nothing there is broken, so they are `info` lines, and the command answers 0 as before:

- no way to the pages `controls` and `accessibility`, once the game has a screen
- a controller that runs out of power, and nothing that waits for it (`"lost_controller": "pause"`)
- a line that names keys a player may have changed ("Press Space", "WASD to move", "Press Q or E"), with
  the `{action:…}` to write for all of them
- a control that has no key, or no button on a controller. `p2_jump` beside a plain `jump` is for a second
  person at the same keyboard and needs none: a controller has `jump` in whichever seat it is
- a page with controls that nothing in the game listens to, with the list to write (`"controls"`), and
  a control that a scene listens to and the list leaves out
- a recording on the `voice` bus without subtitles (docs/AUDIO.md → "Subtitles")
- a theme whose words are hard to read on what is behind them, or whose accent and danger are one colour
  to somebody who does not see red, green or blue

## From a script

`zigame.player.option`, `options`, `controls`, `listen` and `reset` (docs/SCRIPTING.md → "A player's own
controls and options") read and change the same things in a game that draws its own page.

## Limits

- Eight players at one machine; two inputs a device on the page and up to six in the file.
- With one keyboard split between hands (`input.keyboard_hands`) the keys are one set for everybody at
  it, and player 1's page changes them.
- What `zigame.player.controls` answers is not in a recording: use it to show, not to decide.
- `one_hand` is for a controller and a keyboard. The buttons on the glass are for two thumbs;
  `touch.mirrored` only changes their sides.
- A game has no setting for its language, so `read_aloud` speaks in the system's.
- Somebody has to turn `read_aloud` on once, on a page that is not read before it is.
