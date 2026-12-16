//! The custom material contract as numbers: the fixtures keep it, and every
//! breach is named with its line.
const std = @import("std");
const shader_check = @import("shader_check.zig");
const toon_fixtures = @import("../assets/toon_fixtures.zig");

const testing = std.testing;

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

test "unbalanced braces are a finding; a comment is not code" {
    const open = shader_check.check("fn surface(in: Surface) -> vec4<f32> {\n    return vec4<f32>(1.0);\n").?;
    try testing.expectEqual(@as(usize, 3), open.line);
    try testing.expect(std.mem.indexOf(u8, open.message, "unbalanced") != null);
    const closed = shader_check.check("}\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(1.0); }\n").?;
    try testing.expectEqual(@as(usize, 1), closed.line);
    // A `@group` inside a comment is fine; so is `fn   surface (` with spaces.
    try testing.expect(shader_check.check("// @group(0) is what the engine binds\nfn   surface (in: Surface) -> vec4<f32> { return vec4<f32>(1.0); }\n") == null);
}
