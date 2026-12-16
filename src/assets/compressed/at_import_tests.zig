//! `at_import.zig`: where a model is, what it holds, and its plain copy as a
//! `.gltf` with a `.bin`. The doors are tested in `ops/packed_import_tests.zig`.
const std = @import("std");
const at_import = @import("at_import.zig");
const gltf = @import("../gltf.zig");
const model_convert = @import("../model_convert.zig");
const project_mod = @import("../../project/project.zig");
const blocking_io = @import("../../util/blocking_io.zig");

const testing = std.testing;
const allocator = testing.allocator;
const plain_glb = @embedFile("fixtures/models/plain.glb");
const draco_glb = @embedFile("fixtures/models/draco_webp_bones.glb");
const meshopt_glb = @embedFile("fixtures/models/meshopt_copies.glb");

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    project: project_mod.Project,

    fn init() !Fixture {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const base = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
        const root = try std.fs.path.join(arena.allocator(), &.{ base, "game" });
        const project = try project_mod.Project.createWithOptions(allocator, root, "empty", "game", .{ .git = false });
        return .{ .tmp = tmp, .arena = arena, .root = root, .project = project };
    }

    fn deinit(self: *Fixture) void {
        self.project.deinit();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn path(self: *Fixture, rel: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), &.{ self.root, rel });
    }
};

test "packed_import files: what is inside the project, and what is not" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    try fixture.project.writeFile("assets/props/box.glb", plain_glb);
    const outside = try std.fs.path.join(arena, &.{ std.fs.path.dirname(fixture.root).?, "game2.glb" });
    const io = blocking_io.io();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = outside, .data = plain_glb });
    for ([_][]const u8{ try fixture.path("assets/props/box.glb"), "assets/props/box.glb", try fixture.path("assets/../assets/props/box.glb") }) |path| {
        const found = (try at_import.within(arena, &fixture.project, path)) orelse return error.TestExpectedInside;
        try testing.expectEqualStrings("assets/props/box.glb", found);
    }
    for ([_][]const u8{ outside, try fixture.path("assets/props/none.glb"), "assets/props/none.glb", "assets/../../game2.glb", "props/box.glb", "" }) |path| {
        try testing.expectEqual(null, try at_import.within(arena, &fixture.project, path));
    }
    // A link in the project to a file outside it is not the project's file.
    std.Io.Dir.cwd().symLink(io, outside, try fixture.path("assets/props/link.glb"), .{}) catch return;
    try testing.expectEqual(null, try at_import.within(arena, &fixture.project, "assets/props/link.glb"));
}

test "packed_import files: a file that can't be opened is left for the engine's reader" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var diag = gltf.Diag{};
    // Nested deeper than the rewrite follows, and nothing in it is packed.
    const deep = "{\"asset\":{\"version\":\"2.0\",\"extras\":" ++ @as([100]u8, @splat('[')) ++ @as([100]u8, @splat(']')) ++ "}}";
    for ([_][]const u8{ deep, "{", "", draco_glb[0 .. draco_glb.len - 2000] }) |bytes| {
        try testing.expectEqual(null, try at_import.plain(arena.allocator(), bytes, null, &diag));
    }
}

test "packed_import files: a .gltf stays one, with its data beside it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    var diag = gltf.Diag{};
    const made = (try at_import.plain(arena, draco_glb, null, &diag)).?;
    try at_import.replace(allocator, &fixture.project, "assets/props/big robot.gltf", made.glb);
    try testing.expect(fixture.project.exists("assets/props/big robot.plain.bin"));
    var want = try gltf.parse(allocator, made.glb, null, null);
    defer want.deinit();
    var got = try gltf.loadFile(allocator, try fixture.path("assets/props/big robot.gltf"), null);
    defer got.deinit();
    try testing.expectEqual(want.triangleCount(), got.triangleCount());
    try testing.expectEqual(want.bounds(), got.bounds());
    try testing.expectEqual(want.animations.len, got.animations.len);
}

test "packed_import files: a file on disk says what it holds from its JSON alone" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.project.writeFile("assets/a.glb", draco_glb);
    try fixture.project.writeFile("assets/b.glb", meshopt_glb);
    try fixture.project.writeFile("assets/c.glb", plain_glb);
    try fixture.project.writeFile("assets/d.glb", draco_glb[0..100]);
    try fixture.project.writeFile("assets/e.glb", "glTF");
    for ([_][]const u8{ "a", "b", "c", "d", "e", "none" }, [_][]const u8{ "Draco geometry, WebP textures and more than four bones to a vertex", "meshopt buffers and instanced meshes", "", "", "", "" }) |name, want| {
        var buffer: [128]u8 = undefined;
        const found = try at_import.lookAt(allocator, testing.io, try fixture.path(try std.fmt.bufPrint(&buffer, "assets/{s}.glb", .{name})));
        var text: [256]u8 = undefined;
        try testing.expectEqualStrings(want, if (found.any()) try std.fmt.bufPrint(&text, "{f}", .{found}) else "");
    }
}
