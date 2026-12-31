//! **The picture with what is hidden left out is the picture with everything
//! drawn** (docs/RENDERING.md → "What hides what"). Two renderers draw one
//! world: one hides (`hiding.mode` `.always`), the other never does. Down a
//! street, through rooms full of random boxes, past edges and cracks a fraction
//! of a pixel wide, against the lens and far from the world's origin the two
//! pictures are the same bytes; and in the street nearly nothing behind the
//! walls is drawn.
//!
//! `kept_draws_render_tests.zig` runs its changes and its flights this way too.
const std = @import("std");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const compare = @import("../image/compare.zig");
const support = @import("render_test_support.zig");
const world_renderer = @import("world_renderer.zig");
const world_hiding = @import("world_hiding.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const kept_hide = @import("kept_hide.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const street_scene = @import("../harness/street_scene.zig");
const growth_tests = @import("kept_growth_render_tests.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const WorldRenderer = world_renderer.WorldRenderer;

const Rig = struct {
    device: *headless.HeadlessDevice,
    world: World,
    /// `[0]` hides.
    renderers: [2]WorldRenderer,
    targets: [2]world_renderer.ColorTarget,
    view: world_renderer.EntityCamera = .lookingAt(.{ 0, 1, 6, 1 }, .{ 0, 1, 0, 1 }),
    time: f32 = 0,
    settings: rendering_settings.Settings = .{},

    fn create(width: u32, height: u32) !*Rig {
        const device = try headless.sharedDevice();
        const rig = try allocator.create(Rig);
        errdefer allocator.destroy(rig);
        rig.* = .{ .device = device, .world = World.init(allocator), .renderers = undefined, .targets = undefined };
        for (&rig.renderers, &rig.targets) |*renderer, *target| {
            renderer.* = WorldRenderer.init(allocator, device.device, device.queue);
            target.* = try .create(device.device, width, height);
        }
        rig.renderers[0].hiding.mode = .always;
        rig.renderers[1].hiding.mode = .never;

        return rig;
    }

    fn destroy(self: *Rig) void {
        for (&self.renderers) |*renderer| renderer.deinit();
        for (&self.targets) |*target| target.deinit();
        self.world.deinit();
        allocator.destroy(self);
    }

    /// Another world for the same renderers.
    fn empty(self: *Rig) void {
        self.world.deinit();
        self.world = World.init(allocator);
    }

    fn mesh(self: *Rig, name: []const u8, material: []const u8, transform: Transform) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, Transform, transform);
        var renderer = components.MeshRenderer{};
        renderer.setMesh(name);
        renderer.setMaterial(material);
        try self.world.setComponent(entity, components.MeshRenderer, renderer);
        return entity;
    }

    fn sun(self: *Rig) !void {
        const entity = try self.world.createNamedEntity("Sun");
        try self.world.setComponent(entity, Transform, Transform.ident.withRotation(math.vec3(1, 0.3, 0), -1.0));
        try self.world.setComponent(entity, components.LightComponent, .{ .kind = .directional, .intensity = 2, .cast_shadows = true });
    }

    /// From one point at another, the lens as it was.
    fn look(self: *Rig, from: [3]f32, at: [3]f32) void {
        const eye: math.Vec = .{ from[0], from[1], from[2], 1 };
        const target: math.Vec = .{ at[0], at[1], at[2], 1 };
        self.view.pos = eye;
        self.view.forward = math.normalize3(target - eye);
    }

    /// Draw the world both ways: the bytes of the picture, once both agree.
    /// The caller frees them.
    fn frame(self: *Rig, what: []const u8) ![]u8 {
        var pictures: [2][]u8 = undefined;
        for (&self.renderers, &self.targets, &pictures) |*renderer, *target, *picture| {
            try renderer.renderWithSettings(&self.world, self.view.camera(), target, self.time, self.settings);
            picture.* = try headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, target);
        }
        defer allocator.free(pictures[1]);
        errdefer allocator.free(pictures[0]);
        errdefer std.debug.print("\n[hiding] {s}, {d} pixels wide\n", .{ what, self.targets[0].width });
        try reference_picture.expectExact(self.device.repeats, pictures[0], pictures[1]);
        return pictures[0];
    }

    fn same(self: *Rig, what: []const u8) !void {
        allocator.free(try self.frame(what));
    }

    /// What the last frame hid.
    fn hidden(self: *Rig) kept_hide.Hidden {
        world_hiding.hearHidden(&self.renderers[0], true);
        return self.renderers[0].hiding.hidden;
    }
};

