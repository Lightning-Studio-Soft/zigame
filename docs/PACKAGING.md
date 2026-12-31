# zigame — Packaging

How a project becomes something someone can double-click. Code: `src/package/`
(`bundle.zig` the build, `launch.zig` the launch file, `name.zig` the name rule,
`signing.zig` the signing hooks, `pe_signature.zig` the signature a copied launcher loses,
`prune.zig` old unpacked versions,
`console_log.zig` the quiet console, `single_file.zig` the one-file build and its
first-run unpack, `archive.zig` the tar it travels in, `update.zig` + `manifest_sign.zig`
the auto-updater; then the platform packagers `mac_app.zig`, `targz.zig`, `linux.zig`,
`inno.zig` over the shared `tree.zig`; `runtimes.zig` the other platforms' launchers and
`platform_tools.zig` the tools that finish each artefact; and a release's pieces,
`publish_version.zig`, `publish_changelog.zig`, `publish_zip.zig`, `publish_butler.zig`,
behind `src/ops/publish_ops.zig`), the CLI in `src/cli/commands.zig`, the loop in
`src/runtime/standalone.zig`. Every rule below is covered by a test in
`src/package/package_tests.zig`, `src/package/platform_tests.zig`,
`src/package/update_tests.zig`, `src/package/runtimes_tests.zig` or
`src/package/platform_tools_tests.zig`, all of which run in the fast `zig build test`.

```
zigame build <dir> [--out <path>] [--name X] [--target <os-arch>] [--single-file]
                   [--installer] [--mac-app] [--targz] [--deb]
zigame build <dir> --web [--wasm <path>] [--out <path>] [--name X]   # the browser build ("Web" below)
zigame signing ls [--json] | set <json-object>      # this machine's code signing, never a project's
```

## What it produces

```
<out>/<Name>/
  <Name>.exe            a copy of the zigame executable that built it (no .exe on Linux/macOS)
  zigame-launch.json    what it plays and in what window
  CREDITS.md            whose work it uses, on what terms: generated from credits.json when the project
                        credits anything (docs/ASSETS.md -> "Credits and licences")
  THIRD_PARTY_NOTICES.md  the licences of what the executable is built from ("Licences and notices")
  zigame-LICENSE.txt    zigame's own licence
  game/
    project.json
    scenes/  scripts/  assets/   and every other project file
    .native/zigame-native.dll    only for a project with native code ("Native code" below)
```

`--out` names the **parent** folder (default `<dir>/dist`), so the bundle is
`<dir>/dist/<Name>` unless you say otherwise. The command prints the folder, the size of
each part and a total:

```
$ zigame build zig-out/p6
packaged p6 into D:\games\p6\dist\p6
  p6.exe  49.2 MB
  game/  3 files, 3.5 KB
  zigame-launch.json  1280x720
  7 files, 49.5 MB in total
next: run p6.exe from that folder, or zip the folder to hand it to someone
```

(49 MB is a **Debug** build of the engine; a `ReleaseFast` one is the size to quote.)

There is **no compilation step**: the engine binary already carries the renderer, the
scripting runtime and the standalone loop, so packaging is a validated copy. Two
consequences worth knowing:

- the copy is the binary that ran the command, less its debug information ("Debug
  information" below) — same OS, same architecture,
  same build mode (a `Debug` build packages a `Debug` game; build with
  `-Doptimize=fast` for anything you hand to a player) — unless `--target` names another
  platform, which ships that platform's pinned ReleaseFast runtime instead
  ("Cross-packaging");
- packaging is fast and the bundle needs no toolchain on the machine that runs it.

The one exception is a project with **native code** (`src/root.zig`): its
library is compiled for the bundle — see "Native code" below. The player's machine still
needs no toolchain.

## Debug information

**A packaged game ships without the engine's debug information**.
A Linux zigame carries its DWARF inside the executable, and the copy in the bundle loses it:
every `.debug*` section goes, everything a player's machine loads stays byte for byte at the
same addresses, and the symbol table stays (`src/package/strip.zig`). It happens once, on the
bundle's copy, before the stamp, the single file's payload, the update artefact and signing,
so all of them ship stripped; the binary that ran the command and a cached runtime are never
written. The build says what it did:

```
$ zigame build Measure
packaged Measure into …/Measure/dist/Measure
  Measure  47.5 MB
  debug information removed: 133.1 MB ("publish": {"keep_debug_symbols": true} in project.json keeps it)
```

Measured on Linux x86_64 with the ReleaseFast zigame (the `platformer` template):

| | Stripped (default) | `keep_debug_symbols: true` |
| --- | --- | --- |
| the launcher | 49,800,072 bytes (47.5 MB) | 189,400,112 bytes (180.6 MB) |
| the single file | 49,882,056 bytes | 189,482,096 bytes |

Both start and run (`--headless --seconds 2`). **Windows and macOS have nothing to remove**:
a Windows zigame keeps its debug information in `zigame.pdb` beside it, which is never
copied, and a macOS one leaves it in the build machine's object files (the Mach-O is also
signed, so it is never rewritten). An ELF the stripper does not understand is left exactly as
it was, with the reason on the build's output: a game that ships its debug information is
better than one that does not start.

**What a crash loses.** A packaged game writes no crash report (only the editor does,
docs/PRIVACY.md), but a Zig panic still prints its stack on the console. Stripped, each frame
keeps its address and its function, and loses its file, line and source:

```
thread 1422332 panic: a deliberate crash
???:?:?: 0x107e6c2 in crash.deepInTheEngine (./crash-stripped)
???:?:?: 0x107e6a8 in crash.main (./crash-stripped)
```

