//! **Air, smoke and fire in a small box** (docs/EFFECTS.md -> "Smoke and
//! fire"): what a simulation is told — how large the box is, what comes into
//! it and where, how fast it burns, rises, cools and thins out. The graphics
//! card runs it (`gpu/effects_fluid.zig`), live in a world or once, to bake a
//! sheet of frames from.
const std = @import("std");
const definition_mod = @import("definition.zig");

/// The most places smoke, heat and fuel come from in one box.
pub const most_sources = definition_mod.max_pours;

/// The most cells a box has along one side, and in all.
pub const most_side = 160;
pub const most_cells = 1 << 21;

/// Where something comes into the air.
pub const Source = struct {
    /// Metres from the middle of the box's floor, and how far it reaches.
    place: [3]f32 = .{ 0, 0.1, 0 },
    radius: f32 = 0.2,
    /// As thin as two cells: a burner, a puddle, a hearth.
    disc: bool = false,
    /// How fast the air there moves, and how fast it is blown outwards.
    speed: [3]f32 = .{ 0, 0, 0 },
    push: f32 = 0,
    /// Smoke, heat and fuel a second.
    smoke: f32 = 0,
    heat: f32 = 0,
    fuel: f32 = 0,
    /// How ragged its edge is, as a share of its radius, how wide the rags are
    /// in metres, and how often a second they change.
    ragged: f32 = 0.5,
    rags: f32 = 0.12,
    flicker: f32 = 2,
    /// When it begins, in seconds, and how long it lasts; 0 lasts for good.
    at: f32 = 0,
    lasts: f32 = 0,
    /// Seconds it takes to come and to go.
    ease: f32 = 0.05,

    /// How much of it there is at `time`, 0..1.
    pub fn share(self: *const Source, time: f32) f32 {
        const since = time - self.at;
        if (since < 0) return 0;
        const easing = @max(self.ease, 1e-4);
        const comes = @min(1, since / easing);
        if (self.lasts <= 0) return comes;
        return @min(comes, std.math.clamp((self.lasts - since) / easing, 0, 1));
    }
};

/// Seconds until nothing of `part` is left to see once nothing comes into it
/// any more: what a stopped effect is waited for.
pub fn clears(part: *const definition_mod.Fluid) f32 {
    return std.math.clamp(3 / @max(part.fading, 1e-3), 0.5, 4);
}

/// One box of air.
pub const Flow = struct {
    /// Cells across, up and deep. One cell deep is a flat simulation.
    cells: [3]u16 = .{ 48, 64, 48 },
    /// Metres of a cell.
    cell: f32 = 0.05,
    /// Nothing gets through the bottom of the box.
    floor: bool = true,
    /// How fast what is hot rises (metres per second squared at a heat of
    /// one), how fast smoke sinks, how fast moving air slows down (a second).
    lift: f32 = 8,
    weight: f32 = 0.6,
    drag: f32 = 0.2,
    /// How fast fuel burns (a second), the heat and the smoke one of it gives,
    /// and how much room it takes when it does.
    burning: f32 = 3,
    burn_heat: f32 = 1,
    burn_smoke: f32 = 0.3,
    room: f32 = 1,
    /// How fast heat goes, and smoke (a second).
    cooling: f32 = 1,
    fading: f32 = 0.2,
    /// How strongly curls are kept alive.
    swirl: f32 = 4,
    /// How strongly the smoke is stirred, in clumps how wide in metres, that
    /// change how fast.
    stir: f32 = 3,
    clumps: f32 = 0.4,
    stir_speed: f32 = 1,
    /// Metres per second the air is taken along at, and how firmly.
    wind: [3]f32 = .{ 0, 0, 0 },
    grip: f32 = 0,
    sources: [most_sources]Source = @splat(.{}),
    source_count: u8 = 1,

    pub fn count(self: *const Flow) usize {
        return @as(usize, self.cells[0]) * self.cells[1] * self.cells[2];
    }

    /// Whether the graphics card may be asked for it.
    pub fn fits(self: *const Flow) bool {
        for (self.cells) |side| if (side == 0 or side > most_side) return false;
        return self.count() <= most_cells and self.cell > 0 and self.source_count <= most_sources;
    }

    /// How large the box is, in metres.
    pub fn size(self: *const Flow) [3]f32 {
        var out: [3]f32 = undefined;
        for (&out, self.cells) |*lane, side| lane.* = @as(f32, @floatFromInt(side)) * self.cell;
        return out;
    }

    /// The box `part` of an effect asks for, at the effect's own size: as many
    /// cells along its longest side as it says, fewer when that is more than
    /// the graphics card may be asked for.
    pub fn of(part: *const definition_mod.Fluid) Flow {
        const sides: [3]f32 = .{ @max(part.size[0], 0.05), @max(part.size[1], 0.05), if (part.flat) 0 else @max(part.size[2], 0.05) };
        const longest = @max(sides[0], @max(sides[1], sides[2]));
        var along: f32 = @floatFromInt(std.math.clamp(part.cells, 8, most_side));
        var out: Flow = .{
            .floor = part.floor,
            .lift = part.lift,
            .weight = part.sink,
            .drag = part.drag,
            .burning = part.burning,
            .burn_heat = part.burn_heat,
            .burn_smoke = part.burn_smoke,
            .room = part.burn_room,
            .cooling = part.cooling,
            .fading = part.fading,
            .swirl = part.swirl,
            .stir = part.stir,
            .clumps = part.stir_size,
            .stir_speed = part.stir_speed,
            .wind = part.wind,
            .grip = part.grip,
            .source_count = @intCast(@min(part.pours.len, most_sources)),
        };
        while (true) : (along -= 1) {
            out.cell = longest / along;
            for (&out.cells, sides) |*side, long| {
                // Whole blocks of four cells are what the card runs.
                const wanted = @ceil(long / out.cell / 4 - 0.01) * 4;
                side.* = @intFromFloat(std.math.clamp(wanted, 8, most_side));
            }
            if (part.flat) out.cells[2] = 1;
            if (out.count() <= most_cells or along <= 8) break;
        }
        for (part.pours[0..out.source_count], out.sources[0..out.source_count]) |*pour, *source| source.* = .{
            .place = pour.place,
            .radius = pour.radius,
            .disc = pour.disc,
            .speed = pour.speed,
            .push = pour.outward,
            .smoke = pour.smoke,
            .heat = pour.heat,
            .fuel = pour.fuel,
            .ragged = pour.ragged,
            .rags = pour.rags,
            .flicker = pour.flicker,
            .at = pour.at,
            .lasts = pour.lasts,
            .ease = if (pour.lasts > 0) @min(0.05, pour.lasts * 0.2) else 0.05,
        };
        return out;
    }
};

