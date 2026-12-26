//! **Thin shafts of light in the air** (docs/RENDERING.md → "Air that light
//! shines through"), measured: a room of boards with narrow gaps between them, a
//! low sun outside. Everything in it is black, so that all the light in a picture
//! is the air's. What a picture should show is known: the same picture with every
//! cell asking the sun's map at 256 points (`Air.map_points`).
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const numbers = @import("../environment/air.zig");
const air_blocks = @import("air_blocks.zig");
const air_block_turns = @import("air_block_turns.zig");
const gpu_errors = @import("gpu_errors.zig");
const reference_picture = @import("reference_picture.zig");

const allocator = std.testing.allocator;
const width: u32 = 640;
const height: u32 = 360;
/// Pixels along the squares two pictures are compared by.
const square = 16;
/// Points of a cell that say what is right, and as many as do where something
/// moves: those pictures are many, and what is wrong in them is more.
const many = 256;
const enough = 64;

/// How far one picture is from another, in steps of 255, over squares of 16x16
/// pixels: a smear is as large as a cell or two, and a pixel's own noise is none.
const Apart = struct {
    worst: f64 = 0,
    mean: f64 = 0,
    /// The mean with its sign: below 0 the first picture is the darker one.
    lighter: f64 = 0,

    fn of(one: []const u8, other: []const u8) Apart {
        return over(square, one, other);
    }

    /// The same over squares of `side` pixels.
    fn over(comptime side: usize, one: []const u8, other: []const u8) Apart {
        var out = Apart{};
        const across = one.len / (4 * height) / side;
        const down = height / side;
        const squares: f64 = @floatFromInt(across * down);
        for (0..down) |row| for (0..across) |column| {
            const off = brightness(side, one, column, row) - brightness(side, other, column, row);
            out.worst = @max(out.worst, @abs(off));
            out.mean += @abs(off) / squares;
            out.lighter += off / squares;
        };
        return out;
    }

    fn brightness(comptime side: usize, pixels: []const u8, column: usize, row: usize) f64 {
        var sum: u64 = 0;
        for (row * side..(row + 1) * side) |y| for (column * side..(column + 1) * side) |x| {
            for (pixels[(y * (pixels.len / (4 * height)) + x) * 4 ..][0..3]) |channel| sum += channel;
        };
        return @as(f64, @floatFromInt(sum)) / (side * side * 3);
    }

    /// The worse of the two in each.
    fn with(self: Apart, other: Apart) Apart {
        return .{
            .worst = @max(self.worst, other.worst),
            .mean = @max(self.mean, other.mean),
            .lighter = if (@abs(other.lighter) > @abs(self.lighter)) other.lighter else self.lighter,
        };
    }

    fn print(self: Apart, what: []const u8) void {
        std.debug.print("{s}: at worst {d:.2} of 255 apart, {d:.3} on average, {d:.3} lighter\n", .{ what, self.worst, self.mean, self.lighter });
    }
};

