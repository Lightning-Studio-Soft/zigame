# src/: layering, the ops layer and the rules that bite

## Module layering and the Game interface

`engine.zig` is the public API games import as `zigame`. Pick the smallest layer you need:
`core.zig` (ECS, math, components, serialization, schema, project; zero C deps; what
`zig build test` compiles), `scene_mod.zig` (adds Camera/Light/Mesh), `engine.zig`
(everything). A game is a struct with `init`, `update`, optional `render` and `deinit`, hosted
by `zigame.game.run(Game)` (`game/game.zig`; docs/ARCHITECTURE.md → "The Game interface").

The **Component Registry** is the spine: the inspector, scene serialization, the JSON Schema,
the MCP tools and the Lua bindings all read the same `FieldDescriptor` metadata, so no
component has its own serialize code. A built-in component is a file in `src/components/`
with `fields` + `meta = component_meta.describe(…)`, registered in `registerBuiltins()` (the
`/ecs-component` skill scaffolds one;
docs/ARCHITECTURE.md → "The ECS and the Component Registry"). Core-layer file I/O goes
through the one blocking `std.Io` in `src/util/blocking_io.zig`.


## The ops layer: see src/ops/CLAUDE.md

## Rules that bite anywhere

Each one cost a bug; the doc in brackets has the story and the detail.

- A test that filters widgets or lint findings by a pane's or the drawer's file asks the owner helper, never a file
  name: `chat_pane.ownsSourceFile`, `preview_pane.ownsSourceFile`, `inspect_drawer.isOwnSource` (or `.source_files`); a new
  split file joins that type's `source_files` [docs/TESTING.md].
- ⚠ **Never spawn a bare program name.** On Windows `std.process.spawn` looks for a relative
  `argv[0]` in the child's working directory before `PATH` (a `git.cmd` in a cloned project
  ran on open). Resolve it with `util/program_path.zig` (`find`), and give a child that may be
  a `cmd.exe` script `program_path.childEnviron`. A private
  `std.Io.Threaded` that spawns calls `blocking_io.inheritProcessEnviron` first, or a POSIX
  child gets no environment at all, and is given its `deinit`, or it keeps the null device open
  (`util/blocking_io_tests.zig` scans for both).
- ⚠ **A program is started through `util/child_run.zig`, never `std.process.run` or `spawn`.** `run`
  (which the closing editor ends), `runUnheld` (which it waits for), `spawn` and `start` do it one at a
  time: on Windows two started at the same moment hold each other's output open, so the end of one is
  seen only when the other ends too. Their time limit is for the whole run, where the standard library's
  starts anew at every read. And theirs waits for ever on Windows for a program that says more than its
  limit, and elsewhere keeps its pipes open when the program does not start (`child_run_tests.zig` scans
  src/ for both).
- ⚠ **Every project git call goes through `util/git_process.zig`** (`--git-dir=.git
  --work-tree=.` at the project root): never let Git discover an ancestor repository — a test
  project can live inside this engine's `.zig-cache/` — and tests never change engine HEAD
  [docs/PROJECT_FORMAT.md → "Checkpoints and undo"].
