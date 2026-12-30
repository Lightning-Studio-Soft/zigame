//! **Water in the air** (docs/RENDERING.md → "Wading"): what a foot throws up, the
//! spray of something that falls in, the drops that run off a leg. Each flies, falls
//! back, and leaves a ring where it lands. In the water's own frame, as the ripples
//! are, and like them for the eye only.
const std = @import("std");
const ripples = @import("ripples.zig");
const wading = @import("wading.zig");

const Field = ripples.Field;

/// The most in the air over one water.
pub const most = 1536;
const gravity: f32 = 9.81;
/// How many a square metre of water throws a second, for each metre a second it
/// is pushed harder than it holds together.
const density: f32 = 2600;
/// The most that one body throws in one step.
const most_a_step: f32 = 110;
/// One in this many is a puff of spray: larger, thin, slower to fall.
const puffs: f32 = 0.09;

pub const Drop = struct {
    at: [3]f32,
    speed: [3]f32,
    /// Metres across.
    size: f32,
    /// 1 as it leaves the water, 0 when it is gone.
    left: f32 = 1,
    /// How much of `left` goes a second.
    fades: f32 = 0,
    puff: bool = false,

    /// How much it covers of what lies behind it.
    pub fn opacity(self: *const Drop) f32 {
        const shown = std.math.clamp(self.left, 0, 1);
        return if (self.puff) 0.2 * shown * shown else 0.85 * @min(shown * 3, 1);
    }

    /// Metres across now: spray opens as it goes.
    pub fn width(self: *const Drop) f32 {
        return if (self.puff) self.size * (1 + (1 - self.left) * 1.6) else self.size;
    }
};

pub const Drops = struct {
    list: [most]Drop,
    count: usize,
    /// Its own chance: no other's is moved by what is only seen.
    chance: u32,
    /// What a step had left of a whole drop.
    rest: f32,

    pub const empty: Drops = .{ .list = undefined, .count = 0, .chance = 0x9e37_79b9, .rest = 0 };

    pub fn shown(self: *const Drops) []const Drop {
        return self.list[0..self.count];
    }

    fn put(self: *Drops, drop: Drop) void {
        if (self.count == most) return;
        self.list[self.count] = drop;
        self.count += 1;
    }

    /// 0 to 1, the next by chance.
    fn next(self: *Drops) f32 {
        self.chance ^= self.chance << 13;
        self.chance ^= self.chance >> 17;
        self.chance ^= self.chance << 5;
        return @as(f32, @floatFromInt(self.chance >> 8)) * 0x1p-24;
    }

    /// What `stirred` threw, `dt` seconds long, by a body that goes at `along`
    /// metres a second. `strength` is `Water.ripples`.
    pub fn throw(self: *Drops, stirred: *const wading.Stirred, along: [2]f32, strength: f32, dt: f32) void {
        const from = stirred.list();
        if (from.len == 0) return;
        self.rest += @min(stirred.splash * density * strength * dt, most_a_step);
        while (self.rest >= 1) : (self.rest -= 1) {
            const pick: usize = @intFromFloat(@min(self.next() * @as(f32, @floatFromInt(from.len)), @as(f32, @floatFromInt(from.len - 1))));
            const cell = &from[pick];
            const push = @min(@sqrt(cell.push), 5.5);
            const up = push * (0.25 + 0.75 * self.next());
            const out = push * (0.1 + 0.5 * self.next());
            const turn = (self.next() - 0.5) * 1.6;
            const way = [2]f32{ cell.out[0] * @cos(turn) - cell.out[1] * @sin(turn), cell.out[0] * @sin(turn) + cell.out[1] * @cos(turn) };
            const puff = self.next() < puffs;
            const fine = self.next();
            self.put(.{
                .at = .{ cell.at[0] + (self.next() - 0.5) * 0.06, 0.01, cell.at[1] + (self.next() - 0.5) * 0.06 },
                .speed = .{ way[0] * out + along[0] * 0.35, if (puff) up * 0.6 else up, way[1] * out + along[1] * 0.35 },
                // Most are fine, a few are large.
                .size = if (puff) 0.06 + 0.035 * push * fine else 0.007 + 0.02 * fine * fine * fine + 0.0015 * push,
                .fades = if (puff) 1.6 else 0.25,
                .puff = puff,
            });
        }
    }

    /// Drops that run off something wet: at its lowest place, `wet` of 0 to 1.
    pub fn drip(self: *Drops, at: [3]f32, radius: f32, along: [3]f32, wet: f32, strength: f32, dt: f32) void {
        if (!(self.next() < wet * strength * dt * 22)) return;
        const angle = self.next() * std.math.tau;
        const off = radius * 0.7 * self.next();
        self.put(.{
            .at = .{ at[0] + @cos(angle) * off, at[1], at[2] + @sin(angle) * off },
            .speed = .{ along[0] * 0.5, @min(along[1], 0) * 0.5, along[2] * 0.5 },
            .size = 0.007 + 0.007 * self.next(),
            .fades = 0.4,
        });
    }

    /// Let `dt` seconds pass. One that comes down on the water leaves its ring in
    /// `field`.
    pub fn step(self: *Drops, field: *Field, half: [2]f32, dt: f32) void {
        var index: usize = 0;
        while (index < self.count) {
            const drop = &self.list[index];
            drop.speed[1] -= gravity * dt * @as(f32, if (drop.puff) 0.45 else 1);
            // Spray is stopped by the air, a drop hardly is.
            const slowed = @exp(-dt * @as(f32, if (drop.puff) 2.4 else 0.25));
            for (&drop.at, &drop.speed) |*lane, *speed| {
                speed.* *= slowed;
                lane.* += speed.* * dt;
            }
            drop.left -= drop.fades * dt;
            const landed = drop.at[1] <= 0 and drop.speed[1] < 0;
            if (landed and !drop.puff and @abs(drop.at[0]) < half[0] and @abs(drop.at[2]) < half[1]) land(field, drop);
            if (landed or drop.left <= 0) {
                self.count -= 1;
                self.list[index] = self.list[self.count];
            } else index += 1;
        }
    }

    fn land(field: *Field, drop: *const Drop) void {
        const cell = field.cellAt(drop.at[0], drop.at[2]) orelse return;
        // Not where a ring would have no cell beside it.
        const column = cell % ripples.side;
        const row = cell / ripples.side;
        if (@min(column, row) < ripples.quiet_edge or @max(column, row) >= ripples.side - ripples.quiet_edge) return;
        const hard = @min(drop.size * @sqrt(@abs(drop.speed[1])) * 0.9, 0.06);
        const dent = hard * @min(0.0625 / field.cell, 1);
        field.height[cell] = std.math.clamp(field.height[cell] - dent, -ripples.most_height, ripples.most_height);
        field.foam[cell] = @min(field.foam[cell] + dent * 4, 1.2);
        field.wake();
    }
};

test {
    _ = @import("drops_tests.zig");
}