/// A black world in lit fog under a sun, and a window that looks at it.
const Place = struct {
    device: *headless.HeadlessDevice,
    renderer: world_renderer.WorldRenderer,
    world: World,
    target: world_renderer.ColorTarget,
    view: world_renderer.EntityCamera,
    sun: Entity,
    quality: numbers.Quality = .high,
    /// Pixels along the window; `height` down it.
    wide: u32 = width,
    time: f32 = 0,

    fn init(eye: [3]f32, toward: [3]f32, strength: f32) !Place {
        const device = try headless.sharedDevice();
        var world = World.init(allocator);
        errdefer world.deinit();
        const sky = try world.createNamedEntity("Sky");
        try world.setComponent(sky, components.Environment, .{
            .sky = .color,
            .sky_color = .{ 0, 0, 0, 1 },
            .ambient_intensity = 0,
            .reflection_intensity = 0,
            .air = true,
            .air_density = 0.04,
        });
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = strength, .shadow_cascades = 3, .shadow_distance = 40 });
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        errdefer renderer.deinit();
        var view = world_renderer.EntityCamera.lookingAt(math.vec3(eye[0], eye[1], eye[2]), math.vec3(toward[0], toward[1], toward[2]));
        view.fov_y = math.toRadians(65.0);
        view.near = 0.05;
        view.far = 400;
        var place = Place{
            .device = device,
            .renderer = renderer,
            .world = world,
            .target = try .create(device.device, width, height),
            .view = view,
            .sun = sun,
        };
        _ = try place.box(.{ 2.5, -0.25, 3 }, .{ 60, 0.5, 60 });
        return place;
    }

    /// A room 5 m by 6, two sides of it boards 21 cm wide with gaps of 3 cm.
    fn barn() !Place {
        var place = try init(.{ 4.2, 1.6, 5.4 }, .{ 1.2, 1, 0.6 }, 40);
        errdefer place.deinit();
        try place.shine(100, 35);
        for (0..25) |index| _ = try place.box(.{ -0.02, 1.6, 0.05 + 0.24 * @as(f32, @floatFromInt(index)) }, .{ 0.03, 3.2, 0.21 });
        for (0..21) |index| _ = try place.box(.{ 0.1 + 0.24 * @as(f32, @floatFromInt(index)), 1.6, -0.02 }, .{ 0.21, 3.2, 0.03 });
        _ = try place.box(.{ 5.1, 1.6, 3 }, .{ 0.2, 3.2, 6.2 });
        _ = try place.box(.{ 2.5, 1.6, 6.1 }, .{ 5.2, 3.2, 0.2 });
        _ = try place.box(.{ 2.5, 3.3, 3 }, .{ 5.4, 0.2, 6.4 });
        return place;
    }

    /// A hall 16 m by 30, 8 m high, one long side of it boards 48 cm wide with gaps of 12 cm.
    fn hall() !Place {
        var place = try init(.{ 13, 2, 8 }, .{ 2, 3.4, -12 }, 30);
        errdefer place.deinit();
        try place.shine(100, 35);
        const light = place.world.getComponentMut(place.sun, components.LightComponent).?;
        light.shadow_distance = 60;
        for (0..51) |index| _ = try place.box(.{ -0.03, 4, 10 - 0.6 * @as(f32, @floatFromInt(index)) }, .{ 0.05, 8, 0.48 });
        _ = try place.box(.{ 8, -0.25, -5 }, .{ 200, 0.5, 200 });
        _ = try place.box(.{ 16.1, 4, -5 }, .{ 0.2, 8, 30.4 });
        _ = try place.box(.{ 8, 4, -20.3 }, .{ 16.4, 8, 0.2 });
        _ = try place.box(.{ 8, 4, 10.4 }, .{ 16.4, 8, 0.2 });
        _ = try place.box(.{ 8, 8.1, -5 }, .{ 16.6, 0.2, 31 });
        return place;
    }

    /// `count` leaves around the point `away` metres from `from` toward the sun,
    /// `reach` to all sides of it.
    fn leaves(self: *Place, count: u32, from: [3]f32, away: f32, reach: [3]f32, size: [3]f32) !void {
        const sun = self.world.getComponent(self.sun, Transform).?;
        const middle: [4]f32 = math.vec3(from[0], from[1], from[2]) + math.rotate(sun.rotation, math.vec3(0, 0, 1)) * math.splat(away);
        for (0..count) |index| {
            var at: [3]f32 = undefined;
            for (&at, reach, [_]usize{ 2, 3, 5 }, 0..) |*value, far, base, axis| value.* = middle[axis] + far * (2 * scattered(index, base) - 1);
            _ = try self.box(at, size);
        }
    }

    /// Another window, `pixels` along.
    fn widen(self: *Place, pixels: u32) !void {
        const target = try world_renderer.ColorTarget.create(self.device.device, pixels, height);
        self.target.deinit();
        self.target = target;
        self.wide = pixels;
    }

    fn look(self: *Place, eye: [3]f32, toward: [3]f32) void {
        const old = self.view;
        self.view = .lookingAt(math.vec3(eye[0], eye[1], eye[2]), math.vec3(toward[0], toward[1], toward[2]));
        self.view.fov_y = old.fov_y;
        self.view.near = old.near;
        self.view.far = old.far;
    }

    fn deinit(self: *Place) void {
        self.target.deinit();
        self.renderer.deinit();
        self.world.deinit();
    }

    fn box(self: *Place, at: [3]f32, size: [3]f32) !Entity {
        const entity = try self.world.createNamedEntity("Board");
        var renderer = components.MeshRenderer{};
        renderer.setMesh("cube");
        renderer.setMaterial("#000000");
        try self.world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(at[0], at[1], at[2])).withScaleVec(math.vec3(size[0], size[1], size[2])));
        try self.world.setComponent(entity, components.MeshRenderer, renderer);
        return entity;
    }

    fn move(self: *Place, entity: Entity, way: [3]f32) void {
        self.world.getComponentMut(entity, Transform).?.position += math.vec3(way[0], way[1], way[2]);
    }

    /// The sun `height_degrees` over the ground; at 0 around it stands behind
    /// the camera's +Z, at 90 over -X.
    fn shine(self: *Place, around: f32, height_degrees: f32) !void {
        const down = math.quatFromAxisAngle(math.vec3(1, 0, 0), math.toRadians(-height_degrees));
        const turned = math.quatFromAxisAngle(math.vec3(0, 1, 0), math.toRadians(-around));
        var placed = Transform.ident;
        placed.rotation = math.qmul(down, turned);
        try self.world.setComponent(self.sun, Transform, placed);
    }

    /// One more frame of the window.
    fn frame(self: *Place) !void {
        try self.renderer.renderWithSettings(&self.world, self.view.camera(), &self.target, self.time, .{ .air_quality = self.quality });
        self.time += 1.0 / 60.0;
    }

    /// What the window shows. Caller frees.
    fn shown(self: *Place) ![]u8 {
        return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &self.target);
    }

    /// A picture by itself, with every cell asking the sun's map at `points`
    /// points, one by one; 0: as it is drawn. Caller frees.
    fn picture(self: *Place, points: u32) ![]u8 {
        if (self.renderer.air == null) try self.frame();
        const air = &self.renderer.air.?.air;
        air.map_points = points;
        defer air.map_points = 0;
        return headless.renderToPixelsWithSettings(allocator, &self.renderer, self.device.instance, &self.world, self.view.camera(), self.wide, height, self.time, null, .{ .air_quality = self.quality });
    }

    /// How far the window is from what is right at this moment.
    fn off(self: *Place) !Apart {
        const now = try self.shown();
        defer allocator.free(now);
        const right = try self.picture(enough);
        defer allocator.free(right);
        return .of(now, right);
    }
};

