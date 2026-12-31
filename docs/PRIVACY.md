# zigame — Privacy

**The engine sends nothing anywhere by default.** No telemetry, no analytics, no usage pings,
no update check you did not ask for, no crash upload. This page says exactly what does touch a network,
who starts it, and what an opt-in crash report holds. It was written from an audit of the
source — every claim below names the code it rests on, so it can be
checked again after a change.

## What the engine itself never does

- **No telemetry or analytics of any kind.** There is no code that counts, records or sends
  how the editor or a game is used.
- **No network client runs on its own.** The engine has exactly one HTTP client,
  `package/update.zig`'s `HttpFetcher` (a GET), and nothing calls it unless a person runs a
  command, approves an agent's `fetch_asset`, turns on the editor's version check, or a
  game's author configured an update URL (below). There is no other `std.http`, WinHTTP or WinINet client in `src/`; the only other
  sockets are the loopback listeners below and a multiplayer match's sockets (UDP, and a TCP
  WebSocket listener with `--ws-port`), which only the person's own `zigame net host` / `join` /
  `zigame serve` opens, or the game's own `host_game` / `join_game`
  row or `zigame.net.host` / `join` while the person plays a project they trusted in a window
  (the table below).
- **The chat stays in the project's folder.** What the chat showed is kept in
  `.zigame/chat.jsonl` with its pictures' thumbnails in `.zigame/chat/` (`editor/chat_log.zig`), so
  it is there when the project reopens. Git ignores the folder and no build carries it; `/clear`
  empties both.
- **No uploads.** Crash reports are written to a folder on this computer and stay there
  ("Crash reports" below).
- **What is read aloud stays on the machine.** A player who has a game's menus read aloud hears the
  system's own speech (docs/CONTROLS.md → "Read aloud"). In a browser only a voice that works on this
  machine is used (`readAloud` in `web/zigame.js`): some list others beside it that speak through a server.
- **The game runtime has no network code.** `src/runtime/` and `src/web/` open nothing; the Lua
  sandbox has no `os`, `io` or `package` library (`scripting/bindings.zig`), so a script cannot
  either, except a match's socket through `zigame.net.host` / `join` in that same case.

## Pictures a game can save

In a trusted desktop game, a script can call `zigame.photo.take()` to save a
PNG in the player's **Pictures** folder, under the game's name. It captures
the game camera and, if requested, the game's own screens and pointer.
It cannot see other windows. The script can also call
`zigame.photo.open_folder()` to open that folder in the system file manager.
The game cannot choose a path or overwrite a file. The engine sends no
photos over the network. If Pictures is synced, the player's sync service
may copy them elsewhere.

