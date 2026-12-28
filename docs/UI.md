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
| a bar that shows a number, a gauge, a cooldown | `Bar.source` = `{variable}` or `Component.field`, and its `shape` ("Bars and cooldowns") |
| a bag, a shop, a leaderboard, a chat: many of one thing | a `List` and one row to draw them with ("Lists") |
| a page longer than its box | `Panel.scroll` ("Scrolling") |
| a name, a chat line, a search, a code typed | a `TextField` ("Typing"); a pad gets a keyboard for it |
| words with colours, pictures and links in them | `Text.rich` ("Rich text") |
| something there only while something is so | a `ShowWhen` on it ("Shown when") |
| a bag open while the game plays on | `Screen.interactive` ("Windows over a running game") |
| a window the player moves, resizes, locks and closes, where they left it the next day | a `Window` beside its `Panel` ("Windows a player arranges") |
| it to look different | `project.json` → `theme`, or `zigame theme . set pixel` |
| another language | `strings.json` and `@key` |
| to know nothing is wrong with it, in any window or language | `zigame screen . check` ("Checking every screen") |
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

These components, all in the `UI` category, all with the usual descriptors — so the
inspector, the JSON Schema, `set_component`, the MCP tools and `zigame check` know them
without a line of UI-specific code. `zigame schema <dir> Button` prints the authoritative
field list; the generated table in [PROJECT_FORMAT.md](PROJECT_FORMAT.md) has every field
of every one.

| Component | What it is |
| --- | --- |
| `Screen` | the root of one `ui/<name>.json`: its name, whether it pauses the game and captures input, its draw order and how much it dims what is behind |
| `Panel` | a box: fill, border, corner radius, padding, a layout for its children (`absolute`, `column`, `row`, `grid`), and scrolling when they do not fit |
| `List` | many things of one kind, each drawn with the same row: a list, a grid or a table ("Lists") |
| `Text` | words in a box: wrapping, alignment, size, weight, outline, shadow, colour, font |
| `Button` | the thing a person presses, words or a picture or both; emits `click` and `focus` into its own `reactions` table |
| `Bar` | what fills to show a number, straight or round: health, a gauge, a cooldown ("Bars and cooldowns") |
| `Image` | a picture from `assets/`, with a fit mode ("Units, and whole pixels") and a tint — the file is read once and again only when its size or modified time changes (`hud_dvui.imageBytes`; it was read every frame, and two images could share one texture —) |
| `Screens` | one per scene (on the `Game` entity, like `Variables`): every screen the game has |
| `SaveSlots` | the saved games as buttons: a list to load or delete from, or one Continue (below) |
| `LevelSelect` | the game's levels as buttons: open, locked, best times; a press starts one ("A finished game's menus") |
| `Setting` | one of the player's options: a volume or full screen, kept for the player |
| `SettingsPage` | everything a player can change, as a page: their keys and buttons, looking, timing, text size, colours, subtitles (docs/CONTROLS.md → "The controls page") |
| `Credits` | one line per record of `credits.json` |
| `TextField` | where a player types, with a keyboard on the screen for a pad ("Typing") |
| `Slider`, `Toggle`, `Tabs`, `Dropdown` | a value the player sets: a knob on a track, a tick box, switch or radio button, pages, one of many ("Values") |
| `ModelView` | a 3D model, live: a file, or somebody of the game in all their gear, turned by hand or by itself ("A 3D model on a screen") |
| `ShowWhen` | beside any of them: shown, usable or chosen only while something is so ("Shown when") |
| `Tooltip` | beside any of them: what it says of itself when it is pointed at or come to with a pad ("Tooltips") |
| `ContextMenu` | beside any of them: what can be done with it, on the right button or a pad's north ("Menus and questions") |
| `Draggable`, `DropSlot` | beside a list or any of them: what can be taken, and where it may be put ("Drag and drop") |
| `Window` | beside a `Panel`: a window the player moves, resizes, locks and closes, where they left it the next day ("Windows a player arranges") |

### The eight fields every widget has

Every widget from `Panel` to `ModelView` declares the same placement fields
(`src/components/ui_common.zig`), so learning one is learning all of them:

```
anchor       which point of the PARENT it is pinned to   (nine)
pivot        which point of the WIDGET is put on it      (nine)
offset       a nudge from there, in pixels at 1080p
size         width and height
width_mode   pixels (at 1080p), percent of the parent, fit or fill
height_mode  the same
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

A picture is in its box as `Image.fit` says. `stretch` pulls it to the shape of the box and `cover`
fills the box and cuts off what is over, in a window of any size: a background is one of these.
`contain`, the default, is the whole picture, made smaller when its box is; in a bigger box it keeps
its own size, at the upper left, and above 1080p it grows with the window (in a browser it is as big
as the box). Give the box the size of the picture, or say `stretch` for an icon that is to be bigger
than its file. `radius` cuts the corners round: half the side of a square box makes a circle of it, a
portrait for example. A panel's own picture is cut at the panel's corners. (A game made with 1.0 has
its pictures as they were: "A game made with 1.0".)

Two modes go by what is there instead of by a number, and are never smaller than `size`:

- **`fit`** is as big as what is in it: a button as wide as its words in any language, a
  tooltip as tall as its lines, a panel round its children;
- **`fill`** is what the others leave of a `column` or a `row`, shared alike by the ones that
  say so: a chat's messages over its line to type in, a name before a price. Anywhere else it
  is all of the parent.

### Every window: very wide, very narrow, under a notch

A wider window has more room at its sides and nothing else, because a screen's size goes by the
window's height. The theme says what becomes of that room:

| key | what it does |
| --- | --- |
| `safe_area_x`, `safe_area_y` | how far from the edges a widget with `safe_area` stays, in pixels at 1080p (48, 32) |
| `max_aspect` | the widest shape such a widget makes use of, the width over the height: `1.78` keeps a HUD together in the middle 16:9 of an ultra-wide window. 0, the default, is any width |
| `min_width` | how many pixels, at 1080p, have to fit across: a narrower window, or a phone held upright, shows everything smaller until they do. 0, the default, goes by the height alone |

```json
"theme": { "max_aspect": 1.78, "min_width": 1200 }
```

A widget with `safe_area` that stands right on its screen is placed in that window of another shape
and measured by it, so 100 percent wide is all of that. One inside a panel goes by its panel: give
`safe_area` to the panel in the corner, not to what is in it. What has to reach the window's edges, a
menu's picture or a shade, leaves it off.

Where a machine says that a piece of its window is covered (a phone's notch and home bar, in the
browser too; a television's rim; the camera of a laptop), a widget with `safe_area` keeps clear of that
as well, and so do an open list, a menu and a tooltip. A recording has it beside the window's size
(`edges`).

Look at them all: `zigame screen . layout hud --size 3440x1440`, then `--size 390x844`.

### Panels arrange their children

A `Panel` whose `layout` is `column` or `row` overrides its children's main-axis
placement: they are stacked `gap` apart, each still aligned on the cross axis by its own
anchor. A menu is a column of buttons. `grid` fills lines of `across` cells (0: as many as
fit). `justify` says where they go when they do not fill the panel: `center` as a group (what
it always did), `start` or `end` against an edge, `spread` from edge to edge.

**Siblings go in the scene tree's order**, never by entity id: the order the editor's tree
shows, which a person changes by dragging a row into the gap between two others and which
the file keeps as `"children"` / `"roots"` (docs/PROJECT_FORMAT.md → "Sibling order"). So
dragging Quit above Play in the tree puts Quit at the top of the menu — in the editor's
preview, in the game and in `zigame screen <p> layout`, which lists widgets in that order.
The same order is the draw order: of two overlapping siblings the later is drawn on top
and takes the click. The focus walk needs nothing: it goes by position (below), so it
follows the new rectangles. (It used to be by id, and a menu reordered in the tree kept its
old order on screen.)

### Scrolling

A `Panel` with `scroll` (`vertical`, `horizontal` or `both`) shows what fits of children
bigger than itself, and a `List` scrolls by itself. Nothing is set up for it:

| | scrolls by |
| --- | --- |
| mouse | the wheel (with Shift, sideways), dragging the bar, a press on its track |
| touch | dragging the page, which runs on when it is let go |
| pad | the right stick, a page with the triggers, and whatever the focus walks to comes into sight |
| keyboard | PageUp, PageDown, Home, End, and the arrows |

The wheel and a finger scroll what is under them, the pad and the keys what the focus is in; at
its end a page hands the wheel to the one round it. The bar is there only while there is
something to scroll to. It takes the theme's style `scroll_bar` (`size` its width, `color` the
thumb, `fill` the track). A place on a page is kept in pixels at 1080p and moved in frames, so
a replay scrolls the same way in any window. A press in a page counts when it is let go, so a
`Button` the page is dragged by is not pressed.

### Shown when

`ShowWhen` goes on a widget, beside its `Text` or `Button`, and needs no script:

```json
"ShowWhen": { "when": "{item.count} > 1" }
"ShowWhen": { "when": "{gold} >= {item.price}", "effect": "enable" }
"ShowWhen": { "when": "{tab} = map", "effect": "select" }
```

| `effect` | while the line does not hold |
| --- | --- |
| `show` | it and all in it are gone, and a column closes up |
| `enable` | it is greyed and cannot be pressed |
| `select` | it has not its style's `selected` look (which it has while the line holds) |

A line is clauses between `;`, all of which must hold: two values and `=` `!=` `<` `<=` `>`
`>=` or `~` (contains), or one value that must not be nothing, 0 or false. Numbers are compared
as numbers, words without regard to case or accents.

## Lists

A `List` draws the first widget under it once for every row of a table, with the row's own
values in place of `{item.…}`. That widget is the **row**: a `Panel` with texts, pictures,
bars and buttons in it, placed like anything else. This is a whole bag:

```json
{ "zigame_scene": 1, "entities": [
  { "id": 0, "name": "Bag", "components": {
      "Screen": { "layer": "window", "interactive": "focus", "captures_input": false, "pauses_world": false } } },
  { "id": 1, "name": "Window", "parent": 0, "components": {
      "Panel": { "layout": "column", "anchor": "right", "pivot": "right", "offset": [-40, 0],
                 "size": [560, 640], "width_mode": "pixels", "height_mode": "pixels" } } },
  { "id": 2, "name": "Title", "parent": 1, "components": {
      "Text": { "text": "Bag ({Goods.count})", "size": [100, 48], "height_mode": "pixels" } } },
  { "id": 3, "name": "Goods", "parent": 1, "components": {
      "List": { "items": "bag", "select": "one", "sort": "-price", "empty_text": "Nothing here",
                "size": [100, 0], "width_mode": "percent", "height_mode": "fill",
                "reactions": [ { "on": "activate", "do": "set_variable", "target": "use", "value": "{item.id}" } ] } } },
  { "id": 4, "name": "Row", "parent": 3, "components": {
      "Panel": { "layout": "row", "gap": 12, "padding": 0, "color": "none", "size": [100, 48], "height_mode": "pixels" } } },
  { "id": 5, "name": "Icon", "parent": 4, "components": { "Image": { "texture": "{item.icon}", "size": [48, 48] } } },
  { "id": 6, "name": "Name", "parent": 4, "components": {
      "Text": { "text": "{item.name}", "text_align": "left", "overflow": "dots",
                "size": [0, 48], "width_mode": "fill", "height_mode": "pixels" } } },
  { "id": 7, "name": "Count", "parent": 4, "components": {
      "Text": { "text": "x{item.count}", "size": [0, 48], "width_mode": "fit", "height_mode": "pixels" },
      "ShowWhen": { "when": "{item.count} > 1" } } }
] }
```

Only the rows in sight are laid out, each again only when something it shows changed: five
thousand rows cost what the twenty on screen do. A row is no entity.

### Where the rows come from

`items` names the table:

| `items` | the rows |
| --- | --- |
| `bag` | what a script gave: `zigame.ui.set_items("bag", rows)` |
| `data/gear.json` | a file of the project: a list of objects, or an object of them whose keys become the `id`s; `#weapons` is one member of it |
| `Player/Inventory.items` | the rows of a component, followed as they change (`Game/Levels.levels`; with no name, the first entity that has one) |
| `*/Health` | one row for every entity with a `Health`, with its fields, its `name` and its `id` |

