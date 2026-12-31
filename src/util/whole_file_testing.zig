//! For the tests of a file that several zigames write (`whole_file.zig`):
//! another one that has its turn, and what it wrote must still be there after.
const std = @import("std");
const whole_file = @import("whole_file.zig");

/// Long enough for a change that does not wait for its turn to be written, and
/// then lost under the other one's.
const change_ms = 150;

/// Call `change.run(io)` on a thread of its own, with an `Io` of its own, while
/// another zigame has the turn for `path`: one that read the file before that,
/// and now writes `bytes`.
pub fn whileAnotherWrites(io: std.Io, path: []const u8, bytes: []const u8, change: anytype) !void {
    const Running = struct {
        change: @TypeOf(change),
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
            defer threaded.deinit();
            self.change.run(threaded.io()) catch |err| {
                self.failure = err;
            };
        }
    };
    var running: Running = .{ .change = change };
    var turn: whole_file.Turn = try .take(io, path);
    const thread = std.Thread.spawn(.{}, Running.run, .{&running}) catch |err| {
        turn.end(io);
        return err;
    };
    const written: anyerror!void = write: {
        std.Io.sleep(io, .fromMilliseconds(change_ms), .awake) catch |err| break :write err;
        whole_file.replace(io, path, bytes, .{}) catch |err| break :write err;
    };
    turn.end(io);
    thread.join();
    try written;
    if (running.failure) |err| return err;
}

/// Another zigame that hangs with the turn for a file until `end`; nobody waits long for it meanwhile.
pub const Hung = struct {
    turn: whole_file.Turn,
    usual: u32,

    pub fn begin(io: std.Io, path: []const u8) !Hung {
        const hung: Hung = .{ .turn = try .take(io, path), .usual = whole_file.quiet_ms };
        whole_file.quiet_ms = 20;
        return hung;
    }

    pub fn end(self: *Hung, io: std.Io) void {
        self.turn.end(io);
        whole_file.quiet_ms = self.usual;
    }
};
