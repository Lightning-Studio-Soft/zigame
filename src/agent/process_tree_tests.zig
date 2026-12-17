//! `ProcessTree` against a child that starts another process: a `sh` script
//! whose `sleep` runs in a process of its own on POSIX; on Windows PowerShell
//! run by a `.cmd`, as npm's shims run node.
const std = @import("std");
const builtin = @import("builtin");
const process_tree = @import("process_tree.zig");

const testing = std.testing;
const expect = testing.expect;
const is_windows = builtin.os.tag == .windows;

/// A child in a scratch folder that, unless its whole tree ends first,
/// writes `survived` there `seconds` later from a process it started.
const StandIn = struct {
    tmp: testing.TmpDir,
    child: std.process.Child,
    tree: process_tree.ProcessTree,

    /// Whether the child waits for the process it started, or ends at once.
    const Shape = enum { waits, leaves };

    fn start(comptime seconds: []const u8, comptime shape: Shape) !StandIn {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const name = if (is_windows) "stand-in.cmd" else "stand-in";
        if (is_windows) {
            try tmp.dir.writeFile(testing.io, .{ .sub_path = "stand-in.ps1", .data = "Start-Sleep -Seconds " ++ seconds ++ "\r\nSet-Content -Path survived -Value x\r\n" });
            try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = switch (shape) {
                .waits => "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0stand-in.ps1\"\r\n",
                .leaves => "@start \"\" /b powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0stand-in.ps1\"\r\n",
            } });
        } else {
            try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "#!/bin/sh\n(sleep " ++ seconds ++ "; echo > survived) &\n" ++ switch (shape) {
                .waits => "wait\n",
                .leaves => "",
            } });
            try tmp.dir.setFilePermissions(testing.io, name, @fromBackingInt(@intCast(0o755)), .{});
        }
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path_len = try tmp.dir.realPathFile(testing.io, name, &path_buffer);
        var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cwd_len = try tmp.dir.realPath(testing.io, &cwd_buffer);
        var child = try std.process.spawn(testing.io, .{
            .argv = &.{path_buffer[0..path_len]},
            .cwd = .{ .path = cwd_buffer[0..cwd_len] },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .create_no_window = true,
            .pgid = process_tree.spawn_pgid,
            .start_suspended = process_tree.start_suspended,
        });
        const tree = process_tree.ProcessTree.adopt(&child, "the stand-in");
        return .{ .tmp = tmp, .child = child, .tree = tree };
    }

    fn survived(self: *StandIn) bool {
        self.tmp.dir.access(testing.io, "survived", .{}) catch return false;
        return true;
    }

    fn deinit(self: *StandIn) void {
        self.tree.kill(&self.child, true);
        if (self.child.id != null) _ = self.child.wait(testing.io) catch {};
        self.tree.release();
        self.tmp.cleanup();
    }
};

test "a kill of a child's tree ends what the child started too" {
    var stand_in = try StandIn.start("3", .waits);
    defer stand_in.deinit();
    try std.Io.sleep(testing.io, .fromMilliseconds(1_000), .awake);
    stand_in.tree.kill(&stand_in.child, true);
    _ = try stand_in.child.wait(testing.io);
    try std.Io.sleep(testing.io, .fromMilliseconds(4_000), .awake);
    try expect(!stand_in.survived());
}

test "a tree whose job is closed ends with it, what it started too, as when the editor ends" {
    // POSIX has no job: a child the editor leaves behind ends when its stdin
    // closes, or not at all (`ProcessTree`).
    if (!is_windows) return error.SkipZigTest;
    var stand_in = try StandIn.start("3", .waits);
    defer stand_in.deinit();
    try expect(stand_in.tree.job != null);
    try std.Io.sleep(testing.io, .fromMilliseconds(1_000), .awake);
    // What the system does with the editor's handles when it ends, by a
    // crash too (the host's own close, `release`, is for a child done).
    std.os.windows.CloseHandle(stand_in.tree.job.?);
    stand_in.tree = .{};
    const started = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds();
    _ = try stand_in.child.wait(testing.io);
    const waited = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds() - started;
    if (waited >= 1_000) std.debug.print("the child ran on {d} ms after its job was closed\n", .{waited});
    try expect(waited < 1_000);
    try std.Io.sleep(testing.io, .fromMilliseconds(3_000), .awake);
    try expect(!stand_in.survived());
}

test "a child that ends by itself leaves what it started running, on every system" {
    // A server a tool started outlives the turn, as on POSIX: the host's own
    // close of a done child's job (`release`) ends nothing.
    var stand_in = try StandIn.start("2", .leaves);
    defer stand_in.deinit();
    _ = try stand_in.child.wait(testing.io);
    stand_in.tree.release();
    const started = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds();
    while (!stand_in.survived()) {
        if (std.Io.Timestamp.now(testing.io, .awake).toMilliseconds() - started > 10_000) {
            std.debug.print("what the child started never wrote its file\n", .{});
            return error.TestUnexpectedResult;
        }
        try std.Io.sleep(testing.io, .fromMilliseconds(100), .awake);
    }
}
