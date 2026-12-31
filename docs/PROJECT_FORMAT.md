# zigame — Project format

The plain-file project format and the typed scene JSON generated from the
Component Registry. Code: `src/project/` (manifest, loader, validation, templates,
agent files), `src/scene/serialization.zig` (scene JSON), `src/schema/schema.zig` (JSON
Schema), `src/ecs/` (the registry and the runtime component access everything is built
on). Every rule below is enforced by a unit test in the matching `_tests.zig`.

## Layout

```
MyGame/
  project.json        manifest: name, engine version, default scene, agent settings
  scenes/main.json    entities + components (one file per scene; the manifest names the default). Several
                      may be loaded at once: a persistent start scene and levels under it ("Several scenes at once")
  prefabs/<name>.json PREFABS: a scene file with one root, used by any number of scenes as an
                      instance that stores only what differs — see "Prefabs"
  cues/<name>.cue.json CUES: what a moment looks and sounds like (a hit, a heal), played by name from a
                      reaction row or Lua, and told over the network in a few bytes — see "Cues"
  scripts/*.lua       behaviour scripts referenced by a `Script` component
  packages/<name>/    PACKAGES: Lua behaviours, prefabs and assets pulled by git URL and pinned by
                      content hash in project.json (`zigame add <url>`) — see "Packages"
  tools/*.lua         PROJECT TOOLS: `register_tool{...}` gives the agent a door of the project's own
                      (MCP `project_<name>`, `zigame tool`, `/tool`) — see "Project tools"
  ui/<name>.json      SCREENS: a title, a pause menu, a HUD, a game-over screen. Each is an
                      ordinary scene file with a `Screen` root, listed by the scene's `Screens`
                      component and shown by `show_screen` — see docs/UI.md
  timelines/<name>.timeline.json   TIME LINES: a scene played on a clock, with its cameras, moves, sounds
                      and lines — see docs/STORY.md
  talks/<name>.talk.json    CONVERSATIONS: lines, answers, conditions and what they change — docs/STORY.md
  quests/<name>.quest.json  QUESTS: their steps and what each waits for — docs/STORY.md
  strings.json        optional: key -> line, for a `Text`, `Label` or `Button` whose line is
                      `@key`. A project without one behaves as if the table were empty
  strings.<tag>.json  optional: the same keys in another language, `strings.de.json`
                      (docs/UI.md -> "In more than one language")
  subtitles.json      optional: the words of the project's sounds, who says them and in which colour,
                      for players who do not hear them — docs/AUDIO.md -> "Subtitles"
  assets/             meshes (glb/gltf), textures (png), sounds — referenced by project-relative path;
                      a kit keeps its own folder, `assets/<kit>/` (docs/ASSETS.md -> "Importing a kit")
                      `<model>.glb.body.json` beside a skinned model is its physics body (docs/PHYSICS.md ->
                      "A body from a skeleton"), `<model>.glb.poses.json` its named poses (docs/RENDERING.md ->
                      "Poses kept as a file"), `<model>.glb.clips.json` the clips it borrows from other models
                      ("Clips from another model"), `<file>.import.json` how a file is read (docs/ASSETS.md)
  art/tripo/<job>/    optional: one job made through Tripo on the person's own account: job.json,
                      the views it sent, the download and its clean-up (clean/<job>.glb, <job>.blend);
                      art/tripo/budget.json caps its credits ("Tripo jobs")
  credits.json        optional: where each file or kit folder under assets/ came from — source, author,
                      licence, attribution — docs/ASSETS.md -> "Credits and licences"
  CREDITS.md          generated from credits.json (never edit it; `zigame asset <dir> credit --refresh`);
                      a packaged game carries it beside its executable
  saves/<slot>.json   saved GAMES (`zigame.save.write`, `save_game`): the scene's variables and every
                      entity marked `Persist` — see "Saves". A packaged game writes these into the
                      per-user data directory instead, because a bundle must not change itself
  saves/progress.json the PLAYER's progress and options: levels completed with their best time and
                      score, each bus's volume, full screen, where they put the game's windows — see
                      "Levels and progression". Never a
                      slot; a packaged game keeps it in the per-user data directory too
  snapshots/*.json    the LIVE world saved mid-play (`zigame snapshot`), so a late level can be tested
                      without playing from the start — a scene file like any other, and committed
  tests/*.lua         the project's play tests (`zigame test`) — docs/TESTING.md
  tests/saves/*.json  optional: players' saved games the game must still open — see "Sample saves"
  src/root.zig        optional: NATIVE CODE — components and systems in Zig, built by the pinned
                      compiler into a library the registry takes like built-ins — see "Native code"
  prompts.json        optional: {"prompts": ["...", ...]} — the example prompts the editor's empty chat
                      offers as chips (a click fills the composer, never sends); every template ships
                      three — docs/TEMPLATES.md -> "Example prompts". `check` warns about one it cannot use
  .zigame/            engine cache, exported JSON Schema (.zigame/schema/), logs, screenshots — git-ignored
  .zigame/native/     native builds: the SDK copy (zigame.zig), the generated root, Zig's cache and one
                      <hash>/ folder per build of src/ and web/<hash>/ per browser link ("Native code")
  .zigame/aside/<id>/ files a rollback or a fork switch kept instead of deleting: `manifest.json`
                      + `files/<project-relative path>`; `zigame aside list|restore|delete` — docs/HISTORY.md
  .zigame/agent.json  the editor's agent session: {"session_id","provider","model"} (resumed on the next open)
  .zigame/chat.jsonl  what the editor's chat showed, one entry a line, put back on the next open (its pictures'
                      thumbnails in .zigame/chat/); `/clear` empties it
  .zigame/agent-system.md   the standing instructions the editor appends to the agent's system prompt (rewritten per spawn)
  .zigame/thumbs/     each checkpoint's picture, for the editor's History list (docs/HISTORY.md → "Pictures")
  .zigame/videos/     the videos of the editor's Record, and their stills (docs/EDITOR.md → "Record a video")
  .zigame/docs/       the engine's docs its agent needs (most of docs/*.md, the editor's guide too), which the guide, the recipes and the tools cite — "The agent guide"
  .claude/CLAUDE.md   the agent guide: a stamped block the engine generates, plus anything the person
  AGENTS.md           writes above or below it (the two files are the same block) — see "The agent guide"
  .mcp.json           {"mcpServers":{"zigame":{"type":"http","url":"http://127.0.0.1:<port>/mcp"}}} — the PROJECT's
                      port (4141 from `zigame new`), which the editor and `zigame mcp` bind first ("The MCP port")
  .gitignore          ".zigame/", "__pycache__/", "*.pyc" (Python helpers the agent writes in design/), and
                      "*.replay.perf.json" (a measurement of one computer: docs/PRIVACY.md)
  .github/workflows/zigame-publish.yml   optional: "Publish from GitHub" (`zigame publish-workflow`),
                      builds every platform on a pushed v* tag — docs/PACKAGING.md; never bundled
  .git/               `Project.create` runs `git init` + a first commit when git is installed; a project
                      made without it gets both from `zigame start-history` (docs/HISTORY.md → "A project
                      without a history")
```

`Project.open(allocator, dir)` reads the manifest and refreshes `.zigame/schema/` for the
built-in components; `Project.create(allocator, dir, template, name)` lays down a template,
the manifest with the given name, `.gitignore`, the agent files, the schema, then git.
`writeAgentFiles(port)` is called again by the editor (and `zigame mcp`) on every session
start, for the project's own port ("The MCP port"), so a guide from an older engine is brought up
to date and a launch with nothing to change rewrites the files byte for byte; `zigame agent-files`
and the `write_agent_files` tool do it on demand. Every one of them keeps a person's own
text around the guide ("The agent guide"), and in `.mcp.json` only `mcpServers.zigame` is
the engine's: a person's other servers and keys stay (the file was replaced whole on every
open until 2026-09-26). **`Project.writeFile` never writes through a symbolic link or a
junction** on the way from the root to the file (`throughLink`; `error.PathEscapesProject`):
`git clone` keeps links, and a project whose `.mcp.json` pointed at `~/.bashrc` had it
overwritten on open.

### The MCP port

`.mcp.json` is committed and names the MCP port (the guide files, `AGENTS.md` and
`.claude/CLAUDE.md`, name none since 2026-12-05: they point at `.mcp.json`, so a port that
moves never rewrites them; `agent_guide_tests.zig`), so the
port is the project's, not a running editor's (`mcp/project_port.zig`). The editor and
`zigame mcp` bind the port `.mcp.json` names (4141 when it names none; `--port` asks for
another) and write the agent files for it, so a launch with nothing to change leaves
`git status` clean and the next turn's checkpoint holds only the turn. When another program
holds that port:

- **the editor** listens on a free one and hands it to its own agent on the command line; the
  files keep naming the project's port, and the log says that a `claude` started in a terminal
  in the folder reaches that port, not this editor;
- **`zigame mcp`**, whose only client is that terminal `claude`, listens on a free one and
  writes it into `.mcp.json`.

Until 2026-12-05 the editor wrote its live port on every start and `zigame mcp` a random one,
so a second editor, or any `zigame mcp` run, changed three committed files and the next
turn's checkpoint carried them (finding F17 of the first-hour walk). Tests:
`mcp/project_port_tests.zig`. A guide from an older engine is still brought up to date on
launch; that change is the person's to commit, and it lands in "Your changes" before the next
turn (docs/HISTORY.md → "Your changes before a turn").

## project.json

```json
{
  "name": "My Game",
  "engine": "1.0.0",
  "default_scene": "scenes/main.json",
  "window": { "title": "My Game", "width": 1280, "height": 720, "fullscreen": false, "vsync": true },
  "agent": { "allow": ["mcp__zigame__spawn"] },
  "fonts": { "Pixel": "assets/fonts/Pixel.ttf" },
  "theme": { "accent": "#528df1ff", "radius": 8, "button_height": 56 },
  "physics": "3d",
  "gravity": [0, -9.81, 0],
  "collision": {
    "layers": ["default", "player", "enemy", "pickup"],
    "ignore": [["player", "pickup"], ["enemy", "enemy"]]
  },
  "audio": { "buses": { "music": 0.6, "ambience": 0.8 } },
  "net": { "tick_rate": 30 },
  "editor": {
    "snap": { "grid": 0.25, "angle_degrees": 45 },
    "cameras": [
      { "slot": 1, "name": "Overview", "position": [4.2, 3, 5.2], "yaw": 38.94, "pitch": -25.7, "projection": "perspective" }
    ],
    "tag_colors": { "enemy": "red", "loot": "#c0c0c0" }
  },
  "input": {
    "Horizontal": { "kind": "axis", "keys": ["D", "Right"], "negative_keys": ["A", "Left"],
                    "buttons": ["dpright"], "negative_buttons": ["dpleft"],
                    "axes": ["leftx"], "dead_zone": 0.15 },
    "jump":       { "keys": ["Space"], "buttons": ["south"] }
  }
}
```

A key this engine does not know is kept as it is — every settings edit re-encodes the
whole document around it — but **nothing in `project.json` may nest arrays and objects
more than 64 deep** (`util/json_depth.zig`): a deeper file is refused at open with that
sentence, because the re-encoding panicked at depth 257. The same
limit holds for an MCP request body, for a line of an agent CLI's stream and for the two sides
of a scene merge. A row of a trace nested deeper is left out of what `zigame events` prints.

`version`, `author` and `icon` are optional top-level project details. Defaults are
`0.0.0`, an empty author and no custom icon. Version strings have up to 64 UTF-8 bytes
and dotted numeric components (`1`, `1.2`, `1.2.3`), with optional prerelease/build
suffixes (`1.2.3-beta.1+build.2`); each numeric component fits in `u64`. Author text
is valid UTF-8 without control characters, up to 255 bytes. Icon paths are canonical
`assets/...png` paths, up to 256 bytes: no backslashes, empty segments, `.` or `..`.
An icon must be a square, non-interlaced 8-bit grayscale/RGB/RGBA PNG, 16-4096 pixels
per side and at most 32 MiB. Indexed PNGs are not supported yet.

`zigame metadata <dir> ls [--json]` and `zigame metadata <dir> set '<patch>'` share
`get_metadata_settings` / `set_metadata_settings` with **Settings → Project
details**. Patches accept only version/author/icon; omitted keys retain their values
and `null` resets a field. The complete candidate manifest and icon are validated
before atomic save. Unrelated/future fields survive; failed saves leave file and
in-memory values unchanged. Metadata can be saved during play/pause and takes effect
at the next launch/package. `zigame check` also reads the icon, so a missing or
damaged image is diagnosed even if its path was previously saved.

The rules are `project/metadata_settings.zig`, and get/setMetadataSettings is one op on
every door: the Settings page, the CLI, the MCP tools and the mailbox. Every icon is read
through `project/icon.zig`, the one bounded loader (square, 16–4096 px, at most 32 MiB)
that settings validation, the game host and packaging share — ⚠ never decode a project's
icon with an unbounded PNG decoder. The standalone host loads it at launch as the window's
icon. In the editor, Project details drafts its values and writes them on Apply. Packaging the icon is docs/PACKAGING.md.

`window` is optional and is shared by the standalone runner and packaged games.
The defaults are 1280×720, windowed, with VSync enabled; an empty or omitted title
uses the project name. Width and height are whole pixels from 1 to 65535. A title
must be valid UTF-8, contain no NUL, and fit in 255 bytes. Invalid settings refuse
the manifest instead of reaching the platform window API.

Edit these values in **Settings → Game window** and press **Apply**,
or use `zigame window <dir> ls` and `zigame window <dir> set '{"width":800,"height":600}'`.
The agent's matching tools are `get_window_settings` and `set_window_settings`
(`{"window":{"width":800,"height":600}}`). Writes merge only supplied fields;
`null` removes a field to restore its default. Unknown fields in a patch are
rejected, while existing unrelated and future manifest fields are preserved.
The candidate manifest is validated before it replaces the current file.
Changes take effect on the next game run; `run --size WxH` can override
the saved size for one run. With VSync off, the GPU uses immediate presentation
when supported, then mailbox, with FIFO as the platform fallback.

`physics` picks the engine (`"3d"`, the default, or `"2d"`); `gravity` is three
finite numbers in m/s², defaulting to `[0, -9.81, 0]`. Box2D uses X and Y.
`collision` is the layer matrix a `Collider.layer` names. The manifest validates
all three together, including unique layer names and declared ignored pairs
(docs/PHYSICS.md → "Collision layers").

Edit them in **Settings → Physics** and press **Apply**, or with
`zigame physics <dir> ls|set <json-object>`. The matching agent tools are
`get_physics_settings` and `set_physics_settings`; the latter takes a `settings`
object, for example `{"settings":{"mode":"2d","gravity":[0,-3,0]}}`.
The operation calls the engine choice `mode`; the file retains its `physics` key.
Patches merge objects, replace arrays, and remove fields set to `null` to restore
defaults. Unknown patch keys are rejected; unrelated existing fields survive.
Mode, gravity and the entire matrix are validated as one candidate. Apply
prepares a replacement simulation, saves the manifest, then swaps the stopped
preview to it. Applying while playing or paused is refused. A failed save keeps
the old file and simulation. Direct file edits take effect when the project opens.

Manifest settings writes stage a complete validated file beside `project.json`
before replacing it, preserving file permissions. `audio.buses` names the mix
buses and their starting gains. The manifest validates these too: at most eight
ordinary buses plus master, unique names of 1–15 UTF-8 bytes without NUL or outer
whitespace, and finite nonnegative gains whose product with master stays finite.

**Settings → Audio** with **Apply**, `zigame audio <dir> ls|set
<json-object>`, and `get_audio_settings` / `set_audio_settings` share the saved
configuration. The write tool takes `settings`, such as
`{"settings":{"buses":{"music":0.6,"ambience":0.8}}}`. Bus maps merge; `null`
resets a built-in gain or removes a custom bus. A null `buses` resets the complete
map. Apply prepares a replacement mixer, atomically saves, then replaces the stopped
preview mixer; active or paused play refuses changes. Failed validation or saves
preserve the file and mixer. Runtime `set_bus_volume` stays temporary. See
docs/AUDIO.md → "Buses". `zigame check` validates every `layer` and `bus` a scene names.

`rendering.post_process` supplies project-wide defaults for exposure, tone mapping,
bloom, grading, vignette, colour fringe, film grain, FXAA and the screen-space effects
(SSAO, TAA, motion blur, depth of field; docs/RENDERING.md → "Screen-space effects"). It is optional:

```json
"rendering": {
  "post_process": { "enabled": true, "exposure": 1.5, "tonemap": "aces", "fxaa": true }
}
```

`rendering.textures` beside it says how much graphics memory textures may take, in megabytes (2048
without it), and whether they are streamed to stay within it: `{"budget_mb": 4096, "streaming":
true}` (docs/ASSETS.md → "Streamed textures"). It changes nothing a script or a tick can read.

The highest-priority active camera's `PostProcess` component overrides the whole
fallback, including `enabled:false`. Without that component, the project defaults
apply to preview, screenshots and standalone rendering. No active camera also uses
the fallback. Missing/null `post_process` leaves global effects unset. `color_tint`
is three RGB numbers here. Other field names and defaults match `PostProcess`. The
Rendering page edits the fields it has a row for and keeps every other saved field;
Apply writes only what was changed on it.

`/settings` → **Rendering**, `zigame rendering <dir> ls|set <json-object>`, and
`get_rendering_settings` / `set_rendering_settings` share this configuration. The
write tool takes `settings`, for example
`{"settings":{"post_process":{"exposure":1.5}}}`. Patches merge recursively;
null resets a field, or removes the complete fallback when used for `post_process`.
Unknown existing fields are preserved; unknown patch fields are rejected. Values
must be finite and within the renderer's supported bounds. The complete candidate
is validated before atomic replacement, so errors preserve file bytes and live
defaults. Apply works during play/pause and does not replace the simulation. A hand
edit of the file counts at once too ("Hot reload", below). Packaged games retain the
same manifest defaults.

`rendering.air_quality` (`auto`, `low`, `medium`, `high`) is how fine the lit fog of
`Environment.air` is worked out, whatever the camera; missing or null is `auto`
(docs/RENDERING.md → "Air that light shines through"). `rendering.cloud_quality`, with the same
words, is how large and how closely the clouds are drawn (docs/RENDERING.md → "Clouds"), and
`rendering.weather_quality` how many drops and flakes fall (docs/RENDERING.md → "Rain, snow and sand").
All three are rows of `/settings` → **Rendering**, under "Air and weather".

The fallback carries the stylized stages too — `edges`, `edge_color` (three numbers),
`edge_thickness`, `pixelate`, `posterize`, `dither`, `halftone`, `halftone_size`, `painterly`,
`crt`, `crt_curvature`, `god_rays`, `god_rays_density`, in the component's ranges — so a level
whose camera has no `PostProcess` draws the project's art style. The LUT, speed lines and
impact frames stay a camera's.

`resolution` beside it sets how large the scene is drawn against the screen (docs/RENDERING.md →
"Render scale"), whatever the camera has; the HUD, the screens and the text stay at full size:

```json
"rendering": { "resolution": { "scale": 0.67, "min_scale": 0.5, "max_scale": 1 } }
```

`scale` is a share of the screen's side, 0.33 to 2: 0.5 draws a quarter of the pixels, 2 draws four
times as many and averages them. `min_scale` and `max_scale` are the limits of the player's own
choice (the `Setting` widget's `render_scale`) and of `frame_rate`: the frames a second a window
holds by drawing the scene smaller or larger (15 to 500, 0 for none). `upscaler` is how the picture
becomes the screen's size: `temporal` (the default) rebuilds it from the frames before it and smooths
edges, at a `scale` of 1 too, where only a flat 2D game is shown as it was drawn; `spatial` uses one
frame alone. `sharpness` (0 to 1, 0.5) is how crisp `temporal` finishes it. A missing or null block
draws at the screen's size, as before there was one. `/settings` → **Rendering** has all of them in
its first group, in percent.

### Art style

`art_style` names the look the whole game is drawn in (docs/RENDERING.md → "Art styles"):

```json
"art_style": { "style": "toon" }
```

One of `realistic`, `low_poly`, `toon`, `anime`, `comic`, `pixel`, `painterly`, `retro`;
absent (or `none`) is no style. `set_art_style` (`zigame style <dir> set <name>`, `/style`)
writes it with the style's post fields in `rendering.post_process` and restyles every scene,
prefab and material file in one `edit:` checkpoint; `spawn`, `instantiate` and a placed
import read it so what comes later wears the style. It is read leniently: a name this engine
does not draw is a `check` warning, never a project that will not open, and a hand edit changes
only what is made after it.

### Performance budget

`perf.budget_ms` is the **frame budget** the game is held to: the milliseconds one
frame may take — its tick plus the render the host billed to it — before the editor's perf
overlay draws its budget line red and a sustained breach becomes a warning card in the chat
(docs/TESTING.md → "The perf monitor"). Optional:

```json
"perf": { "budget_ms": 33.3, "memory_budget_mb": 1024, "effects_ms": 6, "download_budget_mb": 100 }
```

| Field | Meaning | Default | Accepted |
| --- | --- | --- | --- |
| `budget_ms` | one frame's budget, milliseconds | `16.6` (60 Hz) | 1 … 1000 |
| `memory_budget_mb` | the **memory budget**: megabytes the game may hold — GPU textures, meshes, the ECS, the Lua heap and decoded audio together | none (memory held to nothing) | 16 … 262144, or `null` |
| `effects_ms` | what the **effects** of one picture may take of the graphics card's time, milliseconds | a quarter of `budget_ms` | 0 … 1000 (0: no limit), or `null` |
| `download_budget_mb` | the **download budget**: megabytes the game's own files may take in a build | none (they are held to nothing) | 0.1 … 262144, or `null` |

The others only warn. `effects_ms` is kept: when a picture's effects would take longer, they are
drawn with fewer particles, the far, the small and the unimportant first (docs/EFFECTS.md →
"Budgets"). It changes nothing but the picture: the game plays the same.

The memory budget works like the frame one: the overlay's memory line goes red while the
game is over it, and 45 of the last 60 frames over raises ONE warning (latched until the
window recovers) that names the category holding the most (`memory went over the 1024.0 MB
budget on 45 of the last 60 frames (1212.0 MB, GPU textures 1100.0 MB)`).

**A bench holds a run to the frame, the memory and the download** (docs/TESTING.md → "Against the
project's budgets").

ONE number, not one per system: the display sets it (33.3 for a 30 Hz game, 8.3 for 120
Hz), and which system took the time is what the warning answers. The game makes 60 steps a
second at any budget: at 33.3 a picture owes two of them, and `zigame perf` and `bench` hold
both to it. `/settings` → **Performance** (all three), `zigame perf <dir> ls|set <json-object>`, the
agent's `get_perf_settings` / `set_perf_settings` (`{"settings":{"budget_ms":33.3}}`) and the
overlay's **30 Hz / 60 Hz / 120 Hz** buttons share one op (from the editor, one `edit:` checkpoint).
`null` resets it to the default; unknown keys are refused and unrelated ones survive; an
out-of-range value refuses the manifest (`zigame check` names the line). Allowed while playing — it
moves the line, not the game — and the live session takes it at once, and a hand edit of the file
too.

#### How big the download is

The download budget needs no run. `zigame check` (the `check` tool), and so every build, warns of a
game past it, with its three largest files and what to do first:

```
project.json: warning: The game's own files take 70 MB in a build, and the download budget is 50 MB. The largest: assets/boss.glb (34 MB), assets/theme.wav (24 MB) and assets/ground.png (12 MB). Nothing in the project names assets/boss.glb: `zigame asset <dir> rm assets/boss.glb` takes it out.
```

A file is called one that nothing names only when that is sure. After the where-used index
(docs/ASSETS.md → "Where-used"), every file of the project is searched for its name and its path, notes
and credits too (`project/mentions.zig`). When one of them has it, the warning says which one and how
large the file is, and tells you to delete nothing.

It counts every file a build carries (docs/PACKAGING.md → "What is copied, and what is not"), as large
as it is in the project, a texture too, however much of it `rendering.textures.budget_mb` lets into
memory. The engine's own part comes on top: about 3 MB in a browser, and 22 to 25 MB on Linux and
Windows once zipped. So do the detail levels and compressed textures that a build for a computer makes.

### Network

For a desktop player built with `-Dsteam=true`, the optional top-level
`steam` object names the App ID and runtime directory. See
[Optional Steam runtime](NETWORKING.md#optional-steam-runtime).

`net` is **how the game plays over the network**: lockstep's tick rate (docs/NETWORKING.md →
"The lockstep tick rate"), what a state-sync host tells each client (→ "Who is told") and how it judges
their players' blows (→ "Fair hits"). Each is optional:

```json
"net": { "tick_rate": 30 }
```

| Field | Meaning | Default | Accepted |
| --- | --- | --- | --- |
| `tick_rate` | lockstep ticks a second; the game still steps at 60 Hz, each tick's frames held for its steps | `60` | `60`, `30`, `20`, `15` |
| `relevance` | state sync: how far from a client's player a `Replicated` thing is told at all, metres, when its own `relevance` is 0 | `0` (everywhere) | `0` to `100000` |
| `sight` | state sync: everything is told only to a client whose player could see it, as if each had `Replicated.sight` | `false` | |
| `bytes_per_second` | state sync: the most one client is sent of what appears and what changes | `30000` | `3000` to `35000` |
| `fair_hits` | state sync: a player's shots and blades meet everybody where that player saw them (docs/NETWORKING.md → "Fair hits") | `false` | |
| `cover_ms` | with `fair_hits`: how long somebody has to be behind cover before a blow at where they were no longer reaches them | `200` | `0` to `1000` |
| `rewind_max_ms` | state sync: the furthest back the host looks for what a player saw | `500`; with `fair_hits` `700` | `0` to `1000` |

A `tick_rate` of 30 halves the frames and digests on the wire (Swarmfall runs at 30, as its crowd
steps); a lower rate adds up to a tick of input latency. Rollback and state sync step and send
every 60 Hz frame and ignore it. They are the GAME's: every peer must agree, so they live in the
game's files, and the game identity a packet carries hashes the manifest — two peers that disagree
never meet. Another value refuses the manifest (`zigame check` names the line). The doors are one
op pair like the other project settings: `/settings` → **Network**, `zigame network <dir> ls|set
<json-object>`, the `get_net_settings` / `set_net_settings` tools and `/get_net_settings` `/set_net_settings` in the
chat (`{"tick_rate": 30}`, null resets one); a set is refused while a match is live, since every
peer plays the settings it started with. `net_simulate` says the rate it ran at (`lockstep at
30 Hz`, `tick_rate` in `--json`).

### Publish

`publish` is **what `/publish` builds and where it goes** (docs/PACKAGING.md
→ "Publishing from the editor"). Optional; absent publishes this machine's own platform to
nowhere:

```json
"publish": {
  "targets": ["windows", "installer"],
  "itch": "someone/my-game",
  "channels": { "installer": "windows-setup" },
  "update_url": "https://example.com/my-game"
}
```

| Field | Meaning | Default | Accepted |
| --- | --- | --- | --- |
| `targets` | what one publish builds: `windows` (the game as one `.exe`), `installer` (the Inno Setup script beside it), `linux` (the `.tar.gz`), `macos` (the `.app`), `web` (the browser build zipped with `index.html` at its root, docs/PACKAGING.md → "Web") | this machine's own platform | a list of those five, each once |
| `itch` | the itch.io page the upload pushes to | none (nothing is uploaded) | `user/game`: letters, digits, `-`, `_` on each side of one `/` |
| `channels` | the itch.io channel per target (itch.io reads the platform from the name) | `windows`, `windows-installer`, `linux`, `mac`, `html5` | target name → letters, digits, `-`, `_`, `.` (≤ 64) |
| `update_url` | where the signed `latest.json` is served from; set, every build carries an updater | none (the game never touches the network) | `https://` only, ≤ 512 bytes |
| `keep_debug_symbols` | ship the launcher with its debug information (a Linux crash then names files and lines); every `zigame build`, single file, update and publish strips it otherwise (docs/PACKAGING.md → "Debug information") | `false` (stripped) | `true` or `false` |
| `include` | files and folders that a build takes along although it leaves what is called so behind (docs/PACKAGING.md → "What is copied, and what is not"): a `prod.env` that the game itself reads | none | paths in the project, with `/` |

No machine path lives here — not butler's, not a certificate's: the project is shared and
committed, and where a tool is on THIS machine is `PATH` and `ZIGAME_BUTLER`. The update
signing key is `.zigame/update-key.secret` (git-ignored; `zigame build <dir> --new-update-key`
makes it once).

`zigame publish <dir> ls|set <json-object>`, the agent's `get_publish_settings` /
`set_publish_settings` (`{"settings":{"itch":"someone/my-game"}}`) and the `/publish`
sheet's toggles and itch.io field share one op. Objects merge (one channel alone), lists
replace, `null` resets a field; unknown keys are refused and unrelated ones survive; a bad
value refuses the manifest (`zigame check` names the line). The sheet captions its edits
`Publish settings: …`, which no release's changelog lists. Allowed while playing.

`editor` holds the **project's own editor preferences** — what a person working on this
game would want the next person to get, as opposed to the person's own `editor.json`
(below, "Per-user files"): `snap`, the steps a gizmo drag snaps to while Ctrl is held,
`cameras`, the saved camera views, and `tag_colors`, the colour each tag's chip is drawn in
in the scene tree. `snap`:

| Field | Meaning | Default | Accepted |
| --- | --- | --- | --- |
| `grid` | translation grid, metres | `0.5` | above 0, at most 1000 |
| `angle_degrees` | rotation step, degrees | `15` | above 0, at most 180 |
| `scale_step` | scale step, a multiplier (0.1 is ×1.0, ×1.1, ×1.2 …) | `0.1` | above 0, at most 10 |

**Read leniently, written strictly.** `Manifest.editor` is kept as raw JSON rather than a
typed struct, so a hand-edited block the engine cannot use never stops the project opening;
a missing, mistyped, zero, negative or out-of-range step reads as that field's default and
the other two still count (`project/editor_settings.zig` → `snapOf`). Every write is
checked first: **Settings → Snapping** with **Apply**, `zigame snap
<dir> ls|set <json-object>` and the agent's `get_snap_settings` / `set_snap_settings`
(`{"settings":{"grid":0.25}}`) share one op. A patch names only the three fields; `null`
removes a field so its default applies again (the sheet writes a field put back to its
default as `null`, so the file lists only what the project changed). Unknown keys in the
patch are refused; other keys already in `editor` survive. Allowed while playing — nothing
in the world changes. The editor's gizmo reads the LIVE manifest every frame, so a step
saved through the running editor's session (its sheet, its MCP server) is the next drag's
step, and so is one from a hand edit or a `zigame snap` in another process ("Hot reload", below).

`editor.cameras` is the list `Ctrl+1…9` recalls and `Ctrl+Shift+1…9` and the `/camera`
sheet write, one entry per slot, in slot order:

| Field | Meaning | Accepted |
| --- | --- | --- |
| `slot` | the digit that recalls it | 1 … 9, one entry each |
| `name` | what `--camera`, the sheet and the agent call it | 1–48 bytes of UTF-8, no control characters or outer spaces, not only digits, not `game` or `editor`, unique (any case) |
| `position` | where the camera stands, metres | three finite numbers, each within ±1,000,000 |
| `yaw` | degrees about +Y; 0 looks down −Z, 90 down −X | written in (−180, 180] |
| `pitch` | degrees above the horizon | −90 (straight down) … 90 |
| `projection` | `perspective` or `orthographic` | |
| `ortho_size` | half-height of an orthographic view, metres (written only for one) | 0.25 … 5000 |

Views are **project-wide, not per scene**, and store the editor camera's own state
(position, yaw, pitch) rather than a look-at point, because a top-down view has no "up" a
look-at point can carry. The same lenient read / strict write rule as `snap`: an entry the
engine cannot use is skipped (the first entry of a slot wins) and never stops the project
opening, while every write is checked whole. `zigame camera <dir> ls [--json] | set
<json-object> | rm <slot|name>` and the agent's `list_camera_bookmarks`,
`set_camera_bookmark` and `delete_camera_bookmark` share the ops; a `set` on an existing
slot changes only the fields given (`{"slot":2,"name":"Tower"}` renames), a new slot needs
a `position`, and `look_at` (a point) may stand in for `yaw` and `pitch`. Removing the last
view removes the key. `zigame screenshot <dir> --camera <name|slot>` (and the `screenshot`
tool's `camera`) renders from a saved view; `game` and `editor` keep their meaning.

`editor.tag_colors` maps a **tag** (a `Tag.value`, 1–31 bytes, matched exactly) to the
colour its chip is drawn in, in the scene tree: a
palette name — `red`, `orange`, `yellow`, `green`, `teal`, `blue`, `purple`, `pink` — or a
`#rrggbb` hex, written normalised (lower case). **The colour belongs to the tag NAME,
project-wide, not to an entity**: a tag is the word the game groups things by, so "enemy is
red" is one statement about the word — every entity tagged `enemy`, in every scene, now and
later, is red, recolouring is one edit, and no scene file or save carries an editor
preference. A tag with no entry is still coloured: a palette swatch picked by a stable hash of
the lower-cased word (`project/tag_colors.zig` → `automatic`), so only what somebody chose is
in the file. The same rule as `snap`: an entry the engine cannot use (`"coin": "chartreuse"`)
reads as that tag's automatic colour and never stops the project opening, and `zigame check`
**warns** about it by name; every write is checked whole. The tree's colour strip (one
`edit:` checkpoint per pick), `zigame tags <dir> ls [--json] | set <tag> <color|auto>` and
the agent's `list_tag_colors` / `set_tag_color` (`{"tag":"enemy","color":"red"}`; `null` or
`"auto"` removes the entry, and removing the last removes `tag_colors`) share the ops. The
editor only: the game never draws a tag's colour. Allowed while playing.

`theme` is the **UI theme** — the colours, corner radius, text sizes and safe area every
widget reads (docs/UI.md → "Theme"); it is read straight from the file by `src/ui/theme.zig`
and a project without it gets the `clean` preset. `zigame theme <dir>
ls|set <preset>` and the `get_theme` / `set_theme` ops are its doors.

`input` is the **input map** — named actions and what presses them (its own
section below). It is read straight from the file by the
layer that owns it (`runtime/action_map.zig`), and `zigame check` validates
every binding against the vocabulary the hosts actually report.

`packages` is the list of packages the project uses — name, url, the commit and the
content hash each is pinned to. It is written by `zigame add` / `zigame packages` and the
package tools, never by hand; the section "Packages" below is its reference.

`agent` is optional (tool-permission rules the editor seeds into the hosted agent's
always-allow list). `fonts` is optional too: a name a `Label.font` may use, mapped
to the TTF/OTF behind it (`sans` and `mono` are the engine's own faces and may not be
redefined — docs/ASSETS.md → "Fonts"); `zigame asset add <font>` writes the entry, and
`Project.setFont` edits the file as JSON so nothing else in it is disturbed. Unknown keys
are ignored on read so older engines keep opening newer projects. Parsed with `std.json`
into `project.Manifest` (`manifest.zig`).

## Scene JSON

```json
{
  "zigame_scene": 1,
  "entities": [
    {
      "id": 3,
      "name": "Ball",
      "parent": null,
      "components": {
        "Transform": {
          "position": [0, 1, 0],
          "rotation": [0, 0, 0, 1],
          "scale": [1, 1, 1]
        },
        "MeshRenderer": {
          "mesh": "sphere",
          "material": "",
          "visible": true,
          "cast_shadows": true,
          "receive_shadows": true
        },
        "Spinner": {
          "axis": [0, 1, 0],
          "degrees_per_second": 90,
          "enabled": true
        }
      }
    }
  ]
}
```

Rules:

- `zigame_scene` is the format version (`1`). A `$schema` key is tolerated at the top level
  (point it at `.zigame/schema/scene.schema.json` for editor tooling); any other unknown key
  is an error.
- `id` is required, a non-negative integer **at most 1048575** (`serialization.max_entity_id`),
  unique in the file, and **stable across save and load**: the loader creates the entity with
  exactly that id, so tools and scripts can refer to entities by id and diffs stay small. New
  entities spawned afterwards never reuse a loaded id. The bound exists because ids are dense
  in memory — creating entity N reserves every id below it — so an unbounded id let a 40-byte
  file ask for 16 GiB; the same bound applies to a prefab instance's `ids` and to a save's
  entities (found by the fuzz harness, docs/TESTING.md → "Fuzzing").
- `name` is a string (at most 63 bytes) or `null`/omitted. `parent` is another entity's `id`
  or `null`; every parent must be in the file, cycles are rejected, and a parent holds at
  most 16 children.
- `components` maps registered component names to objects of fields. Omitted fields keep
  the component's defaults; unknown component or field names are errors; values are
  validated against the descriptor (type, `min`/`max`, string capacity, enum variants) and
  a component with any bad field is not applied at all. A number for a 32-bit float field
  or vector lane must fit a 32-bit float (`1e39` is refused, not turned into infinity), an
  integer field refuses anything past 64 bits, and a number too large for JSON's integers
  (`9223372036854775808`) is read as the float it spells.
- **What is saved loads again, byte for byte.** Negative zero is written as `0`, and a string
  field or a name holding bytes that are not UTF-8 (a script's `string.char(255)`, a name cut
  inside a character at 63 bytes) is written with each such byte as `?`, so it is still a
  JSON string that fits its field. `zig build fuzz`'s property tests hold every format to
  this (docs/TESTING.md → "Fuzzing").
- Saving writes entities in ascending id order, components in registry order, fields in
  descriptor order, pretty-printed with two-space indent and compact vectors, so a second
  save of a loaded file is byte-identical and git diffs are readable.
- **Fields at their defaults.** A field added to a component after 1.0.0 is written only when
  it differs from its default (its descriptor's `omit_default`, beside `since`, the release that
  added it, which the state digest reads: docs/TESTING.md), so a scene, screen or prefab
  an older engine wrote opens and saves byte-for-byte as it was: the editor never commits a
  change the person did not make. Those fields are `Script.runs_while_paused`, the `style`
  and glow fields of `Text`, `Button` and `Panel`, a `Panel`'s `image` and `image_slice`,
  `crouch` and `crouch_height` of `CharacterBody`, `crouch_action` and `crouch_speed` of
  `PlayerController`, `variant` and `receive_decals` of `MeshRenderer`, `lit`, `only_parent` and `fade_distance`
  of `Decal`, `Material`'s occlusion map, surface layers, depth and layout (`occlusion_texture`,
  `ior` to `diffuse_transmission_color`, `depth` to `mapping`), and `layout`, `max_lean_deg` and the `wheels` rows
  of `Vehicle` (a row table marked the same way is left out while it has no rows); every field
  1.0.0 had is always written. A save, `get_entity` and the network write every field. `src/scene/fixtures/format-1.0.0.json` (every component at its defaults, as 1.0.0
  wrote it) must round-trip byte for byte.
- `children` (on an entity) and `roots` (at the top level) are optional id lists that give
  the scene tree's **sibling order** when it is not the default — next section.

### A file this zigame cannot read

A scene with a component, a field or a format version this engine does not have is not
loaded: the log names the first thing it cannot read, and the file stays as it is. **No save
replaces it** (`src/ops/scene_guard.zig`): not `save_scene`, a checkpoint, `Ctrl+S` or a
`zigame scene` command.

- **`save_scene` is refused** while the file at that path does not load, and after a failed
  load until the scene has been loaded: what is open then did not come from that file. Fix
  the file, go back to a checkpoint, or save under another name.
- **`checkpoint` goes on** and commits the file as it is on disk, with a warning.
- **Repaired on disk**, a start scene that did not load opens by itself (`Hot reload`).
- **`zigame run`, `scene`, `screenshot`, `capture`, `vars`, `environment`, `serve` and
  `net host|join`** exit 1 instead of working on an empty world. A packaged game tells its
  player (docs/PACKAGING.md → "When a game cannot start").

The same holds for the other files zigame writes from memory: `set_string` and
`strings.json`, `apply_prefab` and its prefab, an import's settings, and a planet's or a
terrain's edit log are refused while the file on disk does not load.

A project whose `"engine"` is later than this zigame says so when it opens ("made with
zigame 1.4.0, and this is zigame 1.0.0: update zigame…"). What this version can read still
opens and saves, and the project keeps its `"engine"`.

### The engine version

`project.json` → `"engine"` is the version of zigame the project runs on: the one that made it,
until you write another. A newer zigame starts that version and passes the command on, so an old
game goes on looking and playing as it was made:

| The project names | What a newer zigame does |
| --- | --- |
| an older version that is on this computer | checks it and starts it with the same command line; its answer, its streams and its exit code are the command's |
| an older version that is not here | opens nothing and downloads nothing; a command ends with exit 1 and the line that fetches it |
| an older version that doesn't have the command, or a flag of it | doesn't pass it on: exit 1, the version the command came with, and the two ways to use it (move the project, or `--this-engine`) |
| this version, a newer one, or none | opens it here |
| a version nobody released, or one with no program for this computer | opens it here, and says so |

A development build (one built without `-Drelease=true`) opens every project itself, and says so.

- **This one time:** `--this-engine` on any command, or `ZIGAME_THIS_ENGINE=1`, opens the project
  in the zigame you started. Nothing is remembered: the next command follows `project.json` again.
- **Never by itself:** nothing changes `"engine"` for you, no version is downloaded without your
  word, and a fix on the same line (1.0.3 for 1.0.2) is named and not taken. To use one, write its
  version in `project.json`. The one exception is 1.0.0 on Linux and on a Mac, whose program doesn't
  start on every one of them: its projects run on 1.0.1 there (docs/PACKAGING.md → "Engines kept side
  by side").
- **A `project.json` without `"engine"`** counts as made with the zigame that opens it, so the game
  behaves as in that version. `zigame check` says so. If an older zigame made it, write its version.
- **Moving to a newer version:** `zigame upgrade <dir>` (the editor's `/upgrade`) tries it on a copy
  first, on both versions, and sets `"engine"` only when you take it, as one checkpoint that Undo
  reverts (docs/PACKAGING.md → "Upgrading a project").
- What is said about versions goes to stderr, so a script reads only the command's own answer.
- The commands about zigame itself (`new`, `docs`, `update`, `runtimes`, `engine`, `trust`,
  `signing`, `turbo`) are always the zigame you started, and so are `upgrade`, which plays the
  project on both versions, `behaviour` and `saves`, which ask about this version, and
  `start-history`, so that an older project can begin the history an upgrade needs.

Where the versions are kept, and how one is checked: docs/PACKAGING.md → "Engines kept side by
side".

### Every file's number

Every kind of project file zigame writes has a number. It is 1, and one more each time what the
file says changes so that an older reader would get it wrong. A field that is only added doesn't
count: a reader that doesn't know it leaves it out, and a file without it gets its default.

- **An older file opens.** Its reader takes it through each change since, in memory, and leaves
  the file alone. So a player's save, a package and a project nobody upgraded all work.
- **`zigame upgrade` writes the project's own files anew**, by the same steps. A byte that no step
  changes stays as you wrote it: spacing, order, blank lines.
- **A newer file is refused in words**, with its number and the one this zigame reads up to, and
  is left as it is ("A file this zigame cannot read"). Whatever would write in its place looks at
  the number of the file that is there first (`src/project/newer_file.zig`): a save slot, a
  player's progress, a snapshot, a baseline, a recording, every file of the project. It writes
  nothing, and says why. `zigame check` names each such file.

Nothing 1.0.0 wrote has changed since. A recording of a person's play is a 2 since 1.1.0: it holds the
game's actions beside the keys, which 1.0.0 would pass over (docs/TESTING.md → "Replays"). Every other
file is a 1 today. 1.0.0 gave some kinds a number and others none. A file with none is a 1, and those
kinds say theirs from 2 on.

| Kind of file | Its number's key |
| --- | --- |
| scene, prefab, screen | `zigame_scene` |
| saved game, player's progress | `zigame_save`, `zigame_progress` |
| snapshot, replay (its first line) | `zigame_snapshot`, `zigame_replay` |
| Tripo job | `zigame_tripo_job` |
| bench baseline, tile set, terrain edits | `zigame_bench_baseline`, `version`, `version`; may be left out |
| `project.json`, `strings.json` (and `strings.<tag>.json`), `prompts.json`, `credits.json`, a package's `package.json` | `zigame_project`, `zigame_strings`, `zigame_prompts`, `zigame_credits`, `zigame_package`; from 2 on |
| material, effect, state machine, a fighter's moves, generator graph, sound recipe | `zigame_material`, `zigame_effect`, `zigame_states`, `zigame_moves`, `zigame_generator`, `zigame_recipe`; from 2 on |
| `*.import.json`, art export, Tripo budget | `zigame_import`, `zigame_export`, `zigame_tripo_budget`; from 2 on |

What zigame makes again by itself (`.zigame/`) and what it keeps for you outside a project, such as
the folders you trust and your permission rules, isn't in this table.

**To change what a file says** (in zigame's own code), add a step to `formats.steps`
(`src/project/formats.zig`): the format, the version that brings it, one line for the upgrade's
report, and a function that makes an older parsed file into a newer one (`null` when the newer file
only says more: then no older one is written anew). The number follows from the steps, so it can't go
up without the way there. A step is never deleted. A file each kind
wrote with 1.0.0 is kept in `tests/museum/` and has to open for good.

### When a name changes

A component, a field, a row table, a word, a key of `project.json`, a function of the script API,
a tool, its argument, a command or a flag that gets another name **keeps the old one**. Files,
scripts, commands and agents that say it go on working, and zigame writes the new one.

- **It is said once**, where the old name came in: the log, with the script's line; a command's
  stderr; the answer of a tool.
- **`zigame check` lists every use** in the project, with its line and today's name.
- **`zigame upgrade` rewrites them.** In a scene, a prefab, a screen, a one-component file and
  `project.json` it changes the name's own bytes and nothing else. A list of names that would be
  longer than its field holds stays as it is, and `zigame check` says so. A script is read by a parser
  and never searched, so the same word in a comment, a string or a table of the game's own stays.
  Where it can't be sure (`thing:get("Clasp")` may be the game's own inventory, and `defaults` may
  stand for the component in `(hand:get("Clasp") or defaults).range`), it leaves the line and lists
  it for you. It does the same with a comparison with an old word there, since the engine answers
  today's. A script that isn't Lua and a file over 64 MB are listed as not looked at.
- **A copy that a script makes with `pairs`** of a component's table has today's field names alone: an
  old one read from it gives nil, and nothing lists that. Nor does anything list a text that a script
  builds from a word, such as `"models/" .. hand.shape .. ".glb"`: it has today's word in it.
- **A permission rule** in `.claude/settings.json` that names a tool is rewritten too, since a rule
  is matched against today's names and an old one would allow or refuse nothing. In
  `.claude/settings.local.json` it is listed and stays: no checkpoint has that file, so Undo could
  not bring it back. A tool in `.codex/`, `.gemini/` or `.agents/` is listed too, and yours to change.
  So is a command in a shell script or a workflow, which still works.
- **A package's files** are its author's and are never rewritten; they go on working.

A file that says both names means the new one, and of two old names of one thing the newer counts. Only
a callback goes the other way: a script that has the old name was written before the new one was the
engine's, so it is a function of the script's own. No name of 1.0.0 has changed so far.

**To rename something** (in zigame's own code), say the old name beside the new one, with the
version that changes it:

| What | Where, and how |
| --- | --- |
| a component, a field, a row table | its `meta`, `FieldDescriptor` or `RowsDescriptor`: `.was = &.{.{ .name = "range", .since = "1.2.0" }}` |
| a word of an enum field | in the enum: `pub const was = [_]old_name.OldWord{.{ .word = "fast", .now = "quick", .since = "1.2.0" }}` |
| a key of `project.json` | in the struct that holds it: `pub const was = [_]old_keys.Was{…}` (`src/project/old_keys.zig`) |
| a tool, an argument, its word | the tool's row: `.was`, `.old_arguments`, `.old_words` (`src/ops/api/tool_table.zig`) |
| a command, a flag, a flag's word | its row in `args.usage_lines`: `.old_commands`, `.old_flags` (`src/cli/old_commands.zig`) |
| a function, a method or a callback of the script API | a row of `old_lua_names.names` (`src/scripting/old_lua_names.zig`) |

A renamed field keeps its type, its default and its meaning. Anything more is a step of the
format, or a switch: the next section.

### Behaviour

When a newer zigame does something else with the same game, a game finished before that goes on as
it was until somebody turns the change on. Every such change has a name, and `project.json` says
whose behaviour the project has:

```json
"engine": "1.1.0",
"behaviour": { "as": "1.0.0", "strict_save_keys": true }
```

- **No `behaviour`** is the behaviour of the project's `engine`, so a new project has the newest.
- **`as`** is another version's. `zigame upgrade` writes the one it moved the project from, when
  something changed between the two; its report lists each change with what it did and what it does.
- **A change's own name** turns that one on or off, whatever the version says.

In the editor each change has a switch in **Settings → Project details**, under "Kept from an older
zigame". Only a game that keeps something has them. On the command line:

```bash
zigame behaviour <dir>                        # each change: on or off, and what both ways do
zigame behaviour <dir> on strict_save_keys    # turn one on; `off` turns it back, `all` is all of them
```

Turning one is one `edit:` checkpoint, so Undo turns it back, and it is refused while the game plays.
The tools are `get_behaviour` and `set_behaviour`, which asks the person. `zigame check` names what
it can't use in the block: a name nobody has, a version that is none. The project opens without it.

| Change | On | Off |
| --- | --- | --- |
| `strict_save_keys` (1.1.0) | loading a save puts a saved entity back onto the scene's only when both have the same `Persist` key, or both have none | a saved entity with no key goes onto whatever `Persist` entity has its id in the scene, and one with a key onto one without |
| `keep_new_variables` (1.1.0) | loading a save from before the game had a variable gives that variable the value the scene starts with | loading a save takes away every variable the save doesn't know, so a script that asks for one the game has gained since finds none |
| `online_menus` (1.1.0) | while a match the game opened doesn't run (it joins, waits for players, was refused or is over), the world waits, the screens answer, and the scripts that run while paused go on | once the game opens a match, nothing in it runs or answers until the match starts, and never again if the join is refused or the match ends |
| `host_runs_every_scene` (1.1.0) | in a state-sync match, the scripts, spawners and other behaviours of what has no `Replicated` run at the host alone, in a scene loaded or added later as in the first | they run at the host alone in the first scene, and on every machine in one loaded or added later, so a spawner there makes its things once for each player |
| `clients_act_at_once` (1.1.0) | in a state-sync match, a player sees what their `Shooter`, a `Switch` and a `Collectible` do on their own screen in the tick they use them, and the host confirms it or takes it back; what `Replicated` sends a part of, a health bar say, has the scene's values in the rest; a `Mover`, `Hitbox` or `Spawner` whose settings are sent runs at the host alone | a player who is not the host sees a `Switch` turn and a `Collectible` go a round trip after they used them, and their `Shooter` fires shots of its own on their screen beside the host's; what `Replicated` sends a part of has the component's defaults in the rest; a `Mover`, `Hitbox` or `Spawner` whose settings are sent runs on their machine too |
| `hear_script_variables` (1.1.0) | a game variable that a script changes is heard on the next frame by the reactions that wait for a variable, and `zigame.on("variable")` hears every change | a reaction that waits for a variable hears only what a reaction or a pickup writes, never a script, and `zigame.on("variable")` hears nothing |
| `slow_motion_in_window` (1.1.0) | `zigame.time.set_scale` changes how fast the game runs in its own window too (`zigame run`, a packaged game) | `zigame.time.set_scale` changes how fast the game runs in the editor and the browser, and does nothing in the game's own window |
| `day_events` (1.1.0) | under an atmosphere sky the events dawn and dusk are sent when the sun rises and sets, for zigame.on and for reactions on the entity with the Environment | nothing is said when the sun rises or sets, so only a script's own dawn and dusk are heard |
| `scenes_follow_origin` (1.1.0) | a scene loaded on top after a `FloatingOrigin` has moved stands where its file says | a scene loaded on top after a `FloatingOrigin` has moved stands as far from where its file says as the origin has moved, so the game has to move it back itself |
| `saves_follow_origin` (1.1.0) | a game saved after a `FloatingOrigin` has moved comes back where it was saved | a game saved after a `FloatingOrigin` has moved comes back as far from where it was saved as the origin has moved between the save and the load |
| `even_mouse_look` (1.1.0) | the same movement of the mouse turns the view as far on every screen | the faster the screen, the less a movement of the mouse turns the view: 2.4 times less at 144 Hz than at 60, and twice as far at 30 pictures a second |
| `sky_follows_origin` (1.1.0) | under an atmosphere sky the air is as high over flat land after a `FloatingOrigin` has moved up or down as before | under an atmosphere sky the air starts at y = 0 wherever a `FloatingOrigin` has moved, so the sky and its light change at once when the origin goes up or down |
| `spin_follows_origin` (1.1.0) | a body that spins goes on spinning when a `FloatingOrigin` moves | a body stops spinning each time a `FloatingOrigin` moves, and keeps only its speed |
| `ground_made_anew` (1.1.0) | a `Planet` or `TerrainVolume` whose seed, size or graph changes while the game plays is another ground at once, to see and to stand on | a `Planet` or `TerrainVolume` whose seed, size or graph changes while the game plays mostly goes on looking and holding things up as before, though `zigame.planet` answers for the new ground |
| `screens_draw_as_written` (1.1.0) | pictures and right-to-left words on the screens are drawn as they are written: the six things below | they are drawn as zigame 1.0 drew them |
| `speak_translations` (1.1.0) | a player who has chosen no language reads the one their computer asks for, when the game has a `strings.<tag>.json` for it | such a file is read only once the player chooses that language |
| `screens_leave_matches_alone` (1.1.0) | in a match in lockstep or rollback a button's reactions change no value of the game, only their own screen (docs/UI.md → "Values") | they change the game's values on that player's machine alone, so the match goes apart |
| `plant_every_leg` (1.1.0) | `FootIk` plants the foot of a leg whose bones the model's file mirrors or gives as matrices, as it does any other (docs/RENDERING.md → "Mirrored bones") | a mirrored leg bends the wrong way, and one given as matrices stays as the clip has it |
| `overlaps_find_all` (1.1.0) | `zigame.physics.overlap_sphere` and `overlap_box` look at every body in the place | in 3D they look at the first 256 bodies in the place, by their numbers, so in a fuller one some are not found |
| `animations_play_effects` (1.1.0) | an animation's event called `effect:dust`, or `effect:dust@foot.L`, plays that effect (docs/EFFECTS.md → "Playing one"), and scripts hear it as any other | such an event plays nothing; only scripts and reactions hear it |
| `wear_every_shape` (1.1.0) | a model's clips, its file and a `Morph` move every shape (morph target) that a part of it has | they move the first 64 of a part, and the ones after those stay as they are; a `BlendShapes` moves them all. `zigame check` and the log name each model this is about |
| `sounds_end_once` (1.1.0) | a `Music` with `looping` off is played once, and again when its `playing` goes off and on; `zigame.audio.set_paused(handle, false)` leaves a sound that is over as it is (docs/AUDIO.md → "Music") | such a `Music` begins again at its end while `playing` is on, and `set_paused(handle, false)` begins a sound that has just ended from the top, so a script that says it every tick has it repeat for ever |
| `shadows_meet_casters` (1.1.0) | a shadow begins at the foot of what throws it, and neither the sun nor a lamp shines through thin walls and doors; the edge of the sun's is a little sharper, and a soft sun's as wide as that sun makes it; for a sun wider than 3 degrees (1.4 at `low`) take 3 `shadow_cascades` at `high`, or the sun can shine through thin walls as in 1.0 (docs/RENDERING.md → "The sun meets what throws the shadow") | a shadow of the sun begins a little behind what throws it, up to 27 cm on a floor, and the sun shines through walls and doors thinner than about 35 cm, as a point lamp a few metres away does; the edge under a soft sun is up to twice as wide as that sun makes it |
| `glass_lets_light_in` (1.1.0) | a surface with more than half of `transmission`, such as a window pane, throws no shadow (docs/RENDERING.md → "Glass lets light in") | it throws a solid shadow, as a wall does, in a scene without `bounced_light` |
| `thin_boxes_are_solid` (1.1.0) | in 3D a box `Collider` thinner than 10 cm is a body like any other, and so are thin tiles | one whose `size` is under 0.05 in any direction has no body, and everything goes through it; a `Tilemap` with cells or a `solid_depth` thinner than 10 cm has none at all |
| `shaders_on_every_surface` (1.1.0) | a material's own `shader` is drawn on a `Terrain` too, in place of its `TerrainMaterials`, and on both sides of a surface whose material is `double_sided` (docs/RENDERING.md → "Custom materials") | a `Terrain` is drawn as if its material had no shader of its own, and a surface with such a shader shows its front alone |
| `rules_grow_models` (1.1.0) | a `TerrainScatter` rule whose `mesh` is a 3D model grows copies of it, and with `solid` they stop bodies and rays (docs/RENDERING.md → "What grows on the ground") | such a rule grows nothing: none is drawn, and none is in anything's way |
| `cloth_settles` (1.1.0) | a `Cloth` on a figure that stands comes to rest, and skirts over each other hang as before after a fast turn: a cloth feels one and a half turns a second at most, and what is faster carries it along (docs/CLOTH.md → "What makes it settle") | a `Cloth` of more than about 600 points never comes quite to rest, and after a fast turn skirts over each other can stay tangled or upside down |

**`screens_draw_as_written`** is six things, all of them how a screen looks:

- An `Image` that is `contain` grows with the window above 1080p, as everything on the screen does;
  off, it is never bigger than its file.
- One that is `stretch` or `cover` fills its box; off, it keeps its file's size in a bigger one, and
  `cover` is never cropped.
- A panel's `image` is cut at the panel's round corners; off, its own corners stay square.
- The `image` of a theme's style is drawn on a button too; off, on a panel only.
- A theme holds 192 styles; off, 12, three of them there from the start, and it leaves out the rest.
- Hebrew and Arabic in a `Label`, a `Text` or a `Button` are read from right to left; off, their
  letters stand from left to right, one after the other as the file has them.

A crash, a wrong message or a file nothing could read is fixed for every project: no game was built
on it. **To add a change** (in zigame's own code), add a row to `behaviour.table` and a field to
`behaviour.Set` (`src/project/behaviour.zig`), and ask `behaviour.of(manifest)` where the code
goes two ways. Its row in Settings, with the row's `title` as its name, comes from the table. The old
way stays in the code, and a row is never deleted.

### Sibling order

The editor's scene tree shows the roots, and each parent's children, in an order a person can
change by dragging a row between two others, and the file
keeps it. Without anything saying otherwise:

- a parent's children load in the order the file lists them — which, for a file this engine
  wrote, is ascending id;
- the scene roots are in ascending id order.

When the order is anything else, the file says so, and only there:

```json
{
  "zigame_scene": 1,
  "roots": [2, 0, 1],
  "entities": [
    { "id": 0, "name": "Camera", "parent": null, "components": {} },
    { "id": 1, "name": "Sun", "parent": null, "components": {} },
    { "id": 2, "name": "Pile", "parent": null, "children": [5, 3, 4], "components": {} },
    { "id": 3, "name": "Crate_1", "parent": 2, "components": {} },
    { "id": 4, "name": "Crate_2", "parent": 2, "components": {} },
    { "id": 5, "name": "Crate_3", "parent": 2, "components": {} }
  ]
}
```

- `"children"` sits on the parent's entry, after `parent`; `"roots"` after `zigame_scene`. Both
  are written as one compact line, so a reorder is a one-line diff, and both are written
  **only when the order differs from the default** — a scene nobody reordered is
  byte-for-byte what it always was, and putting things back in id order removes the lists
  again. Old files load exactly as before.
- A list may be **partial**: the listed entities come first, in that order, and the rest
  follow — children in their file order, roots by id. That is what lets a hand-added entity
  in a reordered scene load without anyone touching the list; it lands at the end.
- A list may **not** name an entity that is not that parent's child (for `roots`: not a root
  of this file), nor the same one twice: the load fails with `entity 2: "children" lists 7,
  which is not its child` / `"roots" lists 8, which is not a root of this scene`. So when an
  entity is deleted or reparented by hand, take it out of the list it was in.
- Deterministic: the saved lists are the live order, so load → save → load is stable, and
  a second save of a loaded file is byte-identical, lists included.
- In memory the children order is the parent's `Children` list and the roots' order is
  `World.root_order` (empty = by id; otherwise every root, a new one joining the end). The
  one edit door is `World.setParentAt(child, parent_or_null, index)`, and the `reparent` op
  takes the same `index` (CLI `zigame scene <dir> reparent <id> <parent|none> --index N`,
  MCP `reparent` `{"index": N}`); `get_entity` lists a parent's children in order. Moving
  something to the roots **without** an index is what it always was — a root at its id's
  place, or at the end of an explicit order — so unparenting alone never adds a `"roots"`
  list.
- `Children.remove` keeps the rest in order (it was a swap-remove, which reordered siblings
  whenever one was unparented or deleted).

### Value conventions

Shared by the scene files, `ops/api.zig` (`spawn`, `set_component`, `get_entity`) and the
JSON Schema:

| `FieldType` | Zig storage | JSON |
| --- | --- | --- |
| `float` | `f32` (or `f64`) | number; must be finite and within `min`..`max` |
| `int` | any 8/16/32/64-bit integer | number; integral, within the width and `min`..`max` |
| `bool` | `bool` | `true` / `false` |
| `vec2` / `vec3` / `vec4` | `math.Vec` (`@Vector(4, f32)`) | array of exactly 2 / 3 / 4 numbers |
| `color` | `math.Vec` | `[r, g, b, a]` in 0..1; three values get `a = 1` |
| `string` | `[N]u8` + a `u8` length field | string of at most `N - 1` bytes |
| `enum_field` | `enum(u8)` with tags `0..n-1` | the variant name, e.g. `"perspective"` |
| `entity` | `Entity` (`u32`) | the entity id, or `null` for "no entity" |
| a **row table** | `[N]Row` + a `u8` count | an array of objects, each a row's fields (see "Row tables") |

Floats are written with the shortest decimal that round-trips at the stored precision
(`0.1`, not `0.10000000149`); non-finite values are written as `0`.

### Built-in components (registry order)

Generated from the components themselves: every `description` and every field
`tooltip` is written once, in the component's own file, and feeds the drawer's
tooltips, the Add-component palette, the JSON Schema and this table (`zigame docs
components`; a test fails when the table has drifted).

<!-- generated: components (zigame docs components) -->
| Component | What it is | Fields (type, default, range) |
| --- | --- | --- |
| `Transform` | Position, rotation, and scale in world space. | `position` vec3 [0,0,0] — World-space position in metres.<br>`rotation` vec4 [0,0,0,1] — Stored as a quaternion (x, y, z, w); identity is [0, 0, 0, 1]. The inspector shows it as degrees about X, Y and Z.<br>`scale` vec3 [1,1,1] — Per-axis scale; 1 is unscaled. |
| `MeshRenderer` | Renders a mesh with a material. | `mesh` string "" — cube, sphere, plane, cylinder, cone, torus, or a glTF/GLB under assets/ (assets/x.glb, assets/x.glb#Node).<br>`material` string "" — A preset (ground, blue, orange, red, green, yellow, white, black, metal, gold), #rrggbb, or a PNG or JPEG under assets/ as the base-colour texture; empty keeps the mesh file's materials.<br>`variant` string "" — One of the looks a glTF file offers (KHR_materials_variants), by name; `zigame asset <dir> render <file>` lists them. Empty is the file's own look.<br>`visible` bool true — Off hides the mesh without removing it.<br>`cast_shadows` bool true — Whether this mesh casts a shadow onto the rest of the scene.<br>`receive_shadows` bool true — Whether other objects' shadows fall on this mesh.<br>`detail_levels` bool true — Draw a model with fewer triangles as the camera moves away, never so few that a pixel shows it. Off draws all of them; a Lod beside it wins.<br>`receive_decals` bool true — Whether a Decal whose box it is in lies on it. Off for a character on a floor with decals. |
| `Camera` | Camera used for rendering the scene. | `mode` enum `perspective` — perspective or orthographic.<br>`fov` number 60 (1…179) — Vertical field of view in degrees (perspective).<br>`ortho_size` number 10 (0.1…1000) — Half-height of the view in metres (orthographic).<br>`near` number 0.1 (0.001…100) — Nothing closer than this is drawn, in metres.<br>`far` number 1000 (1…100000) — Nothing further than this is drawn, in metres.<br>`priority` int 0 — The highest active camera renders.<br>`active` bool true — Off takes this camera out of the running; the next highest priority one is used. |
| `Light` | Light source for scene illumination. | `kind` enum `directional` — directional (sun, uses the Transform's -Z), point or spot.<br>`color` color [1,1,1,1] — RGBA, 0..1.<br>`intensity` number 1 (0…100) — How bright the light is; 0 turns it off.<br>`range` number 10 (0.1…10000) — Metres (point and spot).<br>`inner_cone` number 30 (0…90) — Degrees (spot).<br>`outer_cone` number 45 (0…90) — Degrees (spot).<br>`cast_shadows` bool true — Off lights the scene without casting any shadow (cheaper).<br>`shadow_cascades` int 1 (1…4) — Sun only: how many shadow maps split the view out to Shadow Distance (1-4). More = sharp near shadows over a long reach.<br>`shadow_distance` number 40 (1…2000) — Sun only: metres from the camera the shadows reach.<br>`cascade_blend` number 0.1 (0…0.5) — Sun only: the fraction of each cascade over which it fades into the next, hiding the seam. 0 = hard switch.<br>`shadow_softness` number 0 (0…10) — Light size for soft shadows that sharpen where they touch their caster: degrees for a sun (0.5 is the real sun), metres of radius for a spot. 0 = fixed hard filter. Wider than 3 degrees (1.4 at low): take 3 Shadow Cascades at Shadow Quality high, or the sun can shine through thin walls as in 1.0. |
| `Tag` | String tag for grouping and filtering entities. The scene tree draws it as a chip in the tag's colour, which belongs to the word project-wide (project.json editor.tag_colors, set_tag_color); a click on the chip selects every entity with the tag. | `value` string "" — Free-form label, up to 31 bytes. |
| `Script` | Lua script attached to this entity. | `path` string "" — Project-relative Lua file, e.g. scripts/player.lua.<br>`enabled` bool true — Off stops the script (its on_destroy runs); on starts it fresh.<br>`runs_while_paused` bool false — Keeps running (on_update, its timers and coroutines) while a screen pauses the world: a pause or options menu's own script. |
| `Spinner` | Rotates the entity about an axis while playing. Superseded by Mover in rotate mode. | `axis` vec3 [0,1,0] — Local rotation axis, e.g. [0, 1, 0] for a turntable.<br>`degrees_per_second` number 90 (-3600…3600) — Degrees per second.<br>`enabled` bool true — Off stops the rotation where it is. |
| `RigidBody` | Takes part in the physics simulation. Needs a Collider and a Transform. | `motion` enum `dynamic` — static never moves, kinematic is driven by its Transform, dynamic is driven by the simulation.<br>`mass` number 1 (0.001…100000) — Kilograms. Ignored for static and kinematic bodies.<br>`restitution` number 0.3 (0…1) — 0 does not bounce, 1 bounces back to the same height.<br>`friction` number 0.5 (0…1) — 0 is ice, 1 is rubber.<br>`linear_damping` number 0.05 (0…10) — Air drag on movement, per second.<br>`angular_damping` number 0.05 (0…10) — Air drag on spin, per second.<br>`gravity_scale` number 1 (-10…10) — 0 floats, 1 is normal gravity, negative falls upward.<br>`lock_rotation` bool false — Stay upright: the body moves but never tips over.<br>`is_trigger` bool false — Overlap without pushing; collision events still fire.<br>`ccd` bool false — Continuous collision detection: stops fast projectiles tunnelling through thin walls. |
| `Collider` | The shape a RigidBody collides with, and the layer it collides on. Metres. | `shape` enum `box` — box, sphere, capsule, plane (an infinite ground), mesh (every triangle, for what physics does not move) or convex (a shrink-wrapped hull, for what it does).<br>`size` vec3 [0.5,0.5,0.5] — Box only: half-extents in metres. [0.5, 0.5, 0.5] is a 1 m cube.<br>`radius` number 0.5 (0.001…1000) — Sphere and capsule: radius in metres.<br>`height` number 2 (0.001…1000) — Capsule only: total height in metres, tip to tip.<br>`offset` vec3 [0,0,0] — Shape centre relative to the entity's position.<br>`mesh` string "" — mesh and convex: the glTF file to take the shape from. Empty uses this entity's MeshRenderer mesh.<br>`layer` string "" — Which collision layer this belongs to, by name. Empty is default. Declared in project.json under collision.<br>`enabled` bool true — Off takes the body out of the simulation entirely.<br>`scaled` bool false — Multiply the shape by Transform.scale. Off keeps physics independent of how big the model looks.<br>`one_way` bool false — Solid from one side only: things pass up through it and land on top.<br>`one_way_normal` vec3 [0,1,0] — Which way a one-way collider is solid from — the side you land on. |
| `AudioSource` | A sound this entity plays. Needs a Transform when Spatial is on. | `clip` string "" — Project-relative sound file, e.g. assets/coin.wav. WAV and OGG.<br>`bus` string "sfx" — Mix group, by name: sfx, music, ui, voice, or one the project declares. Each has its own volume.<br>`load` enum `decode` — decode holds the clip in memory (short sounds); stream decodes while playing (music).<br>`volume` number 1 (0…4) — Linear gain: 0 is silent, 1 is the file as recorded.<br>`pitch` number 1 (0.05…8) — Speed and pitch together: 2 is an octave up.<br>`pan` number 0 (-1…1) — -1 left, 0 centre, 1 right. Ignored when Spatial is on.<br>`looping` bool false — Restart at the end instead of stopping.<br>`play_on_start` bool true — Start when the scene plays; setting it true again replays a stopped sound.<br>`spatial` bool false — Place the sound at this entity's Transform, heard from the AudioListener.<br>`attenuation` enum `inverse` — Falloff curve when Spatial is on: none, inverse, linear or exponential.<br>`min_distance` number 1 (0.001…10000) — Metres: full volume closer than this.<br>`max_distance` number 100 (0.001…100000) — Metres: where the falloff curve bottoms out.<br>`rolloff` number 1 (0…20) — How sharply the volume drops with distance. 1 is the standard curve.<br>`doppler_factor` number 0 (0…10) — Pitch shift from motion. 0 is off. |
| `AudioListener` | The ears: spatial sounds are mixed relative to this entity's Transform. | `active` bool true — Whether the world is heard from this entity. The first active listener wins.<br>`master_volume` number 1 (0…2) — Gain over every bus: the master slider. 0 is silence. |
| `Label` | A line of HUD text drawn over the game view, optionally bold, outlined or shadowed; {name} shows a game variable. Pixels are at 1080p. | `text` string "" — The line to draw, up to 255 bytes. One label is one line: no wrapping. {name} shows a game variable and follows it.<br>`size` number 28 (1…512) — Text height in pixels at 1080p; scaled by the target's height.<br>`color` color [1,1,1,1] — Text colour, RGBA 0..1.<br>`anchor` enum `top_left` — Which corner, edge or centre of the screen the text is pinned to.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`visible` bool true — Off hides the label without removing it.<br>`world` bool false — On places the label over the entity in the world (a name tag) instead of pinning it to the screen; it is clamped to the frame and hidden behind the camera.<br>`world_offset` vec3 [0,1,0] — Where a world-space label sits relative to the entity, in metres.<br>`max_distance` number 0 (0…10000) — Hide a world label beyond this distance in metres (0 = always shown).<br>`hide_offscreen` bool false — Hide a world label when offscreen instead of clamping it to the screen edge.<br>`keep_inside` bool false — Keep the whole line inside the picture: near an edge the label slides in, its outline and shadow too, instead of being cut.<br>`font` string "" — sans (the UI face), mono (steady digits for counters and timers), or a project font's name from project.json.<br>`weight` enum `regular` — regular or bold.<br>`outline` number 0 (0…16) — Outline thickness in pixels at 1080p: what makes text readable over a bright scene. 0 is none.<br>`outline_color` color [0,0,0,1] — The outline's colour, RGBA 0..1.<br>`shadow` number 0 (0…16) — Shadow offset in pixels at 1080p, down and to the right; 0 is none.<br>`shadow_color` color [0,0,0,0.6] — The shadow's colour, RGBA 0..1. |
| `CharacterBody` | A walking character: upright capsule, climbs steps, reports ground state, rides moving platforms (move and jump are relative to what it stands on: never add a platform's speed yourself), crouches. Needs a Transform; replaces RigidBody. | `radius` number 0.4 (0.01…100) — Capsule radius in metres.<br>`height` number 1.8 (0.02…100) — Total capsule height in metres, tip to tip. Must exceed 2 x radius.<br>`max_slope_deg` number 45 (0…89) — Steepest slope in degrees the character can walk on.<br>`step_height` number 0.3 (0…10) — Tallest step climbed without jumping, in metres.<br>`gravity_scale` number 1 (-10…10) — 0 floats, 1 is normal gravity, 2 falls twice as hard.<br>`mass` number 70 (0.001…100000) — Kilograms; only decides how hard the character pushes dynamic bodies.<br>`lock_2d` bool false — Side-view mode: zero every z motion so the character stays on one plane.<br>`collide_characters` bool true — Stopped by other characters. Off walks through them — a ghost, or a crowd that must never jam.<br>`layer` string "" — Which collision layer it is on, by name. Empty is default. Declared in project.json under collision.<br>`crouch_height` number 1 (0.02…100) — Capsule height in metres while crouched, tip to tip: the top comes down, the feet stay. Kept between 2 x radius and Height.<br>`crouch` bool false — Ask it to crouch. Off, it stands up as soon as nothing is overhead. |
| `Material` | Changes the material of the mesh on the player, a wall or any object, including its colour, tint and surface. The MeshRenderer beside it uses the base colour, metallic, roughness, emission, opacity and texture maps; layers for glass, water, car paint, velvet, brushed metal, soap film and leaves; depth, close detail, hidden tiling; model toon adds bands, a shadow tint, a rim and a stylized specular; shader names a custom WGSL material. | `base_color` color [1,1,1,1] — Linear RGB tint multiplied into whatever MeshRenderer.material resolved to (preset, #rrggbb, texture or the glTF factor). White changes nothing.<br>`metallic` number 0 (0…1) — 0 = dielectric, 1 = metal. Metals lose their diffuse term and tint reflections with the base colour.<br>`roughness` number 0.5 (0…1) — 0 = mirror-sharp highlight, 1 = fully diffuse. The shader clamps to 0.04.<br>`emissive` color [0,0,0,1] — Light the surface emits on its own (linear RGB), scaled by Emissive Strength. Black emits nothing.<br>`emissive_strength` number 1 (0…100) — Multiplier on Emissive. Above 1 the emission survives tone mapping and reads as a glow. A glow smaller than about a computer screen, as of a strip or a bulb, lights nothing around it: put a Light beside it.<br>`normal_scale` number 1 (0…2) — How hard the normal map bends the shading normal: this Normal Texture, or the model's own. Ignored without one.<br>`occlusion_strength` number 1 (0…1) — How much of the baked shading shows: this Occlusion Texture, or the model's own. Ignored without one.<br>`alpha` number 1 (0…1) — Opacity. Below 1 the mesh draws in the sorted translucent pass after all opaque geometry and stops casting shadows.<br>`alpha_mode` enum `blend` — blend (alpha below 1 blends and casts no shadow), cutout (alpha test: below the cutoff is discarded, the draw stays opaque and casts a cut-out shadow), opaque (alpha ignored).<br>`alpha_cutoff` number 0.5 (0…1) — The alpha test's threshold; only Alpha Mode cutout uses it.<br>`uv_scale` vec2 [1,1] (-1000…1000) — Multiplies the mesh's UVs before every map is sampled: [4, 4] repeats a tile four times. A model's maps on its second UV layout stay put.<br>`uv_offset` vec2 [0,0] (-1000…1000) — Added after UV Scale — slides the texture across the surface.<br>`double_sided` bool false — Draw back faces too (leaf cards, single-sided walls seen from behind).<br>`unlit` bool false — Skip lighting: the pixel is base colour + emission, no shadows cast or received.<br>`weather` number 1 (0…1) — How much of the scene's Weather this takes: 1 rain wets it and snow lies on it, 0 it stays dry and bare. Changes nothing without a Weather.<br>`base_color_texture` string "" — PNG or JPEG under assets/ multiplied into the base colour (sRGB). Empty = none.<br>`metallic_roughness_texture` string "" — PNG or JPEG under assets/, read linearly: green = roughness, blue = metallic, multiplied into the fields above. Empty = none.<br>`normal_texture` string "" — Tangent-space normal map (PNG or JPEG under assets/, read linearly). Empty = the model's own, if it has one.<br>`occlusion_texture` string "" — Baked shading (PNG or JPEG under assets/): red darkens the light from around. May be the Metallic-Roughness file (ORM). Empty = the model's own, if it has one.<br>`emissive_texture` string "" — PNG or JPEG under assets/ multiplied into Emissive (sRGB). Empty = none.<br>`model` enum `pbr` — pbr (metallic/roughness, the default) or toon (light stepped into bands, a tinted shadow side, rim light and a stylized specular dot).<br>`toon_bands` int 1 (1…4) — Toon only: how many lit bands (1 = two-tone shadow/lit, up to 4). Ignored with a Ramp Texture.<br>`toon_thresholds` vec4 [0.5,0.72,0.88,0.96] (0…1) — Toon only: where band 1..4 begins on the half-Lambert scale (0.5 = the terminator).<br>`toon_softness` vec4 [0.04,0.04,0.04,0.04] (0…0.5) — Toon only: how soft each band's edge is (0 = a hard step); the first also widens a cast shadow's edge.<br>`shadow_tint` color [0.55,0.5,0.7,1] — Toon only: multiplied into the base colour on the shadow side (linear RGB).<br>`rim_width` number 0 (0…1) — Toon only: width of the bright rim along the silhouette. 0 = off.<br>`rim_color` color [1,1,1,1] — Toon only: the rim light's colour (linear RGB).<br>`specular_size` number 0 (0…1) — Toon only: size of the stylized specular dot, painted only on glossy surfaces (roughness under 0.5). 0 = off.<br>`specular_sharpness` number 0.8 (0…1) — Toon only: how hard the dot's edge is (1 = a disc).<br>`ramp_texture` string "" — Toon only: PNG or JPEG under assets/ sampled across u by the light value; its colour replaces the bands and the shadow tint. Empty = the bands.<br>`shader` string "" — A WGSL file under assets/shaders/: surface() for its colour, mirror() to reflect the screen (PostProcess.ssr). docs/RENDERING.md -> Custom materials. Empty = the Model.<br>`keep_base` bool false — Keep the mesh's own metallic, roughness and emission (its glTF material, preset or hex colour) instead of this component's: only the model, the toon dials, the maps and the base colour's multiply apply. What an art style adds to a mesh with no Material.<br>`ior` number 1.5 (1…1000) — How strongly what is not metal mirrors, and how far glass bends: 1.33 water, 1.5 glass and plastic (the default), 2.4 diamond.<br>`specular` number 1 (0…1) — Strength of the highlight of what is not metal; 0 removes it.<br>`specular_color` color [1,1,1,1] — Tint of the highlight of what is not metal (linear RGB).<br>`clearcoat` number 0 (0…1) — A clear varnish over everything: car paint, lacquered wood. 0 = none.<br>`clearcoat_roughness` number 0 (0…1) — The varnish's own roughness; 0 is a mirror.<br>`sheen_color` color [0,0,0,1] — Fibres that catch the light at the edge: velvet, satin, dust (linear RGB). Black = none.<br>`sheen_roughness` number 0.3 (0…1) — How far in from the edge the sheen reaches: low is a thin rim, high is a haze.<br>`anisotropy` number 0 (0…1) — Stretches the highlight along the surface's grain: brushed metal, hair, satin. 0 = round.<br>`anisotropy_rotation` number 0 (-360…360) — Degrees the grain is turned from the mesh's u direction.<br>`iridescence` number 0 (0…1) — A thin film whose colour turns with the view: soap, oil, a beetle. 0 = none.<br>`iridescence_ior` number 1.3 (1…5) — The film's index of refraction; further from the surface's own makes the colours stronger.<br>`iridescence_thickness` number 400 (0…5000) — The film's thickness in nanometres, which sets its colours: 200 to 600 is soap and oil.<br>`transmission` number 0 (0…1) — Glass: the share of the light that goes through, showing what is behind it, blurred by Roughness. Keep Alpha at 1. 0 = not glass.<br>`thickness` number 0 (0…1000) — How much of it the light crosses, in the mesh's own size, for glass to bend and tint what is behind. 0 = a thin pane, which does neither.<br>`attenuation_distance` number 0 (0…1000) — Metres inside the glass after which white light is the Attenuation Color; 0 = never. Needs Thickness.<br>`attenuation_color` color [1,1,1,1] — What white light has become after the Attenuation Distance inside (linear RGB).<br>`diffuse_transmission` number 0 (0…1) — The share of the light that goes through and scatters: leaves, paper, a lampshade lit from behind. 0 = none.<br>`diffuse_transmission_color` color [1,1,1,1] — Tint of the light that came through (linear RGB).<br>`depth` number 0 (0…10) — Metres the lowest points lie under the mesh: stones stand up and joints sink, by the Height Texture. 0 = flat.<br>`height_texture` string "" — PNG or JPEG under assets/: red is how high each point is, white at the mesh. Empty = made from the Normal Texture.<br>`depth_shadow` number 1 (0…1) — How dark the shadows are the heights throw on each other.<br>`depth_cut` bool false — Draw nothing past the mesh's own texture layout: the edge of a wall is its stones' outline.<br>`detail_normal_texture` string "" — Grain for up close: a second normal map (PNG or JPEG under assets/). Too small to see, it dulls the highlight.<br>`detail_scale` number 8 (0.01…1000) — How often the detail lies in one repeat of the other maps.<br>`detail_strength` number 1 (0…4) — How hard the detail bends the light.<br>`far_scale` number 0 (0…16) — No tile shows from afar: the maps are laid this many times larger each time a repeat gets small in the picture. For rock, soil and grass (cobbles would grow). 4 is a good start, 0 = never.<br>`tiling` enum `repeat` — repeat, or scattered: patches each shifted their own way, so no tile shows. For stone, soil, grass and cobbles, not for bricks.<br>`mapping` enum `mesh` — mesh (its own UVs), or world and object: laid out from three sides, UV Scale repeats a metre. object goes with the thing. |
| `Animator` | Plays a named glTF animation clip on a skinned mesh. | `clip` string "" — Animation clip name, matched against the glTF file's animations (e.g. Walk). Empty plays nothing.<br>`speed` number 1 (-10…10) — Playback speed multiplier: 2 is twice as fast, negative plays backwards.<br>`playing` bool true — Whether Time advances while the scene plays.<br>`loop` bool true — Restart at the clip's duration instead of holding the last pose.<br>`time` number 0 (0…3600) — Seconds into the clip. Advances automatically while Playing; scrub it by hand while stopped.<br>`fade` number 0 (0…10) — Seconds to cross-fade when Clip changes while playing (0 cuts at once).<br>`root_motion` bool false — The clip's own travel moves the entity (or its CharacterBody) instead of walking the mesh away from it.<br>`step_fps` number 0 (0…120) — Stepped animation: sample the pose at this many steps per second (12 = on twos at 24 fps). 0 = smooth. |
| `ParticleEmitter` | A CPU particle fountain or burst. Runtime particles are not saved with the scene. | `rate` number 8 (0…100000) — Particles emitted per second while Playing and Looping. 0 = burst only.<br>`burst` int 0 (0…4096) — Particles emitted once on start (or manually via zigame.particles.burst).<br>`lifetime` number 1.5 (0.01…3600) — Seconds a particle lives before it is removed.<br>`lifetime_jitter` number 0 (0…3600) — ± seconds randomised per particle around Lifetime.<br>`speed` number 2 (0…1000) — Initial speed in metres per second.<br>`speed_jitter` number 0.5 (0…1000) — ± metres per second randomised per particle around Speed.<br>`direction` vec3 [0,1,0] — Emission axis, rotated by the entity's orientation.<br>`spread_deg` number 15 (0…180) — Half-angle in degrees of the cone particles spawn into around Direction.<br>`gravity` vec3 [0,-9.81,0] — Acceleration applied to every live particle every second.<br>`drag` number 0 (0…20) — Velocity damping per second: 0 none, higher slows particles faster.<br>`size_start` number 0.15 (0…100) — Size in metres at birth.<br>`size_end` number 0 (0…100) — Size in metres at death.<br>`color_start` color [1,1,1,1] — Colour at birth, RGBA 0..1.<br>`color_end` color [1,1,1,0] — Colour at death, RGBA 0..1 (alpha 0 is the usual fade out).<br>`shape` enum `point` — Where new particles start: point, sphere or box.<br>`shape_size` vec3 [0.3,0.3,0.3] — Sphere: radius is shape_size.x. Box: full extents. Point: ignored.<br>`local_space` bool false — On: particles follow the entity. Off: particles stay where they spawned.<br>`looping` bool true — Off restricts emission to the one-time Burst; already-live particles still age out.<br>`playing` bool true — Whether the emitter is active.<br>`max_particles` int 256 (0…4096) — Most particles alive at once; the oldest is recycled beyond it.<br>`blend` enum `alpha` — alpha (sorted translucency) or additive (glow, unsorted).<br>`texture` string "" — A PNG or JPEG under assets/; empty draws a procedural soft round dot.<br>`seed` int 0 — Seeds the emitter's own deterministic random stream.<br>`rotation_deg` number 0 (-360…360) — Each particle's in-plane rotation at birth, in degrees.<br>`rotation_jitter_deg` number 0 (0…180) — ± degrees randomised per particle around Rotation.<br>`spin_deg` number 0 (-3600…3600) — How fast each particle turns, in degrees per second.<br>`spin_jitter_deg` number 0 (0…3600) — ± degrees per second randomised per particle around Spin.<br>`sub_emitter` entity none — Another entity's ParticleEmitter, fired where a particle of this one dies or hits something (with its own settings).<br>`sub_emit_on` enum `death` — When the sub-emitter fires: at a particle's death, or at each collision.<br>`sub_emit_count` int 4 (0…256) — Particles the sub-emitter fires each time.<br>`collision` enum `none` — What particles bounce off: none, a flat ground at Ground Height, or the physics colliders.<br>`ground_height` number 0 (-100000…100000) — World height of the ground a 'ground' collision bounces particles off.<br>`bounce` number 0.4 (0…1) — Fraction of its speed into the surface a particle keeps at a hit: 0 stops, 1 bounces back as fast.<br>`friction` number 0.1 (0…1) — Fraction of its speed along the surface a particle loses at a hit.<br>`die_on_collision` bool false — A particle that hits something dies there (and fires a death sub-emitter).<br>`render` enum `billboard` — What each particle is drawn as: a billboard, a copy of Mesh, one ribbon through them all, or a trail each.<br>`mesh` string "" — Render mesh: a primitive (cube, sphere, ...) or assets/<file>.glb. Empty is a cube.<br>`spin_axis` vec3 [0,0,0] — The axis a mesh particle spins about (world space). Zero: each particle tumbles about its own.<br>`trail_seconds` number 0.25 (0…10) — Render trail: how far back along its path each particle's streak reaches, in seconds.<br>`simulation` enum `cpu` — cpu: in the world, deterministic (the default). gpu: a compute pass outside the world, billboards only, never in a replay.<br>`weather_wind` number 1 (0…1) — How much of the scene's Weather wind carries particles that have Drag. 0 is indoors. |
| `Sprite` | A flat, textured quad. Renders through its own alpha-blended pass, after opaque meshes and before particles. | `texture` string "" — A PNG or JPEG under assets/; empty draws a plain white quad tinted by Color.<br>`size` vec2 [1,1] (0.001…10000) — Full width/height in world metres, before Transform.scale.<br>`pivot` vec2 [0.5,0.5] (0…1) — Where Transform.position sits in the quad, 0..1 (0.5, 0.5 is the centre).<br>`color` color [1,1,1,1] — Multiplies the sampled texture (or the plain quad), RGBA 0..1.<br>`flip_x` bool false — Mirror the sampled UVs horizontally.<br>`flip_y` bool false — Mirror the sampled UVs vertically.<br>`frame` int 0 (0…65535) — Which cell of the sheet to draw (row-major from the top-left).<br>`frames` vec2 [1,1] (1…1024) — Columns x rows the texture is cut into; {1, 1} is the whole texture.<br>`layer` int 0 — Draw order within the sprite pass: higher draws on top on overlap.<br>`billboard` bool false — On: always faces the camera. Off: lies flat in the entity's local XY plane.<br>`filter` enum `auto` — auto (the texture's import sidecar decides), linear (smooth) or nearest (crisp pixel art). |
| `Tilemap` | A grid of tiles cut from one sheet, laid out in the entity's local XY plane. | `tileset` string "" — A PNG or JPEG under assets/: the sheet every tile index is cut from.<br>`tile_size` vec2 [16,16] (1…8192) — One tile's size in the sheet, in pixels.<br>`columns` int 1 (1…8192) — Columns of tiles in the sheet.<br>`width` int 1 (1…100000) — The map's declared width in cells (informational; the file drives what draws).<br>`height` int 1 (1…100000) — The map's declared height in cells (informational; the file drives what draws).<br>`cell_size` vec2 [1,1] (0.001…1000) — One cell's size in world metres, before Transform.scale.<br>`layer` int 0 — Draw order within the sprite pass: higher draws on top on overlap.<br>`map` string "" — A project-relative path under assets/ to the map's tile-index text file.<br>`filter` enum `auto` — auto (the texture's import sidecar decides), linear (smooth) or nearest (crisp pixel art).<br>`solid` enum `none` — Which cells stop things: none, filled (every tile) or range (a block of tile indices).<br>`solid_first` int 0 (0…65535) — Range: the first tile index that counts as solid.<br>`solid_last` int 0 (0…65535) — Range: the last tile index that counts as solid.<br>`solid_depth` number 1 (0.01…1000) — How thick a solid cell is on the Z axis, in metres.<br>`auto_tile` bool false — Pick each filled cell's tile from a 16-tile block by its four neighbours.<br>`auto_base` int 0 (0…65535) — The first of those sixteen tiles in the sheet.<br>`solid_layer` string "" — Which collision layer the solid cells are on, by name. Empty is default. |
| `PostProcess` | Screen-space post-processing on a camera: exposure, tone mapping, bloom, colour grading, vignette, chromatic aberration, film grain, FXAA, TAA, ambient occlusion, screen-space reflections, depth of field, motion blur, a custom WGSL screen shader and the stylized set (edges, LUT, pixelate, posterize, halftone, painterly, CRT, god rays, speed lines, impact frames). | `enabled` bool true — Off (or no component at all): renders exactly today's path, no cost.<br>`exposure` number 0 (-10…10) — Stops (EV); the scene is multiplied by 2^exposure before tone mapping. 0 = no change.<br>`tonemap` enum `aces` — aces (the default curve), reinhard (softer roll-off) or none (hard clip at 1.0).<br>`bloom` number 0 (0…1) — Strength of the bloom added over the image. 0 skips the bloom chain entirely.<br>`bloom_threshold` number 1 (0…10) — Linear luminance a pixel must exceed to contribute to bloom.<br>`vignette` number 0 (0…1) — Strength of the corner darkening. 0 = off.<br>`saturation` number 1 (0…4) — Colour saturation after tone mapping: 0 = grey, 1 = unchanged.<br>`contrast` number 1 (0…4) — Contrast around mid-grey after tone mapping: 1 = unchanged.<br>`color_tint` color [1,1,1,1] — Multiplies the graded colour. White = unchanged.<br>`chromatic_aberration` number 0 (0…1) — Strength of the RGB fringing toward the edges. 0 = off.<br>`film_grain` number 0 (0…1) — Strength of the animated per-pixel noise. 0 = off.<br>`grain_seed` number 0 (0…1000) — Offset folded into the grain's per-frame animation; vary it so cameras don't show identical noise.<br>`fxaa` bool false — FXAA 3.11 edge smoothing (quality preset 12) over the graded image.<br>`ssao` number 0 (0…1) — Screen-space ambient occlusion: darkens corners and contact points. 0 = off.<br>`ssao_radius` number 0.5 (0.05…5) — Metres SSAO looks around a point for geometry that hides it.<br>`ssr` number 0 (0…1) — Screen-space reflections: glossy surfaces (Material roughness under the limit) mirror what is on screen, then the probe, then the sky. 0 = off.<br>`ssr_distance` number 30 (0.1…1000) — Metres a reflected ray is followed before the surface falls back to the probe or the sky.<br>`ssr_thickness` number 0.25 (0.01…10) — Metres deep what is on screen is taken to be; smaller for a scene of small or thin things.<br>`ssr_max_roughness` number 0.5 (0.05…1) — Roughness at which surfaces stop mirroring the screen (whole up to half of it).<br>`depth_of_field` number 0 (0…1) — How blurred what is out of focus gets (1 = a 16 px radius at 1080p). 0 = off.<br>`focus_distance` number 10 (0.05…10000) — Metres from the camera that are in perfect focus.<br>`focus_range` number 3 (0.01…10000) — Depth in metres of the sharp band around the focus distance; the blur grows over as many metres again.<br>`motion_blur` number 0 (0…1) — The fraction of each frame's motion smeared into the picture (0.5 = a 180 degree shutter). 0 = off.<br>`taa` bool false — Temporal anti-aliasing: jittered frames blended into a reprojected history, so edges stop crawling.<br>`edges` number 0 (0…1) — Screen-space edge lines where depth or normals jump: every silhouette and crease at once. 0 = off.<br>`edge_color` color [0,0,0,1] — The edge lines' colour (linear RGB).<br>`edge_thickness` number 1.5 (1…4) — Edge line width in pixels at 1080p.<br>`lut` string "" — A colour grading LUT: an Adobe .cube file under assets/, applied after tone mapping. Empty = none.<br>`lut_strength` number 1 (0…1) — How much of the LUT's grade is applied (1 = all of it).<br>`pixelate` number 0 (0…64) — Block size in pixels at 1080p. 0 or 1 = off.<br>`posterize` number 0 (0…32) — Levels per channel. 0 = off.<br>`dither` number 0 (0…1) — Ordered (Bayer) dithering strength before posterizing. 0 = off.<br>`halftone` number 0 (0…1) — The picture as dots sized by luma. 0 = off.<br>`halftone_size` number 6 (2…32) — The dot grid's pitch in pixels at 1080p.<br>`painterly` number 0 (0…8) — Kuwahara filter radius in pixels at 1080p: a brushed, flat look. 0 = off.<br>`crt` number 0 (0…1) — Scanline darkening. 0 = off.<br>`crt_curvature` number 0 (0…1) — Barrel curvature of the picture. 0 = flat.<br>`god_rays` number 0 (0…1) — Screen-space light shafts from the sun. 0 = off.<br>`god_rays_density` number 0.9 (0.5…1) — How quickly the shafts fade along their length.<br>`speed_lines` number 0 (0…1) — Radial streaks racing outward from the centre, animated. 0 = off.<br>`impact_frames` int 0 (0…600) — Frames left of the impact look (counted down one per tick). Set to 3 on a heavy hit.<br>`impact_style` enum `invert` — invert, posterize (black and white) or invert_posterize (the manga flash).<br>`shader` string "" — A WGSL file under assets/shaders/ defining fn screen(in: Screen) -> vec3<f32>. Empty skips this pass.<br>`shader_stage` enum `after_tonemap` — after_tonemap sees display colour before grain and FXAA. before_tonemap sees linear light.<br>`shader_texture1` string "" — First repeating picture for the screen shader (PNG or JPEG under assets/). Empty is white.<br>`shader_texture2` string "" — Second repeating picture for the screen shader (PNG or JPEG under assets/). Empty is white.<br>`shader_values` up to 16 numbers — Numbers read as in.values[0] through in.values[15]. Missing values are zero. |
| `Variables` | The game's own numbers: score, lives, keys. One per scene; a Label shows one with {name}. | `vars` up to 16 Variable rows — The game's named numbers, words and flags. |
| `Timer` | Fires a timer event after a while, once or over and over, and runs its reactions. | `duration` number 1 (0.01…3600) — Seconds between one timer event and the next.<br>`mode` enum `once` — once fires a single time; repeat fires every duration.<br>`running` bool true — Off pauses the timer where it is; on resumes it.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Lifetime` | Destroys the entity after a number of seconds, running its death reactions first. | `seconds` number 1 (0.01…3600) — How long this entity lives before it dies.<br>`destroy_on_end` bool true — On destroys the entity when the time is up; off only runs the death reactions.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Trigger` | A box that emits enter, stay and exit for whatever is inside it, and runs its reactions. | `size` vec3 [0.5,0.5,0.5] — Half-extents of the box in metres: 0.5 is a one-metre cube.<br>`offset` vec3 [0,0,0] — Where the box sits relative to the entity, in metres.<br>`filter_tag` string "" — Only entities carrying this Tag are noticed; empty notices everything.<br>`enabled` bool true — Off makes the trigger blind; whatever was inside leaves first.<br>`once` bool false — On fires enter only the first time, ever.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Collectible` | A pickup: whoever carries the collector tag and comes close adds to a variable and takes it. | `collector_tag` string "player" — Only an entity with this Tag can pick it up.<br>`radius` number 1 (0.01…100) — How close the collector has to get, in metres.<br>`variable` string "coins" — The game variable the amount is added to; empty adds to nothing.<br>`amount` number 1 (-1000000…1000000) — How much one of these is worth.<br>`sound` string "" — A sound file to play once when it is taken, e.g. assets/coin.wav.<br>`destroy_on_collect` bool true — On removes the entity once it is taken; off leaves it there.<br>`enabled` bool true — Off makes it uncollectable without removing it.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Mover` | Moves the entity with no script: along waypoints, back and forth, turning, or facing a target. With a kinematic RigidBody and a Collider it is a moving platform a CharacterBody rides. | `mode` enum `waypoints` — waypoints walks a path, oscillate slides back and forth, rotate turns, look_at faces a target.<br>`enabled` bool true — Off leaves the entity exactly where it is.<br>`speed` number 2 (0…1000) — Waypoints: metres per second along the path.<br>`wait` number 0 (0…600) — Waypoints: seconds to stand still at each point.<br>`loop` enum `loop` — At the end of the path: loop back to the start, ping_pong back along it, or stop (once).<br>`axis` vec3 [0,1,0] — Oscillate: the direction to slide along. Rotate: the axis to turn about.<br>`amplitude` number 1 (0…1000) — Oscillate: how far from the starting point it goes, in metres.<br>`period` number 2 (0.01…3600) — Oscillate: seconds for one full there-and-back.<br>`degrees_per_second` number 90 (-3600…3600) — Rotate: degrees per second (negative turns the other way).<br>`target` entity none — Look at: the entity to face.<br>`turn_speed` number 180 (0…3600) — Look at: degrees per second it may turn; 0 snaps instantly.<br>`points` up to 8 Point rows — The path, in order: up to 8 points in world metres.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `FollowCamera` | Keeps the camera on a target with damping, a dead zone, look-ahead and optional bounds; fades whatever stands between it and the target and pulls in against walls. | `target` entity none — The entity the camera watches.<br>`preset` enum `third_person` — third_person follows everything and faces the target; top_down keeps its height; side_scroller keeps its depth; free follows without turning.<br>`offset` vec3 [0,0,0] — Where the camera sits relative to the target. All zero keeps the gap it had when play started.<br>`damping` number 6 (0…60) — How quickly it catches up, per second. 0 never moves; 20 is nearly welded on.<br>`dead_zone` number 0 (0…50) — Metres the target may drift before the camera bothers to move.<br>`look_ahead` number 0 (0…50) — Metres in front of the target's own motion to look.<br>`use_bounds` bool false — Keep the camera inside the box below (a level's edges).<br>`bounds_min` vec3 [-100,-100,-100] — The lowest corner of the box the camera may be in, in metres.<br>`bounds_max` vec3 [100,100,100] — The highest corner of the box the camera may be in, in metres.<br>`enabled` bool true — Off leaves the camera exactly where it is.<br>`fade_occluders` bool true — Fade any mesh that stands between the camera and the target, or right in front of the lens, so the player is never hidden behind a tree or a wall. Draw-only: the game itself never changes.<br>`fade_radius` number 0.75 (0…10) — Metres from the line between the camera and the target that still count as in the way, at the camera's end; it narrows to nothing at the target, so the ground it stands on never fades.<br>`fade_near` number 1 (0…10) — Anything closer to the camera than this many metres fades too (a branch brushing the lens). 0 fades only what is in the way.<br>`fade_opacity` number 0.25 (0…1) — How much of a faded mesh is still drawn: 0 hides it completely, 0.25 leaves a ghost of it, 1 does not fade at all.<br>`pull_in` bool true — When a wall (a static collider) stands between the target and the camera, the camera moves in front of it and eases back out once the line is clear (third_person and free). With Fade on, posts and trunks under a metre across are faded instead.<br>`pull_in_radius` number 0.3 (0.05…2) — How far in front of a wall the camera stops, in metres: the camera's own size, so its lens never pokes through the wall. |
| `Health` | How much damage this can take. Emits hit and death, with an invulnerability window. | `max` number 100 (0…1000000) — The full bar, and what a Respawn refills to.<br>`current` number 100 (0…1000000) — How much is left right now.<br>`invulnerable` number 0.5 (0…60) — Seconds after a hit during which nothing can hurt this entity again.<br>`destroy_on_death` bool true — Remove the entity once its death reactions have run. Ignored when it has a Respawn.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Damage` | How much this hurts and who it may hurt. Applied by a Hitbox or a Projectile to a Health. | `amount` number 10 (0…1000000) — How much Health one hit takes off.<br>`cooldown` number 0.5 (0…600) — Seconds before this attacker may hit the same victim again.<br>`tag_filter` string "" — Only entities carrying this Tag are hurt; empty hurts everything with a Health.<br>`knockback` number 0 (0…1000) — Metres per second the victim is pushed away from the hit. 0 is a clean hit.<br>`destroy_on_hit` bool false — Remove the attacker once a hit lands (a mine, a thrown rock). |
| `Hitbox` | A box that applies this entity's Damage to every Health standing in it. | `size` vec3 [0.5,0.5,0.5] — Half-extents of the box in metres: 0.5 is a one-metre cube.<br>`offset` vec3 [0,0,0] — Where the box sits relative to the entity, in metres.<br>`from_collider` bool false — Take the box from this entity's Collider instead of Size.<br>`enabled` bool true — Off makes the hitbox harmless — a sword between swings. |
| `Spawner` | Many similar things (balls, coins, crates) are one Spawner: it makes copies of a template, a burst at once when the game starts (in a box, grid, ring or line, each varied from a seed) and more on a clock. | `prefab` entity none — The entity (and its children) to copy. Used when Prefab Path is empty.<br>`prefab_path` string "" — Optional prefab JSON file under prefabs/ to instantiate.<br>`interval` number 2 (0.01…3600) — Seconds between one copy and the next.<br>`count` int 0 (0…1000000) — How many copies to make in all, the burst's included; 0 never stops.<br>`max_alive` int 5 (0…1000000) — How many copies the clock keeps alive at once (a burst makes all of its own).<br>`lifetime` number 0 (0…3600) — Seconds each copy lives before removing itself; 0 leaves it alone.<br>`area` vec3 [0,0,0] — Half-extents of the box copies are scattered in (round each point, for grid, ring and line). All zero puts them on the point.<br>`offset` vec3 [0,0,0] — Where the layout sits relative to the spawner, in metres (a line starts here).<br>`enabled` bool true — Off stops the clock and the burst at Play; spawn_now and a reaction still work.<br>`burst` int 0 (0…100000) — Copies made all at once when the game starts, and again on spawn_now. The editor draws them where they will start; the scene file never holds them.<br>`layout` enum `box` — Where copies go: box scatters them in Area, grid lines them up (Grid, Spacing), ring puts them round a circle (Radius), line spreads them from Offset to To.<br>`grid` vec3 [0,0,0] — Grid layout: how many copies along x, y and z. A 0 is worked out from the burst (one layer, square on x and z).<br>`spacing` vec3 [1,1,1] — Grid layout: metres between neighbours on x, y and z.<br>`radius` number 1 (0…100000) — Ring layout: the circle's radius in metres, round the y axis.<br>`to` vec3 [0,0,0] — Line layout: where the line ends, relative to the spawner (it starts at Offset).<br>`seed` int 0 (0…4294967295) — Picks the scatter and the variations: the same seed gives the same copies everywhere. 0 uses the spawner's id.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order.<br>`variations` up to 8 Variation rows — Each copy gets its own value of these fields, drawn between min and max from the seed: the same copy gets the same value every run. At most 8 rows. |
| `Projectile` | Flies in a straight line (or an arc) and takes Health off what it reaches. | `speed` number 10 (0…10000) — Metres per second along Direction.<br>`direction` vec3 [0,0,-1] — Which way it goes, in the entity's own local space.<br>`lifetime` number 3 (0.01…600) — Seconds before it removes itself, hit or not.<br>`damage` number 10 (0…1000000) — How much Health a hit takes off.<br>`radius` number 0.3 (0.001…100) — How close it has to get, in metres.<br>`hit_tag` string "" — Only entities carrying this Tag are hit; empty hits anything with a Health.<br>`gravity` bool false — Pull it down as it flies, so it arcs.<br>`destroy_on_hit` bool true — Remove it when it hits something.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Shooter` | Fires copies of a Projectile on an input action or on a clock, at a fixed rate. | `projectile` entity none — The Projectile entity to copy. Nothing is fired without one.<br>`rate` number 3 (0.01…100) — Shots per second while the action is held.<br>`muzzle` vec3 [0,0,-1] — Where the bullet appears, relative to the shooter in its own local space.<br>`action` string "fire" — The input action that fires it (fire, jump, interact). Empty fires on nothing but Auto.<br>`auto` bool false — Fire on the clock with no input at all — a turret.<br>`enabled` bool true — Off stops it firing.<br>`prefab_path` string "" — A prefab file under prefabs/ with a Projectile on its root, fired instead of Projectile. A bullet in the scene flies off itself and is gone after its lifetime; a file is always there.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Checkpoint` | Sets the respawn point of whatever walks into it, and emits enter. | `size` vec3 [0.5,1,0.5] — Half-extents of the box in metres.<br>`offset` vec3 [0,0,0] — Where the box sits relative to the entity, in metres.<br>`respawn_offset` vec3 [0,0,0] — Where the entity is put back, relative to this one, in metres.<br>`filter_tag` string "player" — Only entities carrying this Tag set their respawn point here.<br>`enabled` bool true — Off makes it an ornament.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Respawn` | Brings the entity back at the last Checkpoint after a delay, instead of removing it. | `delay` number 1 (0…600) — Seconds between dying and coming back.<br>`reset_health` bool true — Fill Health back up to its maximum on the way back.<br>`point` vec3 [0,0,0] — Where it comes back to, in world metres. A Checkpoint writes this.<br>`has_point` bool false — Off means it goes back to where the scene put it, ignoring Point.<br>`lives` int 0 (0…1000000) — How many times it may come back; 0 is forever.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Door` | Slides out of the way (or vanishes) when open. Switches address it by link name. | `link` string "" — The name Switches address it by. Every Switch with the same link opens it.<br>`open` bool false — Whether it is open. A Switch or a reaction row writes this.<br>`move` vec3 [0,3,0] — How far it slides when open, in metres. All zero makes it vanish instead.<br>`speed` number 2 (0.01…1000) — Metres per second it travels.<br>`enabled` bool true — Off freezes it wherever it is.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Switch` | A plate, lever or target that opens every Door sharing its link name. | `link` string "" — The Doors this opens, by their link name.<br>`trigger` enum `enter` — enter is a pressure plate, interact is a lever, hit is a target.<br>`size` vec3 [0.5,0.5,0.5] — Half-extents of the box in metres (enter and interact).<br>`offset` vec3 [0,0,0] — Where the box sits relative to the entity, in metres.<br>`filter_tag` string "player" — Only entities carrying this Tag may work it; empty lets anything.<br>`action` string "interact" — The input action interact mode listens for.<br>`toggle` bool true — On flips the state each time; off only ever turns it on.<br>`state` bool false — Whether it is on. The linked Doors follow it.<br>`momentary` bool false — A pressure plate that lets go when you step off it.<br>`enabled` bool true — Off makes it inert.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `SceneLoader` | Opens another scene when something walks in or a reaction asks, with a fade. | `scene` string "" — The scene file to open, project-relative: scenes/level2.json.<br>`fade` number 0.5 (0…60) — Seconds to fade out before the change. 0 cuts straight to it.<br>`fade_in` number 0.5 (0…60) — Seconds to fade back in after the change. 0 shows the new scene at once.<br>`fade_color` color [0,0,0,1] — The colour the picture fades through, RGBA 0..1.<br>`mode` enum `replace` — replace swaps everything for the scene; additive loads it under the ones loaded; swap loads it and unloads the scene this loader is in (a level door).<br>`on_enter` bool true — Open it when something matching walks into the box.<br>`size` vec3 [0.5,0.5,0.5] — Half-extents of that box in metres.<br>`offset` vec3 [0,0,0] — Where the box sits relative to the entity, in metres.<br>`filter_tag` string "player" — Only entities carrying this Tag set it off; empty lets anything.<br>`load_now` bool false — Set true from a reaction row to open the scene with no volume at all.<br>`enabled` bool true — Off makes it inert; a reaction row can enable it to arm the exit.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `SpriteAnimator` | Plays named clips of a Sprite's sheet and emits clip_end. | `state` string "" — Which clip is playing. Empty plays the first one.<br>`playing` bool true — Off freezes the sprite on the cell it is showing.<br>`speed` number 1 (0…20) — Multiplies every clip's FPS: 0.5 is half speed.<br>`clips` up to 8 Clip rows — Named runs of frames over the Sprite's sheet: up to 8.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Music` | The background track, with fade in, fade out and a crossfade when the track changes. | `track` string "" — The file to play, project-relative. Changing it while playing crossfades.<br>`volume` number 1 (0…4) — Linear gain once it is fully faded in.<br>`looping` bool true — Start again at the end.<br>`fade_in` number 1 (0…60) — Seconds to come up, and to cross over an old track.<br>`fade_out` number 1 (0…60) — Seconds to go down when Playing is turned off.<br>`playing` bool true — Off fades the track out and leaves it silent.<br>`bus` string "music" — Which mix bus it goes through (music by default). |
| `PlayerController` | Drives a CharacterBody from the input map: platformer, top-down, first- and third-person presets with tunable feel. | `preset` enum `platformer` — platformer runs and jumps in a side view; top_down is eight-way on the ground; first_person moves where you look; third_person moves relative to the way the character faces.<br>`speed` number 6 (0…100) — Top speed on the ground, metres per second.<br>`acceleration` number 40 (0.1…500) — How hard it gets up to speed, m/s squared. High is snappy, low is icy.<br>`air_control` number 0.6 (0…1) — The fraction of the acceleration available while airborne.<br>`jump_height` number 1.4 (0…50) — How high a full jump goes from standing, in metres.<br>`coyote_time` number 0.12 (0…1) — Seconds after walking off an edge that a jump still works.<br>`jump_buffer` number 0.12 (0…1) — Seconds before landing that a jump press still counts.<br>`variable_jump` bool true — Letting go early cuts the rise short, so a tap is a small hop.<br>`jump_cut` number 0.4 (0…1) — How much of the rise is left when the button is let go. 0.4 means a tap reaches under half the height.<br>`rotate_to_move` bool false — Turn the body to face where it is going (top_down and third_person).<br>`turn_speed` number 720 (0…3600) — Degrees per second the body turns to face its movement.<br>`look_sensitivity` number 180 (0…1440) — Degrees per second of turn at a full LookX.<br>`pitch_min` number -80 (-89…0) — How far down the view may tilt, in degrees.<br>`pitch_max` number 80 (0…89) — How far up the view may tilt, in degrees.<br>`enabled` bool true — Off leaves the character where it is: a cutscene, a menu.<br>`horizontal_action` string "Horizontal" — The input-map action that runs left and right. Rebind keys in project.json; change this only for a second player.<br>`vertical_action` string "Vertical" — The action that runs forward and back.<br>`jump_action` string "jump" — The action that jumps.<br>`look_x_action` string "LookX" — The action that turns the character.<br>`look_y_action` string "LookY" — The action that tilts the view.<br>`crouch_action` string "crouch" — The action that crouches while it is held, once the project's input map has it. Empty leaves CharacterBody.crouch to a script.<br>`crouch_speed` number 3 (0…100) — Top speed while crouched, metres per second.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Persist` | Marks an entity as part of a saved game: save writes all of its components, load puts them back. | `key` string "" — A label for this entity in the save file, so a person can read one. The save itself is keyed by entity id.<br>`active` bool true — Off leaves this entity out of the save entirely. |
| `SaveTrigger` | Saves the game (or loads it) when something walks into its box, and emits saved or loaded. | `slot` string "quick" — Which save slot to write or read. Empty is quick. Letters, digits, . - and _ only.<br>`mode` enum `save` — save writes the game to the slot; load reads it back.<br>`size` vec3 [0.5,1,0.5] — Half-extents of the box in metres.<br>`offset` vec3 [0,0,0] — Where the box sits relative to the entity, in metres.<br>`filter_tag` string "player" — Only entities carrying this Tag set it off. Empty is anything.<br>`cooldown` number 2 (0…600) — Seconds before it fires again, so standing in a save point writes one file and not sixty.<br>`now` bool false — Fire once right now, whoever is standing in it: the save-and-quit button.<br>`enabled` bool true — Off makes it an ornament.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Panel` | A box on a screen: a background, a border and somewhere to put the other widgets, arranged absolutely or as a column, a row or a grid, and scrolled when they are bigger than it is. | `color` string "" — The fill: a theme role (background, surface, text, accent, danger, muted) or #rrggbb. Empty is surface; none draws no background.<br>`border_color` string "" — A theme role or #rrggbb. Empty follows the fill; none draws no border.<br>`border` number 0 (0…64) — Border thickness in pixels at 1080p.<br>`radius` number -1 (-1…256) — Corner radius in pixels at 1080p; -1 takes the theme's.<br>`padding` number -1 (-1…256) — Inset for the children in pixels at 1080p; -1 takes the theme's.<br>`layout` enum `absolute` — absolute (every child places itself), column (stacked down), row (laid across) or grid (lines of cells).<br>`gap` number 8 (0…256) — Space between children in a column, a row or a grid, pixels at 1080p.<br>`across` int 0 (0…64) — A grid: how many cells side by side; 0 is as many as fit.<br>`justify` enum `center` — Where the children go when they do not fill a column, a row or a grid: center, start (top or left), end, or spread (evenly from edge to edge).<br>`scroll` enum `none` — Which ways it scrolls when its children are bigger than it is: none, vertical, horizontal or both.<br>`style` string "" — One of the theme's styles: its fill colour, picture and glow for each of those left unset here.<br>`image` string "" — A picture drawn over the fill and under the border: a project-relative path under assets/. Empty takes the style's.<br>`image_slice` number 0 (0…512) — The picture's border in its own pixels, kept unstretched at any size (nine-slice). 0 covers the box with the whole picture, cropped to keep its shape.<br>`glow` number 0 (0…64) — A soft light around the border (around the box when it has none), pixels at 1080p: a neon frame. 0 takes the style's.<br>`glow_color` string "" — The glow's colour: a theme role or #rrggbbaa. Empty is the style's, else the border's (the fill's without a border).<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [100,100] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `percent` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `percent` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw. |
| `Bar` | A bar that fills to show a number: a game variable, or a component field of an entity in the game (health, stamina, progress). Also as a ring, a pie, or the shade of a cooldown over an action's button. | `source` string "" — What the bar shows: {variable}, Component.field, or Name/Component.field of an entity in the GAME.<br>`min` number 0 — The value that reads as empty.<br>`max` number 100 — The value that reads as full.<br>`fill_color` string "" — The filled part: a theme role or #rrggbb. Empty is accent.<br>`color` string "" — What is behind it: a theme role or #rrggbb. Empty is surface; none draws nothing.<br>`direction` enum `left_to_right` — Which way it fills: left_to_right, right_to_left, bottom_to_top or top_to_bottom.<br>`radius` number -1 (-1…256) — Corner radius in pixels at 1080p; -1 takes the theme's.<br>`max_source` string "" — What reads as full when that is not one number, named as source is: Player/Health.max, {item.cooldown}. Empty takes max.<br>`shape` enum `bar` — bar, ring, pie, or sweep: a shade over its whole box that goes away the way a clock's hand does (a cooldown, over the picture of the skill).<br>`start` number 0 (-360…360) — A round one: where it begins, in degrees from the top, the way a clock goes.<br>`arc` number 360 (1…360) — A round one: how many degrees it goes round when full; 240 with start -120 is a gauge open at the bottom.<br>`thickness` number 0 (0…512) — How wide a ring is, in pixels at 1080p; 0 is a seventh of its size.<br>`style` string "" — One of the theme's styles for what is behind it: its fill, border and picture. The filled part takes <style>_filled, whose picture is uncovered as it fills. Empty takes none.<br>`anchor` enum `top_left` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `top_left` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [24,24] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [320,24] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool true — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw. |
| `Image` | A picture on a screen: a logo, an icon or a panel background, from a file under assets/. | `texture` string "" — The picture: a project-relative path under assets/, e.g. assets/textures/logo.png.<br>`fit` enum `contain` — stretch (fill, distorting), contain (the whole picture, no bigger than its file at 1080p) or cover (fill, cropping).<br>`tint` string "" — Multiplied into every pixel: a theme role or #rrggbbaa. Empty leaves the picture as it is.<br>`radius` number 0 (-1…256) — Corner radius in pixels at 1080p; -1 takes the theme's.<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [256,256] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw. |
| `Button` | A button on a screen: pressed, it runs its click rows, and a script hears it with no row at all: zigame.on("ui_click", function(event) if event.widget == "Play" then ... end end). It emits focus when the focus lands on it. Reachable by mouse, keyboard and gamepad. | `label` string "" — The words on it. @key looks the line up in strings.json; {name} shows a game variable.<br>`text_size` number 0 (0…512) — Text height in pixels at 1080p; 0 takes the theme's medium size.<br>`text_color` string "" — A theme role or #rrggbb. Empty is the theme's text colour.<br>`color` string "" — The fill: a theme role or #rrggbb. Empty is surface; none draws a text-only button.<br>`radius` number -1 (-1…256) — Corner radius in pixels at 1080p; -1 takes the theme's.<br>`enabled` bool true — Off greys it out: it cannot be focused and cannot be pressed.<br>`focusable` bool true — Off keeps it out of the keyboard and gamepad walk (a mouse-only control).<br>`style` string "" — One of the theme's styles (title, heading, hint, or the game's own): every field left unset here takes the style's. Empty takes the style named text (a Button: button) when the theme has one.<br>`glow` number 0 (0…64) — A soft light around the words, this many pixels wide at 1080p: neon lettering. 0 takes the style's (none without one).<br>`glow_color` string "" — The glow's colour: a theme role or #rrggbbaa. Empty is the style's, else the words' own colour.<br>`glow_strength` number 0 (0…4) — How bright the glow is: 1 is the default, 2 about twice as bright. 0 takes the style's (1 without one).<br>`icon` string "" — A picture beside its words, or alone when it has none: a project-relative path. In a list's row a {item.icon} may be in it.<br>`icon_side` enum `left` — Where the picture is to the words: left, right, above or below.<br>`icon_size` number 0 (0…1024) — How big the picture is, in pixels at 1080p; 0 goes by the words, or fills the button when there are none.<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [260,0] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Text` | Words on a screen, inside a box: wrapping, alignment, weight, outline and shadow. {name} shows a game variable and @key a line from strings.json. | `text` string "" — The words. {name} shows a game variable; @key looks the line up in strings.json.<br>`text_size` number 0 (0…512) — Text height in pixels at 1080p; 0 takes the theme's medium size.<br>`color` string "" — A theme role (text, accent, danger, muted) or #rrggbb. Empty is the theme's text colour.<br>`text_align` enum `center` — left, center or right inside the box.<br>`wrap` bool true — On wraps the words at the box's width; off keeps one line.<br>`overflow` enum `show` — What a line does that is wider than the box: show (it goes on past the edge) or dots (it is cut and ends in ...).<br>`rich` bool false — The words have marks in them: [b]bold[/b], [color=danger]red[/color], [size=40]big[/size], [style=epic]as the theme's style[/style], [icon=art/coin.png], [link=quest:12]a link[/link]. [[ writes one [.<br>`weight` enum `regular` — regular or bold.<br>`outline` number 0 (0…16) — Outline thickness in pixels at 1080p: what makes text readable over a bright scene.<br>`outline_color` string "" — The outline's and the shadow's colour: a theme role or #rrggbb. Empty is the background colour.<br>`shadow` number 0 (0…16) — Shadow offset in pixels at 1080p, down and to the right; 0 is none.<br>`font` string "" — sans (the UI face), mono (steady digits), or a project font's name from project.json.<br>`style` string "" — One of the theme's styles (title, heading, hint, or the game's own): every field left unset here takes the style's. Empty takes the style named text (a Button: button) when the theme has one.<br>`glow` number 0 (0…64) — A soft light around the words, this many pixels wide at 1080p: neon lettering. 0 takes the style's (none without one).<br>`glow_color` string "" — The glow's colour: a theme role or #rrggbbaa. Empty is the style's, else the words' own colour.<br>`glow_strength` number 0 (0…4) — How bright the glow is: 1 is the default, 2 about twice as bright. 0 takes the style's (1 without one).<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [80,20] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `percent` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `percent` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw. |
| `Screen` | The root of a ui/<name>.json screen: what it is called, whether it pauses the game and captures input, and what it draws over. It emits screen_shown and screen_hidden. | `name` string "" — What this screen is called: what show_screen and the Screens list name. Empty uses the file's own name.<br>`pauses_world` bool true — Freeze physics, behaviours and scripts while this screen is up.<br>`captures_input` bool true — Mute the game's own actions while this screen is up; the ui_ actions still reach it.<br>`order` int 0 — Which screen draws over which when two of one layer are up: higher is nearer the front.<br>`layer` enum `screen` — What it is always over and under, back to front: hud, window (a bag, a map), screen (a menu), dialog (a question), overlay (a message over everything).<br>`interactive` enum `none` — With captures_input off: none (a HUD), pointer (its buttons and lists answer the mouse while the game plays on), focus (also a pad's d-pad, A and B; the sticks stay the game's).<br>`focus` string "" — The widget the keys and a pad begin on, by its name: a list, a button, a panel (the first thing in it). Empty is the topmost thing on the screen.<br>`dim` number 0 (0…1) — Darken what is behind this screen by this much, 0 to 1.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Screens` | The game's list of screens: a name and a file each, which come up on start, and which one the pause action toggles. One per scene, like Variables. | `pause_screen` string "" — Which screen the pause action toggles; empty turns that off.<br>`pause_action` string "" — The action that toggles it (an action, never a key). Empty means pause.<br>`screens` up to 64 Screen rows — Every screen this game can show, and which come up when the scene starts. |
| `SaveSlots` | The saved games as buttons: every save newest first with Load and Delete (asked twice), or one Continue for the newest. It emits click after a slot's load is asked for, so a reaction row does the rest. | `mode` enum `list` — list shows every save, newest first, with Load and Delete; latest is one Continue button for the newest save, and takes no room when there is none.<br>`row_text` string "{slot} · {playtime}" — What a slot's button says: {slot}, {scene}, {playtime} and {when} come from the save; @key looks the line up in strings.json.<br>`empty_text` string "No saved games" — Shown in a list with no saves. Empty takes no room at all.<br>`delete_text` string "Delete" — The delete button on each row. Empty leaves it out: a list that only loads.<br>`confirm_text` string "Confirm" — What the delete button says once pressed; pressing it again deletes the save.<br>`prompt_text` string "Delete {slot}?" — What the row says while a delete waits for the second press. {slot} is the save's name.<br>`max_rows` int 4 (1…8) — At most this many saves are listed, newest first. There is no scrolling: a screen is a menu.<br>`row_height` number 0 (0…512) — A row's height in pixels at 1080p; 0 takes the theme's button height.<br>`gap` number 12 (0…128) — Space between rows, pixels at 1080p.<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [720,0] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Prefab` | Marks an entity as part of a prefab instance: which file, which instance and which of the prefab's entities it is. Written by make_prefab and instantiate; a saved scene stores the instance as one entry instead. | `source` string "" — The prefab file this instance was made from, e.g. prefabs/player.json. Set on the instance root only.<br>`root` entity none — The instance root this entity belongs to (itself, on the root).<br>`local` int 0 (0…) — This entity's id inside the prefab file: what the scene file's ids and overrides are keyed by. |
| `Environment` | The scene's sky (colour, gradient, HDRI or atmosphere; atmosphere_model full has a true sunset), its light and reflections, fog, air that light shines through (god rays), and sun shadows. One per scene. | `sky` enum `gradient` — color is one colour everywhere, gradient runs zenith to horizon to ground, hdri is a .hdr panorama, atmosphere is the light a planet's air scatters.<br>`sky_color` color [0.3,0.45,0.7,1] — The sky when Sky is color. Linear light, tone-mapped with the scene.<br>`zenith_color` color [0.06,0.16,0.45,1] — Gradient: the sky straight overhead.<br>`horizon_color` color [0.32,0.4,0.52,1] — Gradient: the sky at eye level. Fog of the same colour melts into it.<br>`ground_color` color [0.1,0.09,0.08,1] — Gradient: below the horizon, which the underside of everything reflects.<br>`hdri` string "" — Hdri: a Radiance .hdr panorama under assets/, e.g. assets/skies/dusk.hdr.<br>`hdri_rotation` number 0 (-360…360) — Hdri: turns the panorama about the vertical axis, in degrees.<br>`sky_intensity` number 1 (0…100) — Multiplies the whole sky: what you see, the light it throws and its reflections.<br>`ambient_intensity` number 1 (0…10) — Multiplies the soft light the sky throws on every surface. 0 leaves only the lights.<br>`reflection_intensity` number 1 (0…10) — Multiplies the sky's reflection in shiny and metal surfaces. 0 turns reflections off.<br>`fog` enum `none` — none, linear (from Fog Start to Fog End) or exponential (Fog Density per metre).<br>`fog_color` color [0.32,0.4,0.52,1] — The colour far things fade to. Match the horizon for a seamless distance.<br>`fog_start` number 10 (0…100000) — Linear fog: metres from the camera where it begins.<br>`fog_end` number 80 (0…100000) — Linear fog: metres from the camera where it is complete. Must be past Fog Start.<br>`fog_density` number 0.02 (0…10) — Exponential fog: how much it thickens per metre. 0.02 hides things ~150 m away.<br>`fog_height` number 0 (-100000…100000) — Exponential fog: the height in metres at which it has Fog Density.<br>`fog_height_falloff` number 0 (0…10) — Exponential fog: how fast it thins going up, per metre. 0 is the same at every height.<br>`shadow_quality` enum `high` — The sun's shadow: low (1024², one tap), medium (2048², 3x3 filter) or high (4096², 3x3 filter).<br>`shadow_memory` int 128 (0…4096) — How many megabytes of graphics memory shadows may use to draw faster while something moves among many things that stand still. The picture is the same with less. 0 uses none.<br>`shadow_lights` int 0 (0…64) — How many lamps and spot lights can have a shadow at once, up to 64. The ones that matter most in the picture come first. 0 is eight of each, or up to 16 in all where light bounces and the scene has more.<br>`contact_shadows` number 0 (0…5) — Small shadows where things touch, such as under a cup on a table: how many metres they reach. 0.3 suits a room, 0 is off.<br>`time_of_day` number 12 (0…24) — Atmosphere: the hour that places the sun. 6 rises in +X, 12 is overhead at the top of the world, 18 sets.<br>`day_length` number 0 (0…86400) — Atmosphere: seconds a whole day takes while playing. 0 holds the clock.<br>`sun_tilt` number 25 (-89…89) — Atmosphere: degrees the sun's path leans from straight overhead, toward +Z.<br>`sun_intensity` number 20 (0…1000) — Atmosphere: how bright the sunlight the air scatters is.<br>`atmosphere_height` number 0 (0…1000000) — Atmosphere: metres of air over the planet's ground. 0 is a tenth of its radius (60 km with no planet).<br>`atmosphere_density` number 1 (0…100) — Atmosphere: above 1 thickens the air, below thins it.<br>`bounced_light` enum `off` — Light goes on from surface to surface, live, without lightmaps or a ray tracing card. Turn it on for rooms, caves and streets, and give each a window or a lamp: they get only the light that comes in. Costs GPU time, and GPU memory: at low about 100 MB in Full HD, at high 180, in 4K 380.<br>`air` bool false — Fog in depth that light shines through: shafts of sun, cones under lamps. FogVolumes add to it.<br>`air_density` number 0.02 (0…10) — Fog per metre at and below Air Height. 0.02 is haze, 0.1 thick fog.<br>`air_color` color [1,1,1,1] — What the fog scatters. White keeps the colour of the light in it.<br>`air_height` number 0 (-100000…100000) — The height in metres up to which the fog is even; above, it thins.<br>`air_height_falloff` number 0.05 (0…10) — How fast the fog thins above Air Height, per metre. 0 never thins, and hides the sky.<br>`air_anisotropy` number 0.5 (-0.9…0.9) — How much light goes on ahead: 0 all around, 0.8 a bright halo toward the light.<br>`air_distance` number 100 (1…2000) — How far ahead shadows and lamps shine through the fog, in metres. Nearer is finer.<br>`air_ambient` number 1 (0…10) — Multiplies the sky's light in the fog.<br>`air_light` number 1 (0…100) — Multiplies the sun's and the lamps' light in the fog.<br>`air_noise` number 0 (0…1) — How ragged the fog is: 0 even, 1 with clear gaps.<br>`air_noise_size` number 12 (0.1…10000) — Metres across one patch of the noise.<br>`air_wind` vec3 [0,0,0] — Metres a second the noise drifts.<br>`atmosphere_model` enum `simple` — Atmosphere: simple, or full: true dusk and dawn, haze before far hills, a moon and stars.<br>`aerial_perspective` number 1 (0…10) — Full sky: how strong the haze in front of far things is.<br>`sun_size` number 0.53 (0.05…20) — Full sky: degrees across the sun and the moon. 0.53 is the real one.<br>`moon_phase` number 0.5 (0…1) — Full sky: 0 new, 0.25 half, 0.5 full (rises as the sun sets), 0.75 half.<br>`moon_intensity` number 1 (0…1000) — Full sky: multiplies the moonlight and the moon's face.<br>`stars` number 1 (0…100) — Full sky: how bright the stars are. 0 shows none. |
| `SubScenes` | The scenes loaded under this one whenever it is opened: the levels under a persistent scene that holds the player and the UI. One per scene, like Screens. | `scenes` up to 7 Scene rows — The scenes loaded under this one, additively, whenever it is opened: the levels under a persistent scene. |
| `Joint` | Holds this body to another one or to the world: fixed, ball, hinge, slider, distance or cone, with limits, springs, a motor and a break force. | `kind` enum `hinge` — fixed welds, point is a ball joint, hinge turns about the axis, slider moves along it, distance keeps two points apart, cone swings within a cone.<br>`target` entity none — The other body (an entity with a RigidBody). None holds this one to the world.<br>`anchor` vec3 [0,0,0] — Where the joint sits, in this entity's own space. A door's hinge is at its edge.<br>`axis` vec3 [0,1,0] — The hinge axis, the slider's direction or the cone's centre line, in this entity's own space.<br>`limited` bool false — Whether the limits below apply (hinge, slider, cone twist).<br>`limit_min` number -45 (-3600…3600) — Lowest angle in degrees (hinge, cone twist) or position in metres (slider), from where it starts.<br>`limit_max` number 45 (-3600…3600) — Highest angle in degrees or position in metres.<br>`cone_angle` number 45 (0…179) — Cone only: how far in degrees the body may swing off the axis.<br>`target_anchor` vec3 [0,0,0] — Distance only: the other end, in the target's own space, or a world position when there is no target.<br>`min_distance` number 0 (0…10000) — Distance only: the shortest the two ends may get, in metres.<br>`max_distance` number 0 (0…10000) — Distance only: the longest, in metres. Both 0 is a rod as long as the ends are apart at the start.<br>`spring_frequency` number 0 (0…1000) — Softness of the limits and of a distance joint, in hertz: 0 is rigid, 2 a lazy spring.<br>`spring_damping` number 0.5 (0…1) — How quickly the spring stops bouncing: 0 forever, 1 not at all.<br>`motor` enum `off` — Hinge and slider: off, turn at a velocity, or turn to a position and hold it.<br>`motor_target` number 0 (-100000…100000) — Velocity motor: degrees (or metres) per second. Position motor: the angle (or position) to hold.<br>`motor_max_force` number 0 (0…1000000000) — Strongest the motor may push, in newton-metres or newtons. 0 is as strong as it needs to be.<br>`friction` number 0 (0…1000000000) — Friction in a free hinge, slider or cone: a door that stays where it is pushed.<br>`break_force` number 0 (0…1000000000) — The force in newtons that snaps the joint (it emits broke). 0 never breaks.<br>`collide_connected` bool false — Whether the two bodies still collide with each other. Off suits chains and ragdolls.<br>`enabled` bool true — Off takes the joint out of the simulation without forgetting it. |
| `Buoyancy` | A body of water: every dynamic body reaching into its box floats (by the ratio Buoyancy), feels drag, and drifts with the flow. The surface is the top face, or with Follow Water the waves of the Water on the same entity. | `size` vec3 [5,1,5] — Half-extents of the water in metres. The surface is the top face.<br>`offset` vec3 [0,0,0] — The water's centre relative to this entity, in metres.<br>`buoyancy` number 1.5 (0…20) — Water density over the body's: 1 stays put, 2 floats half out of the water, 0.5 sinks.<br>`linear_drag` number 0.5 (0…100) — How hard moving through the water slows a body.<br>`angular_drag` number 0.05 (0…100) — How hard the water slows a body's spin.<br>`flow` vec3 [0,0,0] — The current in metres per second: what a floating body drifts with.<br>`enabled` bool true — Off drains the pool without deleting it.<br>`follow_water` bool false — The water is the Water on this entity: as wide and as deep, with its waves, its tide and its current, and Flow on top. Size and Offset are not used. |
| `Vehicle` | A car (two to eight wheels), motorcycle or tracked vehicle on this dynamic body: suspension, tyres, engine, automatic gearbox; driven from the input map or by setting throttle and steering. | `wheel_radius` number 0.4 (0.05…10) — Wheel radius in metres.<br>`wheel_width` number 0.3 (0.01…10) — Wheel width in metres.<br>`half_track` number 0.9 (0…20) — How far each wheel is from the centre line, in metres.<br>`front_axle` number -1.3 (-50…50) — Where the front wheels are along the car, in metres. Forward is -Z, so the front is negative.<br>`rear_axle` number 1.3 (-50…50) — Where the rear wheels are along the car, in metres.<br>`wheel_height` number 0 (-20…20) — Height of the top of the suspension relative to this entity, in metres.<br>`suspension_min` number 0.3 (0…10) — Shortest the suspension gets, fully compressed, in metres.<br>`suspension_max` number 0.5 (0…10) — Longest it gets, hanging free, in metres.<br>`suspension_frequency` number 1.5 (0.1…20) — Springiness in hertz: 1.5 is a road car, 3 a racer.<br>`suspension_damping` number 0.5 (0…1) — How fast the suspension stops bouncing, 0 to 1.<br>`max_steer_deg` number 30 (0…89) — How far the front wheels turn, in degrees.<br>`engine_torque` number 500 (0…1000000) — The engine's torque in newton-metres.<br>`max_rpm` number 6000 (1000…30000) — Top engine speed in revolutions per minute.<br>`drive` enum `rear` — Which wheels the engine turns: front, rear or all.<br>`brake_torque` number 1500 (0…1000000) — Brake torque per wheel at a full pedal, in newton-metres.<br>`handbrake_torque` number 4000 (0…1000000) — Handbrake torque on each rear wheel, in newton-metres.<br>`anti_roll` number 1000 (0…1000000) — Anti-roll-bar stiffness per axle in newtons per metre. 0 is none.<br>`max_tilt_deg` number 60 (1…180) — The most the car may pitch or roll, in degrees: it cannot flip past it. 180 turns the limit off.<br>`throttle` number 0 (-1…1) — The accelerator: 1 forward, -1 backward. Written every frame from Throttle Action unless that is empty.<br>`steering` number 0 (-1…1) — The wheel: -1 full left, 1 full right. Written from Steer Action unless that is empty.<br>`brake` number 0 (0…1) — The brake pedal, 0 to 1. Written from Brake Action unless that is empty.<br>`handbrake` number 0 (0…1) — The handbrake, 0 to 1. Written from Handbrake Action unless that is empty.<br>`throttle_action` string "Vertical" — The input-map action that drives Throttle. Empty leaves Throttle to a script.<br>`steer_action` string "Horizontal" — The action that drives Steering.<br>`brake_action` string "" — The action that drives Brake.<br>`handbrake_action` string "jump" — The action that drives Handbrake.<br>`wheel_front_left` entity none — An entity that draws the front-left wheel; physics moves it every step (its +Y is the axle).<br>`wheel_front_right` entity none — The entity that draws the front-right wheel.<br>`wheel_rear_left` entity none — The entity that draws the rear-left wheel.<br>`wheel_rear_right` entity none — The entity that draws the rear-right wheel.<br>`enabled` bool true — Off parks it: no engine and no wheels, just the body.<br>`layout` enum `car` — car steers with its wheels, motorcycle has two in line and leans into turns, tracked turns its left and right tracks (and turns on the spot).<br>`max_lean_deg` number 45 (0…80) — The most a motorcycle leans into a turn, degrees.<br>`wheels` up to 8 Wheel rows — Where the wheels are, two to eight of them. Empty: the layout's own (four for a car, two for a motorcycle, eight for tracks) from Half Track, the axles and Wheel Height. |
| `ReverbZone` | A room: while the listener stands in this box, world sounds (every bus but music and ui) ring with its reverb, fading in over Fade metres. | `size` vec3 [5,3,5] — Half-extents of the room in metres.<br>`offset` vec3 [0,0,0] — The room's centre relative to this entity, in metres.<br>`fade` number 1 (0…100) — Metres inside the room's faces over which it fades in. 0 is a hard edge.<br>`wet` number 0.35 (0…1) — How much of the reverb is heard, 0 to 1.<br>`room_size` number 0.6 (0…1) — How long the room rings: 0 is a cupboard, 1 a cathedral.<br>`damping` number 0.5 (0…1) — How quickly the ringing loses its highs: 0 is bright stone, 1 a furnished room.<br>`enabled` bool true — Off leaves the room dry without deleting the zone. |
| `AudioOcclusion` | This AudioSource is heard through walls: a physics ray from the listener finds what is in the way, and a blocked sound is quieter and muffled. | `volume` number 0.4 (0…1) — Gain while something solid is between the listener and the sound, 0 to 1.<br>`cutoff` number 1200 (20…20000) — Low-pass cutoff in hertz while blocked: how muffled a wall makes it. 20000 does not muffle.<br>`smoothing` number 0.1 (0…10) — Seconds to move between open and blocked, so a closing door fades.<br>`enabled` bool true — Off: heard as if nothing were ever in the way. |
| `BlendTree` | Blends several glTF clips by one or two parameters (a speed, a stick); Animator.clip names it to play it. | `name` string "Blend" — What Animator.clip is set to to play this tree (Blend).<br>`mode` enum `one_d` — one_d blends motions on a line by X; two_d on a plane by X and Y.<br>`x` number 0 (-1000…1000) — The parameter: where on the line (or across the plane) to blend — a speed, a stick.<br>`y` number 0 (-1000…1000) — The second parameter (two_d only).<br>`sync` bool true — Run every motion on one shared cycle, so clips of different lengths stay in step.<br>`phase` number 0 (0…1) — Where in the shared cycle the tree is (0..1). Advances while playing.<br>`motions` up to 8 Motion rows — The clips and where each sits on the line or plane: up to 8. |
| `FootIk` | Two-bone IK that plants a skinned character's feet on the ground under them (a raycast per foot). | `left_foot` string "" — The left foot's joint name in the glTF file (its parent is the knee, the knee's the hip). Empty: none.<br>`right_foot` string "" — The right foot's joint name in the glTF file. Empty: none.<br>`ray_up` number 0.5 (0…10) — How far above the animated foot the ground cast starts, in metres: the highest step a foot climbs onto.<br>`ray_down` number 0.5 (0…10) — How far below the animated foot the ground cast reaches, in metres.<br>`weight` number 1 (0…1) — How much of the IK is applied: 0 plays the clip untouched, 1 plants the feet.<br>`enabled` bool true — Off plays the clip untouched. |
| `Morph` | Sets a glTF mesh's morph-target (blend shape) weights, by index or by the file's target names: added to its clip's, or instead of them. | `weights` vec4 [0,0,0,0] — Weights of the mesh's morph targets 0, 1, 2 and 3 (usually 0..1).<br>`more_weights` vec4 [0,0,0,0] — Weights of morph targets 4, 5, 6 and 7.<br>`replace` bool false — Off: added to the clip's (or the file's) weights. On: these are the weights.<br>`named` string "" — Weights by the file's target names, any target: name=weight pairs, e.g. blink=1 happy=0.5 (a bare name is 1). A part without the name is left alone. |
| `Lod` | Simpler meshes for the MeshRenderer beside it as the camera moves away, and nothing past a distance. | `mesh1` string "" — Drawn instead of the MeshRenderer's mesh from Distance 1 on: a primitive or assets/x.glb (#Node). Empty keeps the nearer mesh.<br>`distance1` number 20 (0…100000) — Metres from the camera where Mesh 1 takes over.<br>`mesh2` string "" — Drawn from Distance 2 on. Empty keeps the nearer mesh.<br>`distance2` number 50 (0…100000) — Metres from the camera where Mesh 2 takes over.<br>`cull_distance` number 0 (0…100000) — Past this many metres nothing is drawn, shadow included; 0 never hides it. |
| `Decal` | A picture projected down its box onto the opaque surfaces in it: scorch marks, posters, puddles. | `texture` string "" — A PNG or JPEG under assets/; empty projects a plain rectangle of Color.<br>`color` color [1,1,1,1] — Multiplies the texture, RGBA 0..1; alpha scales the opacity.<br>`size` vec3 [1,1,1] (0.001…10000) — The projection box in metres: X width, Z height (texture top at -Z), Y how deep it reaches down its local -Y.<br>`blend` enum `alpha` — alpha paints over the surface; multiply darkens the lit surface (dirt, scorch marks).<br>`normal_fade` number 0.5 (0…1) — 0 projects onto every surface in the box; 1 fades out surfaces turned away from the projection axis.<br>`order` int 0 — Draw order among decals: higher lands on top where two overlap.<br>`lit` bool false — The light falls on it, and a Material beside it gives it a normal, roughness, metal and glow map; off, it is as bright by night as by day.<br>`only_parent` bool false — Lies on the nearest parent with a mesh and what hangs under that, never on what else is in its box: a number on a moving car.<br>`fade_distance` number 0 (0…100000) — Metres from the camera at which it is gone, faded over the last fifth; 0 never fades. |
| `Light2D` | A light for sprites and tile maps; the first one turns 2D lighting on for the scene. | `kind` enum `point` — point (at the entity, fading to Radius) or ambient (the same light on every sprite).<br>`color` color [1,1,1,1] — RGBA 0..1, linear light.<br>`intensity` number 1 (0…100) — Multiplies the colour; 0 turns the light off.<br>`radius` number 5 (0.01…10000) — Metres the point light reaches.<br>`falloff` number 2 (0.1…16) — How it fades to the edge: 1 linear, 2 softer at the rim, higher a tighter pool.<br>`height` number 1 (0…1000) — Metres above the sprite plane: how steeply it rakes across a normal map. |
| `SpriteLighting` | A normal map for the Sprite or Tilemap beside it under 2D lights, or its way out of them. | `normal_map` string "" — A tangent-space normal map (PNG or JPEG under assets/, green up) laid out like the sprite's texture; empty lights it flat.<br>`normal_strength` number 1 (0…2) — How strongly the normal map bends the light: 0 flat, 1 as painted.<br>`lit` bool true — Off: ignores every Light2D and draws unlit. |
| `Terrain` | Ground over a square, from fractal noise or from a 16-bit height map up to 8 x 8 km, drawn with any material. | `size` number 64 (0.1…100000) — Side of the square in metres, centred on the entity.<br>`resolution` int 64 (2…256) — Vertices along each side (2..256); 64 is about 8,000 triangles.<br>`height` number 8 (0…10000) — Metres from the lowest valley to the highest peak, at most.<br>`frequency` number 0.05 (0.0001…100) — Features per metre: 0.05 is a hill every twenty metres.<br>`octaves` int 5 (1…8) — Layers of detail, each twice as fine and half as tall.<br>`seed` int 1 — Which landscape: another seed, other hills.<br>`material` string "ground" — A preset, #rrggbb, a PNG or JPEG under assets/ or a material file, as for a MeshRenderer.<br>`cast_shadows` bool true — Whether the hills cast shadows.<br>`receive_shadows` bool true — Whether other objects' shadows fall on it.<br>`heightmap` string "" — Heights from a file instead of the noise: a 16-bit grey PNG, a raw .r16, or tiles as land/tile_{x}_{y}.r16, up to 8193 x 8193. Black stands at the entity, white Height metres over it; Size is the side in metres. |
| `Water` | A rectangle of moving water, lit and see-through, its waves driven by the scene clock. With Clarity it has depth, foam at its shores and light on its floor. | `size` vec2 [20,20] (0.01…100000) — Width (X) and length (Z) in metres, centred on the entity.<br>`resolution` int 64 (2…256) — Vertices along each side (2..256).<br>`color` color [0.05,0.3,0.45,0.8] — Linear RGB and opacity: below 1 the water is see-through.<br>`wave_height` number 0.2 (0…100) — Metres from the lowest trough to the highest crest; 0 is still water.<br>`wave_length` number 6 (0.05…10000) — Metres from crest to crest of the largest wave.<br>`wave_speed` number 1.2 (0…1000) — How fast the waves travel, metres per second.<br>`direction` number 0 (-360…360) — Which way the largest wave travels, degrees about Y (0 is +X).<br>`roughness` number 0.08 (0…1) — 0 a mirror, 1 matte.<br>`clarity` number 0 (0…1000) — Metres down one sees through it: 0.5 a muddy pond, 4 a lake, 20 a tropical sea. Above 0 the water has depth, bends what is under it, foams at its shores and throws light on its floor, and costs the graphics card much more; 0 is one flat colour.<br>`foam` number 0.6 (0…1) — How much foam lies along its shores and round what stands in it; still water has none, whatever this says. Needs Clarity.<br>`foam_width` number 0.35 (0.01…100) — Metres of depth the foam at a shore goes out to. Needs Clarity.<br>`chop` number 0.35 (0…1) — The small waves the wind draws over the large ones, along Direction: 0 glassy, 1 a fresh wind. Needs Clarity.<br>`caustics` number 0.6 (0…1) — How strongly the sun's light, gathered by the small waves, plays on its floor. Needs Clarity, Chop and a sun.<br>`ripples` number 1 (0…4) — How strongly whoever wades, swims or falls into it stirs it: rings, foam, splashes and the drops that run off them. 0 leaves it alone. Needs Clarity.<br>`ripple_area` number 16 (4…400) — Metres along the square round the camera in which it is stirred: 16 for people and animals, 60 for ships, whose rings are coarser. Needs Ripples.<br>`wetness` number 0.6 (0…1) — How dark what it wets is: the ground under it and a strip over its edge, as high as its waves run up. Needs Clarity.<br>`depth` number 50 (0…100000) — Metres of water under the surface: a camera in it sees as one does under water, a deeper one is in the dry again (a cellar under a lake). 0 is a surface with no water in it. Needs Clarity.<br>`tide` number 0 (0…1000) — Metres from low water to high water: the surface rises and falls by it with the scene's clock. A script or a Mover can move the entity up and down instead.<br>`tide_time` number 600 (1…100000) — Seconds from one high water to the next.<br>`current` vec2 [0,0] (-100…100) — Metres a second along this entity's X and Z that its foam and small waves drift, and what floats in a Buoyancy with Follow Water on the same entity.<br>`shader` string "" — A WGSL file under assets/shaders/ with fn water(in: Water) -> vec4<f32>, fn water_height(at: vec2<f32>) -> f32, or both. Needs Clarity. Empty is the engine's own water.<br>`shader_texture1` string "" — First picture for the water's shader (PNG or JPEG under assets/). Empty is white.<br>`shader_texture2` string "" — Second picture for the water's shader (PNG or JPEG under assets/). Empty is white.<br>`shader_reach` vec2 [0,0] (0…10000) — How far under and over its rest fn water_height may put the surface, in metres. The tighter, the faster it is found. 0 and 0 is as far as Wave Height goes.<br>`shader_values` up to 32 numbers — Numbers the water's shader reads as water_value(0) through water_value(31). Missing values are zero. |
| `ReflectionProbe` | A local reflection captured at the entity, reflected instead of the sky by what stands in its box. | `size` vec3 [10,10,10] (0.01…100000) — The box of influence in metres, centred on the entity: entities inside it reflect this probe.<br>`intensity` number 1 (0…100) — Multiplies the reflection.<br>`resolution` int 128 (16…512) — Pixels a side of each captured cube face (16..512).<br>`realtime` bool false — Capture every frame (six extra renders a frame), not only when the probe changes. |
| `Occluder` | Marks an opaque cube or plane (a wall, a floor) as hiding what is behind it from the draw lists. | `enabled` bool true — Off: hides nothing from the draw lists (it still draws). |
| `Planet` | A round world generated from a seed and a generator graph, streamed in chunks around the camera; digs, fills and smooths are an edit log saved with the project. | `radius` number 200 (1…100000) — The nominal radius in metres, before the surface is displaced.<br>`seed` int 1 — Which planet: another seed, another world from the same graph.<br>`max_height` number 20 (0…10000) — Metres the graph's surface value 1 stands for: the highest peak above the nominal radius.<br>`graph` string "" — The generator graph file, assets/<name>.gen.json; empty is the engine's earth-like default.<br>`edits` string "" — The edit log file, assets/<name>.edits.json: every dig, fill and smooth, replayed on load.<br>`resolution` int 16 (8…32) — Cells along a chunk's side (8..32).<br>`detail` int 5 (0…8) — Octree levels below the root (0..8); each halves the finest chunk.<br>`lod_distance` number 1.5 (0.5…8) — A chunk splits while the camera is closer than this many chunk sizes.<br>`seamless` bool false — Join chunks of different detail into one surface, with no band where they meet.<br>`material` string "ground" — What a biome the graph names no material for is drawn with, as for a MeshRenderer.<br>`cast_shadows` bool true — Whether the terrain casts shadows.<br>`receive_shadows` bool true — Whether other objects' shadows fall on it.<br>`collision` bool true — The streamed chunks are static collision in the physics world (3D).<br>`structures` string "" — A tile set, assets/<name>.wfc.json: ruins placed by rule from the seed. Empty places none. |
| `TerrainVolume` | A flat box of ground to dig holes, tunnels and caves in, from a seed and a graph; `cuts_terrain` sets it into a height-mapped Terrain. | `size` vec3 [96,32,96] — The box in metres (x, y, z), centred on the entity; the ground is at half its height.<br>`seed` int 1 — Which terrain: another seed, another ground from the same graph.<br>`max_height` number 8 (0…10000) — Metres the graph's surface value 1 stands for: the highest hill above the ground plane.<br>`graph` string "" — The generator graph file, assets/<name>.gen.json; empty is the engine's default.<br>`edits` string "" — The edit log file, assets/<name>.edits.json: every dig, fill and smooth, replayed on load.<br>`resolution` int 16 (8…32) — Cells along a chunk's side (8..32).<br>`detail` int 4 (0…8) — Octree levels below the root (0..8); each halves the finest chunk.<br>`lod_distance` number 1.5 (0.5…8) — A chunk splits while the camera is closer than this many chunk sizes.<br>`seamless` bool false — Join chunks of different detail into one surface, with no band where they meet.<br>`cuts_terrain` bool false — Set into the height-mapped Terrain under it, for a cave or a hole in a landscape: the ground stays the map's until you dig, fill or carve it.<br>`material` string "ground" — What a biome the graph names no material for is drawn with, as for a MeshRenderer.<br>`cast_shadows` bool true — Whether the ground casts shadows.<br>`receive_shadows` bool true — Whether other objects' shadows fall on it.<br>`collision` bool true — The streamed chunks are static collision in the physics world (3D).<br>`structures` string "" — A tile set, assets/<name>.wfc.json: ruins placed by rule from the seed. Empty places none. |
| `Outline` | An inked line around the mesh (an inverted hull): a width in screen pixels, one colour, thinned by the vertex colours' alpha when asked. | `enabled` bool true — Off: no line is drawn.<br>`width` number 2 (0…32) — Line width in pixels at 1080p (scaled with the picture's height).<br>`color` color [0,0,0,1] — The line's colour (linear RGB).<br>`vertex_alpha_width` bool false — Multiply the width by each vertex's COLOR_0 alpha (a glTF mesh's vertex colours), so a painted alpha thins or removes the line. |
| `FaceShading` | Anime face shadows on a toon head: an SDF shadow map, its threshold swept by the light's angle around the head, replaces N.L on this mesh. | `enabled` bool true — Off: the face is lit by N.L like any toon surface.<br>`texture` string "" — Grey PNG or JPEG under assets/: each texel is the light angle (0..1 for 0..180 degrees from the front toward the head's +X side, the way u runs) at which it falls into shadow. Empty = N.L.<br>`head` entity none — The entity whose axes are the head's: +Z forward (the way a glTF model faces), +X the side u runs toward; unset = this entity.<br>`softness` number 0.02 (0…0.5) — How soft the shadow's edge is (0 = a hard line). |
| `HitFlash` | A per-entity emissive flash with decay: set strength to 1 on a hit and it fades on its own. | `color` color [1,1,1,1] — The flash's colour (linear RGB), added to the emission times Strength.<br>`strength` number 0 (0…10) — How much of the colour is added right now; set to 1 on a hit. Fades to 0 by Decay per second.<br>`decay` number 6 (0…100) — How much Strength loses per second. |
| `PlayerSlot` | Marks the entity player N drives: the input slot its script reads and the one a network peer is assigned. | `slot` int 1 (1…16) — Which player drives this entity, from 1: the slot zigame.input.player(n) reads and a network peer is given. |
| `Fighter` | A character in a fight: its moves come from a *.moves.json file (the format: .zigame/fighting/moves.md), a FightStage steps it frame by frame. | `moveset` string "" — Project-relative moves file, e.g. assets/fighters/juniper.moves.json: its boxes, frames and commands. Every key is in .zigame/fighting/moves.md.<br>`player` int 1 (1…8) — Which player drives this fighter.<br>`input_prefix` string "" — Put before every action name it reads: p2_ reads p2_left, p2_light and so on, so two players share one keyboard.<br>`turn_model` bool true — Turn the entity to face its opponent (a model that faces +Z). Turned, not mirrored: facing left, it shows its other side.<br>`health` int 0 (0…1000000) — Health left. Set from the moveset at each round's start; the fight writes it every frame (bind a Bar to it).<br>`meter` int 0 (0…1000000) — Super meter. Hits fill it; a super spends it.<br>`combo` int 0 (0…1000) — Hits taken in the current combo (the fight writes it).<br>`action` enum `idle` — What the fighter is doing now (the fight writes it): idle, walking, crouching, jumping, attacking, in hitstun or blockstun, knocked down, landing, thrown, KO. |
| `FightStage` | Two Fighters, the stage they stand on (walls, the camera's reach, start marks) and the rounds: timer, wins, phase. How to build a fight: .zigame/recipes/fighting.md. | `fighter_a` entity none — The fighter who starts on the left.<br>`fighter_b` entity none — The fighter who starts on the right.<br>`half_width` number 4.5 (1…100) — The walls, this many metres either side of the stage's origin.<br>`max_distance` number 3.5 (0.5…100) — The farthest apart the fighters may be (what the camera can frame), in metres.<br>`start_distance` number 2.4 (0.2…100) — How far apart the fighters start each round, in metres.<br>`round_seconds` int 99 (0…999) — Seconds in a round; 0 has no timer.<br>`rounds_to_win` int 2 (1…9) — Rounds a fighter needs to win the match.<br>`intro_frames` int 60 (0…600) — Frames at the marks before a round starts (60 is a second).<br>`outro_frames` int 120 (0…1200) — Frames the round's result shows before the next one.<br>`time_left` int 99 (0…999) — Seconds left in the round (the fight writes it; bind a Text to it).<br>`round` int 1 (1…99) — The round being fought (the fight writes it).<br>`wins_a` int 0 (0…9) — Rounds fighter A has won.<br>`wins_b` int 0 (0…9) — Rounds fighter B has won.<br>`phase` enum `intro` — Where the match is: intro, fight, round_over, match_over (the fight writes it).<br>`training` bool false — Training mode: no timer, health refilled after every combo, fighter B driven by Dummy, the frame advantage measured.<br>`dummy` enum `player` — Who drives fighter B in training: player (player two), stand, crouch, jump, block_all, record (player two drives it and it is kept), playback (the recording, looping).<br>`advantage` int 0 (-200…200) — Training: the last hit's or block's frame advantage for the attacker; positive means the attacker acts first (the fight writes it). |
| `FightCamera` | Frames both fighters of a FightStage, pulls back as they separate, shakes on hits and cuts to a close shot for supers. It goes on the camera, and follows no jump. | `stage` entity none — The FightStage whose fighters it frames.<br>`distance` number 3.2 (0.5…50) — Metres in front of the stage's plane when the fighters are close.<br>`max_distance` number 6.5 (0.5…100) — The farthest back it pulls, in metres.<br>`zoom` number 0.6 (0…5) — Extra metres back for every metre the fighters are apart.<br>`height` number 1.3 (-10…50) — Height of the camera above the stage's origin.<br>`look_height` number 1 (-10…50) — Height of the point between the fighters it looks at. Fixed: it does not rise with a jump.<br>`follow` number 12 (0…120) — How quickly it catches up (share of the gap per second; 60 or more snaps).<br>`shake` number 0.006 (0…0.2) — Metres it shakes per frame of a hit's hit-stop; 0 never shakes.<br>`cinematic` bool true — Cut to a close shot of the fighter who starts a super.<br>`cinematic_offset` vec3 [1.1,1.3,1.6] — The close shot relative to that fighter: forward, up, and toward the camera's side, in metres. |
| `ActiveRagdoll` | On a ragdoll's root, or a skinned character with a Ragdoll: its joints chase a pose (the character's: its clips) and a balance controller keeps it standing; limp turns both off. | `strength` number 1 (0…2) — How hard every joint chases its pose: 0 is limp, 1 normal, 2 stiff.<br>`max_torque` number 20 (0…100000) — The torque one joint may use at strength 1, in newton-metres.<br>`frequency` number 4 (0.1…30) — How quickly a joint reaches its pose, in hertz: 2 is soft, 6 snappy.<br>`balance` number 1 (0…2) — How hard the pelvis is kept over the feet and upright: 0 off, 1 normal, 2 planted.<br>`limp` bool false — Go limp: no motors, no balance, an ordinary ragdoll. Off again and it stands back up. |
| `Grab` | On a ragdoll's hand: holds what it touches (or reaches for a target) with a grip that tears past a force. | `grab` bool false — Hold on to what the hand touches (or to the target). Off lets go.<br>`target` entity none — The one thing to reach for and hold. None grabs whatever the hand touches.<br>`reach` bool true — Aim the arm at the target through the root's ActiveRagdoll (two-bone IK).<br>`break_force` number 400 (0…1000000000) — The force in newtons that tears the grip loose. 0 never lets go. |
| `Breakable` | Past a threshold impulse, its body and mesh become one dynamic piece per node of a pre-fractured glTF; broke fires. | `pieces` string "" — The glTF whose nodes are the fragments (assets/wall.glb): each becomes a dynamic convex body drawing that node.<br>`threshold` number 10 (0…1000000000) — The impulse in newton-seconds that breaks it (a 4 kg ball at 5 m/s is 20).<br>`piece_mass` number 1 (0.001…100000) — Each piece's mass, in kilograms.<br>`despawn_after` number 8 (0…3600) — Seconds after which the pieces are removed; 0 keeps them.<br>`scatter` number 0.5 (0…1) — The share of the hit's impulse handed on to the pieces: 0 drops them, 1 throws them.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Rope` | A rope from this entity to a target: jointed links built at Play and drawn as tubes; its length winches live. | `target` entity none — The entity the far end holds (one with a RigidBody), or none for a rope that hangs free.<br>`anchor` vec3 [0,0,0] — Where the rope hangs from, in this entity's own space.<br>`target_anchor` vec3 [0,0,0] — Where it holds the target, in the target's own space.<br>`length` number 3 (0.05…1000) — How long it is, in metres. Change it while playing to winch in or pay out.<br>`winch_speed` number 1 (0.01…100) — How fast the winch pays rope in or out toward Length, in metres per second.<br>`segments` int 8 (1…32) — How many links it is built from (1 to 32): more bends smoother and costs more.<br>`radius` number 0.03 (0.005…1) — The rope's radius, in metres.<br>`mass` number 1 (0.001…10000) — The whole rope's mass, in kilograms.<br>`stiffness` number 0 (0…100) — Softness of the links, in hertz: 0 rigid, 4 a springy cable.<br>`material` string "" — The material the links are drawn with (a preset, #rrggbb or a PNG); empty is black.<br>`enabled` bool true — Off takes the rope away; on again rebuilds it. |
| `ImpactSound` | Plays a clip per hit past a threshold, by material pair, louder and lower the harder the hit. | `material` string "" — What the body is made of, for the pair table (wood, stone, metal); empty is default.<br>`clip` string "" — The sound under assets/ when no pair row applies; empty plays nothing of its own.<br>`threshold` number 0.5 (0…1000000) — The impulse in newton-seconds below which a touch is silent.<br>`max_impulse` number 20 (0.001…1000000) — The impulse at which the sound is at full volume and its lowest pitch.<br>`volume` number 1 (0…4) — The volume at the hardest hit.<br>`pitch_low` number 0.85 (0.1…4) — The pitch at the hardest hit (lower sounds heavier).<br>`pitch_high` number 1.15 (0.1…4) — The pitch at the softest hit that still plays.<br>`cooldown` number 0.15 (0…10) — Seconds before this body may sound again, so a bounce is not two hits.<br>`bus` string "" — The mix bus it plays on; empty is sfx.<br>`pairs` up to 6 Pair rows — The table per material pair: what plays when this body meets one of the named materials (either body's table may hold the row). |
| `FloatingOrigin` | Keeps the playing world near zero for 32-bit floats: past a threshold the origin moves by whole cells to the camera and every root entity shifts back. One per scene. | `enabled` bool true — Keep the playing world near zero: re-centre when the focus strays past the threshold.<br>`focus` entity none — The entity the world is kept centred on; empty is the active camera.<br>`threshold` number 1024 (16…1000000) — Metres from zero, on any axis, the focus may reach before the origin moves to it.<br>`cell` number 512 (1…1000000) — The origin moves in whole cells of this many metres; a power of two keeps whole-metre positions exact.<br>`origin_x` int 0 — Where the origin is along X, in cells: a world position is origin x cell + the Transform's.<br>`origin_y` int 0 — Where the origin is along Y, in cells.<br>`origin_z` int 0 — Where the origin is along Z, in cells.<br>`shifts` int 0 — How many times the origin has moved while playing. |
| `Crowd` | Up to a million units outside the ECS, walking a flow field to every entity tagged target_tag. | `capacity` int 10000 (1…1000000) — The most units alive at once (1 to 1,000,000); sizes the rows once.<br>`spawn_at_start` int 0 (0…1000000) — Units spawned when the crowd is made, in a disc of Spawn Radius around the entity.<br>`spawn_radius` number 5 (0…10000) — Metres around the entity the starting units are spread over.<br>`region_size` number 100 (1…8192) — Side of the square the crowd lives on, in metres, centred on the entity.<br>`cell_size` number 1 (0.25…16) — Flow-field cell in metres: finer steers closer to walls and costs more.<br>`tick_rate` number 30 (1…120) — Simulation steps per second; 30 is the lockstep rate.<br>`speed` number 3 (0…100) — Metres per second on flat ground.<br>`radius` number 0.4 (0.05…10) — Half a unit's width in metres; two units closer than two radii push apart.<br>`separation` number 1 (0…10) — How hard units push apart; 0 lets them overlap.<br>`climb_density` number 6 (0.1…1000) — Units per square metre over which units start to climb.<br>`climb_height` number 3 (0…100) — The most a unit climbs in metres; 0 never climbs. A dense swarm crosses a wall lower than this.<br>`climb_speed` number 1.5 (0…50) — Metres per second a unit climbs, and comes back down.<br>`max_slope` number 1 (0.05…100) — Rise per metre from which ground is a wall to the crowd.<br>`health` number 1 (0.001…1000000) — A new unit's health; crowd_damage takes it away and a unit at 0 dies.<br>`target_tag` string "" — The units walk to every entity whose Tag is this word; empty stands still.<br>`avoid_layers` string "" — Collision layers whose static colliders block the crowd, comma separated; empty is every layer.<br>`mesh` string "cube" — The primitive each unit is drawn as: cube, sphere, cylinder, cone, torus.<br>`material` string "orange" — The material every unit wears: a preset name or #rrggbb.<br>`unit_height` number 0.8 (0.05…50) — How tall a unit is drawn, in metres.<br>`seed` int 1 (0…4294967295) — The spawn placement stream: another seed, another spread.<br>`attack_damage` number 0 (0…1000000) — Health a unit in reach of an attackable takes off it per second; 0 never attacks.<br>`attack_range` number 0.6 (0…100) — Metres from an attackable's edge (its collider's footprint) a unit attacks from.<br>`attack_tags` string "" — What the units attack: entities with a Health whose Tag is one of these, comma separated; empty is the target tag.<br>`followers` int 0 (0…15) — Visual-only units drawn around each simulated one (0 to 15): they trail and bob, are placed on the GPU and never simulated.<br>`impostor_distance` number 0 (0…100000) — Metres from the camera past which a unit is drawn as a card baked from its mesh; 0 never. Far crowds cost a fraction.<br>`model` string "" — A skinned glTF each unit is drawn as (assets/x.glb), its clips baked to vertex animation; empty draws Mesh.<br>`walk_clip` string "" — The Model's clip a moving unit plays at its own walk phase; empty is the file's first clip.<br>`idle_clip` string "" — The Model's clip a still unit plays; empty plays the walk clip.<br>`look` enum `material` — What each unit wears: material (Material on every unit) or model (the Model's own colours, metal and glow, vertex by vertex).<br>`lod_model` string "" — A lower-poly glTF with the Model's rig and clips, drawn instead of it past LOD Distance: the same frames and scale, fewer triangles. Empty draws the Model up to the cards.<br>`lod_distance` number 0 (0…100000) — Metres from the camera past which a unit is drawn as the LOD Model; 0 never. Cards still start at Impostor Distance.<br>`attack_clip` string "" — The Model's clip a unit plays while it stands within Attack Range of something it attacks; empty never.<br>`climb_clip` string "" — The Model's clip a unit plays while it has climbed onto the pile, more than a quarter of its height up; empty never. |
| `CrowdWaves` | A spawn point: sends a crowd's units in growing waves on a schedule, deterministically, on the crowd's own clock. | `crowd` entity none — The entity with the Crowd these waves join; unset is the scene's first crowd.<br>`enabled` bool true — Whether the schedule runs; off holds it where it is (a game turns it on at start).<br>`count` int 200 (0…1000000) — Units in the first wave, spread round this entity.<br>`growth` int 0 (0…1000000) — Units each later wave adds to the one before.<br>`interval` number 30 (0.1…3600) — Seconds between two waves.<br>`next_in` number 5 (0…3600) — Seconds until the next wave: authored, the first wave's delay; while playing, the countdown.<br>`radius` number 5 (0…1000) — Metres round this entity a wave is spread over.<br>`waves` int 0 (0…100000) — How many waves come; 0 never stops.<br>`wave` int 0 (0…100000) — Waves sent so far: what a HUD shows and a win condition reads. |
| `Replicated` | Part of a networked game's shared state: the host sends what changed (fields named, velocity) to every client. | `fields` string "" — What the host sends: components (Transform) or single fields (Rope.length), comma-separated. Empty is Transform.<br>`velocity` bool true — Send the physics body's velocity too: clients extrapolate with it and correct their own player by it.<br>`priority` number 1 (0…100) — How much this entity matters next to the others when a snapshot is full; nearer the player and longer unsent count too.<br>`precision` number 0.001 (0.0001…1) — The step a position is sent in, metres: 0.001 is a millimetre.<br>`relevance` number 0 (0…100000) — How far from a client's player this is sent at all, metres; 0 is always (the score, a round timer), or the project's own number. Farther, that client does not have it: it leaves and comes back whole when near.<br>`audience` enum `everyone` — Who is told of it: everyone, its team, its party (Team), only the player it belongs to, or whoever is told of one of its parts (a ragdoll's root).<br>`sight` bool false — Told only to a client whose player could see it: no wall between them. Team mates always have it.<br>`always` bool false — Told wherever the player is: no distance, room or wall keeps it back (the score, a round timer).<br>`rate` number 0 (0…30) — Times a second it is sent at most; 0 is every snapshot (30). A client draws it that much later, so it still moves smoothly. |
| `Levels` | The game's levels in play order, each a scene loaded under this one; start_level, complete_level and leave_level move between them, and the player's progress (unlocked, best time, best score) is kept in the save folder. One per game, on the start scene, like Screens. | `unlock` enum `in_order` — in_order opens each level once the one before it is completed; all opens every level from the start.<br>`score_variable` string "" — The game variable a completed level records as its score (higher is better, the best is kept). Empty records none.<br>`menu_screen` string "title" — Shown when the player leaves a level, after every other screen comes down. Empty shows nothing.<br>`hud_screen` string "hud" — Shown when a level starts, after every menu comes down. Empty shows nothing.<br>`complete_screen` string "level_complete" — Shown when a level is completed. Empty shows nothing.<br>`finished_screen` string "" — Shown instead of the complete screen when the LAST level is completed. Empty uses the complete screen.<br>`levels` up to 16 Level rows — The levels in the order a player plays them; each is a scene loaded under this one.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `LevelSelect` | The game's levels as buttons, in play order: an open level starts when pressed, a locked one is greyed out, a completed one shows its best time. It emits click after the level's start is asked for, so a reaction row can add a sound. | `row_text` string "{number}. {name}" — What an open level's button says: {number}, {name}, {best_time}, {best_score} and {scene} come from the level; @key looks the line up in strings.json.<br>`done_text` string "{number}. {name} - best {best_time}" — What a completed level's button says, with the same {number}, {name}, {best_time}, {best_score} and {scene}.<br>`locked_text` string "{number}. Locked" — What a locked level's button says; a locked level is shown greyed out and cannot be pressed.<br>`max_rows` int 8 (1…16) — At most this many levels are listed, in play order. There is no scrolling: a screen is a menu.<br>`row_height` number 0 (0…512) — A row's height in pixels at 1080p; 0 takes the theme's button height.<br>`gap` number 12 (0…128) — Space between rows, pixels at 1080p.<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [720,0] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Setting` | One of the player's options: a volume (volume.music) or the render scale as a bar left and right move, the full-screen switch, or the frame rate to hold. The choice is the player's, kept beside the saves and applied whenever the game starts. | `setting` string "volume.master" — What it changes: volume.<bus> (volume.master, volume.music, volume.sfx or a bus the project adds), fullscreen, render_scale (how large the scene is drawn against the screen), or frame_rate (the rate it is drawn small enough to hold: Off, 30, 60, 90, 120, 144).<br>`label` string "Volume" — The words beside it: Music, Sound effects, Full screen. @key looks the line up in strings.json.<br>`step` number 0.1 (0.01…1) — How much one press of left or right moves a volume or the render scale: 0.1 is ten steps from silent to full.<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [720,0] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw. |
| `Credits` | Who made what the game uses: one line per record of credits.json (each asset's or kit's author and licence, its attribution when the licence asks for one), so a credits screen is never out of date. | `row_text` string "{credit}" — Each credit's line: {credit} is the record's attribution, or Title by Author (Licence); {title}, {author}, {license} and {source} are its fields.<br>`empty_text` string "" — Shown when the project credits nothing (no credits.json). Empty takes no room.<br>`max_rows` int 12 (1…24) — At most this many lines, in credits.json's order. There is no scrolling: a screen is a page.<br>`row_height` number 40 (8…256) — A line's height in pixels at 1080p.<br>`gap` number 4 (0…128) — Space between lines, pixels at 1080p.<br>`text_size` number 24 (0…256) — Text height in pixels at 1080p; 0 takes the theme's.<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [1200,0] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw. |
| `BoneAttachment` | Follows a named skeleton bone of a skinned character (weapons, hats, muzzle sockets). | `target` entity none — Entity with the skinned mesh and Animator (leave empty to follow the parent).<br>`bone` string "" — Name of the glTF joint/node to attach to (e.g. Hand.R, Head).<br>`offset` vec3 [0,0,0] — Local offset from the bone's origin, in metres.<br>`follow_rotation` bool true — Rotate this entity along with the bone.<br>`enabled` bool true — Suspend attachment without removing the component. |
| `Cloth` | Real-time XPBD cloth simulation for any clothing (tights, pants, skirts, capes, or custom glTF garments) with zero-interpenetration body and self collision. | `preset` enum `sheet` — Procedural garment shape (sheet, tube, skirt, pants) or mesh for an arbitrary glTF/GLB garment.<br>`mesh` string "" — glTF/GLB garment asset path (assets/x.glb or assets/x.glb#Name) when Preset is mesh.<br>`material` string "white" — Material preset, #rrggbb, PNG, or material JSON file.<br>`skeleton` entity none — Optional skinned character entity whose Animator drives skinned glTF cloth vertices.<br>`body` entity none — Optional body MeshRenderer entity collided directly via triangle-mesh BVH with angle-weighted pseudonormals.<br>`cols` int 24 (2…128) — Horizontal or circumferential subdivisions for procedural presets.<br>`rows` int 24 (2…128) — Vertical subdivisions for procedural presets.<br>`width` number 1 (0.02…50) — Panel width in metres (sheet preset).<br>`height` number 0.94 (0.02…50) — Garment vertical length in metres.<br>`top_radius` number 0.165 (0.01…10) — Top / waist radius in metres (tube, skirt, pants).<br>`bottom_radius` number 0.052 (0.01…10) — Bottom / ankle / hem radius in metres (tube, skirt, pants).<br>`density` number 0.22 (0.01…10) — Fabric areal mass in kg/m² (silk ~0.12, spandex ~0.22, denim ~0.42).<br>`shrink` number 1 (0.65…1.35) — Rest-length multiplier: below 1 gives snug compression tights; above 1 relaxes drape.<br>`thickness` number 0.008 (0.001…0.1) — Fabric collision thickness in metres (body clearance is half this).<br>`stretch_compliance` number 0.000005 (0…1) — XPBD stretch compliance (0 inextensible woven, 5e-5 stretchy spandex).<br>`shear_compliance` number 0.00004 (0…1) — XPBD diagonal shear compliance.<br>`bend_compliance` number 0.0006 (0…1) — XPBD dihedral bending compliance (5e-3 silk, 6e-4 knit/tights, 1e-5 denim).<br>`damping` number 0.85 (0…20) — Velocity damping per second.<br>`friction` number 0.45 (0…1) — Coulomb friction against body colliders and fabric layers (0 to 1).<br>`substeps` int 8 (1…24) — XPBD substeps per frame (default 8 = 480 Hz at 60 FPS).<br>`wind` vec3 [0,0,0] — Ambient wind velocity in metres per second.<br>`turbulence` number 0 (0…50) — Deterministic spatial wind gust amplitude in metres per second.<br>`drag` number 0.025 (0…2) — Aerodynamic drag / billowing coefficient.<br>`pin_mode` enum `top` — Automatic pinned region when no vertex-colour pin map is supplied.<br>`max_tether` number 0 (0…5) — Maximum tether distance in metres for COLOR_0 red-channel tethers on glTF garments.<br>`self_collision` bool true — Prevent fabric folds from intersecting themselves.<br>`collide_world` bool true — Collide against ClothCollider shapes, CharacterBody capsules, static Colliders, and Body mesh.<br>`layer` int 0 (0…7) — Garment stacking layer (0 to 7): higher layers stay strictly outside lower layers.<br>`double_sided` bool true — Draw both front and back faces of the cloth with flipped interior normals.<br>`cast_shadows` bool true — Cast shadows onto the body and scene.<br>`receive_shadows` bool true — Receive shadows from lights and the body.<br>`enabled` bool true — Suspend cloth simulation without removing the component.<br>`weather_wind` number 1 (0…1) — How much of the scene's Weather wind blows it, on top of Wind. 0 is indoors. |
| `ClothCollider` | Anatomical body collider for Cloth (tapered capsules for limbs, spheres, boxes, planes, or live skinned triangle-mesh BVHs). | `kind` enum `tapered_capsule` — Collider shape: tapered_capsule (limbs/thighs), capsule, sphere, box, plane, or mesh (direct BVH).<br>`target` entity none — Optional entity for Bone lookup or Mesh collision source; empty uses this entity (or parent for Bone).<br>`bone` string "" — Optional glTF joint/node name to attach this collider to (e.g. Thigh.L, Calf.R).<br>`offset_a` vec3 [0,0,0] — Local endpoint A, center, or plane origin in metres.<br>`offset_b` vec3 [0,-0.4,0] — Local endpoint B (capsules) or plane outward normal (plane).<br>`radius_a` number 0.09 (0.002…20) — Radius at endpoint A (or sphere/capsule radius) in metres.<br>`radius_b` number 0.06 (0.002…20) — Radius at endpoint B (tapered_capsule) in metres.<br>`size` vec3 [0.3,0.3,0.3] — Full box dimensions (width, height, depth) in metres when Kind is box.<br>`margin` number 0 (0…0.25) — Extra skin clearance in metres added on top of cloth half-thickness.<br>`friction` number 0.45 (0…1) — Surface Coulomb friction coefficient (0 frictionless to 1 sticky).<br>`enabled` bool true — Disable this cloth collider without removing the component. |
| `AnimationLayers` | Plays more clips or blend trees over the Animator's, each with a weight, its own bones, override or additive: arms that swing while the legs walk. | `layers` up to 8 Layer rows — The clips or trees over the Animator's, the first one lowest: up to 8. |
| `AnimationStates` | Runs an animation state machine file on this character: states that play clips or blend trees, transitions on parameters with cross-fades, and events at a time in a state. | `machine` string "" — The state machine: a JSON file under assets/ (assets/animations/hero.states.json) that any number of characters share.<br>`parameters` up to 16 Parameter rows — Values this character gives the machine's parameters (zigame.animation.set_param); one not listed has the machine's own.<br>`layers` up to 9 Layer rows — Where each layer's machine is: its state, the time in it and a transition running. Set by the engine. |
| `TerrainMaterials` | Up to eight surface materials over a height-mapped Terrain beside it, each by a mask, a slope and a height (rock on cliffs, snow on peaks, a path where a picture says), blended where they meet, with no repeat seen across kilometres. | `materials` up to 8 Material rows — Up to 8 materials painted in order over the terrain's own: each lies where its mask, slope and height say, and blends where they meet. |
| `TerrainScatter` | Grass, rocks and trees grown by rule on the height-mapped Terrain beside it (density, slope, height, a mask), `solid` ones with collision, so nobody walks through: the same places on every machine. | `rules` up to 8 Rule rows — Up to 8 things that grow, each by density, spacing, slope, height, a mask or a material, from its seed. |
| `LimbIk` | Hands and feet that climb: each reaches a point or finds a surface of any angle (a wall, a hold, a ledge), palm or sole turned to it, fingers closing, planted without sliding; the body follows what a limb cannot reach, and the head and eyes look at things. | `body` string "" — The bone the body moves by when a limb cannot reach. Empty: the skin's root joint (the hips).<br>`body_reach` number 0.25 (0…5) — How far the body may move toward what a limb cannot reach, in metres (0: never).<br>`body_speed` number 1.5 (0…50) — How fast it moves there, in metres a second.<br>`offset` vec3 [0,0,0] — How far the body has moved, in the model's space. Kept by the engine.<br>`look_bones` string "" — The bones that look, each with the most it turns in degrees: Neck 30, Head 50, LeftEye 25, RightEye 25.<br>`look_target` vec3 [0,0,0] — The point looked at, in the world.<br>`look_entity` entity none — An entity looked at instead of the point.<br>`look_weight` number 0 (0…1) — 0 looks where the clip does, 1 at the target.<br>`enabled` bool true — Off plays the clip untouched.<br>`limbs` up to 8 Limb rows — The arms, legs or spines that reach: up to 8. |
| `InputContext` | What a player is doing, for the input map's contexts: while driving is on, the driving actions have the buttons. An enter_context row and zigame.input.enter_context set it. | `on` string "" — The contexts of the input map this turns on for the player: driving, or several with commas between them.<br>`off` string "" — Contexts it turns off that are on when play starts ("on": true in project.json).<br>`player` int 0 (0…16) — Whose buttons, from 1. 0 is the player this entity belongs to (its PlayerSlot, or one above it), else player 1. |
| `SettingsPage` | The player's own controls and options as a page: another key or button for each control with clashes shown, look speed and direction, holding or pressing once, text size, colour-blind modes, shaking, subtitles. It changes the player's settings beside the saves, never the project. The screens controls and accessibility are ready ones; this is for a page of the game's own. It emits click and focus for its reaction rows. | `pages` string "" — Which pages it has and in what order, commas between them: keyboard, controller, looking, touch, timing, seeing, hearing. Empty is all of them.<br>`player` int 0 (0…8) — Whose settings it changes: 1 is player 1. 0 asks on a row of its own when more than one person plays at this machine.<br>`rows` int 8 (1…12) — How many rows are in view. The list moves when there are more.<br>`row_height` number 0 (0…512) — A row's height in pixels at 1080p; 0 takes the theme's button height.<br>`gap` number 8 (0…128) — Space between rows, pixels at 1080p.<br>`back_button` bool true — A Back button under the list, which goes back to the menu behind. Esc and a controller's B do that without one.<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [1200,0] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `FogVolume` | A box or sphere of fog that light shines through; Density below 0 clears the air. Needs Environment.air. | `shape` enum `box` — box or sphere (an ellipsoid when Size is not even).<br>`size` vec3 [10,4,10] (0.01…100000) — Width, height and depth in metres, before the Transform's scale.<br>`density` number 0.1 (-10…10) — Fog added inside, per metre. 0.1 hides things ~30 m away. Below 0 it takes the scene's fog away.<br>`color` color [1,1,1,1] — What the fog scatters. White keeps the colour of the light in it.<br>`softness` number 0.5 (0…1) — How soft the edge is: 0 is hard, 1 fades from the very middle. |
| `Weather` | The scene's weather: clear, cloudy, overcast, rain, storm, snow, fog or sandstorm, with wind. Game state: a script writes kind and reads wetness and snow_depth. | `kind` enum `clear` — clear, cloudy, overcast, rain, storm, snow, fog or sandstorm. Write it while playing and the weather changes over Blend Seconds.<br>`intensity` number 1 (0…1) — How strong it is: 0.2 is a drizzle, 1 is pouring.<br>`blend_seconds` number 20 (0…3600) — Seconds a change takes. 0 changes at once.<br>`wind` number 0 (0…100) — Metres a second. 0 is the kind's own: 2 when clear, 14 in a storm.<br>`wind_direction` vec3 [1,0,0] (-1…1) — The way it blows, along X and Z. Its length means nothing.<br>`changes_minutes` number 0 (0…1440) — Minutes, about, between changes it makes by itself, always the same ones for one Seed. 0 changes only when told.<br>`climate` enum `mild` — What it may turn into by itself: mild rains, cold snows and the snow stays, dry has sandstorms.<br>`seed` int 1 — Another seed, other changes, gusts and lightning.<br>`sound` bool true — Rain, wind, sand and thunder are heard, on the bus named ambient, else on sfx.<br>`change` number 1 (0…1) — How far the change is: 0 just begun, 1 all there. The engine moves it.<br>`wetness` number 0 (0…1) — How wet the ground is: 0 dry, 1 soaked. Rain wets it in under a minute; it dries in minutes.<br>`snow_depth` number 0 (0…0.5) — Metres of snow that lie. A new number is a snowed-on scene from the start.<br>`begun` bool false — The engine's own: whether the fields below hold anything yet.<br>`heading` enum `clear` — The engine's own: the kind the change goes to.<br>`now_sky` vec4 [0,0,0,0] — The engine's own: how much is covered, how high the clouds are, how dark, fog per metre.<br>`now_fall` vec4 [0,0,0,0] — The engine's own: rain, snow, sand and lightning, each 0 to 1.<br>`now_wind` vec4 [0,0,0,0] — The engine's own: metres a second along X and Z, and how far the gusts have come.<br>`age` int 0 — The engine's own: ticks since it began.<br>`turn` int 0 — The engine's own: changes made by itself.<br>`until_change` number 0 — The engine's own: seconds until the next change it makes by itself. |
| `NightLight` | A lamp that comes on at dusk and goes off at dawn: it dims the Light and the glow of the mesh on its entity by where the sun stands. | `sun_below` number 3 (-90…90) — Degrees over the horizon: with the sun lower than this the lamp comes on.<br>`fade` number 0.5 (0…90) — Degrees the sun sinks on while the lamp comes up. 0 switches it.<br>`spread` number 2 (0…90) — Each lamp up to this many degrees later than Sun Below, so that a street comes on lamp by lamp.<br>`in_storms` bool true — It comes on by day too when the Weather is a storm. |
| `Clouds` | The clouds of the scene's sky: coverage, kind (a sheet, heaps, towers), heights, colour, drift and shadow. One per scene; a Weather brings its own over them. | `coverage` number 0.45 (0…1) — How much of the sky they cover: 0 none, 1 closed.<br>`kind` number 0.5 (0…1) — 0 is a flat sheet, 0.5 heaps, 1 towers.<br>`bottom` number 1200 (0…20000) — Metres over the ground where they begin; over a Planet's ground when there is one.<br>`top` number 3200 (0…30000) — Metres over the ground where the tallest end: more than Bottom.<br>`density` number 1 (0…10) — How thick they are to the light: 1 as clouds are, less for mist.<br>`color` color [1,1,1,1] — What they send back of the light that falls on them; white as clouds are.<br>`detail` number 0.5 (0…1) — How frayed their edges are: 0 smooth.<br>`wind` vec3 [6,0,0] (-200…200) — Metres a second they drift along X and Z. The wind of a Weather takes its place.<br>`seed` int 1 — Another number, another sky.<br>`high_clouds` number 0.25 (0…1) — Thin ice clouds far over them: 0 none.<br>`shadow` number 1 (0…1) — How dark their shadow is on the land: 0 casts none. |
| `Team` | Whose side this is on: a team and a party by name, for the entity and everything under it. Replicated's Audience tells a thing to one of them only. | `team` string "" — Whose side this is on, by name (red), for it and everything under it. Empty is none.<br>`party` string "" — The few who play together, by name (wolves). Empty is none. |
| `Room` | A box of the level whose replicated things are told only to the players in it, near it, or in a room it opens to. Everything outside every room is told everywhere. | `size` vec3 [5,3,5] — Half-extents of the box in metres. Never turned: the entity's rotation and scale do not count.<br>`offset` vec3 [0,0,0] — Where the box sits relative to the entity, in metres.<br>`margin` number 2 (0…1000) — A player this close outside already has what is in the room, so nothing appears as they step in, metres.<br>`opens_to` string "" — The rooms seen from this one, by entity name, comma-separated; outside is where no room is. Either of the two may say it. |
| `SurfaceWear` | Dirt, dust, moss, snow, wetness and bare edges on its mesh or, without one, on all its children's. | `dirt` number 0 (0…1) — In hollows and joints first, and in runs down a wall. Rust, with a Dirt Color of rust.<br>`dust` number 0 (0…1) — A veil on what faces up.<br>`moss` number 0 (0…1) — In patches where water stays, never on what faces down.<br>`snow` number 0 (0…1) — On what faces up, the low places first.<br>`wetness` number 0 (0…1) — Dark and shiny; from 0.4 on water stands in puddles on what is level.<br>`edge_wear` number 0 (0…1) — Rubbed bare where the surface sticks out.<br>`dirt_color` color [0.08,0.06,0.04,1] — Linear RGB.<br>`dust_color` color [0.42,0.37,0.3,1] — Linear RGB.<br>`moss_color` color [0.06,0.1,0.02,1] — Linear RGB.<br>`snow_color` color [0.8,0.84,0.9,1] — Linear RGB.<br>`edge_color` color [0.45,0.43,0.4,1] — Linear RGB.<br>`edge_metallic` number 0 (0…1) — 1: the bare edges are metal.<br>`patch_size` number 1.5 (0.01…1000) — How wide the patches are it comes in, in metres.<br>`mask_texture` string "" — PNG or JPEG under assets/ painted over the mesh's texture layout: red dirt and dust, green moss and snow, blue water, alpha edges; black takes it away. Empty = everywhere.<br>`vertex_mask` bool false — The mesh's own vertex colours are the mask, the same four.<br>`moves` bool false — For what moves or bends: the patches stay on it, and on a character's skin. |
| `List` | A bag, a shop, a chat, a leaderboard: many things of one kind on a screen. Its first child is drawn for every row of a table, with {item.name} for the row's values; it scrolls, filters, sorts and keeps what is chosen, and only draws the rows in sight. | `items` string "" — The table it shows: a name a script sets with zigame.ui.set_items, a file (data/gear.json#weapons), a component's rows (Player/Inventory.items) or every entity with a component (*/Health).<br>`layout` enum `list` — list (one under the other), grid (cells side by side) or table (a header with a cell for every column).<br>`across` int 0 (0…64) — A grid: how many cells side by side; 0 is as many as fit.<br>`row_height` number 0 (0…2048) — A row's height in pixels at 1080p; 0 takes the template's own.<br>`gap` number 4 (0…512) — Space between rows, and between a grid's cells, in pixels at 1080p.<br>`padding` number -1 (-1…512) — Space between the list's edge and its rows, in pixels at 1080p; -1 takes the style's.<br>`select` enum `none` — What pressing a row does: none (only the list's reaction to activate), one (it is the chosen one), many (choose or let go), focused (the row with the focus is always chosen).<br>`sort` string "" — What it is sorted by: -price, name is the dearest first, then by name; {Order.value} goes by the drop-down Order. Empty keeps the table's order.<br>`filter` string "" — Which rows it shows: name ~ {search}; level >= 10. A clause held against an empty value lets every row through. In a list that stands in a row, who = {item.id} asks for what belongs to that row.<br>`empty_text` string "" — Shown when there is no row to show; @key looks it up in strings.json.<br>`follow` bool false — Stay at the last row while the player has not scrolled away: a chat.<br>`style` string "" — The theme's style for the box behind the rows. Empty takes the one named list when the theme has it.<br>`row_style` string "row" — The theme's style for a row; its selected, hover and focus parts say how a row looks then.<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [600,400] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw.<br>`columns` up to 12 Column rows — A table's columns, left to right.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `ShowWhen` | On a widget: it is there, can be used or looks chosen only while something is so, from the game's variables or a list row's values. | `when` string "" — What must be so: {item.count} > 1; {gold} >= 250. Several go between ; and all must hold. A value on its own asks whether it is something.<br>`effect` enum `show` — show (the widget is there only then), enable (it can be used only then) or select (it looks chosen then). |
| `TextField` | A field the player types in: a name, a chat line, a search, a room's code. What stands in it is {Name.value} and zigame.ui.get_text; it emits change with every letter and submit on Enter. With a pad it brings up a keyboard. | `placeholder` string "" — Said in a quiet colour while nothing is typed; @key looks it up in strings.json.<br>`text` string "" — What stands in it when the screen comes up. What is typed later is {Name.value}.<br>`max_length` int 0 (0…16384) — The most letters it takes, as a person counts them; 0 is as many as a field holds.<br>`allow` string "" — The characters that may be typed: 0-9, a-zA-Z0-9_, ^<> (all but these), \w\s (letters of any language, digits, spaces). Empty is all.<br>`pattern` string "" — What the whole of it must look like to be right: \w{3,16}, [A-Z]{4}, .+@.+\..+. Until it does it wears the style's invalid part and Enter submits nothing.<br>`multiline` bool false — Lines that break to fit the field, and Enter for a new one; Ctrl+Enter submits.<br>`password` bool false — Each letter shows as a dot, and nothing can be copied out of it.<br>`clear_on_submit` bool false — Enter empties it: a chat.<br>`enabled` bool true — Off greys it out: it can be read, not typed in.<br>`style` string "" — The theme's style for it; its focus, invalid and disabled parts say how it looks then. Empty takes the one named field.<br>`color` string "" — The box behind the words: a theme role or #rrggbb. Empty takes the style's; none draws no box.<br>`text_color` string "" — A theme role or #rrggbb. Empty takes the style's, else the theme's text colour.<br>`text_size` number 0 (0…512) — Text height in pixels at 1080p; 0 takes the style's, else the theme's medium size.<br>`text_align` enum `start` — Where the words stand: start (where the writing begins: left, and right for Hebrew and Arabic), center, right or left.<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [420,0] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Slider` | A number set by moving a knob: a volume, a brightness, how many to buy. bind says what it sets; {Name.value} is what it says. Dragged, or moved with left and right when it has the focus; it emits change. | `bind` string "" — What it shows and changes: a variable (difficulty), a field (Player/Health.current), an option of the player's (setting.volume.music), a value of its list's row (item.on), or a name of this screen's alone (screen.page). Empty is only the widget's own, {Name.value}.<br>`value` number 0 — What it says until somebody moves it, when what it is bound to says nothing yet.<br>`min` number 0 — The number at its beginning.<br>`max` number 1 — The number at its end.<br>`step` number 0 (0…) — The number goes in steps this big, and so does one press of left or right; 0 is any number, and a press is a twentieth of the way.<br>`direction` enum `left_to_right` — Which way more is: left_to_right, right_to_left, bottom_to_top or top_to_bottom. One that stands up is moved with up and down.<br>`enabled` bool true — Off greys it out: it can be read, not moved.<br>`style` string "" — The theme's style for its track: size (how thick), fill, color (the part up to the knob), radius. Empty takes the one named slider. The knob takes <style>_knob, else knob.<br>`color` string "" — The part up to the knob: a theme role or #rrggbb. Empty takes the style's, else the theme's accent.<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [320,0] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Toggle` | Yes or no, or one of a few: a tick box, a switch or a radio button with its words. bind says what it sets; {Name.on} says whether it is on. Pressed with the pointer, Enter or the pad's south button; it emits change. | `label` string "" — The words beside it; @key looks them up in strings.json, {name} shows a value.<br>`kind` enum `tick` — tick (a box with a tick), switch (a knob that goes from side to side) or radio (one of several: exactly one of those with the same bind is on).<br>`bind` string "" — What it shows and changes: a variable (difficulty), a field (Player/Health.current), an option of the player's (setting.volume.music), a value of its list's row (item.on), or a name of this screen's alone (screen.page). Empty is only the widget's own, {Name.value}.<br>`value` string "" — A radio button only: what it puts where it is bound to when it is chosen (hard). Empty is its label.<br>`on` bool false — Whether it is on until somebody presses it, when what it is bound to says nothing yet.<br>`enabled` bool true — Off greys it out: it can be read, not pressed.<br>`style` string "" — The theme's style for its row and its words. Empty takes the one named toggle. Its box takes <style>_tick (_switch, _radio), else tick (switch, radio), whose selected part says how it looks when it is on.<br>`text_color` string "" — A theme role or #rrggbb. Empty takes the style's, else the theme's text colour.<br>`text_size` number 0 (0…512) — Text height in pixels at 1080p; 0 takes the style's, else the theme's medium size.<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [320,0] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Tabs` | One page of several: Bag, Map, Quests across the top of a window. A page is a panel whose ShowWhen asks {Name.value} = map. Pressed, walked, or turned with a pad's shoulder buttons and Ctrl+Tab; it emits change. | `bind` string "" — What it shows and changes: a variable (difficulty), a field (Player/Health.current), an option of the player's (setting.volume.music), a value of its list's row (item.on), or a name of this screen's alone (screen.page). Empty is only the widget's own, {Name.value}.<br>`value` string "" — The tab that is chosen until somebody turns to another; empty is the first.<br>`way` enum `row` — row (side by side) or column (one under the other, for a page of options).<br>`gap` number 4 (0…512) — Between two tabs, pixels at 1080p.<br>`fill` bool false — The tabs share the whole of its length alike; off, each is as wide as its words.<br>`shoulders` bool true — A pad's shoulder buttons and Ctrl+Tab turn it from anywhere on the screen. With several on one screen the first one shown is turned.<br>`style` string "" — The theme's style for the strip behind them. Empty takes the one named tabs. A tab takes <style>_tab, else tab, whose selected part is the chosen one.<br>`text_size` number 0 (0…512) — Text height in pixels at 1080p; 0 takes the style's, else the theme's medium size.<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [100,0] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `percent` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw.<br>`tabs` up to 16 Tab rows — The tabs, in their order.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Dropdown` | One of many in the room of one: a resolution, a language, a class. Pressed, it opens a list over everything else on the screen. bind says what it sets; {Name.value} is what is chosen and {Name.label} its words. It emits change. | `items` string "" — A table to choose from instead of options, named as List.items names one: what zigame.ui.set_items gives, or data/classes.json.<br>`item_label` string "{item.name}" — The line each row of the table shows: {item.name}.<br>`item_value` string "{item.id}" — What a row of the table stands for: {item.id}.<br>`bind` string "" — What it shows and changes: a variable (difficulty), a field (Player/Health.current), an option of the player's (setting.volume.music), a value of its list's row (item.on), or a name of this screen's alone (screen.page). Empty is only the widget's own, {Name.value}.<br>`value` string "" — What is chosen until somebody chooses, when what it is bound to says nothing yet.<br>`placeholder` string "" — Said in a quiet colour while nothing is chosen; @key looks it up in strings.json.<br>`shown` int 8 (1…64) — How many are seen at once when it is open; the rest scrolls.<br>`enabled` bool true — Off greys it out: it can be read, not opened.<br>`style` string "" — The theme's style for it closed. Empty takes the one named dropdown. The open list takes <style>_menu, else menu, and each line of it <style>_option, else option.<br>`text_size` number 0 (0…512) — Text height in pixels at 1080p; 0 takes the style's, else the theme's medium size.<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [320,0] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw.<br>`options` up to 32 Option rows — What there is to choose, in its order.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Tooltip` | On a widget: what it says of itself when it is pointed at or has the focus for a while. A line, or a panel of the screen for the row it is about, with what it is compared with beside it. | `text` string "" — What it says, with the marks of a rich Text: [b]{item.name}[/b]. {name} shows a value, @key a line from strings.json.<br>`template` string "" — A Panel of the same screen to show instead of text, by its name; set its visible to false. What is in it shows the row it is about: {item.damage}, and {other.damage} of the one it is compared with.<br>`items` string "" — The table with the row it is about, named as List.items names one. Empty is the row its widget is in.<br>`where` string "" — Which row of items: id = {item.item}; for the links of a rich Text id = {link}.<br>`compare` string "" — The table with the row to show beside it, such as what the player wears. In the template {item.damage - other.damage:+} says how much better it is.<br>`compare_where` string "" — Which row of compare: slot = {item.slot}. No such row, and nothing stands beside it.<br>`compare_title` string "" — Said over the one it is compared with, such as Worn; @key looks it up in strings.json.<br>`delay` number 0.4 (0…10) — Seconds before it comes. Right after another one it comes at once.<br>`side` enum `auto` — auto (where there is room), right, left, below, above or pointer (beside the pointer, and with it).<br>`width` number 420 (40…1600) — The widest its words get, in pixels at 1080p. A template is as wide as it says.<br>`pin` bool true — It can be pinned: it stays, its links can be pressed, and the next one stands beside it. Back takes it down.<br>`style` string "" — The theme's style for its box and its words. Empty takes the one named tooltip. |
| `ContextMenu` | What can be done with a widget, with each row of a List or with anything in a Panel: a right click, the menu key or a pad's north opens it. What is taken is the event menu with the option's value as its name: {"on":"menu","event":"sell"}, and ui_menu in a script. | `title` string "" — Said over the lines, such as {item.name}; @key looks it up in strings.json. Empty has none.<br>`width` number 200 (40…1600) — The least it is wide, in pixels at 1080p; longer words make it wider.<br>`style` string "" — The theme's style for its box. Empty takes the one named menu. Its lines take <style>_option, else option, and its title <style>_title, else menu_title.<br>`text_size` number 0 (0…512) — Text height in pixels at 1080p; 0 takes the style's, else the theme's medium size.<br>`options` up to 24 Option rows — What can be done, in its order.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Draggable` | Beside a List: each of its rows can be dragged; beside any other widget: that. A mouse, a finger or a pad (west takes it, the focus carries it, accept puts it down) brings it to a DropSlot, on the same screen or another. {drag.name} is a value of what is in the hand. Events: drag, and discard when nothing takes it. | `when` string "" — What must be so for it to be taken, as ShowWhen says it: {item.bound} = false. Empty is always; a row with nothing in it is never taken.<br>`value` string "" — What it is called in the events, such as {item.name}, 31 letters at most there. Empty is its row's id, else its name.<br>`away` enum `stay` — What becomes of it when it is let go where nothing takes it: stay (it is where it was) or clear (its row is emptied, as a spell dragged off an action bar).<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `DropSlot` | Where a Draggable may be put: each row of a List, or the widget it is beside. accepts is the rule for what goes where. Between lists the rows swap, move, copy or add up by themselves, without a script; the event drop follows, or refuse when the rule says no, with {drag.name} for the thing. | `accepts` string "" — What must be so for a thing to be put here, as ShowWhen says it: {drag.slot} = {item.place}; {drag.level} <= {Level.value}. {drag.…} is the thing, {item.…} the row it is put on. Empty takes everything.<br>`does` enum `swap` — What a drop does to the two tables: swap (the two change places, when each fits where the other was), move (the row leaves its list and takes the place of the one it is put on, which moves on), copy (the slot takes its values, the row keeps them) or none (a script does it).<br>`keeps` string "" — The values that belong to the place and stay when the thing goes, such as place, key.<br>`adds` string "" — The value that says how many it is (count): two rows that are the same but for it become one, and Shift takes half.<br>`most` string "" — How many are one row at most: a number or {drag.stack}; the rest stays where it was. Empty is no limit.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `Window` | Beside a Panel: a window the player arranges. Its title moves it, its edges resize it, a lock keeps it, a cross closes it; with a mouse, a finger, keys or a pad. It snaps to edges, comes to the front when it is pressed, and is where it was left the next day. | `title` string "" — The words in the bar over it, a @key of strings.json or a {variable}. The bar moves it and has its buttons; empty is no bar.<br>`moves` bool true — It is moved by its title; with a pad the title has the focus, accept takes it, the d-pad or the left stick moves it and accept puts it down.<br>`resizes` bool false — It is made bigger or smaller at its edges and its lower right corner; with a pad by the right stick while it is held, with keys by Shift and the arrows.<br>`min_size` vec2 [200,120] (0…) — The least it can be made, width and height in pixels at 1080p.<br>`max_size` vec2 [0,0] (0…) — The most it can be made, in pixels at 1080p; 0 is as big as the screen.<br>`locks` bool false — A button in the title that locks it where it is, so that it is not moved by mistake.<br>`closes` bool true — A cross in the title that takes the screen down, as hide_screen does.<br>`handle` string "" — A widget in it that it is moved by too, by its name: a picture or words of your own instead of the bar. Its own name is all of it that is not pressed for something else.<br>`snap` number 8 (0…64) — How near an edge of the screen or of another window it stands at that, in pixels at 1080p; 0 never does.<br>`keeps` bool true — Where the player left it is remembered with their options, by the names of the screen and of this widget. Off: it is where its file says each time it is shown.<br>`style` string "window" — The theme's styles for its bar, buttons and corner: <style>_title, <style>_button and <style>_grip. The box itself is its Panel's. |
| `Motion` | Beside a panel or any other widget: how it moves. It fades, slides or grows in when its screen opens and out when that goes, its numbers count up, it pulses, blinks or shakes when what it shows changes, and it answers the pointer and the focus. Only how it is drawn: it is pressed where it stands. | `moves` up to 6 Move rows — Its movements; several at once add up. |
| `ModelView` | A character or a thing, live on a screen: the hero and their gear in an inventory, a turning preview of an item in a shop, a car to choose. From a model's file, or from an entity of the game; nothing is behind it, so put it in a Panel. | `model` string "" — The 3D model's file under assets/ (assets/models/sword.glb), or one node of it (assets/models/armory.glb#Sword). In a list's row {item.model} takes it from the row; a {variable} works too.<br>`entity` string "" — Instead of a file: the game's entity of this name, with everything under it and on its bones, posed as it is there now.<br>`clip` string "" — The clip it plays, over and over, also while the game is paused. Empty plays a model's own idle, if it has one; an entity is posed as it is in the game.<br>`yaw` number 25 (-360…360) — Degrees it is turned to begin with; 0 shows its front, 180 its back.<br>`pitch` number 10 (-85…85) — Degrees above it that it is seen from; less than 0 is from below.<br>`zoom` number 1 (0.05…20) — 1 shows all of it, whichever way it is turned; 3 makes it three times as big (with aim 0.9: a portrait).<br>`aim` number 0.5 (0…1) — Which height of it is in the middle: 0 its feet, 0.5 its waist, 1 its top.<br>`spin` number 0 (-720…720) — Degrees a second it turns by itself; 0 keeps still, and so does the option to have less movement (setting.still).<br>`turnable` bool false — On, it is turned by hand: dragged with the mouse or a finger, or with left and right (keys or pad) once it has the focus.<br>`bind` string "" — What its turn is kept in, in degrees from -180 to 180: a variable, or screen.turn, which a Slider bound to the same name moves too. Empty keeps it with the widget.<br>`light` number 1 (0…10) — How bright the light on it is; it does not depend on the scene's.<br>`anchor` enum `center` — Which point of the parent this widget is pinned to: one of the nine corners, edges and centre.<br>`pivot` enum `center` — Which point of the WIDGET sits on the anchor, so a right-anchored widget grows leftwards and stays on screen.<br>`offset` vec2 [0,0] — Nudge from the anchor in pixels at 1080p: +x right, +y down.<br>`size` vec2 [320,320] (0…) — Width and height, in pixels at 1080p or in percent of the parent (see the two modes); the least it is when a mode is fit or fill.<br>`width_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's width, fit (as wide as what is in it), or fill (what the others leave of a row).<br>`height_mode` enum `pixels` — pixels (at 1080p, scaled by the window), percent of the parent's height, fit (as tall as what is in it), or fill (what the others leave of a column).<br>`safe_area` bool false — Pin inside the theme's safe area rather than the window's edge, so a TV or a notch never cuts it off.<br>`visible` bool true — Off hides this widget and everything under it, and costs nothing to draw. |
| `NavAgent` | Walks an NPC, an enemy or an animal by itself to where it is sent, round walls, up stairs, over gaps it can jump and through doors it opens. Follows a target, goes to a point or keeps to a patrol, and steps round other agents. Moves the CharacterBody beside it, or the Transform. | `enabled` bool true — Off stops it where it is; other agents then walk through it.<br>`target` entity none — The entity it walks to and follows. Empty uses the points.<br>`speed` number 3.5 (0…200) — Metres per second. 0 holds it where it is, as a stun does: it keeps its way, and the others go round it.<br>`acceleration` number 14 (0.1…1000) — Metres per second gained or lost in a second.<br>`turn_speed` number 540 (0…3600) — Degrees it may turn in a second; 0 turns at once.<br>`facing` enum `travel` — travel faces the way it walks, target faces its target, none leaves turning to a script or an animation.<br>`stop_distance` number 0.3 (0…1000) — How near is there, in metres from its middle. Give a follower the room it keeps; at the least it stops where the two bodies meet.<br>`loop` enum `loop` — After the last point of a patrol: loop goes to the first, ping_pong walks back, once stops.<br>`wait` number 0 (0…600) — Seconds it stands at each point of a patrol.<br>`next_point` int 0 (0…7) — Which of its points it walks to, from 0. A patrol begins there, and a saved game goes on from there.<br>`radius` number 0 (0…10) — Its half width in metres; 0 takes the body's.<br>`height` number 0 (0…60) — How tall it is in metres; 0 takes the body's.<br>`over_ground` number -1 (-1…100) — Without a CharacterBody: how high its origin is over its feet, in metres. Below 0 it is taken from where the agent first stands, and kept here.<br>`jump_far` number 0 (0…30) — The widest gap it jumps over, in metres; 0 can't.<br>`jump_up` number 0 (0…20) — The highest ledge it gets onto, in metres; 0 can't.<br>`drop` number 0 (0…100) — The deepest drop it takes, in metres; 0 doesn't.<br>`ladders` bool true — Whether it climbs ladders (a NavLink of kind ladder).<br>`doors` bool true — Whether it opens doors in its way. Off walks through open ones only.<br>`avoid` bool true — Whether it steps round other agents, and they round it.<br>`priority` int 0 (-100…100) — Who gives way: the lower number does. The same number shares it.<br>`costs` string "" — What it pays for a kind of ground, over what the NavArea says: mud=5, water=0. 0 never sets foot on it.<br>`points` up to 8 Point rows — Where to walk: one point is go there, several are a patrol. Up to 8, in world metres.<br>`reactions` up to 4 Reaction rows — When this happens, do that: at most 4 rows, run in order. |
| `NavArea` | Marks ground as a kind of its own for NavAgents: dearer (mud), cheaper (a road) or closed. A box, or the ground of the entity's own Collider or Terrain. | `name` string "" — The kind of ground, any word: mud, road, water, danger. An agent's costs name it.<br>`covers` enum `box` — box is all ground inside size; own_ground is what this entity's own Collider or Terrain gives.<br>`size` vec3 [2,1,2] — Half the box's size in metres, as a Collider's. Turned with the entity.<br>`cost` number 4 (0.05…1000) — The price of a metre here; plain ground is 1. Below 1 draws agents to it, as a road does.<br>`blocked` bool false — Nobody walks here, whatever it costs them.<br>`enabled` bool true — Off leaves the ground as it is. |
| `NavLink` | A way between two places that is not walked: a ladder, a jump, a door, or something of the game's own. Jumps, drops and ledges are found without one. | `kind` enum `jump` — What the agent does: jump, drop, climb, ladder, door, or custom (the game does it on the link event).<br>`start` vec3 [0,0,0] — Where it begins, in metres from the entity, on or near walkable ground.<br>`end` vec3 [0,0,3] — Where it ends, in metres from the entity, on or near walkable ground.<br>`both_ways` bool true — Whether it is also taken from the end to the start.<br>`cost` number 0 (0…1000) — Metres walked that taking it is worth, beside its own length: agents walk round rather than take a dear one.<br>`door` entity none — Kind door: the entity with the Door to open. Empty is this entity.<br>`enabled` bool true — Off takes the link away. |
| `NavMesh` | The level's navmesh, the ground agents walk on: the size asked about, the cells, what is built ahead and which layers count. Nothing is baked and a scene needs none: the ground is built where agents walk, and again where the level changes. | `radius` number 0.4 (0.05…10) — Half width in metres of the body a question without an agent is about. Each agent has a mesh for its own size.<br>`height` number 1.8 (0.1…60) — How tall that body is, in metres.<br>`step_height` number 0.3 (0…10) — The highest ledge it walks up, in metres.<br>`max_slope_deg` number 45 (0…85) — The steepest ground it walks on, in degrees.<br>`cell` number 0 (0…1) — Side of a cell in metres, for every size. Smaller finds narrower ways and takes longer. 0 is a third of the radius.<br>`ahead` number 0 (0…4000) — Metres round this entity that are built when the scene starts. 0 builds only where agents walk.<br>`ignore_layers` string "" — Collision layers that are no ground and no obstacle, by name: debris, water.<br>`links` bool true — Whether jumps, drops and ledges are found by rule, for the agents that can take them. |
| `Timeline` | Plays a cutscene from a time line file: cameras, moves, clips, sounds, subtitles and events on one clock. Skipped, saved or joined late, it leaves the same world. | `file` string "" — The time line: a JSON file under timelines/ (timelines/intro.timeline.json).<br>`state` enum `stopped` — playing starts it (in a scene, with the game); paused keeps its picture; stopped takes the camera away and leaves the rest where it is; done is set at its end.<br>`time` number 0 (0…) — Seconds into it. Everything the file does depends on this alone.<br>`speed` number 1 (-20…20) — How fast the clock runs; below 0 it runs back to the start.<br>`loop` bool false — Start again at the end.<br>`hold` bool false — Stay on the last picture at the end, until it is stopped.<br>`takes_input` bool true — The players' own actions do nothing while it films.<br>`skip` enum `run` — no: it can't be skipped. run: the rest is played at once, unseen, so the world is what it would have been. jump: the clock goes to the end and only what the file does is done.<br>`skip_by` enum `any` — Who has to want it: any player, all of them, or the host's.<br>`skip_action` string "ui_back" — The input action that skips it.<br>`skip_seconds` number 0.6 (0…5) — Seconds that action is held before it counts.<br>`priority` int 1000 — Its camera's priority over the others while a shot is on.<br>`waiting` bool false — Its clock stands still until the talk it started is over. Set by the engine. |
| `Talk` | Speaks a conversation file: lines, answers picked with keys, a pad or the mouse, conditions and effects on the game's variables, and a camera of its own. | `file` string "" — The conversation: a JSON file under talks/ (talks/gate.talk.json).<br>`state` enum `off` — on starts it (in a scene, with the game); leaving is set while the picture goes back to the player; off is nobody speaking.<br>`line` int -1 — The line that is on, counted from 0 as the file lists them; -1 begins at the top.<br>`time` number 0 (0…3600) — Seconds that line has been on. Set by the engine.<br>`offered` int 0 — The answers offered now, a bit each. Set by the engine.<br>`ready` int 0 — The players who are done with the line, a bit each. Set by the engine.<br>`focus` string "" — Which answer each player is on, a digit each. Set by the engine.<br>`said` string "" — Which rows with once are used up, in hex. Empty it to hear them again. |
| `Quests` | How far each quest is: quests/<name>.quest.json says what its steps wait for. One per scene; saved with the game, and on the screen by itself. | `tracked` string "" — The quest the tracker shows: the one that was started last, unless the game says otherwise.<br>`tracker` bool true — Show the tracked quest and its steps on the engine's own screen. A game with a screen called tracker gets that one filled instead.<br>`quests` up to 64 Quest rows — The quests of this scene. One whose file says when it starts by itself has to be listed; any other gets its row when it is started. |
| `Ragdoll` | On a skinned model: rays hit its bones, a push rocks a part, a hard one knocks it limp, and it gets up where it lies. | `body` string "" — The physics body's file, assets/<model>.body.json. Empty: the one beside the model, or one fitted as it loads (make_body saves it, to correct by hand).<br>`state` enum `animated` — animated plays the clips; limp falls and lies as a body does; getting_up rises from where it lies and plays on.<br>`knock_down` number 2 (0…1000) — The push that knocks it over, as the speed in m/s it gives the whole body (2 is a hard shove). A weaker one only rocks the part it hits. 0: no push knocks it over.<br>`get_up_after` number 0 (0…3600) — Seconds it lies still before it gets up by itself. 0: it lies there until it is told to.<br>`from_back` string "" — The clip that gets up from its back. Empty: it rises without one.<br>`from_front` string "" — The clip that gets up from its belly or face.<br>`from_left` string "" — The clip that gets up from its left side. Empty: the nearer of back and front.<br>`from_right` string "" — The clip that gets up from its right side. Empty: the nearer of back and front.<br>`blend` number 0.4 (0…10) — Seconds from the pose it lies in to the get-up clip's (more when a limb has far to go), and from the clip's end to what plays after.<br>`recover` number 0.6 (0…10) — Seconds a pushed part takes to come back into the clip. A shorter one is a smaller swing.<br>`rock` number 1 (0…10) — How far a push that doesn't knock it over rocks what it hits: 0 not at all, 1 as its weight says, 2 as from twice the push.<br>`loose` string "" — Bones that hang loose while the clips play, each with all below it: LeftUpperArm, or Tail 0.5 for one held half. Set or cleared at any time.<br>`stiffness` number 0.1 (0…2) — How much of a part's weight its joint still holds while limp: 0 is a rag, 0.1 a sleeper, 1 stands stiff.<br>`hit_shapes` bool true — While it is animated, rays hit its parts (and say which bone) in place of its capsule. Off: they hit the capsule, and nothing is spent on it.<br>`mass` number 0 (0…1000000) — What the whole body weighs, in kg. 0: what its file says.<br>`layer` string "" — The collision layer it falls on, by name. Empty: its capsule's or collider's. Declared in project.json under collision.<br>`time` number 0 (0…3600) — Seconds in this state; once it lies still, the seconds until it did. Kept by the engine.<br>`side` enum `back` — The side it lies on. Kept by the engine.<br>`settled` bool false — Limp and lying still. Kept by the engine.<br>`position` vec3 [0,0,0] — Where its pelvis is, in the world, while it is not animated. Kept by the engine.<br>`rotation` vec4 [0,0,0,1] — How its pelvis is turned, in the world. Kept by the engine.<br>`puts` int 0 (0…255) — How often the game has put it elsewhere while it lay or got up, counted round from 0 to 255. Kept by the engine.<br>`pushes` int 0 (0…255) — How many pushes have rocked it, counted round from 0 to 255. Kept by the engine.<br>`pushed_part` int 0 (0…31) — The part the last of them hit. Kept by the engine.<br>`push` vec3 [0,0,0] — How hard, in kg m/s, in the world. Kept by the engine.<br>`joints` up to 32 Joint rows — How the parts are bent: the ones that carry it while it falls, all of them at rest. Kept by the engine. |
| `PosedBones` | Turns bones of a skinned character, over what its clips do or added to it: a head that looks aside, a stoop, a raised arm. | `enabled` bool true — Off plays the clips untouched.<br>`bones` up to 32 Bone rows — The bones that are turned: up to 32. A later row turns what the rows above it made. |
| `Effect` | Plays an effect: fire, smoke, magic, a portal, a weapon's trail. The effect is a file, effects/<name>.effect.json, or one of the engine's ready set (docs/EFFECTS.md). | `effect` string "" — Which effect: `fire` is effects/fire.effect.json of the project, or the engine's ready one of that name.<br>`playing` bool true — Whether it plays. One that ends by itself turns this off; turning it on plays it again.<br>`size` number 1 (0.001…1000) — How large it is: 2 is twice as large in every way.<br>`speed` number 1 (0…32) — How fast its time runs: 0.5 is slow motion, 0 holds it still.<br>`strength` number 1 (0…100) — How strong it is, when its file has a `strength` setting: 2 is twice as much.<br>`color` color [1,1,1,0] — Its main colour, when its file has a `color` setting. Alpha 0 keeps the file's own.<br>`offset` vec3 [0,0,0] — Where it is on this entity, in metres, turned with it.<br>`target` entity none — What a beam ends at and a pull draws towards. Empty is the place its file names.<br>`weather_wind` number 1 (0…1) — How much of the scene's Weather wind carries its smoke and leans its flames. 0 is indoors.<br>`seed` int 0 (0…2147483647) — Its dice: two with the same seed look the same. 0 gives each entity its own, new ones every time.<br>`age` number 0 (0…1000000) — Seconds an effect that ends by itself has played. Set by the engine; write 0 to start it again.<br>`starts` int 0 (0…255) — Which of its starts this is, and after 255 from 0 again. Set by the engine, and sent with Playing: so every player sees a hit that comes while the last one is still fading.<br>`settings` up to 8 Setting rows — What this copy changes of the effect's file, by the names the file declares. |
| `BlendShapes` | The shapes (blend shapes, morph targets) a character wears by name, as many as a script drives: a whole face. | `replace` bool false — Off: on top of what the clips, the file and a Morph wear. On: these are all it wears.<br>`shapes` up to 255 Shape rows — The shapes that are worn: up to 255 at a time. Every part of the model that has one of the name wears it. |
| `Fur` | A layered coat of hair on a still or skinned MeshRenderer, shaped and dyed by optional shape, colour and state maps. | `enabled` bool true — Draw the coat over the skin.<br>`part` string "" — Node to coat, like the name after # in a model path. Leave empty to coat the whole model.<br>`length` number 0.075 (0…10) — Longest hair in metres. Zero leaves bare skin.<br>`layers` int 32 (8…96) — Shells from skin to tip. More fill gaps in long hair at a cost.<br>`quality` enum `high` — Maximum layers: low 12, medium 24, high 32. Auto follows picture quality when enabled, otherwise medium on discrete cards and low elsewhere. Full uses all authored layers at every distance.<br>`density` number 640 (0…8192) — Hair cells across one UV tile. Zero leaves bare skin.<br>`root_thickness` number 0.88 (0…1) — Diameter at the root as a fraction of the hair spacing.<br>`tip_thickness` number 0.22 (0…1) — Diameter at the tip as a fraction of the hair spacing.<br>`clump` number 0.38 (0…1) — How closely hairs gather into locks.<br>`curl` number 0.23 (0…1) — How much locks wave along their length.<br>`gravity` number 0.45 (0…1) — How strongly the tips droop.<br>`wind` vec3 [0,0,0] (-32…32) — Breeze in world axes, from -32 to 32 hair lengths on each axis.<br>`root_tint` color [0.32,0.2,0.13,1] — Linear colour multiplying the dye near the skin.<br>`tip_tint` color [1,0.85,0.66,1] — Linear colour multiplying the dye at the ends.<br>`shine` number 0.35 (0…1) — Strength of the glint along each hair.<br>`shape_map` string "" — RGBA PNG under assets/. RGB is rest-space lean (0.5 upright), alpha is length. Empty gives full upright fur.<br>`color_map` string "" — Matching RGB or RGBA PNG under assets/. sRGB dye, opaque alpha. Empty gives white under the tints.<br>`state_map` string "" — Matching linear RGBA PNG under assets/. Red is wetness and green is dirt. Empty gives clean dry fur.<br>`region_map` string "" — Matching 8-bit greyscale PNG under assets/. Each value selects a part of the coat. Zero is unassigned. |
| `ModelScatter` | Many copies of one model from a file of places. No terrain needed. | `mesh` string "" — A glTF model under assets/, optionally #Node. A Material beside this overrides its materials.<br>`places` string "" — A .places file under assets/, each place in it relative to this entity. Empty: Place by hand makes one.<br>`draw_distance` number 500 (1…20000) — Metres from the eye. Copies thin over the last 18%.<br>`cast_shadows` bool true — Nearby copies throw shadows.<br>`solid` bool false — Bodies, characters and rays meet every copy, by a simpler shape of the model. |
<!-- /generated -->

The authoritative list is `.zigame/schema/components/<Name>.json` in any opened project, or
`core.schema.componentSchema(allocator, meta)`.

### Row tables

A component may carry a small **table of rows** as well as its fields: a
fixed-capacity array plus a `u8` count (`ComponentMeta.rows`, built by
`component_meta.describeWithRows`). A row is described by ordinary
`FieldDescriptor`s whose offsets are relative to the row, so nothing generic
needed a new case: the scene file holds a JSON array, the schema describes it as
`items`, the state digest hashes it, `zigame check` validates it and the drawer
will draw it as rows.

```json
"Trigger": {
  "size": [1, 1, 1],
  "filter_tag": "player",
  "reactions": [
    { "on": "enter", "event": "", "do": "load_scene", "target": "scenes/win.json", "value": "" }
  ]
}
```

Rules: a write **replaces** the whole list (a scene file says what the table is,
never what to append); a row's omitted keys take the row type's defaults; more
rows than the capacity is an error naming the limit; rows past the count are
blanked, so the bytes — and every saved file — are deterministic. A behaviour's
`reactions` (below), `Variables.vars` and `Screens.screens` are such tables. Lua
writes one in the same shape: docs/SCRIPTING.md → "Rows".

### Reactions

Any behaviour component carries a `reactions` table: at most **four** rows of
`{ on, event, do, target, value }`, run when the component emits the event the
row names. Four columns and a value are the whole model — a behaviour that needs
more is a script, and a script subscribes to the very same events with
`zigame.on` (docs/SCRIPTING.md → "Events").

| Column | What it holds |
| --- | --- |
| `on` | `enter`, `exit`, `stay`, `hit`, `timer`, `death`, `collect`, `variable`, `arrived`, `loop`, `spawned`, `fire`, `clip_end` or `custom`; on a screen also `click`, `focus`, `select`, `activate`, `change`, `submit`, `link`, `menu`, `yes`, `no`, `drag`, `drop`, `refuse` and `discard` |
| `event` | for `custom`, the event name to match; for `variable`, which variable. Empty matches any |
| `do` | the action, below |
| `target` | what it acts on; empty means this entity |
| `value` | the value, as text: a number, `true`/`false`, a word, an enum variant, or `1, 2, 3` for a vector |

| `do` | `target` | `value` |
| --- | --- | --- |
| `destroy` | empty (this entity) or an entity's name | — |
| `set_field` | `Component.field`, or `Name/Component.field` for another entity | the new value |
| `add_to_variable` | the variable's name | how much (default 1) |
| `set_variable` | the variable's name | a number, `true`/`false`, or a word |
| `play_sound` | a sound file under `assets/` | volume (default 1) |
| `cue` | a cue's name, or the path of a sound, a prefab or an effect file: seen and heard on every machine of a match ("Cues") | who it is about: empty (this entity) or `other` (the one the event names: who was hit, who came in) |
| `play_effect` | an effect's name (docs/EFFECTS.md), played where this entity is; empty plays this entity's own `Effect` again | its settings: `size=2 color=#66ccff` |
| `show_text` | the name of an entity with a `Label`, or of a screen's `Text` | the line to show |
| `load_scene` | a scene file | how: empty or `replace`, `additive`, `unload`, or `swap` (load it and unload the scene this row's entity is in) — "Several scenes at once" |
| `emit_event` | the event's name, at most 31 bytes: a script that listens for a longer one hears nothing (`zigame check` says so) | a number carried with it. On a screen only the widget's own rows hear it; a script hears the press by itself, as `ui_click` (UI.md → "A button that tells a script something") |
| `enable` / `disable` | `Component`, or `Name/Component` | — |
| `show_screen` | a screen in the scene's `Screens` list | — |
| `hide_screen` | a screen's name; empty is the screen the row is on | — |
| `toggle_screen` | a screen's name | — |
| `quit_game` | — | — |
| `rumble` | — (the player's controllers) | a pattern's name, with its strength or without (`hit`, `explosion, 0.5`), or `low, high, seconds`: one number drives both motors, missing ones default to 0.5 and 0.25 s (below, "Rumble") |
| `start_level` | a level of the start scene's `Levels`: its name, its number from 1, `next`, `current`, or empty to continue ("Levels and progression") | — |
| `complete_level` | — (the level being played) | — |
| `pad_light` | — (the player's controllers) | a colour and for how long, `#ff3300, 0.3`; a colour alone stays, and empty is the player's own again (below, "The light") |
| `leave_level` | — (back to the menu) | — |
| `enter_context` / `leave_context` | a context of the input map ("Contexts") | whose buttons, a player from 1; empty is the player who came (a trigger's visitor with a `PlayerSlot`), else this entity's, else 1 |
| `type_text` | a `TextField` of the screen the button is on; empty is the one that is typed in (docs/UI.md → "Typing") | the text |
| `type_key` | the same | `Backspace`, `Delete`, `Return`, `Left`, `Right`, `Up`, `Down`, `Home`, `End`, `Clear` or `Done` |
| `ask` | what the question is called; its answer is the event `yes` or `no` with that name, about whoever carries the row | the question: `Destroy {item.name}?` (docs/UI.md → "Menus and questions") |

**Which component emits which**, so a row can be written without reading any
source: `Button` → `click` and `focus`, `List` → `select` and `activate`, `TextField` and `Slider` → `change`, `submit` and `focus`, `Toggle`, `Tabs` and `Dropdown` → `click`, `change` and `focus`, a rich `Text` → `link` and `ContextMenu` → `menu`, for the rows of the list and the screen it is in (docs/UI.md), whatever has an `ask` row → `yes` and `no`, `Draggable` → `drag` and `discard`, `DropSlot` → `drop` and `refuse`; `Trigger`/`Checkpoint`/`Switch` → `enter`, `exit`, `stay`; `Timer` →
`timer`; `Lifetime` and `Health` → `death`; `Hitbox` and `Projectile` → `hit`
(twice: once about the victim, once about the attacker, so either side can
react); `Collectible` → `collect`; `Mover` → `arrived` and `loop`; `Spawner` →
`spawned`; `Shooter` → `fire`; `SpriteAnimator` → `clip_end`. More arrive as
`custom` events with a name: `landed` and `fell` (`CharacterBody`), `ragdoll_hit`,
`ragdoll_fell`, `ragdoll_settled` and `ragdoll_up` (`Ragdoll`, about what carries it), `respawn` and — once,
for the death after the last of its `lives` — `out_of_lives` (`Respawn`, what a game over
is a row to), `opened` and `closed` (`Door`), `scene_loading` (`SceneLoader`),
`level_started`, `level_completed` and `game_completed` (`Levels`).

**A door that opens when the player comes near** needs no script: a `Door`, and a `Switch` with the
same `link` whose box is the ground in front of it. The player carries `Tag` `player` (the
`Switch`'s `filter_tag`); `"trigger": "interact"` makes it a lever instead.

```json
[
  { "name": "Gate", "components": { "Door": { "link": "gate", "move": [0, 3, 0], "speed": 4 } } },
  { "name": "Gate Plate", "components": { "Switch": { "link": "gate", "trigger": "enter", "size": [2, 1, 2] } } }
]
```

`enable`/`disable` writes whichever switch the component has — `enabled`, else
`visible`, else `playing`. `load_scene` is performed **after** the frame (a world
cannot be replaced while it is being walked); a `replace` stops play and resets the
harness like every scene load, while `additive`, `unload` and `swap` change the world
in place and play goes on. `zigame check` refuses a row that names a component
or field that does not exist, a variable the scene does not declare, a clip or
scene that is not there, or a `load_scene` value that is not one of the four modes,
and warns about an entity name nothing in the scene answers to.

### Variables

The game's own numbers live in one `Variables` component — the templates put it
on an entity called `Game`. Each row is a name, a kind (`number`, `text` or
`flag`), the value, and a **description** the drawer shows and the agent reads:

```json
"Variables": {
  "vars": [
    { "name": "coins", "kind": "number", "number": 0, "text": "", "flag": false,
      "description": "How many pickups have been taken" }
  ]
}
```

- **One table per scene.** A second is a `zigame check` error; the lookup always
  takes the lowest entity id, so even a broken scene behaves the same way twice.
- **A `Label` binds to them:** `"Coins: {coins} / {total}"` shows the values and
  follows them (docs/HUD.md). The authored line with its braces is what the file
  holds; the substituted line is runtime state. A `{name}` no variable answers is
  shown as written **and** is a `zigame check` error — a HUD that silently shows
  nothing is how a typo survives a playtest.
- **The doors:** `zigame.vars.get/set/add` in Lua, the `set_variable` /
  `get_variables` ops (their MCP tools, and `zigame vars <dir> ls|set|add`, which
  writes the value back into the scene file), `t.var(name)` in a play test, and
  the `add_to_variable` / `set_variable` reaction rows. Every change emits a
  `variable` event and a `variable_changed` row in the event trace (one a script
  writes on every frame has few: docs/TESTING.md → "Event trace").
- A name the scene does not declare is refused rather than created; `set_variable`
  takes `declare: true` to add one on purpose.

### Environment

The world around the scene lives in one `Environment` component (docs/RENDERING.md →
"Environment") — the templates that have one put it on an entity called
`Environment`:

```json
"Environment": {
  "sky": "gradient",
  "zenith_color": [0.06, 0.16, 0.45, 1], "horizon_color": [0.32, 0.4, 0.52, 1], "ground_color": [0.1, 0.09, 0.08, 1],
  "hdri": "", "hdri_rotation": 0,
  "sky_intensity": 1, "ambient_intensity": 1, "reflection_intensity": 1,
  "fog": "linear", "fog_color": [0.32, 0.4, 0.52, 1], "fog_start": 10, "fog_end": 80,
  "shadow_quality": "high"
}
```

- **One per scene.** A second is a `zigame check` warning naming every one of them and
  the one that draws (the lowest id, so a scene that has two renders the same way
  twice). **A scene with none
  renders exactly as it did before the component existed**: the flat ambient, the plain
  background, the 4096² shadow.
- **`sky`** is `color` (`sky_color` everywhere), `gradient` (`zenith_color` overhead,
  `horizon_color` at eye level, `ground_color` below) or `hdri` — a Radiance `.hdr`
  panorama under `assets/` (2:1 equirectangular, RGBE; `.exr` is not read), turned by
  `hdri_rotation` degrees — or `atmosphere`, the light a planet's air scatters, with a sun
  placed by `time_of_day` and moved by `day_length` (docs/RENDERING.md → "The atmosphere
  sky"). Every colour is **linear light, tone-mapped with the scene**, so
  a metal crate's reflection of the sky is the sky's colour; `sky_intensity` scales the
  whole sky, `ambient_intensity` and `reflection_intensity` the two halves of the light it
  throws.
- **`fog`** is `none`, `linear` (`fog_start` to `fog_end`, metres) or `exponential`
  (`fog_density` per metre, thinning upward by `fog_height_falloff` from `fog_height`).
  Meshes, sprites and particles fade into `fog_color`; the sky itself is not fogged, so a
  fog colour equal to the horizon melts the distance into it.
- **`shadow_quality`** is the sun's map and filter: `low` (1024², one tap), `medium`
  (2048², 3×3) or `high` (4096², 3×3).
- **`shadow_memory`** (1.1.0) is how many megabytes of graphics memory the second pictures of kept
  shadow maps may take: 128 by default, 0 for none. The shadows look the same with less and take more
  time to draw (docs/RENDERING.md → "Kept shadow maps").
- **`shadow_lights`** (1.1.0) is how many point and spot lights have a shadow at once, up to 64, the
  most important first. 0, the default, is eight of each, or up to 16 in all in a scene that has more than
  eight of a kind and `bounced_light` on (docs/RENDERING.md → "More lights with shadows").
- **`contact_shadows`** (1.1.0) is how far the fine shadows where things touch reach, in metres: 0.3
  suits a room, 0, the default, is off (docs/RENDERING.md → "Contact shadows").
- **`bounced_light`** (1.1.0) is `off`, `low`, `medium` or `high`: light that reaches a surface by way of
  others, and the sky's light only where the sky is seen, so a room is lit by its window. There is
  nothing to place or bake (docs/RENDERING.md → "Bounced light"). A file has the field only when it
  is on.
- **`zigame check`** refuses an `hdri` sky with no file, a path that leaves the project, a
  file that is missing or is not a Radiance file (naming why: not `#?RADIANCE`, rotated,
  cut short, a broken scanline, larger than 16384 × 8192), and linear fog whose end is not
  past its start; it warns about a panorama that is not 2:1, an HDRI path set while the sky
  is something else, exponential fog with no density, a second `Environment`, and a
  `FogVolume` while `air` is off. Of the weather it warns about a second `Weather`, one in a 2D
  project, and a `NightLight` with neither a `Light` nor a mesh beside it; of the clouds, a second `Clouds`,
  a `top` that is not over `bottom`, a 2D project, an `hdri` sky and a scene with no `Environment`.
- **The doors:** the component is edited like any other (`set_component`, the drawer,
  `self:set` in Lua). `get_environment` / `set_environment` (MCP tools; `zigame
  environment <dir> ls | set <json-object> | preset <noon|sunset|night>`, which saves the
  default scene; the drawer's Noon / Sunset / Night buttons) read it and patch it, making it when the
  scene has none: `set_environment` takes `{"preset": "sunset", "environment": {...fields},
  "weather": {...fields}}` — any of them, the preset first — and validates everything before anything
  changes. `weather` is the scene's `Weather` (docs/RENDERING.md → "Weather"), with doors of its own:
  `zigame weather <dir> ls | set <kind> [--in <seconds>]` and `/weather` in the chat.
  A **sun preset** (`environment/presets.zig`) is a write, not a mode: it puts plain
  numbers into the sky, ambient, reflection and fog-colour fields and into the scene's
  first directional `Light` (turning its `Transform`, setting its colour and intensity — a
  `Sun` is made if there is none), and leaves the fog mode and distances, the shadow
  quality, the HDRI path and the sun's position alone. Nothing in the file names the
  preset afterwards.

### Script fields

A `Script` component also carries whatever its own file declares with
`zigame.fields { speed = { 5, min = 0, max = 20, desc = "metres per second" } }`
(docs/SCRIPTING.md → "Script fields"). They are ordinary fields of the component
as far as this file is concerned:

```json
"Script": { "path": "scripts/tuned.lua", "enabled": true, "speed": 12 }
```

The values live here, never in the script. The descriptors come from the
registry's `DynamicFields` hook (`src/scripting/script_fields.zig`), which reads
the declaration from the file **without running it**; a field the declaration
does not have is the usual unknown-field error, and a value outside the declared
range is refused with a message naming it.

## Prefabs

A **prefab** is a thing made once and used many times — the player, a crate, an enemy with
its hat and its hitbox — kept as `prefabs/<name>.json`. It is an ordinary scene file (the
format above, `"zigame_scene": 1`) with **exactly one root**; its ids are its own. A scene
that uses one stores an **instance**: one entity entry with a `"prefab"` key instead of the
whole subtree. The code is
`src/scene/prefab.zig`.

```json
{
  "id": 12,
  "name": "Player",
  "parent": null,
  "prefab": {
    "source": "prefabs/player.json",
    "ids": {"1": 13, "2": 14, "3": null},
    "overrides": {
      "2": {
        "components": {
          "MeshRenderer": {
            "material": "gold"
          }
        }
      }
    }
  },
  "components": {
    "Transform": {
      "position": [3, 0, 0]
    }
  }
}
```

| Key | What it says |
| --- | --- |
| `id`, `name`, `parent`, `children` | the instance ROOT's, like any entry (`name` absent or `null` takes the prefab root's) |
| `prefab` | the prefab file; with nothing else to say, just the path: `"prefab": "prefabs/player.json"` |
| `prefab.ids` | every other entity of the prefab, by its id **in the prefab file**, mapped to its id in this scene — so an instance's entities keep their ids across save and load like any entity, and a `FollowCamera.target` or a save slot naming one keeps naming it. `null` is an entity this instance deleted (its subtree goes with it). A prefab entity the map does not name (the prefab grew one) gets a fresh id, written on the next save |
| `prefab.overrides` | the other entities' overrides, keyed like `ids`: `name`, `children` (a sibling order) and `components` |
| `components` | the ROOT's overrides |

**Only what differs is written.** A component object lists only the fields whose value is
not the prefab's (a row table is replaced whole, as everywhere); `"Spinner": null` removes a
component the prefab has; a component the prefab entity does not have is written whole. An
entity someone ADDED under an instance is an ordinary entry whose `parent` is one of the
instance's ids. A save of an untouched instance writes its ids and its placement and
nothing else, and a second save of a loaded scene is byte-identical — instances included.

**Where an instance stands is its own.** The root's `Transform.position` and `.rotation`
are overrides like any other field, but `make_prefab` writes the prefab's root at the
origin (so every instance stores its placement the same way), `apply_prefab` never writes
them into the prefab, and reverting a whole instance keeps them.

**In memory an instance is ordinary entities.** The loader expands every entry, and each
entity it makes carries a `Prefab` component: `source` (the file, on the root only), `root`
(the instance root) and `local` (its id in the prefab file). The tick, the renderer,
physics, scripts, the play snapshot and the state digest see plain entities. `get_entity`
shows the EFFECTIVE values, and for an entity of an instance a `prefab` block:

```json
"prefab": {"source": "prefabs/player.json", "root": 12, "entity": 2,
           "overrides": [{"component": "MeshRenderer", "field": "material", "kind": "changed"}]}
```

(`kind` is `changed`, `added`, `removed`, or `renamed` for the entity's name.) The
`Prefab` component is never written into a scene file — a save collapses each instance back
to its entry — except in the expanded form a play snapshot and `snapshots/*.json` use, which
load back exactly because it is there. Removing it from an instance root (`remove_component
Prefab`) unpacks the instance: the next save writes its entities in full.

**Nested prefabs.** A prefab file may hold instance entries of other prefabs; loading
expands them recursively. In a scene every entity of a nested instance belongs to the
OUTER instance (its `ids` and `overrides` keys are the outer prefab file's ids); the inner
structure lives in the prefab file, and `apply_prefab` rewrites it there. A prefab that
contains itself — directly or through another — is refused with the chain (`prefabs/a.json
-> prefabs/b.json -> prefabs/a.json`); nesting stops at 16 levels. **What one document
expands to is bounded too**: no prefab and no scene may expand past `prefab.max_entities`
(1,048,576 — the format's own id limit, so nothing is made that could not be saved), counted
before a single instance is made. Depth alone did not bound it: five files of 64 instances
each expand to billions of entities, and opening such a project used to hang the editor.
 `apply_prefab` refuses to write a prefab that would hold an instance of
itself (a second crate placed inside the crate being applied): the file used to be written,
then refused everywhere it is placed.

**Copies.** `duplicate` of an instance root copies the whole instance and the copy is a
second instance. A copied entity from INSIDE an instance is an ordinary entity (its link is
dropped): it is not the prefab's.

**When a prefab changes under its instances.** An override or an `ids` entry for an entity
the prefab no longer has is skipped with a note (a `check` warning at the instance's line)
and dropped on the next save; an entity someone added under a prefab entity that is gone
moves up to the instance root. A prefab author deleting a child never makes a level fail
to load. A missing prefab file, a cycle, a prefab without exactly one root, an unknown
component or field are errors.

**The doors** — each one `ops` function, a CLI command and an MCP tool:

| Op | CLI | MCP | What it does |
| --- | --- | --- | --- |
| `listPrefabs` | `zigame prefab <dir> ls [--json]` | `list_prefabs` | every `prefabs/*.json`, then every package's `packages/<name>/prefabs/*.json`: path, root name, entity count, how many instance entries name it in `scenes/` and `prefabs/` (`used_by`), how many are in the open scene, and why one does not load |
| `makePrefab` | `zigame prefab <dir> make <id> [--out prefabs/x.json]` | `make_prefab` | save an entity and its subtree as a prefab (never overwriting a file); the entity becomes its instance. From an instance root it makes a **variant** (a prefab whose root is an instance of the first). References out of the subtree are cleared in the file and kept by this instance |
| `instantiate` | `zigame prefab <dir> instantiate <path> [--at x,y,z] [--standing] [--parent id] [--name N]` | `instantiate` | a new instance with fresh ids, placed and parented; with no name, the prefab root's made unique like a duplicate's (`Player`, then `Player_2`); `standing` (`--standing`) makes the position a point ON a surface — the instance is lifted so its lowest point rests there (`scene/footprint.zig`: visible meshes by their box, a glTF by its measured box, enabled colliders around their offset, a `CharacterBody` capsule centred on the entity), the way a dropped model stands; allowed while playing (Stop takes it away) |
| `applyPrefab` | `zigame prefab <dir> apply <id>` | `apply_prefab` | the instance's overrides, added and deleted entities become the prefab's; every other instance follows except where it overrides the same thing. Refused while playing. It rewrites a file every scene reads, inside the project: a project edit the turn's checkpoint keeps and Undo reverts, so the agent's call raises no card |
| `revertOverrides` | `zigame prefab <dir> revert <id> [--component C [--field F]]` | `revert_overrides` | back to the prefab: one field, one component (restoring a removed one, removing an added one), one entity, or — on the root with no component — the whole instance, keeping its placement and what was added under it |


Each of those person actions, and each CLI command, is one `edit:` checkpoint; the MCP tools
make none (the agent's turn ends in its own). `make_prefab` refuses while playing too
(`PlayInProgress`: a prefab is made from the scene, not from a moment of play).

**How it is wired: two passes.** `scene/prefab.zig` is two separate passes over the plain
scene serializer: `loadText` / `loadDocument` EXPAND every instance entry after reading, and
`writeDocument` COLLAPSES every instance back to its entry before writing — a world with no
`Prefab` link writes exactly as `worldToJson` does. `Session.prefabs` (a `prefab.Library`)
keeps the prefab texts the live world was expanded from: every scene load replaces it, a save
diffs each instance against it, and a change under `prefabs/` reaches the instances through
`Session.onPrefabChanged` ("Hot reload"). ⚠ Every path that reads or writes a SCENE FILE goes
through the two passes (`loadSceneFile`, `opSaveScene`, `check`, and every scene `scene_ops`
reads or writes — "Several scenes at once"); calling `serialization` on a scene file directly
leaves an instance unexpanded on read and written out in full on save. Only the play snapshot
and `snapshots/*.json` keep the expanded form.

## Placing many at once

**`place`** (`ops/place_ops.zig`; MCP `place`, `/place`, `zigame scene <dir> place`) puts a
table of entities and prefab instances into one scene in one call, with one `edit: Placed …`
checkpoint: a level's trees, rocks and coins, a row of cameras, or a whole screen.

```json
{ "scene": "scenes/level1.json", "group": "Palm",
  "entities": [
    { "prefab": "prefabs/palm.json", "position": [4, 0, -6], "rotation": [0, 35, 0], "scale": 1.2 },
    { "prefab": "prefabs/palm.json", "position": [9, 0, -2], "standing": true } ] }
```

A row is `name`, `prefab`, `position`, `rotation` (degrees about X, Y, Z), `scale` (a number
or three), `look_at` (a world point, aimed as `aim` aims; `flat` keeps it level), `standing`
(the position is a point on the ground: lifted as `instantiate --standing` lifts),
`components` (`{"Component": {fields}}`, overrides on a prefab row) and `children` (rows under
it, at most 16 a parent, 8 deep). Any other key is refused, so a typo is not dropped.

- **`scene`** is the file; omitted, the active scene. A loaded scene is changed in the live
  world and saved as `save_scene` saves it (with several loaded, the rows belong to the scene
  named, not the active one). One that is not loaded is read and written through the prefab
  passes against the project's prefabs, as `duplicate_scene` reads one, so a prefab row is one
  instance entry in the file. A missing file under `scenes/` or `ui/` is made; a shown screen
  rebuilds from its file as it does for any write (docs/UI.md).
- **`group`** names the rows `<group> 1`, `<group> 2`, …, and placing the group again first
  removes every root of that scene named `<group> <number>`: a re-run replaces its own
  entities and never a hand-placed one. (Not a folder entity: a parent holds 16 children.)
  A group with no rows removes it. **`clear`** empties the scene first (a screen written whole).
- **All or nothing.** Every row is made before anything is removed; a refused row is named
  (`row 2: "positon" is not a row key`, `row 1.1: give it a name`) and nothing is written,
  removed or checkpointed. Refused while the game plays. At most 2048 entities a call.
- The answer is one line: rows, entities, what was removed, the root ids (first and last past
  24) and the checkpoint. Tests: `ops/place_ops_tests.zig`, `mcp/authoring_tools_tests.zig`.

## Many entities in one call

An agent that reads or tunes many entities one call at a time pays for each call: a round trip
through the mailbox (up to one frame), a card in the chat, an answer it re-reads on every later
call, and one more edit toward the checkpoint reminder. Two tools take the whole set at once
(`ops/entity_batch_ops.zig`).

**`get_entities`** (MCP, `/get_entities`, `zigame scene <dir> read`) reads many entities: id,
name, parent and their components' fields. `entities` takes ids (answered in that order; an id
that is not alive is listed under `missing`); without them, `filter` (part of the name, any
case) and `component` (holding it) pick them as `list_entities` would. `components` answers only
those components of each entity. A field at its component's default is left out unless
`all_fields` (the CLI prints every field). The answer is lean: the rows that fit the budget,
then `more` and a `next` naming `offset`, `components` and `detail` (src/mcp/answer_budget.zig);
only that page is read and written, never the whole match. At most 4096 ids and 64 component
names a call; an id or a name asked twice is answered once.

**`edit_entities`** (MCP, `/edit_entities`, `zigame scene <dir> edit <rows-json | rows.json | ->`)
applies a list of edits, in order, all or nothing:

```json
{ "edits": [
  { "entity": 12, "component": "Transform", "fields": { "position": [0.5, 1, 0] } },
  { "do": "remove_component", "entity": 12, "component": "RigidBody" },
  { "do": "rename", "entity": 13, "name": "Eight ball" },
  { "do": "destroy", "entity": 14 },
  { "do": "spawn", "name": "Chalk", "components": { "Transform": {} }, "parent": 3 } ] }
```

- A row is one single tool's arguments, and `do` names the tool: `set_component` (the default),
  `remove_component`, `rename`, `destroy` or `spawn`. Any other key is refused, so a typo is not
  dropped. At most 4096 rows a call, and the list may not nest arrays and objects deeper than 64
  levels (nor may a `set_component` call's `fields`): a deeper one is refused before it is read.
- **Spawn first, then edit.** A row cannot name an entity a row above in the same list spawned:
  its id is not known until the list is made. Spawn in one call (a `spawn` row may carry its
  components and parent), then edit with the ids its answer gives.
- **Checked whole first.** Every row is checked against the world as the rows above would leave
  it: a field set onto a copy, a component a row above added or removed, an entity a row above
  destroyed (with its children), a parent's 16 children. A refused row is named by its index and
  why (`edits[2]: Transform has no field "positon"; nothing changed`) and nothing changes.
- **The same as the singles.** The rows then apply in order through the single ops' own code, so
  a batch leaves the same scene and state digest as the same calls one by one
  (`ops/entity_batch_ops_tests.zig`). While the game plays, the agent's set, remove and rename
  rows reach the scene Stop restores, as its single edits do, in one rewrite of it; its spawn
  and destroy rows change the running game only, and the answer says so. A row the saved copy
  cannot take (a `Script` field it does not declare) is left out of it with a log line and named
  in the answer, the rest still reach it, and the call still succeeds: the running game has every
  row, and an error would have the agent send them again.
- **One step.** The tool makes no checkpoint of its own and counts as one edit toward the
  reminder; `/edit_entities` asks first, as `/destroy` does (a list may destroy), then makes one
  `edit:` checkpoint, and the CLI saves the scene once (one hot reload). The answer is one line:
  "set 452 fields on 140 entities, in 140 rows". It names every id the `spawn` rows made, in
  row order, three or more in a row written first-last either way ("spawned 40 (7-5, 41-74, 3,
  90, 91)": ids a free list hands back count down).
- Like the single edits, the agent's list raises no approval card (`agent/api.zig`'s
  `auto_approved_mutators`). In a lane's view, the list runs on the editor's copy at once and goes
  to the lane as one `edit_entities` call (`editor/lane_views_edit.zig`); an entity its spawn rows
  made, selected on the copy, follows the id the lane gave it, as a single `spawn` does.
- **A selector instead of an id.** A row may name the entities it edits by what they are:
  `{"where": {"tag": "ball"}}` (or `{"where": {"name": "Ball"}}`, an exact name),
  `{"prefab": "prefabs/ball.json"}` (its instances), `{"spawner": 12}` (that Spawner's
  copies, while the game plays) or `{"has": "RigidBody"}`. The row edits every match, the whole
  call stays all or nothing, and the answer counts what changed: `set 500 fields on 500 entities,
  in 1 row`. A selector that matches nothing is refused, as is one with an id beside
  it, or on a `spawn` row. While the game is stopped a Spawner's copies are not in the scene, so
  `{"spawner": 12}` says where the change belongs: the template, or the spawner's `variations`
  rows (`unpack_spawner` makes them ordinary entities). `get_entities` takes the same keys and
  answers the matches with `differs`, the fields that are not the same on all of them
  (`Transform.position`, `Material.base_color`).
- After three single `get_entity` calls in a row, or three single edits, the answer adds one
  `next:` line naming the batch tool (again every tenth call of the run); any other tool ends the
  run, and a call that failed neither counts nor ends it (`CheckpointReminder.noteRun`,
  `mcp/entity_batch_tools_tests.zig`).

## Spawners: one entity, many copies

Many similar things (500 balls, a field of coins, a wave of enemies) are **one `Spawner`** and
one template, never an entity each. The scene file holds the spawner and its template; the
copies are made when the game starts and never saved, so 500 balls cost the file about a
kilobyte, less than one saved ball, and edits to the template or the spawner reach every copy
at the next Play.

```json
"Spawner": { "prefab": 3, "burst": 500, "layout": "grid", "grid": [10, 5, 10],
             "spacing": [0.5, 0.5, 0.5], "seed": 7,
             "variations": [ { "field": "velocity", "min": [-1.5, 0, -1.5, 0], "max": [1.5, 3, 1.5, 0] },
                             { "field": "Material.base_color", "min": [0.2, 0.2, 0.2, 1], "max": [1, 1, 1, 1] } ] }
```

- **`burst`** copies are made on the first frame of play (at most 4,096 a frame; a bigger
  burst finishes over the next frames), and again on `spawn_now`. The clock (`interval`,
  `max_alive`, `count`) makes more after it; `count` includes the burst. A burst
  emits one `spawned` event, whose `value` is how many it made.
- **`layout`** places them: `box` scatters them in `area` round `offset`, `grid`
  lines them up `grid` (counts on x, y, z; a 0 is worked out from the burst) `spacing` apart,
  centred on the spawner on x and z and stacked up from it, `ring` puts them round a circle of
  `radius` about the y axis, and `line`
  spreads them from `offset` to `to`. For grid, ring and line, a non-zero `area` scatters each
  copy round its point.
- **`seed`** picks the scatter and the variations (0 uses the spawner's id): the same seed
  gives the same copies on every machine, every run and after a reload.
- **`variations`** rows (at most 8) give each copy its own value, drawn between `min` and `max`:
  `velocity` (how fast it starts, given to its physics body), or any number, vector or colour
  field as `Component.field` (`Transform.scale`, `Material.base_color`, `Light.intensity`). A
  copy missing the component gets it with its defaults first. `uniform` draws once for every
  lane (a size that keeps its shape, a grey). A row naming no field, a component that does not
  exist or a field that is not a number is refused when it is written, with the reason
  (`Spawner.variations[0].field "Nope.x": there is no component named Nope`).
- **In the editor**, while stopped, the burst is drawn where Play will put it (a template made
  of a primitive mesh); the scene tree shows the spawner as one row, `Balls ×500`, and the
  copies none; a click on a copy in the view, stopped or playing, selects the spawner. Stop
  removes the copies with the rest of the play.
- **`unpack_spawner`** (MCP, `/unpack_spawner`, `zigame scene <dir> unpack <id>`) makes the
  burst ordinary entities where the editor drew them, in one undo step, and sets the burst to
  0: from then on they are saved, and each can be edited alone. It is refused while the game
  plays and for a spawner with no burst or no template. The agent's call raises no approval
  card, for Claude Code or Codex, as `edit_entities` and `spawn` do.
- An agent that spawns the fifth entity in a row with the same components gets a `next:` line
  naming the Spawner (`CheckpointReminder.noteSpawn`).

## Cues

**A cue is what a moment looks and sounds like**: sparks and a thud for a hit, a glow for a heal.
It is seen and heard and changes nothing a rule reads, so it is written once, in a file of its
own, played by name from anywhere, and told over a network in a few bytes where the effect itself
would cost hundreds (docs/NETWORKING.md → "Cues").

`cues/hit.cue.json`, every key optional:

```json
{
  "effect": "prefabs/sparks.json", "life": 0.5, "follow": false,
  "sound": "assets/hit.wav", "volume": 0.8, "pitch": 1, "pitch_spread": 0.1, "bus": "sfx", "flat": false,
  "animation": "Flinch", "layer": "Upper", "trigger": "",
  "range": 0
}
```

| Key | |
| --- | --- |
| `effect` | an effect by its name (`explosion`, `boss/slam`: docs/EFFECTS.md), or a prefab, the project's or a package's. It is put at the place, turned to the surface when there is one. Of a prefab only what is for the eye and the ear is kept: meshes, particles, effects, trails, lights, sounds, a `Mover`, a `Label`; no body, script or camera, and no rule: what a `Mover`'s rows would start when it arrives does not start |
| `life` | seconds until it is gone (0.05 to 600, default 2); a part with a shorter `Lifetime` goes when that ends, and an effect by its name that ends by itself plays to its end |
| `follow` | it rides on the entity the cue is about, and stays where it was when that is gone |
| `sound` | a sound file, heard from the place, or everywhere alike with `flat` |
| `volume`, `pitch`, `bus` | as in `AudioSource`; an empty bus is `sfx` |
| `pitch_spread` | up to this much higher or lower each time (0 to 1) |
| `animation`, `layer` | a clip the entity plays once, on that row of its `AnimationLayers`; the layer then goes back to what it played |
| `trigger` | a trigger of the entity's `AnimationStates` machine to fire |
| `range` | in a match: how far from a player's own character it is sent to them, in metres; 0 is everyone who has the entity |

- **Play one** with a reaction row (`{"on":"hit","do":"cue","target":"hit"}`), from Lua
  (`zigame.cue("hit", crate)`, docs/SCRIPTING.md → "Cues"), or with the `play_cue` tool, which
  answers what was seen and heard.
- **A lamp in an effect stands in the middle of whoever the cue is about**, and their own body hides
  all its light while it casts shadows: give that `Light` `"cast_shadows": false`, or raise it on a
  child of the effect. `zigame check` says so.
- **A cue that is only one thing needs no file**: `assets/hit.wav`, `prefabs/sparks.json` or
  `effects/slam.effect.json` in the name's place is a cue of that alone.
- An effect is made of entities of the running game with names of their own. They are never saved, and
  Stop takes them all. One effect has 64 at most: a cue with a bigger one is not played, and says
  so. All the effects together have 256: the oldest go to make room for a new one.
- A change to the file is heard at the next play of it, with no restart. `zigame check` names a file
  that does not read, an effect or a sound that is not there, an effect of too many entities, and a
  row whose cue does not exist, in a scene and in a prefab.

## Several scenes at once

A game bigger than one screen is a **persistent scene** — the player, the camera, the
`Screens` and the `Variables`, everything that lasts the whole game — with **levels loaded
under it**, one file each. They share the one live `World` the renderer, the
physics, the scripts and the harness already walk; each file keeps its own ids.

```json
{ "id": 2, "name": "Game", "parent": null, "components": {
    "Screens":   { "screens": [ { "name": "hud", "path": "ui/hud.json", "show_on_start": true } ] },
    "SubScenes": { "scenes":  [ { "path": "scenes/level1.json" } ] } } }
```

- **The start scene is the persistent one.** Its `SubScenes` rows are loaded under it,
  additively, whenever it is opened as the base: by the game at launch, by the editor when
  a person opens it, by a play test's `t.load`, by a Retry that reloads it. What a person
  edits is what the game starts with. Only the base's list is read (a level's own
  `SubScenes` is ignored while it is loaded under another scene), so a list never recurses.
- **The base keeps its ids.** The scene `load_scene` replaced everything with is loaded
  exactly as it always was: its file ids are its live ids, and a project that never loads a
  second scene is byte-for-byte what it was.
- **Every further scene is remapped.** Two files both use id 3, so an additive scene's
  entities get fresh live ids — above every id the world has handed out, in ascending
  file-id order, so a replay gets the same ids — and a hidden record (`SceneMember`, never
  registered, so never saved, hashed, drawn or scripted) remembers each one's scene and its
  id in its file. `get_entity` and the drawer show live ids; the file keeps its own, and
  `get_entity` says which (`"scene": "scenes/level1.json", "file_id": 2`) whenever more than
  one scene is loaded.
- **Each scene saves to its own file.** `save_scene` of a loaded scene's path writes that
  scene's entities only, under its file ids; another path saves the base there (save-as).
  `checkpoint` and `Ctrl+S` write every loaded scene. A scene nobody touched re-saves
  byte-identical. A new entity gets the next free id in its file.
- **Prefab instances are instances in every loaded scene.** A level is read with each
  instance expanded and written with each collapsed back to its entry, through the same
  prefab passes (and the same library) as the base ("Prefabs"), so an instance in level two
  stores only its overrides in level two's file.
- **Who an entity belongs to:** its own record, else its parent's scene, else the
  **active** scene — the edit target, the base until `set_active_scene` (MCP, the `/scenes`
  sheet) moves it. A Spawner's copy and a Shooter's bullet are in their maker's scene, a
  duplicated root in its original's, and a reparent across scenes moves the subtree.
- **Entity fields are per file.** A `FollowCamera.target` or a `Spawner.prefab` in one
  scene that points into another cannot be saved as an id; it is saved as none, with a
  warning naming the file. Across scenes, name the entity: a reaction row's target, a
  `Bar`'s `Name/Component.field` and `zigame.world.find` all look names up in the whole
  world.
- **What a Spawner copies.** An entity field inside the template that points inside it (a
  child's `FollowCamera.target` at its sibling) points at the copy's own entity; one that
  points outside is kept. A template that holds its own Spawner (the Spawner is the
  template, or under it) makes nothing, and the clocks of all the Spawners in a world make at most 64
  copies a tick between them (bursts, 4,096).
- **The singletons are the base's.** `Screens`, `Variables`, `SubScenes` and the
  `Environment` are read from the lowest id, which is the base's (its ids are below
  everything loaded under it): a level's own is ignored while it is loaded under another
  scene. A level's `Environment` is drawn only when the base has none (then the
  earliest-loaded level's); `get_environment` answers the one drawn and `set_environment`
  edits it, and `check` counts `Environment`s per file, never across two.
- **At most eight** scenes are loaded at once, the base and seven more.
- **A snapshot is one world, not a set.** `zigame snapshot` writes the whole live world
  (every loaded scene, live ids) as one scene file, and `load_snapshot` brings it back as
  one scene — right for testing from the middle of a game, and the reason a snapshot
  loaded in the editor should not be saved over a level's file. A save (`saves/`) records
  the base scene's path, and applies onto whatever is loaded by entity id.

**Loading and unloading.** `load_scene` takes a mode (the MCP tool's `mode`, a reaction
row's `value`, a `SceneLoader`'s `mode`, `zigame.scene.load`):

| mode | what happens | play |
| --- | --- | --- |
| `replace` (the default) | everything goes; the scene and its `SubScenes` come in | stops, the harness resets to frame 0, the screens come down — as every load always did; the game host resumes it (docs/UI.md) |
| `additive` | the scene joins the loaded ones (already loaded: nothing happens) | goes on: the frame count continues, the screens stay up, the new entities are picked up by the next frame's physics, scripts and audio |
| `unload` | one loaded scene goes, its entities destroyed where they stand; the last one cannot (load another first), and unloading the base makes the next scene the base | goes on |
| `swap` (a row, a `SceneLoader`, a script) | `additive`, then the scene the asking entity is in is unloaded: a door from one level to the next | goes on |

Each change writes a `scene_load` row to the event trace with `"mode"` and the entity
count (a replace keeps its old shape). **Play and Stop:** Play snapshots the whole set —
the world, every membership, which scenes are loaded, the base's name — and Stop restores
it, so a level a door loaded while playing is gone again and the one it unloaded is back.

**A transition** is a `SceneLoader` (docs/SCRIPTING.md → the table): the picture fades
out to `fade_color` over `fade` seconds (`progress` on the loader, stepped by the frame's
`dt` — never the wall clock — so a replay fades identically), the change is made after the
frame that reaches the end, and the picture fades back in over `fade_in` seconds on the
session (the loader may be gone by then). `Session.sceneFade()` is where the two meet and
`gpu/screen_overlay.zig` draws it last, in front of the world, the HUD and every screen, in
the editor's preview, `zigame run` and every screenshot. A loader that has fired is spent
(`enabled` false; a reaction's `enable` arms it again), so a player standing in the door
does not trigger it twice.

**Hot reload of one of several:** a loaded additive scene changed on disk stops play and
reloads alone, in place, keeping the live id of every entity the file still has (so a
selection and a reference survive); a file that does not parse is one error line and the
entities stay. The base reloads as it always did, and the other loaded scenes come back
with it.

**How it is wired.** `ops/scene_ops.zig` over `scene/scene_set.zig` (the bookkeeping: the
hidden `SceneMember` per entity, merge and extract with id remapping) and
`project/scene_files.zig` (listing, reference rewriting). The load and save paths in
`scene_file_ops.zig` changed by one call each: `scene_ops.loadSubScenes` after a base load, and
`scene_ops.saveScene` / `saveAll` when `!scene_ops.savesWholeWorld`. ⚠ Every scene file
`scene_ops` and `scene_files` read or write goes through the prefab passes ("Prefabs") —
`readScene` and `saveLoaded` against `Session.prefabs`, and a project-reading library for a
rename, `delete_scene`'s "who names it" and `check`'s level list — never through
`serialization` directly, or a level's instance neither expands nor collapses. The load
modes, like `set_active_scene`, have no CLI door: they are live session state.

## Levels and progression

A game a person plays through has levels in an order, progress that survives quitting, a level
select, a win that leads to the next level and a game over that leads back (Proposed). The engine carries that flow, so every button of a finished game's menus is one reaction
row. The `platformer_game` template has all of it (docs/TEMPLATES.md).

```json
{ "id": 3, "name": "Game", "parent": null, "components": {
    "Variables": { "vars": [ { "name": "coins", "kind": "number", "number": 0 } ] },
    "Screens":   { "screens": [ { "name": "title", "path": "ui/title.json", "show_on_start": true }, "…" ] },
    "Levels": {
      "levels": [
        { "name": "First Steps", "scene": "scenes/level1.json" },
        { "name": "The Gap",     "scene": "scenes/level2.json" }
      ],
      "unlock": "in_order", "score_variable": "coins",
      "menu_screen": "title", "hud_screen": "hud", "complete_screen": "level_complete", "finished_screen": "the_end",
      "reactions": [ { "on": "custom", "event": "level_started", "do": "set_variable", "target": "coins", "value": "0" } ]
    } } }
```

- **`Levels` is on the start scene**, beside `Screens` and `Variables` (one per game, the lowest
  id, like every singleton). Each row is a level's `name` (what the level select and
  `{level.name}` show) and its `scene`, a scene loaded UNDER the start scene. A level is a whole
  scene of its own — its player, its camera, a goal — so it can be opened and played on its own in
  the editor too.
- **Three reaction actions move between them**, performed after the frame like a scene load
  (each is a request `gameflow_ops.endFrame` performs at the end of `tickSystems`, after the
  frame's scene load; the code is `ops/gameflow_ops.zig`, its state `Session.gameflow`):

  | `do` | `target` | what happens |
  | --- | --- | --- |
  | `start_level` | a level's name, its number from 1, `next`, `current` (again), or empty — **continue**: the first level not yet completed | every loaded level of the list is unloaded, this one is loaded under the start scene, every menu (each shown screen that captures input) comes down and `hud_screen` goes up; the level's clock starts at 0 and `level_started` is emitted. `next` after the last level is `leave_level`. A locked level is refused with a warning |
  | `complete_level` | — | the level being played is won: the progress records it (completed; the time if it is the best; the `score_variable`'s value if it is the highest), the file is written, `level_completed` (and after the last level `game_completed`) is emitted, and `complete_screen` goes up (`finished_screen` for the last level when it names one) |
  | `leave_level` | — | the level is unloaded, the start scene comes back as it opens (its `SubScenes` again), every screen comes down and `menu_screen` goes up |

  The four screen fields name rows of the scene's `Screens`; one it does not list (or empty) is
  skipped. So Play is `start_level`, Retry is `start_level current`, Next is `start_level next`,
  Quit to menu is `leave_level`, and the goal's `Trigger` row is `complete_level`.
- **`unlock`**: `in_order` opens the first level, every level the player completed, and the level
  after one they completed; `all` opens every level.
- **The level's clock** counts stepped frames that no menu froze (a pause is not part of anyone's
  time) and stops at the completion. `{level.time}` shows it.
- **The events** — `level_started`, `level_completed`, `game_completed`, each a `custom` event about
  the `Levels` entity with the level's number — run the component's own `reactions` (the two rows a
  level starts with: no coins, three lives) and reach `zigame.on`. The screen a completion shows can
  play its fanfare from its own `screen_shown` row (a menu that pauses the game holds the game's
  events until it closes).
- **The trace**: every start, completion and leave is a `level` row (`zigame events <dir> --kind
  level`): which level, and for a completion its time, its score and whether either is the player's
  best.

### The player's progress

`progress.json` beside the saves — `saves/` under a project a person works on, the per-user data
directory for a packaged game (where its saves go, "Saves") — is everything the player earned and
chose:

```json
{
  "zigame_progress": 1,
  "levels": [
    { "scene": "scenes/level1.json", "completed": true, "best_time": 41.25, "best_score": 12 }
  ],
  "settings": { "volume": { "music": 0.8 }, "fullscreen": true, "render_scale": 0.67, "frame_rate": 60, "still": true, "language": "de" },
  "windows": [
    { "screen": "bag", "window": "Bag", "offset": [120, -40], "size": [500, 600], "locked": true }
  ]
}
```

Progress a newer zigame wrote (a player went back to an older version of the game) stays as it is.
The game plays on from nothing earned, what the player does then is forgotten when it closes, and
the log says so once.

- Keyed by scene file, sorted, deterministic bytes, versioned (a newer file is refused by name, a
  hand edit's slip is skipped). `rename_scene` rewrites it like a save.
- **Not a save slot**: `progress` is the one name no slot may have, so the slot picker never lists it
  and no `save_game` overwrites it.
- **Never world state**: Stop does not undo it, the state digest never sees it, `check` never needs
  it. A play test (`run_tests`, `zigame test`, `zigame check`) and a replay play from a scratch copy
  that starts empty at every case and is never written (`gameflow_ops.beginScratch`), so a test that
  wins a level does not unlock it for the person running the tests. ⚠ A new path that plays a game
  for a TEST must begin a scratch copy the same way.
- **Read lazily, written at once**: the file is read the first time something asks
  (`gameflow_ops.progressOf`), applied at `Session.startGame` and written on every change. The
  format is `save/progress.zig`.
- **The options** are the player's share of each bus (1 is the project's own mix, 0 silent) and
  their full-screen choice: the mixer follows a change at once, `startGame` applies them, and `zigame
  run` (and a packaged game) switches its window when the choice moves (docs/UI.md -> "Options").
  `still` and `language` are written once the player has chosen them.
- **`windows`** is where the player put the game's windows (docs/UI.md -> "Windows a player arranges"):
  how far each is from where its screen's file has it and what it was made, in pixels at 1080p. One
  nobody moved is not in it; at most 48 are.

**The doors:**

| op | CLI | MCP | what it does |
| --- | --- | --- | --- |
| `get_progress` | `zigame progress <dir> ls [--json]` | yes | the levels with `unlocked`, `completed`, `best_time`, `best_score`; the level being played and its time; the options |
| `reset_progress` | `zigame progress <dir> reset` | yes (asks: it deletes the file) | a first launch again: only the first level open, the project's mix, every window where its file has it |
| `start_level` | — (live state) | yes | start a level now, exactly as a `start_level` row does |

Lua: `zigame.levels.start([level])`, `.complete()`, `.leave()` (requests after the frame, like the
rows), `.current()` (`{number, name, scene, time}` or nil) and `.list()`. A play test:
`t.start_game()`, `t.level()`, `t.progress()`, `t.screen(name)` (docs/TESTING.md).

**`zigame check`** refuses a `Levels` row with no name, two with the same name or scene, a scene
that is not there or is the start scene itself, and a `score_variable` the scene does not declare;
it warns about a screen field the `Screens` list does not have and a `Levels` outside the start
scene. A `start_level` row (in a scene or on a screen's button) naming no level of the list is an
error. A level loaded under the start scene is checked against the start scene's `Variables` when it
declares none of its own. The drawer says the same under the row, whichever scene is open.

## Managing scene files

The `/scenes` sheet, `zigame scenes <dir> …` and the agent's tools share
one op each (`src/ops/scene_ops.zig`, `src/project/scene_files.zig`):

| op | CLI | MCP | what it does |
| --- | --- | --- | --- |
| `list_scenes` | `ls [--json]` | yes | every `.json` under `scenes/` (and any other loaded one): loaded, base, active, start, live entities |
| `create_scene` | `new <path>` | yes | an empty scene file; the path is `scenes/<name>.json`, forward slashes, at most 47 bytes (the room a `load_scene` row has) |
| `duplicate_scene` | `duplicate <from> <to>` | yes | a byte copy of the file as saved (it must load) |
| `rename_scene` | `rename <from> <to> [--json]` | yes (a project edit: no card) | moves the file and rewrites every reference, below; refused while playing |
| `set_start_scene` | `start <path>` | yes | `project.json` `default_scene` |
| `set_active_scene` | — (live state) | yes | where a new root entity goes |
| `delete_scene` | `rm <path> [--force]` | **never** — the person's (`api.forbidden_tool_names`) | refused while loaded, while it is the start scene, and (without `--force`) while another file names it |

A scene is named by its path in six places, and a rename rewrites all six: `project.json`
`default_scene`; a `SceneLoader`'s `scene`; a `SubScenes` row; a `Levels` row; a `Screens` row
(an empty path, meaning `ui/<name>.json`, is written out when that file moves); the `target` of
a `load_scene` reaction row, on any behaviour or button. Scene and screen files are rewritten
structurally (loaded, changed, saved in canonical form); saves, snapshots and replays, which
record the scene they were made in, have the quoted path replaced as text — and so does the player's `saves/progress.json`. Scripts and play
tests that mention the old path are **listed, not changed** (a string in a program is its
author's to rewrite). Before any file is written, every field that would hold the new name
is checked for room; the loaded scenes are saved first, and reloaded under the new name
after. **Both names are a scene (`scenes/`) or a screen (`ui/`) `.json`, in forward
slashes, with no quote, backslash or control character** (`scene_files.isRenamablePath`):
the text rewrite writes the new name unescaped into every save, so `scenes\level.json`
used to leave each save invalid JSON; and a prefab (whose instances are not rewritten) or
`project.json` was accepted as a "scene" to rename. A path longer
than 127 bytes is refused by `save_scene` and `rename_scene` — it used to be cut short,
and the base scene was saved under the cut name.

## Removing a file

`remove_file` takes one file nothing uses any more out of the project: a screen no list has, a
model that was tried, a script nothing runs (`src/ops/remove_file_ops.zig`).

| Door | How |
| --- | --- |
| CLI | `zigame remove-file <dir> <path> [--json]`: one `edit:` checkpoint; exit 1 and the reason when it stays |
| MCP | `remove_file {path}`: it asks on the approval card (the built-in Turbo policy `safe` allows it), and the turn's checkpoint holds it |
| Chat | `/remove_file <path>`: a card, then one `edit:` checkpoint |

**A file that is used stays**, and the answer says where: `assets/models/fox.glb is used by
scenes/main.json (Fox), scripts/game.lua:12`. The scenes that are open are read as they are now.
It is the scan of `/assets` and `zigame asset rm` (docs/ASSETS.md → "Where-used"): a file uses
another when it names it by

- its path, with or without `assets/`, in data or in a script's string;
- a name a script puts together that fits it: `"assets/sounds/" .. name` uses every sound there, and
  `path:gsub("%.png$", "_n.png")` every file with `_n.png` in its name;
- a name the engine completes: a `Screens` row (`win` is `ui/win.json`), `zigame.require("util")`,
  a play test's `t.load_snapshot("boss")`;
- where it is beside that file: a model's textures, `@import("enemy.zig")`;

and a `.blend` uses the model it exports to, because the next save would bring it back. What is
not sure keeps the file too, such as a note that has its name: `assets/boss.glb may be used by
notes/plan.md:3 (has its name). Change that first, or the person can delete it by hand.` The
credits do not count, nor what a file says of itself. A README or a notice in `assets/` stays while a
file is there that it can be about.

**It cannot see every name**, and the tool's own text says so: the agent searches the scripts for
the file's name, without its ending, before it asks. Missed is what `gsub` makes of a text on another
line, and a module whose name comes from another file (`zigame.require(self.brain)`); the rare rest is
in docs/ASSETS.md.

**Undo brings back what the person had.** A file that is new, or changed since the last
checkpoint, is committed alone first (`Kept <path> before removing it`), so nothing is lost. Whose
it was decides what Undo does then: a file the person took away, or one that somebody else than the
agent wrote (the edit trail knows, docs/HISTORY.md), comes back exactly like that; the agent's own
work of the turn goes back with the turn, so one Undo gives the project before it. A file
`.gitignore` leaves out, or any file of a project without Git, stays; a name in another case is the
same file only where the disk says so (Windows, a Mac). Its import settings, the recipe it was made
from, a character's body, kept poses and borrowed clips, and its own credit go with it and come back
with it; a body that another character falls with stays.

**These stay whoever uses them**: a scene (`/scenes` deletes one), `tests/`, `tools/`, `saves/`,
`packages/` (`remove_package`), `art/tripo/`, what was dug on a world (`*.edits.json`), a licence
text, a name that starts with a dot, and what is read by its name: `project.json`, `strings.json`
and its other languages (`strings.de.json`), `subtitles.json`, `credits.json`, `prompts.json`,
`src/root.zig`, `AGENTS.md`, `DESIGN.md`, `README.md`, `CHANGELOG.md`. Nothing is removed while the
game plays.

## Packages

A **package** is a folder of plain files other projects can use — Lua behaviours, prefabs
and the assets they read — pulled by git URL and pinned by content hash (code `src/packages/` and `src/ops/package_ops.zig`). No store, no index, no
account: a URL and a revision are the whole address, and the files are **copied into the
project and committed with it**, so a project opens offline and on a machine that never
saw the URL.

```
packages/<name>/
  package.json        {"name": "enemies", "version": "1.2.0", "description": "Slimes that hop at you."}
  scripts/*.lua       behaviours a Script component names
  prefabs/*.json      prefabs an instance entry names
  assets/             anything they read
```

`package.json` has three keys, all required: `name` (1–48 lower-case letters, digits, `-`,
`_`, starting with a letter or digit — it is also the folder), `version` (dotted numbers,
a `-beta.1` or `+build` suffix allowed) and `description` (one line, at most 200 bytes).
Any other key is ignored, so an older engine keeps opening a newer package.

**A package's files are named by their ordinary project-relative path.** A `Script.path`
of `packages/enemies/scripts/slime.lua`, an instance entry's `"prefab":
"packages/enemies/prefabs/slime.json"`, a `zigame.audio.play("packages/enemies/assets/hop.wav")`:
the script loader, the prefab passes, hot reload, `check` and the bundle already know what
a project-relative path is, so there is no second path scheme to learn. (Mesh and material
references keep their `assets/` rule — a package's model is placed through its prefab.)
Nothing is copied into the project's own `scripts/`, `prefabs/` or `assets/`. A package's
prefabs are listed by `list_prefabs` and `/prefabs` after the project's own and placed by
`instantiate` like any other; `make_prefab` writes only under `prefabs/`, and `apply_prefab`
refuses a package's prefab (the file is pinned) — an instance keeps its change as an
override.

**`project.json` → `packages`** pins each one:

```json
"packages": [
  { "name": "enemies", "url": "https://github.com/someone/enemies.git",
    "rev": "3f2a9c1d00112233445566778899aabbccddeeff",
    "hash": "sha256-1f09ff7420e2e1cbf13213062cf40d7bb3d53ce973d65e279310d566085bbf26" },
  { "name": "coins", "url": "zigame:coins", "rev": "0.1.0", "hash": "sha256-…" }
]
```

| key | what it says |
| --- | --- |
| `name` | the package's own name, and its folder `packages/<name>/` |
| `url` | a git URL (`https://…`, `ssh://…`, `git@host:path`), a local repository (an absolute path), or `zigame:<name>` for one this engine carries |
| `rev` | the full commit id it was fetched at — a branch or a tag is resolved when fetched, so the pin never moves by itself; for a carried package, the engine version it came with |
| `hash` | `sha256-` over the files as laid down: each file's path (sorted, `/`-separated), a NUL and the SHA-256 of its contents, with every `\r\n` read as `\n` (a CRLF checkout is the same package) and `.git` and symlinks never part of it |

Read leniently, written strictly, like `editor`: an entry the engine cannot use is skipped
with its reason (and `check` names it) and never stops the project opening; every write is
validated and sorted by name.

**Every load checks every package.** A Session opening the project writes one log line per
package whose files are not the ones pinned — an error for **modified** (the hash
differs), **missing** (the folder is gone) and **invalid** (`package.json` missing,
malformed or naming another package), a warning for **unrecorded** (a folder under
`packages/` no entry names). `zigame check` reports the same as diagnostics, errors for the
first three, so a project whose package was edited by hand is refused by `zigame build`
and `publish` until it is put back. The game still opens and plays: the files are the
project's, and the check is where a mismatch stops anything. A shipped game (a bundle or
the web page, opened read-only) does not re-hash its packages at launch: `build` already
refused one that was not as pinned.

**A package is tuned, never edited.** Its behaviours keep their knobs as `zigame.fields`
fields (docs/SCRIPTING.md → "Script fields"), so a person changes them per entity in the
drawer and the values live in the scene. To change what a behaviour DOES, copy the file
into `scripts/` and point the Script at the copy — it is then the project's own.

**The doors**, each one `ops` function (the three that write refuse while playing and make
ONE `edit:` checkpoint):

| Op | CLI | MCP | What it does |
| --- | --- | --- | --- |
| `listPackages` | `zigame packages [dir] ls [--json]` | `list_packages` | every package: state (ok, modified, missing, invalid, unrecorded) with the reason, version, description, url, rev, and the behaviours and prefabs it offers as the paths a scene names |
| `addPackage` | `zigame add [dir] <url>[#rev] [--rev R]`, `zigame packages [dir] add <url>` | `add_package` (asks) | fetch at `rev` (a branch, a tag or a commit; default the repository's default branch; `url#rev` works too), read `package.json`, lay it down as `packages/<name>/`, pin `name, url, rev, hash`; refused for a name already added, a folder in the way, a URL or rev starting with `-` |
| `updatePackage` | `zigame packages [dir] update <name> [--rev R]` | `update_package` (asks) | fetch again (default the default branch; a carried package takes this engine's copy), replace the files, re-pin — and say whether the files had been edited by hand. What no checkpoint has of those edits is kept aside (docs/HISTORY.md → "What is in no checkpoint"). Also how a modified package is put back. Refused while a `.env` is in its folder that no checkpoint holds |
| `removePackage` | `zigame packages [dir] rm <name> [--force]` | `remove_package` (no card for the agent; `/remove_package` asks) | delete the folder and the entry, and keep aside what is in the folder and in no checkpoint; refused while a scene, screen, prefab, cue, time line, conversation or quest names its files unless forced, and while a `.env` is in it that no checkpoint holds |

Adding and updating fetch someone else's code, so those two MCP tools ask the person first
(`requires_user_interaction`). Removing is a project edit the turn's checkpoint keeps, so the
agent's `remove_package` runs without a card; the person's typed `/remove_package` asks. In the editor they are `/packages`,
`/add_package`, `/update_package` and `/remove_package`, and the drawer's Add-component list
ends in a **Scripts** group — the project's behaviours, then every package's.

**How a fetch works** (`src/packages/fetch.zig`): in a scratch folder under
`.zigame/packages/`, through `util/git_process.zig` (so git never finds the project's own
repository): `git init`, `git fetch --no-tags -- <url> <rev|HEAD>` (all branches and tags
when that fails, for a short commit id), `git rev-parse <rev>^{commit}`, then `git
checkout --detach` with `core.autocrlf=false` and `core.symlinks=false`, the `ext::`
transport switched off. A URL or a revision starting with `-` never reaches git. The
checkout is copied into a staging folder, then swapped in whole; the scratch folders are
deleted whatever happened. Tests fetch from a local bare repository they make
(`packages/test_repo.zig`), never the network.

**The packages this engine carries** — the templates' behaviours: `coins`
(`coin.lua`, `score.lua`), `camera` (`camera.lua`) and `pickups` (`pickup.lua`, `counter.lua`),
under `src/packages/builtin/`. `zigame new` (`Project.create`) lays the ones its template
names down as packages; any project adds them with `zigame add zigame:coins`, offline. ⚠ The
template scenes store those behaviours' Script field values, so anything that loads a
template scene without a Session needs a registry that knows the script fields
(`scripting/fields_registry.zig`, which the build's check uses): a bare `registerBuiltins`
registry refuses `"spin_speed"` as an unknown field.

## Project tools

A project can give its agent **doors of its own**: a Lua file in
`tools/` registers a tool — a name, a sentence, an argument schema and a handler — and it is
on every door a built-in is on: over MCP as `project_<name>` (and `call_project_tool`),
`zigame tool <dir> <name> [json]` on the command line, `/tool <name> [json]` in the chat.

```lua
-- tools/waves.lua
register_tool {
  name = "spawn_wave",
  description = "Spawn a wave of enemies in a row along x.",
  schema = {
    properties = {
      count = { type = "integer", minimum = 1, maximum = 20, description = "how many" },
      kind = { type = "string", enum = { "slime", "bat" } },
    },
    required = { "count" },
  },
  handler = function(args)
    for index = 1, args.count do
      local enemy = zigame.world.spawn((args.kind or "slime") .. "_" .. index)
      enemy:add("Transform", { position = { x = index * 2, y = 0.5, z = 0 } })
    end
    return { spawned = args.count }
  end,
}
```

The Lua side — what a handler can reach, what it returns — is docs/SCRIPTING.md → "Project
tools". The code is `ops/project_tool_ops.zig` (the two ops) over `scripting/project_tools.zig`
(loading and calling) and `scripting/tool_schema.zig` (the schema subset); every registration
is added to MCP `tools/list` by `mcp/tools.writeToolListWith`. What the engine holds every tool
to:

- **The name** is 1–40 lower-case letters, digits and `_`, starting with a letter. A name
  that is a built-in tool's (`spawn`, `checkpoint`, …) or an action only the person may take
  (`rollback`, `delete_scene`, every `api.forbidden_tool_names` entry) is **refused**, with
  the reason, and the tool does not exist on any door; so is `ls` (`zigame tool <dir> ls`
  lists). No built-in starts with `project_` (a test in `api.zig`), so the two name spaces
  cannot meet over MCP. A second registration of a name is refused naming the first file.
- **The schema** is JSON Schema, as a Lua table or JSON text, in a subset every keyword of
  which is enforced: `type` (`object` at the root, the default there; `string`, `number`,
  `integer`, `boolean`, `array`, `object` below), `description`, `properties`, `required`,
  `additionalProperties` (**false** by default, so an argument the schema does not name is
  refused — a typo is caught), `enum`, `minimum`/`maximum`, `maxLength`, `items`, `default`.
  A keyword outside it (`pattern`, `oneOf`) is refused at registration rather than passed
  along unenforced. The arguments are checked before the handler runs; a call that does not
  fit is the MCP protocol's `-32602` with the words (`argument "count" must be at least 1`),
  the CLI's exit 2.
- **A handler error** comes back in words with its file and line (`tools/waves.lua:12: no
  arena in this scene`) — an MCP `isError` result, the CLI's exit 1 — and is never a script
  failure of the game.
- **A call that changes the world** is kept like any other change, also when it changes only
  the picture, a script's declared fields or the order of siblings: while playing, each
  changed component is a play-mode edit the Keep card offers back at Stop; while stopped,
  the call is ONE checkpoint — `agent: project tool <name>` for the agent's call,
  `edit: project tool <name>` for `zigame tool` (which also saves the scene when there is no
  git), and the row's own `edit:` for a `/tool` command. A call that changes nothing
  commits nothing.

**The approval rule.** A project tool is never auto-approved: every one is marked
`requiresUserInteraction` (for the editor's own agent, the approval card stands in for the mark:
`x-zigame-approvals`) and none is in the hosted CLI's allowlist (which is derived from
`api.tools`), so the agent's call of a tool reaches the person's approval card. On top of
the CLI's own prompt the MCP server checks for itself (`mcp/tools.zig` →
`ProjectToolGrants`): it runs an agent's call of a project tool only on the person's allow of
THAT tool, **for the digest of the file that registered it** (the first 64 bits of the file's
SHA-256) — an allow the CLI's prompt just got leaves a pass that the call uses up, and when
the CLI did not ask (a rule it keeps, a terminal client) the server asks through the same
`approve` bridge first. **Allow once is one call**; **Always allow** is remembered by the
engine per user and project, with that digest (docs/PRIVACY.md → "What you
always allow"), and answers every later prompt for the tool without a card. Editing the file
(the agent can) changes the digest, so the next call asks again: an approved tool cannot be
rewritten into another. With no one to ask (`zigame mcp`, the stub) an agent's call is
refused with the reason. The person's
own doors — `zigame tool`, a `/tool` command — never ask: they typed it. A read-only turn
(Explain) refuses every project tool, whatever its handler would do (`tools.mutates` is true
for every `project_*` name).

**Not in a folder the person has not trusted.** In an editor that opened the project without
trusting it (docs/PRIVACY.md → "Trusting a project") no project tool is listed — the files
are not even read, since reading one runs its top level — and a call on any door (the
agent's `project_<name>` and `call_project_tool`, a `/tool` command) answers, in words, that
only the person can trust the project. `list_project_tools` names that as its one problem.

**Listing runs no game code against the world.** A tools file's top level runs with the
libraries and `register_tool` and **without `zigame`** (touching it is an error naming the
rule), so the MCP `tools/list` that reads the tools cannot move anything; the files are
re-read only when one changed (a digest per file), and `list_project_tools` / `zigame tool
<dir> ls` name every file that failed to load or registered a name it may not.

| Op | CLI | MCP | What it does |
| --- | --- | --- | --- |
| `listProjectTools` | `zigame tool <dir> ls [--json]` | `list_project_tools` (and every tool in `tools/list` as `project_<name>`) | every registration with its rendered schema and file, and every problem |
| `callProjectTool` | `zigame tool <dir> <name> [json]` | `project_<name>`, `call_project_tool {name, arguments}` (asks) | check the arguments, run the handler, keep what it changed |

A project tool is the project's, like its scripts: `tools/` is committed, and a packaged
game carries it but never loads it (only the editor, `zigame mcp` and `zigame tool` do).

## JSON Schema

`schema.componentSchema` emits draft 2020-12 for one component (`$id`
`zigame://schema/<Name>`, `additionalProperties: false`, `minimum`/`maximum` from the
descriptors, `enum` variants, `maxLength`, `title`/`description` from
`display_name`/`tooltip`, and `default` read from the component's default bytes).
`schema.sceneSchema` describes the whole file with every component under
`$defs/components`. `schema.exportAll(allocator, registry, dir)` writes
`<dir>/scene.schema.json` and `<dir>/components/<Name>.json`; projects get it in
`.zigame/schema/` on open and create. The MCP `get_schema` tool answers the component
names by default. With `component` or `components` (up to eight, each `Name` or
`Name.field`) it answers a line per field: kind, range, default and one clause of its
description (`schema/schema_summary.zig`, read from the schema itself); `detail: true` gives
the whole descriptions. With `full: true` it answers
one component's schema, and with `scene: true` the scene schema. Both are minified, without
the titles that only repeat a field's name. The
guide tells the agent to use it, never to read `.zigame/schema/` through the shell.

Excerpt of `Transform`:

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "zigame://schema/Transform",
  "title": "Transform",
  "description": "Position, rotation, and scale in world space.",
  "type": "object",
  "additionalProperties": false,
  "properties": {
    "position": {
      "title": "Position",
      "description": "World-space position in metres.",
      "type": "array",
      "items": { "type": "number" },
      "minItems": 3,
      "maxItems": 3,
      "default": [0, 0, 0]
    },
    "rotation": { "...": "vec4, default [0, 0, 0, 1]" },
    "scale": { "...": "vec3, default [1, 1, 1]" }
  }
}
```

## Templates

Embedded into the binary from `src/templates/<name>/` (`project/templates.zig`; the files
must sit inside the module root for `@embedFile`, and are listed one by one — a template
does not embed a folder). Four ship, and each is a working game the moment `zigame new`
lays it down:

| Template | Scene | Behaviours |
| --- | --- | --- |
| `empty` | a camera and a sun (2 entities) | — |
| `sandbox3d` | camera, sun, ground plane, a cube with a `Spinner`, a sphere that bounces and carries an `AudioSource` for `assets/coin.wav` (`play_on_start` off — a script or `play_sound` triggers it), a HUD label (6) | — |
| `platformer` | a side-view course: player, ground, five platforms, a summit, ten coins, a score `Label` and a hint `Label` (22) | the packages `coins`: `coin` (spin, bob, `zigame.audio.play`, `coin:collected`), `score`; and `camera` (follow) |
| `top_down_2d` | an **orthographic** camera looking straight down, a plane, a player cube, three pickups, a counter `Label` and a hint (9) | the package `pickups`: `pickup` (distance check + `zigame.emit`), `counter` |

**A template's behaviours are packages** ("Packages"): `Template.packages` names the ones
this engine carries, and `Project.create` lays each down as `packages/<name>/` and pins it
in `project.json`, offline. Their knobs are `zigame.fields`, so the scenes hold the values
(a platformer coin's `sound` is `assets/coin.wav`) and nothing is tuned by editing a
package.

A template file is bytes, so an asset is embedded exactly like a scene — `platformer` and
`sandbox3d` each ship the same 19 KB WAVE blip written by `audio/wav.zig`. Besides `name`
and `files`, a template carries a one-line `description` and a `controls` line ("Controls:
WASD or arrows to move, Space to jump"), which are the two lines the welcome sheet's card
shows; `controls` is empty for a template that binds nothing.

Each template's `scenes/main.json` is kept in canonical saved form; a test loads it and
checks that re-saving reproduces the file byte for byte, so the templates double as format
fixtures (loaded with a registry that knows the packages' script fields,
`scripting/fields_registry.zig` — the one `zigame build` checks with too). Further tests
refuse a `Script.path` or `AudioSource.clip` that neither the template nor a package it
names ships, and create every template into a temp folder and run the full validation
over it.
**`docs/TEMPLATES.md`** describes each template's knobs and has the recipe for adding one
(including the one place outside `templates.zig` that has to learn the name: the
`--template` enum in `cli/args.zig`).

## Input map

A game binds an **action**, never a key. `project.json` `input` says what
presses each one; `PlayerController`, a `Shooter`, a `Switch`, `zigame.input`
and `inject_input` all speak actions, so rebinding is a file edit and nothing
in the game changes. Code: `src/runtime/action_map.zig` (the map, core tier),
`src/runtime/input_map.zig` (what a host reports), `src/platform/gamepad.zig`
(SDL3 controllers).

```json
"input": {
  "Horizontal": { "kind": "axis", "keys": ["D", "Right"], "negative_keys": ["A", "Left"],
                  "buttons": ["dpright"], "negative_buttons": ["dpleft"],
                  "axes": ["leftx"], "dead_zone": 0.15, "description": "Left and right" },
  "LookX":      { "kind": "axis", "axes": ["rightx", "mousedx"], "dead_zone": 0.2 },
  "jump":       { "keys": ["Space"], "buttons": ["south"] },
  "fire":       { "keys": ["Left Ctrl"], "mouse": ["left"], "axes": ["righttrigger"], "dead_zone": 0.3 }
}
```

| key | what it is |
| --- | --- |
| `kind` | `digital` (down or up, the default) or `axis` (−1 … 1) |
| `keys` | SDL key names that press it, or push an axis action's **positive** end |
| `negative_keys` | keys that push an axis action's other end |
| `mouse` | `left`, `right`, `middle` (stored as `Mouse1`/`Mouse2`/`Mouse3`) |
| `buttons` / `negative_buttons` | gamepad buttons **by position** |
| `axes` | gamepad and pointer axes; a leading `-` flips one (`"-lefty"`). A **digital** action counts an axis in that one direction only: `ui_up` is `-lefty`, and the stick pushed down never presses it |
| `dead_zone` | 0 … just under 1. Below it an analogue source reads as nothing, and the rest of the travel is rescaled so ±1 is still reachable. A digital action bound to a trigger uses it as its threshold |
| `invert` | negate the result — a player's "invert Y" |
| `scale` | multiply the result |
| `trigger`, `seconds`, `delay`, `combo` | when a digital action's buttons count: a tap, a hold, a double tap, again and again, on and off, or several in order (below, "Tap, hold and the others") |
| `contexts` | the contexts it answers in, e.g. `["on_foot"]`; none is always (below, "Contexts") |
| `reach`, `curve`, `round`, `mouse_scale`, `mouse_curve` | how a stick and the mouse count (below, "Sticks and the mouse") |
| `label` | what the player's own controls page calls it: text, or an `@key` of `strings.json` |
| `player` | `false`: no control of the player's, so that page, a touch screen and the options leave it out (below, "Which controls a player has") |
| `held` | `true` says it is kept down while it lasts (sprint, aim), so a player may ask for one press instead (docs/CONTROLS.md → "The options"); `false` says it is not. Left out, the action's name decides |
| `feel` | how the trigger behind it pushes back: `weapon`, `resist`, `buzz` (below, "Triggers") |
| `description` | what it is for, shown by `zigame input ls` and the `/input` sheet |

Each of these is written only when it is not the default, so a map that uses none of them is
the file it always was. A key, button or axis may be a **chord**: what is held, a `+`, what is
pressed (`"Left Ctrl+S"`, `"leftshoulder+south"`, three at most).

Seven keys inside `input` are not actions, and neither are `"rumbles"` and `"lights"` (lists; below, "Rumble" and
"The light"), `"lost_controller"` (a word) and `"drop_in"` (true or false; below, "Gamepads"). **`"contexts"`** is a list of the map's contexts (below),
and **`"controls"`** a list of the actions a player has (below).
**`"local_players": 2`** is how many
people play at this machine, 1 to 8, each on their own controller (below,
"Gamepads"); it is written only when it is not 1. **`"join_screen": false`** turns
off the join screen such a game begins on, and **`"join_minimum": 2`** is how many
seats it waits for before Start plays (below, "The join screen"; each written only
when not the default, true and 1). **`"keyboard_hands": ["p1_", "p2_"]`** splits one
keyboard between people and **`"join_actions"`** names what takes a seat (below, "One
keyboard, two people"; each written only when set; the join screen's switch, the hands, their labels and the join actions are also the `/input` sheet's Local play card). **`"haptics": false`** turns every
rumble in the project into a recorded no-op (below). It is a flag — anything
else is a `zigame check` error — and it is written only when it is off, so a
file that never mentions rumble keeps not mentioning it. Both names are
reserved: no action may be called that. The doors are the **Rumble** switch on
the `/input` sheet, `zigame input <dir> haptics on|off` and `set_input_map` with
`haptics` and no action
(`{"haptics": false}` over MCP; `{"local_players": 2}`, `{"join_screen": false}`,
`{"join_minimum": 2}`, `{"keyboard_hands": ["p1_","p2_"]}` with `hand_names`, and `{"join_actions": [...]}`
beside it; `zigame input <dir> players 2`, `join on|off|<1-8>`, `hands p1_ p2_` and `join_actions …`), which write the whole map back like any rebind;
`zigame input <dir> ls` ends with the switch's state.

**The vocabulary a host reports** (what a binding may name, and what `check`
validates against):

- **keys** — SDL's spelling (`"W"`, `"Space"`, `"Left"`, `"Left Shift"`),
  compared case-insensitively; a name with spaces also works without them.
- **gamepad buttons** — `south`, `east`, `west`, `north`, `back`, `guide`,
  `start`, `leftstick`, `rightstick`, `leftshoulder`, `rightshoulder`, `dpup`,
  `dpdown`, `dpleft`, `dpright`. Position, not vendor: `south` is A on an Xbox
  pad and Cross on a PlayStation one. Only some controllers have the other six, so a
  game never needs one, but a player can put a control on them (docs/CONTROLS.md):
  `misc1` (share, capture or mute), `touchpad` (a PlayStation controller's, pressed in) and
  the paddles on the back, `paddle1` and `paddle3` under the right hand, `paddle2` and
  `paddle4` under the left, which no browser reports.
- **axes** — `leftx`, `lefty`, `rightx`, `righty`, `lefttrigger`,
  `righttrigger`. SDL's `lefty` is positive **down**, which is why the default `Vertical` binds
  `-lefty`.
- **the mouse's movement**, an axis too — `mousedx` / `mousedy`: 20 pixels in one simulation step
  are a full deflection. What moved in a frame without a step, or with fewer than were due on a slow
  computer, is the next one's, so the same movement turns a view as far on every screen. This is
  `even_mouse_look`, which a game from 1.0.0 keeps off until you turn it on ("Behaviour"): there a
  faster screen turns a view less.
- **tilting the controller**, two axes — `gyrox` / `gyroy`: how fast it is turned to the right and
  tilted down (1 is 180 degrees a second), for a game that is played by tilting. A game that only
  looks around leaves them out: to look or aim by tilting is each player's own choice, `gyro.aim`
  (docs/CONTROLS.md).

**A file that declares `input` replaces the defaults.** There is no merging: the
file is the truth, so a project cannot lose an action to a table it cannot see.
A `Switch` that waits for `interact` can't be used when the file has no such action, and
`zigame check` says so.
A project with no `input` at all gets the built-in map — twelve actions, keyboard
**and** gamepad — which is what every template ships with:

| action | kind | keyboard | gamepad |
| --- | --- | --- | --- |
| `Horizontal` | axis | A/D, ←/→ | left stick X, d-pad |
| `Vertical` | axis | W/S, ↑/↓ | left stick Y (flipped), d-pad |
| `LookX` / `LookY` | axis | the mouse's movement | right stick |
| `left` `right` `up` `down` | digital | WASD and the arrows | d-pad |
| `jump` | digital | Space | south (A / Cross) |
| `fire` | digital | Left Ctrl, left mouse | west (X / Square), right trigger |
| `interact` | digital | E | north (Y / Triangle) |
| `pause` | digital | Escape | start |

**Which controls a player has.** Most games read a few of the twelve, and a player's own page
must not offer the rest. `controls` names the ones this game has, the engine's or its own:

```json
"input": { "controls": ["Horizontal", "jump"] }
```

The controls page then lists Left, Right and Jump, the screen of a phone has a stick and *Jump*,
the options leave out what only looking around hears of, and a layout for one hand has room for
the rest (docs/CONTROLS.md). Every action still works, so no script, replay or test changes. A
name for half of a listed axis (`left` beside `Horizontal`) keeps following it, and a game that
looks around names `LookX` and `LookY` too. The menus' own actions and `pause` are never in the
list. Left out, a player has every action but the ones that say `"player": false` themselves.
`zigame input <dir> controls Horizontal jump` and `set_input_map` with `{"controls": [...]}` write
it (`all`, or an empty list, is every action again), and an action added by either is in it. `zigame
check` names what no action is called, a control that a scene listens to and the list leaves out,
and, in a game on the engine's own actions without a list, the list to write.

**How it reaches the game.** Hosts report only raw input — key names, mouse
buttons, gamepad buttons, and the value of every stick, trigger and the mouse's
movement — into the script input snapshot. Once per **stepped** frame the
session applies its map, writing each action under its own name: a digital one
into the snapshot's action table (which carries the previous frame too, so
`pressed`/`released` work on an action exactly as they do on a key) and an axis
one as a named axis. The editor's preview, `zigame run`, a play test and a
replay therefore take one identical path, and a project's rebinding is felt in
all four without a line of host code.

An action and a key may share a name (`right` the action, `Right` the key) —
that is why they live in separate tables. An action may **not** be named after a
stick or trigger axis, because those share the axis table; `zigame check` says
so by name.

**Any number of actions**, counting the eight `ui_` ones the menus and the join screen get when the file does not
name them. A map of up to 64 costs what it always did; past that, the map and each player's
input take room sized to it once, when the map is loaded or changed, never on a frame. What
bounds a stranger's map is the file (`project.json` is read up to 1 MiB). Over the network a
frame is the map's own size, so every action plays online up to 2,048 digital and 256 axis
actions, the most one packet carries (docs/NETWORKING.md → "Input frames").

**Tap, hold and the others.** A digital action is down while a button of its is. `trigger`
makes it something else, so one button can be two actions and a double tap a dodge:

```json
"use":      { "keys": ["E"], "buttons": ["west"], "trigger": "tap" },
"throw":    { "keys": ["E"], "buttons": ["west"], "trigger": "hold", "seconds": 0.2 },
"roll":     { "keys": ["S"], "trigger": "double_tap" },
"save":     { "keys": ["Left Ctrl+S"] },
"fireball": { "combo": ["down", "down+right", "right", "punch"], "seconds": 0.3 }
```

| `trigger` | the action is down | `seconds` |
| --- | --- | --- |
| `press` | while a button is (the default) | — |
| `tap` | for one frame, as a button that was down no longer than `seconds` is let go | 0.2 |
| `hold` | once a button has been down longer than `seconds`, until it is let go | 0.4 |
| `double_tap` | from the second of two presses within `seconds`, while it is held | 0.3 |
| `repeat` | for one frame at the press, again after `delay` (0.4), then every `seconds` | 0.1 |
| `toggle` | from one press to the next | — |
| `combo` | once the actions of `combo` were pressed in order, no more than `seconds` between two, while the last is held | 0.4 |

A tap and a hold of one button with the same `seconds` are never both and never neither. A combo's
steps are names of other actions, up to 8 (never another combo): `down+right` is two at once and
`-Horizontal` an axis action pushed to its other end; a wrong press in between does not spoil it,
a late one does. **A chord** begins with its last input pressed while the others are held, and has
that press to itself: Ctrl+S is not also S. Times are counted in stepped frames (60 a second), so
a play test and a replay count the same ones. `inject_input` with the name of an action that takes
time sets the action itself, whatever keys are behind it.

**Contexts.** Different buttons for different things the player does: Space jumps on foot and is
the horn while driving a car.

```json
"input": {
  "contexts": [ { "name": "on_foot", "on": true },
                { "name": "driving", "priority": 1, "alone": true } ],
  "jump": { "keys": ["Space"], "buttons": ["south"], "contexts": ["on_foot"] },
  "horn": { "keys": ["Space"], "buttons": ["south"], "contexts": ["driving"] }
}
```

| key | what it is |
| --- | --- |
| `name` | up to 16 contexts, each a name of one word |
| `priority` | −100 … 100, 0 by default. A button two contexts bind goes to the higher one that is on, and only to it; the same priority shares it. An action in no context has priority 0 |
| `on` | on when play starts |
| `alone` | while it is on, every context of a lower priority is off |
| `menus` | on by itself while a screen has the input, and only then; its actions still answer there |

An action of a context that is off reads as up (an axis as 0). The game turns contexts on and off
with an **`InputContext`** component on anything that belongs to the player (`{"on": "driving"}`: in a
car's prefab it comes and goes with the car), with the reactions `enter_context` and `leave_context`
(a trigger zone's `player_entered` row, no script), or with `zigame.input.enter_context("driving")`
(docs/SCRIPTING.md → "Input"). They are part of the world, so a save, a rewind and every machine of
a match have them, and Stop puts them back. **A button that is down while its context comes on waits
to be let go**: the E that got into the car does not get out of it. A stick goes on. The menus' own
`ui_` actions and `pause` are never taken by a context.

**Why one does not come.** While the game runs, the `player_settings` tool answers with `now`: the
contexts that are on, and what each action that is not at rest is doing at this frame, in words:
`throw: held 0.20 of 0.30 s`, `roll: one tap, 0.12 s left for the second`, `fireball: step 2 of 4
done, 0.25 s left for the next`, `jump: pressed, but a higher context has that button`, `Horizontal:
-0.71`. `inject_input` with the raw key, `step`, and look again.

**Sticks and the mouse.** What a stick reads goes through, in this order: the dead zone; `reach`,
the raw reading that already counts as all the way (0.1 … 1, for a stick that never gets to its
end); `curve`, the power it is raised to (1 is straight, 2 is fine near the middle and quick at the
edge, 0.2 … 5); then `scale` and `invert`. With `"round": true` the first three work on how far the
stick is pushed, whichever way, so a small push up is not lost while walking right. The mouse has no
dead zone: `mouse_scale` (up to 20) and `mouse_curve` are its own.

`zigame check` names a trigger, a time or a curve that cannot be, a combo of an action that is not
there or is a combo itself, a chord with a name nobody reports, an action, a row or an `InputContext`
that names a context the map has not, and a context nothing ever turns on.

**Reading and writing it.** `zigame input <dir> ls [--json]` prints every action
with its bindings and `zigame input <dir> set <action> [--keys …]
[--negative-keys …] [--mouse …] [--buttons …] [--negative-buttons …] [--axes …]
[--kind digital|axis] [--dead-zone F] [--invert] [--scale F]
['{"trigger":"hold","contexts":["on_foot"]}']` rebinds one, the rest of its row as JSON
(`rm <action>` deletes it); `zigame input <dir> context <name> [priority=N] [on] [alone]
[menus]` writes a context (`set_input_map` with `{"context": {"name": "driving", "priority": 1}}`),
and `context <name> rm` deletes one no action is in; the ops are `get_input_map` / `set_input_map` and the
MCP tools have the same names. Each list **replaces** that source's bindings and
leaves the others alone, so "jump is also the A button" is one call. Writing
rewrites the WHOLE map into `project.json` — half a map in the file would
silently delete the other half — and the live session re-reads the file it just
wrote, so what the game believes is what is on disk. A field of an action that
this zigame does not know stays. Every scene load re-reads it too.

**Gamepads.** SDL3 controllers are opened lazily by whichever host asks for
input first and re-scanned every quarter second, so plugging one in mid-game
works in the editor preview and in `zigame run` alike. Headless, the harness *is* the controller:
`inject_input {kind:"gamepad_axis", name: "leftx", value: 1}` and
`{kind:"gamepad_button", name:"dpright"}`, and a `.replay` records both
(docs/TESTING.md).

**Each controller is a player** (`src/runtime/local_players.zig`). A game has one
player at the machine until it says otherwise, and then every controller is
player 1 (the largest deflection wins). It says otherwise with `"input": {
"local_players": 2 }`, or from a script when a title screen picks "Two players":
`zigame.input.local_players(2)` (docs/SCRIPTING.md → "Input"), which lasts until
Stop. Then a person's Play begins on **the join screen** (below), where each person
takes their own seat. A game that turns it off (`"join_screen": false`), a play test
and a headless or agent run are **dealt** instead: **the keyboard and the mouse are
player 1**, and the controllers are dealt in the order they were plugged in:

| | |
| --- | --- |
| a controller for everyone | the first is player 1, the second player 2; one too many is nobody's |
| fewer controllers than players | the keyboard is player 1 and the controllers are players 2, 3 …: keyboard against controller |
| one more plugged in | until somebody presses something, they are all dealt again; after that it takes the place of one that left, else the lowest player from 2 up with none, else player 1 |
| one pulled out and put back | it is the player it was. The game hears `controller_left` and `controller_joined` (`event.value` is the controller's number); to have it wait for its player, see "A controller that is gone" below |

Each player's input is that player's slot: `zigame.input.player(2)`, a
`PlayerSlot`, a `Fighter` with `player` 2 (docs/NETWORKING.md → "Players"). Either
player works the menus and the pause button. A controller that changes hands
reaches nobody until everything on it is let go, so the A that chose "Two
players" is not also the second player's first press.

**The join screen** (`src/runtime/join.zig`, `src/ops/join_ops.zig`). A
person's Play of a game for two or more local players begins on it — in the editor's
preview, `zigame run`'s window, a packaged game and the browser — and so does the
moment a script makes a running game two players. Never in a network match, never for one player,
never when `"join_screen": false`. It pauses the world, and nothing on it reaches a
player:

| | |
| --- | --- |
| a join action: A (Cross), Start, Enter, Space or a click | takes the lowest free seat: a controller, or the keyboard (device 0; in the browser the touch controls are the keyboard's, so a phone's first touch takes seat 1). The join actions are `ui_accept` and `ui_join_start` unless the game names its own (`"join_actions": ["ui_accept", "ui_join_start", "light"]`); B and Esc never take one |
| `ui_join_leave`: B or Back (Escape or Backspace) | gives that seat back; **with nobody seated, leaves the screen** (below) |
| `ui_join_start`: Start (Enter, a click or a tap) | plays, once at least `join_minimum` seats are taken (default 1: one person against the computer) |
| every seat taken | plays |
| a controller pulled out on it | frees its seat; one plugged in waits for a press |

**Start and leave are actions** of the input map, `ui_join_start` and `ui_join_leave`, in
the built-in map and added to a project's own when it names them not (as the `ui_` menu
actions are): rebind them like any other (`"ui_join_start": {"keys": ["P"], "buttons":
["north"]}`, `zigame input <dir> set ui_join_start --keys P`, `set_input_map`, `/input`), and
the old keys become ordinary presses. The screen reads them per device: a controller's
buttons and sticks, the keyboard's keys, the mouse's buttons and the touch controls.

As it ends the game hears **`players_joined`** (`event.value` is how many sat down);
what was held reaches nobody until let go, so the Start that played is not a pause.
**Back with nobody seated** (or the screen closed with nobody seated) leaves it instead:
the seats are dealt as if it never came up, at the project's own `local_players`, and the
game hears **`join_cancelled`** (`event.value` 0: nobody sat down), so a title that made it two players goes back to its
menu, and its "Two players" (`zigame.input.local_players(2)`) puts the screen up again.
A game that does not listen plays on, dealt.
From then on each controller drives the seat it took, **the keys drive the
keyboard's seat** (none if it took none) and **the pointer stays player 1's**, so
the menus still answer the mouse. A script reads the seats with
`zigame.input.seats()` and `joining()`, and puts the screen up again, every seat
empty, with `zigame.input.join()` (docs/SCRIPTING.md → "Input").

It is the engine's screen, named `join`, drawn by the game-screen system in the
game's theme and its theme styles `title`, `heading`, `hint`, `seat` and `backdrop`
(docs/UI.md → "The join screen"); a game that wants its own lists a screen called
`join` in its `Screens`, made of any widgets, and the engine fills the ones it names
(`Seat1`, `Seat1Name`, `Seat1Taken`, `Seat1Empty`, … `Hint`, `Leave`). A play test is dealt its seats unless it asks
— `t.join_screen()`, then `t.join_press(device[, button])` (docs/TESTING.md) — and
so is the agent's play, which asks through the `controllers` op (`{"join": "open"}`,
`{"press": 0}`, `{"press": 0, "button": "Return"}`). A recording carries the screen
(`{"kind":"join"}` rows), each controller's seat and the keyboard's (a `Keyboard`
controller row; a hand's is named by its prefix, `"name":"p2_"`), so a replay seats the
same players on the same frames with no devices.

**One keyboard, two people** (`"keyboard_hands"`). A fighting game played on one
keyboard names its hands by the prefixes of their actions, and the keyboard splits on the
join screen into one device a hand, each taking a seat of its own:

```json
"input": {
  "local_players": 2,
  "keyboard_hands": ["p1_", {"prefix": "p2_", "name": "Arrows"}],
  "join_actions": ["ui_accept", "ui_join_start", "light"],
  "p1_left": {"keys": ["A"], "buttons": ["dpleft"]}, "p1_light": {"keys": ["F"], "buttons": ["west"]},
  "p2_left": {"keys": ["Left"], "buttons": ["dpleft"]}, "p2_light": {"keys": ["J"], "buttons": ["west"]}
}
```

A hand **owns the keys its prefixed actions bind** (the first hand that binds a key gets
it; `zigame check` warns of one two hands bind). It takes a seat with its own key for a
join action — `p1_light` on F, `p2_light` on J — and the card shows its label, "Left hand"
and "Right hand" for two unless given one (`{"prefix", "name"}`), "Hand 3" past them; the
empty card says so ("Press A, F or J"). Esc and Enter are every hand's: Esc gives back the
seats the keyboard's hands hold, and with nobody seated it leaves. After the screen each hand's keys drive
the seat it took, and in that seat its actions also read by their plain names (`p2_light`
down is `light` down), so a fighter or a script on player 1 reads the same names whichever
hand sat there; keys no hand owns (Enter, Esc, the touch controls) go to the lowest seat a
hand holds, and the pointer stays player 1's. The keyboard splits only on the join screen:
a play test, the agent's run and a game with `"join_screen": false` are dealt it whole, as
player 1's. Up to 4 hands, a prefix of 1 to 15 letters; `zigame check` warns of a hand
with no key or no join key, a join action no action is called, and hands in a game for one.
`t.join_press(0, "J")` presses as the right hand, `t.join_press(0)` as the next hand
without a seat, and `zigame.input.seats()` gives a hand's seat its `hand` (its place in
the list, from 1).

**A controller that is gone.** `"lost_controller": "pause"` in
`input` has the game wait when the controller of somebody who plays goes away: its battery is
empty, or its cable came out. A screen comes up in the game's own theme, the world stands still
behind it, and it says whose controller it is and what to do ("Player 2's controller is gone.
Plug it in, switch it on, or take another one."). The same one back is that player's again, and
so is a new one that is plugged in; one that was there and drives nobody takes the place with a
join button (A, Start). The screen then says it is back, and waits for somebody to press **Go
on** with any controller, a key or the mouse; pressed while it is still gone, they play on without
it and are not asked again. For the first half second a press is no answer: it was meant for the
game.

It has to be the controller they **play with** (`src/ops/lost_pad_ops.zig`): the one they used
last, and the last thing they touched. One that falls asleep on the table, or that they put down for the keyboard, stops
nothing. The default is `"go_on"`, as it always was, and in a network match a game never waits,
because the others do not. A recording holds which controller was in whose hands (`"in_use":
true` on its row), so a replay waits on the same frames. `zigame input <dir> lost_controller
pause` writes it. The screen, its words and how a game shows its own: docs/UI.md → "The screen of
a lost controller".

**Joining during play** (`"drop_in"`). A game for two or more that people come to and leave as
it runs has `"input": { "local_players": 4, "drop_in": true }`. It begins with player 1 alone, and
no join screen comes up by itself:

| | |
| --- | --- |
| the first thing anybody touches | is player 1's: the keyboard, or the controller that was pressed. That press is the game's already |
| a join button on another device (A, Start, Enter, Space, or the game's own `join_actions`) | makes it the next player's: the place of a controller that left, else the lowest free one. The press itself reaches nobody. A click joins nobody, because the pointer is player 1's |
| `zigame.input.leave(player)`, from a pause menu's "Leave" | gives that player's place up; a join button on their device takes one again |
| a controller that goes | its player has left, until it is back; with `"lost_controller": "pause"` the game waits first, and they have left when somebody goes on without them |

The game hears **`player_joined`** and **`player_left`** (`event.value` is the player's number, from
1), which is where it makes their hero and takes it away. Who is there now is
`zigame.input.seats()`. A recording holds every place taken and given up. In a play test
`t.join_press(0)` is the keyboard's press and `t.join_press(1)` the first controller's: the first
of them is player 1.

The doors to whose is whose are one op, `controllers`: the `/input` sheet's
Controllers card (a click gives a controller to the next player, and another sets
how many play), the `controllers` MCP tool and `/controllers`
(`{controller: 2, player: 1}` moves one; `join` and `press` work the join screen,
also `/join open|close` and `/join_press <device> [button]`), `zigame input <dir> controllers`, and
`zigame.input.controllers()` / `move_controller(number, player)` in a script.
`zigame input <dir> players 2` writes the project's number.

Which controller is whose is the host's; what is **recorded** is each player's
input and, for a script that asks, the controllers themselves (`"kind":
"controller"` rows), so a two-controller recording replays the same with none
attached. In a **network match** every controller here is this machine's one
player's, and the game is told of none of them. In the browser it is the same,
and the touch controls are the keyboard's: player 1's, or the seat the keyboard
took on the join screen.

**A controller follows the keyboard's focus.** It reaches the game only while
the game's window (or the editor's) has the keyboard focus: in the background
every button and stick reads released, and the frame the window is back in
front they read where they really are — a stick let go meanwhile is let go, a
button held meanwhile is held. The rule is the engine's
(`platform/gamepad.zig`, `Gamepads.poll`), not SDL's: SDL is started with
`SDL_HINT_JOYSTICK_ALLOW_BACKGROUND_EVENTS=1` so its view of a pad stays the
device's own. SDL's default background filter only lets a stick return to
centre, and an XInput pad's Y stick rests at -1 against the 0 SDL takes as its
centre, so a stick held down, let go while the game was in the background,
stayed held when it came back and the character kept walking
(`platform/gamepad_tests.zig` reproduces it on a virtual SDL pad).

### Rumble

A controller's motors are **output**: a hit that shakes the pad, a pickup that
buzzes it. The easy way is a **pattern** by its name, a few beats that already
feel like something:

| Pattern | |
| --- | --- |
| `tap` | a light tick: a menu, a coin |
| `bump` | a soft knock: a landing, a door |
| `hit` | a blow that lands |
| `hurt` | a blow the player takes |
| `shot` | a gun's kick, in the right trigger too |
| `explosion` | a blast that rolls away |
| `heartbeat` | two soft thumps |
| `rattle` | a shake: gravel, a loose engine |
| `quake` | the ground moves |
| `win` | three rising ticks |
| `lose` | a long fall |

A project adds its own, up to 16, in `project.json`:

```json
"input": { "rumbles": [
  { "name": "cannon", "beats": [[1, 0.6, 0.15], [0, 0, 0.05], [0.4, 0.1, 0.3]] }
] }
```

A beat is `[low, high, seconds]`, or `[low, high, seconds, left, right]` where the
triggers are to shake too; two zeros are a pause, and there are up to 12, of up to 2
seconds each. One with a name of the engine's takes its place. `zigame input <dir>
rumble cannon 1,0.6,0.15 0,0,0.05 0.4,0.1,0.3` and `set_input_map` with `rumble` write
the same.

One request is a pattern and how much of it, or the motors themselves:

| | |
| --- | --- |
| `pattern` | the name of one; the next three are then its own |
| `strength` | how much of the pattern, 0 … 1 (1 when it does not say) |
| `low` | the heavy, low-frequency motor (the left grip on most pads), 0 … 1 |
| `high` | the light, high-frequency motor (the right grip), 0 … 1 |
| `seconds` | how long, 0 … 10; 0 (or every motor at 0) stops a rumble |
| `left`, `right` | the small motors in the triggers, 0 … 1; a controller without them leaves them out |
| `player` | whose controllers; omitted is **player 1**, which in a one-player game is every connected controller |
| `pad` | one controller instead, by the number the `/input` sheet and `controllers` list it under |

A new rumble ends the one the same hands still feel. Each player turns it down or off
for themselves (`pad.rumble`, docs/CONTROLS.md), which the trace below does not see.

— and every door to it is one function (`Session.requestRumble`):

| Door | How |
| --- | --- |
| a reaction row | `{ "on": "hit", "do": "rumble", "value": "hit" }`, `"value": "explosion, 0.5"`, or the motors: `"value": "0.8, 0.4, 0.3"` is `low, high, seconds` in the Lua call's order (then `left, right`), `"0.6"` is both motors at 0.6, `""` is 0.5 / 0.5 for 0.25 s. The row rumbles player 1; with two local players, the one who drives its entity (`Fighter.player`, `PlayerSlot`). `target` is unused. It works on a screen's Button too (docs/UI.md), where the trace row carries the widget's name and no entity id |
| a script | `zigame.input.rumble("hit" [, strength [, pad]])`, `zigame.input.rumble(low, high, seconds [, pad])`, `zigame.input.player(2).rumble("hit")`, or a table that says any of it (docs/SCRIPTING.md → "Input") |
| the agent | the `rumble` MCP tool — `{pattern, strength}` or `{low, high, seconds, left, right}`, with `player` or `pad`; it answers how many controllers the host has and how many took it |
| a person | the `/input` sheet's **Test rumble** button beside each controller, and `zigame rumble <dir> [pattern] [--strength S] [--low L] [--high H] [--left L] [--right R] [--seconds N] [--player N] [--pad N] [--json]` — opens this machine's controllers, sends one rumble through the op and waits it out; exit 1 when nothing took it |

**Every request is a `rumble` row in the event trace** — the values, the pad,
who asked (`reaction`, `script` or `op`), and `muted` — on the frame it was asked
for, and about the entity a row or a script lives on. The row never depends on
hardware: a desk with no controller, CI and a play test write exactly the rows a
person with a pad in their hands would. That is how a rumble is verified: `t.rumbles()`
in a play test, `zigame events . --kind rumble`, or the `events` tool
(docs/TESTING.md → "Rumble").

**Output never feeds back.** Nothing about a rumble is component state, a
script's `zigame.input.rumble` returns nothing, and whether a pad took it is
answered only to the op's caller — so no digest, no replay and no play test can
depend on it. Stop and every scene load silence a controller that is still
shaking; `run_tests` and `bench` never reach the person's pad at all.

A host hands its controllers to the session (`Session.setHaptics`): the editor
and a windowed `zigame run` hand over their SDL pads (`runtime/sdl_keys.hapticsDevice`,
`SDL_RumbleGamepad` and `SDL_RumbleGamepadTriggers` in `platform/gamepad.zig`), re-reading the device list each
time they are asked, so a pad plugged in a moment ago is found; the browser build hands over the
page's, whose motors a browser reaches or not (docs/WEB.md → "The ABI"); a headless run,
a test and the MCP stub hand over nothing and every request is recorded and sent
nowhere.

**Why `zigame rumble` is not "the live game's rumble".** Like `zigame sound`, it
is the op with hands on it: a one-shot process that opens the controllers itself,
so it answers *does this pad rumble at all* — the first question when a person
says "I feel nothing". It cannot answer *does the game rumble*, because a one-shot
process has no game running; that is a reaction row or a script inside the
editor or `zigame run`, checked with `zigame events <dir> --kind rumble` after a
run, and the agent's `rumble` tool against the live editor. `"input": { "haptics": false }` mutes a whole project the same way —
the rows are still written, with `"muted": true`. `zigame check` refuses a
`rumble` row whose value is no pattern the project or the engine has and no numbers in
range, with the same sentence the op and a script error use.

### Triggers

An action can say how the trigger behind it pushes back:

```json
"input": {
  "fire":  { "axes": ["righttrigger"], "dead_zone": 0.5, "feel": "weapon" },
  "brake": { "axes": ["lefttrigger"], "dead_zone": 0.2, "contexts": ["driving"],
             "feel": { "kind": "resist", "from": 0.1, "strength": 1 } }
}
```

| `feel` | |
| --- | --- |
| `resist` | heavier from `from` on: a brake, a bow |
| `weapon` | a wall at `from` that gives way at `to`: a gun |
| `buzz` | it shakes under the finger from `from` on, `hertz` times a second: a drill |
| `none` | like any trigger; the same as leaving it out |

`from`, `to` and `strength` are 0 … 1 (0.3, 0.6 and 0.8 when it does not say) and `hertz` is
1 … 200 (30). The trigger is whichever one the player has behind that action, so a changed
control takes its feel along, and an action on no trigger is felt by nobody. An action feels
only while it counts: the brake above is stiff in the car, not on foot, and no trigger pushes
back while a menu has the input. Of two actions on one trigger, the one whose context has the
higher priority is felt.

A DualSense has a motor that holds the trigger back, over USB and Bluetooth. A controller with
a small motor in each trigger gets the nearest thing, a tick or a shake; any other does nothing,
and no game is told which it was. `zigame input <dir> set fire '{"feel": "weapon"}'` and
`set_input_map` write it; `zigame.input.feel("fire", "buzz", { hertz = 12 })` changes it while
the game runs, and `zigame.input.feel("fire")` puts back what the project says. A player turns
it off with `pad.triggers` (docs/CONTROLS.md); `"haptics": false` turns it off for everybody.

### The light

Some controllers have a coloured light. `"lights"` gives each player's one, in their order,
which is also how two people see whose is whose:

```json
"input": { "local_players": 2, "lights": ["#2b7bff", "#ff4030"] }
```

`zigame input <dir> lights 2b7bff ff4030` and `set_input_map` with `lights` write it. A game
changes it as it goes: red for a moment as the player is hurt, green while they hold the key.

| Door | How |
| --- | --- |
| a reaction row | `{ "on": "hit", "do": "pad_light", "value": "#ff3300, 0.3" }` is a flash of 0.3 s, `"value": "#20c060"` stays until another, and an empty value is the player's own again. Whose controller it is goes as for `rumble` |
| a script | `zigame.input.light("#ff3300", 0.3)`, `zigame.input.light("#20c060")`, `zigame.input.light()`, and the same on `zigame.input.player(2)` |

A flash is up to 60 seconds and goes back to what was there. The light is the player's own
wish too: `pad.light` off keeps it dark, and `flash` weakens a flash like every other one
(docs/CONTROLS.md). With several people at one machine a controller's small player lights show
its seat. Stop gives every controller back the light it had.

**Both are output, like a rumble**: no part of the world, and no script is told whether a
controller took it. The event trace has a **`pad`** row for each light that was asked for and
each time a player's triggers change, with a controller there or not: `zigame events . --kind
pad` (docs/TESTING.md → "Rumble").

### Touch controls

A phone has no keys and no pad, so the web page draws a stick and a few buttons over the
game (docs/WEB.md → "Touch controls"). Which ones is the game's to say, in `project.json`:

```json
"web": {
  "touch": {
    "stick": "left",
    "buttons": [ { "action": "jump", "label": "Jump" }, "fire" ],
    "top": [ "pause" ]
  }
}
```

| key | what it is |
| --- | --- |
| `touch` | `false`: no touch controls at all (a game played by tapping the screen); `true` or absent: the default below; an object: these three, each optional — a part left out gets its default |
| `stick` | `"left"` (the pad's left stick, analogue: `leftx`/`lefty`), `"right"`, `"dpad"` (the d-pad, one or two directions at once), `"none"`, or keys per direction, `{"left": "A", "right": "D", "up": "W", "down": "S"}` |
| `buttons` | the main cluster in the bottom-right corner, up to **6**, the first biggest and nearest the corner: an action's name, or `{"action", "label"}` |
| `top` | small buttons along the top edge, up to **3** (pause, a map) |
| `label` | what the button says, up to 24 bytes; default the action's name in words (`throw_bomb` → "Throw bomb") |

Each button presses an **action**, so the page sends what the input map binds to it: its
gamepad button (`south` … `dpright`, `start`) on the page's virtual pad, else its trigger
pulled all the way, else its key. A game needs no touch code, and a rebinding is felt on a
phone too. An action bound only to the mouse or a stick cannot be a button. How large and how
clear the controls are, and on which side the stick is, each player says for themselves
(docs/CONTROLS.md → "The options").

While a film is on that its player may skip, the top row has a **Skip** button besides
(docs/STORY.md → "Skipping").

**Without `web.touch`** the layout comes from the input map (`project/touch_layout.zig` →
`derive`): the stick is the left stick when a game action reads `leftx`/`lefty` (else the
d-pad when one reads it, else the keys of actions called `left`/`right`/`up`/`down`, else
the left stick the menus' `ui_` actions read); every other digital action a control can
press is a button, in the map's order — one bound to `start`, `back`, `guide` or Escape
goes to the top row, and the movement ones (named after a direction, or bound only to the
d-pad or the left stick) and the `ui_` ones are the stick's. The built-in map therefore
gives a stick and **Jump, Fire, Interact**, with **Pause** at the top, and a game that names
its `controls` ("Which controls a player has") a button for those alone.

The reader is lenient like the input map's: a part it cannot use (a stick it does not
know, an action the map does not have, a seventh button) is skipped and that part's
default plays. `zigame check` names each one as a warning.

## Saves

A **saved game** is the smallest honest answer to "put me back where I was": the
scene's game variables, how far its quests are (docs/STORY.md → "Quests"; the key
is there when the scene has a `Quests`) and every entity carrying a **`Persist`**
component, with all of its components. It is not a snapshot of the world — `snapshots/` is that,
and a snapshot is a scene file — it is the handful of facts the player earned.
Code: `src/save/save.zig` (the format) and `src/save/paths.zig` (where a slot
lives).

```json
{
  "zigame_save": 1,
  "engine": "1.1.0",
  "project": "My Game",
  "version": "1.2.0",
  "scene": "scenes/main.json",
  "playtime": 91.4,
  "variables": { "vars": [ { "name": "coins", "number": 7, "…": "…" } ] },
  "quests": { "tracked": "harbour", "quests": [ { "name": "harbour", "state": "on", "steps": "ff02" } ] },
  "entities": [
    { "id": 3, "key": "player", "name": "Player", "parent": null,
      "components": { "Transform": { "…": "…" }, "Health": { "…": "…" } } }
  ]
}
```

- **A slot is a file name**, not a path: letters, digits, `.`, `-` and `_`, at
  most 48 bytes. `saves/<slot>.json` under the project. Not `progress` in any
  letters (`PROGRESS.json` is the progress file on Windows and macOS) and not a
  Windows device name (`con`, `nul`, `com1`, also as `con.x`).
- **Never through a link.** A project's `saves/`, or a slot or `progress.json`
  in it, that is a symbolic link is refused by every save, load, list, delete
  and progress write: `git clone` keeps links, and `saves -> ~/.config/…` would
  otherwise write or delete files outside the project (`save_ops.saveRoot`
  through `Project.resolveForWrite`; `src/save/review_save_tests.zig`).
- **Deterministic bytes.** Entities in id order, components in registry order,
  and no clock anywhere — saving the same state twice writes the same file, so a
  test can assert on it and a person can read a `git diff` of one. "When was
  this written" comes from the filesystem: `list_saves` answers **newest first**
  by the file's modified time (ties by name), and that order is what a title's
  Continue and its slot list mean by "latest". A test that needs an order pins
  the times rather than sleeping between two saves
  (`src/ops/save_picker_tests.zig`).
- **Marked with a component, not a flag.** `Persist` is an ordinary component,
  so it serialises, validates, draws in the drawer, reaches `set_component` and
  MCP, joins the state digest and survives a `Spawner`'s clone — all because the
  registry is the spine. A per-entity flag would have needed a column in the
  World, a key in the scene format, a case in the inspector and a line in the
  digest, and only this feature would ever have used them.
- **Loading applies onto the live world**: if the save was written from another scene,
  `load_game` switches back to that scene (preserving `.playing` state) and restores
  simulation `elapsed` time and physics state. Every entity in the document is matched
  first by live id (if unclaimed and its `Persist.key` is the row's, so no key matches only
  no key: an entity that took a destroyed one's id is not that entity; this is
  `strict_save_keys`, which a game from 1.0.0 keeps off until you turn it on, "Behaviour"),
  falling back to a
  unique `Persist.key` match (never overwriting unrelated non-`Persist` entities), or
  created at its id, or at an id no entity has had when that one is taken; every row's
  entity comes back an active `Persist` carrying the row's `key`, whatever the row's
  `Persist` component says (a key longer than the 31 bytes `Persist` holds refuses the
  save), so the next load matches the entity the same way; parent-child hierarchy links
  are restored in a second pass after all entities exist; a
  `Persist` entity the save does **not** mention is destroyed, because it did not exist when
  the player saved. A game variable it does not mention has the value the scene starts with,
  because the game gained it since (`keep_new_variables`, off for a game from 1.0.0). An entity marked
  `Persist.active = false` is out of both halves — the file and the sweep.
  Optional `"script_states"`, `"procgen"` (edit logs), `"crowds"` and `"agents"`
  sections persist JSON-serializable Lua `self.state`, live voxel edits, crowd rows, and what a
  `NavAgent` had told (that it arrived, or is stuck; of one without `Persist` also where it
  stood, `stood`) when
  present (omitted when empty for byte-exact compatibility). Crowd rows come back under the
  id the load gave each crowd entity, and a `"crowds"` blob that fails any check restores no
  crowd at all (`Crowds.restoreMapped`). In a scene with a `FloatingOrigin`, `"origin"` says what
  the positions are counted from (`x`, `y`, `z` in cells of `cell` metres), and a load moves the
  world's origin there first (`saves_follow_origin`, off for a game from 1.0.0; docs/PROCGEN.md →
  "The floating origin"). Calling `zigame.save.read(slot)`
  from Lua defers the load until right after the script update step so scripts never mutate
  their own live state mid-callback.
- **It opens in every later version.** `zigame_save` is the file's number: an
  older one is brought forward in memory before anything is applied, and a newer
  one is refused in words and never saved over ("Every file's number"). A component or a field that
  was renamed is read by its old name ("When a name changes"). A component this
  build does not have is skipped with one warning, so an older engine still loads
  a newer game's save.
- **The game's own data is the game's to bring forward.** `version` is the
  game's own `version` in `project.json` when it was saved (left out when it has
  none), and `zigame.save.on_load(fn)` tells a script what the save said once it
  is loaded: its `coins` that are `gold` now, an item that became two
  (docs/SCRIPTING.md → "Saving the game").
- **A number past its field's range is held to it.** What a running game wrote is
  read back as near as the field can hold it, and costs nothing else of its
  component (a looping clip's clock passes `Animator.time`'s hour, and falls below
  0 when it plays backwards); a snapshot, and an entity a host sends, are read the
  same way. A scene file, which a person writes, is refused with the reason
  (`serialization.Diag.hold_range`).
- **What is written can be read again.** A save takes at most 64 MiB, and all of it but
  changed fur at most 8 MiB. A game with more is not saved: the file in the slot stays as it is,
  and the script hears `false` and why (`save.over`, which a load asks too).
- **A save is replaced whole, but for one case.** It is written beside the one in the slot and takes
  its place once it is on the disk, so a full disk, a crash or a power cut leaves the one before;
  the script hears `false` and why. On Windows another program, such as a backup, can have the
  save open. If it lets nobody write it, it is waited for once, about four seconds, and then
  stays as it was. **The one case:** if it lets others write it and not replace it, or the folder
  takes no new file, the save is written where it is, and a crash in that moment costs it. What
  a crash leaves behind elsewhere has a name of sixteen digits, is no slot, and goes at the next
  save that comes a minute later. (The browser: docs/WEB.md → "Saves".)
- **A stranger's save is refused, never crashed on.** A file nested deeper than
  64 arrays and objects is not a save (`util/json_depth.zig`; a script's state
  stops at 32 tables): std's JSON writer, which writes `script_states` back
  out, panics past 256 levels.
- **Where a packaged game writes.** A shipped bundle must not change itself
  (docs/PACKAGING.md → "A shipped game is read-only"), so when the project is
  opened read-only the slots go to the per-user data directory instead:
  `%APPDATA%\zigame\saves\<project>` on Windows,
  `$XDG_DATA_HOME/zigame/saves/<project>` (else `~/.local/share/…`) elsewhere.
  The project's own name is the folder, slugged, so two games never share a
  slot list. **Saves survive updates:** the updater swaps the executable (and a
  folder bundle's `game/`), a single file unpacks each version into a folder of
  its own and prunes old ones under `games/`, and none of that is where saves
  live — a game keeps its saves as long as its `name` in `project.json` stays
  the same (docs/PACKAGING.md → "Where it unpacks, and when";
  `src/package/prune_tests.zig` walks three updates with a save beside them).

**The doors.** `zigame.save.write(slot)` / `.read(slot)` / `.list()` /
`.delete(slot)` from Lua (docs/SCRIPTING.md); the `save_game` / `load_game`
reaction actions and the `SaveTrigger` component, so a save point is a box you
walk into and needs no script at all; and the ops `save_game`, `load_game`,
`list_saves` and `delete_save`, which are also the MCP tools of those names.

**The slot picker.** A screen's `SaveSlots` widget is the player's door: a Continue
for the newest save, or a list to load from and delete from (asked twice), with mouse,
keyboard and gamepad — docs/UI.md → "Saved games: the slot picker". It reads
`list_saves`, loads through the same request a `load_game` row makes, and deletes through
`delete_save`; the Session refreshes it whenever `save_game` or `delete_save` runs. The
two game templates ship one (Continue and a list of three on the title, Save on the
pause menu); the top-down game persists its pickups (the `coins` variable comes with
every save), the platformer its player.

A saved entity with edited `Fur` carries an optional `fur` string beside `components`. It
holds the changed tiles, packed without loss (`fur/pack.zig`) and in base64, for the mesh
and map paths on that entity. Fur changed all over takes about 3 MB with maps of 1024 by
1024, so about twenty such entities have room in one save, and about 0.5 MB at 512 by 512
without maps. All of it together may be 256 MiB once unpacked, and one that turns out
damaged counts as well. The usual `Persist.key` matching applies. A save without tiles
restores the authored pictures. So does one whose tiles can't be read, have no room left or
are of other maps: the log says it, and the rest of the save loads.
See [Changing fur](SCRIPTING.md#changing-fur-while-a-game-runs).

## Sample saves

Once people play a game, their saves have to open in every later version of it. Loading goes on
past what it has no place for, because half a saved game is worth more to a player than none, and
says so only in the log. So keep a few of the players' saves in the project, and let zigame say
what each one loses before a player finds out:

```bash
zigame saves <dir>                         # the saved games of the project
zigame saves <dir> keep slot1 --name v1    # copy one to tests/saves/v1.json; `progress` keeps the player's progress
zigame saves <dir> check                   # load every sample as a player's game does; exit 1 when one loses something
```

A **check** starts the game at its start scene, loads the sample as Continue would, and compares
what the game would save then with what the sample said. It names each value that is gone or
different and, where the loader knows, why. Then the scripts bring the save forward
(`zigame.save.on_load`) and the game plays ten frames; a script that fails there is named too.

```
tests/saves/v1.json: a saved game of scenes/main.json, 12 entities, by zigame 1.1.0 (the game's 1.2.0)
  lost: Hero: Health: Health has no field "armor", so none of it is read
  lost: Enemy and 2 more: Weather: the game has no such component
  lost: Guard: a load takes the scene's own away and makes a new one, without Spear, which is under it in the scene: its key was "guard" and is "guard-1" now
  taken away, as the player used it up or the game has gained it since: Coin, Lantern
```

A save finds an entity of the scene by its `Persist` key, or by its id when it has none. So a key
you rename, or an entity with no key that you make again, is one that old saves no longer find: the
scene's own is destroyed, a new one is made from the save, and what the scene has under it stays
behind. Give it its old key or id back. An entity you take the `Persist` from stays in the scene, and
a load makes a second one beside it from the save.

The check can't be certain where neither has a key and nothing is under it, because a thing the
player picked up and dropped again looks the same. Then it says so in the last line, `Key (the save
makes one of its own)`, and counts no loss.

- **`zigame upgrade` does the same** with the new version, before you take it, and the report says
  what each sample loses there. What the old version lost of it too is only a note.
- **Nothing of yours is touched.** What the game saves during a check goes to a folder of its own,
  deleted after it, and its progress nowhere.
- The tools are `keep_save`, which asks the person, and `check_saves`. A call checks 64 samples at
  most.
- A sample is a player's file. Take out what is personal before you commit one: a name they typed,
  a chat, anything a script kept in `self.state`. A packaged game never carries `tests/saves/`.

## Per-user files (outside any project)

Eight small JSON files live in the user's own config area, never in a project and never
in git. The first two are conveniences: a missing or corrupt one means defaults, never an
error. The third, `signing.json`, is the person's code-signing setup (docs/PACKAGING.md →
"Signing and what players see"): missing means builds are unsigned and say so; one
that is there but broken, or holds a password, fails a build rather than being ignored.
The fourth, `trusted.json`, is the folders the person trusted on the editor's trust card
(docs/PRIVACY.md → "Trusting a project"): missing or corrupt means **nothing** is trusted,
so every folder asks — the safe way round. The fifth, `permissions.json`, is what the person
always allows or denies, per project or for every project, and whether every prompt is skipped in a project (docs/PRIVACY.md → "What you always allow"): missing or
corrupt means nothing is, so every tool asks. A sixth, `tripo.json`, is the person's own
Tripo key (docs/ASSETS.md → "Tripo"): missing means no Tripo call is made. The last two,
`agents.json` and `agent-secrets.json`, are the person's accounts with each coding agent and
their secret variables (docs/EDITOR.md → "Your accounts"): missing means each agent runs as it is
found; one that is damaged or a later zigame's is never written over, and a project whose account
can't be read asks which one to use.

Several zigames write them: two editors, or an editor and a command. Each file is replaced
whole, so nobody reads half of one, and whoever changes a file reads it again first, in its
turn: what the other one wrote a moment ago stays (`util/whole_file.zig`). `writing.lock`
beside them is that turn. It is empty and stays there; delete it only when no zigame is running. A zigame that is
only slow is waited for. If nothing moves for two seconds, or after four in all, the change is not made,
and zigame says so or writes it to its log: it never writes over what the other one adds. The editor's
settings and the project it has just opened wait for nobody: they are written on a later frame, or when
the window closes.

| File | Windows | elsewhere | Written by |
| --- | --- | --- | --- |
| `recent.json` | `%APPDATA%\zigame\recent.json` | `$XDG_CONFIG_HOME/zigame/recent.json`, else `~/.config/zigame/recent.json` | every project open (`editor/project_runtime.zig`). `ZIGAME_RECENT_PROJECTS=<file>` points the editor at another list; a test build never touches this one |
| `editor.json` | `%APPDATA%\zigame\zigame\editor.json` | `~/.local/share/zigame/zigame/editor.json` | the shell's split ratio, the reduced-transparency switch and the inspect drawer's dragged width (`editor/settings.zig`, SDL's `getPrefPath`) |
| `signing.json` | `%APPDATA%\zigame\signing.json` | `$XDG_CONFIG_HOME/zigame/signing.json`, else `~/.config/zigame/signing.json` | the person: Settings → Code signing or `zigame signing set` (`package/signing.zig`); the agent reads it through `get_signing` and writes it only through `set_signing`, which asks the person every time and never takes a tool path |
| `trusted.json` | `%APPDATA%\zigame\trusted.json` | `$XDG_CONFIG_HOME/zigame/trusted.json`, else `~/.config/zigame/trusted.json` | the trust card's **Trust this project**, and a project the person just made (`zigame new`, the welcome sheet, an example copy); Remove in Settings → Privacy (`editor/trusted_projects.zig`). `ZIGAME_TRUSTED_PROJECTS=<file>` points the editor at another list; a test build never touches this one |
| `permissions.json` | `%APPDATA%\zigame\permissions.json` | `$XDG_CONFIG_HOME/zigame/permissions.json`, else `~/.config/zigame/permissions.json` | a click on **Always allow** on the chat's approval card, or the person's own Add, Remove and switch, and nothing else (`project/permissions.zig`, read by the approve bridge in `editor/agent_session.zig`): per project folder (and `""` for every project), each tool allowed or denied, when, a project tool's file digest, and the per-project switch that skips every prompt. Changed in Settings → Permissions, `zigame permissions <dir> add|deny|rm|reset|bypass`, `/allow_permission`, `/deny_permission`, `/remove_permission`, `/reset_permissions`, `/bypass_permissions` (`ops/permission_ops.zig`). `ZIGAME_PERMISSIONS=<file>` points the engine at another file; a test build never touches this one |
| `tripo.json` | `%APPDATA%\zigame\tripo.json` | `$XDG_CONFIG_HOME/zigame/tripo.json`, else `~/.config/zigame/tripo.json` | the person only: `zigame tripo key set|clear` (`tripo/key.zig`; `{"zigame_tripo": 1, "api_key": "…"}`, mode 0600 on POSIX). No tool reads or writes it, and its value is never printed; a test build reads no key but one its test names (`Session.tripo_host.key_file`) |
| `agents.json`, `agent-secrets.json` | `%APPDATA%\zigame\agents.json` | `$XDG_CONFIG_HOME/zigame/agents.json`, else `~/.config/zigame/agents.json` | the person only: Settings → Coding agents, the setup card's **I have my own set-up**, `zigame agent-setup <agent> add`, `change`, `remove` and `use` (`agent/accounts.zig`; mode 0600 for the secrets on POSIX). Also which account each project uses. `ZIGAME_AGENT_ACCOUNTS=<folder>` points zigame at others; a test build never touches these |

**Claude Code's settings** are the one file here that zigame writes for a program and takes away
again: `settings-<port>.json` in `%LOCALAPPDATA%\zigame\claude\`, elsewhere
`$XDG_STATE_HOME/zigame/claude/`, else `~/.local/state/zigame/claude/`
(`agent/claude_settings.zig`; `ZIGAME_CLAUDE_SETTINGS=<folder>` names another). It has the tools
Claude Code may use without asking and the address of the lanes' hooks, one file for each running
editor, removed when that editor closes. They are not on the command line, because npm's
`claude.cmd` starts nothing with one over 8,191 characters, and not in the project, because an
agent's tools write there.

**`recent.json`** is the list the welcome sheet shows (`editor/recent.zig`,
`editor/user_paths.zig`):

```json
{
  "version": 1,
  "projects": [
    { "path": "D:\\games\\MyGame", "name": "My Game", "opened_at": 1756900000 }
  ]
}
```

- `path` is the canonical project root (`Project.root`), `name` the manifest's name when it
  was last opened, `opened_at` Unix seconds UTC (0 = unknown).
- Most recently opened **first**, at most 50 (`recent.max_entries`); opening a project
  again moves it up instead of adding a row (paths compare case-insensitively on Windows).
- The welcome sheet also writes it when you remove an entry (✕, **Remove all**; the folder
  stays) and when **Locate…** points a moved project at its new folder.
- Written **whole**, and in turns: windows that open projects at the same moment are all in it.
- Unknown keys are ignored on read, so a newer engine's file still opens; a corrupt file,
  a wrong shape or an entry without a path all read as "nothing remembered".
- Recorded on **every** project open — from the welcome sheet, from `zigame editor <dir>`,
  or right after `Create` makes one — so nothing else has to remember to update it.

The welcome sheet's "Location" field defaults to `%USERPROFILE%\zigame` / `~/zigame`
(`user_paths.projectsDir`), created on demand when a project is created there.

## Assets

Files under `assets/`, referenced from a `MeshRenderer` by project-relative path. The
`assets/` prefix may be omitted (`cube.glb` = `assets/cube.glb`), back slashes are
accepted, `..` is rejected — and so are an absolute path, a drive (`C:`) and a NUL, anywhere
a file names a file (`asset_path.escapesProject`; a reader holding only a root joins through
`asset_path.joinUnder`, one holding a `Project` through `Project.resolve`, which also refuses
an absolute path under the root that climbs back out: `<root>/../x`). A glTF's own buffer and
image URIs have their own, stricter rule (docs/ASSETS.md → "External files"). Code: `src/assets/` — `asset_path.zig` (the conventions),
`gltf.zig` (the loader, core layer), `tilemap.zig` (the `Tilemap.map` text-format parser,
core layer), `texture.zig` + `cache.zig` (GPU, owned by `gpu/world_renderer.zig`),
`fixtures.zig` (the sample files the tests use; `tools/zig build fixtures -- <dir>` writes
them — a textured crate `cube.glb`, `checker.png`, `two_nodes.gltf`, `triangle.gltf` — for
trying a reference by hand).

**What is not a file.** A `MeshRenderer.mesh` may instead be a primitive, built by
`gpu/world_renderer.zig`: `cube` (1 m), `sphere` (radius 0.5), `plane` (10 m square),
`cylinder` and `cone` (radius 0.5, 1 m tall) and `torus` (radius 0.5, tube 0.15). A
`material` may instead be one of that file's presets — `ground`, `blue`, `orange`, `red`,
`green`, `yellow`, `white`, `black`, `metal`, `gold` — or a flat `#rrggbb`. A glTF mesh is
drawn through the renderer's asset cache (below).

**Bringing a file IN is `import_asset`** — `zigame asset <dir> add <file>`, the
`import_asset` tool, or a drop on the preview: it validates the bytes, copies them to
`assets/<kind>/` deduplicated by content hash, and can make the entity that shows them.
**docs/ASSETS.md is the reference**; the layout it adds under `assets/` is:

| Path | What |
| --- | --- |
| `assets/textures/`, `models/`, `sounds/`, `fonts/` | where an import copies each kind |
| `assets/<file>.import.json` | how that one file is read (colour space, filter, mipmaps, sheet slicing, model scale/up-axis/merge, audio loop points and normalisation) — written only when a default changes |
| `assets/<model>.glb.body.json` | a skinned model's physics body: its parts, joints and weights (docs/PHYSICS.md → "A body from a skeleton") |
| `assets/<model>.glb.poses.json` | its named poses, each played like a clip that stands still (docs/RENDERING.md → "Poses kept as a file") |
| `assets/<model>.glb.clips.json` | the clips it plays of other models, and what to correct about them (docs/RENDERING.md → "Clips from another model") |
| `assets/materials/<name>.json` | a `Material` component in a file, worn by naming it in `MeshRenderer.material` |

| Reference | Meaning |
| --- | --- |
| `mesh: "assets/x.glb"` / `"assets/x.gltf"` | draw every triangle primitive of the file, each placed by its node's world transform (the node hierarchy is flattened) and then by the entity's `Transform` |
| `mesh: "assets/x.glb#Name"` | only the primitives of the node named `Name` (a node without a name is matched by its mesh's name, else `node<i>`) |
| `material: ""` | glTF primitives keep the file's own material: base-colour factor, metallic/roughness factors and base-colour texture; primitives get the default grey |
| `material: "assets/x.png"` or `"assets/x.jpg"` | the picture is the base-colour texture (white albedo under it) for every drawn primitive; opaque, `TEXCOORD_0`, repeat + trilinear filtering |
| `material: "blue"` / `"#rrggbb"` | a preset or flat colour, overriding the file's materials |
| `material: "assets/materials/x.json"` | a **material file** — the `Material` component in a file, hot-reloaded; an inline `Material` component on the same entity wins (docs/ASSETS.md) |

**glTF subset** (`gltf.zig`): glTF 2.0 `.gltf` with data-URI (base64) or external
buffers/images (relative to the file, `%XX` decoded) and `.glb` (JSON + BIN chunks);
`TRIANGLES` primitives only (other modes are skipped with a warning); `POSITION`
(VEC3), `NORMAL` (flat normals are computed when absent, unwelding the mesh), two UV sets
(`TEXCOORD_n`, VEC2, float or normalized ubyte/ushort), indices as ubyte/ushort/uint or sequential;
interleaved buffer views (`byteStride`); nodes with `matrix` or TRS, `scene`/`scenes`
(no scenes: every parentless node; no nodes: every mesh at the origin);
a material's factors and its five maps (docs/ASSETS.md → "glTF materials") through
`textures[].source` → `images[]` (`uri` or
`bufferView`, PNG or JPEG — other formats leave the material untextured with a warning).
Sparse accessors (over a buffer view or over zeros, docs/ASSETS.md → "The engine reads"),
skins, morph targets and animations are read too. `KHR_texture_transform`,
`KHR_mesh_quantization`, `KHR_materials_unlit`, `KHR_materials_emissive_strength` and the
extensions of a surface's layers (clear coat, sheen, glass and the rest) and
`KHR_materials_variants` are read; a file that requires any other extension is refused by name, and one that only uses
it loads with a warning (docs/ASSETS.md → "glTF extensions"). Not supported: cameras and
texture samplers (ignored). Units are metres, +Y up,
right-handed, CCW front faces — the engine's conventions, so files import unchanged.

**Cache and hot reload:** `gpu/world_renderer.zig` owns an `assets.AssetCache` keyed by
the canonical path. A file is imported on first use (one log line: primitives,
triangles, textures) and a failed import is remembered and logged once, so a broken
reference costs nothing per frame. `Session.onAssetChanged` (the file watcher) calls
`Renderer.invalidateAsset(path)`, which drops that entry **and every mesh that loaded the
path as an external buffer or image**; the next frame re-imports. The preview and the
headless `zigame screenshot` / `zigame mcp` renderers each own a cache on their own
device; `setAssetRoot` names the project.

**Textures on the GPU** (`texture.zig`): `RGBA8UnormSrgb` (the file's bytes are sRGB, the sampler
returns linear), the **whole mip chain built on the CPU on load** (in linear light, so a
level is not a shade too dark; `mipmaps: false` in the sidecar turns it off for pixel art
and sheets), a repeat sampler per `Filter` (`linear`, trilinear across the chain, the
default every `MeshRenderer`/particle draw uses; `nearest`, for crisp pixel art —
`Sprite.filter` / `Tilemap.filter`, whose own default `auto` defers to the file's sidecar),
and a bind group for the forward pipeline's **group 1**
(`base_color_texture`, `base_color_sampler` in `pbr.wgsl`, albedo = factor × texture).
Untextured draws bind the pipeline's 1×1 white, so one pipeline serves both.

**The tilemap text format** (`Tilemap.map`, `tilemap.zig`): plain UTF-8 text, one map row
per line, **top row first**. Each line is comma-separated tile indices into the sheet
(0-based, row-major over `Tilemap.columns`), and `-1` marks an empty cell (nothing drawn).
Every non-blank line must hold the same number of values — a ragged file is a parse error,
not a best-effort guess; blank lines (leading, trailing, or in the middle) are skipped
entirely and never count as a row. Whitespace around a token and a trailing `\r` (CRLF) are
tolerated. A 4×4 checkerboard of two tile kinds:

```
0,1,0,1
1,0,1,0
0,1,0,1
1,0,1,0
```

Loaded and hot-reloaded through the same `AssetCache` a texture is (`AssetCache.tilemap`):
parsed on first use, remembered on failure (logged once), dropped and re-parsed when the
file changes on disk. See "Sprites and tilemaps" in docs/RENDERING.md for how a parsed grid
becomes drawn quads. A map may be up to **4096 × 4096** cells (`tilemap.max_dimension`,
a file of at most 128 MB); one bigger than 256 × 256 cells is drawn by streaming only the
chunks near the camera (docs/RENDERING.md → "Streaming big tile maps").

## Tripo jobs

A job made through Tripo on the person's own account (docs/ASSETS.md → "Tripo") is
plain files in its own folder, `art/tripo/<job>/` (`tripo/job.zig`). The name is lower-case
letters, digits, `-` and `_`, at most 48 long. The folder holds the views it sent when they
were cut from a sheet (`front.png`, `left.png`, `back.png`, `right.png`), the download
(`<job>.glb`, or `<job>.fbx` for a quad model), Tripo's picture of it
(`preview.webp`), what the clean-up in Blender made of it (`clean/<job>.glb` and
`<job>.blend`, once `tripo_clean` ran) and `job.json`:

```json
{
  "zigame_tripo_job": 1,
  "name": "crate",
  "preset": "prop",
  "endpoint": "/generation/image-to-model",
  "options": { "model": "v3.1-20260211", "quad": false, "face_limit": 10000, "texture": true,
               "pbr": true, "texture_quality": "standard", "auto_size": true },
  "inputs": [ { "view": "image", "path": "art/refs/crate.png", "bytes": 48213, "file_token": "file_…" } ],
  "sheet": "",
  "expected_credits": 60,
  "task_id": "…",
  "status": "downloaded",
  "failure": "",
  "credits_used": 60,
  "balance_before": 940,
  "submitted_at": "2026-11-12T10:04:05Z",
  "submitted_unix": 1794477845,
  "finished_at": "2026-11-12T10:05:40Z",
  "model": "art/tripo/crate/crate.glb",
  "preview": "art/tripo/crate/preview.webp",
  "cleaned": "art/tripo/crate/clean/crate.glb",
  "blend": "art/tripo/crate/crate.blend",
  "imported": "",
  "terms": "Tripo's terms for what it generates depend on the person's plan: …"
}
```

- `status` is Tripo's word for the task (`submitted`, `queued`, `running`, `success`,
  `failed`, `cancelled`, `banned`, `expired`), then zigame's: `downloaded`, `cleaned`
  (Blender made its GLB), `imported`. `failure` is the sentence that ended a job without a
  model.
- `credits_used` is Tripo's `credits_consumed` once the task is done; until then the job
  holds `expected_credits` against the budget, and a job that ended without a model holds
  nothing (Tripo releases the credits of a task that does not succeed).
- `model`, `preview`, `cleaned`, `blend` and `imported` are project-relative, and read like
  any project path: through `Project.resolve`, so a file naming a path outside the project
  is refused. A stranger's `job.json` is hostile: its `task_id` is checked before it goes
  into a URL.
- `tripo_import` takes `cleaned` when it is set, else `model`; an FBX `model` becomes a
  `.glb` on its way in.
- `terms` starts as a note; the person writes there what their Tripo plan allows, and
  `tripo_import` carries it into `credits.json` as the asset's attribution.

**`art/tripo/budget.json`** is the project's cap, `{"credits": 500}`; without one the cap
is 500 (`job.default_budget_credits`). Only the person writes it (`zigame tripo <dir>
budget <credits>`); no tool can.

## Hot reload

The engine watches the project while a `Session` is open (the editor, `zigame mcp`,
`zigame run`): `src/project/watcher.zig` is a portable **polling** watcher — a thread
rescans `scenes/`, `prefabs/`, `cues/`, `assets/`, `scripts/`, `src/`, `packages/`, `tools/`, `art/`,
`ui/`, `data/`, `timelines/`, `talks/` and `quests/`, and the project's own `project.json`,
`strings.json`, `strings.<tag>.json` and `subtitles.json` at the root
(`watcher.project_root_files`), every 50 ms (or ten times what a
scan costs, whichever is longer, so a big project's walk stays under a tenth of a core)
comparing each file's mtime and size, and the owner thread drains its changes in
`Session.pump` / `pumpBlocking`. A save reaches the live world in well under 100 ms
(docs/TESTING.md → "Targets": a median of 64 ms in a Debug build, 453 ms before the
settle rule below). Edit
`scenes/main.json` in any editor, or let a terminal agent rewrite it, and the live world
follows. The rules, each covered by a test in `watcher_tests.zig` / `ops_tests.zig`:

- **Debounce:** a change is applied only once the file's `(mtime, size)` has been the
  same in two consecutive scans, so a save in progress is not loaded half-written. The
  scan that sees a change brings the next one forward to `settle_ms` (20 ms) instead of
  a whole interval, so the file has to hold still that long — the debounce window — and
  the reload follows at most `interval + settle` after the save. Written again before the
  session looked, it is still one change, and reloads once; a deletion is confirmed on the second scan that misses the file,
  and a file that vanishes and comes back within an interval (rename-over saves) is one
  `modified`.
- **The open scene file** (`Session.scene_path`) modified or re-created on disk → reloaded
  into the live World; play is stopped first (the file is the truth, the play snapshot is
  dropped) and the log says `scene reloaded: scenes/main.json (N entities)` (the editor's
  status strip shows it for a few seconds). A file that fails to parse logs **one** error
  line, `scenes/main.json: error: <entity/component/field message>`, visible in the log
  drawer and the `logs` tool, and the previous world stays (nothing saves over the file
  meanwhile: "A file this zigame cannot read"). A deleted scene file is a
  warning; the world is kept. `Session.reloadScene()` does the same on demand, and brings
  back the other scenes that were loaded with it.
- **Another loaded scene's file** (a level loaded additively) → play is stopped and
  that scene alone is reloaded in place, keeping the live ids of the entities the file
  still has ("Several scenes at once").
- **Self-write suppression:** `save_scene` (and `checkpoint`, which saves first) and `undo`
  call `Watcher.expectWrite(path)` before writing and `Watcher.confirmWrite(path)` once the
  file is on disk. The first arms the watcher to swallow the next report; the second
  records the file's `(mtime, size)` so that exactly that state is swallowed however late
  the scan sees it (a `git revert` on a loaded machine used to outlive the arm and the
  scene reloaded twice), while a different signature — a real edit landing on top — is
  still reported. A write announced before the scan reported the last confirmed one keeps
  that signature beside its arm, so the late report of the first does not use up the arm
  of the second (`merge_lane` saves the scene, then git writes the merge: on Windows the
  merge came back as an edit and the reload lost what the person changed meanwhile). A write
  confirmed while a scan is under way is later than all that scan can report, so that report
  is dropped and the next scan judges the file (an agent dug fifteen times, each dig a save:
  the scene was loaded again and Play stopped). An arm that is never confirmed
  expires after 40 scans (two seconds), so a write that never happened cannot hide a later
  edit by the user. A batch the engine writes **and applies itself** (a merge) uses
  `Watcher.settleFiles(paths)` once it is on disk: each file is known as it is, and nothing
  queued or armed for it is left.
- **A prefab** (`prefabs/*.json`) modified on disk rebuilds every instance in the live world
  that uses it, directly or through a nested prefab, **in place**: its entities keep their
  ids (so the selection and every reference survive) and each instance keeps its overrides —
  the instances are measured against the text they were built from, then rebuilt over the
  new one (`Session.onPrefabChanged`, `prefab.reload`). Play is stopped first, as for a
  scene. A file that does not load logs one `prefabs/x.json: error: …` line and changes
  nothing; a deleted one leaves its instances as they are; a prefab nothing in the open scene
  uses is only logged. The engine's own writes (`make_prefab`, `apply_prefab`) are
  suppressed like `save_scene`'s.
- **`project.json`** (`ops/hot_reload_ops.zig`) is read whole and checked whole before
  anything is applied — the manifest, the theme, the input map, and a simulation and a mixer
  when those settings changed. A file refused anywhere is **one** line,
  `project.json:<line>: error: <what, quoting the line> (nothing was applied; the loaded
  settings stay)`, kept as `Session.hot_reload.lastProblem()`; never a half-applied manifest.
  Then only the top-level keys whose values differ from the text the session adopted last
  (`Project.manifest_text`, compared key by key as canonical JSON, so re-indenting changes
  nothing) are applied, each the way its op applies it:

  | key | a hand edit, stopped | while the game plays |
  | --- | --- | --- |
  | `theme` | every screen and the HUD restyle on the next frame (they read `Session.theme`) | the same |
  | `fonts` | each name whose file is new or changed is registered and drawn from the next frame (`fonts.refreshProject`); a font file that arrives later, or is saved again, is read then (`fonts.refreshFile`) | the same |
  | `input` | the live map is replaced — what `set_input_map` reads back | the next stepped frame reads it |
  | `physics`, `gravity`, `collision` | a new simulation replaces the preview's, as `set_physics_settings` | held, said in the log, applied at Stop or the next scene load |
  | `audio` | a new mixer with the file's buses, as `set_audio_settings` (session bus volumes start again from the file) | held, the same way |
  | `perf` | the live budget line moves, as `set_perf_settings` | the same |
  | `packages` | every package is checked against its pin again (one line per package that differs) | the same |
  | `window` | adopted; the window is the next run's, as `set_window_settings` | the same |
  | `net` | adopted; a live match keeps the rate it started with, the next match plays the new one | the same |
  | `seed` | adopted; scripts draw from it when the project is opened again (one log line) | the same |
  | `rendering`, `editor`, `name`, `version`, `author`, `icon`, `publish`, `default_scene` | adopted — every reader reads the live manifest | the same |

  The held keys are applied by `hot_reload_ops.applyHeld`, called at Stop and at every scene
  load. The engine's own writes (`Project.replaceManifest`, `setManifestKey`, `setFont`) keep
  `Project.manifest_text`, move `manifest_revision` and are announced to the watcher through
  `Project.write_hook` (→ `expectWrite`), so they never come back as a stranger's. ⚠ An op
  writes `project.json` only through those: a bare `writeFile` of it is read back like a hand
  edit and its keys are applied a second time. A write that does not adopt what it
  writes (a scene rename rewriting `default_scene`) and a `git revert` (undo, rollback) do come
  back, and that is how an undone `set_theme` restyles the game again. Every adoption, by any
  door, moves `Session.settingsRevision()`: `/settings`, `/input` and the game-theme sheet
  re-read every draft the person has not edited when it moves.
- **`strings.json`** replaces the table and every `@key` re-resolves at once, playing or not
  (docs/UI.md → "The strings table"); a file that is not a flat object is one
  `strings.json:<line>: error: …` line and the old lines stay; a deleted one empties the table.
  `set_string`'s own write is announced like the manifest's. Another language's file does the same
  for its lines, and a new one is one more language to choose.
- **`subtitles.json`** gives the sounds their new words from the next time each is played
  (docs/AUDIO.md → "Subtitles"); a file that does not load is one line of warning and the old words
  stay, a deleted one leaves the sounds without.
- **A screen** (`ui/<name>.json`): every shown screen loaded from it rebuilds and stays up, a
  screen that is not up reads it when next shown (docs/UI.md → "A screen file edited while it
  is up").
- **A time line, a conversation or a quest** (docs/STORY.md): what plays it goes on with the
  new file from the moment it is at; one that is not playing is read when it starts
  (`story_ops.onFileChanged`).
- **Packages and tools**: a file under `packages/<name>/` is routed by the folder it
  is in — `scripts/` reloads like a project script, `prefabs/` rebuilds its instances,
  `assets/` leaves the caches, a time line, a conversation or a quest is read again — and a
  script created or deleted there or under `scripts/`
  moves `Session.behaviours_revision`, which the drawer's Scripts group re-reads. A change
  under `tools/` is only logged: the project tools re-read their files by digest on the
  next list or call.
- **Assets and scripts:** other changed paths are logged; `assets/` changes reach
  `Session.onAssetChanged(path, kind)`, which drops the file from the renderer's asset
  cache (`Renderer.invalidateAsset` → `WorldRenderer.invalidateAsset`) so the next frame
  re-imports it — see "Assets". A deleted file simply stops drawing. The same call drops
  the collision geometry built from a model (`PhysicsWorld.invalidateAsset`) and every
  sound playing a clip (`AudioEngine.invalidateAsset`), so an import sidecar's `scale` or
  `normalize` edited on disk is felt and heard, not only seen (docs/ASSETS.md → "Import
  settings").
- **Headless hosts:** the watcher thread wakes the session's mailbox after a scan that
  queued changes, so `zigame mcp`'s `pumpBlocking` loop applies an edit without waiting for
  a request.
- **The git refs** (`Watcher.Options.git`, on in every `Session`): `HEAD`, the loose refs
  under `refs/` and `packed-refs` are one fingerprint per scan, read as files (no `git`
  process), and a moved fingerprint is one change at `.git` that bumps
  `Session.historyRevision()` — how a checkpoint made by another process reaches the
  checkpoint strip. The session's own history ops settle it (`Watcher.settleGit`) so they
  are not counted twice (docs/HISTORY.md → "What the editor polls").

- **Native code** (`src/**/*.zig`, "Native code"): the watcher scans `src/` too, but a
  change there **never builds**. It marks the loaded build stale — `check` warns
  `src/root.zig: warning: src/ changed since the loaded native build` — and the person's
  `/native`, `zigame native <dir>` or an approved `build_native` compiles and swaps it in
  (loading native code runs it outside the Lua sandbox).

The rest of the root (the agent files, `.mcp.json`, `prompts.json`, `CREDITS.md`) is not
watched; the `.zigame/` cache is never scanned. A single-threaded build (the browser game)
 has no watcher at all, and none of this runs there. Paths are reported project-relative with forward
slashes; `watcher.samePath` compares two such paths. Tests drive scans with
`Watcher.scanOnce()` (`ops/hot_reload_tests.zig` for the project's own
files, `editor/settings_follow_tests.zig` for the sheets that follow them).

## Native code

A project may add components and systems **in Zig**: `src/root.zig` is
compiled by the pinned Zig into a shared library, which every host loads, whose components
are registered **after the built-ins in the same registry** — so the inspector, the scene
file, `check`, `get_schema`, `spawn` / `set_component`, Lua (`entity.Wobble.amplitude`) and the
state digest take them with no case of their own — and whose systems run every fixed step
while playing. The engine's own example is `src/native/example/root.zig`:

```zig
const std = @import("std");
const zigame = @import("zigame"); // the SDK (src/native/sdk.zig), not the engine

pub const Wobble = struct {
    amplitude: f32 = 0.5,
    frequency: f32 = 1.0,
    axis: zigame.Vec = .{ 0, 1, 0, 0 },
    enabled: bool = true,
    // Runtime only: no descriptor, so never saved, never in the schema or the digest.
    elapsed: f32 = 0,
    origin: zigame.Vec = .{ 0, 0, 0, 0 },
    started: bool = false,

    pub const component = zigame.describe(@This(), .{
        .name = "Wobble",
        .category = "Motion",
        .description = "Bobs the entity along an axis while the scene plays.",
    }, &.{
        .{ .name = "amplitude", .display_name = "Amplitude", .field_type = .float, .min = 0, .max = 100, .tooltip = "Metres." },
        .{ .name = "frequency", .display_name = "Frequency", .field_type = .float, .min = 0, .max = 60, .tooltip = "Round trips per second." },
        .{ .name = "axis", .display_name = "Axis", .field_type = .vec3, .tooltip = "The direction it moves along." },
        .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off holds it where it is." },
    });
};

pub const components = .{Wobble};
pub const systems = .{zigame.system("wobble", wobble)};

fn wobble(ctx: *zigame.Context) void {
    for (ctx.query(Wobble)) |entity| {
        const state = ctx.get(entity, Wobble) orelse continue;
        const transform = ctx.get(entity, zigame.Transform) orelse continue;
        if (!state.started) {
            state.origin = transform.position;
            state.started = true;
        }
        state.elapsed += ctx.dt();
        const offset = @sin(state.elapsed * state.frequency * std.math.tau) * state.amplitude;
        transform.position = state.origin + state.axis * @as(zigame.Vec, @splat(offset));
    }
}
```

**The SDK** (`@import("zigame")`, written into `.zigame/native/zigame.zig` for every build):

| | |
| --- | --- |
| `describe(T, .{ .name, .category, .description }, &fields)` | a component: the storage conventions and the comptime checks of the engine's own `component_meta.describe` ("Adding a component") — `f32`/`f64`, 8–64-bit ints, `bool`, `zigame.Vec` for vectors and colours, `[N]u8` + a `u8` length for strings, `enum(u8)` with tags `0..n-1`, `zigame.Entity`. A descriptor naming a field that does not exist, or of the wrong type, is a compile error. Row tables are not in ABI 1 |
| `system("name", fn)` | a system: `fn (ctx: *zigame.Context) void` or `!void`, run in the order `systems` lists them |
| `ctx.query(T)` / `ctx.get(entity, T)` | the entities carrying one of this library's components (or `zigame.Transform`), and one entity's component to read and write in place, during this call: ask again next frame, since a write through a pointer that was kept is not heard and the picture stays as it was |
| `ctx.has(entity, "Name")` | whether it carries any component, built-in or native |
| `ctx.dt()`, `ctx.frame()`, `ctx.time()` | the fixed step (1/60 s), frames and seconds since Play |
| `ctx.emit("name", entity, number)` | a named event on the behaviour bus, as a script's `zigame.emit` (reaction rows answer it next frame) |
| `ctx.log(fmt, args)` | a line in the engine's log |

Keep state in components, not in globals: two sessions in one process (a replay, a second
open) share one loaded library, and a rebuild replaces its globals.

**How it is wired.** `ops/native_ops.zig` over `src/native/`: `Session.openWith` builds and
loads `src/root.zig` (`OpenOptions.native = .build`, the default) unless the host says
`.prebuilt`, as a packaged game's launcher does (load `game/.native/` or nothing). The
library's components are appended to the registry after the built-ins, and
`ComponentRegistry.truncate` drops them before a rebuild registers the new ones.
`tickSystems` runs the library's systems after the behaviours and before the scripts,
timed inside the `behaviours` lap. Tests find the compiler through `native_build.zig_exe`
(the Zig running the build), so the suite needs nothing installed.

**When it builds.** A host a person started builds `src/` when it has changed (and reuses
the build otherwise): the editor, `zigame run`, `check`, `schema`, `screenshot`, `mcp`. After
that, only a person's action builds: `/native` (or `/build_native`), `zigame native <dir>
[--force] [--json]`, or the agent's `build_native` tool, which asks every time
(`requires_user_interaction`). ⚠ An edit to `src/` alone marks the build stale and nothing
more: native code runs outside the Lua sandbox and outside the agent CLI's own
permissions, so a file the agent wrote must never build itself. The compiler is `ZIGAME_ZIG`, else `zig/` beside the `zigame` executable,
else the compiler that built this engine, else `zig` on `PATH` — each accepted only at the
engine's own Zig version; none found is an error naming the version and every place looked.
The one on `PATH` is found by absolute path (`util/program_path.zig`) and a bare name is never
run as is: the build's working directory is the project, where Windows looks for a bare name
first, so a `zig.cmd` in a cloned project ran on every native build.

**Not in a folder the person has not trusted.** The editor opens every folder untrusted and
asks its trust card first (docs/PRIVACY.md → "Trusting a project"): until the person chooses
**Trust this project**, `src/` is neither built nor loaded — and neither is a prebuilt
`.native/` library, which a host that builds loads as it is when there is no `src/root.zig`
(the packaged game's path; in a clone it is a stranger's machine code). `build_native` then
answers one error that says so; trusting builds the code and opens the start scene that
needed it (`Session.trustProject`, `ops/trust_ops.zig`). Every other host is a person's own
command in a folder they named, and builds as above.

**What it answers.** `zig build-lib -dynamic -O ReleaseSafe` runs at the project root, so an
error is `src/root.zig:18: error: use of undeclared identifier 'no_such_name'` in `check`,
in `build_native`'s answer and in the log. A failed build keeps the library that is loaded
(or loads the last good one), so the world plays on. `build_native` answers the components
with their fields, the systems, the diagnostics and any system failure.

**A rebuild keeps the world.** In a live session a new build replaces the loaded one: a
component whose struct did not change keeps every byte in its store (runtime state
included); a changed one is carried across field by field by name (a new field takes its
default, a removed one is dropped); one the new code no longer declares is removed from
the entities that had it, and the log says so. Entity ids, names, parents and every
built-in component are untouched. While playing, the play snapshot is carried the same way,
so Stop restores the scene in the new layout. **The scene FILE is not rewritten**: after
dropping a field or a component, save the scene (a checkpoint does), or the next load
refuses the file with the name of what it no longer knows — exactly as `check` says.

**Your component keeps its name.** A later zigame may have a built-in called as yours is: a `Team`, a `Room`.
Yours wins: the scenes, the saves, the scripts and the schema mean your own, as before, and
the built-in is out of reach in this project. `zigame check` says so in a line; to use both, rename yours in `src/` and
wherever it is written. Only the names zigame 1.0.0 had (`Transform`, `Health`, …) are taken: a component of
yours called like one of those is refused.

**A panic is not a crash.** The library is built with safety checks on and its panic
handler returns to the engine: a system that panics (an index out of bounds, an overflow,
`unreachable`, a null unwrapped, `@panic`) or returns an error stops the module — no native
system runs again until Stop or a rebuild — and `check` says `src/root.zig: error: native
system "wobble" failed on frame 18: index out of bounds: index 7, len 2`. The world keeps
what was written. Not caught: an access violation through a bad pointer, and a system that
never returns.

**Packaged games and the browser.** `zigame build` compiles `src/` for the bundle's platform
(baseline CPU; Zig cross-compiles) into `game/.native/zigame-native.dll` (`.so`, `.dylib`),
for a project the person trusts only (the CLI asks, or takes `--trust`; `/publish` reads the
session's answer; an untrusted one is refused in a sentence before anything is compiled),
and a packaged game loads that file and never looks for a compiler (docs/PACKAGING.md →
"Native code"). **The browser build links it**: `zigame build --web` (and `/publish`'s Web
target) compiles `src/` for wasm32-wasi with the pinned Zig and links it with the engine
archive `libzigame-web.a` into the page's `zigame.wasm`, for a project the person trusts;
the page runs its components and systems with the desktop's digests. A panic in a system
there stops the game (wasm has no guard to catch it). The archive is the one beside the
module (`zig build web`), or the one the engine's release ships and pins, downloaded once
(docs/WEB.md → "Native code").

## Checkpoints and undo

Git is the undo stack: every completed agent turn is one commit, and a human
undoes it with a revert. Code: `Session.opCheckpoint` / `Session.undoLastCheckpoint` in
`src/ops/checkpoint_ops.zig`; tests in `ops_tests.zig` run real `git` and skip when it is missing.

- **`checkpoint`** (MCP tool; the CLI's `scene spawn|set|rm` save as they go and do not
  commit) first writes the open scene back to its file — every loaded scene to its own
  file when several are loaded: `spawn`, `set_component`,
  `remove_component` and `destroy` only touch the live World, so the checkpoint is what
  makes a piece of work persist. The write goes through the same path as `save_scene`
  (`Watcher.expectWrite`, so the engine's own write is not reloaded). Then `git add -A` and
  `git commit -m "agent: <summary>"`. Returns the sha and the number of files in the commit,
  an empty sha when nothing changed; the log line reads `checkpoint <sha7>: N files (scene
  saved)`. **While the game plays, the scene is written as Stop will restore it** — the
  snapshot Play took, plus the agent's edits since — never the running frame; with several
  scenes loaded the scene files wait for the first checkpoint after Stop, and `save_scene`
  refuses (`PlayInProgress`).
- **Undo** (`zigame undo <dir>`, `Session.undoLastCheckpoint(allocator)` → `UndoResult{
  reverted_sha, subject, revert_sha, files_changed }`) reverts the commit at HEAD **only when
  its subject starts with `agent: ` or `edit: `** (`Session.checkpoint_prefix` /
  `Session.direct_edit_prefix`, which are `history.prefix`'s own constants); a human's own
  commit, the engine's first commit or an earlier revert is refused with `error.NotAnAgentCheckpoint`
  and nothing moves. The revert is `git revert --no-edit <sha>` — a new commit, so history
  stays linear and redo is a revert of the revert — after which the open scene is reloaded
  from disk (`reloadScene`; the live world follows, the watcher's report of the same write
  is suppressed) and the log says `undo: reverted agent: <summary> (<sha7>, N files)`. A
  revert git cannot apply (uncommitted edits to the same file) is aborted and reported as
  `GitFailed`, leaving the tree as it was. Undo is deliberately **not** an MCP tool: it is
  the human's action (the editor's checkpoint card).
- **`checkpoint` carries its kind.** `api.CheckpointRequest.kind` is `.agent_turn`
  (`agent: <summary>`) or `.direct_edit` (`edit: <summary>` — the editor's gizmo drags,
  inspector changes and drops). The history model reads the kind back off the subject, so
  those two strings are the only ones the engine writes.
- Both need `git` on `PATH`. With no commit identity (`user.name` / `user.email`) the
  engine's first commit and checkpoints commit as `zigame <zigame@localhost>`: git is asked
  once whether it has one, never tried and retried (a refused commit prints git's "Please
  tell me who you are"). Once a process has met a machine with none, later first commits
  skip the question.
- **The git is the project's own.** Every project git invocation goes through
  `util/git_process.zig`, which runs at the project root with `--git-dir=.git
  --work-tree=.` (overriding an inherited `GIT_DIR` / `GIT_WORK_TREE`) and runs only the
  `git` on `PATH`, by absolute path. ⚠ Never let git discover an ancestor repository: a
  test project created with `.git = false` can live inside this engine's `.zig-cache/`,
  and a discovering git would commit into the engine. A project with no repository of its
  own answers `GitFailed` and the repository above it does not move (`ops_tests.zig` → "a
  project without its own git repository cannot checkpoint an ancestor"); a linked
  worktree's `.git` file still works ("project git isolation preserves linked
  worktrees"). Tests must never change the engine's HEAD.
- **Everything else the commits are good for** — the checkpoint list, rollback with its
  confirmation plan, named versions, forks, compare and the kept-aside sets under
  `.zigame/aside/` — is **docs/HISTORY.md**: the model in `src/history/`, and the eighteen
  ops with their CLI commands (`zigame history|start-history|rollback|version|fork|aside`) and
  the eleven MCP tools in its "How it is wired" table. Undo, rollback and switch are the person's
  actions and have no MCP tool.

## The agent guide

`AGENTS.md` and `.claude/CLAUDE.md` teach the project's coding agent how this engine
works: the layout, the scene format, an **index of recipes** (one per feature), every
component by name and how to verify ("The project teaches the agent").
The guide is the entry and must go in one `Read`; the rest is in files it names, each read
when a step needs it. The components are described in **`.zigame/components/<category>.md`**,
one file per drawer category (`agent_files.component_paths`, `writeComponentsFile`); the
guide lists each category's file and its components and describes none. The MCP tools are
not listed: the server's tool list carries each with its description and schema.
**The guide's first instruction is to ask `how_to` before reading**: it answers a question in a
few lines and names the lines of the files that say more, so a guide is opened only there.
**A person's question about zigame itself is answered there too** ("can I sell my game", "photo to
3d", "where are the settings"), from one list of what zigame can do (`src/project/features.zig`)
and the facts beside it (`facts.zig`): what it is, where to click, what it needs, and whether this
computer has that (git, Blender, a Tripo key, a certificate; never the key). "What can it do" answers
with the areas and the best of each, "it does not work" with how to find out what is wrong, and what to
do when it is zigame itself. A test asks hundreds of questions in people's own words and wants
the right row among the first three answers (`src/knowhow/asked.zig`). `/help <words>` in the chat and
`zigame features <words>` in a terminal give a person the same answers without an agent
(`src/knowhow/help.zig`), and docs/FEATURES.md is the whole list as a page (`zigame docs features`
writes it; a test holds it to the list). **In the editor an answer comes with links** for the
agent's reply, `[Connect Tripo](zigame:show/tripo)`: a click shows the person the place, with the
control marked. Only the list's own names open anything (`features.show_link`, `Session.links_open`).
**A connection the person lacks is offered once** (Tripo, Blender, itch.io, a certificate): when it
would do the job better, in one sentence with what it costs, and the work goes on without it. The
answer is a line under "Decisions" in the project's `DESIGN.md`, `- Tripo: no` (or `offered`, or
`yes`; `src/project/offers.zig`). It is the person's to read and to change, it goes with the
project, and `how_to` repeats it beside whatever needs the connection, so a later session knows it.
The recipes themselves are files, **`.zigame/recipes/<key>.md`** — one per recipe, written
beside the guide (like `.zigame/SCRIPTING.md`). The guide names each file with its title and
one line on when to read it (`Recipe.when`) and tells the agent to read the one recipe a step
needs when it reaches that step, never all of them first. A recipe the guide has no room to
name (`Recipe.listed = false`) is found by `how_to` alone. Writing them takes away an older
project's single `.zigame/RECIPES.md` and any `<key>.md` in the folder that is no recipe of
this engine; anything else there is the person's and stays. Code: `src/project/agent_files.zig`
(the block, the stamp, the merge) and `src/project/agent_recipes.zig` (the recipes,
`writeIndex`, `writeRecipe`, `paths`/`pathFor`); `Project.writeAgentFilesReport` writes the
files.

**Written from the engine's own descriptions, never a second copy.** The same words a
person reads in the editor are the ones the agent reads, so never paste a description into
the guide: to change what it says, change the source:

| In the guide | Comes from |
| --- | --- |
| the component files, and the guide's list of them | every `ComponentMeta` — its category (the Add-component group, a file each), `description` and fields |
| a recipe's components | the registry's components of that category (`Behaviour`, `UI`, `Prefab`) |
| the reaction table (Behaviours) | the `reactions` row descriptor's dropdown values and tooltips, and what `target` and `value` hold per action from `components/reaction_columns.zig` — the functions the drawer's row editor re-exports (`editor/reactions_editor.zig`) |
| the publish targets | `publish_settings.Target`: its name, the `/publish` sheet's label, its itch.io channel |
| a recipe's doors, the tool table | each tool's first sentence from its own `api.tools` description (MCP `tools/list` carries the rest) and, for a door, its command line from `cli/args.zig`'s usage table; "(asks …)" for `requires_user_interaction` |

The recipes are **A first look in minutes, from a first idea** (a first idea in a fresh project becomes a
playable first version from the engine's own pieces — the template's entities, primitives
in preset colours, `make_sound`, `make_music`, no web, download or shell — played, looked
at, checked and checkpointed, shown in three lines, then ONE `ask_person` card offering the
full art and asset pass (recommended), more gameplay, or the person's own direction; every
call it shows is on the session's allowlist, so it raises no approval card,
`agent_recipes_tests` holds it to `agent/api.zig`. The template's pieces are retuned with
`set_component` and `remove_component`, and it names the tools that ask — `place`,
`set_environment`, `set_art_style`, `aim`, `destroy`, `rename`, `transform`, `make_prefab`
— to leave for later. Its first real run, 2026-12-05 on Linux, put the card up 4 min 8 s
after the sentence for $1.57, against the first hour's 25 min 55 s and $7.68; its 13
approval cards were those last four, which the recipe named only since),
**A real game, from a description**
(the full pass: the process every other recipe is a step of, which the person directs — it starts by asking them, with
`ask_person`, what the description left open and what changes the result (scope, the art
style, assets made or from a CC0 kit, sound, camera and controls), puts their answers under
"Decisions" in `DESIGN.md` with a design and an art direction, checks in after every pass,
and runs the passes **in the plan's order**: first the **Look** — the hero and ONE piece of
the world in the chosen style and from the chosen source, rendered (`blender_render`'s
turntable or three-quarter view, or a `screenshot`) and put to the person as "Is this the
look?" — and only after a yes the greybox (the approved pieces where they exist; a greybox
shown is labelled "layout only — the art comes in pass N"), then dress, light, score, feel
and the screens; no sound, screens or level before the look is approved (fox run 5,
2026-10-18, scored 24 sounds and showed a greybox of primitives before one model). Each
source and licence is in `CREDITS.md`, and the bar is a checklist ticked with evidence
before "done"; docs/GAME_QUALITY.md), **A finished game** (menus, levels, progress),
**Behaviours** (things that act with no script, and their reaction
rows), **Screens** (a `ui/<name>.json` file, the `Screens` list, a button's rows),
**Prefabs** (the instance entry, make/instantiate/override/apply), **Procedural worlds**,
**Crowds**, **Native code** (a hot loop moved from Lua to `src/root.zig` when `get_perf` names the
script; `build_native`; it also links into the browser build), **Publish** (plan, build, what
stays the person's), **Art** (a character from
Blender), **Sound and music**, **A stylized look**, **Netcode**, **A fighting game** (the scene,
a CPU opponent, life bars, a test of a move and of a K.O.; the rest is in the fighting files,
below), **A story** (a conversation with a question, the quest it starts and the film that
opens the gate; docs/STORY.md) and **Art style**. Each is a paragraph on what the feature is, its
components, its doors, one worked example in call order and how to verify it. The first
two, `first_look` and `real_game` in `agent_recipes.all`, are the ones the standing
instructions point at. A recipe
may name only real tools, commands, components and fields, so what is hand-written — the
paragraphs and the examples — is checked, and a tool rename, an argument change, a renamed
field or a template id change fails a test:

- `project/agent_recipes_tests.zig`: every tool a recipe names is in `api.tools` and none
  is in `forbidden_tool_names`; every example's arguments carry the tool schema's required
  keys, no key it does not list and only values its enums allow; every component in a
  `set_component` or `spawn`, and `set_environment`'s `environment` and `weather` fields, are applied
  through the registry (a renamed field fails);
  every file an example writes loads as a scene; every command line parses with
  `cli_args.parse`; `events` kinds and injected actions exist; the real-game recipe names
  its passes in order, every line of the bar with its evidence, only registered
  components, and a model-sizing sidecar the importer parses;
- `project/agent_guide_tests.zig` reads what a created project gets: the guide indexes
  every listed recipe by its name and when to read it, every file is there and starts with
  its title, with doors, example and verify; a write over an older project removes its
  `.zigame/RECIPES.md` and a retired recipe's file and keeps the person's own files; every backticked `snake_case` name is a tool, a
  field, an enum value, a trace kind or a manifest key (a renamed tool fails — so did the
  old guide's `set_play_state`); every `zigame <command>` parses; every JSON parses (the old
  guide printed `{{` from a `writeAll` of a format string);
- `mcp/agent_recipes_tool_tests.zig` RUNS each recipe through the real tool handlers on a
  fresh `empty` project, in the order printed: the first look's fox walks into a mushroom
  and the count goes to 1, the goal scores 10, the help screen lays out
  at 800x600 with no findings and its Close closes it, two crates share one prefab with
  one override, a guard is talked to and his gate opens in a film. A step that needs a GPU (`screenshot`) or a person's approval that a test
  must not give (`publish`) is printed and not run (`Step.runs`). A file from outside the
  project is named under `<download>` (`agent_recipes.download_placeholder`: the folder the
  agent saved a kit in), and the test fills it with a scratch folder of stand-ins — so the
  real-game recipe's imports run too, and it ends with the look applied, the hero and an
  island wearing the kit's models, an HDRI sunset sky with fog, a graded camera, a hit that
  flashes and sounds, music, and `check` clean. `agent_recipes_tests` holds that example to
  the pass order: the style, the hero, the one piece and a look at them before `ask_person`
  "Is this the look?", and no sound before it. The fighting recipe's files and calls give a
  project whose every move plays as its file says, whose play tests pass and where a fight
  ends in a K.O.

**The fighting files.** A fighter's moves file is a format of its own, and the
project has the folder **`.zigame/fighting/`** (`fighting/moves_format.zig`), which the recipe, the
`Fighter` component's description and `.zigame/SCRIPTING.md` ("Fighting": all of `zigame.fight`)
name:

- `moves.md`: every key of a `*.moves.json`, its type, default and meaning, and the commands
  (`236L`, `623H`, charge). The parser (`fighting/frame_data.zig`) can read a key only through
  `moves_format.value`, which does not compile for a key the list lacks, and
  `moves_format_tests.zig` holds each default to the parser's;
- `juniper.moves.json`: an invented fighter with a move of each kind;
- `cpu.lua`: a CPU opponent;
- `facing.lua`: a model's mirrored clips while it faces left.

The last three are to copy (`src/fighting/guide/`); the tests run them.

**The engine's docs.** The files above and the tools' descriptions cite the engine's docs as
`docs/<NAME>.md` (`.zigame/SCRIPTING.md` alone names `docs/PROJECT_FORMAT.md` 18 times). So every project has **`.zigame/docs/`**: the engine's docs its
agent needs to make a game, from bytes the executable carries (`project/engine_docs.zig` over
build.zig's `docsBundle`, the module the docs site renders, as `CoreDeps.docs_bundle`).

`engine_docs.shipped` names them.

The guide says so before its first section, in one line: a `docs/<NAME>.md` that a file here or a
tool cites is `.zigame/docs/<NAME>.md`, and nothing needs a search outside the folder. The
recipes cite `.zigame/docs/<NAME>.md` (or `.zigame/TESTING.md`) directly. Copies, rather than
a path into the install (a read outside the project, and a machine's path in a committed
guide) or a `docs` tool (a fourth door, and no answer when a CLI runs without the engine): the
agent reads and greps them with its own tools, offline, in a packaged editor on every desktop
(the executable carries them, as it carries the Lua reference), and never leaves the project.
`.zigame/` is git-ignored, so they never reach the project's history; ripgrep, which an agent
CLI's search runs, skips a git-ignored folder it is not pointed at, which is why the guide
names the path. They are
written with the guide, on every editor start and `zigame mcp`, and are not in its digest,
like `.zigame/SCRIPTING.md`: a doc's typo fix does not restamp a project's committed guide. A
`*.md` there that the engine no longer has is taken away; a person's other file stays. A
browser build carries none (a web game writes no project files, and its download stays
small). `project/engine_docs_tests.zig` starts from what the agent is handed — both guide
files, the recipes, the component and fighting files, the two references and every MCP tool's
description — follows every `docs/<NAME>.md` they and the docs they reach cite, and fails on
one the project does not hold, on a left-out doc's name anywhere in them, and on a relative
link to a file the project lacks.

**A block, not a file.** The guide is one block between two lines:

```
<!-- zigame:guide engine=1.0.0 digest=1f2e3d4c5b6a7980 | generated from this engine's own descriptions: … -->
# My Game — a zigame project
…
<!-- /zigame:guide -->
```

Anything a person writes above or below the markers is theirs: regenerating replaces the
block where it stands and keeps every other byte. A file from an engine before stamps
(whose `<!-- generated by zigame; edits are overwritten on open -->` line promised a
rewrite) is replaced whole; a file with no zigame block at all — a person's own
`AGENTS.md` — gets the block on top and keeps all of theirs below it; an opening line with
no closing one runs to the end of the file. Edits INSIDE the block are overwritten.

**The stamp, and `check`.** `descriptionsDigest` hashes the block rendered for a neutral
project (no name, no scene), every component file and the fighting files, so any change to what the engine would write — a
component's description, a tool's, a recipe, a sentence — changes it, and a project's name
or a port does not (no port reaches the guide). `zigame check` compares both guide files' stamps with the running engine
and warns ONCE (see "Validation"):

```
AGENTS.md:1: warning: the agent guide is older than this engine's descriptions: it was generated by engine 1.0.0 (digest 1f2e3d4c5b6a7980) and this engine is 0.1.0 (digest 5a1c…); .claude/CLAUDE.md is out of date too. Regenerate it with `zigame agent-files <dir>` or the `write_agent_files` tool (the editor and `zigame mcp` also rewrite it when they start); text outside the zigame:guide markers in AGENTS.md is kept
```

The guide goes stale when both files are committed and something brings an older one
back — a rollback, a fork switch, a checkout — or when the engine is upgraded and the
agent works from a terminal that never started the editor or `zigame mcp` (which rewrite
it on every start).

**The door** is one op, `session.ops().writeAgentFiles()` → `api.AgentFilesResult`
(`before`: `fresh`, `stale`, `legacy`, `no_block` or `missing`; `port`; `digest`;
`guide_bytes`; `kept_bytes`): the CLI's `zigame agent-files <dir> [--json]` and the MCP
tool `write_agent_files`. It writes both guide files, `.mcp.json` on the port it already
names (else 4141), `.zigame/SCRIPTING.md`, `.zigame/TESTING.md`, the component files in
`.zigame/components/`, the fighting files in `.zigame/fighting/`, the recipe files in
`.zigame/recipes/` (taking the old `.zigame/RECIPES.md` away) and the engine's docs in
`.zigame/docs/`, and makes no checkpoint (the
next one carries the files). A read-only project (a packaged game) answers
`NotSupported`; a guide file that exists but cannot be read, or is over 1 MiB, answers
`IoFailed` and nothing is written over it.

**The budget.** The guide is read on every turn and must go in one `Read`, so its size is
pinned: 17.1 KiB for the file (`agent_guide_tests.guide_budget_bytes`, about 6,050 tokens) and
12 KiB for each component file and fighting file (`topic_budget_bytes`; 8 until the weather joined the
rendering file). It was 60 KiB until 2026-12-05, when
the first hour's agent could not read the 47.9 KB guide at all — Claude Code's Read refused
it, "File content (16633 tokens) exceeds maximum allowed tokens (10000)" (F10) — so the
components moved to their category files, the tool names went (the server lists them) and
the entry was trimmed to about 15 KB. Before that, on 2026-09-26 it was about 58 KB with 14 KB
of recipes inside it; the tool table then became names only (60.5 KB to 50 KB),
and when the showcase phases' four streams brought eight recipes to ~24 KB (61.9 KB, over),
the recipes moved out to `.zigame/RECIPES.md` — the guide keeps a line per
recipe. That file had its own budget, 40 KiB for all and 5 KiB for each
(`agent_recipes_tests`): an agent was to read it when it built a feature, not every turn.
On 2026-10-10 the real-game recipe made ten (4.9 KB of 5; 30.9 KB of 40 in all). On
2026-10-18 fox run 5's agent read that file whole (40.9 KB, in three chunks) before its first
question, so each recipe became a file of its own and the total was retired: a recipe file has
its own budget (`Recipe.budget`: 5 KiB unless its entry says more, never past the 8 KiB one
read may cost, `agent_recipes_tests.recipe_budget_ceiling_bytes`). That day the real-game
recipe was 6.6 KB of its 7 KiB, Behaviours 5.2 of 6 (the generated reaction table), the
thirteen 44.5 KB in all — of which a step reads one.

**The standing instructions** (`.zigame/agent-system.md`, written by
`editor/agent_session.renderSystemPrompt` at every spawn and appended to the CLI's system
prompt) ride every turn too, so they are pinned at 3 KiB (`agent_session_tests`; 2.4 KB on
2026-10-10, 3.0 KB on 2026-10-18, 3.0 KB on 2026-12-05, about 2,980 bytes for a seven-letter name). Besides the mechanics (the tools, `screenshot` after a
visual change, `check` before done, `checkpoint`) they carry two short forms. **A first
idea**: build a playable first version at once from the engine's own pieces,
without asking unless the idea is too vague to start, following the first-look recipe by
its title and file; play it, look, `check`, `checkpoint`, show it in three lines; then ONE
`ask_person` card — the full art and asset pass, more gameplay, or their own direction
(the first hour's first turn, which began with two cards of questions, showed its first
look after 25 min 55 s and about 40 approval cards). Every tool that section names raises
no approval card (`agent_session_tests`). **The full pass**, chosen on that card or asked
for as a level or a big change: ask first, plan a design and an art
direction in `DESIGN.md` (kept current, re-read after a compaction), use real assets (CC0 kits, or models and sounds of its own) with
each source in `CREDITS.md`, build the look first (the hero and one piece of the world,
shown with `blender_render` or a `screenshot` and agreed with "Is this the look?" before any
layout), then the passes in the plan's order, each ending playable (a greybox shown says
"layout only — the art comes in pass N"; no sound or screens before the look is approved),
judge every frame against the bar, playtest — and point at the real-game recipe by its own
title and file (`.zigame/recipes/real_game.md`; a renamed recipe is a compile error there),
then at only the one recipe a step needs.
Every tool they name is checked against `api.tools`. An agent CLI started in the project by
hand (or beside `zigame mcp`) never reads them, so the guide's recipe index opens with the
same two pointers: "A first idea for a game? Start with **first_look**" and "The full art pass, a
level or a big change? Start with **real_game**" (`agent_guide_tests`).

## What a version promises

zigame follows semantic versioning over its **public surface**: what a project, a script, a
command line or an agent can name. Inside a major version a newer zigame only adds to it, so
what worked keeps working:

- nothing is removed or renamed: a component, a field, a tool or its argument, a command, a
  flag, a Lua function, a `project.json` key, a function a custom shader calls;
- a default stays what it was, since a file may never have written the field;
- a type, a word or a range may be widened and never narrowed, and an argument that was
  optional is never required.

**What each release had is a file**, `src/surface/<version>.txt`: one line for each name, with
its type, range, words and default, written from that release's own code and never changed
afterwards. `zig build test` compares this engine with every release of its major version and
fails on a line that is gone or narrower, naming it (`src/surface/compare.zig` has the rules).
A thing gets a better name by saying the old one beside it ("When a name changes"); a function of
the engine's shaders stays, as it was, beside the better one. What a shader could name in 1.0.0 is
a file of its own, `1.0.0-shaders.txt`: a later zigame wrote it from that release's shaders.
A pre-release (`1.1.0-rc.1`) promises nothing, so it has no file and no museum games: `surface
-- release` refuses it, and the release it leads to freezes what that release ships.

```
tools/zig build surface               # what changed since each release: adds, and breaks (exit 1)
tools/zig build surface -- print      # this engine's whole surface
tools/zig build surface -- release    # write src/surface/<version>.txt, in the release's commit
```

The surface is names. What a file means is its format's number ("Every file's number"), and what
zigame does with a finished game is a behaviour the project keeps ("Behaviour").

Not covered: titles, descriptions and the editor's look, the Zig API a native game imports
(its ABI number is), and a flag `zigame --help` does not show.

## Validation (`zigame check`)

`project.validateProject(allocator, project, registry)` returns `api.Diagnostic`s
(severity, message, project-relative `path`, `line` for JSON syntax errors):

- manifest: empty name, empty/mismatched engine version, `default_scene` not a `.json`,
  not under `scenes/`, or missing;
- every `scenes/*.json` (sorted): must parse (line + column reported) and load against the
  registry (the loader's message, naming the entity id, component and field);
- references: a `MeshRenderer.mesh` must be a primitive or a `.glb`/`.gltf` under `assets/`
  that exists **and parses** (the loader's message is reported with the path, e.g.
  `mesh "assets/broken.glb": GLB header truncated (assets/broken.glb)`), and with `#Node`
  the file must contain a node of that name; a `variant` the file does not offer is a warning
  that names the ones it does; a `MeshRenderer.material` naming a file must
  be a `.png` under `assets/` that decodes; a `Script.path` must exist; warnings for an
  empty mesh, a mesh file with no triangle primitives, a `MeshRenderer` without a
  `Transform`, and a scene without a `Camera`;
- the **input map**: an action with no name, one named after a stick or trigger
  axis (they share the snapshot's axis table), a `dead_zone` outside 0 … just
  under 1, a `scale` of 0 or not a number, and every binding checked against the
  vocabulary the hosts report — a key name that is empty, a gamepad button, a
  mouse button or an axis this engine does not have. Warnings for an action with
  nothing bound to it and for an axis action with no stick or trigger, which a
  gamepad could never drive;
- a `save_game` / `load_game` reaction row whose slot is not a slot name;
- **cues** ("Cues"): a `cues/*.cue.json` that does not read (the key and why), names an effect or a
  sound that is not in the project, or plays nothing at all (a warning), and a `cue` reaction row
  whose cue, sound or prefab does not exist;
- what an older zigame wrote and this one still reads: a file of an older format, and every old
  name of a component, a field, a word, a key, a tool, a command or a script function, each with
  its line and today's name; `zigame upgrade` rewrites them ("When a name changes");
- the `behaviour` block: a name this zigame has no change for, or a version that is none
  ("Behaviour");
- **prefabs**: every scene loads with its instances expanded, so an instance naming a prefab
  that does not exist, a prefab that contains itself, or an override of an unknown component
  or field is an error AT THE INSTANCE'S LINE (`scenes/level.json:5: error: entity 4: prefab
  prefabs/nope.json does not exist`), and an override or id for an entity the prefab no longer
  has is a warning there; every `prefabs/*.json` must parse and load (nested prefabs
  included) with exactly one root, whether or not a scene uses it yet.
- scenes: a `SceneLoader` whose scene does not exist (a warning when it names none,
  an error when a `swap` names its own scene), a `SubScenes` row that names no scene, this
  scene itself, or a file that is not there, and a `load_scene` row whose value is not
  `replace`, `additive`, `unload` or `swap`. A scene loaded UNDER another (a `SubScenes`
  row, an additive or swap loader or row) is a level and uses that scene's camera, so it
  gets no "scene has no Camera" warning.
- a **networked game** (state sync): a warning for a field that changes and is not sent, a rule that
  runs on a client, a script that trusts a client's number (docs/NETWORKING.md → "What `zigame check`
  says");
- **packages** ("Packages"): an error for a package whose files do not match the
  hash `project.json` pins (edited by hand), whose folder is missing, or whose
  `package.json` is missing, malformed or names another package, and for an entry of
  `packages` the engine cannot read; a warning for a folder under `packages/` no entry names.
- the **agent guide**: ONE warning when `AGENTS.md` or
  `.claude/CLAUDE.md` is older than this engine's descriptions — a stamp naming another
  engine or digest, a guide from before stamps, or a file with no zigame block — at the
  stamp's line, naming the other file when it is stale too and the fix
  (`zigame agent-files <dir>` or `write_agent_files`). Silent when both are current or absent
  ("The agent guide").

Free the result with `project.freeDiagnostics`.

**A `project.json` that does not parse cannot be checked — so it is placed.** Nothing opens a
project whose manifest the typed parser refuses (a gravity of `"down"`, a missing comma, a
window width of 0), and `validateProject` never runs. `manifest.diagnose` answers why instead:
the scanner's line and column for a JSON syntax or type error, the top-level key's line for a
value a settings model refuses, the offending line quoted. `zigame check` and every command
that cannot open the project print it in the diagnostic shape an agent already reads:

```
project.json:5:14: error: a value is not the kind its key takes (a number, a string, a list or an object): `"gravity": "down"` (UnexpectedToken)
zigame: ./project.json is not a valid manifest; fix the line above (the project cannot open until it parses)
```

(Found by the end-to-end test, step 8: the old answer was only "invalid project.json
(UnexpectedToken)".)

## API map (core layer, no C deps)

| Need | Call |
| --- | --- |
| Open / create a project | `Project.open(allocator, dir)`, `Project.create(allocator, dir, template, name)` (`createWithOptions` to skip git / set the MCP port) |
| Paths | `project.resolve(allocator, "scenes/main.json")` → absolute, rejects `..`; `project.defaultScenePath()`; `project.readFile` / `writeFile` / `exists` |
| Agent files | `project.writeAgentFiles(mcp_port)`, `writeAgentFilesReport(mcp_port)` (what the guide was, its digest, the person's bytes kept), `agentFilesPort()`; pure: `agent_files.renderGuide`, `mergeGuide`, `locate`/`inspect`, `descriptionsDigest`, `writeStaleWarning`, `agent_recipes.all`; the op `session.ops().writeAgentFiles()` |
| Scene ⇄ world | `serialization.loadScene(allocator, &world, &registry, path)`, `saveScene(...)`, `worldToJson`, `worldFromJson` (replace contents; the world is untouched on error), `*Diag` variants fill a `serialization.Diag` with the message + entity/component/field |
| Prefabs | `prefab.Library.init(allocator, &registry, reader)` (the texts and parsed prefabs); `prefab.loadText` / `loadDocument(&library, &world, …)` expand instances, `prefab.writeDocument` collapses them; `instantiate`, `makePrefab`/`finishMake`, `applyPrefab`/`finishApply`, `revert`, `reload`, `describe` (an entity's overrides), `instanceRoot`, `detachCopies`, `shallowDocument` |
| Hierarchy and sibling order | `world.setParent(child, parent)` (appends), `world.setParentAt(child, parent_or_null, index)` (a position; with the same parent a reorder), `clearParent`, `getChildren` (in order), `appendRoots(allocator, &list)` (in order), `rootOrder()` (empty = by id), `siblingIndex(entity)`, `setChildOrder` / `setRootOrder` (the loader's doors for `"children"` / `"roots"`) |
| One component ⇄ JSON | `serialization.componentToJson(allocator, meta, ptr)`, `entityComponentsToJson(...)`, `applyComponentJson(meta, ptr, value)` (partial update, validated before written), `applyComponentJsonText` |
| Runtime component access | `world.ensureComponentByMeta(entity, meta)` (adds with defaults), `getComponentByMeta[Mut]`, `removeComponentByMeta`, `hasComponentByMeta`, `componentsOf(entity)` (type ids → `registry.getMeta`), `entityIterator()`, `createEntityWithId`, `clear` |
| Field access | `ecs.field_access.readFloat/writeFloat/readLanes/writeString/writeEnumName/...` through a `FieldDescriptor` |
| Schema | `schema.componentSchema`, `schema.sceneSchema`, `schema.exportAll`, `project.exportSchema(&registry)` |
| Behaviour | `spinner.tick(&world, dt)` |
| Native code | `native.Native.create(allocator, io, root, .build)` → `start(&registry)`, `tick(.{ .world, .registry, .frame, .dt, .time })`, `rebuild(&world, &registry, force)`, `diagnose(allocator)`, `destroy()`; `installLinked(world, &registry, native.sdk.moduleEntry(Project))` for a module compiled into the binary; `native.compiler.find` / `sourceHash` / `build`; the op `session.ops().buildNative(allocator, .{ .force = false })` (`Session.freeNativeBuildResult`) |
| Input map | `action_map.fromManifestJson(allocator, project_json)` → `ActionMap`; `map.apply(&snapshot)` once per stepped frame; `map.down(&snapshot, "jump")`, `map.value(&snapshot, "Horizontal")`; `action_map.builtin()` for the defaults |
| Saved games | `save.write(allocator, &world, &registry, header)` → JSON, `save.read(allocator, &world, &registry, text)` → `Applied`, `save.summarize`, `save.slotIsValid`; `save.paths.saveDir(allocator, project_name)` for a packaged game's slot folder |
| Play a sound (ops layer) | `session.ops().playSound(.{ .clip = "assets/coin.wav", .volume = 1, .pitch = 1, .bus = "sfx", .position = null })` — one fire-and-forget shot; `NotSupported` without an engine, `NotFound` for a missing clip, `InvalidField` for a bad bus or number (docs/AUDIO.md) |
| Checkpoint / undo (ops layer) | `session.ops().checkpoint(allocator, .{ .summary = "…" })` → `CheckpointResult{ commit, files_changed }`; `session.undoLastCheckpoint(allocator)` → `UndoResult` (`Session.freeUndoResult`) |
| Assets (CPU) | `assets.gltf.parse(allocator, bytes, resolver, &diag)` / `loadFile(allocator, path, &diag)` → `Model` (`primitives`, `materials`, `images`, `dependencies`; `deinit`), `encodeGlb`; `assets.asset_path.parseRef / normalize / kindOf / isAssetRef`; `assets.fixtures.cubeGlb / twoNodeGltf / triangleGltf / checkerPng` |

File I/O in the core layer goes through the one blocking `std.Io` in
`src/util/blocking_io.zig` (single-threaded; call from the World's owner thread). Its
`Threaded` instance carries `std.heap.page_allocator` because this Zig master's Windows
process-spawn path allocates from the `Io`'s allocator and `init_single_threaded` ships a
failing one.

## Adding a component

See the `ecs-component` skill: a struct, `fields` descriptors, `meta =
component_meta.describe(T, .{...}, &fields)` (or `describeWithRows` when it carries a
row table), registration in `registerBuiltins()`, and a case in
`serialization_tests.zig`'s `populate()`. Serialization, validation and the schema are
generic and need no changes. **A new field on a component that has shipped** sets
`.omit_default = true`, so old scenes stay byte-identical ("Fields at their defaults"). A PROJECT adds its own components the same way, in its
`src/root.zig`, with the SDK's `zigame.describe` ("Native code").

**Every component and every field carries a description.** They are the drawer's
tooltips, the Add-component palette's words, the JSON Schema's `description` and the
generated table above, from one source; `components/docs_tests.zig` fails when one is
missing or when the table has drifted (`zigame docs components --out docs/PROJECT_FORMAT.md`
writes it back).
