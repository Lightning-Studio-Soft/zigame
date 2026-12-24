//! **Which file a call means, seen from the project.** Google's CLIs ask the
//! editor about every file, and "Write" on the person's list means the game's
//! own: not one elsewhere on the computer, and not one that an agent CLI or
//! Git runs things from.
//!
//! ⚠ **A file is judged by where its path leads, never by how that is
//! written**: a text the agent reads can talk it into any spelling. A
//! `file://` address is taken by Antigravity CLI and leads anywhere. Windows
//! finds `.agents` as `.agents.` and as `AGENTS~1`, a Mac takes a long s for
//! its s, and a link has whatever name it was given.
//!
//! ⚠ **Only a path that names the project is looked up**: this comes before
//! the person's yes, and on Windows a look at `\\server\share` alone connects
//! to that server with the person's account.
const std = @import("std");
const trust = @import("../project/trust.zig");
const below = @import("../project/permissions.zig").below;

const Allocator = std.mem.Allocator;

/// Folders and files an agent CLI or Git runs things from: a write in one is
/// asked about although a write in the project is not (Claude Code does the
/// same for its own folder). In lower case.
pub const agent_files = trust.antigravity_folders ++ [_][]const u8{ ".gemini", ".claude", ".codex", ".git", ".mcp.json" };

/// Where a path leads.
pub const Place = struct {
    /// Into the project, with the links on the way followed. ⚠ Not for a path
    /// that leaves something open: one that does not begin with the project's
    /// folder, or that goes up.
    inside: bool,
    /// To one of `agent_files`.
    starts: bool,
};

/// No file of a game has a longer path. ⚠ On Windows the pinned std copies a
/// path into a buffer for 32,767 letters, and never checks that it fits.
const max_path_bytes = 4096;

/// Where `path` leads, for a file that is not there yet too.
pub fn placeOf(io: std.Io, gpa: Allocator, project: []const u8, path: []const u8) Place {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    // Out of memory nobody knows, so it is asked about.
    return find(io, arena_state.allocator(), project, path) catch .{ .inside = false, .starts = true };
}

fn find(io: std.Io, arena: Allocator, project: []const u8, path: []const u8) Allocator.Error!Place {
    const root = try realPath(io, arena, project);
    // The folders above the project are none of its own, whatever they are called.
    const named = below(project, path) orelse (if (root) |whole| below(whole, path) else null) orelse
        return .{ .inside = false, .starts = namesStarter(path) };
    const is_clear = std.fs.path.isAbsolute(path) and path.len <= max_path_bytes and !goesUp(path);
    const real = if (is_clear) try leadsTo(io, arena, path) else null;
    const inside = if (root != null and real != null) below(root.?, real.?) else null;
    return .{
        .inside = inside != null,
        .starts = namesStarter(named) or (if (inside) |there| namesStarter(there) else false),
    };
}

/// Whether the folder `inner` lies in the folder `outer`, or is it, with the
/// links on the way of both followed. No for a folder that is not there.
pub fn isIn(io: std.Io, arena: Allocator, outer: []const u8, inner: []const u8) Allocator.Error!bool {
    const whole = try realPath(io, arena, outer) orelse return false;
    const part = try realPath(io, arena, inner) orelse return false;
    return below(whole, part) != null;
}

fn realPath(io: std.Io, arena: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// Where the deepest part of `path` that is there really lies; null for a
/// link to nothing, which leads who knows where.
fn leadsTo(io: std.Io, arena: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    var there = path;
    while (true) {
        if (try realPath(io, arena, there)) |real| return real;
        if (std.Io.Dir.cwd().statFile(io, there, .{ .follow_symlinks = false })) |_| return null else |_| {}
        there = std.fs.path.dirname(there) orelse return null;
    }
}

/// Whether a part of `path` leads up. ⚠ `.. ` too: Windows drops dots and
/// spaces at the end of a name.
fn goesUp(path: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (part.len > 1 and std.mem.trimEnd(u8, part, ". ").len == 0) return true;
    }
    return false;
}

/// Whether `path`, one below the project, names one of `agent_files`. A lane
/// (`.claude/worktrees/<name>/`) is a copy of the project and counts like it.
fn namesStarter(path: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    var lane = parts;
    for ([_][]const u8{ ".claude", "worktrees" }) |name| {
        if (!std.mem.eql(u8, lane.next() orelse "", name)) break;
    } else if (lane.next() != null and lane.peek() != null and !goesUp(path)) parts = lane;
    while (parts.next()) |part| {
        for (agent_files) |name| if (isNamed(part, name)) return true;
    }
    return false;
}

/// The longest name `isNamed` can look for.
const max_name_bytes = 32;

/// A long s (U+017F) and the sign for kelvin (U+212A). They are bytes because
/// they are only looked for: a string is words for a person, and the editor's
/// fonts cannot draw them (`editor/chat_glyph_tests.zig`).
const long_s: []const u8 = &.{ 0xc5, 0xbf };
const kelvin_sign: []const u8 = &.{ 0xe2, 0x84, 0xaa };

/// **Whether some system finds the file `name` under `part`** (`name` in lower
/// case). Windows and a Mac take big letters for small ones. Windows drops
/// dots and spaces at the end, and reads what follows a `:` as a part of the
/// file. A Mac takes `long_s` for s and `kelvin_sign` for k, and its old disks
/// leave out marks that nobody sees, so any other letter beyond ASCII is
/// passed over here.
pub fn isNamed(part: []const u8, name: []const u8) bool {
    std.debug.assert(name.len <= max_name_bytes);
    const whole = part[0 .. std.mem.indexOfScalar(u8, part, ':') orelse part.len];
    const bare = std.mem.trimEnd(u8, whole, ". ");
    var plain: [max_name_bytes]u8 = undefined;
    var length: usize = 0;
    for (0..bare.len) |at| {
        const rest = bare[at..];
        const letter: u8 = if (rest[0] < 0x80)
            std.ascii.toLower(rest[0])
        else if (std.mem.startsWith(u8, rest, long_s))
            's'
        else if (std.mem.startsWith(u8, rest, kelvin_sign))
            'k'
        else
            continue;
        if (length == plain.len) return false;
        plain[length] = letter;
        length += 1;
    }
    return std.mem.eql(u8, plain[0..length], name);
}

test {
    _ = @import("project_file_tests.zig");
}
