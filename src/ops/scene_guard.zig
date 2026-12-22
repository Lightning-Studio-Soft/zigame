//! **A save never replaces a scene file nobody could read.**
//!
//! A scene that does not load leaves the world that was there before it: an
//! empty one when a project has just opened. Saving that world to the file's
//! path replaced twenty-five entities with one, over a single mistyped field,
//! or over a file a newer zigame wrote. So every save asks here first:
//!
//!   - **The file holds something this engine cannot read:** refused, with what
//!     is wrong in it. Fixing the file, going back to a checkpoint and saving
//!     under another name all still work.
//!   - **The scene failed to load and has not been loaded since** (the file was
//!     repaired meanwhile): refused too, because the world in memory did not
//!     come from it.
//!
//! The file is read again only when its bytes are not the ones this session
//! last read from it or wrote to it, so an ordinary save costs one hash.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const prefab_ops = @import("prefab_ops.zig");
const prefab_mod = @import("../scene/prefab.zig");
const serialization = @import("../scene/serialization.zig");
const scene_set = @import("../scene/scene_set.zig");
const manifest_mod = @import("../project/manifest.zig");
const Unsaved = @import("unsaved.zig").Unsaved;
const World = @import("../ecs/world.zig").World;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

/// What the session knows about the scene files on disk.
pub const Files = struct {
    /// Files whose bytes this session read or wrote, newest last.
    known: [32]Known = @splat(.{}),
    next: usize = 0,
    /// The scene whose load failed last, until it loads or is written.
    unread: [scene_set.max_path_len]u8 = @splat(0),
    unread_len: usize = 0,
    /// The open scene the last save did not write, and why, until one does.
    unsaved: Unsaved = .{},

    const Known = struct { path: u64 = 0, content: u64 = 0 };

    /// The path of the scene that did not load, "" for none.
    pub fn unreadPath(self: *const Files) []const u8 {
        return self.unread[0..self.unread_len];
    }

    /// `path` holds `bytes`, and the session read them or wrote them.
    pub fn noteGood(self: *Files, path: []const u8, bytes: []const u8) void {
        if (scene_set.samePath(self.unreadPath(), path)) self.unread_len = 0;
        if (scene_set.samePath(self.unsaved.path(), path)) self.unsaved.clear();
        const entry = Known{ .path = pathHash(path), .content = std.hash.Wyhash.hash(0, bytes) };
        for (&self.known) |*known| {
            if (known.path != entry.path) continue;
            known.* = entry;
            return;
        }
        self.known[self.next] = entry;
        self.next = (self.next + 1) % self.known.len;
    }

    /// `path` exists and did not load.
    pub fn noteUnread(self: *Files, path: []const u8) void {
        if (path.len > self.unread.len) return;
        @memcpy(self.unread[0..path.len], path);
        self.unread_len = path.len;
    }

    fn isKnown(self: *const Files, path: []const u8, bytes: []const u8) bool {
        const hash = pathHash(path);
        for (self.known) |known| {
            if (known.path == hash) return known.content == std.hash.Wyhash.hash(0, bytes);
        }
        return false;
    }

    /// Whether the file at `path` holds something else than this session last
    /// read from it or wrote to it: a change the watcher has yet to report.
    pub fn changedSince(self: *const Files, path: []const u8, bytes: []const u8) bool {
        const hash = pathHash(path);
        for (self.known) |known| {
            if (known.path == hash) return known.content != std.hash.Wyhash.hash(0, bytes);
        }
        return false;
    }

    fn pathHash(path: []const u8) u64 {
        var hasher = std.hash.Wyhash.init(1);
        for (path) |byte| hasher.update(&.{if (byte == '\\') '/' else byte});
        return hasher.final();
    }
};

/// Why `path` may not be saved over. `text` is inside the caller's buffer, and
/// short: a log line, which is what the agent is answered with, holds 200 bytes.
pub const Refusal = struct {
    buffer: [384]u8 = undefined,
    len: usize = 0,
    /// The same for a person, who has no tools to name.
    words: []const u8 = "",

    pub fn text(self: *const Refusal) []const u8 {
        return self.buffer[0..self.len];
    }

    fn set(self: *Refusal, comptime format: []const u8, args: anytype) void {
        var writer = std.Io.Writer.fixed(&self.buffer);
        writer.print(format, args) catch {};
        self.len = writer.end;
    }
};

