# Contributing to zigame

Bug reports, fixes and improvements are welcome. For anything bigger than a fix, open an issue
first, so nobody builds something that can't be merged. Questions go to
[Discussions](https://github.com/Lightning-Studio-Soft/zigame/discussions), and a security problem is
[reported privately](.github/SECURITY.md). Everyone here follows the
[code of conduct](.github/CODE_OF_CONDUCT.md).

## Report a bug

Open an [issue](https://github.com/Lightning-Studio-Soft/zigame/issues) with:

- your system, graphics card and zigame version (`zigame --version`);
- what you did, what happened and what you expected;
- for a bug in a running game, a **replay**: `Ctrl+Shift+R` records one, and it plays back step for
  step on our side ([replays](docs/TESTING.md#replays--the-bug-report-format)).

Look through a replay, log or project before you attach it: it can hold file paths from your
machine.

## Build it

zigame is written in Zig and needs one exact Zig build, named in `.zigversion`. `tools/zig` always
runs that one, so use it instead of the `zig` on your `PATH`.

```bash
git clone https://github.com/Lightning-Studio-Soft/zigame && cd zigame
tools/zig_bump.sh                                                # installs the pinned Zig
tools/zig build                                                  # a Debug build, for tests
tools/zig build -Doptimize=ReleaseFast --prefix zig-out-release  # the one to play or measure
zig-out-release/bin/zigame
```

A Debug build for Windows compiles several times faster with our patched build of that Zig:
`tools/zig_bump.sh own` installs it beside the other, and `tools/zig` uses it for that build alone. If you
work in several worktrees, run `tools/warm.sh` once: new ones then start with the C libraries compiled.

On Linux, `nix develop` gives you a shell with everything else it needs. A Debug editor is 6 to 8
times slower, so judge speed only on the ReleaseFast build.

## Test it

```bash
tools/zig build test                          # the core tests: no graphics card needed
tools/zig build test:all -Dtest-filter=name   # only the tests whose name has that word
tools/zig build test:all                      # everything; needs a graphics card or a software one
tools/zig fmt --check build.zig src/ game/ tools/
tools/verify.sh                               # all of it, as we run it before a release
```

- **A fix comes with a test that fails without it.**
- **A change to how something looks** comes with a before and after picture
  (`zigame screenshot <project>`).
- **Tests never touch your machine:** no network, no sound device, no files outside the test's own
  folder.

[docs/TESTING.md](docs/TESTING.md) has the rest.

## Find your way around

| Where | What |
| --- | --- |
| `src/` | the engine and the editor; `core.zig` has no C dependencies, `engine.zig` is the public API |
| `src/ops/` | what zigame can do: each capability is one function behind a click, a command and an MCP tool |
| `src/editor/` | the editor's panes |
| `src/templates/` | the templates and example games |
| `tests/` | recorded pictures, fuzz inputs and the UI lint baseline |
| `docs/` | one page per subsystem |

Start with [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md). `tools/graph` finds code faster than a text
search: `tools/graph show Session.advance`, `tools/graph callers Session.advance`. The design
system is its own repo, [dvui-ds](https://github.com/Lightning-Studio-Soft/dvui-ds). If you work
with a coding agent, it reads [AGENTS.md](AGENTS.md) by itself.

## Rules that matter most

1. **The same input gives the same game, on every machine.** Replays and multiplayer depend on it. A
   field that only changes what is drawn is marked `.presentation = true`.
2. **A new capability goes through `src/ops/`**, so a person, the command line and an agent all get it,
   and has its row in `src/project/features.zig`, so a person who asks hears of it.
3. **A project is plain files.** Nothing a game needs lives only in the editor.
4. **Nothing goes to the network by itself**, and a project's own code runs only after the person
   trusts the project ([privacy](docs/PRIVACY.md)).
5. **A file from someone else may be hostile.** Check sizes and paths before using them.
6. **The docs change with the code**, in the same pull request.

## Send a pull request

- Branch from `main`, and group related changes: one pull request per area (CI and tests, the
  editor's UI, one subsystem).
- A pull request is merged as one commit and its title is that commit's, so name it like the ones
  already here: `fix(physics): …`, `feat(editor): …`, `docs: …`.
- Fill in the template briefly: the problem, the fix, how you tested it and how to try it. It becomes
  the merged commit's message, so keep it to about 100 words for a small change and 250 at most, and
  leave out how you found the problem and what the diff already shows.
- CI answers in a few minutes, on Linux, with what your change asks for: the tests nearest it, zigame's
  build with the templates' play tests, and the compile for Windows and macOS; for a docs change, the
  docs checks ([docs/TESTING.md → "CI"](docs/TESTING.md#ci)). Everything runs every night, on Linux,
  Windows and a Mac: a change that fails there is fixed or taken back first thing. There is no
  need to run the whole `test:all` for a pull request; we run it before a release.
- **A change to what a person sees shows it**: screenshots, before and after, taken from a scratch
  home with the example projects (`zigame screenshot`, or the pictures the UI tests write). Look at
  each one and blur or crop anything personal: a name, email, account, home folder, machine name, a
  project of your own, a token.
- AI-written code is fine. You answer for it, so read it and run it first.

Your work stays yours. By contributing, you agree that Lightning Studio LLC may use, change and publish
it as part of zigame, under the [zigame License](LICENSE) or another licence.
