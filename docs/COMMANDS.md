# zigame — Commands

Every build step and every `zigame` subcommand, one line each with what it does. This was the
command reference. `zigame --help` is generated from the same op
contract (`cli/args.zig`'s usage lines, the tool rows in `api.tools`), so it is the authority on
a command's flags; the doc named at the end of a line explains the behaviour. A line it cannot read
is answered with what is wrong and how that command is written, and ends with exit code 2. Every command is
one op with an MCP tool and a `/` row in the editor's chat beside it (AGENTS.md → "Adding a
capability"). Run every `zig` through `tools/zig`, which runs whatever `.zigversion` names.

## Build, test and the toolchain

`tools/zig build` makes a **Debug** zigame, for tests and for stepping through code. Anything a
person plays or you measure is the **ReleaseFast** build in
`zig-out-release/`: a Debug editor's UI costs 6-8x and its played game reads as laggy. `Taskfile.yml` wraps the common ones
(`task build|run|test|fmt|ci|loc|ds:test|ds:screenshots|zig:bump`). Which tests a change runs is
docs/TESTING.md; the toolchain and the dependency pins are docs/ARCHITECTURE.md → "Toolchain
and dependencies".

```bash
tools/zig build                 # engine lib + zig-out/bin/zigame (+ game-template); Debug — tests and debugging only
tools/zig build -Doptimize=ReleaseFast --prefix zig-out-release   # the zigame to play a game in or hand to a person:
                                # a Debug editor's UI costs 6-8x and its played game reads as laggy
tools/zig build zigame -Doptimize=ReleaseFast --prefix zig-out-release   # zigame alone, without game-template: half the time and memory
tools/zig build zigame -Dsteam=false -Doptimize=ReleaseFast  # omit the desktop Steam loader (docs/NETWORKING.md)
tools/zig build run -- <args>   # run zigame; no args = the editor when the cwd is a project
tools/zig build test            # unit tests — core only, no C deps, fast (CI)
tools/zig build test:all        # all tests, needs GPU deps (headless render, stb cross-check); also builds the browser
                                # game (`web`'s wasm32-wasi module): `web-check` only reads it for the compiler's errors
tools/zig build test:all -Dtest-filter="name"   # COMPILE only the tests whose name contains this: 30 s, not 17 min
tools/watch.sh start test:core a_tests b_tests   # keep those tests built and run them again 1 to 5 seconds after every save (`test:engine` for the
                                # GPU ones); `tools/watch.sh wait` prints what is wrong, `stop` ends it (docs/TESTING.md -> "Seconds after a save")
tools/watch.sh start program    # the same for zigame and the game template: .zig-cache/watch-program/out/bin holds them as last saved, Debug
tools/watch.sh start check -Dtarget=x86_64-windows-gnu   # and for `check` below. `wait program`, `stop check` name which watch is meant
tools/warm.sh                   # keep this machine's compiled C libraries (Jolt, SDL, Lua, ...) in ~/.cache/zigame/warm: the first build of
                                # every new worktree starts from them by itself, at less than half the processor time. Once, and after a dependency moved;
                                # `tools/warm.sh -Dtarget=x86_64-windows-gnu` adds the Windows ones. Release builds and GitHub never use it
tools/zig build libraries       # those libraries alone, and the translated C headers: what tools/warm.sh runs
tools/zig build game-template   # the game template alone, as `zigame` above is the editor alone
tools/zig build test -Dtest-filter=a_tests -Dtest-filter=b.c_tests.test   # given again, a test runs when its name contains any word;
                                # a word that no test has in its name fails the run (docs/TESTING.md -> "A filter that names no test")
tools/zig build test:core       # the core tier's own binary only (src/core.zig), and `test:rest` the rest of `test`: CI's nightly
                                # run has `test:core` as jobs, each a list of filters from `tools/graph plan` and each in
                                # -Dtest-jobs shards on its runner's cores (docs/TESTING.md -> "CI")
tools/zig build test -Dtest-jobs=8 [-Dtest-shard=3]   # each big test binary (test, test:core, test:all) as 8 processes (default:
                                # the cores, at most 16; 1 = one process); a failing step names its shard, -Dtest-shard runs that
                                # one alone; -Dtest-card=own|shared takes the graphics card for the other kind;
                                # -Dtest-times=<dir> writes every test's time, -Dtest-weights=<file> deals by
                                # another weights file than tools/test_runner/slow-tests.tsv (docs/TESTING.md -> "Shards")
tools/zig build test:engine -Dtest-jobs=12 -Dtest-part=2/3   # `test:all` without the browser game's compile; -Dtest-part runs
                                # every third shard from the second, one of three machines (CI's GPU jobs, docs/TESTING.md -> "CI")
tools/zig build test:engine -Dtest-filter=wire -Dtest-filter=server -Dtest-seconds=120   # the first filter's tests first, and
                                # none starts after 120 s: how CI runs the tests nearest a change (docs/TESTING.md -> "Shards")
tools/zig build check -Dtarget=x86_64-windows-gnu   # zigame up to the compiler's errors, with no binary: the Windows check a
                                # machine without Windows can make, and the one CI makes on Linux
tools/zig build -Dtarget=x86_64-windows-gnu   # a Debug build for Windows, on Windows or from Linux: Zig's own x86_64 backend compiles
                                # its Zig code (zigame, the game template, the test binaries) when zigame-zig is installed, our patched
                                # build of the pinned Zig (`tools/zig_bump.sh own`; the zig-toolchain skill). Without it LLVM does, which
                                # takes longer, and a line says so. `-Dzig-backend=llvm` asks for LLVM; `ZIGAME_OWN_ZIG=0` turns zigame-zig
                                # off. What players get is stock Zig's and LLVM's work: `build.zig` refuses zigame-zig for `web` and for every
                                # build that is not Debug. `tools/zig.cmd` (cmd, PowerShell) always runs stock Zig
tools/zig build fuzz            # the fuzz tests alone: every parser of a stranger's file, corpus mode, ~10 s (also inside `test`)
ZIGAME_FUZZ_ITERATIONS=20000 ZIGAME_FUZZ_SEED=7 tools/zig build fuzz   # longer, from elsewhere; ZIGAME_FUZZ_ONLY=<target>,
                                # ZIGAME_FUZZ_REPRO=<iteration> + ZIGAME_FUZZ_CURRENT=<file> turn a report into a corpus file
tools/zig build fuzz -Dgpu=false --fuzz=200K    # coverage-guided (std.testing.fuzz), 64-bit Linux only on this pin
tools/zig build fixtures -- <dir>   # write the sample assets (cube.glb, checker.png, sky.hdr, face.glb with 200 shapes, ...) into <dir>
tools/zig build test:tools      # only the release tools' tests (changelog, docs site): seconds; they are in `test` too
tools/zig build perf-check -Doptimize=ReleaseFast   # the perf gate: every template/example scene + the scale scene (headless and 1080p),
                                # best of 3 runs a process, against tests/perf/<name>.json (recorded on a test machine, which the
                                # header names); exit 1 on a timing past the scaled floor (re-measured in up to 3 fresh processes first),
                                # a count past the baseline, or a baseline this machine cannot answer for. Run it with nothing else building.
                                # `-- --write --reason "why"` re-records, keeping each scenario's fastest of 3 processes (the reason goes in the commit);
                                # `-- --only a,b`, `-- --inject physics:2` (the test switch: the compare must fail) — docs/TESTING.md
tools/zig build changelog [-- update|check|release [<version>]]   # CHANGELOG.md from the commit history (update is the default)
tools/zig build surface [-- check|print|release]   # what projects, scripts, commands and agents can name, held to each release's (docs/PROJECT_FORMAT.md -> "What a version promises")
tools/zig build docs-site [-- --ref <git ref>]   # README, AGENTS.md, CHANGELOG.md, docs/*.md + the component reference -> zig-out/docs-site/;
                                                 # reads its output back and FAILS on a broken link or anchor
tools/zig build fixtures -- --scale <project> [--static N] [--scripted N] [--asset-mb N]   # the scale scene (docs/TESTING.md -> "Targets")
tools/zig build fixtures -- --crowd <project>   # the 100,000-unit crowd demo as scenes/crowd.json (docs/SCALE.md)
tools/zig build fixtures -- --dense <project>   # a town in a forest: a few thousand placed models, 36 distinct, with pictures (docs/TESTING.md -> "Targets")
tools/zig build fixtures -- --street <project> [--objects N]   # a street of 100,000 still objects, nearly all behind the walls of its houses (docs/TESTING.md -> "Targets")
tools/zig build fixtures -- --town <project> [--objects N]   # that street with a turning sun, forty lamps and a crowd: what shadow maps are measured on
tools/zig build fixtures -- --land <project> [--side N]   # an 8 km landscape with a forest, rocks and bushes grown on it; its map is 134 MB (docs/TESTING.md -> "Targets")
tools/zig build fixtures -- --air <project>   # four scenes made of air and sky: a night street of a hundred lamps, a valley, a church, a cave
tools/zig build -Dtracy=true -Dtracy-src=../tracy   # the Tracy profiler client in zigame (zones in the tick and the render; free when off) — docs/TESTING.md
tools/graph show|outline|def|refs|callers|calls|examples|cap|tests|imports|importers|doc <name|path>… [--limit N] [--all] [--full] [--json] [-- <query> …]
                                # the code in one short answer, from the pinned compiler's own parser: a declaration's source, a
                                # file's outline, where a name is declared (ours, or dvui, dvui-ds, sdl3, wgpu, Box2D, std at the
                                # pinned versions), every mention with its line's code (a field's uses through any variable; a list
                                # says it is complete), who calls a fn, what it calls, three real uses, a capability's doors and the one missing, a file's tests with their tier and
                                # filter word, imports and layer, the doc of a folder. Builds the binary (ReleaseFast) into the main
                                # tree's .zig-cache/graph/bin/ when missing or stale, for every worktree; `tools/zig build graph`
                                # installs it — docs/TESTING.md -> "Finding code: tools/graph"
tools/graph plan [--tier core|engine|all] [--shards N] [--weights f] [--budget S] [--procs P] [--also test-file] [--json] [changed file …]   # what CI
                                # runs of a tier: every test file, or those that import a changed file at any depth (a file that is
                                # not Zig: through the Zig that embeds it) and the ones that read src/ when they run, as
                                # `-Dtest-filter` words in N shards of about the same time; with --budget, the nearest the change
                                # that fit in S seconds of P processes a shard (docs/TESTING.md -> "CI"), and the ones left out;
                                # --also (as often as needed) adds a test file that runs whatever the change is;
                                # exit 1, naming it, on a test file no filter finds
tools/zig fmt build.zig src/ game/ tools/ && tools/zig fmt --check build.zig src/ game/ tools/
tools/verify.sh [--core]        # the local verification before a push: fmt, web-check, web-test, mac-check, test, test:all,
                                # one line per step, logs in .zig-cache/verify/; on a Mac also the room at rest, alone; --core runs fmt, web-check and test only
tools/mac/in_session.sh start <name> <log> <command…> | stop <name>   # macOS: run a command inside the logged-in person's graphical session from SSH (a one-shot
                                               # LaunchAgent), where a window can be drawn — docs/TESTING.md
tools/mac/window_shot.sh <zigame pid> <out.png> [<bar.png>]            # macOS: a picture of that zigame window, cut from a screen capture on the Mac
python3 -I tools/mac/live_input.py <zigame pid> front | click <x> <y> | drag <x1> <y1> <x2> <y2> | key <code> [cmd] [ctrl] [shift] [alt]
                                               # macOS: guarded input to that zigame window (rule 8: nothing sent unless it is the frontmost one)
tools/net/soak.sh [--clients N] [--seconds S] [--project DIR] [--server-cpu C]   # the dedicated server's soak: `zigame serve` on 127.0.0.1
                                               # (one core) and N `--bot` clients (16, 1800 s); reports CPU, memory, bytes/s per client, tick
                                               # p50/p99, corrections, desyncs; scratch HOME — docs/NETWORKING.md -> "A dedicated server"
tools/zig build server [-Doptimize=ReleaseFast] [-Dtarget=x86_64-linux-gnu.2.36]   # zig-out/bin/zigame-server: `serve`, `net simulate`,
                                               # `net host|join --headless`, `check`, `version` with no wgpu, SDL3, dvui or editor code; the step
                                               # reads the binary for their names before installing it (tools/server/link_check.zig). Needs no
                                               # GPU dependency: `tools/zig build -Dgpu=false` installs it and the engine lib, and no zigame
                                               # or game-template — docs/NETWORKING.md -> "The container"
tools/server/build.sh <project> [--tag NAME] [--only stripped|debug]   # the server's container images from one zigame-server
                                               # build (ReleaseFast, glibc 2.36) on debian:bookworm-slim: NAME (default zigame-server:local)
                                               # without its debug info, NAME-debug with it; --only builds one. Local only:
                                               # --pull=never, never pushed; tools/server/Caddyfile ends TLS for wss://
tools/server/digest_check.sh [--zigame P] [--server P] [--project DIR] [--seconds S]   # zigame-server plays the full build's game:
                                               # equal `net simulate` reports, equal lockstep digests at every tick, and a full-build
                                               # bot on each build's `serve` with no desync; loopback only, scratch HOME
```

## Projects, the editor and the agent

```bash
zig-out/bin/zigame new <dir> [--template empty|sandbox3d|platformer|top_down_2d|platformer_game] [--name X]   # project + git init
                                               # (platformer_game: a finished game's skeleton — menus, three levels with progress,
                                               # a level select, options, credits, pause, Quit; docs/TEMPLATES.md)
zig-out/bin/zigame new <dir> --example mushroom_forest|sky_climb|afterimage|seedworld|swarmfall|knockabout   # a COPY of a finished example game (the welcome sheet's
                                               # Examples card, "Open a copy"); CI creates, checks and tests both — docs/TEMPLATES.md
zig-out/bin/zigame                             # no project here: the welcome sheet (new project / recent / open a folder)
zig-out/bin/zigame editor [dir] [--port N] [--agent claude|codex|gemini|antigravity]   # the shell hosting an agent CLI (default: the last used here, else the project's choice, else the first installed of Claude Code, Codex, Gemini and Antigravity); title bar shows "MCP :port" + "Agent: <name> / <model>"
                                               # (binds the port .mcp.json names, 4141 by default; a busy port falls back to a free one)
zig-out/bin/zigame editor [dir] --demo         # the scripted conversation instead of the agent (design-system showcase)
zig-out/bin/zigame editor [dir] --dangerously-skip-permissions   # skip every permission prompt for this run only: trusted projects only;
                                               # what you always deny is still refused; the agent button under the message box is red while it is on
zig-out/bin/zigame editor [dir] --turbo <policy>   # Turbo mode from the start: no one at the keyboard, no card; the policy
                                               # (turbo/<policy>.json in your own config folder; safe is built in) answers every
                                               # prompt, questions are left to the agent, the first message starts a run held to
                                               # its limits; a policy that does not load leaves it off and sends no --say, and so
                                               # does one that names no limit but money under a CLI that reports none (Codex, Antigravity CLI).
                                               # 
zig-out/bin/zigame editor [dir] --say "text" [--max-turns N]   # dev: submit one turn at startup (costs money; each turn capped at 40 agent steps, or N)
zig-out/bin/zigame editor [dir] --driver <file>   # ALSO listen for an outside agent: 127.0.0.1, a random port, a bearer token;
                                               # {port, token, pid} goes to <file> (0600, never inside the project, removed on exit).
                                               # Without --driver nothing more listens
zig-out/bin/zigame drive <file> status | transcript [--since N] [--detail] | send <text> | answer '<json>' | decide approve|deny [note] | stop | capture <png> | dismiss
                                               # one driver tool per call against the editor that wrote <file>: the person's own
                                               # clicks (Enter, the question card, Allow once/Deny, Stop, a window picture), run on the
                                               # frame thread. A thin MCP client like `ui dump`, NOT an ops function: it drives the
                                               # editor's window, not the project. Exit 0, 1 refused/no editor, 2 usage
zig-out/bin/zigame check <dir> [--no-pictures]   # path:line: severity: message; exit 1 on errors. Warns of a texture too large for where it
                                               # is used, worn without its smaller sizes or in the wrong color space (docs/ASSETS.md ->
                                               # "Pictures that cost more than they show"), of a glow too small to throw all its light where
                                               # light bounces, as of a strip or a bulb (docs/RENDERING.md -> "What glows"), of layered clothes whose
                                               # mesh is too fine for their thickness (docs/CLOTH.md -> "Layers"), and of a game past
                                               # its download budget (perf.download_budget_mb). `info` lines at the end say what the game lacks for the
                                               # people who play it (docs/CONTROLS.md -> "What a game lacks")
                                               # It plays the project's tests/*.lua too, and looks at their pictures once a test asks about
                                               # one. --no-pictures leaves the pictures out, as a machine with no graphics card does: tests
                                               # that ask about one are skipped, the last line says how many, and the exit code stays 0
                                               # (docs/TESTING.md -> "Play tests")
zig-out/bin/zigame native <dir> [--force] [--json]   # build the project's native code (src/root.zig, Zig) with the pinned compiler and load it:
                                               # its components, systems and any src/root.zig:<line> error (the build_native op,
                                               # docs/PROJECT_FORMAT.md -> "Native code"). Opening any session builds a changed src/ too
zig-out/bin/zigame agent-files <dir> [--json]  # regenerate the agent guide (AGENTS.md, .claude/CLAUDE.md) from this engine's descriptions,
                                               # keeping your text outside the zigame:guide markers (the `write_agent_files` op/tool; what
                                               # `check`'s stale-guide warning names), and the references, recipes and engine docs it names
                                               # under .zigame/ (.zigame/docs/ holds the docs/*.md an agent needs) — docs/PROJECT_FORMAT.md -> "The agent guide"
zig-out/bin/zigame agent-model <dir> [<model>|default] [--effort <level>|default] [--agent claude|codex|gemini|antigravity] [--json]
                                               # the model and reasoning effort the editor starts the agent CLI with, saved per provider in
                                               # .zigame/agent.json (the `set_agent_model` op/tool; the editor's picker, Ctrl+Shift+M). No
                                               # model: show the choice; `default` clears either (the CLI's own choice)
zig-out/bin/zigame mcp <dir> [--port N]        # headless MCP host on the port .mcp.json names (writes a new one only when that port is taken), Ctrl+C to stop
zig-out/bin/zigame how-to <dir> "<question>" [--detail]   # how the engine does something ("make a door open when the player is near"), or a name
                                               # ("Door", "zigame.ui", "t."): the component and its fields, the Lua function, the tool or the recipe, the
                                               # smallest real example in a bundled game, and the lines to read for more; says so when the engine has no such
                                               # feature. A question about zigame itself ("can I sell my game", "where are the settings") answers where
                                               # to click, what it needs and whether this computer has it. The same text as the `how_to` tool and /how_to
zig-out/bin/zigame schema <dir> [Component|ImportSettings]   # JSON Schema of one component, the import sidecar, or the scene
zig-out/bin/zigame permissions <dir> ls [--json] | rm <tool> | reset   # what you ALWAYS ALLOW the agent in this project: kept per user in
                                               # %APPDATA%\zigame\permissions.json, never in the project; rm makes one tool ask again,
                                               # reset all this project's allows. No agent tool reads or changes it
zig-out/bin/zigame permissions <dir> add|deny <tool> [--all-projects]   # your own Always allow / Always deny, here or in every project;
                                               # a deny is refused with no card and wins over an allow; rm <tool> [--all-projects]
                                               # takes a tool off both lists in that scope; ls lists both
zig-out/bin/zigame permissions <dir> bypass on|off   # skip EVERY permission prompt in this project (dangerous): trusted projects only,
                                               # kept per user (never in the project), says what will run unasked; off asks again
zig-out/bin/zigame docs components [--out <file>]            # the component reference, generated from the registry
zig-out/bin/zigame docs effects [--out <file>]               # every field of an effect file, generated from its parser
zig-out/bin/zigame docs features [--out docs/FEATURES.md]    # what zigame can do, as a page; a test says when the list has moved on
zig-out/bin/zigame features [words]                          # what zigame can do; with words (`zigame features photo to 3d`, no quotes needed)
                                               # where that is, what it needs and whether this computer has it: the chat's `/help <words>`,
                                               # with no project and no agent. Both read one list, src/project/features.zig
zig-out/bin/zigame agent-setup [claude|codex|antigravity|gemini] [--json]   # which coding agents are here and what comes next: the setup
                                               # card's own look, in a terminal. With a name: whose it is, what it costs and the day that was
                                               # looked up, what installing it would run. Only looks; nothing goes to the network
zig-out/bin/zigame agent-setup <agent> install | sign-in     # install: the maker's own installer, how far it is, and the program found without a
                                               # new terminal (exit 1 with the reason and the next step); Ctrl+C is the
                                               # card's Cancel. sign-in: the agent's own sign-in,
                                               # which opens the browser. A person's alone: no agent tool does either
zig-out/bin/zigame agent-setup accounts [--json]             # every account of every agent and how it stands: ready, not signed in, not installed,
                                               # too old. A variable is named, its value never shown (docs/EDITOR.md → "Your accounts")
zig-out/bin/zigame agent-setup <agent> sign-in --way <way> | sign-out [--account <name>]   # another way in than the usual one: a code on
                                               # another device, a key (asked for, never on the command line), a gateway; a wrong --way lists
                                               # them. --account names one of yours
zig-out/bin/zigame agent-setup <agent> add --name Work [--program <path>] [--folder <path>] [--arguments <line>] [--variable NAME=value]
                                               # [--secret NAME] [--model <name>]: another account of an agent. change --account Work takes the
                                               # same, and --without NAME takes a variable away. --secret asks for the value. At a terminal alone
zig-out/bin/zigame agent-setup <agent> remove --account Work | use --account Work [--project <dir>]   # remove: the account and its secrets,
                                               # never its folder. use: the account this project works with, which has its own conversation
zig-out/bin/zigame agent-setup git [install]                 # is Git here (undo and the history need it), and how it comes to this system.
                                               # install: on Windows Git for Windows' small build into zigame's folder, on a Mac Apple's window
                                               # for its developer tools; on Linux the command to type
zig-out/bin/zigame doctor [--json]                           # what this computer has of what zigame needs (an agent, Git; Blender and ffmpeg for
                                               # some features) and what comes next, in the same words. Changes nothing
zig-out/bin/zigame --version                                 # `zigame <engine version>` (src/version.zig; `zigame version` is the NAMED versions)
zig-out/bin/zigame update check [--json]                     # is a newer zigame out? asks GitHub once, now (the editor's Check for updates):
                                               # this version, the newest and its release page; installs nothing; exit 1 when
                                               # GitHub could not be reached or read. Kept in your editor.json, never a project.
                                               # Reads the channel `update channel` names
zig-out/bin/zigame update apply                              # update this copy of zigame (PACKAGING.md -> "zigame updates itself"): download
                                               # the newest release for this kind of install, check it against the signed
                                               # zigame-update.json, put it in place with no editor of it open (else at its next
                                               # start), keep the old one; an MSI install is upgraded by Windows Installer once the
                                               # command exits. A package manager's copy or a folder you cannot write: says so, exit 1
                                               # Text only: the updater window shows only at the editor's own edges and in finish-msi
zig-out/bin/zigame update rollback                           # go back to the version the last update replaced (kept on disk, no download)
zig-out/bin/zigame update channel [stable|pre-release]       # which releases are offered, kept in your editor.json: stable (full releases only,
                                               # the default) or pre-release (betas and release candidates too); no word prints it.
                                               # check, apply and the editor follow it; only a newer version is ever offered, and
                                               # back on stable a pre-release staged for the next start is dropped. Fetches nothing
zig-out/bin/zigame update new-key <secret-key-file>          # maintainers: make the release key; the secret half to the file (never over one),
                                               # the public half printed, for src/package/update_release_key.zig
zig-out/bin/zigame update sign <downloads-dir> <version> <secret-key-file>   # maintainers: write the release's signed
                                               # zigame-update.json beside its downloads (size, SHA-256, URL of each); it expires
                                               # 180 days after signing: sign a release that is still the newest again before then.
                                               # A key whose public half is not the one built into this zigame signs nothing
zig-out/bin/zigame update sign-engines <pins-dir> <out-dir> <secret-key-file>   # maintainers: write the signed list of every
                                               # release, zigame-engines.json, from one runtimes.json a release (<version>.json);
                                               # tools/release/engine_list.sh gathers them from GitHub and runs this.
                                               # --replaced 1.0.1/macos-aarch64: take that one program although the published
                                               # list names another, as its file was replaced on purpose since
zig-out/bin/zigame update finish-msi <install-dir> [start [<project-dir>]]   # started by zigame itself from a copy outside the install:
                                               # waits for its editors to close, checks the .msi against its signed list again,
                                               # runs msiexec /qn on it, keeps it for rollback, and opens the project again
                                               # The updater window shows its steps and stays until that editor is up (none
                                               # without a display: PACKAGING.md -> "The updater window")
zig-out/bin/zigame turbo ls | check <policy> | log [run-id]   # Turbo mode's own files, read-only: the policies and why one does not load,
                                               # what a run under one may do (exit 1 when it does not load), the run logs with
                                               # how each ended, or one run's log (per user, never in a project)
zig-out/bin/zigame turbo new <policy>          # a new policy, turbo/<policy>.json in your config folder, as a copy of safe to
                                               # edit; never over a file there (exit 1); Settings > Permissions' Copy is the same
zig-out/bin/zigame trust ls | add <dir> | rm <dir>   # the folders this user trusts to run their own code (the editor's trusted.json).
                                               # EVERY command opens a project untrusted and, if it could run something of its
                                               # own and is not in the list, asks at a terminal ("Trust this project? [y/N]",
                                               # stderr); a script is never asked and stays untrusted (no native code, no project
                                               # tools). --trust / ZIGAME_TRUST=1 answer ahead (docs/PRIVACY.md -> "Trusting a project")
zig-out/bin/zigame <any command> <dir> --this-engine   # open the project in THIS zigame, this time, whatever version its project.json
                                               # names; without it a release passes a command on an older project to that version,
                                               # and a command or flag that version doesn't have ends with exit 1 and when it came
                                               # (ZIGAME_THIS_ENGINE=1 is the same; docs/PROJECT_FORMAT.md -> "The engine version")
zig-out/bin/zigame lanes <dir> [ls] | new [name] [--agent-id ID] [--label TEXT] | stop <name> | rm <name> [--force] [--discard]
                                               # the project's lanes: copies of it in .claude/worktrees/<name> on
                                               # branch lane/<name>, never part of the game. new makes one from the last checkpoint
                                               # (a name or agent id that has one reuses it); stop stops its worker where one runs
                                               # (the editor, `zigame mcp`; a terminal runs none and says so); rm takes it away and
                                               # keeps its branch as fork/<name> (--discard deletes it; --force with
                                               # files not in a checkpoint, or a .env), uploads it with your Upload setting, and past your
                                               # limit of kept lane copies deletes the oldest and names them; your own forks are
                                               # never deleted. rm is yours alone: no agent
                                               # tool does it. --json
zig-out/bin/zigame lanes <dir> merge <name> [--plan] [--take lane|main|<item>=lane|main,...] [--files a,b] [--entities scenes/main.json#4,...] [--json]
                                               # merge a lane back (docs/HISTORY.md -> "Merging"): what its checkpoints changed,
                                               # as ONE checkpoint `merge: <name>: <its last caption>` that Undo takes back; the
                                               # lane stays. Scenes merge by entity id, other text by git's three-way merge, a
                                               # binary whole. A conflict writes nothing and is listed (item, entity, field, both
                                               # values; exit 1): run again with --take lane|main for all, or --take <item>=lane|main
                                               # per item, comma-separated. --plan lists it all and writes nothing; --files and
                                               # --entities (scene#id or scene#Name) take only those parts. MCP: merge_lane
zig-out/bin/zigame lanes <dir> keep [--max-kept N] [--upload | --no-upload]
                                               # your kept lane copies: how many lanes' forks rm keeps (20 unless you change
                                               # it, 0 to 1000; the oldest past it are deleted when the next is kept, never
                                               # your own forks) and whether each is pushed to the project's git remote (off
                                               # unless --upload). Yours for every project, in lanes.json beside signing.json;
                                               # with no option it says what they are, the remote and the copies kept now.
                                               # Settings > Lanes and /lane_keep are the same; no agent tool. --json
zig-out/bin/zigame worker <lane dir>                     # a lane's headless worker: the editor and `zigame mcp` start one per lane, never
                                               # you. Its token comes on standard input, it says {"port":P,"pid":N} on standard
                                               # output once it serves, and it exits on `stop` or when standard input closes
```

## Scenes and entities

```bash
zig-out/bin/zigame scene <dir> ls|get <id>|spawn <name> [json]|set <id> <Comp> <json>|rename <id> <name>|rm <id>|save [path]
zig-out/bin/zigame scene <dir> reparent <id> <parent|none> [--index N] [--local]
                                               # move it under a parent (or to the roots), keeping its world transform;
                                               # --index N puts it at sibling position N (0 first) — with the parent it
                                               # already has, a pure reorder. The order is saved as the scene's
                                               # "children" / "roots" lists (docs/PROJECT_FORMAT.md -> "Sibling order")
zig-out/bin/zigame scene <dir> move|rotate|scale <id[,id...]> <x> <y> <z> [--absolute] [--space world|local]
                                               # one `transform` op: delta adds/composes/MULTIPLIES, --absolute replaces;
                                               # rotation is degrees about X, Y, Z. No checkpoint — the caller makes that
                                               # (the SELECTION has no CLI: it is live session state, so one process cannot
                                               #  hand it to the next — its doors are the editor's click and the MCP
                                               #  `select` / `get_selection` tools + `zigame://selection`)
zig-out/bin/zigame scene <dir> aim <id> <x> <y> <z> | <id> <target-id> [--flat]
                                               # the `aim` op (MCP `aim`, `/aim`, `/look_at`): turns its forward (local -Z,
                                               # a camera's, a light's and a character's alike) toward the point or entity,
                                               # up +Y; --flat turns about Y only. Right under a turned parent; saves the scene
zig-out/bin/zigame scene <dir> place '<rows-json>' [--scene scenes/x.json|ui/x.json] [--group G] [--clear]
                                               # the `place` op (MCP `place`, `/place`): a table of entities and prefab
                                               # instances into one scene, one `edit:` checkpoint; --group replaces its own
                                               # last run (`G 1`, `G 2`, ...), --clear empties the scene first; a scene not
                                               # loaded goes through the prefab passes (docs/PROJECT_FORMAT.md -> "Placing many at once")
zig-out/bin/zigame scene <dir> edit '<rows-json>' | rows.json | -
                                               # the `edit_entities` op (MCP `edit_entities`, `/edit_entities`): set, remove,
                                               # rename, destroy and spawn rows checked whole, then applied in order, all or
                                               # nothing (a bad row is named: edits[2]: ...); saves the scene once. `-` reads
                                               # the rows from standard input (docs/PROJECT_FORMAT.md -> "Many entities in one call")
                                               # A row may name its entities by a selector instead of an id: {"where": {"tag": T}},
                                               # {"prefab": P}, {"spawner": id} or {"has": C}; it edits every match
zig-out/bin/zigame scene <dir> read [<id[,id...]>] [--filter F] [--component C] [--components A,B]
                                               # the `get_entities` op (MCP `get_entities`, `/get_entities`): many entities
                                               # with every field of their components, one line of JSON each; ids not alive
                                               # are listed
zig-out/bin/zigame scene <dir> unpack <id>
                                               # the `unpack_spawner` op (MCP `unpack_spawner`, `/unpack_spawner`): a Spawner's
                                               # burst made ordinary entities where the editor draws them, its burst set to 0;
                                               # saves the scene (docs/PROJECT_FORMAT.md -> "Spawners: one entity, many copies")
zig-out/bin/zigame scene <dir> ragdoll [--at x,y,z] [--parent <id>] [--name N]
                                               # the make_ragdoll op/tool: eleven jointed bodies (docs/PHYSICS.md ->
                                               # "Ragdolls") written into the scene and saved; Play drops it
zig-out/bin/zigame scene <dir> break <id> | pose <id> [pose-json] [--strength S] [--balance B] [--limp|--recover]
                                               # break_now (a Breakable to rubble, for good while stopped) and ragdoll_pose
                                               # (an ActiveRagdoll's dials, on a doll's root or a skinned character with a
                                               # Ragdoll; a pose is live state a CLI only checks)
zig-out/bin/zigame scene <dir> bones <id> ['{"Head": [0, 20, 0]}'] [--release] [--limb NAME --to fk|ik] [--save-as NAME] [--detail] [--json]
                                               # a skinned character's bones turned by hand, degrees about the model's axes, or
                                               # {"turn", "move", "mode": "over"|"add", "weight"}, or null to let one go (--release:
                                               # all of them); a limb of its LimbIk taken over or given back; --save-as keeps the
                                               # pose it stands in in <model>.poses.json, played by name like a clip. Prints how each
                                               # bone stands and how far it is past its joint; with the id alone it only reads — the
                                               # pose_bones op / `/pose_bones` (docs/RENDERING.md → "Bones turned by hand")
zig-out/bin/zigame scene <dir> shapes <id> ['{"Smile": 0.4, "JawOpen": 0.1}'] [--only] [--instead on|off] [--filter TEXT] [--detail] [--json]
                                               # the blend shapes (morph targets) a character wears, by name (or by number, from 0,
                                               # where the file names none), up to 255 at once; 0 takes one off, --only
                                               # every other one, --instead on leaves out what clips and the file wear. With the id
                                               # alone it only reads: how many its model has, their names (--filter "blink",
                                               # --detail: all of them) and what it wears — the blend_shapes op / `/blend_shapes`
                                               # (docs/RENDERING.md → "Morph targets")
zig-out/bin/zigame prefab <dir> ls [--json]    # every prefabs/*.json (then packages/*/prefabs/): root name, entities, where used
zig-out/bin/zigame prefab <dir> make <id> [--out prefabs/x.json]   # the subtree becomes a prefab (root at the
                                               # origin, never overwriting) and the entity its instance
zig-out/bin/zigame prefab <dir> instantiate <prefabs/x.json> [--at x,y,z] [--standing] [--parent <id>] [--name N]
                                               # --standing: --at is a point on a surface and the instance stands on it
zig-out/bin/zigame prefab <dir> apply <id>     # the instance's overrides become the prefab's; every other instance follows
zig-out/bin/zigame prefab <dir> revert <id> [--component C [--field F]]   # back to the prefab (the root alone:
                                               # the whole instance, keeping where it stands); each one `edit:`
                                               # checkpoint + the scene saved (docs/PROJECT_FORMAT.md -> "Prefabs")
zig-out/bin/zigame scenes <dir> ls [--json] | new <path> | duplicate <from> <to> | rename <from> <to> [--json] | start <path> | rm <path> [--force]
                                               # the scene FILES: list (loaded / base / start), make an empty one,
                                               # copy one, rename one and rewrite every reference to it (project.json,
                                               # SceneLoaders, SubScenes/Screens rows, load_scene rows, saves, snapshots,
                                               # replays; scripts are listed, not changed), pick the start scene, delete one
                                               # (refused while named; no MCP tool). In the editor: the `/scenes` sheet,
                                               # and the drawer's tree groups the roots under a header per loaded scene
zig-out/bin/zigame eval <dir> "Enemy.Transform.position.y"   # one READ-ONLY Lua expression against the default scene — the `eval`
                                               # tool and the editor console's watch language (docs/SCRIPTING.md -> "The console")
zig-out/bin/zigame lua <dir> "<chunk>" [--json]  # a Lua CHUNK with the scripts' API against the default scene: its return value as JSON,
                                               # every entity it touched, one `edit: Lua: <first line>` checkpoint — the `run_lua` op,
                                               # the agent's writing door (MCP `run_lua`, `/lua`; docs/SCRIPTING.md -> "The agent's Lua")
zig-out/bin/zigame vars <dir> ls [--json] | set <name> <value> | add <name> <number>      # the scene's game variables (the Variables component)
zig-out/bin/zigame tags <dir> ls [--json] | set <tag> <color|auto>   # the scene tree's tag colours (project.json -> editor.tag_colors);
                                               # a colour belongs to the tag NAME, project-wide. The agent's doors are
                                               # list_tag_colors / set_tag_color, and `select` with a filter ("@enemy",
                                               # "%player") selects a whole tag or collision layer
zig-out/bin/zigame environment <dir> ls|set <json-object>|preset <noon|sunset|night>   # the scene's Environment (sky, IBL, fog, shadow quality); saves the scene
zig-out/bin/zigame weather <dir> ls|set <kind|json-object> [--in <seconds>]   # the scene's Weather (clear, cloudy, overcast, rain, storm, snow, fog, sandstorm); --in: how long its changes take; saves the scene
zig-out/bin/zigame style <dir> ls [--json] | set <realistic|low_poly|toon|anime|comic|pixel|painterly|retro|none> [--json]
                                               # the art style the whole game is drawn in (docs/RENDERING.md -> "Art styles"): ls marks
                                               # the one project.json names; set dresses every scene, prefab and material file and writes
                                               # project.json art_style as ONE edit: checkpoint (`zigame undo` takes it back). /style is the swatch sheet
zig-out/bin/zigame snap <dir> ls|set <json-object>          # the gizmo's Ctrl-drag steps (editor.snap: grid, angle_degrees, scale_step); null resets
zig-out/bin/zigame camera <dir> ls [--json] | set <json-object> | rm <slot|name>   # saved camera views (editor.cameras): Ctrl+1..9 in the editor
```

## Assets, art and sound

```bash
zig-out/bin/zigame blender <dir> status [--json]       # the art pipeline: Blender found? where, which version, zigame's add-on, a window
                                               # connected, every art/*.blend and its assets/ twin. Exit 1 when none is found
zig-out/bin/zigame blender <dir> setup [--force]       # find Blender, or install the pinned LTS from blender.org for this user (SHA-256 checked
                                               # against blender.org's list, never onto PATH), and write + enable zigame's add-on. The
                                               # person's command (no MCP tool); /blender is the same card in the chat
zig-out/bin/zigame blender <dir> run [script.py] --file art/hero.blend [--stage character] [--params '{"height":1.8}'] [--background]
                                               # your own Python (asks in the editor; kept as art/scripts/hero-<n>.py,
                                               # the answer names it), or a shipped stage, headless with autoexec off
                                               # or in the connected window
zig-out/bin/zigame blender <dir> stage rock art/rock.blend [--params '{"seed":3}'] [--spawn '{"position":[2,0,0]}']   # a shipped pipeline stage (base_mesh, retopo,
                                               # uvs, materials, rig, poses, export, character, report; made to a bar:
                                               # creature, rock, island, tree, bush, crystal, lantern; lods: levels of
                                               # detail by on-screen error), always headless: the blender_stage tool,
                                               # which needs no approval. A key the stage does not take, or a value it
                                               # cannot use, is refused in words before Blender starts. --spawn stands the
                                               # model in the open scene: a row of `place`'s, or a list of rows for copies.
                                               # The command waits for Blender and makes the .glb with it; the tool answers
                                               # at once and several run side by side (docs/ASSETS.md -> "Side by side")
zig-out/bin/zigame blender <dir> stages [rock]  # the stages, one line each; or one stage's parameters: type and range,
                                               # default, what each does, and a table's keys one by one, by preset
                                               # (the blender_stages tool, /blender_stages)
zig-out/bin/zigame blender <dir> render art/hero.blend [--views front,three_quarter,turntable] [--size WxH]   # PNGs under .zigame/blender/renders/
zig-out/bin/zigame blender <dir> export art/hero.blend [--to assets/models/hero.glb]   # glTF into assets/, read back: primitives, skins, clips, morph targets
zig-out/bin/zigame blender <dir> check mesh|rig|animation art/hero.blend [--params <json>]   # the stage checks: numbers and findings (the rig's worst bent poses rendered; --params sets thresholds)
zig-out/bin/zigame tripo key set|clear|status          # your own Tripo account (docs/ASSETS.md -> "Tripo"): set reads the key from the
                                               # terminal into tripo.json beside signing.json; status says set or not, never the key. No tool
zig-out/bin/zigame tripo <dir> check <preset> <picture>... [--name JOB]   # free, local: the pictures checked, the plan and its expected credits
zig-out/bin/zigame tripo <dir> generate <preset> <picture>... [--name JOB]   # the paid step: prints the plan, asks you to type yes, then sends
                                               # it on your key and writes art/tripo/<job>/job.json (presets: prop, character, character_part)
                                               # each step printed as it starts ("uploading … (1 of 4)", "creating the task"; download: "downloading the model");
                                               # the terminal waits on each (in the editor they run in the background, on the chat's Tripo card)
zig-out/bin/zigame tripo <dir> poll|download <job>     # one look at the task; bring a finished one into art/tripo/<job>/
zig-out/bin/zigame tripo <dir> clean <job> [--fit-height M] [--turn DEGREES]   # free, headless Blender on this machine: the download (GLB, or a quad
                                               # model's FBX) becomes art/tripo/<job>/clean/<job>.glb, feet at the origin, seams welded, and <job>.blend;
                                               # then drawn the engine's way (three_quarter, front, left, back) into .zigame/captures/views/tripo-<job>/, its sheet printed
zig-out/bin/zigame tripo <dir> import <job> [--into F] [--fit-height M]   # into assets/models/tripo/ through import_assets, credited; cleaned or not
zig-out/bin/zigame tripo <dir> jobs | budget [credits] # every job, the presets and what is spent; the project's cap (500 until you set one; yours alone)
zig-out/bin/zigame asset <dir> add <file> [--kind texture|model|sound|font|hdri] [--at x,y,z] [--onto <id>] [--fit-height M] [--license L --author A --source S] [--json]
                                               # bring a picture/model/sound/font into assets/ (deduplicated by
                                               # content) and, with --at or --onto, make the thing that shows it;
                                               # one checkpoint (docs/ASSETS.md). A model in cm/mm gets its scale in
                                               # its SIDECAR (every use is metres); --fit-height stands it M m tall.
                                               # An .fbx or .obj becomes a .glb; importing it again replaces that one.
                                               # A compressed glTF (Draco, meshopt, KTX2, WebP) becomes a plain .glb;
                                               # one that is in the project already is converted where it is
zig-out/bin/zigame asset <dir> add <file|folder|kit.zip>... [--into F] [--kinds model,texture] [--within F] [--fit-height M] [--license L ...]
                                               # a whole KIT in one call and ONE checkpoint (import_assets): assets/<kit>/
                                               # keeping its subfolders (a GLB's Textures/colormap.png still resolves),
                                               # FBX/OBJ and compressed glTF become plain .glb, nothing twice, a kit's License.txt read
zig-out/bin/zigame asset <dir> fetch <https-url> [same flags]   # download a file or a kit .zip and import it (fetch_asset;
                                               # the agent's tool ASKS the person; docs/PRIVACY.md); the URL is its source
zig-out/bin/zigame asset <dir> credit <path> [--license L --author A --source S --title T --attribution TEXT] | --remove | --refresh
                                               # credits.json -> CREDITS.md (shipped beside a packaged game's exe);
                                               # `check` warns about a CC-BY asset with no attribution
zig-out/bin/zigame asset <dir> ls [--json]     # every asset: kind, size, sidecar, how often the project names it and
                                               # where first ("may be used": a name put together fits it, or a
                                               # note has its name)
zig-out/bin/zigame asset <dir> rm <path> [--force]  # delete one, with its .import.json, .body.json, .poses.json and
                                               # .clips.json; refuses while something uses it, or may (no MCP tool:
                                               # --force is the person's; the agent has remove_file, below)
                                               # In the editor the same three ops are a DROP on the picture, the
                                               # drawer's "Import settings" card and the `/assets` sheet
                                               # (docs/ASSETS.md -> "The editor's half")
zig-out/bin/zigame remove-file <dir> <path> [--json]  # any one file nothing uses out of the project (remove_file; the chat's
                                               # /remove_file): one `edit:` checkpoint Undo reverts, or exit 1 and who uses
                                               # it, scenes/main.json (Fox), scripts/game.lua:12. A file no checkpoint has
                                               # as it is gets a commit of its own first, no step of Undo's
                                               # (docs/PROJECT_FORMAT.md -> "Removing a file")
zig-out/bin/zigame asset <dir> borrow assets/x.glb [assets/y.glb] [--clips '{"Walk": "walk_forward"}'] [--bones JSON] [--turns JSON] [--stride N] [--feet on|off] [--hands on|off] [--remove] [--detail] [--json]
                                               # x plays the clips of y, made over for its own skeleton, by the names --clips gives
                                               # them (without it all of them, the first time); --bones, --turns and --stride correct
                                               # what comes out wrong, null in them takes a correction back, --remove gives clips
                                               # back. Writes <x>.clips.json and prints how each clip came over; with x alone it only
                                               # reads — the borrow_clips op / `/borrow_clips` (docs/RENDERING.md → "Clips from another model")
zig-out/bin/zigame check-creature <dir> (<model> | --entity <id>) [--out .zigame/<folder>] [--questions] [--json]
                                               # check a skin and its coat, write marks.png and report.json, exit 1 on a fault (ASSETS.md)
zig-out/bin/zigame asset <dir> render assets/x.glb[#Node] [--views front,back,left,right,top,three_quarter,turntable|none] [--clip NAME] [--frames N] [--size WxH] [--body] [--out .zigame/<folder>] [--json]
                                               # the ENGINE's own views of one model file (render_asset): PNGs and a
                                               # labelled sheet under .zigame/captures/views/<name>/, framed to its
                                               # bounds, neutral studio light, a skinned model at its rest pose; and its
                                               # numbers (metres, triangles, materials, skins, morph targets, variants). `left` is
                                               # the model's OWN left (glTF: +Y up, facing +Z), as in blender_render
                                               # (docs/ASSETS.md -> "The engine's own views"); also a Tripo job's own
                                               # art/tripo/<job>/…glb, to see it before `tripo import`. --body draws a
                                               # skinned model's physics body over it, in <name>-body/ (docs/PHYSICS.md).
                                               # --clip Walk draws it playing that clip on a floor (its own, a kept pose
                                               # or a borrowed one): N pictures of every view from its start to its end,
                                               # in <name>-Walk/, the seconds on each
zig-out/bin/zigame vat <dir> <assets/x.glb> [--clips Walk,Idle] [--fps N] [--json]
                                               # a skinned model's clips baked to vertex animation exactly as a Crowd with that `model`
                                               # draws them, and reported: vertices, each clip's frames, the bytes, the box (the bake_vat
                                               # op/tool, /bake_vat; writes nothing) — docs/SCALE.md -> "Drawing"
zig-out/bin/zigame sfx <dir> [preset] [--seed N] [--params <json>] [--out assets/sounds/x.wav] [--from assets/sounds/x.wav] [--json]
                                               # a sound effect made by the engine (make_sound): jump, coin, laser, explosion, …; writes the WAV,
                                               # its recipe and a credit as one checkpoint and answers seconds, peak, rms and the pitch it starts
                                               # and ends at — docs/AUDIO.md -> "Making sounds and music"
zig-out/bin/zigame texture <dir> <shape> [size] [--params {"color":[1,0.8,0.2,1],"softness":0,"points":5}] [--seed N] [--out assets/x.png] [--json]
                                               # a small PNG drawn by the engine (make_texture, /make_texture): dot, star, ring, gradient or
                                               # puff, 8-512 px, one colour; written under assets/textures/, credited as made, one checkpoint;
                                               # answers how much of the square the shape covers — docs/ASSETS.md -> "Made assets"
zig-out/bin/zigame timeline <dir> ls [--json]                       # every time line, conversation and quest, and who plays it (get_timeline)
zig-out/bin/zigame timeline <dir> show <name> [second|list] [--from N] [--detail] [--json]
                                               # a scene on a time line in words: its rows in the order of time and what is wrong with them,
                                               # or what is on at a second; `fields [list]` says what a row can hold (get_timeline)
zig-out/bin/zigame timeline <dir> shots <name> <words>... [--json] # make its pictures from words, a shot each: "close on the guard, 3 s";
                                               # `-` reads them from standard input (set_timeline), one checkpoint
zig-out/bin/zigame timeline <dir> set <name> <path> <value>... | add <name> <list> <row>... | rm <name> <path>... [--json]
                                               # move a key, change, add or take out rows: 'keys[3].at' 2.5 (set_timeline), one checkpoint
zig-out/bin/zigame timeline <dir> strip <name> [second]... [--frames N] [--size WxH] [--out strip.png] [--json]
                                               # play it in a copy of the scene and put pictures of it on one sheet, with who is in each and
                                               # what the game heard (timeline_strip); `play <name>` says the same without pictures
                                               # docs/STORY.md -> "From the command line and the agent"
zig-out/bin/zigame effect <dir> ls | show <name> [--json]
                                               # the effects a project can play, its own and the ready ones, and one of them with its whole
                                               # file (effects) — docs/EFFECTS.md
zig-out/bin/zigame effect <dir> make "<one sentence>" [--name N] [--like fire] [--set "size=2 color=#3388ff"] [--file whole.json] [--replace] [--no-strip] [--json]
                                               # a new effects/<name>.effect.json from one sentence (make_effect, /make_effect): the nearest
                                               # ready effect, or --like, changed as the words say, or the whole file given; answers what it
                                               # changed and which words it had no use for, one checkpoint, and draws a strip of it. A name out
                                               # of the words is never one of the ready set (fire_2); --name fire takes its place
zig-out/bin/zigame effect <dir> strip <name> [--set "size=2"] [--frames N] [--seconds S] [--size WxH] [--light auto|day|dusk|night] [--motion still|swing|fly] [--lift M] [--seed N] [--simple] [--out .zigame/x.png] [--json]
                                               # an effect from its start to its end as a row of pictures on one PNG (effect_strip), with what
                                               # stands out in its numbers: nothing shows, faint, burnt out to white; --simple draws it as a
                                               # browser does
zig-out/bin/zigame effect <dir> bake <name> [--fluid F] [--sheet 8x8] [--side 128] [--start S] [--seconds S] [--out assets/effects/x.six.jpg] [--json]
                                               # one of its fluids, smoke or fire that flows, as a sheet of frames (bake_effect)
zig-out/bin/zigame effect <dir> check [name] [--json] | sprites [--json]
                                               # what is wrong with the effect files and their pictures, as `zigame check` says it (exit 1 when
                                               # one cannot be played as it is written); the built-in pictures
zig-out/bin/zigame music <dir> [mood] [--key Am] [--tempo N] [--bars N] [--intro N] [--instruments melody,bass,pads,drums,arpeggio] [--lead W] [--seed N] [--volume V] [--params <json>] [--out P] [--from P] [--json]
                                               # a looping track (make_music): in key, on the beat, an intro then a seamless loop whose
                                               # loop_start is in its import sidecar so Music loops past the intro; stereo WAV + recipe + credit
```

## Screens, input and the project's settings

```bash
zig-out/bin/zigame ui dump|lint|shots <dir> [--pane shell|chat|preview|drawer|welcome|tour|views|graph] [--scale 1|1.75|2] [--ui-scale 0.8-2] [--theme standard|high-contrast] [--state rest|hover] [--live] [--baseline <file>] [--format tree|json]
                                               # the EDITOR's own layout, measured headless: every widget with its
                                               # source line and rects, the ten layout rules over it, or a PNG per
                                               # pane. Working on editor UI? dump and lint BEFORE and AFTER, not
                                               # screenshots (docs/TESTING.md -> "The UI dump and lint"); `/ui-dump`
                                               # is the same thing in the live editor at the real display scale.
                                               # --ui-scale is the person's interface size (a SMALLER logical window
                                               # on the same physical one); --baseline runs 1.0x1.5 and 1.75x1.25 too
                                               # --live draws the game's picture in the preview (the editor's own
                                               # render) instead of "preparing preview…": for a screenshot of
                                               # anything over the picture
zig-out/bin/zigame screen <dir> ls [--json]    # every screen this game has: its file, whether it comes up on start, whether it pauses and captures
zig-out/bin/zigame screen <dir> layout [name] [--size WxH] [--language <tag>|long] [--detail] [--json]
                                               # a screen measured for a window (`on_screen_keyboard` is the engine's own
                                               # keyboard for a pad): every widget's rectangle and what it
                                               # shows, a line for each list (its rows, how many are in sight, its sort;
                                               # --detail prints every row in sight, not only the first), then the
                                               # layout findings over it (contained/overlap/clipped/
                                               # hit_target). How a screen is checked at 800x600 without a picture
                                               # (docs/UI.md -> "Measuring a screen"); exit 1 when anything is found
                                               # --language says it in one of its languages (strings.<tag>.json), or in
                                               # `long`: its own lines, longer, as a translation is
zig-out/bin/zigame screen <dir> check [name] [--size WxH]... [--language <tag>|long] [--json]
                                               # every screen (or one) at 800x600, 1920x1080, 3440x1440 and 3840x2160
                                               # (or each --size) and in every language: what is wrong, and what to write
                                               # instead (contained/overlap/clipped/letters/pad/dead_end/broken, and
                                               # as warnings hit_target/contrast). The game runs in a copy of its own and
                                               # saves nothing; exit 1 when there is an error
                                               # (docs/UI.md -> "Checking every screen")
zig-out/bin/zigame theme <dir> ls|set <clean|pixel|rounded|{json}>   # the one sheet a game's UI is styled from (project.json -> theme); an object changes only the keys it names, e.g. '{"styles": {"title": {"glow": 20}}}' (docs/UI.md -> "Styles and glow")
zig-out/bin/zigame theme <dir> fonts [--json] | fonts add <name>...   # every face a theme, style, Text or Label can name (list_fonts): sans, mono, the project's own and the ten zigame bundles; `add` copies bundled ones into assets/fonts/<folder>/ with OFL.txt and a credit (set_theme's fonts; docs/ASSETS.md -> "Bundled fonts")
zig-out/bin/zigame window <dir> ls|set <json-object>        # next-run title/size/fullscreen/vsync; partial patches, null resets a field
zig-out/bin/zigame physics <dir> ls|set <json-object>       # mode/gravity/collision matrix; partial patches, apply only while stopped
zig-out/bin/zigame audio <dir> ls|set <json-object>         # saved bus names/starting gains; null resets/removes a bus; stopped Apply
zig-out/bin/zigame rendering <dir> ls|set <json-object>     # saved post-processing fallback (camera overrides keep priority), air_quality, cloud_quality and weather_quality, and {"resolution": {"scale": 0.67}}, which draws the scene smaller than the screen (docs/RENDERING.md -> "Render scale");
                                               # {"resolution":{"quality":"auto","quality_when":"menu","frame_rate":60}} lets the window choose a level while the menu variable is on
                                               # textures: how much graphics memory textures may take, e.g.
                                               # '{"textures": {"budget_mb": 4096}}' (docs/ASSETS.md -> "Streamed textures")
zig-out/bin/zigame perf <dir> [--frames N | --replay R] [--frame N] [--scene S] [--render WxH] [--json]   # why a game is slow: the verdict, what
                                               # costs the most (the script and its line, the light, the texture, the effect)
                                               # and the next step, then the tables. Plays the saved scene (300 frames) or a
                                               # recording twice, in the slowest second of it: docs/TESTING.md -> "Why is it slow?"
                                               # The frames it stuttered at are listed with what happened in them, and --frame N
                                               # opens one: docs/TESTING.md -> "The last ten minutes"
zig-out/bin/zigame perf <dir> --memory [--frames N | --replay R] [--json]   # what holds the memory, by kind and by file, and
                                                            # what grew at every look (docs/TESTING.md → "What holds the memory?")
zig-out/bin/zigame perf <dir> ls|set <json-object>          # the budgets (project.json perf). budget_ms is one frame's, 16.6 by default:
                                               # the editor's perf overlay (tool bar chip, F3) and its chat warning hold the
                                               # game being played to it (docs/TESTING.md -> "The perf monitor").
                                               # memory_budget_mb is the memory's (GPU textures, meshes, ECS, Lua heap, decoded
                                               # audio together; none by default), warned about the same way.
                                               # effects_ms is what a picture's effects may take of the graphics card's time
                                               # (a quarter of the frame by default, 0 is no limit): kept by drawing fewer of
                                               # their particles (docs/EFFECTS.md -> "Budgets").
                                               # download_budget_mb is what the game's own files may take in a build (none by
                                               # default), which check and a build warn past. A bench holds a run to the frame,
                                               # the memory and the download
zig-out/bin/zigame network <dir> ls|set <json-object>       # how the game plays over the network (project.json net): tick_rate, lockstep's
                                               # ticks a second (60 by default; 30, 20, 15 send fewer frames while the game still
                                               # steps at 60 Hz); for state sync relevance (metres a thing is told from, 0 everywhere),
                                               # sight (only what a player could see), bytes_per_second (30000 for each client)
                                               # — get_net_settings / set_net_settings; refused while a match is live
zig-out/bin/zigame progress <dir> ls [--json] | reset   # the start scene's Levels with what the player earned in each (open, completed,
                                               # best time, best score) and their options (volumes, full screen) — saves/progress.json;
                                               # reset forgets it (a first launch). The get_progress / reset_progress tools; start_level
                                               # is a tool too (live state, no CLI) — docs/PROJECT_FORMAT.md -> "Levels and progression"
zig-out/bin/zigame strings <dir> ls|set <key> <value>|rm <key> [--language <tag>]  # strings.json: the table a game is translated by (@key); with --language, another language's (strings.<tag>.json)
zig-out/bin/zigame input <dir> ls [--json]     # the project's input map: every named action and what presses it
zig-out/bin/zigame input <dir> set <action> [--keys A,B] [--negative-keys A,B] [--mouse left] [--buttons south,dpright] [--negative-buttons dpleft] [--axes leftx,-lefty] [--kind digital|axis] [--dead-zone F] [--invert] [--scale F] ['<row-json>'] | rm <action>
                                               # rebind one action in project.json (a game binds an ACTION, never a key —
                                               # docs/PROJECT_FORMAT.md -> "Input map"); each list REPLACES that source; the rest
                                               # of its row is JSON: '{"trigger":"hold","seconds":0.4,"contexts":["on_foot"]}'
zig-out/bin/zigame input <dir> context <name> [priority=N] [on] [alone] [menus] | <name> rm
                                               # one context of the input map (input.contexts): what a button does on foot, driving,
                                               # in a menu (docs/PROJECT_FORMAT.md -> "Contexts"); on=off undoes a word
zig-out/bin/zigame input <dir> haptics on|off  # the project's rumble switch (input.haptics): off records every rumble and sends none
zig-out/bin/zigame input <dir> rumble <name> <low,high,seconds[,left,right]>... | <name> rm
                                               # a rumble pattern of the project's own (input.rumbles): beats one after the other, which
                                               # a `rumble` row, a script and `zigame rumble` then take by its name
zig-out/bin/zigame input <dir> lights off|<rrggbb>...
                                               # the colour of each player's controller, 2b7bff ff4030 (input.lights)
zig-out/bin/zigame input <dir> lost_controller pause|go_on
                                               # what happens when the controller of somebody who plays is gone (input.lost_controller)
zig-out/bin/zigame input <dir> drop_in on|off  # a controller nobody holds takes a free seat while the game plays (input.drop_in)
zig-out/bin/zigame input <dir> players <1-8>   # how many people play at this machine (input.local_players): with more than one, each controller drives its own player
zig-out/bin/zigame input <dir> controllers [--json]
                                               # this machine's controllers and the player each would drive in this project
                                               # (the `controllers` op; docs/PROJECT_FORMAT.md -> "Gamepads"), whose the keys
                                               # are, and the join screen's switch and minimum
zig-out/bin/zigame input <dir> join on|off|<1-8>
                                               # the join screen a person's Play of a 2+ player game begins on (input.join_screen): off deals the controllers instead; a number is how many
                                               # seats Start waits for (input.join_minimum) and turns it on
zig-out/bin/zigame input <dir> hands off|<prefix>[=<label>]...
                                               # one keyboard for two people (input.keyboard_hands): each hand owns the keys
                                               # its prefixed actions bind and takes its own seat on the join screen
                                               # (hands p1_ p2_=Arrows); off keeps the keyboard whole
zig-out/bin/zigame input <dir> join_actions default|<action>...
                                               # what takes a seat on the join screen (input.join_actions): default A, Start,
                                               # Enter, Space, a click; a hand presses one with its own key (light: F, J)
zig-out/bin/zigame input <dir> controls all|<action>...
                                               # which actions a player has (input.controls): the controls page and a touch
                                               # screen show these alone (controls Horizontal jump); all is every one again
zig-out/bin/zigame player <dir> ls [player=N] [--json]
                                               # what a player changed for themselves, and everything they can: their keys and
                                               # buttons, looking, timing, text size, colours, subtitles (docs/CONTROLS.md). One
                                               # file beside the saves, never the project; player 1 unless player=N
zig-out/bin/zigame player <dir> bind <control> <input> [swap|take|both] [slot=2]
                                               # another key or button for one control (J, Mouse2, west, righttrigger): one that
                                               # somebody has is refused with whose it is, until a word says what becomes of them
zig-out/bin/zigame player <dir> clear <control> keyboard|pad [slot=2] | once <control> on|off
zig-out/bin/zigame player <dir> set <option> <value> | reset [controls|options|<control>]
                                               # an option (text.size 1.5, colors deutan, one_hand left, read_aloud on), or
                                               # back to the game as it is. A change that cannot be written fails with why
zig-out/bin/zigame subtitles <dir> ls [--json] # the words of the project's sounds (subtitles.json, docs/AUDIO.md -> "Subtitles"),
                                               # and the sounds that have none
zig-out/bin/zigame subtitles <dir> set <sound> <words> [speaker=<who>] [at=<seconds>] [seconds=<seconds>] | rm <sound> [at=<seconds>]
                                               # what a sound says; at= is one line of a longer recording, seconds= how long it
                                               # stays (left out: as long as it takes to read)
zig-out/bin/zigame subtitles <dir> speaker <who> [#rrggbb] [name=<what the player reads>] | rm speaker=<who>
zig-out/bin/zigame subtitles <dir> place bottom|top
zig-out/bin/zigame colorblind <dir> <picture.png> [see=protan|deutan|tritan] [helped] [out=<seen.png>] [--json]
                                               # which colours of a picture in the project look alike to somebody who sees less
                                               # red, green or blue; see= also writes it as they see it, helped with their own
                                               # option on (docs/CONTROLS.md -> "Colours")
zig-out/bin/zigame rumble <dir> [pattern] [--strength S] [--low L] [--high H] [--left L] [--right R] [--seconds N] [--player N] [--pad N] [--json]
                                               # shake THIS machine's controller once through the `rumble` op, with a pattern (hit,
                                               # explosion, the project's own) or the motors' own strengths ("does the pad
                                               # rumble at all"; exit 1 when nothing took it). Whether the GAME rumbles is a
                                               # `rumble` trace row: `zigame events <dir> --kind rumble`, `t.rumbles()` in a
                                               # play test, the `rumble` MCP tool on the live editor (docs/PROJECT_FORMAT.md -> "Rumble")
```

## Playing, testing and measuring

```bash
zig-out/bin/zigame capture <dir> [--out p.png|folder] [--size WxH] [--camera game|editor|<bookmark>] [--replay r.replay] [--fps N] [--until N] [--no-video] [--progress]
                                               # photo mode and capture (docs/RENDERING.md -> "Capture"): one frame at any size
                                               # (3840x2160 by default) to a PNG at FULL resolution, never scaled; --replay re-runs a
                                               # recording in a second session and writes every fixed step (every second one at --fps 30),
                                               # drawn at the project's own render scale as the game is,
                                               # as frame_00001.png... with the replay's own digests, joined into capture.mp4 when
                                               # ffmpeg is on PATH ("no ffmpeg" otherwise). The MCP `capture` tool and `/capture` take
                                               # stills only; a long sequence is the person's command line.
                                               # --replay with an --out that ends in .mp4 or .avi writes that one file and no frames, with
                                               # the game's sound, 1280x720 at 30 fps unless told: the video the editor's Record makes
                                               # (.mp4 needs ffmpeg on PATH, else the .avi is written). --progress prints progress 120/300
zig-out/bin/zigame screenshot <dir> [--out p] [--size WxH] [--camera game|editor|<saved view name or slot>] [--debug colliders,triggers,...|all]
                              [--view overdraw|lights|detail|shadows|textures|hidden] [--path-traced [<samples>]]
                                               # --view draws what the picture costs in its place, and says what that shows
                                               # and what to do (docs/RENDERING.md -> "Views of what a picture costs");
                                               # --path-traced follows light's paths instead of drawing: soft shadows and light
                                               # over many bounces, in seconds a picture (256 samples a pixel by default,
                                               # 1 to 16384; docs/RENDERING.md -> "Path tracing")
                                               # --debug draws debug-draw layers over the picture (colliders, triggers,
                                               # probes, frustum, lights, audio, waypoints, contacts, chunks, hitboxes, motors, ropes, flow_field, cloth, bodies, told, shots, nav_mesh —):
                                               # how you SEE a collider that is missing, thin, grey (no
                                               # body), on the wrong layer or beside its mesh. The live layers have no CLI
                                               # door; the editor's bug chip and the MCP `set_debug_draw` / `get_debug_draw`
zig-out/bin/zigame crowd <dir> stats [--json]  # every Crowd in the scene: units alive of its capacity, spawned and died, steps, the flow
                                               # field's cells and rebuilds, mean ms per step per phase (field, hash, steer, reap), the
                                               # threads the crowds tick on — the crowd_stats op (docs/SCALE.md). Spawning, damage and
                                               # queries are live rows with no CLI: the crowd_spawn / crowd_damage / crowd_query tools,
                                               # `/crowd_*` in the chat, `zigame.crowd.*` in a script, `crowd.count(Swarm)` as a watch
zig-out/bin/zigame cloth <dir> stats [--json]  # every Cloth garment in the scene: preset, layer, particle and triangle counts, substeps,
                                               # body/self/layer contacts, exact max body & chord penetration in metres, mean fold angle
                                               # and last tick milliseconds — the cloth_stats op / `/cloth_stats` (docs/CLOTH.md)
zig-out/bin/zigame animation <dir> states <entity> [--frames N] [--json]
                                               # where a character's animation state machine is: each layer's state, clip, seconds in it
                                               # and a running cross-fade, every parameter (set or the machine's default) and the
                                               # transitions taken with the `when` that took each. The scene opens stopped, so --frames N
                                               # plays it N frames first (from a snapshot) — the animation_states op / `/animation_states`
                                               # (docs/RENDERING.md -> "State machines")
zig-out/bin/zigame animation <dir> graph <entity|file> [--out g.png] [--frames N] [--scale S] [--json]
                                               # the machine drawn as the editor's state graph, to a PNG: a box per state, an arrow per
                                               # transition with its `when`, Any-state arrows apart; a character (a number) as it is after
                                               # --frames N of play, lit, with its parameters and last events; a file as it starts. Prints the
                                               # path (default .zigame/graphs/<name>.png), size, counts, overlaps (0: nothing crosses) and
                                               # where each layer is — the animation_graph op / `/animation_graph` (docs/EDITOR.md -> "The state graph")
zig-out/bin/zigame limbs <dir> [--seconds N] [--json]  # every LimbIk limb in the start scene: its mode, whether it is planted, reach
                                               # (over 1 is out of reach), gap to its goal, contact drift in mm per frame, palm or
                                               # sole angle to the surface and the contact's distance from it — the limb_stats op /
                                               # `/limb_stats` (docs/RENDERING.md → "Limb IK"). --seconds N plays that long headless
                                               # first; without it the limbs are listed as the scene has them, nothing measured
zig-out/bin/zigame nav <dir> report [--entity <id>] [--at x,y,z] [--radius M] [--frames N] [--out map.png] [--floor Y] [--json]
                                               # the ground agents can walk on: for each size of NavAgent its square metres, in how many
                                               # pieces it is, the jumps, drops, ladders and doors between them, and every agent that can't
                                               # get where it is sent, with the reason and what would make a way. The scene opens stopped,
                                               # so every way of every agent is tried; --frames N plays it first and tells how they do.
                                               # --at and --radius name a part of a big level, --out draws the ground from above, --floor
                                               # one storey of it. Where many can't get there the first are told why, and --entity asks
                                               # about one of the others — the nav_report op / `/nav_report` (docs/NAVIGATION.md → "Seeing it")
zig-out/bin/zigame nav <dir> route <id|x,y,z> <id|x,y,z> [--entity <id>] [--radius M] [--height M] [--jump-far M] [--jump-up M] [--drop M] [--out map.png] [--floor Y] [--json]
                                               # the way from one place or entity to another, corner by corner with how each is reached,
                                               # or why there is none: for the entity it begins at; from a place for --entity, or for a
                                               # body of the size and the jumps named — the nav_route op / `/nav_route`
zig-out/bin/zigame ragdolls <dir> [--seconds N] [--json]  # every character of the start scene that can fall (a Ragdoll): what carries
                                               # it, its state, the side it lies on, whether it lacks the room to get up, its model, the
                                               # body it falls with (a file or a fitted one), parts and weight, the clips it gets up by;
                                               # exit 1 when one can't fall, and why — the ragdoll_stats op / `/ragdoll_stats`
                                               # (docs/PHYSICS.md → "A character that falls"). --seconds N plays that long headless first
zig-out/bin/zigame body <dir> make assets/x.glb [--mass KG] [--force] [--json]
                                               # fit a physics body to a skinned model, any skeleton, and save it beside the model as
                                               # assets/x.glb.body.json: a shape, a joint and a weight per stretch of it, one checkpoint —
                                               # the make_body op / `/make_body`. A body that is there is kept unless --force.
                                               # Limbs past the 32 parts a body has go stiff, and it says how many
zig-out/bin/zigame body <dir> show assets/x.glb [--json]
                                               # what it is: a line per part (size, weight, how far its joint bends), then each mistake
                                               # in the file with its line; exit 1 when a row does nothing — the get_body op / `/get_body`
                                               # (docs/PHYSICS.md → "A body from a skeleton")
zig-out/bin/zigame net simulate <dir> [--peers N] [--players N] [--host-idle] [--model lockstep|rollback|state_sync] [--latency MS] [--jitter MS] [--loss P] [--seconds N] [--seed N] [--shots N] [--json]
                                               # N sessions of the project in THIS process through a simulated network (one seed: the same run
                                               # everywhere), random inputs per player, in lockstep or rollback: in sync, or the first desync
                                               # tick; rollbacks, stalls, bytes/s; exit 1 out of sync. state_sync: per client bytes/s, corrections
                                               # (max, mean cm), interpolation delay, pops, the actions its player started (confirmed, taken back,
                                               # still open), and the host-replay + stream checks; --players adds bot
                                               # slots, --host-idle leaves the host's own slot to a bot. --shots N lists the host's last judged
                                               # blows (net.fair_hits; `judged_shots` for a live host). The `net_simulate` tool and `/net_simulate`
                                               # are the same op — how the agent verifies netcode with no second machine (docs/NETWORKING.md)
zig-out/bin/zigame net told <dir> [--player N] [--entity ID] [--max N] [--seconds N]   # state sync: which player is told of which
                                               # Replicated thing, and why not of the rest (others', too far, another room, out of sight);
                                               # --seconds N plays that long first (lines of sight count only while it plays). The
                                               # `who_is_told` tool and `/who_is_told` (docs/NETWORKING.md → "Who is told")
zig-out/bin/zigame net host <dir> [--port N] [--ws-port N] [--model M] [--players N] [--delay N] [--headless] [--seconds N]   # host a match over UDP
                                               # (4242); --ws-port N also takes WebSocket joiners (a browser page, ?join=ws://<host>:N) into
                                               # the same match, plain ws:// (wss:// through a TLS proxy); 0 picks a free port, both are printed,
                                               # and under them what the others type: this machine's own address and the port.
                                               # The window (or --headless) waits for --players, then runs; a digest line every 5 s of ticks in the log
zig-out/bin/zigame net join <dir> <host:port|ws://host:port> [--model M] [--delay N] [--headless] [--bot [--seed N]] [--seconds N]   # join one over UDP, or
                                               # over WebSocket by its ws:// URL (an address without its port is refused; same project; it plays the host's model, which the
                                               # host names as it lets it in, so a join line names none; --model names one, refused by a host on another). The
                                               # person's commands; no tool hosts or joins on its own (`allow_game_network` opens only what the
                                               # game asked in the agent's run, on the person's yes; docs/PRIVACY.md); `net_status` / `/net_status`
                                               # reads the live match (players, rtt, tick, rollbacks or stalls, a desync tick, bytes a second).
                                               # --bot presses a seeded random walk instead of the keys; a state-sync client ends with a
                                               # `state sync:` line (corrections, max and mean cm, snapshots, bytes/s received, DESYNC)
zig-out/bin/zigame serve <dir> [--port N] [--ws-port N] [--bind ADDR] [--max-players N] [--seconds N]   # a dedicated server (also `net serve`): state
                                               # sync with no player of its own, headless, 1 … 16 joiners who come and go, UDP --port (4242) on
                                               # --bind (0.0.0.0); --ws-port N takes browser pages (?join=ws://<server>:N) and
                                               # ws:// bots on that TCP port of the same interface, in the same match (0 a free one);
                                               # prints the addresses to join, a `server:` line every 10 s and `server done:` at
                                               # the end (players, bytes/s each way, tick p50/p99/max µs). The person's command, never a tool
                                               # (docs/NETWORKING.md -> "A dedicated server"). `zigame-server serve` is the same with no
                                               # graphics code (`tools/zig build server`; docs/NETWORKING.md -> "The container")
zig-out/bin/zigame fighter <dir> frames <assets/x.moves.json> [--move NAME] [--json]
                                               # a fighter's frame data from its moveset AND measured by playing each move
                                               # (the fighter_frames op/tool, /fighter_frames); exit 1 when one differs — docs/FIGHTING.md
zig-out/bin/zigame planet <dir> stats [--json]              # every Planet / TerrainVolume: chunks per level, triangles, builds and their
                                               # cost, edits, collision bodies, the digest (docs/PROCGEN.md)
zig-out/bin/zigame planet <dir> regenerate <id> [--at x,y,z] [--radius R]   # drop the generated chunks (in a region, or all) and build them again
zig-out/bin/zigame planet <dir> dig|fill|smooth <id> --at x,y,z [--radius R]   # one edit, appended to the edit log file and the scene saved; exit 1 when it could not be
zig-out/bin/zigame copies <dir> ls <id> [--at x,y,z] [--radius R] [--limit N] [--json]   # the copies of a ModelScatter: how many its .places file has, and where they
                                               # stand, in metres and degrees of the level; with --at the nearest first (docs/RENDERING.md)
zig-out/bin/zigame copies <dir> place <id> --at x,y,z [--standing] [--turn D] [--scale S]   # one more, turned D degrees about up and S times its size; --standing: the point
                                               # is on the ground and the model stands on it. Makes the file when there is none, one checkpoint
zig-out/bin/zigame copies <dir> remove <id> --at x,y,z [--radius R]   # the one the point is on, or the nearest within 2 m; with --radius every one within it
zig-out/bin/zigame test <dir> [tests-dir | tests/file.lua] [--filter X] [--scene S] [--json] [--junit p] [--update-golden] [--no-new-golden] [--no-pictures] [--no-native]   # the project's tests/*.lua play tests,
                                               # a long suite's files side by side; --scene: the scene each file starts from; --no-pictures: a test that asks about a picture is skipped, never passed; --no-new-golden: so is one whose golden is not there yet; --no-native: no native code
zig-out/bin/zigame play-look <dir> "<moment>"... [--size WxH] [--sheet] [--out p] [--json]      # play a list of moments from the start and picture each (docs/TESTING.md ->
                                               # "Play and look in one call"): "90 up:hold", "25 jump", "jump until=landed look=game,editor
                                               # read=Hero.Transform.position name=landed perf"; look=none needs no GPU; --sheet: one labelled
                                               # sheet; --out shots/run is shots/run-1.png...; exit 1 when a moment failed. The `play_look` tool
zig-out/bin/zigame events <dir> [--since N] [--kind K] [--entity N] [--max N] [--json]          # the event trace the last run left in .zigame/events.jsonl
zig-out/bin/zigame bench <dir> [--scene S] [--frames N] [--render WxH] [--runs N] [--compare] [--write-baseline] [--baseline file.json] [--reason TEXT] [--chrome-trace out.json] [--json] # frame time by system, headless;
                                               # --render draws each frame too, and prints the GPU's time pass by pass
                                               # (docs/TESTING.md -> "GPU time, pass by pass");
                                               # --chrome-trace also writes every frame as a timeline (Perfetto / chrome://tracing);
                                               # --runs keeps each timing's best of N; a baseline (bench/baseline.json or --baseline) records the
                                               # machine, build and scenario, so another machine's gates the counts only and another build's or
                                               # scenario's is refused (exit 1) — docs/TESTING.md;
                                               # the last lines hold it to the budgets of project.json (perf): OVER BUDGET says what
                                               # is passed and what to do, and leaves the exit code alone
zig-out/bin/zigame snapshot <dir> <name>|ls    # save the live world to snapshots/<name>.json, or list what is there
zig-out/bin/zigame replay <dir> ls             # the recordings in replays/ (frames, seed, scene); run one with `run --replay`
zig-out/bin/zigame run <dir> [--headless] [--seconds N] [--language <tag>] [--record out.replay] [--replay in.replay [--watch]] [--until N] [--digest] [--trace out.jsonl] [--chrome-trace out.json]
                                               # the project standalone: a window, the game camera, keys to scripts; Esc opens the game's pause
                                               # menu, or quits a game with none, and does nothing on a title screen (its Quit button quits);
                                               # --record writes a .replay of the session, --replay re-runs one headless and --digest
                                               # prints a state digest per frame so two runs compare in one number (docs/TESTING.md).
                                               # Every output path (--trace, --record, --chrome-trace) is absolute, or relative to the
                                               # PROJECT (not the shell), and may not climb out with `..` — the rule `screenshot --out` has.
                                               # --replay is the `replay` op: it runs in a SECOND Session on the same project, so a
                                               # live world (the editor's, a `zigame mcp` host's) is never touched by reproducing a bug;
                                               # a recording another zigame made is played by that version when it is on this computer
                                               # (docs/TESTING.md -> "Who plays a recording"; --this-engine plays it on this one);
                                               # --replay --watch instead plays it in THIS window in real time and ends on the same final
                                               # digest. Every 5 s the window logs its pacing line (frame intervals, steps per frame, how
                                               # evenly the picture moved — docs/RENDERING.md -> "Smooth motion")
```

## History

```bash
zig-out/bin/zigame checkpoint <dir> <summary> [--picture <p.png>|game|editor|<saved view>]
                                               # save the open scene and commit the project; --picture is what the History list
                                               # shows for it (docs/HISTORY.md → "Pictures")
zig-out/bin/zigame undo <dir>                  # git revert of the last `agent:`/`edit:`/`merge:`/`upgrade:` checkpoint + scene reload
zig-out/bin/zigame redo <dir>                  # revert that revert: put back what undo took away (Ctrl+Y)
zig-out/bin/zigame history [dir] [--limit N] [--json]                                    # the checkpoint list (docs/HISTORY.md)
zig-out/bin/zigame start-history [dir] [--json]                                          # a project without a history (made while Git was not installed) gets one: what is in
                                               # its folder now is the first checkpoint, but for what can hold keys, which it names
                                               # (docs/HISTORY.md → "A project without a history")
zig-out/bin/zigame trail <dir> [--since N] [--json]                                       # what the person changed in this copy, the agent's `edit_trail` (docs/HISTORY.md → "The edit trail")
zig-out/bin/zigame rollback <dir> <id>|--latest (--delete|--keep-aside) (--save-first|--discard) [--json]
                                               # restore an older checkpoint's tree as a NEW commit; prints the plan and
                                               # REFUSES (exit 2) without the flags it asks for — the second run is the confirmation
zig-out/bin/zigame version [dir] save <name> [--at <id>] | list | delete <name> [--json]  # named versions (tags v/<slug>)
zig-out/bin/zigame fork [dir] new <name> [--from <id>] | list | switch <name> (--delete|--keep-aside) (--save-first|--discard) | main <name> | compare <a> <b> [--json]
zig-out/bin/zigame aside [dir] list [--json] | restore <id> [--json] | delete <id> [--json]
                                               # files a rollback kept instead of deleting, what Discard threw away and what no
                                               # checkpoint held, and what each set takes; a set stays until you restore or
                                               # delete it (docs/HISTORY.md → "What is in no checkpoint")
```

## Packages and project tools

```bash
zig-out/bin/zigame add [dir] <git-url|/abs/repo|zigame:<name>>[#rev] [--rev R] [--json]
                                               # fetch a package into packages/<name>/ at a pinned commit and record name, url, rev,
                                               # content hash in project.json (one edit: checkpoint; the add_package tool asks first)
zig-out/bin/zigame packages [dir] ls [--json] | add <url> | update <name> [--rev R] | rm <name> [--force]
                                               # the project's packages: state (ok/modified/missing/invalid/unrecorded), what each
                                               # offers; update re-fetches (and puts a hand-edited one back); rm refuses while used
zig-out/bin/zigame tool <dir> ls [--json] | <name> [json]   # the project's own tools (tools/*.lua register_tool): list them, or
                                               # run one as the person (no approval; a change is one edit: checkpoint)
```

## Packaging and publishing

```bash
zig-out/bin/zigame build <dir> [--out <path>] [--name X] [--single-file] [--mac-app] [--targz] [--installer] [--deb] [--target <os-arch>]   # package: dist/<Name>/{<Name>.exe, game/, zigame-launch.json}; the flags add a self-unpacking exe, a .app, a Linux tarball, an Inno script — docs/PACKAGING.md
                                               # native code (src/root.zig) is built into game/.native/ only for a trusted folder (--trust or the question; else refused)
zig-out/bin/zigame build <dir> --web [--wasm <path>]   # the browser build: dist/<Name>-web/{index.html, zigame.js, zigame-ui.js, zigame-typing.js, zigame-touch.js, zigame-audio.js, zigame-net.js, zigame-webgpu.js, wgpu-layout.js, fonts/, zigame.wasm, game.tar}
                                               # + dist/<Name>-web.zip (index.html at its root: itch.io's HTML5 upload); the module is --wasm, ZIGAME_WEB_WASM, or
                                               # web/zigame.wasm beside zigame's folder (`zig build web`), else the browser module this engine pins (downloaded once; size, sha256 and WebAssembly checked); /publish's "Web" target zips it into a release (html5) — docs/PACKAGING.md -> "Web"
                                               # a project with native code (src/root.zig) has it LINKED into zigame.wasm: the pinned Zig, the engine archive web/libzigame-web.a beside the module (else the one the engine pins, downloaded once and checked), a trusted folder (--trust or the question) — docs/WEB.md -> "Native code"
                                               # each artefact is built from a bundle for ITS platform: another platform's
                                               # comes from the pinned runtime (--target <os-arch> does it for the bundle
                                               # itself, into dist/<os-arch>/<Name>/), and ISCC / hdiutil / appimagetool are
                                               # RUN when present (ZIGAME_ISCC etc., PATH, their install folders) — else one
                                               # line names the tool and where to get it ("Cross-packaging", "Platform tools")
zig-out/bin/zigame runtimes [ls [--json] | fetch <windows-x86_64|linux-x86_64|macos-aarch64|all>]
                                               # the other platforms' zigame launchers this engine pins (src/package/runtimes/
                                               # <engine>.json: url, size, sha256), cached per user and re-hashed on every use;
                                               # the pin is EMPTY until an engine release is cut (.github/workflows/release.yml)
zig-out/bin/zigame engine [ls [dir]] [--refresh] [--json]   # the zigame versions kept side by side: released, here, the one a project runs on
                                               # and a newer fix for it (offered, never taken); asks nobody; --refresh reads the signed
                                               # list of releases first (docs/PACKAGING.md -> "Engines kept side by side")
zig-out/bin/zigame engine fetch <version>      # download that version from its release, check its size and SHA-256, keep it beside the
                                               # others; exit 1 when nothing was kept. The agent's fetch_engine asks you every time
zig-out/bin/zigame engine keep <dir>           # copy the version the project runs on into its .zigame/engine/, so it opens with no
                                               # network; says the bytes it takes; in no checkpoint and no packaged game; downloads nothing
zig-out/bin/zigame upgrade <dir> [--to <version>] [--try] [--json]
                                               # try the project on this zigame (or --to) on a copy first: the project's own engine
                                               # and this one each play the copy (scene pictures, screen layouts, play tests,
                                               # replays, a short bench); the copy's files are brought forward a version at a time;
                                               # every difference is printed, the worst first; then it is taken as ONE checkpoint,
                                               # `upgrade: <old> → <new>`, that `zigame undo` reverts. --try stops before taking it.
                                               # An old engine not on this computer is not fetched: the report is one-sided
                                               # (docs/PACKAGING.md -> "Upgrading a project"). Exit 1 when the try could not go on, with
                                               # what stopped it, or when it is refused. The agent's upgrade_project asks you
zig-out/bin/zigame upgrade <dir> again|report|take|leave [--json]
                                               # the try's next step: again plays the copy again after a fix made in it, report
                                               # prints what it found, take writes it into the project (refused while the game plays
                                               # or when a file it changes was changed in the project since), leave deletes the copy.
                                               # again and take exit 1 when no upgrade is being tried
zig-out/bin/zigame behaviour <dir> [ls] [--json]
                                               # what this zigame does otherwise than an older one with the same game: each change by
                                               # name, whether the project has it, and what both ways do. An upgraded project keeps the
                                               # old way until you turn one on (docs/PROJECT_FORMAT.md -> "Behaviour")
zig-out/bin/zigame behaviour <dir> on|off <name|all> [--json]   # turn one, or all, on or off as ONE edit: checkpoint
zig-out/bin/zigame saves <dir> [ls] [--json]   # the project's saved games, the newest first
zig-out/bin/zigame saves <dir> keep <slot|progress> [--name <name>]   # copy one to tests/saves/ as a sample every later version
                                               # has to open (docs/PROJECT_FORMAT.md -> "Sample saves")
zig-out/bin/zigame saves <dir> check [<name>] [--json]
                                               # load each sample as a player's game does, let the scripts bring it forward
                                               # (zigame.save.on_load), and say what is lost; exit 1 when one does not load whole
zig-out/bin/zigame publish-workflow <dir> [--targets windows-x86_64,linux-x86_64,macos-aarch64] [--sign] [--force] [--json]
                                               # "Publish from GitHub" (the write_publish_workflow op/tool): writes
                                               # .github/workflows/zigame-publish.yml — on every v* tag, one job per PINNED
                                               # platform builds with that platform's tools and attaches to the release; one
                                               # edit: checkpoint; refused while the pin is empty; the tool never --force-s.
                                               # --sign: Windows/macOS sign on the runner from repository secrets the person
                                               # sets with `gh secret set` (the file only NAMES them; docs/PACKAGING.md ->
                                               # "Signing on GitHub"); `zigame build` itself signs there, so the order holds
zig-out/bin/zigame runtimes pin <tag> --out src/package/runtimes/<engine>.json
                                               # maintainers, after release.yml ran on a v* tag: download the release's
                                               # runtimes.json, every runtime, its browser module and engine archive, re-check each (size, sha256, format), write the pin; `zigame runtimes` lists web and web_archive lines when the pin names them
zig-out/bin/zigame runtimes bundle [--out <dir>] [--signed <folder>]   # maintainers (release.yml on each runner): THIS zigame as the download a person installs,
                                               # into --out (default downloads/): zigame.app (macOS; tools/mac/make_dmg.sh -> .dmg),
                                               # zigame-windows-x86_64.zip, zigame-linux-x86_64.tar.gz + zigame.AppDir (appimagetool
                                               # -> .AppImage); each with LICENSE + THIRD_PARTY_NOTICES.md, none with a launch file,
                                               # so each opens the editor (src/package/editor_downloads.zig); --signed zips the
                                               # zigame/ folder that a bundle left on Windows again, its zigame.exe signed since
zig-out/bin/zigame signing ls [--json] | set <json-object> | test [--json]   # code signing on THIS machine (%APPDATA%\zigame\signing.json, never a project):
                                               # a store thumbprint or a .pfx + the NAME of its password variable, a macOS Developer ID +
                                               # notarytool profile. `build` then signs AFTER the single file's payload is appended; unset is
                                               # a report line. `test` signs a scratch program and verifies it (signtool verify /pa,
                                               # codesign --verify): passed / untrusted / failed / not_set_up / not_here, exit 0 only on passed.
                                               # In the editor: Settings -> Code signing (no password field, Test). The agent's
                                               # doors: `get_signing` (reads), `set_signing` and `test_signing` (each ASKS the person —
                                               # requires_user_interaction; `set_signing` never takes a tool path, `signing.agentProblem`)
zig-out/bin/zigame publish <dir> [--bump none|patch|minor|major|<version>] [--upload] [--butler <path>] [--json]
                                               # a RELEASE: the version bumped through the metadata op, the changelog of
                                               # checkpoint captions since the last release prepended to CHANGELOG.md, ONE
                                               # `edit: Release <v>` checkpoint, every publish.targets build in dist/releases/<v>/
                                               # (the Windows single .exe with icon + version, a share .zip, the signed latest.json),
                                               # the tag v<v> (not v/<slug>). --upload then runs `butler push --json` (the person's:
                                               # no MCP tool; prints each channel's build number); `ls|set <json>|plan|upload [v]|connect`
                                               # are its other actions — connect installs butler from itch.io (checked, into the per-user
                                               # tools folder, never PATH) and runs `butler login` in the terminal — docs/PACKAGING.md
                                               # -> "Publishing from the editor", "Connect itch.io". In the editor: `/publish`
```

## The browser build and its checks

docs/WEB.md is the reference; `web-check` runs whenever the core tier changes.

```bash
./tools/zig build web-check                    # compiles the browser-clean tier (src/core_web.zig) for wasm32-freestanding and asserts zero imports, and the whole
                                               # web game as far as the compiler's errors go (no module) — docs/WEB.md
./tools/zig build mac-check                    # compiles AND links the core tier's tests for aarch64-macos, never runs them: the macOS check a non-Mac can make
                                               # (no Apple SDK; miniaudio's CoreAudio left out of that one build) — docs/RENDERING.md -> "The surface, per platform"
./tools/zig build web                          # the game for the browser: zig-out/web/zigame.wasm, a wasm32-wasi reactor exporting the zigame_web_* ABI, Jolt in
                                               # single-threaded (-Dweb-jolt=false leaves it out and refuses a 3D-physics project) — docs/WEB.md
                                               # and the engine archive zig-out/web/libzigame-web.a it is linked from, which `zigame build --web` links a project's src/ into
./tools/zig build web-test                     # the core tier's browser tests (src/core_wasi_tests.zig) compiled for wasm32-wasi and run under Node's WASI (needs node 22+) — docs/WEB.md
node tools/web/digest_check.mjs --template top_down_2d                # the web module is the same game: its digest equals `zigame run --replay --digest` on every frame — docs/TESTING.md
node tools/web/play_check.mjs --template top_down_2d                  # the same recording through the real page in headless Chrome: real key events, the world drawn every frame, frame 0 vs `zigame screenshot`
node tools/web/native_check.mjs [--chrome <path>] [--no-browser]  # a project's own Zig in the browser: the top-down template with the example's src/root.zig, built with --web, every digest equal to native, a no-system control, then play_check on the linked module — docs/WEB.md -> "Native code"
node tools/web/serve.mjs <project>             # play a project in a browser tab at http://127.0.0.1:8080/?project=game (web/index.html + zig-out/web/zigame.wasm + the project's loose files) — docs/WEB.md -> "The page"
node tools/web/gate.mjs [--wasm <module>]      # the browser gate over the PACKAGED folder: zigame build --web of the unmodified top-down template, served, played in
                                               # headless Chrome — live input, real time, 120 manual steps, every digest of the fixture recording equal to native,
                                               # a save read back as Continue after a reload, and sound (audio_check.mjs); the stand-in module when zig-out/web/zigame.wasm is not built — docs/WEB.md
node tools/web/firefox_check.mjs [--firefox <path>]   # the same gate in headless Firefox over WebDriver BiDi (tools/web/bidi.mjs, no npm); Firefox from
                                               # `npx --yes @puppeteer/browsers install firefox@stable --path .zig-cache/web-browsers` (a download, nothing installed);
                                               # headless WebGPU needs two prefs bidi.mjs sets — docs/WEB.md -> "Browsers"
node tools/web/safari_check.mjs [--driver <path>]   # the same gate in Safari over classic W3C WebDriver (tools/web/webdriver.mjs, no npm): safaridriver on a Mac,
                                               # started in the person's session by tools/mac/in_session.sh (Safari opens a real window; Develop -> "Allow Remote
                                               # Automation"); elsewhere chromedriver ($CHROMEDRIVER, --chrome <browser>) — docs/WEB.md -> "Safari"
node tools/web/webkit_probe.mjs [--site <dir>] # what Playwright's WebKit (NOT Safari) offers: navigator.gpu, an adapter, and what the packaged page says there
node tools/web/audio_check.mjs [--wasm <module>]   # the web game's sound in headless Chrome: a looping tone packaged with build --web waits for a key (autoplay), then plays
                                               # through the AudioWorklet at its loudness with the lead held; same digest with and without sound; a streamed Music track
                                               # still sounding after 4 s; a silent game plays zeros — docs/WEB.md -> "Sound"
node tools/web/net_check.mjs [--example afterimage|--template <t>] [--model lockstep|rollback] [--unit]
                                               # a page joins a native host over WebSocket, offline under `unshare -rn` (its header): the page's side against fakes,
                                               # then `zigame net host --headless --ws-port 0` + headless Chromium `?join=ws://127.0.0.1:<port>`: join time, equal
                                               # digests both sides, the page's message when the host stops — docs/WEB.md -> "Joining a match"
node tools/web/net_check.mjs --module [--serve] [--bots <n>] [--ticks 660] [--again <ticks>] [--project <dir>]
                                               # the same without a browser: Node plays the page's module (net_module.mjs) in a whole match; its digests are the
                                               # host's and the bots', no DESYNC, and how much memory it took; --again: the game begins its level again that often
node tools/web/embed_check.mjs [--wasm <module>] [--zip <-web.zip>] [--only run,focus,keys,saves,allow,profiles]
                                               # the game as itch.io serves it: the ZIP `zigame build --web` writes, unpacked in memory onto a CDN-like origin, embedded
                                               # by a game page on ANOTHER site in a 960x600 iframe behind "Run game" (itch's allow= list, its 100 ms focus, its
                                               # fullscreen button); keys only once focused ("Click to play" when not), saves across a reload in the partitioned
                                               # storage, blocked cookies / site data, a denied Gamepad API — docs/WEB.md -> "On itch.io"
node tools/web/page-tests.mjs                  # the page's runtime (web/zigame.js) under Node: game.tar, the WASI shim, the stand-in's std.Io calls over it, input, the loop,
                                               # sound (fake AudioContext + the worklet), what an embed refuses (storage, the Gamepad API, the keyboard), the faces, the canvas formats
node tools/web/check.mjs                       # the WebGPU bridge: layouts current, every wgpu import implemented with its arity, then headless Chrome runs
                                               # a small wasm program and the engine's WorldRenderer through web/zigame-webgpu.js and compares the frame with
                                               # `zigame screenshot` (needs zig-out/bin/zigame, Node 22, Chrome/Edge with WebGPU) — docs/WEB.md -> "The WebGPU bridge"
node tools/web/check.mjs --no-browser          # the layouts and the imports alone, as GitHub runs it: no Chrome, no graphics card, no zigame
node tools/web/gen-wgpu.mjs [--check]          # regenerate src/web/wgpu.zig + web/wgpu-layout.js from the pinned webgpu.h (after a zwgpu bump)
```

## The agent CLIs

A whole editor turn without a paid one is a
gate's stand-in (docs/TESTING.md).

```bash
tools/zig build agent-probe -- approve [--deny] --provider codex --exe <codex> --fake-model <url>   # the approve round trip through the REAL Codex CLI
                                               # against `codex_fake_model.mjs serve --script lua|fetch` (CODEX_HOME set to the home it prints)
tools/zig build agent-probe -- chat|stream|interrupt --provider codex --exe <codex> --fake-model <url> [--transport app-server|exec] [--multi-agent]
                                               # a whole turn through the REAL Codex CLI against `serve --script collab|stream`: `stream` checks
                                               # the reply came in pieces over time; app-server (the default) streams, exec (what an untrusted
                                               # folder runs) does not; --multi-agent turns on Codex's sub-agent tools for `collab`
tools/zig build agent-probe -- approve [--deny] --provider gemini --exe <gemini> --fake-model <url>   # the same through the REAL Gemini CLI against
                                               # gemini_fake_model.mjs serve (HOME set to the home it prints; Part III §6)
tools/zig build agent-probe -- chat|approve|stream|interrupt [--deny] --provider antigravity --exe <agy> --fake-model <url> --home <home>
                                               # whole turns through the REAL Antigravity CLI against antigravity_fake_model.mjs, which prints
                                               # the url and the home: an engine tool, a file and a command that ask, a reply in pieces, a stop
tools/agent_probe.sh                           # the REAL Claude Code CLI through the agent host, recording the protocol (costs API money)
node tools/agent/codex_fake_model.mjs plan|mcp|escalate|destroy|lua|fetch|stream|collab|codemode [--allowlist] [--approve-for-me --hook]
                                      [--reply allow|deny] [--app-server] [--multi-agent] [--code-mode]
                                               # the real Codex CLI against a scripted model (no login, no model call, scratch CODEX_HOME):
                                               # re-captures src/agent/fixtures/codex_*.jsonl after a Codex bump (--app-server: the
                                               # JSON-RPC transport the editor uses; stdout-times.txt says whether the reply streamed)
node tools/agent/gemini_fake_model.mjs <scenario> --gemini <bundle/gemini.js> [--out DIR]
                                               # the real Gemini CLI against a scripted model (no account, scratch HOME): re-captures
                                               # src/agent/fixtures/gemini_*.jsonl after a Gemini bump
node tools/agent/antigravity_fake_model.mjs [--out DIR] [--script quota|denied|nomodel]
                                               # a stand-in for Google's model and a scratch home for agent-probe (no account); --script: how a
                                               # turn fails. What the CLI printed is in zig-out/agent-probe/<mode>.jsonl
```

## The design system

A sibling clone in its own repo (AGENTS.md → "One build, six repos").

```bash
cd ../dvui-ds
../zigame/tools/zig build test          # widget unit tests
../zigame/tools/zig build screenshots   # headless CPU-rasterised PNGs → ds-screenshots/
../zigame/tools/zig build example       # storybook window
```