A bad memory access prints the same way, with addresses only (docs/PRIVACY.md → "Crash
reports"):

```
zigame 1.0.0: Segmentation fault at address 0x18 (signal 11)
0x10693d0 in zigame
0x47cb8 in libc.so.6
0x10153ae in zigame
```

Since the loaded image is unchanged, the release's own unstripped `zigame` of the same
version puts the lines back: `addr2line -f -i -e zigame 0x107e6c2`. To ship a game whose
trace names files and lines itself, set `"publish": {"keep_debug_symbols": true}` in
`project.json` (docs/PROJECT_FORMAT.md → "Publish"; `zigame publish <dir> set
'{"keep_debug_symbols": true}'`).

## The launcher rule

The same executable is the engine and every game it packages. Which one it is depends on
one file:

> **When the executable starts with no command and a `zigame-launch.json` sits next to
> it, it is a game.** It plays the project that file names, in the window that file
> describes, and never opens the editor or the welcome sheet.

This is checked **before** the editor rules, in this order:

1. no subcommand **and** this executable carries a payload (`--single-file`) →
   unpack it once and **play it** (see "One file" below);
2. no subcommand **and** a launch file next to the executable → **play the game**
   (`runtime.runLaunched`);
3. otherwise no subcommand and the current directory is a project → the editor;
4. otherwise no subcommand → the welcome sheet;
5. otherwise the named subcommand.

"Next to it" is the executable's own directory (`std.process.executableDirPath`), not the
working directory, so a bundle runs from anywhere — a shortcut, a file manager, another
drive. The plain `zigame` binary has no launch file next to it and is unaffected.

**One exception, for macOS.** After the executable's own directory the launcher tries
its sibling `../Resources`, which is where a `.app` has to keep its game (see "Platform
artefacts" below). A file in the first place still wins, and a file that is there but
does not parse is still an error rather than a reason to keep looking.

The editor's own flags (`--demo`, `--say`, `--port`) opt out of the rule: they only make
sense for a developer running the engine. `--headless` and `--seconds N` are still
honoured, which is how a packaged game is tested without a person watching:

```
"dist/My Game/My Game.exe" --seconds 2      # play two simulated seconds, then exit
```

(On Windows the launcher is a GUI program: Git Bash waits for it; in PowerShell or `cmd`
pipe it — "The launcher is a GUI program" below.)

A packaged game also lowers the console: `std.log` still fills the ring buffer the engine
reads, but only warnings and errors reach stderr. Esc or the window's close button quits,
exactly as `zigame run` does.

### The launcher is a GUI program

`zigame.exe` is the CLI, so it is linked as a **console** program (PE subsystem 3), and
Windows gives a console program a console window of its own whenever its parent has none —
a double-click in Explorer, the Start menu, the itch app. Every player of a packaged game
saw a black window titled with the exe's path beside the game (the clean-machine gate,
2026-09-27). So `zigame build` makes the **copy it ships** a **GUI** program (subsystem 2),
the two bytes `editbin /SUBSYSTEM:WINDOWS` writes (`src/package/pe_subsystem.zig`):

- every Windows launcher a build makes is that copy — the folder's `<Name>.exe`, the single
  file packed from it, the `--update` artefact, the installer's and a release's; one
  cross-built from a pinned runtime on Linux or macOS too (the patch is bytes, not a Win32
  call, so it runs on every host);
- in this order: copied, the signature it came with taken off, icon and version stamped (a Windows
  host, this machine's bundle), **subsystem set**, then the single file's payload appended, then signed (the
  signature covers the patched header; `pe_subsystem_tests.zig` reads subsystem 2 in the file
  the fake `signtool` was handed);
- the header is validated first (`MZ`, `PE\0\0` where `e_lfanew` points, a PE32 or PE32+
  optional header large enough to hold the field; every offset checked with
  `util/span.zig`'s `fits`), and a launcher that is not a console or GUI program is refused
  **before anything is written**: "the launcher is not a Windows program (no MZ/PE header)",
  "the launcher's PE header is cut short", "the launcher is neither a console nor a GUI
  program". The fuzz target `pe_header` holds the patch to "a refusal writes nothing; an
  acceptance changes two bytes";
- the entry point does not change (the process starts in the same `main`, it is only not
  handed a console), and `CheckSum` is left alone (Windows checks it for drivers only; the
  engine's is 0);
- **the engine's own `zigame.exe` stays a console program** — it is the CLI. A developer
  who double-clicks it is covered by the editor;
- `bundle.build` does all of it, on the COPY, only while `customize_windows_executable` is on
  (the default). ⚠ A stand-in launcher that is not a real PE (a test's) needs
  `customize_windows_executable = false`, or the header check refuses it — that switch skips
  the check, the resource stamp and the subsystem patch together.

A GUI program still gets the standard handles its parent passes, so the headless run below
still prints into a pipe (measured: a broken bundle's line and exit code 1 read back through
bash, a PowerShell pipe and `cmd /c`). What changes is who waits for it: Git Bash and every
script that reads its output wait; **PowerShell and an interactive `cmd.exe` do not wait for
a GUI program** typed at the prompt (PowerShell came back in 11 ms with no exit code), so
pipe it — `& ".\My Game.exe" --headless --seconds 2 | Out-Host`, or `... | more` in cmd — and
the pipe waits for it. (`start /wait` waits too, but passes no handles: nothing is printed.)
Started with no handles at all (a double-click), a log line is written nowhere and nothing
fails: the write is refused with `NotOpenForWriting` and the terminal check answers "no
colour" (`console_log_tests.zig` runs exactly that path with the process's stderr set to
none).

### When a game cannot start

A GUI launcher has no console, so a game that could not start used to be a game that
silently never opened. Every refusal before the window opens (`src/package/launcher.zig`,
the launcher rule's own start) and every failure to open it is told twice: **one line on
stdout** (`<game>: <sentence>` — a terminal, CI or a test's pipe reads it) and, unless the
run is `--headless` (nobody watches one, and a modal box would hang it), **one message box**
with the error icon, titled with the game's name:

| What happened | The box says | Its title |
| --- | --- | --- |
| a single file cut short, or changed after it was built | the sentence from "Damaged and truncated files" above | the executable's own name through the name rule (`Moon Run (1).exe` → `Moon Run _1`): the launch file inside a damaged payload cannot be read |
| a single file that will not unpack | "This game could not be unpacked before it starts (NoSpaceLeft)." | the executable's name |
| a program that cannot be read, or one from an update that carries no game | "This game's file cannot be used. Another program, such as a virus scanner, may still be looking at it: start the game again in a minute, and if that does not help, download it again." | the executable's name |
| a one-file game whose unpacked `zigame-launch.json` or `game/project.json` is gone or damaged | "Some of this game's unpacked files are missing or damaged. Another program, such as a virus scanner, may have taken them. Start the game again: it unpacks them once more." | the launch file's title, or the executable's name without one |
| a `zigame-launch.json` that is not ours | "This game's zigame-launch.json cannot be used (NotALaunchFile). Download the game again." | the executable's name |
| the game folder the launch file names is gone | "This game's files are missing: zigame-launch.json names …\game, which is not there. Keep the game's files together, or download it again." | the launch file's title |
| the first scene is missing or cannot be read | "… cannot start: its first scene could not be read. Download the game again." | the launch file's title |
| no window, or no GPU device for it | "… could not open its window (DeviceCreate); this computer's graphics driver may need an update." | the launch file's title |
| anything else while starting | "… stopped because of an error (…)." / "This game could not start (…)." | the launch file's title, else the executable's name |

Both go through `launcher.Teller` (`refuse`: the line on `out`, flushed at once, then the
box when `interactive`, i.e. not `--headless`). ⚠ Never print a launcher failure straight to
`out` — with no console nobody sees it; tell it through the `Teller`. The box is a seam
(`launcher.Notice`; the real one is `launcher.message_box`): `MessageBoxW` on Windows,
nothing on Linux and macOS (started from a terminal or a desktop entry that shows the
output), and **nothing at all in a test build**, whatever path reaches it. ⚠ A test never
shows a real box: `launcher_tests.zig` hands a `launcher.Recorder` as the notice and checks
the one box a damaged single file shows, its words and its title; a headless start prints
and shows none.

A packaged executable is still the whole engine, so an **explicit** command works on it —
`My Game.exe --help`, `My Game.exe check game`, even `My Game.exe editor game`. Only the
no-command start is the game. That is a support hatch, not a feature to advertise.

### zigame-launch.json

```json
{
  "zigame_launch": 1,
  "project": "game",
  "title": "My Game",
  "width": 1280,
  "height": 720,
  "fullscreen": false,
  "vsync": true
}
```

- `zigame_launch` is the format marker. A file without it (`{}`, someone else's JSON) is
  refused, and a refusal is an **error, not a fallback**: a broken bundle says so instead
  of silently opening the editor.
- `project` is relative to the executable's directory (an absolute path is accepted).
- `title` is the window caption. A packaged game's window carries only its own name — the
  " - zigame" suffix is for `zigame run`.
- `width` / `height` / `fullscreen` describe the window; a zero size falls back to
  1280x720.
- `vsync` defaults to true, including older launch files without that key. False
  requests immediate presentation, then mailbox, then FIFO if required by the GPU.
- `engine` is the engine version that packaged the bundle (`src/version.zig`)
 — what a player's bug report needs once the executable has been renamed and
  stamped with the game's own version. Informational: nothing refuses a bundle over it,
  and a launch file from before the field reads as `""`. `version` is the GAME's.

The window fields come from the same validated `project.json` → `window` object
that `/settings` and `zigame run` use, with defaults when it is absent. Invalid
manifest sizes or titles are refused before packaging (docs/PROJECT_FORMAT.md):

```json
{
  "name": "My Game",
  "engine": "1.0.0",
  "default_scene": "scenes/main.json",
  "window": { "width": 1920, "height": 1080, "fullscreen": true }
}
```

## The name

`<Name>` is `--name` if given, else the project's `name` from `project.json`, put through
one rule (`src/package/name.zig`) so the folder, the executable and the window title can
never disagree:

> Keep ASCII letters, digits, space, `-` and `_`. Turn every other byte — punctuation,
> path separators, control characters, non-ASCII — into `_`, collapsing a run of them into
> a single `_`. Trim spaces, `_` and `-` from both ends, and cut to 64 bytes.

| `project.json` name | folder and executable |
| --- | --- |
| `My Game` | `My Game`, `My Game.exe` |
| `Deep: Chapter 2` | `Deep_ Chapter 2` |
| `../etc/passwd` | `etc_passwd` |
| `café` | `caf` |
| `***` | refused — pass `--name` |
| `CON` | refused — Windows reserves it for a device |
| `game` | `game.exe`; refused for Linux and macOS — the program would have the name of the folder beside it. For a Mac and for Windows `Game` is the same name, so it is refused for macOS, and for Linux when one of them builds the game |

## What is copied, and what is not

The whole project folder is copied into `game/`, minus the workshop:

| Skipped | Why |
| --- | --- |
| `.zigame/` (any depth) | engine cache, exported schema, screenshots, agent session. The build then makes the game one of its own with nothing but `cooked/` in it: the detail levels of its models and its material pictures compressed for the graphics card (docs/ASSETS.md → "Compressed textures"), so it never makes them on a player's machine. The size they add is printed; a browser build has none |
| `.git/` (any depth) | version control |
| `dist/` (top level) | previous bundles, including the one being written |
| `AGENTS.md` (top level) | the agent's instructions; a shipped game has no agent |
| `.claude/`, `.codex/`, `.gemini/`, `.antigravity/`, Antigravity's `.agents/` and `.agent/`, and `.mcp.json` (any depth); `_agents/` and `_agent/` (top level) | an agent's settings, which can hold a server's key |
| `.github/` (top level) | the publish workflow |
| `.blend` and Blender's `.blend1` backups (any depth) | the art's sources; the game loads the `.glb` made from each, and the engine cannot read a `.blend` |
| `.pfx`, `.p12`, `.p8`, `.jks`, `.keystore` and `.ppk` files, `.npmrc`, `.netrc` (`_netrc`), `.git-credentials`, `.ssh/`, `.aws/`, `id_rsa`, `id_dsa`, `id_ecdsa`, `id_ed25519` and `id_rsa_work` and the like, but not the `.pub` beside one; a `.pem` or a `.key` with the words `PRIVATE KEY` in its first 64 KB (any depth) | a tool keeps a private key or a password there; a certificate without its key goes along, and so does a `.key` file of the game's own |
| every name that begins or ends with `.env` (any depth, a file or a folder): `.env`, `.env.local`, `.env-local`, `.envrc`, `prod.env`, and a copy of one, `prod.env.local`, `prod.env.bak`, `prod.env~` (also `.old`, `.orig`, `.swp`) and `#prod.env#`; but `.env.example`, `.env-example`, `.env_example`, `.envrc.example` and `example.env`, and the same with `sample`, `template`, `dist` and `defaults` | tools look for their keys in one; the examples say which keys there are |
| older builds, wherever they lie and whatever they are called (any depth): the folders a build writes, and each kind of it packed, the one-file game, `.tar.gz`, `.zip`, `.deb`, the browser build's `game.tar` and zip, and a Mac app in a zip | a build made into the project with `--out` is no part of the next one, and may have a key in it that this one leaves out |
| `.replay.perf.json` (any depth) | what a recording's frames took names the machine it was played on (docs/TESTING.md → "The last ten minutes") |

`project/carried_files.zig` is the one rule: the folder, the browser build's `game.tar` and the download
budget (docs/PROJECT_FORMAT.md → "How big the download is") all ask it.

**An older build is known by what is in it** (`package/out_folder.zig`, `project/packed_files.zig`): every
one holds a `zigame-launch.json`. A `levels.zip` of the game's own goes along like any other file. Only the
names in it are looked at. When there is one that a build would leave out, the build says so:

```
info data/levels.zip: it goes into every build with server/.env in it: tools keep their keys under such a name, and whoever has the game can read it
```

Zigame can't look into a `.dmg`, an `.AppImage` or a `…-setup.exe`. One that lies beside the script it was
made with (`make_dmg.sh`, `make_appimage.sh`, `<Name>.iss`) stays out; anywhere else it goes along, and
the build says that too. So it does of a `.7z`, a `.rar`, a `.tar.xz`, a `.tar.bz2` and a `.tar.zst`, and of
any archive that is cut off, has another one in it, or is a `.tar.gz` with more than 32 MB before the
part that a build is known by.

What is in an archive is remembered until it changes or zigame ends, for to unpack an older build takes up
to a second. A check in the editor looks for half a second at most, all archives together: `check` then says which one
it had no time for, and leaves it out of the download budget. `zigame check` in a terminal and every build look into all of them.

**A folder of your own called `_agents/` or `_agent/`** stays behind as well, since Antigravity
keeps its settings in a folder of that name. When there are scripts, models, pictures or sounds in it,
`zigame check`, a build and a publish say so in one line: give the folder another name. Further down,
as in `scripts/_agents/`, it is the game's. What may hold a key is one table,
`project/private_files.zig`. A history that zigame begins goes by its agents' folders and its `.env`
too (docs/HISTORY.md → "A project without a history"), but not by the keys of other tools.

**A build says in one line what it left out**, file by file, of what may hold a key and of older
builds, but for the agents' settings at the top level; so do `zigame check` and a publish:

```
info .envrc: it, server/prod.env and builds/Old/ stay out of every build: somebody's keys may be in them, and an older build is no part of the game. …
```

**To take one of them along on purpose**, because the game itself reads it, name it in
`project.json` by its path in the project (docs/PROJECT_FORMAT.md → "Publish"):

```json
"publish": { "include": ["server/prod.env"] }
```

Every build then says that it goes along: whoever has the game can read it. What is inside a
folder that is named so is looked at as anywhere else, so a `.env` in there stays behind until it
is named itself. The rest of the table has no such way: no build takes `.zigame/`, `.git/` or a
`.blend`.

Everything else comes along, `.gitignore` and any other folder of your own included. Directory
symlinks are **not** followed (they are reported and skipped); file permissions are copied,
so an executable stays executable on Linux and macOS.

## Licences and notices

The executable in a bundle is zigame's own binary, so it carries the work of everything
zigame is built from: Lua, Jolt, Box2D, SDL, dvui, FreeType, wgpu-native and the rest. Their
licences ask for their notices to travel with it, so every artefact carries two files beside
the game, written from copies embedded in the binary (`src/package/notices.zig`):

- `THIRD_PARTY_NOTICES.md`: every piece, where it ends up and its licence text (the
  repository's root file);
- `zigame-LICENSE.txt`: zigame's licence (the root `LICENSE`, renamed so nobody takes it
  for the game's own).

They sit at the folder bundle's root, beside the single file, in the `.app`'s
`Contents/Resources/` (with the bundle's `CREDITS.md`) and at the root of the browser build
and its zip; the tarball, the `.deb` and the Inno Setup installer take them from the folder.
They cover the engine; a game's own assets are credited in `CREDITS.md`. The engine's GitHub
Release carries the same two files as `LICENSE` and `THIRD_PARTY_NOTICES.md`.

A dependency added or bumped changes its notice in the same commit; `notices.zig`'s test
checks that each library zigame links has its section. `notices_icons_tests.zig` (in `test:all`)
scans the test binary for dvui's Entypo+ pictograms (CC BY-SA 4.0), which no longer ship: the
icons the executable carries are Lucide's (ISC).

## Rebuilding, and what is never deleted

Building again replaces the bundle's contents: the folder is emptied first, so a file from
an older build cannot survive into a new one. The safety rules around that:

- only `<out>/<Name>/` is ever deleted — never its parent, never anything beside it;
- a folder is only emptied when it holds a `zigame-launch.json`, i.e. when it is a
  previous bundle, or a `.zigame-unfinished`, which a build keeps there until it is done.
  Any other non-empty folder is left untouched and the build stops with
  "the output folder already holds something that is not a zigame bundle";
- a build that fails takes its own half-made folder away again;
- the output folder may not contain the project it packages.

## Before it builds

`zigame build` runs the same validation as `zigame check` and **refuses** a project with
any error: a missing default scene, a scene that does not parse, a component that does not
exist, an asset a scene references and cannot be found. The errors are printed
`path:line: severity: message`, and nothing is written. Warnings are printed and the build
continues: a game larger than its `perf.download_budget_mb` is one.

## Native code

A project with `src/root.zig` (docs/PROJECT_FORMAT.md → "Native code")
packages its Zig with it:

- **Validation sees its components.** `src/` is built for this machine and registered before
  `check`'s rules run, so a scene that uses the project's `Wobble` checks out; a `src/` that
  does not build refuses the bundle with its `src/root.zig:<line>: error: …` lines, and
  nothing is written.
- **The library is built for the bundle's platform**, on the baseline CPU (a player's machine
  is not this one): `x86_64-windows-gnu`, `x86_64-linux-gnu` or `aarch64-macos`, whatever
  machine runs the build — Zig cross-compiles, so `--target linux-x86_64` from Windows ships a
  real `.so` (about 4 s). It lands in `game/.native/zigame-native.dll` (`libzigame-native.so`,
  `libzigame-native.dylib`), inside `game/`, so the single file, the tarball, the `.app`, the
  `.deb`, the installer and a `/publish` release all carry it with no rule of their own.
- **A packaged game never compiles.** The launcher (`standalone.launchedOptions`) opens the
  session with native code `prebuilt`: it loads `game/.native/` or nothing, and never looks
  for a Zig compiler on a player's machine. (`zigame run <bundle>/game` on a developer's
  machine is the dev runner again: it builds the `src/` the bundle carries.)
- `src/` itself ships in `game/`, the way `scripts/` does; `.zigame/native/` (the dev builds
  and Zig's cache) stays behind with the rest of `.zigame/`.
- **Only for a trusted project**. `zigame build` asks at the terminal
  (or takes `--trust`, `ZIGAME_TRUST=1`) as any command that could run the project's code does,
  and `/publish` reads the session's answer: an untrusted project with `src/root.zig` is
  refused in a sentence before anything is compiled or written, its plan saying so for every
  target (docs/PRIVACY.md → "Trusting a project").
- The browser build links it into the page's module with the engine archive, under the same
  rule (docs/WEB.md → "Native code"): the archive beside the module (`zig build web`), else
  the one the engine's release ships and pins (`"web_archive"`).
- Signing signs the launcher; the library is inside the payload the single file's
  signature covers, but on Windows it is not signed on its own yet. In a Mac app signed with your
  Developer ID it is ("macOS: `<Name>.app`").

Measured 2026-09-26 on a test machine: the Wobble example's `game/.native/zigame-native.dll`
is 212 KB (ReleaseSafe), and the packaged `Wobbly.exe --headless` had
`...\Wobbly\game\.native\zigame-native.dll` loaded (read back from the running process's
module list).

## One file (`--single-file`)

```
zigame build <dir> --single-file
```

builds the folder bundle as usual and then writes a **second** artefact beside
it — the same game as one executable:

```
<out>/<Name>-single/<Name>.exe        (no .exe on Linux/macOS)
```

```
$ zigame build zig-out/p7 --single-file
packaged p7 into D:\games\p7\dist\p7
  p7.exe  50.1 MB
  game/  3 files, 3.8 KB
  zigame-launch.json  1280x720
  5 files, 50.1 MB in total
single file: D:\games\p7\dist\p7-single\p7.exe  50.1 MB
  payload: 4 files, 8.5 KB, id aadf002b7357fe7e
next: hand over that ONE file; it unpacks itself into %LOCALAPPDATA%\zigame\games the first time it runs
```

The folder build stays the default: `--single-file` is opt-in, and the folder
is what the single file is made from (so the two can never disagree). It sits
in its own `<Name>-single/` folder rather than inside the bundle, so zipping or
copying either one never drags the other along.

### The format

```
[ untouched PE / ELF / Mach-O image ][ tar payload ][ SHA-256 ][ trailer ]( [ pad ][ signature ] )
                                      ^ offset      ^ offset+length        ^ added by signtool
```

| Trailer (the last 32 bytes before any signature), little-endian | bytes |
| --- | --- |
| `"ZIGAMEPK"` | 0..8 |
| `offset` — u64, first payload byte (= the launcher's own size) | 8..16 |
| `length` — u64, payload size | 16..24 |
| `version` — u32, currently **2** | 24..28 |
| reserved, zero | 28..32 |

**Version 2 carries its own digest:** the 32 bytes right before the trailer are
the payload's SHA-256. The trailer keeps the one shape every version shares, so
one read of the last 32 bytes says which version a file is; a **version 1**
file (no digest — every single file built before 2026-09-25) still plays, and
is hashed at start to learn its id exactly as before.

Nothing in the executable image moves, so the loader, the PE sections and
Defender see the binary they saw before; the file just got longer. Reading it
costs a few header reads and 64 bytes — a plain `zigame.exe` finds no magic
there and carries on as the engine.

A trailer is only believed when `offset + length + 64` (version 1: `+ 32`) is
exactly where it ends; otherwise the file is **damaged**, not the plain engine.

**Every path in the payload** — written and unpacked alike (`archive.validatePath`) — is
relative, `/`-separated, with no `..`, no leading `/` or `\`, **no `:` anywhere** (an
NTFS stream: `game/save:hidden` wrote a hidden stream on `game/save` when a downloaded
game unpacked), no NUL, and no segment ending in a dot or a space (Windows renames
those): the rule `gltf.externalPath` holds a model's URIs to.

**Sign after appending, never before**: Authenticode hashes trailing
data, so a signature applied to the launcher is void the moment the payload
lands. `zigame build` signs in that order when you have set signing up (see
"Signing and what players see"), and the launcher is built to be signed
afterwards:

- `signtool` pads the file to 8 bytes and appends its certificate table; the
  PE's security data directory (entry 4, whose "address" is a file offset)
  says where that table starts. When it ends the file, the launcher looks for
  the trailer **before** it, stepping over up to 7 zero bytes of padding
  (`single_file.locate`). Tested with an Authenticode-shaped signature whose
  last bytes even imitate the magic, both aligned and 5 bytes of padding off;
- `pack` drops a certificate table the launcher itself carried (a signed
  engine, or a single file packed again) and clears the directory entry that
  pointed at it: that signature is void once the payload lands, and a stale
  table would stop `signtool` from signing the result. For ELF launchers, `pack`
  also zeros any linker slack past `image.end` before appending the payload so
  stale bytes never look like a truncated payload or leak build noise.

A Mach-O with bytes after its `__LINKEDIT` cannot be signed at all (`codesign`
refuses it), which is one more reason the Mac ships as a `.app`.

On a Mac the launcher is a copy of the zigame that builds, and the program inside
`zigame.app` is sealed to that app: macOS kills a copy of it anywhere else. So a build
checks the copy (`codesign --verify --strict`) and gives it an ad-hoc signature when it
does not hold, before the payload goes in. Like every unsigned game, Gatekeeper blocks it
as a download.

### Damaged and truncated files

A single file that cannot be played says so in words and exits with 1; it
never falls through to the editor or the welcome sheet as if it were the plain
engine (`single_file.Damage`):

| What happened | How it is recognised | What the player reads |
| --- | --- | --- |
| the download was cut short | no trailer at the end, but the bytes after the launcher's image (its last PE section and COFF string table, padded to `FileAlignment`; or its furthest ELF segment/section, then any zeroed room — Zig's own ELF linker leaves ~680 KB of zeros after the last section of a Debug build) begin with the payload's first entry, `zigame-launch.json` | "This game file is incomplete: it ends before the game inside it does, which usually means the download was cut short. Download it again." |
| bytes added or removed | a trailer whose numbers do not end where it does, or a version this engine never wrote | "This game file is damaged: the record at its end that says where the game is does not match the file. Download it again." |
| bytes changed | the payload does not hash to the trailer's digest | "This game file is damaged: the game inside it does not match the checksum written when it was built, so it changed after that. Download it again." |

The digest is checked **before** anything is unpacked, so a damaged file never
writes a folder. Once a version is unpacked (its marker holds the full digest),
later starts read the trailer and the marker and play — the payload is not
hashed again. Truncation is recognised for PE and ELF launchers; a Mach-O has no
single file to truncate (the Mac ships as a `.app`). The words are a message box
titled with the game's name, and a line on stdout ("When a game cannot start").

### The archive

The payload is an ordinary **ustar** (POSIX tar), uncompressed, holding exactly
what the folder bundle holds — `zigame-launch.json` first, then `game/**`:

- **uncompressed** on purpose: a game should start now, not after inflating,
  and the engine already carries no compressor;
- **standard**, so a bundle stuck inside an `.exe` can still be recovered with
  tools everyone has:
  `tail -c +<offset+1> "My Game.exe" | head -c <length> | tar tvf -`;
- **reproducible**: entries are sorted by path and `mtime`/`uid`/`gid` are
  zeroed, so the same bundle always produces the same bytes and the same id.
  Only the executable bit is carried (as `0644` / `0755`).

**Path limit.** ustar stores a path as `prefix` (155 bytes) + `/` + `name`
(100 bytes): at most **256 bytes**, and the split has to fall on a `/` no more
than 100 bytes from the end. A file that does not fit is named in an error and
the build stops — the folder bundle has no such limit, so the fallback is to
build without `--single-file` (or shorten the path). Entries are limited to
8 GiB each (11 octal digits).

### Where it unpacks, and when

A single-file game plays from a folder, not from inside itself, so on the first
start it unpacks:

| | |
| --- | --- |
| Windows | `%LOCALAPPDATA%\zigame\games\<Name>-<id>\` |
| elsewhere | `$XDG_DATA_HOME/zigame/games/<Name>-<id>/`, else `~/.local/share/…` |

- `<Name>` is the executable's own file name put through the name rule below,
  so a renamed copy unpacks under its new name.
- `<id>` is the **first 16 hex characters of the payload's SHA-256**: the same
  build always lands in the same folder, and any change to the game gets a new
  one.
- The folder holds a completed extraction only when `.zigame-extracted` is in
  it, carrying the payload's full digest. A second start reads that file,
  compares 64 characters and plays. A folder without it (a machine that died
  mid-unpack) is unpacked again, over what is there: never played half, and nothing in
  it is deleted, for another start may be at it.
- **A game that lost an unpacked file** (a virus scanner took it, a program that
  cleans up) unpacks again: when the launch file or the game's `project.json` is gone or
  damaged, the start says so and takes the marker away, and the next one unpacks. A new
  download alone would come to the same folder. Another lost file, such as a picture, is
  not noticed.
- **Of two starts at the same moment one unpacks** (a second double-click, or an
  update that both find), under a lock on `<games>/<Name>-<id>.unpacking`. The other
  waits, for ten seconds at most, and plays what is there then. When it isn't whole by
  then, the first one hangs or the game is big: the second unpacks as well, into the
  same folder, without making a file shorter, so both play a whole game. Where a disk has
  no locks, a start unpacks as if it were alone.
- Extraction is `<data dir>` work, so a game installed under `C:\Program Files`
  still runs, and **the shipped file is never written to**.

Starting it costs a few header reads, the trailer and the marker. The first
run also reads the payload twice — once to check its digest, once to write it
out; the executable image itself is never read. A version 1 file is still
hashed at every start (its id comes from nowhere else).

**Old versions are pruned** (`src/package/prune.zig`). Each update unpacks into
a new `<Name>-<id>` folder, so a start, once its own version is unpacked,
removes the game's older ones:

- the **running** version is never removed, nor the **newest two** (by when
  they were unpacked — the marker's modification time), so a player who kept an
  older copy of the file can still start it without unpacking it again;
- a version **in use** is never removed: every running copy holds a shared lock
  on `<games>/<Name>-<id>.lock` for as long as it plays, and a folder is only
  deleted while its lock is held exclusively. A start blocks on that lock while
  another start is deleting its folder, then finds it unmarked and unpacks it
  again;
- only **this game's complete folders** are candidates: exactly `<Name>-` plus
  16 lower-case hex digits, holding the marker. A half-unpacked folder may be
  unpacking right now in another process and is left alone;
- a **link is never followed**: an entry that is a symbolic link or a junction
  is not a candidate, and `deleteTree` removes a link inside a folder without
  descending into it (tested with a version-named link, and a link inside an
  old version, both pointing at a folder dressed up as a complete version);
- the zero-byte `.lock` and `.unpacking` files are left behind on purpose: deleting a lock file
  another process may be waiting on would let a third take a "lock" on a fresh
  file while the folder is in use.

**Saves are not in `games/`** and survive every update: a packaged game writes
them under `<data dir>/zigame/saves/<project>` (see "A shipped game is
read-only" below). `prune_tests.zig` proves it end to end — 1.0.0 installed and
played, a save written beside `games/` (the `$XDG_DATA_HOME/zigame/` layout,
the arrangement a careless clean-up would hit first), 1.0.1 and 1.0.2 fetched,
verified, staged and swapped in by the updater and started: the oldest folder
is gone, the two newest stay, the save is byte-identical and 1.0.2 resolves
the same save folder. A game keeps its saves as long as its `name` stays the
same — renaming a game is what orphans them.

### The launcher rule, with a payload

The order in `run()` (`src/cli/commands.zig`) is now:

1. no subcommand **and** this executable carries a payload → unpack if needed,
   then play the unpacked bundle;
2. no subcommand **and** a `zigame-launch.json` sits next to it → play that;
3. otherwise no subcommand and the current directory is a project → the editor;
4. otherwise no subcommand → the welcome sheet;
5. otherwise the named subcommand.

A single-file game prefers its own payload: what it carries is what it is,
whatever happens to sit in the folder it was copied into. Explicit subcommands
still work on it (`My Game.exe --help`, `My Game.exe check game`) — the same
support hatch a folder bundle has, and the same warning applies: those run as
the *engine*, so they may write engine files (a `check` exports the schema),
while starting the *game* never does.

## A shipped game is read-only

A packaged game — folder or single file — **must not change its own bundle**.
Before the pivot it did: `Project.open` refreshed `.zigame/schema/` on every
open, so playing a bundle wrote a folder into `game/`, which breaks a signed
install, a read-only medium, a checksum and the promise that "the same bundle
runs everywhere".

The rule and the whole of its enforcement:

- `Project.openWith(allocator, dir, .{ .side_files = false })` opens a project
  that **writes nothing under its root**: no schema export, and every
  `writeFile` / `exportSchema` returns `error.ReadOnlyProject`;
- `project.setSideFilesDefault(false)` says it for the whole process, which is
  what the launcher calls before it plays anything (the session opens its
  project itself, so the switch has to reach it);
- `zigame build`, `zigame new`, the editor and the CLI are unaffected: they
  open projects the normal, writable way.

Proved rather than asserted: `package_tests.zig` walks the bundle's `game/`
tree, hashes every file, opens the project read-only, and compares the tree
byte for byte. And by hand — after `dist/p7/p7.exe --seconds 2` and after two
runs of the single-file build, `game/` was byte-identical and held no
`.zigame/`.

**Where a saved game goes, then.** A save is the one thing a shipped game
genuinely has to write, so it does not go in the bundle: when the project is
open read-only the slots land in the player's own data directory instead of
`<project>/saves/` (docs/PROJECT_FORMAT.md → "Saves").

| | Windows | elsewhere |
| --- | --- | --- |
| save folder | `%APPDATA%\zigame\saves\<project>` | `$XDG_DATA_HOME/zigame/saves/<project>`, else `~/.local/share/zigame/saves/<project>` |

The project's own name is the folder, slugged (`My Game` → `my-game`), so two
games never share a slot list, and a machine that names no home directory at
all answers `NotSupported` rather than writing somewhere surprising. Nothing in
the game changes: `zigame.save.write("slot1")`, the `save_game` reaction and the
`SaveTrigger` component are the same in the editor and in the bundle, and
`src/save/paths.zig` is the only file that knows the difference.

## How to ship it

Two ways today:

- **one file** — `zigame build <dir> --single-file`, then hand over
  `<Name>-single/<Name>.exe`. Nothing to unzip, nothing to keep together;
- **the folder** — zip `<out>/<Name>/` and hand that over. The recipient unzips it
  anywhere and runs `<Name>.exe`.

Either way nothing is installed, no runtime is needed and no DLL sits beside it.

There is also a **`.app`, a `.tar.gz` and an Inno Setup script** — see "Platform
artefacts" below for what each is; `zigame build` finishes each with its platform tool
when that tool is on the machine ("Platform tools"), and builds the ones for another
platform around that platform's runtime ("Cross-packaging").

Not yet:

- **Flatpak and MSI** — decided against until a game needs them (no template does;
  Flathub distribution or an enterprise/store MSI is the trigger), and NSIS as the
  vendorable Windows fallback;
- **WASM export** and a **templates gallery**.

## Project identity and icons

Save version, author and a PNG path in **Settings → Project details** or
through `zigame metadata`; field/image limits are in
[PROJECT_FORMAT.md](PROJECT_FORMAT.md#projectjson). `zigame-launch.json` carries all
three values. The packaged project retains its original icon asset. A bad icon
refuses packaging before replacing a previous bundle.

Selecting an icon adds `icon.png` (256x256), `icon.ico` (16/24/32/48/64/128/256)
and `icon.icns` (16/32/64/128/256/512/1024) to the folder bundle, made by
`src/package/icon_formats.zig`. Resizing blends
premultiplied colors, with area filtering when shrinking and bilinear enlargement,
so invisible pixels do not add colored edges. Both containers have PNG payloads.

- **Windows:** the copied PE receives Unicode version/author/name resources and the
  selected icon. Existing icon groups are replaced across their languages; unrelated
  resources are preserved. Only the copied launcher is edited, never the running
  executable, and before the single file and the update archive are packed from it (so
  both carry the stamp, and signing covers it). Inno inherits AppVersion and
  AppPublisher (author, or `zigame` if empty), and uses the generated `icon.ico`.
  Library embedders can set `customize_windows_executable = false` to leave their own
  launcher untouched (no resources, and no GUI subsystem — "The launcher is a GUI
  program"); normal CLI builds customize it by default.
- **macOS:** Resources contains `<Name>.icns`, referenced by Info.plist. `ZigameAuthor`
  and `ZigameGameVersion` retain the author and full version. The DMG helper preserves
  the generated icon, with the old manual `icon.png` fallback still available.
- **Linux:** the tarball contains the generated PNG; the AppImage recipe installs it
  in the app and menu icon directories. Its version comes from the launch file. A game with
  no icon gets a 256x256 placeholder `icon.png` beside `make_appimage.sh`
  (`linux.appImageIcon`, the one `zigame build`'s own appimagetool run uses), since
  appimagetool refuses an AppDir without one.
- **Game window:** the standalone host loads the project PNG into an SDL icon at
  startup. A subsequently damaged icon logs a warning; `check` diagnoses an error.

Native numeric versions drop suffixes and fill absent components with zero. Windows
keeps four numbers, each capped at 65535. macOS uses three, capped at 9999/99/99;
its build version uses at least 1 as the first number, while the release version
may start with zero. Full versions remain verbatim in launch data, updater manifests
and descriptive strings. Platform library options can still override the version;
leaving them unset inherits the saved version.

Resource layouts follow [Microsoft's icon format](https://devblogs.microsoft.com/oldnewthing/20120720-00/?p=7083)
and [VS_VERSIONINFO](https://learn.microsoft.com/en-us/windows/win32/menurc/vs-versioninfo),
using the [resource transaction API](https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-beginupdateresourcew).
Apple's [bundle keys](https://developer.apple.com/library/archive/documentation/General/Reference/InfoPlistKeyReference/Articles/CoreFoundationKeys.html)
define its native fields; SDL's [window icon API](https://wiki.libsdl.org/SDL3/SDL_SetWindowIcon)
consumes the decoded image. Container tests run on any host; native resource and
hidden-window tests run on Windows. macOS/Linux execution and platform tools still
require those systems. Generating files does not verify their desktop behavior.

## Platform artefacts

The folder bundle is what every platform packager reads; each turns it into what one
platform expects. Code: `src/package/mac_app.zig`, `targz.zig`, `linux.zig`, `inno.zig`
(with `tree.zig` for the shared copy/measure helpers), tests in
`src/package/platform_tests.zig`. All three run on any host — what they write is a **file
shape** plus, where a platform tool is needed, the **script that finishes the job**:

| Wanted | Written here | Finished by |
| --- | --- | --- |
| macOS `.app` | `<out>/<Name>.app/` | nothing — it is complete |
| macOS `.dmg` | `<out>/make_dmg.sh` | `hdiutil`, on a Mac — run by `zigame build` when there |
| Linux `.tar.gz` | `<out>/<Name>-linux-x86_64.tar.gz` | nothing — it is complete |
| Linux AppImage | `<out>/make_appimage.sh` + `AppRun` + `<slug>.desktop` | `appimagetool` — run by `zigame build` when there |
| Windows installer | `<out>/<Name>.iss` + `<out>/build-installer.cmd` | `ISCC.exe` (Inno Setup 6) — run by `zigame build` when there |
| Debian/Ubuntu package | `<out>/<package>_<version>_<arch>.deb` (`--deb`) | nothing — it is complete (from a Linux launcher) |

`hdiutil`, `appimagetool` and `ISCC` exist on one platform each. A build command that
fails because a tool is missing is worse than one that hands over the artefact it can make
plus a script and a one-line hint, so the artefact and the script are always written
  — and **the tool is run when it is on the machine** ("Platform tools" below).
`<out>` is the bundle's own folder's parent: `dist/` for this machine's platform,
`dist/<os-arch>/` for another one's ("Cross-packaging").

### macOS: `<Name>.app`

```
<out>/<Name>.app/
  Contents/
    Info.plist                  CFBundleExecutable / Identifier / Version ...
    PkgInfo                     the eight bytes APPL????
    MacOS/<Name>                the launcher, and nothing else
    Resources/
      zigame-launch.json        what it plays and in what window
      game/                     the project, verbatim
      THIRD_PARTY_NOTICES.md    the notices ("Licences and notices"), and zigame-LICENSE.txt
      CREDITS.md                when the bundle has one
```

The executable inside `Contents/MacOS` carries **no extension** and its name is exactly
`CFBundleExecutable`; a mismatch there means the bundle does not launch at all. `Info.plist`
also sets `CFBundleIdentifier` (`dev.zigame.<slug>` unless told otherwise),
`CFBundleShortVersionString`, `LSMinimumSystemVersion` (11.0),
`LSApplicationCategoryType` (games) and `NSHighResolutionCapable`.

**The `../Resources` rule.** `codesign` treats everything in `Contents/MacOS` as code and
refuses a bundle that keeps data there, so the game cannot sit beside its executable the way
it does on Windows and Linux. The launcher therefore looks in **two** places, in order:

1. the executable's own directory — the folder bundle, unchanged;
2. its sibling `../Resources` — `Contents/Resources` when the executable is in
   `Contents/MacOS`.

The app's launch file has no `update` block, whatever `--update` wrote into the folder's: a
file that the updater puts into an app ends the app's signature, and macOS may then refuse to
open it. So a new version of an app is a new download, and `zigame build --mac-app --update`
says so.

A launch file found in the first place wins, and one that is present but broken is still an
error rather than a reason to look in the second (`launch.findNear`). The rule is not
macOS-only: one code path is one behaviour to test, and a folder called `Resources` beside
the executable's folder is rare everywhere. Proved on Windows, through the real CLI: with
the launch file in `Contents/Resources` the launcher plays the game and, when the project is
moved away, names the path it resolved
(then `zigame-launch.json names a project that is not there: ...\Contents\Resources\game`;
since 2026-09-27 "This game's files are missing: zigame-launch.json names …, which is not
there", with a message box — "When a game cannot start");
with the launch file removed it opens the welcome sheet instead.

The launcher is a copy of zigame, and a downloaded zigame is signed as itself, which macOS will
not start inside another app. So with no Developer ID set up, a build on a Mac gives the `.app`
an ad-hoc signature (`codesign --sign -`): it runs on that Mac, and Gatekeeper refuses it as a
*download*.

**A game that carries a `.dylib`** (its own native code, or a library in its folder) is signed
with the entitlement `com.apple.security.cs.disable-library-validation`. Signing with a
Developer ID turns the hardened runtime on, and that loads only libraries signed by Apple or by
the same team; without the entitlement the game runs and its native code is missing. A game
without a `.dylib` is signed without it. Each library that no developer's team has signed gets
your signature before the app does, because Apple's notary asks for one on everything that runs;
one that has a team's (a store's runtime) keeps it. Whoever signs by hand does the same: the
libraries first, then the app with `codesign --entitlements`.

`make_dmg.sh` is written beside the `.app`: the launcher's executable bit (lost on the way
through Windows), an optional `icon.png` → `.icns` conversion with `sips`/`iconutil`, the same
ad-hoc signature when the `.app` has no valid one, then `hdiutil create ... -format UDZO` over a
staging folder holding the `.app` and a symlink to `/Applications`, and finally a mount +
`--seconds 2` run out of the mounted image. The real `codesign --options runtime` /
`notarytool` / `stapler` commands are in the script as comments; they need an Apple
Developer account, which is a money-and-identity problem rather than code.

### Linux: `<Name>-linux-x86_64.tar.gz`

Everything in the bundle, under one `<Name>/` folder so unpacking never sprays files into
the player's current directory:

```
<Name>/<Name>                 mode 0755
<Name>/zigame-launch.json
<Name>/game/**
```

Same ustar writer as `--single-file` (`archive.zig`): entries sorted, `mtime`/`uid`/`gid`
zeroed, only the executable bit carried — so the same bundle always produces the same bytes.
The launcher's 0755 is set **by name**, because a Windows file system has no executable bit
to copy. The gzip layer is `std.compress.flate.Compress` in `.gzip` mode, which the pinned
Zig ships (RFC 1952 header and footer); `targz.Compression.none` writes a plain `.tar` and
is the fallback if a future pin ever loses the compressor. Verified with Windows'
own `tar.exe -tvzf`: `-rwxr-xr-x 0 0 0 52649984 Dec 31 1969 p6/p6.exe`.

`make_appimage.sh`, `AppRun` and `<slug>.desktop` land beside the tarball. The script
downloads a pinned `appimagetool` (1.9.0 by URL and SHA-256, `linux.appimagetool_url` and
`linux.appimagetool_sha256`: a cached copy that differs is fetched again, and a download that
differs is never run; until 2026-11-12 it fetched `continuous` unchecked), unpacks the tarball
into an AppDir with the game in `usr/bin`, copies the `.desktop` and a 256×256 `icon.png`
(appimagetool fails without one) and builds the image. `game/` and `zigame-launch.json` sit
**beside** the binary there, so Linux needs no `../Resources` case.

Two traps, repeated in the script's own comments where whoever runs it will read them:

- **glibc.** An AppImage bundles no libc, so it inherits the rule the folder bundle already
  has: build on the oldest distribution you intend to support. AppImage does not solve this;
  only static musl or an old builder does.
- **libfuse2.** Running a type-2 AppImage needs FUSE 2, which Ubuntu 22.04 and later no
  longer install. `--appimage-extract-and-run` is the fallback, and recent `appimagetool`
  releases can emit a static runtime that needs no FUSE — check which runtime the pinned
  release uses before promising anyone a double-click.

Order of ambition: `.tar.gz` → AppImage, and a `.deb` for Debian and Ubuntu (below).
Flatpak waits for a game that wants Flathub.

### Linux: `<package>_<version>_<arch>.deb`

`zigame build <dir> --deb` writes a Debian package beside the bundle, in pure Zig
(`src/package/deb.zig`: an `ar` archive of `debian-binary`, `control.tar.gz` and
`data.tar.gz`, the tars from the same `archive.zig` writer) — no `dpkg-deb` needed on
the machine that builds it:

```
./opt/<package>/<Name>                               the launcher, 0755, root
./opt/<package>/zigame-launch.json                   the bundle's, WITHOUT its `update` block
./opt/<package>/game/**   ./opt/<package>/icon.*     the rest of the bundle
./usr/share/applications/<package>.desktop           Exec="/opt/<package>/<Name>", Icon=<package>, Categories=Game;
./usr/share/icons/hicolor/256x256/apps/<package>.png when the game has an icon
```

- `<package>` is the game's name slugged (`My Game` → `my-game`, at least two
  characters); the file is `<package>_<version>_<arch>.deb`, Debian's own naming.
- **Every folder is an entry**, before anything in it: dpkg creates no directory it is
  not told about.
- **The architecture is the launcher's own** (its ELF `e_machine`: `amd64`, `arm64`,
  `i386`, `armhf`, `riscv64`), not this machine's. A launcher that is not a Linux program
  — the Windows `.exe` a Windows build copies — is **refused** ("--deb needs a Linux
  launcher"): a package that installs something that cannot run is worse than none.
  `deb.Options.launcher` takes a Linux launcher to ship instead, which is how a machine
  that fetched a Linux runtime packages for Linux.
- **The version keeps semver's order**: `1.2.0-beta.1` becomes `1.2.0~beta.1`, which dpkg
  sorts below `1.2.0`; `+build` stays, and no `-` is left for dpkg to read as a revision.
- **No self-update under dpkg**: `/opt` belongs to the package manager, so the installed
  launch file drops its `update` block; a newer `.deb` (or an apt repository you host) is
  how that copy updates.
- `Depends: libc6`, `Recommends: libvulkan1`, `Section: games`, `Installed-Size` in KiB,
  `Maintainer:` the project's author (else the game's name), and an `md5sums` for
  `dpkg -V`. Sorted entries, zeroed times and root ownership: the same bundle always makes
  the same bytes.

`deb_tests.zig` reads every package back with its own `ar` and gzip readers. And once by
hand, against the real thing: `zig ar t` lists the three members in order, and in a
network-less `ubuntu:24.04` container `dpkg-deb -I`/`-c` read it, `dpkg -i` installs it
(the launcher `-rwxr-xr-x root root`, a real static Linux program standing in for the
engine, runs from `/opt/my-game/My Game`), `md5sum -c` passes over dpkg's own copy of the
sums, `dpkg --compare-versions 1.2.0~beta.1 lt 1.2.0` holds, and `dpkg -r` removes it.

The glibc rule of the tarball holds here too: build on the oldest distribution you
support. Install with `sudo apt install ./<file>.deb` (apt resolves `libc6`), or
`sudo dpkg -i`.

### Windows: `<Name>.iss` (Inno Setup 6)

Inno Setup owns per-user install, upgrade-in-place, Start-menu entries and the uninstall
edge cases we should not write ourselves. The emitted script is small on purpose:

- `PrivilegesRequired=lowest` + `DefaultDirName={localappdata}\Programs\<Name>` — a game does
  not need administrator rights, and an unsigned installer asking for one reads like malware;
- `AppId` is a **stable GUID derived from the game's name**: `uuid5(NAMESPACE_DNS,
  "dev.zigame.<slug>")` (`inno.appIdFor`, cross-checked against Python's `uuid` module). The
  same name always gives the same GUID, which is what makes the next installer an **upgrade**
  of the last instead of a second entry in Apps & features. It must never change;
- `Source: "{#BundleDir}\*" ... recursesubdirs createallsubdirs` — the bundle, verbatim;
- `UninstallDisplayIcon` so Apps & features shows the game rather than a blank sheet;
- a Start-menu entry, an uninstall entry, and an unticked desktop shortcut;
- `SetupIconFile` and `SignTool` are present as commented lines: both wait on assets that do
  not exist yet.

**The trap:** Inno's preprocessor reads a double-quoted string C-style, so
`#define BundleDir "D:\dist\p6"` would swallow `\d` and `\p`. Every path that reaches a
`#define` goes through `inno.escapeIsppString` first; section lines such as
`Source: "{#BundleDir}\*"` are *not* preprocessor strings and keep their single backslashes.

`build-installer.cmd` (CRLF endings — `cmd.exe` mis-parses a `goto` label in an LF-only batch
file) runs `ISCC.exe` from `PATH`, then `%ProgramFiles(x86)%\Inno Setup 6`, then
`%ProgramFiles%\Inno Setup 6`, and otherwise prints:

```
ISCC.exe was not found.
Install the free Inno Setup 6 compiler and run this again:
    winget install JRSoftware.InnoSetup
```

Running it produces `<Name>-setup.exe`; silent install and uninstall
(`/VERYSILENT /SUPPRESSMSGBOXES /NORESTART`) are documented in the script's header.

## Web (`--web`)

`zigame build <dir> --web` (`src/package/web.zig`) packages the game for a browser tab:
`<out>/<Name>-web/` holds the page (`index.html`, `zigame.js`, `zigame-ui.js`, `zigame-typing.js`, `zigame-touch.js`, `zigame-net.js`, `zigame-audio.js`,
`zigame-webgpu.js`, `wgpu-layout.js` — embedded in the zigame binary), the design system's
faces under `fonts/`, the game module `zigame.wasm` (the engine built for `wasm32-wasi` by
`zig build web`, found by `--wasm`, `ZIGAME_WEB_WASM`, or `web/zigame.wasm` beside the zigame
binary's folder) and `game.tar` — the project in the single-file payload's format and layout
(`zigame-launch.json` first, then `game/…`, sorted, times zeroed; `src/package/web_archive.zig`),
carrying exactly what a folder bundle's `game/` carries, and the engine's pictures of smoke and fire its
effects need (docs/EFFECTS.md → "In a browser"). `<out>/<Name>-web.zip` is that folder
with `index.html` at the zip's root — itch.io's rule for an HTML5 upload, which a folder
bundle's zip (under `<Name>/`) would break.
`THIRD_PARTY_NOTICES.md` and `zigame-LICENSE.txt` sit beside the page in both ("Licences and
notices"); the notices carry the faces' licence too.

```
$ zigame build my-game --web
built My Game for the browser into D:\games\my-game\dist\My Game-web
  the page: index.html, 4 scripts, 3 faces  561.2 KB
  zigame.wasm  4.6 MB  (from D:\Tools\zigame\web\zigame.wasm)
  game.tar  12 files, 49.5 KB
zip: D:\games\my-game\dist\My Game-web.zip  2.0 MB  (index.html at its root: itch.io's HTML5 upload)
next: serve that folder over http (a page opened from a file cannot fetch its game), or upload the zip to itch.io as an HTML5 game
```

A project with native code (`src/root.zig`) has it linked into the module with the engine
archive beside it, for a trusted project only (docs/WEB.md → "Native code"). Refused before
anything is written, each with its sentence: that project untrusted, or with no archive or no
pinned Zig; a project `check` refuses; a file
that is not the web game module (not WebAssembly, an export the page calls missing, an import
the page cannot answer — `web.checkModule`); a folder that is not a previous web build. A
3D-physics game builds like any other: the module has Jolt, single-threaded. `--web` builds
on its own. How the page plays it, what it keeps and the gate that proves it:
docs/WEB.md → "The page", "Saves", "Building for the web".

**Before the first push:** create the page on itch.io yourself (`butler push` cannot create one;
its key has only the `wharf` scope, so it cannot list your games either), and verify the account's
email address — until then every push fails with `itch.io API error (400): /wharf/builds: Please
verify your account's email address before uploading a build`. A draft page answers 404 to
anyone logged out; Restricted (a password) lets a tester in.

**On the itch.io page** (the person's, once per upload): Kind of project **HTML**; the zip
uploaded with **This file will be played in the browser** ticked (a `butler push` to the
`html5` channel — `/publish`'s Web target — needs the same tick once); then the embed options:
the viewport size it opens at (any — the page's canvas follows the iframe), **Click to play**
left on (that click is what hands the game the keyboard, and lets sound start once the page
makes any), the **Fullscreen button** as wanted (the page has none of its own; after pressing
it the player clicks the game once, and "Click to play" over the game says so), **Mobile
friendly** only for a game that plays with the pointer alone (a touch is the pointer; there
are no on-screen keys). What the embed changes and the check that plays the zip that way:
docs/WEB.md → "On itch.io".

## Cross-packaging (runtimes)

`zigame build` copies the running executable, so on its own one machine packages for its
own platform. A **runtime** is the same engine built for another platform: the engine's
release workflow builds one per platform on a tag and attaches it to the GitHub Release
("The engine's release" below), and the engine **pins** them, so a Windows machine can emit
a Linux tarball and a Mac `.app`. Code: `src/package/runtimes.zig`.

```
zigame build <dir> --target linux-x86_64        # dist/linux-x86_64/<Name>/, the Linux zigame inside
zigame build <dir> --targz --mac-app            # this machine's bundle, plus the Linux tarball and
                                                # the .app, each around its own platform's runtime
zigame runtimes [ls [--json]]                   # what this engine pins, what is cached
zigame runtimes fetch <target|all>              # download ahead of time (a build does it on demand)
zigame runtimes pin <tag> --out <file>          # maintainers: pin a release ("The engine's release")
```

Targets are `windows-x86_64`, `linux-x86_64` and `macos-aarch64` — the updater's keys, so a
runtime and an update name a platform the same way.

**The pin.** `src/package/runtimes/<engine version>.json` is embedded in the binary, one
file per engine version (a new version is a compile error until its file exists, even an
empty one):

```json
{
  "zigame_runtimes": 1,
  "engine": "1.0.0",
  "release": "https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.0.0",
  "targets": {
    "linux-x86_64": { "url": "https://github.com/…/zigame-linux-x86_64", "size": 51234567, "sha256": "…" }
  },
  "web": { "url": "https://github.com/…/zigame.wasm", "size": …, "sha256": "…" }
}
```

It is refused whole if the marker is not 1, a member or a target key is unknown, a URL is
not `https://`, a size is 0 or over 1 GiB, or a digest is not 64 lower-case hex. It carries
no signature: it is embedded, so it is exactly as trustworthy as the binary that carries it,
and the digests bind the downloads to it. `"web"`, optional, is the browser module `zigame build
--web` ships (docs/WEB.md → "The browser module in a release"), held to the same rules and
cached as `web-<digest>/zigame.wasm`; `"web_archive"`, optional, is the engine archive a
project's own Zig is linked with for the browser, cached as
`web_archive-<digest>/libzigame-web.a`. For a platform the
pin does not name, `--target` and that platform's artefacts say so and name the alternatives
(build on that platform, or `zigame publish-workflow`).

**The rules** (`runtimes_tests.zig`):

- the target this machine is ships the running executable and never touches the network;
- another target's runtime is fetched **on demand** through the updater's `Fetcher` (the
  same seam — no test opens a socket) into the per-user cache, `%LOCALAPPDATA%\zigame\runtimes`,
  `~/Library/Caches/zigame/runtimes` or `$XDG_CACHE_HOME/zigame/runtimes` (else
  `~/.cache/…`), under `<target>-<first 16 hex of the digest>/zigame[.exe]` — so a
  refreshed pin can never be answered by stale bytes;
- **bytes that do not match are never run and never shipped**: the download goes to a
  private `.partial-<nonce>` name, is checked for size (it stops one byte past the pin),
  SHA-256 and executable format (PE, ELF or Mach-O by its first bytes — a release that
  attached the Windows build under the Linux name is refused even though its digest is the
  pinned one), and only then renamed into place; a cached file is **re-hashed on every
  use** and fetched again when it no longer matches;
- offline (no fetcher), a cached runtime still resolves and a missing one is
  `RuntimeNotCached`; a target the pin does not name is `RuntimeNotPinned` before any request.

**The bundle for another platform.** `bundle.build` takes `.target` and the launcher to ship
(`.executable`, the resolved runtime). The launcher must be that platform's executable
(`LauncherNotForTarget`, checked before anything is written), it is named for that
platform (`<Name>`, no `.exe`, whatever machine packaged it), and the bundle goes to
`<out>/<target>/<Name>/`, so it never replaces this machine's own `<out>/<Name>/`. The
platform packagers check the same thing once they know their target: `linux.write` with
`.target` refuses a launcher that is not ELF (the old behaviour shipped a Windows `.exe`
inside a Linux tarball) and takes the arch from it; `mac_app.write` refuses one that is not
Mach-O. `--update` for another platform is refused (`CrossTargetUpdate`): an update is
published from the platform it is for, or from the GitHub workflow. A Windows bundle made
on Linux or macOS keeps the runtime's own PE resources: the game's icon and version are
stamped into the executable only on Windows (the resource API is Win32's), so build the
Windows artefacts on Windows or in the workflow when the icon matters.

**The Mac `.app` skeleton.** What a machine that is not a Mac can make for macOS is the
`.app` itself: the macOS runtime in `Contents/MacOS` (checked to be Mach-O), the game in
`Contents/Resources`, `Info.plist` and the icon — **unsigned** (`codesign` and
`notarytool` exist only on a Mac and need an Apple Developer account) and **not a `.dmg`**
(`hdiutil` is macOS-only). A downloaded unsigned `.app` is quarantined by Gatekeeper;
`make_dmg.sh` beside it finishes the job on a Mac, and the GitHub workflow's macOS job does
it on every tag. The Metal surface draws on a real Mac (docs/RENDERING.md → "The
surface, per platform").

**Version skew.** A runtime is pinned per *engine version*, so a development build between
releases packages other platforms with the runtimes of the last release of its version —
older than itself. This machine's own platform always ships the running build.

### The engine's release

`.github/workflows/release.yml` runs on a `v*` tag of this repository. It refuses a tag that
is not `v` plus `src/version.zig`'s version, makes the GitHub Release, builds and smoke-tests a
runtime for each platform, and attaches the runtimes, the editor's downloads (below) and
`runtimes.json`, which `zigame runtimes pin <tag>` turns into `src/package/runtimes/<engine>.json`.
It signs the Mac's files and the update list itself ("What signs a release", below), and its page ends
with a table of what the release holds and what is left for a person to do.

It also refuses a commit whose whole GPU tier did not pass: a pull request runs only the tests nearest
its change, and the nightly run all of them (docs/TESTING.md → "CI"). So before a tag, run the tier on
the commit it will name, `gh workflow run ci.yml --ref main -f gpu_only=true`, about 45 minutes.
`tools/ci/release_gate.sh` finds that run, or the night's, and waits for one still going. For a commit
that has none, it prints the command (`bash tools/ci/release_gate_test.sh` tests it).

A **pre-release** tag (`v1.1.0-rc.1`, a SemVer pre-release after the `-`) makes a GitHub
pre-release that is never the latest (`tools/ci/release_flags.sh`, tested by `bash
tools/ci/release_flags_test.sh`), and it has no MSI. `releases/latest` and every
`releases/latest/download/<asset>` link (the install links, the updater, the version check)
keep naming the newest full release.

A full release isn't the latest at first either: its files arrive over an hour, and until then those
links would find nothing. Try the downloads first, then make it the latest:
`gh release edit v1.1.0 --latest`.

A **trial** of the whole workflow runs every night and on a pull request that changes it or a script
only it runs: it builds, smoke-tests and packages every platform, signs and attaches nothing, so a
break in the release build shows before a tag does. (`bash tools/ci/release_runtime_test.sh` checks
that no step can publish from one.) On each platform it also plays the museum's games on the released
1.0.0 and on the new build (`tools/ci/old_games.sh`, docs/TESTING.md → "The museum").

**The Linux runner is almost too small for the compiler**: zigame takes it 17 GB in ReleaseFast, and the machine has 16 GB. So
the job gives it up to 12 GB more swap, and says how much memory and swap was left at the worst moment, as a warning
under 4 GB.

Every runtime is built for the **baseline CPU** of its platform, any x86-64 PC and any Apple silicon
Mac: `-Dcpu=baseline` on Linux, `-Dtarget` on Windows (which means the same), and an M1 runner on the
Mac, where SDL's build takes a CPU named for a cross build. A build that names neither is for the CPU it
is built on and stops with an illegal instruction on an older one, so `-Drelease=true` refuses one for
anything newer. The Linux job also runs its zigame on an emulated CPU with nothing newer than SSE3.

### What signs a release

Four jobs of the release's run sign, and none of them compiles anything:

| Job | What it signs | With |
| --- | --- | --- |
| `mac` | the Mac's runtime, `zigame.app` and the `.dmg`, and Apple notarizes each (`tools/mac/sign_release.sh`) | a certificate, a secret |
| `windows` | the Windows runtime and the `zigame.exe` of the zip | Microsoft's Artifact Signing, no secret |
| `windows-msi` | the installer, which holds that `zigame.exe` | the same |
| `update` | `zigame-update.json`, the list an installed zigame updates itself from (`tools/ci/release_list.sh`) | the release key, a secret |

`mac` and `update` use GitHub's own actions alone, and Windows' two jobs also Microsoft's `azure/login` and
`azure/artifact-signing-action`. Each is pinned by its commit.

**Microsoft's two actions have to be allowed first.** Where a repository's settings allow GitHub's own
actions alone (Settings → Actions → General), GitHub refuses the whole workflow for naming another: no
job of it starts, so there is no trial, and a version tag makes no release for any platform. An admin of the
repository allows these two, by these commits and no others:

```bash
gh api -X PUT repos/<owner>/<name>/actions/permissions/selected-actions \
  -F github_owned_allowed=true -F verified_allowed=false \
  -f 'patterns_allowed[]=azure/login@dd104cccd42cbd608de2c6d3d0c5822097a29b4e' \
  -f 'patterns_allowed[]=azure/artifact-signing-action@c7ab2a863ab5f9a846ddb8265964877ef296ee82'
```

It replaces the whole list, so name what else your repository allows, too. A new version of either action is
a new commit: change it here as well (`release_workflow_test.sh` compares), and have an admin run the
command before the merge. Dependabot offers these two in a pull request of their own, whose checks fail
until both are done. A workflow that was refused can't say so. `ubuntu-latest`, the check that a merge
needs, asks GitHub how its run ended and fails with the reason, for a pull request and every night
(`tools/ci/release_refused.sh`).

| Secret | What it is | Job |
| --- | --- | --- |
| `MACOS_CERT_P12` | the Developer ID certificate with its key, a `.p12` in base64 | `mac` |
| `MACOS_CERT_PASSWORD` | that file's password | `mac` |
| `APPLE_SIGN_IDENTITY` | the identity in it that signs, `Developer ID Application: … (TEAM)` | `mac` |
| `ASC_KEY_P8` | the App Store Connect key that Apple's notary asks for, the `.p8`'s text | `mac` |
| `ASC_KEY_ID`, `ASC_ISSUER_ID` | that key's ID, and its issuer's | `mac` |
| `ZIGAME_UPDATE_KEY` | the release key, the text of the file that `zigame update new-key` wrote | `update` |

**Only a version tag reaches the secrets.** They are in the GitHub environment `release`, which is
limited to tags named `v*`: GitHub gives them to such a tag's own run, and to no branch, pull request or
nightly run, whatever its workflow says. So who can make a `v*` tag can read them, and the repository's
ruleset for these tags says who that is. A release that is built again has to run from its tag, too:

```bash
gh workflow run release.yml --ref v1.1.0 -f tag=v1.1.0
```

Started from a branch, the run says so and publishes an unsigned Mac runtime and unsigned Windows files,
without a `.dmg` or an update list. A release that has its update list is finished, and no job replaces its
downloads any more, whichever is run again: installed copies trust the digests in that list.

**What is signed is the tag's commit.** The first job settles which commit that is, and every later one
takes that commit, never the tag's name: a branch can have the same. A run that publishes reads no cache,
and its packages are checked against the hashes the source names (`tools/ci/packages.sh`), since Zig
takes one that it finds in `zig-pkg/` as it is.

**No program of ours runs beside the certificate.** The runtime job, which has no secret, hands the
unsigned runtime over with the `zigame.app` it made of itself. The `mac` job checks that they belong
together, and puts the certificate and the notary's key in a keychain of that run alone
(`tools/mac/ci_keychain.sh`), which it deletes whatever happened, before it attaches anything. The update
list is the one exception, because zigame writes and signs it: the release's own Linux zigame sees that
one key, and never Apple's, once its SHA-256 was found to be the one in `runtimes.json`. It signs only
with the key whose public half is built into it.

**The release never promises what it lacks.** `runtimes.json` names the signed Mac runtime from the start,
and only files that are on the release as this run made them. When signing or notarizing fails, the run
fails, and the release has no Mac files and no update list, rather than unsigned ones: `gh run rerun <run>
--failed` tries again. The signed `.dmg` is opened and used on a Mac without a secret before the update
list names its app. The list waits for every job that makes a file: after one that failed there is none,
even where an earlier try left the file, and `--failed` still completes the release. A pre-release's list
goes on `channel-pre` at once; a full one's waits for a person.

**Windows' files are signed without a secret.** Microsoft's Artifact Signing keeps the key, and signs for
who it knows. `windows` and `windows-msi` are the only jobs with `id-token: write`: GitHub gives them a
token that says which run of which repository they are, and Azure lets in one that is of this repository and
of the environment `release`. The sign-in names no subscription (`allow-no-subscriptions`): the app has a
role on the certificate profile alone, and signing needs no more. What they need to know is no secret, so it
is in the repository's **variables** (Settings → Secrets and variables → Actions → Variables, and not
in the environment's, because `windows-files` reads the publisher too and is in no environment):

| Variable | What it is |
| --- | --- |
| `AZURE_CLIENT_ID` | the app registration that has the role *Artifact Signing Certificate Profile Signer* on the certificate profile, and no other |
| `AZURE_TENANT_ID` | the directory it is in |
| `WINDOWS_SIGNING_ENDPOINT` | the address of the account's region, like `https://weu.codesigning.azure.net` |
| `WINDOWS_SIGNING_ACCOUNT`, `WINDOWS_SIGNING_PROFILE` | the signing account, and its certificate profile |
| `WINDOWS_SIGNING_PUBLISHER` | the name that Windows shows, exactly as the certificate says it |

With all six a release signs its Windows files. With none it says so in a notice and leaves them unsigned.
With only some, or when signing fails, the run fails, and the release goes without the files that were to be
signed and without an update list, rather than with unsigned ones: `gh run rerun <run> --failed` tries again.

**What is signed is what was built.** In the whole run, the Mac's and Windows' files, the pin entries of
`runtimes.json` and the digests of the update list go from job to job by their artifact's number, which the
job that made it hands on. They never go by a name or a pattern, under which another job of the run could
put other files (`release_workflow_test.sh` holds every download to that, a new one too). And a job can pin its
own platform alone.

The installer is made by a job of its own, with tools from elsewhere, and a signature covers whatever is in
it. So nothing may come beside it (`tools/ci/release_windows.sh installer`), and it is looked into before it is
signed, and again before it is attached (`tools/windows/check_installer.ps1`). It has to hold the files of the
zip's folder, byte for byte, and no other. Its cabinet and its icon have to be there, and nothing in it twice:
Windows Installer would take one of the two and say nothing. Its database, which says where the files go, what is
removed and what the Start menu starts, is compared row for row with `tools/windows/installer.tsv`. Nothing of it
is run for that. A change of `tools/release/zigame.wxs` changes those rows: the check, in the pull request's own
trial, names each that is new and each that is gone. Write them into the list, and the list's sum into
`tools/ci/release_installer_test.sh`, which runs the check without Windows, over a stand-in for the installer.

**Which Windows files** is written down in `tools/windows/signed.txt`: every program that the runtime, the
zip and the installer hold, ours or signed by somebody else. A program is told by its first bytes, whatever
its name. One that the list lacks stops the run, a trial too (`tools/ci/release_windows.sh`).

**A signature is looked at before anything is attached** (`tools/windows/check_signed.ps1`), by the job that
signed and again by `windows-files`, which can sign nothing: `signtool verify /pa /all`,
`Get-AuthenticodeSignature`, the publisher's name, and a timestamp of Microsoft's. The certificates live
three days, and a signature without a timestamp ends with them. What goes by a file's digest is made after
that, from the signed files: the zip (`zigame runtimes bundle --signed`), `runtimes.json` and the update
list. Nothing changes a program after it was signed. An update renames and copies the file as it is, and
a game made from it loses the signature first ("What `zigame build` does with it", below).

A signature says who made a file. A new file can still get a SmartScreen warning until it has a reputation.

**In a copy of the repository** (a fork) the environment is empty, and there are no variables. Each job then
says in one notice what is missing, and the release comes out with an unsigned Mac runtime, unsigned Windows
files, no `.dmg` and no update list. To sign your own, make the environment `release`, limit it to `v*` tags
before you put the secrets in, say in a ruleset who can make such a tag, and change what names this project:
`team` and `preferred` in `tools/mac/sign_release.sh`, `release_repository` in `src/package/runtimes.zig`,
and your key's public half in `src/package/update_release_key.zig`. For Windows, allow Microsoft's two
actions (above), set the six variables, and give your app registration a federated credential for the
environment `release` of your repository. Its subject starts with what `gh api
repos/<owner>/<name>/actions/oidc/customization/sub` calls `sub_claim_prefix`, and ends in
`:environment:release`.

**Microsoft Defender** looks at the Windows runtime and the zip in every run, trials too, before either is
attached, and after they were signed (`tools/ci/defender.ps1`, in `windows-files`). GitHub's machines come
with its live protection off, so the job turns it on, with today's definitions, while zigame makes, packages
and plays a game; then Defender's scanner reads every file. Where the live protection stays off, a warning
says so and the scanner decides alone, once it has found a harmless test file. When Defender takes a file
for malware, the job stops and names it, what it was taken for and the definitions. Those change every day
and can be wrong, so the log also says how to try again, and how to publish without the check (`-f
defender=skip`). The MSI holds the same `zigame.exe` and is not looked at itself.

`bash tools/ci/release_workflow_test.sh` holds the workflow to all this: it reads which job sees what,
and runs the steps as they are written over a fake `gh`. The scripts have tests of their own, with
every tool of Apple's and Microsoft's a stand-in (`tools/ci/release_*_test.sh`, `tools/mac/*_test.sh`),
and a trial makes the keychain on one of GitHub's Macs, from a certificate made on the spot
(`tools/mac/ci_keychain_rehearsal.sh`), while the repository's variable `MAC_CHECKS` is `on`
(docs/TESTING.md → "CI").

A trial also signs its Windows files, with the real `signtool` and a certificate made on the spot
(`tools/windows/sign_rehearsal.ps1`, the job `rehearsal-windows`). It sees that the check above refuses a
file without a signature, without a timestamp, of another publisher or changed since, and an installer that
holds another program or was changed to do more; that a game made from the signed zigame is byte for byte
the one made from the unsigned, and plays; that a person can sign that game as their own; and that the
signed installer installs. What it can't try is Microsoft's service itself.

### The editor's downloads

What a person installs is zigame itself, wrapped for its platform by `zigame runtimes bundle
[--out <dir>]` (`src/package/editor_downloads.zig`, run on the binary to wrap). None carries a launch file, so `launch.findNear` finds
nothing and each opens the editor's welcome sheet; each carries `LICENSE` and
`THIRD_PARTY_NOTICES.md` as the binary embedded them; the asset names carry no version.

| Asset | Inside |
| --- | --- |
| `zigame-macos-aarch64.dmg` | `zigame.app` (`Contents/MacOS/zigame`; `Info.plist`: `dev.zigame`, the version, developer tools, macOS 11; `Resources/`: `zigame.icns` and the licences) beside a link to `/Applications` (`tools/mac/make_dmg.sh`) |
| `zigame-windows-x86_64.zip` | `zigame/zigame.exe` (stamped with the editor's icon and its name, version and publisher, Lightning Studio LLC), `zigame/LICENSE`, `zigame/THIRD_PARTY_NOTICES.md` |
| `zigame-linux-x86_64.tar.gz` | the same `zigame/` folder, `zigame` executable |
| `zigame-linux-x86_64.AppImage` | `zigame.AppDir`: `AppRun` (execs `usr/bin/zigame`), `zigame.desktop`, `zigame.png`, the licences in `usr/share/doc/zigame/` |
| `zigame-windows-x86_64.msi` | the zip's three files and `zigame-install.json`, installed per user ("The MSI", below) |
| `zigame-macos-aarch64.app.tar.gz` | the signed, notarized `zigame.app`, for zigame's own updates ("zigame updates itself") |
| `zigame-update.json` | the signed list of the downloads above that an update trusts |

`runtimes bundle --signed <folder>` makes the Windows zip again from a `zigame/` folder whose `zigame.exe`
was signed since, and refuses one that has no signature.

A Linux copy leaves out the engine's debug information as a packaged game's does ("Debug
information"); a Mach-O or PE has none inside. Each carries the editor's icon (below).

**Installing it** (what the README's download table leaves out):

- **macOS:** open the `.dmg`, drag **zigame** onto **Applications**, open it from there or
  Launchpad. The app is signed and notarized by Apple. The command line is
  `/Applications/zigame.app/Contents/MacOS/zigame`.
- **Windows:** right-click the zip → Extract All, run `zigame\zigame.exe`. It is not
  code-signed, so the first run shows SmartScreen's "Windows protected your PC": More
  info → Run anyway. A PC with **Smart App Control** on (some with Windows 11) refuses it
  outright, with no Run anyway: it runs there only with Smart App Control off (Windows
  Security → App & browser control), which is a choice for the whole computer.
- **Linux:** `chmod +x` the AppImage and run it; if it says FUSE is missing, run it with
  `--appimage-extract-and-run`, or use the tarball (`tar -xzf`, then `zigame/zigame`).
- **One program:** the editor, the command line and the launcher inside every game it
  packages. For the command line, run it from a terminal or put it on `PATH`.
- **The bare executables** beside the downloads (`zigame-windows-x86_64.exe`,
  `zigame-linux-x86_64`, `zigame-macos-aarch64`) are the runtimes `zigame build` packages games
  with ("The engine's release"); each runs as the editor too.
- **Graphics:** zigame draws through the system's GPU driver: Direct3D 12 or Vulkan on Windows,
  Vulkan on Linux, Metal on macOS.

**Building it from source.** A fresh clone needs the exact Zig build named in `.zigversion`:
`tools/zig_bump.sh` fetches it, and `tools/zig` (on Windows `tools\zig.cmd`) runs it; a Mac also
needs Xcode's SDK, and on NixOS everything runs inside `nix develop`. Every other dependency is
fetched and built by the build, so the first build takes a few minutes. Build ReleaseFast, as the
downloads are (`tools/zig build -Doptimize=ReleaseFast --prefix zig-out-release`): a Debug build
is for the tests, its editor runs several times slower, and the games it packages carry a Debug
runner (`zigame build --single-file` makes a 675 MB executable from one). It is for this machine's own
CPU: add `-Dcpu=baseline` when other people will run the games it packages.

**Opened from Finder or a desktop file.** macOS gives an app opened from Finder, the Dock or
Spotlight launchd's PATH (`/usr/bin:/bin:/usr/sbin:/sbin`) and no shell profile, so an agent
CLI installed with Homebrew or npm, and the `node` an npm one runs on, are off it. The first
thing `main` does is `program_path.widenForLaunch`: it appends `/opt/homebrew/bin`,
`/opt/homebrew/sbin`, `/usr/local/bin` (Linuxbrew's on Linux), `~/.local/bin`,
`~/.npm-global/bin`, `~/.volta/bin`, `~/.bun/bin` and nvm's newest `node`'s `bin`, those
that exist and are not on PATH yet, after the person's own entries, for this process and
every child. Git needs nothing: `/usr/bin/git` is Apple's shim to Xcode's or the Command Line
Tools' git. macOS also passes `-psn_0_<n>` to an app it opens for the first time after
Gatekeeper's question; `zigame` drops it rather than refuse it as an unknown command (which
closed the app, or a packaged game, before its window). Such a program may have only 256 files open
on a Mac, 1,024 on a Linux desktop: `main` asks for 4,096 (`src/util/open_file_limit.zig`), for this
process and every child. So do `zigame-server` and a game with a `main` of its own.

### zigame updates itself

A downloaded zigame puts a newer release in place itself, without a reinstall
(`src/package/update_engine*.zig`, the editor's side in `src/editor/update_notice.zig`). Nothing
downloads until the person asks: **Update and restart** on the line that says a newer version is
out (and beside **Check for updates**' answer in Settings → Updates), `zigame update
apply`, or the agent's `apply_engine_update`, which asks on the approval card every time (no
Always allow). **Install updates automatically** in the same Settings section (off by default,
and only with the daily check on) downloads a newer version in the background; it goes in the
next time zigame starts. While a download runs, the line says how much has arrived and of how much
(the signed list's size), with a bar and **Cancel**, which stops it at its next write and deletes
what arrived (`update.Watch`).

**What it trusts.** Every release carries `zigame-update.json`, a list in the games' manifest
format (below, "The manifest") with `"product": "zigame"`, the version, and one target per kind
of install, each with its URL, size and SHA-256, signed with zigame's release key (Ed25519). The
public half is built into the program (`src/package/update_release_key.zig`); a build whose key
is left empty never updates itself. The list's signature is checked before anything in it is
read, and a list without `"product": "zigame"` (a game's) is refused, as is one past its
signed `expires` (`zigame update sign` writes 180 days from signing), so an old list cannot be
served again to hold an install back. The download must be `https://`, exactly the listed size
(longer or shorter is refused while it arrives), and match the digest; the program inside must be
one for this machine (its executable format, or the `.msi`'s); on macOS the whole app must pass
`codesign --verify --strict --deep`, Gatekeeper (`spctl --assess --type execute`) and carry the
running app's Team ID (skipped only when `codesign` says the running app is not signed at all).
Anything else leaves nothing behind and the installed version untouched. `runtimes.json` stays
the runtimes' pin and is not what an update trusts.

**Which releases: the channel.** `stable`, the default, reads GitHub's latest release
(`releases/latest/download/zigame-update.json`), which is never a pre-release. `pre-release`
(Settings → Updates → **Offer betas and release candidates**, `zigame update channel
pre-release`, the agent's `set_update_channel`) reads the fixed release `channel-pre`
(`releases/download/channel-pre/zigame-update.json`, and its `runtimes.json` for the version
check), whose files are copies of the newest release's, full or pre-release (below, "Signing a
release's list"). The same key, expiry and checks apply to both, and either way only a version
newer than the one running is offered, by SemVer's order (`1.1.0-rc.1` < `1.1.0-rc.2` <
`1.1.0-rc.10` < `1.1.0`, `update.isNewer`): back on `stable` while a release candidate runs,
nothing is offered until a newer full release, and a pre-release staged for the next start (not a
Go back) is dropped with its download (`update_engine_swap.dropPreRelease`, by the editor each
frame and by `zigame update channel stable`, since the next start would put it in place first).
The channel is kept in `editor.json` (`update_check.channel`), never in a project; a word a later
zigame writes there reads as `stable`. Changing it forgets what the last check found, so the next
check reads the new channel at once.

**Believed again at the swap.** The signed list is kept beside the download, as it was signed
(`list.json`), and the swap believes nothing else: before anything moves it checks the list's
signature and the download's size and digest again, checks that the version is newer than the one
running, unpacks the download afresh and checks it again (on macOS the whole app, with `codesign`
and Gatekeeper). Going back, the kept version's digest (every file, its size, its executable bit
and every link: `previous.json`) and, on macOS, the app's signature are checked again. A changed
download is deleted; one that a full disk kept from being unpacked waits for the next start. A kept
version that is changed, or whose signature is refused, is deleted and Go back is gone (a check that
could not run leaves it kept, to be asked again).

**Where it keeps what.** The work folder (the download, its list, the markers, the locks) is the
person's own, never in the install's folder: `%LOCALAPPDATA%\zigame\update\<id>` on Windows,
`~/Library/Application Support/zigame/update/<id>` on macOS, `$XDG_STATE_HOME/zigame/update/<id>`
(else `~/.local/state/…`) on Linux, `<id>` being a digest of the install's path. It is made
`0700` and refused when it is a link, or anyone else can reach it. Only a swap writes beside the
install, in the side folder `.zigame-update/` (made then, `0700`, refused the same way): the
version unpacked for the swap, the one going out, and the one kept for Go back, on the install's
volume so each moves by a rename.

**Which copies update themselves**, found from the running program's path:

| Install | Recognised by | Download (`zigame-update.json` target) | Side folder (the swap's) |
| --- | --- | --- | --- |
| The Windows zip, unpacked | `zigame.exe` with `LICENSE` and `THIRD_PARTY_NOTICES.md` beside it | `zigame-windows-x86_64.zip` (`windows-x86_64-zip`) | `<folder>\.zigame-update\` |
| The MSI | the same, with `zigame-install.json` saying `"kind": "msi"` | `zigame-windows-x86_64.msi` (`windows-x86_64-msi`) | none: the work folder |
| macOS | `<name>.app/Contents/MacOS/zigame` | `zigame-macos-aarch64.app.tar.gz`, the signed and notarized app (`macos-aarch64-app`) | `.zigame-update/` beside the app |
| The AppImage | `$APPIMAGE`, run from its own mount (`$APPDIR`) | `zigame-linux-x86_64.AppImage` (`linux-x86_64-appimage`) | `.zigame-update/` beside it |
| The Linux tarball, unpacked | `zigame` with the two licences beside it | `zigame-linux-x86_64.tar.gz` (`linux-x86_64-tar`) | `<folder>/.zigame-update/` |

Any other copy (a package manager's, a build from source, a bare runtime), a folder the person
cannot write, and a machine with no folder of the person's own to work in say so in Settings and
keep **Download**, which opens the release page; so does a copy the release has no download for. zigame 1.0.0 has no updater: a 1.0.0 install moves to the
first version with one by hand, once.

**When it goes in: never while zigame runs.** Each editor of an install holds `in-use.lock`
shared. The swap needs it alone, so it happens only before the window opens (a staged version
waits for the next start) or right after **Update and restart** closed the editor, which then
starts the new program on the same project, and nothing else of its command line (a `--say` turn
is never sent twice), the updater window showing it (below); a second editor of the same install
still open holds it off (the button says to close it first). `zigame update apply` swaps at once
when no editor of the install is open.
Whoever changes who holds the lock takes `gate.lock` first, so an editor starting during a swap
waits for it rather than open without its lock. Each editor also holds a mark of its own in
`editors/`; another tells whether it is open from that, never letting go of its own lock to look.

**The swap** moves each entry of the install (the program, the licences; the whole `.app`, the
AppImage file) under a journal (`swap.json`). A file the system lets a rename replace is copied
to `outgoing/` and the new one renamed over it, so something is at its path at every moment; the
`.app` (a folder) and Windows' running program (never renamed over) move aside to `outgoing/`
and the new one in, two calls apart. A step that fails puts every entry back at once; when that
fails too (a file held open), `outgoing/` and the journal stay, never deleted, and the next start
puts the old version back from them, as it does after a crash part way; a crash once every new
entry was in is finished instead. A running program is renamed through `rename_running.zig`.

**Going back.** The version an update replaced is kept in `previous/` (`previous.json` records
its version and digest), so Settings shows **Go back to <version>**, and `zigame update rollback`
and the agent's `rollback_engine_update` (asked every time, like `apply_engine_update`) do the
same: nothing downloads. The version swapped in starts on trial (`trial.json`), whether an update
or the person's Go back put it there: a start that does not last `trial_seconds` (15 s) counts
against it, and after two the next start goes back to the version before by itself; the line over
the chat says so once. The start a swap makes is counted by the program that made it, before the
new one runs (it tells the new one so through `ZIGAME_UPDATE_LAUNCH`), so a program that dies
before its window opens still counts. A version gone back from, by itself or by the person's Go
back, is not downloaded again by Install updates automatically (`went_back.json`); **Update and
restart** still installs it.

**Projects keep their engine.** Updating the editor changes no project: `project.json`'s
`engine`, the runtimes a project packages with, and the runtimes pinned for older versions stay
as they are.

### The updater window

Putting an update in place, a Go back, the return after failed starts and an MSI install show in a
small window of their own (`src/updater/`), like Steam's updater: an ordinary window with the
system's frame that never raises itself over another app. It is drawn on the CPU with the editor's
colours and the design system's faces, and shown through SDL's software renderer, so it needs no
GPU. It opens when a start puts a waiting update in place, after **Update and restart** closed the
editor, and in the MSI helper (`update finish-msi`). It lists the steps (verifying the download,
unpacking, checking the program, or on macOS the app's signature, putting it in place, starting
zigame <version>; an MSI waits for zigame to close and runs Windows Installer instead), a bar, and
**Release notes**, the version's release page. Nothing in it stops the work half way.

**It stays until the new editor's window is up.** Before it starts the new program, the window
makes a ticket in the work folder (`editors/<token>.start`) and names it to the program
(`ZIGAME_UPDATE_SHOWN`). The new editor holds the ticket's lock from its start and marks it after
its first frame is presented; the window closes then. A program that ends before that is told at
once ("zigame 1.1.1 closed while starting"). One that has not shown a window after 2 minutes is
told too ("zigame 1.1.1 has not opened yet"), and the window keeps watching and closes when it
does. A program the window could not start says so as well.

**A failure is said in plain words**, with **Go back to <version>** (when a version is kept),
**Open release page** and **Close**. Go back puts the kept version in place in the same window
and starts it. Close after a swap that did not go in opens the version still installed; after a
start that did not show a window, it leaves the new version on trial, so the rule of two failed
starts still applies. The return after two failed starts says why in its title ("zigame 1.1.1
closed twice at start, so zigame is going back to 1.1.0"). The MSI helper offers no Go back:
Settings or `zigame update rollback` goes back.

With no display (on Linux, neither `WAYLAND_DISPLAY` nor `DISPLAY`; anywhere, a window SDL cannot
open) there is no window and the update goes in as before. `zigame update apply` and `zigame
update rollback` stay text only.

### The MSI

`zigame-windows-x86_64.msi` installs zigame for one person, with no administrator prompt, into
`%LOCALAPPDATA%\Programs\zigame` (`zigame.exe`, the licences, `zigame-install.json`), adds
**zigame** to the Start menu and to Settings → Apps (uninstall it there). A newer MSI replaces an
older one in place (a major upgrade on one UpgradeCode), as does the same version again or an
older one (Go back). A release signs it and the `zigame.exe` in it when the repository can ("What signs a
release"). Without a signature SmartScreen warns on the first run (More info → Run anyway), and
Smart App Control refuses it, as for the zip.

It is built on Linux with wixl (msitools, and on Ubuntu the package `wixl` as well) from a Windows zip:
`tools/release/make_msi.sh zigame-windows-x86_64.zip <version> <out-dir>` (`tools/release/zigame.wxs`),
and read back with `tools/release/check_msi.sh <msi> <version>`: per user, the folder, the four
files, the Start-menu entry, and the upgrade rows. `tools/release/msi_test.sh` runs both on a
stand-in zip, and checks that an installer for every user fails the check (it skips without
them). `release.yml`'s `msi` job makes and checks it, and `windows-files` attaches it; a
pre-release (`v1.1.0-rc.1`) has none, as Windows Installer versions are numbers only.

An MSI install updates through Windows Installer, not by moving files: a file swap would leave
Settings → Apps naming the old version, and a repair would put the old files back. The editor
(or `zigame update apply`) copies itself to `zigame-update-helper.exe` in the work folder and
starts it as `update finish-msi <install folder> [start [<project>]]`; the helper waits until
every editor of the install has closed and no process runs the installed program, believes the
`.msi` again (its kept list and digest, or the kept folder's digest going back), runs
`<system folder>\msiexec.exe /i <the .msi> /qn /norestart /l*v msiexec.log` (the folder Windows
names, not `%SystemRoot%`), keeps the installed `.msi` for Go back, records the answer in
`msi_result.json`, and starts zigame again on the project that was open. A start hands the update
over at most twice: when another zigame stayed open both times (another window, or `zigame mcp`
serving an agent), the update is dropped and the editor opens with a line saying why. An
uninstall leaves `%LOCALAPPDATA%\zigame\update\` (the kept `.msi`s), as it leaves the rest of
zigame's own folders ("Removing zigame", next).

### Removing zigame

| It came as | Remove it so |
| --- | --- |
| the Windows zip | delete the folder you unpacked |
| the MSI | Settings → Apps → **zigame** → Uninstall |
| the macOS app | drag **zigame** from Applications to the Trash |
| the AppImage or the tarball | delete the file, or the folder you unpacked |

A copy that updated itself keeps the version before it for **Go back**, in a folder called
`.zigame-update`: inside an unpacked folder, and beside the app of a Mac or an AppImage, where it
is deleted by hand.

**What stays.** Your projects, wherever they are (a new one begins in the folder `zigame` in your
home folder), and zigame's own folders. Delete those for a clean end; nothing but zigame and the
games made with it reads them:

| What | Windows | macOS | Linux |
| --- | --- | --- | --- |
| Settings, trusted folders, what you always allow, the Tripo key, the signing setup, crash reports | `%APPDATA%\zigame` | `~/.config/zigame`, `~/Library/Application Support/zigame` | `~/.config/zigame`, `~/.local/share/zigame` |
| For the players of games made with zigame: their saved games, and what a game in one file unpacked | `%APPDATA%\zigame\saves`, `%LOCALAPPDATA%\zigame\games` | `~/.local/share/zigame` | `~/.local/share/zigame` |
| Blender and butler, if zigame installed them | `%LOCALAPPDATA%\zigame\tools` | `~/Library/Application Support/zigame/tools` | `~/.local/share/zigame/tools` |
| Other versions of zigame, and what it builds for other systems with | `%LOCALAPPDATA%\zigame` | `~/Library/Caches/zigame` | `~/.cache/zigame` |
| Downloaded updates, the logs of `/turbo` | `%LOCALAPPDATA%\zigame` | `~/Library/Application Support/zigame`, `~/.local/state/zigame` | `~/.local/state/zigame` |

Where `$XDG_CONFIG_HOME`, `$XDG_DATA_HOME`, `$XDG_STATE_HOME` or `$XDG_CACHE_HOME` is set, it stands
for `~/.config`, `~/.local/share`, `~/.local/state` or `~/.cache`. `zigame tripo key clear` removes
the Tripo key alone.

Two things lie outside, if you used them: the login of itch.io, a file of butler's own ("Uploading to
itch.io" names it), and zigame's add-on in Blender's user scripts (docs/ASSETS.md → "Setting up").

### Signing a release's list

The release key is made once, by its owner, outside any repository: `zigame update new-key
<secret-key-file>` writes the secret half (never over an existing file, readable by its owner
alone) and prints the public half for `src/package/update_release_key.zig`; the maintainers
keep the secret half off every repository. `release.yml` signs each release's list with it ("What signs
a release", above). For one it could not sign, a person gathers the downloads in a folder (`gh
release download`; `tools/mac/sign_release.sh` makes the signed `.dmg` and `.app.tar.gz`), runs
`zigame update sign <downloads-dir> <version> <secret-key-file>` over it and attaches the
`zigame-update.json` it writes. A kind
whose download is not in the folder is left out of the list, and those installs keep the
Download link. The list is good for 180 days (its signed `expires`): a release still the newest
after that is signed again by hand and its list replaced, or installs stop updating to it.

**A new release key.** Installed copies know only the public half they were built with, so the first
release with a new one in it is signed by hand: **with the old key, by the zigame of the release
before**. That release's own zigame refuses the old key, and no installed copy takes what the new key
signed. So leave the old key in the environment `release` until the list is attached, and put the new one
there for the release after. A copy that skips that release no longer updates itself.

Then, for every release, full ones too, the pre-release channel is pointed at it. The workflow does
that for a pre-release; for a full one a person does, once its downloads were tried:

```bash
tools/release/channel_pre.sh v1.1.0-rc.1      # needs gh (allowed to write releases) and jq; no key
```

It copies the release's signed `zigame-update.json`, then its `runtimes.json`, to `channel-pre`
(`gh release upload --clobber`), making that release the first time as a GitHub pre-release that
is never "latest", so every `releases/latest/...` URL keeps naming the newest full release. It
refuses, and changes nothing, when the files name another version than the tag, the list is not
zigame's or is past its expiry, or `channel-pre` names a newer version already; a list signed again
for the same release is copied again. Nothing is signed there: zigame believes the copy only by
its signature (`tools/ci/channel_pre_test.sh` runs it against a fake `gh`).

Last, the list of every release is made again, for the same release: the next section.

### The list of every release

`zigame-engines.json` names every release, with the address, size and SHA-256 of its program for
each platform. A zigame carries the pins of the releases before it; the list is how it learns of
one made after it, such as 1.0.1 after 1.1.0, so a project made with that version can have it
("Engines kept side by side", below). Make it after every release, full or pre-release:

```bash
tools/release/engine_list.sh <secret-key-file>    # needs gh (signed in), jq and a built zigame
```

It comes after everything else of a release, the signed Mac files too (`tools/mac/sign_release.sh`,
with its `runtimes.json` uploaded): the list names each file by its digest, so a file replaced later
is not the one it names.

The script uploads nothing. It reads the `runtimes.json` of every release on GitHub (and the pin
committed in `src/package/runtimes/` where a release has none), has `zigame update sign-engines`
write and sign `zig-out/engine-list/zigame-engines.json`, and prints the two commands that publish
it, with the newest full release's tag filled in:

```bash
gh release upload v1.1.0 zig-out/engine-list/zigame-engines.json --repo Lightning-Studio-Soft/zigame --clobber
gh release upload channel-pre zig-out/engine-list/zigame-engines.json --repo Lightning-Studio-Soft/zigame --clobber
```

A zigame asks those two places in that order (`engine_store_list.places`), and goes on to the next
when one has no list, can't be reached, has not served it after 15 seconds, or serves one that was
altered or has expired. So a release made a minute ago, whose list isn't attached yet, hides nothing.
Another place is one more line there: the list is believed by its signature, wherever it comes from.

Nothing is signed, and the script says which release and why, when:

- a release's `runtimes.json` can't be read, or names another version than its tag;
- the list published before is there and can't be downloaded, so nothing would hold the new one to it;
- a release is not what it was: its programs differ from its committed pin, or a release in the
  list published before is gone or changed. A release is never taken back and never changed. The one
  way past it is for a file that was replaced on purpose after its list was published:
  `--replaced 1.0.1/macos-aarch64` takes that release's program for that platform as it is now, and
  prints the size and digest it had and the ones it has. Everything else is still held to. A zigame
  that fetched the earlier file asks to fetch the new one once it reads the new list;
- the key is not the one built into zigame (`src/package/update_release_key.zig`), as no zigame
  would believe the list.

The list is good for 180 days, as `zigame-update.json` is. Run the script again before then, new
release or not: an expired list fetches nothing (the releases a zigame has pins for never need it).
A zigame that has a list takes another only when it ends no sooner, so that an old one served
again hides no release. So a list always ends later than the one published before: when that one
was signed by a clock that was ahead, the new one ends a second after it, and the command says so.
`tools/ci/engine_list_test.sh` runs the script against a fake `gh`, and
`src/package/engine_list_publish_tests.zig` signs with a key of its own.

### Engines kept side by side

A game is made with one version of zigame: `project.json` → `engine`. Other versions are kept
beside the one you installed, each as the single program its release published:

```
<cache>/zigame/engines/            %LOCALAPPDATA%\zigame\engines, ~/Library/Caches/zigame/engines, ~/.cache/zigame/engines
  zigame-engines.json              the list of releases, when one was read
  1.0.0-9e04c8aecc954ca0/          the version and the first 16 characters of its SHA-256
    zigame                         zigame.exe on Windows
```

```bash
zigame engine ls [dir]             # what is here, what was released, what a project runs on
zigame engine ls --refresh         # read the signed list of releases first
zigame engine fetch 1.0.0          # download that version from its release
zigame engine keep <dir>           # copy the version a project runs on into the project
```

Nothing is downloaded until a person asks: that command, a click, or the agent's `fetch_engine`
after its approval card, which asks every time. Nothing in the folder is ever deleted by zigame;
delete a version's folder by hand when you no longer want it.

**What is believed.** An engine counts only when its size and SHA-256 are the ones its release
published, read again every time it is looked up; one that differs is *damaged*, is never started,
and `engine fetch` replaces it. The digests come from two places:

- **The pins in this zigame** (`src/package/runtimes/<version>.json`): every release older than it.
  They need no network and win over the list.
- **`zigame-engines.json`**, the signed list of every release ("The list of every release", above).
  It names the ones made after this zigame, such as 1.0.1 on an older line. It is read from the
  newest release, and from the pre-release channel's when that one has no good list. The rules are
  `zigame-update.json`'s: nothing in it is read before its signature verifies with the release key
  built into zigame (`update_release_key.zig`), an older list never replaces a newer one, and after
  its `expires` it fetches nothing. An engine only the list names keeps a copy of that list beside
  it, so it can still be checked with no network and after the list expired.

A fix on the project's line (1.0.1 for a project on 1.0.0) is named beside it, and is never taken
by itself: the version that runs is the one `project.json` names. There is one exception, for a release
whose program does not start on every computer (`stand_ins` in `engine_store_pins.zig`): 1.0.0's Linux program
needs an AMD CPU of the Zen 5 kind and its Mac program an M5, so on Linux and on a Mac a 1.0.0 project runs
on 1.0.1, which is 1.0.0 built for any x86-64 PC and any Apple silicon Mac. `project.json` still names
1.0.0, and what says or fetches a version says 1.0.1, and why. A copy of 1.0.0 that is already on the
computer or in the project still opens it until 1.0.1 is here, on a CPU with everything its program needs
(`needs`, read from `/proc/cpuinfo`, or asked of macOS): what opened with no network still does.

**Keeping one in the project.** `zigame engine keep <dir>` (the agent's `keep_engine`, after your
yes) copies the version a project runs on from this computer into the project's `.zigame/engine/`,
in the same layout, so the project opens years from now with no cache and no network. It says what
it costs: the engine's whole size, for one platform (1.0.0 is 219,324,992 bytes on Linux,
52,502,976 on macOS and 58,138,624 on Windows). It downloads nothing. The folder is in no
checkpoint and no packaged game, so a clone doesn't have it: copy the project's folder, or keep it
again there. A kept engine is checked before every start like any other, wherever the project came
from. Delete the folder to take it back.

**Starting one.** A command on an older project is handed to its version (docs/PROJECT_FORMAT.md →
"The engine version"; `cli/engine_handover.zig`). On Linux and macOS this process becomes that
engine; on Windows it starts it, waits, and ends with its exit code. Killed there, it takes the
engine with it, and what the engine started itself goes on. The engine started is told so
(`ZIGAME_ENGINE_LAUNCH`, the id of the process the mark is for), and a zigame told so never starts
another, so two versions can't hand a project back and forth. Only a release hands over:
`release.yml` builds with `-Drelease=true`.

### Upgrading a project

`zigame upgrade` moves a project to a newer zigame only after trying it on a copy:

```bash
zigame upgrade <dir> --try         # try it on a copy, report, and stop there
zigame upgrade <dir>               # try it, report, and take it
zigame upgrade <dir> report        # what the try found (--json: all of it)
zigame upgrade <dir> again         # play the copy again, after a fix made in it
zigame upgrade <dir> take          # take what was tried; Undo brings the old version back
zigame upgrade <dir> leave         # delete the copy, change nothing
zigame upgrade <dir> --to 1.1.0    # a version between the project's and this one
```

The editor's `/upgrade` card does the same with buttons. The agent has `upgrade_project` (with your
yes on its approval card, every time) and `upgrade_report`. All of them call one op
(`ops/upgrade_ops.zig`).

**What a try does.**

1. It copies the project to `<cache>/zigame/upgrades/<name>-<16 hex of its path>/copy/`, beside
   `engines/`, leaving out `.git`, `.zigame`, `.zig-cache`, `zig-out`, `dist`, `.claude/worktrees`,
   `.mcp.json`, and what a file browser writes by itself (`.DS_Store`, `Thumbs.db`, `desktop.ini`).
   The project is not touched until you take it. A project has one try at a time, and one zigame at a
   time is at it: while the editor plays it, `zigame upgrade` in a terminal says so and leaves it
   alone. A link to a file is copied as that file. A project with a link to a folder is refused before
   anything is copied, as the copy would be without that folder: put the folder itself in the link's
   place for the upgrade, and the link back after.
2. The project's own engine, from the store above, plays the copy and records:
   - a 640×360 picture of each scene, of the first 40 when there are more;
   - each screen's layout at 1280×720;
   - the play tests;
   - each recording in `replays/`, with the digest of every frame;
   - each sample of a player's save, loaded as the game loads it (docs/PROJECT_FORMAT.md → "Sample
     saves"; 1.0.0 can't, so there the new version's answer stands alone);
   - a 120-frame bench, with the most memory its process held.
3. The copy is brought forward one version at a time, oldest first (`project/upgrade_migrate.zig`):
   each file whose format changed is written anew, and so is each name that is another one now, in
   the scenes, the scripts and `project.json` (docs/PROJECT_FORMAT.md → "Every file's number",
   "When a name changes"). Then `engine` is set to the new version, and `behaviour` to the old one
   where the two do something else with a game. The report names every file each step changed.
4. The new engine plays the same things, and the two records are put side by side.

Each engine runs as its own program on the copy. Each is told it was started for this
(`ZIGAME_ENGINE_LAUNCH`), so it does not hand the copy on to another version. The project's code
runs, so a project you have not trusted is refused (docs/PRIVACY.md → "Trusting a project").

A try that can't go on says what stopped it: a file of the project that can't be read, a full disk, a
file that another program has open. The project is as it was. Once the cause is gone, start it again.

What the game writes while an engine plays it is no part of the upgrade. After each play the copy's
`saves/`, `snapshots/` and `project.json` are put back as they were, also after one that was ended
midway, so both engines start from the same saves, and taking the upgrade leaves your own saves as
they are. You can play the copy yourself, to see the game on the new version: `again` and `take` put
its `saves/` and `snapshots/` back first.

**The report** lists the differences worst first, as words, or as JSON with `--json`. The agent's
answer gives the worst ones that fit its budget, 12 at most, with long sentences cut, unless it
asks for `detail`.

| Severity | What it means |
| --- | --- |
| broken | A test that passed fails, or a scene, screen or bench that ran cannot. A sample save doesn't load, or loses something the old version kept. |
| diverged | A replay plays differently: the report gives the first frame that differs. A sample save the old version couldn't be asked about loses something. |
| looks | A picture differs past the tolerance a project's own pictures have (`t.expect_golden`'s, docs/TESTING.md → "Pictures"), or a widget moved or changed size by more than 1 px. |
| slower | A frame takes more than 20% and 0.25 ms longer, or the process holds more than 20% and 8 MB more memory. |
| missed | It was not compared: neither version could do it, or the old one couldn't, or it was not looked at (a scene past the first 40). The report says which it is and why. |
| note | Nothing lost: a test that now passes, a faster frame, a file brought forward, a fix made in the copy. |

What was not compared is no difference, so it isn't counted as one. The report then says `No
differences in what was compared.` and lists the rest under it, so look at those yourself.

**What it keeps as it was.** Under the differences the report lists each behaviour the new version
changed and the project keeps, with what each way does. The switches are in Settings → Project
details, and `zigame behaviour <dir> on <name>` turns one on too (docs/PROJECT_FORMAT.md →
"Behaviour"). So an upgrade changes how the game plays only where the report says so. A name it could
not be sure of in a script is listed too, with its line, and stays as it was.

**When the project's engine is not on this computer**, nothing is downloaded. The new engine plays
the copy alone, and the report says it is one-sided and how to get the old engine
(`zigame engine fetch 1.0.0`, with its size). It then names what fails on the new side by itself: a
failing test, a replay that leaves its recording, a scene that cannot be drawn. The report is
one-sided too when the old engine is here and nothing of it runs, because a library is missing or a
driver refuses it, say. It gives the reason in that engine's words, and `again` asks it once more.

**Closing zigame ends a try**, with the engine that plays. What that side had played is not kept, as
half of it would read as a difference. The report then says so: `again` plays the copy anew, and
begins a try from the start that was still on the old engine.

**Fixing it in the copy.** Fix what the report names in `copy/`; the path is in the report. Then run
`again`. The new engine plays the copy again, the old engine's record is kept, and the report names
each file changed in the copy as a note. Taking it brings those changes too.

**Taking it** writes the files the copy changed into the project as one checkpoint,
`upgrade: 1.0.0 → 1.2.0`, and deletes the copy. Changes to those files that are in no checkpoint yet
become one of their own, `edit: saved before upgrading …`, so Undo of the upgrade keeps them. Taking
it is refused, with nothing written, in these cases:

- the game is playing;
- the project has no history yet: `zigame start-history` begins one (docs/HISTORY.md → "A project
  without a history");
- a file it would write was changed in the project since the copy was made, and is not what the copy
  has. Leave the try and start again;
- a scene it would write is open with a change that is not saved yet. Save it, then the same;
- git ignores `project.json`, so no checkpoint could bring the old version back;
- the copy has a `.env` that was made or changed there. No checkpoint takes one, and it would be gone with
  the copy: move it out first.

Any other file that git ignores is left as it is, for the same reason, and the answer names it. So is
a file that is a link in the project: what it leads to may belong to others too. The new version reads
both as they are.

An upgrade is written whole or not at all. When a file can't be written, or git makes no checkpoint
of them, every file is put back as it was, git's index with them, and the answer says why. The copy
stays: take it again once the cause is gone. If zigame itself is ended while it writes, the next look
at the upgrade (any `zigame upgrade` of the project, the editor's card, the agent's report) puts the
files back before it does anything else, and names them. What is left alone then:

- an upgrade that is in a checkpoint already, whoever made it: it is taken;
- a file that a checkpoint made since has, and one you changed in between. The answer names both.

While another git has the index, nothing is put back yet, so that no commit takes half an upgrade. The
answer says so, and asks you to look again once that git is done. A file that can't be read or written
yet is named too, and the next look puts it back.

A file keeps its permissions, so a script that could be run still can be. `project.json` keeps its
lines, spaces and numbers as they are written; only what the upgrade changes in it is new. JSON lets
an object say the same key twice, which some people use for comments, but writing the file anew can
keep only one of the two. So an upgrade of such a project is refused before anything is copied, with
the key and its lines: give one of them another name.

Undo of an upgrade brings back every file, and `engine` with them, so the project runs on its old
version again (docs/HISTORY.md).

## Platform tools

`zigame build` runs the tool that finishes an artefact when it is on the machine
(`src/package/platform_tools.zig`); when it is not, the artefact and its script are
still written and one line names the tool and where to get it.

| Tool | Found at (first hit wins) | Run as | Makes |
| --- | --- | --- | --- |
| `ISCC` | `ZIGAME_ISCC`; `PATH`; `%ProgramFiles(x86)%` or `%ProgramFiles%\Inno Setup 6\ISCC.exe`; the per-user install `%LOCALAPPDATA%\Programs\Inno Setup 6\ISCC.exe` | `ISCC /Q /O<out> /F<Name>-setup <Name>.iss` | `<Name>-setup.exe` |
| `hdiutil` | `ZIGAME_HDIUTIL`; `PATH`; `/usr/bin/hdiutil` on macOS | `hdiutil create -volname <Name> -srcfolder <stage> -ov -format UDZO <Name>-<version>.dmg` | `<Name>-<version>.dmg` |
| `appimagetool` | `ZIGAME_APPIMAGETOOL`; `PATH` (`appimagetool`, `appimagetool-x86_64.AppImage`); `~/.local/bin/`, `~/Applications/`; where `make_appimage.sh` leaves it (`${XDG_CACHE_HOME:-~/.cache}/zigame/`) | `ARCH=<arch> appimagetool <Name>.AppDir <slug>-<version>-<arch>.AppImage` | the AppImage |

On Windows `PATH` is searched for `.exe`, `.cmd` and `.bat`. The rules, each a test in
`platform_tools_tests.zig` (every tool there is a fake that records its argv):

- an artefact counts only when the tool exited 0 **and** the file is there; a stale one
  from an earlier build is deleted first, so it can never pass for this one;
- a failure keeps the tool's exit code and the last 2 KB of what it printed, and the build
  goes on (the artefact and its script are still there);
- `hdiutil` works on a staged copy of the `.app` beside a link to `/Applications` (the
  drag-to-install gesture), deleted afterwards;
- `appimagetool` gets the AppDir `make_appimage.sh` builds by hand — the bundle in
  `usr/bin/` (the launcher rule finds `game/` beside the binary), `AppRun`, the `.desktop`
  entry and a 256x256 icon at the root and under `usr/share/` (the game's `icon.png`, else
  a plain placeholder: appimagetool refuses an AppDir without one). The AppDir is deleted
  after a successful run and kept after a failed one;
- the orchestration is one call, `platform_tools.buildArtefacts`: for each of
  `--installer`, `--mac-app` and `--targz` it reuses the bundle already built when it is for
  that artefact's platform, and otherwise builds one around the platform's runtime under
  `<out>/<target>/`; one artefact failing never stops the next. The CLI only prints its
  report:

```
$ zigame build p --installer --targz --mac-app      # on Windows, nothing pinned, no Inno Setup
...
mac app: not written
  --mac-app needs a macos-aarch64 zigame: no runtime for that platform is published for this engine version yet; ...
linux: not written
  --targz needs a linux-x86_64 zigame: no runtime for that platform is published for this engine version yet; ...
installer: ...\dist\p.iss
  Inno Setup 6 is not installed, so the .iss was written but not compiled: `winget install JRSoftware.InnoSetup` ...
  by hand: ...\dist\build-installer.cmd
```

## Publish from GitHub

What one machine cannot finish — a `.dmg` needs a Mac, an AppImage wants Linux's
appimagetool, an installer wants Inno Setup — GitHub's runners can, on every tag. One op
writes the workflow into the PROJECT (`src/package/workflow.zig`):

```
zigame publish-workflow <dir> [--targets windows-x86_64,linux-x86_64] [--sign] [--force] [--json]
```

(the MCP tool `write_publish_workflow`; the editor's `/publish` → "Publish from GitHub"),
all one op, `writePublishWorkflow`. It renders `.github/workflows/zigame-publish.yml` from the
engine's runtime pin (`src/package/runtimes.zig`) and makes it ONE `edit:` checkpoint
(`edit: Publish from GitHub: .github/workflows/zigame-publish.yml`). It publishes nothing —
the person pushes the project and a tag — which is why it may be an MCP tool at all.

```
git tag v1.0.0 && git push origin v1.0.0
```

On every `v*` tag the workflow makes the tag's GitHub Release (if missing), then one job per
platform, each on its own runner:

| Job | Runner | Builds | Attaches |
| --- | --- | --- | --- |
| `windows-x86_64` | `windows-latest` (+ `choco install innosetup` when ISCC is missing) | `zigame build . --single-file --installer` | `<Name>-<v>-windows-x86_64.exe`, `…-setup.exe`, `….zip` of the folder |
| `linux-x86_64` | `ubuntu-22.04` (+ a version-pinned appimagetool, `APPIMAGE_EXTRACT_AND_RUN=1`) | `zigame build . --targz` | `<Name>-<v>-linux-x86_64.tar.gz`, `….AppImage` |
| `macos-aarch64` | `macos-latest` | `zigame build . --mac-app` | `<Name>-<v>-macos-aarch64.dmg`, `….zip` of the `.app` |

Every job first downloads the zigame runtime this engine pins for its platform (the URL
from the pin) and checks it against the pinned SHA-256 before running it — the same
bytes a local cross build would use — then sets the game's version from the tag
(`zigame metadata . set {"version": "<tag without v>"}`), builds with `--out
$RUNNER_TEMP/dist --name <Name>`, and attaches the results (`gh release upload
--clobber`, spaces in the name become `_`). Without `--sign` the builds are unsigned:
SmartScreen warns once on Windows, Gatekeeper quarantines the macOS download; with it they
are signed on the runners ("Signing on GitHub" below). The updater's manifest is not
in it — the signing key never leaves the person's machine (`.zigame/update-key.secret`).

The rules (`workflow_tests.zig`, `publish_workflow_ops_tests.zig`,
`publish_workflow_tool_tests.zig`):

- a platform the pin names no runtime for gets **no job**, and a comment line says so;
  `--targets` naming one is refused, and a pin that names none refuses the whole thing
  (`NotSupported`) — jobs that could only fail are worse than no file. **Today the pin is
  empty**, so the op refuses until an engine release is cut and pinned ("The engine's
  release"); a test hands the Session a pin through `Session.runtime_manifest_override`;
- the file's first line is `# Written by zigame (write_publish_workflow)…`; zigame rewrites
  it only while that line is there. A workflow a person wrote at that path is kept
  (`InvalidField`) unless `--force` — and the MCP tool never forces;
- the op refuses while the scene plays (the checkpoint saves the open scene); without git
  the file is still written and the answer says the checkpoint was not;
- `.github/` never goes into a bundle (`bundle.skipped_top_level`).

The Linux job pins appimagetool **1.9.0** by URL and checks its SHA-256 before putting it on
`PATH` (the pin `make_appimage.sh` uses, `linux.appimagetool_url`), not `continuous`; bump the
URL and the hash together, by hand. None of these jobs has run: they are correct by reading,
built from the same recipe as the engine's own release.

### Signing on GitHub (`--sign`)

`zigame publish-workflow . --sign` (the tool's `sign: true`, `/write_publish_workflow
--sign`) makes the Windows and macOS jobs sign what they build, from **repository secrets
the person sets once** — the file only NAMES them (`${{ secrets.X }}`), the answer lists
them, and neither zigame nor the agent ever reads, prints or stores a value (`workflow.zig`, `workflow_tests.zig`). Linux is never
signed. The secrets, and the exact commands — run them yourself, in the
project's repository, never paste a secret into a chat:

```
# Windows: the .pfx as base64, and its password (gh asks for it; nothing is echoed)
# PowerShell:
[Convert]::ToBase64String([IO.File]::ReadAllBytes("C:\certs\studio.pfx")) | gh secret set ZIGAME_SIGN_PFX
# bash (Linux / Git Bash):
base64 -w0 studio.pfx | gh secret set ZIGAME_SIGN_PFX
gh secret set ZIGAME_SIGN_PASSWORD

# macOS: the "Developer ID Application" certificate exported from Keychain Access as a .p12
base64 -i DeveloperID.p12 | gh secret set ZIGAME_MAC_P12
gh secret set ZIGAME_MAC_P12_PASSWORD      # the .p12's export password
gh secret set ZIGAME_NOTARY_APPLE_ID       # your Apple Account email
gh secret set ZIGAME_NOTARY_TEAM_ID        # the 10-character team id
gh secret set ZIGAME_NOTARY_PASSWORD       # an app-specific password (account.apple.com)
```

What the jobs then do, in order:

- **Windows.** A step puts the newest Windows SDK `signtool.exe` on `PATH`; the next
  checks both secrets are set (a missing one fails the job with its `gh secret set`
  line), decodes the `.pfx` into `$RUNNER_TEMP/zigame-sign/` — outside the checkout, so
  the build's "a `.pfx` inside the project is refused" rule holds — and runs `zigame
  signing set '{"windows":{"pfx":"<that path>","pfx_password_env":"ZIGAME_SIGN_PASSWORD"}}'`.
  The build step carries `ZIGAME_SIGN_PASSWORD` in its environment, and **`zigame build`
  itself signs**, so the order holds on the runner exactly as on a desk: the folder's
  launcher, then the single file with its payload inside, then the installer after ISCC.
  "Check the signatures" runs `Get-AuthenticodeSignature` over all three and fails on
  `NotSigned` or `HashMismatch`, before anything is attached; the last step (`if:
  always()`) deletes the certificate file.
- **macOS.** One step checks the five secrets, makes a keychain of the job's own
  (`$RUNNER_TEMP/zigame-sign.keychain-db`, a random password), imports the `.p12` into it
  for `codesign` only, finds the Developer ID's identity in it (`security find-identity`),
  stores a `zigame-notary` notarytool profile in that keychain from the Apple ID secrets,
  and runs `zigame signing set` with the identity, the profile and `notary_keychain` —
  the field that makes `notarytool` look in that keychain (`--keychain`) rather than the
  login one. `zigame build --mac-app` then signs, notarises and staples the `.app` before
  `hdiutil`; "Check the signature" runs `codesign --verify --strict`, `xcrun stapler
  validate` and `spctl --assess`; the last step deletes the keychain.

⚠ **A `.pfx` in a secret needs a certificate you can export.** Since mid-2023 a
certificate authority's code-signing key lives on a hardware token or in a cloud signing
service ("What signing costs" below), and neither can be copied into a GitHub secret — such
a certificate signs on the person's own machine (`/publish`, `zigame build`), or through
the cloud service's own GitHub action, which is not a hook yet. The `.pfx` route fits an
older exportable certificate, a self-signed or test one, or a provider that issues a file.
None of these jobs has run on GitHub either (CI billing): correct by reading, and every
line held by `workflow_tests.zig`.

## Updates

A packaged game keeps itself current with no installer and no service (DECISIONS
(5)). Code: `src/package/update.zig` (the mechanism), `src/package/manifest_sign.zig`
(Ed25519), `src/cli/commands.zig` (the CLI wiring). Everything below is covered by a test
in `src/package/update_tests.zig`, which runs in the fast `zig build test` — the network
itself reaches through a `Fetcher` vtable a test can fake, so nothing there opens a socket.

It is opt-in and off by default: a launch file with no `"update"` block **never touches
the network**, ever — the one thing `zigame build` will not silently turn on for you.

### Publishing

```
zigame build <dir> --new-update-key       # once, per project
zigame build <dir> --update <base-url>    # every release after that
```

`--new-update-key` generates an Ed25519 key pair and writes the secret half to
`<dir>/.zigame/update-key.secret` (JSON, `.zigame/` is in the `.gitignore` every project
is created with, so it is never committed) and prints the **public** half. It builds
nothing; refuses to overwrite an existing key, because a second one would silently orphan
every installed copy of the game — delete the old file yourself if you really mean to
replace it. Keep the printed public key: it goes in the launch file, verified against the
manifest at every check. Keep a copy of the secret outside the project as well: without it no
installed copy takes an update again. No checkpoint takes it in. When the project's history
holds it all the same (a `git add -f`), `zigame check` and a build say so: who has that history
can sign an update of your game.

`--update <base-url>` packages the project as usual (the folder bundle, and the
single-file exe too when `--single-file` is also given) and additionally writes:

```
<out>/<Name>-update/
  latest.json                                the manifest, served static (S3, a
                                              GitHub Release, any CDN — anything that
                                              can host two files at a URL)
  <Name>-<version>-<target><ext>             the artefact it names: the single-file
                                              exe when --single-file was given,
                                              otherwise a fresh .tar.gz of the folder
                                              bundle (targz.zig)
```

In that `.tar.gz` the licences, the credits and the icons lie in a folder, `beside/`, and not at
the top as in the bundle: a game built with zigame 1.0 takes the one file beside
`zigame-launch.json` for its launcher, and refuses an update with more. So the copies players
already have take the next version too, when it downloads in the three seconds they give it. (A game
called `beside` has them in `beside_/`, which no update takes: its players keep the ones they have.)

Keep to one of the two, the folder or the one file. A copy of the other kind takes the new
version as well, but a player who had one file finds a folder's parts beside it afterwards. A
copy with something else in their place stays at the version it has, but one made with zigame
1.0.0 or 1.0.1 replaces it: a player's own folder called `game` would be gone.

and stamps the bundle's own `zigame-launch.json` with two more fields:

```json
{
  "version": "1.2.0",
  "update": { "url": "https://x.dev/mygame/latest.json", "public_key": "…" }
}
```

`version` comes from the validated, typed `project.json` metadata and defaults to
`0.0.0` when absent or empty. Metadata operations preserve this updater contract,
including short dotted versions and prerelease/build suffixes. `version` is written
**every** build, `--update` or not; only the `update` block is conditional on the flag.
The manifest is signed with `.zigame/update-key.secret` and the launch file's `public_key`
is that key's public half. **`--update` without that key is refused** (exit 1, naming
`--new-update-key`), and so is a base URL that is not `https://`: an unsigned manifest is
not a lesser publish, it is one that a game holding the key *ignores* and a game holding
no key accepts **from anybody**. The key is resolved before anything is written, so a
refused build leaves no half-made bundle behind.

```
$ zigame build zig-out/p9 --update https://x.dev/mygame/
...
update: D:\...\dist\p9-update\latest.json
  manifest: https://x.dev/mygame/latest.json
  artefact: https://x.dev/mygame/p9-1.2.0-windows-x86_64.exe  50.1 MB
  signed with 4/Lxy0Zl...gekmGA9n3E= (matches the launch file's own copy)
```

A build leaves the files of earlier versions in that folder, and says how many there are. Upload the two of this
version, not the whole folder: a build made with an older zigame may hold a `.env`.

Upload `<Name>-update/`'s two files to wherever the base URL points, alongside — or
replacing — an older release's; `latest.json` is what a launched game asks for and it
names only one target (one machine building the release makes one platform's artefact —
merge several platforms' `latest.json`s by hand, or in CI, until that lands).

### The manifest (`latest.json`)

```json
{
  "zigame_update": 1,
  "version": "1.2.0",
  "notes": "",
  "targets": {
    "windows-x86_64": {
      "url": "https://x.dev/mygame/p9-1.2.0-windows-x86_64.exe",
      "size": 52561920,
      "sha256": "…"
    }
  },
  "signature": "…"
}
```

- `zigame_update` is the format marker; a manifest without it (or with a different
  value) is refused, the same "error, not a fallback" rule as `zigame_launch`.
- `targets` is keyed `<os>-<arch>` (`windows-x86_64`, `linux-x86_64`, `macos-aarch64`);
  a game looks up its own key and treats a manifest naming none of them as "nothing to
  do" (`no_target`), not an error.
- `url` must be `https://`, both for `latest.json` itself and for every artefact it names
  — a manifest that arrived over TLS can still *name* a plain-http download, so both are
  checked (`update.isSecureUrl`, at publish and at check).
- `signature` is base64 Ed25519 over the manifest's **canonical form**: the same JSON with
  the `signature` member removed, every object's keys sorted, and no whitespace
  (`update.canonicalize`). Built from the *parsed* document rather than the engine's own
  struct, so a field this engine does not know about is still covered by the signature —
  a mirror cannot add or drop anything unnoticed. Two publishers' JSON writers can
  disagree about spacing and key order and still sign/verify the same bytes.

### The check, at a launched game's own start

Every start of a packaged game does two things, in this order, both best-effort — neither
can fail a launch, and both are silent unless something is worth a log line. Both work in
`.update/` beside the launcher. A game of one file may lie among others, as in the downloads,
so it has a folder of its own in there, called as its file is (`.update/My Game.exe/`), and
takes only its own next version. (Games built with an older zigame share `.update/` itself: of
two such in one folder, the next one to start puts the other's version in its own place. On Linux
one made with 1.0.0 or 1.0.1 fetches its version once more after it has it: the new version
drops that when it starts.)

1. **swap** — before anything else, a build staged by a *previous* run is **re-verified
   and then** put into place (`update.applyPendingIn`), and the `<Name>.old` a swap before
   that left behind is swept
   away (`update.sweepIn`). Windows cannot delete or overwrite a running executable, but it
   *can* rename one, which is the whole trick (Chrome and VS Code do the same): the running
   image is renamed to `<Name>.old`, the staged build moves into its place, and the next
   start — by which point the old image is no longer running — deletes `<Name>.old`. A
   folder bundle's swap goes in this order: `game/`, which Windows refuses while a file in it
   is open (a second copy that still plays, a virus scanner), and then nothing has changed;
   the launcher; `zigame-launch.json`, which says the version; and what `beside/` holds. The
   old `game/` waits in `.update/` and goes back when the launcher is refused. At the end
   nothing of that version is left in there. A start that is
   stopped anywhere in it leaves the marker, and the next one does the rest. The marker says
   that the swap has begun before anything is moved: where it cannot be written, as on a full
   disk, the folder keeps its version until there is room. One start at a
   time does this (`.update/swap.lock`): another that comes meanwhile waits for it, for as long as
   files are still being moved. When nothing has moved for half a minute and the first one has not
   let go, it hangs, and the other plays what is there and puts nothing in its place. A game of one
   file has only zigame's two licences beside it, which are replaced: when its next version is a
   folder and something else with the name of one of its parts lies there, nothing is replaced,
   that copy keeps its version, and the player is told, once a version: the game has to be moved
   into a folder of its own (`launched_game.tellKeptOut`). On Windows that is a message box. On
   Linux and a Mac it is a line on the game's output, which counts as told also when nobody
   reads it. A program that cannot be read, as while a virus scanner has it, does not say
   whether it is one file: then nothing is replaced until the next start. What a copy has beside
   it from the time when it was a folder itself (the same key, the same address or title, a
   launcher of the same name) is its own and is replaced: a game may go from a folder to one
   file and back.
   The re-verification matters because `.update/` sat on disk between the two runs: the marker
   records the `size` and `sha256` of *the file that will be renamed over the running
   executable* (the artefact for a single-file build, the launcher inside the folder for a
   bundle), and a mismatch — or a marker too old to carry a `size` at all — drops the
   marker and the staging folder instead of running what is there. For a game of one file it
   also records those of the program the version was fetched for: another game that was put
   there under the same name since, or a newer copy, does not take it. Any failure
   (`error.FileBusy` and friends) is logged and changes nothing — the installed game keeps
   playing exactly as it was, and the next start tries again (without downloading it again);
2. **check** — started on its own thread right beside the window opening, never before it,
   so a slow or unreachable server can never delay a frame: fetch `latest.json` (3 s
   budget) → verify the signature → compare versions (`update.isNewer`: dotted numbers
   left to right, missing components read as 0, a `-pre` release sorts below the same
   numbers and pre-releases by SemVer's order (`rc.9` < `rc.10`, `beta` < `rc`), `+build`
   metadata is ignored, and anything unparseable sorts low so a malformed
   manifest can never look newer than what is installed) → download the artefact for this
   os/arch into `.update/<version>/`, for as long as its bytes keep coming and given
   up after 30 s without any (`update.download_stall_ms`; up to 1.0.1 all of it had the 3 s of
   `latest.json`, so those copies only take a version that downloads within them) → verify
   `size` **and** `sha256` → write
   `.update/pending.json`, the marker step 1 reads on the *next* start, and delete the folder
   of every other version in there: one that never could be put in place, or whose download was
   cut, each as big as the game. Staging
   holds `.update/stage.lock` meanwhile: two copies of the game started
   together would otherwise `deleteTree` each other's half-download. The system lets go of
   it when the game ends, so one that was closed during its download fetches the version at
   its next start. (A game built with an older zigame only makes the file, empty, and deletes
   it when it is done: this one leaves such a file alone for 30 minutes, and dates its own six
   hours ahead, because the older one goes by the age. On a disk that keeps no locks, as some
   network drives, this one goes by the age too.) Any
   failure at any point (unreachable host, bad signature, size or hash mismatch) logs one
   warning and leaves the installed game untouched — nothing is staged and no marker is
   written on anything short of a fully verified download.

`zigame update-check <dir>` runs step 2 once by hand, against the `zigame-launch.json` in
a `zigame build` bundle folder, and prints what it decided (`update.Outcome.describe`) — a
newer, verified build genuinely gets staged under `<dir>/.update/`, exactly as step 2
would; only the swap (step 1) never runs from this command, since that only ever happens
on the game's *own* next start.

### Security

Deliberately more than "it came over TLS":

- the manifest is signed with **Ed25519** over its canonical form, so a hijacked bucket or
  a stale CDN edge cannot publish a version on its own;
- **nothing in the document is believed before the signature verifies**: `parseManifest`
  reads only the format marker, the canonical bytes and the signature, and
  `Manifest.readTargets` — the part that produces a URL to fetch and a digest to trust —
  runs only after `checkSignature` answered. `canonicalize` (which necessarily runs on an
  unverified document, since it *is* what the signature covers) has a depth limit of
  `update.max_canonical_depth` = 8, so a deeply nested manifest cannot exhaust the stack
  on the way there;
- a manifest with **no** signature, while the launch file carries a public key, is
  **ignored** (`Signature.missing`, `Outcome.unsigned`) rather than treated as "unrestricted"
  — an attacker must not be able to downgrade the check by simply stripping a field;
- a launch file whose `update.public_key` is **empty** (or a caller's key that is null)
  means "this bundle has no updater" (`Outcome.no_public_key`), never "check without
  verifying": with no key every manifest
  that reaches the game would be believed, which is the same downgrade from the other end.
  `--update` refuses to publish without a key, so an empty one is a hand-edited launch file
  or a bundle from before that rule. **The rule is in `update.check` itself**, under every
  door: `runForLaunch` (`zigame update-check`), `run`, and a launched game's background
  thread (`update.LaunchCheck`, which starts no thread at all without a key) each answer
  `no_public_key` with one log line and never call the fetcher. The launched game's worker
  once called `run` with the empty key turned into null, and `run` then checked nothing —
  an unsigned manifest was believed and its download staged (`update_tests.zig`: "no public
  key means no check on EVERY path", "a launched game's background check …"). ⚠ So a
  launched game's thread goes through `update.LaunchCheck` → `runForLaunch` and nothing else,
  and nothing calls `update.run` with a key it made optional: the updater verifies or does
  nothing;
- **`https://` only**, for `latest.json` and for the artefact, refused at publish and again
  at check (`Outcome.insecure_url`);
- the artefact is checked against the manifest's `size` **and** `sha256` before it is ever
  staged, and either mismatch deletes what was downloaded and writes no marker; the marker
  records both again and **the swap re-checks them at the next start**, because the window
  between staging and that start belongs to whoever else can write in `.update/`;
- one staging run at a time (`.update/stage.lock`), and every write happens under the
  executable's own `.update/` folder.

### Renaming a running executable

The swap (step 1 above) is Windows' documented trick for replacing a program that is
currently executing: `MoveFileExW` opens the source for `DELETE` only, and a mapped image
shares delete. ⚠ **The pinned std's `Dir.rename` cannot do it** — it opens the source for
`GENERIC_WRITE | DELETE`, a running image refuses write access, and the answer is
`error.FileBusy`. Until 2026-09-27 the swap used it, the tests renamed plain files, and
this section blamed antivirus; a live run found that **every** staged update
on a stock Windows 11 machine was refused at the next start. The swap's renames now go
through `package/rename_running.zig` (`MoveFileExW`, `\\?\` for long paths; std's rename
elsewhere), and `update_tests.zig` swaps a copy of `sort.exe` while it runs. A game
shipped before the fix carries the old swap: its players need one fresh download.

Where something else really does hold the file without sharing delete (antivirus scanning
the freshly downloaded image, another program with it open), the rename is still
`FileBusy`, and the swap is refused exactly as any other failure is: logged, the installed
build keeps playing, and the next start tries again.

**On the start that swaps**, the process is still the *old* build's code, with the old
engine. So it starts the new build's program with the arguments it was given, and that one
plays (`cli/launched_game.playSwapped`): on Linux and macOS the process becomes that program;
on Windows it waits for it and ends with its exit code. Up to 1.0.1 the old one played that
start itself, so a copy built with 1.0.0 or 1.0.1 still plays the first start after an update
with its old engine. When the new version uses something that engine does not know, that one
start ends with "cannot start: its first scene could not be read. Download the game again.";
the next one plays.

**When the new program does not start** (a virus scanner holds it or took it away, or it was
made for another machine), the old one goes back in its place and plays (`update.takeBack`): a
game of one file its old version, a folder the new version with the old engine. The new program
waits in `.update/` again, and every start tries it once more; one that was taken away is
fetched again, a folder whole: its launch file says version `0.0.0` until then. ⚠ There is no
such way back from a program that starts and then fails, on its first scene for example: the
old one is gone by then, and the player has to download the game again. So take an update
yourself before you publish it.

## Signing and what players see

Code signing is a **hook on the person's own machine**: the
certificate stays in your certificate store or keychain, what points at it lives
in your per-user config directory, and a project never holds either. Code:
`src/package/signing.zig` and `signing_check.zig` (the Test); tests:
`signing_tests.zig` and `signing_check_tests.zig` (every tool faked by a script
that records its argv), `signing_ops_tests.zig`, `mcp/signing_tool_tests.zig`
for the agent's door, and `editor/signing_settings_tests.zig` for the page.

### Setting it up — yours, never the project's

| | Windows | elsewhere |
| --- | --- | --- |
| signing setup | `%APPDATA%\zigame\signing.json` | `$XDG_CONFIG_HOME/zigame/signing.json`, else `~/.config/zigame/signing.json` |

It is the editor's own config folder (the recent-projects list lives beside it),
so a commit, a bundle or a `zigame build` of any project never sees it. Three
doors write it, all through the one `set_signing` op (partial patches; a null
field goes back to its default, a null platform removes it):

- **Settings → Code signing** in the editor — Windows: Off, a
  certificate in your store (its thumbprint; the page says how to find it), or a
  `.pfx` file plus the NAME of the environment variable holding its password,
  and the timestamp server; macOS: the Developer ID identity and the notarytool
  profile. A draft with Apply, a broken rule explained in place in
  `signing.check`'s words, and **Test** ("Testing the setup" below). There is no
  password box on it at all. Saving is a notice in the strip, never a checkpoint:
  nothing in the project changed. General itself reads nothing of the setup —
  the page reads it when it opens (so no editor test ever shows the machine's own
  file);
- `zigame signing set` on the command line (and `zigame signing ls [--json]` to
  read it);
- the agent's `set_signing` tool, which asks the person for every write (below).

```
# Windows, a certificate in your store (a hardware token or a cloud signing
# service puts one there; `certutil -user -store My` or PowerShell's
# `Get-ChildItem Cert:\CurrentUser\My -CodeSigningCert` shows its thumbprint):
zigame signing set '{"windows":{"thumbprint":"3F2A…40 hex digits…"}}'

# Windows, a .pfx file — the password stays in an environment variable:
zigame signing set '{"windows":{"pfx":"C:\\certs\\studio.pfx","pfx_password_env":"STUDIO_PFX_PASSWORD"}}'

# macOS, a Developer ID in the login keychain, notarised with a keychain profile
# stored once by `xcrun notarytool store-credentials zigame-notary`:
zigame signing set '{"macos":{"identity":"Developer ID Application: Jane Doe (TEAM123456)","notary_profile":"zigame-notary"}}'
```

The rules, each refused with the field's name and a sentence (`signing.check`):

- exactly one Windows certificate — `thumbprint` (40 hex digits, spaces
  allowed) or `pfx` (an absolute `.pfx`/`.p12` path);
- **no password, ever**: a key with "password" in its name is refused wherever it
  appears, in `set` and in a file on disk (`pfx_password_env` — the NAME of a
  variable — is the only way). signtool takes the password on its command line
  (`/p`), so for the moment it runs it is visible to other processes of your
  user; a certificate in the store needs none, which is one more reason to
  prefer it;
- a `.pfx`/`.p12` **inside the project being built is refused** both by `set_signing` and at
  build time (`signing.pfxInsideProject`), and a build leaves
  every `.pfx`/`.p12` of the project behind, unless `publish.include` names it ("What is copied, and what is not");
- `timestamp_url` defaults to `http://timestamp.digicert.com` (any certificate
  may use it; empty signs without a timestamp, and the report says the signature
  then dies with the certificate);
- tools: `signtool` is the configured path, else `signtool.exe` on `PATH`, else
  the newest Windows SDK's `%ProgramFiles(x86)%\Windows Kits\10\bin\<version>\x64`;
  `codesign`, `xcrun` and `ditto` are the configured paths, else `PATH`;
- `macos.notary_keychain` (optional, absolute): the keychain the notary profile is
  in, passed to `notarytool --keychain`; empty is the login keychain. A CI runner
  keeps its profile in a keychain of its own ("Signing on GitHub").

**The agent reads, and writes only what the person approves**.
`get_signing` is a read-only tool: whether each platform is set up, with what,
whether a build on this machine would sign now and why not, and the text below —
never a secret (a `.pfx` password is only "set" or "not set"). `set_signing` is a
tool with `requires_user_interaction`: never pre-approved for any provider, so
every call is an approval card showing the patch, and a read-only turn refuses it
at the engine's door. It takes the non-secret fields only — `thumbprint`, `pfx`,
`pfx_password_env`, `timestamp_url`, `identity`, `notary_profile`,
`notary_keychain` — and **never a tool path** (`signing.agentProblem`): the
program a build runs is handed the `.pfx` password, and a person approving a
thumbprint would not read a path. A `/set_signing` the person types may set one.
`test_signing` asks too (it uses the certificate, which a hardware token may
unlock with a PIN). The guide's publish recipe teaches the loop: the person runs
`certutil -user -store My` (or `Get-ChildItem Cert:\CurrentUser\My
-CodeSigningCert`) and reads out the thumbprint, the agent `set_signing`s it and
`test_signing`s it.

### Testing the setup

The page's **Test**, `zigame signing test [--json]` and the `test_signing` tool
are one op (`package/signing_check.zig`): a 1 KB scratch Windows program (or a
scratch `.app` on a Mac) is signed with exactly the argv a build uses, then
checked the way the platform checks it — `signtool verify /pa` (the Authenticode
policy) or `codesign --verify --strict`, plus `xcrun notarytool history` when a
notary profile is set (the Test never notarises: a scratch upload to Apple takes
minutes and proves nothing more). The scratch program lives in the project's
git-ignored `.zigame/signing-test/` (beside `signing.json` for the CLI) and is
deleted after. The answer is `passed`, `untrusted` (signed, but this computer
does not trust the certificate — a self-signed or test certificate; players'
machines will not either), `failed` (the tool's own words, the password blanked),
`not_set_up` or `not_here` (a Linux computer). `zigame signing test` exits 0 only
on `passed`. On the page the Test applies a changed draft first and runs on the
frame after the click, so "Signing a scratch program…" is on screen while
signtool works.

Proved on the real signtool as well as the fake (`signing_check_tests.zig`, run
with `ZIGAME_SIGNTOOL_TEST=1`): a certificate made in memory by .NET
(`CertificateRequest.CreateSelfSigned`, exported to a `.pfx` in the test's
sandbox — no certificate store opened) signs the scratch program, and `signtool
verify /pa` answers "A certificate chain processed, but terminated in a root
certificate which is not trusted by the trust provider", so the Test says
`untrusted`. ⚠ **`signtool sign /f <pfx>` leaves the imported private key in your
CNG key store** (`%APPDATA%\Microsoft\Crypto\Keys`, one ~1.8 KB file per
signature, never removed) — true of every `.pfx` build, not only the Test, and one
more reason to prefer the store; it is why that test is opt-in.

### What `zigame build` does with it

`zigame build` (and `/publish`, through `bundle.build`'s `.signing` option and
`Session.signingSetup()`) signs what it made, in that order:

1. the folder bundle's launcher is copied, loses the signature it came with, and is stamped (icon,
   version). A zigame of a signed release carries the engine's, which says that nobody changed the
   file, and names the engine's publisher. `pe_signature.zig` takes the certificate table, its directory
   entry, the padding before it and the header's checksum away, so the game is byte for byte the one that
   an unsigned zigame makes. A zigame whose certificate table is not where Windows puts one, at the end of
   the file, is damaged: the build stops before it writes anything, and says to download zigame again;
2. the single file is packed from that launcher **unsigned** — `pack` drops a
   certificate table the launcher itself carried, since a signature on the
   launcher alone is void the moment the payload lands;
3. the folder's launcher is signed;
4. the single file is signed **with its payload, digest and trailer already
   inside** — Authenticode hashes trailing data, so the signature covers the
   game; the launcher finds its trailer before the certificate table
   (`single_file.locate`, see "The format");
5. only then does `--update` hash and publish the artefact, so `latest.json`
   names the signed bytes. A build whose signing failed publishes nothing;
6. with `--mac-app` on a Mac, the `.app` is signed, zipped, notarised and
   stapled.

The commands, exactly (`signing_tests.zig` asserts each argv):

```
signtool sign /fd SHA256 /sha1 <thumbprint> /tr <timestamp_url> /td SHA256 /d "<Name>" <file>
signtool sign /fd SHA256 /f <pfx> /p <password> /tr <timestamp_url> /td SHA256 /d "<Name>" <file>
codesign --force --options runtime --timestamp --sign "<identity>" <Name>.app
ditto -c -k --keepParent <Name>.app <Name>.app-notarize.zip
xcrun notarytool submit <Name>.app-notarize.zip --keychain-profile <profile> [--keychain <notary_keychain>] --wait
xcrun stapler staple <Name>.app
```

The build prints one line per executable:

```
signing:
  My Game/My Game.exe: signed with signtool (certificate 3F2A1B0C... in your store), timestamped
  My Game-single/My Game.exe: signed with signtool (certificate 3F2A1B0C... in your store), timestamped
```

- **Not set up is a line, not an error**: "not signed: no Windows signing is set
  up on this machine (`zigame signing set`); SmartScreen warns players about an
  unsigned program".
- **A signing failure fails the build** with the tool's own words, its exit code
  and the command it ran (the password blanked as `********`):
  `zigame: signing failed, so the build stops here and nothing is published:`
  followed by signtool's `SignTool Error: No certificates were found that met all
  the given criteria.` A setup file that is broken (or holds a password) fails
  the build the same way — it cannot honour what you set up.
- **Not possible here is a line**: signtool runs on Windows only and codesign on
  macOS only; a `.app` built on Windows says "codesign runs on macOS only; build
  the .app on a Mac to sign and notarise it".
- Not signed at all, by design: the Linux tarball and `.deb` (Linux has no
  platform code-signing a player's desktop checks; the updater's Ed25519
  manifest is what guards updates), and a macOS single file (`codesign` refuses
  a Mach-O with data after it — a Mac game ships as the `.app`).
- The Inno Setup installer (`<Name>-setup.exe`) exists only once `ISCC` has run;
  `zigame build --installer` and `/publish` sign it then, with the same
  `Signer.signWindows` and setup, and measure it after. Where ISCC is not there,
  sign it by hand with the command above once it is built, or through Inno's own
  `SignTool` directive.

Proved on the real tool as well as the fake: a `--single-file` build signed with
the Windows SDK's `signtool` and a throwaway self-signed `.pfx` made by openssl
(no certificate store touched) unpacked and played; one flipped payload byte made
`Get-AuthenticodeSignature` answer `HashMismatch` (the signature covers the game)
and the launcher refuse it before unpacking.

### What players meet, and what signing costs

The `/publish` sheet's **Signing** row shows these paragraphs verbatim from
`signing.reality` — SmartScreen for a ticked Windows or Installer target that this machine
would not sign, Gatekeeper for macOS, then what signing costs — and "signed with <certificate>"
/ "signed as <Developer ID>" instead for a platform that is set up (also in `get_signing` and
`zigame signing ls`); this is the long form.

**Windows: SmartScreen.** The first time someone runs a downloaded program that
Windows has not seen before, SmartScreen shows "Windows protected your PC". The
player clicks **More info**, then **Run anyway**. An unsigned program names an
unknown publisher, and each new version of it starts from nothing; a signed one
names you, and the warning stops once enough
players have run programs signed with your certificate — SmartScreen calls this
reputation, and it belongs to the certificate, so keep using the same one. Since
2024 no kind of certificate skips that wait, extended validation (EV) included:
EV still costs more and still proves more about who you are, but it no longer
buys a clean first run. A timestamped signature stays valid after the
certificate expires; an untimestamped one does not
([Microsoft on reputation](https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/smartscreen-reputation)).

**Windows: Smart App Control.** Some Windows 11 PCs have it on. It refuses an unsigned
program that Microsoft does not know, with no Run anyway and no exception for one
program: the player can only turn it off for the whole computer. A program with a valid
signature runs there, so on these PCs a certificate helps from the first day
([Microsoft's answers](https://support.microsoft.com/en-us/windows/security/threat-malware-protection/smart-app-control-frequently-asked-questions)).

**macOS: Gatekeeper.** A downloaded app that is not signed with a Developer ID
**and** notarised by Apple does not open; macOS says it cannot check it for
malicious software. The player can still open it once: on macOS 14 and earlier,
Control-click (right-click) the app and choose **Open**; on macOS 15 and later,
try to open it, then go to **System Settings → Privacy & Security** and click
**Open Anyway**. In Terminal, `xattr -d com.apple.quarantine "/Applications/My
Game.app"` removes the download mark. Signed but not notarised is not enough for
a download. `spctl --assess --type execute -v "My Game.app"` is how to check a
build on a Mac before anyone else sees it.

**What it costs, in time and money — without prices, which go stale.**

- *Windows:* a code-signing certificate from a certificate authority is a yearly
  fee, and issuing one takes days to weeks of identity checks (an individual
  shows ID; a company shows its registration and sometimes a phone call). Since
  mid-2023 the private key must live on a hardware token or in a cloud signing
  service, so a new certificate arrives as a USB key or an account, not a file
  to copy — the store thumbprint is the way to point at it. Some cloud signing
  services plug into `signtool` in ways other than the store; those are not a
  hook yet.
- *macOS:* the Apple Developer Program is a yearly fee and needs an Apple
  Account with two-factor authentication; an organisation also needs a D-U-N-S
  number, which can take days. Notarising each build is free and usually takes
  minutes.
- zigame never holds either: the certificate stays in your store or keychain,
  and nothing about it goes into a project, a bundle or a commit.

## Publishing from the editor

`zigame build` makes files; **a release** is those files plus a version, a changelog, a
checkpoint and a tag — what `/publish` in the editor, `zigame publish <dir>` and the agent's
`publish` tool make, all through ONE op (`src/ops/publish_ops.zig`). Where it
goes is `project.json` → `publish` (docs/PROJECT_FORMAT.md → "Publish"): the targets, the
itch.io page and channels, the update URL.

```
zigame publish <dir> [--bump none|patch|minor|major|<version>] [--upload] [--butler <path>] [--json]
zigame publish <dir> ls | set <json-object> | plan | upload [version] | connect
```

```
$ zigame publish my-game --bump minor
released My Game 0.1.0 into D:\games\my-game\dist\releases\0.1.0
  tag v0.1.0 on 9e7e7ea
  launcher: D:\Tools\zigame\zigame.exe (ReleaseFast)
  folder windows  ...\windows\My Game  70.9 MB
  single_file windows  ...\windows\My Game-single\My Game.exe  70.9 MB  sha256 37997e49de05a20c  (uploads)
  share_zip windows  ...\My_Game-0.1.0-windows.zip  24.5 MB  sha256 4931685bd40b9d7e
  changelog  ...\CHANGELOG.md  33 B  sha256 e6742ed14db073e3
changelog:
  - Added a coin
next: `zigame publish my-game upload` pushes it to itch.io (publish.itch), or hand over the files above
```

### What one publish does, in order

1. **Refuse before writing anything** while the game plays; for a version that is not newer
   than the last release (`update.isNewer` — installed copies would never take it); for a
   version already released (`v<version>` exists); when `check` finds an error; when
   `update_url` is set and the update key is missing; when the person's signing setup is
   there and cannot be used (`SigningFailed`: a broken `signing.json`, or one holding a
   password — no build could honour it; the plan lists it first); and when no target can be
   built here.
2. **The version** moves through `set_metadata_settings` (so the validated manifest stays the
   one source): `--bump patch|minor|major` follows npm's `semver.inc` (`1.2.3-beta.1` patches
   to `1.2.3`), `--bump 2.0.0` names one, `none` publishes what `project.json` says.
3. **The changelog** is the captions of the `agent:` and `edit:` checkpoints since the last
   release — net of undo and redo, never across a rollback, without the release's own
   bookkeeping (`Release <version>`, the sheet's `Publish settings: …`), each once, oldest
   first (`package/publish_changelog.zig`). It is prepended to the project's `CHANGELOG.md`
   (a retried release replaces its own section), written beside the build, and is the signed
   manifest's `notes`.
4. **`.gitignore` gains `dist/`** (once): a release is 50 MB of executables and never belongs
   in a checkpoint. Anything under `dist/` git already tracked is untracked (the files stay).
5. **ONE checkpoint**, `edit: Release <version>` — project.json, CHANGELOG.md, .gitignore and
   whatever else was uncommitted. The editor commits its own pending direct edits first, so
   the release holds only itself.
6. **The builds**, into `<project>/dist/releases/<version>/`:

   ```
   dist/releases/1.0.1/
     windows-x86_64/<Name>/                  the folder bundle (bundle.build, told its target)
     windows-x86_64/<Name>-single/<Name>.exe the game as one file, with the icon and the version
     windows-x86_64/<Name>-update/latest.json + <Name>-1.0.1-windows-x86_64.exe   (update_url set)
     windows-x86_64/<Name>.iss + build-installer.cmd (+ <Name>-setup.exe with ISCC)   (installer)
     linux-x86_64/<Name>-linux-x86_64.tar.gz (+ the AppImage with appimagetool)       (linux)
     macos-aarch64/<Name>.app/ (+ the .dmg with hdiutil, on a Mac)                    (macos)
     web/<Name>-web/                  the browser build (`web.build`: page, faces, module, game.tar)  (web)
     <Name>-1.0.1-web.zip             that folder, index.html at its root — itch.io's HTML5 upload     (web)
     <Name>-1.0.1-windows-x86_64.zip        each platform's folder bundle, zipped for a share
     CHANGELOG.md                     this release's section
     release.json                     every artefact: kind, target, path, size, sha256
   ```

   The share zip (`package/publish_zip.zig`) is PKWARE's classic format, deflated (fastest
   level), entries sorted, every timestamp 1980-01-01, names flagged UTF-8, the launcher mode
   0755 in its Unix attributes: the same bundle always zips to the same bytes, and Windows'
   Explorer, `unzip` and `tar` all read it (`unzip -t` verifies every CRC). No zip64 (a 4 GiB
   file is refused).

   **Every build is signed with the person's own setup** ("Signing and what players see"
   above; `Session.signingSetup()`, the per-user `signing.json`): `bundle.build` signs the
   folder's launcher and the single file AFTER the payload is appended and BEFORE `latest.json`
   names it; the `.app` is signed before `hdiutil` packs it (a `.dmg` of an unsigned
   `.app` ships unsigned); ISCC's setup exe is signed once it exists, then measured. Nothing
   set up is a note per executable plus ONE warning ("Not signed: … SmartScreen warns players
   about an unsigned program"), never a refusal. **A signing failure stops the release:** the
   tool's own words go to the log and to the sheet's status line (`Session.publish_failure`),
   `dist/releases/<version>/` is removed so nothing half-signed can be uploaded, no tag is
   made, and the release checkpoint stays — the same version builds again once signing works.
7. **The tag** `v<version>` (`v1.0.1`; annotated, the message is the changelog, handed to
   git as a file — `tag -F .zigame/release-tag-message.txt` — never `-m`: past Windows'
   32,767-character command line the tag used to fail after the checkpoint and every build,
   the same way on every retry) on that checkpoint — the tag GitHub releases use and the workflow (`tags: ["v*"]`, "Publish
   from GitHub") builds on. `/history`'s named versions are `v/<slug>`: a ref namespace no
   release tag enters (a version starts with a digit), and GitHub's `*` never crosses a `/`, so
   naming a version never starts a build. A failed build leaves the checkpoint and no tag, so
   the same version builds again.

The report lists every artefact with its absolute path, size and SHA-256 and what signing did
to it (`signing`: `signed` / `notarized` / `unsigned`, with `signing_note` in `signing.zig`'s
own words — the folder's launcher, the single file, the setup exe and the `.app`, and the zip,
update and `.dmg` made from them; null for a Linux build, the manifest and the changelog;
`release.json` carries the same two fields), the targets it skipped and why, and warnings
(no git, a Debug launcher, an installer that is a script, an unsigned executable).

### The launcher, and ReleaseFast

A release ships **the running executable** for this machine's operating system, exactly as
`zigame build` does — so the zigame a person runs (a ReleaseFast build) ships a ReleaseFast
game. A Debug zigame ships a Debug launcher; the report says so (`launcher: … (Debug)`, and a
warning), because a player should never get one. **Another platform's target ships the
runtime this engine pins for it** ("Cross-packaging" above): from the per-user cache
(re-hashed on use), or downloaded and verified by the publish itself when it is missing — the
plan says so first ("downloads the pinned Linux runtime first (52.1 MB)"). `bundle.build`
is told each group's target, so a Windows PE can never ship in a Linux tarball, and a cross
build carries no updater (an update is signed where its platform builds it; the report says
so). With nothing pinned (today: no engine release has been cut), the target is skipped with
"no Linux runtime is published for this engine yet". `Session.publish_host.runtimes` and
`.launcher` hand launchers in directly, and `.own_executable` names where the running zigame is
(the tests' stand-ins: a test never bundles its own binary, hundreds of megabytes in Debug). **The platform tools** run where they are
found — ISCC makes `<Name>-setup.exe` (then the installer target's upload), appimagetool the
AppImage, hdiutil the `.dmg` (then the macOS upload instead of the `.app`); a missing one is
its one-line hint in the report's warnings. The build-mode word is `modeName`'s, not `@tagName`: on the pinned
Zig the tags are `debug`/`fast`, which is not what anyone reads in "ReleaseFast".

### Connect itch.io

Uploading needs butler, itch.io's uploader, installed and logged in. Where it is not, the
sheet's itch.io row offers **Connect itch.io** instead of Upload;
the CLI door is `zigame publish <dir> connect`, the op `connect_itch` — the person's, like the
upload: in `api.forbidden_tool_names`, absent from the mailbox's proxy table, and its `/`
door, `/connect_itch`, only opens the sheet.

**1. The install** (`package/butler_install.zig`), when no butler is found. From itch.io's
own distribution server, broth — the newest version's name, then that version's archive:

```
https://broth.itch.zone/butler/windows-amd64/LATEST            → 15.31.0
https://broth.itch.zone/butler/windows-amd64/15.31.0/archive/default   (a 10 MB zip; broth redirects to its storage)
```

Nothing of it is kept until it is checked:

- **Windows:** every runnable file in the archive (`.exe`, `.dll`, a script) must carry an
  Authenticode signature Windows trusts — intact, chaining to a trusted root — whose subject
  is **itch corp.**, common name and organisation (`package/authenticode.zig`:
  `WinVerifyTrust` with the Authenticode policy, then the signer's leaf certificate read out
  of the same verification; no revocation check, no network, milliseconds). The three files
  of the real archive (`butler.exe`, `7z.dll`, `c7zip.dll`) all are. A script cannot carry a
  signature, so only itch corp.'s signed programs are ever installed. A catalog-signed file
  (most of System32) has no embedded signature and would read as unsigned.
- **Linux and macOS:** broth publishes no plain checksum — only a brotli-compressed wharf
  signature — and a checksum fetched from the same server as the archive proves nothing
  about that server. So the engine **pins** one: a butler version and its archive's SHA-256
  per platform (`butler_install.pinFor`: `linux-amd64` and `darwin-arm64`, 15.31.0, measured
  2026-09-27), downloads that version by name and compares before a byte is unpacked. A newer
  butler is `butler upgrade`, the person's. A platform with no pin says where to get butler.

A checked archive is bounded before extraction (at most 64 entries and 256 MiB unpacked, with
only butler's expected non-script files allowed), unpacked beside the install folder and moved in
whole, replacing an older install only once the new one is complete; a refusal deletes what it
downloaded and says why in a sentence (*"butler.exe in butler's archive is signed by "Mallory Ltd",
not itch corp.: nothing was kept"*). It lands in the engine's **per-user tools folder**:

```
%LOCALAPPDATA%\zigame\tools\butler\                       Windows
$XDG_DATA_HOME/zigame/tools/butler/  (else ~/.local/share/…)   Linux
~/Library/Application Support/zigame/tools/butler/          macOS
```

**Never onto PATH**: nothing touches the environment, a shell profile or the registry. zigame
looks there after PATH (below), and the sheet and the CLI say where butler went.

**2. The login.** `butler login --identity <credentials file>` — the file zigame checks, named
so butler writes exactly there — started in the background like a push
(`publish_butler.Running`). butler opens the person's browser on itch.io's OAuth page
itself and prints the same link; the sheet shows its start ("Log in on itch.io in your
browser (butler opened it). Not there? Copy the link: itch.io/user/oauth?client_id=…") with
**Copy link** for the whole of it, polls each frame for the key, and says **Connected** once
it is there — then the row is Upload's. The same button cancels a login that waits (butler is
stopped). The CLI runs the login in the person's terminal instead (its link, its browser).
On Linux and macOS butler refuses a login whose stdin is not a terminal ("No credentials and
stdin is not a terminal - terminating."): the sheet says so, names the command to run in one,
and keeps watching for the key.

**Who is connected.** butler's login asks itch.io for the `wharf` scope only, and itch.io's
profile endpoint needs `profile:me` (its OAuth docs), so no local file or butler command can
say which account it is. The sheet does not guess: it says *"Connected: butler is logged in to
your itch.io account, and uploads go to <user/game>"* — the page the uploads are for.

### Uploading to itch.io

The upload is **the person's**: it publishes outside the machine, to their own page, with
their own credentials — no zigame-hosted service in between ("keep your own keys"). It is its
own op, `upload_release`, never an MCP tool (`api.forbidden_tool_names` and a test) and never
proxied to another thread (`mailbox.zig` leaves it out, so the MCP listener cannot reach it
even by accident). Its doors are the sheet's **Upload to itch.io**, `zigame publish <dir>
upload [version]` and `--upload` on a build — always asked for by name.

For every uploadable artefact of the release (`release.json`: the Windows single file, the
Linux tarball, the `.app`, the web zip), each artefact path is validated to stay inside its release
folder without `..`, leading `-` options, or symlink traversal (`publish_ops.uploadablePath` and
`project.writableUnder`), then pushed with one command:

```
butler push <file> <user/game>:<channel> --userversion <version> --json
```

`--userversion` is the version players see instead of butler's build number. `--json` is
butler's own machine-readable output (a hidden global flag the itch app has always used):
one JSON object per line — `progress` (0..1), `buildCreated` and the closing `result` carrying
**the build number**, `log` lines, `error` — read by `publish_butler.Running` on two reader
threads while butler runs. The sheet steps the upload (`publish_ops.UploadJob`) once a frame:
*"Uploading to user/game: windows, 1 of 2 — 42 %"*, then *"Uploaded 1.0.1 to user/game:
windows build 1401, html5 build 1402"*; `zigame publish … upload` prints `build <n>` per
channel and `--json` carries `build_id`. An upload keeps going if the sheet is closed and is
picked up when it opens again; quitting the editor stops it.

**butler** is looked for, first hit wins, at `--butler <path>`, `ZIGAME_BUTLER`, `PATH`
(`butler.exe`, `butler.cmd`, `butler.bat` on Windows), then the per-user tools folder Connect
installs into — a butler of the person's own on PATH wins. **Logged in** means
`BUTLER_API_KEY` is set (butler's CI door) or `butler login` left a non-empty credentials file:
`%USERPROFILE%\.config\itch\butler_creds` on Windows, `~/Library/Application
Support/itch/butler_creds` on macOS, `$XDG_CONFIG_HOME/itch/butler_creds` (else `~/.config/…`)
on Linux. An empty file is not a login (butler writes the key after it creates the file, and
itself starts a new login on an empty one). Neither check starts butler. What is missing is
said in words, in this order: *butler is not installed* (Connect itch.io), *not logged in*
(Connect itch.io runs `butler login`), *no itch.io page is set*. A push butler refuses is a
failed push with butler's own words (its `error` line's first line), and the next target is
still tried.

What the live gate saw on itch.io's side: butler returns when the upload is
done, and the channel shows the build (`butler status <user/game>`) a few seconds later, once
itch has processed it. The first push to a channel is served as the file itself, byte for
byte. A later push is a patch against the previous build, and for about a minute after it
was processed itch served a **ZIP of the build** (the executable inside, byte-identical)
before the file itself — a player downloading in that minute gets a zip to open, not an exe.

## Platform notes

**Windows.** The executable is self-contained: wgpu-native and SDL3 are linked statically,
so the bundle carries no `.dll`. Which graphics API is used (D3D12 or Vulkan) is
wgpu-native's choice at startup, not a build option. A folder bundle is three things that
belong together — keep `<Name>.exe`, `zigame-launch.json` and `game/` side by side — or
build `--single-file` and there is only the one file to keep.

**Linux.** Same layout, no `.exe` suffix, the executable bit preserved. The binary links
the system's Wayland/X11 client libraries, so it needs a machine with the same or newer
glibc; build on the oldest distribution you intend to support.

**Any window, any swapchain.** A packaged game draws its frame in `RGBA8Unorm` and presents
it in whatever format the window's surface offers: straight in where `RGBA8Unorm` is offered
(Windows), through one full-screen copy where it is not — Mesa's Vulkan on a
Linux run and Metal offer no `RGBA8Unorm` — and with an sRGB decode on a surface that
offers nothing else (docs/RENDERING.md → "The swapchain"). It once assumed
`RGBA8Unorm` and aborted in wgpu validation on the Linux AppImage run (Xvfb, llvmpipe);
that run is the check.

**macOS.** The window's surface is SDL's `CAMetalLayer` (`SDL_Metal_CreateView`, the window
created with `SDL_WINDOW_METAL`), the frame reaches it through the BGRA present pass, and
the whole executable's Zig code compiles for `aarch64-macos` (docs/RENDERING.md → "The
surface, per platform"). It cannot be *built* for macOS on another machine: SDL, miniaudio's
CoreAudio backend and wgpu-native need Apple's framework headers and link stubs, which only a
Mac (or the release workflow's `macos-latest` job) has; `zig build mac-check` is the part a
non-Mac can check. The `.app` writer and its `make_dmg.sh` are done ("Platform artefacts"), any machine can wrap the pinned macOS runtime
in an unsigned `.app` ("Cross-packaging"), and the launcher's `../Resources` lookup that a
`.app` depends on is in and tested. **Built and run on a Mac** (an Apple M5,
macOS 26.6): Debug and ReleaseFast build natively, the test suites pass there, and
`tools/functional_check.sh` builds the platformer's folder bundle, `.app` (with its `.dmg`,
which the real `hdiutil` made) and single file, and plays each headless. On a Mac with
nothing installed, `tools/zig_bump.sh` takes the pinned Zig from a mirror (checked against
`tools/zig_sums.txt`) and puts FreeType's sources where the build looks for them.
A visible window draws there at 60 fps (the game and the editor, 2026-11-12, measured on a
quiet machine). Still open: notarisation (docs/RENDERING.md → "The surface, per platform").
