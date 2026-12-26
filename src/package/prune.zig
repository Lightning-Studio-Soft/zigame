//! **Old unpacked versions go** — housekeeping for single-file games
//! (docs/PACKAGING.md → "Where it unpacks, and when").
//!
//! Every build of a single-file game unpacks into a folder of its own,
//! `<games>/<Name>-<id>/`, so each update leaves the previous version's folder
//! behind. A start prunes them (`single_file.zig` calls `pruneIn` once its own
//! version is unpacked):
//!
//!   * **the running version is never deleted**, and neither are the newest
//!     `default_keep` versions (by when they were unpacked: the marker's
//!     modification time), so a player who keeps an older copy of the file
//!     can still start it without unpacking it again;
//!   * **a version in use is never deleted**: every running copy holds a
//!     shared lock on `<games>/<Name>-<id>.lock` for as long as it plays
//!     (`hold`), and the pruner deletes a folder only while it holds that
//!     lock exclusively — a copy of 1.0.0 still open while 1.0.2 starts keeps
//!     its folder;
//!   * **only this game's own complete folders are candidates**: the name must
//!     be exactly `<Name>-` plus `single_file.id_hex_len` lower-case hex
//!     digits, and the folder must hold the extraction marker. A half-unpacked
//!     folder may be unpacking right now in another process, so it is left;
//!   * **a link is never followed**: an entry that is a symbolic link or a
//!     junction is not a candidate at all, and `deleteTree` removes a link
//!     inside a folder without descending into it;
//!   * **saves are not here**: a packaged game writes its saves under
//!     `<data>/zigame/saves/<project>` (docs/PROJECT_FORMAT.md → "Saves"),
//!     beside `games/` at most, never inside it.
//!
//! The lock files themselves are left in place (zero bytes each): deleting a
//! lock file another process may be waiting on would let a third one take a
//! fresh "lock" on a new file while the folder is in use. They cost nothing.
//! So does the one that a start locks while it unpacks (`<Name>-<id>.unpacking`).
//!
//! Best effort throughout: a folder that cannot be deleted is logged and left,
//! and nothing here can fail a start.
const std = @import("std");
const single_file = @import("single_file.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const patient_lock = @import("../util/patient_lock.zig");
const shared_file = @import("../util/shared_file.zig");
const log = @import("../util/log.zig").scoped(.launch);

/// Unpacked versions a start keeps besides the one it plays (when that one is
/// not already among them): the newest two, so the version before an update
/// is still there for a copy of the older file.
pub const default_keep: usize = 2;

/// Suffix of the lock file beside each extraction folder.
pub const lock_suffix = ".lock";

/// The shared lock a running copy holds on its version's lock file.
pub const InUse = struct {
    file: std.Io.File,
    io: std.Io,

    /// Let go of the version (the process ending does the same).
    pub fn release(self: *InUse) void {
        self.file.unlock(self.io);
        self.file.close(self.io);
        self.* = undefined;
    }
};

/// Take the "in use" lock on the extraction folder `dir`
/// (`<games>/<Name>-<id>`), creating its lock file beside it. Waits while a
/// pruner is deleting that very folder, so a start never plays from a folder
/// half gone (it finds it unmarked and unpacks it again instead). `Busy` when that
/// one hangs: files go from the folder no more, and it still has the lock.
pub fn hold(allocator: Allocator, io: std.Io, dir: []const u8) !InUse {
    const path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ dir, lock_suffix });
    defer allocator.free(path);
    if (std.fs.path.dirname(path)) |parent| try Dir.cwd().createDirPath(io, parent);
    const file = try shared_file.create(.cwd(), io, path, .{});
    errdefer file.close(io);
    if (!try patient_lock.take(io, file, .shared, &.{.{ .path = dir, .inside = true }})) return error.Busy;
    return .{ .file = file, .io = io };
}

/// What one pass did.
pub const Pruned = struct {
    /// Old versions deleted.
    deleted: usize = 0,
    /// Versions kept: the running one and the newest `keep`.
    kept: usize = 0,
    /// Old versions left because a running copy holds them.
    in_use: usize = 0,
    /// Old versions that could not be deleted (each one logged).
    failed: usize = 0,
};

