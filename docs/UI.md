# zigame — Screens and UI

Title screens, pause menus, health bars: the parts of a game everyone expects and nobody
wants to code. Everything here is **components in scene files** — there
is no UI language, no markup and no second scene format — and everything is drawn by dvui
in both hosts, the same route `Label` takes
(`docs/HUD.md`).

Read this before adding a widget, a screen or a theme key. The short version:

| I want | The answer |
| --- | --- |
| a menu | `ui/<name>.json`, a scene file with a `Screen` root |
| the game to know about it | a row in the scene's `Screens` component |
| a button that does something | a `reactions` row on it, `on: click` |
| a bar that shows a number | `Bar.source` = `{variable}` or `Component.field` |
| it to look different | `project.json` → `theme`, or `zigame theme . set pixel` |
| another language | `strings.json` and `@key` |
| to know it is not broken at 800×600 | `zigame screen . layout title --size 800x600` |
| a Continue, or a list of saved games to load | a `SaveSlots` ("Saved games: the slot picker") |
| levels in an order, a level select, options, credits | a `Levels` list, a `LevelSelect`, `Setting`s, a `Credits` ("A finished game's menus") |

## The widgets

### Editing in the preview

Type `/screens` in chat and choose a declared title, HUD, pause, or game-over
screen. Switching files saves the current scene first. Open `/screens` again and
choose **Back to game scene** to return. If a UI file was opened directly,
the picker reads the project's start scene to find that route and its screen
list, preserving unsaved widget edits.

Click a widget to select it, then drag to move it. Hold Ctrl during a drag to snap
to the 16-pixel grid (authored at 1080p). Drag the bottom-right handle to resize,
or press R and drag the widget body. Alt-click one of the nine anchor handles to
change its anchor while preserving its position. Esc cancels an active drag.
Every one of those writes **whole authored pixels** (a percent lane, a tenth of a
percent): a physical pixel is `1080 / height` of an authored one, and an unrounded
drag at 175 % wrote `offset [63.144836, 291.7727]` into `ui/title.json` (live
drive, 2026-09-24; `screen_edit.zig`, and a test at 1.0 and 1.75).
Double-click opens the usual component drawer; its Add palette contains Screen,
Panel, Text, Button, Bar, Image, Save slots and Continue (the last two are one
`SaveSlots` widget in its two modes — "Saved games: the slot picker" below), Level
select, Volume, Full screen and Credits ("A finished game's menus"). New widgets
become children of the selected widget or the screen root.

`/theme` opens the game theme sheet: choose Clean, Pixel, or Rounded, or edit
fonts, colours, sizes, and safe-area insets, then Apply. It writes `project.json`
through the same `set_theme` op used by the CLI and agent.

Game `Label`s are drawn beneath the screens in the same overlay frame. An
opaque title panel covers them; a pause screen's dimmer darkens them along
with the world. A HUD screen remains transparent around its widgets.

Eleven components, all in the `UI` category, all with the usual descriptors — so the
inspector, the JSON Schema, `set_component`, the MCP tools and `zigame check` know them
without a line of UI-specific code. `zigame schema <dir> Button` prints the authoritative
field list; the generated table in [PROJECT_FORMAT.md](PROJECT_FORMAT.md) has every field
of every one.

| Component | What it is |
| --- | --- |
| `Screen` | the root of one `ui/<name>.json`: its name, whether it pauses the game and captures input, its draw order and how much it dims what is behind |
| `Panel` | a box: fill, border, corner radius, padding, and a layout for its children (`absolute`, `column`, `row`) |
| `Text` | words in a box: wrapping, alignment, size, weight, outline, shadow, colour, font |
| `Button` | the thing a person presses; emits `click` and `focus` into its own `reactions` table |
| `Bar` | a bar that fills to show a number: a game variable or a component field |
| `Image` | a picture from `assets/`, with a fit mode and a tint — the file is read once and again only when its size or modified time changes (`hud_dvui.imageBytes`; it was read every frame, and two images could share one texture —) |
| `Screens` | one per scene (on the `Game` entity, like `Variables`): every screen the game has |
| `SaveSlots` | the saved games as buttons: a list to load or delete from, or one Continue (below) |
| `LevelSelect` | the game's levels as buttons: open, locked, best times; a press starts one ("A finished game's menus") |
| `Setting` | one of the player's options: a volume or full screen, kept for the player |
| `SettingsPage` | everything a player can change, as a page: their keys and buttons, looking, timing, text size, colours, subtitles (docs/CONTROLS.md → "The controls page") |
| `Credits` | one line per record of `credits.json` |

### The eight fields every widget has

`Panel`, `Text`, `Button`, `Bar` and `Image` each declare the same placement fields
(`src/components/ui_common.zig`), so learning one widget is learning all of them:

```
anchor       which point of the PARENT it is pinned to   (nine)
pivot        which point of the WIDGET is put on it      (nine)
offset       a nudge from there, in pixels at 1080p
size         width and height
width_mode   pixels (at 1080p) or percent of the parent
height_mode  pixels or percent
safe_area    pin inside the theme's safe area, not the window's edge
visible      off hides it and everything under it
```

The nine anchor points are the ones `Label` already uses:

```
top_left        top        top_right
left           center          right
bottom_left    bottom   bottom_right
```

**Anchor and pivot are different points**, and that is the whole trick: `anchor:
top_right, pivot: top_right` keeps a widget inside the frame as it grows, while `anchor:
top_right, pivot: top_left` hangs it off the corner. `offset` is always in screen
directions (+x right, +y down) whatever the anchor.

### Units, and whole pixels

`offset` and a pixel `size` are authored against a **1080-pixel-tall** window and
multiplied by `height / 1080` when the screen is laid out — the same rule the HUD's
`Label` follows (docs/HUD.md → "Units"), so one screen reads the same at 800×600, at
1280×720 and at 4K.

Every resolved edge is then **rounded to a whole physical pixel** (`layout.Rect.snapped`,
a panel's padded box inset before rounding so a child sized to its exact padded width never
rounds a pixel outside it),
which is what keeps a one-pixel border one grey line instead of two. A test asserts it at
three window sizes; nothing in the layout can produce a half pixel. Nor an infinite box: every
widget is held within a million pixels of the corner, finite (`layout.Rect.bounded`), so a screen
file's `offset` of 3e38 inside another lays out far off-screen instead of stopping the game.

A pixel `size` lane of **0** takes the theme's default for that widget: a `Button`'s
height is `theme.button_height`, a `Bar`'s is `theme.bar_height`. A percent lane of 0 is 0.

### Panels arrange their children

