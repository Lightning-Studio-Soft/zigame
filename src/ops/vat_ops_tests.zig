//! `bake_vat` through a Session (docs/SCALE.md → "Vertex animation"): the
//! report of a real model's bake, and every refusal in a sentence.
const std = @import("std");
const ops_mod = @import("ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        try tmp.dir.createDirPath(std.testing.io, "proj/assets");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "proj/assets/fox.glb", .data = @embedFile("../assets/fixtures/Fox.glb") });
        const session = try Session.open(allocator, std.testing.io, root);
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

test "bake_vat reports a model's bake: vertices, each clip's frames, the bytes and the box, writing nothing" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const result = try ops.bakeVat(allocator, .{ .model = "assets/fox.glb", .clips = "Walk, Survey" });
    defer Session.freeBakeVat(allocator, result);
    try expectEqual(@as(u32, 1728), result.vertices);
    try expectEqual(@as(usize, 2), result.clips.len);
    try std.testing.expectEqualStrings("Walk", result.clips[0].name);
    try std.testing.expectEqualStrings("Survey", result.clips[1].name);
    // Walk is 0.708 s: 22 frames at 30 a second, then Survey's.
    try expectEqual(@as(u32, 22), result.clips[0].frames);
    try expectEqual(@as(u32, 22), result.clips[1].first);
    try expectEqual(result.clips[0].frames + result.clips[1].frames, result.frames);
    try expectEqual(@as(u64, result.frames) * result.vertices * 32, result.bytes);
    try expect(result.bounds_max[1] > result.bounds_min[1]);
    try expectEqual(@as(f32, 30), result.fps);
    // Every clip, at another rate.
    const all = try ops.bakeVat(allocator, .{ .model = "assets/fox.glb", .fps = 10 });
    defer Session.freeBakeVat(allocator, all);
    try expectEqual(@as(usize, 3), all.clips.len);
    // In the file's order (Survey, Walk, Run); Walk's 0.708 s at 10 a second.
    try std.testing.expectEqualStrings("Walk", all.clips[1].name);
    try expectEqual(@as(u32, 8), all.clips[1].frames);
    // Nothing was written beside the model.
    var assets = try fixture.tmp.dir.openDir(std.testing.io, "proj/assets", .{ .iterate = true });
    defer assets.close(std.testing.io);
    var entries = assets.iterate();
    while (try entries.next(std.testing.io)) |entry| try expect(!std.mem.endsWith(u8, entry.name, ".vat"));
}

test "bake_vat refuses a model outside assets/, a missing file, a clip the file lacks and a rate out of range" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    try expectError(error.NotFound, ops.bakeVat(allocator, .{ .model = "../fox.glb" }));
    try expectError(error.NotFound, ops.bakeVat(allocator, .{ .model = "assets/wolf.glb" }));
    try expectError(error.NotFound, ops.bakeVat(allocator, .{ .model = "assets/fox.glb", .clips = "Gallop" }));
    try expectError(error.InvalidField, ops.bakeVat(allocator, .{ .model = "assets/fox.glb", .fps = 0 }));
}