```lua
zigame.ui.set_items("bag", {
  { id = "sword", name = "Sword", price = 120, count = 1, icon = "assets/sword.png" },
  { id = "arrow", name = "Arrow", price = 1, count = 40, icon = "assets/arrow.png" },
})
zigame.ui.update_item("bag", zigame.ui.find_item("bag", "arrow"), { count = 39 })
```

Give rows an **`id`**: what is chosen, the focus and the place on the page then stay with the
row when others come, go or are sorted. A value inside a value of a file is
`{item.stats.damage}`; `{index}` is the row's place. A table holds up to 100,000 rows. Its scripts and its lists can
come in any order: a list whose table is not there yet is empty.

### Lists, grids and tables

`layout` is `list` (one under the other), `grid` (`across` cells side by side, 0 as many as
fit) or `table`: a header from `columns`, which stays while the rows scroll, and a cell for
each column when there is no row widget.

```json
"List": { "items": "data/auctions.json", "layout": "table", "columns": [
  { "title": "Item", "value": "name", "sort": true },
  { "title": "Left", "value": "{item.left:clock}", "width": 140 },
  { "title": "Price", "value": "{item.price:,} g", "width": 200, "text_align": "right", "sort": true } ] }
```

A row is as tall as `row_height`, else as its widget. A row whose height is `fit` is as tall as
its own words: a chat, with `follow` to stay at the newest line until the player scrolls up.

### A list in a row

A row may hold a `List` of its own: the buffs under each member of a party, the goals under each
quest. The rows of the two lists come from two tables, and the filter of the inner one says which
belong to the row it stands in: left of the sign a value of its own rows, right of it `{item.…}`
of that row.

```json
{ "id": 3, "name": "Party", "parent": 1, "components": {
    "List": { "items": "party", "select": "one", "size": [100, 0], "width_mode": "percent", "height_mode": "fill" } } },
{ "id": 4, "name": "Member", "parent": 3, "components": {
    "Panel": { "layout": "column", "gap": 4, "padding": 8, "size": [100, 100], "height_mode": "fit" } } },
{ "id": 5, "name": "Who", "parent": 4, "components": {
    "Text": { "text": "{item.name}", "size": [100, 32], "height_mode": "pixels" } } },
{ "id": 6, "name": "Buffs", "parent": 4, "components": {
    "List": { "items": "buffs", "filter": "who = {item.id}", "sort": "left", "layout": "grid", "across": 0,
              "size": [100, 100], "width_mode": "percent", "height_mode": "fit" } } },
{ "id": 7, "name": "Buff", "parent": 6, "components": { "Image": { "texture": "art/{item.icon}.png", "size": [32, 32] } } }
```

With `fit` for the inner list and for the row, every member is as tall as what they have. Such a
list, and one in a tooltip's panel, is **only looked at**: a press on it is a press on the row it
stands in, it does not scroll (a hundred rows at most; with `follow` the last hundred), nothing in
it moves by itself, and it holds no list again. A pointer still brings the tooltips of what is in
it. A button for each of them goes in the row itself.

### Choosing, sorting and filtering

- **`select`**: `none`; `one`; `many` (a press adds or takes away, Shift with it takes every
  row between); `focused` (the row the focus is on is always the chosen one).
- **`sort`**: `-price, name` is the dearest first, then by name. A column with `sort` is
  pressed to sort by it, and again to turn it round. Numbers sort as numbers, words without
  regard to case. `"sort": "{Order.value}"` goes by what the drop-down `Order` holds, whose options
  have such a line as their `value` (one no row knows, `came`, leaves the table as it is); it
  goes before a pressed column again once something else is chosen in it.
- **`filter`**: a "Shown when" line about the row, where a bare name is the row's:
  `name ~ {search}; level >= 10`. A clause held against nothing lets every row through, so an
  empty search box shows them all, and so does a blank option of a drop-down beside
  `kind = {Kind.value}`: `{ "label": "Everything", "value": " " }`.

Pressing a row (click, touch, south, Enter) raises `select` when the choice changed, and
`activate` on a second press or a double click. Both are events for the list's own `reactions`
and for scripts:

```lua
zigame.on("ui_activate", function(e) use(e.item.id) end)   -- e.screen, e.widget, e.row, e.item
```

With `"select": "none"` there is nothing to choose: a list with a reaction to `activate` does it
at the first press, and the rows of one without are words to read, which nobody can press. For a
script to hear of them say `"select": "one"`.

In a reaction row, on the list or on a button inside its row, `{item.id}` is the row it
happened in, also in a line of `strings.json` that it shows or asks (`"value": "@sure"`).
Anything else on the screen may show the chosen one: `{Goods.selected.name}`,
`{Goods.count}` (rows shown), `{Goods.chosen}` (how many), with the list's own name.

### How a row looks

`row_style` (`row` unless it says otherwise) is a style of the theme, and what follows the
colon is how a row looks then ("Styles and glow"):

```json
"styles": {
  "row":          { "fill": "#ffffff08", "radius": 6 },
  "row:hover":    { "fill": "#ffffff18" },
  "row:selected": { "fill": "accent" },
  "list_header":  { "color": "muted", "size": 20 },
  "scroll_bar":   { "color": "accent", "size": 6 } }
```

`list` is the box behind the rows and `hint` the words of an empty list. With no style a
chosen row is tinted with the accent and the focus is the theme's ring.

A row can name its own picture and style (`"texture": "art/{item.icon}.png"`, `"style":
"{item.rank}"`); one that says none has none, and `zigame check` names the first row of a data
file whose picture or style is not there.

## Typing

A `TextField` is where a player types: a name, a chat line, a search, the code of a room.

```json
{ "id": 4, "name": "Name", "parent": 1, "components": {
    "TextField": { "placeholder": "Your name", "max_length": 16, "allow": "a-zA-Z0-9_", "pattern": ".{3,}",
                   "reactions": [ { "on": "submit", "do": "set_variable", "target": "player", "value": "{Name.value}" } ] } } }
```

What stands in it is `{Name.value}` for all the rest of its screen, with `{Name.length}` letters, and
`{Name.valid}` says whether it is right. A search over a list and a button that waits for a name
need no script:

```json
"List":     { "items": "data/gear.json", "filter": "name ~ {Search.value}" }
"ShowWhen": { "when": "{Name.valid}", "effect": "enable" }
```

| field | |
| --- | --- |
| `placeholder` | quiet words while nothing is typed; `@key` works |
| `text` | what stands in it when the screen comes up |
| `max_length` | the most letters, as a person counts them: a flag, a family joined of three emoji and an `é` are one each; 0 is 16 KB of text. A letter holds a handful of accents (64 bytes in all), and with `allow` only letters take them |
| `allow` | the characters that may be typed: `0-9`, `a-zA-Z0-9_`, `^<>` (all but these), `\w\s` (letters of any language, digits, spaces). Others are left out, typed or pasted |
| `pattern` | what the whole must look like: `\w{3,16}`, `[A-Z]{4}`, `.+@.+\..+`. Classes, `.`, `* + ? {2,5}` and `\|` between whole patterns, no groups. Until it is right the field wears its style's `invalid` part and Enter submits nothing |
| `multiline` | lines that break to fit and scroll; Enter is a new one, Ctrl+Enter submits |
| `password` | a dot for each letter; what it is never reaches the clipboard, a dump or an answer to the agent |
| `clear_on_submit` | Enter empties it: a chat |

**Typing begins** with a click or a tap on the field, Tab from another one, the arrows or
`ui_accept` on it, and `zigame.ui.set_focus`. A menu that begins with a field is typed in at once
(with a pad, after a press on it). Escape ends it (a second one closes the screen), and so does a
press elsewhere. Over a running game Enter gives the keys back too: in a chat window with
`interactive: focus` one Enter begins a line and the next one sends it. **While a field is typed in
the whole keyboard is its own**: a W in a chat is no step forward, whatever the game reads.

The keys are the ones every text field has: arrows, Home, End, with Shift to choose, with Ctrl by
words, Ctrl+A C X V Z Y (Cmd and Alt on a Mac), a double click for a word, a third for the line.
The caret stands between two letters and never in one: Delete takes a joined emoji whole.
Hebrew and Arabic are written from the right, and an arrow goes the way it points. What an input
method has so far (Japanese, Chinese, Korean) stands underlined in the field, its list beside the
caret. The font of the game must have the letters.

A field emits `change` with every letter, `submit` and `focus`, for its own `reactions` and for
scripts:

```lua
zigame.on("ui_submit", function(e)              -- also ui_change; e.screen, e.widget, e.value
  zigame.ui.add_item("chat", { from = "Ada", line = e.value })
end)
zigame.ui.set_text("chat", "Line", "/w Ada ")   -- get_text reads it

-- in on_update: a chat that a key opens; the letter of that key is not typed
if zigame.input.pressed("chat") then zigame.ui.set_focus("chat", "Line") end
```

The theme's style `field` says how it looks, with its parts `focus`, `invalid` and `disabled`; the
`fill` of `selected` is the colour behind what is chosen. A field in a list's row is only drawn:
put one beside the list for the row that is chosen.

### The keyboard a pad types with