A `Panel` whose `layout` is `column` or `row` overrides its children's main-axis
placement: they are stacked `gap` apart and **centred as a group** inside the padded box,
each still aligned on the cross axis by its own anchor. That is the whole flow model — a
menu is a column of buttons. A stack that must hug an edge is an `absolute` panel with
each child placing itself.

**Siblings go in the scene tree's order**, never by entity id: the order the editor's tree
shows, which a person changes by dragging a row into the gap between two others and which
the file keeps as `"children"` / `"roots"` (docs/PROJECT_FORMAT.md → "Sibling order"). So
dragging Quit above Play in the tree puts Quit at the top of the menu — in the editor's
preview, in the game and in `zigame screen <p> layout`, which lists widgets in that order.
The same order is the draw order: of two overlapping siblings the later is drawn on top
and takes the click. The focus walk needs nothing: it goes by position (below), so it
follows the new rectangles. (It used to be by id, and a menu reordered in the tree kept its
old order on screen.)

## Screens

A screen is `ui/<name>.json`: **an ordinary scene file**. Same serialisation, same
`load_scene` / `save_scene`, same drawer, same schema. What makes it a screen is one
entity carrying a `Screen` component; the widgets under it are laid out against the window
instead of against the world.

```
MyGame/
  ui/title.json       a Screen root, a Panel, a Text and two Buttons
  ui/hud.json
  ui/pause.json
  ui/game_over.json
```

Because a screen is a scene, editing one is `zigame scene ui/title.json ...`, opening it in
the editor, or asking the agent — nothing new had to be built for any of that. A whole screen
is one **`place`** call with `scene: "ui/title.json"`, `clear: true` and the `Screen` root as
a row whose `children` are the widgets (docs/PROJECT_FORMAT.md → "Placing many at once"):
written through the scene passes, made if missing, and a shown one rebuilds from it.

### A shown screen is its own world

Showing a screen loads it into a `World` **of its own**, not into the game's
(`src/ui/stack.zig`). Three things follow, and they are why:

- the game's scene file, its state digest and its saves are **unchanged** by whatever the
  UI is doing;
- showing and hiding is total and cheap — one world in, one world out;
- a screen's reactions have to reach ACROSS into the game, which is what
  `reactions.Context.game` / `.game_bus` are (see "Bindings").

At most four screens are up at once. They draw in `Screen.order`; only the front one that
`captures_input` takes input.

### A screen file edited while it is up

`ui/` is watched (docs/PROJECT_FORMAT.md → "Hot reload"). Save `ui/title.json` — in a text
editor, from a terminal agent, through git — and every **shown** screen loaded from that file
rebuilds from it on the next frame, playing or not, and **stays up**: its `order`,
`pauses_world` and `captures_input` are read again, the focus stays on the widget that had it
when that entity is still a `Button`, and an event queued for the old widgets is dropped. A
screen that is not up reads the file the next time it is shown, as it always did. A file that
does not load is one `ui/title.json: error: …` line and the screen keeps what it had; a
deleted one stays up as it was. A screen opened in the editor AS the scene is the open scene
file, and reloads as one. (`ops/hot_reload_ops.zig`, `ops/hot_reload_tests.zig`.)

### The `Screens` list

```json
"Screens": {
  "pause_screen": "pause",
  "pause_action": "pause",
  "screens": [
    { "name": "title",     "path": "ui/title.json",     "show_on_start": true  },
    { "name": "hud",       "path": "ui/hud.json",       "show_on_start": false },
    { "name": "pause",     "path": "ui/pause.json",     "show_on_start": false },
    { "name": "game_over", "path": "ui/game_over.json", "show_on_start": false }
  ]
}
```

One per scene, on the `Game` entity, exactly like `Variables`. An empty `path` means
`ui/<name>.json`. `pause_screen` is the screen the `pause_action` toggles — an ACTION,
never a key, so a person rebinds Esc in `project.json` and the menu follows.

### `show_on_start` is the GAME host's, not the scene loader's

**A scene load does not put a menu up.** It takes every screen down (they belonged to the
world that listed them) and stops there. The screens marked `show_on_start` go up when the
**game** starts — `zigame run` and a packaged game call `Session.startGame()` — and
never when the editor, a play test or a gate opens a scene to work on it.

**A load during the game** (a `load_scene` row, a `SceneLoader`, a hot reload) stops play,
and the game host picks it up again with `Session.resumeGameAfterLoad()`:

| the load is | what comes up |
| --- | --- |
| a **different** scene — the next level, with its own start card | that scene's `show_on_start` screens, as a game start |
| the scene **already open** — Retry, restart, a hot reload | nothing new: play goes on, the start screens do **not** come back, and the screens that take no input and were up (the HUD) do |

