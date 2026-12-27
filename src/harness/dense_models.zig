//! **The dense scene's models and pictures** (`dense_scene.zig`): thirty-six
//! made-up models a town and a forest are built of — trees, rocks, houses,
//! street furniture — and the surfaces they wear, as `.glb` files with their
//! pictures inside. Shaped like real exports rather than like test cubes:
//! several materials per model, UV seams, thousands of triangles in the order
//! a modelling tool writes them (ring by ring, part by part).
//!
//! Core tier and deterministic: the same kind and seed are the same bytes.
const std = @import("std");
const glb_writer = @import("../assets/glb_writer.zig");
const png = @import("../image/png.zig");

const Allocator = std.mem.Allocator;
const tau = std.math.tau;

/// Every picture a project gets is this many pixels square.
pub const texture_size: u32 = 1024;

/// What a surface is made of: its colours and its relief.
pub const Surface = enum {
    bark,
    leaves,
    needles,
    stone,
    plaster,
    tiles,
    brick,
    wood,
    metal,
    grass,

    /// Metres one repeat of the picture covers.
    fn metres(self: Surface) f32 {
        return switch (self) {
            .bark, .metal => 1.0,
            .leaves, .needles => 2.0,
            .stone, .plaster, .brick, .wood, .tiles => 2.5,
            .grass => 6.0,
        };
    }
};

pub const Family = enum { broadleaf, conifer, rock, house, barrel, lamp, column, statue, well, crate, fence, haystack };

/// The thirty-six models: their family and the seed that makes each its own.
pub const models = blk: {
    const counts = [_]struct { Family, u32 }{
        .{ .broadleaf, 6 }, .{ .conifer, 5 }, .{ .rock, 7 }, .{ .house, 7 }, .{ .barrel, 2 }, .{ .lamp, 1 },
        .{ .column, 1 },    .{ .statue, 2 },  .{ .well, 1 }, .{ .crate, 2 }, .{ .fence, 1 },  .{ .haystack, 1 },
    };
    var total: usize = 0;
    for (counts) |entry| total += entry[1];
    var list: [total]Entry = undefined;
    var at: usize = 0;
    for (counts) |entry| {
        for (0..entry[1]) |index| {
            list[at] = .{ .family = entry[0], .index = index + 1, .seed = @intCast(at * 7919 + 17) };
            at += 1;
        }
    }
    break :blk list;
};

pub const Entry = struct {
    family: Family,
    /// 1 for the family's first.
    index: u32,
    seed: u32,

    /// `tree_broadleaf_3.glb`'s stem. Caller frees.
    pub fn name(self: Entry, allocator: Allocator) error{OutOfMemory}![]u8 {
        return std.fmt.allocPrint(allocator, "{s}_{d}", .{ @tagName(self.family), self.index });
    }
};

// ─── Noise ─────────────────────────────────────────────────────────────────

fn hash(x: i32, y: i32, z: i32, seed: u32) f32 {
    var h: u32 = seed ^ 0x9e3779b9;
    inline for (.{ x, y, z }) |value| {
        h ^= @bitCast(value);
        h *%= 0x85ebca6b;
        h ^= h >> 13;
        h *%= 0xc2b2ae35;
        h ^= h >> 16;
    }
    return @as(f32, @floatFromInt(h & 0xffffff)) / 16777215.0;
}

fn smooth(t: f32) f32 {
    return t * t * (3 - 2 * t);
}

/// Value noise in 0..1, three axes; `wrap` > 0 repeats x and y every `wrap` cells.
fn noise(p: [3]f32, seed: u32, wrap: i32) f32 {
    var cell: [3]i32 = undefined;
    var t: [3]f32 = undefined;
    for (p, 0..) |value, axis| {
        const floor = @floor(value);
        cell[axis] = @intFromFloat(floor);
        t[axis] = smooth(value - floor);
    }
    var sum: f32 = 0;
    for (0..8) |corner| {
        var at = cell;
        var weight: f32 = 1;
        for (0..3) |axis| {
            const high = (corner >> @intCast(axis)) & 1 == 1;
            if (high) at[axis] += 1;
            weight *= if (high) t[axis] else 1 - t[axis];
            if (wrap > 0 and axis < 2) at[axis] = @mod(at[axis], wrap);
        }
        sum += weight * hash(at[0], at[1], at[2], seed);
    }
    return sum;
}

fn fbm(p: [3]f32, octaves: u32, seed: u32, wrap: i32) f32 {
    var sum: f32 = 0;
    var weight: f32 = 0.5;
    var q = p;
    var period = wrap;
    for (0..octaves) |octave| {
        sum += weight * noise(q, seed +% @as(u32, @intCast(octave)) *% 101, period);
        weight *= 0.5;
        for (&q) |*value| value.* *= 2;
        period *= 2;
    }
    return sum;
}