With a pad in hand a keyboard comes up as soon as a field is typed in, in the half of the window
where the field is not, and goes when the text is done or a real key is pressed. Nothing is set up
for it. It shows only keys the field takes (`allow` of `0-9` is ten digits), and the letters of the
language that `keyboard.letters` in `strings.json` names: `en de fr es pt it pl cs sk hu ro tr sv
fi da nb no ru uk el he ar`, or rows of its own (`"1234567890 qwertzuiop asdfghjkl yxcvbnm"`).

| | |
| --- | --- |
| d-pad, left stick, south | walk the keys and press one; a walk off an edge comes in at the other side |
| X, Y | erase, space |
| LB, RB | the caret |
| left stick pressed, LT | Shift (twice: until it is pressed again), the next page of keys |
| Start, B | done; leave it |

Its words are `keyboard.shift`, `caps`, `space`, `erase`, `done`, `abc`, `symbols`, `accents` and
`hint` of `strings.json`; its look is the styles `keyboard` (the sheet) and `key`. A game that
wants its own draws `ui/on_screen_keyboard.json`: the engine fills what it finds there by name,
`Keys` (its first row, and the first button in that, say how all look), `Echo` (a field that shows
what is typed), `Shift`, `Symbols`, `Space`, `Erase`, `Done` and `Hint`. `zigame screen .
layout on_screen_keyboard` measures either.

**Any button may type.** `type_text` types its `value`, and `type_key` presses `Backspace`,
`Delete`, `Return`, `Left`, `Right`, `Up`, `Down`, `Home`, `End`, `Clear` or `Done`; `target` is a
field of the same screen, or nothing for the one that is typed in. The keypad of a door:

```json
"Button": { "label": "7", "reactions": [ { "on": "click", "do": "type_text", "target": "Code", "value": "7" } ] }
"Button": { "label": "C", "reactions": [ { "on": "click", "do": "type_key", "target": "Code", "value": "Clear" } ] }
```

A test types with `inject_input`, kind `text`; a recording keeps what was typed (never play a
recording of a password to others).

## Values

Four widgets hold a value the player sets: a settings page, a character's hair, how many to buy.

```json
"Slider":   { "bind": "setting.volume.music", "step": 0.05 }
"Toggle":   { "label": "Invert the camera", "kind": "switch", "bind": "invert_camera" }
"Toggle":   { "label": "Hard", "kind": "radio", "bind": "difficulty", "value": "hard" }
"Dropdown": { "bind": "class", "options": [ { "label": "Mage", "value": "mage" }, { "label": "Archer", "value": "archer" } ] }
"Tabs":     { "tabs": [ { "label": "Bag", "value": "bag" }, { "label": "Map", "value": "map", "when": "{has_map}" } ] }
```

