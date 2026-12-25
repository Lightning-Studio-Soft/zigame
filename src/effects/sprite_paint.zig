//! **The built-in pictures, painted** (docs/EFFECTS.md -> "Built-in
//! pictures"): dots, glints, rings, signs and marks drawn by rule, so an
//! effect needs no file of its own and a game ships none. Each is a square of
//! `side` pixels, white where the emitter's colour is to show, and as solid as
//! its alpha says.
//!
//! The moving ones (smoke, fire, a blast) come out of the small simulation
//! instead and are kept as files: `sheets.zig`.
const std = @import("std");
const random = @import("random.zig");
const six_way = @import("six_way.zig");
const sprites = @import("sprites.zig");

const Allocator = std.mem.Allocator;

pub const side = 256;

/// One picture: a layer, or two for one that is lit from six sides
/// (`six_way.zig`). RGBA, four bytes a pixel, the top row first.
pub const Painted = struct {
    side: u32,
    layers: [2]?[]u8,

    pub fn deinit(self: *Painted, allocator: Allocator) void {
        for (&self.layers) |*layer| {
            if (layer.*) |bytes| allocator.free(bytes);
            layer.* = null;
        }
    }
};

const Color = [4]f32;
/// A picture as a rule: the colour at a place, -1 to 1 to the right and up,
/// and how many looks a pixel takes. One made of lines knows its own edges.
const Rule = struct { at: *const fn (x: f32, y: f32) Color, looks: u8 = 4 };

const rules = std.StaticStringMap(Rule).initComptime(.{
    .{ "soft", Rule{ .at = &soft } },
    .{ "glow", Rule{ .at = &glow } },
    .{ "spark", Rule{ .at = &spark } },
    .{ "star", Rule{ .at = &star } },
    .{ "flare", Rule{ .at = &flare, .looks = 1 } },
    .{ "ring", Rule{ .at = &ring } },
    .{ "wave", Rule{ .at = &wave } },
    .{ "drop", Rule{ .at = &drop } },
    .{ "flake", Rule{ .at = &flake } },
    .{ "shard", Rule{ .at = &shard } },
    .{ "leaf", Rule{ .at = &leaf } },
    .{ "bubble", Rule{ .at = &bubble } },
    .{ "rune", Rule{ .at = &rune, .looks = 1 } },
    .{ "swirl", Rule{ .at = &swirl } },
    .{ "hexes", Rule{ .at = &hexes } },
    .{ "beam", Rule{ .at = &beam } },
    .{ "slash", Rule{ .at = &slash } },
    .{ "scorch", Rule{ .at = &scorch } },
    .{ "crack", Rule{ .at = &crack, .looks = 1 } },
    .{ "splash", Rule{ .at = &splash } },
    .{ "circle", Rule{ .at = &circle, .looks = 1 } },
});

/// How a picture's opacity is written. What shines twelve times as bright as
/// white shows one part of 255 as a ring round it, so a sprite has the
/// square root of it (`fine`): its first steps are then a hundredth of that.
/// Whoever reads one squares it (`PICTURE_FINE`).
pub const Opacity = enum { plain, fine };

