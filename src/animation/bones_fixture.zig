//! **A skinned model from a list of bones**, for what no tool writes on purpose
//! and a stranger's file may hold: forty spikes on a back, a bone a light year
//! away, a clip with a key that is no number. A bone says where it stands, what
//! it hangs from and where its flesh is; the model gets one skin, one mesh and
//! the clips it is given. Metres, Y up, facing +Z, nothing turned at rest.
const std = @import("std");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const gltf = @import("../assets/gltf.zig");
const math = @import("../math/vec.zig");

const Allocator = std.mem.Allocator;
const Place = [3]f32;

pub const Bone = struct {
    name: []const u8,
    /// What it hangs from, by its place in the list. One that hangs from
    /// itself, or from what hangs from it, is outside the file's scene.
    on: ?usize = null,
    at: Place,
    /// Where there is flesh besides at the bone itself: its far end.
    to: ?Place = null,
    /// Half as wide as a lump of its flesh; 0 has none.
    thick: f32 = 0.02,
    /// Whether the skin names it, as it has to once it has flesh.
    joint: bool = true,
    /// Its place in what it hangs from as the file's `matrix`, sixteen numbers
    /// in the file's order, and not as a move from `at`.
    matrix: ?[16]f32 = null,
};

/// What a clip does with one bone. Three or four numbers a key.
pub const Track = struct {
    bone: usize,
    path: enum { translation, rotation, scale },
    times: []const f32 = &.{ 0, 1 },
    values: []const f32,
    stepped: bool = false,
};

pub const Clip = struct { name: []const u8, tracks: []const Track };

/// A person of eleven bones, 1.7 m high, the arms straight out.
pub const person = [_]Bone{
    .{ .name = "Hips", .at = .{ 0, 1, 0 }, .thick = 0.1 },
    .{ .name = "Spine", .on = 0, .at = .{ 0, 1.1, 0 }, .to = .{ 0, 1.4, 0 }, .thick = 0.1 },
    .{ .name = "Head", .on = 1, .at = .{ 0, 1.5, 0 }, .to = .{ 0, 1.6, 0 }, .thick = 0.1 },
    .{ .name = "LeftUpperArm", .on = 1, .at = .{ 0.2, 1.4, 0 }, .to = .{ 0.4, 1.4, 0 }, .thick = 0.04 },
    .{ .name = "LeftForearm", .on = 3, .at = .{ 0.45, 1.4, 0 }, .to = .{ 0.65, 1.4, 0 }, .thick = 0.04 },
    .{ .name = "RightUpperArm", .on = 1, .at = .{ -0.2, 1.4, 0 }, .to = .{ -0.4, 1.4, 0 }, .thick = 0.04 },
    .{ .name = "RightForearm", .on = 5, .at = .{ -0.45, 1.4, 0 }, .to = .{ -0.65, 1.4, 0 }, .thick = 0.04 },
    .{ .name = "LeftThigh", .on = 0, .at = .{ 0.1, 0.95, 0 }, .to = .{ 0.1, 0.55, 0 }, .thick = 0.05 },
    .{ .name = "LeftShin", .on = 7, .at = .{ 0.1, 0.5, 0 }, .to = .{ 0.1, 0.1, 0 }, .thick = 0.05 },
    .{ .name = "RightThigh", .on = 0, .at = .{ -0.1, 0.95, 0 }, .to = .{ -0.1, 0.55, 0 }, .thick = 0.05 },
    .{ .name = "RightShin", .on = 9, .at = .{ -0.1, 0.5, 0 }, .to = .{ -0.1, 0.1, 0 }, .thick = 0.05 },
};

/// `person` with `count` spikes round the back, the last of them `longest`
/// metres long and each one before it `less` times as long as the next.
pub fn spiked(arena: Allocator, count: usize, longest: f32, less: f32) ![]const Bone {
    var bones: std.ArrayList(Bone) = .empty;
    try bones.appendSlice(arena, &person);
    for (0..count) |index| {
        const along = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(count));
        const angle = 40 * along;
        const reach = 0.1 + longest * std.math.pow(f32, less, @floatFromInt(count - 1 - index));
        try bones.append(arena, .{
            .name = try std.fmt.allocPrint(arena, "Spike{d}", .{index}),
            .on = 1,
            .at = .{ 0.1 * @cos(angle), 1.15 + 0.2 * along, 0.1 * @sin(angle) },
            .to = .{ reach * @cos(angle), 1.15 + 0.2 * along, reach * @sin(angle) },
            .thick = 0.01,
        });
    }
    return bones.items;
}

