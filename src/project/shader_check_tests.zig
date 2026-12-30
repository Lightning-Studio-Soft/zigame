//! The custom material contract as numbers: the fixtures keep it, and every
//! breach is named with its line.
const std = @import("std");
const shader_check = @import("shader_check.zig");
const toon_fixtures = @import("../assets/toon_fixtures.zig");

const testing = std.testing;

test "shader_check: a mirror may come before surface, and only the exact signature opts in" {
    const surface = "fn surface(s: Surface) -> vec4f { return s.color; }";
    const mirror = "fn mirror(s: Surface) -> Mirror { return Mirror(s.normal, 0.1, vec3f(1), vec3f(0)); }";
    try testing.expect(shader_check.check(mirror ++ " " ++ surface) == null);
    try testing.expect(shader_check.hasMirror("\xef\xbb\xbf" ++ mirror ++ "\n" ++ surface));
    try testing.expect(shader_check.hasMirror("fn /* nested /* comment */ */ mirror ( pixel : Surface , ) -> Mirror { return Mirror(); }"));
    try testing.expect(!shader_check.hasMirror("fn mirror(s: Surface, x: f32) -> Mirror { return Mirror(); }"));
    try testing.expect(!shader_check.hasMirror("/* " ++ mirror ++ " */" ++ surface));
    try testing.expect(!shader_check.hasMirror(mirror ++ " alias Mirror = vec4f;"));
    try testing.expect(!shader_check.isEngines("mirror") and !shader_check.isEngines("Mirror"));
}

test "the stripes fixture keeps the contract; so does a broken-but-well-formed one" {
    try testing.expect(shader_check.check(toon_fixtures.stripes_wgsl) == null);
    // `broken_wgsl` calls an undefined function: the COMPILER's finding, not
    // this check's.
    try testing.expect(shader_check.check(toon_fixtures.broken_wgsl) == null);
}

test "no surface function is a finding on the whole file" {
    const finding = shader_check.check("fn helper() -> f32 { return 1.0; }\n").?;
    try testing.expectEqual(@as(usize, 0), finding.line);
    try testing.expect(std.mem.indexOf(u8, finding.message, "fn surface") != null);
    const empty = shader_check.check("").?;
    try testing.expect(std.mem.indexOf(u8, empty.message, "empty") != null);
}

test "a binding, an entry point or a reserved name is a finding with its line" {
    const bound = shader_check.check("fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(1.0); }\n@group(0) @binding(0) var<uniform> x: f32;\n").?;
    try testing.expectEqual(@as(usize, 2), bound.line);
    try testing.expect(std.mem.indexOf(u8, bound.message, "@group") != null);
    const entry = shader_check.check("@fragment\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(1.0); }\n").?;
    try testing.expectEqual(@as(usize, 1), entry.line);
    const reserved = shader_check.check("struct Surface { x: f32 };\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(1.0); }\n").?;
    try testing.expectEqual(@as(usize, 1), reserved.line);
    try testing.expect(std.mem.indexOf(u8, reserved.message, "engine's") != null);
}

test "a name 1.0.0 defined is refused with its line and by name, before any compiler sees the file" {
    const file = "// const PI is not declared here\nfn wave(PI: f32) -> f32 { let fog_factor = PI; return fog_factor; }\nfn surface(in: Surface) -> vec4<f32> {\n    return vec4<f32>(wave(in.time));\n}\n";
    // A parameter or a variable inside a function hides the engine's, as in any language.
    try testing.expect(shader_check.check(file) == null);
    const cases = [_]struct { declaration: []const u8, name: []const u8 }{
        .{ .declaration = "const PI: f32 = 3.14159;", .name = "PI" },
        .{ .declaration = "fn  fog_factor(height: f32) -> f32 { return height; }", .name = "fog_factor" },
        .{ .declaration = "struct GpuLight { color: vec3<f32> }", .name = "GpuLight" },
        .{ .declaration = "var<private> env: f32;", .name = "env" },
        .{ .declaration = "alias Maps = vec4<f32>;", .name = "Maps" },
    };
    for (cases) |case| {
        const source = try std.mem.concat(testing.allocator, u8, &.{ file, "\n", case.declaration, "\n" });
        defer testing.allocator.free(source);
        const finding = shader_check.check(source) orelse {
            std.debug.print("`{s}` is not refused\n", .{case.declaration});
            return error.TestUnexpectedResult;
        };
        try testing.expectEqual(@as(usize, 7), finding.line);
        var buffer: [160]u8 = undefined;
        const said = try std.fmt.bufPrint(&buffer, "{f}", .{finding});
        try testing.expect(std.mem.startsWith(u8, said, "`"));
        try testing.expect(std.mem.startsWith(u8, said[1..], case.name));
        try testing.expect(std.mem.endsWith(u8, said, "choose another"));
    }
}

