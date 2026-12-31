# zigame

**zigame** is an AI-first game engine and editor written in Zig. The editor is two panes,
chat and live preview, that host the user's own coding-agent CLI (Claude Code or Codex) and
expose the engine as an MCP server over a plain-file project format. Stack: wgpu-native
(`zwgpu`), SDL3 (`zig-sdl3`), dvui with our backend, the dvui-ds design system, zmath, Lua 5.4,
Jolt, Box2D, miniaudio. It runs on Windows,
Linux and macOS. The bar for a game made with it: `docs/GAME_QUALITY.md`. How to contribute:
`CONTRIBUTING.md`.

## Rules

1. **Nothing is verified by hand alone.** Every fix ships with a test that failed before it, and
   every phase gate is a headless scenario test before any live drive. Say what you ran. Judge
   visual work by rendering and reading the PNG (`zigame screenshot`), or by numbers (`zigame ui
   dump` / `ui lint`, `zigame screen <p> layout <name>`), never by reading code.
   **A change is checked with the tests near it** (`-Dtest-filter`, `tools/graph tests <file>`), also
   before its pull request. The whole suite (`test:all` without a filter, `tools/verify.sh`) runs
   before a release only, and every night on `main`.
   **A change needs a new test when you can break it and every test stays green**: try it, break the
   line you wrote and run the tests near it. When one fails, that test holds it already; when one
   comes close, give it a row more (a case in its table, a line in its loop) rather than a test of its
   own with the same set-up. A test asks one question that a person would ask, waits for no more frames
   than the answer needs, and draws only where it reads a pixel: a picture for a person to look at is
   made when it is asked for (`ZIGAME_UI_SHOTS=1`). Its comment is two lines at most: what goes wrong
   without it, if its name does not say so already. How it was found belongs in the pull request.
2. **Never commit or push without the go-ahead of the person you work for**; commit by explicit path.
   **Every change reaches `main` through a pull request**: branch from `main`, push the branch, open
   the pull request (CONTRIBUTING.md → "Send a pull request"); never push to `main` directly, and never
   merge without that go-ahead. No link to a chat or agent session goes in a commit or a pull request.
3. **Every capability is one `ops` function** behind a click, a CLI command and an MCP tool; the
   project stays plain files; the agent verifies its own work; two panes (`src/ops/CLAUDE.md`).
4. **Determinism is the product.** Hosts call `Session.advance` once per frame; presentation-only
   fields set `.presentation = true`; a moved golden digest is re-pinned in the same commit.
5. **Tests never touch the machine they run on**: not `%APPDATA%\zigame`, no network (fake fetchers),
   no message boxes, no sound device, no real signtool.
6. **Nothing goes to the network by default**, and a project's own code runs only when trusted
   (`Session.trusted`); a stranger's file is hostile (check lengths with `util/span.zig`, paths
   through `Project.resolve` / `asset_path`).
7. **Never spawn a bare program name** (`util/program_path.zig`); every project git call goes
   through `util/git_process.zig`.
8. **Guard every injected input**: check that the window under the cursor and the foreground
   window both belong to the zigame process you started, else send nothing. Never raise a window
   over another app. No paid agent turns without that person's go-ahead.
9. **A change keeps its docs current in the same commit**: the subsystem doc, `docs/COMMANDS.md`
   for a command, the skill. `docs/` is for people who use zigame or work on its code: no plans,
   rulings, reports or names of people. This file changes only for a new
   subsystem (one line below) or a new cross-cutting rule; it is held to 150 lines (the 32 KiB
   test in `tools/docs_site/site_tests.zig` is the hard cap).
10. Replay input is shared by both hosts through `Replay.recordHostInput`; keep initial screens,
    viewport sizes and resize rows (docs/TESTING.md → "Replays").
11. **Nothing personal goes into a commit or a tracked file**, code comments, test names and
    commit messages included: no one's name, email, account, home folder, machine name or
    address, no session link, and nothing about the person you work for, what they said, or
    their machines. Say the case in general words ("an update can leave an older copy behind").