test "effects: a source comes and goes when it is told to" {
    const always: Source = .{};
    try std.testing.expectEqual(@as(f32, 0), always.share(0));
    try std.testing.expectEqual(@as(f32, 1), always.share(1));
    const short: Source = .{ .at = 1, .lasts = 2, .ease = 0.5 };
    try std.testing.expectEqual(@as(f32, 0), short.share(0.9));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), short.share(1.25), 1e-5);
    try std.testing.expectEqual(@as(f32, 1), short.share(2));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), short.share(2.75), 1e-5);
    try std.testing.expectEqual(@as(f32, 0), short.share(3.5));
}

test "effects: a box has the size its part says, in cells the card can run" {
    var pours = [_]definition_mod.Pour{ .{ .fuel = 12 }, .{ .at = 1, .smoke = 3 } };
    const usual = Flow.of(&.{ .size = .{ 1.6, 2.4, 1.6 }, .cells = 72, .pours = &pours });
    try std.testing.expectEqual([3]u16{ 48, 72, 48 }, usual.cells);
    try std.testing.expectApproxEqAbs(@as(f32, 2.4), usual.size()[1], 1e-4);
    try std.testing.expectEqual(@as(u8, 2), usual.source_count);
    try std.testing.expectEqual(@as(f32, 12), usual.sources[0].fuel);
    try std.testing.expectEqual(@as(f32, 1), usual.sources[1].at);
    const card = Flow.of(&.{ .size = .{ 1, 2, 9 }, .cells = 128, .flat = true });
    try std.testing.expectEqual([3]u16{ 64, 128, 1 }, card.cells);
    // Everything a file may say fits.
    for ([_][3]f32{ .{ 200, 200, 200 }, .{ 0.05, 200, 200 }, .{ 200, 0.05, 0.05 } }) |size| {
        const large = Flow.of(&.{ .size = size, .cells = 160 });
        try std.testing.expect(large.fits());
    }
}

test "effects: a box of air that is too large is not asked for" {
    try std.testing.expect((Flow{}).fits());
    try std.testing.expect(!(Flow{ .cells = .{ 0, 8, 8 } }).fits());
    try std.testing.expect(!(Flow{ .cells = .{ 512, 8, 8 } }).fits());
    try std.testing.expect(!(Flow{ .cells = .{ 160, 160, 160 } }).fits());
    try std.testing.expect(!(Flow{ .cell = 0 }).fits());
}