// ─── Surfaces ──────────────────────────────────────────────────────────────

/// One texel of a surface: its colour (sRGB 0..1), height (0..1) and roughness.
const Texel = struct { color: [3]f32, height: f32, roughness: f32 };

fn mix(a: [3]f32, b: [3]f32, t: f32) [3]f32 {
    var out: [3]f32 = undefined;
    for (&out, a, b) |*value, left, right| value.* = left + (right - left) * std.math.clamp(t, 0, 1);
    return out;
}

/// The surface at `u`, `v` (0..1, repeating).
fn texelAt(surface: Surface, u: f32, v: f32, seed: u32) Texel {
    const fine = fbm(.{ u * 64, v * 64, 0.5 }, 3, seed +% 5, 64);
    switch (surface) {
        .bark => {
            const streak = fbm(.{ u * 24, v * 4, 1.5 }, 5, seed, 0);
            const wrapped = fbm(.{ u * 16, v * 16, 2.5 }, 4, seed, 16);
            const ridge = @abs(@sin(u * tau * 12 + wrapped * 6));
            return .{ .color = mix(.{ 0.22, 0.15, 0.1 }, .{ 0.52, 0.4, 0.29 }, ridge * 0.6 + streak * 0.3 + fine * 0.2), .height = ridge * 0.8 + fine * 0.2, .roughness = 0.9 };
        },
        .leaves, .needles => {
            const clump = fbm(.{ u * 16, v * 16, 0.5 }, 5, seed, 16);
            const speck = noise(.{ u * 128, v * 128, 3.5 }, seed +% 3, 128);
            const dark: [3]f32 = if (surface == .leaves) .{ 0.12, 0.22, 0.06 } else .{ 0.05, 0.16, 0.1 };
            const light: [3]f32 = if (surface == .leaves) .{ 0.5, 0.62, 0.2 } else .{ 0.25, 0.42, 0.26 };
            return .{ .color = mix(dark, light, clump * 0.7 + speck * 0.45 - 0.1), .height = speck, .roughness = 0.75 };
        },
        .stone => {
            const large = fbm(.{ u * 8, v * 8, 0.5 }, 6, seed, 8);
            const crack = @abs(fbm(.{ u * 8, v * 8, 9.5 }, 4, seed +% 9, 8) - 0.47) * 14;
            const open = std.math.clamp(crack, 0, 1);
            return .{ .color = mix(.{ 0.2, 0.19, 0.18 }, mix(.{ 0.45, 0.43, 0.41 }, .{ 0.68, 0.65, 0.6 }, large), 0.35 + 0.65 * open + (fine - 0.5) * 0.3), .height = open * 0.6 + large * 0.4, .roughness = 0.8 };
        },
        .plaster => {
            const large = fbm(.{ u * 4, v * 4, 0.5 }, 6, seed, 4);
            return .{ .color = mix(.{ 0.74, 0.66, 0.53 }, .{ 0.93, 0.88, 0.78 }, large * 1.2 - 0.1 + (fine - 0.5) * 0.15), .height = large * 0.5 + fine * 0.5, .roughness = 0.95 };
        },
        .tiles, .brick => {
            const rows: f32 = if (surface == .tiles) 12 else 20;
            const columns: f32 = if (surface == .tiles) 8 else 10;
            const row = @floor(v * rows);
            const shifted = u * columns + (if (@mod(row, 2) == 1) @as(f32, 0.5) else 0);
            const column = @mod(@floor(shifted), columns);
            const x = shifted - @floor(shifted);
            const y = v * rows - row;
            const edge = @min(@min(x, 1 - x) * (rows / columns), @min(y, 1 - y));
            const joint = std.math.clamp(edge * 14, 0, 1);
            const shade = hash(@intFromFloat(column), @intFromFloat(row), 7, seed);
            const face = mix(.{ 0.45, 0.17, 0.11 }, .{ 0.73, 0.38, 0.25 }, shade * 0.8 + (fine - 0.5) * 0.5);
            return .{ .color = mix(.{ 0.55, 0.52, 0.48 }, face, joint), .height = joint * 0.8 + fine * 0.2, .roughness = 0.85 };
        },
        .wood => {
            const plank = @floor(u * 8);
            const x = u * 8 - plank;
            const gap = std.math.clamp(@min(x, 1 - x) * 40, 0, 1);
            const shade = hash(@intFromFloat(plank), 3, 1, seed);
            const grain = fbm(.{ u * 64, v * 4, shade * 50 }, 4, seed, 0) * 0.6 + fbm(.{ u * 64, v * 64, 4.5 }, 2, seed, 64) * 0.4;
            return .{ .color = mix(.{ 0.12, 0.08, 0.05 }, mix(.{ 0.36, 0.24, 0.14 }, .{ 0.62, 0.45, 0.28 }, grain + shade * 0.3 - 0.1), gap), .height = gap * 0.7 + grain * 0.3, .roughness = 0.7 };
        },
        .metal => {
            const rust = std.math.clamp((fbm(.{ u * 8, v * 8, 0.5 }, 6, seed, 8) - 0.5) * 8, 0, 1);
            return .{ .color = mix(.{ 0.22, 0.23, 0.25 }, .{ 0.42, 0.25, 0.14 }, rust * 0.8 + (fine - 0.5) * 0.3), .height = 1 - rust * fine, .roughness = 0.35 + rust * 0.5 };
        },
        .grass => {
            const patch = fbm(.{ u * 8, v * 8, 0.5 }, 6, seed, 8);
            const blade = noise(.{ u * 256, v * 128, 2.5 }, seed +% 4, 0) * 0.5 + fine * 0.5;
            return .{ .color = mix(mix(.{ 0.13, 0.2, 0.06 }, .{ 0.4, 0.5, 0.17 }, blade), .{ 0.42, 0.35, 0.22 }, (patch - 0.55) * 4), .height = blade, .roughness = 0.95 };
        },
    }
}

