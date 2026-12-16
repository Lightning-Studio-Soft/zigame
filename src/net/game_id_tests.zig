//! The game identity is the game's content, never the copy's: two people's
//! copies of one example, each named by its maker, are one game; another
//! example, or the same one with its scene changed, is not.
const std = @import("std");
const game_id = @import("game_id.zig");
const ops_mod = @import("../ops/ops.zig");

const Project = ops_mod.Project;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

const Copies = struct {
    tmp: std.testing.TmpDir,
    base: []u8,

    fn init() !Copies {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        return .{ .tmp = tmp, .base = try allocator.dupe(u8, buffer[0..len]) };
    }

    fn deinit(self: *Copies) void {
        allocator.free(self.base);
        self.tmp.cleanup();
    }

    /// `zigame new <folder> --example <template> --name <name>`, answering
    /// the copy's identity with its default scene open.
    fn make(self: *Copies, folder: []const u8, template: []const u8, name: []const u8) !u64 {
        const root = try std.fs.path.join(allocator, &.{ self.base, folder });
        defer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, name, .{ .git = false });
        defer project.deinit();
        return game_id.compute(allocator, std.testing.io, root, project.defaultScenePath());
    }

    fn path(self: *Copies, folder: []const u8, relative: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.base, folder, relative });
    }
};

test "two copies of one example, named by the people who made them, are one game" {
    var copies = try Copies.init();
    defer copies.deinit();
    const mine = try copies.make("mine", "afterimage", "My Afterimage");
    const theirs = try copies.make("theirs", "afterimage", "fight-night");
    try expectEqual(mine, theirs);
}

test "another example is another game" {
    var copies = try Copies.init();
    defer copies.deinit();
    const fight = try copies.make("fight", "afterimage", "game");
    const world = try copies.make("world", "seedworld", "game");
    try expect(fight != world);
}

test "a copy whose scene or manifest changed is another game; its manifest's layout is not" {
    var copies = try Copies.init();
    defer copies.deinit();
    const original = try copies.make("original", "afterimage", "one");
    _ = try copies.make("edited", "afterimage", "two");
    const edited_root = try std.fs.path.join(allocator, &.{ copies.base, "edited" });
    defer allocator.free(edited_root);
    const cwd = std.Io.Dir.cwd();

    // The same manifest written with other whitespace: the same game.
    const manifest_path = try copies.path("edited", "project.json");
    defer allocator.free(manifest_path);
    const manifest = try cwd.readFileAlloc(std.testing.io, manifest_path, allocator, .limited(1 << 20));
    defer allocator.free(manifest);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, manifest, .{});
    defer parsed.deinit();
    var compact: std.Io.Writer.Allocating = .init(allocator);
    defer compact.deinit();
    try std.json.Stringify.value(parsed.value, .{}, &compact.writer);
    try cwd.writeFile(std.testing.io, .{ .sub_path = manifest_path, .data = compact.written() });
    try expectEqual(original, game_id.compute(allocator, std.testing.io, edited_root, "scenes/main.json"));

    // Any other key of the manifest counts (a rebound action, a theme): another game.
    try parsed.value.object.put(allocator, "theme", .{ .string = "pixel" });
    compact.clearRetainingCapacity();
    try std.json.Stringify.value(parsed.value, .{}, &compact.writer);
    try cwd.writeFile(std.testing.io, .{ .sub_path = manifest_path, .data = compact.written() });
    const retuned = game_id.compute(allocator, std.testing.io, edited_root, "scenes/main.json");
    try expect(retuned != original);

    // Put the manifest back, then change the scene by one byte: another game.
    try cwd.writeFile(std.testing.io, .{ .sub_path = manifest_path, .data = manifest });
    try expectEqual(original, game_id.compute(allocator, std.testing.io, edited_root, "scenes/main.json"));
    const scene_path = try copies.path("edited", "scenes/main.json");
    defer allocator.free(scene_path);
    const scene = try cwd.readFileAlloc(std.testing.io, scene_path, allocator, .limited(4 << 20));
    defer allocator.free(scene);
    const changed = try std.mem.concat(allocator, u8, &.{ scene, " " });
    defer allocator.free(changed);
    try cwd.writeFile(std.testing.io, .{ .sub_path = scene_path, .data = changed });
    try expect(game_id.compute(allocator, std.testing.io, edited_root, "scenes/main.json") != original);
}
