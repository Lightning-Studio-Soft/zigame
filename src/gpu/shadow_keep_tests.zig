//! `gpu/shadow_keep.zig` without a GPU: what a kept shadow map draws again, and
//! where in a map that goes round a place on the ground is.
const std = @import("std");
const math = @import("../math/vec.zig");
const culling = @import("culling.zig");
const shadow = @import("shadow_system.zig");
const keep = @import("shadow_keep.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Rect = keep.Rect;
const Region = keep.Region;

const side = 1024;
const slope = math.vec3(0.4, -1, 0.25);

fn cascadeAt(center: [3]f32) shadow.SunShadow {
    return shadow.buildSunShadow(slope, .{ .center = math.vec3(center[0], center[1], center[2]), .radius = 20 }, side);
}

fn clipOf(matrix: math.Mat, place: [3]f32) [3]f32 {
    const rows = [4][4]f32{ matrix[0], matrix[1], matrix[2], matrix[3] };
    var clip = rows[3];
    for (0..3) |axis| for (0..4) |lane| {
        clip[lane] += place[axis] * rows[axis][lane];
    };
    return .{ clip[0] / clip[3], clip[1] / clip[3], clip[2] / clip[3] };
}

fn boxAt(middle: [3]f32, half: f32) culling.Box {
    return .{
        .min = .{ middle[0] - half, middle[1] - half, middle[2] - half },
        .max = .{ middle[0] + half, middle[1] + half, middle[2] + half },
    };
}

test "shadow keep: a rectangle is cut where the map goes round" {
    var out: [4]keep.Tile = undefined;
    try expectEqual(1, keep.tiles(.square(64), 64, &out).len);
    try expectEqual(0, keep.tiles(.{ .x0 = 3, .y0 = 3, .x1 = 3, .y1 = 9 }, 64, &out).len);
    const cut = keep.tiles(.{ .x0 = -10, .y0 = 60, .x1 = 20, .y1 = 70 }, 64, &out);
    try expectEqual(4, cut.len);
    var area: u64 = 0;
    for (cut) |tile| {
        try expect(Rect.square(64).holds(tile.rect));
        area += tile.rect.area();
    }
    try expectEqual(300, area);
    try expectEqual(keep.Tile{ .across = -1, .down = 0, .rect = .{ .x0 = 54, .y0 = 60, .x1 = 64, .y1 = 64 } }, cut[0]);
}

test "shadow keep: a region holds all that was put in it, in few rectangles" {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    for (0..200) |_| {
        var region = Region.none;
        var put: [20]Rect = undefined;
        for (&put) |*rect| {
            const x0 = random.intRangeLessThan(i32, -500, 500);
            const y0 = random.intRangeLessThan(i32, -500, 500);
            rect.* = .{ .x0 = x0, .y0 = y0, .x1 = x0 + random.intRangeAtMost(i32, 1, 90), .y1 = y0 + random.intRangeAtMost(i32, 1, 90) };
            region.add(rect.*);
        }
        try expect(region.count <= Region.most);
        for (put) |rect| {
            const held = for (region.slice()) |known| {
                if (known.holds(rect)) break true;
            } else false;
            try expect(held);
        }
    }
}

test "shadow keep: a cascade that slid finds every place where the first one drew it" {
    const first = shadow.buildSunShadowWith(slope, .{ .center = math.vec3(0, 0, 0), .radius = 20 }, side, keep.sun_slack);
    const sun = keep.Sun{ .anchor = first, .side = side, .slack = keep.sun_slack };
    var prng = std.Random.DefaultPrng.init(3);
    const random = prng.random();
    var slid: usize = 0;
    for (0..200) |_| {
        const center = [3]f32{ random.float(f32) * 90 - 45, 0, random.float(f32) * 90 - 45 };
        const wanted = cascadeAt(center);
        const use = sun.use(&wanted, side) orelse continue;
        slid += 1;
        // The window is the one today's cascade has, to the texel.
        const offset = keep.Sun.offset(use.window, side);
        const place = [3]f32{ center[0] + random.float(f32) * 20 - 10, random.float(f32), center[2] + random.float(f32) * 20 - 10 };
        const looked = clipOf(use.cascade.view_proj, place);
        const today = clipOf(wanted.view_proj, place);
        for (0..2) |axis| try expect(@abs(looked[axis] - today[axis]) * side / 2 < 0.02);
        const u = @mod((looked[0] + 1) / 2 + offset[0], 1) * side;
        const v = @mod((1 - looked[1]) / 2 + offset[1], 1) * side;
        // And where it is drawn: in one of the windows around the first.
        var out: [4]keep.Tile = undefined;
        const rect = keep.rectOf(boxAt(place, 0.001), first.view_proj, side, use.window).?;
        var found = false;
        for (keep.tiles(rect, side, &out)) |tile| {
            const drawn = clipOf(first.neighbour(tile.across, -tile.down), place);
            const x = (drawn[0] + 1) / 2 * side;
            const y = (1 - drawn[1]) / 2 * side;
            if (@abs(x - u) < 0.02 and @abs(y - v) < 0.02) found = true;
            try expect(@abs(drawn[2] - looked[2]) < 1e-5);
        }
        try expect(found);
    }
    try expect(slid > 20);
}

test "shadow keep: a map is not drawn when nothing changed, and then only where it did" {
    const first = cascadeAt(.{ 0, 0, 0 });
    var map = keep.Map{};
    const whole = Rect.square(side);
    var want = keep.Want{ .view_proj = first.view_proj, .side = side, .window = whole, .mark = 1, .changes = .{} };
    try expectEqual(whole, map.plan(&want).front.rects[0]);
    try expect(map.plan(&want).isEmpty());
    // One caster there.
    const boxes = [_]culling.Box{boxAt(.{ 0, 1, 0 }, 0.5)};
    want.changes = .{ .boxes = .{ &boxes, &.{} } };
    const again = map.plan(&want);
    try expectEqual(1, again.front.count);
    try expect(again.front.area() < 100 * 100);
    want.changes = .{};
    // Eight texels to the right and three up.
    want.window = .{ .x0 = 8, .y0 = -3, .x1 = side + 8, .y1 = side - 3 };
    const strips = map.plan(&want);
    try expectEqual(@as(u64, 8 * side + 3 * (side - 8)), strips.front.area());
    // Another light.
    want.view_proj = cascadeAt(.{ 5, 0, 0 }).view_proj;
    try expectEqual(@as(u64, side * side), map.plan(&want).front.area());
    map.forget();
    try expectEqual(@as(u64, side * side), map.plan(&want).front.area());
}

test "shadow keep: where something moved the map is as without it, then it is drawn over" {
    const first = cascadeAt(.{ 0, 0, 0 });
    const here = Rect{ .x0 = 10, .y0 = 10, .x1 = 40, .y1 = 40 };
    const there = Rect{ .x0 = 200, .y0 = 10, .x1 = 230, .y1 = 40 };
    var want = keep.Want{ .view_proj = first.view_proj, .side = side, .window = .square(side), .mark = 1, .changes = .{} };
    // Few triangles: what stands still is drawn again under it. Many: it has a back.
    for ([_]u64{ 1000, 1 << 40 }, [_]bool{ false, true }) |triangles, backed| {
        var map = keep.Map{};
        want.triangles = triangles;
        want.movers = .none;
        _ = map.plan(&want);
        want.movers = .of(here);
        const begun = map.plan(&want);
        try expectEqual(backed, begun.backed);
        try expectEqual(backed, !begun.back.isEmpty());
        try expectEqual(here, begun.movers.rects[0]);
        want.movers = .of(there);
        const moved = map.plan(&want);
        try expectEqual(here, moved.front.rects[0]);
        try expectEqual(1, moved.front.count);
        try expect(moved.back.isEmpty());
        try expectEqual(there, moved.movers.rects[0]);
        want.movers = .none;
        const gone = map.plan(&want);
        try expectEqual(there, gone.front.rects[0]);
        try expect(gone.movers.isEmpty());
        try expect(map.plan(&want).isEmpty());
    }
}

test "shadow keep: a map there is no memory for has no back, and is drawn right without" {
    const here = Rect{ .x0 = 10, .y0 = 10, .x1 = 40, .y1 = 40 };
    const there = Rect{ .x0 = 200, .y0 = 10, .x1 = 230, .y1 = 40 };
    var want = keep.Want{ .view_proj = cascadeAt(.{ 0, 0, 0 }).view_proj, .side = side, .window = .square(side), .mark = 1, .changes = .{}, .triangles = 1 << 40 };
    var map = keep.Map{};
    want.room = false;
    want.movers = .of(here);
    const begun = map.plan(&want);
    try expect(!begun.backed and begun.back.isEmpty());
    want.room = true;
    try expect(map.plan(&want).backed);
    // It is taken away again: what stands still is drawn where something was.
    want.room = false;
    want.movers = .of(there);
    const moved = map.plan(&want);
    try expect(!moved.backed and moved.back.isEmpty());
    try expectEqual(here, moved.front.rects[0]);
    try expectEqual(there, moved.movers.rects[0]);
}

test "shadow keep: nothing that throws a shadow into a part of a map is outside its volume" {
    var prng = std.Random.DefaultPrng.init(11);
    const random = prng.random();
    const faces = shadow.buildPointLightMatrices(math.vec3(1, 3, 2), 12);
    const matrices = [_]math.Mat{ cascadeAt(.{ 0, 0, 0 }).view_proj, faces[0], faces[3], faces[4] };
    for (matrices) |matrix| for (0..500) |_| {
        const place = [3]f32{ random.float(f32) * 16 - 8, random.float(f32) * 8 - 2, random.float(f32) * 16 - 8 };
        const rect = keep.rectOf(boxAt(place, 0.001), matrix, side, .square(side)) orelse continue;
        const depth = clipOf(matrix, place)[2];
        if (depth < 0 or depth > 1) continue;
        for (keep.volumeOf(matrix, rect, side)) |plane| {
            try expect(plane[0] * place[0] + plane[1] * place[1] + plane[2] * place[2] + plane[3] > -1e-3);
        }
    };
}
