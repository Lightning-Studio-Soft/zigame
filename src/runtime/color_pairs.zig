//! **What looks alike in a picture** (docs/CONTROLS.md → "Colours"): the few
//! colours most of it is made of, and which two of them somebody with one kind
//! of cone missing cannot tell apart though everybody else can. The
//! `check_colorblind` tool's eyes.
//!
//! A colour is a whole area of the picture: every shade that is hard to tell
//! from its middle, so a lit wall is one and a health bar is one. What is a
//! handful of pixels is none.
//!
//! Pure, and in the pixels' own order: the same picture has the same answer on
//! every machine.
const std = @import("std");
const color_vision = @import("color_vision.zig");

const Kind = color_vision.Kind;

/// The most colours a picture is taken apart into.
pub const max_areas = 24;
/// The least share of the picture that is an area of its own.
pub const least_share: f32 = 0.001;
/// Shades this near to an area's own colour are part of it.
const one_color: f32 = 12;
/// Two colours nearer than this are hard to tell apart, and from here on
/// everybody else sees two.
pub const alike: f32 = 10;
pub const apart: f32 = 22;

/// One colour of a picture.
pub const Area = struct {
    /// Its middle.
    color: [3]u8,
    /// How much of the picture it is, 0 to 1.
    share: f32,
    /// The middle of all its pixels, 0 to 1 across and down.
    at: [2]f32,
};

/// Two of a picture's colours that look alike to somebody.
pub const Pair = struct {
    kind: Kind,
    first: Area,
    second: Area,
    /// How far apart they are to everybody else, to them, and to them with
    /// their own option on (`color_vision.difference`).
    others: f32,
    theirs: f32,
    helped: f32,
};

/// A picture's colours, the largest first.
pub const Areas = struct {
    items: [max_areas]Area = undefined,
    count: usize = 0,

    pub fn slice(self: *const Areas) []const Area {
        return self.items[0..self.count];
    }
};

/// Shades are counted in cells of 16 steps a channel.
const cells = 16 * 16 * 16;

const Cell = struct {
    pixels: u64 = 0,
    color: [3]u64 = @splat(0),
    across: u64 = 0,
    down: u64 = 0,

    fn add(self: *Cell, other: *const Cell) void {
        self.pixels += other.pixels;
        for (&self.color, other.color) |*sum, more| sum.* += more;
        self.across += other.across;
        self.down += other.down;
    }

    fn middle(self: *const Cell) [3]u8 {
        var color: [3]u8 = undefined;
        for (&color, self.color) |*channel, sum| channel.* = @intCast((sum + self.pixels / 2) / self.pixels);
        return color;
    }
};

/// **The colours of a picture** of `width` x `height` RGBA pixels. What is
/// see-through counts as the colour it has.
pub fn areasOf(allocator: std.mem.Allocator, pixels: []const u8, width: usize, height: usize) error{OutOfMemory}!Areas {
    var areas: Areas = .{};
    const count = @min(pixels.len / 4, width *| height);
    if (count == 0) return areas;
    const table = try allocator.alloc(Cell, cells);
    defer allocator.free(table);
    @memset(table, .{});
    for (0..count) |index| {
        const color = pixels[index * 4 ..][0..3];
        const place = (@as(usize, color[0] >> 4) << 8) | (@as(usize, color[1] >> 4) << 4) | (color[2] >> 4);
        table[place].add(&.{ .pixels = 1, .color = .{ color[0], color[1], color[2] }, .across = index % width, .down = index / width });
    }
    const least: u64 = @max(1, @as(u64, @intFromFloat(least_share * @as(f32, @floatFromInt(count)))));
    while (areas.count < max_areas) {
        var largest: usize = 0;
        for (table, 0..) |*cell, place| if (cell.pixels > table[largest].pixels) {
            largest = place;
        };
        if (table[largest].pixels == 0) break;
        const seed = table[largest].middle();
        var whole: Cell = .{};
        for (table) |*cell| {
            if (cell.pixels == 0 or color_vision.difference(seed, cell.middle()) > one_color) continue;
            whole.add(cell);
            cell.* = .{};
        }
        // The next cell may still have more shades round it.
        if (whole.pixels < least) continue;
        const total: f32 = @floatFromInt(whole.pixels);
        areas.items[areas.count] = .{
            .color = whole.middle(),
            .share = total / @as(f32, @floatFromInt(count)),
            .at = .{
                (@as(f32, @floatFromInt(whole.across)) / total + 0.5) / @as(f32, @floatFromInt(width)),
                (@as(f32, @floatFromInt(whole.down)) / total + 0.5) / @as(f32, @floatFromInt(height)),
            },
        };
        areas.count += 1;
    }
    std.mem.sort(Area, areas.items[0..areas.count], {}, isLarger);
    return areas;
}

fn isLarger(_: void, first: Area, second: Area) bool {
    return first.share > second.share;
}

/// **The pairs `kind` cannot tell apart**, the plainest to everybody else
/// first; as many as `out` holds.
pub fn pairsOf(areas: []const Area, kind: Kind, out: []Pair) []Pair {
    const unchanged = color_vision.unchanged;
    const helping = color_vision.correction(switch (kind) {
        .protan => .protan,
        .deutan => .deutan,
        .tritan => .tritan,
    }, 1);
    var count: usize = 0;
    for (areas, 0..) |*first, index| {
        for (areas[index + 1 ..]) |*second| {
            const others = color_vision.difference(first.color, second.color);
            const theirs = color_vision.differenceSeen(kind, &unchanged, first.color, second.color);
            if (others < apart or theirs >= alike) continue;
            const pair: Pair = .{
                .kind = kind,
                .first = first.*,
                .second = second.*,
                .others = others,
                .theirs = theirs,
                .helped = color_vision.differenceSeen(kind, &helping, first.color, second.color),
            };
            var at = @min(count, out.len);
            while (at > 0 and out[at - 1].others < others) : (at -= 1) if (at < out.len) {
                out[at] = out[at - 1];
            };
            if (at == out.len) continue;
            out[at] = pair;
            count = @min(count + 1, out.len);
        }
    }
    return out[0..count];
}

test {
    _ = @import("color_pairs_tests.zig");
}