12. **A pull request's description is short** (`.github/PULL_REQUEST_TEMPLATE.md`): the problem, the
    fix, the testing and how to try it, in about 100 words and 250 at most; the squash commit on `main`
    takes it. Leave out how you found the problem and what the diff shows. **One that changes what a
    person sees shows it**: screenshots, before and after, from a scratch home with the example
    projects. Look at each one, and blur or crop anything personal: a name, email, account, home
    folder, machine name, a project that isn't an example, a token.

## Build and check

On Windows build for the default `x86_64-windows-gnu`. Every `zig` runs through `tools/zig` (the master build pinned in `.zigversion`), never the one on
`PATH`. What a person plays or you measure is the ReleaseFast build; Debug is
for tests (its UI runs 6-8x slower).

```bash
tools/zig build                                                  # Debug, for tests
tools/zig build -Doptimize=ReleaseFast --prefix zig-out-release  # what you play or measure
tools/zig build test                                             # core tier, no GPU
tools/zig build test:all [-Dtest-filter="name"]                  # everything, needs a GPU; filter ~30 s
tools/zig build web-check | web-test | test:tools | perf-check | fuzz
tools/zig fmt --check build.zig src/ game/ tools/                # the formatting gate
tools/verify.sh [--core]                                         # the whole local verification, before a release
```

Layout: `src/` the engine (`core.zig` no C deps, `scene_mod.zig`, `engine.zig` the public API),
`game/` the runner, `tests/` Lua play tests and UI lint baseline, `tools/` release and perf tools,
`vendor/` zmath, zphysics, miniaudio, the Lua patch, `assets/fonts/` the bundled display fonts, `web/` the
browser build, `docs/` the truth. The design
system lives in the sibling repo `../dvui-ds` (see docs/ARCHITECTURE.md → "One build, six repos").

## Read before...

Folder files load on their own when you touch a file there: `src/CLAUDE.md` (layering, the rules
that bite), `src/ops/CLAUDE.md` (the ops layer, adding a capability), `src/editor/CLAUDE.md` (UI
measuring). `.claude/rules/zig-conventions.md` loads for any `.zig` file. Skills: `/zig-toolchain`
(bumps, hashes), `/ds-widget`, `/ecs-component`, `/graph` (reading and finding code:
`tools/graph show|outline|refs|callers|examples|cap|tests`, before sed and grep).

- the layout, tick order, ECS and registry, toolchain, the six repos: docs/ARCHITECTURE.md
- any build step or `zigame` subcommand: docs/COMMANDS.md
- judging or building a game: docs/GAME_QUALITY.md; using the editor: docs/EDITOR.md
- what zigame can do, one row a feature (`how_to`, `/help`, docs/FEATURES.md): `src/project/features.zig`
- project files, scenes, prefabs, hot reload, checkpoints, saves, packages, the agent guide: docs/PROJECT_FORMAT.md
- rollback, versions, forks: docs/HISTORY.md
- Lua, the console, `run_lua`: docs/SCRIPTING.md
- the harness, digests, replays, play tests, bench, fuzzing, UI dump and lint, what to run: docs/TESTING.md
- physics: docs/PHYSICS.md; cloth: docs/CLOTH.md; audio: docs/AUDIO.md; fighting kit: docs/FIGHTING.md
- scenes on a time line, film cameras, conversations, quests: docs/STORY.md
- rendering, shadows, post, animation, particles, swapchain, capture: docs/RENDERING.md; HUD: docs/HUD.md
- effects (fire, smoke, magic, hits: one file each): docs/EFFECTS.md
- a game's screens, theme, strings: docs/UI.md; the editor's own UI: src/editor/CLAUDE.md
- the player's own controls, prompts, controllers, accessibility: docs/CONTROLS.md
- assets, import, kits, the Blender pipeline: docs/ASSETS.md
- networking: docs/NETWORKING.md; crowds, jobs: docs/SCALE.md; procedural worlds: docs/PROCGEN.md
- agents that find their way (`NavAgent`), the walkable ground, links: docs/NAVIGATION.md
- templates and example games: docs/TEMPLATES.md
- packaging, publishing, signing, the updater: docs/PACKAGING.md; the browser build: docs/WEB.md
- what reaches the network, trusting a project, crash reports: docs/PRIVACY.md
- design-system widgets: `../dvui-ds/AGENTS.md`
