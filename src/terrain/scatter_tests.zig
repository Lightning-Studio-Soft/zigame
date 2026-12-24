//! What grows on a height map (`scatter.zig`): the same places for the same
//! seed, pinned by a digest; never closer than `spacing`, across cell borders
//! too; as dense as asked; only where the slope, the height, a mask and a
//! material allow; standing on the ground.
const std = @import("std");
const scatter = @import("scatter.zig");
const ground_rules = @import("ground_rules.zig");
const height_map = @import("height_map.zig");
const landscape = @import("landscape.zig");
const terrain_materials = @import("../components/terrain_materials.zig");
const terrain_scatter = @import("../components/terrain_scatter.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const HeightMap = height_map.HeightMap;
const Scale = height_map.Scale;

fn everything(ground: scatter.Ground, rule: *const terrain_scatter.ScatterRule, mask: ?*const scatter.Mask, out: *std.ArrayList(scatter.Placed)) !void {
    const across = scatter.cellsAcross(ground.scale);
    for (0..across) |cell_z| for (0..across) |cell_x| {
        try scatter.place(allocator, ground, rule, mask, 0, @intCast(cell_x), @intCast(cell_z), out);
    };
}

/// A map whose west half is flat at 10 m and east half a 45-degree slope.
fn halfSteep(side: u32) !HeightMap {
    const samples = try allocator.alloc(u16, side * side);
    for (0..side) |row| for (0..side) |column| {
        const metres: f32 = if (column < side / 2) 10 else 10 + @as(f32, @floatFromInt(column - side / 2));
        samples[row * side + column] = @intFromFloat(metres / 200 * 65535);
    };
    return HeightMap.init(allocator, side, samples);
}

test "scatter: the same seed grows the same places on every machine, pinned by a digest, and another seed others" {
    var map = try HeightMap.init(allocator, 257, try landscape.samples(allocator, 257, .{ .octaves = 5 }));
    defer map.deinit();
    const ground = scatter.Ground{ .map = &map, .scale = Scale.of(256, 60) };
    var rule = terrain_scatter.ScatterRule{ .density = 0.05, .spacing = 1.5, .slope_max = 30, .tilt = 0.5, .seed = 7 };
    var first: std.ArrayList(scatter.Placed) = .empty;
    defer first.deinit(allocator);
    try everything(ground, &rule, null, &first);
    var again: std.ArrayList(scatter.Placed) = .empty;
    defer again.deinit(allocator);
    try everything(ground, &rule, null, &again);
    try expect(first.items.len > 500);
    try expectEqual(scatter.digest(first.items), scatter.digest(again.items));
    // Pinned: a change to the draws, the grid or the rules moves it.
    try expectEqual(@as(u64, 5912876453004996204), scatter.digest(first.items));
    rule.seed = 8;
    var other: std.ArrayList(scatter.Placed) = .empty;
    defer other.deinit(allocator);
    try everything(ground, &rule, null, &other);
    try expect(scatter.digest(first.items) != scatter.digest(other.items));
}

test "scatter: no two places of a rule are closer than its spacing, across the borders of cells too" {
    var map = try halfSteep(129);
    defer map.deinit();
    const ground = scatter.Ground{ .map = &map, .scale = Scale.of(128, 200) };
    const rule = terrain_scatter.ScatterRule{ .density = 1, .spacing = 2.5, .slope_max = 90 };
    var placed: std.ArrayList(scatter.Placed) = .empty;
    defer placed.deinit(allocator);
    try everything(ground, &rule, null, &placed);
    try expect(placed.items.len > 1000);
    var closest: f32 = std.math.inf(f32);
    for (placed.items, 0..) |a, index| for (placed.items[index + 1 ..]) |b| {
        const dx = a.position[0] - b.position[0];
        const dz = a.position[2] - b.position[2];
        if (@abs(dx) > 3 or @abs(dz) > 3) continue;
        closest = @min(closest, @sqrt(dx * dx + dz * dz));
    };
    try expect(closest >= 2.5 - 1e-3);
}

test "scatter: as dense as asked on open ground, only where the slope and the height allow, standing on the ground" {
    var map = try halfSteep(257);
    defer map.deinit();
    const scale = Scale.of(256, 200);
    const ground = scatter.Ground{ .map = &map, .scale = scale };
    var rule = terrain_scatter.ScatterRule{ .density = 0.2, .slope_max = 20, .sink = 0.1 };
    var placed: std.ArrayList(scatter.Placed) = .empty;
    defer placed.deinit(allocator);
    try everything(ground, &rule, null, &placed);
    // The flat half is 128 x 256 m: 0.2 a square metre is about 6,554.
    const expected: f32 = 0.2 * 128 * 256;
    try expect(@abs(@as(f32, @floatFromInt(placed.items.len)) - expected) < expected * 0.05);
    for (placed.items) |item| {
        try expect(item.position[0] < 1);
        const ground_height = map.heightAt(scale, item.position[0], item.position[2]).?;
        try std.testing.expectApproxEqAbs(ground_height - 0.1, item.position[1], 1e-4);
    }
    // Only on the slope, and only below 60 m there.
    rule.slope_min = 40;
    rule.slope_max = 90;
    rule.height_max = 60;
    placed.clearRetainingCapacity();
    try everything(ground, &rule, null, &placed);
    try expect(placed.items.len > 100);
    for (placed.items) |item| try expect(item.position[0] > -1 and item.position[1] < 60.2);
}

test "scatter: a mask and a material say where it grows; naming a mask that is not there grows nothing" {
    var map = try halfSteep(129);
    defer map.deinit();
    // Rock on the slope.
    var rows = [_]terrain_materials.GroundMaterial{.{ .slope_min = 30, .slope_blend = 0 }};
    const no_masks = [_]?*const ground_rules.Mask{null};
    const ground = scatter.Ground{ .map = &map, .scale = Scale.of(128, 200), .materials = &rows, .material_masks = &no_masks };
    var rule = terrain_scatter.ScatterRule{ .density = 0.3, .slope_max = 90, .on_material = 1 };
    var placed: std.ArrayList(scatter.Placed) = .empty;
    defer placed.deinit(allocator);
    try everything(ground, &rule, null, &placed);
    try expect(placed.items.len > 100);
    for (placed.items) |item| try expect(item.position[0] > -1);
    // On the terrain's own: the flat half.
    rule.on_material = 0;
    placed.clearRetainingCapacity();
    try everything(ground, &rule, null, &placed);
    for (placed.items) |item| try expect(item.position[0] < 1);
    // A slot past the rows grows nothing.
    rule.on_material = 2;
    placed.clearRetainingCapacity();
    try everything(ground, &rule, null, &placed);
    try expectEqual(@as(usize, 0), placed.items.len);

    // A mask white in its top half (the map's -Z): only there.
    rule.on_material = -1;
    rule.setMask("woods.png");
    const pixels = [_]u8{ 255, 255, 255, 255, 255, 255, 255, 255, 0, 0, 0, 255, 0, 0, 0, 255 };
    const mask = ground_rules.Mask{ .width = 2, .height = 2, .rgba = &pixels };
    placed.clearRetainingCapacity();
    try everything(ground, &rule, &mask, &placed);
    try expect(placed.items.len > 100);
    for (placed.items) |item| try expect(item.position[2] < 32);
    placed.clearRetainingCapacity();
    try everything(ground, &rule, null, &placed);
    try expectEqual(@as(usize, 0), placed.items.len);
}

test "scatter: a cell is listed by rank, so the far ones are thinned evenly, and none are drawn past the draw distance" {
    try expectEqual(@as(usize, 100), scatter.keptAt(100, 50, 150));
    try expectEqual(@as(usize, 50), scatter.keptAt(100, 125, 150));
    try expectEqual(@as(usize, 0), scatter.keptAt(100, 150, 150));
    var map = try halfSteep(65);
    defer map.deinit();
    const ground = scatter.Ground{ .map = &map, .scale = Scale.of(64, 200) };
    const rule = terrain_scatter.ScatterRule{ .density = 0.5, .slope_max = 90 };
    var placed: std.ArrayList(scatter.Placed) = .empty;
    defer placed.deinit(allocator);
    try scatter.place(allocator, ground, &rule, null, 0, 0, 0, &placed);
    try expect(placed.items.len > 100);
    for (placed.items[1..], placed.items[0 .. placed.items.len - 1]) |later, earlier| try expect(later.rank >= earlier.rank);
}

test "scatter: asked about a piece of the map it gives every place in it to the bit, and nothing that is not on the map" {
    var map = try halfSteep(129);
    defer map.deinit();
    // As wide as three cells and a bit.
    const ground = scatter.Ground{ .map = &map, .scale = Scale.of(101, 40) };
    const rules = [_]terrain_scatter.ScatterRule{
        .{ .density = 0.4, .slope_max = 90 },
        .{ .density = 0.05, .spacing = 3.7, .slope_max = 90, .tilt = 0.5, .sink = 0.2 },
        // One to a square half as wide as the map.
        .{ .density = 0.0004, .slope_max = 90, .seed = 5 },
    };
    for (rules, 0..) |rule, number| {
        var whole: std.ArrayList(scatter.Placed) = .empty;
        defer whole.deinit(allocator);
        const across = scatter.cellsAcross(ground.scale);
        for (0..across) |row| for (0..across) |column| {
            try scatter.place(allocator, ground, &rule, null, @intCast(number), @intCast(column), @intCast(row), &whole);
        };
        try expect(whole.items.len > 0);
        for ([_][2][2]f32{
            .{ .{ -60, -60 }, .{ 60, 60 } },
            .{ .{ -20.5, 3 }, .{ -3.25, 19 } },
            .{ .{ 40, -200 }, .{ 400, -30 } },
            .{ .{ -14.5, 17.5 }, .{ -14.5, 17.5 } },
            .{ .{ 70, 70 }, .{ 90, 90 } },
        }) |piece| {
            var part: std.ArrayList(scatter.Placed) = .empty;
            defer part.deinit(allocator);
            try scatter.placeBetween(allocator, ground, &rule, null, @intCast(number), piece[0], piece[1], &part);
            var inside: usize = 0;
            for (whole.items) |place| {
                if (place.position[0] < piece[0][0] or place.position[0] > piece[1][0] or place.position[2] < piece[0][1] or place.position[2] > piece[1][1]) continue;
                inside += 1;
                for (part.items) |found| {
                    if (std.meta.eql(found, place)) break;
                } else return error.PlaceMissing;
            }
            for (part.items) |found| {
                for (whole.items) |place| {
                    if (std.meta.eql(found, place)) break;
                } else return error.PlaceOfNoCell;
            }
            // Each once.
            for (part.items, 0..) |found, index| for (part.items[index + 1 ..]) |other| try expect(!std.meta.eql(found, other));
            if (piece[0][0] == -60) try expectEqual(whole.items.len, inside);
        }
    }
}
