//! The recent-projects list the welcome sheet shows (`docs/PROJECT_FORMAT.md` →
//! "Per-user files"). One JSON file per user — `%APPDATA%\zigame\recent.json`,
//! `$XDG_CONFIG_HOME/zigame/recent.json` or `~/.config/zigame/recent.json` —
//! holding at most `max_entries` projects, most recently opened first.
//! `ZIGAME_RECENT_PROJECTS=<file>` points it at another file (a driven or
//! scratch run), and a test build without it keeps no list.
//!
//! ```json
//! { "version": 1,
//!   "projects": [ { "path": "D:\\games\\MyGame", "name": "My Game", "opened_at": 1756900000 } ] }
//! ```
//!
//! Rules, all covered by `recent_tests.zig`:
//!
//! - **A missing or corrupt file is an empty list, never an error.** This is a
//!   convenience; nothing in the engine depends on it.
//! - `note` is called on **every** project open (from the welcome sheet, from
//!   `zigame editor <dir>`, from a template just created) with the canonical
//!   project root, so the list is de-duplicated by path and re-ordered rather
//!   than appended to. Paths compare case-insensitively on Windows.
//! - Writes are **whole**, and two windows that write at the same moment both
//!   keep what they added (`util/whole_file.zig`).
//! - Unknown keys are ignored on read, so a newer engine's file still opens.
//!
//! Zero C dependencies: file access goes through the caller's `std.Io` and the
//! per-user directory through `user_paths.zig`.
const std = @import("std");
const builtin = @import("builtin");
const list_find = @import("list_find.zig");
const user_paths = @import("user_paths.zig");
const whole_file = @import("../util/whole_file.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.recent);
const is_windows = builtin.os.tag == .windows;

/// Bumped when the shape changes incompatibly; a file with another version is
/// read for what it has (unknown keys are ignored) and rewritten as this one.
pub const format_version: u32 = 1;

/// Most projects kept. The oldest fall off the end. Fifty, not ten: the
/// welcome sheet folds the ones that can't be found into one line and offers a
/// search once the list is long, so a long list costs no room, while ten pushed
/// a project out after a few days of trying templates.
pub const max_entries: usize = 50;

/// Largest recent file we will read (a full list is well under 4 KB).
pub const max_file_bytes: usize = 64 * 1024;

/// File name inside the per-user config directory.
pub const file_name = "recent.json";

/// **`ZIGAME_RECENT_PROJECTS=<file>`** points the editor at another list —
/// how a driven or scratch run opens projects without writing the person's
/// own (run 6's driven run wrote it), as `ZIGAME_TRUSTED_PROJECTS` does for
/// trust.
pub const override_variable = "ZIGAME_RECENT_PROJECTS";

/// One remembered project.
pub const Entry = struct {
    /// Absolute, canonical project root (what `Project.root` holds).
    path: []const u8,
    /// The manifest's `name` when it was opened, for the list row.
    name: []const u8 = "",
    /// Unix seconds, UTC. 0 when unknown.
    opened_at: i64 = 0,
};

/// The on-disk shape.
pub const File = struct {
    version: u32 = format_version,
    projects: []const Entry = &.{},
};

/// An ordered list (most recent first) owning its strings.
pub const List = struct {
    allocator: Allocator,
    entries: std.ArrayList(Entry),
    /// Owns every `path` / `name` in `entries`.
    arena: std.heap.ArenaAllocator,

    /// An empty list.
    pub fn init(allocator: Allocator) List {
        return .{
            .allocator = allocator,
            .entries = .empty,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *List) void {
        self.entries.deinit(self.allocator);
        self.arena.deinit();
    }

    /// The entries, most recently opened first.
    pub fn items(self: *const List) []const Entry {
        return self.entries.items;
    }

    /// Put `entry` at the front, dropping any earlier record of the same path
    /// and anything past `max_entries`. Strings are copied into the list.
    pub fn touch(self: *List, entry: Entry) !void {
        const owned: Entry = .{
            .path = try self.arena.allocator().dupe(u8, entry.path),
            .name = try self.arena.allocator().dupe(u8, entry.name),
            .opened_at = entry.opened_at,
        };
        var index: usize = 0;
        while (index < self.entries.items.len) {
            if (samePath(self.entries.items[index].path, owned.path)) {
                _ = self.entries.orderedRemove(index);
                continue;
            }
            index += 1;
        }
        try self.entries.insert(self.allocator, 0, owned);
        while (self.entries.items.len > max_entries) _ = self.entries.pop();
    }

    /// Forget the entry for `path`; the folder itself is never touched.
    /// Answers whether there was one.
    pub fn remove(self: *List, path: []const u8) bool {
        var found = false;
        var index: usize = 0;
        while (index < self.entries.items.len) {
            if (samePath(self.entries.items[index].path, path)) {
                _ = self.entries.orderedRemove(index);
                found = true;
                continue;
            }
            index += 1;
        }
        return found;
    }

    /// **A project that moved**: the entry for `old_path` points at `new_path`
    /// from now on, in the same place in the list, keeping its name and time.
    /// Another entry for `new_path` is dropped, so the folder is listed once.
    /// Answers whether `old_path` was listed.
    pub fn relocate(self: *List, old_path: []const u8, new_path: []const u8) !bool {
        var found: ?usize = null;
        for (self.entries.items, 0..) |entry, index| {
            if (samePath(entry.path, old_path)) {
                found = index;
                break;
            }
        }
        var moved = found orelse return false;
        self.entries.items[moved].path = try self.arena.allocator().dupe(u8, new_path);
        var index: usize = 0;
        while (index < self.entries.items.len) {
            if (index != moved and samePath(self.entries.items[index].path, new_path)) {
                _ = self.entries.orderedRemove(index);
                if (index < moved) moved -= 1;
                continue;
            }
            index += 1;
        }
        return true;
    }

    /// Newest first by `opened_at`; an unknown time (0) goes last, and equal
    /// times keep the file's order. The file is written newest first already,
    /// but a hand-edited one or another engine's need not be.
    pub fn sortNewestFirst(self: *List) void {
        std.sort.insertion(Entry, self.entries.items, {}, newerFirst);
    }

    /// Append an entry as it was read from the file (no re-ordering, no cap).
    fn appendRaw(self: *List, entry: Entry) !void {
        try self.entries.append(self.allocator, .{
            .path = try self.arena.allocator().dupe(u8, entry.path),
            .name = try self.arena.allocator().dupe(u8, entry.name),
            .opened_at = entry.opened_at,
        });
    }

    /// The list as the JSON written to disk (indented, trailing newline).
    /// Caller frees.
    pub fn encode(self: *const List, allocator: Allocator) ![]u8 {
        const file: File = .{ .version = format_version, .projects = self.entries.items };
        const json = try std.json.Stringify.valueAlloc(allocator, file, .{ .whitespace = .indent_2 });
        defer allocator.free(json);
        return std.mem.concat(allocator, u8, &.{ json, "\n" });
    }
};

/// Parse `bytes` into a list. A syntax error, a wrong shape or a non-array
/// `projects` all yield an empty list; entries without a path are skipped.
pub fn decode(allocator: Allocator, bytes: []const u8) List {
    var list = List.init(allocator);
    const parsed = std.json.parseFromSlice(File, allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err| {
        log.warn("{s}: unreadable ({s}); starting an empty list", .{ file_name, @errorName(err) });
        return list;
    };
    defer parsed.deinit();
    for (parsed.value.projects) |entry| {
        if (entry.path.len == 0) continue;
        list.appendRaw(entry) catch break;
    }
    return list;
}

/// Read the list at `path` (absolute). Missing or corrupt reads as empty.
pub fn loadFile(allocator: Allocator, io: std.Io, path: []const u8) List {
    return loadToChange(allocator, io, path) catch |err| {
        log.warn("{s} not read ({s}); starting an empty list", .{ path, @errorName(err) });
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

/// What a person changed in the list on their screen: the project at `path` is
/// forgotten, or listed at `to` from now on.
pub const Change = struct {
    path: []const u8,
    to: ?[]const u8 = null,
};

/// Make `changes` in the list at `file` as it is now, not as the screen read
/// it: what another window opened since then stays in it.
pub fn change(allocator: Allocator, io: std.Io, file: []const u8, changes: []const Change) !void {
    var turn: whole_file.Turn = try .take(io, file);
    defer turn.end(io);
    var list = try loadToChange(allocator, io, file);
    defer list.deinit();
    for (changes) |one| {
        if (one.to) |to| _ = try list.relocate(one.path, to) else _ = list.remove(one.path);
    }
    try saveFile(&list, allocator, io, file);
}

/// Write the list to `path` (absolute) whole, creating the directory. Whoever
/// read it from there took its turn first (`note`).
pub fn saveFile(list: *const List, allocator: Allocator, io: std.Io, path: []const u8) !void {
    const json = try list.encode(allocator);
    defer allocator.free(json);
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    try whole_file.replace(io, path, json, .{});
}

/// The absolute path of this user's recent file (`override_variable` when
/// set), or null when the environment names no config directory. Caller frees.
pub fn filePath(allocator: Allocator) ?[]u8 {
    var environ = user_paths.readEnv(allocator) orelse return null;
    defer environ.deinit();
    return filePathFrom(allocator, &environ);
}

/// `filePath` read from `environ`: `override_variable` when it names a file,
/// else the per-user config directory — and **null in a test build** without
/// the override, so no test that opens a project writes the person's list.
/// Caller frees.
pub fn filePathFrom(allocator: Allocator, environ: *const std.process.Environ.Map) ?[]u8 {
    if (environ.get(override_variable)) |requested| {
        if (requested.len > 0) return allocator.dupe(u8, requested) catch null;
    }
    if (builtin.is_test) return null;
    const dir = user_paths.configDirWith(allocator, user_paths.envFromMap(environ)) orelse return null;
    defer allocator.free(dir);
    return std.fs.path.join(allocator, &.{ dir, file_name }) catch null;
}

/// Load this user's list (empty when there is none).
pub fn load(allocator: Allocator, io: std.Io) List {
    const path = filePath(allocator) orelse return List.init(allocator);
    defer allocator.free(path);
    return loadFile(allocator, io, path);
}

/// Record a project open: move `path` to the front of this user's list with the
/// current wall-clock time and save it. False when another zigame is writing the
/// list: ask again on a later frame, for only the `last` time waits. Any other
/// failure is logged, never returned — the list is a convenience and must not
/// break opening a project.
pub fn note(allocator: Allocator, io: std.Io, path: []const u8, name: []const u8, last: bool) bool {
    const file = filePath(allocator) orelse {
        log.info("no per-user config directory; the recent list is not kept", .{});
        return true;
    };
    defer allocator.free(file);
    return noteOnce(allocator, io, file, path, name, last);
}

/// `note` in the list at `file`.
pub fn noteOnce(allocator: Allocator, io: std.Io, file: []const u8, path: []const u8, name: []const u8, last: bool) bool {
    var turn = (if (last) whole_file.Turn.take(io, file) else whole_file.Turn.takeNow(io, file)) catch |err| {
        if (last) log.warn("{s} not written ({s})", .{ file, @errorName(err) });
        return false;
    };
    defer turn.end(io);
    noteInTurn(allocator, io, file, path, name) catch |err| log.warn("{s} not written ({s})", .{ file, @errorName(err) });
    return true;
}

/// `note` in the list at `file`, after waiting for the turn.
pub fn noteIn(allocator: Allocator, io: std.Io, file: []const u8, path: []const u8, name: []const u8) !void {
    var turn: whole_file.Turn = try .take(io, file);
    defer turn.end(io);
    try noteInTurn(allocator, io, file, path, name);
}

fn noteInTurn(allocator: Allocator, io: std.Io, file: []const u8, path: []const u8, name: []const u8) !void {
    var list = try loadToChange(allocator, io, file);
    defer list.deinit();
    try list.touch(.{ .path = path, .name = name, .opened_at = nowSeconds(io) });
    try saveFile(&list, allocator, io, file);
}

fn newerFirst(_: void, left: Entry, right: Entry) bool {
    return left.opened_at > right.opened_at;
}

/// **A path the way a row shows it**: under `home` it starts with `~`
/// ("~/zigame/sky-climb"); anything else is the path itself. Written into
/// `buffer`; a path that does not fit comes back unchanged.
pub fn shortPath(buffer: []u8, path: []const u8, home: []const u8) []const u8 {
    const trimmed_home = std.mem.trimEnd(u8, home, "/\\");
    if (trimmed_home.len == 0 or path.len <= trimmed_home.len) return path;
    if (!samePath(path[0..trimmed_home.len], trimmed_home)) return path;
    const next = path[trimmed_home.len];
    if (next != '/' and next != '\\') return path;
    const rest = path[trimmed_home.len..];
    if (rest.len + 1 > buffer.len) return path;
    buffer[0] = '~';
    @memcpy(buffer[1..][0..rest.len], rest);
    return buffer[0 .. rest.len + 1];
}

/// Whether `entry` answers a search: every word of `query` is in its name or
/// its path, whatever the case. An empty query matches everything.
pub fn matches(entry: Entry, query: []const u8) bool {
    return list_find.foundIn(query, &.{&.{ entry.name, entry.path }});
}

/// Wall-clock Unix seconds.
pub fn nowSeconds(io: std.Io) i64 {
    return @divFloor(std.Io.Timestamp.now(io, .real).toMilliseconds(), 1000);
}

/// Two project roots are the same project. Windows paths compare
/// case-insensitively and either separator counts.
pub fn samePath(left: []const u8, right: []const u8) bool {
    const trimmed_left = std.mem.trimEnd(u8, left, "/\\");
    const trimmed_right = std.mem.trimEnd(u8, right, "/\\");
    if (trimmed_left.len != trimmed_right.len) return false;
    for (trimmed_left, trimmed_right) |left_byte, right_byte| {
        const one = normalizeByte(left_byte);
        const other = normalizeByte(right_byte);
        if (one != other) return false;
    }
    return true;
}

fn normalizeByte(byte: u8) u8 {
    if (!is_windows) return byte;
    if (byte == '/') return '\\';
    return std.ascii.toLower(byte);
}

/// "just now" / "12 minutes ago" / "3 hours ago" / "yesterday" / "5 days ago" /
/// "2026-07-18" — how a recent row reports its age. Written into `buffer`
/// (48 bytes is always enough); an unknown time reads as "".
pub fn describeAge(buffer: []u8, opened_at: i64, now: i64) []const u8 {
    if (opened_at <= 0) return "";
    const delta = now - opened_at;
    if (delta < 0) return "just now";
    const minutes = @divFloor(delta, 60);
    if (minutes < 1) return "just now";
    if (minutes < 60) return plural(buffer, minutes, "minute");
    const hours = @divFloor(minutes, 60);
    if (hours < 24) return plural(buffer, hours, "hour");
    const days = @divFloor(hours, 24);
    if (days == 1) return "yesterday";
    if (days < 30) return plural(buffer, days, "day");
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, opened_at)) };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
    }) catch "";
}

fn plural(buffer: []u8, count: i64, unit: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{d} {s}{s} ago", .{ count, unit, if (count == 1) "" else "s" }) catch "";
}

test {
    _ = @import("recent_tests.zig");
}
