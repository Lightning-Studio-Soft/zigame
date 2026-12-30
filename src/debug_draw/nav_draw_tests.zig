//! The `nav_mesh` debug layer on vertices (docs/NAVIGATION.md → "Seeing it"):
//! what is drawn lies on the ground agents walk on, and only there.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const nav_draw = @import("nav_draw.zig");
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
        return nav_draw.draw(&pen, &stage.fixture.world, &self.kept);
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
            number.* = try nav_draw.draw(pen, &stage.fixture.world, &own.kept);
        }
        try testing.expect(fresh.batch.triangles.items.len > 0);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(fresh.batch.triangles.items), std.mem.sliceAsBytes(self.batch.triangles.items));
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(fresh.batch.lines.items), std.mem.sliceAsBytes(self.batch.lines.items));
        try testing.expectEqual(shapes[1], shapes[0]);
        try testing.expectEqual(pens[1].budget, pens[0].budget);
        try testing.expectEqual(pens[1].truncated, pens[0].truncated);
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
    const proj = math.perspectiveFovRh(math.toRadians(60), 800.0 / 600.0, 0.1, 500);
    const here = View.init(math.lookToRh(math.vec3(0, 9, 14), math.vec3(0, -0.5, -1), math.vec3(0, 1, 0)), proj, 800, 600).withStroke(2);
    const there = View.init(math.lookToRh(math.vec3(0.1, 9, 14), math.vec3(0, -0.5, -1), math.vec3(0, 1, 0)), proj, 800, 600).withStroke(2);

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
