//! The `nav_mesh` debug layer on vertices (docs/NAVIGATION.md → "Seeing it"):
//! what is drawn lies on the ground agents walk on, and only there.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const nav_draw = @import("nav_draw.zig");
const nav_cuts = @import("nav_cuts.zig");
const tile_mod = @import("../nav/tile.zig");
const mesh_mod = @import("../nav/mesh.zig");
const pen_mod = @import("pen.zig");
const overlay_batch = @import("../gpu/overlay_batch.zig");
const system = @import("../nav/system.zig");
const questions = @import("../nav/questions.zig");
const test_stage = @import("../nav/test_stage.zig");
const Shown = @import("../nav/shown.zig").Shown;
const Entity = test_stage.Entity;
const Stage = test_stage.Stage;

const View = pen_mod.View;
const reader: system.Reader = .{};

/// Looking straight down from 50 m: x and z are exact, and a point is drawn
/// 2 cm above where it is.
fn topView() View {
    const view = math.lookToRh(math.vec3(0, 50, 0), math.vec3(0, -1, 0), math.vec3(0, 0, -1));
    const proj = math.orthographicOffCenterRh(-30 * 800.0 / 600.0, 30 * 800.0 / 600.0, 30, -30, 0.1, 200);
    return View.init(view, proj, 800, 600);
}

/// As many as it takes.
const all_looks = std.math.maxInt(usize);

/// From `eye`, a little downwards along -Z.
fn viewFrom(eye: math.Vec) View {
    const proj = math.perspectiveFovRh(math.toRadians(60), 800.0 / 600.0, 0.1, 2000);
    return View.init(math.lookToRh(eye, math.vec3(0, -0.5, -1), math.vec3(0, 1, 0)), proj, 800, 600).withStroke(2);
}

const Drawn = struct {
    batch: overlay_batch.Batch = .init(testing.allocator),
    kept: nav_draw.Kept = .init(testing.allocator),

    fn deinit(self: *Drawn) void {
        self.batch.deinit();
        self.kept.deinit();
    }

    /// Draw the layer afresh. Answers the shapes drawn.
    fn draw(self: *Drawn, stage: *const Stage) !u32 {
        self.batch.reset();
        var pen: pen_mod.Pen = .init(&self.batch, topView());
        return nav_draw.draw(&pen, &stage.fixture.world, &self.kept, all_looks);
    }

    /// Draw it as `pen` would, and once more with nothing kept: every vertex is
    /// the same. Answers whether the ground was drawn anew for it.
    fn drawsAnew(self: *Drawn, stage: *const Stage, view: View, budget: usize) !bool {
        var fresh: Drawn = .{};
        defer fresh.deinit();
        const before = self.kept.drawn;
        var pens: [2]pen_mod.Pen = undefined;
        var shapes: [2]u32 = undefined;
        for ([2]*Drawn{ self, &fresh }, &pens, &shapes) |own, *pen, *number| {
            own.batch.reset();
            pen.* = .init(&own.batch, view);
            pen.budget = budget;
            // Another layer has drawn before it.
            try pen.hairline(math.vec3(0, 1, 0), math.vec3(1, 1, 0), nav_draw.way_color);
            number.* = try nav_draw.draw(pen, &stage.fixture.world, &own.kept, all_looks);
        }
        try testing.expect(fresh.batch.triangles.items.len > 0);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(fresh.batch.triangles.items), std.mem.sliceAsBytes(self.batch.triangles.items));
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(fresh.batch.lines.items), std.mem.sliceAsBytes(self.batch.lines.items));
        try testing.expectEqual(shapes[1], shapes[0]);
        try testing.expectEqual(pens[1].budget, pens[0].budget);
        try testing.expectEqual(pens[1].truncated, pens[0].truncated);
        // The layers after it have what is kept for them.
        try testing.expect(pens[0].budget >= @min(budget - 2, pen_mod.max_vertices / 4));
        return self.kept.drawn != before;
    }

    /// The height of the ground drawn over a place, or null when none is.
    fn over(self: *const Drawn, x: f32, z: f32) ?f32 {
        const list = self.batch.triangles.items;
        var at: usize = 0;
        while (at + 2 < list.len) : (at += 3) {
            const one = list[at].position;
            const two = list[at + 1].position;
            const three = list[at + 2].position;
            const whole = (two[0] - one[0]) * (three[2] - one[2]) - (two[2] - one[2]) * (three[0] - one[0]);
            if (@abs(whole) < 1e-9) continue;
            const along = ((x - one[0]) * (three[2] - one[2]) - (z - one[2]) * (three[0] - one[0])) / whole;
            const across = ((two[0] - one[0]) * (z - one[2]) - (two[2] - one[2]) * (x - one[0])) / whole;
            if (along < 0 or across < 0 or along + across > 1) continue;
            return one[1] + (two[1] - one[1]) * along + (three[1] - one[1]) * across;
        }
        return null;
    }

    /// Whether a line of this colour comes within 20 cm of a place seen from above.
    fn lineNear(self: *const Drawn, x: f32, z: f32, color: pen_mod.Color) bool {
        const list = self.batch.lines.items;
        var at: usize = 0;
        while (at + 1 < list.len) : (at += 2) {
            if (!std.mem.eql(f32, list[at].color[0..3], color[0..3])) continue;
            const one = list[at].position;
            const along = [2]f32{ list[at + 1].position[0] - one[0], list[at + 1].position[2] - one[2] };
            const square = along[0] * along[0] + along[1] * along[1];
            const share = if (square > 0) std.math.clamp(((x - one[0]) * along[0] + (z - one[2]) * along[1]) / square, 0, 1) else 0;
            const off = [2]f32{ x - one[0] - along[0] * share, z - one[2] - along[1] * share };
            if (off[0] * off[0] + off[1] * off[1] < 0.04) return true;
        }
        return false;
    }
};

