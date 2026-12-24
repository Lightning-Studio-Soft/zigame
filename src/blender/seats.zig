//! **How many Blenders run at once, whoever starts them.** The editor, each
//! lane's worker and `zigame mcp` are processes of their own, each with a list
//! of jobs (`ops/blender_background.zig`), and a number that one of them keeps
//! says nothing to the others. So a job takes a seat before it starts: one of a
//! few files in zigame's per-user tools folder, held by the system's file lock
//! for as long as its Blender works. The lock goes with the process that has
//! it, however that ends, so a crash leaves no seat taken.
const std = @import("std");
const shared_file = @import("../util/shared_file.zig");
const log = @import("../util/log.zig").scoped(.blender);

const Dir = std.Io.Dir;

/// The seats' folder, in the per-user tools folder.
pub const folder_name = "blender-seats";

/// One seat, held until `leave`.
pub const Seat = struct {
    file: std.Io.File,

    /// Its Blender starts now: for a while it has not yet the memory it will
    /// take (`Look.settling`).
    pub fn begin(self: Seat, io: std.Io) void {
        self.file.setTimestampsNow(io) catch |err| log.debug("a Blender's seat keeps its old time ({s})", .{@errorName(err)});
    }

    pub fn leave(self: Seat, io: std.Io) void {
        self.file.close(io);
    }
};

/// What a look round the seats found.
pub const Look = struct {
    /// The first seat nobody had, held now; null when every one is taken.
    seat: ?Seat = null,
    /// How many others are taken, by this process or by another.
    taken: u32 = 0,
    /// Of those, by a Blender that began less than `settling_ms` ago.
    settling: u32 = 0,
};

/// Look round the first `most` seats in `folder` and take one. Null where they
/// cannot be counted: no such folder, or a file system without locks.
pub fn look(io: std.Io, folder: []const u8, most: u32, settling_ms: i64) ?Look {
    if (folder.len == 0) return null;
    var found: Look = .{};
    lookAt(io, folder, most, settling_ms, &found) catch |err| {
        log.debug("the Blenders of other zigames are not counted: {s} ({s})", .{ folder, @errorName(err) });
        if (found.seat) |seat| seat.leave(io);
        return null;
    };
    return found;
}

fn lookAt(io: std.Io, folder: []const u8, most: u32, settling_ms: i64, found: *Look) !void {
    try Dir.cwd().createDirPath(io, folder);
    var dir = try Dir.cwd().openDir(io, folder, .{});
    defer dir.close(io);
    const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
    for (1..most + 1) |number| {
        var name: [8]u8 = undefined;
        const file = try shared_file.create(dir, io, try std.fmt.bufPrint(&name, "{d}", .{number}), .{ .read = true });
        const free = file.tryLock(io, .exclusive) catch |err| {
            file.close(io);
            return err;
        };
        if (free and found.seat == null) {
            found.seat = .{ .file = file };
            continue;
        }
        defer file.close(io);
        if (free) continue;
        found.taken += 1;
        const stat = file.stat(io) catch continue;
        const age_ms = now_ms - stat.mtime.toMilliseconds();
        if (age_ms >= 0 and age_ms < settling_ms) found.settling += 1;
    }
}

test {
    _ = @import("seats_tests.zig");
}
