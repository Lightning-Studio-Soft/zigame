//! `patient_lock.zig`: a lock is waited for while files come and go, and given up
//! when nothing moves.
const std = @import("std");
const patient_lock = @import("patient_lock.zig");
const shared_file = @import("shared_file.zig");

const testing = std.testing;
const io = std.testing.io;

/// How long nothing may change, for one test.
fn quietFor(milliseconds: u32) u32 {
    defer patient_lock.quiet_ms = milliseconds;
    return patient_lock.quiet_ms;
}

/// Somebody who waits, on a thread of their own.
const Waiter = struct {
    file: std.Io.File,
    places: []const patient_lock.Place,
    answer: ?bool = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Waiter) void {
        self.answer = patient_lock.take(io, self.file, .exclusive, self.places) catch null;
        self.done.store(true, .release);
    }
};

test "patient lock: it waits while files are made, renamed or deleted, also deep down, and gives up when nothing moves" {
    const usual = quietFor(400);
    defer _ = quietFor(usual);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    try tmp.dir.createDirPath(io, "game/assets/deep");
    const holder = try shared_file.create(tmp.dir, io, "a.lock", .{ .lock = .exclusive });
    defer holder.close(io);
    const file = try shared_file.create(tmp.dir, io, "a.lock", .{});
    defer file.close(io);

    var waiter: Waiter = .{ .file = file, .places = &.{.{ .path = root, .inside = true }} };
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    // Three times as long as it waits for one that hangs, and slower than it looks: it
    // sees nothing new most of the time.
    var moved: anyerror!bool = true;
    for (0..15) |step| {
        moved = move(tmp.dir, step) catch |err| err;
        if (moved) |_| {} else |_| break;
        std.Io.sleep(io, .fromMilliseconds(80), .awake) catch {};
    }
    const still_waited = !waiter.done.load(.acquire);
    // Now nothing moves, and it ends by itself. One that does not gets the lock
    // after twenty seconds.
    const began: std.Io.Timestamp = .now(io, .awake);
    while (!waiter.done.load(.acquire) and began.durationTo(.now(io, .awake)).toMilliseconds() < 20_000) std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    if (!waiter.done.load(.acquire)) holder.unlock(io);
    thread.join();
    _ = try moved;
    try testing.expect(still_waited);
    try testing.expectEqual(@as(?bool, false), waiter.answer);

    // What changes where it is not told to look is nothing to it.
    var shallow: Waiter = .{ .file = file, .places = &.{.{ .path = root }} };
    shallow.run();
    try testing.expectEqual(@as(?bool, false), shallow.answer);
    // And a lock nobody has is taken at once.
    holder.unlock(io);
    var alone: Waiter = .{ .file = file, .places = &.{} };
    alone.run();
    try testing.expectEqual(@as(?bool, true), alone.answer);
}

fn move(dir: std.Io.Dir, step: usize) !bool {
    var names: [2][40]u8 = undefined;
    const name = try std.fmt.bufPrint(&names[0], "game/assets/deep/{d}.txt", .{step / 3});
    switch (step % 3) {
        0 => try dir.writeFile(io, .{ .sub_path = name, .data = "" }),
        1 => try dir.rename(name, dir, try std.fmt.bufPrint(&names[1], "game/assets/deep/{d}.old", .{step / 3}), io),
        else => try dir.deleteFile(io, try std.fmt.bufPrint(&names[1], "game/assets/deep/{d}.old", .{step / 3})),
    }
    return true;
}