test "thin shafts are what many points of every cell say, in a picture and in a window at rest" {
    // Of 16x16 pixels, in steps of 255: the most a square is off, and all of them on average.
    var place = try Place.barn();
    defer place.deinit();
    const right = try place.picture(many);
    defer allocator.free(right);
    const picture = try place.picture(0);
    defer allocator.free(picture);
    for (0..16) |_| try place.frame();
    const window = try place.shown();
    defer allocator.free(window);
    const still = Apart.of(picture, right);
    const rest = Apart.of(window, right);
    still.print("a picture");
    rest.print("a window at rest");
    for ([_]Apart{ still, rest }) |apart| {
        try std.testing.expect(apart.worst < 4.5 and apart.mean < 0.35);
        // Nor is it darker than it should be.
        try std.testing.expect(@abs(apart.lighter) < 0.5);
    }
}

/// Scenes that ask more of the blocks than a wall of boards.
const Hard = enum {
    /// Leaves between the sun and the boards: more behind each other than the two depths of a block.
    leaves,
    /// A hall 30 m long under a tree: the same, with the wide blocks of cells far away.
    under_a_tree,
    /// The camera in a shaft: cells smaller than any block.
    in_a_shaft,

    fn place(self: Hard) !Place {
        var made = switch (self) {
            .under_a_tree => try Place.hall(),
            else => try Place.barn(),
        };
        errdefer made.deinit();
        switch (self) {
            .leaves => try made.leaves(80, .{ 0, 1.6, 3 }, 7, .{ 2, 1.6, 3 }, .{ 0.02, 0.12, 0.12 }),
            .under_a_tree => try made.leaves(1800, .{ 0, 4, -6 }, 25, .{ 3, 4, 13 }, .{ 0.2, 0.03, 0.2 }),
            .in_a_shaft => made.look(.{ 0.6, 1.4, 3.2 }, .{ 3, 1.2, 1.5 }),
        }
        return made;
    }
};

