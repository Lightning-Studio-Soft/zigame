//! The longest hair near a place of a coat's length map, level by level: how high the coat stands around it, and so where the light on
//! its way to a hair meets it (`fur_outside` in `fur_light.wgsl`). They are the levels under the shape map on the card.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// The part of a map that changed, in texels: from `left`, `top` up to `right`, `bottom`.
pub const Rect = struct {
    left: u32,
    top: u32,
    right: u32,
    bottom: u32,

    pub const none: Rect = .{ .left = std.math.maxInt(u32), .top = std.math.maxInt(u32), .right = 0, .bottom = 0 };

    pub fn isNone(self: Rect) bool {
        return self.left >= self.right or self.top >= self.bottom;
    }

    pub fn with(self: Rect, other: Rect) Rect {
        return .{ .left = @min(self.left, other.left), .top = @min(self.top, other.top), .right = @max(self.right, other.right), .bottom = @max(self.bottom, other.bottom) };
    }
};

pub const Longest = struct {
    allocator: Allocator,
    /// The size of the map itself, which is not kept.
    width: u32,
    height: u32,
    /// `levels[0]` is the map's level 1, and so on down to one texel.
    levels: [max_levels][]u8 = undefined,
    count: u5 = 0,

    pub const max_levels = 13;

    /// From the map's RGBA8, whose alpha is the length.
    pub fn init(allocator: Allocator, width: u32, height: u32, rgba: []const [4]u8) Allocator.Error!Longest {
        std.debug.assert(rgba.len == @as(usize, width) * height);
        var self: Longest = .{ .allocator = allocator, .width = width, .height = height };
        errdefer self.deinit();
        while (self.count < max_levels) {
            const before = self.sizeOf(self.count);
            if (before[0] == 1 and before[1] == 1) break;
            const size = self.sizeOf(self.count + 1);
            self.levels[self.count] = try allocator.alloc(u8, @as(usize, size[0]) * size[1]);
            self.count += 1;
        }
        const whole: Rect = .{ .left = 0, .top = 0, .right = width, .bottom = height };
        self.change(whole, rgba, width);
        self.renew(whole);
        return self;
    }

    pub fn deinit(self: *Longest) void {
        for (self.levels[0..self.count]) |level| self.allocator.free(level);
        self.* = undefined;
    }

    pub fn sizeOf(self: *const Longest, level: u5) [2]u32 {
        return .{ @max(self.width >> level, 1), @max(self.height >> level, 1) };
    }

    pub fn byteCount(self: *const Longest) u64 {
        var bytes: u64 = 0;
        for (self.levels[0..self.count]) |level| bytes += level.len;
        return bytes;
    }

    /// Which texels of `level` the texels of `rect` of the map itself are under.
    pub fn under(self: *const Longest, rect: Rect, level: u5) Rect {
        const size = self.sizeOf(level);
        return .{
            .left = @min(rect.left >> level, size[0] - 1),
            .top = @min(rect.top >> level, size[1] - 1),
            .right = @min(((rect.right - 1) >> level) + 1, size[0]),
            .bottom = @min(((rect.bottom - 1) >> level) + 1, size[1]),
        };
    }

    /// Texels of the map changed: `pixels` are those of `rect`, `row` to a row. Its corner is even, and so is its size but at the map's
    /// edge. `renew` then does the levels above.
    pub fn change(self: *Longest, rect: Rect, pixels: []const [4]u8, row: usize) void {
        if (self.count == 0) return;
        const size = self.sizeOf(1);
        const at = self.under(rect, 1);
        for (at.top..at.bottom) |y| for (at.left..at.right) |x| {
            // A row or column too many goes with the last one.
            const right = if (x + 1 == size[0]) self.width else 2 * x + 2;
            const bottom = if (y + 1 == size[1]) self.height else 2 * y + 2;
            const texel = &self.levels[0][y * size[0] + x];
            // Such a one may lie in two parts. What the other holds is not known here, so it stays no shorter than it was.
            var longest = if (rect.left <= 2 * x and rect.right >= right and rect.top <= 2 * y and rect.bottom >= bottom) 0 else texel.*;
            for (@max(2 * y, rect.top)..@min(bottom, rect.bottom)) |line| for (@max(2 * x, rect.left)..@min(right, rect.right)) |column| {
                longest = @max(longest, pixels[(line - rect.top) * row + column - rect.left][3]);
            };
            texel.* = longest;
        };
    }

    /// The levels above the first, where the map changed in `rect`.
    pub fn renew(self: *Longest, rect: Rect) void {
        var level: u5 = 2;
        while (level <= self.count) : (level += 1) {
            const before = self.sizeOf(level - 1);
            const size = self.sizeOf(level);
            const from = self.levels[level - 2];
            const at = self.under(rect, level);
            for (at.top..at.bottom) |y| for (at.left..at.right) |x| {
                const right = if (x + 1 == size[0]) before[0] else 2 * x + 2;
                const bottom = if (y + 1 == size[1]) before[1] else 2 * y + 2;
                var longest: u8 = 0;
                for (@min(2 * y, before[1] - 1)..bottom) |line| for (@min(2 * x, before[0] - 1)..right) |column| {
                    longest = @max(longest, from[line * before[0] + column]);
                };
                self.levels[level - 1][y * size[0] + x] = longest;
            };
        }
    }
};