/// Paint the built-in picture `facts` names. The caller frees it.
pub fn paint(allocator: Allocator, facts: *const sprites.Facts, opacity: Opacity) error{ OutOfMemory, NoSuchPicture }!Painted {
    if (std.mem.eql(u8, facts.name, "dust")) return six_way.puffs(allocator, side, facts.columns, 11);
    const rule = rules.get(facts.name) orelse return error.NoSuchPicture;
    const pixels = try allocator.alloc(u8, side * side * 4);
    for (0..side) |row| for (0..side) |column| {
        var sum: Color = .{ 0, 0, 0, 0 };
        const middle: []const [2]f32 = &.{.{ 0.5, 0.5 }};
        const quarters: []const [2]f32 = &.{ .{ 0.25, 0.25 }, .{ 0.75, 0.25 }, .{ 0.25, 0.75 }, .{ 0.75, 0.75 } };
        for (if (rule.looks == 1) middle else quarters) |inside| {
            const x = (@as(f32, @floatFromInt(column)) + inside[0]) / side * 2 - 1;
            const y = 1 - (@as(f32, @floatFromInt(row)) + inside[1]) / side * 2;
            const one = rule.at(x, y);
            const solid = std.math.clamp(one[3], 0, 1);
            for (sum[0..3], one[0..3]) |*lane, value| lane.* += value * solid;
            sum[3] += solid;
        }
        const out = pixels[(row * side + column) * 4 ..][0..4];
        for (out[0..3], sum[0..3]) |*byte, value| byte.* = toByte(if (sum[3] > 1e-4) value / sum[3] else 1);
        const solid = sum[3] / @as(f32, @floatFromInt(rule.looks));
        out[3] = toByte(if (opacity == .fine) @sqrt(solid) else solid);
    };
    return .{ .side = side, .layers = .{ pixels, null } };
}

fn toByte(value: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
}

// ─── Tools ───────────────────────────────────────────────────────────────────

fn white(solid: f32) Color {
    return .{ 1, 1, 1, solid };
}

fn gray(level: f32, solid: f32) Color {
    return .{ level, level, level, solid };
}

/// 0 before `from`, 1 after `to`, smooth between; either may be the larger.
fn step(from: f32, to: f32, value: f32) f32 {
    const share = std.math.clamp((value - from) / (to - from), 0, 1);
    return share * share * (3 - 2 * share);
}

/// 1 at 0, down to about a third at `width`.
fn bell(value: f32, width: f32) f32 {
    const share = value / width;
    return @exp(-share * share);
}

fn dice(seed: u32, number: usize, which: u32) f32 {
    return random.number(seed, @intCast(number), which);
}

fn lattice(x: i32, y: i32, seed: u32) f32 {
    return random.number(seed, @bitCast(x *% 73856093 ^ y *% 19349663), 0);
}

/// Smooth noise, 0 to 1. With `around` above 0 it repeats every so many cells
/// across.
fn noise(x: f32, y: f32, seed: u32, around: i32) f32 {
    const cell_x = @floor(x);
    const cell_y = @floor(y);
    const part_x = x - cell_x;
    const part_y = y - cell_y;
    const share_x = part_x * part_x * (3 - 2 * part_x);
    const share_y = part_y * part_y * (3 - 2 * part_y);
    const left: i32 = @intFromFloat(cell_x);
    const low: i32 = @intFromFloat(cell_y);
    const wrapped = struct {
        fn of(value: i32, every: i32) i32 {
            return if (every > 0) @mod(value, every) else value;
        }
    };
    const first = wrapped.of(left, around);
    const second = wrapped.of(left + 1, around);
    const bottom = std.math.lerp(lattice(first, low, seed), lattice(second, low, seed), share_x);
    const top = std.math.lerp(lattice(first, low + 1, seed), lattice(second, low + 1, seed), share_x);
    return std.math.lerp(bottom, top, share_y);
}

fn clouds(x: f32, y: f32, seed: u32, octaves: u32, around: i32) f32 {
    var sum: f32 = 0;
    var weight: f32 = 0.5;
    var scale: f32 = 1;
    var whole: f32 = 0;
    for (0..octaves) |octave| {
        const every = if (around > 0) around * @as(i32, @intFromFloat(scale)) else 0;
        sum += weight * noise(x * scale, y * scale, seed +% @as(u32, @intCast(octave)), every);
        whole += weight;
        weight *= 0.5;
        scale *= 2;
    }
    return sum / whole;
}

/// How far `x`, `y` is from the line between two places.
fn toLine(x: f32, y: f32, from: [2]f32, to: [2]f32) f32 {
    const along: [2]f32 = .{ to[0] - from[0], to[1] - from[1] };
    const off: [2]f32 = .{ x - from[0], y - from[1] };
    const share = std.math.clamp((off[0] * along[0] + off[1] * along[1]) / @max(along[0] * along[0] + along[1] * along[1], 1e-9), 0, 1);
    return std.math.hypot(off[0] - along[0] * share, off[1] - along[1] * share);
}

