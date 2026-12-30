@AGENTS.md

# Claude Code

The architecture, rules and commands are in AGENTS.md (imported above, keep it on the first line).

## Where a change belongs

- **How the editor looks, and the chat widgets:** the design system,
  [dvui-ds](https://github.com/Lightning-Studio-Soft/dvui-ds), a separate repo pinned by URL and hash.
  After changing it, bump the hash here and check that the new one appears in `zig-pkg/`.
- **Engine systems:** `src/`. **Vendored ports:** `vendor/`.
- **Zig** is the build pinned in `.zigversion`, always through `tools/zig`. Before you touch a build
  script or a C binding, read the `/zig-toolchain` skill.

## Finding code

Use `tools/graph` before `sed`, `grep` or `cat`. A list says when it is complete, so don't check it
again with grep.

```
tools/graph show Session.advance Drawer f.zig:120   the source with its doc comment (--full)
tools/graph outline f.zig                           every declaration, about 60 lines
tools/graph show std.Io.Dir.openFile ds.tooltip     std, dvui, ds, sdl3, wgpu, box2d as pinned
tools/graph refs name --no-tests | callers Session.advance | calls <fn> | examples ds.tooltip
tools/graph def <name> | refs Type.field | cap set_theme | tests <file> | doc <path|word>
```

## Working efficiently

- Read in ranges. Never read a file over 1,000 lines whole.
- Send build and test logs to a file, then grep them: `"error:\|' failed\|Build Summary"`.
- While iterating, `tools/watch.sh start test:core <name>...` in the background, then `tools/watch.sh wait` after each save:
  results in seconds (`test:engine` for GPU tests). Or run `-Dtest-filter=<name>` (about 30 s). A filter with spaces
  goes in quotes, and one that is in no test's name fails the run. At the end run the tests near the change once
  more; the whole `test:all` runs before a release only.
- Run long commands in the background and wait for the notification.

## Checking visual work

- **The editor's layout** is measured: `zigame ui dump <project> --pane drawer --scale 1.75` and
  `zigame ui lint`. `tests/ui/lint-baseline.json` may only shrink.
- **A game's screens:** `zigame screen <p> layout <name> --size 800x600`.
- **Anything else visual:** render it and look at the picture (`zigame screenshot`, the headless render
  tests). Never judge it by reading the code.