/// Delete this game's old unpacked versions under `games`: every complete
/// `<bundle_name>-<id>` folder except `running_id`'s and the newest `keep`.
pub fn pruneIn(allocator: Allocator, io: std.Io, games: []const u8, bundle_name: []const u8, running_id: []const u8, keep: usize) Pruned {
    var result = Pruned{};
    var dir = Dir.cwd().openDir(io, games, .{ .iterate = true }) catch return result;
    defer dir.close(io);

    var versions: std.ArrayList(Version) = .empty;
    defer {
        for (versions.items) |version| allocator.free(version.name);
        versions.deinit(allocator);
    }
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        // A link — to a directory, a junction, anything — is never a
        // candidate: deleting through it would reach outside `games`.
        if (entry.kind != .directory) continue;
        const id = idOf(entry.name, bundle_name) orelse continue;
        var marker_buffer: [Dir.max_path_bytes]u8 = undefined;
        const marker = std.fmt.bufPrint(&marker_buffer, "{s}{c}{s}", .{ entry.name, std.fs.path.sep, single_file.marker_name }) catch continue;
        // No marker: half unpacked, perhaps by another process right now.
        const stat = dir.statFile(io, marker, .{}) catch continue;
        const name = allocator.dupe(u8, entry.name) catch return result;
        versions.append(allocator, .{
            .name = name,
            .unpacked_at = stat.mtime.nanoseconds,
            .running = std.mem.eql(u8, id, running_id),
        }) catch {
            allocator.free(name);
            return result;
        };
    }
    std.mem.sort(Version, versions.items, {}, Version.newerFirst);

    for (versions.items, 0..) |version, rank| {
        if (version.running or rank < keep) {
            result.kept += 1;
            continue;
        }
        switch (deleteVersion(io, dir, version.name)) {
            .deleted => result.deleted += 1,
            .in_use => result.in_use += 1,
            .failed => result.failed += 1,
        }
    }
    if (result.deleted > 0 or result.failed > 0) {
        log.info("{s}: removed {d} old unpacked version(s), kept {d}, {d} in use, {d} could not be removed", .{
            bundle_name,
            result.deleted,
            result.kept,
            result.in_use,
            result.failed,
        });
    }
    return result;
}

/// One complete extraction folder of this game.
const Version = struct {
    name: []u8,
    /// When it was unpacked: the marker's modification time.
    unpacked_at: i96,
    running: bool,

    /// Newest first; the name breaks a tie so the order never depends on the
    /// file system's.
    fn newerFirst(_: void, left: Version, right: Version) bool {
        if (left.unpacked_at != right.unpacked_at) return left.unpacked_at > right.unpacked_at;
        return std.mem.lessThan(u8, left.name, right.name);
    }
};

/// The id of `<bundle_name>-<16 lower-case hex digits>`, or null when the name
/// is not one of this game's extraction folders.
pub fn idOf(folder: []const u8, bundle_name: []const u8) ?[]const u8 {
    if (folder.len != bundle_name.len + 1 + single_file.id_hex_len) return null;
    if (!std.mem.startsWith(u8, folder, bundle_name)) return null;
    if (folder[bundle_name.len] != '-') return null;
    const id = folder[bundle_name.len + 1 ..];
    for (id) |char| {
        const hex = (char >= '0' and char <= '9') or (char >= 'a' and char <= 'f');
        if (!hex) return null;
    }
    return id;
}

const Outcome = enum { deleted, in_use, failed };

/// Delete one version while holding its lock exclusively; a running copy's
/// shared lock makes that impossible, and the version stays.
fn deleteVersion(io: std.Io, dir: Dir, name: []const u8) Outcome {
    var lock_buffer: [Dir.max_path_bytes]u8 = undefined;
    const lock_name = std.fmt.bufPrint(&lock_buffer, "{s}{s}", .{ name, lock_suffix }) catch return .failed;
    const lock = shared_file.create(dir, io, lock_name, .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
        error.WouldBlock => return .in_use,
        else => {
            log.warn("{s}: not removed, its lock could not be taken ({s})", .{ name, @errorName(err) });
            return .failed;
        },
    };
    // Closing the handle releases the lock; the file itself stays (see the
    // module comment).
    defer lock.close(io);

    // The marker goes first: a copy of this version starting while the folder
    // goes waits for the lock, then finds the folder unmarked and unpacks it
    // again rather than playing what is left of it.
    var marker_buffer: [Dir.max_path_bytes]u8 = undefined;
    if (std.fmt.bufPrint(&marker_buffer, "{s}{c}{s}", .{ name, std.fs.path.sep, single_file.marker_name })) |marker| {
        dir.deleteFile(io, marker) catch {};
    } else |_| {}
    dir.deleteTree(io, name) catch |err| {
        log.warn("{s}: could not be removed ({s})", .{ name, @errorName(err) });
        return .failed;
    };
    return .deleted;
}
