//! **Talk and quest files, by path** (docs/STORY.md): read on first use and kept
//! until one changes. One that will not read is warned about once, with the
//! reason, and left alone until then; one that did read before stays as it was.
//! (A time line holds others: `timeline_cache.zig` is its own.)
const std = @import("std");
const story_json = @import("story_json.zig");
const timeline_cache = @import("timeline_cache.zig");
const log = @import("../util/log.zig").scoped(.story);

const Allocator = std.mem.Allocator;
const Diag = story_json.Diag;

/// A cache of `Parsed`; `format` is the file's module: its `extension`,
/// `max_bytes` and `parse(arena, text, diag)`.
pub fn Cache(comptime Parsed: type, comptime format: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        /// The project's folder; every path is under it.
        root: []const u8 = "",
        files: Files = .empty,
        /// What they were before the last change.
        old: Files = .empty,
        /// Paths that failed, so a bad file warns once and not sixty times a second.
        failed: std.StringHashMapUnmanaged(void) = .empty,

        const Files = std.StringHashMapUnmanaged(*Held);
        const Held = struct {
            arena_state: std.heap.ArenaAllocator,
            parsed: Parsed,
            digest: u64,
        };

        pub fn init(allocator: Allocator, root: []const u8) Self {
            return .{ .allocator = allocator, .root = root };
        }

        pub fn deinit(self: *Self) void {
            self.forget(&self.files);
            self.forget(&self.old);
            self.forgetFailed();
            self.files.deinit(self.allocator);
            self.old.deinit(self.allocator);
            self.failed.deinit(self.allocator);
        }

        /// The file at `path` changed: all of them are read again when they are
        /// asked for.
        pub fn invalidate(self: *Self, path: []const u8) void {
            if (!std.mem.endsWith(u8, path, format.extension)) return;
            var files = self.files.iterator();
            while (files.next()) |entry| {
                if (self.old.fetchRemove(entry.key_ptr.*)) |older| self.let(older.key, older.value);
                self.old.put(self.allocator, entry.key_ptr.*, entry.value_ptr.*) catch self.let(entry.key_ptr.*, entry.value_ptr.*);
            }
            self.files.clearRetainingCapacity();
            self.forgetFailed();
        }

        /// Another run begins: what will not read now is not there.
        pub fn forgetOld(self: *Self) void {
            self.forget(&self.old);
        }

        /// The file at `path`; when it will not read (warned about once), as it
        /// was when it last did, or null.
        pub fn get(self: *Self, path: []const u8) ?*const Parsed {
            if (path.len == 0) return null;
            if (self.files.get(path)) |held| return &held.parsed;
            if (!self.failed.contains(path)) {
                var diag: Diag = .{};
                if (self.load(path, &diag)) |parsed| return parsed else |_| {}
                log.warn("{s}: {s}{s}", .{ path, diag.message(), if (self.old.contains(path)) timeline_cache.goes_on else "" });
                if (self.allocator.dupe(u8, path)) |key| {
                    self.failed.put(self.allocator, key, {}) catch self.allocator.free(key);
                } else |_| {}
            }
            return if (self.old.get(path)) |held| &held.parsed else null;
        }

        /// The file as it was last read, without reading it now.
        pub fn peek(self: *const Self, path: []const u8) ?*const Parsed {
            const held = self.files.get(path) orelse self.old.get(path) orelse return null;
            return &held.parsed;
        }

        /// What tells what `peek` answers from another reading of the same file.
        pub fn digestOf(self: *const Self, path: []const u8) u64 {
            const held = self.files.get(path) orelse self.old.get(path) orelse return 0;
            return held.digest;
        }

        /// The file as it is now, or the reason when it will not read.
        pub fn load(self: *Self, path: []const u8, diag: *Diag) story_json.Error!*const Parsed {
            if (self.files.get(path)) |held| return &held.parsed;
            const text = timeline_cache.readUnder(self.allocator, self.root, path, format.max_bytes, diag) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InvalidField,
            };
            defer self.allocator.free(text);
            return self.keep(path, text, diag);
        }

        /// Put a file under `path` as if it were read from there: tests. One that
        /// is there already has changed.
        pub fn put(self: *Self, path: []const u8, text: []const u8, diag: *Diag) story_json.Error!void {
            if (self.files.contains(path)) self.invalidate(path);
            _ = try self.keep(path, text, diag);
        }

        fn keep(self: *Self, path: []const u8, text: []const u8, diag: *Diag) story_json.Error!*const Parsed {
            const held = try self.allocator.create(Held);
            errdefer self.allocator.destroy(held);
            held.* = .{ .arena_state = .init(self.allocator), .parsed = undefined, .digest = std.hash.Wyhash.hash(0, text) };
            errdefer held.arena_state.deinit();
            held.parsed = try format.parse(held.arena_state.allocator(), text, diag);
            const key = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(key);
            try self.files.put(self.allocator, key, held);
            if (self.old.fetchRemove(path)) |older| self.let(older.key, older.value);
            return &held.parsed;
        }

        fn let(self: *Self, key: []const u8, held: *Held) void {
            held.arena_state.deinit();
            self.allocator.destroy(held);
            self.allocator.free(key);
        }

        fn forget(self: *Self, files: *Files) void {
            var all = files.iterator();
            while (all.next()) |entry| self.let(entry.key_ptr.*, entry.value_ptr.*);
            files.clearRetainingCapacity();
        }

        fn forgetFailed(self: *Self) void {
            var failures = self.failed.keyIterator();
            while (failures.next()) |key| self.allocator.free(key.*);
            self.failed.clearRetainingCapacity();
        }
    };
}

test {
    _ = @import("story_cache_tests.zig");
}
