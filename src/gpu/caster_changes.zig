//! **Which shadow casters changed, and where** (docs/RENDERING.md → "Kept
//! draws"): what a shadow map that is kept from frame to frame asks before it
//! is used again. It holds on to a mark (`Log.count` when it was drawn), and
//! `since` answers with the world boxes in which a caster was or is: one that
//! moved has both, one that came or went has the one.
//!
//! The last `Log.most` are remembered. Asked about more than that, or about
//! what was before everything was made again, the answer is "all of them".
const std = @import("std");
const culling = @import("culling.zig");

const Allocator = std.mem.Allocator;

/// What became of the casters since a mark.
pub const Changes = struct {
    /// Nothing is known: each may be another, or stand somewhere else.
    all: bool = false,
    /// Where one was, and where one is, in the world: two parts of one list,
    /// good until the next frame is collected. A box without an end is a
    /// caster that may be anywhere.
    boxes: [2][]const culling.Box = .{ &.{}, &.{} },

    pub fn none(self: *const Changes) bool {
        return !self.all and self.count() == 0;
    }

    pub fn count(self: *const Changes) usize {
        return self.boxes[0].len + self.boxes[1].len;
    }
};

pub const Log = struct {
    /// Number `n` is at `n % most`; empty until the first is written down.
    boxes: []culling.Box = &.{},
    /// How many were ever written down: the mark of now.
    count: u64 = 0,
    /// Nothing is known of what was before this one.
    lost: u64 = 0,

    pub const most = 4096;

    pub fn deinit(self: *Log, allocator: Allocator) void {
        allocator.free(self.boxes);
        self.* = undefined;
    }

    /// A caster was, or is, in `box`.
    pub fn note(self: *Log, allocator: Allocator, box: culling.Box) void {
        if (self.boxes.len == 0) self.boxes = allocator.alloc(culling.Box, most) catch return self.lose();
        self.boxes[@intCast(self.count % most)] = box;
        self.count += 1;
    }

    /// Every caster may have changed.
    pub fn lose(self: *Log) void {
        self.count += 1;
        self.lost = self.count;
    }

    pub fn since(self: *const Log, mark: u64) Changes {
        if (mark >= self.count) return .{};
        if (mark < @max(self.lost, self.count -| most)) return .{ .all = true };
        const number: usize = @intCast(self.count - mark);
        const first: usize = @intCast(mark % most);
        const straight = @min(number, most - first);
        return .{ .boxes = .{ self.boxes[first..][0..straight], self.boxes[0 .. number - straight] } };
    }
};

test {
    _ = @import("caster_changes_tests.zig");
}
