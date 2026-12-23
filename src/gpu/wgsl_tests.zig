//! What `wgsl.zig` finds in a shader's text, and what a change of names leaves
//! alone.
const std = @import("std");
const wgsl = @import("wgsl.zig");
const custom_module = @import("custom_module.zig");

const testing = std.testing;

/// `<line> <kind> <name>` of each thing `text` declares.
fn declared(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var each: wgsl.Declarations = .{ .tokens = .{ .text = text } };
    while (each.next()) |one| try out.appendSlice(arena, try std.fmt.allocPrint(arena, "{d} {t} {s}\n", .{ wgsl.lineAt(text, one.at), one.kind, one.name }));
    return out.items;
}

fn renamed(arena: std.mem.Allocator, text: []const u8, renames: []const wgsl.Rename) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try wgsl.writeRenamed(&out.writer, text, renames);
    return out.written();
}

test "wgsl: what a text declares at module scope is found, with its line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text =
        \\// fn commented() {}
        \\/* fn out() {} /* fn nested() {} */ fn still_out() {} */
        \\const half: f32 = 0.5;
        \\@group(0) @binding(8) var<storage, read> lamps: array<Lamp, 4>;
        \\var<private> seen: bool; var plain: f32;
        \\@id(3) override FAST: bool = true;
        \\alias Color = vec4<f32>;
        \\struct Lamp {
        \\    @size(16) at: vec3<f32>,
        \\    power: f32,
        \\};
        \\@fragment
        \\fn fs_own(@location(0) at: vec2<f32>) -> @location(0) vec4<f32> { return vec4<f32>(at, 0.0, 1.0); }
        \\fn glow(lamp: Lamp) -> f32 {
        \\    const inner = 1.0;
        \\    var seen_here = lamp.power;
        \\    if (seen_here > 2.) { const deeper = 1.0; }
        \\    return inner * seen_here * 1.0e-3;
        \\}
        \\fn éclat() {}
    ;
    try testing.expectEqualStrings(
        \\3 constant half
        \\4 variable lamps
        \\5 variable seen
        \\5 variable plain
        \\6 override FAST
        \\7 alias Color
        \\8 structure Lamp
        \\13 entry_point fs_own
        \\14 function glow
        \\20 function éclat
        \\
    , try declared(arena_state.allocator(), text));
}

test "wgsl: a text that is no shader gives what it can, and ends" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const broken = [_][]const u8{
        "",     "fn",       "fn {",         "fn f",            "fn f(",    "fn f() {",      "struct A {", "struct A { b:", "const",
        "var<", "var<a, b", "/*",           "/* /* */",        "//",       "@",             "@vertex",    "}}})",          "1e",
        ".",    "1.",       "\xff\xfe\x00", "const a = 1; */", "((((((((", "fn f() { /* }", "alias",      "\"fn g() {}",
    };
    for (broken) |text| {
        _ = try declared(arena, text);
        // Nothing to change is nothing changed.
        try testing.expectEqualStrings(text, try renamed(arena, text, &.{.{ .from = "absent", .to = "other" }}));
    }
    try testing.expectEqualStrings("1 function f\n", try declared(arena, "fn f("));
    try testing.expectEqualStrings("1 structure A\n", try declared(arena, "struct A { b:"));
}

test "wgsl: a name is changed where it is looked up, and nowhere else" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text =
        \\// density, said in a comment
        \\struct Air { density: f32, @align(density) other: f32, density : array<f32, density>, }
        \\const density: u32 = 2; /* density /* density */ */
        \\fn thick(air: Air, densitys: f32) -> f32 { return air.density * f32(density) + air . density; }
        \\fn flat(@builtin(density) a: f32, density: f32) -> f32 { let x = density; return x * 1.density; }
        \\fn _density() -> f32 { return vec2<f32>(1.0).x * density_2; }
    ;
    try testing.expectEqualStrings(
        \\// density, said in a comment
        \\struct Air { density: f32, @align(zg_density) other: f32, density : array<f32, zg_density>, }
        \\const zg_density: u32 = 2; /* density /* density */ */
        \\fn thick(air: Air, densitys: f32) -> f32 { return air.density * f32(zg_density) + air . density; }
        \\fn flat(@builtin(density) a: f32, zg_density: f32) -> f32 { let x = zg_density; return x * 1.density; }
        \\fn _density() -> f32 { return vec2<f32>(1.0).x * density_2; }
    , try renamed(arena_state.allocator(), text, &.{.{ .from = "density", .to = "zg_density" }}));
}

test "wgsl: each name of the engine's own part is found once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ false, true }) |skinned| {
        const engine: custom_module.Engine = .of(skinned);
        const text = try std.mem.concat(arena, u8, &.{ engine.before, engine.after });
        var names: std.StringHashMapUnmanaged(void) = .empty;
        var each: wgsl.Declarations = .{ .tokens = .{ .text = text } };
        while (each.next()) |one| {
            const entry = try names.getOrPut(arena, one.name);
            // One found twice would be one missed elsewhere: the text compiles.
            try testing.expect(!entry.found_existing);
        }
        // The first and the last thing of the text, and one of each kind.
        for ([_][]const u8{ "GpuLight", "fs_custom_hdr", "PI", "scene", "LIT_TOON", "pbr_lighting" }) |name| try testing.expect(names.contains(name));
        // Nothing at the start of a line is missed.
        var lines = std.mem.splitScalar(u8, text, '\n');
        var functions: usize = 0;
        while (lines.next()) |line| functions += @intFromBool(std.mem.startsWith(u8, line, "fn "));
        try testing.expect(functions > 70);
        each = .{ .tokens = .{ .text = text } };
        while (each.next()) |one| functions -= @intFromBool(one.kind == .function or one.kind == .entry_point);
        try testing.expectEqual(@as(usize, 0), functions);
    }
}
