//! `assets/mesh_levels.zig`: the levels of real models, and a skin that still
//! bends where it did.
const std = @import("std");
const gltf = @import("gltf.zig");
const mesh_levels = @import("mesh_levels.zig");
const cooked = @import("cooked.zig");
const decode = @import("decode.zig");
const import_settings = @import("import_settings.zig");
const mesh_prepare = @import("mesh_prepare.zig");
const dense_models = @import("../harness/dense_models.zig");

const allocator = std.testing.allocator;

test "mesh_levels: every kind of model of the dense scene, what each level saves and says" {
    var seen: std.EnumSet(dense_models.Family) = .empty;
    var full: usize = 0;
    var least: usize = 0;
    for (dense_models.models) |entry| {
        if (seen.contains(entry.family)) continue;
        seen.insert(entry.family);
        const bytes = try dense_models.glb(allocator, entry, 16);
        defer allocator.free(bytes);
        var diag = gltf.Diag{};
        var model = try gltf.parse(allocator, bytes, null, &diag);
        defer model.deinit();
        _ = try mesh_prepare.arrange(allocator, &model);
        for (model.primitives) |*primitive| {
            const levels = try mesh_levels.build(allocator, allocator, &model, primitive);
            defer mesh_levels.free(allocator, levels);
            full += primitive.mesh.indices.len / 3;
            least += if (levels.len > 0) levels[levels.len - 1].indices.len / 3 else primitive.mesh.indices.len / 3;
            for (levels) |level| for (level.indices) |index| try std.testing.expect(index < primitive.mesh.vertices.len);
        }
    }
    // A house is hundreds of boxes: nothing can go without a hole, so it stays
    // whole. Everything else comes down to a tenth or less.
    try std.testing.expect(least * 4 < full);
}

test "mesh_levels: a seam in the second layout is a seam: no level's triangle reaches across it" {
    const entry = for (dense_models.models) |entry| {
        if (entry.family == .statue) break entry;
    } else unreachable;
    const bytes = try dense_models.glb(allocator, entry, 16);
    defer allocator.free(bytes);
    var diag = gltf.Diag{};
    var model = try gltf.parse(allocator, bytes, null, &diag);
    defer model.deinit();
    // The baked shading's picture has the left half of the model in one place
    // and the right half in another, where the first layout has no seam.
    const primitive = &model.primitives[0];
    const arena = model.arena.allocator();
    const old = primitive.mesh;
    const vertices = try arena.alloc(@TypeOf(old.vertices[0]), old.indices.len);
    const indices = try arena.alloc(u32, old.indices.len);
    const laid = try arena.alloc([2]f32, old.indices.len);
    for (old.indices, indices, vertices, laid, 0..) |from, *index, *vertex, *second, at| {
        vertex.* = old.vertices[from];
        index.* = @intCast(at);
        const corners = old.indices[at / 3 * 3 ..][0..3];
        const middle = old.vertices[corners[0]].px + old.vertices[corners[1]].px + old.vertices[corners[2]].px;
        second.* = .{ vertex.py * 0.1 + @as(f32, if (middle > 0) 100 else 0), vertex.pz * 0.1 };
    }
    primitive.mesh.vertices = vertices;
    primitive.mesh.indices = indices;
    primitive.uvs1 = laid;
    primitive.skin_vertices = null;
    primitive.morph = null;
    primitive.colors = null;
    _ = try mesh_prepare.arrange(allocator, &model);
    try std.testing.expect(primitive.mesh.vertices.len * 3 < indices.len);

    const levels = try mesh_levels.build(allocator, allocator, &model, primitive);
    defer mesh_levels.free(allocator, levels);
    try std.testing.expect(levels.len >= 2);
    for (levels) |level| {
        var at: usize = 0;
        while (at < level.indices.len) : (at += 3) {
            const left = primitive.uvs1.?[level.indices[at]][0] < 50;
            for (level.indices[at + 1 ..][0..2]) |index| try std.testing.expectEqual(left, primitive.uvs1.?[index][0] < 50);
        }
    }
}

/// A project with one model in it, loaded as a live host loads it.
const Project = struct {
    tmp: std.testing.TmpDir,
    absolute: [:0]u8,

    fn init() !Project {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "assets");
        for (dense_models.models) |entry| {
            if (entry.family != .barrel) continue;
            const bytes = try dense_models.glb(allocator, entry, 16);
            defer allocator.free(bytes);
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/x.glb", .data = bytes });
            break;
        }
        return .{ .tmp = tmp, .absolute = try tmp.dir.realPathFileAlloc(std.testing.io, "assets/x.glb", allocator) };
    }

    fn deinit(self: *Project) void {
        allocator.free(self.absolute);
        self.tmp.cleanup();
    }

    fn load(self: *const Project, prepare: decode.Prepare, settings: import_settings.Settings) decode.DecodedModel {
        return decode.decodeModel(.{ .io = std.testing.io, .allocator = allocator, .prepare = prepare }, "assets/x.glb", self.absolute, settings).?;
    }

    /// The one file kept, as a path under the project.
    fn kept(self: *const Project, buffer: []u8) !?[]const u8 {
        var dir = self.tmp.dir.openDir(std.testing.io, cooked.folder, .{ .iterate = true }) catch return null;
        defer dir.close(std.testing.io);
        var entries = dir.iterate();
        const entry = try entries.next(std.testing.io) orelse return null;
        return try std.fmt.bufPrint(buffer, "{s}/{s}", .{ cooked.folder, entry.name });
    }
};