/// Have all of the level's ground built, and say that it is to be drawn.
fn show(stage: *Stage, own: *system.Navigation, carrier: Entity) !void {
    var ask: questions.Questions = try .ofOnlooker(own, &stage.fixture.world, &reader, &stage.pool);
    const view = try ask.viewFor(&.{});
    try ask.coverRound(&view, .{ 0, 0, 0 });
    try stage.fixture.world.setComponent(carrier, Shown, .{ .navigation = own, .ground = view.ground });
}

test "navmesh draw: the ground is filled where somebody can stand, with a line where it ends" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const floor = try stage.box(.{ -12, -1, -12 }, .{ 12, 0, 12 });
    _ = try stage.box(.{ -2, 0, -12 }, .{ 2, 3, 6 });
    const world = &stage.fixture.world;
    const mud = try stage.fixture.spawnAt("mud", math.vec3(8, 0, 8));
    var area: components.NavArea = .{ .size = math.vec3(2, 1, 2) };
    area.setName("mud");
    try world.setComponent(mud, components.NavArea, area);
    // One end of it is over nothing.
    const link = try stage.fixture.spawnAt("lift", math.vec3(-10, 0, -10));
    try world.setComponent(link, components.NavLink, .{ .start = math.vec3(0, 0, 0), .end = math.vec3(-6, 0, 0), .kind = .custom });
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    var drawn: Drawn = .{};
    defer drawn.deinit();

    // Nobody said what to draw yet.
    try testing.expectEqual(0, try drawn.draw(&stage));
    try show(&stage, &own, floor);
    try testing.expect(try drawn.draw(&stage) > 4);
    try testing.expectApproxEqAbs(0.1, drawn.over(6, -6).?, 0.02);
    try testing.expectApproxEqAbs(0.1, drawn.over(-6, 9).?, 0.02);
    // A body's radius beside the wall, and past the floor.
    try testing.expectEqual(null, drawn.over(2.2, 0));
    try testing.expectEqual(null, drawn.over(12.5, 0));
    try testing.expect(drawn.lineNear(2.4, -4, nav_draw.edge_color));
    try testing.expect(!drawn.lineNear(6, -4, nav_draw.edge_color));
    // Where a tile meets the next one the ground goes on.
    const side = own.grounds.at(0).mesh.settings.tileSize();
    try testing.expect(side < 11 and !drawn.lineNear(side, 4, nav_draw.edge_color));
    try testing.expect(drawn.lineNear(-13, -10, nav_draw.stuck_color));
    var found = false;
    for (drawn.batch.triangles.items) |*vertex| {
        if (std.mem.eql(f32, vertex.color[0..3], nav_draw.areaColor(2)[0..3])) found = true;
    }
    try testing.expect(found);
}