/// A line `width` wide with an edge a pixel soft.
fn line(away: f32, width: f32) f32 {
    return step(width + 0.008, width - 0.008, away);
}

// ─── Particles ───────────────────────────────────────────────────────────────

fn soft(x: f32, y: f32) Color {
    const left = std.math.clamp(1 - (x * x + y * y), 0, 1);
    return white(left * left);
}

fn glow(x: f32, y: f32) Color {
    const reach = std.math.hypot(x, y);
    const edge = std.math.clamp(1 - reach * reach, 0, 1);
    return white((0.72 * bell(reach, 0.13) + 0.24 * bell(reach, 0.34) + 0.08 * edge) * step(1, 0.6, reach));
}

fn spark(x: f32, y: f32) Color {
    // The head is near the top; the rest is what it leaves behind.
    const head = 0.72;
    const along = @min((y + 1) / (head + 1), 1);
    const width = 0.02 + 0.115 * std.math.pow(f32, along, 1.4);
    const hot = bell(x, width) * std.math.pow(f32, along, 1.7);
    const lit = @min(hot + 0.18 * bell(x, width * 2.6) * along * along, 1);
    return white(lit * (if (y > head) bell(y - head, 0.1) else 1));
}

fn star(x: f32, y: f32) Color {
    const reach = std.math.hypot(x, y);
    const arm = struct {
        fn at(across: f32, along: f32, long: f32, thin: f32) f32 {
            const left = std.math.clamp(1 - @abs(along) / long, 0, 1);
            return bell(across, 0.004 + thin * left * left) * left;
        }
    };
    const turned_x = (x + y) * std.math.sqrt1_2;
    const turned_y = (y - x) * std.math.sqrt1_2;
    const arms = @max(arm.at(x, y, 1, 0.07), arm.at(y, x, 1, 0.07));
    const small = @max(arm.at(turned_x, turned_y, 0.42, 0.05), arm.at(turned_y, turned_x, 0.42, 0.05));
    return white(@min(arms + 0.6 * small + 0.8 * bell(reach, 0.1) + 0.22 * bell(reach, 0.3), 1) * step(1, 0.85, reach));
}

fn flare(x: f32, y: f32) Color {
    const reach = std.math.hypot(x, y);
    const angle = std.math.atan2(y, x);
    var brightest: f32 = 0;
    var sum: f32 = 0;
    for (0..64) |ray| {
        const at = (dice(5, ray, 0) * 2 - 1) * std.math.pi;
        const long = 0.3 + 0.7 * std.math.pow(f32, dice(5, ray, 1), 1.8);
        const thin = 0.008 + 0.022 * dice(5, ray, 2);
        var off = @abs(angle - at);
        if (off > std.math.pi) off = std.math.tau - off;
        const left = std.math.clamp(1 - reach / long, 0, 1);
        // A ray keeps its width, so it takes less of the angle far out.
        const one = bell(off * reach, thin * (0.35 + left)) * std.math.pow(f32, left, 1.3) * (0.45 + 0.55 * dice(5, ray, 3));
        brightest = @max(brightest, one);
        sum += one;
    }
    return white(@min(0.75 * brightest + 0.12 * sum + 0.9 * bell(reach, 0.09) + 0.3 * bell(reach, 0.26), 1));
}

fn ring(x: f32, y: f32) Color {
    const off = std.math.hypot(x, y) - 0.8;
    return white((0.85 * bell(off, 0.035) + 0.22 * bell(off, 0.11)) * step(1, 0.93, off + 0.8));
}

