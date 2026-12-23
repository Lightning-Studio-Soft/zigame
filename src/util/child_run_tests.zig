//! `child_run` against a child that starts another process and never ends by
//! itself: without `endAll` a run of it waits forever.
const std = @import("std");
const builtin = @import("builtin");
const child_run = @import("child_run.zig");
const stand_in_testing = @import("stand_in_testing.zig");
const Patience = @import("../harness/patience.zig").Patience;

const testing = std.testing;
const io = testing.io;
const expect = testing.expect;
const is_windows = builtin.os.tag == .windows;

/// A program in a scratch folder: it writes `started`, then waits for `go`
/// in a process of its own and, unless that is ended first, writes `survived`.
const StandIn = struct {
    tmp: testing.TmpDir,
    path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    cwd_len: usize = 0,

    fn write(self: *StandIn) !void {
        const name = if (is_windows) "waits.cmd" else "waits";
        if (is_windows) {
            try self.tmp.dir.writeFile(io, .{ .sub_path = "waits.ps1", .data = "Set-Content -Path started -Value x\r\nwhile (-not (Test-Path -LiteralPath 'go')) { Start-Sleep -Milliseconds 50 }\r\nSet-Content -Path survived -Value x\r\n" });
            try self.tmp.dir.writeFile(io, .{ .sub_path = name, .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0waits.ps1\"\r\n" });
        } else {
            try self.tmp.dir.writeFile(io, .{ .sub_path = name, .data = "#!/bin/sh\n(echo > started; while [ ! -e go ]; do sleep 0.05; done; echo > survived) &\nwait\n" });
            try self.tmp.dir.setFilePermissions(io, name, @fromBackingInt(@intCast(0o755)), .{});
        }
        self.path_len = try self.tmp.dir.realPathFile(io, name, &self.path_buffer);
        self.cwd_len = try self.tmp.dir.realPath(io, &self.cwd_buffer);
    }

    fn has(self: *StandIn, name: []const u8) bool {
        self.tmp.dir.access(io, name, .{}) catch return false;
        return true;
    }

    fn run(self: *StandIn) std.process.RunError!std.process.RunResult {
        return child_run.run(std.heap.page_allocator, io, .{
            .argv = &.{self.path_buffer[0..self.path_len]},
            .cwd = .{ .path = self.cwd_buffer[0..self.cwd_len] },
        });
    }
};

const Running = struct {
    stand_in: *StandIn,
    term: ?std.process.Child.Term = null,
    failure: ?anyerror = null,

    fn main(self: *Running) void {
        const result = self.stand_in.run() catch |err| {
            self.failure = err;
            return;
        };
        self.term = result.term;
        std.heap.page_allocator.free(result.stdout);
        std.heap.page_allocator.free(result.stderr);
    }
};

test "closing the editor ends a program it asked something, with what that program started, and starts no more" {
    var stand_in: StandIn = .{ .tmp = testing.tmpDir(.{}) };
    defer stand_in.tmp.cleanup();
    try stand_in.write();
    child_run.open();
    defer child_run.reset();

    var running: Running = .{ .stand_in = &stand_in };
    const thread = try std.Thread.spawn(.{}, Running.main, .{&running});
    var patience: Patience = .start(io, "the program to start");
    while (!stand_in.has("started") or child_run.count() == 0) {
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    child_run.endAll();
    // It never ends by itself: a run that `endAll` did not reach hangs here.
    thread.join();
    try expect(running.failure == null);
    try expect(running.term.? != .exited or running.term.?.exited != 0);
    try testing.expectEqual(@as(usize, 0), child_run.count());

    // Its own child is gone too: let go, a survivor writes `survived`.
    try stand_in.tmp.dir.writeFile(io, .{ .sub_path = "go", .data = "" });
    try std.Io.sleep(io, .fromMilliseconds(300), .awake);
    try expect(!stand_in.has("survived"));
    try testing.expectError(error.Canceled, stand_in.run());
}

test "a program that says nothing more is ended when its time is up, and nobody waits for it any longer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const program = try stand_in_testing.path(arena_state.allocator(), io);
    defer child_run.reset();
    for ([_]bool{ true, false }) |in_the_editor| {
        if (in_the_editor) child_run.open() else child_run.reset();
        const began = std.Io.Timestamp.now(io, .awake);
        // It says one word and holds its output for 20 s.
        try testing.expectError(error.Timeout, child_run.run(testing.allocator, io, .{
            .argv = &.{ program, "hold" },
            .timeout = .{ .duration = .{ .raw = .fromMilliseconds(500), .clock = .awake } },
        }));
        const took_s = began.durationTo(std.Io.Timestamp.now(io, .awake)).toSeconds();
        errdefer std.debug.print("ended after {d} s\n", .{took_s});
        try expect(took_s < 15);
    }
}

test "outside the editor a program is run as the standard library runs it" {
    var stand_in: StandIn = .{ .tmp = testing.tmpDir(.{}) };
    defer stand_in.tmp.cleanup();
    try stand_in.write();
    try stand_in.tmp.dir.writeFile(io, .{ .sub_path = "go", .data = "" });
    child_run.reset();
    const result = try stand_in.run();
    defer std.heap.page_allocator.free(result.stdout);
    defer std.heap.page_allocator.free(result.stderr);
    try expect(result.term.success());
    try testing.expectEqual(@as(usize, 0), child_run.count());
    try expect(stand_in.has("survived"));
}