test "navmesh draw: over a hill it follows the ground" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const world = &stage.fixture.world;
    const hill = try stage.fixture.spawnAt("hill", math.vec3(0, -20, 0));
    try world.setComponent(hill, components.Collider, .{ .shape = .sphere, .radius = 20 });
    try world.setComponent(hill, components.RigidBody, .{ .motion = .static });
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    try show(&stage, &own, hill);
    var drawn: Drawn = .{};
    defer drawn.deinit();
    _ = try drawn.draw(&stage);
    var looked: u32 = 0;
    for (0..15) |row| for (0..15) |column| {
        const x = @as(f32, @floatFromInt(column)) * 1.3 - 9.1;
        const z = @as(f32, @floatFromInt(row)) * 1.3 - 9.1;
        const height = drawn.over(x, z) orelse continue;
        looked += 1;
        try testing.expectApproxEqAbs(@sqrt(400 - x * x - z * z) - 20 + 0.1, height, 0.1);
    };
    try testing.expect(looked > 200);
}

test "navmesh draw: on rolling ground all of it is drawn just over the ground" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const hills = try stage.fixture.spawnAt("hills", math.vec3(0, -4, 0));
    try stage.fixture.world.setComponent(hills, components.Terrain, .{ .size = 40, .resolution = 64, .height = 9, .frequency = 0.07, .seed = 5 });
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    try show(&stage, &own, hills);
    const mesh = &own.grounds.at(stage.fixture.world.getComponent(hills, Shown).?.ground).mesh;
    var drawn: Drawn = .{};
    defer drawn.deinit();
    _ = try drawn.draw(&stage);
    var looked: u32 = 0;
    var under: u32 = 0;
    var lowest: f32 = 1;
    var highest: f32 = -1;
    for (0..61) |row| for (0..61) |column| {
        const x = @as(f32, @floatFromInt(column)) * 0.3 - 9;
        const z = @as(f32, @floatFromInt(row)) * 0.3 - 9;
        const height = drawn.over(x, z) orelse continue;
        const spot = mesh.nearest(.{ x, height, z }, .{ 0.001, 1, 0.001 }) orelse continue;
        looked += 1;
        const over = height - spot.point[1] - 0.02;
        under += @intFromBool(over < 0);
        lowest = @min(lowest, over);
        highest = @max(highest, over);
    };
    errdefer std.debug.print("{d} of {d} places lie under the ground; from {d:.3} to {d:.3} m over it\n", .{ under, looked, lowest, highest });
    try testing.expect(looked > 2500);
    try testing.expect(under * 500 < looked and lowest > -0.03);
    try testing.expect(highest < 0.16);
    // Few enough pieces for hundreds of metres of it.
    try testing.expect(drawn.batch.triangles.items.len / 3 < 10_000);
}

