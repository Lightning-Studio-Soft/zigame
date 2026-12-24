# zigame — HUD text

> **The rest of the UI is [UI.md](UI.md)** — screens, panels, bars, buttons, the theme,
> the strings table and the navigation, all of it on this same route and drawn by this
> same dvui window. This file is the `Label` reference: one line of text, pinned to the
> screen or floating over an entity, that needs no screen file and no `Screens` list.

The screen-space text layer. Add a `Label` to an
entity, and its text is drawn over the game view — in the editor preview, in every
screenshot, and in the standalone window — with no code and no binding:

```lua
self:set("Label", { text = "Score: " .. score })
```

It is dvui that draws it. The engine has no font pass of its own: one dedicated
`dvui.Window` paints the labels over the frame the world renderer just produced, which
buys panels, bars, hot-reloaded fonts and the design system's faces for ~120 lines,
against a hand-written glyph atlas that would have been ASCII-only for three times the
code.

- `src/components/label.zig` — the component.
- `src/gpu/hud.zig` — layout: a world plus a target size becomes a list of `Item`s.
  Pure arithmetic, no GPU, no fonts, tested with no device.
- `src/gpu/hud_dvui.zig` — `HudOverlay`: the dvui window, the second render pass.
- Hosts: `src/editor/preview_scene.zig`, `src/gpu/headless.zig`,
  `src/runtime/standalone.zig`.

## The `Label` component

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `text` | string, ≤ 255 bytes | `""` | the line to draw; one label is one line |
| `size` | float, px at 1080p | `28` | text height, scaled by the target (below) |
| `color` | color RGBA 0…1 | white | the text colour |
| `anchor` | one of nine (below) | `top_left` | where on the screen it is pinned |
| `offset` | vec2, px at 1080p | `(0, 0)` | nudge from the anchor: +x right, +y down |
| `visible` | bool | `true` | off hides it and costs nothing to draw |
| `world` | bool | `false` | draw it over the entity in the WORLD instead of pinning it to the screen (below) |
| `world_offset` | vec3, metres | `(0, 1, 0)` | where a world label sits relative to the entity |
| `max_distance` | float, metres | `0` | hide a world label farther from the camera than this; 0 is never |
| `hide_offscreen` | bool | `false` | hide a world label whose point is outside the picture |
| `keep_inside` | bool | `false` | keep the whole line inside the picture (below) |
| `font` | a name | `sans` (empty) | `sans` or `mono` (the design system's two faces), or a **project font** from `project.json` `fonts` — docs/ASSETS.md |
| `weight` | `regular` / `bold` | `regular` | the face's weight (below) |
| `outline` | float, px at 1080p, 0…16 | `0` | outline thickness; 0 is none |
| `outline_color` | color RGBA 0…1 | black | the outline's colour |
| `shadow` | float, px at 1080p, 0…16 | `0` | shadow offset, down and to the right; 0 is none |
| `shadow_color` | color RGBA 0…1 | black at 60 % | the shadow's colour |

`Label` needs nothing else on the entity — no `Transform`, no camera. It is screen
space, not world space. An entity may hold one `Label`; several lines are several
entities (which is also how they get their own anchors).

`zigame schema <dir> Label` prints the authoritative field list.

### A world-space label is a name tag

With `world` on, the label is projected from the entity's own position (plus
`world_offset`) through the scene's camera instead of being pinned to a corner: it follows
what it names. `anchor` is then ignored — the tag sits centred **above** the point — and
`offset` still nudges it in screen pixels.

- **Held at the edge**: when its entity has walked off the side, the point the tag sits on
  is pulled back to the edge of the picture. The line is centred on that point, so the
  picture still cuts half of it. `keep_inside` moves the whole line in, with its outline and
  its shadow, on every side; it works on a label pinned to the screen too. With
  `hide_offscreen` the tag goes away once its entity is out of the picture.
- **Behind the camera is nothing at all**, not "far to the left": a point behind the eye
  projects to a mirrored position, which is the classic tag-on-the-wrong-side bug.