| widget | | holds |
| --- | --- | --- |
| `Slider` | a knob on a track from `min` to `max`, in steps of `step`; `direction` stands it up or turns it round | a number |
| `Toggle` | a box with a `tick`, a `switch`, or a `radio` button | true or false; radio buttons share one value, the `value` of the one that is on |
| `Dropdown` | one of many in the room of one: pressed, its list opens over the screen, `shown` lines of it at once. What there is stands in `options`, or is a table (`items`, as a `List`'s, with `item_label` and `item_value`) | the `value` of the one chosen |
| `Tabs` | one page of several, in a row or a `column` | the `value` of the open one |

**`bind` says what it shows and changes.** Nothing else has to be written: no reaction, no script.

| `bind` | |
| --- | --- |
| `difficulty` | a variable of the game |
| `Player/Health.current` | a field of a component in the game |
| `setting.volume.music`, `setting.fullscreen`, `setting.still`, `setting.language` | one of the player's options ("Options"): heard at once, kept when the knob is let go |
| `setting.render_scale`, `setting.frame_rate` | The scale slider normally runs from the smallest size to the largest. With automatic quality and a frame rate, 0.9 is the largest and 1 restores Auto. The rate is in frames per second, 0 for none. |
| `item.on` | a value of the list's row the widget stands in |
| `screen.page` | a name every widget and line of this screen knows; it goes when the screen goes |
| nothing | the widget's own; radio buttons in one panel share it |

**In a match in lockstep or rollback a screen leaves the game's own values alone.** Every machine runs
the same match there, and a screen is one player's: what it wrote would be true for that player only,
and the match would go apart. So a widget bound to a variable or a component's field changes nothing
in such a match and says no `change`, and a row's `set_variable`, `add_to_variable`, `set_field`,
`enable`, `disable`, `destroy` and `show_text` reach only the screen itself, and one that starts or stops
a film, a conversation or a quest does nothing (the log says so once). `setting.…` and `screen.…` work as
ever.

Two things are yours to keep in mind there. `load_scene`, `start_level`, `complete_level`,
`leave_level` and `load_game` still act on this machine alone: in a match use them only together with
`leave_game`. And a script that hears `ui_click` runs on this one machine too, so it must not change
the match either. What may change it is input, which every machine gets: give what the button does a key
and a pad button in the input map (a button on the screen cannot send one yet), read that in the
game's script, and let the screen show what came of it.

```lua
function on_update(self)     -- a player's entity, on every machine
  if zigame.input.player(self:get("PlayerSlot").slot).pressed("buy") then buy(self) end
end
```

In a match the host decides (`state_sync`) a screen works as it does alone, and what it writes on
another machine than the host's lasts until the host says otherwise. A button that is to change such a
match starts an action: the player's own script hears the press and asks the host
(docs/NETWORKING.md → "Predicted actions"). In lockstep and rollback that is no way round, for an action
has to start on every machine there.

```lua
zigame.on("ui_click", function(event)     -- in the script with the player's zigame.net.on_action("buy", ...)
  if event.widget == "Buy" then zigame.net.act("buy", nil, { item = "sword" }) end
end)
```

Every other line of the screen reads it: `{Volume.value}`, `{Hard.on}`, `{Class.label}` (the words
of the one chosen), `{screen.page}`. So the pages of a window are panels that ask which tab is open:

```json
"Tabs":     { "bind": "screen.page", "tabs": [ { "label": "Bag", "value": "bag" }, { "label": "Map", "value": "map" } ] }
"ShowWhen": { "when": "{screen.page} = map" }
```

**With keys or a pad**: accept turns a toggle, opens a drop-down and turns to a tab; left and right
move a slider (up and down one that stands up). In an open list the arrows walk, accept takes, back
leaves things as they were, and so does a press beside it. The shoulder buttons, Ctrl+Tab and
Ctrl+Shift+Tab turn a screen's `Tabs` from anywhere on it (`shoulders: false` when they are the
game's); a browser keeps Ctrl+Tab for itself.

Each emits `change` when its value changes, a slider also `submit` when its knob is let go (`{ "on":
"submit", "do": "play_sound", "target": "assets/tick.wav" }`), a toggle, a tab and a drop-down
`click` too. Scripts hear `ui_change` and `ui_submit` with `e.value`, a number, words or true and
false, and have `zigame.ui.value("settings", "Music")` and `zigame.ui.set_value("settings", "Music",
0.3)`, which says no `change`.

**Their look** is a style for each piece, so a game's own art goes in piece by piece ("A style's
states" for what changes when one is `selected`: on, open, chosen):

| widget | pieces, by style name |
| --- | --- |
| `Slider` | `slider`, the track (`size` is how thick, `color` the part up to the knob); `filled`, that part; `knob` |
| `Toggle` | `toggle`, its row and words; `tick`, `switch` or `radio`, the box; `knob` or `dot`, what is in it |
| `Tabs` | `tabs`, the strip behind them; `tab` |
| `Dropdown` | `dropdown`, closed; `menu`, the box of its list; `option`, a line of it |

A widget with a `style` of its own, `gold`, takes `gold_knob` where the theme has it and `knob`
where it has not. With none of them the pieces go by the theme's colours.

`zigame check` says when a `bind` is no variable, field or option, or one that cannot hold such a
value, when a radio button is alone or two have one value, when tabs or a drop-down are empty or
have the same value twice.

## Bars and cooldowns

A `Bar` shows how far a number is from `min` to `max`, or to what `max_source` says when that is not
one number:

```json
"Bar": { "source": "Player/Health.current", "max_source": "Player/Health.max" }
"Bar": { "source": "{heat}", "max": 100, "shape": "ring", "start": -120, "arc": 240, "size": [160, 160] }
```

| `shape` | |
| --- | --- |
| `bar` | along its box, the way `direction` says |
| `ring` | round the biggest circle its box has room for, `thickness` wide |
| `pie` | a slice of that circle |
| `sweep` | a shade over its whole box, full at 1, that goes the way a clock's hand does and is gone at 0 |

A round one begins `start` degrees from the top and goes round `arc` of them, as a clock does or,
with `direction: "right_to_left"`, the other way. A `radius` above 0 rounds a ring's ends.

A bar begins as one on the window: 24 px in from its corner and clear of its edge. In a row, a panel or
on a button say `"offset": [0, 0], "safe_area": false`.

**A style dresses it**: the style's `fill`, `border` and `image` are what is behind, and
`<style>_filled` is the filled part. A picture there is uncovered as the bar fills and not squeezed,
so a health bar painted as two pictures, empty and full, is two styles.

**A cooldown** is a `sweep` over the picture of the skill. Say when the thing is ready again and how
long it takes; `{time}` does the rest, and the shade stands still while the game is paused:

```json
{ "id": 1, "name": "Actions", "parent": 0, "components": { "List": { "items": "actions", "layout": "grid", "size": [600, 84] } } },
{ "id": 2, "name": "Action", "parent": 1, "components": { "Panel": { "size": [84, 84], "width_mode": "pixels", "height_mode": "pixels" } } },
{ "id": 3, "name": "Use", "parent": 2, "components": { "Button": { "icon": "{item.icon}", "size": [84, 84] } } },
{ "id": 4, "name": "Shade", "parent": 2, "components": { "Bar": { "shape": "sweep", "source": "{item.ready_at - time}", "max_source": "{item.cooldown}", "size": [84, 84], "offset": [0, 0], "safe_area": false } } },
{ "id": 5, "name": "Left", "parent": 2, "components": { "Text": { "text": "{item.ready_at - time:.0}" }, "ShowWhen": { "when": "{item.ready_at - time} > 0" } } }
```

```lua
zigame.ui.set_items("actions", { { icon = "art/slash.png", cooldown = 2 }, { icon = "art/guard.png", cooldown = 8 } })

local function use(place)
  local action = zigame.ui.item("actions", place)
  if (action.ready_at or 0) > zigame.time.elapsed() then return end
  zigame.ui.update_item("actions", place, { ready_at = zigame.time.elapsed() + action.cooldown })
end
zigame.on("ui_click", function(event) if event.widget == "Use" then use(event.row) end end)
```

**A picture on a button** is its `icon`, on the `icon_side` of its words (`left`, `right`, `above`,
`below`) or alone and as big as the button; `icon_size` says how big. It dims with the button.

## Rich text

A `Text` with `"rich": true` has marks in its words, each closed by its name after a `/`, or the last
one by `[/]`:

```json
"Text": { "rich": true, "text": "[b]{item.name}[/b] sells for [color=accent]{item.price:,}[/] [icon=art/coin.png]. See [link=place:mill]the old mill[/link]." }
```

| mark | |
| --- | --- |
| `[b]` | bold |
| `[color=danger]` | a colour of the theme, or `#rrggbb` |
| `[size=40]` | pixels at 1080p; big and small words in a line stand on one baseline |
| `[font=Cinzel]` | a font of the project |
| `[style=epic]` | a style of the theme, all of it: with a `fill`, a `border` or an `image` the words get a box, which is how a key's cap or a tag is written |
| `[icon=art/coin.png]` | a picture as high as the words round it; nothing closes it |
| `[link=quest:12]` | words that are pressed, and what they stand for |

`[[` writes a `[`. A mark there is none of is drawn as it is written, and `zigame check` names it, one
left open, and a picture, style or colour that is not there. The marks stand in `strings.json` too
(`"text": "@tale"`), which is the place for a paragraph: a `Text` itself holds 191 bytes.

**What a value holds has no marks**: a player called `[b]Mel` is shown by that name. Text a game
writes itself, a quest or a news page out of its own file, brings its marks with `{item.body:rich}`.

**A link** is pressed with the mouse or a finger, or walked to and accepted with a pad. Its rows are
those of what it stands in: the list, then the screen. `event` picks one link, and `{link}` in a row
is what the pressed one stands for:

```json
"Screen": { "reactions": [
  { "on": "link", "event": "place:mill", "do": "show_screen", "target": "map" },
  { "on": "link", "do": "set_variable", "target": "looked_at", "value": "{link}" }
] }
```

A script hears `ui_link` with what it stands for in `e.value`, and in a list `e.row` and `e.item`. A
link looks as the theme's style `link` says (with `hover`, `focus` and `pressed` looks of its own), or
is the accent colour with a line under it.

## A 3D model on a screen

`ModelView` shows a 3D model live: the hero on a character sheet, a sword in a row of loot, the cars to
choose from. Nothing is behind the model, so the panel it stands in is seen round it.

```json
"Doll":  { "ModelView": { "entity": "Hero", "turnable": true, "size": [420, 640] } }
"Prize": { "ModelView": { "model": "{item.model}", "spin": 30, "size": [96, 96] } }
"Face":  { "ModelView": { "entity": "Hero", "zoom": 4, "aim": 0.9 } }
```

| field | |
| --- | --- |
| `model` | the model's file as a `MeshRenderer` names it, one node of it (`assets/models/armory.glb#Sword`), or a shape (`cube`). A `{name}` finds it: `{item.model}` in a list's row, a variable a script sets |
| `entity` | instead of a file: an entity of the game by its name, with everything under it and all that hangs on its bones, posed as it is there now |
| `clip` | the clip it plays, over and over, while the game waits too. Empty: a model's own idle (its first clip with `idle` in the name); an entity goes on as it does in the game |
| `yaw`, `pitch` | how far it is turned in degrees (0 shows its front), and from how far above it is seen |
| `zoom`, `aim` | 1 shows all of it, whichever way it is turned; more comes nearer to the height `aim` names, 0 its feet and 1 its top. A thing in the hand is not reckoned with: `zoom` 0.8 makes room for a long one |
| `spin` | degrees a second it turns by itself. It stands for a player who wants less movement (`setting.still`) |
| `turnable`, `bind` | a person turns it, and where its turn is kept |
| `light` | how bright the light on it is. The light is its own: it looks the same at night and in a cave |

**Turned by hand**: with `turnable` on it is dragged with the mouse or a finger, half a degree a pixel
at 1080p; with the focus on it left and right turn it by 15 degrees, and a pad's right stick for as
long as it is pushed (not in a window over a running game: both sticks stay the game's there). Its turn
is a value like a slider's ("Values"), in degrees from -180 to 180: `bind` keeps it in a variable or
under a `screen.` name, a `Slider` with the same `bind` turns it too, it emits `change` on the way and
`submit` when it is let go, and scripts have `zigame.ui.value("hero", "Doll")` and
`zigame.ui.set_value("hero", "Doll", 180)`, also for one that nobody can take hold of.

**What it costs**: each is a picture of its own, twice as fine as its box (up to 2,048 pixels), and is
drawn again only when it would look different. One that stands still costs what an `Image` does; one
that plays a clip or turns is drawn every frame, six of them at most, and the others keep the picture
they have until it is their turn. Two widgets that show the same share one. A model that is in the game
as well is loaded once, and an entity's picture is drawn again whenever something in the game changes.
Its textures share the budget of the game's (docs/ASSETS.md → "Streamed textures"): no frame waits for
them, so a large one is there at once and sharp a moment later.
The game is only read: it plays, records and replays as it does without the screen.

`zigame check` names a file, a node or an entity that is not there and a clip the model does not have,
with the ones it has. `screen layout` says who is shown and how they stand (`model="Hero" turn=15`), and
a play test reads it (`t.widget("Doll").model`, docs/TESTING.md → "Screens by name").

## Tooltips

A `Tooltip` beside a widget is what that widget says of itself, when the pointer rests on it or when it is
come to with the keys or a pad. Beside a `List` it is each row's:

```json
{ "name": "Bag", "components": {
  "List": { "items": "bag", "layout": "grid", "across": 8, "select": "one" },
  "Tooltip": { "text": "[b]{item.name}[/b]\n{item.damage} damage {item.damage - other.damage:+}",
               "compare": "worn", "compare_where": "slot = {item.slot}", "compare_title": "Worn" } } }
```

| field | |
| --- | --- |
| `text` | what it says, with the marks of a rich text ("Rich text"). When every value in it is nothing there is no tooltip, so an empty slot says nothing |
| `template` | instead of `text`, a whole card: the name of a `Panel` of the same screen with `"visible": false`. What is in it shows the row, as in a list; an empty slot has no card either, and a `ShowWhen` on the panel says otherwise |
| `items`, `where` | another table to take the row from, and which row: `"items": "data/items.json", "where": "id = {item.item}"` when the bag only holds the names of things |
| `compare`, `compare_where`, `compare_title` | the row it is held against, which stands beside it, and what is said over that one |
| `delay` | seconds before it comes (0.4). The next one, right after it, comes at once |
| `side` | `auto` (where there is room), `right`, `left`, `below`, `above`, or `pointer`, which goes along with the pointer |
| `width` | the widest its words get, in pixels at 1080p (420) |
| `pin` | whether the player may keep it (`true`) |
| `style` | its look, a style of the theme and with a value too: `"tip_{item.rarity}"`. Without one it is the style `tooltip`, or the theme's colours; what is said over the compared one is `tooltip_title` |

**Compared.** `{other.damage}` is the row it is held against, in the text, in the template and in a
`ShowWhen` in there; `{item.damage - other.damage:+}` is how much better it is. The other row gets the same
card beside it, where what names `other` says nothing, as it does when there is no such row and the first
stands alone. A thing is not held against itself, so what is worn has one card.

**Of a link.** A rich `Text` has one tooltip for all its words, unless the tooltip says `{link}`: then each
link has its own, about what the link stands for: `"items": "data/items.json", "where": "id = {link}",
"text": "{item.name}: {item.text}"`.

**Kept.** The middle mouse button, Shift+Enter or a pad's right stick pressed keeps the one that is up: it
stays where it is, six of them at most, while the next one is looked at. The links and buttons in it are
pressed (with a pad the right stick goes into it, and out again) and their tooltips stand beside it. The
middle button on it takes it down, and so does back, the last one first, before back closes anything. One
that is not kept is only looked at: a press goes through it to what is under it.

**With no pointer.** The tooltip is of what moved last, the pointer or the focus, and a menu that has just
come up says nothing until somebody moves. A picture, a bar, a line or a panel with a `Tooltip`, and a
row of a list nobody chooses from, are stops for the keys and a pad as well, after everything that can be
pressed. Accept, a click or a tap on one shows its tooltip at once, a second keeps it, a third lets it go.

A HUD that is only looked at (`"interactive": "none"`) shows none; `"pointer"` lets its icons be pointed
at while the game plays on. `zigame check` names one that cannot come, a panel or a style that is not
there, and a value no row has.

## Menus and questions

A `ContextMenu` is what can be done with a thing. The right button opens it where the pointer is; the menu
key, Shift+F10 or a pad's north opens it under what has the focus. Beside a `List` it is each row's, beside a
`Panel` that of everything in it that has none of its own:

```json
{ "name": "Bag", "components": {
  "List": { "items": "bag", "layout": "grid", "across": 8, "select": "one" },
  "ContextMenu": {
    "title": "{item.name}",
    "options": [
      { "label": "Wear", "value": "wear", "when": "{item.slot}" },
      { "label": "Sell for {item.price}", "value": "sell", "when": "{item.price} > 0", "effect": "enable" },
      { "label": "Keep", "value": "keep", "when": "{item.kept}", "effect": "select" },
      { "label": "Destroy", "value": "destroy" } ],
    "reactions": [
      { "on": "menu", "event": "destroy", "do": "ask", "target": "destroy", "value": "Destroy {item.name}?" } ] } } }
```

| field | |
| --- | --- |
| `options` | its lines, 24 at most. `label` is what it says, `value` what it is called when it is taken (without one, its label), `icon` a picture before the words. `when` is a condition as in "Shown when"; while it is not so the line is not there, with `"effect": "enable"` it is grey, and with `"select"` it has no tick |
| `title` | words over the lines |
| `width` | the least it is wide, in pixels at 1080p (200); longer words make it wider |
| `style` | its look: with `"style": "bag"` the theme's `bag`, `bag_option` and `bag_title`. Without one it is `menu`, `option` and `menu_title`, the first two of which a drop-down's list has as well |
| `text_size` | the height of its words |
| `reactions` | rows for what was taken |

**What was taken** is the event `menu`, with the option's value as its name: `"on": "menu", "event":
"sell"`. The menu's own rows hear it, then those of what it is in, up to the screen's, and `{menu}` in a
row is the value. A script hears `ui_menu`:

```lua
zigame.on("ui_menu", function(event)
  if event.value == "sell" then
    pay(event.item.price)
    zigame.ui.remove_item("bag", event.row)
  end
end)
```

While it is up the keys, the pad and the pointer are the menu's: a line that is grey is stepped over, the
right button on a line takes it as the left one does, and a press beside it or back closes it. Over a
window of a running game (`"interactive": "focus"`) a pad's north is the menu's when that window has one,
and the game's button otherwise.

A thing nobody presses (a picture, a bar, a line, a row of a list that chooses nothing) is come to with the
keys and a pad once it has a menu, and a press or a tap on it opens that. In a browser a finger held still
for half a second on anything with a menu is the right button.

**A question** is a row with `"do": "ask"`: `value` is what is asked, `target` what the question is called.
The answer is the event `yes` or `no` with that name, about whatever asked, so a widget and a thing in the
game each hear their own:

```json
{ "on": "click", "do": "ask", "target": "leave", "value": "Leave the game?" },
{ "on": "yes", "event": "leave", "do": "quit_game" }
```

What is asked has the values of its row and of the game in it, and may be a line of `strings.json`:
`"value": "@sure"` with `"sure": "Destroy {item.name}?"` there.

A script hears a screen's answer as `ui_yes` and `ui_no`, with the question's name in `event.value` and, asked
of a row, `event.row` and `event.item`. It asks by itself with `zigame.ui.ask`, whose function is told once:

```lua
zigame.ui.ask("Leave the cave?", { yes = "Leave", no = "Stay" }, function(yes)
  if yes then zigame.scene.load("scenes/outside.json") end
end)
```

The words of the two buttons are `Yes` and `No`, or `ask.yes` and `ask.no` of the strings table. No has the
focus and back is no, so pressing twice destroys nothing. Questions wait for one another. One whose window
was closed, whose entity is gone or whose script was loaded again goes too, and nobody is told anything. A
question of the game or of a script holds the game still until it is answered; one of a screen leaves that
to the screen. In a network match only a screen asks: every machine would ask its own player.

The dialog is the engine's, in the game's theme (its box is the style `question`). For one of its own a game
has a screen called `ask` in `ui/ask.json`: it shows `{ask.question}`, `{ask.title}`, `{ask.yes}` and
`{ask.no}`, and its two buttons are called `Yes` and `No`.

## Drag and drop

`Draggable` is what can be taken, `DropSlot` where it may be put. Beside a `List` that is each of its rows,
beside any other widget the widget. A bag is both:

```json
{ "name": "Bag", "components": {
  "List": { "items": "bag", "layout": "grid", "across": 8, "select": "one" },
  "Draggable": { "when": "{item.bound} = false" },
  "DropSlot": { "adds": "count", "most": "{drag.stack}" } } }
```

and so is what the hero wears, on the same screen or on another one that is open beside it:

```json
{ "name": "Worn", "components": {
  "List": { "items": "worn" },
  "Draggable": {},
  "DropSlot": {
    "accepts": "{drag.slot} = {item.place}; {drag.level} <= {Level.value}", "keeps": "place",
    "reactions": [ { "on": "refuse", "do": "show_text", "target": "Hint", "value": "{drag.name} does not go there" } ] } } }
```

That is all of it: the rows of the two tables change places, and no script is needed. While something is in
the hand `{drag.name}` is its value `name`, in every line of every screen; `{drag.list}` is the table it is
from and `{drag.value}` what its `Draggable` calls it.

| `DropSlot` | |
| --- | --- |
| `accepts` | the rule for what goes where, conditions as in "Shown when": `{drag.…}` is the thing, `{item.…}` the row it is put on, and a widget or a variable of the game is named as always. Empty takes everything |
| `does` | `swap`: the two rows change places, when each fits where the other was. `move`: the row leaves its list and takes the place of the one it is put on, which moves on; on the room under the rows it goes to the end. `copy`: the slot takes its values and the row keeps them, as a spell does on an action bar. `none`: nothing, a row or a script does it |
| `keeps` | values that belong to the place and stay there: `place, key` |
| `adds`, `most` | the value that says how many it is, and how many are one row at most: 8 arrows on 15 of at most 20 are 20, and 3 stay where they were |
| `reactions` | rows on `drop` and on `refuse` |

| `Draggable` | |
| --- | --- |
| `when` | what must be so for it to be taken; a row with nothing in it is never taken |
| `value` | what it is called in the events; without one its row's `id`, else its `name` |
| `away` | let go beside every window: `stay` (it is where it was) or `clear` (its row is emptied, as a spell dragged off an action bar) |
| `reactions` | rows on `drag` and on `discard` |

An empty slot is a row with nothing in it but what its place `keeps`: `{ place = "head" }`, or `{}` in a bag.
A bag of forty slots is a table of forty rows.

| | mouse, finger | keys | pad |
| --- | --- | --- | --- |
| take it | press it and move | Ctrl+X | west |
| half of what `adds` counts | Shift while it is taken | Ctrl+X once more | west once more |
| put it down | let go | Enter | south |
| put it back | right button, Escape, or let go beside the slots | Escape | east |
| on to the next open window | | F6 | left stick pressed |

With keys and a pad it goes with the focus. A slot that refuses keeps nothing: with the pointer the thing is
back where it was, with a pad it stays in the hand for the next slot. A press that does not move is a press
like any other, and counts when the button comes up. Over a window of a running game west, Ctrl+X, F6 and the
left stick's button are the game's until there is something to take or another window to go to.

**Who hears it.** `drag` and `discard` are about what was taken, `drop` and `refuse` about the slot, after the
tables have changed. Their own rows hear them, then those of what they are in, up to the screen's. A script
hears `ui_drag`, `ui_drop`, `ui_refuse` and `ui_discard`, with the slot in `event.screen`, `event.widget`,
`event.row` and `event.item`, and the thing in `event.drag`: `list`, `row`, `item`, `value`, `screen` and
`widget`, as it was when it was taken. A game that keeps its things in a script of its own has `"does":
"none"` and does it there:

```lua
zigame.on("ui_drop", function(event)
  if event.widget == "Bank" and pay(event.drag.item.fee) then
    bank:store(event.drag.item.id, event.row)
  end
end)
```

`zigame.ui.carried()` is the same table while something is in the hand, and nil while nothing is. The hand is
this machine's: it is in no save and no replay's world, and in a network match a drop changes this player's
tables alone, so a match's own things are changed by input that every machine reads ("Values"), or by the host.

**How it looks.** Every slot that would take it has an edge in the theme's accent, and is filled where it
would go; one that would not is faint, with an edge in `danger` under the pointer; the place it is from is
faint. A style that names `takes` or `refuses` among its states ("Styles and glow") says it its own way. What
is in the hand is drawn as its list draws it, over every window.

## Movement

A `Motion` beside a widget says how it moves: how it comes and goes, how it answers the pointer and the focus,
and that what it shows has changed. No script is needed. A row for each movement, six at most:

```json
{ "id": 1, "name": "Bag", "parent": 0, "components": {
  "Panel": { "style": "window" },
  "Motion": { "moves": [
    { "on": "show", "kind": "slide", "by": [0, 60] },
    { "on": "show", "kind": "fade" },
    { "on": "hide", "kind": "fade", "seconds": 0.15 } ] } } }
```

This window comes from 60 pixels below while it is faded in, and is faded out when its screen is hidden.

| `on` | when it begins |
| --- | --- |
| `show` (the default) | it comes into sight: its screen is shown, its page is turned to, its `ShowWhen` is met, its row is new in the table (one that is only scrolled into sight is not) |
| `hide` | it goes. It is drawn until that is over, takes no room and can no longer be pressed |
| `change`, `rise`, `fall` | what it shows is no longer the same, or its number is more, or less. `of` names something else to watch: `"of": "{health}"` |
| `hover`, `focus`, `press` | the pointer is on it, it has the focus, it is held down: it goes there and stays, and comes back afterwards |
| `always` | at once, and again and again |
| `call` | a script says `zigame.ui.play("Title")` |

| `kind` | what it does | how far |
| --- | --- | --- |
| `fade` (the default) | it is seen little by little | from `amount` of it: 0 |
| `slide` | it comes from somewhere else | from `by`: `[0, 40]`, right and down in pixels at 1080p |
| `grow` | it comes from another size | from `amount` times its own: 0.85 |
| `pulse` | bigger, and back | to `amount` times: 1.15 |
| `blink` | fainter, and back | to `amount` of it: 0.35 |
| `shake` | to and fro, less and less | by `by`: `[8, 0]` |
| `count` | its numbers, or its bar, run from what they were to what they are | when it is shown, from `amount`: 0 |

`seconds` (0.25) is how long it takes, `delay` how long it waits first. `ease` is `out` (fast, then slower),
`in`, `in_out`, `linear` or `back` (a little too far, and back). `when` lets it begin only while something is
so, written as a `ShowWhen` is. Several at a time add up, and what is in a widget goes with it. **`each`** is
for a `List` or a `Panel`: what is in it moves instead, one after the other, each that much later.

```json
"Text": { "text": "{gold:,}" },
"Motion": { "moves": [ { "on": "change", "kind": "count", "seconds": 0.6 }, { "on": "rise", "kind": "pulse" } ] }

"Bar": { "source": "{health}", "max": 100 },
"Motion": { "moves": [ { "on": "change", "kind": "count" }, { "on": "fall", "kind": "shake" },
                       { "on": "always", "kind": "blink", "seconds": 1, "when": "{health} < 25" } ] }

"Button": { "label": "Play" },
"Motion": { "moves": [ { "on": "hover", "kind": "grow", "amount": 1.05, "seconds": 0.1 },
                       { "on": "focus", "kind": "grow", "amount": 1.05, "seconds": 0.1 } ] }

"List": { "items": "bag" },
"Motion": { "moves": [ { "kind": "slide", "by": [40, 0], "each": 0.03 }, { "kind": "fade", "each": 0.03 } ] }
```

A game's own moment needs no script either: a reaction row counts a variable up
(`{ "do": "add_to_variable", "target": "hits", "value": "1" }`), and a widget has `"on": "rise", "of": "{hits}"`.

**It is only how the widget is drawn.** It is pressed, measured by `check` and by `screen_layout` and held in a
recording where it stands at rest. A screen that is hidden is gone at once for the game: `screen_hidden` is
said, the pointer and the keys go past it, and it is painted until its movements are over. A window that comes up
again on the way out begins from there. Movements are counted in frames of the screens, so they go on in a pause,
are as slow as the game is in slow motion, and what a rollback runs again moves nothing twice. In a game that is
stopped in the editor there are no frames: a screen you show to work on it is there at once, and one you hide is
gone.

**A player who wants things to keep still** has the option `setting.still`: put a `Toggle` with
`"bind": "setting.still"` on the options screen. It is kept with their other options. Nothing slides, grows,
pulses, blinks or shakes then; what comes and goes is still faded, and numbers still run. In a browser it begins
as the player's system has it ("reduce motion"), until they choose.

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

### Layers

As many screens are up at once as the game needs (64, where a script that opens them in a loop
is refused). Each is on one of five **layers**, back to front, and nothing on a lower layer is
ever over a higher one, whatever its `order` and whichever came up last:

| `Screen.layer` | for |
| --- | --- |
| `hud` | under everything: health, ammo, a minimap |
| `window` | what the player opens while the game goes on: a bag, a map, a chat |
| `screen` | menus, and every screen that does not say (the default) |
| `dialog` | a question, over whatever menu asked it |
| `overlay` | over everything: a message, a tutorial's hint |

`Screen.order` sorts the screens of one layer (higher is nearer the front), and the one shown
last wins a tie. Only the front one that `captures_input` takes input, and windows over a
running game share theirs with it:

### Windows over a running game

A bag, a chat or an action bar is used while the game plays on: `captures_input` and
`pauses_world` off, and `interactive` for what the window takes:

| `Screen.interactive` | what works the window | what stays the game's |
| --- | --- | --- |
| `none` | nothing: a HUD | everything |
| `pointer` | the mouse and touch, on its buttons, lists and pages, and the wheel over it | every key and the whole pad |
| `focus` | also the d-pad, south, east, the arrows, Enter, Backspace, PageUp, PageDown, Home and End | W A S D, Space, the sticks, the triggers and the other buttons |

A press belongs to where it began until it is let go: a click on a bag is not also a shot, and a
camera turned with the right button goes on turning when the pointer comes over the bag. In a
networked match what a window took is not sent.

A pressed window comes to the front of its layer. The keys are the front one's with `focus`, and
only there the ring is drawn. Put what is opened and closed on the `window` layer: it frees a
cursor the game had locked, and Escape closes the front one before it pauses. Put what always
stays (a chat, an action bar) on `hud`, where neither happens. What was held when a window came up
presses nothing in it.

### Windows a player arranges

A `Window` beside a `Panel` is a window the player puts where they like:

```json
{ "name": "Bag", "components": {
  "Panel": { "anchor": "right", "pivot": "right", "offset": [-40, 0], "size": [520, 640],
             "width_mode": "pixels", "height_mode": "pixels", "layout": "column" },
  "Window": { "title": "@bag.title", "resizes": true, "min_size": [360, 300], "locks": true } } }
```

| field | what it is |
| --- | --- |
| `title` | the words in the bar over it. The bar takes its room from what is in the panel; without a title there is none |
| `moves`, `resizes` | by its title, and at its edges and its lower right corner, between `min_size` and `max_size` (0 is as big as the screen). What does not fit into one that was made smaller is cut at its edge: put a list or a `scroll` in it |
| `locks`, `closes` | two buttons in the bar: a lock that keeps it where it is, and a cross that takes the screen down as `hide_screen` does |
| `handle` | the name of a widget in it that it is moved by too: a picture or words of your own instead of the bar. Its own name is all of it that is not pressed for something else |
| `snap` | how near an edge of the screen or of another window, on whatever screen, it comes to stand at that; 0 never does |
| `keeps` | off, and it is where its file has it each time it is shown |

**With a mouse or a finger** it goes with the pointer once that has moved 4 pixels, and the edge that would be
dragged lights up. A press anywhere on it brings it before the others of its screen. Two presses on its title
put it back where its file has it. It stays wholly on the screen, also on one that got smaller; where the player
had it is kept for when there is room again.

**With a pad or the keys** its title is a stop over what is in it: up from the first line. Accept takes the
window, the d-pad or the arrows move it a step and the left stick smoothly, the right stick or Shift with the
arrows make it bigger and smaller; accept puts it down, back puts it where it was. Right along the bar are the
lock and the cross. While it is in the hand the game gets neither stick.

**Where it was left** is the player's, beside their options in `saves/progress.json`: by the names of the screen
and of the widget, counted from where the file has it, for the 48 windows they moved last. `reset_progress`
forgets it. It is no part of the game's world: a match never hears of it, and a recording says where the
windows were when it began (docs/TESTING.md → "Replays").

```lua
local at = zigame.ui.window("bag", "Bag")                 -- { x, y, w, h, locked }, pixels at 1080p, or nil
zigame.ui.set_window("bag", "Bag", { x = 40, y = 200 })   -- what is left out stays as it is
zigame.ui.set_window("bag", "Bag")                        -- back where its file has it
```

Its styles are `window_title`, `window_button` (the lock and the cross, with `hover` and `focus`) and
`window_grip` (the corner); one with a `style` of its own, `chest`, takes `chest_title` where the theme has it.
The title of one in a pad's hand has the state `pressed`. `zigame check` names one with nothing to take it by,
one a column puts back in its place, and two of the same name.

### A screen file edited while it is up

`ui/` is watched (docs/PROJECT_FORMAT.md → "Hot reload"). Save `ui/title.json` — in a text
editor, from a terminal agent, through git — and every **shown** screen loaded from that file
rebuilds from it on the next frame, playing or not, and **stays up**: its `order`,
`pauses_world` and `captures_input` are read again, the focus stays on the widget that had it
when that entity can still have it, lists keep their place, their sort and what is chosen in them,
and an event queued for the old widgets is dropped. A file in `data/` a list shows is followed the
same way; while it is half written the rows that were there stay. A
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

**A screen needs no row.** `show_screen bag`, `zigame.ui.show("bag")` and a button's
`show_screen` row show `ui/bag.json` when no row says otherwise; `get_screens` lists it and
`zigame check` reads it like the rest (what is wrong in an unlisted one is a warning). A row
is for what the name cannot say: another file, up on start. A list holds 64.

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

**A film has the picture for itself**: while a time line or a conversation has the camera, a
screen that was up when it began, takes no input and pauses nothing is not drawn. It stays
up and goes on, and is back when the film is over (docs/STORY.md → "The picture").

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
| `cue` | the cue, about nobody: a widget stands nowhere in the game (docs/NETWORKING.md → "Cues") |
| `rumble` | player 1's controller, a `rumble` trace row named after the widget, with no entity id (a screen's ids are its own) |
| `destroy`, `show_text`, `set_field`, `enable`, `disable` | empty target: the widget itself. A name: the screen's own widget of that name if it has one, else the game's entity — so `destroy Crate`, `disable Beacon/Spinner` and `show_text Banner` on a button mean the game's |
| `type_text`, `type_key` | a text field of the screen the row is on, or the one that is typed in ("Typing"); only a button of a screen has them |
| `ask` | the player, about the widget the row is on; its rows hear the answer ("Menus and questions") |
| `load_scene`, `save_game`, `load_game`, `quit_game`, the three screen actions | requests the host performs after the frame, exactly as from a game entity |

Two things still do **not** cross from a screen, on purpose:

- **`emit_event` stays on the screen's own bus.** It is delivered next frame about the widget
  that raised it, so only that widget's own `custom` rows hear it. The game's rows run on the
  entity an event is *about*, and a widget is not a game entity; for the same reason no
  `zigame.on` listener is handed it (its entity id means somebody else in the game's world).
  A button needs no row to tell a script: `ui_click` does, below. To tell the game's rows,
  write a variable (their `variable` rows hear that) or show a screen. `zigame check` names
  an `emit_event` nothing hears, and the line to write instead.
- **A screen's own `click` and `focus` are not in the game's event trace**, for the same
  reason. What the rows DO is: a `variable_changed`, an `audio_play`, a `rumble`, a
  `scene_load` row each appear as they would from a game entity.

#### A button that tells a script something

Every press reaches the game's scripts as `ui_click`, with the button's name, and needs no row on
the button:

```lua
zigame.on("ui_click", function(event)
  if event.widget == "Play" then start_game() end
end)
```

`ui_focus`, `ui_select`, `ui_activate`, `ui_change`, `ui_submit`, `ui_link`, `ui_menu`, `ui_yes` and `ui_no`
come the same way, with `event.screen`, `event.widget`, in a list `event.row` (its place) and `event.item`
(its values), and `event.value`: what the widget holds, or which link, line of a menu or question it was. So do
`ui_drag`, `ui_drop`, `ui_refuse` and `ui_discard`, with what is dragged in `event.drag` ("Drag and drop"). A
script hears them behind a screen that `pauses_world` too; only its `on_update` waits.

`ops/screen_reactions_tests.zig` pins each of these through a real press (`ui_accept`).

## Bindings

What a `Text` or a `Button` says, a `Bar` shows, a `ShowWhen` asks and a list's `filter` holds
rows against are all lines with names in them:

```
"@play"                       a key in strings.json
"Coins: {coins} / {total}"    the game's variables
"{action:jump} jumps"         the button the player presses, drawn (docs/CONTROLS.md)
"{Player/Health.current}"     a component field of a game entity
"{Health.current}"            …of the lowest-id entity that has one
"{item.name}", "{index}"      in a list's row: its value, its place
"{Goods.count}"               a list of this screen: count, chosen, selected.name
"{Name.value}"                a text field of it: value, length, valid
"{Music.value}"               a slider, a toggle, tabs, a drop-down: value, on, label
"{screen.page}"               a name the widgets of this screen share ("Values")
"{link}"                      in a row that hears one: the link that was pressed ("Rich text")
"{level.name}"                what the engine says of the game (below)
"{quest.step}"                a quest: its title, step, progress ("2/4") and more (docs/STORY.md)
"{time}"                      the seconds the game has run, as zigame.time.elapsed() says them
"{item.price * Amount.value}" a sum of any of them
```

**A sum** has numbers and names with `+`, `-`, `*` or `/` between them and a space on both sides of
the sign; `*` and `/` go first. It stands wherever a name does, so a shop needs no script to say what
is left (`{gold - Goods.selected.price:,}`), to grey a button out (`ShowWhen` with `"{gold -
item.price} >= 0"`, `effect: "enable"`) or to take the price (`{ "on": "click", "do": "set_variable",
"target": "gold", "value": "{gold - item.price}" }`). What is not there, or is no number, makes the
whole of it nothing.

A `Bar.source` needs no braces: `coins`, `Player/Health.current`. `@key` is resolved first, so a
translated line may itself hold `{name}` bindings. A variable the game declares comes before a quest:
`{quest.step}` is the game's own where it has one called so. What a value holds is written as it is and
never read as a line again: a player called `{gold}` is shown by that name. Say how a number is
written after a colon:

| | `1234.6` | | |
| --- | --- | --- | --- |
| `{gold:,}` | 1,234.6 | `{gain:+}` | +12 |
| `{gold:.0}` | 1235 | `{share:%}` | 0.42 as 42% |
| `{gold:k}` | 1.2k | `{left:clock}` | 75 seconds as 1:15 |

They go together (`{price:+,.2}`), `{item.kind:@}` looks the value up in `strings.json`, and
`{item.body:rich}` keeps the marks in it ("Rich text").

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
| `frame_rate` | The player's target rate or `Off`, initially the project's choice. A fixed size suspends Auto and the row still shows the rate it will resume at (docs/RENDERING.md → "Holding a frame rate"). | left and right go to the next lower or higher of Off, 30, 60, 90, 120 and 144; accept or a click goes on to the next, from the last to Off |
| `render_scale` | A bar and a percentage between `rendering.resolution`'s `min_scale` and `max_scale` (0.5 to 1 by default). With `quality: "auto"` and a rate to hold, the last stop reads `Auto`. The other stops fix both size and detail (docs/RENDERING.md → "Choosing picture quality"). | Like a volume. Right from the largest fixed size selects Auto, and left from Auto returns to that size, whatever the step. |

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

One more is that things keep still ("Movement"): a `Toggle` with
`"bind": "setting.still"`, and `{setting.still}` reads `On` or `Off`. Another is the language of a
game that has more than one ("In more than one language"), a `Dropdown`.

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
| `{setting.volume.<bus>}`, `{setting.fullscreen}`, `{setting.render_scale}`, `{setting.frame_rate}`, `{setting.still}` | the player's options, above |
| `{setting.language}`, `{setting.language.name}` | the language in force, its tag (`de`) and what it calls itself |

The `level.` and `setting.` names are the engine's and are answered before the game's variables:
the host hands them to the bindings as `ui.bindings.Extra`.

### `ui_back` on a menu over a menu

`ui_back` (B / Circle, Backspace, Esc) closes a menu opened over another menu that takes input —
the options over the title or over the pause menu, the level select, the credits — and the menu
behind has the input again. On the pause menu it backs out of the pause as before; on the title,
game over or level complete (nothing behind them takes input) it does nothing.

## The screens of a story

What is said in a conversation, its answers and how to skip a film are on the engine's screen `talk`;
the quest that is followed is on `tracker`. Nobody lists them: they come up while there is something to
say, on the `screen` layer, over what takes no input and under every menu that does. They take no place
among the game's screens and no key from it; only a conversation's answers can be pointed at. A game
that lists a screen of that name gets its own filled instead, whatever its widgets are; their names are in
docs/STORY.md → "The words on the screen" and "The tracker".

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
or an object of its own, in `project.json`) styles it with the rest of its screens. Its widgets also name **theme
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

**A screen begins** on the topmost thing that can have the focus, or on the widget its `Screen.focus`
names: a bag in its grid and not in the field over it (`"focus": "Items"`), a question on its No.

There is no tab order to author. The focus goes **the way the screen is built**: in a `Panel` that lays
its children out in a column, down is the next of them with something in it to focus, so a page of
settings is walked line by line, and right at the end of a line goes nowhere. What stands beside is
never "down". Where children stand anywhere (no layout, a grid, the screen itself) it is the nearest box
that way. Nothing wraps: a walk off the end stays put.

A screen of buttons alone, with none of the widgets that came in 1.1 (a list, a field, a slider, a tick
box, tabs, a drop-down, links, a panel that scrolls), is walked by the **middles** of its widgets, as it
was in 1.0: the cost is the distance along the way plus twice the distance across it.

The pointer **moving** over a button focuses it, and a click presses (and focuses) what
is **under the pointer**; `ui_accept` presses what has the **focus**. They are `or`, never
one overriding the other. A pointer at REST takes nothing: a mouse left over Play used to
pin the focus there, so the d-pad and the arrow keys walked it away and the hover walked
it straight back on the next frame (live drive with a pad, 2026-09-24). The theme draws a
ring around the focused widget.

In a list the walk goes row by row, whether the next one is in sight or not, and left and right
between the widgets of a row; PageUp, PageDown, Home and End (a pad's triggers) go by pages and to
the ends. From the last row it goes on to what is under the list ("Lists", "Scrolling"). While a text
field is typed in the arrows are its own: Tab and Shift+Tab walk on, and up and down out of a field
of one line ("Typing"). Left and right move a slider that has the focus, and the shoulder buttons turn
a screen's tabs ("Values"). The links in a rich text are stops like any other, and a screen begins on
one only when there is nothing else on it. The right stick pressed keeps a tooltip that is up, and back
takes it down again ("Tooltips"). The left stick pressed, or F6, goes on to the next window that is open over
a running game; the one a person pressed or went to last has the keys. The title of a window the player can
move is a stop over what is in it, and a screen never begins there ("Windows a player arranges").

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

`max_aspect` and `min_width`, for windows that are very wide or very narrow, are off until the theme
names them ("Every window").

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
| `fill`, `border`, `border_color`, `radius`, `padding` | a box: a button, a list's row, a text field, a knob, a bar, a panel | its colour, its border's width and colour, its corners and the room inside it |
| `image`, `image_slice` | any of them | a picture over its fill and under its border; `image_slice` is the picture's border in its own pixels, kept unstretched at any size (nine-slice), and 0 covers the box with the whole picture, cropped to keep its shape |

The rule is one line: **the widget's own field, else its style's, else the theme's default.**
A `Text` that names no style takes the one called `text` when the theme has it, and a
`Button` (with the rows a slot picker, a level select or a setting makes, which are buttons)
the one called `button`, so one entry restyles every line or every button in the game. A
`Panel` takes a style only when it names one: a layout box is a panel too. A name the theme
lacks is no style. Every theme starts with three, the ones the engine's join screen names,
each set to the look that screen had before styles: `title` (bold), `heading` (`accent`
words), `hint` (`muted` words); a theme's entry of the same name changes only the keys it
writes, and `"title": null` removes one. (On the buttons of a game made with 1.0 a style's `image`
is not drawn: "A game made with 1.0".) `Text`, `Button` and `Panel` also carry `glow`,
`glow_color` (and a `Text` or `Button` `glow_strength`) of their own, and a `Panel` its own
`image` and `image_slice`.

The doors: `set_theme {"theme": {"styles": {...}}}` (an overlay like any key), `zigame theme
<dir> set '{"styles": {...}}'` (an object where a preset's name would go), and `project.json` by hand (hot reloaded). `get_theme`
and `zigame theme <dir> ls` print every style with the keys it changes. A glow changes no
widget's rectangle, so `zigame screen <dir> layout` measures a lit screen as it does an unlit
one; see the glow itself with `zigame screenshot`. `zigame check` warns about a widget that
names a style the theme lacks (it would silently take none) and fails a panel's or a style's
`image` that is not in the project.

**A style's states.** A style also says what changes while the pointer is over its widget, while the
widget has the keyboard's or the pad's focus, while it is held down, while it is chosen (a list's row, an
open tab, a ticked box), while what is typed in it is not right, while it cannot be used, and while something
is dragged that it `takes` or `refuses`:

```json
"row": {
  "fill": "none", "radius": 6, "padding": 6,
  "selected": { "fill": "#2f7dffff" },
  "hover":    { "fill": "#ffffff18" },
  "focus":    { "border": 2, "border_color": "accent" },
  "disabled": { "color": "muted" }
}
```

A state takes any key the style takes and changes only the keys it writes. When a widget is in several
at once the last of `selected`, `hover`, `focus`, `invalid`, `pressed`, `disabled`, `takes`, `refuses` has the last word. A style
that says nothing about `hover` or `focus` keeps the engine's own: a button's fill brightens under the
pointer, and the focus is a ring in the theme's `focus` colour.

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

### In more than one language

A game speaks one more language with one more file beside it, `strings.de.json`: the same keys,
each line in German. (One made with 1.0 speaks it only to who chose it: "A game made with 1.0".)

```json
{ "language.name": "Deutsch", "play": "Spielen", "paused": "Pause", "bought": "{item.name} für {item.price:,} Gold gekauft" }
```

- What stands between `strings.` and `.json` is the language's tag: `de`, `pt-BR`, `zh-Hans`.
  `strings.json` is the game's own language, English unless it says `"language.tag": "fr"`.
- A line the file lacks, or has empty, is said in the game's own language.
- `language.name` is what the language calls itself. The usual ones have a name without it.
- A line's values keep their names and may stand in another order, written in another way
  (`{price:.2}`); a rich line keeps its marks. Lines are whole sentences: put no line together from
  halves, since other languages order them otherwise. There are no plural forms: `Coins: {gold}`.
- Hebrew and Arabic lines are read from right to left where they stand; the screen's layout stays
  as it is.

**A player who has not chosen** reads the first language their machine asks for that the game
speaks, else the game's own. **To choose**, put a drop-down on the options screen:

```json
{ "Dropdown": { "items": "setting.languages", "bind": "setting.language" } }
```

The table `setting.languages` has a row for each language, `id` its tag and `name` what it calls
itself, so a `List` of them works as well. The choice is heard at once by every screen and `Label`
and kept with the player's other options. `{setting.language}` is the tag of the one in force and
`{setting.language.name}` its name.

Words of a table are translated by their key: let the row say `"about": "rope.about"` and the line
`{item.about:@}`. A script has `zigame.ui.words("bought", { name = "Rope" })`, `zigame.ui.language()`
and `zigame.ui.set_language("de")` (docs/SCRIPTING.md). The language is each player's own, in a match
too, so a script keeps the key in the game's variables and never the words.

```bash
zigame strings . set play "Spielen" --language de    # writes strings.de.json
zigame run . --language de                           # whatever the player chose
zigame screen . layout title --language long         # does it have the room?
```

**`long` is a made-up language**: the game's own lines, each longer by about as much as a translation
is (short ones by more). It shows what a screen has no room for before there is a translation.
`zigame screen . check` looks at every screen in every language and in `long`, and names the letters
the font of a line does not have ("Checking every screen").

`zigame check` names the lines a translation lacks, values and marks that differ, a file whose name is
no language's, and, once there is a second language, the words that are written in a screen where no
translation reaches them.

Headless commands, tests and the editor's preview ask no machine: they speak the game's own language
unless told another. A recording says which one it was made in (docs/TESTING.md).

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
zigame screen . layout shop --detail                 # every row of its lists in sight
zigame screen . layout shop --language long          # every line as long as a translation's
```

