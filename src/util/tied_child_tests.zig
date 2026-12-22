//! `tied_child.zig` against real processes: a shell that starts another one.
//! No clock: what they print ends only once every process that holds the
//! output has ended. The Windows half, the job object, is
//! `agent/process_tree_tests.zig`'s.
const std = @import("std");
const builtin = @import("builtin");
const child_run = @import("child_run.zig");
const tied_child = @import("tied_child.zig");
const Patience = @import("../harness/patience.zig").Patience;

const testing = std.testing;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

/// Two processes that hold the output for twenty seconds each, or until they
/// are ended.
const Pair = struct {
    arena: std.heap.ArenaAllocator,
    tied: child_run.Started,
    output: std.Io.File,

    fn start(script: []const u8) !Pair {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        var tied = try tied_child.spawn(arena.allocator(), io, .{
            .argv = &.{ "/bin/sh", "-c", script },
            .stdout = .pipe,
            .stderr = .ignore,
        });
        // Taken from the child, whose `wait` would close it.
        const output = tied.child.stdout.?;
        tied.child.stdout = null;
        return .{ .arena = arena, .tied = tied, .output = output };
    }

    fn deinit(self: *Pair) void {
        self.tied.kill(io);
        self.output.close(io);
        self.arena.deinit();
    }

    /// What it says next; "" once nobody is left to say anything.
    fn read(self: *Pair, buffer: []u8) ![]const u8 {
        const count = self.output.readStreaming(io, &.{buffer}) catch |err| switch (err) {
            error.EndOfStream => return "",
            else => return err,
        };
        return buffer[0..count];
    }
};

const pair_script = "sleep 20 & echo started; sleep 20; echo survived";

test "a tied child and what it started end when this process does, however that ends" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var pair = try Pair.start(pair_script);
    defer pair.deinit();
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("started\n", try pair.read(&buffer));
    // What the system does for a process that is gone: it closes its pipes.
    pair.tied.child.stdin.?.close(io);
    pair.tied.child.stdin = null;
    try expectEqualStrings("", try pair.read(&buffer));
    try expectEqual(std.process.Child.Term{ .signal = .KILL }, try pair.tied.wait(io));
}

test "ended, a tied child takes what it started with it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var pair = try Pair.start(pair_script);
    defer pair.deinit();
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("started\n", try pair.read(&buffer));
    pair.tied.kill(io);
    try expectEqualStrings("", try pair.read(&buffer));
}

test "closing the editor ends a tied child with the others, and starts no more" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    child_run.open();
    defer child_run.reset();
    var pair = try Pair.start(pair_script);
    defer pair.deinit();
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("started\n", try pair.read(&buffer));
    child_run.endAll();
    try expectEqualStrings("", try pair.read(&buffer));
    try expectEqual(std.process.Child.Term{ .signal = .KILL }, try pair.tied.wait(io));
    try expectEqual(@as(usize, 0), child_run.count());
    try testing.expectError(error.Canceled, Pair.start(pair_script));
}

test "a tied child that ends by itself answers as it would alone, and nothing stays behind" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // It has nothing to read, and holds no pipe but its own.
    var pair = try Pair.start("read -r line; echo \"read:$line\"; (: <&3) 2>/dev/null && echo leaked; exit 7");
    defer pair.deinit();
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("read:\n", try pair.read(&buffer));
    try expectEqualStrings("", try pair.read(&buffer));
    const group = pair.tied.child.id.?;
    try expectEqual(std.process.Child.Term{ .exited = 7 }, try pair.tied.wait(io));
    var patience: Patience = .start(io, "the reader of the pipe to end");
    while (true) {
        std.posix.kill(-group, @fromBackingInt(0)) catch |err| {
            try expectEqual(error.ProcessNotFound, err);
            break;
        };
        _ = patience.due();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
}
