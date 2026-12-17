//! The edit trail on a real Session (`edit_trail_ops.zig`): a file saved on
//! disk is on it, one written while the agent acts is not, the `edit_trail` op
//! answers it, and the next Session of the copy reads it back from
//! `.zigame/edit-trail.jsonl`.
const std = @import("std");
const ops_mod = @import("ops.zig");
const edit_trail_ops = @import("edit_trail_ops.zig");
const edit_trail = @import("edit_trail.zig");
const project_mod = @import("../project/project.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn open() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "empty", "Trail", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, io, root);
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, rel: []const u8, data: []const u8) !void {
        try self.session.project.writeFile(rel, data);
    }

    /// Two watcher scans (seen, then stable), then frames until the change
    /// is judged: once the slack after it has passed (`EditTrail.settle`).
    fn sync(self: *Fixture) !void {
        const watcher = self.session.watcher orelse return;
        watcher.scanOnce();
        watcher.scanOnce();
        _ = self.session.pump();
        while (self.session.edit_trail.waitingCount() > 0) {
            try std.Io.sleep(io, .fromMilliseconds(10), .awake);
            _ = self.session.pump();
        }
    }

    fn trailJson(self: *Fixture) ![]u8 {
        return self.session.ops().editTrail(allocator, .{});
    }
};

test "edit trail ops: a script saved on disk is on the trail; one written while the agent acts is the agent's and is not" {
    var fixture = try Fixture.open();
    defer fixture.deinit();
    if (fixture.session.watcher == null) return error.SkipZigTest;

    try fixture.write("scripts/coin.lua", "return {}\n");
    try fixture.sync();
    // The agent's call is running while it writes its own file.
    const trail = &fixture.session.edit_trail;
    const call = trail.agentBegin(0, edit_trail_ops.nowMs(io));
    try fixture.write("scripts/fox.lua", "return {}\n");
    try fixture.sync();
    trail.agentEnd(call, edit_trail_ops.nowMs(io));

    const answer = try fixture.trailJson();
    defer allocator.free(answer);
    try expect(contains(answer, "\"what\":\"created scripts/coin.lua on disk\""));
    try expect(contains(answer, "\"by\":\"disk\""));
    try expect(!contains(answer, "fox.lua"));
}

test "edit trail ops: the person's edits are kept in .zigame/edit-trail.jsonl and the copy's next session reads them back" {
    var fixture = try Fixture.open();
    defer fixture.deinit();
    edit_trail_ops.recordPerson(fixture.session, .{ .key = 4, .entity = 3, .name = "Coin", .component = "Pickup", .field = "value", .old = "5", .new = "10" });
    edit_trail_ops.recordPerson(fixture.session, .{ .caption = "Set Coin Pickup.value to 10", .key = 4 });
    try fixture.session.ops().setPlayState(.playing);
    edit_trail_ops.recordPerson(fixture.session, .{ .caption = "Renamed Crate to Box" });
    try fixture.session.ops().setPlayState(.stopped);
    edit_trail_ops.save(fixture.session);

    const bytes = try fixture.session.project.readFile(allocator, edit_trail.EditTrail.file_name, 1 << 20);
    defer allocator.free(bytes);
    try expect(contains(bytes, "\"caption\":\"Set Coin Pickup.value to 10\""));
    try expect(contains(bytes, "\"playing\":true"));

    const again = try Session.open(allocator, io, fixture.root);
    defer again.deinit();
    const answer = try again.ops().editTrail(allocator, .{});
    defer allocator.free(answer);
    try expect(contains(answer, "\"what\":\"changed Coin Pickup.value 5 -> 10\""));
    try expect(contains(answer, "\"what\":\"Renamed Crate to Box (while playing)\""));
    // What the last session kept was the last agent's to hear, not this one's.
    try expect(!again.edit_trail.hasUntold());
    // `since` reads only what came after.
    const later = try again.ops().editTrail(allocator, .{ .since = 1 });
    defer allocator.free(later);
    try expect(!contains(later, "Coin"));
    try expect(contains(later, "Renamed Crate"));
}

test "edit trail ops: a shipped game's read-only project writes no trail file" {
    var fixture = try Fixture.open();
    defer fixture.deinit();
    fixture.session.project.side_files = false;
    edit_trail_ops.recordPerson(fixture.session, .{ .caption = "Renamed Crate to Box" });
    edit_trail_ops.save(fixture.session);
    fixture.session.project.side_files = true;
    try expectEqual(error.FileNotFound, fixture.session.project.readFile(allocator, edit_trail.EditTrail.file_name, 1 << 20));
}