pub const Map = enum { color, normal, metallic_roughness };

fn byte(value: f32) u8 {
    return @intFromFloat(std.math.clamp(value * 255 + 0.5, 0, 255));
}

/// One map of a surface as a `size`² PNG. Caller frees.
pub fn picture(allocator: Allocator, surface: Surface, map: Map, seed: u32, size: u32) error{ OutOfMemory, EncodeFailed }![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, size) * size * 4);
    defer allocator.free(pixels);
    const step = 1.0 / @as(f32, @floatFromInt(size));
    for (0..size) |y| {
        for (0..size) |x| {
            const u = (@as(f32, @floatFromInt(x)) + 0.5) * step;
            const v = (@as(f32, @floatFromInt(y)) + 0.5) * step;
            const here = texelAt(surface, u, v, seed);
            const out = pixels[(y * size + x) * 4 ..][0..4];
            out[3] = 255;
            switch (map) {
                .color => for (out[0..3], here.color) |*slot, value| {
                    slot.* = byte(value);
                },
                .normal => {
                    const right = texelAt(surface, u + step, v, seed).height;
                    const below = texelAt(surface, u, v + step, seed).height;
                    const dx = (here.height - right) * 3;
                    const dy = (here.height - below) * -3;
                    const scale = 0.5 / @sqrt(dx * dx + dy * dy + 1);
                    out[0] = byte(0.5 + dx * scale);
                    out[1] = byte(0.5 + dy * scale);
                    out[2] = byte(0.5 + scale);
                },
                .metallic_roughness => {
                    out[0] = 255;
                    out[1] = byte(here.roughness);
                    out[2] = if (surface == .metal) byte(1.2 - here.roughness) else 0;
                },
            }
        }
    }
    return png.encodeRgbaOptions(allocator, size, size, pixels, .{ .compression = .fastest }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.EncodeFailed,
    };
}

// ─── Shapes ────────────────────────────────────────────────────────────────

