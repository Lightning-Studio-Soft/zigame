//! `ProcessTree` against a child that starts another process: a `sh` script
//! whose subshell runs in a process of its own on POSIX; on Windows
//! PowerShell run by a `.cmd`, as npm's shims run node.
//!
//! No clock: the process the child started says `started` on the stdout the
//! whole tree shares and waits for the test's `go` before it writes
//! `survived`, and that stdout ends only once every process holding it has.
const std = @import("std");
const builtin = @import("builtin");
const claude = @import("claude.zig");
const codex = @import("codex.zig");
const gemini = @import("gemini.zig");
const process_tree = @import("process_tree.zig");

const testing = std.testing;
const expect = testing.expect;
const is_windows = builtin.os.tag == .windows;

/// A child in a scratch folder that starts another process. That process
/// says `started`, then, unless its tree ends first, waits for `release`,
/// writes `survived` there and ends.
const StandIn = struct {
    tmp: testing.TmpDir,
    child: std.process.Child,
    tree: process_tree.ProcessTree,
    /// The read end of the stdout every process of the tree holds, taken
    /// from `child` so that its `wait` does not close it.
    stdout: ?std.Io.File,
    /// What the tree has said on it so far.
    said: std.ArrayList(u8) = .empty,

    /// Whether the child waits for the process it started, or ends at once; or, on
    /// POSIX, goes on to start a hundred like it.
    const Shape = enum { waits, leaves, starts_many };

    fn start(comptime shape: Shape) !StandIn {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const name = if (is_windows) "stand-in.cmd" else "stand-in";
        if (is_windows) {
            try tmp.dir.writeFile(testing.io, .{ .sub_path = "stand-in.ps1", .data = "[Console]::Out.WriteLine('started'); [Console]::Out.Flush()\r\n" ++
                "while (-not (Test-Path -LiteralPath 'go')) { Start-Sleep -Milliseconds 50 }\r\n" ++
                "Set-Content -Path survived -Value x\r\n" });
            try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = switch (shape) {
                .waits => "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0stand-in.ps1\"\r\n",
                .leaves => "@start \"\" /b powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0stand-in.ps1\"\r\n",
                .starts_many => comptime unreachable,
            } });
        } else {
            try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "#!/bin/sh\n(echo started; while [ ! -e go ]; do sleep 0.05; done; echo > survived) &\n" ++ switch (shape) {
                .waits => "wait\n",
                .leaves => "",
                .starts_many => "i=0; while [ $i -lt 100 ]; do (while [ ! -e go ]; do sleep 0.05; done; echo > survived) & i=$((i + 1)); done; wait\n",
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
            .stdout = .pipe,
            .stderr = .ignore,
            .create_no_window = true,
            .pgid = process_tree.spawn_pgid,
            .start_suspended = process_tree.start_suspended,
        });
        const tree = process_tree.ProcessTree.adopt(&child, "the stand-in");
        const stdout = child.stdout;
        child.stdout = null;
        return .{ .tmp = tmp, .child = child, .tree = tree, .stdout = stdout };
    }

    /// Reads what the tree says next; false once no process holds its stdout.
    fn readSome(self: *StandIn) !bool {
        var buffer: [256]u8 = undefined;
        const count = self.stdout.?.readStreaming(testing.io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => return false,
            else => return err,
        };
        try self.said.appendSlice(testing.allocator, buffer[0..count]);
        return true;
    }

    /// Waits until the process the child started has said `started`.
    fn awaitStarted(self: *StandIn) !void {
        while (std.mem.indexOf(u8, self.said.items, "started") == null) {
            if (!try self.readSome()) {
                std.debug.print("the stand-in ended before what it started said so\n", .{});
                return error.TestUnexpectedResult;
            }
        }
    }

    /// Waits until every process of the tree has ended: their stdout ends.
    fn awaitEnded(self: *StandIn) !void {
        while (try self.readSome()) {}
    }

    /// Lets what the child started go on to write `survived`.
    fn release(self: *StandIn) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "go", .data = "" });
    }

    fn survived(self: *StandIn) bool {
        self.tmp.dir.access(testing.io, "survived", .{}) catch return false;
        return true;
    }

    fn deinit(self: *StandIn) void {
        self.tree.kill(&self.child, true);
        if (self.child.id != null) _ = self.child.wait(testing.io) catch {};
        // A test that failed must not leave what the child started waiting.
        self.release() catch {};
        self.tree.release();
        if (self.stdout) |stdout| stdout.close(testing.io);
        self.said.deinit(testing.allocator);
        self.tmp.cleanup();
    }
};