test "navmesh draw: ground that is the same and seen from the same place is not drawn anew" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const world = &stage.fixture.world;
    const hills = try stage.fixture.spawnAt("hills", math.vec3(0, -4, 0));
    try world.setComponent(hills, components.Terrain, .{ .size = 30, .resolution = 32, .height = 6, .frequency = 0.07, .seed = 5 });
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    var drawn: Drawn = .{};
    defer drawn.deinit();
    const all = pen_mod.max_vertices;
    const here = viewFrom(math.vec3(0, 9, 14));
    const there = viewFrom(math.vec3(0.1, 9, 14));

    try show(&stage, &own, hills);
    try testing.expect(try drawn.drawsAnew(&stage, here, all));
    for (0..3) |_| {
        try show(&stage, &own, hills);
        try testing.expect(!try drawn.drawsAnew(&stage, here, all));
    }
    // Other layers drew more before it, and there is still room.
    try testing.expect(!try drawn.drawsAnew(&stage, here, all - 600));

    // From elsewhere, in other strokes, in a level a floating origin has moved.
    try testing.expect(try drawn.drawsAnew(&stage, there, all));
    try testing.expect(try drawn.drawsAnew(&stage, there.withStroke(3), all));
    world.getComponentMut(hills, Shown).?.lay.origin = .{ 64, 0, 0 };
    try testing.expect(try drawn.drawsAnew(&stage, there.withStroke(3), all));
    try testing.expect(!try drawn.drawsAnew(&stage, there.withStroke(3), all));

    // Another level: something stands on it, some of it is mud, and neither is there any more.
    try show(&stage, &own, hills);
    try testing.expect(try drawn.drawsAnew(&stage, here, all));
    const tower = try stage.box(.{ 2, -8, 2 }, .{ 5, 6, 5 });
    try show(&stage, &own, hills);
    try testing.expect(try drawn.drawsAnew(&stage, here, all));
    try stage.patch(.{ -5, -5 }, .{ 3, 3 }, 4);
    try show(&stage, &own, hills);
    try testing.expect(try drawn.drawsAnew(&stage, here, all));
    world.destroyEntity(tower);
    try show(&stage, &own, hills);
    try testing.expect(try drawn.drawsAnew(&stage, here, all));
    try testing.expect(!try drawn.drawsAnew(&stage, here, all));

    // No room for all of it: what is drawn is a matter of how much there is.
    const few = all / 4 + 3000;
    try testing.expect(try drawn.drawsAnew(&stage, here, few));
    try testing.expect(drawn.kept.truncated);
    try testing.expect(!try drawn.drawsAnew(&stage, here, few));
    try testing.expect(try drawn.drawsAnew(&stage, here, few + 900));
    try testing.expect(try drawn.drawsAnew(&stage, here, all));
    try testing.expect(!drawn.kept.truncated);
}

/// Rolling ground of `size` metres a side.
fn hillsOf(stage: *Stage, size: f32) !Entity {
    const hills = try stage.fixture.spawnAt("hills", math.vec3(0, -4, 0));
    try stage.fixture.world.setComponent(hills, components.Terrain, .{ .size = size, .resolution = 32, .height = 6, .frequency = 0.07, .seed = 5 });
    return hills;
}

test "navmesh draw: while the camera moves the ground is not cut again, and a change cuts only what changed" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const hills = try hillsOf(&stage, 40);
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    var drawn: Drawn = .{};
    defer drawn.deinit();
    const all = pen_mod.max_vertices;
    try show(&stage, &own, hills);
    try testing.expect(try drawn.drawsAnew(&stage, viewFrom(math.vec3(0, 9, 14)), all));
    const cuts = &drawn.kept.cuts;
    const whole = cuts.looks;
    const fine = drawn.batch.triangles.items.len;
    try testing.expect(whole > 1000);
    for (1..20) |step| {
        const x: f32 = @floatFromInt(step);
        try testing.expect(try drawn.drawsAnew(&stage, viewFrom(math.vec3(x * 0.7 - 8, 9 + x * 0.2, 14 - x)), all));
    }
    try testing.expectEqual(whole, cuts.looks);

    // One corner of it is another one.
    const tower = try stage.box(.{ 12, -8, 12 }, .{ 13, 6, 13 });
    try show(&stage, &own, hills);
    try testing.expect(try drawn.drawsAnew(&stage, viewFrom(math.vec3(0, 9, 14)), all));
    try testing.expect(cuts.looks > whole and cuts.looks - whole < whole / 3);
    stage.fixture.world.destroyEntity(tower);

    // From far off it is coarser, and near by as fine as before.
    try show(&stage, &own, hills);
    try testing.expect(try drawn.drawsAnew(&stage, viewFrom(math.vec3(0, 300, 600)), all));
    try testing.expect(drawn.batch.triangles.items.len < fine / 2);
    try testing.expect(try drawn.drawsAnew(&stage, viewFrom(math.vec3(0, 9, 14)), all));
    try testing.expectEqual(fine, drawn.batch.triangles.items.len);
}

