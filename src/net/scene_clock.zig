//! **The host's scene clock on a client** (docs/NETWORKING.md → "A client"): a tide,
//! the waves, the clouds and all that a shader moves by itself are functions of that
//! clock (`Session.sceneClock`), and a client's own begins when it comes. So the host
//! says its clock with some snapshots, and a client's is where the host's was at the
//! moment it draws the others at: a boat lies on the waves the host floated it on.
const std = @import("std");
const quantize = @import("quantize.zig");
const sync = @import("state_sync.zig");

/// The first snapshots of a link, of a scene and after a halt say it, then one in so
/// many: about four times a second, 16 bytes.
const said_first: u32 = 8;
const said_each: u32 = 8;
/// Further off than this it is put right at once, seconds.
const too_far: f32 = 1;

/// The host's side of it, one for each client: which of its snapshots say the clock.
pub const Teller = struct {
    /// Snapshots since the client came, went to another scene, or the clock went on.
    nth: u32 = 0,
    /// The clock when the last one left.
    last: f32 = -1,
    /// It was the same as in the one before.
    stood: bool = false,

    /// Whether the next one says it, being at `seconds`. One that stands is said every
    /// time, or a client goes on by the ticks, which a screen that stops the world does
    /// not stop. And one that goes on again is said a few times at once: whoever hears of
    /// it late stands on, and has to catch up.
    pub fn says(self: *Teller, seconds: f32) bool {
        const stands = seconds == self.last;
        if (self.stood and !stands) self.nth = 0;
        defer {
            self.nth +%= 1;
            self.last = seconds;
            self.stood = stands;
        }
        return stands or self.nth < said_first or self.nth % said_each == 0;
    }
};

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
    /// What the host's was after one of its ticks, and whether it was the same after an
    /// earlier one: then the host's world waits.
    told: ?struct { tick: u64, seconds: f32, stands: bool } = null,
    /// The client's is by it already.
    follows: bool = false,

    pub fn hear(self: *Clock, tick: u64, seconds: f32) void {
        const known = self.told orelse {
            self.told = .{ .tick = tick, .seconds = seconds, .stands = false };
            return;
        };
        if (tick > known.tick) self.told = .{ .tick = tick, .seconds = seconds, .stands = seconds == known.seconds };
    }

    /// How far the client's clock is to be before its own `elapsed` seconds, being
    /// `ahead` of them now, when it draws the others as they were at `render_tick` of
    /// the host's ticks. It is brought there a little at a time, and never goes back:
    /// where the host's stands it waits for that one, which is `ahead` a tick less.
    pub fn follow(self: *Clock, ahead: f32, elapsed: f32, render_tick: f64) f32 {
        const told = self.told orelse return ahead;
        const since = if (told.stands) 0 else (render_tick - @as(f64, @floatFromInt(told.tick))) * @as(f64, sync.tick_seconds);
        const wanted: f32 = @floatCast(@max(@as(f64, told.seconds) + since, 0) - @as(f64, elapsed));
        const gap = wanted - ahead;
        if (!self.follows or @abs(gap) > too_far) {
            self.follows = true;
            return wanted;
        }
        if (told.stands and gap < 0) return ahead + @max(gap, -sync.tick_seconds);
        return ahead + std.math.clamp(gap * 0.05, -0.25 * sync.tick_seconds, 0.25 * sync.tick_seconds);
    }
};

test {
    _ = @import("scene_clock_tests.zig");
}
