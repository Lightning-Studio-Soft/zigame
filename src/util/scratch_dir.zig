//! **A folder for one run of something**: the copy of a project that another
//! version plays, or the place for what a game saves while it is played for a
//! test. Whoever makes one deletes it after, and a program that is stopped
//! before that (Ctrl+C, a time limit) cannot. So its name says when it was
//! made, `<kind>-<Unix seconds>-<16 hex>`, and whoever makes the next one
//! deletes the old ones first (`clearLeft`).
const std = @import("std");
const log = @import("log.zig").scoped(.project);

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// How old a folder is that was left: longer than anybody watches one
/// recording in a window.
const left_after_seconds = 24 * 60 * 60;
/// The random part of a name, in hex digits.
const random_digits = 16;

/// The name of a new one, which no other has. Caller frees.
pub fn newName(allocator: Allocator, io: std.Io, kind: []const u8) Allocator.Error![]u8 {
    var random: [random_digits / 2]u8 = undefined;
    io.random(&random);
    return std.fmt.allocPrint(allocator, "{s}-{d}-{x}", .{ kind, std.Io.Timestamp.now(io, .real).toSeconds(), &random });
}

/// Delete the folders of `kind` in `parent` that stopped programs left there.
/// One that cannot be deleted waits for the next time.
pub fn clearLeft(io: std.Io, parent: []const u8, kind: []const u8) void {
    var dir = Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return;
    defer dir.close(io);
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const made = madeAt(entry.name, kind) orelse continue;
        if (now -| made <= left_after_seconds) continue;
        dir.deleteTree(io, entry.name) catch |err| log.warn("could not delete {s} in {s}: {s}", .{ entry.name, parent, @errorName(err) });
    }
}

/// When the folder called `name` was made (Unix seconds); null when `newName`
/// made no such name for `kind`.
pub fn madeAt(name: []const u8, kind: []const u8) ?i64 {
    if (!std.mem.startsWith(u8, name, kind)) return null;
    var parts = std.mem.splitScalar(u8, name[kind.len..], '-');
    if (parts.first().len != 0) return null;
    const seconds = parts.next() orelse return null;
    const random = parts.next() orelse return null;
    if (parts.next() != null or random.len != random_digits) return null;
    for (random) |digit| if (!std.ascii.isHex(digit)) return null;
    return std.fmt.parseInt(i64, seconds, 10) catch null;
}

test {
    _ = @import("scratch_dir_tests.zig");
}
