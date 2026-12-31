---
name: zig-toolchain
description: Fetch, pin and bump the Zig master build this repo requires (.zigversion), refresh dependency hashes after a bump, and record std-lib migrations. Use whenever a build fails with a version/hash error, when asked to "update zig", or before any work on a machine where `zig version` differs from .zigversion.
---

# Zig toolchain: pinned master

This repo tracks **Zig master**, pinned to the exact
build in `.zigversion`. Never build with a different version; never edit `.zigversion`
without also doing the hash refresh below.

## 1. Use the pinned build

```bash
cat .zigversion                     # e.g. 0.17.0-dev.1963+e00c6c439
zig version                         # must match; if not, do NOT use PATH zig
```

`tools/zig_bump.sh` with no argument installs it. By hand, download it from the JSON index:

```bash
# resolve the tarball for the pinned version (master entry if it is current, else builds/)
VER=$(cat .zigversion)
curl -sL "https://ziglang.org/builds/zig-x86_64-windows-${VER}.zip" -o zig.zip     # Windows
curl -sL "https://ziglang.org/builds/zig-x86_64-linux-${VER}.tar.xz" -o zig.tar.xz # Linux
# Windows: extract with the built-in bsdtar, NOT Git Bash's GNU tar (it can't read zip):
/c/Windows/System32/tar.exe -xf zig.zip -C <folder>
```

Old masters disappear from `ziglang.org/builds` after a while. `tools/zig_bump.sh` then takes the
archive named in `tools/zig_sums.txt` from this repository's release `zig-<version>` (a pre-release, so
it is never "latest"), or from a community mirror.

## 2. Bump the pin

1. Read the current master version from `https://ziglang.org/download/index.json`
   (`.master.version`) and download it as above.
2. Write it to `.zigversion`, and the SHA-256 of its Linux, Windows and macOS archives to
   `tools/zig_sums.txt`: CI and `tools/zig_bump.sh` take them from any mirror by that. Update
   `minimum_zig_version` in every `build.zig.zon` in the tree only if it names a specific dev build.
   dvui-ds keeps the same version and sums in its own `.zigversion` and `.github/zig_sums.txt`.
3. **Refresh dependency hashes.** A Zig bump changes package hashes. Run the build; on
   `error: hash mismatch: manifest declares X but the fetched package has Y`, write Y into
   the named `build.zig.zon`, rerun, repeat until clean. Loop that does it (Git Bash):

```bash
ZIG=tools/zig
for i in $(seq 1 20); do
  out=$("$ZIG" build test 2>&1) && { echo OK; break; }
  line=$(echo "$out" | grep 'hash mismatch' | head -1) || { echo "$out"; break; }
  file=$(echo "$line" | sed -E 's/^([^:]+):[0-9]+:[0-9]+: error.*/\1/' | tr '\\' '/')
  old=$(echo "$line" | grep -oE 'manifest declares [^ ]+' | awk '{print $3}')
  new=$(echo "$line" | grep -oE 'fetched package has [^ ]+' | awk '{print $4}')
  [ -n "$new" ] || { echo "$out"; break; }
  sed -i "s|$old|$new|" "$file" && echo "refreshed $file"
done
```

   Path deps (submodules) are edited in place — commit them in their own repo.
4. Fix std-lib drift. Compile errors after a bump are almost always renamed std APIs; fix
   them, then **append a line to the Migrations list below** so the next bump is faster.
   `tools/test_runner/runner.zig` is Zig's `lib/compiler/test_runner.zig` plus shards: diff the
   old pin's upstream file against the new one's and carry the change over.
5. Run the full matrix: root `zig build test`, `zig build test:all` where GPU deps exist,
   `cd vendor/dvui-ds && zig build test && zig build screenshots`, `zig fmt --check`.
6. Update the version string in `CLAUDE.md`/`AGENTS.md`/`docs/ARCHITECTURE.md` if they quote one. Report which
   files changed.

## 3. zigame-zig: the pinned Zig with our fixes

[zigame-zig](https://github.com/Lightning-Studio-Soft/zigame-zig), branch `zigame`, is the pinned Zig with
fixes of ours, each with a test; it is never sent upstream. `tools/zig` runs it for two kinds of
development build, when it is installed, and stock Zig for all else:

| Build | Why stock Zig is not enough |
|---|---|
| Debug for x86_64 Windows, on Windows or from Linux | its COFF linker cannot link our tree: no unwind tables (SEH `longjmp` and stack traces break), no debug info. So stock Zig uses LLVM |
| `-fincremental` (`tools/watch.sh`) | after a struct changes its size or alignment it keeps old constants and old field offsets, and the program reads the wrong bytes |

- **Install:** `tools/zig_bump.sh own`. `tools/zigame_zig.txt` pins its version and the SHA-256 of its
  archives; `tools/zig_bump.sh own <archive>` takes one from the disk, held to the same checksum.
  Without it both builds work with stock Zig, and `tools/zig` says in one line what that costs.
- **Never in what players get:** `tools/zig` gives it no build with a release mode and not `web`, and `build.zig` refuses both with it.
  But a Debug zigame that it built packages itself, and compiles a game's native code with zigame-zig (that version exactly):
  package a game with a released zigame.
- **Its version** is the pinned one and `.zigame.<number of commits>.<commit>`, which is part of every cache key: it
  shares no cached build with stock Zig, so both work in one tree. `ZIGAME_OWN_ZIG=0` turns it off,
  `ZIG_PINNED=<path>` names one by hand. `tools/zig.cmd` (cmd, PowerShell) always runs stock Zig.
- **A new one:** commit in its tree and run `zigame/build.sh linux` and `windows` there. Each packs its archive and
  prints the SHA-256: write the version and both sums to `tools/zigame_zig.txt`. After a
  bump of the pin its commits are rebased first; until then a list made for the old pin counts for nothing.
- Its Windows `.exe`s carry DWARF, not a `.pdb`: `std.debug`'s traces read it, a debugger that reads only
  PDBs sees no symbols. They are about 1.5 times LLVM's: debug info inside, and code about a fifth larger.
- **macOS and other arm64:** LLVM stays. On this pin Zig's own arm64 backend cannot compile
  `@Vector(4, f32)`, which all our maths is made of.