test "hiding: down the street the picture is the same, and nearly nothing behind its walls is drawn" {
    const rig = try Rig.create(960, 540);
    defer rig.destroy();
    try rig.sun();
    for (0..16_000) |index| {
        const item = street_scene.object(@intCast(index));
        _ = try rig.mesh(item.mesh, item.material, .{
            .position = math.vec3(item.position[0], item.position[1], item.position[2]),
            .rotation = math.quatFromNormAxisAngle(math.vec3_up, item.yaw),
            .scale = math.vec3(item.scale[0], item.scale[1], item.scale[2]),
        });
    }
    for (0..8) |step| {
        const along: f32 = @floatFromInt(step);
        rig.look(.{ @sin(along) * 2, 1.7, 2 - along }, .{ @sin(along * 0.9) * 6, 1.4, -10 - along });
        rig.time += 1.0 / 60.0;
        try rig.same("the street");
        const hidden = rig.hidden();
        const share = @as(f32, @floatFromInt(hidden.instances)) / @as(f32, @floatFromInt(@max(hidden.tested, 1)));
        try expect(hidden.tested > 4000);
        // All that is in the picture, and nothing that is only drawn for its shadow.
        const counted = rig.renderers[0].frameStats();
        try expectEqual(counted.instances, hidden.tested);
        try expect(share > 0.975);
        // The frame's counts are those with nothing left out, and say what was.
        try expectEqual(rig.renderers[1].frameStats().triangles, counted.triangles);
        try expectEqual(hidden, counted.hidden);
        try expect(counted.hidden.triangles * 10 > counted.triangles * 9);
        try expectEqual(kept_hide.Hidden{}, rig.renderers[1].frameStats().hidden);
    }
}

/// A third renderer that hides and whose air leaves out the cells nobody sees too (`air_seen.zig`),
/// held against a picture with all of them. A few pixels of the street differ by 1 of 255 all the same,
/// always the same ones: 6 at most on a software driver, 4 on a Radeon. It may be three times that;
/// with every cell left out, seen or not, it is nearly 500.
const Sparing = struct {
    renderer: WorldRenderer,
    target: world_renderer.ColorTarget,
    pictures: usize = 0,
    differing: usize = 0,
    most: usize = 0,
    worst: u8 = 0,
    /// Whether it had anything to leave cells out by.
    spared: bool = false,
    /// Whether the card draws the same bytes twice (`HeadlessDevice.repeats`).
    repeats: bool,

    fn init(rig: *const Rig) !Sparing {
        var renderer = WorldRenderer.init(allocator, rig.device.device, rig.device.queue);
        errdefer renderer.deinit();
        renderer.hiding.mode = .always;
        return .{ .renderer = renderer, .target = try .create(rig.device.device, rig.targets[0].width, rig.targets[0].height), .repeats = rig.device.repeats };
    }

    fn deinit(self: *Sparing) void {
        self.target.deinit();
        self.renderer.deinit();
    }

    /// The frame `rig` drew last, which `all` shows. Without fog there are no cells to leave out.
    fn next(self: *Sparing, rig: *Rig, all: []const u8, has_fog: bool) !void {
        try self.renderer.renderWithSettings(&rig.world, rig.view.camera(), &self.target, rig.time, rig.settings);
        if (self.renderer.air) |*state| for (&state.air.views) |*slot| if (slot.*) |*view| {
            self.spared = self.spared or view.depth != null;
        };
        const picture = try headless.readback(allocator, rig.device.instance, rig.device.device, rig.device.queue, &self.target);
        defer allocator.free(picture);
        if (!has_fog or !self.repeats) try reference_picture.expectExact(self.repeats, all, picture);
        if (!has_fog) return;
        const apart = compare.compareRedraw(all, picture);
        self.pictures += 1;
        self.differing += @intFromBool(apart.differing > 0);
        self.most = @max(self.most, apart.differing);
        self.worst = @max(self.worst, apart.worst);
    }

    fn held(self: *const Sparing) !void {
        errdefer self.print();
        if (support.printMode()) self.print();
        try expect(self.spared and (!self.repeats or self.worst <= 1 and self.most <= 18));
    }

    fn print(self: *const Sparing) void {
        std.debug.print("\n[hiding] air with the cells left out that nobody sees: {d} of {d} pictures with fog differ, {d} pixels at most, by {d} of 255 at most\n", .{ self.differing, self.pictures, self.most, self.worst });
    }
};