- ⚠ **Trust before running a project's code.** Any new path that runs a project's own code —
  a build, a library load, a tools file, a CLI setting — checks `Session.trusted` (or the
  spawn's `project_settings`) [docs/PRIVACY.md → "Trusting a project"].
- ⚠ **Tests never touch the machine they run on.** No test reads or writes the per-user files in
  `%APPDATA%\zigame` (`trusted.json`, `permissions.json`, `signing.json`): hand it a sandbox
  file or config (`filePath` is null in a test build). No test downloads (fake fetchers, a
  fake broth, a local bare repository for packages), shows a real message box
  (`launcher.Recorder`), reveals on the desktop (`publish_sheet.Recorder`), opens the sound
  device, or runs a real signtool, and a test that kills a child process sends SIGKILL, never SIGABRT or
  SIGSEGV (macOS shows "quit unexpectedly" on the person's screen) [docs/PACKAGING.md, docs/PRIVACY.md].
- ⚠ **Nothing goes to the network by default.** A new network path joins PRIVACY.md's table
  with who starts it; a fetch the agent can start asks the person first [docs/PRIVACY.md].
- ⚠ **A stranger's file is hostile.** A length a file supplies is checked against what is
  left (`util/span.zig`'s `fits`), never as `offset + length > total` — that sum wraps at
  wasm32's 32-bit `usize` [docs/WEB.md]. A path a file names goes through `Project.resolve`,
  `asset_path.normalize` + `escapesProject` or `asset_path.joinUnder` (a glTF URI through
  `gltf.externalPath`, once), never a bare `std.fs.path.join(root, field)`
  [docs/ASSETS.md → "External files: the model's own folder, and nothing else"]. A new reader
  of project files gets a fuzz target [docs/TESTING.md → "Fuzzing"].
- ⚠ **A suggested command has a project's text as one word.** An agent runs what a message, a check or a
  card tells it to. A name, a path or a version out of a project's files is printed with `{f}` and
  `shell_word.ofProject(text, "<name>")`, and what the person gave zigame with `shell_word.of`
  (`util/shell_word_tests.zig` scans for a bare one).
- ⚠ **A scene file is read and written through the prefab passes** (`scene/prefab.zig`
  expands every instance on read and collapses it on write; `scene_ops.readScene` /
  `saveLoaded`), never `serialization` directly, or an instance neither expands nor collapses
  [docs/PROJECT_FORMAT.md → "Prefabs", "Several scenes at once"].
- ⚠ **`project.json` is written through `Project.replaceManifest` / `setManifestKey` /
  `setFont`**, never a bare `writeFile`, which the watcher reads back as a hand edit and
  applies twice [docs/PROJECT_FORMAT.md → "Hot reload"].
- ⚠ **Determinism is the product.** Hosts call `Session.advance` once per frame, never
  `tick(dt * scale)`. A field that only changes what is drawn sets `.presentation = true` so
  the digest skips it. The player's progress is never world state (a path that plays a game
  for a TEST plays from a scratch copy). A job-system partition writes only its own output
  and the caller folds in index order. A pinned golden digest (fighting, crowds, procgen,
  sound design) that moves is re-pinned in the same commit and checked with `web-test`
  [docs/TESTING.md, docs/SCALE.md, docs/PROJECT_FORMAT.md → "Levels and progression"].
- ⚠ **The renderer keeps no project state.** Project defaults, the `Environment` and the
  follow camera's fade are read from the world or passed in every frame: a renderer can
  screenshot another Session [docs/RENDERING.md].
- ⚠ **Smooth motion is draw-only.** Never keep a presentation past the one render, never turn
  `present_smoothly` on in a headless host, never let the simulation read it; a system that
  teleports inside the tick moves past the snap rule or calls `Motion.reset`
  [docs/RENDERING.md → "Smooth motion"].
- ⚠ **GPU.** Submit every encoder through `gpu/submit.submitEncoder` (it releases the encoder
  and its command buffer, and drops them after a GPU error or a lost device;
  `submit_scan_tests.zig` fails on any other `wgpuQueueSubmit`); never assume a surface's
  format — build every pipeline of the frame for `Presenter.renderFormat()`, never
  `surface_config.format` [docs/RENDERING.md → "GPU errors", "The swapchain"].
- ⚠ **The browser build compiles the Session.** A thread or process spawn reachable from the
  Session fails `test:all`'s wasm32 compile and nowhere else; the core tier stays
  browser-clean (`web-check`) [docs/WEB.md].
- ⚠ **Windows processes.** A process the editor spawns passes `create_no_window`; a packaged
  launcher is a GUI program and tells a start-up failure through `package/launcher.zig`'s
  `Teller`, never by printing [docs/PACKAGING.md → "The launcher is a GUI program"]. A shipped
  game's updater verifies or does nothing [docs/PACKAGING.md → "Security"].
- ⚠ **The pinned std on Windows.** A deadline is an `Io` cancellation, never a socket closed
  under a reader (a read's `STATUS_CANCELLED` is `unreachable` there); its AFD bind lets a
  second process listen on a taken port, so a server asks `mcp/port_owner.zig` first;
 a file that may be a running
  executable is renamed through `package/rename_running.zig`, never `Dir.rename`
  [docs/PACKAGING.md → "Renaming a running executable"]. The Session's `Io` is single-caller:
  a worker gets its own.
- ⚠ **A file copy goes through `util/copy_file.zig`**, never the pinned std's `Dir.copyFile`:
  its sendfile path keeps a failed write's error where `copyFile` does not look, so a copy onto
  a full disk panics ("attempt to use null value") instead of failing (`copy_file_tests.zig`
  scans src/ for it).
- ⚠ **A walk through a folder ends with `util/folder_walk.zig`'s `end`**, never its own `deinit`: the
  pinned std's leaves every folder open that the walk was still in when it stopped, at the file it
  looked for or at an error (`folder_walk_tests.zig` scans src/ for it).
- ⚠ **A file that takes another's place is made with `util/staged_file.zig`'s `create`**, never the
  pinned std's `Dir.createFileAtomic`, which leaves the folder open when no file can be made in it
  (`staged_file_tests.zig` scans src/ for it).
- ⚠ **A lock file, or any file that several zigames make, comes from `util/shared_file.zig`'s
  `create`**, never `Dir.createFile` with `truncate` off: on a Mac making a file that another one is
  just making can answer `FileNotFound`, and then one of them has no lock (`shared_file_tests.zig`
  scans src/ for it).
- ⚠ **A vector narrowed to unsigned lanes starts from unsigned lanes.** The pinned Zig's LLVM
  backend (Windows, macOS, the fuzz tests) makes a Debug `@intCast` from signed lanes a
  `trunc nsw`, which x86 packs with signed saturation: a PNG mean of 150 read 127. Linux's own
  backend hides it (`image/png.zig`'s average filter).
- ⚠ **The World's revision.** A new `World` method joins a table in
  `ecs/world_revision_tests.zig`; never write straight into `world.names`/`parents`/
  `children`. A new built-in component registers after every existing one: a scene file's
  component order is registration order
  [docs/ARCHITECTURE.md → "The ECS and the Component Registry"].
- ⚠ **An answer to the agent is short by default.** The agent re-reads every answer on every
  later call, so a tool whose result is a list or a log answers a summary under 4,000 characters,
  and gives the whole of it on request (`detail`, a filter or offset, `since`). A new tool like
  that follows `src/mcp/answer_budget.zig` and joins `mcp/lean_answers_tests.zig`.
- The editor's UI rules (measured layout, keyboard reach, type scale) are in src/editor/CLAUDE.md.

## Where to read: subsystem, doc, source

| Subsystem | Read | Source |
| --- | --- | --- |
| What a finished game must be; judging one | docs/GAME_QUALITY.md | — |
| Layout of the tree, module layering, threading, the tick order, the ECS and the registry, the toolchain | docs/ARCHITECTURE.md → "Layout today", "The tick order", "The ECS and the Component Registry", "Toolchain and dependencies" | `src/core.zig`, `src/engine.zig`, `src/ecs/`, `src/components/` |
| Every build step and `zigame` subcommand | docs/COMMANDS.md (`zigame --help` is generated from the same contract) | `src/cli/` |
| Project files: components, scenes, prefabs, several scenes, hot reload, checkpoints and undo, input map, saves, levels and progression, packages, project tools, native code, the agent guide | docs/PROJECT_FORMAT.md | `src/project/`, `src/scene/`, `src/save/`, `src/packages/`, `src/native/` |
| Rollback, versions, forks, compare | docs/HISTORY.md | `src/history/` |
| The Lua API, the console, the agent's `run_lua` | docs/SCRIPTING.md | `src/scripting/` |
| The harness: determinism, digests, `.replay`, `tests/*.lua`, the event trace, time controls, bench and the perf gate, fuzzing, the UI dump and lint, gates as tests | docs/TESTING.md | `src/harness/`, `src/fuzz/`, `tests/`, `tools/perf_check/` |
| Physics: Jolt and Box2D, `CharacterBody`, moving platforms, queries, joints, the physics kit | docs/PHYSICS.md | `src/physics/` |
| Audio: devices, buses, spatial sound; sounds and music the engine makes | docs/AUDIO.md | `src/audio/`, `src/sound_design/` |
| Rendering: materials, shadows, environment, post, toon shading and art styles, culling, animation, particles, smooth motion, the swapchain, capture | docs/RENDERING.md | `src/gpu/`, `src/environment/`, `src/animation/`, `src/particles/`, `src/shaders/` |
| Effects: an effect file, its parts, playing one, budgets, smoke and fire | docs/EFFECTS.md | `src/effects/`, `src/gpu/effects_*.zig` |
| The HUD's `Label` overlay | docs/HUD.md | `src/gpu/hud.zig` |
| A game's screens and widgets, the theme, strings, a finished game's menus | docs/UI.md | `src/ui/`, `src/gpu/hud_dvui.zig` |
| The player's own controls and options, button prompts, controllers, accessibility | docs/CONTROLS.md | `src/runtime/player_*.zig`, `src/runtime/control_rows.zig`, `src/ops/player_ops.zig` |
| Assets: import, sidecars, kits, credits, fetching, external files; the Blender art pipeline | docs/ASSETS.md | `src/assets/`, `src/blender/` |
| The fighting kit | docs/FIGHTING.md | `src/fighting/` |
| Scenes on a time line, film cameras, conversations, quests | docs/STORY.md | `src/story/`, `src/ops/story_ops.zig`, `film_ops.zig`, `talk_ops.zig`, `quest_ops.zig` |
| Networking: lockstep, rollback, state sync, the wire, `net_simulate` | docs/NETWORKING.md | `src/net/` |
| Crowds, scale, the job system | docs/SCALE.md | `src/crowd/`, `src/util/jobs.zig` |
| Navigation: agents, the ground they walk on, links, ways, questions about them | docs/NAVIGATION.md | `src/nav/`, `src/ops/nav_ops.zig`, `src/ops/nav_report_ops.zig` |
| Procedural worlds: planets, edits, WFC, the floating origin | docs/PROCGEN.md | `src/procgen/` |
| Templates and example games | docs/TEMPLATES.md | `src/templates/` |
| Packaging, publishing, signing, the updater | docs/PACKAGING.md | `src/package/` |
| The browser build | docs/WEB.md | `src/web/`, `web/`, `tools/web/` |
| What reaches the network and who starts it; trusting a project; the crash report | docs/PRIVACY.md | `src/project/trust.zig`, `src/util/crash_report.zig` |
| The design system's widgets | `../dvui-ds/AGENTS.md` | the sibling repo |
