const std = @import("std");
const shadow_atlas = @import("shadow_atlas.zig");
const GpuLight = @import("../scene/light/light.zig").GpuLight;
const Entity = @import("../ecs/world.zig").Entity;
const math = @import("../math/vec.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Atlas = shadow_atlas.Atlas;
const Lamp = shadow_atlas.Lamp;

fn lampOf(entity: u32, spot: bool, ideal: f32) Lamp {
    return .{
        .entity = @bitCast(entity),
        .number = entity,
        .spot = spot,
        .position = @splat(0),
        .range = 5,
        .radius = 0,
        .lens = .{ 0.1, 5, 1, 0 },
        .matrices = @splat(@splat(@splat(0))),
        .importance = 1,
        .ideal = ideal,
    };
}

/// Every map lies in a page, and no two share a texel.
fn expectApart(atlas: *const Atlas) !void {
    var seen: [shadow_atlas.pages][16][16]bool = @splat(@splat(@splat(false)));
    for (&atlas.slots) |*slot| for ([_]*const shadow_atlas.Places{ &slot.now, &slot.before }) |places| for (places) |known| {
        const place = known orelse continue;
        try expect(place.x + place.side <= shadow_atlas.page_side and place.y + place.side <= shadow_atlas.page_side);
        for (seen[place.page][place.y / 64 ..][0 .. place.side / 64]) |*row| for (row[place.x / 64 ..][0 .. place.side / 64]) |*cell| {
            try expect(!cell.*);
            cell.* = true;
        };
    };
}

test "shadow atlas: sixty-four lamps that fill the screen all have their maps, apart from each other" {
    var atlas = Atlas{};
    var lamps: [shadow_atlas.most_lights]Lamp = undefined;
    for (&lamps, 0..) |*lamp, index| lamp.* = lampOf(@intCast(index), index % 4 == 0, 4000);
    atlas.choose(&lamps);
    try expectApart(&atlas);
    for (&atlas.slots) |*slot| {
        try expect(slot.used and slot.side >= 128);
        for (slot.now[0..slot.wanted.faces()]) |place| try expect(place != null);
    }
    // And the same ones whatever order they come in.
    const before = atlas;
    std.mem.reverse(Lamp, &lamps);
    atlas.choose(&lamps);
    for (&before.slots, &atlas.slots) |*was, *is| try expectEqual(was.entity, is.entity);
    atlas.choose(&.{});
    for (&atlas.pages.taken) |*rows| for (rows) |row| try expectEqual(0, row);
}

test "shadow atlas: a place is told to the shader by its column, row, page and side, a byte each" {
    const place = shadow_atlas.Place{ .page = 3, .x = 512, .y = 64, .side = 128 };
    try expectEqual(0x02_03_01_08, place.bits());
}

test "shadow atlas: a shadow stays with its lamp while the eye bobs between two, and goes when one is clearly nearer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Two lamps alike, three metres to the left and to the right.
    var lights: [2]GpuLight = undefined;
    for (&lights, [_]f32{ -3, 3 }) |*light, across| light.* = .{ .dir_w = 1, .col_w = 5, .pos_x = across, .pos_y = 2, .pos_w = 8, .param_z = 1 };
    const entities = [_]Entity{ 1, 2 };
    var atlas = Atlas{};
    var has: ?Entity = null;
    var jumps: usize = 0;
    for (0..90) |frame| {
        const bob = 0.03 * @sin(@as(f32, @floatFromInt(frame)) * 0.7);
        const lamps = try shadow_atlas.lampsOf(arena, &lights, &entities, math.vec3(bob, 1.7, 4), null, 500, false, &atlas);
        try expectEqual(2, lamps.len);
        atlas.choose(lamps[0..1]);
        atlas.slots[0].drawn = true;
        jumps += @intFromBool(has != null and has.? != atlas.slots[0].entity);
        has = atlas.slots[0].entity;
    }
    try expectEqual(0, jumps);
    // One step to either side, and the nearer one has it.
    for ([_]f32{ 1, -1, 1 }, [_]Entity{ 2, 1, 2 }) |across, nearer| {
        const lamps = try shadow_atlas.lampsOf(arena, &lights, &entities, math.vec3(across, 1.7, 4), null, 500, false, &atlas);
        atlas.choose(lamps[0..1]);
        atlas.slots[0].drawn = true;
        try expectEqual(nearer, atlas.slots[0].entity);
    }
}