/// Triangles of one material being collected.
const Part = struct {
    arena: Allocator,
    surface: Surface,
    positions: std.ArrayList([3]f32) = .empty,
    normals: std.ArrayList([3]f32) = .empty,
    uvs: std.ArrayList([2]f32) = .empty,
    indices: std.ArrayList(u32) = .empty,

    fn vertex(self: *Part, position: [3]f32, normal: [3]f32, uv: [2]f32) error{OutOfMemory}!u32 {
        try self.positions.append(self.arena, position);
        try self.normals.append(self.arena, normalized(normal));
        try self.uvs.append(self.arena, uv);
        return @intCast(self.positions.items.len - 1);
    }

    /// The quads of a `columns` × `rows` grid of vertices starting at `first`.
    fn grid(self: *Part, first: u32, columns: u32, rows: u32) error{OutOfMemory}!void {
        for (0..rows) |row_index| {
            for (0..columns) |column_index| {
                const row: u32 = @intCast(row_index);
                const column: u32 = @intCast(column_index);
                const a = first + row * (columns + 1) + column;
                const b = a + 1;
                const c = a + columns + 1;
                const d = c + 1;
                inline for (.{ .{ a, c, b }, .{ b, c, d } }) |triangle| {
                    const p = [3][3]f32{ self.positions.items[triangle[0]], self.positions.items[triangle[1]], self.positions.items[triangle[2]] };
                    if (length(cross(sub(p[1], p[0]), sub(p[2], p[0]))) > 1e-9) try self.indices.appendSlice(self.arena, &triangle);
                }
            }
        }
    }

    /// A surface of revolution around `base`'s y axis: `profile` is (radius,
    /// height) from top to bottom; `flutes` presses that many grooves into it.
    fn lathe(self: *Part, base: [3]f32, profile: []const [2]f32, segments: u32, flutes: f32) error{OutOfMemory}!void {
        const first: u32 = @intCast(self.positions.items.len);
        const metres = self.surface.metres();
        var travelled: f32 = 0;
        for (profile, 0..) |ring, index| {
            const before = profile[index -| 1];
            const after = profile[@min(index + 1, profile.len - 1)];
            if (index > 0) travelled += @sqrt((ring[0] - before[0]) * (ring[0] - before[0]) + (ring[1] - before[1]) * (ring[1] - before[1]));
            const slope = [2]f32{ before[1] - after[1], after[0] - before[0] };
            for (0..segments + 1) |segment| {
                const turn = @as(f32, @floatFromInt(segment)) / @as(f32, @floatFromInt(segments));
                const angle = turn * tau;
                const groove = 1 - 0.06 * (if (flutes > 0) @abs(@sin(angle * flutes * 0.5)) else 0);
                const x = @cos(angle);
                const z = -@sin(angle);
                _ = try self.vertex(
                    .{ base[0] + x * ring[0] * groove, base[1] + ring[1], base[2] + z * ring[0] * groove },
                    .{ x * slope[0], slope[1], z * slope[0] },
                    .{ turn * @max(1, @round(ring[0] * tau / metres)), travelled / metres },
                );
            }
        }
        try self.grid(first, segments, @intCast(profile.len - 1));
    }

    /// A ball pushed in and out by noise: a crown of leaves, a boulder.
    fn blob(self: *Part, center: [3]f32, radius: [3]f32, columns: u32, rows: u32, roughness: f32, frequency: f32, seed: u32) error{OutOfMemory}!void {
        const first: u32 = @intCast(self.positions.items.len);
        const metres = self.surface.metres();
        for (0..rows + 1) |row| {
            for (0..columns + 1) |column| {
                const turn = @as(f32, @floatFromInt(column)) / @as(f32, @floatFromInt(columns));
                const drop = @as(f32, @floatFromInt(row)) / @as(f32, @floatFromInt(rows));
                const position = blobPoint(center, radius, turn, drop, roughness, frequency, seed);
                const along = sub(blobPoint(center, radius, turn + 0.01, drop, roughness, frequency, seed), blobPoint(center, radius, turn - 0.01, drop, roughness, frequency, seed));
                const down = sub(blobPoint(center, radius, turn, @min(drop + 0.01, 1), roughness, frequency, seed), blobPoint(center, radius, turn, @max(drop - 0.01, 0), roughness, frequency, seed));
                var normal = cross(down, along);
                if (length(normal) < 1e-7) normal = sub(position, center);
                _ = try self.vertex(position, normal, .{ turn * @max(1, @round(radius[0] * tau / metres)), drop * @max(1, @round(radius[1] * tau * 0.5 / metres)) });
            }
        }
        try self.grid(first, columns, rows);
    }

    /// A tapering branch or post from `from` to `to`.
    fn tube(self: *Part, from: [3]f32, to: [3]f32, radius_from: f32, radius_to: f32, segments: u32, rings: u32) error{OutOfMemory}!void {
        const first: u32 = @intCast(self.positions.items.len);
        const axis = normalized(sub(to, from));
        const helper: [3]f32 = if (@abs(axis[1]) < 0.9) .{ 0, 1, 0 } else .{ 1, 0, 0 };
        const side = normalized(cross(helper, axis));
        const front = cross(axis, side);
        const reach = length(sub(to, from));
        const metres = self.surface.metres();
        for (0..rings + 1) |ring| {
            // From the far end down, so the grid faces outwards.
            const t = 1 - @as(f32, @floatFromInt(ring)) / @as(f32, @floatFromInt(rings));
            const radius = radius_from + (radius_to - radius_from) * t;
            for (0..segments + 1) |segment| {
                const turn = @as(f32, @floatFromInt(segment)) / @as(f32, @floatFromInt(segments));
                const out = add(scaled(side, @cos(turn * tau)), scaled(front, @sin(turn * tau)));
                _ = try self.vertex(add(add(from, scaled(axis, reach * t)), scaled(out, radius)), out, .{ turn * @max(1, @round(radius_from * tau / metres)), t * reach / metres });
            }
        }
        try self.grid(first, segments, rings);
    }

    /// A box of six flat faces, turned by `yaw` and leaned by `pitch` about x.
    fn box(self: *Part, center: [3]f32, half: [3]f32, pitch: f32) error{OutOfMemory}!void {
        const metres = self.surface.metres();
        for (0..6) |face| {
            const axis = face / 2;
            const sign: f32 = if (face % 2 == 0) 1 else -1;
            const u_axis = (axis + 1) % 3;
            const v_axis = (axis + 2) % 3;
            const first: u32 = @intCast(self.positions.items.len);
            for (0..4) |corner| {
                const cu: f32 = if (corner & 1 == 1) 1 else -1;
                const cv: f32 = if (corner & 2 == 2) 1 else -1;
                var offset: [3]f32 = undefined;
                offset[axis] = sign * half[axis];
                offset[u_axis] = cu * half[u_axis];
                offset[v_axis] = cv * half[v_axis];
                var normal: [3]f32 = .{ 0, 0, 0 };
                normal[axis] = sign;
                _ = try self.vertex(add(center, leaned(offset, pitch)), leaned(normal, pitch), .{ (center[u_axis] + offset[u_axis]) / metres, (center[v_axis] + offset[v_axis]) / metres });
            }
            const order: [6]u32 = if (sign > 0) .{ 0, 1, 3, 0, 3, 2 } else .{ 0, 3, 1, 0, 2, 3 };
            for (order) |corner| try self.indices.append(self.arena, first + corner);
        }
    }
};