A list is one line about it and its first row in sight, since they are alike (`detail` for them
all):

```
Goods lists "data/gear.json": 500 rows, 480 after its filter, 12 to 31 in sight, 1 chosen, sorted by -price
```

A list a script fills while the game plays has no rows when nothing plays: its row is measured
once, as it is written. What is wrong in a row is one finding, for the row where it is worst.
What scrolls may hold more than fits it, and nothing in it is a finding for being out of sight.

The MCP tools are `get_screens`, `screen_layout`, `screen_check`, `show_screen`, `hide_screen`,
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

## Checking every screen

```bash
zigame screen . check                                # every screen, window and language
zigame screen . check shop --size 1280x720 --language de
```

`check` looks at each screen as a player meets it and says **what is wrong and what to write
instead**, in the screen file's own words and pixels:

```
5 screens at 800x600, 1920x1080, 3440x1440, 3840x2160 in en, de, long

ui/shop.json
  error    Buy: "Das hier jetzt kaufen" is 273 px wide and has 190 (in de, long)
           -> in its Button: "width_mode": "fit", or "size": [280, 60]
  warning  Weight in a row of Goods and 1 more: its words, #3a3f4a on #212534, have a contrast of 1.4, and 4.5 is the least that is easy to read
           -> in its Text: "color": "text"

failed: 1 error(s), 1 warning(s)
```