The maths is `src/ui/world_label.zig` (pure, no device); `gpu/hud.zig` calls it, and its
`corner` keeps a line inside. Only a `Label` sits over a thing in the world: a screen's
widgets are placed in the window ([UI.md](UI.md)).

### Weight, outline and shadow

A HUD line over a bright sky is unreadable in white and in black alike; an outline or a
shadow is what fixes it, and neither needs a background panel:

```json
"Label": { "text": "Coins: {coins}", "size": 36, "weight": "bold",
           "outline": 3, "outline_color": [0, 0, 0, 1],
           "shadow": 4, "shadow_color": [0, 0, 0, 0.6] }
```

- **The same painter as a screen's `Text`.** `hud_dvui.paintLine` draws the shadow, then
  the outline, then the text on top — for a `Label`, a `Text` and a `Button`'s words
  alike, so the two widgets cannot drift apart (docs/UI.md). The only difference is that a
  `Text`'s shadow takes its outline colour (a themed widget has one colour field for both)
  while a `Label` has a colour for each.
- **The outline is round, however thick.** It is the letters grown by a disc of the
  outline's width: round where a letter is round, as far out at a corner as along a side,
  and with no gap where a stroke is thinner than the outline. The line's letters are drawn
  white into a picture of their own, up to 48 times a few whole pixels apart, and the
  picture is grown by the passes left, each a few dozen whole-pixel copies of it
  (`gpu/text_outline.zig` says where each copy goes: an outline of 3 px or less is the
  letters' copies alone; 16 at 1080p on a 175 % display is 28 px, 21 copies of the
  letters and three passes). The picture is kept and drawn as one quad in the outline's
  colour under the letters until the words, the face or the width change. A `Text` is
  clipped to its box grown by what its style paints past the letters, so a long line
  still stops at its box and its outline is never cut there. Where no picture can be
  drawn the outline is the text stamped in eight directions; so is a line past the
  pictures one frame may make (dvui's wgpu backend places 255 a frame; outlines take
  at most 128), and it is grown on a later frame.
- **Pixels at 1080p, scaled like `size`** — and never rounded away: a stroke that is on is
  at least one pixel in a 640×360 preview (`ui/layout.strokePixels`, the rule `Text`
  follows too), and an outline of one pixel goes all the way round, corners included.
- **A world-space name tag gets the same style** (below): it is the same item, placed over
  its entity.
- **Bold** asks the font's family for its bold face: the design system's sans has one
  (Geist Bold) and its `mono` uses Geist Mono Medium (the heaviest embedded face, with no
  fallback warning); a project font registered with only a regular file draws regular.
- 0…16 is the range at 1080p; `set_component` and the scene loader refuse anything outside
  it by name (`Label.outline must be between 0 and 16`).

### The text may be a binding

`text` may name the game's variables: `"Coins: {coins} / {total}"` draws their
values and follows them as they change, with no script writing the line
(docs/PROJECT_FORMAT.md → "Variables"). What is authored, saved and edited in the
drawer is the line WITH its braces; the substituted line is runtime state and is
what the hosts draw, so nothing in the HUD path knows the difference.

No `Label` is drawn while a film has the camera (docs/STORY.md → "The picture").