Until 2026-09-24 every load put the start screens back. A project whose start card was game
over reloaded on Retry, showed game over again and — the click still held — pressed Retry
again, for ever; in the templates Retry landed on the title, and only the title's Play sitting
where Retry was hid it (the coordinator's closing drive; `src/ops/game_host_tests.zig`).

That is a deliberate split. A person loading `scenes/main.json` in the editor wants the
level, not a full-screen title over it; a person double-clicking the game wants the title.
Both are one call apart, and `show_screen` is the door either can take.

**Stop puts the screens back as they were at Play**: a pause screen the game left up is down,
and a screen that was up to be worked on is up again, as its file has it. The mouse a script
locked or hid is free.

**A level loaded UNDER the persistent scene does not touch the screens** (docs/PROJECT_FORMAT.md → "Several scenes at once"). The screens belong to the base — the
persistent scene whose `Screens` list the game reads — and an `additive` load, an `unload`
or a `swap` door changes the world in place: play goes on, nothing comes down, and the HUD
that was up is still up on the next level's first frame. A level's own `Screens` list is
ignored while it is loaded under another scene (the lowest id's is the one read, and the
base's ids are the lowest). Only a `replace` takes the screens down, as above. The fade a
`SceneLoader` draws over the change is drawn in front of every screen
(`gpu/screen_overlay.zig`), so the HUD fades with the level rather than hanging over black.
`src/ops/scene_ops_tests.zig` walks a player through a door with the HUD up.

### Pausing and capturing

| flag | while the screen is up |
| --- | --- |
| `pauses_world` | physics, the behaviours and the scripts' `on_update`, timers and coroutines do not run (their event listeners still hear events, on the next frame); the frame still counts, the UI still reads its input. Scripts still **load** — `on_start` runs behind the title, so a game set up in `on_start` is ready when Play hides it (`src/ops/start_screen_scripts_tests.zig`). A script whose `Script` sets `runs_while_paused` keeps running: the menu's own logic, animation and sounds (below) |
| `captures_input` | the game's own actions read as nothing — a `Shooter`, a `PlayerController`, a `Switch` and `zigame.input` all see them up. The six `ui_` actions and the pause action still get through |
| `dim` | how much of what is behind is darkened, 0…1 |

**In a network match a menu somebody opens is theirs alone**: the game goes on behind it, and what is
pressed in it is not sent (docs/NETWORKING.md → "A menu in a match").

The UI phase runs **before** the world in the tick order, so a menu shown by the key
pressed this frame freezes the world in the same frame — otherwise the pause screen comes
up and the player takes one more step behind it.

**A menu that moves while the game stands still.** A pause or options screen that needs a
script (lines that light up, a sound when the choice moves, its own logic) gets one whose
`Script` sets `runs_while_paused`: behind any screen that pauses the world that script's
`on_update`, timers and coroutines go on, `zigame.time.paused()` is true, and every
other script's wait as before; every script's listeners hear events during the pause, as in
Unity and Unreal (docs/SCRIPTING.md → "While the world is paused"). **A pause runs at real speed**: behind such a screen a real second is 60 steps
whatever the time scale, so a menu opened during a slow-motion finish answers at the person's
speed, and the slow motion is back when it goes.

**One press is one thing.** A person's tap is four to seven frames, not one, and three
rules make that safe (`src/ops/screen_input_tests.zig` holds every press for five):

- **a press is new for exactly one stepped frame, frozen world or not.** The input's
  edges used to roll only when the scripts ran, and a frozen world runs none, so the Esc
  or Start that opened the pause screen was "pressed" again on the next frame and closed
  it (`screen_shown` 241, `screen_hidden` 242 in the live drive's trace). The session now
  rolls them itself on a frozen frame;
- **a game action a menu took reads as up until it is let go.** While a screen captures
  input, a digital game action that is down is *latched* (`InputSnapshot.latchAction`):
  it stays up, for scripts and behaviours alike, until the key or button behind it is
  released. South is both `ui_accept` and `jump`, so without this the A that pressed
  Resume was a jump on the frame the menu went away. Axis actions just read 0 while
  captured and follow the stick again afterwards. What one press keeps down (a `toggle`, the
  player's own *Press once*) is up behind the menu, no press there turns it, and it is down
  again on the frame after the menu went;
- **a scene load spends every edge.** What is held when a scene loads — the click or the
  Enter that asked for it, a movement key — stays held across it but is not new on the
  next scene's first frame (`InputSnapshot.carryHeld`); a held menu direction waits for
  the repeat delay. The load clears the input, the host re-feeds what is down, and a
  cleared key re-fed used to be a fresh press: Retry pressed whatever sat under the
  pointer on the next scene, or Retry itself again.

### The events, and the reaction rows

A `Button` emits `click` when it is pressed and `focus` when the focus lands on it; a
screen emits the custom events `screen_shown` and `screen_hidden`. Four reaction actions
are new on top of the twelve every behaviour already had:

| `do` | `target` |
| --- | --- |
| `show_screen` | the screen's name |
| `hide_screen` | a screen's name; **empty means the screen the row is on** (which is what makes Resume one row with nothing to type) |
| `toggle_screen` | the screen's name |
| `quit_game` | — (the host decides what closing means: `zigame run` closes its window) |

So the whole of "Play starts the game" is two rows on one button:

```json
"reactions": [
  { "on": "click", "do": "hide_screen", "target": "title" },
  { "on": "click", "do": "show_screen", "target": "hud" }
]
```

Screen changes are **requests**, performed by the host after the frame — the same rule
`load_scene` follows, and for the same reason: a world cannot be replaced while it is
being walked.

**Every other action works from a Button the way it does on a game entity** — the screen's
rows get the same hooks the game's rows do (`ui.stack.Hooks`, filled in by the Session), and
a name a row gives is looked up in the screen first and then in the game:

| `do` from a screen | what it reaches |
| --- | --- |
| `add_to_variable`, `set_variable` | the GAME's variables; the `variable` event reaches the game's rows next frame (see "Bindings") |
| `play_sound` | the game's mixer, an `audio_play` trace row |
| `rumble` | player 1's controller, a `rumble` trace row named after the widget, with no entity id (a screen's ids are its own) |
| `destroy`, `show_text`, `set_field`, `enable`, `disable` | empty target: the widget itself. A name: the screen's own widget of that name if it has one, else the game's entity — so `destroy Crate`, `disable Beacon/Spinner` and `show_text Banner` on a button mean the game's |
| `load_scene`, `save_game`, `load_game`, `quit_game`, the three screen actions | requests the host performs after the frame, exactly as from a game entity |

Two things still do **not** cross from a screen, on purpose:

- **`emit_event` stays on the screen's own bus.** It is delivered next frame about the widget
  that raised it, so only that widget's own `custom` rows hear it. The game's rows run on the
  entity an event is *about*, and a widget is not a game entity; for the same reason no
  `zigame.on` listener is handed it (its entity id means somebody else in the game's world).
  To tell the game something from a button, write a variable — the game's `variable` rows
  and `zigame.on("variable")` hear that — or show a screen.
- **A screen's own `click` and `focus` are not in the game's event trace**, for the same
  reason. What the rows DO is: a `variable_changed`, an `audio_play`, a `rumble`, a
  `scene_load` row each appear as they would from a game entity.

`ops/screen_reactions_tests.zig` pins each of these through a real press (`ui_accept`).

## Bindings

Four ways for a widget to show something that changes, and one for a number:

```
"@play"                     a key in strings.json                    Text, Button, Label
"Coins: {coins} / {total}"  the game's variables                     Text, Button, Label
"{action:jump} jumps"       the button the player presses, drawn     Text, Button, Label
"{coins}"                   a variable, as a number                  Bar.source
"Player/Health.current"     a component field of a game entity       Bar.source
"Health.current"            …of the lowest-id entity that has one    Bar.source
```

`@key` is resolved first, so a translated line may itself hold `{name}` bindings.

**A `Text` and a `Button` have room for 191 bytes**: 191 letters of English, 95 of Russian, 63 of Thai or
Japanese. A longer one in a screen's file is an error. A longer translation, or one a script sets, ends
with the last whole letter there is room for: make two widgets of it.

**What is authored is what is saved.** The braces stay in the component and in the file;
the substituted line lives in a runtime `display` buffer nothing serialises, so the drawer
still edits what was written and the state digest never sees the resolved text. That is
the arrangement `Label` has used (docs/HUD.md → "The text may be a
binding").

**`{action:jump}`** is a picture in the line: a key, a controller's button by its maker, the button on
the glass, whichever the player touched last (docs/CONTROLS.md → "Button prompts"). It keeps to the
text's size, font and colour, a line never breaks inside one, and `zigame screen <p> layout` writes it
`[Space]`. `zigame check` names one no action answers.

A `Bar` whose source nothing answers **reads empty, never full**, and `zigame check` says
which widget and why. A `@key` the table does not answer is drawn as written (`@play`
appears on the button) *and* is a `check` error — a menu that quietly shows nothing is how
a missing translation survives a playtest.

`check` loads **every screen the start scene lists**, even with no scene open — the command
line's `zigame check`, and `build` and `publish`, which refuse on its errors, judge the screens
against the start scene as it is on disk (until 2026-10-14 they judged none, and a title screen
that no longer loaded passed). A screen file that does not load is an error naming the field and
the row: `ui/title.json: SaveSlots.reactions[0].value is too long (151 bytes, max 127)`. A row's
value holds 127 bytes, the length of an `AudioSource` clip, so a kit's sound path fits
(`src/ops/check_screens_tests.zig`).

**A screen reaches into the game, not the other way round.** A row on a button that adds
to `coins` means the GAME's variables; the `variable` event it raises is delivered to the
game's own rows at the start of the game's next frame.

## Saved games: the slot picker

A title screen's **Continue** and its list of saves are one widget, `SaveSlots`, added from
the palette like any other (**Continue** and **Save slots** in the screen's Add menu). It
reads `list_saves` (docs/PROJECT_FORMAT.md → "Saves") and needs no script:

| `mode` | what it shows |
| --- | --- |
| `list` | every save, newest first, up to `max_rows` (8 at most): a row each, a Load button and a Delete |
| `latest` | one button for the newest save that can be read — Continue. **With no save it takes no room at all**, so a column of buttons closes up around it |

```json
"SaveSlots": { "mode": "latest", "row_text": "Continue", "size": [260, 0],
  "reactions": [
    { "on": "click", "do": "hide_screen", "target": "title" },
    { "on": "click", "do": "show_screen", "target": "hud" } ] }
```

- **The load is the widget's; what follows is a reaction row.** Picking a row asks the host
  for the load (exactly what a `load_game` row asks, performed after the frame) and then runs
  the widget's own `click` rows — the same two rows the Play button has. The palette's
  entries come with a `hide_screen` row ("close the screen I am on"); `show_screen hud` is
  the person's to add.
- **The words are templates.** `row_text` fills in `{slot}`, `{scene}` (the file's stem:
  `main`), `{playtime}` (`m:ss`, `h:mm:ss` from an hour) and `{when}`; `@key` looks the line up
  in `strings.json` first, and any other `{name}` is left for the game's variables. A save
  that cannot be read is listed as "`slot` · cannot be read", cannot be loaded, and can still
  be deleted. `empty_text` is what an empty list says — empty takes no room.
- **"When" is the file's modified time, not the save's.** A save's bytes carry no clock
  (docs/PROJECT_FORMAT.md → "Saves"), so "newest first", "latest" and `{when}` all come from
  the filesystem. `{when}` is `YYYY-MM-DD HH:MM` in **UTC** — the engine carries no time-zone
  table — and it is not in the default text, so a fixture or a test of a list never depends
  on the clock.
- **Delete asks twice.** The first press turns the row into the question (`prompt_text`,
  "Delete {slot}?") and the button into `confirm_text`; a second press at least
  `ui.save_slots.confirm_frames` (10) frames later deletes through `delete_save`. A
  double-click is faster than that and does nothing. Moving the focus anywhere else or
  `ui_back` takes the question back.
- **Mouse, keyboard and gamepad for free.** The rows are ordinary `Button`s the Session
  makes under the widget when the screen is shown (and again whenever a save is written or
  deleted), so the focus walk, the pointer, the theme, the painter and the layout lint treat
  them like any other. The Load button is centred in its row with the Delete hanging off its
  right, so a list in a centred menu lines up under the menu's other buttons and `ui_down`
  from Play lands on the first slot.
- **The file never holds the rows.** The screen file stores the one component; the editor,
  with no saves to read, draws a placeholder outline where the rows will go, reserving
  `max_rows` rows. `zigame screen . layout title` measures the real list — a screen that is
  not up is filled in from `list_saves` before it is measured. Anything a person parents
  under a `SaveSlots` is replaced by its rows.

The two game templates put a Continue and a list of three on the title (both invisible
until the first save) and a **Save** button on the pause menu (`save_game quick`, then
`set_field Button.label Saved`). What a template's save carries is its `Persist` entities:
the top-down game's pickups (with the `coins` variable they count), the platformer's player.

## A finished game's menus: the level select, options and credits

Three widgets a finished game's menus need and a person should not have to build from buttons
(docs/PROJECT_FORMAT.md -> "Levels and progression"). Each is ONE component in the
screen file; the Session makes its rows — ordinary `Button`s, `Text`s and `Bar`s — when the screen
is shown, exactly as it makes a `SaveSlots`' rows, so the focus walk, the pointer, the pad, the
theme, the painter and `zigame screen <dir> layout` treat them like any other widget. A screen file
open in the editor draws an outline where the rows will go. The rows are made by
`gameflow_ops.refreshWidgets` (`src/ops/gameflow_ops.zig`), beside the slot picker's.

### The level select

```json
"LevelSelect": { "row_text": "{number}. {name}", "done_text": "{number}. {name} - best {best_time}",
                 "locked_text": "{number}. Locked", "max_rows": 8, "size": [560, 0] }
```

One button per level of the start scene's `Levels` list, in play order, stacked from the widget's
top: an open level's says `row_text`, a completed one's `done_text`, a locked one's `locked_text` —
and a locked one is disabled (drawn, skipped by the focus walk, unpressable). `{number}`, `{name}`,
`{best_time}` (`m:ss`, `-` before there is one), `{best_score}` and `{scene}` are filled in; `@key`
looks a template up in `strings.json`. A press starts that level (`start_level`, so the menus come
down and the HUD goes up) and then runs the widget's own `click` rows (a sound). The rows are made
again whenever the progress changes, and the focus stays on the same level's row.

### Options

```json
"Setting": { "setting": "volume.music", "label": "Music", "step": 0.1, "size": [640, 0] }
```

One of the player's options in a row: the `label` on the left and the value on the right.

| `setting` | the value | how it changes |
| --- | --- | --- |
| `volume.<bus>` — `volume.master`, `volume.music`, `volume.sfx`, `volume.ui`, `volume.voice` or a bus `project.json` adds | a bar and `80%`: the player's share of the mix the project makes (100% is the project's own) | left and right on the focused row move it by `step`; a click on the bar sets it where the pointer is |
| `fullscreen` | `On` / `Off` | accept, left, right or a click flips it |
| `frame_rate` | `60` / `Off`: the frame rate the scene is drawn small enough to hold (docs/RENDERING.md → "Holding a frame rate"); the project's own until the player chooses | left and right go to the next lower or higher of Off, 30, 60, 90, 120 and 144; accept or a click goes on to the next, from the last to Off |
| `render_scale` | a bar and `70%`: how large the scene is drawn against the screen, between `rendering.resolution`'s `min_scale` and `max_scale` (0.5 to 1 without them); the project's own `scale` until the player chooses | like a volume |

⚠ Left and right on a focused setting change it INSTEAD of walking the focus:
`gameflow_ops.settingInput` takes `ui_left` / `ui_right` before the focus walk sees them. The
choice is the player's: written at once to `progress.json` beside the saves, the mixer follows at
once, and every launch starts with it (`zigame run` and a packaged game switch their window to full
screen and back — a window host keeps a `gameflow_ops.DisplayFollower` and calls it once a
frame). What the row shows is a binding, so any `Text` can show it too: `{setting.volume.music}`
reads `80%`, `{setting.fullscreen}` reads `On`, `{setting.render_scale}` reads `70%`,
`{setting.frame_rate}` reads `60`; a `Bar` whose
`source` is `{setting.volume.music}` reads 0.8. `zigame check` refuses a `setting` that is none of
these, or a bus the project does not have. The scene's size is the player's in the game's window and
the browser; a screenshot and a test keep the project's (docs/RENDERING.md -> "Render scale").

The player's own controls and the other options every game has (looking speed, text size, colours,
subtitles) are two screens the engine has ready, `controls` and `accessibility`. A game lists neither;
a button shows one with `{ "on": "click", "do": "show_screen", "target": "controls" }`
(docs/CONTROLS.md → "The controls page").

### Credits

```json
"Credits": { "row_text": "{credit}", "max_rows": 12, "row_height": 40, "text_size": 24 }
```

One line per record of the project's `credits.json` (docs/ASSETS.md -> "Credits and licences": the
file every import with a licence writes), in path order. `{credit}` is the record's own
`attribution` when it has one (a CC-BY asset's required notice) and "Title by Author (licence)"
when it does not; `{title}`, `{author}`, `{license}` and `{source}` are its fields. `empty_text` is
what a project with no `credits.json` shows (empty takes no room). A kit imported tomorrow is on the
credits screen tomorrow, with nothing edited. `check` warns about a `Credits` in a project with no
`credits.json`.

### The level being played, in any text

| binding | shows |
| --- | --- |
| `{level.name}`, `{level.number}`, `{level.count}` | the level being played (empty when none) and how many there are |
| `{level.time}` | its time so far, `m:ss` (a pause does not count; it stops at the completion) |
| `{level.best_time}`, `{level.best_score}` | the player's best on it (`-` before there is one) |
| `{level.next}` | the next level's name (empty after the last) |
| `{setting.volume.<bus>}`, `{setting.fullscreen}`, `{setting.render_scale}`, `{setting.frame_rate}` | the player's options, above |

The `level.` and `setting.` names are the engine's and are answered before the game's variables:
the host hands them to the bindings as `ui.bindings.Extra`.

### `ui_back` on a menu over a menu

`ui_back` (B / Circle, Backspace, Esc) closes a menu opened over another menu that takes input —
the options over the title or over the pause menu, the level select, the credits — and the menu
behind has the input again. On the pause menu it backs out of the pause as before; on the title,
game over or level complete (nothing behind them takes input) it does nothing.

## The join screen

A game for two or more local players begins a person's Play on the engine's **join screen**
(the rules are docs/PROJECT_FORMAT.md -> "The join screen"): "Who's playing?", then a card
a seat, each showing who holds it — the device's name ("Keyboard", "Xbox Wireless Controller"),
or a keyboard hand's label ("Left hand", "Right hand") when the game splits one keyboard — or what
takes it: *Press*, then the buttons themselves, drawn as every controller here has them printed and
as keys (`[A] or [Enter]`; `[A], [F] or [J]` with the join key of each hand not yet seated). Under
them is what Start does now (`[Menu] or [Enter]: play`, or "Waiting for 1 more to join") and what Back
does (`[B] or [Esc]: give your seat back`, or with nobody seated `[B] or [Esc]: back`, which leaves the
screen), all in the game's own keys when it rebinds `ui_join_start`, `ui_join_leave` or its join
actions (`[Y] or [P]: play`).
It is an ordinary screen named `join`, order 900, `pauses_world` and `captures_input`, kept in
`src/ui/join_screen.json` and put up and kept current by `src/ops/join_ops.zig`; it needs no
file in the game. Its colours are **theme roles** — `surface` cards with a `muted` border that
turns `accent` when the seat is taken, `text` and `muted` words — so the game's `theme` (preset
or `ui/theme.json`) styles it with the rest of its screens. Its widgets also name **theme
styles** ("Styles and glow" above), so a theme gives it fonts, glow and pictures with no file
of the game's: the heading is `title`, each "Player 1" `heading`, the leave line `hint`, each
card `seat` (a panel: its fill, a picture or nine-slice frame, a glow that is the border's
colour, so it lights `accent` when the seat is taken), the full-screen box behind them
`backdrop` (a picture covers the screen; its fill stays clear, the screen's dim is behind it).
The names and the hint take the theme's `text` style. With none of these in the theme it
looks as it did before styles. Five to eight players get a second row of cards.

**A game's own.** List a screen called `join` in the scene's `Screens` and the engine shows that
one instead, filling the widgets it names as its own, **of any kind** (a picture, a button, a
panel of art): `Seat1` … `Seat8` (hidden past the game's players; a `Panel`'s `border_color`
goes `accent` when taken and `muted` when not), `Seat1Name` … (a `Text`'s words or a `Button`'s
label: the holder's name or what takes the seat, `Press [A] or [Enter]`; its colour goes `text` /
`muted`), `Seat1Taken` …
and `Seat1Empty` … (shown while the seat is taken, or free: a "ready" picture, a "press A"
prompt), `SeatsBottom` (shown only past four players), `Hint` and `Leave` (a `Text` or a
`Button`). The engine changes a colour only while it holds one of the roles its own screen uses
(or none), so a name or a frame in the game's own colour keeps it; anything else on the screen
is the game's to draw. Before 2026-12-09 a card had to be a `Panel` and a name a `Text`, or it
was left alone. `zigame screen <dir> layout join --size 800x600` measures whichever one the
game would show.

## The screen of a lost controller

A game with `"lost_controller": "pause"` (docs/PROJECT_FORMAT.md → "A controller that is gone")
waits on a screen the engine has ready, `lost_controller`: a heading, whose controller it is, what
to do about it, and the button **Go on**. It is an ordinary screen, order 950, `pauses_world` and
`captures_input`, kept in `src/ui/lost_controller_screen.json` and filled by
`src/ops/lost_pad_ops.zig`; the game's theme and its styles `title` and `backdrop` draw it, the
words on a band in the theme's `surface`. They are English until the game's `strings.json` has its
own:

| key | says |
| --- | --- |
| `lost_controller.title`, `lost_controller.go_on` | Controller disconnected; Go on |
| `lost_controller.yours`, `lost_controller.one`, `lost_controller.several` | in a game for one; for more, with `{player}` where the number goes; and for several at once |
| `lost_controller.yours_back`, `lost_controller.one_back`, `lost_controller.several_back` | the same once it is back |
| `lost_controller.hint` | what to do, until it is back |

**A game's own.** List a screen called `lost_controller` in the scene's `Screens` and the engine
shows that one instead, and writes into the widgets it calls `Lost` and `Hint` (a `Text` or a
`Button`). It goes when something hides it: a `Button` with `"do": "hide_screen"` is its way on.
`zigame screen <dir> layout lost_controller --size 800x600` measures whichever one the game would
show, and `show_screen` puts it up for a look at it.

## Navigation

There is no tab order to author. The focus walks by **position**: `ui_up` looks for the
nearest focusable widget whose centre is above this one and prefers the one that is also
closest horizontally (the cost is the distance along the axis plus twice the distance
across it). Nothing wraps — a walk off the end stays put.

The pointer **moving** over a button focuses it, and a click presses (and focuses) what
is **under the pointer**; `ui_accept` presses what has the **focus**. They are `or`, never
one overriding the other. A pointer at REST takes nothing: a mouse left over Play used to
pin the focus there, so the d-pad and the arrow keys walked it away and the hover walked
it straight back on the next frame (live drive with a pad, 2026-09-24). The theme draws a
ring around the focused widget.

A **held** direction moves the focus once, then — after 0.4 s — once every 0.15 s
(`navigation.Repeat`, counted in stepped frames so a replay walks the same way). Before
that a held d-pad or stick walked one widget per frame and skipped the whole menu. A
stick counts **in its own direction only**: `ui_up` is `-lefty`, and the stick pushed
down is not a weak `ui_up` (docs/PROJECT_FORMAT.md -> "Input map").

Six actions are in the built-in input map:

| action | keyboard | gamepad |
| --- | --- | --- |
| `ui_up` / `ui_down` | ↑/W, ↓/S | d-pad, left stick Y |
| `ui_left` / `ui_right` | ←/A, →/D | d-pad, left stick X |
| `ui_accept` | Enter, Space | south (A / Cross) |
| `ui_back` | Esc, Backspace | east (B / Circle) |

Two more are the join screen's ("The join screen" below): `ui_join_start` (Enter,
Keypad Enter, a click; Start) plays and `ui_join_leave` (Esc, Backspace; B / Circle, Back) gives a
seat back. The join screen reads them per device, not through the game's snapshot.

⚠ `ui_accept` has **no mouse binding**, on purpose: a click presses what is under the
pointer, which is a hit test and not an action. Binding `Mouse1` here would press the
focused button wherever the click landed.

`ui_back` **backs out of the pause screen** (B / Circle, Backspace) when it is the front
screen, and does nothing on any other menu — the title and game over have nothing behind
them to go back to. Esc is both `pause` and `ui_back`, so back is ignored on the frame the
pause action was pressed: the press that opens the menu does not also close it.

**A project that declares its own `input` still gets the six** (and the join screen's two). The file replaces the
defaults for the game's own verbs (docs/PROJECT_FORMAT.md → "Input map"), but a project
that never heard of screens would then have no way to reach a menu at all; the `ui_`
actions are added when they are missing and left exactly as written when they are not.

## Theme

One sheet a whole game's UI is styled from — `project.json`'s `theme`:

```json
"theme": {
  "font": "sans",
  "background": "#0e1018ff", "surface": "#212534ff", "text": "#eceff6ff",
  "accent": "#528df1ff", "danger": "#e74c53ff", "muted": "#8792aaff",
  "focus": "#facc4bff",
  "radius": 8, "text_sm": 20, "text_md": 28, "text_lg": 48,
  "button_height": 56, "bar_height": 24, "padding": 16, "focus_ring": 3,
  "safe_area_x": 48, "safe_area_y": 32
}
```

Every widget's colour field is either a **role** from that table (`background`, `surface`,
`text`, `accent`, `danger`, `muted`, `focus`), a `#rrggbb` / `#rrggbbaa` literal, `none`
(draw nothing), or empty — which takes the widget's own default role. Every `-1` radius or
padding and every `0` text size takes the theme's. So restyling a game is editing one
object, and nothing in any screen file has to change.

Three presets ship as plain JSON under `src/ui/themes/`, readable and copyable:

| preset | what it is |
| --- | --- |
| `clean` | the default: dark surfaces, a blue accent, 8 px corners |
| `pixel` | square corners, the mono face, high-contrast primaries |
| `rounded` | soft and light, 20 px corners, a warm accent |

```bash
zigame theme . ls              # the object, as the project holds it
zigame theme . set pixel       # write a preset into project.json
```

A project with no `theme` key gets `clean`, which is what a project from before themes gets.

**Editing `project.json` by hand restyles the game at once** (docs/PROJECT_FORMAT.md → "Hot
reload"): change the `theme` object — a colour, a size, the `font` — and save, and every
screen and the HUD wear it on the next frame, in the editor's preview and in `zigame run`,
playing or not. A font NAME added to `fonts` in the same edit is registered with it, so the
theme can name a face that arrived a second ago; a name that was already registered keeps the
file it had until the project is opened again (a live overlay may still be drawing with it,
docs/ASSETS.md → "Fonts"). Before 2026-10-13 such an edit waited for the project to be
reopened.

### Styles and glow

A **style** is a named look in the theme's `styles` object; a `Text`, a `Button` or a `Panel`
names one in its `style` field and takes, for every field it left unset (an empty colour or
font, a 0 size, outline or glow), the style's:

```json
"theme": {
  "font": "Bungee", "accent": "#ff2fa8ff",
  "styles": {
    "title":  { "font": "Monoton", "size": 96, "color": "#ffe6f6ff", "glow": 22, "glow_color": "accent", "glow_strength": 1.6 },
    "button": { "glow": 10, "glow_color": "#22f0ffff" },
    "seat":   { "image": "assets/ui/card.png", "image_slice": 24, "color": "none", "glow": 14 }
  }
}
```

| key | for | what it is |
| --- | --- | --- |
| `font`, `size`, `color`, `weight` | words (a panel: `color` is its fill) | as a `Text`'s own |
| `outline`, `outline_color`, `shadow` | words | as a `Text`'s own |
| `glow` | words; a panel's border | a soft light this many pixels wide at 1080p (up to 64): neon lettering, a lit frame |
| `glow_color` | | a role or `#rrggbbaa`; empty is the words' own colour (a panel: its border's, or its fill's when it has no border) |
| `glow_strength` | | how bright: 1 is the default, 2 about twice as bright (up to 4) |
| `image`, `image_slice` | a panel | a picture over its fill and under its border; `image_slice` is the picture's border in its own pixels, kept unstretched at any size (nine-slice), and 0 covers the panel with the whole picture, cropped to keep its shape |

The rule is one line: **the widget's own field, else its style's, else the theme's default.**
A `Text` that names no style takes the one called `text` when the theme has it, and a
`Button` (with the rows a slot picker, a level select or a setting makes, which are buttons)
the one called `button`, so one entry restyles every line or every button in the game. A
`Panel` takes a style only when it names one: a layout box is a panel too. A name the theme
lacks is no style. Every theme starts with three, the ones the engine's join screen names,
each set to the look that screen had before styles: `title` (bold), `heading` (`accent`
words), `hint` (`muted` words); a theme's entry of the same name changes only the keys it
writes, and `"title": null` removes one. `Text`, `Button` and `Panel` also carry `glow`,
`glow_color` (and a `Text` or `Button` `glow_strength`) of their own, and a `Panel` its own
`image` and `image_slice`.

The doors: `set_theme {"theme": {"styles": {...}}}` (an overlay like any key), `zigame theme
<dir> set '{"styles": {...}}'` (an object where a preset's name would go), and `project.json` by hand (hot reloaded). `get_theme`
and `zigame theme <dir> ls` print every style with the keys it changes. A glow changes no
widget's rectangle, so `zigame screen <dir> layout` measures a lit screen as it does an unlit
one; see the glow itself with `zigame screenshot`. `zigame check` warns about a widget that
names a style the theme lacks (it would silently take none) and fails a panel's or a style's
`image` that is not in the project.

**Fonts.** `Monoton` and `Bungee` above are two of the ten display faces zigame bundles
(`list_fonts`, `zigame theme <dir> fonts`): `Monoton` neon tubes, `Press Start 2P` 8-bit pixels,
`Bungee` heavy block capitals, `Bebas Neue` tall condensed capitals, `Lilita One` chunky and
friendly, `Orbitron` sci-fi, `Patrick Hand` handwriting, `Cinzel` Roman fantasy capitals,
`Creepster` dripping horror, `Black Ops One` military stencil. A theme or style naming one
copies it into the project, with its licence and a credit, when `set_theme` writes it or the
editor reloads a hand edit; `zigame check` warns about a font the project lacks
(docs/ASSETS.md -> "Bundled fonts").

**How a glow is drawn** (`hud_dvui.drawGlow`): the words (or the border) are drawn once in the
glow colour into a picture of their own, blurred, and drawn behind them,
`glow_strength` times over. The blurred picture is kept and drawn again each frame until the
words, the colour or the box change, so a still screen costs one quad per glow; a line that
changes every frame (a timer) is blurred again every frame. In the browser the page draws
the same glow with the 2D canvas's own `shadowBlur` (`web/zigame-ui.js`).

The blur (`hud_dvui.blurred`) halves the picture, one draw a step, until a texel is a quarter
of the radius wide; spreads it with two four-tap Kawase passes of equal weights; and doubles it
back up. A halving draw is an exact 2x2 average however clear the picture is. Two things were
tried and dropped: `dvui.BlurBackdrop`'s running weights, which average only over opaque pixels
and on a glow's mostly clear picture pile up into a solid box; and halving all the way down to
one texel a radius, which moves a thin border's light to the coarse texel's centre, a few
pixels inside the border.

## The strings table

`strings.json` at the project root, a flat object of key → line:

```json
{ "play": "Play", "paused": "Paused", "quit": "Quit" }
```

Optional: a project without one behaves exactly as it did before the table existed. A
`Text`, `Button` or `Label` whose line starts with `@` names a key.

```bash
zigame strings . ls
zigame strings . set play "Start"
zigame strings . rm play
```

The file is written back **sorted, two-space indented, one trailing newline**, so two
edits of the same table are the same bytes. The editor stays English; this is for the
game.

The file is watched: a hand edit replaces the table and **every `@key` re-resolves at once**
— a shown screen, a HUD `Label` — playing or not. A file that is not a flat JSON object is
one `strings.json:<line>: error: …` line and the old lines stay; a deleted one empties the
table, so `@key` lines show as written.

## World labels

A `Label` with `world` on is not pinned to a corner: it is projected from the entity's own
position (plus `world_offset`, a metre up by default) through the scene's camera, so it
follows the thing it names — a name tag, a damage number, a "press E" prompt.

Two rules make it usable rather than clever:

- **held at the edge**: when its entity has walked off the side, the point the tag sits on
  is pulled back to the edge of the picture and reported as off-screen
  (`hide_offscreen` then draws nothing). The line is centred on that point, so half of a
  name is cut there; `keep_inside` moves the whole line in;
- **behind the camera is nothing**, not "far to the left": a point behind the eye projects
  to a mirrored position, which is the classic tag-on-the-wrong-side bug.

The maths is `src/ui/world_label.zig`, pure and testable with no device; `gpu/hud.zig`
calls exactly it.

## Measuring a screen

A game's UI is measured, not photographed — the same rule the editor's own layout has
followed (docs/TESTING.md → "The UI dump and lint"). The layout pass is
pure arithmetic, so a screen's geometry is answerable with no window:

```bash
zigame screen . ls                                   # what the game can show
zigame screen . layout title --size 800x600          # every widget, then the findings
zigame screen . layout hud --size 1920x1080 --json
```

The MCP tools are `get_screens`, `screen_layout`, `show_screen`, `hide_screen`,
`get_theme`, `set_theme`, `get_strings`, `set_string`. A screen that is **not** up is
loaded into a scratch world and measured cold, so the game-over screen can be checked at
800×600 without putting it in front of the player.

Four of the editor's ten layout rules run over it, because four of them say something true
about a game's screen:

| rule | why |
| --- | --- |
| `contained` | a widget outside its panel is off the screen |
| `overlap` | two widgets of a row or column sharing pixels is the bug three window sizes exist to catch |
| `clipped` | a line that does not fit its box |
| `hit_target` | a button under 24 px is unpressable on a touchscreen and hard anywhere |

`centred`, `column`, `row_centre` and `grid` are about the editor's own property grid;
`elided` needs dvui's `min_sizes`, which a laid-out screen has no equivalent of; and
`snapped` is answered by construction.

⚠ **Text is measured by whoever laid the screen out.** The dvui host hands in its real
font; a headless caller hands in a fixed advance per byte (`layout.syntheticMeasure`).
That is not a font and does not pretend to be — it is deterministic, which is what a test
needs, and it answers "this line cannot fit its box" honestly.

## How it is drawn

The same three steps the HUD takes, with one more list:

1. the world renderer draws into a colour target and submits its own encoder;
2. the layout pass turns each shown screen into rectangles;
3. one dvui frame paints the screens and then the labels into a **second** encoder with
   `loadOp = Load`, and submits.

`gpu/hud_dvui.zig` owns both. What it draws is exactly what `screen_layout`, the lint and
(later) the editor's hit test see — there is no second idea of where a button is.

### What is drawn over what

From the back to the front, in every host: the world; its labels, name tags and the HUD (docs/HUD.md); the
shown screens, the first one up at the back; the subtitles (docs/AUDIO.md → "Subtitles"), but under a
screen that pauses the game, since what was being said waits there with it; a scene's fade over all of
them. The player's change of colours (docs/CONTROLS.md → "Colours") goes over the finished picture.

How large it all is comes before that. A screen is laid out as if the window were smaller by the player's
`text.size`, as far as everything on it stays whole (`ui/enlarge.zig`), so what `screen_layout` and the lint
measure in a run where a player asked for larger words is what that player sees.

Words are painted by **one** function, `hud_dvui.paintLine` — a `Text`, a `Button`'s label
and a HUD `Label` alike: the shadow, then the outline (the letters grown by a disc), then
the text. A `Label`'s `weight`, `outline` and `shadow` (docs/HUD.md → "Weight, outline and
shadow") therefore mean exactly what a `Text`'s do, and an outline authored at 1080p is at
least one pixel at any window size (`layout.strokePixels`).

A drawn button in a line (`{action:jump}`) is a few characters no font has (`ui/button_run.zig`): what
it is made of is `ui/button_picture.zig`, shapes in the size of the letters around it, and
`gpu/button_pictures.zig` measures and paints a line that has one. A line without one goes the way it
always did. The browser draws the same shapes from the frame it is handed (`web/zigame-ui.js`).

A glow ("Styles and glow") is drawn before the words or the panel it lights, from a blurred
picture `hud_dvui.drawGlow` keeps until what it was made from changes; a panel's picture is
drawn over its fill and under its border (`hud_dvui.drawPanelImage`). The browser paints both
in `web/zigame-ui.js` with the canvas's own blur and `drawImage`.

## Where the code is

| File | What |
| --- | --- |
| `src/components/{ui_common,panel,bar,ui_image,button,text,screen,screens}.zig` | the widgets, as components |
| `src/ui/theme.zig`, `src/ui/themes/*.json` | the theme, its styles and its three presets |
| `src/ui/strings.zig` | `strings.json` and `@key` |
| `src/ui/bindings.zig` | what a widget SHOWS |
| `src/ui/layout.zig` | a screen's world + a window size → rectangles |
| `src/ui/navigation.zig` | where the focus goes next |
| `src/ui/stack.zig` | the screens that are up |
| `src/ui/dump.zig` | those rectangles through the layout lint |
| `src/ui/world_label.zig` | a `Label` over the entity it names |
| `src/ui/button_prompt.zig`, `src/ui/button_run.zig`, `src/ui/button_picture.zig`, `src/gpu/button_pictures.zig` | a button in a line: which one, its place in the text, its drawing, its painter |
| `src/components/settings_page.zig`, `src/ui/settings_page.zig`, `src/ops/settings_page_ops.zig` | the page of a player's own controls and options, and the two screens that show it (`src/ui/settings_screen.json`) |
| `src/components/save_slots.zig`, `src/ui/save_slots.zig` | the slot picker: the component, then saves in → rows of buttons out, presses in → loads and deletes out |
| `src/gpu/hud_dvui.zig` | the painter (both hosts), its glow and a panel's picture |
| `src/ui/glow_render_tests.zig` | a glow drawn, over dark and light, and none without one (GPU) |
| `src/project/ui_validate.zig` | `zigame check` over the screens, the theme and the table |
| `src/ops/gate11_tests.zig` | a game's screens, end to end |
| `src/ui/join_screen.json`, `src/ops/join_ops.zig` | the engine's join screen: its file, and showing and filling it |
| `src/ui/lost_controller_screen.json`, `src/ops/lost_pad_ops.zig` | the screen of a lost controller: the same two |

## Limits

Written down so nobody is surprised:

- **at most four screens up at once**, and twelve in a scene's list (eight until
  2026-10-14: a finished game's menus are nine);
- **a column or row centres its children as a group** — a stack that must hug an edge is
  an `absolute` panel;
- **no scrolling widget** and no list view: a screen is a menu, not a document — a
  `SaveSlots` shows its newest eight at most, and a `SettingsPage` moves its own rows;
- **no text input widget** yet (the editor has one; a game does not);
- **`quit_game` has no target** — it shares the screen field, which is ignored;
- **a screen's own reactions cannot read the game's components** except through a `Bar`
  source or a `{variable}`; anything more is a script (`zigame.ui.*`).
- **a screen's `emit_event` does not reach the game** — only the raising widget's own rows
  hear it; tell the game through a variable ("The events, and the reaction rows").
- **twelve styles in a theme** (the three built-in ones count), names up to 23 bytes; a glow
  up to 64 px at 1080p; a HUD `Label` has no glow or style yet;
- **a glow is blurred again whenever its words change**: a line that changes every frame (a
  timer) pays for a blur every frame.

## Dynamic UI scripting, hover state, and lifecycle events

- `zigame.ui.set_text([screen,] widget, text)`, `get_text([screen,] widget)`, `set_visible([screen,] widget, bool)`, `set_image([screen,] widget, texture)`, `set_bar([screen,] widget, value [, max])`, and `set_focus([screen,] widget)` mutate and inspect live widgets on shown screens without requiring a separate game variable. `ui.focus` and `ui.get_text` are read-only safe and available in the console's read-only `eval` environment.
- `zigame.ui.fade(alpha [, duration [, color]])` smoothly fades the full-screen transition curtain (`Session.scene_fade`).
- Showing or hiding a screen emits `"screen_shown"` and `"screen_hidden"` (`{ screen }`) to both the screen's own reaction rows (drained before removal on hide) and Lua `zigame.on` listeners.
- `Button` tracks runtime `hovered` state when the pointer is over it (tinting the button fill in layout without stealing keyboard/gamepad focus from a resting pointer), and `Image` widgets honor rounded `radius` corners.
