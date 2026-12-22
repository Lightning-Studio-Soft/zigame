//! The History list's pictures, as a pane draws them. The files are the
//! session's: `ops/checkpoint_pictures.zig` takes one for every checkpoint,
//! whoever made it, and prunes them; this only reads.
//!
//! **Bytes for one sha have one address for the whole session.** dvui keys its
//! texture cache on the image bytes' POINTER by default
//! (`Texture.ImageSource.InvalidationStrategy.ptr`), so a cache that freed and
//! reallocated would eventually show one checkpoint's picture on another's row.
//! `Cache` therefore never frees before `deinit`: it stops loading past
//! `max_entries` and the later rows draw the plate, and a picture that was
//! replaced (an agent named a better one) keeps its old bytes aside.
const std = @import("std");
const cards = @import("history_cards.zig");
const checkpoint_pictures = @import("../ops/checkpoint_pictures.zig");
const Session = @import("../ops/ops.zig").Session;

const Allocator = std.mem.Allocator;

/// Largest thumbnail file the cache will read: past the raw pixels of one of
/// ours, it is not one of ours.
pub const max_thumb_bytes: usize = 512 * 1024;
/// Thumbnails held in memory at once. Past this the rows fall back to the
/// plate rather than evicting (see the header).
pub const max_entries: usize = 256;

/// The PNG bytes of the thumbnails a pane has drawn, keyed by short sha.
///
/// Loads on demand. A sha with no file on disk is remembered as **absent**, so
/// a missing thumbnail costs one failed open, not one per frame, until the
/// session says it wrote one (`checkpoint_pictures.State.revision`).
pub const Cache = struct {
    allocator: Allocator,
    /// Short sha → PNG bytes, or an empty slice meaning "looked, not there".
    entries: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Bytes of pictures since replaced: drawn once, so never freed early.
    replaced: std.ArrayList([]u8) = .empty,
    /// The session's picture revision these answers are of.
    revision: u64 = 0,

    pub fn init(allocator: Allocator) Cache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Cache) void {
        var iterator = self.entries.iterator();
        while (iterator.next()) |pair| {
            self.allocator.free(pair.key_ptr.*);
            self.allocator.free(pair.value_ptr.*);
        }
        self.entries.deinit(self.allocator);
        self.entries = .empty;
        for (self.replaced.items) |bytes| self.allocator.free(bytes);
        self.replaced.deinit(self.allocator);
        self.replaced = .empty;
    }

    /// The bytes for this checkpoint, or null when there is no thumbnail (the
    /// row draws its plate). `short` is the row's seven-character id.
    pub fn get(self: *Cache, session: *Session, short: []const u8) ?[]const u8 {
        if (short.len == 0) return null;
        self.follow(&session.pictures);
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

    /// Forget what the session has written since the last look.
    fn follow(self: *Cache, pictures: *const checkpoint_pictures.State) void {
        if (self.revision == pictures.revision) return;
        var buffer: [checkpoint_pictures.remembered]checkpoint_pictures.Short = undefined;
        if (pictures.changedSince(self.revision, &buffer)) |written| {
            for (written) |*short| self.forget(short);
        } else {
            self.forgetAll();
        }
        self.revision = pictures.revision;
    }

    /// Forget one checkpoint's answer, so the next `get` looks again.
    pub fn forget(self: *Cache, short: []const u8) void {
        const removed = self.entries.fetchRemove(short) orelse return;
        self.allocator.free(removed.key);
        self.retire(removed.value);
    }

    fn forgetAll(self: *Cache) void {
        var iterator = self.entries.iterator();
        while (iterator.next()) |pair| {
            self.allocator.free(pair.key_ptr.*);
            self.retire(pair.value_ptr.*);
        }
        self.entries.clearRetainingCapacity();
    }

    fn retire(self: *Cache, bytes: []u8) void {
        if (bytes.len == 0) return;
        // Out of memory: leaked rather than an address given to another picture.
        self.replaced.append(self.allocator, bytes) catch {};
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
