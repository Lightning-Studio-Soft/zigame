//! **A box of smoke or fire as a sheet of frames** (docs/EFFECTS.md ->
//! "Baking a sheet"): what is asked for, and what comes back. The graphics
//! card runs the box once (`gpu/effects_bake.zig`), the processor draws each
//! frame lit from six sides (`six_way.zig`), and from then on it is a picture
//! like any other: a hundred puffs cost what a hundred sprites do.
const std = @import("std");
const six_way = @import("six_way.zig");

const Allocator = std.mem.Allocator;

/// How a box is made into a sheet.
pub const How = struct {
    columns: u32 = 8,
    rows: u32 = 8,
    /// Pixels of a frame's side.
    side: u32 = 128,
    /// The first frame shows the box this many seconds after it began, the
    /// last one `seconds` later.
    from: f32 = 0,
    seconds: f32 = 1,
    look: six_way.Settings = .{},
    /// How much of the last frames fades away, as a share of all: a puff that
    /// is gone when its particle is.
    fade: f32 = 0.2,
    /// For a fire that goes round: over this many frames what comes after the
    /// last one turns into the first ones, so the start follows the end.
    seam: u32 = 0,
    /// It stands on the bottom of its frames, and is not thinned out there.
    floor: bool = false,

    pub const Error = error{BadSheet};

    pub fn check(self: *const How) Error!void {
        if (self.columns == 0 or self.columns > 16 or self.rows == 0 or self.rows > 16) return error.BadSheet;
        if (self.side < 8 or self.side > 512) return error.BadSheet;
        if (self.columns * self.side > 4096 or self.rows * self.side > 4096) return error.BadSheet;
        if (!(self.seconds > 0) or self.seconds > 60 or !(self.from >= 0) or self.from > 60) return error.BadSheet;
        if (self.seam >= self.frames()) return error.BadSheet;
    }

    pub fn frames(self: *const How) u32 {
        return self.columns * self.rows;
    }

    pub fn width(self: *const How) u32 {
        return self.columns * self.side;
    }

    /// Of one of the two pictures.
    pub fn height(self: *const How) u32 {
        return self.rows * self.side;
    }

    /// Steps of the box before frame `number` is taken. One that goes round
    /// has its first frame again after `seconds`.
    pub fn stepOf(self: *const How, number: u32) u32 {
        const gaps = if (self.seam > 0) self.frames() else self.frames() - 1;
        const share = if (gaps > 0) @as(f32, @floatFromInt(number)) / @as(f32, @floatFromInt(gaps)) else 0;
        return @max(1, @as(u32, @intFromFloat(@round((self.from + share * self.seconds) * 60))));
    }

    /// Where frame `number` goes; those past the last are laid over the first.
    fn placeOf(self: *const How, number: u32) [2]u32 {
        const own = number % self.frames();
        return .{ own % self.columns * self.side, own / self.columns * self.side };
    }

    /// How solid frame `number` is left, 0..1.
    pub fn left(self: *const How, number: u32) f32 {
        if (self.seam > 0) return 1;
        const along = (@as(f32, @floatFromInt(number)) + 0.5) / @as(f32, @floatFromInt(self.frames()));
        const share = std.math.clamp((1 - along) / @max(self.fade, 1e-3), 0, 1);
        return share * share * (3 - 2 * share);
    }

    /// How much of a pixel is left so near to the edge of its frame: smoke
    /// that fills its box is no square.
    fn inside(self: *const How, row: usize, column: usize) f32 {
        const side: f32 = @floatFromInt(self.side);
        const down = @as(f32, @floatFromInt(row)) + 0.5;
        const across = @as(f32, @floatFromInt(column)) + 0.5;
        var near = @min(@min(across, side - across), down);
        if (!self.floor) near = @min(near, side - down);
        const share = std.math.clamp(near / (side * 0.1), 0, 1);
        return share * share * (3 - 2 * share);
    }
};

/// The two pictures of a sheet, one below the other, in one piece: how it is
/// lit from the right, above and behind and how solid it is, then from the
/// left, below and the front and how hot. `six_file.zig` writes them.
pub const Sheet = struct {
    width: u32,
    /// Of both together.
    height: u32,
    rgba: []u8,
    /// The fire each pixel saw, in no unit: `finish` makes the heat of it.
    burning: []f32,
    /// Something in it is hot, and how much of the frames is covered at most.
    hot: bool = false,
    filled: f32 = 0,
    /// Smoke came so near to a wall of its box that it was thinned out there.
    cut: bool = false,

    pub fn init(allocator: Allocator, how: *const How) error{OutOfMemory}!Sheet {
        const pixels = @as(usize, how.width()) * how.height();
        const rgba = try allocator.alloc(u8, pixels * 2 * 4);
        errdefer allocator.free(rgba);
        const burning = try allocator.alloc(f32, pixels);
        @memset(rgba, 0);
        @memset(burning, 0);
        return .{ .width = how.width(), .height = how.height() * 2, .rgba = rgba, .burning = burning };
    }

    pub fn deinit(self: *Sheet, allocator: Allocator) void {
        allocator.free(self.rgba);
        allocator.free(self.burning);
        self.* = undefined;
    }

    pub fn first(self: *const Sheet) []u8 {
        return self.rgba[0 .. self.rgba.len / 2];
    }

    pub fn second(self: *const Sheet) []u8 {
        return self.rgba[self.rgba.len / 2 ..];
    }

    /// The heat of every frame, once all are drawn: the fire is made as bright
    /// as it takes for the hottest of it to reach the last of its colours, so
    /// a sheet uses all of them however much fuel its box was given.
    pub fn finish(self: *Sheet) void {
        const gain = brightness(self.burning);
        for (self.burning, 0..) |seen, pixel| {
            const heat = 1 - @exp(-seen * gain);
            self.second()[pixel * 4 + 3] = @intFromFloat(@round(255 * std.math.clamp(heat, 0, 1)));
            if (heat > 0.05) self.hot = true;
        }
    }
};

