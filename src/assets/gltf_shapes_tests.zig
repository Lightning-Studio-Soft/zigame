//! A model's shapes as `gltf.zig` reads them (docs/ASSETS.md → "Models"): as many
//! as the file has, in the file's numbering, and files made to do harm refused
//! before they cost anything.
const std = @import("std");
const gltf = @import("gltf.zig");
const morph_targets = @import("morph_targets.zig");
const face_fixture = @import("face_fixture.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A triangle whose points come from the file, and what a case adds.
const Triangle = struct {
    /// Members put inside the primitive.
    primitive: []const u8,
    /// Members put inside the mesh.
    mesh: []const u8 = "",
    /// Accessors after the points (0), the moves (1: up by one) and three zeros (2).
    accessors: []const u8 = "",
    /// Which accessor the points are.
    points: usize = 0,

    fn parse(self: Triangle, diag: *gltf.Diag) !gltf.Model {
        var bin: [72]u8 = undefined;
        const floats = [18]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0 };
        for (floats, 0..) |value, at| std.mem.writeInt(u32, bin[at * 4 ..][0..4], @bitCast(value), .little);
        const json = try std.fmt.allocPrint(allocator,
            \\{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":72}}],
            \\"bufferViews":[{{"buffer":0,"byteLength":36}},{{"buffer":0,"byteOffset":36,"byteLength":36}}],
            \\"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}},{{"bufferView":1,"componentType":5126,"count":3,"type":"VEC3"}},
            \\{{"componentType":5126,"count":3,"type":"VEC3"}}{s}],
            \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":{d}}}{s}}}]{s}}}],"nodes":[{{"mesh":0}}]}}
        , .{ self.accessors, self.points, self.primitive, self.mesh });
        defer allocator.free(json);
        const glb = try gltf.encodeGlb(allocator, json, &bin);
        defer allocator.free(glb);
        return gltf.parse(allocator, glb, null, diag);
    }

    fn expectRefused(self: Triangle, wanted: anyerror, needle: []const u8) !void {
        var diag = gltf.Diag{};
        if (self.parse(&diag)) |parsed| {
            var model = parsed;
            model.deinit();
            return error.NotRefused;
        } else |err| {
            errdefer std.debug.print("\n[shapes] {t}: \"{s}\"\n", .{ err, diag.message() });
            try expectEqual(wanted, err);
            try expect(std.mem.indexOf(u8, diag.message(), needle) != null);
        }
    }
};

/// `count` targets with nothing but `one` in each.
fn targetsOf(count: usize, one: []const u8) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    errdefer text.deinit();
    try text.writer.writeAll(",\"targets\":[");
    for (0..count) |index| try text.writer.print("{s}{s}", .{ if (index == 0) "" else ",", one });
    try text.writer.writeAll("]");
    return text.toOwnedSlice();
}

test "a model has every shape of its file: 65, 130 and 200 of them, named, with their weights at rest" {
    for ([_]usize{ 65, 130, 200 }) |count| {
        const bytes = try face_fixture.glb(allocator, .{ .shapes = count, .worn = count - 1 });
        defer allocator.free(bytes);
        var model = try gltf.parse(allocator, bytes, null, null);
        defer model.deinit();
        const morph = &model.primitives[0].morph.?;
        try expectEqual(count, morph.targets.len);
        try expectEqual(count, morph.target_names.len);
        for (0..count) |index| try expectEqual(@as(f32, if (index == count - 1) 1 else 0), morph.defaultWeight(index));
        try expect(!morph.targets[count - 1].isStill());
    }
}

test "a shape without positions keeps its place: those after it have the number the file gives them" {
    var diag = gltf.Diag{};
    var model = try (Triangle{
        .primitive = ",\"targets\":[{},{\"POSITION\":1},{\"NORMAL\":1},{\"POSITION\":1}]",
        .mesh = ",\"weights\":[0,0,0,1],\"extras\":{\"targetNames\":[\"none\",\"up\",\"turns\",\"last\"]}",
    }).parse(&diag);
    defer model.deinit();
    const morph = &model.primitives[0].morph.?;
    try expectEqual(@as(usize, 4), morph.targets.len);
    for (morph.targets, [_]bool{ true, false, true, false }) |*target, still| try expectEqual(still, target.isStill());
    try expectEqual(@as(?usize, 3), morph.indexOf("last"));
    try expectEqual(@as(f32, 1), morph.defaultWeight(3));
}

test "hostile: a part with a million shapes is refused by its number, not read" {
    const targets = try targetsOf(1_000_000, "{}");
    defer allocator.free(targets);
    try (Triangle{ .primitive = targets }).expectRefused(error.Unsupported, "has 1000000 shapes (morph targets), more than the 4096 that one part of a model may have");
}

test "hostile: thousands of shapes that name one endless list of nothing are refused before one is read" {
    // 200,000 points without a byte of their own, in 4,096 shapes: 819 million.
    const targets = try targetsOf(morph_targets.max_targets, "{\"POSITION\":3}");
    defer allocator.free(targets);
    try (Triangle{
        .primitive = targets,
        .points = 3,
        .accessors = ",{\"componentType\":5126,\"count\":200000,\"type\":\"VEC3\"}",
    }).expectRefused(error.Unsupported, "more than 536870912 points in all");
}

test "hostile: a shape for more points than the part has, or than the file has bytes for, is refused" {
    try (Triangle{
        .primitive = ",\"targets\":[{\"POSITION\":3}]",
        .accessors = ",{\"componentType\":5126,\"count\":4,\"type\":\"VEC3\"}",
    }).expectRefused(error.InvalidDocument, "targets[0]: POSITION must be VEC3 with one entry per vertex");
    try (Triangle{
        .primitive = ",\"targets\":[{\"POSITION\":1,\"NORMAL\":3}]",
        .accessors = ",{\"componentType\":5126,\"count\":4,\"type\":\"VEC3\"}",
    }).expectRefused(error.InvalidDocument, "targets[0]: NORMAL must be VEC3 with one entry per vertex");
    // Three points, said to begin where the file ends.
    try (Triangle{
        .primitive = ",\"targets\":[{\"POSITION\":3}]",
        .accessors = ",{\"bufferView\":1,\"byteOffset\":24,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}",
    }).expectRefused(error.InvalidDocument, "accessors[3]");
}

test "hostile: more names or weights than there are shapes, and names of any length, reach past nothing" {
    const long: [5000]u8 = @splat('n');
    var diag = gltf.Diag{};
    var model = try (Triangle{
        .primitive = ",\"targets\":[{\"POSITION\":1},{\"POSITION\":1}]",
        .mesh = ",\"weights\":[1,1,1,1,1],\"extras\":{\"targetNames\":[\"" ++ &long ++ "\",7,\"third\",\"fourth\"]}",
    }).parse(&diag);
    defer model.deinit();
    const morph = &model.primitives[0].morph.?;
    try expect(morph.target_names.len <= morph.targets.len);
    try expect(morph.default_weights.len <= morph.targets.len);
    try expectEqual(@as(?usize, null), morph.indexOf("third"));
}
