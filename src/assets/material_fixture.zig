//! Models made for the material tests (docs/ASSETS.md → "glTF materials"): one
//! quad or ball whose material, pictures and UV sets a test spells out, as the
//! `.glb` an exporter would have written.
const std = @import("std");
const gltf = @import("gltf.zig");
const png = @import("../image/png.zig");

const Allocator = std.mem.Allocator;

/// A `width` × `height` RGBA8 picture.
pub const Picture = struct {
    width: u32 = 1,
    height: u32 = 1,
    rgba: []const u8,

    /// One colour.
    pub fn solid(comptime color: [4]u8) Picture {
        return .{ .rgba = &color };
    }

    /// Two columns: `left` and `right`.
    pub fn halves(comptime left: [4]u8, comptime right: [4]u8) Picture {
        return .{ .width = 2, .height = 1, .rgba = &(left ++ right) };
    }
};

pub const Shape = enum {
    /// 2 m on a side in the XY plane, facing +Z, centred on the origin.
    quad,
    /// 1 m in radius.
    ball,
};

pub const Spec = struct {
    shape: Shape = .quad,
    /// The quad's `TEXCOORD_1`, corners from bottom left counter-clockwise; a
    /// ball's is its `TEXCOORD_0` again. Null: the file has no second set.
    uv1: ?[4][2]f32 = null,
    /// Images 0, 1, …, each also the texture of its number.
    pictures: []const Picture = &.{},
    /// The inside of the file's `materials` array.
    materials: []const u8 = "{}",
    /// More top-level keys, each ended with a comma.
    head: []const u8 = "",
    /// More keys of the primitive, each begun with a comma.
    primitive: []const u8 = "",
    /// Leave `NORMAL` out: the loader makes a flat-shaded mesh.
    flat: bool = false,
    /// A second node wearing the same mesh, `x` metres to the right.
    second_at: ?f32 = null,
};

/// The quad's `TEXCOORD_0`: the whole picture, upright.
pub const quad_uv0 = [4][2]f32{ .{ 0, 1 }, .{ 1, 1 }, .{ 1, 0 }, .{ 0, 0 } };

