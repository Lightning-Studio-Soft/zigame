//! **A cloud lit from six sides** (docs/EFFECTS.md -> "Lit smoke"): a volume
//! of smoke turned into two flat pictures that say, for every pixel, how much
//! of the light from its right, its left, above, below, the front and the back
//! comes out towards who looks. A sprite with those shades like the volume it
//! was made from under any light, for the price of two looks into a texture.
//!
//! First picture: right, above, behind, how solid. Second: left, below, front,
//! how hot. The six are shares of a white surface's answer to the same light;
//! those of a pixel add up to about one and a half, which is what a white
//! cloud gives back when it is lit evenly from all round.
const std = @import("std");
const random = @import("random.zig");
const Painted = @import("sprite_paint.zig").Painted;

const Allocator = std.mem.Allocator;

/// Smoke in a box: x to the right, y up, z towards who looks.
pub const Volume = struct {
    width: usize,
    height: usize,
    depth: usize,
    /// How thick the smoke is in each cell, 0 and up.
    density: []const f32,
    /// How hot, 0..1; empty when nothing burns.
    heat: []const f32 = &.{},

    pub fn cells(self: *const Volume) usize {
        return self.width * self.height * self.depth;
    }

    pub fn at(self: *const Volume, x: usize, y: usize, z: usize) usize {
        return (z * self.height + y) * self.width + x;
    }
};

pub const Settings = struct {
    /// How much light is stopped on a way as long as the box is wide, where
    /// the density is 1.
    thick: f32 = 14,
    /// How bright a cell's fire is, over the same way.
    bright: f32 = 10,
    /// How much darker it is where little light gets in from anywhere: 0 is a
    /// cloud of pure white, 1 of soot.
    hollow: f32 = 0.2,
};

/// Where in the two pictures a volume is drawn: `across` pixels a side.
pub const Place = struct { left: usize, top: usize, across: usize };

/// Light that was scattered again and again on its way goes further than a
/// straight ray (M. Wrenninge et al., "Oz: The Great and Volumetric", 2013):
/// each round carries this share of the last one's light, through this share
/// of its thickness.
const rounds = 4;
const round_light: f32 = 0.55;
const round_reach: f32 = 0.38;

fn arriving(depth: f32) f32 {
    var out: f32 = 0;
    var light: f32 = 1;
    var reach: f32 = 1;
    for (0..rounds) |_| {
        out += light * @exp(-reach * depth);
        light *= round_light;
        reach *= round_reach;
    }
    return out;
}

/// What `arriving` gives where nothing is in the way.
const unhindered = whole: {
    var out: f32 = 0;
    var light: f32 = 1;
    for (0..rounds) |_| {
        out += light;
        light *= round_light;
    }
    break :whole out;
};

const Direction = enum { right, left, above, below, front, back };

/// How much smoke lies between each cell's middle and the edge of the box, the
/// way light from `direction` comes.
fn shade(volume: *const Volume, direction: Direction, unit: f32, out: []f32) void {
    const extent: [3]usize = .{ volume.width, volume.height, volume.depth };
    const axis: usize = switch (direction) {
        .right, .left => 0,
        .above, .below => 1,
        .front, .back => 2,
    };
    const from_end = switch (direction) {
        .right, .above, .front => true,
        else => false,
    };
    const first_axis = (axis + 1) % 3;
    const second_axis = (axis + 2) % 3;
    for (0..extent[second_axis]) |second| for (0..extent[first_axis]) |first| {
        var sum: f32 = 0;
        for (0..extent[axis]) |number| {
            var place: [3]usize = undefined;
            place[first_axis] = first;
            place[second_axis] = second;
            place[axis] = if (from_end) extent[axis] - 1 - number else number;
            const cell = volume.at(place[0], place[1], place[2]);
            const own = volume.density[cell] * unit;
            out[cell] = sum + 0.5 * own;
            sum += own;
        }
    };
}

