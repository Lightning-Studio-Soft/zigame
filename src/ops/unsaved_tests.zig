//! A save that fails keeps why (`unsaved.zig`, `scene_guard.zig`) and leaves
//! the scene file that was there; and what closing the editor writes
//! (`checkpoint_ops.saveForClosing`).
const std = @import("std");
const builtin = @import("builtin");
const ops = @import("ops.zig");
const unsaved = @import("unsaved.zig");
const scene_guard = @import("scene_guard.zig");
const scene_ops = @import("scene_ops.zig");
const checkpoint_ops = @import("checkpoint_ops.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

const main_scene = "scenes/main.json";

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,

    fn open() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
        var made = try ops.Project.createWithOptions(allocator, root, "empty", "Unsaved", .{ .git = false });
        made.deinit();
        const session = try ops.Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.tmp.cleanup();
    }

    fn add(self: *Fixture, name: []const u8) !void {
        _ = try self.session.ops().spawn(.{ .name = name });
    }

    fn read(self: *Fixture, path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, path, allocator, .limited(1 << 22));
    }

    fn holds(self: *Fixture, path: []const u8, name: []const u8) !bool {
        const text = try self.read(path);
        defer allocator.free(text);
        return std.mem.indexOf(u8, text, name) != null;
    }

    /// Put a folder where the scene's file is, so nothing can be written
    /// there; `unblock` puts the file back as it was.
    fn block(self: *Fixture, path: []const u8) ![]u8 {
        const text = try self.read(path);
        errdefer allocator.free(text);
        try self.tmp.dir.deleteFile(io, path);
        try self.tmp.dir.createDirPath(io, path);
        return text;
    }

    fn unblock(self: *Fixture, path: []const u8, text: []u8) !void {
        defer allocator.free(text);
        try self.tmp.dir.deleteDir(io, path);
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = text });
    }
};

test "a disk that fills up in the middle of a save leaves the scene that was there, and says the disk is full" {
    // A file-size limit stops the write as a full disk does, with EFBIG for
    // ENOSPC (`util/copy_file_tests.zig`).
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try Fixture.open();
    defer fixture.deinit();
    const before = try fixture.read(main_scene);
    defer allocator.free(before);
    try fixture.add("One more");

    const posix = std.posix;
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    var previous_action: posix.Sigaction = undefined;
    posix.sigaction(.XFSZ, &ignore, &previous_action);
    defer posix.sigaction(.XFSZ, &previous_action, null);
    const previous_limit = try posix.getrlimit(.FSIZE);
    try posix.setrlimit(.FSIZE, .{ .cur = 100, .max = previous_limit.max });
    const result = fixture.session.ops().saveScene(main_scene);
    try posix.setrlimit(.FSIZE, previous_limit);

    try std.testing.expectError(error.IoFailed, result);
    const after = try fixture.read(main_scene);
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    const why = scene_guard.unsaved(fixture.session) orelse return error.NothingKept;
    try expectEqualStrings(main_scene, why.path());
    try expectEqualStrings("Its file is too big for this disk.", why.reason());
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("The disk is full.", unsaved.words(error.NoSpaceLeft, &buffer));

    // The next save that works is the end of it.
    try fixture.session.ops().saveScene(main_scene);
    try expect(scene_guard.unsaved(fixture.session) == null);
    try expect(try fixture.holds(main_scene, "One more"));
}

test "a scene file that is a link is saved through it, and stays a link" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture = try Fixture.open();
    defer fixture.deinit();
    try fixture.tmp.dir.rename("scenes/main.json", fixture.tmp.dir, "elsewhere.json", io);
    try fixture.tmp.dir.symLink(io, "../elsewhere.json", "scenes/main.json", .{});
    try @import("prefab_ops.zig").writeSceneBytes(io, try pathIn(&fixture, main_scene), "through the link");
    const text = try fixture.read("elsewhere.json");
    defer allocator.free(text);
    try expectEqualStrings("through the link", text);
}

var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;

fn pathIn(fixture: *Fixture, name: []const u8) ![]const u8 {
    return std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ fixture.session.project.root, name });
}

test "a hand edit whose scene cannot take it is kept as not saved; an agent's own half-written file is not" {
    var fixture = try Fixture.open();
    defer fixture.deinit();
    const text = try fixture.block(main_scene);
    try fixture.add("Made by hand");
    // An agent's checkpoint leaves the file as it is and goes on.
    _ = try checkpoint_ops.saveOpenScene(fixture.session);
    try expect(scene_guard.unsaved(fixture.session) == null);
    try expect(checkpoint_ops.saveForClosing(fixture.session, false));
    try expect(scene_guard.unsaved(fixture.session) == null);
    // A person's edit has nowhere else to be.
    try expect(!checkpoint_ops.saveForClosing(fixture.session, true));
    try expectEqualStrings("Its file could not be read, and saving would replace it.", scene_guard.unsaved(fixture.session).?.reason());
    try fixture.unblock(main_scene, text);
    try expect(checkpoint_ops.saveForClosing(fixture.session, true));
    try expect(scene_guard.unsaved(fixture.session) == null);
    try expect(try fixture.holds(main_scene, "Made by hand"));
}

test "with several scenes loaded, closing saves every one it can and says which it could not" {
    var fixture = try Fixture.open();
    defer fixture.deinit();
    const second = "scenes/second.json";
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = second, .data = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"In the second\",\"parent\":null,\"components\":{}}]}" });
    _ = try scene_ops.loadAdditive(fixture.session, second);
    try fixture.add("In the first");
    const text = try fixture.block(second);
    try expect(!checkpoint_ops.saveForClosing(fixture.session, true));
    try expectEqualStrings(second, scene_guard.unsaved(fixture.session).?.path());
    try expect(try fixture.holds(main_scene, "In the first"));
    try fixture.unblock(second, text);
    try expect(checkpoint_ops.saveForClosing(fixture.session, true));
    try expect(try fixture.holds(second, "In the second"));
}

test "what was made with no scene file open is not saved, and closing says so" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var made = try ops.Project.createWithOptions(allocator, root, "empty", "Unsaved", .{ .git = false });
    made.deinit();
    const session = try ops.Session.open(allocator, io, root);
    defer session.deinit();
    _ = try session.ops().spawn(.{ .name = "Nowhere to go" });
    try expect(!checkpoint_ops.saveForClosing(session, true));
    try expectEqualStrings("It has no scene file to go to.", scene_guard.unsaved(session).?.reason());
    // A project opened to be read only has nothing to write.
    session.project.side_files = false;
    try expect(checkpoint_ops.saveForClosing(session, true));
}

test "a scene no longer open is nobody's unsaved work" {
    var fixture = try Fixture.open();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "scenes/other.json", .data = "{\"zigame_scene\":1,\"entities\":[]}" });
    fixture.session.scene_files.unsaved.noteError(main_scene, error.NoSpaceLeft);
    try expect(scene_guard.unsaved(fixture.session) != null);
    try fixture.session.ops().loadScene("scenes/other.json");
    try expect(scene_guard.unsaved(fixture.session) == null);
}