/// How hot the hottest twentieth of what burns comes out, 0..1.
const full_heat: f32 = 0.93;

/// What to multiply `seen` by: a twentieth of the pixels that burn are left
/// above `full_heat`. The numbers are counted in steps of a twelfth of a
/// doubling, which is nearer than an eye sees.
fn brightness(seen: []const f32) f32 {
    const least: f32 = 1e-4;
    var counts: [320]u32 = @splat(0);
    var burning: usize = 0;
    var most: f32 = 0;
    for (seen) |one| most = @max(most, one);
    if (most <= least) return 1;
    // What a hundredth of the brightest gives is glow in the smoke, no fire.
    for (seen) |one| {
        if (one <= most * 0.01) continue;
        burning += 1;
        counts[bin(one / least)] += 1;
    }
    var above: usize = 0;
    var step: usize = counts.len;
    while (step > 0) {
        step -= 1;
        above += counts[step];
        if (above * 20 >= burning) break;
    }
    const edge = least * std.math.pow(f32, 2, @as(f32, @floatFromInt(step)) / 12);
    return -@log(1 - full_heat) / edge;
}

fn bin(doublings: f32) usize {
    return @intFromFloat(std.math.clamp(12 * @log2(@max(doublings, 1)), 0, 319));
}

/// Draw `volume` as frame `number` of `sheet`: one past the last is laid over
/// the first ones, less and less (`How.seam`).
pub fn drawFrame(allocator: Allocator, sheet: *Sheet, how: *const How, number: u32, volume: *const six_way.Volume) error{OutOfMemory}!void {
    const wide = how.width();
    const left_side, const top = how.placeOf(number);
    if (number >= how.frames()) return layOver(allocator, sheet, how, number, volume);
    try six_way.draw(allocator, volume, &how.look, sheet.first(), sheet.second(), sheet.burning, wide, .{ .left = left_side, .top = top, .across = how.side });
    const left = how.left(number);
    var covered: u32 = 0;
    for (0..how.side) |row| for (0..how.side) |column| {
        const pixel = (top + row) * wide + left_side + column;
        const solid = &sheet.first()[pixel * 4 + 3];
        const heat = &sheet.burning[pixel];
        const rim = row == 0 or column == 0 or (row + 1 == how.side and !how.floor) or column + 1 == how.side;
        if (rim and solid.* > 40) sheet.cut = true;
        if (solid.* > 12 or heat.* > 0.05) covered += 1;
        const kept = left * how.inside(row, column);
        solid.* = @intFromFloat(@round(@as(f32, @floatFromInt(solid.*)) * kept));
        heat.* *= kept;
    };
    sheet.filled = @max(sheet.filled, @as(f32, @floatFromInt(covered)) / @as(f32, @floatFromInt(how.side * how.side)));
}

fn layOver(allocator: Allocator, sheet: *Sheet, how: *const How, number: u32, volume: *const six_way.Volume) error{OutOfMemory}!void {
    const pixels = @as(usize, how.side) * how.side;
    const own = try allocator.alloc(u8, pixels * 8);
    defer allocator.free(own);
    const burning = try allocator.alloc(f32, pixels);
    defer allocator.free(burning);
    @memset(own, 0);
    try six_way.draw(allocator, volume, &how.look, own[0 .. pixels * 4], own[pixels * 4 ..], burning, how.side, .{ .left = 0, .top = 0, .across = how.side });
    const left_side, const top = how.placeOf(number);
    const share = (@as(f32, @floatFromInt(number - how.frames())) + 0.5) / @as(f32, @floatFromInt(how.seam));
    for (0..how.side) |row| for (0..how.side) |column| {
        const from = row * how.side + column;
        const to = (top + row) * how.width() + left_side + column;
        const kept = how.inside(row, column);
        for ([_][]u8{ sheet.first(), sheet.second() }, [_][]const u8{ own[0 .. pixels * 4], own[pixels * 4 ..] }) |whole, part| {
            for (0..4) |lane| {
                const early: f32 = @floatFromInt(whole[to * 4 + lane]);
                const late = @as(f32, @floatFromInt(part[from * 4 + lane])) * (if (lane == 3) kept else 1);
                whole[to * 4 + lane] = @intFromFloat(@round(late * (1 - share) + early * share));
            }
        }
        sheet.burning[to] = burning[from] * kept * (1 - share) + sheet.burning[to] * share;
    };
}