/// Draw `volume` at `place` into two pictures `side` pixels wide. `burning`,
/// as many numbers as a picture has pixels, gets the fire seen through each
/// one as it is: for who has to see all of it before it is a colour.
pub fn draw(allocator: Allocator, volume: *const Volume, settings: *const Settings, first: []u8, second: []u8, burning: ?[]f32, side: usize, place: Place) error{OutOfMemory}!void {
    const count = volume.cells();
    // A cell is a cube: the same length whichever way light goes.
    const cell_long = 1 / @as(f32, @floatFromInt(volume.width));
    const unit = settings.thick * cell_long;
    const depths = try allocator.alloc(f32, count * 6);
    defer allocator.free(depths);
    inline for (0..6) |index| shade(volume, @fromBackingInt(@intCast(index)), unit, depths[index * count ..][0..count]);
    // One column of cells after the other, then between columns for a pixel.
    const columns = volume.width * volume.height;
    const seen = try allocator.alloc([8]f32, columns);
    defer allocator.free(seen);
    for (0..volume.height) |y| for (0..volume.width) |x| {
        var through: f32 = 1;
        var out: [8]f32 = @splat(0);
        for (0..volume.depth) |back| {
            const cell = volume.at(x, y, volume.depth - 1 - back);
            const own = volume.density[cell] * unit;
            if (volume.heat.len > 0 and volume.heat[cell] > 0) out[7] += through * volume.heat[cell] * settings.bright * cell_long;
            if (own <= 0) continue;
            const stopped = 1 - @exp(-own);
            for (out[0..6], 0..) |*lane, index| lane.* += through * stopped * arriving(depths[index * count + cell]);
            through *= 1 - stopped;
            if (through < 1e-3) break;
        }
        out[6] = 1 - through;
        seen[y * volume.width + x] = out;
    };
    for (0..place.across) |row| for (0..place.across) |column| {
        const across = (@as(f32, @floatFromInt(column)) + 0.5) / @as(f32, @floatFromInt(place.across)) * @as(f32, @floatFromInt(volume.width)) - 0.5;
        const up = (1 - (@as(f32, @floatFromInt(row)) + 0.5) / @as(f32, @floatFromInt(place.across))) * @as(f32, @floatFromInt(volume.height)) - 0.5;
        const one = between(seen, volume.width, volume.height, across, up);
        const solid = one[6];
        var sum: f32 = 0;
        for (one[0..6]) |lane| sum += lane;
        // Their shares, and how much light gets there at all. In light that is
        // the same from everywhere a puff is then as bright as a wall of its
        // colour (`effects_light.wgsl` counts less than half of that light,
        // or a cloud looks lit from within).
        const level = if (solid > 1e-4) std.math.pow(f32, std.math.clamp(sum / solid / (6 * unhindered), 0, 1), settings.hollow) else 1;
        const share = if (sum > 1e-6) 2 * level / sum else 0;
        const pixel = ((place.top + row) * side + place.left + column) * 4;
        const names = struct {
            fn lane(which: Direction) usize {
                return @backingInt(which);
            }
        };
        first[pixel..][0..4].* = .{
            toByte(one[names.lane(.right)] * share),
            toByte(one[names.lane(.above)] * share),
            toByte(one[names.lane(.back)] * share),
            toByte(solid),
        };
        second[pixel..][0..4].* = .{
            toByte(one[names.lane(.left)] * share),
            toByte(one[names.lane(.below)] * share),
            toByte(one[names.lane(.front)] * share),
            toByte(1 - @exp(-one[7])),
        };
        if (burning) |all| all[pixel / 4] = one[7];
    };
    try spread(allocator, first, second, side, place);
}

