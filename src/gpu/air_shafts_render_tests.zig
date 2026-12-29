//! **Thin shafts of light in the air** (docs/RENDERING.md → "Air that light
//! shines through"), measured: a room of boards with narrow gaps between them, a
//! low sun outside. Everything in it is black, so that all the light in a picture
//! is the air's. What a picture should show is known: the same picture with every
//! cell asking the sun's map at 256 points (`Air.map_points`).
const std = @import("std");
const first_use = @import("first_use_render_tests.zig");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const numbers = @import("../environment/air.zig");
const air_blocks = @import("air_blocks.zig");
const gpu_errors = @import("gpu_errors.zig");
const lit_ahead = @import("lit_ahead.zig");
const pipeline_share = @import("pipeline_share.zig");
const prefab = @import("../scene/prefab.zig");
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
pub const Apart = struct {
    worst: f64 = 0,
    mean: f64 = 0,
    /// The mean with its sign: below 0 the first picture is the darker one.
    lighter: f64 = 0,
    /// Of the squares where the first picture is the darker one, the worst.
    darker: f64 = 0,

    pub fn of(one: []const u8, other: []const u8) Apart {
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
            out.darker = @max(out.darker, -off);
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
    pub fn with(self: Apart, other: Apart) Apart {
        return .{
            .worst = @max(self.worst, other.worst),
            .mean = @max(self.mean, other.mean),
            .lighter = if (@abs(other.lighter) > @abs(self.lighter)) other.lighter else self.lighter,
        };
    }

    pub fn print(self: Apart, what: []const u8) void {
        std.debug.print("{s}: at worst {d:.2} of 255 apart, {d:.3} on average, {d:.3} lighter\n", .{ what, self.worst, self.mean, self.lighter });
    }
};

/// A black world in lit fog under a sun, and a window that looks at it.
pub const Place = struct {
    device: *headless.HeadlessDevice,
    renderer: world_renderer.WorldRenderer,
    world: World,
    target: world_renderer.ColorTarget,
    view: world_renderer.EntityCamera,
    sky: Entity,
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
            .sky = sky,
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

    /// A room of the barn's size with level gaps in one side, and a low sun.
    fn blinds() !Place {
        var place = try init(.{ 4.3, 1.4646, 3.6 }, .{ 0.495, 2.4999, 2.6291 }, 40);
        errdefer place.deinit();
        try place.shine(100, 15);
        for (0..14) |index| _ = try place.box(.{ -0.02, 0.12 + 0.24 * @as(f32, @floatFromInt(index)), 3 }, .{ 0.03, 0.21, 6.2 });
        _ = try place.box(.{ 2.5, 1.6, -0.1 }, .{ 5.2, 3.2, 0.2 });
        _ = try place.box(.{ 5.1, 1.6, 3 }, .{ 0.2, 3.2, 6.2 });
        _ = try place.box(.{ 2.5, 1.6, 6.1 }, .{ 5.2, 3.2, 0.2 });
        _ = try place.box(.{ 2.5, 3.3, 3 }, .{ 5.4, 0.2, 6.4 });
        return place;
    }

    /// A hall 16 m by 30, 8 m high, one long side of it boards 48 cm wide with gaps of 12 cm.
    pub fn hall() !Place {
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

    pub fn look(self: *Place, eye: [3]f32, toward: [3]f32) void {
        const old = self.view;
        self.view = .lookingAt(math.vec3(eye[0], eye[1], eye[2]), math.vec3(toward[0], toward[1], toward[2]));
        self.view.fov_y = old.fov_y;
        self.view.near = old.near;
        self.view.far = old.far;
    }

    pub fn deinit(self: *Place) void {
        self.target.deinit();
        self.renderer.deinit();
        self.world.deinit();
    }

    pub fn box(self: *Place, at: [3]f32, size: [3]f32) !Entity {
        const entity = try self.world.createNamedEntity("Board");
        var renderer = components.MeshRenderer{};
        renderer.setMesh("cube");
        renderer.setMaterial("#000000");
        try self.world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(at[0], at[1], at[2])).withScaleVec(math.vec3(size[0], size[1], size[2])));
        try self.world.setComponent(entity, components.MeshRenderer, renderer);
        return entity;
    }

    pub fn move(self: *Place, entity: Entity, way: [3]f32) void {
        self.world.getComponentMut(entity, Transform).?.position += math.vec3(way[0], way[1], way[2]);
    }

    /// A fox out of the project in `root`, which only `pose` moves.
    pub fn fox(self: *Place, root: []const u8, at: [3]f32) !Entity {
        self.renderer.setAssetRoot(root);
        const entity = try self.world.createNamedEntity("Fox");
        var renderer = components.MeshRenderer{};
        renderer.setMesh("assets/fox.glb");
        try self.world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(at[0], at[1], at[2])).withScaleVec(math.vec3(0.02, 0.02, 0.02)));
        try self.world.setComponent(entity, components.MeshRenderer, renderer);
        var animator = components.Animator{ .playing = false, .loop = true };
        animator.setClip("Run");
        try self.world.setComponent(entity, components.Animator, animator);
        return entity;
    }

    /// It is `time` seconds into its run.
    pub fn pose(self: *Place, entity: Entity, time: f32) void {
        self.world.getComponentMut(entity, components.Animator).?.time = time;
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
    pub fn frame(self: *Place) !void {
        try self.renderer.renderWithSettings(&self.world, self.view.camera(), &self.target, self.time, .{ .air_quality = self.quality });
        self.time += 1.0 / 60.0;
    }

    /// What the window shows. Caller frees.
    pub fn shown(self: *Place) ![]u8 {
        return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &self.target);
    }

    /// A picture by itself, with every cell asking the sun's map at `points`
    /// points, one by one; 0: as it is drawn. Caller frees.
    pub fn picture(self: *Place, points: u32) ![]u8 {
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

test "few maps that reach far keep the shafts" {
    // Texels of 7 to 20 cm, wider than a cell nearby, in a map of 300 to 900 m along the light.
    const Case = struct { what: []const u8, hard: ?Hard, maps: u32, distance: f32 };
    var wrong: u32 = 0;
    for ([_]Case{
        .{ .what = "the barn, one map to 100 m", .hard = null, .maps = 1, .distance = 100 },
        .{ .what = "behind leaves, one map to 150 m", .hard = .leaves, .maps = 1, .distance = 150 },
        .{ .what = "under a tree, one map to 300 m", .hard = .under_a_tree, .maps = 1, .distance = 300 },
        .{ .what = "under a tree, three maps to 300 m", .hard = .under_a_tree, .maps = 3, .distance = 300 },
        .{ .what = "under a tree, four maps to 1000 m", .hard = .under_a_tree, .maps = 4, .distance = 1000 },
    }) |case| {
        var place = try if (case.hard) |hard| hard.place() else Place.barn();
        defer place.deinit();
        const light = place.world.getComponentMut(place.sun, components.LightComponent).?;
        light.shadow_cascades = case.maps;
        light.shadow_distance = case.distance;
        const right = try place.picture(many);
        defer allocator.free(right);
        const picture = try place.picture(0);
        defer allocator.free(picture);
        const apart = Apart.of(picture, right);
        apart.print(case.what);
        if (!(apart.worst < 7 and apart.mean < 0.35)) wrong += 1;
    }
    try std.testing.expectEqual(0, wrong);
}

test "where more than the sun is in the fog, a cell's middle does not stand for all of it" {
    const What = enum { lamp, ball, lumps };
    var wrong: u32 = 0;
    for (std.enums.values(What)) |what| {
        var place = try Place.barn();
        defer place.deinit();
        const extra = try place.world.createNamedEntity("Extra");
        switch (what) {
            // Outside, behind the boards.
            .lamp => {
                try place.world.setComponent(extra, Transform, Transform.ident.translate(math.vec3(-0.8, 1.6, 3)));
                try place.world.setComponent(extra, components.LightComponent, .{ .kind = .point, .intensity = 60, .range = 12 });
            },
            .ball => {
                try place.world.setComponent(extra, Transform, Transform.ident.translate(math.vec3(2.5, 1.2, 3)));
                try place.world.setComponent(extra, components.FogVolume, .{ .shape = .sphere, .size = .{ 1.2, 1.2, 1.2, 0 }, .density = 2, .softness = 0 });
            },
            .lumps => {
                const sky = place.world.getComponentMut(place.sky, components.Environment).?;
                sky.air_noise = 1;
                sky.air_noise_size = 0.3;
            },
        }
        const right = try place.picture(many);
        defer allocator.free(right);
        const picture = try place.picture(0);
        defer allocator.free(picture);
        const apart = Apart.of(picture, right);
        apart.print(@tagName(what));
        // Fog as dense as the ball's makes more of what the sun is off.
        if (!(apart.worst < @as(f64, if (what == .ball) 10 else 5) and apart.mean < 0.3)) wrong += 1;
    }
    try std.testing.expectEqual(0, wrong);
}

test "where light bounces, the air has what comes from all around once, and stands still" {
    if (!try @import("trace_test_support.zig").tracesFast()) return error.SkipZigTest;
    // Pale boards under a grey sky: in this room most of the light in the air came off a wall.
    var place = try Place.barn();
    defer place.deinit();
    for (place.world.entitiesWith(components.MeshRenderer)) |entity| {
        place.world.getComponentMut(entity, components.MeshRenderer).?.setMaterial("#c8c8c8");
    }
    const sky = place.world.getComponentMut(place.sky, components.Environment).?;
    sky.sky_color = .{ 0.5, 0.5, 0.5, 1 };
    sky.ambient_intensity = 1;
    sky.air_density = 0.12;
    sky.bounced_light = .low;
    place.renderer.bounced.rounds = 8;
    // Many points of a cell go another way than its middle does; what is around them is the same.
    const right = try place.picture(many);
    defer allocator.free(right);
    const picture = try place.picture(0);
    defer allocator.free(picture);
    const apart = Apart.of(picture, right);
    apart.print("where light bounces");
    // A cell that knows its share of the sun keeps nothing of the frames before: what is around it has to be steady by itself.
    for (0..120) |_| try place.frame();
    var before = try place.shown();
    defer allocator.free(before);
    var moved = Apart{};
    for (0..8) |_| {
        try place.frame();
        const now = try place.shown();
        moved = moved.with(.of(now, before));
        allocator.free(before);
        before = now;
    }
    moved.print("from one frame to the next");
    try std.testing.expect(place.renderer.bounced.used != null);
    try std.testing.expect(apart.worst < 2 and apart.mean < 0.2 and @abs(apart.lighter) < 0.1);
    try std.testing.expect(moved.worst < 0.5);
}

test "where light bounces, no fog in a closed room has the light behind its walls" {
    if (!try @import("trace_test_support.zig").tracesFast()) return error.SkipZigTest;
    // Black inside, so that all the light in the picture is the fog's; the sun lies on a pale ground outside. A cell
    // of the fog is up to a few metres long, so many a one reaches through the walls; at `low` the sun itself does through thinner ones.
    var place = try Place.init(.{ 4.2, 1.6, 5.4 }, .{ 1.2, 1, 0.6 }, 40);
    defer place.deinit();
    try place.shine(100, 35);
    const ground = try place.box(.{ 2.5, -0.2, 3 }, .{ 60, 0.42, 60 });
    place.world.getComponentMut(ground, components.MeshRenderer).?.setMaterial("#c8c8c8");
    _ = try place.box(.{ 2.5, 0, 3 }, .{ 5.2, 0.04, 6.2 });
    _ = try place.box(.{ -0.15, 1.6, 3 }, .{ 0.3, 3.2, 6.6 });
    _ = try place.box(.{ 5.15, 1.6, 3 }, .{ 0.3, 3.2, 6.6 });
    _ = try place.box(.{ 2.5, 1.6, -0.15 }, .{ 5.6, 3.2, 0.3 });
    _ = try place.box(.{ 2.5, 1.6, 6.15 }, .{ 5.6, 3.2, 0.3 });
    _ = try place.box(.{ 2.5, 3.35, 3 }, .{ 5.6, 0.3, 6.6 });
    const sky = place.world.getComponentMut(place.sky, components.Environment).?;
    sky.air_density = 0.06;
    sky.bounced_light = .low;
    place.renderer.bounced.rounds = 8;
    var wrong: u32 = 0;
    for ([_]numbers.Quality{ .low, .medium, .high }) |quality| {
        place.quality = quality;
        const picture = try place.picture(0);
        defer allocator.free(picture);
        var brightest: u8 = 0;
        for (picture, 0..) |value, index| if (index % 4 != 3) {
            brightest = @max(brightest, value);
        };
        std.debug.print("fog at {t} in a closed room: at most {d} of 255\n", .{ quality, brightest });
        if (brightest > 4) wrong += 1;
    }
    try std.testing.expectEqual(0, wrong);
}

test "a thin wall right before the camera lets no sun through" {
    // Its near side eight centimetres and three and a half before the eye: the first cells reach through it.
    for ([_]f32{ 0.08, 0.035 }) |away| {
        var place = try Place.init(.{ 0, 1.6, away }, .{ 0, 1.6, -1 }, 30);
        defer place.deinit();
        place.view.near = 0.01;
        try place.shine(180, 30);
        _ = try place.box(.{ 0, 2, -0.025 }, .{ 12, 6, 0.05 });
        const picture = try place.picture(0);
        defer allocator.free(picture);
        const no_light = try allocator.alloc(u8, picture.len);
        defer allocator.free(no_light);
        @memset(no_light, 0);
        const apart = Apart.of(picture, no_light);
        apart.print("behind a thin wall, against the dark");
        try std.testing.expect(apart.worst < 1);
    }
}

test "a mist that ends within a metre has no stripes, seen from a hill" {
    var place = try Place.init(.{ 0, 14, 0 }, .{ 0, 0, -40 }, 6);
    defer place.deinit();
    try place.shine(100, 35);
    const sky = place.world.getComponentMut(place.sky, components.Environment).?;
    sky.air_density = 0.3;
    var wrong: u32 = 0;
    for ([_]f32{ 0.05, 2, 10 }) |falloff| {
        sky.air_height_falloff = falloff;
        const right = try place.picture(many);
        defer allocator.free(right);
        const picture = try place.picture(0);
        defer allocator.free(picture);
        const apart = Apart.of(picture, right);
        std.debug.print("falloff {d}: ", .{falloff});
        apart.print("a mist from above");
        if (!(apart.mean < 0.5)) wrong += 1;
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

test "a thin shaft seen edge-on is one band of light, wherever it lies between two cells" {
    // The camera stands in the plane of a gap and looks a little aside of it and up, so that the shaft goes across
    // the columns of cells and lies along each. Cells that ask along their middles alone miss it where it lies between
    // two, and it breaks into beads, 38 of 255 too dark. How a gap falls on the map's texels hides that at some
    // angles of the sun, so each picture has its own.
    var place = try Place.barn();
    defer place.deinit();
    const gap = 0.17 + 0.24 * 11.0;
    // A cell's width a metre ahead.
    const cell: f32 = 2 * @tan(math.toRadians(65.0 / 2.0)) / 90.0;
    var wrong: u32 = 0;
    for (0..12) |index| {
        const turn = @as(f32, @floatFromInt(index)) * 0.02;
        if (index < 6) {
            try place.shine(100 + turn, 35);
            // Where the light goes over the ground.
            const goes = [2]f32{ @cos(math.toRadians(10 + turn)), @sin(math.toRadians(10 + turn)) };
            // Moved aside by fifths of a cell that is three metres away.
            const aside = 3 * cell * @as(f32, @floatFromInt(index)) / 5;
            const eye = [3]f32{ goes[0] * 4.4 - goes[1] * aside, 1.6, gap + goes[1] * 4.4 + goes[0] * aside };
            const turned = math.toRadians(6.0);
            const up = math.toRadians(10.0);
            const ahead = [2]f32{ -goes[0] * @cos(turned) - goes[1] * @sin(turned), -goes[1] * @cos(turned) + goes[0] * @sin(turned) };
            place.look(eye, .{ eye[0] + ahead[0] * @cos(up), eye[1] + @sin(up), eye[2] + ahead[1] * @cos(up) });
        } else {
            // One camera, and the sun goes on until the plane of a gap goes through it.
            try place.shine(107.26 + turn, 38.7);
            place.look(.{ 4.3, 1.6, 5.6 }, .{ 0.7, 1.05, 2.2 });
        }
        const right = try place.picture(many);
        defer allocator.free(right);
        const picture = try place.picture(0);
        defer allocator.free(picture);
        // A bead is a cell or two across: smaller than the squares of the other tests.
        const apart = Apart.over(8, picture, right);
        if (apart.darker > 20) {
            std.debug.print("\n[lit fog] edge-on, view {d}: a square is {d:.1} of 255 too dark\n", .{ index, apart.darker });
            wrong += 1;
        }
    }
    try std.testing.expectEqual(0, wrong);
}

test "in a tall window the light through level gaps seen edge-on has no holes" {
    // The cells there are three times as high as they are wide. Blocks as wide as those are small leave most of a cell's
    // height unasked, and a square was 26 of 255 too dark.
    var place = try Place.blinds();
    defer place.deinit();
    try place.widen(202);
    var wrong: u32 = 0;
    for ([_]f32{ 0, 1.5, 2, 2.5 }) |centimetres| {
        // Out of the plane of the gap and into it.
        const aside = [3]f32{ -0.00263 * centimetres, -0.00967 * centimetres, 0 };
        place.look(.{ 4.3 + aside[0], 1.4646 + aside[1], 3.6 }, .{ 0.495 + aside[0], 2.4999 + aside[1], 2.6291 });
        const right = try place.picture(many);
        defer allocator.free(right);
        const picture = try place.picture(0);
        defer allocator.free(picture);
        const apart = Apart.over(8, picture, right);
        if (apart.darker > 20) {
            std.debug.print("\n[lit fog] a tall window, {d} cm aside: a square is {d:.1} of 255 too dark\n", .{ centimetres, apart.darker });
            wrong += 1;
        }
    }
    try std.testing.expectEqual(0, wrong);
}

test "where the sun stands behind a slat, the light around it has no notch" {
    // Seen from there a cell is short in the sun's map, and which way it goes turns about from one cell to the next. Two
    // places across that way lay side by side in some cells and missed a level shaft: 34 of 255 too dark, a cell wide.
    var place = try Place.blinds();
    defer place.deinit();
    try place.widen(height);
    var wrong: u32 = 0;
    for ([_]f32{ 0.11, 0.1 }) |lower| {
        place.look(.{ 4.3, 1.4646 - lower, 3.6 }, .{ 0.495, 2.4999 - lower, 2.6291 });
        const right = try place.picture(many);
        defer allocator.free(right);
        const picture = try place.picture(0);
        defer allocator.free(picture);
        // Squares of a single cell.
        const apart = Apart.over(4, picture, right);
        if (apart.darker > 25) {
            std.debug.print("\n[lit fog] before the sun, {d} m lower: a cell is {d:.1} of 255 too dark\n", .{ lower, apart.darker });
            wrong += 1;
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
                layer.due.add(.square(64), if (cascade == 0) 64 else 32);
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

const Goes = enum { nobody, camera, somebody };

/// How far a window under a sun that turns by `degrees` a frame is, at its worst, from one whose blocks are all
/// made anew in every frame, while somebody or something `goes`; and the tiles a frame makes, at most.
fn turning(degrees: f32, goes: Goes) !struct { apart: Apart, most: u64, all: u64 } {
    var turns = try Place.barn();
    defer turns.deinit();
    var whole = try Place.barn();
    defer whole.deinit();
    var worst = Apart{};
    var most: u64 = 0;
    var made: u64 = 0;
    var walkers: [2]Entity = undefined;
    if (goes == .somebody) for ([_]*Place{ &turns, &whole }, &walkers) |place, *walker| {
        walker.* = try place.box(.{ 1.5, 0.95, 4.5 }, .{ 0.5, 1.9, 0.5 });
    };
    for (0..20) |index| {
        for ([_]*Place{ &turns, &whole }, walkers) |place, walker| {
            try place.shine(100, 35 + degrees * @as(f32, @floatFromInt(index)));
            if (goes == .camera) place.view.pos += math.vec3(-0.03, 0, -0.05);
            if (goes == .somebody) place.move(walker, .{ 0, 0, -0.05 });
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
    for ([_]f32{ 0.05, 0.15 }) |degrees| for ([_]Goes{ .nobody, .camera, .somebody }) |goes| {
        const seen = try turning(degrees, goes);
        std.debug.print("{d} degrees a frame, {s} goes: at most {d} of {d} tiles in one; ", .{ degrees, @tagName(goes), seen.most, seen.all });
        seen.apart.print("a quarter against all");
        // A camera that walks makes the strips it comes to see as well: two tiles, along and down.
        const strips: u64 = switch (goes) {
            .nobody => 0,
            .camera => 4 * 64 + 2 * 4 * 32,
            // And what somebody's shadow lies in, now and before.
            .somebody => 400,
        };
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

test "beside a live mirror the shafts are what they are without it" {
    var alone = try Place.barn();
    defer alone.deinit();
    var beside = try Place.barn();
    defer beside.deinit();
    const probe = try beside.world.createNamedEntity("Mirror");
    try beside.world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(3, 1, 2)));
    try beside.world.setComponent(probe, components.ReflectionProbe, .{ .resolution = 32, .realtime = true });
    const places = [_]*Place{ &alone, &beside };
    var walkers: [2]Entity = undefined;
    for (places, &walkers) |place, *walker| walker.* = try place.box(.{ 1.5, 0.95, 5 }, .{ 0.5, 1.9, 0.5 });
    // At rest, somebody who walks, and somebody who runs.
    for ([_]f32{ 0, 0.025, 0.1 }) |step| {
        var apart = Apart{};
        for (0..24) |index| {
            const before = if (beside.renderer.air) |*state| state.air.blocks.made_tiles else 0;
            for (places, walkers) |place, walker| {
                if (step != 0) place.move(walker, .{ 0, 0, -step });
                try place.frame();
            }
            if (index < 8) continue;
            const without = try alone.shown();
            defer allocator.free(without);
            const with = try beside.shown();
            defer allocator.free(with);
            apart = apart.with(.of(with, without));
            // A turn, and what somebody's shadow lies in.
            try std.testing.expect(beside.renderer.air.?.air.blocks.made_tiles - before <= 1536 + 400);
        }
        std.debug.print("{d} m a frame: ", .{step});
        apart.print("beside a live mirror against without");
        try std.testing.expect(apart.worst < 0.5);
    }
}

test "beside a live mirror blocks are made again only where something changed" {
    var alone = try Place.barn();
    defer alone.deinit();
    var beside = try Place.barn();
    defer beside.deinit();
    const mirror = try beside.world.createNamedEntity("Mirror");
    try beside.world.setComponent(mirror, Transform, Transform.ident.translate(math.vec3(3, 1, 2)));
    try beside.world.setComponent(mirror, components.ReflectionProbe, .{ .resolution = 32, .realtime = true });
    const places = [_]*Place{ &alone, &beside };
    var shutters: [2]Entity = undefined;
    // Before a few of the gaps, from outside.
    for (places, &shutters) |place, *shutter| shutter.* = try place.box(.{ -0.3, 1.6, 3 }, .{ 0.05, 3, 1.2 });
    for (0..24) |_| for (places) |place| try place.frame();
    const blocks = &beside.renderer.air.?.air.blocks;
    const What = enum { nothing, the_mirror_goes, a_shutter_goes, a_shutter_goes_and_a_picture_is_taken, the_shutter_is_gone, the_maps_are_lost, the_camera_goes };
    var wrong: u32 = 0;
    for (std.enums.values(What)) |what| {
        var made: [6]u64 = undefined;
        for (&made, 0..) |*tiles, index| {
            const before = blocks.made_tiles;
            switch (what) {
                .nothing => {},
                .the_mirror_goes => beside.move(mirror, .{ 0, 0, 0.1 }),
                .a_shutter_goes, .a_shutter_goes_and_a_picture_is_taken => if (index == 0) for (places, shutters) |place, shutter| place.move(shutter, .{ 0, 0, 0.7 }),
                .the_shutter_is_gone => if (index == 0) for (places, shutters) |place, shutter| place.world.destroyEntity(shutter),
                .the_camera_goes => if (index < 2) for (places) |place| {
                    place.view.pos += math.vec3(-0.05, 0, -0.1);
                },
                .the_maps_are_lost => if (index == 0) beside.renderer.shadow_maps.forget(),
            }
            // Of the same moment, from elsewhere: it has the maps and the blocks for itself in between.
            if (what == .a_shutter_goes_and_a_picture_is_taken and index == 0) {
                var other = beside.view;
                other.pos += math.vec3(0.5, 0.2, 0);
                allocator.free(try headless.renderToPixelsWithSettings(allocator, &beside.renderer, beside.device.instance, &beside.world, other.camera(), 256, 256, beside.time, null, .{ .air_quality = .high }));
            }
            for (places) |place| try place.frame();
            tiles.* = blocks.made_tiles - before;
        }
        const without = try alone.shown();
        defer allocator.free(without);
        const with = try beside.shown();
        defer allocator.free(with);
        const apart = Apart.of(with, without);
        std.debug.print("{t}: tiles a frame {any}; ", .{ what, made });
        apart.print("beside a live mirror against without");
        // Once the camera has gone the maps lie elsewhere beside a mirror, which has them fitted anew.
        if (!(apart.worst < @as(f64, if (what == .the_camera_goes) 2.5 else 0.5))) wrong += 1;
        const right = switch (what) {
            .nothing, .the_mirror_goes => std.mem.allEqual(u64, &made, 0),
            // At once, and only there. What went once counts as moving for a while.
            .a_shutter_goes => made[0] > 0 and std.mem.max(u64, &made) < 200,
            .a_shutter_goes_and_a_picture_is_taken => made[0] >= 1536 and std.mem.max(u64, made[1..]) < 200,
            .the_shutter_is_gone => made[0] > 0 and made[0] < 200 and std.mem.allEqual(u64, made[1..], 0),
            // At most a quarter a frame until it has gone round, and of that what the view can ask.
            .the_camera_goes, .the_maps_are_lost => made[0] > 0 and std.mem.max(u64, &made) < 1536 and made[5] == 0,
        };
        if (!right) wrong += 1;
    }
    try std.testing.expectEqual(0, wrong);
}

/// A project with a fox in it.
pub const Project = struct {
    dir: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    pub fn init() !Project {
        var project = Project{ .dir = std.testing.tmpDir(.{}) };
        errdefer project.dir.cleanup();
        try project.dir.dir.createDirPath(std.testing.io, "assets");
        try project.dir.dir.writeFile(std.testing.io, .{ .sub_path = "assets/fox.glb", .data = @embedFile("../assets/fixtures/Fox.glb") });
        project.len = try project.dir.dir.realPath(std.testing.io, &project.buffer);
        return project;
    }

    pub fn root(self: *const Project) []const u8 {
        return self.buffer[0..self.len];
    }
};

test "beside a live mirror the shafts follow a figure that stands and only moves its limbs" {
    var project = try Project.init();
    defer project.dir.cleanup();
    var beside = try Place.barn();
    defer beside.deinit();
    // The same, but each frame makes every block.
    var anew = try Place.barn();
    defer anew.deinit();
    const places = [_]*Place{ &beside, &anew };
    var foxes: [2]Entity = undefined;
    for (places, &foxes) |place, *fox| {
        const mirror = try place.world.createNamedEntity("Mirror");
        try place.world.setComponent(mirror, Transform, Transform.ident.translate(math.vec3(3, 1, 2)));
        try place.world.setComponent(mirror, components.ReflectionProbe, .{ .resolution = 32, .realtime = true });
        fox.* = try place.fox(project.root(), .{ 1.2, 0, 2.6 });
        for (0..24) |_| try place.frame();
    }
    var apart = Apart{};
    var least: u64 = std.math.maxInt(u64);
    var most: u64 = 0;
    const blocks = &beside.renderer.air.?.air.blocks;
    anew.renderer.air.?.air.blocks.at_once = true;
    for (1..13) |step| {
        const before = blocks.made_tiles;
        anew.renderer.shadow_maps.forget();
        for (places, foxes) |place, fox| {
            place.pose(fox, 0.08 * @as(f32, @floatFromInt(step)));
            try place.frame();
        }
        least = @min(least, blocks.made_tiles - before);
        most = @max(most, blocks.made_tiles - before);
        const with = try beside.shown();
        defer allocator.free(with);
        const right = try anew.shown();
        defer allocator.free(right);
        apart = apart.with(.of(with, right));
    }
    std.debug.print("a fox: {d} to {d} tiles a frame; ", .{ least, most });
    apart.print("beside a live mirror against all blocks anew");
    // Nobody lists it as changed: its mesh and its place are what they were.
    try std.testing.expect(least > 0 and most < 600);
    try std.testing.expect(apart.worst < 0.1);
}

test "under a sun at rest a crowd that walks has in every frame the shafts that all blocks made anew give" {
    var project = try Project.init();
    defer project.dir.cleanup();
    var wrong: u32 = 0;
    // The second is more than are told one by one (`world_shadows.most_boxes`).
    for ([_]usize{ 60, 300 }) |people| {
        var walks = try Place.hall();
        defer walks.deinit();
        // The same, but each frame makes every block.
        var anew = try Place.hall();
        defer anew.deinit();
        const places = [_]*Place{ &walks, &anew };
        var walkers: [2][300]Entity = undefined;
        // A fox is in no list of what changed, wherever it goes: only what moves is told of it.
        var foxes: [2]Entity = undefined;
        for (places, &walkers, &foxes) |place, *crowd, *fox| {
            for (crowd[0..people], 0..) |*walker, index| {
                const column: f32 = @floatFromInt(index % 15);
                const row: f32 = @floatFromInt(index / 15);
                walker.* = try place.box(.{ 1 + 0.95 * column, 0.95, 8.4 - 1.3 * row }, .{ 0.4, 1.9, 0.4 });
            }
            fox.* = try place.fox(project.root(), .{ 3.5, 0, 6 });
            for (0..12) |_| try place.frame();
        }
        const blocks = &walks.renderer.air.?.air.blocks;
        anew.renderer.air.?.air.blocks.at_once = true;
        var apart = Apart{};
        var same = true;
        var least: u64 = std.math.maxInt(u64);
        var most: u64 = 0;
        const dispatches = blocks.dispatches;
        const frames = 12;
        for (0..frames) |step| {
            const before = blocks.made_tiles;
            anew.renderer.shadow_maps.forget();
            for (places, &walkers, foxes) |place, *crowd, fox| {
                for (crowd[0..people], 0..) |walker, index| {
                    const way = @as(f32, @floatFromInt(index)) * 2.4;
                    place.move(walker, .{ 0.025 * @cos(way), 0, 0.025 * @sin(way) });
                }
                place.move(fox, .{ 0, 0, 0.12 });
                place.pose(fox, 0.05 * @as(f32, @floatFromInt(step)));
                try place.frame();
            }
            least = @min(least, blocks.made_tiles - before);
            most = @max(most, blocks.made_tiles - before);
            const with = try walks.shown();
            defer allocator.free(with);
            const right = try anew.shown();
            defer allocator.free(right);
            same = same and std.mem.eql(u8, with, right);
            apart = apart.with(.of(with, right));
        }
        std.debug.print("{d} people: {d} to {d} tiles a frame in {d} dispatches of {d} frames, {s}; ", .{ people, least, most, blocks.dispatches - dispatches, frames, if (same) "the same byte for byte" else "NOT the same" });
        apart.print("a crowd against all blocks anew");
        if (!same or least == 0 or blocks.dispatches - dispatches != frames) wrong += 1;
        // Few enough to be made at once, though they stand all over the hall.
        if (people == 60 and most > 1536) wrong += 1;
    }
    try std.testing.expectEqual(0, wrong);
}

test "a picture of another shape between two frames leaves the window as it was" {
    var place = try Place.barn();
    defer place.deinit();
    // The sheet has gone some way.
    for (0..24) |index| {
        try place.shine(100, 35 + 0.15 * @as(f32, @floatFromInt(@min(index, 12))));
        try place.frame();
    }
    const before = try place.shown();
    defer allocator.free(before);
    const picture = try headless.renderToPixelsWithSettings(allocator, &place.renderer, place.device.instance, &place.world, place.view.camera(), 256, 256, place.time, null, .{ .air_quality = place.quality });
    allocator.free(picture);
    for (0..4) |_| {
        try place.frame();
        const after = try place.shown();
        defer allocator.free(after);
        const apart = Apart.of(after, before);
        apart.print("a frame after a picture of another shape");
        // Its blocks may lie elsewhere on the boards, no more.
        try std.testing.expect(apart.worst < 2 and apart.mean < 0.1);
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

test "what the light in the fog costs to compile: no more copies of a lookup than are paid for" {
    // Every call is a copy, and Direct3D 12's old compiler pays more than in
    // proportion (docs/RENDERING.md -> "What a lit pixel costs").
    const source = @import("air.zig").light_source;
    // The definition and one call each, but for `four_lit`, which a step asks for its two groups of blocks one after
    // the other. Written out that costs the card less than a loop over the two, and FXC no more (light pass, two runs on
    // two machines each: 2.05, 3.60, 3.75 and 3.73 s, with the loop 2.09, 3.90, 3.98 and 3.99 s).
    for ([_][]const u8{ "sun_in_cell(", "all_of_cell(", "sun_by_map(", "four_lit(" }, [_]usize{ 1, 1, 1, 2 }) |name, calls| {
        errdefer std.debug.print("\n[lit fog] not {d} of {s})\n", .{ calls, name });
        try std.testing.expectEqual(1 + calls, std.mem.count(u8, source, name));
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

/// A window whose workers make nothing until somebody waits for it (`first_use.hold`).
fn slowWindow() !Place {
    var place = try Place.barn();
    errdefer place.deinit();
    place.renderer.setAssetLoading(.background);
    try first_use.hold(&place.renderer.pipeline.builder);
    return place;
}

test "fog in a window goes on without its shafts until what draws them is made, and then has them" {
    if (!lit_ahead.possible) return error.SkipZigTest;
    for ([_]f32{ 0, 0.3 }) |degrees| {
        var place = try slowWindow();
        defer place.deinit();
        for (0..4) |index| {
            // What the first three frames had ordered is there for the fourth.
            if (index == 3) place.renderer.air.?.air.coming.?.finish();
            try place.shine(100, 35 + degrees * @as(f32, @floatFromInt(index)));
            try place.frame();
            const air = &place.renderer.air.?.air;
            try std.testing.expectEqual(index == 3, air.blocks.across > 0);
            // Until then through the pass that knows of none, and no other is made.
            try std.testing.expectEqual(index == 3, air.pipelines.?.lights[1][0] != null);
            try std.testing.expect(air.pipelines.?.lights[0][0] != null);
        }
        try std.testing.expectEqual(null, place.renderer.air.?.air.coming);
        const came = try place.shown();
        defer allocator.free(came);
        // The shafts are right in the very frame they come in: those of a window that begins with them.
        var other = try Place.barn();
        defer other.deinit();
        try other.shine(100, 35 + degrees * 3);
        other.time = place.time - 1.0 / 60.0;
        try other.frame();
        const right = try other.shown();
        defer allocator.free(right);
        const off = Apart.of(came, right);
        std.debug.print("shafts that came in: at worst {d:.2} of 255 apart, {d:.3} on average\n", .{ off.worst, off.mean });
        try reference_picture.expectSame(right, came);
    }
}

test "fog that begins has the processors to itself, and then what draws its shafts keeps one worker busy" {
    if (!lit_ahead.possible) return error.SkipZigTest;
    var place = try slowWindow();
    defer place.deinit();
    const pipeline = &place.renderer.pipeline;
    const builder = &pipeline.builder;
    // What this frame makes for its fog takes a slow driver as long as all else in it.
    try place.frame();
    try std.testing.expect(place.renderer.air.?.air.pipelines.?.lights[0][0] != null);
    try std.testing.expectEqual(null, place.renderer.air.?.air.coming);
    try place.frame();
    try std.testing.expect(place.renderer.air.?.air.coming != null);
    try std.testing.expectEqual(1, builder.workers.?.queue.len);
    // It counts, so a game that is closed meanwhile is silent at once, and a slow driver is given nothing beside it
    // that no frame asks for.
    try std.testing.expectEqual(1, builder.inHand());
    pipeline.sparing = true;
    pipeline.ahead.all = true;
    lit_ahead.end(pipeline, true, "");
    try std.testing.expectEqual(0, builder.ahead);
}

test "fog in a picture that is asked for waits for what draws its shafts" {
    if (!lit_ahead.possible) return error.SkipZigTest;
    var place = try slowWindow();
    defer place.deinit();
    for (0..2) |_| try place.frame();
    try std.testing.expect(place.renderer.air.?.air.coming != null);
    try std.testing.expectEqual(0, place.renderer.air.?.air.blocks.across);
    const asked = try place.picture(0);
    defer allocator.free(asked);
    try std.testing.expect(place.renderer.air.?.air.blocks.across > 0);
    // Nor does it count as something the workers have any more.
    try place.frame();
    try std.testing.expectEqual(0, place.renderer.pipeline.builder.inHand());
    var other = try Place.barn();
    defer other.deinit();
    other.time = place.time - 1.0 / 60.0;
    const right = try other.picture(0);
    defer allocator.free(right);
    try reference_picture.expectSame(right, asked);
}

test "fog has its shafts in the very frame in which light begins to bounce, and makes no pass for it there" {
    if (!lit_ahead.possible or !try @import("trace_test_support.zig").tracesFast()) return error.SkipZigTest;
    var place = try slowWindow();
    defer place.deinit();
    for (0..3) |_| try place.frame();
    place.renderer.air.?.air.coming.?.finish();
    try place.frame();
    const air = &place.renderer.air.?.air;
    try std.testing.expect(air.blocks.across > 0);
    place.world.getComponentMut(place.sky, components.Environment).?.bounced_light = .low;
    for (0..2) |_| try place.frame();
    @import("light_behind.zig").finish(&place.renderer);
    const Made = struct {
        var passes: u32 = 0;

        fn count(label: []const u8) void {
            if (std.mem.startsWith(u8, label, "air_")) passes += 1;
        }
    };
    Made.passes = 0;
    pipeline_share.before_compile = &Made.count;
    defer pipeline_share.before_compile = null;
    for (0..40) |_| {
        try std.testing.expect(air.blocks.across > 0 and !air.probes);
        try place.frame();
        if (place.renderer.bounced.used != null) break;
    } else return error.TestUnexpectedResult;
    // The workers made the twin of what the fog is drawn through, with the light's own passes.
    try std.testing.expect(air.blocks.across > 0 and air.probes);
    try std.testing.expectEqual(0, Made.passes);
    try std.testing.expectEqual(null, air.coming);
    try std.testing.expectEqual(null, air.pipelines.?.lights[0][1]);
}

test "fog that goes and comes while what draws its shafts is made orders it once" {
    if (!lit_ahead.possible) return error.SkipZigTest;
    var place = try slowWindow();
    for (0..2) |_| try place.frame();
    const coming = place.renderer.air.?.air.coming.?;
    for ([_]bool{ false, true, false, true }) |fog| {
        place.world.getComponentMut(place.sky, components.Environment).?.air = fog;
        for (0..2) |_| try place.frame();
        try std.testing.expectEqual(coming, place.renderer.air.?.air.coming.?);
        try std.testing.expectEqual(0, place.renderer.air.?.air.blocks.across);
    }
    coming.finish();
    try place.frame();
    try std.testing.expect(place.renderer.air.?.air.blocks.across > 0);
    place.deinit();
    // And a window may end with them in the workers' hands.
    var short = try slowWindow();
    for (0..2) |_| try short.frame();
    try std.testing.expect(!short.renderer.air.?.air.coming.?.isThere());
    short.deinit();
}

test "fog whose blocks a card refuses while a window goes on is given up, once" {
    if (!lit_ahead.possible) return error.SkipZigTest;
    var place = try slowWindow();
    defer place.deinit();
    for (0..2) |_| try place.frame();
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    const air = &place.renderer.air.?.air;
    air.blocks.shader = "fn no_card_takes_this";
    air.coming.?.shader = air.blocks.shader;
    air.coming.?.finish();
    try std.testing.expect(!air.broken and air.coming.?.doubted.load(.acquire));
    // A frame makes them once more, and sees that it was no other's error.
    try place.frame();
    try std.testing.expect(air.broken and air.coming == null);
    const errors = gpu_errors.count();
    for (0..2) |_| try place.frame();
    try std.testing.expectEqual(errors, gpu_errors.count());
}

test "fog in a scene from its start has shafts in the first picture, where a driver compiles quickly" {
    if (!lit_ahead.possible) return error.SkipZigTest;
    for ([_]bool{ false, true, false }, [_]bool{ true, true, false }) |sparing, casts| {
        var place = try Place.barn();
        defer place.deinit();
        place.world.getComponentMut(place.sun, components.LightComponent).?.cast_shadows = casts;
        var registry: ComponentRegistry = .init(allocator);
        defer registry.deinit();
        try components.registerBuiltins(&registry);
        var prefabs: prefab.Library = .init(allocator, &registry, null);
        defer prefabs.deinit();
        place.renderer.setAssetLoading(.background);
        place.renderer.pipeline.sparing = sparing;
        place.renderer.warmScene(&place.world, &prefabs, .{ .air_quality = .high }, true);
        try place.frame();
        // Where it takes seconds, nobody waits for them. A sun without a map has no blocks, and nothing is made for them.
        try std.testing.expectEqual(!sparing and casts, place.renderer.air.?.air.blocks.across > 0);
        try std.testing.expectEqual(null, place.renderer.air.?.air.coming);
    }
}

test "fog without blocks is lit by a pass that has none of their part, and shows the same" {
    const point = @import("air.zig").point_source;
    for ([_][]const u8{ "sun_in_cell", "var sun_blocks" }) |name| try std.testing.expectEqual(0, std.mem.count(u8, point, name));
    // The one that the light's probes have is no part of the blocks.
    const probes = @embedFile("../shaders/light_probes.wgsl");
    try std.testing.expectEqual(std.mem.count(u8, probes, "textureGather("), std.mem.count(u8, point, "textureGather("));
    for ([_]numbers.Quality{ .low, .medium, .high }, [_]u32{ width, width, 1280 }) |quality, wide| {
        var place = try Place.barn();
        defer place.deinit();
        var whole = try Place.barn();
        defer whole.deinit();
        for ([_]*Place{ &place, &whole }) |one| {
            one.quality = quality;
            if (wide != width) try one.widen(wide);
            try one.frame();
        }
        const lights = &whole.renderer.air.?.air.pipelines.?.lights;
        try std.testing.expect(lights[0][0] != null and lights[1][0] == null);
        // The other through the pass that has it: that is another one, for the same pass made twice is shared.
        const layouts = @import("air.zig").lightLayouts(whole.device.device);
        defer for (layouts) |layout| pipeline_share.releaseBindGroupLayout(layout);
        const again = @import("air.zig").lightPipeline(whole.device.device, layouts, @import("air.zig").point_source, false);
        defer pipeline_share.releaseComputePipeline(again);
        try std.testing.expectEqual(lights[0][0], again);
        const with_blocks = @import("air.zig").lightPipeline(whole.device.device, layouts, @import("air.zig").light_source, false);
        try std.testing.expect(with_blocks != again);
        pipeline_share.releaseComputePipeline(lights[0][0]);
        lights[0][0] = with_blocks;
        for (0..3) |_| for ([_]*Place{ &place, &whole }) |one| try one.frame();
        const by_points = try place.shown();
        defer allocator.free(by_points);
        const by_whole = try whole.shown();
        defer allocator.free(by_whole);
        try reference_picture.expectSame(by_whole, by_points);
    }
}