/// Whether a save over `path` would replace something this session never read;
/// `refusal` then says why.
pub fn refuses(session: *Session, path: []const u8, refusal: *Refusal) error{OutOfMemory}!bool {
    const bytes = session.project.readFile(session.allocator, path, serialization.max_scene_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Nothing there to lose; and a path outside the project is the save's
        // own refusal.
        error.FileNotFound, error.PathEscapesProject => return false,
        else => {
            refusal.set("{s} was not saved: the file there could not be read ({s}), and saving would replace it", .{ path, @errorName(err) });
            refusal.words = "Its file could not be read, and saving would replace it.";
            return true;
        },
    };
    defer session.allocator.free(bytes);
    if (std.mem.trim(u8, bytes, " \t\r\n").len == 0) return false;

    const files = &session.scene_files;
    if (!files.isKnown(path, bytes)) {
        var world = World.init(session.allocator);
        defer world.deinit();
        var library = prefab_ops.newPrefabLibrary(session);
        defer library.deinit();
        var diag = serialization.Diag{};
        prefab_mod.loadText(&library, &world, bytes, &diag, null) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
            refusal.set("{s} was not saved: the file there does not load ({s}). Fix it, go back to a checkpoint, or save under another name", .{ path, detail });
            refusal.words = "Its file was changed and no longer opens, and saving would replace it.";
            return true;
        };
    }
    if (files.unread_len > 0 and scene_set.samePath(files.unreadPath(), path)) {
        refusal.set("{s} was not saved: it did not load, so what is open here is not that scene. Load it first (load_scene), or save under another name", .{path});
        refusal.words = "It did not open, so what is here is not what its file holds, and saving would replace it.";
        return true;
    }
    return false;
}

/// `refuses` as a save op's answer: the reason in the log, and the error.
pub fn check(session: *Session, path: []const u8) api.Error!void {
    var refusal = Refusal{};
    if (!try refuses(session, path, &refusal)) return;
    log.err("save_scene: {s}", .{refusal.text()});
    return error.InvalidField;
}

/// Writing the scene at `path` failed with `err`: kept while that scene is
/// open here (`Files.unsaved`). A save under another name is not.
pub fn noteFailedWrite(session: *Session, path: []const u8, err: anyerror) void {
    if (isOpen(session, path)) session.scene_files.unsaved.noteError(path, err);
}

/// The open scene whose last save did not reach its file, and why.
pub fn unsaved(session: *const Session) ?*const Unsaved {
    const kept = &session.scene_files.unsaved;
    return if (kept.isSet() and isOpen(session, kept.path())) kept else null;
}

fn isOpen(session: *const Session, path: []const u8) bool {
    for ([_]?[]const u8{ session.scene_path, session.snapshot_scene_path }) |open| {
        if (open) |name| if (scene_set.samePath(name, path)) return true;
    }
    // What was made with no scene file open has no path to keep it under.
    if (path.len == 0) return session.scene_path == null;
    return session.scene_set.indexOf(path) != null;
}

/// Whether `engine` (a project's `"engine"`) is a later version than this one.
/// Text that is no version is not: `zigame check` speaks about that.
pub fn isNewerEngine(engine: []const u8) bool {
    const theirs = std.SemanticVersion.parse(engine) catch return false;
    const ours = std.SemanticVersion.parse(manifest_mod.engine_version) catch return false;
    return theirs.order(ours) == .gt;
}

/// What every door says about a project a newer zigame made, in `buffer`; null
/// for any other project.
pub fn newerEngineNote(engine: []const u8, buffer: []u8) ?[]const u8 {
    if (!isNewerEngine(engine)) return null;
    return std.fmt.bufPrint(buffer, "made with zigame {s}, and this is zigame {s}: update zigame to open everything in it", .{ engine, manifest_mod.engine_version }) catch null;
}

/// What the editor says when a project opens with something wrong, in `buffer`.
pub fn openingNote(session: *const Session, buffer: []u8) ?[]const u8 {
    const unread = session.scene_files.unreadPath();
    if (newerEngineNote(session.project.manifest().engine, buffer)) |note| return note;
    if (unread.len == 0) return null;
    return std.fmt.bufPrint(buffer, "{s} did not load: see the log. Nothing saves over it.", .{unread}) catch null;
}

test {
    _ = @import("scene_guard_tests.zig");
    _ = @import("unsaved.zig");
}