The same thing wrong in several windows and languages is one fault, told as it is where it is worst,
with where in brackets; nothing in brackets is everywhere. What one and the same change mends on
several widgets is told once, with how many more there are. What the engine makes out of one widget
(a `Setting`'s label, bar and value) is told as that widget, which is what the file has. An error makes
the command exit 1, a warning does not.

| rule | what it finds |
| --- | --- |
| `contained` | a widget past the edge of its panel or of the window (one that only takes some of the panel's `padding` is not told); a column or row with more in it than fits |
| `overlap` | words on words, or one thing to press on another |
| `clipped` | words with less room than they need |
| `letters` | letters the font does not have, which show as boxes |
| `pad` | what no direction leads to from where the screen begins, and what no direction leads back from |
| `dead_end` | a screen that takes the player's keys and offers no way out |
| `broken` | a screen that never comes up, because its file is not there or cannot be read |
| `hit_target` (warning) | something to press under 24 x 24 pixels on the screen. The title of a player's window and of a column that sorts are made that tall in every window |
| `contrast` (warning) | words that do not stand out from what is behind them: 4.5 to 1, 3 to 1 for large ones, and 2.5 to 1 on a `Bar`, which says the same by how full it is |

**The windows** are 800x600, 1920x1080, 3440x1440 and 3840x2160, and a phone held upright (390x844)
for a game whose theme has a `min_width`; `--size`, as often as you like, names others. **The
languages** are all the game has, and `long` ("In more than one language").

**The game runs while it is looked at**, in a session of its own, from its start and with nobody's
progress, so what scripts and tables fill is there. Each screen comes up in the first scene that lists
it. Every page of its tabs is turned to, every drop-down is opened, and from each thing to press each
direction is gone, with the hands that play. It saves nothing, and the game you have open does not
notice.

What it cannot see it says or leaves: a list whose table had no rows is a `note`; what comes up only
in the middle of a game (a `ShowWhen` on a number that is never reached) is not looked at; words right
over the game's own picture are named only when they would stand out neither from black nor from
white (give them an `outline`, or a panel behind them).

The agent's tool is `screen_check`, which answers what is wrong first and as much of it as fits
(`detail` for all).

## How it is drawn

The same three steps the HUD takes, with one more list:

1. the world renderer draws into a colour target and submits its own encoder;
2. the layout pass turns each shown screen into rectangles;
3. one dvui frame paints the screens and then the labels into a **second** encoder with
   `loadOp = Load`, and submits.

`gpu/hud_dvui.zig` owns both. What it draws is exactly what `screen_layout`, the lint and
(later) the editor's hit test see — there is no second idea of where a button is.

**A screen nobody touched is not laid out again** (`src/ui/kept.zig`): its rectangles are kept
until something it shows, its window, the theme or the pointer over it changes, and of a list only
the rows that changed are made again. Words that decide a size (a `fit` button, a chat's rows, `…`)
are measured from the font files themselves (`src/ui/font_metrics.zig`), to the same numbers in a
test with no window, on the desktop and in a browser.

### What is drawn over what

From the back to the front, in every host: the world; its labels, name tags and the HUD (docs/HUD.md); the
shown screens, the first one up at the back; the subtitles (docs/AUDIO.md → "Subtitles"), but under a
screen that pauses the game, since what was being said waits there with it; a scene's fade over all of
them. The player's change of colours (docs/CONTROLS.md → "Colours") goes over the finished picture.

How large it all is comes before that. A screen is laid out as if the window were smaller by the player's
`text.size`, as far as everything on it stays whole (`ui/enlarge.zig`), so what `screen_layout` and the lint
measure in a run where a player asked for larger words is what that player sees. What stands in something
that scrolls may grow past it, and of a list its row is judged as the file has it.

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
| `src/components/{ui_list,show_when}.zig`, `src/ui/list_layout.zig`, `src/ui/list_order.zig` | a list: the component, its rows as rectangles, which rows and in what order |
| `src/ui/{data,data_json,data_source}.zig`, `src/ops/ui_ops.zig` | the tables behind lists, from a script, a file or a component |
| `src/ui/{words,conditions,names}.zig` | a line with values in it, a line that asks something, and what a `{name}` means |
| `src/ui/{view,scroll,kept}.zig` | what a player is doing with a screen, how far a page is scrolled, the rectangles kept between frames |
| `src/components/text_field.zig`, `src/ui/{edit,field_shape,field_layout,typing,text_rules}.zig` | a text field: the component, its text with caret and undo, where its letters are, its rectangles, what keys and the pointer do, what may be typed |
| `src/ops/typing_ops.zig`, `src/runtime/typing_host.zig`, `web/zigame-typing.js` | from a system's keyboard to the field that is typed in: the session, the window, the page |
| `src/ops/keyboard_ops.zig`, `src/ui/keyboard.zig`, `src/ui/keyboard_screen.json` | the keyboard a pad types with: when it is up and what its keys do, its letters, its screen |
| `src/components/{slider,toggle,tabs,dropdown}.zig`, `src/ui/{values,options,value_layout,popup}.zig`, `src/ops/value_ops.zig` | the widgets that hold a value: the components, where a value is kept, what a drop-down has to choose, their pieces, the list that opens, writing it into the game |
| `src/ui/{bar_layout,arc,icon_layout}.zig` | round bars and cooldowns, the triangles they are drawn with, the picture on a button |
| `src/ui/{rich,rich_layout}.zig` | the marks in a rich text, and its words, pictures and links as rectangles |
| `src/components/model_view.zig`, `src/ui/model_layout.zig`, `src/gpu/{model_stage,model_views,solid_alpha}.zig`, `src/assets/posed_bounds.zig` | a 3D model: the component, what is to be seen of it, the little world it stands in, the pictures of them all, what cuts one out, how big somebody is in a pose |
| `src/components/tooltip.zig`, `src/ui/{tips,tip_input}.zig` | a tooltip: the component, what it is about and where it stands, when it comes and how it is kept |
| `src/components/context_menu.zig`, `src/ui/{menus,popup}.zig` | a right-click menu: the component, its lines and where it stands |
| `src/ops/question_ops.zig`, `src/ui/ask_screen.json` | a yes/no question: who asks, who is told, and the dialog |
| `src/ops/{story_screen,talk_ops,quest_ops}.zig`, `src/ui/{talk,quest}_screen.json`, `src/ui/enlarge.zig` | the two screens of a story: when they are up, what is on them, and how large |
| `src/components/{draggable,drop_slot}.zig`, `src/ui/{carry,carry_layout}.zig`, `src/ops/carry_ops.zig` | dragging: the components, what may go where and what that does to the tables, how it looks, and the hand between the screens |
| `src/components/window.zig`, `src/ui/{windows,window_layout,window_input,window_places,marks}.zig`, `src/ops/window_ops.zig` | a window a player arranges: the component, where it goes, its bar and corner as rectangles, how it is taken, where it was left as a file has it, the lines of its cross and lock, and the player's file |
| `src/ui/interact.zig`, `src/ops/hands_ops.zig` | what the pointer, the wheel, a pad and the keys do to a screen; whose press it is, a window's or the game's |
| `src/ui/walk.zig`, `src/ui/navigation.zig` | where the focus goes next: by how the screen is built, and by the middles of its widgets |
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

## A game made with 1.0

Three things here are otherwise in a game that was made with 1.0, until you turn them on, each by itself
("Behaviour" in docs/PROJECT_FORMAT.md): how its pictures, its theme's styles and its Hebrew and Arabic
words are drawn (`screens_draw_as_written`), a language nobody chose (`speak_translations`), and what a
button writes in a match in lockstep or rollback (`screens_leave_matches_alone`).

## Limits

Written down so nobody is surprised:

- a `SaveSlots` shows its newest eight saves at most;
- a table of a list holds 100,000 rows, a row 64 values, a text 4,096 bytes;
- a text field holds 16 KB, a `pattern` comes to 512 steps at most;
- `Tabs` have 16 tabs, a `Dropdown` 32 `options` in its file (a table of `items` has no limit);
- the marks of a rich text stand 24 deep in each other, and a row's `event` holds the first 31 bytes of
  a link (`{link}` and `ui_link` have all of it);
- 128 different 3D models are drawn on the screens at once, each of an entity and 63 things on it;
- six tooltips are kept on a screen, and they go when its file is edited;
- a menu has 24 lines, a row's `event` holds the first 31 bytes of a line's value (`{menu}` and `ui_menu`
  have all of it), and eight questions wait at most;
- **`quit_game` has no target** — it shares the screen field, which is ignored;
- **a screen's own reactions cannot read the game's components** except through a `Bar`
  source or a `{variable}`; anything more is a script (`zigame.ui.*`).
- **a screen's `emit_event` does not reach the game** — only the raising widget's own rows
  hear it; a script hears every press as `ui_click` ("A button that tells a script something").
- a theme holds 192 styles, a style's look in a state counting as one, names up to 23 bytes (`zigame check` says when one is left out; a game made with 1.0 has room for 12); a glow
  up to 64 px at 1080p; a HUD `Label` has no glow or style yet;
- when more than about 36 glows begin or change in one frame (a bag of 48 glowing slots that opens),
  the later ones stay without their light until their own look or size changes;
- **a glow is blurred again whenever its words change**: a line that changes every frame (a
  timer) pays for a blur every frame.

## Dynamic UI scripting, hover state, and lifecycle events

- `zigame.ui.set_text([screen,] widget, text)`, `get_text([screen,] widget)`, `set_visible([screen,] widget, bool)`, `set_image([screen,] widget, texture)`, `set_bar([screen,] widget, value [, max])`, and `set_focus([screen,] widget)` mutate and inspect live widgets on shown screens without requiring a separate game variable; on a text field `get_text` and `set_text` are what stands in it, and `set_focus` begins to type. `ui.focus` and `ui.get_text` are read-only safe and available in the console's read-only `eval` environment.
- `zigame.ui.set_items(table, rows)`, `items`, `item`, `item_count`, `find_item`, `add_item`, `update_item`, `remove_item` and `clear_items` keep the tables behind lists ("Lists"); `selected`, `selected_places`, `select` and `scroll_to` are for a list that is up (docs/SCRIPTING.md → "Lists").
- `zigame.ui.fade(alpha [, duration [, color]])` smoothly fades the full-screen transition curtain (`Session.scene_fade`).
- Showing or hiding a screen emits `"screen_shown"` and `"screen_hidden"` (`{ screen }`) to both the screen's own reaction rows (drained before removal on hide) and Lua `zigame.on` listeners.
- `Button` tracks runtime `hovered` state when the pointer is over it (tinting the button fill in layout without stealing keyboard/gamepad focus from a resting pointer), and `Image` widgets honor rounded `radius` corners.