test "hiding: thick air and the full sky over the street are the same with what is hidden left out" {
    const rig = try Rig.create(480, 270);
    defer rig.destroy();
    // Only this quality leaves cells out, and `auto` is a lower one on the software driver.
    rig.settings.air_quality = .high;
    // Here the air works out every cell in both: what it leaves out is `Sparing`'s question.
    rig.renderers[0].air = .{ .air = .init(rig.device.device, rig.device.queue) };
    rig.renderers[0].air.?.air.spares = false;
    var sparing = try Sparing.init(rig);
    defer sparing.deinit();
    try rig.sun();
    for (0..4_000) |index| {
        const item = street_scene.object(@intCast(index));
        _ = try rig.mesh(item.mesh, item.material, .{
            .position = math.vec3(item.position[0], item.position[1], item.position[2]),
            .rotation = math.quatFromNormAxisAngle(math.vec3_up, item.yaw),
            .scale = math.vec3(item.scale[0], item.scale[1], item.scale[2]),
        });
    }
    // A lamp in the first house, whose light its walls keep out of the street's fog.
    const lamp = try rig.world.createNamedEntity("Lamp");
    try rig.world.setComponent(lamp, Transform, Transform.ident.translate(.{ 10, 2, -5, 0 }));
    try rig.world.setComponent(lamp, components.LightComponent, .{ .kind = .spot, .intensity = 80, .range = 20, .cast_shadows = true });
    const weather = try rig.world.createNamedEntity("Weather");
    try rig.world.setComponent(weather, components.Environment, .{ .sky = .atmosphere });
    var clear: []u8 = &.{};
    defer allocator.free(clear);
    // Neither, the fog, the sky, both by day, at dusk and at night.
    for ([_]struct { bool, bool, f32 }{ .{ false, false, 10 }, .{ true, false, 10 }, .{ false, true, 10 }, .{ true, true, 10 }, .{ true, true, 18 }, .{ true, true, 23 } }, 0..) |scene, index| {
        const environment = rig.world.getComponentMut(weather, components.Environment).?;
        environment.air = scene[0];
        environment.air_density = 0.15;
        environment.atmosphere_model = if (scene[1]) .full else .simple;
        environment.time_of_day = scene[2];
        for (0..4) |step| {
            const along: f32 = @floatFromInt(step * 2);
            rig.look(.{ @sin(along) * 2, 1.7, 2 - along }, .{ @sin(along * 0.9) * 6, 1.4, -10 - along });
            rig.time += 1.0 / 60.0;
            const picture = try rig.frame("the street in the fog");
            defer allocator.free(picture);
            try sparing.next(rig, picture, scene[0]);
            const hidden = rig.hidden();
            try expect(hidden.instances * 10 > hidden.tested * 8);
        }
        // From one place each time, or the walk alone would tell them apart.
        rig.look(.{ 0, 1.7, 2 }, .{ 0, 1.4, -10 });
        const picture = try rig.frame("the street in the fog, from its end");
        defer allocator.free(picture);
        try sparing.next(rig, picture, scene[0]);
        if (index == 0) clear = try allocator.dupe(u8, picture) else try expect(!std.mem.eql(u8, clear, picture));
    }
    try sparing.held();
}

fn placed(position: [3]f32, scale: [3]f32) Transform {
    return .{ .position = math.vec3(position[0], position[1], position[2]), .scale = math.vec3(scale[0], scale[1], scale[2]) };
}