test "leaves before the boards and a camera in a shaft leave the shafts right" {
    // The most a square is off, and all of them on average.
    const Case = struct { Hard, [2]f64 };
    var wrong: u32 = 0;
    for ([_]Case{
        .{ .leaves, .{ 4, 0.35 } },
        .{ .under_a_tree, .{ 4.5, 0.35 } },
        .{ .in_a_shaft, .{ 1.8, 0.25 } },
    }) |case| {
        const hard, const most = case;
        var place = try hard.place();
        defer place.deinit();
        const right = try place.picture(many);
        defer allocator.free(right);
        const picture = try place.picture(0);
        defer allocator.free(picture);
        const apart = Apart.of(picture, right);
        apart.print(@tagName(hard));
        if (!(apart.worst < most[0] and apart.mean < most[1])) wrong += 1;
    }
    try std.testing.expectEqual(0, wrong);
}

test "a camera that looks along a shaft, and windows of another shape, see the shafts as they are" {
    // Along a shaft all of its light is in one line of cells, and in one half of each: a cell that asks in its
    // middle alone, or asks blocks wider than itself, makes that line a fifth too dark (-23 and -29 here).
    // Another shape of the window cuts the picture into other cells.
    const Case = struct { what: []const u8, hall: bool, wide: u32 = width, eye: ?[2][3]f32 = null, most: [2]f64 };
    var wrong: u32 = 0;
    for ([_]Case{
        .{ .what = "along a shaft in the barn", .hall = false, .eye = .{ .{ 4.2, 1.6, 5.4 }, .{ 0, 1.2, 2.4 } }, .most = .{ 10, 0.8 } },
        .{ .what = "along a shaft in the hall", .hall = true, .eye = .{ .{ 14, 1.7, -4 }, .{ 0, 3.5, -6 } }, .most = .{ 11, 0.85 } },
        .{ .what = "the hall, 16 to 10", .hall = true, .wide = 576, .most = .{ 7, 0.45 } },
    }) |case| {
        var place = try if (case.hall) Hard.under_a_tree.place() else Place.barn();
        defer place.deinit();
        try place.widen(case.wide);
        if (case.eye) |eye| place.look(eye[0], eye[1]);
        const right = try place.picture(many);
        defer allocator.free(right);
        const picture = try place.picture(0);
        defer allocator.free(picture);
        const apart = Apart.of(picture, right);
        apart.print(case.what);
        if (!(apart.worst < case.most[0] and apart.mean < case.most[1])) wrong += 1;
    }
    try std.testing.expectEqual(0, wrong);
}