test "a kill of a child's tree ends what the child started too" {
    var stand_in = try StandIn.start(.waits);
    defer stand_in.deinit();
    try stand_in.awaitStarted();
    stand_in.tree.kill(&stand_in.child, true);
    _ = try stand_in.child.wait(testing.io);
    // A process the kill missed writes `survived` once told to, before its
    // end ends the stdout.
    try stand_in.release();
    try stand_in.awaitEnded();
    try expect(!stand_in.survived());
}

test "a kill of a child's tree ends what the child is starting at that moment too" {
    if (comptime is_windows) return error.SkipZigTest;
    for (0..20) |_| {
        var stand_in = try StandIn.start(.starts_many);
        defer stand_in.deinit();
        try stand_in.awaitStarted();
        stand_in.tree.kill(&stand_in.child, true);
        _ = try stand_in.child.wait(testing.io);
        try stand_in.release();
        try stand_in.awaitEnded();
        try expect(!stand_in.survived());
    }
}

test "what one kill of the group missed is ended by the next ones" {
    // Only macOS lets a start through a kill.
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    var stand_in = try StandIn.start(.waits);
    defer stand_in.deinit();
    try stand_in.awaitStarted();
    // The first alone, so what it started is missed for certain.
    stand_in.tree.kill(&stand_in.child, false);
    process_tree.killRest(&stand_in.child);
    _ = try stand_in.child.wait(testing.io);
    try stand_in.release();
    try stand_in.awaitEnded();
    try expect(!stand_in.survived());
}

test "a tree whose job is closed ends with it, what it started too, as when the editor ends" {
    // POSIX has no job: a child the editor leaves behind ends when its stdin
    // closes, or not at all (`ProcessTree`).
    if (!is_windows) return error.SkipZigTest;
    var stand_in = try StandIn.start(.waits);
    defer stand_in.deinit();
    try expect(stand_in.tree.job != null);
    try stand_in.awaitStarted();
    // What the system does with the editor's handles when it ends, by a
    // crash too (the host's own close, `release`, is for a child done).
    std.os.windows.CloseHandle(stand_in.tree.job.?);
    stand_in.tree = .{};
    // No clock: the child waits for what it started, which goes on only
    // once released below, so a child the close missed never ends here.
    _ = try stand_in.child.wait(testing.io);
    try stand_in.release();
    try stand_in.awaitEnded();
    try expect(!stand_in.survived());
}

test "a host that ends in a test waits for the child it gave up on, so nothing of the test's is touched after it" {
    const Slow = struct {
        fn read(done: *std.atomic.Value(bool)) void {
            std.Io.sleep(testing.io, .fromMilliseconds(300), .awake) catch {};
            done.store(true, .release);
        }
    };
    inline for (.{ claude.ClaudeHost, codex.CodexHost, gemini.GeminiHost }) |Host| {
        const host = try Host.create(testing.allocator, .{});
        // A reader that ends late, as one does whose pipe a killed child's child still holds.
        var done: std.atomic.Value(bool) = .init(false);
        const orphan: process_tree.Orphan(Host) = .{
            .host = host,
            .label = "stand-in",
            .child = .{ .id = null, .thread_handle = undefined, .stdin = null, .stdout = null, .stderr = null, .request_resource_usage_statistics = false },
            .stdout_thread = try std.Thread.spawn(.{}, Slow.read, .{&done}),
            .stderr_thread = null,
            .stdin_writer = null,
            .tree = .{},
        };
        orphan.handOff();
        host.destroy();
        try expect(done.load(.acquire));
    }
}

test "a child that ends by itself leaves what it started running, on every system" {
    // A server a tool started outlives the turn, as on POSIX: the host's own
    // close of a done child's job (`release`) ends nothing.
    var stand_in = try StandIn.start(.leaves);
    defer stand_in.deinit();
    _ = try stand_in.child.wait(testing.io);
    stand_in.tree.release();
    // Still running, it writes `survived` once told to, then ends.
    try stand_in.release();
    try stand_in.awaitEnded();
    try expect(std.mem.indexOf(u8, stand_in.said.items, "started") != null);
    if (!stand_in.survived()) std.debug.print("what the child started never wrote its file\n", .{});
    try expect(stand_in.survived());
}
