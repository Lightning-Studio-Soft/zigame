//! Lua 5.4 on `wasm32-wasi` (Phase 15, D28 step 1): the three ways the engine's
//! scripts leave a Lua call by `longjmp`, run as ordinary tests.
//!
//! Lua reports every error by `longjmp`ing back to the `setjmp` in
//! `luaD_rawrunprotected`. WebAssembly has no native stack switching, so on
//! `wasm32-wasi` that pair only works through the exception-handling proposal:
//! the web Lua is compiled with `+exception_handling` (build.zig ->
//! `webLua`), `setjmp` becomes a `try` and `longjmp` a `throw` of the C
//! longjmp tag. Anything else — a trap, an `abort`, an unreachable — is the
//! failure this file exists to catch.
//!
//! Natively these pass trivially (the WASI-only one skips); the claim is the
//! `wasm32-wasi` build of the same file, which `zig build web-test` runs under
//! Node's WASI (`tools/web/run_wasi.mjs`).

const std = @import("std");
const builtin = @import("builtin");
const zlua = @import("zlua");

const Lua = zlua.Lua;

test "an error() raised by a script is caught by protectedCall and leaves the message" {
    const lua = try Lua.init(std.testing.allocator);
    defer lua.deinit();
    lua.openBase();

    try lua.loadString("error('boom from a script')");
    try std.testing.expectError(error.LuaRuntime, lua.protectedCall(.{ .args = 0, .results = 0 }));
    const message = try lua.toString(-1);
    try std.testing.expect(std.mem.indexOf(u8, message, "boom from a script") != null);
}

test "pcall inside the script catches an error and the script carries on" {
    const lua = try Lua.init(std.testing.allocator);
    defer lua.deinit();
    lua.openBase();
    lua.openString();

    try lua.doString(
        \\local ok, err = pcall(function() error("inner") end)
        \\caught = (not ok) and string.find(tostring(err), "inner") ~= nil
        \\assert(caught)
        \\after = 42
    );
    _ = lua.getGlobal("after");
    try std.testing.expectEqual(@as(zlua.Integer, 42), try lua.toInteger(-1));
}

/// A Zig function the script calls; it raises a Lua error, which `longjmp`s
/// through this Zig frame back into the VM's protected call.
fn raiseFromZig(lua: *Lua) i32 {
    lua.raiseErrorStr("raised from zig %d", .{@as(c_int, 7)});
}

test "an error raised from a Zig function unwinds through the Zig frame to pcall" {
    const lua = try Lua.init(std.testing.allocator);
    defer lua.deinit();
    lua.openBase();
    lua.openString();
    lua.pushFunction(zlua.wrap(raiseFromZig));
    lua.setGlobal("raise_from_zig");

    try lua.doString(
        \\local ok, err = pcall(raise_from_zig)
        \\assert(not ok)
        \\message = tostring(err)
    );
    _ = lua.getGlobal("message");
    const message = try lua.toString(-1);
    try std.testing.expect(std.mem.indexOf(u8, message, "raised from zig 7") != null);
}

/// How many times the count hook fired before it gave up on the loop.
var hook_calls: u32 = 0;

/// The engine's instruction budget in miniature (`scripting/runtime.zig` ->
/// `instructionHook`): the VM calls this every N instructions and it raises.
fn budgetHook(lua: *Lua, event: zlua.Event, info: *zlua.DebugInfo) void {
    _ = event;
    _ = info;
    hook_calls += 1;
    if (hook_calls < 3) return;
    lua.raiseErrorStr("script exceeded its instruction budget", .{});
}

test "an error raised from a count hook stops a runaway loop and the state stays usable" {
    const lua = try Lua.init(std.testing.allocator);
    defer lua.deinit();
    lua.openBase();
    hook_calls = 0;
    lua.setHook(zlua.wrap(budgetHook), .{ .count = true }, 1000);

    try lua.loadString("while true do end");
    try std.testing.expectError(error.LuaRuntime, lua.protectedCall(.{ .args = 0, .results = 0 }));
    try std.testing.expect(std.mem.indexOf(u8, try lua.toString(-1), "instruction budget") != null);
    try std.testing.expectEqual(@as(u32, 3), hook_calls);

    // The same state runs the next chunk: the unwind left nothing half-done.
    lua.setHook(zlua.wrap(budgetHook), .{}, 0);
    lua.setTop(0);
    try lua.doString("value = 6 * 7");
    _ = lua.getGlobal("value");
    try std.testing.expectEqual(@as(zlua.Integer, 42), try lua.toInteger(-1));
}

test "a syntax error is reported, not raised" {
    const lua = try Lua.init(std.testing.allocator);
    defer lua.deinit();
    try std.testing.expectError(error.LuaSyntax, lua.loadString("this is not lua ("));
}

test "every standard library opens, and what WASI has not got fails as a Lua call, not a link error" {
    // A claim about the WASI stubs (`lua_wasi_support.c`): natively these
    // calls really make a temp file and really find a shell.
    if (builtin.os.tag != .wasi) return error.SkipZigTest;
    // The play-test runner opens every library (`harness/test_runner.zig`),
    // which is what pulls `io` and `os` into the web module at all.
    const lua = try Lua.init(std.testing.allocator);
    defer lua.deinit();
    lua.openLibs();

    try lua.doString(
        \\local file, message = io.tmpfile()
        \\assert(file == nil and message ~= nil, "io.tmpfile gives nil and a reason")
        \\assert(not pcall(os.tmpname), "os.tmpname raises")
        \\assert(os.execute() == false, "no shell")
        \\clock = os.clock()
        \\now = os.time()
    );
    _ = lua.getGlobal("clock");
    try std.testing.expect(try lua.toNumber(-1) >= 0);
}