`@key` works here too: a line that starts with `@` is looked up in the project's
`strings.json`, and the line it finds may itself hold `{name}` bindings (docs/UI.md → "The
strings table"). In a game that speaks several languages the label follows the player's, and
Hebrew and Arabic are drawn from right to left, about the same anchor (not in a game made with 1.0:
docs/UI.md → "A game made with 1.0").

`{action:jump}` is the button a player presses for that action, drawn in the line as it is on the
device in their hands: `"{action:jump} jumps"` (docs/CONTROLS.md → "Button prompts"). The outline, the
shadow and the colour of the text go round it as round a letter.

- `{{` is a literal `{`, and an unclosed `{` is left alone.
- A number prints without a decimal point when it is whole (`10`, not `10.0`), a
  word prints as itself, a flag as `true`/`false`.
- **A name no variable answers is drawn exactly as written** (`{coinz}`) and is a
  `zigame check` error: a HUD that quietly shows nothing is how a typo survives a
  playtest.
- The substitution runs once a frame, playing or not, so the editor's preview
  shows real numbers rather than braces. It costs one scan of the bytes for a
  label with no brace in it.

## Units: pixels at 1080p

`size` and `offset` are authored against a **1080-pixel-tall** frame and multiplied by
`target_height / 1080` when drawn, then the font size is rounded to a whole pixel. One
HUD therefore reads the same in a 640×360 editor preview, a 1280×720 game window and a
4K screenshot — the text keeps its share of the screen instead of shrinking to nothing
or swamping the frame.

The rounding matters: a fractional size would ask the font cache for a new face nearly
every frame, and each new size costs a one-off bake of about 7 ms. A label that scales
below 6 px is skipped rather than drawn as noise.

Widths are **not** scaled — a label is laid out at its measured width in the target's
pixels, so text never stretches.

**A player's own `text.size`** (docs/CONTROLS.md → "Larger words, less shaking, more time") makes
labels larger, up to 2 times, each as far as it stays in the picture. `offset` grows with the
letters, so lines pinned to one anchor keep their distance. A label does not look at what is
pinned to another anchor: leave a long line in the middle room for twice its size.

## Anchors

The anchor is two things at once: the point on the screen the label is pinned to, **and**
the point of the text box put on it. `top_right` therefore grows leftwards and
`bottom_right` upwards, so a corner label stays inside the frame however long it gets,
and `center` is centred on both axes.

```
top_left        top        top_right
left           center          right
bottom_left    bottom   bottom_right
```

`offset` is always in screen directions, whatever the anchor: `+x` right, `+y` down. A
top-left label is nudged inwards with `(24, 24)`, a bottom-right one with `(-24, -24)`.

## How the hosts draw it

All three do the same three things, in the same order, on every frame that produces a
picture:

1. the world renderer draws into a colour target and submits its own encoder;
2. `hud.collect` walks the world's `Label`s and lays them out for **that target's**
   size;
3. `HudOverlay.draw` opens a **second** encoder with `loadOp = Load` on the same view,
   runs one dvui frame of labels into it, and submits.

| Host | Target | Notes |
| --- | --- | --- |
| editor preview (`preview_scene.zig`) | the pane's offscreen texture | the picture the pane shows *and* the one `ops.screenshot` writes; the overlay bar's captions button toggles it |
| `ops.screenshot` headless (`gpu/headless.zig`) | a temporary target at the requested size | drawn **before** the readback, so the agent's own PNGs show the HUD; laid out for the requested size, not scaled from the preview's |
| `zigame run` (`runtime/standalone.zig`) | the frame: the swapchain, or the offscreen `RGBA8Unorm` frame the present pass copies into it (docs/RENDERING.md → "The swapchain") | between the world pass and present |

Nothing about the world renderer changes for any of this, and the HUD window never sees
an input event (`addAllEvents` is never called for it), so every key stays with the game
and with the editor's own dvui window.

## Hot reload and Play

A `Label` is plain component data, so everything that already works for components works
for it:

- editing `scenes/*.json` on disk reloads the label — text, size, colour, font;
- `set_component` from the MCP tools, the CLI (`zigame scene set <id> Label {...}`) and
  `self:set("Label", …)` in Lua all write the same bytes;
- **Stop restores it**: the world snapshot taken at Play includes the label, so a script
  that counted up to `Score: 57` is back at whatever the scene file says the moment you
  press Stop;
- changing `size` or `font` costs one font bake (~7 ms) the first frame the new
  combination appears, and nothing after that.

## Cost

One draw call per visible label, plus one render pass; an outline adds one quad, and a
shadow one draw. The outline's picture is made again only when its line's words, face or
width change: one pass that draws the letters up to 48 times, and one per growing pass
left (none for an outline of 3 px or less, three for a 28 px one). That costs about
0.1–0.16 ms of CPU in `ReleaseFast` each time, so **a line whose words change every
frame (a timer in hundredths) costs 0.1–0.16 ms every frame**: many such lines should go
without an outline (a shadow is one draw). A still or moving line pays only its quad.
Measured on a 1280×720 `zigame run` window with three labels, RTX 4080 SUPER: **0.105 ms of CPU per frame**
in `ReleaseFast`, 0.44 ms in `Debug`. `zigame run` reports it in its closing log line,
from `Summary.hud_ns` — collect, layout, text measurement, the dvui frame, the encoder
and the submit, all of it.

A scene with no visible `Label` does one iteration over an empty component store and no
GPU work at all: `HudOverlay.draw` returns before creating an encoder. The editor's
captions toggle skips even the collect.

The overlay costs about 3.6 MiB of binary, already paid: the editor and the runtime are
one executable and it already links dvui.

## Limits

Deliberate, and the price of that route:

- **one line per label** — no wrapping, no `\n`. Several lines are several entities; a
  paragraph is a screen's `Text` (docs/UI.md).
- **two weights** — regular and bold. No italic.
- **255 bytes** of UTF-8 per label. A translation or a script's line that is longer ends with the last
  whole letter there is room for.
- **no background or border** behind the text; an outline or a shadow is what makes it
  read over a bright scene, and a panel behind it is a screen (docs/UI.md).
- **one label per entity** — several tags over one thing are several entities.

Three of the original limits are gone, all of them the way this file predicted:

- **bold, outline and shadow** arrived with the fonts item — the painter a screen's
  `Text` already had, shared rather than written twice ("Weight, outline and shadow",
  above);
- **world-space text** arrived (`world`, above) — a projection step, not a
  font; `Label.max_distance` (> 0 culls distant tags) and `Label.hide_offscreen` (hides
  tags outside the viewport instead of clamping to edges) control world-tag visibility;
- **panels, bars and icons** arrived with it: "the dvui window that draws the text can
  host any widget, so those are additions to `hud_dvui.zig`, not a rewrite" is exactly
  what happened (`drawScreens`, docs/UI.md → "How it is drawn").

## Two facts about the implementation

These are the things that were expensive to learn, kept here so nobody pays twice.

**The dvui renderer is built for exactly one colour format.** Hand it a view of another
and wgpu panics — it is not a swapped-channels bug you notice in a screenshot. The
editor's preview target is `RGBA8Unorm` (`world_renderer.target_format`) while its
*swapchain* is whatever the surface gave (`BGRA8Unorm` on this machine), so the preview
HUD needs its **own** dvui renderer, not the editor's. `zigame run` builds its overlay for
`presenter.renderFormat()` — the world's `RGBA8Unorm` on either swapchain route, never the
swapchain's own format — and `drawFrame` checks `HudOverlay.targetFormat()` against the
frame before it draws (docs/RENDERING.md → "The swapchain").

**dvui's platform backend is chosen at compile time and is a single type**, so a second
`dvui.Window` cannot report a size of its own — it would inherit the OS window's, which
is the wrong size for a 640×360 preview target and does not exist at all in the headless
screenshot path. `HudOverlay` therefore owns a hidden 64×64 SDL window purely so dvui has
a backend for clocks, and then states the layout size itself right after `begin`:

```zig
win.natural_scale = 1.0;              // one dvui unit is one pixel of the target
win.rect_pixels = target_rect;        // what children are placed against
dvui.clipSet(target_rect);            // what becomes the wgpu scissor
```

All three are load-bearing. `natural_scale = 1` is what keeps a 175 % HiDPI editor from
drawing the HUD at 175 %; the clip must be the target **exactly**, because the hidden
window's 64×64 would erase all but the top-left corner and anything larger than the
attachment is an invalid scissor.
