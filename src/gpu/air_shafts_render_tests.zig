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
const qualities = [_]numbers.Quality{ .low, .medium, .high };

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

    fn print(self: Apart, what: []const u8, quality: numbers.Quality) void {
        std.debug.print("{s}, {s}: at worst {d:.2} of 255 apart, {d:.3} on average, {d:.3} lighter\n", .{ what, @tagName(quality), self.worst, self.mean, self.lighter });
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
    sky: Entity,
    lamp: ?Entity = null,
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
            .sky = sky,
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

    /// Fog in lumps of a metre and a half.
    fn lump(self: *Place) void {
        const settings = self.world.getComponentMut(self.sky, components.Environment).?;
        settings.air_noise = 0.6;
        settings.air_noise_size = 1.5;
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
    const most = [_][2]f64{ .{ 14, 1 }, .{ 12, 0.65 }, .{ 6, 0.4 } };
    var place = try Place.barn();
    defer place.deinit();
    for (qualities, most) |quality, limits| {
        place.quality = quality;
        const right = try place.picture(many);
        defer allocator.free(right);
        const picture = try place.picture(0);
        defer allocator.free(picture);
        for (0..16) |_| try place.frame();
        const window = try place.shown();
        defer allocator.free(window);
        const still = Apart.of(picture, right);
        const rest = Apart.of(window, right);
        still.print("a picture", quality);
        rest.print("a window at rest", quality);
        for ([_]Apart{ still, rest }) |apart| {
            try std.testing.expect(apart.worst < limits[0] and apart.mean < limits[1]);
            // Nor is it darker than it should be.
            try std.testing.expect(@abs(apart.lighter) < 0.5);
        }
    }
}

/// Scenes that ask more of the blocks than a wall of boards.
const Hard = enum {
    /// Leaves between the sun and the boards: more behind each other than the two depths of a block.
    leaves,
    /// A hall 30 m long under a tree: the same, with the wide blocks of cells far away.
    under_a_tree,
    /// A window of 32 to 9: cells twice as wide as high, and less fine a map for them.
    wide_window,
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
            .wide_window => try made.widen(1280),
            .in_a_shaft => made.look(.{ 0.6, 1.4, 3.2 }, .{ 3, 1.2, 1.5 }),
        }
        return made;
    }
};

test "leaves before the boards, a very wide window and a camera in a shaft leave the shafts right" {
    // The most a square is off, and all of them on average: `low`, `medium`, `high`.
    const Case = struct { Hard, [3][2]f64 };
    var wrong: u32 = 0;
    for ([_]Case{
        .{ .leaves, .{ .{ 9, 0.8 }, .{ 6, 0.5 }, .{ 4, 0.35 } } },
        .{ .under_a_tree, .{ .{ 18, 0.9 }, .{ 7, 0.5 }, .{ 6, 0.35 } } },
        .{ .wide_window, .{ .{ 26, 1.8 }, .{ 18, 1.4 }, .{ 13, 1 } } },
        .{ .in_a_shaft, .{ .{ 6, 0.7 }, .{ 5, 0.5 }, .{ 2.4, 0.3 } } },
    }) |case| {
        const hard, const limits = case;
        var place = try hard.place();
        defer place.deinit();
        for (qualities, limits) |quality, most| {
            place.quality = quality;
            const right = try place.picture(many);
            defer allocator.free(right);
            const picture = try place.picture(0);
            defer allocator.free(picture);
            const apart = Apart.of(picture, right);
            apart.print(@tagName(hard), quality);
            if (!(apart.worst < most[0] and apart.mean < most[1])) wrong += 1;
        }
    }
    try std.testing.expectEqual(0, wrong);
}

