![zigame](docs/media/icon.png)

# zigame

**Describe a game. Your coding agent builds it in a real engine, and you play it as it grows.**

[![zigame licence: free for games](https://img.shields.io/badge/licence-free%20for%20games-blue)](LICENSE)
[![Latest release](https://img.shields.io/github/v/release/Lightning-Studio-Soft/zigame)](https://github.com/Lightning-Studio-Soft/zigame/releases/latest)
![Windows, Linux, macOS](https://img.shields.io/badge/platforms-Windows%20%7C%20Linux%20%7C%20macOS-555)
![Written in Zig](https://img.shields.io/badge/written%20in-Zig-f7a41d)

[Download](https://github.com/Lightning-Studio-Soft/zigame/releases/latest) ·
[Quick start](#quick-start) · [Examples](#example-games) · [Roadmap](#roadmap) ·
[Docs](#documentation)

[![Lamplighter, a small 3D game made through the zigame editor: agents working on copies of the game, then the finished valley at night and at sunrise](docs/media/zigame-loop.webp)](docs/media/zigame-showcase.mp4)

*Lamplighter, made by talking to Claude Code in zigame: a bit over two hours and about $90 of
agent time. [Watch the film](docs/media/zigame-showcase.mp4) (90 seconds, sped up and cut; with sound).*

![The zigame editor: the chat with Claude Code on the left; on the right a valley at night, gold with the light of nine stone lanterns around a dark blue pond](docs/media/editor.webp)

*Lamplighter's last turn: asked for a pond that looks like water and catches the gold, Claude Code
(left) says what it changed and tested. On the right, the game as the ninth lantern is lit.*

zigame is a game engine and editor written in Zig. One pane is a chat with your own Claude Code
or Codex; the other is your game, running live. The project is plain files (JSON scenes, Lua
scripts, assets) that you can read, diff and keep in git.

## Why zigame

- **A first look in minutes.** "A top-down game where I'm a fox collecting mushrooms in a
  forest" was playable in 4 min 8 s, for $1.57 of agent use.
- **Whole games, not demos.** *Sunset Isles*, three levels with menus, credits and an ending,
  took one agent turn: 2 h 10 min and $46, with a second Claude answering for the person.
- **The agent checks its own work.** Everything is one function behind a click, a CLI command
  and an MCP tool, so the agent plays the game, reads screenshots, runs play tests and saves a
  checkpoint you can undo.
- **Deterministic.** A fixed 1/60 s step makes a replay a bug report; the browser build matched
  native on all 601 frames of a test replay ([how](docs/TESTING.md#determinism--what-is-guaranteed-and-what-is-not)).
- **Multiplayer built in.** Lockstep, rollback and state sync; a dedicated server held 16 bots
  for 30 minutes with no desync, on 11 % of one core ([the soak](docs/NETWORKING.md#a-dedicated-server)).
- **One program.** Editor, command line and game launcher in one binary; `zigame build` makes a
  folder, one file, a Mac app, a `.deb` or a web build.

![Sunset Isles: floating islands above pink clouds at sunset](docs/media/sunset_isles.jpg)

*Sunset Isles, the three-level game made in one agent turn.*

## Get it

| Platform | Download | Then |
| --- | --- | --- |
| macOS, Apple silicon | [`zigame-macos-aarch64.dmg`](https://github.com/Lightning-Studio-Soft/zigame/releases/latest/download/zigame-macos-aarch64.dmg) | Drag **zigame** onto **Applications**. |
| Windows x86-64 | [`zigame-windows-x86_64.zip`](https://github.com/Lightning-Studio-Soft/zigame/releases/latest/download/zigame-windows-x86_64.zip) | Extract All, run `zigame\zigame.exe`, then **More info → Run anyway** ([each step](#on-windows)). |
| Linux x86-64 | [`zigame-linux-x86_64.AppImage`](https://github.com/Lightning-Studio-Soft/zigame/releases/latest/download/zigame-linux-x86_64.AppImage) or [`.tar.gz`](https://github.com/Lightning-Studio-Soft/zigame/releases/latest/download/zigame-linux-x86_64.tar.gz) | `chmod +x` and run ([Linux](#on-linux)). |

The chat needs a coding agent: the AI that builds what you ask for, a program of another company, on
an account you have there. If one is on your computer, zigame uses it. If none is, the chat asks which
account you have, says what it costs, and installs the agent and signs in for you, all inside zigame.
Codex works with a ChatGPT account, a free one too; Claude Code needs a paid Claude plan or an
Anthropic API key. Google's two are offered too, but untested: no turn has run on a real Google account
yet. Antigravity CLI works with a personal one, a free one too. Gemini CLI needs a paid Gemini API key
or a company's licence: Google closed it to personal accounts in June 2026. Without an agent you can
still play and change the example games.
zigame sends nothing over the network unless you ask ([privacy](docs/PRIVACY.md)). More:
[installing zigame](docs/PACKAGING.md#the-editors-downloads),
[removing it](docs/PACKAGING.md#removing-zigame).

### On Windows

The Windows download is not signed, so Windows stops it the first time:

1. If your browser says the zip "isn't commonly downloaded", choose **Keep** in its list of downloads.
2. Right-click the zip and choose **Extract All**. (Opened from inside the zip, zigame is a copy that
   Windows throws away again.)
3. Open the new folder, then `zigame`, and double-click `zigame.exe`. Windows says **"Windows protected
   your PC"**: press **More info**, then **Run anyway**. It asks this once.

If there is no **Run anyway**, **Smart App Control** is on, as on some PCs with Windows 11. It refuses
unsigned programs it does not know, and lets nobody make an exception for one. zigame runs there only with
it off (Windows Security → App & browser control → Smart App Control settings), which is a choice for the
whole computer.

### On Linux

The downloads run on any x86-64 distribution with glibc 2.35 or newer (Ubuntu 22.04, Linux Mint 21,
Debian 12, Fedora 36 and later), a Vulkan graphics driver, and Wayland or X11. A desktop install has all of it;
on a minimal one, install these first. Each list was tried in a fresh container of that system,
drawing with Mesa's software Vulkan:

```bash
sudo apt install libvulkan1 mesa-vulkan-drivers libwayland-client0 libxkbcommon0 libx11-6 \
  libxcursor1 libxrandr2 libxi6 libasound2t64 libpulse0          # Ubuntu 24.04 (Debian 12: libasound2)
sudo dnf install vulkan-loader mesa-vulkan-drivers libwayland-client libxkbcommon libX11 \
  libXcursor libXrandr libXi alsa-lib pulseaudio-libs            # Fedora
sudo pacman -S vulkan-icd-loader vulkan-radeon wayland libxkbcommon libx11 libxcursor \
  libxrandr libxi alsa-lib libpulse                              # Arch: vulkan-intel or nvidia-utils for those GPUs
```

Then either the AppImage or the tarball:

```bash
chmod +x zigame-linux-x86_64.AppImage && ./zigame-linux-x86_64.AppImage
tar -xzf zigame-linux-x86_64.tar.gz && ./zigame/zigame    # if your system can't run AppImages
```

**NixOS** runs the AppImage through `appimage-run`: `nix run nixpkgs#appimage-run --
./zigame-linux-x86_64.AppImage`, or directly once `programs.appimage = { enable = true; binfmt =
true; };` is in your configuration. The makers' own installers, which the chat offers, bring programs
that don't start on NixOS: take the agent from nixpkgs instead (`nixpkgs#claude-code`,
`nixpkgs#codex`), and zigame finds it. To build from source there, `nix develop` gives a shell with
everything the build needs.

### From source

`tools/zig_bump.sh` fetches the exact Zig build zigame pins. On Linux the build needs nothing
but `git`, `curl` and `xz`:

```bash
git clone https://github.com/Lightning-Studio-Soft/zigame && cd zigame
tools/zig_bump.sh
tools/zig build -Doptimize=ReleaseFast --prefix zig-out-release
zig-out-release/bin/zigame
```

## Quick start

```bash
zigame new my-game --template platformer   # a project folder, with git
zigame editor my-game                      # chat + live game
zigame run my-game                         # the game on its own
zigame build my-game                       # dist/<Name>/, a folder ready to share
```

A terminal agent works too: run `zigame mcp my-game`, then `claude` in the project folder.
Every command: [docs/COMMANDS.md](docs/COMMANDS.md).

## Example games

Six small finished games ship inside zigame; `zigame new my-copy --example <name>` opens a copy.

| ![Afterimage being played](docs/media/afterimage.gif) | ![Swarmfall being played](docs/media/swarmfall.gif) | ![Knockabout being played](docs/media/knockabout.gif) |
| --- | --- | --- |
| **`afterimage`**: a two-player fighter; each move is a line in a file. | **`swarmfall`**: hold the wall against thousands, up to four players. | **`knockabout`**: wobbly workers load a truck, up to four players. |

Also inside: **`seedworld`**, a planet grown from a seed that you walk, dig and build on;
**`mushroom_forest`**, a fox picking mushrooms past wolves; **`sky_climb`**, a climb to a summit
flag.

New games start from five templates, from `empty` to `platformer_game`, a small game's
skeleton with menus and three levels ([templates](docs/TEMPLATES.md)).

## Roadmap

Plans, not promises.

**Your game keeps working**
- **Each project stays on its own engine version** until you upgrade it.
- **Upgrades are tried on a copy first**: the old and the new version play your game side by side, and one
  undo goes back.

**The engine, next**
- **Characters:** several animations at once on one character, and hands and feet that fit what they
  touch.
- **Large landscapes** from real height maps.
- **Faster crowded scenes:** what is hidden is never drawn, and upscaling for 4K.
- **Light that bounces** from one surface to the next.

**For action, RPG and online games**
- **Bodies:** ragdolls, hits that push a character, better cloth.
- **Ready-made systems:** climbing, skills and abilities, pathfinding, inventory, dialogue, each made to
  work over the network.
- **Effects:** larger particle systems you build from layers.
- **Big interfaces:** hotbars, bags, maps, chat and party frames, with tools that help an agent build and check them.

**Online games of any size**
- **Any number of players:** a match takes up to 16 today. The limit goes away, first on one server, then
  with one world spread over several.
- **Game servers** that remember their world, start and stop with demand, and run on your own machines.
- **Accounts, and guest accounts:** play at once, sign up later, lose nothing. Friends, parties, lobbies and
  matchmaking on top.
- **Our own messages:** one protocol over WebSocket for chat, trades, lobbies and anything a game makes up,
  the same on PC, in the browser and on the server.

**Where games run**
- **Steam** features, **phones**, and **VR**.

**New example games**
- **Round Robin**: a 16-player party game you join from a link in the browser.
- **Slipstream**: an arcade racer on tracks made from a seed; race a friend's ghost from a link.
- **Hexbound**: a co-op tabletop RPG in an online room you pick up again next week.
- **Undercroft**: a 2D roguelike for four on one couch, a new dungeon every run.

## Status

1.0. The editor runs on Windows, Linux and macOS (Apple silicon); games also run in browsers
with WebGPU ([docs/WEB.md](docs/WEB.md)). There is no phone app, and the browser build's touch
controls are not yet tried on a real phone.

## Documentation

- **Start here:** [what zigame can do](docs/FEATURES.md) · [the editor](docs/EDITOR.md) ·
  [commands](docs/COMMANDS.md) · [templates](docs/TEMPLATES.md) ·
  [what makes a finished game](docs/GAME_QUALITY.md)
- **Making games:** [project format](docs/PROJECT_FORMAT.md) · [scripting](docs/SCRIPTING.md) ·
  [rendering](docs/RENDERING.md) · [physics](docs/PHYSICS.md) · [audio](docs/AUDIO.md) ·
  [screens](docs/UI.md) · [assets](docs/ASSETS.md) · [networking](docs/NETWORKING.md) ·
  [testing](docs/TESTING.md)
- **Shipping:** [packaging](docs/PACKAGING.md) · [web](docs/WEB.md) · [privacy](docs/PRIVACY.md) ·
  [changelog](CHANGELOG.md)
- **Working on zigame:** [contributing](CONTRIBUTING.md) · [architecture](docs/ARCHITECTURE.md) ·
  the design system, [dvui-ds](https://github.com/Lightning-Studio-Soft/dvui-ds)

## Licence

zigame License 1.0 ([LICENSE](LICENSE)), Copyright (c) 2026 Lightning Studio LLC. In short:

- **Free for games made with zigame,** also when you sell them. Your games are yours.
- **You may read and change the code** and pass zigame on, free of charge and under the same licence.
- **Not for other engines:** using zigame's code in another engine, in a tool or plug-in for one, or
  in a game built with one needs our written permission. So does selling zigame itself.

Versions published under the MIT licence stay under it. zigame is built on wgpu-native, SDL3, dvui,
Lua, Jolt, Box2D, miniaudio and more, which keep their own licences
([THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)). Every game `zigame build` packages carries both
files.