fn leaned(p: [3]f32, pitch: f32) [3]f32 {
    const c = @cos(pitch);
    const s = @sin(pitch);
    return .{ p[0], p[1] * c - p[2] * s, p[1] * s + p[2] * c };
}

fn blobPoint(center: [3]f32, radius: [3]f32, turn: f32, drop: f32, roughness: f32, frequency: f32, seed: u32) [3]f32 {
    const angle = turn * tau;
    const ring = @sin(drop * std.math.pi);
    const unit = [3]f32{ @cos(angle) * ring, @cos(drop * std.math.pi), -@sin(angle) * ring };
    const push = 1 + roughness * 2 * (fbm(.{ unit[0] * frequency + 31, unit[1] * frequency + 17, unit[2] * frequency + 53 }, 4, seed, 0) - 0.47);
    return .{ center[0] + unit[0] * radius[0] * push, center[1] + unit[1] * radius[1] * push, center[2] + unit[2] * radius[2] * push };
}

fn add(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}
fn sub(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}
fn scaled(a: [3]f32, s: f32) [3]f32 {
    return .{ a[0] * s, a[1] * s, a[2] * s };
}
fn cross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn length(a: [3]f32) f32 {
    return @sqrt(a[0] * a[0] + a[1] * a[1] + a[2] * a[2]);
}
fn normalized(a: [3]f32) [3]f32 {
    const size = length(a);
    return if (size > 1e-12) scaled(a, 1 / size) else .{ 0, 1, 0 };
}

// ─── Models ────────────────────────────────────────────────────────────────

