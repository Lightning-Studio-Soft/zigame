//! **The rings and the foam on a piece of water** (docs/RENDERING.md → "Wading"):
//! a square of cells on its surface, near the camera, each with how far the
//! water stands over its rest there, how fast it rises and how much foam lies
//! on it. What wades pushes it (`wading.zig`), and it runs on by itself: rings
//! that spread, cross each other and die out.
//!
//! The wave equation, one speed for every length: right for water as shallow as
//! one wades in, where a wave's speed is its depth's. A water deeper than that
//! has the large waves of `components/water.zig` over it anyway.
//!
//! Everything here is in the water's own frame (`plane.zig`): metres along its X
//! and Z from its middle. For the eye only: no digest and no save has it, and
//! nothing that decides a game may read it.
const std = @import("std");

/// Cells along each side.
pub const side: usize = 256;
pub const count = side * side;
/// How fast a ring spreads, metres a second: water about 20 cm deep.
pub const wave_speed: f32 = 1.4;
/// Cells at the edge where a ring is taken out of the water, so none comes back
/// from where the square ends.
pub const quiet_edge: usize = 20;
/// The farthest the water stands from its rest, metres.
pub const most_height: f32 = 0.45;

const lanes = 8;
const Lanes = @Vector(lanes, f32);
/// A step of the grid is stable to 0.86 of a cell; this leaves some of it.
const most_reach: f32 = 0.6;
const most_steps = 4;
/// How quickly rings die, each second, and how much of the finest of them, which
/// only a grid makes, is smoothed away each step.
const damping: f32 = 0.55;
const smoothing: f32 = 0.02;
/// Foam loses this much of itself each second, and spreads a little.
const foam_loss: f32 = 0.65;
const foam_spread: f32 = 0.025;
/// Water that rises or falls faster than this breaks, metres a second.
const breaking: f32 = 1.2;
/// Below these a square is still, and is not stepped until something stirs it.
const still_height: f32 = 0.0004;
const still_speed: f32 = 0.002;
const still_foam: f32 = 0.004;

/// What is left of a ring each step, by how near the edge a cell is.
const held: [side]f32 = held: {
    @setEvalBranchQuota(4000);
    var out: [side]f32 = @splat(1);
    for (&out, 0..) |*share, index| {
        const inside = @min(index, side - 1 - index);
        if (inside >= quiet_edge) continue;
        const near = 1 - @as(f32, @floatFromInt(inside)) / @as(f32, @floatFromInt(quiet_edge));
        share.* = 1 - 0.3 * near * near;
    }
    break :held out;
};

/// One cell as the card reads it.
pub const Texel = extern struct {
    height: f16,
    foam: f16,
    /// How the surface rises along X and along Z, metres a metre.
    slope_x: f16,
    slope_z: f16,
};

