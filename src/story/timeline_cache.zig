//! **Time lines, by path** (docs/STORY.md → "Time lines"): the ones the
//! session's `Timeline`s name, read and laid out on first use and kept until a
//! time line file changes. One that will not read is warned about once, with
//! the reason, and left alone until then; one that did read before goes on as
//! it was, so a file that is saved in two halves, or with a slip in it, ends no
//! film.
const std = @import("std");
const asset_path = @import("../assets/asset_path.zig");
const blocking_io = @import("../util/blocking_io.zig");
const file_mod = @import("timeline_file.zig");
const plan_mod = @import("timeline_plan.zig");
const log = @import("../util/log.zig").scoped(.story);

const Allocator = std.mem.Allocator;
pub const Plan = plan_mod.Plan;
const Diag = file_mod.Diag;

pub const Cache = struct {
    allocator: Allocator,
    /// The project's folder; every path is under it.
    root: []const u8 = "",
    /// Files as read, each on an arena of its own.
    files: std.StringHashMapUnmanaged(*Held) = .empty,
    plans: Plans = .empty,
    /// What they were before the last change.
    old: Plans = .empty,
    /// Paths that failed, so a bad file warns once and not sixty times a second.
    failed: std.StringHashMapUnmanaged(void) = .empty,
    /// The files of the plan that is being laid out.
    making: std.ArrayList(*Held) = .empty,
    /// Bumped whenever a plan goes: what a holder of a `*const Plan` compares.
    generation: u32 = 0,

    const Plans = std.StringHashMapUnmanaged(Kept);

    const Held = struct {
        arena_state: std.heap.ArenaAllocator,
        file: file_mod.File,
        digest: u64,
        /// The plans whose rows are its own, and `files`.
        users: u32 = 1,
    };

    const Kept = struct {
        plan: *Plan,
        files: []*Held,
        /// Of every text it is made of.
        digest: u64,
    };

    pub fn init(allocator: Allocator, root: []const u8) Cache {
        return .{ .allocator = allocator, .root = root };
    }

    pub fn deinit(self: *Cache) void {
        self.forget(&self.plans);
        self.forget(&self.old);
        self.forgetRead();
        self.plans.deinit(self.allocator);
        self.old.deinit(self.allocator);
        self.files.deinit(self.allocator);
        self.failed.deinit(self.allocator);
        self.making.deinit(self.allocator);
    }

    /// The file at `path` changed. A time line holds others, so one change may
    /// reach any of them: each is laid out again when it is asked for.
    pub fn invalidate(self: *Cache, path: []const u8) void {
        if (!std.mem.endsWith(u8, path, file_mod.extension)) return;
        var plans = self.plans.iterator();
        while (plans.next()) |entry| {
            if (self.old.fetchRemove(entry.key_ptr.*)) |older| self.let(older.key, older.value);
            self.old.put(self.allocator, entry.key_ptr.*, entry.value_ptr.*) catch self.let(entry.key_ptr.*, entry.value_ptr.*);
        }
        self.plans.clearRetainingCapacity();
        self.forgetRead();
    }

    /// Another run begins: what will not read now is not there.
    pub fn forgetOld(self: *Cache) void {
        self.forget(&self.old);
    }

    /// The time line at `path`, laid out; when it will not read (warned about
    /// once), as it was when it last did, or null.
    pub fn get(self: *Cache, path: []const u8) ?*const Plan {
        if (path.len == 0) return null;
        if (self.plans.get(path)) |kept| return kept.plan;
        if (!self.failed.contains(path)) {
            var diag: Diag = .{};
            if (self.load(path, &diag)) |plan| return plan else |_| {}
            log.warn("{s}: {s}{s}", .{ path, diag.message(), if (self.old.contains(path)) goes_on else "" });
            if (self.allocator.dupe(u8, path)) |key| {
                self.failed.put(self.allocator, key, {}) catch self.allocator.free(key);
            } else |_| {}
        }
        return if (self.old.get(path)) |kept| kept.plan else null;
    }

    /// The time line at `path` as it was last read, without reading it now.
    pub fn peek(self: *const Cache, path: []const u8) ?*const Plan {
        const kept = self.plans.get(path) orelse self.old.get(path) orelse return null;
        return kept.plan;
    }

    /// What tells what `peek` answers from another reading of the same time line.
    pub fn digestOf(self: *const Cache, path: []const u8) u64 {
        const kept = self.plans.get(path) orelse self.old.get(path) orelse return 0;
        return kept.digest;
    }

    /// The time line at `path` as its file is now, or the reason when that will
    /// not read.
    pub fn load(self: *Cache, path: []const u8, diag: *Diag) file_mod.ParseError!*const Plan {
        if (self.plans.get(path)) |kept| return kept.plan;
        self.making.clearRetainingCapacity();
        const file = try self.loadFile(path, diag);
        const plan = try plan_mod.build(self.allocator, self.loader(), path, file, diag);
        errdefer plan.deinit();
        const files = try self.allocator.dupe(*Held, self.making.items);
        errdefer self.allocator.free(files);
        const key = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(key);
        var kept: Kept = .{ .plan = plan, .files = files, .digest = 0 };
        for (files) |held| kept.digest = std.hash.Wyhash.hash(kept.digest, std.mem.asBytes(&held.digest));
        try self.plans.put(self.allocator, key, kept);
        for (files) |held| held.users += 1;
        if (self.old.fetchRemove(path)) |older| self.let(older.key, older.value);
        return plan;
    }

    /// Put a time line under `path` as if it were read from there: tests. One
    /// that is there already has changed.
    pub fn put(self: *Cache, path: []const u8, text: []const u8, diag: *Diag) file_mod.ParseError!void {
        if (self.files.contains(path)) self.invalidate(path);
        _ = try self.keep(path, text, diag);
    }

    fn loader(self: *Cache) plan_mod.Loader {
        return .{ .ctx = self, .load = struct {
            fn load(ctx: *anyopaque, path: []const u8, diag: *Diag) file_mod.ParseError!*const file_mod.File {
                const cache: *Cache = @ptrCast(@alignCast(ctx));
                return cache.loadFile(path, diag);
            }
        }.load };
    }

    fn loadFile(self: *Cache, path: []const u8, diag: *Diag) file_mod.ParseError!*const file_mod.File {
        const held = self.files.get(path) orelse read: {
            const text = readUnder(self.allocator, self.root, path, file_mod.max_bytes, diag) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InvalidField,
            };
            defer self.allocator.free(text);
            break :read try self.keep(path, text, diag);
        };
        if (std.mem.findScalar(*Held, self.making.items, held) == null) try self.making.append(self.allocator, held);
        return &held.file;
    }

    fn keep(self: *Cache, path: []const u8, text: []const u8, diag: *Diag) file_mod.ParseError!*Held {
        const held = try self.allocator.create(Held);
        errdefer self.allocator.destroy(held);
        held.* = .{ .arena_state = .init(self.allocator), .file = undefined, .digest = std.hash.Wyhash.hash(0, text) };
        errdefer held.arena_state.deinit();
        held.file = try file_mod.parse(held.arena_state.allocator(), text, diag);
        const key = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(key);
        try self.files.put(self.allocator, key, held);
        return held;
    }

    /// A plan nobody asks for any more goes, and its files with it.
    fn let(self: *Cache, key: []const u8, kept: Kept) void {
        kept.plan.deinit();
        for (kept.files) |held| self.release(held);
        self.allocator.free(kept.files);
        self.allocator.free(key);
        self.generation +%= 1;
    }

    fn release(self: *Cache, held: *Held) void {
        held.users -= 1;
        if (held.users > 0) return;
        held.arena_state.deinit();
        self.allocator.destroy(held);
    }

    fn forget(self: *Cache, plans: *Plans) void {
        var all = plans.iterator();
        while (all.next()) |entry| self.let(entry.key_ptr.*, entry.value_ptr.*);
        plans.clearRetainingCapacity();
    }

    /// The files as they were read, and those that would not.
    fn forgetRead(self: *Cache) void {
        var files = self.files.iterator();
        while (files.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.release(entry.value_ptr.*);
        }
        self.files.clearRetainingCapacity();
        var failures = self.failed.keyIterator();
        while (failures.next()) |key| self.allocator.free(key.*);
        self.failed.clearRetainingCapacity();
    }
};

/// What a warning ends with when the file read before.
pub const goes_on = "; what plays it goes on as it was before";

/// A story file's bytes, from under the project's folder and nowhere else.
/// The caller frees them.
pub fn readUnder(allocator: Allocator, root: []const u8, path: []const u8, max_bytes: usize, diag: *Diag) error{ OutOfMemory, Unreadable }![]u8 {
    if (root.len == 0) {
        diag.set("there is no project folder to read it from", .{});
        return error.Unreadable;
    }
    const absolute = (try asset_path.joinUnder(allocator, root, path)) orelse {
        diag.set("the path is empty or leaves the project's folder", .{});
        return error.Unreadable;
    };
    defer allocator.free(absolute);
    return std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), absolute, allocator, .limited(max_bytes + 1)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => {
            diag.set("there is no such file", .{});
            return error.Unreadable;
        },
        error.StreamTooLong => {
            diag.set("the file is larger than the {d} bytes that are read", .{max_bytes});
            return error.Unreadable;
        },
        else => {
            diag.set("it can't be read ({s})", .{@errorName(err)});
            return error.Unreadable;
        },
    };
}

test {
    _ = @import("timeline_cache_tests.zig");
}