test "a kept map that goes round shows no seam" {
    // A field in full sun, and a camera that looks along the sun's way.
    var place = try Place.init(.{ 0, 1.7, 0 }, .{ 0, 1.2, -10 }, 4);
    defer place.deinit();
    try place.shine(0, 35);
    _ = try place.box(.{ 0, -0.3, 0 }, .{ 400, 0.5, 400 });
    for (0..4) |_| try place.frame();
    // The map goes round where its edge was at first. Walk there: then a whole column of cells
    // stands in the seam.
    const maps = &place.renderer.shadow_maps;
    const across = maps.suns[0].?.anchor.view_proj;
    const slope = math.vec3(across[0][0], across[1][0], across[2][0]);
    const at = @reduce(.Add, slope * place.view.pos) + across[3][0];
    const steps = 32;
    const step = slope * @as(math.Vec, @splat((1 - at) / @reduce(.Add, slope * slope) / steps));
    for (0..steps) |_| {
        place.view.pos += step;
        try place.frame();
    }
    // A cell is 0.142 m wide 10 m ahead. Turned by quarters of one, the seam goes through all of it: a cell
    // asks beside its middle, too.
    const eye = place.view.pos;
    var worst = Apart{};
    for (0..4) |quarter| {
        place.look(.{ eye[0], eye[1], eye[2] }, .{ eye[0] + 0.0355 * @as(f32, @floatFromInt(quarter)), 1.2, eye[2] - 10 });
        for (0..30) |_| try place.frame();
        try std.testing.expect(maps.windows[0].x0 != 0 and std.meta.eql(maps.suns[0].?.anchor.view_proj, across));
        const apart = try place.off();
        apart.print("a field in a seam");
        worst = worst.with(apart);
    }
    try std.testing.expect(worst.worst < 0.6);
}

test "a shaft wider than a cell keeps its edge" {
    // Along the wall of a hall: the light of an opening a metre wide crosses the picture.
    var place = try Place.init(.{ 2.5, 1.6, 6.5 }, .{ 2.5, 1.6, 0 }, 40);
    defer place.deinit();
    try place.shine(100, 35);
    _ = try place.box(.{ -0.05, 1.6, -4.5 }, .{ 0.1, 3.2, 13 });
    _ = try place.box(.{ -0.05, 1.6, 9.5 }, .{ 0.1, 3.2, 13 });
    _ = try place.box(.{ 6, 3.3, 3 }, .{ 12.2, 0.2, 20 });
    _ = try place.box(.{ 6, 1.6, -6 }, .{ 12, 3.2, 0.2 });
    _ = try place.box(.{ 12, 1.6, 3 }, .{ 0.2, 3.2, 20 });
    const right = try place.picture(many);
    defer allocator.free(right);
    for (0..16) |_| try place.frame();
    const window = try place.shown();
    defer allocator.free(window);
    const apart = Apart.of(window, right);
    apart.print("a wide shaft");
    const edge = steepest(window);
    const right_edge = steepest(right);
    std.debug.print("  its edge: {d:.1} of 255 over eight pixels, {d:.1} is right\n", .{ edge, right_edge });
    try std.testing.expect(right_edge > 8);
    try std.testing.expect(edge > right_edge * 0.85);
    try std.testing.expect(apart.worst < 8 and apart.mean < 0.4);
}

/// The most that brightness changes from a square of 4x4 pixels to the second
/// one below it, in the middle of the picture: nothing solid ends there.
fn steepest(pixels: []const u8) f64 {
    const step = 4;
    const from = 240 / step;
    var squares: [height / step][160 / step]f64 = @splat(@splat(0));
    for (&squares, 0..) |*row, down| for (row, from..) |*value, across| {
        for (0..step * step) |index| {
            const at = ((down * step + index / step) * width + across * step + index % step) * 4;
            for (pixels[at..][0..3]) |part| value.* += @as(f64, @floatFromInt(part)) / (3 * step * step);
        }
    };
    var most: f64 = 0;
    for (squares[2..], squares[0 .. squares.len - 2]) |*below, *above| {
        for (below, above) |one, other| most = @max(most, @abs(one - other));
    }
    return most;
}

test "a thin post in full sun keeps its dark shaft" {
    var place = try Place.init(.{ 0, 1.7, 5 }, .{ 0, 2.4, -4 }, 3);
    defer place.deinit();
    try place.shine(160, 18);
    const post = try place.box(.{ 0.3, 2, -4 }, .{ 0.05, 4, 0.05 });
    const seen = try dark(&place, post, 0);
    const right = try dark(&place, post, many);
    std.debug.print("a thin post: its shaft takes {d:.3} of 255 from the picture, {d:.3} is right\n", .{ seen, right });
    try std.testing.expect(right > 0.02);
    try std.testing.expectApproxEqRel(right, seen, 0.25);
}

