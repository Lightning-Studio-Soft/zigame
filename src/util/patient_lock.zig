//! **A lock that is waited for as long as whoever has it gets on**, and no
//! longer. A program that hangs with a lock keeps everybody after it waiting for
//! ever, and one that is only slow (a full disk, a virus scanner) must be waited
//! for: what it does shows in its folders, where files come, go and are renamed.
//!
//! ```
//! const lock = try shared_file.create(.cwd(), io, path, .{});
//! if (!try patient_lock.take(io, lock, .exclusive, &.{.{ .path = folder }})) …
//! ```
const std = @import("std");

const Dir = std.Io.Dir;

/// So long may nothing change before the lock is given up. Longer than any step
/// that shows in no folder: a program of some hundred megabytes is read whole and
/// checked before it is moved, from a slow disk too. A test makes it short.
pub var quiet_ms: u32 = 30_000;
const pause_ms = 20;

/// A folder whose files are watched, by name.
pub const Place = struct {
    path: []const u8,
    /// Its folders too, in the order in which they are deleted.
    inside: bool = false,
};

/// Wait for `lock` on `file`, which is open and not locked by this program. False:
/// for `quiet_ms` nothing changed in `places`, and somebody still has it. An error
/// where files have no locks.
pub fn take(io: std.Io, file: std.Io.File, lock: std.Io.File.Lock, places: []const Place) !bool {
    return takeWithin(io, file, lock, places, quiet_ms, null);
}

/// `take` with `quiet` milliseconds in the place of `quiet_ms`, and no longer than `most` in all, whatever changes.
pub fn takeWithin(io: std.Io, file: std.Io.File, lock: std.Io.File.Lock, places: []const Place, quiet: u32, most: ?u32) !bool {
    var seen: u64 = 0;
    const begun: std.Io.Timestamp = .now(io, .awake);
    var since = begun;
    while (true) {
        if (try file.tryLock(io, lock)) return true;
        const names = namesIn(io, places);
        const now: std.Io.Timestamp = .now(io, .awake);
        if (most) |longest| if (begun.durationTo(now).toMilliseconds() >= longest) return false;
        if (names != seen) {
            seen = names;
            since = now;
        } else if (since.durationTo(now).toMilliseconds() >= quiet) return false;
        std.Io.sleep(io, .fromMilliseconds(pause_ms), .awake) catch {};
    }
}

/// So many names are looked at. Who deletes a folder of many thousand files
/// begins with the first of them, so a change shows there.
const most_names = 1_000;
const most_folders_deep = 32;

fn namesIn(io: std.Io, places: []const Place) u64 {
    var sum: u64 = 1;
    for (places) |place| {
        var dir = Dir.cwd().openDir(io, place.path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var left: usize = most_names;
        sum +%= std.hash.int(sum) +% namesUnder(io, dir, if (place.inside) most_folders_deep else 0, &left);
    }
    return sum;
}

/// A sum, for a folder is read in any order.
fn namesUnder(io: std.Io, dir: Dir, deeper: usize, left: *usize) u64 {
    var sum: u64 = 0;
    var entries = dir.iterate();
    while (left.* > 0) {
        const entry = (entries.next(io) catch null) orelse break;
        left.* -= 1;
        var hash: std.hash.Wyhash = .init(0);
        hash.update(entry.name);
        if (deeper > 0 and entry.kind == .directory) {
            var child = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
            defer child.close(io);
            hash.update(std.mem.asBytes(&namesUnder(io, child, deeper - 1, left)));
        }
        sum +%= hash.final();
    }
    return sum;
}

test {
    _ = @import("patient_lock_tests.zig");
}