const testing = std.testing;

test "longest hair: a level holds the longest of what lies under it, also of a row and a column too many" {
    var pixels: [7 * 5][4]u8 = @splat(.{ 9, 9, 9, 1 });
    pixels[6][3] = 200;
    pixels[4 * 7 + 2][3] = 90;
    var longest = try Longest.init(testing.allocator, 7, 5, &pixels);
    defer longest.deinit();
    try testing.expectEqual(2, longest.count);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 200, 1, 90, 1 }, longest.levels[0]);
    try testing.expectEqualSlices(u8, &.{200}, longest.levels[1]);
    var one = try Longest.init(testing.allocator, 1, 1, &.{.{ 0, 0, 0, 255 }});
    defer one.deinit();
    try testing.expectEqual(0, one.count);
}

test "longest hair: a stroke renews the levels where it changed the map, to what the whole map gives" {
    const tile = 16;
    var random = std.Random.DefaultPrng.init(11);
    const dice = random.random();
    for ([_][2]u32{ .{ 64, 64 }, .{ 128, 32 }, .{ 48, 80 }, .{ 2, 1 } }) |size| {
        const pixels = try testing.allocator.alloc([4]u8, @as(usize, size[0]) * size[1]);
        defer testing.allocator.free(pixels);
        for (pixels) |*pixel| pixel.* = @splat(dice.int(u8));
        var longest = try Longest.init(testing.allocator, size[0], size[1], pixels);
        defer longest.deinit();
        for (0..24) |_| {
            var changed: Rect = .none;
            for (0..dice.intRangeAtMost(usize, 1, 3)) |_| {
                const left = dice.uintLessThan(u32, (size[0] + tile - 1) / tile) * tile;
                const top = dice.uintLessThan(u32, (size[1] + tile - 1) / tile) * tile;
                const rect: Rect = .{ .left = left, .top = top, .right = @min(left + tile, size[0]), .bottom = @min(top + tile, size[1]) };
                // Cut as often as grown.
                const most = dice.int(u8);
                var texels: [tile * tile][4]u8 = @splat(@splat(0));
                for (rect.top..rect.bottom) |y| for (rect.left..rect.right) |x| {
                    const texel: [4]u8 = .{ 0, 0, 0, dice.uintAtMost(u8, most) };
                    pixels[y * size[0] + x] = texel;
                    texels[(y - rect.top) * tile + x - rect.left] = texel;
                };
                longest.change(rect, &texels, tile);
                changed = changed.with(rect);
            }
            longest.renew(changed);
            var fresh = try Longest.init(testing.allocator, size[0], size[1], pixels);
            defer fresh.deinit();
            for (longest.levels[0..longest.count], fresh.levels[0..fresh.count]) |renewed, right| try testing.expectEqualSlices(u8, right, renewed);
        }
    }
}

test "longest hair: of a map with an odd side a stroke leaves no level shorter than its hair" {
    var pixels: [17 * 3][4]u8 = @splat(@splat(50));
    var longest = try Longest.init(testing.allocator, 17, 3, &pixels);
    defer longest.deinit();
    pixels[16][3] = 220;
    longest.change(.{ .left = 16, .top = 0, .right = 17, .bottom = 3 }, &.{ pixels[16], pixels[33], pixels[50] }, 1);
    longest.renew(.{ .left = 16, .top = 0, .right = 17, .bottom = 3 });
    try testing.expectEqual(220, longest.levels[0][7]);
    try testing.expectEqual(50, longest.levels[0][6]);
    try testing.expectEqual(220, longest.levels[longest.count - 1][0]);
}
