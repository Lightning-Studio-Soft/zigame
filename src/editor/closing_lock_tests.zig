//! The closing lock between two editors, each a `closing_lock` caller here:
//! a file lock is per open file, so one process stands for both.
const std = @import("std");
const closing_lock = @import("closing_lock.zig");
const Project = @import("../project/project.zig").Project;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: []u8,
    project: Project,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        return .{ .tmp = tmp, .root = root, .project = try Project.createWithOptions(allocator, root, "empty", "Closing", .{ .git = false }) };
    }

    fn deinit(self: *Fixture) void {
        self.project.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// Lets go of the lock once somebody has waited for it a while.
const Closer = struct {
    lock: *closing_lock.Lock,

    fn run(self: Closer) void {
        std.Io.sleep(io, .fromMilliseconds(400), .awake) catch {};
        self.lock.release();
    }
};

test "a project no zigame is closing is opened at once, with nothing said" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const first = closing_lock.waitFor(allocator, io, fixture.root, closing_lock.wait_ms);
    try testing.expect(!first.gave_up and first.sentence() == null);
    // One that closed it earlier left the file, not the lock.
    var lock: closing_lock.Lock = .take(allocator, io, &fixture.project);
    try testing.expect(lock.file != null);
    lock.release();
    const second = closing_lock.waitFor(allocator, io, fixture.root, closing_lock.wait_ms);
    try testing.expect(!second.gave_up);
}

test "a zigame opening a project another is closing waits until it is closed, and the chat says so" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var lock: closing_lock.Lock = .take(allocator, io, &fixture.project);
    const thread = try std.Thread.spawn(.{}, Closer.run, .{Closer{ .lock = &lock }});
    // Far past the closer's time: only a lock that is let go ends this.
    const waited = closing_lock.waitFor(allocator, io, fixture.root, 10 * 60 * 1000);
    thread.join();
    try testing.expect(!waited.gave_up);
    try testing.expect(waited.ms >= 300);
    try testing.expect(std.mem.indexOf(u8, waited.sentence().?, "waited for it") != null);
}

test "one that never finishes closing is waited for only so long" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var lock: closing_lock.Lock = .take(allocator, io, &fixture.project);
    defer lock.release();
    const waited = closing_lock.waitFor(allocator, io, fixture.root, 60);
    try testing.expect(waited.gave_up);
    try testing.expect(std.mem.indexOf(u8, waited.sentence().?, "still closing") != null);
}