pub const Field = struct {
    height: [count]f32,
    speed: [count]f32,
    foam: [count]f32,
    /// Metres along a cell.
    cell: f32,
    /// The cell its first corner lies on, counted from the water's middle.
    corner: [2]i32,
    /// Nothing moves on it and it is not stepped.
    still: bool,
    /// Moves on whenever what it holds changes: what is on the card is old.
    version: u32,

    /// A still square of 16 metres round the water's middle. In place: it is too
    /// large to be handed about.
    pub fn init(self: *Field) void {
        self.cell = 1.0 / 16.0;
        self.corner = @splat(-@as(i32, side / 2));
        self.version = 0;
        self.clear();
    }

    /// Metres along its whole side.
    pub fn width(self: *const Field) f32 {
        return self.cell * @as(f32, @floatFromInt(side));
    }

    /// Where its first corner is, metres from the water's middle.
    pub fn start(self: *const Field) [2]f32 {
        return .{ @as(f32, @floatFromInt(self.corner[0])) * self.cell, @as(f32, @floatFromInt(self.corner[1])) * self.cell };
    }

    /// Where the middle of cell `(column, row)` is.
    pub fn middleOf(self: *const Field, column: usize, row: usize) [2]f32 {
        const from = self.start();
        return .{ from[0] + (@as(f32, @floatFromInt(column)) + 0.5) * self.cell, from[1] + (@as(f32, @floatFromInt(row)) + 0.5) * self.cell };
    }

    /// The cell that `(x, z)` lies in, or null outside of the square.
    pub fn cellAt(self: *const Field, x: f32, z: f32) ?usize {
        const from = self.start();
        const column = @floor((x - from[0]) / self.cell);
        const row = @floor((z - from[1]) / self.cell);
        const edge: f32 = @floatFromInt(side);
        if (!(column >= 0 and column < edge and row >= 0 and row < edge)) return null;
        return @as(usize, @intFromFloat(row)) * side + @as(usize, @intFromFloat(column));
    }

    /// No ring and no foam anywhere.
    pub fn clear(self: *Field) void {
        @memset(&self.height, 0);
        @memset(&self.speed, 0);
        @memset(&self.foam, 0);
        self.still = true;
        self.version +%= 1;
    }

    /// Something was put into it: it runs again.
    pub fn wake(self: *Field) void {
        self.still = false;
        self.version +%= 1;
    }

    /// Lay the square round `(x, z)`, if it is farther than `slack` cells from its
    /// middle: whole cells at a time, so what floats on it stays where it is.
    pub fn follow(self: *Field, x: f32, z: f32, slack: i32) void {
        const middle: i32 = side / 2;
        const wanted = [2]i32{ cellOf(x / self.cell) - middle, cellOf(z / self.cell) - middle };
        const off = [2]i32{ wanted[0] -| self.corner[0], wanted[1] -| self.corner[1] };
        if (@abs(off[0]) <= slack and @abs(off[1]) <= slack) return;
        self.corner = wanted;
        if (self.still) return;
        self.version +%= 1;
        inline for (.{ &self.height, &self.speed, &self.foam }) |of| moveCells(of, off);
    }

    /// Let `dt` seconds pass on it.
    pub fn step(self: *Field, dt: f32) void {
        if (self.still or !(dt > 0) or !std.math.isFinite(dt)) return;
        const wanted = @ceil(wave_speed * dt / (self.cell * most_reach));
        const steps: usize = @intFromFloat(std.math.clamp(wanted, 1, most_steps));
        // One long frame is a slower ring, never a grid that blows up.
        const length = @min(dt / @as(f32, @floatFromInt(steps)), self.cell * most_reach / wave_speed);
        var moved: Moved = .{};
        for (0..steps) |_| moved = self.stepOnce(length);
        const foam = self.stepFoam(dt);
        self.version +%= 1;
        if (moved.height < still_height and moved.speed < still_speed and foam < still_foam) self.clear();
    }

    const Moved = struct { height: f32 = 0, speed: f32 = 0 };

    /// One step of the wave equation. A row's height is changed only when the
    /// row after it has read it, so one pass does for both.
    fn stepOnce(self: *Field, dt: f32) Moved {
        const pull: Lanes = @splat(wave_speed * wave_speed / (self.cell * self.cell) * dt);
        const keep: Lanes = @splat(@exp(-damping * dt));
        const over: Lanes = @splat(dt);
        const smooth: Lanes = @splat(smoothing);
        const breaks: Lanes = @splat(breaking);
        const froth: Lanes = @splat(1.5 * dt);
        const top: Lanes = @splat(most_height);
        var highest: Lanes = @splat(0);
        var fastest: Lanes = @splat(0);
        var bent: [2][side]f32 = @splat(@splat(0));
        for (1..side) |row| {
            const here = &bent[row & 1];
            const before = &bent[(row - 1) & 1];
            if (row < side - 1) {
                var column: usize = lanes;
                while (column < side - lanes) : (column += lanes) {
                    const at = row * side + column;
                    const curve = bendAt(&self.height, at);
                    here[column..][0..lanes].* = curve;
                    const speed: Lanes = self.speed[at..][0..lanes].*;
                    const edge = @as(Lanes, held[column..][0..lanes].*) * @as(Lanes, @splat(held[row]));
                    const faster = (speed + curve * pull) * keep * edge;
                    self.speed[at..][0..lanes].* = faster;
                    fastest = @max(fastest, @abs(faster));
                    const foam: Lanes = self.foam[at..][0..lanes].*;
                    self.foam[at..][0..lanes].* = foam + @max(@abs(faster) - breaks, @as(Lanes, @splat(0))) * froth;
                }
            }
            if (row < 2) continue;
            var column: usize = lanes;
            while (column < side - lanes) : (column += lanes) {
                const at = (row - 1) * side + column;
                const height: Lanes = self.height[at..][0..lanes].*;
                const speed: Lanes = self.speed[at..][0..lanes].*;
                const curve: Lanes = before[column..][0..lanes].*;
                const edge = @as(Lanes, held[column..][0..lanes].*) * @as(Lanes, @splat(held[row - 1]));
                const higher = @min(@max((height + speed * over + curve * smooth) * edge, -top), top);
                self.height[at..][0..lanes].* = higher;
                highest = @max(highest, @abs(higher));
            }
        }
        return .{ .height = @reduce(.Max, highest), .speed = @reduce(.Max, fastest) };
    }

    /// Foam thins out and spreads. The most of it that is left.
    fn stepFoam(self: *Field, dt: f32) f32 {
        const keep: Lanes = @splat(@exp(-foam_loss * dt));
        // Of a real second, whatever its steps: as the rings it lies between.
        const spread: Lanes = @splat(@min(foam_spread * dt * 60, 0.1));
        var most: Lanes = @splat(0);
        var bent: [2][side]f32 = @splat(@splat(0));
        for (1..side) |row| {
            if (row < side - 1) {
                var column: usize = lanes;
                while (column < side - lanes) : (column += lanes) bent[row & 1][column..][0..lanes].* = bendAt(&self.foam, row * side + column);
            }
            if (row < 2) continue;
            var column: usize = lanes;
            while (column < side - lanes) : (column += lanes) {
                const at = (row - 1) * side + column;
                const foam: Lanes = self.foam[at..][0..lanes].*;
                const curve: Lanes = bent[(row - 1) & 1][column..][0..lanes].*;
                const left = @min(@max((foam + curve * spread) * keep, @as(Lanes, @splat(0))), @as(Lanes, @splat(1.5)));
                self.foam[at..][0..lanes].* = left;
                most = @max(most, left);
            }
        }
        return @reduce(.Max, most);
    }

    /// The whole of it for the card, rows of X after each other along Z.
    pub fn write(self: *const Field, out: *[count]Texel) void {
        @memset(out, .{ .height = 0, .foam = 0, .slope_x = 0, .slope_z = 0 });
        if (self.still) return;
        const slope: Lanes = @splat(0.5 / self.cell);
        for (1..side - 1) |row| {
            var column: usize = lanes;
            while (column < side - lanes) : (column += lanes) {
                const at = row * side + column;
                const height = halves(self.height[at..][0..lanes].*);
                const foam = halves(self.foam[at..][0..lanes].*);
                const along_x = halves((at8(&self.height, at + 1) - at8(&self.height, at - 1)) * slope);
                const along_z = halves((at8(&self.height, at + side) - at8(&self.height, at - side)) * slope);
                for (0..lanes) |lane| out[at + lane] = .{
                    .height = @bitCast(height[lane]),
                    .foam = @bitCast(foam[lane]),
                    .slope_x = @bitCast(along_x[lane]),
                    .slope_z = @bitCast(along_z[lane]),
                };
            }
        }
    }
};