test "effects: a sheet that goes round begins as it ends" {
    const how: How = .{ .columns = 2, .rows = 2, .side = 8, .seconds = 1, .seam = 2 };
    try how.check();
    // The frame after the last is the first one, a whole turn later.
    try std.testing.expectEqual(@as(u32, 60), how.stepOf(4));
    try std.testing.expectError(error.BadSheet, (How{ .columns = 1, .rows = 1, .seam = 1 }).check());
    var sheet = try Sheet.init(std.testing.allocator, &how);
    defer sheet.deinit(std.testing.allocator);
    var thin: [64]f32 = @splat(0);
    var thick: [64]f32 = @splat(1);
    const cold: [64]f32 = @splat(0);
    for (0..4) |number| try drawFrame(std.testing.allocator, &sheet, &how, @intCast(number), &.{ .width = 4, .height = 4, .depth = 4, .density = &thin, .heat = &cold });
    for (4..6) |number| try drawFrame(std.testing.allocator, &sheet, &how, @intCast(number), &.{ .width = 4, .height = 4, .depth = 4, .density = &thick, .heat = &cold });
    sheet.finish();
    // It thins out over the first two frames, and the others are as they were.
    const middle = [_]usize{ 4 * 16 + 4, 4 * 16 + 12, 12 * 16 + 4 };
    const first = sheet.first()[middle[0] * 4 + 3];
    const next = sheet.first()[middle[1] * 4 + 3];
    try std.testing.expect(first > next and next > 0);
    try std.testing.expectEqual(@as(u8, 0), sheet.first()[middle[2] * 4 + 3]);
    try std.testing.expect(!sheet.hot);
}

test "effects: a sheet's fire uses all its colours, however much of it there is" {
    for ([_]f32{ 0.02, 1, 60 }) |strength| {
        const how: How = .{ .columns = 1, .rows = 1, .side = 64, .seconds = 1 };
        var sheet = try Sheet.init(std.testing.allocator, &how);
        defer sheet.deinit(std.testing.allocator);
        // A ball of fire, hot in its middle.
        for (sheet.burning, 0..) |*seen, pixel| {
            const across = (@as(f32, @floatFromInt(pixel % 64)) - 31.5) / 32;
            const up = (@as(f32, @floatFromInt(pixel / 64)) - 31.5) / 32;
            seen.* = strength * @max(0, 1 - @sqrt(across * across + up * up));
        }
        sheet.finish();
        const middle = sheet.second()[(32 * 64 + 32) * 4 + 3];
        const half = sheet.second()[(32 * 64 + 48) * 4 + 3];
        const edge = sheet.second()[(32 * 64 + 62) * 4 + 3];
        try std.testing.expect(sheet.hot);
        try std.testing.expect(middle > 240);
        try std.testing.expect(half > 150 and half < 230);
        try std.testing.expect(edge < 60);
    }
}

test "effects: no frame of a sheet is cut in a straight line" {
    var how: How = .{ .columns = 1, .rows = 1, .side = 64, .seconds = 1, .fade = 0 };
    var full: [64]f32 = @splat(4);
    const fire: [64]f32 = @splat(1);
    for ([_]bool{ false, true }) |floor| {
        how.floor = floor;
        var sheet = try Sheet.init(std.testing.allocator, &how);
        defer sheet.deinit(std.testing.allocator);
        try drawFrame(std.testing.allocator, &sheet, &how, 0, &.{ .width = 4, .height = 4, .depth = 4, .density = &full, .heat = &fire });
        sheet.finish();
        try std.testing.expect(sheet.cut);
        const solid = sheet.first();
        const heat = sheet.second();
        try std.testing.expect(solid[(32 * 64 + 32) * 4 + 3] > 240);
        for ([_]usize{ 32, 32 * 64, 32 * 64 + 63 }) |rim| {
            try std.testing.expect(solid[rim * 4 + 3] < 8);
            try std.testing.expect(heat[rim * 4 + 3] < 16);
        }
        // What stands on the floor stands there.
        const bottom = solid[(63 * 64 + 32) * 4 + 3];
        try std.testing.expect(if (floor) bottom > 200 else bottom < 8);
    }
}

test "effects: a sheet's frames run from its start to its end" {
    const how: How = .{ .columns = 4, .rows = 2, .from = 0.5, .seconds = 1.5 };
    try how.check();
    try std.testing.expectEqual(@as(u32, 30), how.stepOf(0));
    try std.testing.expectEqual(@as(u32, 120), how.stepOf(7));
    try std.testing.expectEqual(@as(f32, 1), how.left(0));
    try std.testing.expect(how.left(7) < 0.4);
    try std.testing.expectError(error.BadSheet, (How{ .columns = 0 }).check());
    try std.testing.expectError(error.BadSheet, (How{ .side = 4000 }).check());
    try std.testing.expectError(error.BadSheet, (How{ .seconds = std.math.nan(f32) }).check());
}