fn wave(x: f32, y: f32) Color {
    const reach = std.math.hypot(x, y);
    const angle = std.math.atan2(y, x);
    const front: f32 = 0.93;
    if (reach > front + 0.03) return white(0);
    const share = std.math.clamp(reach / front, 0, 1);
    const streaks = 0.72 + 0.28 * clouds((angle / std.math.tau + 0.5) * 26, share * 2.2, 21, 2, 26);
    const trail = 0.55 * std.math.pow(f32, share, 7) + 0.1 * share * share;
    return white((trail * streaks + 0.75 * bell(reach - (front - 0.015), 0.022)) * step(front + 0.03, front - 0.005, reach));
}

fn drop(x: f32, y: f32) Color {
    // Fat below, drawn out above.
    const along = (y + 1) / 2;
    const width = 0.23 * @sqrt(std.math.clamp(1 - std.math.pow(f32, along, 0.65), 0, 1)) * step(-1, -0.86, y) + 0.004;
    const across = @abs(x) / width;
    if (across > 1.2) return white(0);
    const body = step(1.12, 0.8, across);
    const rim = 0.32 + 0.5 * across * across;
    const shine = 0.55 * bell(x + width * 0.35, width * 0.22) * step(-0.8, -0.3, y) * step(0.5, -0.1, y);
    return white(std.math.clamp(body * (rim + shine), 0, 1) * step(1, 0.4, y) * step(-0.97, -0.9, y));
}

fn flake(x: f32, y: f32) Color {
    const reach = std.math.hypot(x, y);
    // Six arms, each its own mirror picture.
    const sector: f32 = std.math.pi / 3.0;
    const angle = std.math.atan2(y, x);
    const folded = @abs(angle - sector * @round(angle / sector));
    const along = reach * @cos(folded);
    const off = reach * @sin(folded);
    var away = toLine(along, off, .{ 0, 0 }, .{ 0.92, 0 }) - 0.022;
    for ([_][2]f32{ .{ 0.32, 0.16 }, .{ 0.52, 0.24 }, .{ 0.72, 0.15 } }) |branch| {
        const tip: [2]f32 = .{ branch[0] + branch[1] * 0.5, branch[1] * 0.866 };
        away = @min(away, toLine(along, off, .{ branch[0], 0 }, tip) - 0.016);
    }
    away = @min(away, @abs(along - 0.17) - 0.012);
    return white(@max(step(0.012, -0.008, away), 0.28 * bell(@max(away, 0), 0.07)) * step(1, 0.9, reach));
}

/// Which cell of a sheet `cells` across a place lies in, and where in it.
fn cellOf(x: f32, y: f32, cells: f32) struct { number: usize, x: f32, y: f32 } {
    const across = (x + 1) / 2 * cells;
    const down = (1 - y) / 2 * cells;
    const column = std.math.clamp(@floor(across), 0, cells - 1);
    const row = std.math.clamp(@floor(down), 0, cells - 1);
    return .{
        .number = @intFromFloat(row * cells + column),
        .x = (across - column) * 2 - 1,
        .y = 1 - (down - row) * 2,
    };
}

fn shard(x: f32, y: f32) Color {
    const cell = cellOf(x, y, 2);
    const seed: u32 = 31 + @as(u32, @intCast(cell.number));
    // Five corners round a long, thin splinter.
    var inside: f32 = 1;
    var corners: [5][2]f32 = undefined;
    for (&corners, 0..) |*corner, index| {
        const angle = (@as(f32, @floatFromInt(index)) + 0.55 * dice(seed, index, 0)) / 5 * std.math.tau;
        const long = 0.6 + 0.3 * dice(seed, index, 1);
        corner.* = .{ @cos(angle) * long * (0.3 + 0.25 * dice(seed, 9, 2)), @sin(angle) * long };
    }
    for (corners, 0..) |corner, index| {
        const next = corners[(index + 1) % corners.len];
        const along: [2]f32 = .{ next[0] - corner[0], next[1] - corner[1] };
        const length = @max(std.math.hypot(along[0], along[1]), 1e-6);
        inside = @min(inside, ((cell.y - corner[1]) * along[0] - (cell.x - corner[0]) * along[1]) / length);
    }
    // One ridge down it: the two sides catch the light differently.
    const lean = 0.5 * (dice(seed, 9, 3) - 0.5);
    const ridge = cell.x - lean * cell.y;
    const face: f32 = if (ridge > 0) 0.98 else 0.62;
    return gray(@min(face + 0.35 * bell(inside, 0.05) + 0.3 * bell(ridge, 0.03), 1), step(-0.012, 0.012, inside));
}