const Maker = struct {
    arena: Allocator,
    random: std.Random,
    seed: u32,
    parts: std.ArrayList(Part) = .empty,

    fn part(self: *Maker, surface: Surface) error{OutOfMemory}!*Part {
        for (self.parts.items) |*existing| if (existing.surface == surface) return existing;
        try self.parts.append(self.arena, .{ .arena = self.arena, .surface = surface });
        return &self.parts.items[self.parts.items.len - 1];
    }

    fn between(self: *Maker, low: f32, high: f32) f32 {
        return low + (high - low) * self.random.float(f32);
    }

    fn make(self: *Maker, family: Family) error{OutOfMemory}!void {
        // Reserved, so a part pointer stays valid while the next is made.
        try self.parts.ensureTotalCapacity(self.arena, 8);
        switch (family) {
            .broadleaf => {
                const tall = self.between(2.2, 3.6);
                const bark = try self.part(.bark);
                const leaves = try self.part(.leaves);
                try bark.tube(.{ 0, -0.2, 0 }, .{ self.between(-0.2, 0.2), tall, self.between(-0.2, 0.2) }, 0.32, 0.18, 18, 12);
                for (0..7) |index| {
                    const angle = @as(f32, @floatFromInt(index)) * 2.4 + self.between(-0.3, 0.3);
                    const out = if (index == 0) 0 else self.between(0.9, 1.6);
                    const tip = [3]f32{ @cos(angle) * out, tall + self.between(0.6, 1.6), @sin(angle) * out };
                    try bark.tube(.{ 0, tall * 0.8, 0 }, tip, 0.12, 0.05, 10, 6);
                    const size = self.between(0.9, 1.4);
                    try leaves.blob(tip, .{ size, size * 0.8, size }, 30, 20, 0.35, 3.5, self.seed +% @as(u32, @intCast(index)));
                }
            },
            .conifer => {
                const tall = self.between(5, 8);
                try (try self.part(.bark)).tube(.{ 0, -0.2, 0 }, .{ 0, tall * 0.9, 0 }, 0.22, 0.04, 14, 14);
                const needles = try self.part(.needles);
                for (0..7) |index| {
                    const t = @as(f32, @floatFromInt(index)) / 7.0;
                    const wide = (1 - t) * tall * 0.26 + 0.2;
                    try needles.blob(.{ 0, tall * (0.22 + t * 0.75), 0 }, .{ wide, tall * 0.11, wide }, 36, 12, 0.5, 5, self.seed +% @as(u32, @intCast(index)));
                }
            },
            .rock => {
                const size = self.between(0.5, 1.6);
                try (try self.part(.stone)).blob(.{ 0, size * 0.35, 0 }, .{ size, size * self.between(0.55, 0.8), size * self.between(0.7, 1.1) }, 64, 44, 0.45, 2.2, self.seed);
            },
            .house => {
                const half = [3]f32{ self.between(3, 4.5), self.between(2.4, 3.4), self.between(3.5, 5) };
                const walls = try self.part(if (self.seed % 2 == 0) .plaster else .brick);
                const wood = try self.part(.wood);
                const tiles = try self.part(.tiles);
                try walls.box(.{ 0, half[1], 0 }, half, 0);
                try walls.box(.{ half[0] * 0.5, half[1] * 2 + 1.6, 0 }, .{ 0.4, 1.5, 0.4 }, 0);
                // Windows and doors: a frame, two bars and a sill each.
                for (0..4) |side| {
                    for (0..6) |slot| {
                        const along = (@as(f32, @floatFromInt(slot % 3)) - 1) * (if (side < 2) half[0] else half[2]) * 0.6;
                        const up: f32 = if (slot < 3) 1.3 else half[1] * 2 - 1.2;
                        const out: f32 = if (side % 2 == 0) 1 else -1;
                        const pieces = [_][4]f32{ .{ -0.5, 0, 0.06, 0.7 }, .{ 0.5, 0, 0.06, 0.7 }, .{ 0, 0.65, 0.56, 0.06 }, .{ 0, -0.65, 0.65, 0.06 }, .{ 0, 0, 0.03, 0.62 }, .{ 0, 0, 0.5, 0.03 } };
                        for (pieces) |piece| {
                            if (side < 2) {
                                try wood.box(.{ along + piece[0], up + piece[1], out * half[2] }, .{ piece[2], piece[3], 0.08 }, 0);
                            } else {
                                try wood.box(.{ out * half[0], up + piece[1], along + piece[0] }, .{ 0.08, piece[3], piece[2] }, 0);
                            }
                        }
                    }
                }
                // The roof: two slopes of separate tiles over a ridge.
                const rise = half[0] * 0.7;
                const slope = @sqrt(half[0] * half[0] + rise * rise) + 0.4;
                for (0..2) |side| {
                    const out: f32 = if (side == 0) 1 else -1;
                    for (0..14) |row| {
                        for (0..22) |column| {
                            const down = (@as(f32, @floatFromInt(row)) + 0.5) / 14.0;
                            const along = ((@as(f32, @floatFromInt(column)) + 0.5) / 22.0 * 2 - 1) * (half[2] + 0.4);
                            const center = [3]f32{ out * down * slope * half[0] / @sqrt(half[0] * half[0] + rise * rise), half[1] * 2 + rise - down * slope * rise / @sqrt(half[0] * half[0] + rise * rise) + 0.08, along };
                            try roofTile(tiles, center, .{ slope / 26, 0.05, (half[2] + 0.4) / 23 }, out * std.math.atan(rise / half[0]));
                        }
                    }
                }
                // The gables under it.
                for ([_]f32{ 1, -1 }) |out| {
                    const first = try walls.vertex(.{ -half[0], half[1] * 2, out * half[2] }, .{ 0, 0, out }, .{ 0, 0 });
                    _ = try walls.vertex(.{ half[0], half[1] * 2, out * half[2] }, .{ 0, 0, out }, .{ half[0] * 0.8, 0 });
                    _ = try walls.vertex(.{ 0, half[1] * 2 + rise, out * half[2] }, .{ 0, 0, out }, .{ half[0] * 0.4, rise * 0.4 });
                    const order: [3]u32 = if (out > 0) .{ 0, 1, 2 } else .{ 0, 2, 1 };
                    for (order) |corner| try walls.indices.append(self.arena, first + corner);
                }
            },
            .barrel => {
                const wood = try self.part(.wood);
                const metal = try self.part(.metal);
                var profile: [26][2]f32 = undefined;
                for (&profile, 0..) |*ring, index| {
                    const t = @as(f32, @floatFromInt(index)) / 25.0;
                    ring.* = .{ 0.32 + 0.1 * @sin(t * std.math.pi), 0.95 * (1 - t) };
                }
                try wood.lathe(.{ 0, 0, 0 }, &profile, 40, 20);
                try wood.lathe(.{ 0, 0, 0 }, &.{ .{ 0, 0.93 }, .{ 0.16, 0.93 }, .{ 0.32, 0.93 } }, 40, 0);
                for ([_]f32{ 0.15, 0.42, 0.6, 0.85 }) |up| try metal.lathe(.{ 0, up, 0 }, &.{ .{ 0.4, 0.03 }, .{ 0.43, 0.03 }, .{ 0.43, -0.03 }, .{ 0.4, -0.03 } }, 40, 0);
            },
            .lamp => {
                const metal = try self.part(.metal);
                var profile: [40][2]f32 = undefined;
                for (&profile, 0..) |*ring, index| {
                    const t = @as(f32, @floatFromInt(index)) / 39.0;
                    ring.* = .{ 0.05 + 0.12 * t * t * t + 0.02 * @abs(@sin(t * 22)), 3.4 * (1 - t) };
                }
                try metal.lathe(.{ 0, 0, 0 }, &profile, 24, 0);
                try metal.lathe(.{ 0, 3.4, 0 }, &.{ .{ 0, 0.75 }, .{ 0.1, 0.68 }, .{ 0.28, 0.55 }, .{ 0.3, 0.5 }, .{ 0.18, 0 }, .{ 0, 0 } }, 24, 0);
                for (0..4) |side| {
                    const angle = @as(f32, @floatFromInt(side)) * tau / 4;
                    try metal.tube(.{ 0, 3.0, 0 }, .{ @cos(angle) * 0.4, 3.25, @sin(angle) * 0.4 }, 0.03, 0.02, 8, 6);
                }
            },
            .column => {
                const stone = try self.part(.stone);
                var profile: [48][2]f32 = undefined;
                for (&profile, 0..) |*ring, index| {
                    const t = @as(f32, @floatFromInt(index)) / 47.0;
                    const flare: f32 = if (t < 0.08 or t > 0.92) 0.12 else 0;
                    ring.* = .{ 0.4 + 0.05 * t + flare, 4.2 * (1 - t) };
                }
                try stone.lathe(.{ 0, 0, 0 }, &profile, 72, 18);
                try stone.lathe(.{ 0, 0, 0 }, &.{ .{ 0, 4.2 }, .{ 0.52, 4.2 } }, 72, 18);
            },
            .statue => {
                const stone = try self.part(.stone);
                try stone.box(.{ 0, 0.5, 0 }, .{ 0.7, 0.5, 0.7 }, 0);
                const limbs = [_]struct { [3]f32, [3]f32 }{
                    .{ .{ 0, 2.0, 0 }, .{ 0.42, 0.6, 0.28 } },       .{ .{ 0, 2.85, 0 }, .{ 0.22, 0.28, 0.24 } },
                    .{ .{ -0.2, 1.35, 0 }, .{ 0.17, 0.5, 0.18 } },   .{ .{ 0.2, 1.35, 0.1 }, .{ 0.17, 0.5, 0.18 } },
                    .{ .{ -0.5, 2.1, 0.1 }, .{ 0.13, 0.48, 0.13 } }, .{ .{ 0.52, 2.4, 0.2 }, .{ 0.13, 0.5, 0.14 } },
                };
                for (limbs, 0..) |limb, index| try stone.blob(limb[0], limb[1], 40, 28, 0.3, 3, self.seed +% @as(u32, @intCast(index)));
            },
            .well => {
                const stone = try self.part(.stone);
                const wood = try self.part(.wood);
                for (0..4) |row| {
                    for (0..14) |slot| {
                        const angle = (@as(f32, @floatFromInt(slot)) + @as(f32, @floatFromInt(row % 2)) * 0.5) / 14.0 * tau;
                        try stone.blob(.{ @cos(angle) * 0.95, 0.12 + @as(f32, @floatFromInt(row)) * 0.22, @sin(angle) * 0.95 }, .{ 0.22, 0.13, 0.22 }, 12, 8, 0.3, 2, self.seed +% @as(u32, @intCast(row * 14 + slot)));
                    }
                }
                for ([_]f32{ -0.9, 0.9 }) |x| try wood.box(.{ x, 1.2, 0 }, .{ 0.07, 1.2, 0.07 }, 0);
                try wood.tube(.{ -1, 2.2, 0 }, .{ 1, 2.2, 0 }, 0.08, 0.08, 14, 4);
                for (0..12) |slot| try wood.box(.{ (@as(f32, @floatFromInt(slot)) - 5.5) * 0.2, 2.6, 0.35 }, .{ 0.095, 0.02, 0.5 }, 0.6);
            },
            .crate => {
                const wood = try self.part(.wood);
                const size = self.between(0.35, 0.55);
                try wood.box(.{ 0, size, 0 }, .{ size * 0.92, size * 0.92, size * 0.92 }, 0);
                for (0..3) |axis| {
                    for (0..4) |edge| {
                        var center = [3]f32{ 0, size, 0 };
                        var half = [3]f32{ 0.05, 0.05, 0.05 };
                        half[axis] = size;
                        center[(axis + 1) % 3] += if (edge & 1 == 0) size - 0.05 else 0.05 - size;
                        center[(axis + 2) % 3] += if (edge & 2 == 0) size - 0.05 else 0.05 - size;
                        try wood.box(center, half, 0);
                    }
                }
            },
            .fence => {
                const wood = try self.part(.wood);
                for (0..9) |slot| try wood.tube(.{ @as(f32, @floatFromInt(slot)) * 0.35 - 1.4, -0.1, 0 }, .{ @as(f32, @floatFromInt(slot)) * 0.35 - 1.4, 1.1 + self.between(-0.08, 0.08), 0 }, 0.06, 0.04, 10, 6);
                for ([_]f32{ 0.35, 0.8 }) |up| try wood.box(.{ 0, up, 0.07 }, .{ 1.6, 0.05, 0.025 }, 0);
            },
            .haystack => try (try self.part(.wood)).blob(.{ 0, 0.7, 0 }, .{ 1.2, 1.0, 1.2 }, 56, 36, 0.2, 6, self.seed),
        }
    }
};

