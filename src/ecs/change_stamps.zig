//! **When each entity was last written**, a stamp per id: what a counter
//! stood at then (`World.write_revision` for a component's row and for the
//! entity itself, `scene/world_matrices.zig`'s `revision` for who moved). A
//! reader remembers the counter at its last look and asks for what is stamped
//! after it, so any number of readers share one record, each at its own pace,
//! and nobody has to clear it.
//!
//! The stamps sit in pages of 1,024 ids, a page made the first time one of
//! its ids is noted. A page knows its latest stamp, so a look steps over a
//! page nobody wrote to: with one of 100,000 entities written it reads a
//! hundred numbers and one page.
const std = @import("std");

/// An entity id, as `World` hands them out.
pub const Entity = u32;

/// A page holds the stamps of `1 << page_bits` ids.
pub const page_bits = 10;
/// Ids per page.
pub const page_len = 1 << page_bits;

/// The stamps of `page_len` ids in a row. `extern` so that a page which
/// begins with one (`sparse_index.zig`'s) can be read as one.
pub const StampPage = extern struct {
    /// The latest of `stamps`.
    newest: u64 = 0,
    /// 0 for an id never noted.
    stamps: [page_len]u64 = @splat(0),

    /// Note `entity`, one of this page's, at `stamp`: two stores.
    pub inline fn note(self: *StampPage, entity: Entity, stamp: u64) void {
        self.stamps[entity & (page_len - 1)] = stamp;
        self.newest = stamp;
    }
};

/// **What was noted after a stamp.** A union, so a reader cannot forget the
/// case where there is no list.
pub const Changes = union(enum) {
    /// Nothing.
    none,
    /// Anything may have changed, what is no longer there included: the
    /// reader starts over from everything there is.
    all,
    /// These entities.
    some: Iterator,

    /// Whether `entity` is, or may be, among them.
    pub fn has(self: Changes, entity: Entity) bool {
        const some = switch (self) {
            .none => return false,
            .all => return true,
            .some => |some| some,
        };
        if (entity >> page_bits >= some.pages.len) return false;
        const page = some.pages[entity >> page_bits] orelse return false;
        return page.stamps[entity & (page_len - 1)] > some.since;
    }

    /// The entities noted after `since`, each once, in ascending order. Valid
    /// until the next note.
    pub const Iterator = struct {
        pages: []const ?*const StampPage,
        since: u64,
        next_index: usize = 0,

        /// The next one, or null past the last.
        pub fn next(self: *Iterator) ?Entity {
            var index = self.next_index;
            while (index >> page_bits < self.pages.len) {
                const page_index = index >> page_bits;
                const end = (page_index + 1) << page_bits;
                const page = self.pages[page_index] orelse {
                    index = end;
                    continue;
                };
                if (page.newest <= self.since) {
                    index = end;
                    continue;
                }
                while (index < end) : (index += 1) {
                    if (page.stamps[index & (page_len - 1)] > self.since) {
                        self.next_index = index + 1;
                        return @intCast(index);
                    }
                }
            }
            self.next_index = index;
            return null;
        }
    };
};

/// Stamps of its own, for what has no store to keep them in.
pub const ChangeStamps = struct {
    /// Page `i` holds ids `i * page_len ..`; null until one of them is noted.
    pages: std.ArrayList(?*StampPage) = .empty,
    /// Pages made.
    page_count: usize = 0,
    /// The latest stamp of all.
    newest: u64 = 0,
    /// The last time every id was noted at once (`noteAll`).
    all: u64 = 0,

    /// Free the pages.
    pub fn deinit(self: *ChangeStamps, allocator: std.mem.Allocator) void {
        for (self.pages.items) |page| if (page) |made| allocator.destroy(made);
        self.pages.deinit(allocator);
        self.* = .{};
    }

    /// Note `entity` at `stamp`, which no earlier note's is above. Never
    /// fails: with no memory for its page every id is noted, which costs the
    /// readers a full look and hides nothing from them.
    pub fn note(self: *ChangeStamps, allocator: std.mem.Allocator, entity: Entity, stamp: u64) void {
        const page = self.pageFor(allocator, entity) catch return self.noteAll(stamp);
        page.note(entity, stamp);
        self.newest = stamp;
    }

    /// Note every id at `stamp`, the ones there will be included.
    pub fn noteAll(self: *ChangeStamps, stamp: u64) void {
        self.all = stamp;
        self.newest = stamp;
    }

    fn pageFor(self: *ChangeStamps, allocator: std.mem.Allocator, entity: Entity) std.mem.Allocator.Error!*StampPage {
        const page_index: usize = entity >> page_bits;
        if (page_index < self.pages.items.len) {
            if (self.pages.items[page_index]) |page| return page;
        } else {
            try self.pages.appendNTimes(allocator, null, page_index + 1 - self.pages.items.len);
        }
        const page = try allocator.create(StampPage);
        @memset(std.mem.asBytes(page), 0);
        self.pages.items[page_index] = page;
        self.page_count += 1;
        return page;
    }

    /// What was noted after `stamp`.
    pub fn since(self: *const ChangeStamps, stamp: u64) Changes {
        if (self.newest <= stamp) return .none;
        if (self.all > stamp) return .all;
        return .{ .some = .{ .pages = @ptrCast(self.pages.items), .since = stamp } };
    }

    /// `entity`'s stamp: the last time it was noted, by itself or with all.
    pub fn stampOf(self: *const ChangeStamps, entity: Entity) u64 {
        const page_index: usize = entity >> page_bits;
        if (page_index >= self.pages.items.len) return self.all;
        const page = self.pages.items[page_index] orelse return self.all;
        return @max(self.all, page.stamps[entity & (page_len - 1)]);
    }

    /// Bytes held: the page list by capacity, and the pages.
    pub fn storageBytes(self: *const ChangeStamps) usize {
        return self.pages.capacity * @sizeOf(?*StampPage) + self.page_count * @sizeOf(StampPage);
    }
};

test {
    _ = @import("change_stamps_tests.zig");
}