test "a kept map that goes round shows no seam" {
    // A field in full sun, and a camera that looks along the sun's way.
    var place = try Place.init(.{ 0, 1.7, 0 }, .{ 0, 1.2, -10 }, 4);
    defer place.deinit();
    try place.shine(0, 35);
    _ = try place.box(.{ 0, -0.3, 0 }, .{ 400, 0.5, 400 });
    place.quality = .low;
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
    // Half a cell aside, so that the seam lies in the middle of one.
    place.look(.{ place.view.pos[0], place.view.pos[1], place.view.pos[2] }, .{ place.view.pos[0] + 0.142, 1.2, place.view.pos[2] - 10 });
    for (0..30) |_| try place.frame();
    try std.testing.expect(maps.windows[0].x0 != 0 and std.meta.eql(maps.suns[0].?.anchor.view_proj, across));
    const apart = try place.off();
    apart.print("a field in a seam", .low);
    try std.testing.expect(apart.worst < 1);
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
    for (qualities) |quality| {
        place.quality = quality;
        const right = try place.picture(many);
        defer allocator.free(right);
        for (0..16) |_| try place.frame();
        const window = try place.shown();
        defer allocator.free(window);
        const apart = Apart.of(window, right);
        apart.print("a wide shaft", quality);
        const edge = steepest(window);
        const right_edge = steepest(right);
        std.debug.print("  its edge: {d:.1} of 255 over eight pixels, {d:.1} is right\n", .{ edge, right_edge });
        try std.testing.expect(right_edge > 8);
        try std.testing.expect(edge > right_edge * 0.85);
        try std.testing.expect(apart.worst < 8 and apart.mean < 0.4);
    }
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
    for (qualities) |quality| {
        place.quality = quality;
        const seen = try dark(&place, post, 0);
        const right = try dark(&place, post, many);
        std.debug.print("a thin post, {s}: its shaft takes {d:.3} of 255 from the picture, {d:.3} is right\n", .{ @tagName(quality), seen, right });
        try std.testing.expect(right > 0.02);
        try std.testing.expectApproxEqRel(right, seen, 0.25);
    }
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
fn film(motion: Motion, quality: numbers.Quality) !Apart {
    var place = try Place.barn();
    defer place.deinit();
    place.quality = quality;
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
    worst.print(@tagName(motion), quality);
    return worst;
}

test "a camera that walks along the wall sees clean shafts" {
    // The worst square, all of them on average, and darker or lighter as a whole.
    for ([_]numbers.Quality{ .low, .medium }, [_][3]f64{ .{ 14, 1, 0.5 }, .{ 14, 0.7, 0.4 } }) |quality, limits| {
        const seen = try film(.walk, quality);
        try std.testing.expect(seen.worst < limits[0] and seen.mean < limits[1] and @abs(seen.lighter) < limits[2]);
    }
}

test "shafts narrower than a cell go and come without a smear" {
    for ([_]numbers.Quality{ .low, .medium }, [_][3]f64{ .{ 11, 1, 0.3 }, .{ 8, 0.6, 0.3 } }) |quality, limits| {
        const seen = try film(.shaft, quality);
        try std.testing.expect(seen.worst < limits[0] and seen.mean < limits[1] and @abs(seen.lighter) < limits[2]);
    }
}

/// A dark hall with a lamp behind a wall of slats: gaps of 3 cm, and one of 40.
fn slats(kind: components.LightKind, shared: bool) !Place {
    var place = try Place.init(.{ 2.5, 1.8, 4.6 }, .{ -1, 2, -1.5 }, 0);
    errdefer place.deinit();
    place.world.getComponentMut(place.sun, components.LightComponent).?.cast_shadows = false;
    const settings = place.world.getComponentMut(place.sky, components.Environment).?;
    settings.air_density = 0.12;
    settings.air_distance = 30;
    // More than eight lights with a shadow share one atlas.
    settings.shadow_lights = if (shared) 64 else 0;
    const lamp = try place.world.createNamedEntity("Lamp");
    place.lamp = lamp;
    const sideways = math.quatFromAxisAngle(math.vec3(0, 1, 0), math.toRadians(-90.0));
    var placed = Transform.ident.translate(math.vec3(-5.4, 2.6, -1));
    placed.rotation = sideways;
    try place.world.setComponent(lamp, Transform, placed);
    try place.world.setComponent(lamp, components.LightComponent, .{ .kind = kind, .intensity = 100, .range = 16, .inner_cone = 38, .outer_cone = 44, .cast_shadows = true });
    for (0..36) |index| {
        // Two slats less leave the wide gap.
        if (index == 17 or index == 18) continue;
        _ = try place.box(.{ -4.2, 3, -4 + 0.2 * @as(f32, @floatFromInt(index)) }, .{ 0.03, 6, 0.17 });
    }
    return place;
}

test "light of a spot and of a lamp through narrow gaps is what many points say" {
    // In its own maps, and in the atlas that many lights share.
    var failed: u32 = 0;
    for ([_]components.LightKind{ .spot, .point }) |kind| for ([_]bool{ false, true }) |shared| {
        var place = try slats(kind, shared);
        defer place.deinit();
        for ([_]numbers.Quality{ .low, .medium }, [_][2]f64{ .{ 25, 0.6 }, .{ 16, 0.5 } }) |quality, limits| {
            place.quality = quality;
            const right = try place.picture(many);
            defer allocator.free(right);
            const picture = try place.picture(0);
            defer allocator.free(picture);
            for (0..16) |_| try place.frame();
            const window = try place.shown();
            defer allocator.free(window);
            try std.testing.expectEqual(shared, place.renderer.shadow_maps.atlas_active);
            const still = Apart.of(picture, right);
            const rest = Apart.of(window, right);
            std.debug.print("{s}, {s}\n", .{ @tagName(kind), if (shared) "in the atlas" else "in maps of its own" });
            still.print("a picture of slats", quality);
            rest.print("a window of slats at rest", quality);
            for ([_]Apart{ still, rest }) |apart| {
                if (apart.worst > limits[0] or apart.mean > limits[1] or @abs(apart.lighter) > 0.5) failed += 1;
            }
        }
    };
    try std.testing.expectEqual(0, failed);
}

test "blocks made where a map was drawn are those of the whole map" {
    // The sun's, a spot's, another lamp's, and both of these in the atlas.
    for ([_]?struct { components.LightKind, bool }{ null, .{ .spot, false }, .{ .point, false }, .{ .spot, true }, .{ .point, true } }) |light| {
        var parts = if (light) |of| try slats(of[0], of[1]) else try Place.barn();
        defer parts.deinit();
        var whole = if (light) |of| try slats(of[0], of[1]) else try Place.barn();
        defer whole.deinit();
        var boards: [2]Entity = undefined;
        for ([_]*Place{ &parts, &whole }, &boards) |place, *board| {
            place.quality = .low;
            board.* = try place.box(.{ -2, 1, 2 }, .{ 0.1, 1, 0.1 });
        }
        for (0..14) |index| {
            try parts.frame();
            if (whole.renderer.air) |*state| {
                state.air.blocks.drewSun(null);
                state.air.blocks.drewLamps(null);
            }
            try whole.frame();
            for ([_]*Place{ &parts, &whole }, boards) |place, board| {
                place.view.pos += math.vec3(-0.05, 0.01, -0.09);
                // It moves for a while, then stands still.
                if (index < 9) place.move(board, .{ 0.05, 0.02, -0.15 });
            }
        }
        const one = try parts.shown();
        defer allocator.free(one);
        const other = try whole.shown();
        defer allocator.free(other);
        try std.testing.expectEqualSlices(u8, other, one);
        const made = parts.renderer.air.?.air.blocks.made_tiles;
        const all = whole.renderer.air.?.air.blocks.made_tiles;
        std.debug.print("{s}: {d} tiles made in parts, {d} whole\n", .{ if (light) |of| @tagName(of[0]) else "sun", made, all });
        try std.testing.expect(made * 2 < all);
    }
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

test "a card that refuses the blocks draws the scene without its air" {
    for (0..2) |which| {
        // With a sun they are made before the frame is recorded, with lamps alone while it is.
        var place = if (which == 0) try Place.barn() else try slats(.point, false);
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
}

test "without a lamp that casts a shadow there are no blocks of lamps" {
    var place = try slats(.point, false);
    defer place.deinit();
    try place.frame();
    const blocks = &place.renderer.air.?.air.blocks;
    try std.testing.expect(blocks.lamps.sides[0] > 1 and blocks.sun.sides[0] == 1 and blocks.made_tiles > 0);
    const lamp = place.world.entitiesWith(components.LightComponent)[1];
    place.world.getComponentMut(lamp, components.LightComponent).?.cast_shadows = false;
    for (0..2) |_| try place.frame();
    try std.testing.expectEqual(1, blocks.lamps.sides[0]);
}

test "a door that opens slowly lets the light in as it goes" {
    // Whatever moves on and on is in no kept map, and counts as moving all the same.
    for ([_]numbers.Quality{ .low, .medium }, [_][3]f64{ .{ 9, 0.5, 0.3 }, .{ 7, 0.4, 0.2 } }) |quality, limits| {
        const seen = try film(.door, quality);
        try std.testing.expect(seen.worst < limits[0] and seen.mean < limits[1] and @abs(seen.lighter) < limits[2]);
    }
}

test "a fan that turns close to a lamp leaves no trail in the fog" {
    // Close to the lamp a cell remembers some frames, and many after a rest like this one.
    var place = try Place.init(.{ 0, 2, 4.6 }, .{ 0, 2.4, 0 }, 0);
    defer place.deinit();
    place.quality = .low;
    place.world.getComponentMut(place.sun, components.LightComponent).?.cast_shadows = false;
    const settings = place.world.getComponentMut(place.sky, components.Environment).?;
    settings.air_density = 0.12;
    settings.air_distance = 30;
    const lamp = try place.world.createNamedEntity("Lamp");
    var placed = Transform.ident.translate(math.vec3(0, 5.2, 0));
    placed.rotation = math.quatFromAxisAngle(math.vec3(1, 0, 0), math.toRadians(-90.0));
    try place.world.setComponent(lamp, Transform, placed);
    try place.world.setComponent(lamp, components.LightComponent, .{ .kind = .spot, .intensity = 100, .range = 12, .inner_cone = 28, .outer_cone = 34, .cast_shadows = true });
    var blades: [6]Entity = undefined;
    for (&blades) |*blade| blade.* = try place.box(.{ 0, 4.2, 0 }, .{ 1.9, 0.02, 0.1 });
    turn(&place, &blades, 0);
    for (0..40) |_| try place.frame();
    var worst = Apart{};
    for (1..25) |index| {
        turn(&place, &blades, 0.02 * @as(f32, @floatFromInt(index)));
        try place.frame();
        if (index % 12 == 0) worst = worst.with(try place.off());
    }
    worst.print("a fan", .low);
    try std.testing.expect(worst.mean < 0.6 and @abs(worst.lighter) < 0.25);
}

fn turn(place: *Place, blades: []const Entity, angle: f32) void {
    for (blades, 0..) |blade, index| {
        const own = angle + std.math.pi * @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(blades.len));
        place.world.getComponentMut(blade, Transform).?.rotation = math.quatFromAxisAngle(math.vec3(0, 1, 0), own);
    }
}

/// How much of a change in the fog is still to come ten frames after it, as a
/// part of all of it. The window rested before.
fn left(place: *Place, change: union(enum) { away: Entity, lit: Entity }) !f64 {
    if (change == .lit) place.world.getComponentMut(change.lit, components.LightComponent).?.intensity = 0;
    for (0..40) |_| try place.frame();
    const before = try place.shown();
    defer allocator.free(before);
    switch (change) {
        .away => |entity| place.move(entity, .{ 0, 0, 100 }),
        .lit => |entity| place.world.getComponentMut(entity, components.LightComponent).?.intensity = 100,
    }
    for (0..10) |_| try place.frame();
    const after = try place.shown();
    defer allocator.free(after);
    const right = try place.picture(enough);
    defer allocator.free(right);
    const whole = Apart.of(before, right).mean;
    try std.testing.expect(whole > 2);
    return Apart.of(after, right).mean / whole;
}

test "a door that opens and a lamp switched on show in the fog within ten frames" {
    var missing: [3]f64 = undefined;
    // The second time in lumps of fog, whose cells remember some frames.
    for ([_]bool{ false, true }, missing[0..2]) |lumps, *part| {
        var room = try Place.barn();
        defer room.deinit();
        room.quality = .low;
        if (lumps) room.lump();
        const door = try room.box(.{ -0.4, 1.6, 3 }, .{ 0.05, 4, 8 });
        part.* = try left(&room, .{ .away = door });
    }
    var hall = try slats(.spot, false);
    defer hall.deinit();
    hall.quality = .low;
    missing[2] = try left(&hall, .{ .lit = hall.lamp.? });
    std.debug.print("ten frames later: {d:.1} % of an opened door's light are missing, {d:.1} % of it in lumps of fog, {d:.1} % of a lamp's\n", .{ missing[0] * 100, missing[1] * 100, missing[2] * 100 });
    for (missing, [_]f64{ 0.03, 0.05, 0.02 }) |part, most| try std.testing.expect(part < most);
}

test "a window at rest stays quiet while something moves behind the camera" {
    // Uneven fog, in which a cell's points find something else every time.
    var place = try Place.barn();
    defer place.deinit();
    place.quality = .low;
    place.lump();
    const post = try place.box(.{ 9, 0.5, 9 }, .{ 0.2, 1, 0.2 });
    for (0..40) |_| try place.frame();
    var last = try place.shown();
    defer allocator.free(last);
    var most = Apart{};
    for (0..12) |_| {
        place.move(post, .{ 0.02, 0, 0 });
        try place.frame();
        const now = try place.shown();
        const apart = Apart.of(now, last);
        allocator.free(last);
        last = now;
        most = most.with(apart);
    }
    most.print("from a frame to the next", .low);
    try std.testing.expect(most.worst < 0.6 and most.mean < 0.02);
}

test "what the light in the fog costs to compile: one copy of each lookup" {
    // Every call is a copy, and Direct3D 12's old compiler pays more than in
    // proportion (docs/RENDERING.md -> "What a lit pixel costs"): with a lookup each
    // for a lamp's maps of now and before, for the point and for the places of a step
    // it took 18 s, where the fog before took 1.8.
    const source = @import("air.zig").light_source;
    // The definition and one call each.
    for ([_][]const u8{ "sun_in_cell(", "sun_by_map(", "blocks_around(", "lamp_here(", "lamp_at(", "lamp_step(" }) |name| {
        errdefer std.debug.print("\n[lit fog] more than one copy of {s})\n", .{name});
        try std.testing.expectEqual(2, std.mem.count(u8, source, name));
    }
    // And one in `lamp_reaches`, which only what falls asks (`downfall.wgsl`).
    try std.testing.expectEqual(3, std.mem.count(u8, source, "map_reaches("));
    try std.testing.expectEqual(1, std.mem.count(u8, source, "lamp_reaches("));
}

test "how fine a map is cut, and how much the blocks of it hold" {
    const fine = 90;
    const coarse = 45;
    try std.testing.expectEqual(512, air_blocks.acrossOf(4096, fine));
    try std.testing.expectEqual(512, air_blocks.acrossOf(2048, fine));
    try std.testing.expectEqual(256, air_blocks.acrossOf(1024, fine));
    try std.testing.expectEqual(256, air_blocks.acrossOf(4096, coarse));
    // Too small, no power of two, or too wide for a coarse cell's blocks.
    for ([_]u32{ 0, 128, 1000 }) |side| try std.testing.expectEqual(0, air_blocks.acrossOf(side, fine));
    try std.testing.expectEqual(0, air_blocks.acrossOf(8192, coarse));
}

test "all blocks hold 12.6 MB at most, and the lamps' are as fine as that allows" {
    const bytesOf = air_blocks.bytesOf;
    for ([_]u32{ 512, 256 }, air_blocks.most_bytes) |along, most| {
        const suns = [_]u64{ 0, bytesOf(air_blocks.sidesOf(along, 1)), bytesOf(air_blocks.sidesOf(along, air_blocks.most_layers)) };
        for (suns) |sun| {
            // From one spot to eight and eight other lamps, and to sixty-four lights in the atlas.
            for ([_]air_blocks.LampMaps{ .{ .pages = 1 }, .{ .faces = 6 }, .{ .pages = 8, .faces = 48 }, .{ .pages = 16 } }) |maps| {
                const across = air_blocks.lampAcrossOf(maps, most - sun);
                try std.testing.expect(sun + bytesOf(air_blocks.lampSidesOf(maps, across)) <= most);
            }
            try std.testing.expectEqual(256, air_blocks.lampAcrossOf(.{ .faces = 6 }, most - sun));
        }
    }
    // Beside a sun every lamp a frame can have still has blocks 8 texels wide.
    const beside = air_blocks.most_bytes[0] - bytesOf(air_blocks.sidesOf(512, air_blocks.most_layers));
    for ([_]air_blocks.LampMaps{ .{ .pages = 8, .faces = 48 }, .{ .pages = 16 } }) |maps| try std.testing.expectEqual(128, air_blocks.lampAcrossOf(maps, beside));
}

test "the tiles that a drawn part of the map lies in, also where the map goes round" {
    const Rect = @TypeOf(air_blocks.touched(undefined, 0, 0));
    const expect = std.testing.expectEqual;
    // Texels 60 to 70 lie in the first two tiles of 64, -1 in the one before them.
    try expect(Rect{ .x0 = 0, .y0 = -1, .x1 = 2, .y1 = 1 }, air_blocks.touched(.{ .x0 = 60, .y0 = -1, .x1 = 70, .y1 = 64 }, 64, 16));
    // Round the whole map: every tile once.
    try expect(Rect{ .x0 = 0, .y0 = 3, .x1 = 16, .y1 = 4 }, air_blocks.touched(.{ .x0 = -10, .y0 = 200, .x1 = 1030, .y1 = 210 }, 64, 16));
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
