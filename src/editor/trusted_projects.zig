//! **The folders this person trusted** (docs/PRIVACY.md → "Trusting a
//! project"), remembered OUTSIDE every project — a cloned project cannot mark
//! itself trusted. One JSON file per user beside the recent list:
//! `%APPDATA%\zigame\trusted.json`, `$XDG_CONFIG_HOME/zigame/trusted.json` or
//! `~/.config/zigame/trusted.json`.
//!
//! ```json
//! { "version": 1,
//!   "projects": [ { "path": "D:\\games\\MyGame", "digest": "3f…", "trusted_at": 1756900000 } ] }
//! ```
//!
//! A record is the folder's canonical path AND the digest of what the trust
//! card listed (`project/trust.zig`): the same folder with a new hook, server
//! or tools file reads as `changed`, and the card asks again.
//!
//! Rules, all covered by `trusted_projects_tests.zig`:
//!
//! - **A missing or corrupt file trusts nothing**: every folder asks.
//! - Paths compare the way `recent.zig` compares them (case-insensitively on
//!   Windows, either separator).
//! - Writes are whole, and two zigames that write at the same moment both keep
//!   what they added (`util/whole_file.zig`).
//! - **A test build never touches the person's own file**: `filePath` answers
//!   null in one, unless `override_variable` names a file.
//!
//! Zero C dependencies: file access through the caller's `std.Io`, the folder
//! through `user_paths.zig`.
const std = @import("std");
const builtin = @import("builtin");
const user_paths = @import("user_paths.zig");
const recent = @import("recent.zig");
const trust = @import("../project/trust.zig");
const whole_file = @import("../util/whole_file.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.trust);

/// Bumped when the shape changes incompatibly.
pub const format_version: u32 = 1;
/// File name inside the per-user config directory.
pub const file_name = "trusted.json";
/// Largest file read.
pub const max_file_bytes: usize = 1 << 20;
/// Most folders kept; the oldest record falls off.
pub const max_entries: usize = 512;

/// **`ZIGAME_TRUSTED_PROJECTS=<file>`** points the editor at another list —
/// how a live drive tries the trust card without touching the person's own.
pub const override_variable = "ZIGAME_TRUSTED_PROJECTS";

/// One trusted folder.
pub const Entry = struct {
    /// The canonical project root (what `Project.root` holds).
    path: []const u8,
    /// `trust.Report.digestHex` of what the card listed when it was trusted.
    digest: []const u8 = "",
    /// Unix seconds, UTC; 0 when unknown.
    trusted_at: i64 = 0,
};

/// The on-disk shape.
pub const File = struct {
    version: u32 = format_version,
    projects: []const Entry = &.{},
};

/// Where a folder stands.
pub const Standing = enum {
    /// Never trusted here (or removed from the list).
    unknown,
    /// Trusted, and it lists exactly what it listed then.
    trusted,
    /// Trusted once, but what it could run has changed since.
    changed,
};

/// The list, newest first, owning its strings.
pub const List = struct {
    allocator: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    arena: std.heap.ArenaAllocator,

    pub fn init(allocator: Allocator) List {
        return .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *List) void {
        self.entries.deinit(self.allocator);
        self.arena.deinit();
    }

    pub fn items(self: *const List) []const Entry {
        return self.entries.items;
    }

    /// Where `path` stands against `digest`.
    pub fn standing(self: *const List, path: []const u8, digest: []const u8) Standing {
        const entry = self.find(path) orelse return .unknown;
        return if (std.mem.eql(u8, entry.digest, digest)) .trusted else .changed;
    }

    /// The record for `path`, if any.
    pub fn find(self: *const List, path: []const u8) ?Entry {
        for (self.entries.items) |entry| {
            if (recent.samePath(entry.path, path)) return entry;
        }
        return null;
    }

    /// Trust `path` as it is now (`digest`), replacing any older record.
    pub fn trustFolder(self: *List, path: []const u8, digest: []const u8, now: i64) Allocator.Error!void {
        _ = self.remove(path);
        const owned: Entry = .{
            .path = try self.arena.allocator().dupe(u8, path),
            .digest = try self.arena.allocator().dupe(u8, digest),
            .trusted_at = now,
        };
        try self.entries.insert(self.allocator, 0, owned);
        while (self.entries.items.len > max_entries) _ = self.entries.pop();
    }

    /// Forget `path`; whether it was there.
    pub fn remove(self: *List, path: []const u8) bool {
        var removed = false;
        var index: usize = 0;
        while (index < self.entries.items.len) {
            if (recent.samePath(self.entries.items[index].path, path)) {
                _ = self.entries.orderedRemove(index);
                removed = true;
                continue;
            }
            index += 1;
        }
        return removed;
    }

    /// The JSON written to disk. Caller frees.
    pub fn encode(self: *const List, allocator: Allocator) ![]u8 {
        const file: File = .{ .projects = self.entries.items };
        const json = try std.json.Stringify.valueAlloc(allocator, file, .{ .whitespace = .indent_2 });
        defer allocator.free(json);
        return std.mem.concat(allocator, u8, &.{ json, "\n" });
    }
};

/// Parse a list; anything unreadable is an empty one (every folder asks).
pub fn decode(allocator: Allocator, bytes: []const u8) List {
    var list = List.init(allocator);
    const parsed = std.json.parseFromSlice(File, allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err| {
        log.warn("{s}: unreadable ({s}); no folder is trusted until it is written again", .{ file_name, @errorName(err) });
        return list;
    };
    defer parsed.deinit();
    for (parsed.value.projects) |entry| {
        if (entry.path.len == 0 or entry.digest.len == 0) continue;
        if (list.entries.items.len >= max_entries) break;
        const owned: Entry = .{
            .path = list.arena.allocator().dupe(u8, entry.path) catch break,
            .digest = list.arena.allocator().dupe(u8, entry.digest) catch break,
            .trusted_at = entry.trusted_at,
        };
        list.entries.append(allocator, owned) catch break;
    }
    return list;
}

/// Read the list at `path`. Missing or corrupt reads as empty.
pub fn loadFile(allocator: Allocator, io: std.Io, path: []const u8) List {
    return loadToChange(allocator, io, path) catch |err| {
        log.warn("{s} not read ({s})", .{ path, @errorName(err) });
        return List.init(allocator);
    };
}

/// `loadFile` for one that is written back: a list that is there and cannot be
/// read now is an error, so an empty one never takes its place.
fn loadToChange(allocator: Allocator, io: std.Io, path: []const u8) !List {
    const read = whole_file.read(allocator, io, path, max_file_bytes) catch |err| switch (err) {
        error.StreamTooLong => null, // No list of ours.
        else => return err,
    };
    const bytes = read orelse return List.init(allocator);
    defer allocator.free(bytes);
    return decode(allocator, bytes);
}

/// Write the list to `path` whole, creating its folder. Whoever read it from
/// there took its turn first (`remember`).
pub fn saveFile(list: *const List, allocator: Allocator, io: std.Io, path: []const u8) !void {
    const json = try list.encode(allocator);
    defer allocator.free(json);
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    try whole_file.replace(io, path, json, .{});
}

/// This user's list file: `override_variable` when set, else the per-user
/// config directory. **Null in a test build without the override**, so no
/// test ever reads or writes the person's own list; null too when the
/// machine names no config directory (then every folder asks). Caller frees.
pub fn filePath(allocator: Allocator) ?[]u8 {
    var environ = user_paths.readEnv(allocator) orelse return null;
    defer environ.deinit();
    if (environ.get(override_variable)) |requested| {
        if (requested.len > 0) return allocator.dupe(u8, requested) catch null;
    }
    if (builtin.is_test) return null;
    const dir = user_paths.configDir(allocator) orelse return null;
    defer allocator.free(dir);
    return std.fs.path.join(allocator, &.{ dir, file_name }) catch null;
}

/// Where the folder at `root` stands in the list at `file` (null: no list —
/// every folder is unknown).
pub fn standingIn(allocator: Allocator, io: std.Io, file: ?[]const u8, root: []const u8, digest: []const u8) Standing {
    const path = file orelse return .unknown;
    var list = loadFile(allocator, io, path);
    defer list.deinit();
    return list.standing(root, digest);
}

/// Record `root` as trusted with `digest` in the list at `file`. Failures are
/// logged and answered false: the person is asked again next time, which is
/// the safe way round.
pub fn remember(allocator: Allocator, io: std.Io, file: ?[]const u8, root: []const u8, digest: []const u8) bool {
    const path = file orelse {
        log.info("no per-user config directory; trusting {s} for this session only", .{root});
        return false;
    };
    var turn = whole_file.Turn.take(io, path) catch |err| {
        log.warn("{s} not written ({s}); {s} will ask again", .{ path, @errorName(err), root });
        return false;
    };
    defer turn.end(io);
    var list = loadToChange(allocator, io, path) catch |err| {
        log.warn("{s} not read ({s}); {s} will ask again", .{ path, @errorName(err), root });
        return false;
    };
    defer list.deinit();
    list.trustFolder(root, digest, recent.nowSeconds(io)) catch |err| {
        log.warn("trust for {s} not recorded ({s})", .{ root, @errorName(err) });
        return false;
    };
    saveFile(&list, allocator, io, path) catch |err| {
        log.warn("{s} not written ({s}); {s} will ask again", .{ path, @errorName(err), root });
        return false;
    };
    return true;
}

/// Forget `root` in the list at `file`; whether it was there.
pub fn forget(allocator: Allocator, io: std.Io, file: []const u8, root: []const u8) bool {
    var turn = whole_file.Turn.take(io, file) catch |err| {
        log.warn("{s} not written ({s}); {s} is still trusted", .{ file, @errorName(err), root });
        return false;
    };
    defer turn.end(io);
    var list = loadToChange(allocator, io, file) catch |err| {
        log.warn("{s} not read ({s}); {s} is still trusted", .{ file, @errorName(err), root });
        return false;
    };
    defer list.deinit();
    if (!list.remove(root)) return false;
    saveFile(&list, allocator, io, file) catch |err| {
        log.warn("{s} not written ({s})", .{ file, @errorName(err) });
        return false;
    };
    return true;
}

/// **A project the person just made is trusted** (`zigame new`, the welcome
/// sheet's Create and an example's "Open a copy"): its files are the engine's
/// own. Scans it and records it in this user's list; quiet when there is no
/// list (a test build, a machine with no config directory).
pub fn trustNewProject(allocator: Allocator, io: std.Io, root: []const u8) void {
    const file = filePath(allocator) orelse return;
    defer allocator.free(file);
    trustNewProjectIn(allocator, io, file, root);
}

/// The same, in the list at `file`.
pub fn trustNewProjectIn(allocator: Allocator, io: std.Io, file: []const u8, root: []const u8) void {
    var report = trust.scan(allocator, io, root) catch return;
    defer report.deinit();
    // What lies above the project is not the engine's: the card asks.
    for (report.items) |item| if (std.mem.startsWith(u8, item.file, "../")) return;
    const digest = report.digestHex();
    _ = remember(allocator, io, file, root, &digest);
}

test {
    _ = @import("trusted_projects_tests.zig");
}