/// How much darker the picture is with `post` and its shaft than with the post
/// far away.
fn dark(place: *Place, post: Entity, points: u32) !f64 {
    const with = try place.picture(points);
    defer allocator.free(with);
    place.move(post, .{ 0, 0, 200 });
    defer place.move(post, .{ 0, 0, -200 });
    const without = try place.picture(points);
    defer allocator.free(without);
    return Apart.of(without, with).lighter;
}

/// What moves in a film.
const Motion = enum { walk, shaft, door };

/// Draw 24 frames of `motion` and hold every twelfth one of the window against
/// what is right at that moment: the worst of them.
fn film(motion: Motion) !Apart {
    var place = try Place.barn();
    defer place.deinit();
    const board: ?Entity = switch (motion) {
        .walk => null,
        // A board of its own before the wall, with one gap behind it less.
        .shaft => try place.box(.{ -0.3, 1.6, 3 }, .{ 0.02, 3.2, 1.2 }),
        // All of the wall is behind it.
        .door => try place.box(.{ -0.4, 1.6, 3 }, .{ 0.05, 4, 8 }),
    };
    var worst = Apart{};
    for (0..24) |index| {
        try place.frame();
        if (index % 12 == 11) worst = worst.with(try place.off());
        switch (motion) {
            .walk => place.view.pos += math.vec3(0, 0, -0.02),
            .shaft => place.move(board.?, .{ 0, 0, 0.02 }),
            .door => place.move(board.?, .{ 0, 0, 0.1 }),
        }
    }
    worst.print(@tagName(motion));
    return worst;
}

test "a camera that walks along the wall sees clean shafts" {
    // The worst square, all of them on average, and darker or lighter as a whole.
    const seen = try film(.walk);
    try std.testing.expect(seen.worst < 8 and seen.mean < 0.5 and @abs(seen.lighter) < 0.3);
}

test "shafts narrower than a cell go and come without a smear" {
    const seen = try film(.shaft);
    try std.testing.expect(seen.worst < 6 and seen.mean < 0.5 and @abs(seen.lighter) < 0.3);
}

test "blocks made where the map was drawn are those of the whole map" {
    var parts = try Place.barn();
    defer parts.deinit();
    var whole = try Place.barn();
    defer whole.deinit();
    for (0..40) |index| {
        try parts.frame();
        // The other makes them all again, each where it lies.
        if (whole.renderer.air) |*state| {
            state.air.blocks.at_once = true;
            for (&state.air.blocks.turns.layers, 0..) |*layer, cascade| if (layer.now != null) {
                layer.due = air_block_turns.Turns.whole(if (cascade == 0) 64 else 32);
            };
        }
        try whole.frame();
        for ([_]*Place{ &parts, &whole }) |place| {
            place.view.pos += math.vec3(-0.05, 0.01, -0.09);
            if (index == 20) _ = try place.box(.{ 2, 1, 2 }, .{ 0.1, 1, 0.1 });
        }
    }
    const one = try parts.shown();
    defer allocator.free(one);
    const other = try whole.shown();
    defer allocator.free(other);
    try std.testing.expectEqualSlices(u8, other, one);
    const made = parts.renderer.air.?.air.blocks.made_tiles;
    const all = whole.renderer.air.?.air.blocks.made_tiles;
    std.debug.print("{d} tiles made in parts, {d} whole\n", .{ made, all });
    try std.testing.expect(made * 2 < all);
}

test "a very wide window asks the map itself, as it always did" {
    // Its cells are wide and low, and blocks as wide as they are high miss a shaft in half of one.
    var place = try Place.barn();
    defer place.deinit();
    for ([_]u32{ 670, 840, 1280 }, [_]bool{ true, false, false }) |wide, cut| {
        try place.widen(wide);
        try place.frame();
        try std.testing.expectEqual(cut, place.renderer.air.?.air.blocks.across > 0);
    }
}

