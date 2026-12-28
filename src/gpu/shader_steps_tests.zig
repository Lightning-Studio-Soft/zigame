//! Which loops of a screen shader count their steps (`shader_steps.zig`), read as text. What a card makes of one that
//! never ends is in `screen_shader_render_tests.zig`.
const std = @import("std");
const shader_steps = @import("shader_steps.zig");
const wgsl = @import("wgsl.zig");

const testing = std.testing;

fn guardsIn(source: []const u8) !usize {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = try shader_steps.counted(arena.allocator(), source);
    try testing.expectEqual(wgsl.lineAt(source, source.len), wgsl.lineAt(text, text.len));
    return std.mem.count(u8, text, "break; }");
}

test "a loop that may never end counts its steps, in its own line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        "fn screen(in: Screen) -> vec3f {\n  var t = 0.0;\n  while (t < 9.0) { zigame_steps += 1u; if (zigame_steps > 16384u) { break; }\n    t += step_at(t);\n  }\n  return vec3f(t);\n}\n",
        try shader_steps.counted(arena.allocator(), "fn screen(in: Screen) -> vec3f {\n  var t = 0.0;\n  while (t < 9.0) {\n    t += step_at(t);\n  }\n  return vec3f(t);\n}\n"),
    );
    for ([_][]const u8{
        "loop { x += 1.0; }",
        "loop @diagnostic(off, derivative_uniformity) { x += 1.0; }",
        "for (;;) { x += 1.0; }",
        "for (var i = 0; i < 16; i--) { }",
        "for (var i = 0; i < 16; i += 0) { }",
        "for (var i = 0; i < 16; i++) { i = 0; }",
        "for (var i = 0; i < 16; i++) { i -= 1; }",
        "for (var i = 0; i < 16; i++) { i--; }",
        "for (var i = 1; i < 16; i++) { i >>= 1u; }",
        "for (var i = 0; i < 16; i++) { back(&i); }",
        "for (var i = 0; i < 16; i++) { x += own(i); }",
        "for (var i = 0; i < many; i++) { }",
        "for (var i = 0; i < 100000; i++) { }",
        "for (var i = 0; i < LARGE; i++) { }",
        // Always true: there is nothing below zero, and nothing above the last number.
        "for (var i = 10u; i >= 0u; i--) { }",
        "for (var i = NONE; i >= 0; i--) { }",
        "for (var i: Count = 10; i >= 0; i--) { }",
        "for (var i = 10u; i > 0u; i -= 3u) { }",
        "for (var i = 4294967290u; i <= 4294967295u; i++) { }",
        "for (var i = 2147483640; i <= 2147483647; i++) { }",
        "for (var i = 5u; i < 8u; i += 4294967295u) { }",
        // The step is lost in the rounding.
        "for (var i = 16777216.0; i < 16777300.0; i += 1.0) { }",
        "for (var i = 60000.0; i < 60001.0; i += 0.001) { }",
        // The name is another number here.
        "let FOUR = 4000000000u; for (var i = 0u; i < FOUR; i++) { }",
        "var<function> FOUR = 4000000000u; for (var i = 0u; i < FOUR; i++) { }",
        "for (var i = 0; i < 4; i++) { (i) = 0; }",
        "for (var i = 0; i < 4; i++) { let p = &(i); *p = 0; }",
    }) |loop| {
        const file = try std.mem.concat(arena.allocator(), u8, &.{ "alias Count = u32;\nconst NONE = 10u;\nconst FOUR = 4;\nconst LARGE = 90000;\nfn own(i: i32) -> f32 { return 1.0; }\nfn screen(in: Screen) -> vec3f { ", loop, " return in.color; }" });
        errdefer std.debug.print("{s}\n", .{loop});
        try testing.expectEqual(1, try guardsIn(file));
    }
    // Each is short, and together they are not.
    try testing.expectEqual(1, try guardsIn("fn f() { for (var i = 0; i < 60; i++) { for (var j = 0; j < 60; j++) { x += 1.0; } } }"));
    // The inner one sets the outer one back.
    try testing.expectEqual(1, try guardsIn("fn f() { for (var i = 0; i < 4; i++) { for (var j = 0; j < 4; j++) { i = 0; } } }"));
    // Another function's parameter has the constant's name.
    try testing.expectEqual(1, try guardsIn("const N = 4;\nfn f(N: i32) { for (var i = 0; i < N; i++) { } }"));
}

test "the steps of a loop that stays as it is written are added before it, where another may go on for ever" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        "fn f() {\n  while (t < 9.0) { zigame_steps += 1u; if (zigame_steps > 16384u) { break; } zigame_steps += 64u;\n    for (var i = 0; i < 64; i++) { t += at(i); }\n    t += 1.0; zigame_steps += 20u;\n    @diagnostic(off, derivative_uniformity) for (var y = 0; y < 4; y++) { for (var x = 0; x <= 3; x++) { } }\n  }\n}\n",
        try shader_steps.counted(arena.allocator(), "fn f() {\n  while (t < 9.0) {\n    for (var i = 0; i < 64; i++) { t += at(i); }\n    t += 1.0;\n    @diagnostic(off, derivative_uniformity) for (var y = 0; y < 4; y++) { for (var x = 0; x <= 3; x++) { } }\n  }\n}\n"),
    );
}

test "a loop over a few numbers stays as it is written" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "fn f() { for (var i = 0; i < 16; i++) { if (i == 3) { x += f32(i) + 1.0; } } }",
        "const N: i32 = 8;\nfn f() { for (var i: i32 = -N; i <= N; i += 2) { y.i = 3.0; } }",
        "fn f() { for (var i = 9u; i > 0u; i--) { x *= 0.5; } }",
        "fn f() { for (var i = 9; i >= 0; i--) { x *= 0.5; } }",
        "fn f() { for (var i = 9u; i > 0u; i -= 3u) { x *= 0.5; } }",
        "fn f() { for (var t = 0.0; t < 1.0; t += 0.1) { x += max((t), 0.5); } }",
        "fn f() { for (var y = -2; y <= 2; y++) { for (var x = -2; x <= 2; x++) { sum += textureSample(shader_texture1, shader_sampler, at); } } }",
        "// for (;;) { while (true) { } }\nfn f() { /* loop { } */ }",
    }) |file| {
        errdefer std.debug.print("{s}\n", .{file});
        try testing.expectEqualStrings(file, try shader_steps.counted(arena.allocator(), file));
    }
}

test "what is no shader is counted in no time, and never past its end" {
    const pieces = [_][]const u8{ "for (var i = 0; i < 4; i++) {", "loop", "while (", "for", "{", "}", "const N = 4;", "/*" };
    for (pieces) |piece| {
        const file = try testing.allocator.alloc(u8, 256 * 1024);
        defer testing.allocator.free(file);
        for (file, 0..) |*byte, index| byte.* = piece[index % piece.len];
        _ = try guardsInAny(file);
    }
}

fn guardsInAny(file: []const u8) !usize {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    return (try shader_steps.counted(arena.allocator(), file)).len;
}