/// A room of random meshes of every size around the camera, some of them
/// through it.
fn furnish(rig: *Rig, random: std.Random, count: usize, origin: [3]f32) !void {
    rig.empty();
    try rig.sun();
    const meshes = [_][]const u8{ "cube", "cube", "cube", "sphere", "cone", "cylinder", "plane", "torus" };
    const materials = [_][]const u8{ "blue", "orange", "green", "metal", "white", "red" };
    for (0..count) |_| {
        // Some of them walls: large, thin and nearer the middle.
        const wall = random.uintLessThan(u8, 6) == 0;
        const reach: f32 = if (wall) 8 else 16;
        const place = math.vec3(
            origin[0] + (random.float(f32) * 2 - 1) * reach,
            origin[1] + (random.float(f32) * 2 - 1) * reach * 0.4,
            origin[2] + (random.float(f32) * 2 - 1) * reach,
        );
        const turn = math.quatFromNormAxisAngle(
            math.normalize3(math.vec3(random.float(f32) - 0.5, random.float(f32) + 0.01, random.float(f32) - 0.5)),
            random.float(f32) * std.math.tau,
        );
        const size = if (wall)
            math.vec3(2 + random.float(f32) * 6, 1 + random.float(f32) * 5, 0.02 + random.float(f32) * 0.3)
        else
            math.vec3(0.1 + random.float(f32), 0.1 + random.float(f32), 0.1 + random.float(f32));
        _ = try rig.mesh(meshes[if (wall) 0 else random.uintLessThan(usize, meshes.len)], materials[random.uintLessThan(usize, materials.len)], .{ .position = place, .rotation = turn, .scale = size });
    }
}

/// `rooms` rooms, each looked at from its middle a few ways.
fn lookAround(rig: *Rig, seed: u64, rooms: usize, origin: [3]f32) !u64 {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var sum: u64 = 0;
    for (0..rooms) |room| {
        try furnish(rig, random, 220, origin);
        rig.view.mode = if (room % 5 == 4) .orthographic else .perspective;
        rig.view.fov_y = math.toRadians(([_]f32{ 60, 8, 35, 110, 60 })[room % 5]);
        rig.view.ortho_size = 6;
        for (0..4) |_| {
            var at = origin;
            for (&at) |*value| value.* += random.float(f32) * 2 - 1;
            var from = origin;
            for (&from) |*value| value.* += (random.float(f32) * 2 - 1) * 6;
            rig.look(from, at);
            rig.time += 1.0 / 60.0;
            var name: [48]u8 = undefined;
            try rig.same(try std.fmt.bufPrint(&name, "room {d} of seed {x}", .{ room, seed }));
            sum += rig.hidden().instances;
        }
    }
    return sum;
}

test "hiding: random rooms seen through every lens are the same with what is hidden left out" {
    const rig = try Rig.create(160, 120);
    defer rig.destroy();
    // And it did hide: many times a frame.
    try expect(try lookAround(rig, 0x0cc1, 40, .{ 0, 0, 0 }) > 160 * 20);
}

test "hiding: so are rooms far from the origin, where a coordinate is only good to a millimetre" {
    const rig = try Rig.create(160, 120);
    defer rig.destroy();
    try expect(try lookAround(rig, 0xfa2, 20, .{ 9000, 40, -7000 }) > 80 * 10);
}

test "hiding: and a hundred kilometres out, where it is only good to a centimetre" {
    const rig = try Rig.create(160, 120);
    defer rig.destroy();
    try expect(try lookAround(rig, 0xfa3, 20, .{ 90_000, 40, -70_000 }) > 80 * 10);
}

test "hiding: motion vectors and the eye's history see the same" {
    const rig = try Rig.create(160, 120);
    defer rig.destroy();
    var prng = std.Random.DefaultPrng.init(0x7aa);
    const random = prng.random();
    for (0..12) |room| {
        try furnish(rig, random, 220, .{ 0, 0, 0 });
        const eye = try rig.world.createNamedEntity("Camera");
        try rig.world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try rig.world.setComponent(eye, components.PostProcess, if (room % 2 == 0) .{ .taa = true } else .{ .taa = true, .motion_blur = 1, .ssr = 1 });
        const turn = random.float(f32) * 6;
        for (0..8) |step| {
            const along = turn + @as(f32, @floatFromInt(step)) * 0.02;
            rig.look(.{ @sin(along) * 5, 0.5, @cos(along) * 5 }, .{ 0, 0, 0 });
            rig.time += 1.0 / 60.0;
            var name: [48]u8 = undefined;
            try rig.same(try std.fmt.bufPrint(&name, "room {d}, frame {d} of its history", .{ room, step }));
        }
        try expect(rig.hidden().instances > 0);
    }
}