fn leaf(x: f32, y: f32) Color {
    // The stalk is below, the tip above, with a slight bend.
    const bent = x - 0.12 * @sin(y * 1.6);
    const along = std.math.clamp((y + 0.72) / 1.62, 0, 1);
    const width = 0.46 * std.math.pow(f32, @max(@sin(std.math.pi * std.math.pow(f32, along, 0.72)), 0), 0.85);
    const stalk = line(@abs(bent), 0.016) * step(-0.96, -0.94, y) * step(-0.6, -0.66, y);
    const blade = step(0.012, -0.012, @abs(bent) - width) * step(-0.73, -0.71, y) * step(0.91, 0.89, y);
    const vein_line = @abs(@mod(along * 7 - @abs(bent) * 2.4, 1) - 0.5);
    const vein = 0.16 * bell(vein_line, 0.09) * step(0, 0.1, @abs(bent));
    const rib = 0.3 * bell(bent, 0.018);
    const side_light: f32 = if (bent > 0) 0.93 else 0.74;
    return gray(std.math.clamp(side_light - vein - rib + 0.07 * noise(x * 9, y * 9, 3, 0), 0, 1), @max(blade, stalk));
}

fn bubble(x: f32, y: f32) Color {
    const reach = std.math.hypot(x, y) / 0.94;
    if (reach > 1.05) return white(0);
    const rim = 0.72 * std.math.pow(f32, @min(reach, 1), 7) + 0.05;
    const angle = std.math.atan2(y, x);
    const shine = 0.85 * bell(reach - 0.74, 0.055) * bell(angle - 2.25, 0.36);
    const answer = 0.45 * bell(reach - 0.8, 0.045) * bell(angle + 0.85, 0.24);
    return white(std.math.clamp(rim + shine + answer, 0, 1) * step(1.03, 0.98, reach));
}

/// One invented letter: a stem and what hangs on it, on a grid three wide and
/// four high. How far the place is from its nearest stroke.
fn letter(x: f32, y: f32, number: usize) f32 {
    const seed: u32 = 0x51;
    const columns = [_]f32{ -0.42, 0, 0.42 };
    const rows = [_]f32{ -0.72, -0.24, 0.24, 0.72 };
    const stem: usize = @intFromFloat(dice(seed, number, 0) * 3);
    var away = toLine(x, y, .{ columns[@min(stem, 2)], -0.72 }, .{ columns[@min(stem, 2)], 0.72 });
    var from: [2]f32 = .{ columns[@min(stem, 2)], rows[@min(@as(usize, @intFromFloat(dice(seed, number, 1) * 4)), 3)] };
    const strokes: usize = 2 + @as(usize, @intFromFloat(dice(seed, number, 2) * 2.99));
    for (0..strokes) |stroke| {
        const channel: u32 = @intCast(3 + stroke * 2);
        const to: [2]f32 = .{
            columns[@min(@as(usize, @intFromFloat(dice(seed, number, channel) * 3)), 2)],
            rows[@min(@as(usize, @intFromFloat(dice(seed, number, channel + 1) * 4)), 3)],
        };
        away = @min(away, toLine(x, y, from, to));
        // Every other stroke starts back at the stem.
        from = if (stroke % 2 == 0) to else .{ columns[@min(stem, 2)], to[1] };
    }
    if (dice(seed, number, 12) > 0.62) {
        const dot: [2]f32 = .{ columns[(stem + 1) % 3], rows[@min(@as(usize, @intFromFloat(dice(seed, number, 13) * 4)), 3)] };
        away = @min(away, @abs(std.math.hypot(x - dot[0], y - dot[1]) - 0.12));
    }
    return away;
}