/// Where there is no smoke, what it would answer to light if there were: its
/// nearest smoke's answer. A sprite is read between pixels and at half its
/// size, and would have dark edges otherwise.
fn spread(allocator: Allocator, first: []u8, second: []u8, side: usize, place: Place) error{OutOfMemory}!void {
    // Averages over four pixels, over sixteen and so on, each by how solid it
    // is; what is missing is then filled from the next larger square.
    var levels: std.ArrayList([][7]f32) = .empty;
    defer {
        for (levels.items) |level| allocator.free(level);
        levels.deinit(allocator);
    }
    var wide = place.across;
    {
        const level = try allocator.alloc([7]f32, wide * wide);
        errdefer allocator.free(level);
        for (level, 0..) |*slot, index| {
            const pixel = ((place.top + index / wide) * side + place.left + index % wide) * 4;
            const solid = @as(f32, @floatFromInt(first[pixel + 3])) / 255;
            for (slot[0..3], first[pixel..][0..3]) |*lane, byte| lane.* = @as(f32, @floatFromInt(byte)) * solid;
            for (slot[3..6], second[pixel..][0..3]) |*lane, byte| lane.* = @as(f32, @floatFromInt(byte)) * solid;
            slot[6] = solid;
        }
        try levels.append(allocator, level);
    }
    while (wide > 1) {
        const from = levels.items[levels.items.len - 1];
        const half = (wide + 1) / 2;
        const level = try allocator.alloc([7]f32, half * half);
        errdefer allocator.free(level);
        for (level, 0..) |*slot, index| {
            slot.* = @splat(0);
            for (0..4) |corner| {
                const x = index % half * 2 + (corner & 1);
                const y = index / half * 2 + (corner >> 1);
                if (x >= wide or y >= wide) continue;
                for (slot, from[y * wide + x]) |*lane, value| lane.* += value;
            }
        }
        try levels.append(allocator, level);
        wide = half;
    }
    // From the coarsest down: a square that has too little of its own takes
    // the rest from the one round it.
    var number = levels.items.len;
    var above_wide: usize = 1;
    while (number > 0) {
        number -= 1;
        const level = levels.items[number];
        const own_wide = std.math.sqrt(level.len);
        for (level, 0..) |*slot, index| {
            const weight = @min(slot[6], 1);
            const scale = if (slot[6] > 1e-6) weight / slot[6] else 0;
            var filled: [7]f32 = undefined;
            for (&filled, slot.*) |*lane, value| lane.* = value * scale;
            if (weight < 1 and number + 1 < levels.items.len) {
                const above = &levels.items[number + 1][(index / own_wide / 2) * above_wide + index % own_wide / 2];
                for (&filled, above.*) |*lane, value| lane.* += value * (1 - weight);
            } else if (weight > 0) {
                for (&filled) |*lane| lane.* /= weight;
            }
            slot.* = filled;
        }
        above_wide = own_wide;
    }
    for (levels.items[0], 0..) |*slot, index| {
        const pixel = ((place.top + index / place.across) * side + place.left + index % place.across) * 4;
        // Smoke that is there keeps its own.
        const solid = @as(f32, @floatFromInt(first[pixel + 3])) / 255;
        if (solid >= 0.5) continue;
        for (first[pixel..][0..3], slot[0..3]) |*byte, value| byte.* = toByte(value / 255);
        for (second[pixel..][0..3], slot[3..6]) |*byte, value| byte.* = toByte(value / 255);
    }
}

fn between(seen: []const [8]f32, width: usize, height: usize, x: f32, y: f32) [8]f32 {
    const held_x = std.math.clamp(x, 0, @as(f32, @floatFromInt(width - 1)));
    const held_y = std.math.clamp(y, 0, @as(f32, @floatFromInt(height - 1)));
    const left: usize = @min(@as(usize, @intFromFloat(held_x)), width -| 2);
    const low: usize = @min(@as(usize, @intFromFloat(held_y)), height -| 2);
    const share_x = held_x - @as(f32, @floatFromInt(left));
    const share_y = held_y - @as(f32, @floatFromInt(low));
    const right = @min(left + 1, width - 1);
    const high = @min(low + 1, height - 1);
    var out: [8]f32 = undefined;
    for (&out, 0..) |*lane, index| {
        const bottom = std.math.lerp(seen[low * width + left][index], seen[low * width + right][index], share_x);
        const top = std.math.lerp(seen[high * width + left][index], seen[high * width + right][index], share_x);
        lane.* = std.math.lerp(bottom, top, share_y);
    }
    return out;
}

fn toByte(value: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
}

// ─── Puffs of dust ───────────────────────────────────────────────────────────

fn lattice(x: i32, y: i32, z: i32, seed: u32) f32 {
    return random.number(seed, @bitCast(x *% 73856093 ^ y *% 19349663 ^ z *% 83492791), 0);
}