test "hiding: a thing on the move behind a wall's edge moves in either of a frame's two looks that sees it" {
    const rig = try Rig.create(160, 120);
    defer rig.destroy();
    try rig.sun();
    const eye = try rig.world.createNamedEntity("Camera");
    try rig.world.setComponent(eye, components.CameraComponent, .{ .active = true });
    // The picture is taken from a part of a pixel beside where the motion
    // vectors are.
    try rig.world.setComponent(eye, components.PostProcess, .{ .taa = true, .motion_blur = 1 });
    rig.look(.{ 0, 0, 6 }, .{ 0, 0, 0 });
    const lean = 1.0 / 30.0;
    const pixel = 2 * 8.0 * @tan(rig.view.fov_y / 2) / 120.0;
    // The wall leans, so its edge goes through every part of a pixel on its way
    // up the picture.
    _ = try rig.mesh("cube", "white", .{
        .position = math.vec3(-5 * @cos(lean), -5 * @sin(lean), 0),
        .rotation = math.quatFromNormAxisAngle(math.vec3(0, 0, 1), lean),
        .scale = math.vec3(10, 30, 0.02),
    });
    // Forty blocks of three pixels behind it, two metres on, each out past its
    // edge by up to a pixel or short of it by as much, and never where it was.
    var blocks: [40]Entity = undefined;
    for (&blocks) |*block| block.* = try rig.mesh("cube", "red", Transform.ident);
    var hidden: usize = 0;
    for (0..24) |step| {
        for (&blocks, 0..) |block, index| {
            const up = (@as(f32, @floatFromInt(index)) - 19.5) * 3 * pixel;
            const out = (@as(f32, @floatFromInt((index * 7 + step * 5) % 25)) - 12) / 12 * pixel;
            rig.world.getComponentMut(block, Transform).?.* = placed(.{ out - up * @tan(lean) - 1.5 * pixel, up, -2 }, .{ 3 * pixel, 2 * pixel, 0.02 });
        }
        rig.time += 1.0 / 60.0;
        try rig.same("blocks behind an edge");
        hidden += rig.hidden().instances;
    }
    try expect(hidden > 24 * 8);
}

test "hiding: nothing hides behind a wall that can be seen through" {
    const rig = try Rig.create(160, 120);
    defer rig.destroy();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "assets/shaders");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/shaders/lattice.wgsl", .data =
        \\fn surface(in: Surface) -> vec4<f32> {
        \\    if (fract(in.world_position.x * 2.0) < 0.7) { discard; }
        \\    return vec4<f32>(pbr_lighting(in), 1.0);
        \\}
        \\
    });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    for (&rig.renderers) |*renderer| {
        renderer.setAssetRoot(root);
        renderer.setInstance(rig.device.instance);
    }
    try rig.sun();
    rig.look(.{ 0, 1, 6 }, .{ 0, 1, 0 });
    const wall = try rig.mesh("cube", "white", placed(.{ 0, 1, 0 }, .{ 9, 7, 0.2 }));
    for (0..15) |index| _ = try rig.mesh("sphere", "red", placed(.{ @as(f32, @floatFromInt(index % 5)) - 2, @as(f32, @floatFromInt(index / 5)), -3 }, .{ 0.7, 0.7, 0.7 }));
    const whole = try rig.frame("a wall before fifteen balls");
    defer allocator.free(whole);
    try expectEqual(15, rig.hidden().instances);
    var lattice = components.MaterialComponent{};
    lattice.setShader("assets/shaders/lattice.wgsl");
    for ([_]components.MaterialComponent{
        // Cut away, all of it.
        .{ .alpha = 0.3, .alpha_mode = .cutout },
        .{ .alpha = 0.3 },
        .{ .transmission = 0.9, .roughness = 0.1 },
        lattice,
    }, [_][]const u8{ "a wall cut away", "a wall that blends", "a wall of glass", "a wall of a person's own shader" }) |material, what| {
        try rig.world.setComponent(wall, components.MaterialComponent, material);
        for (0..2) |_| {
            const picture = try rig.frame(what);
            defer allocator.free(picture);
            try expectEqual(0, rig.hidden().instances);
            try expect(!std.mem.eql(u8, whole, picture));
        }
    }
    try expectEqual(0, rig.renderers[0].custom_failures);
}

