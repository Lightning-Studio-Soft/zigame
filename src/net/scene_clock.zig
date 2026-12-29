//! **The host's scene clock on a client** (docs/NETWORKING.md → "A client"): a tide,
//! the waves, the clouds and all that a shader moves by itself are functions of that
//! clock (`Session.sceneClock`), and a client's own begins when it comes. So the host
//! says its clock with some snapshots, and a client's is where the host's was at the
//! moment it draws the others at: a boat lies on the waves the host floated it on.
const std = @import("std");
const quantize = @import("quantize.zig");
const sync = @import("state_sync.zig");

/// The first snapshots of a link and of a scene say it, then one in so many: about
/// four times a second, 16 bytes.
const said_first: u32 = 8;
const said_each: u32 = 8;
/// Further off than this it is put right at once, seconds.
const too_far: f32 = 1;

/// Whether the `nth` snapshot since a client came, or went to another scene, says it.
pub fn isSaid(nth: u32) bool {
    return nth < said_first or nth % said_each == 0;
}

/// Its part of a snapshot's header.
pub fn write(writer: *quantize.BitWriter, seconds: ?f32) void {
    writer.flag(seconds != null);
    if (seconds) |there| writer.bits(@as(u32, @bitCast(there)), 32);
}

/// Null too for a clock that no host has.
pub fn read(reader: *quantize.BitReader) quantize.ReadError!?f32 {
    if (!try reader.flag()) return null;
    const seconds: f32 = @bitCast(@as(u32, @truncate(try reader.bits(32))));
    return if (seconds >= 0 and seconds < 1e9) seconds else null;
}

/// A client's side of it.
pub const Clock = struct {
    /// What the host's was after one of its ticks.
    told: ?struct { tick: u64, seconds: f32 } = null,
    /// The client's is by it already.
    follows: bool = false,

    pub fn hear(self: *Clock, tick: u64, seconds: f32) void {
        if (self.told) |known| if (tick <= known.tick) return;
        self.told = .{ .tick = tick, .seconds = seconds };
    }

    /// How far the client's clock is to be before its own `elapsed` seconds, being
    /// `ahead` of them now, when it draws the others as they were at `render_tick` of
    /// the host's ticks. It is brought there a little at a time, and never goes back.
    pub fn follow(self: *Clock, ahead: f32, elapsed: f32, render_tick: f64) f32 {
        const told = self.told orelse return ahead;
        const since = (render_tick - @as(f64, @floatFromInt(told.tick))) * @as(f64, sync.tick_seconds);
        const wanted: f32 = @floatCast(@max(@as(f64, told.seconds) + since, 0) - @as(f64, elapsed));
        const gap = wanted - ahead;
        if (!self.follows or @abs(gap) > too_far) {
            self.follows = true;
            return wanted;
        }
        return ahead + std.math.clamp(gap * 0.05, -0.25 * sync.tick_seconds, 0.25 * sync.tick_seconds);
    }
};

test {
    _ = @import("scene_clock_tests.zig");
}
