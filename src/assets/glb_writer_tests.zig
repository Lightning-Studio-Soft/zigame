//! The `.glb` writer, held to the engine's own reader: what is written is read
//! back, value for value.
const std = @import("std");
const gltf = @import("gltf.zig");
const glb_writer = @import("glb_writer.zig");

const testing = std.testing;
const allocator = testing.allocator;

const square = [_][3]f32{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 2, 3, 0 }, .{ 0, 3, 0 } };
const square_indices = [_]u32{ 0, 1, 2, 0, 2, 3 };

fn parse(bytes: []const u8) !gltf.Model {
    var diag = gltf.Diag{};
    return gltf.parse(allocator, bytes, null, &diag) catch |err| {
        std.debug.print("the writer's .glb was refused: {s}\n", .{diag.message()});
        return err;
    };
}

test "glb_writer: a skinned, morphed, coloured and animated model reads back as it was described" {
    const normals: [4][3]f32 = @splat(.{ 0, 0, 1 });
    const uvs = [_][2]f32{ .{ 0, 1 }, .{ 1, 1 }, .{ 1, 0 }, .{ 0, 0 } };
    const colors = [_][4]u8{ .{ 255, 0, 0, 255 }, .{ 0, 255, 0, 255 }, .{ 0, 0, 255, 255 }, .{ 9, 8, 7, 6 } };
    const joints = [_][4]u16{ .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 1, 0, 0, 0 }, .{ 1, 0, 0, 0 } };
    const weights = [_][4]f32{ .{ 1, 0, 0, 0 }, .{ 1, 0, 0, 0 }, .{ 0.75, 0.25, 0, 0 }, .{ 1, 0, 0, 0 } };
    var smile: [4][3]f32 = @splat(.{ 0, 0, 0 });
    smile[2] = .{ 0, 0.5, 0 };
    const identity = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    const times = [_]f32{ 0, 0.5, 1.25 };

    const document = glb_writer.Document{
        .nodes = &.{
            .{ .name = "Root", .translation = .{ 0, 1, 0 }, .children = &.{ 1, 2 } },
            .{ .name = "Body", .mesh = 0, .skin = 0 },
            .{ .name = "Tip \"quoted\"", .rotation = .{ 0, 0.6, 0, 0.8 }, .scale = .{ 2, 2, 2 } },
        },
        .roots = &.{0},
        .meshes = &.{.{
            .name = "Body",
            .primitives = &.{.{
                .positions = &square,
                .normals = &normals,
                .uvs = &uvs,
                .colors = &colors,
                .joints = &joints,
                .weights = &weights,
                .indices = &square_indices,
                .material = 0,
                .targets = &.{ .{ .positions = &smile }, .{ .positions = &@as([4][3]f32, @splat(.{ 0, 0, 0 })) } },
            }},
            .target_names = &.{ "smile", "blink" },
            .weights = &.{ 0.25, 0 },
        }},
        .skins = &.{.{ .joints = &.{ 0, 2 }, .inverse_bind = &.{ identity, identity } }},
        .materials = &.{.{
            .name = "Skin",
            .base_color = .{ 0.5, 0.25, 0.125, 1 },
            .metallic = 0.5,
            .roughness = 0.75,
            .emissive = .{ 4, 2, 0 },
            .alpha = .cutout,
            .double_sided = true,
        }},
        .animations = &.{.{ .name = "Wave", .channels = &.{
            .{ .node = 2, .path = .translation, .times = &times, .values = &.{ 0, 0, 0, 0, 1, 0, 0, 2, 0 } },
            .{ .node = 1, .path = .weights, .times = &times, .values = &.{ 0, 0, 1, 0, 0, 1 } },
        } }},
    };
    const bytes = try glb_writer.encode(allocator, &document);
    defer allocator.free(bytes);
    var model = try parse(bytes);
    defer model.deinit();

    try testing.expectEqual(@as(usize, 3), model.nodes.len);
    try testing.expectEqualStrings("Tip \"quoted\"", model.nodes[2].name);
    try testing.expectEqual(@as(?u32, 0), model.nodes[2].parent);
    try testing.expectEqual(@as(usize, 1), model.primitives.len);
    const primitive = model.primitives[0];
    try testing.expectEqual(@as(usize, 2), primitive.mesh.triangleCount());
    try testing.expectEqualSlices([4]u8, &colors, primitive.colors.?);
    try testing.expectEqual(@as(u16, 1), primitive.skin_vertices.?[2].joints[0]);
    try testing.expectApproxEqAbs(@as(f32, 0.75), primitive.skin_vertices.?[2].weights[0], 1e-6);
    const morph = primitive.morph.?;
    try testing.expectEqual(@as(?usize, 1), morph.indexOf("blink"));
    try testing.expectApproxEqAbs(@as(f32, 0.5), morph.targets[0].positions[2][1], 1e-6);
    try testing.expectEqual(@as(f32, 0), morph.targets[1].positions[2][1]);
    try testing.expectEqual(@as(f32, 0.25), morph.default_weights[0]);
    const material = model.materials[0];
    try testing.expectEqual(@as(f32, 0.125), material.base_color[2]);
    try testing.expectApproxEqAbs(@as(f32, 4), material.emissive[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 2), material.emissive[1], 1e-5);
    try testing.expectEqual(@as(f32, 0.5), material.alpha_cutoff);
    try testing.expect(material.double_sided);
    const clip = model.findAnimation("Wave").?;
    try testing.expectApproxEqAbs(@as(f32, 1.25), clip.duration, 1e-6);
    try testing.expectEqual(@as(usize, 2), clip.channels.len);
}

test "glb_writer: the same document is the same bytes, and more than 65535 vertices get wide indices" {
    const positions = try allocator.alloc([3]f32, 70_000);
    defer allocator.free(positions);
    for (positions, 0..) |*position, index| position.* = .{ @floatFromInt(index % 100), @floatFromInt(index / 100), 0 };
    const document = glb_writer.Document{
        .nodes = &.{.{ .mesh = 0 }},
        .roots = &.{0},
        .meshes = &.{.{ .primitives = &.{.{ .positions = positions, .indices = &.{ 0, 1, 69_999 } }} }},
    };
    const first = try glb_writer.encode(allocator, &document);
    defer allocator.free(first);
    const second = try glb_writer.encode(allocator, &document);
    defer allocator.free(second);
    try testing.expectEqualSlices(u8, first, second);
    var model = try parse(first);
    defer model.deinit();
    try testing.expectEqual(@as(usize, 1), model.triangleCount());
    try testing.expectApproxEqAbs(@as(f32, 699), model.primitives[0].mesh.vertices[model.primitives[0].mesh.indices[2]].py, 1e-3);
}

test "glb_writer: a path beside the model survives the trip through its URI" {
    for ([_][]const u8{ "textures/wood.png", "My Textures/50% off #1.png", "bois\xc3\xa9.png", "a+b&c=d.png" }) |path| {
        const uri = try glb_writer.uriOf(allocator, path);
        defer allocator.free(uri);
        const back = try gltf.externalPath(allocator, uri);
        defer if (back == .path) allocator.free(back.path);
        try testing.expectEqualStrings(path, back.path);
    }
}