test "hiding: what looks out from behind a wall by a fraction of a pixel is drawn" {
    const rig = try Rig.create(160, 120);
    defer rig.destroy();
    try rig.sun();
    rig.look(.{ 0, 1, 6 }, .{ 0, 1, 0 });
    // At its distance a pixel of the box is about eight centimetres.
    _ = try rig.mesh("cube", "white", placed(.{ 0, 1, 0 }, .{ 3, 3, 0.2 }));
    const box = try rig.mesh("sphere", "red", Transform.ident.withScale(0.8));
    var pictures: [2]?[]u8 = .{ null, null };
    defer for (pictures) |picture| if (picture) |bytes| allocator.free(bytes);
    for (0..80) |step| {
        const across = 1.2 + @as(f32, @floatFromInt(step)) * 0.013;
        rig.world.getComponentMut(box, Transform).?.position = math.vec3(across, 1.1, -3);
        const picture = try rig.frame("a ball looking out");
        if (step == 0) {
            pictures[0] = picture;
            try expectEqual(1, rig.hidden().instances);
        } else {
            if (pictures[1]) |bytes| allocator.free(bytes);
            pictures[1] = picture;
        }
    }
    // It went from hidden to seen on the way.
    try expectEqual(0, rig.hidden().instances);
    try expect(!std.mem.eql(u8, pictures[0].?, pictures[1].?));
}

test "hiding: so it is a hundred kilometres out, where rounding moves an edge by more than that" {
    const rig = try Rig.create(160, 120);
    defer rig.destroy();
    var hidden: usize = 0;
    for ([_][3]f32{ .{ 90_000, 40, -70_000 }, .{ -110_000, 900, 30_000 } }, 0..) |origin, place| {
        rig.empty();
        const middle = math.vec3(origin[0], origin[1], origin[2]);
        // A metre from the lens, where a coordinate's last digit is half a pixel.
        const away = 1.0;
        const pixel = 2 * away * @tan(rig.view.fov_y / 2) / 120.0;
        var wall = placed(.{ -1, 0, 0 }, .{ 2, 4, 0.01 });
        wall.position += middle;
        _ = try rig.mesh("cube", "white", wall);
        // One far behind it, which is hidden all the same, and a column of
        // them at its edge.
        var deep = placed(.{ -4, 0, -12 }, .{ 0.5, 0.5, 0.5 });
        deep.position += middle;
        _ = try rig.mesh("cube", "blue", deep);
        var blocks: [26]Entity = undefined;
        for (&blocks) |*block| block.* = try rig.mesh("cube", "red", Transform.ident);
        for (0..60) |step| {
            const turn = @as(f32, @floatFromInt(step)) * 0.013 - 0.39;
            for (&blocks, 0..) |block, index| {
                const up = (@as(f32, @floatFromInt(index)) - 12.5) * 4 * pixel;
                const out = (@as(f32, @floatFromInt((index * 7 + step * 5) % 25)) - 12) / 6 * pixel;
                var transform = placed(.{ out - 1.5 * pixel, up, -0.1 }, .{ 3 * pixel, 3 * pixel, 0.01 });
                transform.position += middle;
                rig.world.getComponentMut(block, Transform).?.* = transform;
            }
            rig.look(.{ origin[0] + @sin(turn) * away, origin[1], origin[2] + @cos(turn) * away }, origin);
            var name: [48]u8 = undefined;
            try rig.same(try std.fmt.bufPrint(&name, "place {d}, look {d} at an edge", .{ place, step }));
            hidden += rig.hidden().instances;
        }
    }
    try expect(hidden > 60);
}