test "shadow atlas: lamps keep their maps when a light before them goes and their numbers change" {
    var atlas = Atlas{};
    atlas.choose(&.{ lampOf(4, false, 300), lampOf(5, true, 300), lampOf(6, false, 300) });
    for (atlas.slots[0..3]) |*slot| slot.drawn = true;
    // Of the three the first is gone, and one that throws none has come.
    const point = GpuLight{ .dir_w = 1, .col_w = 5, .pos_w = 8, .param_z = 1 };
    var spot = point;
    spot.dir_w = 2;
    var dark = point;
    dark.param_z = 0;
    const table = try std.testing.allocator.create(shadow_atlas.GpuAtlas);
    defer std.testing.allocator.destroy(table);
    atlas.renumber(&.{ dark, spot, point }, &.{ 9, 5, 6 });
    atlas.write(table);
    try expectEqual([4]u8{ 0, 2, 3, 0 }, table.owners[0..4].*);
    // A spot that is a lamp now has no map to look into.
    atlas.renumber(&.{ point, point }, &.{ 5, 6 });
    atlas.write(table);
    try expectEqual([4]u8{ 0, 3, 0, 0 }, table.owners[0..4].*);
}

test "shadow atlas: the shader finds a face's map in the row of its axis, with the one before beside it" {
    var atlas = Atlas{};
    atlas.choose(&.{ lampOf(3, false, 130), lampOf(4, true, 130) });
    for (atlas.slots[0..2]) |*slot| slot.drawn = true;
    // Both grow: each has a map before and one now.
    atlas.choose(&.{ lampOf(3, false, 5000), lampOf(4, true, 5000) });
    const table = try std.testing.allocator.create(shadow_atlas.GpuAtlas);
    defer std.testing.allocator.destroy(table);
    atlas.write(table);
    for (0..6) |face| {
        // +X -X +Y -Y +Z -Z, as `shadow_atlas_at` in `scene_uniforms.wgsl` takes them apart.
        const row = table.entries[0].maps[face / 2];
        try expectEqual(atlas.slots[0].now[face].?.bits(), row[face % 2]);
        try expectEqual(atlas.slots[0].before[face].?.bits(), row[2 + face % 2]);
        try expect(row[face % 2] != row[2 + face % 2]);
    }
    try expectEqual([4]u32{ atlas.slots[1].now[0].?.bits(), 0, atlas.slots[1].before[0].?.bits(), 0 }, table.entries[1].maps[0]);
    // Row for row what the shader declares.
    try expectEqual(144, @sizeOf(shadow_atlas.GpuEntry));
    try expect(std.mem.find(u8, @embedFile("../shaders/scene_uniforms.wgsl"), "maps: array<vec4<u32>, 3>,") != null);
}

test "shadow atlas: a size that hangs between two stays, one that changed is faded to" {
    var side: u32 = 0;
    side = shadow_atlas.sideFor(300, side, true);
    try expectEqual(256, side);
    for ([_]f32{ 520, 240, 600, 210 }) |ideal| try expectEqual(256, shadow_atlas.sideFor(ideal, side, true));
    try expectEqual(1024, shadow_atlas.sideFor(5000, side, true));
    try expectEqual(64, shadow_atlas.sideFor(std.math.nan(f32), 0, false));

    var atlas = Atlas{};
    atlas.choose(&.{lampOf(3, false, 130)});
    atlas.slots[0].drawn = true;
    const small = atlas.slots[0].now;
    const near = [_]Lamp{lampOf(3, false, 5000)};
    atlas.choose(&near);
    try expectEqual(small, atlas.slots[0].before);
    try expect(atlas.slots[0].side > 128);
    try expectApart(&atlas);
    for (0..shadow_atlas.fade_frames) |_| {
        try expect(atlas.slots[0].before[0] != null);
        atlas.choose(&near);
    }
    try expectEqual(null, atlas.slots[0].before[0]);
}

test "shadow atlas: lamps that grow, shrink, come and go never share a texel" {
    var random = std.Random.DefaultPrng.init(7);
    const dice = random.random();
    var atlas = Atlas{};
    for (0..400) |_| {
        var lamps: [shadow_atlas.most_lights]Lamp = undefined;
        var count: usize = 0;
        for (0..80) |entity| {
            if (count == lamps.len or dice.uintLessThan(u32, 10) == 0) continue;
            lamps[count] = lampOf(@intCast(entity), entity % 3 == 0, @exp(dice.float(f32) * 6 + 2));
            count += 1;
        }
        atlas.choose(lamps[0..count]);
        try expectApart(&atlas);
        for (&atlas.slots) |*slot| {
            // A light has all of its maps or none.
            if (slot.used) for (slot.now[0..slot.wanted.faces()]) |place| try expectEqual(slot.side > 0, place != null);
            if (slot.used and slot.side > 0) slot.drawn = true;
        }
    }
}