/// The `.glb` of `bones` and `clips`, in `arena`.
pub fn glb(arena: Allocator, bones: []const Bone, clips: []const Clip) ![]u8 {
    var builder = anim_fixtures.Builder{ .allocator = arena };
    var points: std.ArrayList(f32) = .empty;
    var normals: std.ArrayList(f32) = .empty;
    var joints: std.ArrayList(u16) = .empty;
    var weights: std.ArrayList(f32) = .empty;
    // A lump: three triangles over the eight corners of a cube.
    const corners = [9][3]f32{ .{ -1, -1, -1 }, .{ 1, -1, 1 }, .{ 1, 1, -1 }, .{ -1, 1, 1 }, .{ 1, -1, -1 }, .{ -1, 1, -1 }, .{ -1, -1, 1 }, .{ 1, 1, 1 }, .{ -1, -1, -1 } };
    var named: u16 = 0;
    for (bones) |bone| {
        defer named += @intFromBool(bone.joint);
        if (bone.thick <= 0) continue;
        for ([_]?Place{ bone.at, bone.to }) |maybe| {
            const middle = maybe orelse continue;
            for (corners) |corner| {
                for (middle, corner) |at, side| try points.append(arena, at + side * bone.thick);
                try normals.appendSlice(arena, &.{ 0, 1, 0 });
                try joints.appendSlice(arena, &.{ named, 0, 0, 0 });
                try weights.appendSlice(arena, &.{ 1, 0, 0, 0 });
            }
        }
    }
    const count = points.items.len / 3;
    const position = try builder.floats(points.items, "VEC3", count);
    const normal = try builder.floats(normals.items, "VEC3", count);
    const joint = try builder.unsignedShorts(joints.items, "VEC4", count);
    const weight = try builder.floats(weights.items, "VEC4", count);
    var binds: std.ArrayList(f32) = .empty;
    for (bones) |bone| if (bone.joint) try binds.appendSlice(arena, &.{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, -bone.at[0], -bone.at[1], -bone.at[2], 1 });
    const bind = try builder.floats(binds.items, "MAT4", named);

    var animations: std.Io.Writer.Allocating = .init(arena);
    for (clips, 0..) |clip, number| {
        var samplers: std.Io.Writer.Allocating = .init(arena);
        var channels: std.Io.Writer.Allocating = .init(arena);
        for (clip.tracks, 0..) |track, index| {
            const comma: []const u8 = if (index > 0) "," else "";
            const times = try builder.floats(track.times, "SCALAR", track.times.len);
            const values = try builder.floats(track.values, if (track.path == .rotation) "VEC4" else "VEC3", track.times.len);
            try samplers.writer.print("{s}{{\"input\":{d},\"output\":{d},\"interpolation\":\"{s}\"}}", .{ comma, times, values, if (track.stepped) "STEP" else "LINEAR" });
            try channels.writer.print("{s}{{\"sampler\":{d},\"target\":{{\"node\":{d},\"path\":\"{t}\"}}}}", .{ comma, index, track.bone, track.path });
        }
        try animations.writer.print("{s}{{\"name\":\"{s}\",\"samplers\":[{s}],\"channels\":[{s}]}}", .{ if (number > 0) "," else "", clip.name, samplers.written(), channels.written() });
    }

    var nodes: std.Io.Writer.Allocating = .init(arena);
    var list: std.Io.Writer.Allocating = .init(arena);
    var roots: std.Io.Writer.Allocating = .init(arena);
    for (bones, 0..) |bone, index| {
        const from: Place = if (bone.on) |on| bones[on].at else .{ 0, 0, 0 };
        try nodes.writer.print("{{\"name\":\"{s}\",", .{bone.name});
        if (bone.matrix) |matrix| {
            try nodes.writer.writeAll("\"matrix\":[");
            for (matrix, 0..) |lane, number| try nodes.writer.print("{s}{d}", .{ if (number > 0) "," else "", lane });
            try nodes.writer.writeAll("],\"children\":[");
        } else try nodes.writer.print("\"translation\":[{d},{d},{d}],\"children\":[", .{ bone.at[0] - from[0], bone.at[1] - from[1], bone.at[2] - from[2] });
        var first = true;
        for (bones, 0..) |other, child| {
            if (other.on != @as(?usize, index)) continue;
            try nodes.writer.print("{s}{d}", .{ if (first) "" else ",", child });
            first = false;
        }
        try nodes.writer.writeAll("]},");
        if (bone.joint) try list.writer.print("{s}{d}", .{ if (list.written().len > 0) "," else "", index });
        if (bone.on == null) try roots.writer.print("{d},", .{index});
    }
    const json = try std.fmt.allocPrint(arena,
        \\{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{d}}}],"bufferViews":[{s}],"accessors":[{s}],
        \\"meshes":[{{"name":"Skin","primitives":[{{"attributes":{{"POSITION":{d},"NORMAL":{d},"JOINTS_0":{d},"WEIGHTS_0":{d}}}}}]}}],
        \\"skins":[{{"joints":[{s}],"inverseBindMatrices":{d}}}],"nodes":[{s}{{"name":"Skin","mesh":0,"skin":0}}],
        \\"animations":[{s}],"scenes":[{{"nodes":[{s}{d}]}}],"scene":0}}
    , .{
        builder.bin.items.len, builder.views.items,  builder.accessors.items,
        position,              normal,               joint,
        weight,                list.written(),       bind,
        nodes.written(),       animations.written(), roots.written(),
        bones.len,
    });
    return gltf.encodeGlb(arena, json, builder.bin.items);
}

/// Give every node of `made` as one matrix, as some tools write them all, and
/// as the loader leaves such a one: its numbers are at none, and the file's
/// clips move it nowhere. `made` has no clips from here on.
pub fn asMatrices(made: *gltf.Model) void {
    for (made.nodes) |*node| {
        node.has_matrix = true;
        node.translation = math.vec3_zero;
        node.rotation = math.qidentity;
        node.scale = math.vec3(1, 1, 1);
    }
    made.animations = &.{};
}

/// The same, read.
pub fn model(allocator: Allocator, bones: []const Bone, clips: []const Clip) !gltf.Model {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return gltf.parse(allocator, try glb(arena.allocator(), bones, clips), null, null);
}
