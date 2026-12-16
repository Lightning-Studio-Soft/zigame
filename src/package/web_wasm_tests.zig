//! `web.checkModule` where `usize` is 32 bits. The publish op reaches it inside the web build of
//! the engine (wasm32-wasi), so it must compile — and read a module — there too: `node
//! tools/web/page-tests.mjs` compiles this file for wasm32-wasi and runs it under Node's WASI.
//! Natively it runs with the rest of the package tests.
const std = @import("std");
const web = @import("web.zig");
const support = @import("web_test_support.zig");

test "checkModule reads a module's sections on a 32-bit target as on a 64-bit one" {
    const allocator = std.testing.allocator;
    const good = try support.goodModule(allocator);
    defer allocator.free(good);
    try std.testing.expectEqual(@as(?web.ModuleProblem, null), web.checkModule(good));

    var buffer: [32]support.Export = undefined;
    const lacking = try support.module(allocator, &.{}, support.abiExports(&buffer, "zigame_web_frame", false));
    defer allocator.free(lacking);
    try std.testing.expectEqualStrings("zigame_web_frame", web.checkModule(lacking).?.missing_export);

    // A vector length past what a 32-bit usize holds is damage, not a wrap-around.
    const huge = "\x00asm\x01\x00\x00\x00" ++ "\x07\x06" ++ "\xff\xff\xff\xff\xff\x01";
    try std.testing.expectEqual(web.ModuleProblem.not_wasm, web.checkModule(huge).?);
}
