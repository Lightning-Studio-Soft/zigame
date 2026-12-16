//! **The Lua zigame links is patched** (`vendor/lua/PORTING.md`): Lua's count
//! hook, which keeps every script's instruction budget (`runtime.zig` ->
//! `instructionHook`), is kept inside Lua's instruction loop rather than in its
//! debug-hook path, so the budget costs a decrement per instruction instead of
//! a function call. It fires on exactly the instructions stock Lua 5.4.8's
//! hook fires on (`lua_patch_tests.zig` holds it to that).
//!
//! The patch also defines `zigame_lua_patch`. The runtime calls it once when
//! it starts, so a program that runs scripts cannot link against a Lua without
//! the patch: the build would fail rather than quietly run the slow hook.

const std = @import("std");

/// Defined by the patch, in `lvm.c`.
extern fn zigame_lua_patch() [*:0]const u8;

/// The patch's own name for itself and its version: `count-in-vmfetch 1`.
pub fn marker() [:0]const u8 {
    return std.mem.span(zigame_lua_patch());
}