test "navmesh draw: what a tile was cut into is not taken for it in other cells, nor beside other ground" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const floor = try stage.box(.{ -30, -1, -30 }, .{ 30, 0, 30 });
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    try show(&stage, &own, floor);
    const mesh = &own.grounds.at(0).mesh;
    var cuts: nav_cuts.Cuts = .init(testing.allocator);
    defer cuts.deinit();
    const Tile = struct {
        fn cut(all: *nav_cuts.Cuts, of: *const mesh_mod.Mesh) !*const nav_cuts.Cut {
            try all.begin(of, all_looks);
            all.want(0, 10);
            return (try all.of(of, 0)).?;
        }
        fn corner(of: *const mesh_mod.Mesh) [3]f32 {
            var buffer: [tile_mod.max_corners][3]f32 = undefined;
            return of.cornersOf(.{ .item = 0, .slot = 0, .salt = of.slots.items[0].salt }, &buffer)[0];
        }
    };
    // In the middle of the floor: ground goes on all round it.
    const cut = try Tile.cut(&cuts, mesh);
    try testing.expectEqual(0, cut.ends);
    try testing.expectEqual(Tile.corner(mesh), cut.pieces.items[0].corners[0]);

    var wider = mesh.*;
    wider.settings.cell *= 2;
    try testing.expectEqual(Tile.corner(&wider), (try Tile.cut(&cuts, &wider)).pieces.items[0].corners[0]);
    try testing.expectEqual(Tile.corner(mesh), (try Tile.cut(&cuts, mesh)).pieces.items[0].corners[0]);

    // The tile beside it is another one, with no ground up to this one any more.
    var alone = mesh.*;
    alone.slots = try mesh.slots.clone(testing.allocator);
    defer alone.slots.deinit(testing.allocator);
    alone.slots.items[0].crossings[2] = &.{};
    alone.revision += 1;
    try testing.expectEqual(1, (try Tile.cut(&cuts, &alone)).ends);
    try testing.expectEqual(0, (try Tile.cut(&cuts, mesh)).ends);
}

test "navmesh draw: where a finer tile meets a coarser one, both have the same height" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const hills = try hillsOf(&stage, 90);
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    try show(&stage, &own, hills);
    var drawn: Drawn = .{};
    defer drawn.deinit();
    // The near edge is 20 m off, the far one 110 m.
    try testing.expect(try drawn.drawsAnew(&stage, viewFrom(math.vec3(0, 10, 65)), pen_mod.max_vertices));
    const mesh = &own.grounds.at(stage.fixture.world.getComponent(hills, Shown).?.ground).mesh;
    const Border = struct {
        /// The height a tile is drawn at `along` its border, or null where it ends before.
        fn at(tile: *const tile_mod.Tile, cut: *const nav_cuts.Cut, side: usize, along: f32) ?f32 {
            const axis: usize = if (side % 2 == 0) 2 else 0;
            for (cut.lines.items) |*line| {
                if (tile.polygons[line.item].sides[line.edge] != side) continue;
                const low = @min(line.from[axis], line.to[axis]);
                const high = @max(line.from[axis], line.to[axis]);
                if (along < low or along > high or high - low < 1e-4) continue;
                return line.from[1] + (line.to[1] - line.from[1]) * (along - line.from[axis]) / (line.to[axis] - line.from[axis]);
            }
            return null;
        }
    };
    const list = drawn.kept.cuts.list.items;
    var looked: usize = 0;
    var worst: f32 = 0;
    for (mesh.slots.items, list) |*slot, *cut| {
        if (!slot.used) continue;
        for (slot.beside, 0..) |beside, side| {
            if (beside >= list.len or list[beside].steps.?.own == cut.steps.?.own) continue;
            const axis: usize = if (side % 2 == 0) 2 else 0;
            for (cut.lines.items) |*line| {
                if (slot.tile.polygons[line.item].sides[line.edge] != side) continue;
                const other = Border.at(&mesh.slots.items[beside].tile, &list[beside], (side + 2) % 4, line.from[axis]) orelse continue;
                looked += 1;
                worst = @max(worst, @abs(other - line.from[1]));
            }
        }
    }
    errdefer std.debug.print("{d} places on borders; {d:.3} m apart at most\n", .{ looked, worst });
    try testing.expect(looked > 100);
    try testing.expect(worst < 0.005);
}

