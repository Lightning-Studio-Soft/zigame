//! **What a mesh's painted glows come to, kept** (docs/RENDERING.md → "What glows"). To
//! count what glows of a mesh by the picture it wears takes thousands of looks at it
//! (`glow_share.painted`), and a thing that turns asks in every frame, the thirty characters
//! that wear one mesh thirty times. So each answer is kept with what was asked, rounded: a
//! turned matrix makes a thing larger or smaller by its last bits.
//!
//! What was asked lately stays, however many things of other sizes and with other pictures
//! share the mesh.
//!
//! Core tier: no GPU.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// One answer in this many steps for each doubling of a thing: a step is 1.1 %.
const steps_a_doubling = 64;
/// How finely a picture's place on the mesh counts: more than a small picture has texels
/// (`assets/small_picture.zig`) would be the same answer again.
const steps_along = 64;
/// So many answers are kept at least, and twice as many at most.
pub const kept_least = 1024;

/// Which picture a mesh wears, laid out how, and how large it stands in the world.
pub const Look = struct {
    /// The picture's, never another one's.
    number: u64,
    uv_scale: [2]f32 = .{ 1, 1 },
    uv_offset: [2]f32 = .{ 0, 0 },
    /// Along each of the mesh's own axes.
    scale: [3]f32 = .{ 1, 1, 1 },

    /// The same as good as: what an answer is worked out for, whoever asks first.
    pub fn rounded(self: Look) Look {
        const key: Key = .of(self);
        var look = self;
        for (&look.uv_offset, key.uv_offset) |*offset, step| offset.* = @as(f32, @floatFromInt(step)) / steps_along;
        for (&look.scale, key.scale) |*larger, step| larger.* = @exp2(@as(f32, @floatFromInt(step)) / steps_a_doubling);
        return look;
    }
};

const Key = struct {
    number: u64,
    uv_scale: [2]u32,
    uv_offset: [2]u8,
    scale: [3]i16,

    fn of(look: Look) Key {
        var key: Key = .{ .number = look.number, .uv_scale = @bitCast(look.uv_scale), .uv_offset = undefined, .scale = undefined };
        for (&key.uv_offset, look.uv_offset) |*step, offset| {
            // A picture goes on where it ends.
            const inside = offset - @floor(offset);
            step.* = if (inside >= 0) @intFromFloat(@mod(@round(@min(inside, 1) * steps_along), steps_along)) else 0;
        }
        for (&key.scale, look.scale) |*step, larger| {
            const doublings = @log2(@max(@abs(larger), std.math.floatMin(f32)));
            step.* = @intFromFloat(@round(@min(doublings, 128) * steps_a_doubling));
        }
        return key;
    }
};

pub const PaintedGlows = struct {
    /// Square metres, by what was asked: what was asked since `old` was filled, and that.
    young: std.AutoHashMapUnmanaged(Key, f32) = .empty,
    old: std.AutoHashMapUnmanaged(Key, f32) = .empty,

    pub fn deinit(self: *PaintedGlows, allocator: Allocator) void {
        self.young.deinit(allocator);
        self.old.deinit(allocator);
        self.* = undefined;
    }

    /// The answer that was kept for `look`.
    pub fn get(self: *PaintedGlows, allocator: Allocator, look: Look) ?f32 {
        const key: Key = .of(look);
        if (self.young.get(key)) |metres| return metres;
        const metres = self.old.get(key) orelse return null;
        self.keep(allocator, key, metres);
        return metres;
    }

    /// Keep an answer. Without the memory for it, it is worked out again.
    pub fn put(self: *PaintedGlows, allocator: Allocator, look: Look, metres: f32) void {
        self.keep(allocator, .of(look), metres);
    }

    fn keep(self: *PaintedGlows, allocator: Allocator, key: Key, metres: f32) void {
        if (self.young.count() >= kept_least) {
            std.mem.swap(std.AutoHashMapUnmanaged(Key, f32), &self.young, &self.old);
            self.young.clearRetainingCapacity();
        }
        self.young.put(allocator, key, metres) catch {};
    }
};

test {
    _ = @import("painted_glows_tests.zig");
}