fn noise(place: [3]f32, seed: u32) f32 {
    var cell: [3]i32 = undefined;
    var share: [3]f32 = undefined;
    for (place, &cell, &share) |value, *whole, *part| {
        const low = @floor(value);
        whole.* = @intFromFloat(low);
        const inside = value - low;
        part.* = inside * inside * (3 - 2 * inside);
    }
    var layers: [2]f32 = undefined;
    for (&layers, 0..) |*layer, deep| {
        const z = cell[2] + @as(i32, @intCast(deep));
        const bottom = std.math.lerp(lattice(cell[0], cell[1], z, seed), lattice(cell[0] + 1, cell[1], z, seed), share[0]);
        const top = std.math.lerp(lattice(cell[0], cell[1] + 1, z, seed), lattice(cell[0] + 1, cell[1] + 1, z, seed), share[0]);
        layer.* = std.math.lerp(bottom, top, share[1]);
    }
    return std.math.lerp(layers[0], layers[1], share[2]);
}

const puff_cells = 40;

/// A sheet of `columns` by `columns` ragged puffs, each its own.
pub fn puffs(allocator: Allocator, side: u32, columns: u32, seed: u32) error{OutOfMemory}!Painted {
    var out: Painted = .{ .side = side, .layers = .{ null, null } };
    errdefer out.deinit(allocator);
    for (&out.layers) |*layer| {
        layer.* = try allocator.alloc(u8, @as(usize, side) * side * 4);
        @memset(layer.*.?, 0);
    }
    const density = try allocator.alloc(f32, puff_cells * puff_cells * puff_cells);
    defer allocator.free(density);
    const across = side / columns;
    for (0..columns * columns) |number| {
        fillPuff(density, seed +% @as(u32, @intCast(number)) *% 7919);
        try draw(allocator, &.{ .width = puff_cells, .height = puff_cells, .depth = puff_cells, .density = density }, &.{ .thick = 9, .hollow = 0.5 }, out.layers[0].?, out.layers[1].?, null, side, .{
            .left = number % columns * across,
            .top = number / columns * across,
            .across = across,
        });
    }
    return out;
}

fn fillPuff(density: []f32, seed: u32) void {
    // A dozen balls in a heap, their skins eaten away by noise.
    var balls: [12][4]f32 = undefined;
    for (&balls, 0..) |*ball, index| {
        const number: u32 = @intCast(index);
        const angle = random.number(seed, number, 1) * std.math.tau;
        const height = random.number(seed, number, 2) * 2 - 1;
        const far = 0.42 * @sqrt(random.number(seed, number, 3));
        const level = @sqrt(1 - height * height);
        ball.* = .{ far * level * @cos(angle), far * height, far * level * @sin(angle), 0.24 + 0.24 * random.number(seed, number, 4) };
    }
    for (0..puff_cells) |deep| for (0..puff_cells) |high| for (0..puff_cells) |wide| {
        var place: [3]f32 = undefined;
        for (&place, [3]usize{ wide, high, deep }) |*lane, cell| lane.* = (@as(f32, @floatFromInt(cell)) + 0.5) / puff_cells * 2 - 1;
        var inside: f32 = -1;
        for (balls) |ball| {
            const x = place[0] - ball[0];
            const y = place[1] - ball[1];
            const z = place[2] - ball[2];
            const one = 1 - @sqrt(x * x + y * y + z * z) / ball[3];
            // The nearer of the two, with the crease between them filled in.
            const blend = std.math.clamp(0.5 + 0.5 * (one - inside) / 0.25, 0, 1);
            inside = std.math.lerp(inside, one, blend) + 0.25 * blend * (1 - blend);
        }
        var cell_density: f32 = 0;
        if (inside > -0.6) {
            const coarse = noise(.{ place[0] * 3.1 + 7, place[1] * 3.1, place[2] * 3.1 }, seed);
            const middle = noise(.{ place[0] * 6.7, place[1] * 6.7 + 3, place[2] * 6.7 }, seed +% 1);
            const fine = noise(.{ place[0] * 14, place[1] * 14, place[2] * 14 + 5 }, seed +% 2);
            const eaten = 0.55 * coarse + 0.3 * middle + 0.15 * fine;
            cell_density = std.math.clamp((inside + 1.1 * (eaten - 0.52)) * 2.6, 0, 1);
        }
        // Nothing touches the edge of its cell.
        const reach = @max(@max(@abs(place[0]), @abs(place[1])), @abs(place[2]));
        density[(deep * puff_cells + high) * puff_cells + wide] = cell_density * std.math.clamp((0.95 - reach) * 8, 0, 1);
    };
}

test {
    _ = @import("six_way_tests.zig");
}