test "mesh_levels: a live host's levels are kept in .zigame and read back the same; a still makes none" {
    var project = try Project.init();
    defer project.deinit();
    var name: [128]u8 = undefined;

    var plain = project.load(.{}, .{});
    defer plain.deinit(allocator);
    var off = project.load(.{ .levels = true }, .{ .detail_levels = false });
    defer off.deinit(allocator);
    for ([_]*decode.DecodedModel{ &plain, &off }) |none| {
        for (none.model.primitives) |primitive| try std.testing.expectEqual(@as(usize, 0), primitive.levels.len);
    }
    // A shipped game makes what it was not given and writes nothing.
    var shipped = project.load(.{ .levels = true, .read_only = true }, .{});
    defer shipped.deinit(allocator);
    try std.testing.expect(shipped.model.primitives[0].levels.len > 0);
    try std.testing.expectEqual(null, try project.kept(&name));

    var first = project.load(.{ .levels = true }, .{});
    defer first.deinit(allocator);
    const path = (try project.kept(&name)).?;
    var second = project.load(.{ .levels = true }, .{});
    defer second.deinit(allocator);
    try std.testing.expect(first.model.primitives[0].levels.len >= 3);
    for (first.model.primitives, second.model.primitives) |made, read| {
        try std.testing.expectEqual(made.levels.len, read.levels.len);
        for (made.levels, read.levels) |a, b| {
            try std.testing.expectEqual(a.err, b.err);
            try std.testing.expectEqualSlices(u32, a.indices, b.indices);
        }
    }
    // The full mesh, which physics and picking read, is the same either way.
    for (plain.model.primitives, first.model.primitives) |a, b| try std.testing.expectEqualSlices(u32, a.mesh.indices, b.mesh.indices);

    // It really was read: a kept file that says otherwise is believed, as
    // long as it fits the mesh.
    const store = cooked.Store.of(.{ .io = std.testing.io, .allocator = allocator }, "assets/x.glb", project.absolute).?;
    const other = try mesh_levels.pack(allocator, &.{.{ .indices = &.{ 0, 1, 2 }, .err = 0.5 }});
    defer allocator.free(other);
    store.keep(allocator, path[cooked.folder.len + 1 ..][0..32].*, other);
    var third = project.load(.{ .levels = true }, .{});
    defer third.deinit(allocator);
    var told = false;
    for (third.model.primitives) |primitive| told = told or (primitive.levels.len == 1 and primitive.levels[0].err == 0.5);
    try std.testing.expect(told);
}

test "mesh_levels: a kept file that does not fit the mesh is refused" {
    const vertices: [3]@import("../scene/mesh/mesh.zig").Vertex = @splat(std.mem.zeroes(@import("../scene/mesh/mesh.zig").Vertex));
    const primitive = gltf.Primitive{ .name = "", .mesh = .{ .allocator = allocator, .vertices = @constCast(&vertices), .indices = &.{ 0, 1, 2, 2, 1, 0, 0, 1, 2 } }, .transform = undefined, .material = null };
    const Case = struct { levels: []const mesh_levels.Level, fits: bool };
    const nan = std.math.nan(f32);
    for ([_]Case{
        .{ .levels = &.{}, .fits = true },
        .{ .levels = &.{ .{ .indices = &.{ 0, 1, 2, 2, 1, 0 }, .err = 0.1 }, .{ .indices = &.{ 2, 1, 0 }, .err = 0.2 } }, .fits = true },
        .{ .levels = &.{.{ .indices = &.{ 0, 1, 3 }, .err = 0.1 }}, .fits = false },
        .{ .levels = &.{.{ .indices = &.{ 0, 1 }, .err = 0.1 }}, .fits = false },
        .{ .levels = &.{.{ .indices = &.{}, .err = 0.1 }}, .fits = false },
        .{ .levels = &.{.{ .indices = &.{ 0, 1, 2 }, .err = nan }}, .fits = false },
        .{ .levels = &.{.{ .indices = &.{ 0, 1, 2 }, .err = -1 }}, .fits = false },
        .{ .levels = &.{ .{ .indices = &.{ 0, 1, 2 }, .err = 0.1 }, .{ .indices = &.{ 0, 1, 2 }, .err = 0.1 } }, .fits = false },
        .{ .levels = &.{.{ .indices = &.{ 0, 1, 2, 2, 1, 0, 0, 1, 2 }, .err = 0.1 }}, .fits = false },
    }) |case| {
        const bytes = try mesh_levels.pack(allocator, case.levels);
        defer allocator.free(bytes);
        const levels = try mesh_levels.unpack(allocator, bytes, &primitive);
        defer if (levels) |list| mesh_levels.free(allocator, list);
        try std.testing.expectEqual(case.fits, levels != null);
        for (0..bytes.len) |length| {
            const cut = try mesh_levels.unpack(allocator, bytes[0..length], &primitive);
            try std.testing.expectEqual(null, cut);
        }
        const long = try std.mem.concat(allocator, u8, &.{ bytes, "x" });
        defer allocator.free(long);
        try std.testing.expectEqual(null, try mesh_levels.unpack(allocator, long, &primitive));
    }
}
