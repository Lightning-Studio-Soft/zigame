//! `tied_child.zig` against real processes: a stand-in that starts another one.
//! No clock: what they print ends only once every process that holds the
//! output has ended.
const std = @import("std");
const builtin = @import("builtin");
const child_run = @import("child_run.zig");
const stand_in = @import("stand_in_testing.zig");
const tied_child = @import("tied_child.zig");
const Patience = @import("../harness/patience.zig").Patience;

const testing = std.testing;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const is_windows = builtin.os.tag == .windows;

/// A tied stand-in, and what it prints.
const Tied = struct {
    arena: std.heap.ArenaAllocator,
    tied: child_run.Started,
    output: std.Io.File,

    /// `behaviour`: "pair" is two processes that hold the output for twenty
    /// seconds each, or until they are ended (`tests/stand_in/main.zig`).
    fn start(behaviour: []const u8) !Tied {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        var tied = try tied_child.spawn(arena.allocator(), io, .{
            .argv = &.{ try stand_in.path(arena.allocator(), io), behaviour },
            .stdout = .pipe,
            .stderr = .ignore,
        });
        // Taken from the child, whose `wait` would close it.
        const output = tied.child.stdout.?;
        tied.child.stdout = null;
        return .{ .arena = arena, .tied = tied, .output = output };
    }

    fn deinit(self: *Tied) void {
        self.tied.kill(io);
        self.output.close(io);
        self.arena.deinit();
    }

    /// What it says next; "" once nobody is left to say anything.
    fn read(self: *Tied, buffer: []u8) ![]const u8 {
        const count = self.output.readStreaming(io, &.{buffer}) catch |err| switch (err) {
            error.EndOfStream => return "",
            else => return err,
        };
        return buffer[0..count];
    }

    /// The stand-in was ended, and did not end by itself.
    fn expectKilled(self: *Tied) !void {
        const term = try self.tied.wait(io);
        // Windows gives it a code, as it does one that ends by itself.
        if (!is_windows) try expectEqual(std.process.Child.Term{ .signal = .KILL }, term);
    }
};

test "a tied child and what it started end when this process does, however that ends" {
    var pair = try Tied.start("pair");
    defer pair.deinit();
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("started\n", try pair.read(&buffer));
    // What the system does for a process that is gone: it closes its handles,
    // the job's among them, and its pipes.
    if (is_windows) {
        std.os.windows.CloseHandle(pair.tied.tree.job.?);
        pair.tied.tree = .{};
    } else {
        pair.tied.child.stdin.?.close(io);
        pair.tied.child.stdin = null;
    }
    try expectEqualStrings("", try pair.read(&buffer));
    try pair.expectKilled();
}

test "ended, a tied child takes what it started with it" {
    var pair = try Tied.start("pair");
    defer pair.deinit();
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("started\n", try pair.read(&buffer));
    pair.tied.kill(io);
    try expectEqualStrings("", try pair.read(&buffer));
}

test "closing the editor ends a tied child with the others, and starts no more" {
    child_run.open();
    defer child_run.reset();
    var pair = try Tied.start("pair");
    defer pair.deinit();
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("started\n", try pair.read(&buffer));
    child_run.endAll();
    try expectEqualStrings("", try pair.read(&buffer));
    try pair.expectKilled();
    try expectEqual(@as(usize, 0), child_run.count());
    try testing.expectError(error.Canceled, Tied.start("pair"));
}

test "a tied child that ends by itself answers as it would alone, and nothing stays behind" {
    // It has nothing to read, and holds no pipe but its own.
    var one = try Tied.start("answer");
    defer one.deinit();
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("read:\n", try one.read(&buffer));
    try expectEqualStrings("", try one.read(&buffer));
    const group = one.tied.child.id.?;
    try expectEqual(std.process.Child.Term{ .exited = 7 }, try one.tied.wait(io));
    // A job is no process, so on Windows there is none to stay.
    if (is_windows) return;
    var patience: Patience = .start(io, "the reader of the pipe to end");
    while (true) {
        std.posix.kill(-group, @fromBackingInt(0)) catch |err| switch (err) {
            // What a Mac says of a group whose last process has ended and is not yet gone.
            error.PermissionDenied => if (!builtin.os.tag.isDarwin()) return err,
            else => {
                try expectEqual(error.ProcessNotFound, err);
                break;
            },
        };
        _ = patience.due();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
}