/// How far a window under a sun that turns by `degrees` a frame is, at its worst, from one whose blocks are all
/// made anew in every frame, while the camera walks or stands; and the tiles a frame makes, at most.
fn turning(degrees: f32, walks: bool) !struct { apart: Apart, most: u64, all: u64 } {
    var turns = try Place.barn();
    defer turns.deinit();
    var whole = try Place.barn();
    defer whole.deinit();
    var worst = Apart{};
    var most: u64 = 0;
    var made: u64 = 0;
    for (0..20) |index| {
        for ([_]*Place{ &turns, &whole }) |place| {
            try place.shine(100, 35 + degrees * @as(f32, @floatFromInt(index)));
            if (walks) place.view.pos += math.vec3(-0.03, 0, -0.05);
            if (place.renderer.air) |*state| state.air.blocks.at_once = place == &whole;
            try place.frame();
        }
        const now = turns.renderer.air.?.air.blocks.made_tiles;
        if (index > 0) std.debug.print("{d} ", .{now - made});
        // The first steps of a camera widen the map once, along the light.
        if (index >= 8) most = @max(most, now - made);
        made = now;
        if (index < 8 or index % 4 != 3) continue;
        const one = try turns.shown();
        defer allocator.free(one);
        const other = try whole.shown();
        defer allocator.free(other);
        worst = worst.with(.of(one, other));
    }
    return .{ .apart = worst, .most = most, .all = 64 * 64 + 2 * 32 * 32 };
}

test "under a sun that turns a quarter of the blocks is made a frame, and the shafts are those of all" {
    for ([_]f32{ 0.05, 0.15 }) |degrees| for ([_]bool{ false, true }) |walks| {
        const seen = try turning(degrees, walks);
        std.debug.print("{d} degrees a frame{s}: at most {d} of {d} tiles in one; ", .{ degrees, if (walks) ", walking" else "", seen.most, seen.all });
        seen.apart.print("a quarter against all");
        // A camera that walks makes the strips it comes to see as well: two tiles, along and down.
        const strips: u64 = if (walks) 4 * 64 + 2 * 4 * 32 else 0;
        // A day of forty seconds takes the outer map too far in four frames: that one is made whole then.
        const outer: u64 = if (degrees > 0.1) 32 * 32 else 0;
        try std.testing.expect(seen.most <= seen.all / 4 + 64 + strips + outer);
        try std.testing.expect(seen.apart.worst < 6 and seen.apart.mean < 0.4 and @abs(seen.apart.lighter) < 0.1);
    };
}

test "somebody who walks through the room has only the blocks made again that their shadow lies in" {
    var place = try Place.barn();
    defer place.deinit();
    const walker = try place.box(.{ 1.5, 0.95, 4.5 }, .{ 0.5, 1.9, 0.5 });
    for (0..30) |_| try place.frame();
    const blocks = &place.renderer.air.?.air.blocks;
    var most: u64 = 0;
    for (0..30) |_| {
        const before = blocks.made_tiles;
        place.move(walker, .{ 0, 0, -0.025 });
        try place.frame();
        most = @max(most, blocks.made_tiles - before);
    }
    std.debug.print("a walker: at most {d} of {d} tiles a frame\n", .{ most, 64 * 64 + 2 * 32 * 32 });
    try std.testing.expect(most > 0 and most * 8 < 64 * 64 + 2 * 32 * 32);
}

test "without a sun that casts a shadow there are no blocks" {
    var place = try Place.barn();
    defer place.deinit();
    try place.frame();
    const blocks = &place.renderer.air.?.air.blocks;
    try std.testing.expect(blocks.across > 0 and blocks.made_tiles > 0);
    const made = blocks.made_tiles;
    place.world.getComponentMut(place.sun, components.LightComponent).?.cast_shadows = false;
    for (0..3) |_| try place.frame();
    try std.testing.expectEqual(0, blocks.across);
    try std.testing.expectEqual(made, blocks.made_tiles);
}

