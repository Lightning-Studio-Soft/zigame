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

## 3. Zig's own backend on Windows (zigame-zig)

Stock Zig compiles Windows Debug builds with LLVM: its own x86_64 backend is faster, but its COFF
linker cannot link our tree (no unwind tables, so SEH `longjmp` and stack traces break; no debug
info). [zigame-zig](https://github.com/Lightning-Studio-Soft/zigame-zig), branch `zigame`, is the
pinned Zig with those fixes, each with a test; it is never sent upstream.

- Build it on Linux with `zigame/build-windows.sh <out>` in its tree (its README). Pass
  `-Dversion-string=<.zigversion>` to any `zig build` there.
- Use it by path, with caches of its own: it reports the pinned version, so it would share cached
  builds with stock Zig.

  ```bash
  ZIG_PINNED=<out>/zig.exe ZIG_GLOBAL_CACHE_DIR=<dir> ZIG_LOCAL_CACHE_DIR=<dir> \
    tools/zig build test:all -Dzig-backend=self
  ```
- `-Dzig-backend=self` compiles zigame, the game template and the test binaries with it in a Windows
  Debug build; `llvm` is the default. Its `.exe`s carry DWARF, not a `.pdb`: `std.debug`'s traces
  read it, a debugger that reads only PDBs sees no symbols.
- Use its own `lib/` with its `zig.exe` (one fix is in `std`).
- Its binaries are about 1.5 times LLVM's (the test binary is about 250 MB against 165 MB): they
  carry their debug info, which LLVM's keep in a `.pdb` beside them, and their code is about a
  fifth larger.
