//! The stylized-rendering fixtures as numbers: the humanoid parses, winds
//! outward, has the joints and the two mesh nodes the doc promises, and its
//! vertex colours reach the model; the face-shadow map and the `.cube` LUT
//! decode back to the functions they were written from.
const std = @import("std");
const gltf = @import("gltf.zig");
const toon_fixtures = @import("toon_fixtures.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const png = @import("../image/png.zig");

const testing = std.testing;
const allocator = testing.allocator;

test "humanoid.glb: two skinned mesh nodes, seven joints, two clips, every triangle wound outward" {
    const bytes = try toon_fixtures.humanoidGlb(allocator);
    defer allocator.free(bytes);
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();

    try testing.expectEqual(@as(usize, 2), model.primitives.len);
    try testing.expectEqualStrings(toon_fixtures.body_node, model.primitives[0].name);
    try testing.expectEqualStrings(toon_fixtures.head_node, model.primitives[1].name);
    try testing.expectEqual(@as(usize, 1), model.skins.len);
    try testing.expectEqual(@as(usize, 7), model.skins[0].joints.len);
    try testing.expectEqual(@as(usize, 2), model.animations.len);
    try testing.expect(model.findAnimation("Wave") != null);
    try testing.expect(model.findAnimation("Idle") != null);
    for (model.primitives) |primitive| {
        try testing.expect(primitive.skin != null);
        try testing.expect(primitive.skin_vertices != null);
        const census = mesh_mod.windingCensus(&primitive.mesh);
        try testing.expectEqual(@as(usize, 0), census.inward);
        try testing.expectEqual(@as(usize, 0), census.out_of_range);
        try testing.expectEqual(@as(usize, 0), census.degenerate);
    }
    // Five boxes of 24 vertices, one box of 24.
    try testing.expectEqual(@as(usize, 120), model.primitives[0].mesh.vertices.len);
    try testing.expectEqual(@as(usize, 24), model.primitives[1].mesh.vertices.len);
}

test "humanoid.glb: COLOR_0 reaches the primitive, the legs' alpha halved" {
    // Until the loader reads COLOR_0 (docs/RENDERING.md -> "Outlines") the
    // colours have nowhere to land: this test then FAILS, on purpose.
    if (!@hasField(gltf.Primitive, "colors")) return error.VertexColorsNotParsed;
    const bytes = try toon_fixtures.humanoidGlb(allocator);
    defer allocator.free(bytes);
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    const body = model.primitives[0];
    const colors = body.colors orelse return error.NoColors;
    try testing.expectEqual(body.mesh.vertices.len, colors.len);
    // The torso is the first box: opaque blue. The legs (boxes 2 and 3) carry
    // `leg_outline_alpha`.
    try testing.expectEqual(@as(u8, 255), colors[0][3]);
    try testing.expect(colors[0][2] > colors[0][0]);
    const leg_alpha: u8 = @intFromFloat(@round(toon_fixtures.leg_outline_alpha * 255.0));
    try testing.expectEqual(leg_alpha, colors[24][3]);
    try testing.expectEqual(leg_alpha, colors[48][3]);
    try testing.expectEqual(@as(u8, 255), colors[72][3]);
    const head = model.primitives[1];
    try testing.expect(head.colors != null);
}

test "face shadow map: a ramp from the left edge to the right, decodable" {
    const bytes = try toon_fixtures.faceShadowPng(allocator, 32);
    defer allocator.free(bytes);
    var image = try png.decode(allocator, bytes);
    defer image.deinit(allocator);
    try testing.expectEqual(@as(u32, 32), image.width);
    const left = image.rgba[(16 * 32 + 0) * 4];
    const right = image.rgba[(16 * 32 + 31) * 4];
    try testing.expect(right > left + 150);
    // What the CPU twin says the texel holds.
    const want: u8 = @intFromFloat(@round(toon_fixtures.faceShadowAt((0.5) / 32.0, 16.5 / 32.0) * 255.0));
    try testing.expectEqual(want, left);
}

test "the warm .cube: a neutral grey comes out redder and less blue" {
    const text = try toon_fixtures.warmCube(allocator, 4);
    defer allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "LUT_3D_SIZE 4") != null);
    // 4^3 rows after the four header lines.
    var lines: usize = 0;
    var iterator = std.mem.splitScalar(u8, text, '\n');
    while (iterator.next()) |line| {
        if (line.len == 0) continue;
        lines += 1;
    }
    try testing.expectEqual(@as(usize, 4 + 64), lines);
    const grey = toon_fixtures.warmAt(.{ 0.5, 0.5, 0.5 });
    try testing.expect(grey[0] > 0.5 and grey[2] < 0.5 and grey[1] == 0.5);
}