test "hiding: what shows through a crack between two walls is drawn" {
    const rig = try Rig.create(160, 120);
    defer rig.destroy();
    try rig.sun();
    const left = try rig.mesh("cube", "white", Transform.ident);
    const right = try rig.mesh("cube", "white", Transform.ident);
    for (0..4) |index| _ = try rig.mesh("cube", "red", placed(.{ @as(f32, @floatFromInt(index)) * 0.8 - 1.2, 1, -4 }, .{ 0.7, 0.7, 0.7 }));
    var hid = false;
    var seen = false;
    for (0..90) |step| {
        const crack = @as(f32, @floatFromInt(step % 30)) * 0.004;
        const turn = @as(f32, @floatFromInt(step / 30)) * 0.3 - 0.3;
        for ([_]Entity{ left, right }, [_]f32{ -1, 1 }) |wall, way| rig.world.getComponentMut(wall, Transform).?.* = .{
            .position = math.vec3(way * (2 + crack / 2), 1, 0),
            .scale = math.vec3(4, 5, 0.1),
        };
        rig.look(.{ @sin(turn) * 5, 1.3, @cos(turn) * 5 }, .{ 0, 1, 0 });
        try rig.same("a crack");
        const instances = rig.hidden().instances;
        hid = hid or instances == 4;
        seen = seen or instances < 4;
    }
    try expect(hid and seen);
}

test "hiding: a wall the lens cuts into covers nothing where it is cut away" {
    const rig = try Rig.create(160, 120);
    defer rig.destroy();
    for ([_][3]f32{ .{ 0, 0, 0 }, .{ 9000, 40, -7000 } }) |origin| {
        rig.empty();
        try rig.sun();
        const middle = math.vec3(origin[0], origin[1], origin[2]);
        for ([_][3]f32{ .{ 0, 1, 0 }, .{ 0, 1, -6 } }, [_][3]f32{ .{ 6, 5, 0.3 }, .{ 40, 30, 0.2 } }, [_][]const u8{ "white", "orange" }) |position, scale, material| {
            var transform = placed(position, scale);
            transform.position += middle;
            _ = try rig.mesh("cube", material, transform);
        }
        for (0..5) |index| {
            var transform = placed(.{ @as(f32, @floatFromInt(index)) - 2, 1, -3 }, .{ 0.6, 0.6, 0.6 });
            transform.position += middle;
            _ = try rig.mesh("sphere", "blue", transform);
        }
        // Along the wall and through its face, a centimetre and a half at a time.
        for (0..40) |step| {
            const across = 0.42 - @as(f32, @floatFromInt(step)) * 0.015;
            rig.look(.{ origin[0] + 0.4, origin[1] + 1, origin[2] + across }, .{ origin[0] - 1.2, origin[1] + 1.1, origin[2] + across - 1 });
            try rig.same("a wall across the lens");
        }
    }
}

test "hiding: a wall that is hidden itself is no longer drawn to hide behind, until it shows" {
    const rig = try Rig.create(160, 120);
    defer rig.destroy();
    try rig.sun();
    rig.look(.{ 0, 1, 8 }, .{ 0, 1, 0 });
    const front = try rig.mesh("cube", "white", placed(.{ 0, 1, 2 }, .{ 9, 7, 0.2 }));
    // Behind it a second wall, and five smaller ones behind that.
    _ = try rig.mesh("cube", "red", placed(.{ 0, 1, 0 }, .{ 4, 3, 0.2 }));
    for (1..6) |index| _ = try rig.mesh("cube", "blue", placed(.{ 0, 1, -@as(f32, @floatFromInt(index)) }, .{ 1.4, 1, 0.2 }));
    const renderer = &rig.renderers[0];
    try rig.same("a wall before six");
    try expectEqual(7, renderer.hiding.pyramid.occluders);
    try expectEqual(6, rig.hidden().instances);
    try rig.same("a wall before six, again");
    try expectEqual(1, renderer.hiding.pyramid.occluders);
    try expectEqual(6, rig.hidden().instances);
    // It is taken away: the same frame draws them all, and the next hides again.
    rig.world.getComponentMut(front, components.MeshRenderer).?.visible = false;
    try rig.same("nothing before them");
    try expectEqual(0, rig.hidden().instances);
    try rig.same("nothing before them, again");
    try expectEqual(5, rig.hidden().instances);
}

