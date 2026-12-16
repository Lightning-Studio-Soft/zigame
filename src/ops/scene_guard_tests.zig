//! A scene file nobody could read is never written over (`scene_guard.zig`):
//! through `save_scene`, a checkpoint, an additive scene and a repaired file.
const std = @import("std");
const ops_mod = @import("ops.zig");
const scene_guard = @import("scene_guard.zig");
const scene_ops = @import("scene_ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const main_scene = "scenes/main.json";

/// Two entities, and what a newer zigame or a slip of the hand puts there.
const good =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Ground","parent":null,"components":{"Transform":{"position":[0,-1,0]}}},
    \\{"id":1,"name":"Crate","parent":null,"components":{"Transform":{"position":[0,1,0]}}}
    \\]}
;
const unreadable = [_][]const u8{
    // One mistyped field.
    \\{"zigame_scene":1,"entities":[{"id":0,"name":"Ground","parent":null,"components":{"Transform":{"positoin":[0,-1,0]}}}]}
    ,
    // A component this engine does not have.
    \\{"zigame_scene":1,"entities":[{"id":0,"name":"Hero","parent":null,"components":{"FutureSkills":{}}}]}
    ,
    // A later scene format.
    \\{"zigame_scene":2,"entities":[]}
    ,
    // Cut short.
    \\{"zigame_scene":1,"entities":[
    ,
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    /// A project whose start scene holds `scene`, opened as the editor opens
    /// it: a scene that does not load leaves an empty world.
    fn open(scene: []const u8, options: struct { git: bool = false, engine: ?[]const u8 = null }) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        {
            var project = try Project.createWithOptions(allocator, root, "empty", "Guarded", .{ .git = options.git });
            defer project.deinit();
            try project.writeFile(main_scene, scene);
            if (options.engine) |engine| try project.setManifestKey(allocator, "engine", engine);
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        session.loadDefaultScene() catch {};
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn close(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, path: []const u8, text: []const u8) !void {
        try self.session.project.writeFile(path, text);
    }

    fn expectOnDisk(self: *Fixture, path: []const u8, text: []const u8) !void {
        const held = try self.session.project.readFile(allocator, path, 1 << 20);
        defer allocator.free(held);
        try expectEqualStrings(text, held);
    }

    fn syncFromDisk(self: *Fixture) void {
        const watcher = self.session.watcher.?;
        watcher.scanOnce();
        watcher.scanOnce();
        _ = self.session.pump();
    }
};

test "scene guard: a scene that did not load is never saved over" {
    for (unreadable) |text| {
        var fixture = try Fixture.open(text, .{});
        defer fixture.close();
        _ = try fixture.session.ops().spawn(.{ .name = "Added", .components_json = "{\"Transform\":{}}" });
        try expectError(error.InvalidField, fixture.session.ops().saveScene(main_scene));
        try fixture.expectOnDisk(main_scene, text);

        // Another name is the way to keep what is open here.
        try fixture.session.ops().saveScene("scenes/kept.json");
        try expect(fixture.session.project.exists("scenes/kept.json"));
        try fixture.expectOnDisk(main_scene, text);
    }
}

test "scene guard: the refusal names the file and what is wrong in it" {
    var fixture = try Fixture.open(unreadable[0], .{});
    defer fixture.close();
    var refusal = scene_guard.Refusal{};
    try expect(try scene_guard.refuses(fixture.session, main_scene, &refusal));
    try expect(std.mem.indexOf(u8, refusal.text(), main_scene) != null);
    try expect(std.mem.indexOf(u8, refusal.text(), "positoin") != null);
    var buffer: [256]u8 = undefined;
    try expect(std.mem.indexOf(u8, scene_guard.openingNote(fixture.session, &buffer).?, main_scene) != null);
}

test "scene guard: repaired on disk, the scene opens and saves again" {
    var fixture = try Fixture.open(unreadable[0], .{});
    defer fixture.close();
    fixture.syncFromDisk();
    _ = try fixture.session.ops().spawn(.{ .name = "Added", .components_json = "{}" });
    try fixture.write(main_scene, good);
    // Before the watcher has seen it the file reads well, and the world here
    // still did not come from it.
    try expectError(error.InvalidField, fixture.session.ops().saveScene(main_scene));
    try fixture.expectOnDisk(main_scene, good);

    fixture.syncFromDisk();
    try expectEqual(@as(usize, 2), fixture.session.world.entityCount());
    _ = try fixture.session.ops().spawn(.{ .name = "Added", .components_json = "{}" });
    try fixture.session.ops().saveScene(main_scene);
    try fixture.session.ops().loadScene(main_scene);
    try expectEqual(@as(usize, 3), fixture.session.world.entityCount());
}

test "scene guard: a file broken under an open scene is kept, and fixing it lets the save through" {
    var fixture = try Fixture.open(good, .{});
    defer fixture.close();
    try fixture.write(main_scene, unreadable[0]);
    try expectError(error.InvalidField, fixture.session.ops().saveScene(main_scene));
    try fixture.expectOnDisk(main_scene, unreadable[0]);
    try fixture.write(main_scene, good);
    try fixture.session.ops().saveScene(main_scene);
    // Nothing to lose in a missing or an empty file.
    try fixture.write(main_scene, "\n");
    try fixture.session.ops().saveScene(main_scene);
}

test "scene guard: one of several loaded scenes that breaks is kept, the others are saved" {
    var fixture = try Fixture.open(good, .{});
    defer fixture.close();
    try fixture.write("scenes/level.json", good);
    _ = try scene_ops.loadAdditive(fixture.session, "scenes/level.json");
    try fixture.write("scenes/level.json", unreadable[1]);
    try expectError(error.InvalidField, fixture.session.ops().saveScene("scenes/level.json"));
    try fixture.expectOnDisk("scenes/level.json", unreadable[1]);
    try fixture.session.ops().saveScene(main_scene);
}

test "scene guard: a checkpoint commits an unreadable scene as it is" {
    const git = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return error.SkipZigTest;
    allocator.free(git.stdout);
    allocator.free(git.stderr);
    var fixture = try Fixture.open(good, .{ .git = true });
    defer fixture.close();
    try fixture.write(main_scene, unreadable[0]);
    const made = try fixture.session.ops().checkpoint(allocator, .{ .summary = "half an edit" });
    defer Session.freeCheckpointResult(allocator, made);
    try expect(made.commit.len > 0);
    try fixture.expectOnDisk(main_scene, unreadable[0]);
}

test "scene guard: a newer zigame's project says so, an older one's does not" {
    var buffer: [256]u8 = undefined;
    try expect(scene_guard.newerEngineNote("99.1.0", &buffer) != null);
    try expect(std.mem.indexOf(u8, scene_guard.newerEngineNote("99.1.0", &buffer).?, "99.1.0") != null);
    for ([_][]const u8{ "0.9.0", @import("../version.zig").engine, "", "not a version" }) |engine| {
        try expectEqual(@as(?[]const u8, null), scene_guard.newerEngineNote(engine, &buffer));
    }
    var fixture = try Fixture.open(good, .{ .engine = "\"99.1.0\"" });
    defer fixture.close();
    try expect(std.mem.indexOf(u8, scene_guard.openingNote(fixture.session, &buffer).?, "99.1.0") != null);
    // What it can read it still saves, and the project keeps its engine.
    try fixture.session.ops().saveScene(main_scene);
    try expectEqualStrings("99.1.0", fixture.session.project.manifest().engine);
}