test "navmesh draw: ground that takes more looks than a picture may is there a few pictures later, the nearest first" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const world = &stage.fixture.world;
    const hills = try hillsOf(&stage, 40);
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    try show(&stage, &own, hills);
    // Over one corner of it.
    const view = viewFrom(math.vec3(14, 6, 14));
    var whole: Drawn = .{};
    defer whole.deinit();
    try testing.expect(try whole.drawsAnew(&stage, view, pen_mod.max_vertices));
    var drawn: Drawn = .{};
    defer drawn.deinit();
    const cuts = &drawn.kept.cuts;
    const few = 600;
    // The most one tile takes: a tile is cut in one go.
    const most = whole.kept.cuts.looks / 4;
    const Live = struct {
        fn picture(it: *Drawn, on: *const Stage, from: View) !usize {
            it.batch.reset();
            var pen: pen_mod.Pen = .init(&it.batch, from);
            const looks = it.kept.cuts.looks;
            _ = try nav_draw.draw(&pen, &on.fixture.world, &it.kept, few);
            return @intCast(it.kept.cuts.looks - looks);
        }
    };
    var before: usize = 0;
    var pictures: usize = 0;
    while (true) {
        pictures += 1;
        try testing.expect(try Live.picture(&drawn, &stage, view) < few + most);
        const now = drawn.batch.triangles.items.len;
        try testing.expect(now > before);
        before = now;
        // From here to the far corner: nothing is there before what is nearer.
        var there: usize = 0;
        for ([_]f32{ 13, 6, -1, -8, -15 }, 0..) |place, at| {
            if (drawn.over(place, place) == null) continue;
            try testing.expectEqual(at, there);
            there += 1;
        }
        try testing.expect(there >= 1 and (pictures > 1 or there < 5));
        if (!cuts.behind) break;
    }
    try testing.expect(pictures > 3 and pictures < 200);
    // Whole now: it is the picture that had it all at once, and stays that.
    whole.batch.reset();
    var pen: pen_mod.Pen = .init(&whole.batch, view);
    _ = try nav_draw.draw(&pen, world, &whole.kept, all_looks);
    for (0..2) |_| {
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(whole.batch.triangles.items), std.mem.sliceAsBytes(drawn.batch.triangles.items));
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(whole.batch.lines.items), std.mem.sliceAsBytes(drawn.batch.lines.items));
        try testing.expectEqual(0, try Live.picture(&drawn, &stage, view));
    }

    // Farther off it should be coarser: until it is, it stays as it was cut.
    const far = viewFrom(math.vec3(14, 300, 600));
    _ = try Live.picture(&drawn, &stage, far);
    try testing.expect(cuts.behind);
    try testing.expect(drawn.over(-15, -15) != null and drawn.over(13, 13) != null);
    while (cuts.behind) _ = try Live.picture(&drawn, &stage, far);

    // Something else stands there: what was cut of the ground before is not drawn for it.
    _ = try stage.box(.{ -17, -8, -17 }, .{ -5, 9, -5 });
    try show(&stage, &own, hills);
    drawn.batch.reset();
    pen = .init(&drawn.batch, far);
    _ = try nav_draw.draw(&pen, world, &drawn.kept, 0);
    try testing.expect(cuts.behind);
    try testing.expectEqual(null, drawn.over(-10, -10));
    try testing.expect(drawn.over(13, 13) != null);
    while (cuts.behind) _ = try Live.picture(&drawn, &stage, far);
    try testing.expect(drawn.over(-10, -10).? > 8);
}