test "a byte order mark ahead of a file is no breach, and hides none" {
    const mark = "\xef\xbb\xbf";
    try testing.expect(shader_check.check(mark ++ toon_fixtures.stripes_wgsl) == null);
    const finding = shader_check.check(mark ++ "const PI = 3.0;\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(PI); }\n") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), finding.line);
    try testing.expectEqualStrings("PI", finding.word);
}

test "a name the engine has only got since is the file's to take, and so is one that no shader can call" {
    // Of the vertex stage: 1.0.0 took this constant for every mesh that is not skinned.
    const file = "fn air_density(height: f32) -> f32 { return exp(-height); }\nconst step = 0.1;\nconst vs_main = 2.0;\nfn fs_main_color() -> f32 { return step * vs_main; }\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(air_density(in.uv.x) * fs_main_color()); }\n";
    try testing.expect(shader_check.check(file) == null);
}

test "unbalanced braces are a finding; a comment is not code" {
    const open = shader_check.check("fn surface(in: Surface) -> vec4<f32> {\n    return vec4<f32>(1.0);\n").?;
    try testing.expectEqual(@as(usize, 3), open.line);
    try testing.expect(std.mem.indexOf(u8, open.message, "unbalanced") != null);
    const closed = shader_check.check("}\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(1.0); }\n").?;
    try testing.expectEqual(@as(usize, 1), closed.line);
    // A `@group` inside a comment is fine; so is `fn   surface (` with spaces.
    try testing.expect(shader_check.check("// @group(0) is what the engine binds\nfn   surface (in: Surface) -> vec4<f32> { return vec4<f32>(1.0); }\n") == null);
}

test "screen shader contract checks the actual function, ignoring nested comments and spacing" {
    const good = "fn screen (pixel: Screen) -> vec3<f32> { return pixel.color; }";
    try testing.expect(shader_check.checkScreen("/* @binding(0) /* } */ */\n" ++ good) == null);
    try testing.expect(shader_check.checkScreen("fn\nscreen(x: Screen,) -> vec3f { return x.color; }") == null);
    for ([_][]const u8{
        "@group (1) var mine: sampler;",
        "@ /* space */ binding(2) var mine: sampler;",
        "@vertex fn other() {}",
        "@fragment fn other() {}",
        "@compute fn other() {}",
        "const screen_color = 1.0;",
        "fn other() { loop { zigame_steps = 0u; } }",
        "// a note\u{85} loop { }",
        "// a note\u{2028} loop { }",
        "// a note\u{2029} loop { }",
        "struct Screen { bad: i32 }",
        "fn screen(in: Screen) -> vec4<f32> { return vec4f(0); }",
        "fn screen() -> vec3f { return vec3f(0); }",
        good,
        "}",
    }) |extra| {
        const file = try std.mem.concat(testing.allocator, u8, &.{ good, "\n\n", extra });
        defer testing.allocator.free(file);
        const finding = shader_check.checkScreen(file) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(3, finding.line);
    }
    try testing.expect(shader_check.checkScreen("// " ++ good) != null);
    try testing.expect(shader_check.checkScreen(toon_fixtures.stripes_wgsl) != null);
}

test "a water's shader says how high it is, how it looks or both, and names nothing of the engine's" {
    const look = "fn water(in: Water) -> vec4<f32> { return vec4<f32>(in.color, 1.0); }";
    const height = "fn water_height ( at : vec2f, ) -> f32 { return sin(at.x); }";
    try testing.expect(shader_check.checkWater(look) == null);
    try testing.expect(shader_check.checkWater(height) == null);
    try testing.expect(shader_check.checkWater(height ++ "\n" ++ look) == null);
    try testing.expectEqual(true, shader_check.waterParts(look).look);
    try testing.expectEqual(false, shader_check.waterParts(look).height);
    try testing.expectEqual(true, shader_check.waterParts("// fn water(\n" ++ height).height);
    try testing.expectEqual(false, shader_check.waterParts("// fn water(\n" ++ height).look);
    for ([_][]const u8{
        "fn water_height(at: vec2<f32>) -> vec2<f32> { return at; }",
        "fn water_height(at: vec3<f32>) -> f32 { return at.y; }",
        "const water_value = 1.0;",
        "@group(3) @binding(0) var mine: sampler;",
        "@fragment fn other() {}",
        "struct Water { bad: i32 }",
        look,
    }) |extra| {
        const file = try std.mem.concat(testing.allocator, u8, &.{ look, "\n\n", extra });
        defer testing.allocator.free(file);
        const finding = shader_check.checkWater(file) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(3, finding.line);
    }
    try testing.expect(shader_check.checkWater("fn screen(in: Screen) -> vec3<f32> { return in.color; }") != null);
}
