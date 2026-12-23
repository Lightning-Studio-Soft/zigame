# Lua: zigame's patch

Upstream: **Lua 5.4.8**, the tarball the `zlua` package pins as its lazy dependency `lua54`
(`zig-pkg/N-V-__8AAKEzFAAA695b9LXBhUSVK5MAV_VKSm1mEj3Acbze`). MIT. Lua is **not** vendored: it still
comes from zlua's dependency, unmodified on disk. This folder holds only the patch, the tool that
applies it, and the checks for a bump.

| File | What |
| --- | --- |
| `zigame.patch` | A unified diff of `src/ldebug.c`, `src/ldo.c` and `src/lvm.c` |
| `apply_patch.zig` | Applies it at build time: a host tool `build.zig` runs, with unit tests in `zig build test` and `test:tools` |
| `check.sh`, `check_hooks.c` | On a Lua bump: patched Lua against stock Lua, hook by hook |

## Why

The engine keeps every script's instruction budget with Lua's count hook (`src/scripting/runtime.zig`
→ `resetBudget`, `instructionHook`; docs/SCRIPTING.md → "What a script costs"). Stock Lua keeps the
count through `trap`: while any hook is set, every instruction leaves the interpreter's fast path,
calls `luaG_traceexec` and decrements the count there. A count hook that fires once every 10,000
instructions still costs a function call on every instruction, and every return takes the slow
path. In a method-call-heavy Lua loop (10,000 objects, 100 frames, `perf stat` on stock Lua built
with `-O2`) that was 3.65 G instructions against 2.01 G with no hook: +81 %. With the patch it is
2.13 G: +6 %. The engine's numbers are in docs/SCRIPTING.md.

The patch keeps the count in the instruction loop itself: one decrement and one rarely taken
branch per instruction. Only a line hook, a call or return hook, or a stack reallocation still turns
`trap` on.

## What changed

| File | Where | Change |
| --- | --- | --- |
| `lvm.c` | before `vmfetch` | New: `zigame_lua_patch()` (the link marker), `addhookcount`, and `counthook`, which does what `luaG_traceexec` did for `LUA_MASKCOUNT` (reset the count, honour a hook that yielded last time, call the hook, yield) |
| `lvm.c` | `vmfetch` | Decrements `L->hookcount` on every instruction; at zero calls `counthook` |
| `lvm.c` | `startfunc` | `trap = L->hookmask & ~LUA_MASKCOUNT`: a count hook alone no longer turns `trap` on |
| `lvm.c` | `OP_RETURN0`, `OP_RETURN1` | The slow path only for hooks other than the count hook |
| `lvm.c` | `OP_VARARGPREP` | `addhookcount(L, 1)`: stock Lua never counted this instruction (hooks start after it) |
| `ldebug.c` | `luaG_traceexec` | Returns at once unless a line hook is set; with one, reads the count `vmfetch` already took (`L->hookcount == 0`) instead of decrementing it again |
| `ldo.c` | `luaD_poscall` | `rethook` only for hooks other than the count hook: with a count hook alone it did nothing a script can see (it set `L->oldpc`, which only line hooks read) |

`hookcount` is per thread, as before, so each coroutine counts its own instructions. With no count
hook set it still goes down on every instruction, and `counthook` returns at once when it reaches
zero; `lua_sethook` resets it whenever a count hook is set.

## What stays exactly the same

**The count hook fires on the same instructions as stock Lua's.** Every executed instruction is
counted once, except `OP_VARARGPREP`, which stock Lua never counted. A hook that yields keeps the
count where stock Lua kept it. With a line hook set too, both hooks run through `luaG_traceexec` in
stock order. Three checks hold it there:

- `src/scripting/lua_patch_tests.zig` runs `lua_patch_exact.lua`. The script records the line of
  every count-hook firing at intervals 1, 2, 3, 7, 50 and 10,000, over loops, varargs, metamethods,
  `pcall`, C calling Lua, coroutines with their own hooks, tail calls, `goto` and to-be-closed
  variables. It also records hook errors caught by `pcall`, and the engine's budget pattern inside
  coroutines. The test pins the SHA-256 of that record, taken from **stock** Lua 5.4.8. It runs in
  `zig build test` and as wasm32 in `zig build web-test`.
- `fast_bindings_tests.zig` → "the budget still counts every instruction, exactly" (one call is
  210 instructions; the call over budget stops at instruction 1,001 of 1,000), the sandbox tests,
  and every pinned digest and replay, all unchanged.
- `check.sh` also runs `check_hooks.c`, which drives hooks the engine never sets: a C count hook
  that yields, alone, with a line hook, and with call and return hooks. Its output is
  byte-identical to stock Lua's (684 lines).

**What is not the same:** a count hook that installs a line hook gets that line hook on the same
instruction; stock Lua starts it at the next one. Only a debugger could notice. Scripts have no
`debug` library. The engine's own line, call and return hooks (`src/scripting/line_finder.zig`) are
set between a script's calls, never from inside a count hook. A count hook does take them off a
coroutine that a script made while it was watched (`runtime.zig`, `instructionHook`): stock Lua
would call the line hook once more on that instruction, and there it does nothing.

## How the build carries it

`build.zig` → "zigame's Lua patch":

- `luaPatched` builds `apply_patch.zig` for the host and runs it on the upstream tarball. Its
  output, the three patched files, is target-independent, so it is made once for every target.
- `swapLuaSources` takes `ldebug.c`, `ldo.c` and `lvm.c` out of a Lua module's C source list and
  compiles the patched copies with the same flags. It is used for zlua's native library, the macOS
  cross-check's, and the browser's Lua (`webLua`).
- The build stops with a pointer to this file if:
  - any hunk's lines are not found exactly once (line numbers are not trusted, the text is);
  - the patch changes a file the build does not swap;
  - zlua stops compiling one of the three files.
- The engine calls `zigame_lua_patch()` when a script runtime starts (`src/scripting/lua_patch.zig`).
  A program that runs scripts cannot link against an unpatched Lua, on any target, and
  `lua_patch_tests.zig` checks the marker string, `count-in-vmfetch 1`.

## On a Lua bump

A zlua bump that moves `lua54` to a new tarball, or a new Lua release:

1. Build. If a hunk no longer applies, `lua-patch` names the file and hunk number; redo that hunk:
   - copy the new `src/` to `a/src` and `b/src`;
   - make the edits in the table above in `b/src`;
   - run `diff -ru a b`, keep the five comment lines at the top of `zigame.patch`, and replace the
     rest.
   The parser ignores the timestamps after a tab in `---`/`+++` lines.
2. Run `vendor/lua/check.sh <new lua root>`. Both outputs must be the same as stock's. It prints
   stock Lua's digest of `lua_patch_exact.lua`. If that differs from the one pinned in
   `lua_patch_tests.zig`, the new Lua itself counts differently: every instruction budget and
   pinned digest may move. Review that as its own change before re-pinning.
3. If the patch's behaviour changes, bump the marker (`count-in-vmfetch 2`) in `lvm.c` and in
   `lua_patch_tests.zig`.
4. Run `zig build test`, `web-test`, `test:all -Dtest-filter=budget`, and `perf-check`
   (docs/TESTING.md).

Lua 5.5 (zlua's default `lang`) has a different interpreter loop; this patch is for 5.4 only.