test "navmesh draw: while they walk, each agent is a ring with its way before it" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const floor = try stage.box(.{ -12, -1, -12 }, .{ 12, 0, 12 });
    _ = try stage.box(.{ -0.2, 0, -12 }, .{ 0.2, 3, 6 });
    const cat = try stage.agent(.{ -8, 0, -4 }, test_stage.sentTo(.{ 8, 0, -4 }));
    // As near as it gets from the start.
    const lost = try stage.agent(.{ 11.7, 0, 9 }, test_stage.sentTo(.{ 60, 0, 9 }));
    try stage.run(0.8);
    try stage.fixture.world.setComponent(floor, Shown, .{ .navigation = &stage.navigation, .plays = true });
    var drawn: Drawn = .{};
    defer drawn.deinit();
    _ = try drawn.draw(&stage);
    const at = stage.at(cat);
    try testing.expect(drawn.lineNear(at[0] + 0.4, at[2], nav_draw.walking_color));
    // Round the end of the wall and on to where it was sent.
    try testing.expect(drawn.lineNear(0, 6.5, nav_draw.way_color));
    try testing.expect(drawn.lineNear(8, -4, nav_draw.way_color));
    try testing.expect(!drawn.lineNear(0, 0, nav_draw.way_color));
    try testing.expectEqual(.stuck, stage.walker(lost).state);
    try testing.expect(drawn.lineNear(stage.at(lost)[0] + 0.4, 9, nav_draw.stuck_color));
}

test "navmesh draw: in a wide level the ground round the camera is drawn, though more than fits was built before it" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const floor = try stage.box(.{ -30, -1, -30 }, .{ 30, 0, 30 });
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    try show(&stage, &own, floor);
    const mesh = &own.grounds.at(0).mesh;
    const side = mesh.settings.tileSize();
    // A strip of 2,400 tiles, each a copy of the one in the middle of the floor. The camera is over its east end.
    const west = 100;
    const east = 160;
    for (west..east) |x| for (0..40) |z| {
        var copy = try mesh.slots.items[0].tile.clone(testing.allocator);
        copy.x = @intCast(x);
        copy.z = @intCast(z);
        try mesh.place(copy, own.now);
    };
    try mesh.settle();
    var drawn: Drawn = .{};
    defer drawn.deinit();
    const eye = [2]f32{ (east - 0.5) * side, 20.5 * side };
    var pen: pen_mod.Pen = .init(&drawn.batch, viewFrom(math.vec3(eye[0], 12, eye[1])));
    _ = try nav_draw.draw(&pen, &stage.fixture.world, &drawn.kept, all_looks);
    try testing.expect(!pen.truncated);
    for (0..40) |z| {
        const across = (@as(f32, @floatFromInt(z)) + 0.5) * side;
        try testing.expect(drawn.over(eye[0], across) != null);
        try testing.expect(drawn.over(eye[0] - 40 * side, across) != null);
        try testing.expectEqual(null, drawn.over((west + 0.5) * side, across));
    }
}

test "navmesh draw: the picture is the same whichever ground was built first" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const floor = try stage.box(.{ -30, -1, -30 }, .{ 30, 0, 30 });
    var navigations: [2]system.Navigation = @splat(.init(testing.allocator, testing.allocator));
    defer for (&navigations) |*navigation| navigation.deinit();
    var pictures: [2]Drawn = .{ .{}, .{} };
    defer for (&pictures) |*picture| picture.deinit();
    // Somebody asked about one corner before.
    var ask: questions.Questions = try .ofOnlooker(&navigations[1], &stage.fixture.world, &reader, &stage.pool);
    _ = try ask.cover(&(try ask.viewFor(&.{})), .{ 15, 15 }, .{ 29, 29 });
    for (&navigations, &pictures) |*navigation, *picture| {
        try show(&stage, navigation, floor);
        // From over the middle, where every tile has others as far away as it is.
        _ = try picture.draw(&stage);
    }
    const one = &navigations[0].grounds.at(0).mesh;
    const other = &navigations[1].grounds.at(0).mesh;
    try testing.expectEqual(one.count(), other.count());
    try testing.expect(one.slots.items[0].tile.x != other.slots.items[0].tile.x);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(pictures[0].batch.triangles.items), std.mem.sliceAsBytes(pictures[1].batch.triangles.items));
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(pictures[0].batch.lines.items), std.mem.sliceAsBytes(pictures[1].batch.lines.items));
}