fn rune(x: f32, y: f32) Color {
    const cell = cellOf(x, y, 4);
    const away = letter(cell.x * 1.12, cell.y * 1.12, cell.number);
    const near = @max(@abs(cell.x), @abs(cell.y));
    return white((@max(step(0.085, 0.035, away), 0.35 * bell(away, 0.15))) * step(1, 0.88, near));
}

fn swirl(x: f32, y: f32) Color {
    const reach = std.math.hypot(x, y);
    const angle = std.math.atan2(y, x);
    const winding = angle + 3.6 * @log(reach + 0.07);
    const around = winding / std.math.tau;
    const arms = 0.5 + 0.5 * @cos(winding * 3);
    const streaks = clouds((around - @floor(around)) * 12, @log(reach + 0.05) * 3.5, 17, 3, 12);
    const body = std.math.pow(f32, arms, 2.2) * (0.35 + 0.95 * streaks) + 0.22 * streaks * streaks;
    return white(std.math.clamp(body * step(0.99, 0.72, reach) * step(0, 0.16, reach) + 0.75 * bell(reach, 0.12), 0, 1));
}

/// How far a place is from the edge of its six-sided cell, and which cell.
fn hexagon(x: f32, y: f32) struct { edge: f32, number: i32 } {
    const root = std.math.sqrt(@as(f32, 3));
    const across = (root / 3.0 * x - y / 3.0);
    const down = (2.0 / 3.0 * y);
    var column = @round(across);
    var row = @round(down);
    const third = @round(-across - down);
    const off_column = @abs(column - across);
    const off_row = @abs(row - down);
    const off_third = @abs(third + across + down);
    if (off_column > off_row and off_column > off_third) column = -row - third else if (off_row > off_third) row = -column - third;
    const middle_x = root * (column + row / 2);
    const middle_y = 1.5 * row;
    const local_x = @abs(x - middle_x);
    const local_y = @abs(y - middle_y);
    const edge = root / 2.0 - @max(local_x, local_x * 0.5 + local_y * root / 2.0);
    return .{ .edge = edge, .number = @as(i32, @intFromFloat(column)) *% 57 +% @as(i32, @intFromFloat(row)) };
}

fn hexes(wide_x: f32, wide_y: f32) Color {
    const x = wide_x / 0.97;
    const y = wide_y / 0.97;
    const reach = std.math.hypot(x, y);
    if (reach > 1) return white(0);
    // The cells of a ball: closer together towards its edge.
    const bulge = 1 / @sqrt(@max(1.12 - reach * reach, 0.05));
    const cell = hexagon(x * bulge * 4.6, y * bulge * 4.6);
    const wall = 0.9 * step(0.1, 0.02, cell.edge) + 0.3 * bell(cell.edge, 0.2);
    const fill = 0.05 + 0.16 * lattice(cell.number, 3, 8);
    const toward_rim = 0.28 + 0.72 * std.math.pow(f32, reach, 3);
    const rim = 0.9 * bell(reach - 0.955, 0.022) + 0.3 * bell(reach - 0.95, 0.09);
    return white(std.math.clamp((wall + fill) * toward_rim + rim, 0, 1) * step(1, 0.985, reach));
}

// ─── Beams and ribbons: x runs along, y across ───────────────────────────────

fn beam(x: f32, y: f32) Color {
    const along = (x + 1) / 2;
    const waver = 0.82 + 0.18 * clouds(along * 6, 0.5, 12, 3, 6);
    const threads = 0.7 + 0.3 * clouds(along * 4, y * 5, 14, 3, 4);
    return white(@min(0.85 * bell(y, 0.13 * waver) + 0.34 * bell(y, 0.38) * threads, 1) * step(1, 0.75, @abs(y)));
}