/// A roof tile: a flat box leaned about z.
fn roofTile(part: *Part, center: [3]f32, half: [3]f32, roll: f32) error{OutOfMemory}!void {
    const first = part.positions.items.len;
    try part.box(center, half, 0);
    const c = @cos(-roll);
    const s = @sin(-roll);
    for (part.positions.items[first..], part.normals.items[first..]) |*position, *normal| {
        const local = sub(position.*, center);
        position.* = add(center, .{ local[0] * c - local[1] * s, local[0] * s + local[1] * c, local[2] });
        // From a copy: an initialiser is written in place, so the second number would read the new first.
        const straight = normal.*;
        normal.* = .{ straight[0] * c - straight[1] * s, straight[0] * s + straight[1] * c, straight[2] };
    }
}

/// Model `entry` as a `.glb`, its pictures (`size`²) inside. Caller frees.
pub fn glb(allocator: Allocator, entry: Entry, size: u32) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(entry.seed);
    var maker = Maker{ .arena = arena, .random = prng.random(), .seed = entry.seed };
    try maker.make(entry.family);

    const parts = maker.parts.items;
    const primitives = try arena.alloc(glb_writer.Primitive, parts.len);
    const materials = try arena.alloc(glb_writer.Material, parts.len);
    const images = try arena.alloc(glb_writer.Image, parts.len);
    for (parts, primitives, materials, images, 0..) |*part, *primitive, *material, *image, index| {
        primitive.* = .{ .positions = part.positions.items, .normals = part.normals.items, .uvs = part.uvs.items, .indices = part.indices.items, .material = @intCast(index) };
        material.* = .{ .name = @tagName(part.surface), .base_color_image = @intCast(index), .roughness = if (part.surface == .metal) 0.5 else 0.9, .metallic = if (part.surface == .metal) 0.7 else 0 };
        image.* = .{ .name = @tagName(part.surface), .source = .{ .embedded = .{ .mime = "image/png", .bytes = try picture(arena, part.surface, .color, entry.seed, size) } } };
    }
    const model_name = try entry.name(arena);
    return glb_writer.encode(allocator, &.{
        .nodes = &.{.{ .name = model_name, .mesh = 0 }},
        .roots = &.{0},
        .meshes = &.{.{ .name = model_name, .primitives = primitives }},
        .images = images,
        .materials = materials,
    });
}