test "hiding: the forest behind a ridge is left out, and is reason enough to look what is" {
    const rig = try Rig.create(640, 480);
    defer rig.destroy();
    try rig.sun();
    var map = try growth_tests.hills(0);
    defer map.deinit();
    for (&rig.renderers) |*renderer| renderer.chunk_stream_on_render = true;
    const land = try growth_tests.layLand(&rig.world, "Land", &map, 1);
    const rules = &rig.world.getComponentMut(land, components.TerrainScatter).?.rules;
    // A forest and its rocks alone, no farther than the map, and round ones:
    // what is counted is triangles.
    rules[0].density = 0.2;
    rules[1].draw_distance = 170;
    rules[1].setMesh("sphere");
    rules[2].density = 0;
    // Nothing but the ground is a mesh of its own here.
    const renderer = &rig.renderers[0];
    renderer.hiding.mode = .auto;
    for (0..12) |step| {
        const along = @as(f32, @floatFromInt(step)) * 4 - 20;
        rig.look(.{ along, growth_tests.hillsAt(along, 50, 0) + 2, 50 }, .{ along * 0.6, growth_tests.hillsAt(along * 0.6, 0, 0) - 6, 0 });
        try rig.same("a forest behind a ridge");
        try expect(renderer.hiding.testing);
        const hidden = rig.hidden();
        const share = @as(f32, @floatFromInt(hidden.instances)) / @as(f32, @floatFromInt(@max(hidden.tested, 1)));
        try expect(hidden.tested > 4_000);
        try expect(share > 0.5);
    }
}

test "hiding: left to itself it is tried where there is much to draw, and rests where nothing is hidden" {
    const rig = try Rig.create(160, 120);
    defer rig.destroy();
    const renderer = &rig.renderers[0];
    renderer.hiding.mode = .auto;
    // No shadows: this is a hundred and sixty frames, and a software GPU draws
    // them too.
    const lamp = try rig.world.createNamedEntity("Sun");
    try rig.world.setComponent(lamp, Transform, Transform.ident.withRotation(math.vec3(1, 0.3, 0), -1.0));
    try rig.world.setComponent(lamp, components.LightComponent, .{ .kind = .directional, .intensity = 2, .cast_shadows = false });
    rig.look(.{ 0, 3, 14 }, .{ 0, 0, 0 });
    const wall = try rig.mesh("cube", "white", placed(.{ 0, 1, 10 }, .{ 40, 20, 0.2 }));
    for (0..20) |index| _ = try rig.mesh("sphere", "red", Transform.ident.translate(.{ @as(f32, @floatFromInt(index)) - 10, 0, 0, 0 }));
    try rig.same("twenty balls behind a wall");
    // Not worth a pyramid, nor a depth of its own to start the picture from.
    try expectEqual(0, renderer.hiding.pyramid.occluders);
    for (0..300) |index| {
        const place: f32 = @floatFromInt(index);
        _ = try rig.mesh("sphere", "blue", Transform.ident.withScale(0.2).translate(.{ @mod(place, 50) * 0.3 - 7, @floor(place / 50) * 0.2 - 3, 0, 0 }));
    }
    try rig.same("three hundred behind a wall");
    try expect(rig.hidden().instances > 280);
    try rig.same("three hundred behind a wall, again");
    try expect(renderer.hiding.testing);
    // The wall stands behind them now: it is hidden behind, and hides nothing.
    // Two or three frames find out, and then the view is let be a while.
    rig.world.getComponentMut(wall, Transform).?.position = math.vec3(0, 1, -10);
    var tested: u32 = 0;
    var last: usize = 0;
    for (0..80) |step| {
        try rig.same("three hundred in plain sight");
        if (!renderer.hiding.testing) continue;
        tested += 1;
        last = step;
    }
    try expect(tested >= 3 and tested <= 12);
    try expect(last > 30);
    // With nothing to hide behind either there is nothing to test.
    rig.world.getComponentMut(wall, components.MeshRenderer).?.visible = false;
    for (0..40) |_| {
        try rig.same("no wall at all");
        try expect(!renderer.hiding.testing);
        try expectEqual(0, rig.hidden().tested);
    }
    // It is back where it hides them: found out before long.
    rig.world.getComponentMut(wall, components.MeshRenderer).?.visible = true;
    rig.world.getComponentMut(wall, Transform).?.position = math.vec3(0, 1, 10);
    for (0..40) |_| try rig.same("behind the wall once more");
    try expect(rig.hidden().instances > 280);
}