/// The `.glb` of `spec`.
pub fn glb(allocator: Allocator, spec: Spec) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var positions: std.ArrayList([3]f32) = .empty;
    var normals: std.ArrayList([3]f32) = .empty;
    var uvs: std.ArrayList([2]f32) = .empty;
    var uvs1: std.ArrayList([2]f32) = .empty;
    var indices: std.ArrayList(u32) = .empty;
    switch (spec.shape) {
        .quad => {
            try positions.appendSlice(arena, &.{ .{ -1, -1, 0 }, .{ 1, -1, 0 }, .{ 1, 1, 0 }, .{ -1, 1, 0 } });
            try normals.appendNTimes(arena, .{ 0, 0, 1 }, 4);
            try uvs.appendSlice(arena, &quad_uv0);
            if (spec.uv1) |set| try uvs1.appendSlice(arena, &set);
            try indices.appendSlice(arena, &.{ 0, 1, 2, 0, 2, 3 });
        },
        .ball => {
            const rings = 48;
            const around = 96;
            for (0..rings + 1) |ring| for (0..around + 1) |step| {
                const v = @as(f32, @floatFromInt(ring)) / rings;
                const u = @as(f32, @floatFromInt(step)) / around;
                const down = v * std.math.pi;
                const turn = u * 2 * std.math.pi;
                const at = [3]f32{ @sin(down) * @sin(turn), @cos(down), @sin(down) * @cos(turn) };
                try positions.append(arena, at);
                try normals.append(arena, at);
                try uvs.append(arena, .{ u, v });
                if (spec.uv1 != null) try uvs1.append(arena, .{ u, v });
            };
            for (0..rings) |ring| for (0..around) |step| {
                const a: u32 = @intCast(ring * (around + 1) + step);
                const b: u32 = a + around + 1;
                try indices.appendSlice(arena, &.{ a, b, a + 1, a + 1, b, b + 1 });
            };
        },
    }

    var bin: std.ArrayList(u8) = .empty;
    var views: std.ArrayList(u8) = .empty;
    var accessors: std.ArrayList(u8) = .empty;
    var low = [3]f32{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) };
    var high = [3]f32{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
    for (positions.items) |at| for (0..3) |lane| {
        low[lane] = @min(low[lane], at[lane]);
        high[lane] = @max(high[lane], at[lane]);
    };
    var view_count: usize = 0;
    const count = positions.items.len;
    inline for (.{ std.mem.sliceAsBytes(positions.items), std.mem.sliceAsBytes(normals.items), std.mem.sliceAsBytes(uvs.items), std.mem.sliceAsBytes(uvs1.items), std.mem.sliceAsBytes(indices.items) }, 0..) |bytes, which| {
        // Always five, so an attribute's number never depends on the rest.
        const given = if (bytes.len > 0) bytes else std.mem.sliceAsBytes(uvs.items);
        try views.print(arena, "{s}{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d}}}", .{ if (which == 0) "" else ",", bin.items.len, given.len });
        try bin.appendSlice(arena, given);
        switch (which) {
            0 => try accessors.print(arena, "{{\"bufferView\":0,\"componentType\":5126,\"count\":{d},\"type\":\"VEC3\",\"min\":[{d},{d},{d}],\"max\":[{d},{d},{d}]}}", .{ count, low[0], low[1], low[2], high[0], high[1], high[2] }),
            1 => try accessors.print(arena, ",{{\"bufferView\":1,\"componentType\":5126,\"count\":{d},\"type\":\"VEC3\"}}", .{count}),
            2, 3 => try accessors.print(arena, ",{{\"bufferView\":{d},\"componentType\":5126,\"count\":{d},\"type\":\"VEC2\"}}", .{ which, count }),
            else => try accessors.print(arena, ",{{\"bufferView\":4,\"componentType\":5125,\"count\":{d},\"type\":\"SCALAR\"}}", .{indices.items.len}),
        }
        view_count += 1;
    }
    var images: std.ArrayList(u8) = .empty;
    var textures: std.ArrayList(u8) = .empty;
    for (spec.pictures, 0..) |picture, index| {
        const encoded = try png.encodeRgba(arena, picture.width, picture.height, picture.rgba);
        while (bin.items.len % 4 != 0) try bin.append(arena, 0);
        try views.print(arena, ",{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d}}}", .{ bin.items.len, encoded.len });
        try bin.appendSlice(arena, encoded);
        const comma = if (index == 0) "" else ",";
        try images.print(arena, "{s}{{\"bufferView\":{d},\"mimeType\":\"image/png\"}}", .{ comma, view_count });
        try textures.print(arena, "{s}{{\"source\":{d}}}", .{ comma, index });
        view_count += 1;
    }
    const picture_keys = if (spec.pictures.len == 0) "" else try std.fmt.allocPrint(arena, "\"images\":[{s}],\"textures\":[{s}],", .{ images.items, textures.items });
    const second = if (spec.second_at) |x| try std.fmt.allocPrint(arena, ",{{\"name\":\"Second\",\"mesh\":0,\"translation\":[{d},0,0]}}", .{x}) else "";
    const json = try std.fmt.allocPrint(arena,
        \\{{"asset":{{"version":"2.0"}},{s}{s}
        \\"buffers":[{{"byteLength":{d}}}],"bufferViews":[{s}],"accessors":[{s}],
        \\"materials":[{s}],
        \\"meshes":[{{"name":"Shape","primitives":[{{"attributes":{{"POSITION":0{s},"TEXCOORD_0":2{s}}},"indices":4,"material":0{s}}}]}}],
        \\"nodes":[{{"name":"Shape","mesh":0}}{s}]}}
    , .{ spec.head, picture_keys, bin.items.len, views.items, accessors.items, spec.materials, if (spec.flat) "" else ",\"NORMAL\":1", if (spec.uv1 != null) ",\"TEXCOORD_1\":3" else "", spec.primitive, second });
    return gltf.encodeGlb(allocator, json, bin.items);
}
