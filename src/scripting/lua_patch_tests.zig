//! zigame's Lua patch (`vendor/lua/PORTING.md`, `lua_patch.zig`): the Lua
//! linked in is the patched one, and its count hook fires on the same
//! instructions as stock Lua 5.4.8's. Also run as wasm32 by `zig build
//! web-test`, so the browser's Lua is held to the same count.

const std = @import("std");
const zlua = @import("zlua");
const lua_patch = @import("lua_patch.zig");

test "the Lua linked in is zigame's patched Lua" {
    try std.testing.expectEqualStrings("count-in-vmfetch 1", lua_patch.marker());
}

/// SHA-256 of what `lua_patch_exact.lua` returns under STOCK Lua 5.4.8 (the
/// script's header says how to take it again). Never re-pin it from the
/// patched Lua: the point is that the two agree.
const stock_lua_digest = "ba297868a1eff2ab7bb9a0d8a1c9fe7321564413e590a60aa1f6904a26eba2bc";

test "the patched Lua's count hook fires on the same instructions as stock Lua 5.4.8's" {
    const lua = try zlua.Lua.init(std.testing.allocator);
    defer lua.deinit();
    lua.openBase();
    lua.openCoroutine();
    lua.openDebug();
    lua.openMath();
    lua.openString();
    lua.openTable();
    try lua.loadBuffer(@embedFile("lua_patch_exact.lua"), "@lua_patch_exact.lua", .text);
    try lua.protectedCall(.{ .args = 0, .results = 1 });
    const record = try lua.toString(-1);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(record, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &hex, stock_lua_digest)) {
        // Enough to see where it went wrong: the head and the budget lines.
        std.debug.print("the hook record differs from stock Lua's; it begins:\n{s}\n...and ends:\n{s}\n", .{
            record[0..@min(record.len, 400)],
            record[record.len -| 600..],
        });
    }
    try std.testing.expectEqualStrings(stock_lua_digest, &hex);
    try std.testing.expect(std.mem.startsWith(u8, record, "2136 lines\n"));
}