Tests, replays, agent runs and headless games use the project's
`.zigame/test-out/photos/` and never open a folder. A step repeated during
rollback does neither. See [Photo mode](SCRIPTING.md#photo-mode) and
`ops/photo_ops.zig`.

## What listens

**The MCP server binds `127.0.0.1` only** (`mcp/server.zig`: `host = "127.0.0.1"`; neither
`zigame editor` nor `zigame mcp` changes it) and refuses a non-local `Origin`. It is how the
agent CLI you run talks to the engine; nothing outside this machine can reach it. (It has no
token, so any process on this machine can call it — the same trust a local file has.)

**zigame's Blender add-on listens on `127.0.0.1` only, with a token** (`src/blender/scripts/addon_init.py`, docs/ASSETS.md → "The art pipeline"). While a Blender
window with the add-on is open it binds a port the OS picks and writes `{port, token, pid,
blender, file}` to `blender-session.json` in zigame's per-user config folder
(`%APPDATA%\zigame\`, `~/.config/zigame/`), a file only this user can read (mode 0600). Every
request is one JSON line and must carry that token; anything else is answered "refused: bad
token" and the connection closed. It accepts four requests from the engine: `ping`, `report`
(the scene, described), `open` (a `.blend` under the project's `art/`) and `run` (a job folder
the engine wrote — the person approved the script on the card, or it is the engine's own
stage). The file is removed when the add-on unregisters; a stale one whose port does not answer
is ignored. Both the add-on (`bpy.ops.wm.open_mainfile(..., use_scripts=False)`) and headless jobs
(`blender --background --disable-autoexec`) keep Blender auto-execution off so no `.blend` runs code
on open, and `lib.export_gltf` refuses unpacked external image references outside the project root.
Headless jobs open no socket at all.

**The editor's driver listens on `127.0.0.1` only, with a token, and only when asked** (`editor/driver.zig`). Only `zigame
editor <dir> --driver <file>` starts it; there is no default path, and a packaged game has no
editor. It binds a port the system picks and writes `{port, token, pid}` to `<file>`, created new
with mode 0600 and refused inside the project, where the agent could read it. Every request must
carry `Authorization: Bearer <token>`: 32 random bytes, compared in constant time. Anything else
is answered 401 before its body is read. It serves its own tools only: the chat pane's own clicks,
and a picture of the window to a path the caller names. The project's MCP server never lists them,
so the agent in the editor cannot answer its own cards. The file is removed when the editor closes.

## What reaches the network, and who starts it

Every row is started by a person's action, or by a setting a person wrote.

| What | Started by | Talks to |
| --- | --- | --- |
| **Optional Steam runtime** | Only a trusted game with a Steam App ID in a standalone desktop window. Desktop builds include the loader unless built with `-Dsteam=false`. Without an App ID the player never looks for Steam. The trust scan hashes any project-supplied library. Editor previews, replays, browsers, tests, `check` and headless runs never start Steam. | Valve's runtime and the Steam client. `zigame.steam.player()` reads the local player's Steam ID and display name or an offline reason. The query itself opens no connection. See [Optional Steam runtime](NETWORKING.md#optional-steam-runtime). |
| **Your agent CLI** (Claude Code; Codex; Gemini CLI; Antigravity CLI) | Opening a project in the editor starts the Claude Code you installed — once the project's trust card is answered ("Trusting a project" below); Gemini CLI and Antigravity CLI start then too, and Codex runs once per message you send (`agent/claude.zig`, `codex.zig`, `gemini.zig`, `antigravity.zig`) | That vendor, under **its** privacy terms and settings. zigame hosts the CLI; it adds no telemetry of its own to it and holds no key but the secrets you put into an account yourself (the row below). When the agent asks zigame about a feature (`how_to`), the answer says what this computer has of what the feature needs: git, Blender and its version, ffmpeg, an itch.io login, and that a Tripo key is set or for which systems a certificate is, never the key or the certificate. A CLI may send its vendor usage statistics by its own settings; Gemini CLI does unless `privacy.usageStatisticsEnabled` is `false` in your `~/.gemini/settings.json`. **Antigravity CLI on a personal Google account**: Google keeps what you and the agent write, its employees and contractors may read it, and it improves Google's products with it. Turn off **Enable Telemetry** in the CLI (`agy`, then `/config`), and it is used to run the service and keep it safe, no more ([its terms](https://antigravity.google/terms), checked 2026-12-23). That CLI also searches the web without asking: it has no question for it, so zigame can't raise a card |
| Codex's list of models | The agent picker, once you have sent Codex a message in this editor run: zigame then runs `codex debug models` once (`agent/models.zig`) | OpenAI, by Codex, for the models your account has. Before that, or when it fails, the picker lists the models bundled with your Codex (`codex debug models --bundled`), which reaches nothing. The other CLIs' lists come from the session they already started |
| Installing or signing in to a CLI | The setup card's **Install** and **Sign in**, Settings → Coding agents, or `zigame agent-setup <agent> install`, `sign-in` and `sign-out`: your click or your command, never an agent tool (`api.forbidden_tool_names`). Looking for what is there asks nothing of the network (`agent/maker_install.zig`, `agent/setup.zig`) | Install: the maker's own installer script over https (a redirect to an address without it is not followed) from claude.ai, chatgpt.com or antigravity.google, which loads the program from its maker (Codex's from GitHub); Gemini CLI's comes from the npm registry. Sign in: the CLI opens its maker's page in your browser. An API key you type goes to the CLI's input and nowhere else. Only a page on the maker's own hosts is opened or shown (`agent/ways.zig`). The proxy your system's settings name is handed to every program zigame starts (`HTTPS_PROXY`), the agents' own turns too, unless you set that variable yourself; switched off there, it is forgotten at the next look |
| Your accounts with a CLI | Nothing by itself. You add one in Settings → Coding agents, on the setup card or with `zigame agent-setup <agent> add`: its folder, variables, arguments and program (`agent/accounts.zig`). They stay in `agents.json` beside `signing.json`, and the secret ones in `agent-secrets.json`, which only your user can read; never in a project. No agent tool adds, changes or picks one | Whoever the account names. A gateway or router you set gets everything the CLI would send its maker. A secret goes into the environment of that one CLI and nowhere else: not into a log, a crash report, the chat, a list of accounts or the game you run. zigame hides it where the CLI prints it, unless it is shorter than six letters |
| Installing Git (Windows) | **Install** on the card about Git, or `zigame agent-setup git install`: your click or your command, never an agent tool. A Mac's **Install** opens Apple's own window, and on Linux the command is yours to type | One pinned zip of Git for Windows over https from github.com, checked against its SHA-256 before anything of it is used (`agent/setup_git.zig`) |
| **Publishing** | `/publish`, `zigame publish`, or the agent's `publish` tool (which Claude Code asks you to approve) | Nothing by itself. `--upload` / **Upload** runs your `butler` to itch.io — the person's action only, never an MCP tool (`api.forbidden_tool_names`) |
| Code signing | A build, only when you set up `signing.json` on this machine | Your signing tool's timestamp server (`signtool /tr`, `codesign --timestamp`); `notarytool` uploads the app to Apple when you configured a notary profile |
| Another platform's runtime | `zigame build --target …`, `zigame runtimes fetch`, a publish for another platform | The engine's pinned GitHub release (none is pinned today, so this fetches nothing yet) |
| The browser module and the engine archive | `zigame build --web` and `/publish`'s Web target when no `zigame.wasm` is named or beside zigame; for a trusted project with `src/root.zig`, also when no `libzigame-web.a` is beside the module | The engine's pinned GitHub release (a downloaded zigame pins its own release's; a source build pins none): `zigame.wasm`, and `libzigame-web.a` to link a project's own Zig, each kept only when its size, SHA-256 and format match the pin |
| **Installing Blender** | The Set up Blender card's **Install**, which you confirm, or `zigame blender <dir> setup` — never an agent tool (`api.forbidden_tool_names`) | `download.blender.org`, one pinned release (5.2.2), its SHA-256 checked against the one blender.org publishes before a byte is kept (`blender/install.zig`). A Blender already on the machine is found and nothing is downloaded |
| **Fetching an asset** (docs/ASSETS.md → "Fetching from the web") | The agent's `fetch_asset`, which asks you on the approval card first (`requires_user_interaction`; Always allow can remember it), `/fetch_asset` (the same card), or `zigame asset <dir> fetch <url>` — your own command | The one `https://` URL named, once per call, through the engine's HTTP client (`update.HttpFetcher`, `user-agent: zigame-assets/1`); http is refused, at most 512 MB is kept, and nothing else is sent. The URL is recorded as the asset's source in the project's `credits.json` (`ops/asset_ops.zig`). A kit already on this machine (`import_assets`) touches no network |
| **Blender itself** | The agent's `blender_run` (which asks you), `blender_render`, `blender_export`, the `art_check_*` tools, and a `.blend` saved under `art/` | Nothing: Blender runs on this machine, headless or in your window, on the project's own files (docs/ASSETS.md → "The art pipeline"). A generation service (text-to-3D, motion, images) is used only when you ask for one, with your own key, and each is listed here — today only Tripo, below |
| **Tripo** (docs/ASSETS.md → "Tripo") | Nothing by default: no key, no call. You link your own account in Settings → Art tools or with `zigame tripo key set` (the key stays in `tripo.json` beside `signing.json`, never in a project or a tool). Then the paid step, `tripo_generate`, runs only on your yes — the agent's approval card, which shows what is sent and what it is expected to cost (`requires_user_interaction`), or typing `yes` at `zigame tripo <dir> generate`. `tripo_poll` and `tripo_download` follow a job you started; `tripo_check`, `tripo_clean` (Blender on this machine), `tripo_import` and `tripo_jobs` touch no network | `openapi.tripo3d.ai`, with your key as the bearer: the pictures you named (or the views cut from your sheet), the preset's options, then one look at the task per poll. The model and its picture come from the addresses Tripo answers, over https, with no key. Before a job is created, one look at the account's balance (`GET /v3/account/balance`), recorded in `job.json`. Nothing else is sent; each job's record is `art/tripo/<job>/job.json` (`ops/tripo_ops.zig`) |
| **The editor's version check** (docs/EDITOR.md → "A newer zigame") | Off until you say yes. The first launch after the tour asks once, in the chat ("Check for new versions of zigame?"); a question closed or ignored counts as no and is never asked again. **Check once a day**, or the switch in Settings → Updates, turns the daily check on: then once a day, at most once per editor start, off the UI thread. **Check for updates** beside it, and `zigame update check`, ask once, now, whatever the switch. The agent's `check_engine_update` asks only when you turned the daily check on and a day has passed; it never turns it on (`package/engine_release.zig`, `editor/update_notice.zig`) | `github.com` (and the download host its redirect names): one GET of the latest release's `runtimes.json` (`<repository>/releases/latest/download/runtimes.json`), or on the pre-release channel (**Offer betas and release candidates**, `zigame update channel pre-release`, off by default) the fixed `channel-pre` release's copy of the newest release's (`<repository>/releases/download/channel-pre/runtimes.json`) (`user-agent: zigame-version-check/1`), at most 16 KiB read, through `update.HttpFetcher`; nothing else is sent. Only a plain version (`1.0.1`, `1.1.0-rc.1`) and a release page under zigame's own repository are believed. What it read is kept in your `editor.json` (`update_check`), never in a project. The check itself installs nothing: a newer version shows a line in the chat with **Update and restart** and **Download** (the release page, in your browser) |
| **zigame updating itself** (docs/PACKAGING.md → "zigame updates itself") | Nothing by default. **Update and restart** (the chat's line, Settings → Updates), **Go back**, `zigame update apply` and `zigame update rollback` are your clicks and commands; the agent's `apply_engine_update` and `rollback_engine_update` ask you on the approval card every time (`requires_user_interaction`; the card offers no Always allow, and skipping every prompt skips neither). **Install updates automatically**, off until you turn it on and only with the daily check on, downloads a newer version the daily check found, in the background (`package/update_engine.zig`, `editor/update_notice.zig`) | `github.com` (and the download host its redirect names), through `update.HttpFetcher` (`user-agent: zigame-update/1`): one GET of the latest release's `zigame-update.json` (on the pre-release channel, `channel-pre`'s copy of the newest release's, signed with the same key and believed by the same rules), then, when its signature matches the key built into zigame, one GET of the one download it lists for this kind of install, checked against the listed size and SHA-256. Nothing else is sent. Go back downloads nothing. A package manager's copy, a build from source and a folder you cannot write never download |
| **Another version of zigame** (docs/PACKAGING.md → "Engines kept side by side") | Nothing by default. `zigame engine fetch <version>`, `zigame engine ls --refresh` and **Get zigame <version>** on the editor's card (docs/EDITOR.md → "A project on an older zigame") are yours; the agent's `fetch_engine` asks you on the approval card every time (no Always allow, and skipping every prompt does not skip it). Opening a project, listing versions and checking a kept one ask nobody (`package/engine_store.zig`) | `github.com` (and the download host its redirect names), through `update.HttpFetcher` (`user-agent: zigame-engine/1`): one GET of the version's program from its release, checked against the size and SHA-256 zigame carries or the signed list names; for a version this zigame does not know, first one GET of `zigame-engines.json`, the signed list of releases, from the newest release and, when that one has no good list, one from the fixed `channel-pre` release (`--refresh` asks both). Nothing else is sent: no project, no id |
| **Documentation** on the first screen, and **Documentation** and **Report a problem** in the help button's menu (docs/EDITOR.md → "What zigame can do") | Only a click on it | Your browser, which opens the docs page for your version, or GitHub's page for a new issue; zigame sends nothing |
| **A packaged game's update check** | Only a game whose author built it with an update URL (`zigame build --update`, `publish.update_url`) checks that URL at start, over https | The game author's own server. No URL, no network, ever (`package/update.zig`) |
| The browser build's page | Loading the page | Only its own files (`zigame.wasm`, `game.tar`, fonts), relative to the page; saves stay in `localStorage` (`web/zigame.js`) |
| **A multiplayer match** | `zigame net host` (binds a UDP port on this machine, and with `--ws-port N` a TCP port for WebSocket joiners, on every address), `zigame serve` (a dedicated server: the same, on the `--bind` address) or `zigame net join <host:port \| ws://host:port>` — the person's commands; no MCP tool hosts or joins on its own (docs/NETWORKING.md). A game's own `host_game` / `join_game` row or `zigame.net.host` / `join` does the same in a person's own play of a trusted project — the editor's preview, `zigame run`'s or `zigame net`'s window, a packaged game. **In a run the agent started** (its `play` or `step`: the editor's preview, `zigame mcp`) the game's request opens nothing and **waits for your yes**: the agent passes it to `allow_game_network`, which asks you — the editor's approval card ("Allow the game to join 127.0.0.1:4242?"), or your CLI's own permission prompt in a terminal — and opens exactly that request, once (Always allow on the card remembers it for this project). Never in an untrusted project, a replay, `net_simulate`, a play test or another headless session, which are never asked about (`Session.agent_run`, `net_ops.gameNetwork`) | UDP datagrams (or WebSocket messages) to the peer the person named, or to the peers that joined the port they opened — input frames, state digests, pings, and what each copy says of itself when they meet (the game's name and version, and the version of zigame it runs on) — and to nobody else. `net_simulate`, the agent's tool, opens no socket: its peers are sessions in this process on a simulated wire. A web page opened with `?join=ws://host:port` connects to that address and nowhere else. No lobby, relay or matchmaking service exists yet (when it does, a project turns it on) |

Git is local: the engine commits, reverts, tags and branches, and never pushes, fetches or
clones (`util/git_process.zig`). The `git` it runs is the one on your `PATH`, by absolute
path, or on Windows Git's own folder or the one zigame's Install filled — never a program of that
name inside the project, which Windows would otherwise find first (`util/program_path.zig`; the same rule for the console card, the agent CLIs and the
file manager a Reveal opens).

## Trusting a project

A project is something people clone, and a cloned project is a stranger's files. Opening it
starts your agent CLI in the folder, and the CLI reads the folder's own settings: measured on
Claude Code 2.1.283, a cloned `.claude/settings.json`'s `SessionStart` hook ran the moment the
editor opened the folder, before anyone typed a word — `claude -p` skips the CLI's own
workspace-trust dialog. So **the editor asks first**.

**The trust card.** The first time the editor opens a folder on this computer — and again
whenever what it could run has changed since you trusted it — the chat shows a card BEFORE the
agent CLI starts (`editor/trust_card.zig`). It says in words
what the project could run, read from its files and never run (`project/trust.zig`):

- `.claude/` settings — hooks, `env`, credential and status-line helpers, plugins, pre-approved
  tool rules — and its commands, subagents and skills; every file under `.codex/`,
  `.gemini/` and `.agents/`, and what a link in them leads to;
- for Antigravity CLI, which looks further, the same under `.agent/`, `_agents/` and `_agent/`, in
  each folder above the project up to the root of its repository (of the whole tree, where a `.repo`
  lies above it), and in the folder that `.gemini/config.json` at that root gives each person;
- `.mcp.json` servers other than zigame's own;
- native code: `src/`, compiled and run inside the editor outside the Lua sandbox, and
  any prebuilt library in `.native/`;
- project tools (`tools/*.lua`) and packages;
- and that scripts and play tests run in the Lua sandbox either way (a script reads only `.lua`
  files in the project, never through a symbolic link: docs/SCRIPTING.md → "The sandbox").

**Trust this project** remembers the folder, starts the agent with the project's settings, and
builds and loads its native code. **Open without trusting** remembers nothing (the next open
asks again), and until you trust it:

| | Untrusted |
| --- | --- |
| Claude Code | started with `--setting-sources user`: your own settings, none of the project's (no hooks, `env`, rules or `.mcp.json` approvals); `--strict-mcp-config` is always on, so only zigame's server connects |
| Codex | every turn with `--ignore-user-config --ignore-rules`: no `.codex/` project layer, no execpolicy rules (Codex also keeps project config off in a folder it was never told to trust) |
| Gemini CLI | not started: it has no way to leave the folder's `.gemini/` settings out, and the chat says so |
| Antigravity CLI | not started: hosted by another program it runs the folder's hooks and servers as soon as a session opens, without a question, and has no way to leave them out; the chat says so |
| Native code | never built, never loaded — nor a prebuilt `.native/` library; `build_native` answers that the project is not trusted (`ops/trust_ops.zig`); `zigame build` (a desktop bundle or `--web`) and every `/publish` target refuse a project with `src/root.zig` in a sentence, before anything is compiled (`bundle.NativeCode`; the CLI asks first, as any command does); `net_simulate` threads `Session.trusted` and keeps native code off in scratch sessions |
| Project tools | not listed and not callable on any door; `tools/*.lua` is not even read |
| Multiplayer | the game's `host_game` / `join_game` rows and `zigame.net.host` / `join` are refused with a line in the log, and in the agent's run nobody is asked (`net_ops.gameNetwork`); the person's own `zigame net host` / `join` still work |
| Assets & external tools | `import_assets` refuses symlinks along a source path (`project.linkOnTheWay`); `tripo_*` ops refuse untrusted projects |
| Upgrade | `zigame upgrade`, `/upgrade` and `upgrade_project` refuse to try it: a try plays the project, its own code included, on two engines (`ops/upgrade_ops.zig`) |
| The title bar | "Agent: … · untrusted" |

**Where the answer is kept.** Outside every project — a cloned project cannot mark itself
trusted: `trusted.json` beside the recent list (`%APPDATA%\zigame\trusted.json`, else
`$XDG_CONFIG_HOME/zigame/` or `~/.config/zigame/`), one record per folder: its canonical path
and a SHA-256 digest of what the card listed (`editor/trusted_projects.zig`). A folder that
later adds a hook, a server, a helper, a plugin, a tools file or a package reads as changed
and asks again ("Trust this project again?"); editing `src/` and the engine rewriting its own
server's port do not (an "Always allow" is not in the project at all — below). A missing or unreadable list
trusts nothing. **Settings → Privacy → Trusted projects** lists them, each with
Remove. A project you make — `zigame new`, the welcome sheet's Create, an example's "Open a
copy" — is trusted as it is made.

**The command line asks too**. Every
command that opens a project — `zigame run`, `check`, `test`, `mcp`, `screenshot`, `bench`,
`native`, `tool`, `scene`, … — opens it untrusted, then: a folder in the list as it is now, or
one with nothing of its own to run, is trusted without a word; otherwise, at a terminal, it lists
what the folder could run (stderr) and asks "Trust this project? [y/N]" — only y/yes trusts, and
that answer is remembered in the same `trusted.json`. **Nobody at a terminal** (a script, CI, a
pipe) is never asked: the folder stays untrusted (no native code built or loaded, no project
tools) and one line on stderr says how to trust it. `--trust` on the command, or
`ZIGAME_TRUST=1`, is the answer given ahead (trusted and remembered). `zigame trust ls | add
<dir> | rm <dir>` reads and edits the list. A packaged game never asks: it plays its own
prebuilt code. A terminal `claude` you start yourself asks its own trust question, and the
agent's turns are still yours to approve, trusted or not.

**In the code.** The editor opens every Session untrusted
(`project_runtime.session_options`: `.trusted = false`) and asks the card before the agent
spawns; `cli/trust_open.zig` does the same for every command. `Session.OpenOptions.trusted`
defaults to true, so every other host (a packaged game, a test) opens trusted. Untrusted is
three switches: `AgentSession.trust` is `.untrusted` — or `.pending` while the card is
unanswered, which refuses every spawn with `error.TrustPending`; the CLI is spawned with
`api.SpawnConfig.project_settings = false` (the Claude and Codex flags in the table above);
and `Session.trusted = false` means no native code (not even a prebuilt `.native/` library)
and no project tools on any door. A project the person makes is trusted as it is made
(`trusted_projects.trustNewProject`).

- ⚠ **Any new path that runs a project's own code — a build, a library load, a tools file, a
  CLI setting — checks `Session.trusted` (or the spawn's `project_settings`).**
- ⚠ **No test touches the person's own list:** `trusted_projects.filePath` is null in a test
  build unless `ZIGAME_TRUSTED_PROJECTS` names a file, so hand a test its own file.

## What you always allow

Every permission prompt the agent raises offers **Allow once · Always allow · Deny**,
 under everything the call
was asked with, whole and with nothing hidden ("What an approval card says"). **Always allow is
for the tool, not the one call the card shows** (every `Bash` command, every `WebFetch` address;
the card says so under its buttons). Some cards never offer it and are never skipped: the plan card,
the agent's questions, replacing zigame itself or going back to the version before, and downloading
another version of zigame, and the update channel (`apply_engine_update`, `rollback_engine_update`,
`set_update_channel`, `fetch_engine`:
`permissions.asked_every_time`). **It is
remembered by the engine, on this computer, per project** — never inside the
project, so a cloned project cannot arrive with anything pre-approved, and never in a CLI's
own settings: `permissions.json` beside the trusted list (`%APPDATA%\zigame\permissions.json`,
else `$XDG_CONFIG_HOME/zigame/` or `~/.config/zigame/`; `project/permissions.zig`).

**What it holds, and nothing else:** per project folder (its canonical path, as `trusted.json`
keys it), each tool you always allow there and each you always deny — by the engine's name
for it (`destroy`, `run_lua`, `Bash`) — the time you chose, for a project tool (`tools/*.lua`)
 the digest of the file that registered it, so an edited tools file asks again, and whether
you skip every permission prompt there; and one more record, keyed `""`, for what you allow or
deny in every project. No arguments, no conversation, no
file contents. Nothing leaves the computer.

The approve bridge answers a tool in the file without a card, for every agent CLI alike and
in a folder you opened without trusting too; a read-only turn (Explain, a plan waiting for you)
still refuses anything that writes, and the approval bridge itself can never be in it. **Seeing,
adding and taking it back is yours only**: Settings → Permissions lists what you
always allow and always deny, each with its scope, when and a Remove, an Add for either list
(here or every project) and "Ask again for everything"; `zigame permissions <dir> ls | add | deny
| rm | reset | bypass` (add, deny and rm take `--all-projects`) and the chat's `/permissions` are
the same. No agent tool can read, grant or remove an answer — only your click on a card or your
own Add writes one. A tool you always deny is refused with no card, and a deny wins over an allow.

**A call that only looks doesn't ask**, even of a tool that does: today that is one call,
`merge_lane` with `plan: true`, which answers what a merge would do and leaves every file of the
project, its lanes and its git as they were (`ops/merge_files_tests.zig` compares them all). The
engine decides it from the arguments the call will run with, not from what the agent says about it
(`permissions.isDryRun`): the engine's own tool, and `plan` there once as JSON's `true`. The text
`"true"`, `1`, `false`, `plan` written twice, or another server's tool of the same name raises the
card as before. It allows that one call and remembers nothing, so the merge itself still asks; a
tool you always deny stays refused, and so does anything in a read-only turn.

**Antigravity CLI doesn't ask about what it types into a command that is running**, so your yes to
one that takes commands (`bash`, `python -i`) is a yes to those too. The chat shows each line as a
command. **Nor does it ask about what your own rules in its settings let through** (`permissions.allow`
in `~/.gemini/antigravity-cli/settings.json`): what you always deny in zigame, and a change in a
read-only turn, then only stop the turn once the call has run. Nor about files it writes in its
temporary folder.

A missing or unreadable file allows nothing (every tool asks), with one line in the log. A machine
that names no config folder keeps an Always allow for the session only. Rules the editor wrote into a
project's `.claude/settings.local.json` before 2026-09-27 are not touched: Claude Code still
honours them in a trusted project and ignores them in an untrusted one, and the trust card lists
them.

**Skipping every permission prompt (dangerous)** is off unless you turn it on, and only you
can: Settings → Permissions → "Skip every prompt…" (a confirmation that names what will
run without asking: shell commands, file edits, downloads, the network, spending credits and
publishing, and Codex without its sandbox), `zigame permissions <dir> bypass on`, or `zigame editor
… --dangerously-skip-permissions` for one run. It is kept in the same `permissions.json`, for you
and that project only — a key in `project.json` does nothing — and only in a project you trust.
While it is on, the agent runs everything without asking, the game's network request
included; only what you always deny is still refused, an Explain or plan turn still changes
nothing, and the trust card still shows. The agent button under the message box is red with a
crossed-out shield the whole time, and the agent picker it opens says what runs without asking, beside
*Ask first*, which turns it off. No agent tool can read or change it.

**Turbo mode** (no one at the keyboard) is off unless you
turn it on for a run: `zigame editor … --turbo <policy>`, `/turbo <policy>`. Its two kinds of file
are yours and stay on this computer, never in a project:

- **Policies**, `turbo/<name>.json` beside `permissions.json` (`%APPDATA%\zigame\turbo\`, else
  `$XDG_CONFIG_HOME/zigame/turbo/` or `~/.config/zigame/turbo/`): what a run may do without asking,
  which projects it covers, and its time, money, token and turn limits (the money one counts under
  Claude Code only, the other CLIs report none). You write them; `safe` is
  built in: what runs without a card anyway, `run_lua`, and `remove_file` (a file nothing uses,
  which Undo brings back). A file with anything wrong in it is not read, and Turbo mode stays off.
- **Run logs**, one `<run-id>.jsonl` per run in the per-user state folder
  (`%LOCALAPPDATA%\zigame\turbo\`, else `$XDG_STATE_HOME/zigame/turbo/` or
  `~/.local/state/zigame/turbo/`): the policy and project, then one line per answer the policy
  gave (the tool, a short summary of its arguments with anything that looks like a key, token or
  password hidden, the answer and the rule), then the summary (how it ended, minutes, cost, tokens,
  turns, counts). `zigame turbo log` lists them; delete any you like.

Nothing in either leaves the computer. A run never reads Always allow or the skip switch; what you
always deny still wins. Whatever a policy says, a run never publishes, signs, pays for generation,
writes your permission, trust or Turbo files or what an agent CLI starts by itself, answers a trust
card or reaches the network from the game beyond this computer. No agent tool can turn Turbo mode on,
read a policy or read a log.

## Crash reports — opt-in, local, nothing from the project

**Off by default.** Turn them on in `/settings` → Privacy ("Write a crash report if
the editor crashes"); the switch lives in the editor's own `editor.json`, never in a project.

When on, a crash of the **editor** writes one plain-text file:

- **Where:** `%APPDATA%\zigame\crash-reports\crash-<UTC time>.txt` on Windows;
  `$XDG_CONFIG_HOME/zigame/crash-reports/` (else `~/.config/zigame/crash-reports/`) elsewhere.
  Open it, read it, send it to whoever you like — or delete it.
- **What it holds, and nothing else:** the engine version; the OS (name, version, CPU
  architecture); the time (UTC); the panic message — the engine's own text — or what the
  process died of ("Segmentation fault at address 0x10 (signal 11)"); and the engine's
  stack (its functions, source files and lines, or only their addresses: see below).
- **What it never holds:** anything from the project. Nothing from a scene, a script or an
  asset is ever handed to the report writer, and before a byte is written the open project's
  folder and your home folder are replaced by `<project>` and `~` wherever they appear, in
  either slash and any case — so even a message that named a file cannot say where your
  project lives.
- **Nothing is uploaded.** There is no code to send it.

The mechanism is `util/crash_report.zig`, called from the binary's panic handler and its
segfault handler (`src/main.zig`) before the default handler prints to the console and exits.
It allocates nothing and writes at most one report per crash. `crash_report_tests.zig` plants a
project path (`C:\Users\Alice\games\SecretBossRush`, in both slash directions and two cases) and
asserts it appears nowhere in the report, and that an off switch writes nothing.

**A crash that is not a panic.** The standard library catches a bad memory access in the safe
builds only (Debug, ReleaseSafe); before 2026-12-13 a ReleaseFast zigame that crashed on one was
gone without a word. A ReleaseFast `zigame` or `zigame-server` now starts with its own handler
(`util/fatal_signal.zig`): SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP and SIGABRT, or Windows'
unhandled exception filter. It says what happened and the stack on stderr, whatever the command
and with the switch off too; writes the report when the editor's switch is on; then puts back what
was there before and lets the process die of the same signal, with the same exit status and core
dump. The thread may have crashed inside the allocator or holding a lock, so the handler allocates
nothing, takes no lock and looks nothing up: each line of its stack is an address, "0x10693d0 in
zigame", which `addr2line` names, or `atos -o zigame 0x100914ee7` on a Mac (docs/PACKAGING.md →
"What a crash loses"). One in a library of
the system says the library's file name on Linux and "outside zigame" elsewhere; one in the
project's own native code says "the project's own code", never its name. Calls the frame pointers
do not lead to follow under "also on the stack": on a Mac that is who called the function that
crashed, where it has no stack frame of its own. `fatal_signal_tests.zig` crashes a forked child that
holds the print lock and reads both back (Linux; a Mac runs the same handler on a signal that kills
nobody, because it shows "quit unexpectedly" for a crash).

**A GPU error the editor survives** (docs/RENDERING.md → "GPU errors") is not a crash, but with
the switch on its message is written beside the reports too, as `gpu-error-<UTC time>.txt` (a lost
device as `gpu-device-lost-…`): the same header, the same scrubs, wgpu's own message where a report
has its stack, at most four per run. Off, nothing is written.

Limits, stated plainly: a stack overflow on Windows gets its line on stderr and no report, for
want of a stack to write it from. A panic inside wgpu-native (a Rust abort, exit code `0xc0000409` on
Windows) ends the process where no handler sees it: no report, and its message went to stderr,
which a launch from the file manager does not have. Code built without frame pointers (a graphics driver) hides its
callers; the report then lists the calls of zigame's own still on the stack, and says some of them
had returned. Packaged games and every other `zigame` command never write a report — only the
editor turns the switch on.

## What a recording holds

A `.replay` holds what was pressed, frame by frame, and what was typed into the game's own fields, a
password's letters too. The `.replay.perf.json` beside it (docs/TESTING.md →
"The last ten minutes") holds what those frames took, how long other programs had the processor in
them (never which programs), the names of the scripts, levels and assets behind the slow ones, and the
machine: the operating system, the processor, the graphics card and its driver. Both are plain files in
the project's folder. Nothing sends them: they go where you send them.

The second is about your computer and not about the game, so it stays on it. A packaged game never carries
it, and no checkpoint takes it, so a project you push does not have it. A new project's `.gitignore` says so; in
a project made before that, zigame tells the project's own repository (`.git/info/exclude`) and leaves your
`.gitignore` as it is.

## Checking this after a change

- **The engine sends nothing anywhere by default**, so a new network path must appear in the
  table above, with who starts it.
- `grep -rln "std.http\|std.Io.net\|std.net" src/` should find only `package/update.zig`
  (the client), `mcp/server.zig` (the loopback listener, also the editor's driver behind its
  token), `cli/drive_command.zig` (`zigame drive`, the driver's loopback client), `agent/probe_main.zig` (the
  developer-only `zig build agent-probe`, never installed, listening on `127.0.0.1:0`),
  `blender/bridge.zig` (the loopback CLIENT of zigame's own Blender add-on, with its token),
  `net/udp.zig`, `net/transport.zig` and `net/live.zig` (a multiplayer match's UDP socket,
  opened only by `zigame net host` / `join`), `util/listen_address.zig` (names the address such a
  socket takes, opens none), and test code on loopback alone — the
  `*_tests.zig` stand-ins (`blender/bridge_tests.zig`'s add-on, the MCP and HTTP-fetcher
  tests' servers and clients) and `editor/gate16/agent.zig` (the scripted model that POSTs to
  the editor's own MCP server).
- A new field in a crash report must not come from a project; `crash_report_tests.zig` is the
  test to extend.