test "a card that refuses the sun's blocks draws the scene without its air" {
    var place = try Place.barn();
    defer place.deinit();
    try place.frame();
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    const air = &place.renderer.air.?.air;
    air.release();
    air.blocks.shader = "fn no_card_takes_this";
    try place.frame();
    const errors = gpu_errors.count();
    try std.testing.expect(errors > 0);
    for (0..2) |_| try place.frame();
    try std.testing.expectEqual(errors, gpu_errors.count());
    const refused = try place.shown();
    defer allocator.free(refused);
    place.world.getComponentMut(place.world.entitiesWith(components.Environment)[0], components.Environment).?.air = false;
    const without = try place.picture(0);
    defer allocator.free(without);
    try reference_picture.expectSame(without, refused);
}

test "a door that opens slowly lets the light in as it goes" {
    // Whatever moves on and on is in no kept map, and counts as moving all the same.
    const seen = try film(.door);
    try std.testing.expect(seen.worst < 5 and seen.mean < 0.3 and @abs(seen.lighter) < 0.2);
}

test "a door that opens shows in the fog within ten frames" {
    var room = try Place.barn();
    defer room.deinit();
    const door = try room.box(.{ -0.4, 1.6, 3 }, .{ 0.05, 4, 8 });
    for (0..40) |_| try room.frame();
    const before = try room.shown();
    defer allocator.free(before);
    room.move(door, .{ 0, 0, 100 });
    for (0..10) |_| try room.frame();
    const after = try room.shown();
    defer allocator.free(after);
    // Held against the same window long after, not against many points of every cell: how far the shafts
    // are from those is a question of its own, and stays the same however long one waits.
    for (0..60) |_| try room.frame();
    const rest = try room.shown();
    defer allocator.free(rest);
    const whole = Apart.of(before, rest).mean;
    try std.testing.expect(whole > 2);
    const missing = Apart.of(after, rest).mean / whole;
    std.debug.print("ten frames later: {d:.1} % of an opened door's light are missing\n", .{missing * 100});
    // Nothing is kept of the frames before, so nothing is missing. A memory of frames left 42 % to come here,
    // a trail that is seen for a second.
    try std.testing.expect(missing < 0.01);
}

test "what the light in the fog costs to compile: one copy of each lookup" {
    // Every call is a copy, and Direct3D 12's old compiler pays more than in
    // proportion (docs/RENDERING.md -> "What a lit pixel costs").
    const source = @import("air.zig").light_source;
    // The definition and one call each.
    for ([_][]const u8{ "sun_in_cell(", "all_of_cell(", "four_lit(", "sun_by_map(" }) |name| {
        errdefer std.debug.print("\n[lit fog] more than one copy of {s})\n", .{name});
        try std.testing.expectEqual(2, std.mem.count(u8, source, name));
    }
}

test "how fine a map is cut, and how much the blocks of it hold" {
    const fine = 90;
    try std.testing.expectEqual(512, air_blocks.acrossOf(4096, fine));
    try std.testing.expectEqual(512, air_blocks.acrossOf(2048, fine));
    try std.testing.expectEqual(256, air_blocks.acrossOf(1024, fine));
    // Too small, or no power of two.
    for ([_]u32{ 0, 128, 1000 }) |side| try std.testing.expectEqual(0, air_blocks.acrossOf(side, fine));
    // Only the finest grid asks blocks: `high`.
    for ([_]numbers.Quality{ .low, .medium, .high }, [_]u32{ 0, 0, 512 }) |quality, across| {
        try std.testing.expectEqual(across, air_blocks.acrossOf(2048, quality.grid(false).height));
    }
    for ([_]struct { u32, u64 }{ .{ 512, 12 }, .{ 256, 4 } }) |held| {
        const sides = air_blocks.sidesOf(held[0], air_blocks.most_layers);
        try std.testing.expect(@as(u64, sides[0]) * sides[1] * 4 <= held[1] * 1024 * 1024);
    }
}

/// The place of `index` among numbers that fill 0 to 1 evenly, however many.
fn scattered(index: usize, base: usize) f32 {
    var out: f32 = 0;
    var share: f32 = 1;
    var rest = index + 1;
    while (rest > 0) : (rest /= base) {
        share /= @floatFromInt(base);
        out += share * @as(f32, @floatFromInt(rest % base));
    }
    return out;
}
