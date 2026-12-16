//! Checkpoint thumbnails: the one **impure** half of the history feature.
//!
//! Every checkpoint the editor makes — an agent turn, a direct edit, the Keep
//! card — captures a small preview through the same `ops.screenshot` door the
//! camera button and the agent's tool use, into
//! `.zigame/thumbs/<short sha>.png`. Nothing else about a checkpoint is
//! editor-only, and this is not either: it is a screenshot with a name.
//!
//! Three rules:
//!
//! 1. **A thumbnail is never load-bearing.** Every failure here is silent by
//!    design: a session with no renderer (`error.NotSupported` — a headless
//!    host, a test), a full disk, a checkpoint that committed nothing. The
//!    rows draw a placeholder, which is what they do for every checkpoint the
//!    CLI or another machine made anyway.
//! 2. **The folder is bounded.** After each capture the oldest files past
//!    `history_cards.max_thumbs` are removed, so a project checkpointed for a
//!    year does not carry a year of PNGs.
//! 3. **Bytes for one sha have one address for the whole session.** dvui keys
//!    its texture cache on the image bytes' POINTER by default
//!    (`Texture.ImageSource.InvalidationStrategy.ptr`), so a cache that freed
//!    and reallocated would eventually show one checkpoint's picture on
//!    another's row. `Cache` therefore never evicts: it stops loading past
//!    `max_entries` instead, and the placeholder takes over.
const std = @import("std");
const api = @import("../ops/api.zig");
const cards = @import("history_cards.zig");
const Session = @import("../ops/ops.zig").Session;
const log = @import("../util/log.zig").scoped(.history);

const Allocator = std.mem.Allocator;

/// Largest thumbnail file the cache will read. A 192×108 PNG of a rendered
/// scene is a few kilobytes; anything past this is not one of ours.
pub const max_thumb_bytes: usize = 512 * 1024;
/// Thumbnails held in memory at once. Past this the rows fall back to the
/// placeholder rather than evicting (see rule 3 in the header).
pub const max_entries: usize = 256;

/// Capture the thumbnail for `commit` (a full or short sha). Best effort:
/// every failure is a debug line, never an error the caller has to handle,
/// because a missing picture must not fail a checkpoint.
pub fn capture(session: *Session, allocator: Allocator, commit: []const u8) void {
    if (commit.len == 0) return;
    var path_buffer: [64]u8 = undefined;
    const path = cards.thumbPath(&path_buffer, commit);
    session.ops().screenshot(.{
        .path = path,
        .width = cards.thumb_width,
        .height = cards.thumb_height,
        // The editor camera: the person's own view of what they just changed,
        // which is what makes a strip of thumbnails readable. The game camera
        // may not be looking at the edit at all.
        .camera = .editor,
    }) catch |err| {
        // `NotSupported` is the ordinary case for a session with no renderer
        // (a headless host, a unit test) and says nothing worth a log line.
        if (err != error.NotSupported) log.warn("thumbnail for {s}: {s}", .{ path, @errorName(err) });
        return;
    };
    prune(session, allocator);
}

/// Remove the oldest thumbnails past `history_cards.max_thumbs`. Silent on
/// every failure, like `capture`.
pub fn prune(session: *Session, allocator: Allocator) void {
    const folder = session.project.resolve(allocator, cards.thumb_dir) catch return;
    defer allocator.free(folder);
    var dir = std.Io.Dir.cwd().openDir(session.io, folder, .{ .iterate = true }) catch return;
    defer dir.close(session.io);

    var names: std.ArrayList(Entry) = .empty;
    defer {
        for (names.items) |entry| allocator.free(entry.name);
        names.deinit(allocator);
    }
    var walker = dir.iterate();
    while (walker.next(session.io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".png")) continue;
        const stat = dir.statFile(session.io, entry.name, .{}) catch continue;
        const copy = allocator.dupe(u8, entry.name) catch continue;
        names.append(allocator, .{ .name = copy, .modified = stat.mtime.nanoseconds }) catch {
            allocator.free(copy);
            continue;
        };
    }

    const extra = cards.pruneCount(names.items.len);
    if (extra == 0) return;
    std.mem.sort(Entry, names.items, {}, olderFirst);
    for (names.items[0..extra]) |entry| {
        dir.deleteFile(session.io, entry.name) catch |err| {
            log.warn("thumbnail {s} not pruned: {s}", .{ entry.name, @errorName(err) });
        };
    }
}

/// One file in the thumbnail folder, for the prune ordering.
const Entry = struct {
    name: []const u8,
    /// Modification time in nanoseconds (`std.Io.Timestamp.nanoseconds`).
    modified: i96,
};

fn olderFirst(_: void, left: Entry, right: Entry) bool {
    return left.modified < right.modified;
}

/// The PNG bytes of the thumbnails a pane has drawn, keyed by short sha.
///
/// Loads on demand and never frees until `deinit`, which is what keeps the
/// bytes at one address for the whole session (rule 3 in the header). A sha
/// with no file on disk is remembered as **absent**, so a missing thumbnail
/// costs one failed open, not one per frame.
pub const Cache = struct {
    allocator: Allocator,
    /// Short sha → PNG bytes, or an empty slice meaning "looked, not there".
    entries: std.StringHashMapUnmanaged([]u8) = .empty,

    pub fn init(allocator: Allocator) Cache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Cache) void {
        var iterator = self.entries.iterator();
        while (iterator.next()) |pair| {
            self.allocator.free(pair.key_ptr.*);
            if (pair.value_ptr.*.len > 0) self.allocator.free(pair.value_ptr.*);
        }
        self.entries.deinit(self.allocator);
        self.entries = .empty;
    }

    /// The bytes for this checkpoint, or null when there is no thumbnail (the
    /// row draws a placeholder). `short` is the row's seven-character id.
    pub fn get(self: *Cache, session: *Session, short: []const u8) ?[]const u8 {
        if (short.len == 0) return null;
        if (self.entries.get(short)) |bytes| return if (bytes.len > 0) bytes else null;
        if (self.entries.count() >= max_entries) return null;

        const bytes = self.load(session, short);
        const key = self.allocator.dupe(u8, short) catch {
            if (bytes) |owned| self.allocator.free(owned);
            return null;
        };
        self.entries.put(self.allocator, key, bytes orelse &.{}) catch {
            self.allocator.free(key);
            if (bytes) |owned| self.allocator.free(owned);
            return null;
        };
        return bytes;
    }

    /// Forget one checkpoint's answer, so the next `get` looks again — what a
    /// fresh capture for a sha that was missing needs.
    pub fn forget(self: *Cache, short: []const u8) void {
        if (self.entries.fetchRemove(short)) |removed| {
            self.allocator.free(removed.key);
            if (removed.value.len > 0) self.allocator.free(removed.value);
        }
    }

    fn load(self: *Cache, session: *Session, short: []const u8) ?[]u8 {
        var path_buffer: [64]u8 = undefined;
        const relative = cards.thumbPath(&path_buffer, short);
        const absolute = session.project.resolve(self.allocator, relative) catch return null;
        defer self.allocator.free(absolute);
        return std.Io.Dir.cwd().readFileAlloc(
            session.io,
            absolute,
            self.allocator,
            .limited(max_thumb_bytes),
        ) catch null;
    }
};

test {
    _ = @import("history_thumbs_tests.zig");
}