fn slash(x: f32, y: f32) Color {
    // From the newest end on the left to the oldest on the right; the blade's
    // tip above, its root below.
    const age = (x + 1) / 2;
    const out = (y + 1) / 2;
    const fine = clouds(age * 1.6, out * 34, 41, 2, 0);
    const broad = clouds(age * 1.1 + 7, out * 9, 43, 2, 0);
    const streaks = std.math.clamp(0.1 + 1.25 * fine * broad + 0.35 * broad, 0, 1);
    const toward_tip = 0.1 + 0.9 * std.math.pow(f32, out, 1.7);
    const edge = 0.9 * bell(out - 0.955, 0.022) * (1 - 0.75 * age);
    const newest = step(0, 0.03, age);
    return white(std.math.clamp(streaks * toward_tip * std.math.pow(f32, 1 - age, 1.15) + edge, 0, 1) * step(1, 0.975, out) * step(0, 0.16, out) * newest);
}

// ─── Marks ───────────────────────────────────────────────────────────────────

fn scorch(x: f32, y: f32) Color {
    const reach = std.math.hypot(x, y);
    const angle = std.math.atan2(y, x) / std.math.tau + 0.5;
    const rays = clouds(angle * 18, reach * 2, 61, 2, 18);
    const patches = clouds(x * 2.6 + 9, y * 2.6, 63, 5, 0);
    const crumbs = clouds(x * 14 + 3, y * 14, 65, 3, 0);
    // What is burnt ends in a ragged edge, with a breath of soot round it. A
    // mark is seen from low above, where long rays and a wide soft edge are
    // nothing but a smear.
    const rough = reach + 0.62 * (patches - 0.5) + 0.16 * (rays - 0.5);
    const burnt = 0.92 * step(0.66, 0.48, rough + 0.42 * (crumbs - 0.5));
    const soot = 0.45 * step(0.98, 0.3, reach + 0.3 * (patches - 0.5));
    const solid = (1 - (1 - burnt) * (1 - soot)) * step(1, 0.85, reach);
    const ash = 0.02 + 0.07 * crumbs * step(0.1, 0.6, rough);
    return .{ ash * 1.05, ash * 0.93, ash * 0.82, solid };
}

const crack_lines = crackLines();

const Crack = struct { from: [2]f32, to: [2]f32, wide: f32, narrow: f32 };

/// Nine cracks that wander outwards and fork now and then.
fn crackLines() [9 * 7 * 2]Crack {
    @setEvalBranchQuota(200_000);
    var out: [9 * 7 * 2]Crack = undefined;
    var count: usize = 0;
    for (0..9) |arm| {
        var angle = (@as(f32, @floatFromInt(arm)) + 0.7 * dice(71, arm, 0)) / 9 * std.math.tau;
        var at: [2]f32 = .{ 0.03 * @cos(angle), 0.03 * @sin(angle) };
        const long = 0.09 + 0.05 * dice(71, arm, 1);
        for (0..7) |piece| {
            const roll = dice(72, arm * 7 + piece, 0);
            angle += (roll - 0.5) * 0.95;
            const next: [2]f32 = .{ at[0] + @cos(angle) * long, at[1] + @sin(angle) * long };
            const share = @as(f32, @floatFromInt(piece)) / 7;
            out[count] = .{ .from = at, .to = next, .wide = 0.024 * (1 - share) + 0.002, .narrow = 0.024 * (1 - share - 1.0 / 7.0) + 0.002 };
            count += 1;
            // The fork, or nothing: a line of no length.
            const forks = dice(72, arm * 7 + piece, 1) > 0.5 and piece > 0;
            const off = angle + (if (roll > 0.5) @as(f32, -0.8) else 0.8);
            const fork_long = if (forks) long * 0.9 else 0;
            out[count] = .{ .from = next, .to = .{ next[0] + @cos(off) * fork_long, next[1] + @sin(off) * fork_long }, .wide = 0.011 * (1 - share), .narrow = 0.001 };
            count += 1;
            at = next;
        }
    }
    return out;
}