fn at8(cells: *const [count]f32, index: usize) Lanes {
    return cells[index..][0..lanes].*;
}

/// How far each cell lies under the mean of those round it, the corners counted
/// too, so a ring is round and not a square.
fn bendAt(cells: *const [count]f32, at: usize) Lanes {
    const cross = at8(cells, at - 1) + at8(cells, at + 1) + at8(cells, at - side) + at8(cells, at + side);
    const corners = at8(cells, at - side - 1) + at8(cells, at - side + 1) + at8(cells, at + side - 1) + at8(cells, at + side + 1);
    return (cross * @as(Lanes, @splat(4)) + corners - at8(cells, at) * @as(Lanes, @splat(20))) * @as(Lanes, @splat(1.0 / 6.0));
}

/// Numbers no larger than a few thousand as half floats' bits, eight at a time: a
/// processor without the instruction for it takes one call a number.
fn halves(numbers: Lanes) [lanes]u16 {
    const Bits = @Vector(lanes, u32);
    const Shift = @Vector(lanes, u5);
    const bits: Bits = @bitCast(numbers * @as(Lanes, @splat(0x1p-112)));
    const size = bits & @as(Bits, @splat(0x7fff_ffff));
    const sign = (bits >> @as(Shift, @splat(16))) & @as(Bits, @splat(0x8000));
    const half = (size + @as(Bits, @splat(0x1000))) >> @as(Shift, @splat(13));
    const whole = @min(half, @as(Bits, @splat(0x7bff))) | sign;
    return @as(@Vector(lanes, u16), @intCast(whole));
}

fn cellOf(place: f32) i32 {
    if (!std.math.isFinite(place)) return 0;
    return @intFromFloat(@floor(std.math.clamp(place, -1.0e9, 1.0e9)));
}

/// Move what the cells hold by `off` cells back, the new ones empty.
fn moveCells(cells: *[count]f32, off: [2]i32) void {
    const edge: i32 = side;
    if (@abs(off[0]) >= edge or @abs(off[1]) >= edge) return @memset(cells, 0);
    // From the end that is read from last, or a row is read after it was written.
    for (0..side) |nth| {
        const row: i32 = @intCast(if (off[1] >= 0) nth else side - 1 - nth);
        const to = cells[@as(usize, @intCast(row)) * side ..][0..side];
        const from_row = row + off[1];
        if (from_row < 0 or from_row >= edge) {
            @memset(to, 0);
            continue;
        }
        const from = cells[@as(usize, @intCast(from_row)) * side ..][0..side];
        const shifted: usize = @abs(off[0]);
        if (off[0] >= 0) {
            @memmove(to[0 .. side - shifted], from[shifted..]);
            @memset(to[side - shifted ..], 0);
        } else {
            @memmove(to[shifted..], from[0 .. side - shifted]);
            @memset(to[0..shifted], 0);
        }
    }
}

test {
    _ = @import("ripples_tests.zig");
}
