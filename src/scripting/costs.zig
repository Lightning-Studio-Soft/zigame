//! **What each script file costs**, all the entities that run it together
//! (docs/SCRIPTING.md → "What a script costs"): the frame report's answer to
//! "which script". The runtime times every call into a script already
//! (`Instance.frame_ns`); this adds a frame's calls up by file, once a frame.
const std = @import("std");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const steady = @import("../harness/steady.zig");

const Allocator = std.mem.Allocator;

/// Script files told apart, a few hundred bytes each; a project with more has
/// the rest in no row, and the report says how much that is.
pub const max_files = 4096;

/// The last second's frames, one after the other and round again, in
/// nanoseconds. A frame may take many seconds, and its script is told all the
/// same: 32 bits end at four.
const Ring = [steady.frames]u64;

pub const File = struct {
    /// Project-relative, owned.
    path: []const u8,
    last_ns: Ring = @splat(0),
    /// The last frame: what the file took, how many entities ran it, and the
    /// one that took longest.
    frame_ns: u64 = 0,
    entities: u32 = 0,
    dearest: ?Entity = null,
    dearest_ns: u64 = 0,
};

pub const Costs = struct {
    files: std.ArrayList(File) = .empty,
    /// Where each is in `files`, by its path there.
    places: std.StringHashMapUnmanaged(u32) = .empty,
    /// Frames counted since the last `reset`.
    frames: u64 = 0,
    /// What all of them took in each frame.
    last_ns: Ring = @splat(0),

    pub fn deinit(self: *Costs, allocator: Allocator) void {
        self.places.deinit(allocator);
        for (self.files.items) |*file| allocator.free(file.path);
        self.files.deinit(allocator);
        self.* = .{};
    }

    /// Start counting again. The files stay: what runs keeps its place.
    pub fn reset(self: *Costs) void {
        self.frames = 0;
        self.last_ns = @splat(0);
        for (self.files.items) |*file| file.* = .{ .path = file.path };
    }

    /// The place of a file in `files`, made for a new one. Null without
    /// memory or room: that file is then in no row, and nothing else changes.
    pub fn placeOf(self: *Costs, allocator: Allocator, path: []const u8) ?u32 {
        if (self.find(path)) |place| return place;
        if (self.files.items.len == max_files) return null;
        const place: u32 = @intCast(self.files.items.len);
        self.places.ensureUnusedCapacity(allocator, 1) catch return null;
        self.files.ensureUnusedCapacity(allocator, 1) catch return null;
        const copy = allocator.dupe(u8, path) catch return null;
        self.files.appendAssumeCapacity(.{ .path = copy });
        self.places.putAssumeCapacityNoClobber(copy, place);
        return place;
    }

    pub fn find(self: *const Costs, path: []const u8) ?u32 {
        return self.places.get(path);
    }

    pub fn beginFrame(self: *Costs) void {
        for (self.files.items) |*file| {
            file.frame_ns = 0;
            file.entities = 0;
            file.dearest = null;
            file.dearest_ns = 0;
        }
    }

    /// One entity's calls this frame.
    pub fn add(self: *Costs, place: u32, entity: Entity, ns: u64) void {
        const file = &self.files.items[place];
        file.frame_ns += ns;
        file.entities += 1;
        if (file.dearest == null or ns > file.dearest_ns) {
            file.dearest = entity;
            file.dearest_ns = ns;
        }
    }

    pub fn endFrame(self: *Costs) void {
        const place: usize = @intCast(self.frames % steady.frames);
        self.frames += 1;
        var all_ns: u64 = 0;
        for (self.files.items) |*file| {
            file.last_ns[place] = file.frame_ns;
            all_ns += file.frame_ns;
        }
        self.last_ns[place] = all_ns;
    }

    /// The frames of the last second, but for those that stood out.
    pub fn recent(self: *const Costs) Recent {
        const held: usize = @intCast(@min(self.frames, steady.frames));
        var costs: [steady.frames]u64 = undefined;
        var counts: [steady.frames]bool = undefined;
        for (costs[0..held], 0..) |*cost, index| cost.* = self.last_ns[self.placeAt(held, index)];
        steady.mark(costs[0..held], self.frames <= steady.frames, counts[0..held]);
        var found = Recent{};
        for (counts[0..held], 0..) |count, index| if (count) found.places.set(self.placeAt(held, index));
        return found;
    }

    /// Where frame `index` of the last `held` is, the oldest first.
    fn placeAt(self: *const Costs, held: usize, index: usize) usize {
        return @intCast((self.frames - held + index) % steady.frames);
    }
};

/// Which of the last second's frames count.
pub const Recent = struct {
    places: std.StaticBitSet(steady.frames) = .empty,

    /// What `file` takes a frame, in milliseconds. 0 for none.
    pub fn ms(self: *const Recent, file: *const File) f64 {
        var sum: f64 = 0;
        var places = self.places.iterator(.{});
        while (places.next()) |place| sum += @floatFromInt(file.last_ns[place]);
        return sum / @as(f64, @floatFromInt(@max(self.places.count(), 1))) / std.time.ns_per_ms;
    }
};