fn crack(x: f32, y: f32) Color {
    var solid: f32 = 0;
    var shade: f32 = 0;
    for (&crack_lines) |*one| {
        const along: [2]f32 = .{ one.to[0] - one.from[0], one.to[1] - one.from[1] };
        const share = std.math.clamp(((x - one.from[0]) * along[0] + (y - one.from[1]) * along[1]) / @max(along[0] * along[0] + along[1] * along[1], 1e-9), 0, 1);
        const away = toLine(x, y, one.from, one.to);
        const width = std.math.lerp(one.wide, one.narrow, share);
        solid = @max(solid, step(width + 0.007, @max(width - 0.007, 0), away) * std.math.clamp(width / 0.006, 0.15, 1));
        shade = @max(shade, 0.35 * bell(away, 0.03 + width) * std.math.clamp(width / 0.02, 0, 1));
    }
    return .{ 0.02, 0.018, 0.016, @max(solid * 0.96, shade) * step(1, 0.9, std.math.hypot(x, y)) };
}

fn splash(x: f32, y: f32) Color {
    const reach = std.math.hypot(x, y);
    const angle = std.math.atan2(y, x) / std.math.tau + 0.5;
    const spikes = std.math.pow(f32, noise(angle * 17, 0.5, 81, 17), 2.4);
    var away = reach - (0.36 + 0.42 * spikes + 0.05 * noise(angle * 40, 2.5, 82, 40));
    for (0..26) |number| {
        const at = dice(83, number, 0) * std.math.tau;
        const far = 0.52 + 0.42 * dice(83, number, 1);
        const size = 0.012 + 0.045 * std.math.pow(f32, dice(83, number, 2), 2);
        away = @min(away, std.math.hypot(x - @cos(at) * far, y - @sin(at) * far) - size);
    }
    // Thicker, so darker, towards the edge of what is wet.
    const level = 0.86 + 0.14 * step(-0.05, 0, away);
    return gray(level, step(0.008, -0.008, away) * (0.74 + 0.26 * bell(away, 0.03)));
}

fn circle(x: f32, y: f32) Color {
    const reach = std.math.hypot(x, y);
    const angle = std.math.atan2(y, x);
    var away = @abs(reach - 0.95) - 0.009;
    away = @min(away, @abs(reach - 0.9) - 0.004);
    away = @min(away, @abs(reach - 0.64) - 0.007);
    away = @min(away, @abs(reach - 0.24) - 0.006);
    // Two triangles, one against the other, and a dot where each points.
    for (0..2) |which| {
        var corners: [3][2]f32 = undefined;
        for (&corners, 0..) |*corner, index| {
            const at = (@as(f32, @floatFromInt(index)) / 3 + @as(f32, @floatFromInt(which)) / 6 + 0.25) * std.math.tau;
            corner.* = .{ 0.64 * @cos(at), 0.64 * @sin(at) };
            away = @min(away, @abs(std.math.hypot(x - corner[0] * 1.0, y - corner[1] * 1.0) - 0.05) - 0.006);
        }
        for (corners, 0..) |corner, index| away = @min(away, toLine(x, y, corner, corners[(index + 1) % 3]) - 0.006);
    }
    // Signs in the band between the outer rings, standing on the inner one.
    const signs = 18;
    const place = angle / std.math.tau * signs;
    const number = @floor(place);
    const across = (place - number - 0.5) * std.math.tau / signs * 0.77 / 0.115;
    const up = (reach - 0.77) / 0.115;
    if (@abs(across) < 1.1 and @abs(up) < 1.05) {
        away = @min(away, letter(across, up, @intCast(@mod(@as(i32, @intFromFloat(number)) * 5, 16))) * 0.115 - 0.007);
    }
    return white(@max(step(0.006, -0.004, away), 0.3 * bell(@max(away, 0), 0.028)) * step(1, 0.975, reach));
}

test {
    _ = @import("sprite_paint_tests.zig");
}
