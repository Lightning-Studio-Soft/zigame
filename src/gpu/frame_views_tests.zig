//! **The views of what a picture costs, on a real device** (docs/RENDERING.md
//! → "Views of what a picture costs"): each view's numbers against a scene
//! made to have them, every kind of draw there is in each of them, and nothing
//! left of a view once it is off.
const std = @import("std");
const crowd = @import("../crowd/crowd.zig");
const components = @import("../components/mod.zig");
const dense_models = @import("../harness/dense_models.zig");
const math = @import("../math/vec.zig");
const particles = @import("../particles/particles.zig");
const png = @import("../image/png.zig");
const views = @import("../debug_draw/views.zig");
const Entity = @import("../ecs/world.zig").Entity;
const Settings = @import("../project/rendering_settings.zig").Settings;
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const headless = @import("headless.zig");
const frame_views = @import("frame_views.zig");
const Shot = @import("frame_view_reading.zig").Shot;
const Studio = @import("effects_studio.zig").Studio;
const world_renderer = @import("world_renderer.zig");
const Yard = @import("texture_stream_render_tests.zig").Yard;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const View = views.View;

const size: u32 = 64;
const clock = 0.4;

/// What one view of a world showed: its numbers, their colours and the count.
const Taken = struct {
    seen: views.Seen,
    numbers: []u8,
    pixels: []u8,

    fn deinit(self: Taken) void {
        allocator.free(self.numbers);
        allocator.free(self.pixels);
    }

    fn at(self: Taken, across: usize, down: usize) [4]f16 {
        return std.mem.bytesAsSlice([4]f16, self.numbers)[down * size + across];
    }

    fn middle(self: Taken) f16 {
        return self.at(size / 2, size / 2)[0];
    }

    fn colour(self: Taken, across: usize, down: usize) [3]u8 {
        return self.pixels[(down * size + across) * 4 ..][0..3].*;
    }
};

/// A renderer, and a project folder for what it loads.
const Rig = struct {
    tmp: std.testing.TmpDir,
    device: *headless.HeadlessDevice,
    renderer: world_renderer.WorldRenderer,
    target: world_renderer.ColorTarget,
    settings: Settings = .{},

    fn init() !Rig {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "assets");
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        defer allocator.free(root);
        const device = try headless.sharedDevice();
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        errdefer renderer.deinit();
        renderer.setAssetRoot(root);
        renderer.readback = true;
        return .{ .tmp = tmp, .device = device, .renderer = renderer, .target = try .create(device.device, size, size) };
    }

    fn deinit(self: *Rig) void {
        self.target.deinit();
        self.renderer.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Rig, name: []const u8, bytes: []const u8) !void {
        var buffer: [128]u8 = undefined;
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&buffer, "assets/{s}", .{name}), .data = bytes });
    }

    /// The game's own picture.
    fn picture(self: *Rig, world: *const World, from: world_renderer.EntityCamera) ![]u8 {
        try self.renderer.renderWithSettings(world, from.camera(), &self.target, clock, self.settings);
        return self.pixels();
    }

    fn pixels(self: *Rig) ![]u8 {
        return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &self.target);
    }

    fn take(self: *Rig, world: *const World, from: world_renderer.EntityCamera, view: View) !Taken {
        var shot: Shot = .begin(&self.renderer, view);
        defer shot.end();
        try self.renderer.renderWithSettings(world, from.camera(), &self.target, clock, self.settings);
        const seen = try shot.read(allocator, self.device.instance, world, from.camera(), &self.target, clock, self.settings);
        const numbers = try self.readNumbers();
        errdefer allocator.free(numbers);
        return .{ .seen = seen, .numbers = numbers, .pixels = try self.pixels() };
    }

    /// The numbers under the last picture of a view.
    fn readNumbers(self: *Rig) ![]u8 {
        return headless.readbackTexture(allocator, self.device.instance, self.device.device, self.device.queue, self.renderer.views.numbers().?, size, size, frame_views.numbers_pixel_bytes);
    }
};

/// Eleven metres across, ten metres before the origin, looking at it.
const camera: world_renderer.EntityCamera = .{ .pos = .{ 0, 0, 10, 0 }, .forward = .{ 0, 0, -1, 0 }, .up = .{ 0, 1, 0, 0 }, .fov_y = 1, .near = 0.1, .far = 100 };

/// As near as what it looks at fills most of the picture.
const near_camera: world_renderer.EntityCamera = .{ .pos = .{ 0, 0, 4, 0 }, .forward = .{ 0, 0, -1, 0 }, .up = .{ 0, 1, 0, 0 }, .fov_y = 1, .near = 0.1, .far = 100 };

/// Two metres across, seen flat: 32 pixels a metre.
const flat_camera: world_renderer.EntityCamera = .{ .pos = .{ 0, 0, 10, 0 }, .forward = .{ 0, 0, -1, 0 }, .up = .{ 0, 1, 0, 0 }, .fov_y = 0, .near = 0.1, .far = 100, .mode = .orthographic, .ortho_size = 1 };

fn addMesh(world: *World, mesh: []const u8, transform: Transform) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, transform);
    var renderer: components.MeshRenderer = .{};
    renderer.setMesh(mesh);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

/// A wall over the whole picture, its face at `depth`.
fn addWall(world: *World, depth: f32, material: components.MaterialComponent) !Entity {
    const wall = try addMesh(world, "cube", .{ .position = math.vec3(0, 0, depth - 0.05), .scale = math.vec3(60, 60, 0.1) });
    try world.setComponent(wall, components.MaterialComponent, material);
    return wall;
}

fn addSun(world: *World) !Entity {
    const sun = try world.createEntity();
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2 });
    return sun;
}

fn addLight(world: *World, place: math.Vec, light: components.LightComponent) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, Transform.ident.translate(place));
    try world.setComponent(entity, components.LightComponent, light);
    return entity;
}

test "frame views: overdraw is one for every layer over a pixel, and what a wall hides is not among them" {
    var rig: Rig = try .init();
    defer rig.deinit();
    for (0..5) |layers| {
        var world: World = .init(allocator);
        defer world.deinit();
        _ = try addWall(&world, -5, .{});
        for (0..layers) |layer| _ = try addWall(&world, @floatFromInt(layer), .{ .alpha = 0.5 });
        // Behind the wall.
        _ = try addWall(&world, -9, .{ .alpha = 0.5 });
        const taken = try rig.take(&world, camera, .overdraw);
        defer taken.deinit();
        errdefer std.debug.print("{d} layers: {any}\n", .{ layers, taken.seen });
        const expected: f64 = @floatFromInt(layers + 1);
        try expectEqual(expected, taken.seen.mean());
        try expectEqual(@as(u64, size * size), taken.seen.pixels[View.overdraw.stepOf(@floatCast(expected))]);
        try expectEqual(@as(u64, 0), taken.seen.empty);
        try expectEqual(View.overdraw.steps()[View.overdraw.stepOf(@floatCast(expected))].color, taken.colour(3, 60));
    }
}

test "frame views: lights counts those that reach a place, whatever else is lit" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var world: World = .init(allocator);
    defer world.deinit();
    const wall = try addWall(&world, -5, .{});
    // A scene without a light has the renderer's own.
    const alone = try rig.take(&world, camera, .lights);
    defer alone.deinit();
    try expectEqual(@as(f64, 1), alone.seen.mean());

    _ = try addSun(&world);
    // Three that reach all of the wall.
    for (0..3) |index| _ = try addLight(&world, math.vec3(@floatFromInt(index), 0, 0), .{ .kind = .point, .range = 90, .cast_shadows = false });
    // One a metre before its middle, that reaches two.
    _ = try addLight(&world, math.vec3(0, 0, -4), .{ .kind = .point, .range = 2, .cast_shadows = false });
    // One that shines on its upper half alone, one that shines away from it,
    // and one that gives nothing.
    const up = try addLight(&world, math.vec3(0, 30, -4), .{ .kind = .spot, .range = 90, .inner_cone = 40, .outer_cone = 44, .cast_shadows = false });
    world.getComponentMut(up, Transform).?.* = Transform.ident.translate(math.vec3(0, 30, -4)).withRotation(math.vec3_right, math.toRadians(90));
    const away = try addLight(&world, math.vec3(0, 0, 0), .{ .kind = .spot, .range = 90, .cast_shadows = false });
    world.getComponentMut(away, Transform).?.* = Transform.ident.withRotation(math.vec3_up, math.toRadians(180));
    _ = try addLight(&world, math.vec3(0, 0, 0), .{ .kind = .point, .range = 90, .intensity = 0, .cast_shadows = false });

    const taken = try rig.take(&world, camera, .lights);
    defer taken.deinit();
    errdefer std.debug.print("middle {d}, corner {d}\n", .{ taken.middle(), taken.at(1, size - 2)[0] });
    try expectEqual(@as(f16, 5), taken.middle());
    try expectEqual(@as(f16, 4), taken.at(1, size - 2)[0]);

    // What is unlit has its colour whatever shines on it.
    try world.setComponent(wall, components.MaterialComponent, .{ .unlit = true });
    const unlit = try rig.take(&world, camera, .lights);
    defer unlit.deinit();
    try expectEqual(@as(f64, 0), unlit.seen.mean());
    try expectEqual(@as(u64, 0), unlit.seen.empty);
}

/// A model of tens of thousands of triangles.
fn statue() ![]u8 {
    for (dense_models.models) |entry| {
        if (entry.family == .statue) return dense_models.glb(allocator, entry, 16);
    }
    unreachable;
}

fn standing(distance: f32) world_renderer.EntityCamera {
    return .{ .pos = .{ 0, 1.2, distance, 0 }, .forward = .{ 0, 0, -1, 0 }, .up = .{ 0, 1, 0, 0 }, .fov_y = 0.5, .near = 0.1, .far = 2000 };
}

/// The one level everything in the picture is at: a picture that is read back
/// has no fade from one to the next.
fn levelIn(taken: Taken) !views.Detail {
    var only: ?views.Detail = null;
    for (std.enums.values(views.Detail)) |level| {
        if (taken.seen.pixels[@backingInt(level)] == 0) continue;
        errdefer std.debug.print("levels: {any}\n", .{taken.seen.pixels});
        if (only != null) return error.SeveralLevels;
        only = level;
    }
    return only orelse error.NothingDrawn;
}

test "frame views: detail tells a model's levels by how far it is, and a dense one that has none" {
    var rig: Rig = try .init();
    defer rig.deinit();
    const bytes = try statue();
    defer allocator.free(bytes);
    try rig.write("statue.glb", bytes);
    try rig.write("whole.glb", bytes);
    try rig.write("whole.glb.import.json", "{\"detail_levels\": false}");

    var world: World = .init(allocator);
    defer world.deinit();
    const model = try addMesh(&world, "assets/statue.glb", .ident);
    {
        const near = try rig.take(&world, standing(3), .detail);
        defer near.deinit();
        try expectEqual(views.Detail.finest, try levelIn(near));
        const far = try rig.take(&world, standing(60), .detail);
        defer far.deinit();
        const level = try levelIn(far);
        try expect(level == .second or level == .third or level == .further);
    }
    // The renderer draws pictures to keep, every triangle of them, as before.
    try expect(!rig.renderer.detail.on);
    const kept = try rig.picture(&world, standing(60));
    defer allocator.free(kept);
    const whole_triangles = rig.renderer.frameStats().triangles;
    try expect(whole_triangles >= views.Detail.dense_triangles);

    world.getComponentMut(model, components.MeshRenderer).?.setMesh("assets/whole.glb");
    const none = try rig.take(&world, standing(60), .detail);
    defer none.deinit();
    try expectEqual(views.Detail.none_and_dense, try levelIn(none));
    // A cube needs none.
    world.getComponentMut(model, components.MeshRenderer).?.setMesh("cube");
    const cube = try rig.take(&world, standing(3), .detail);
    defer cube.deinit();
    try expectEqual(views.Detail.none, try levelIn(cube));

    // A hand-made level is a level too.
    world.getComponentMut(model, components.MeshRenderer).?.setMesh("assets/whole.glb");
    var lod: components.Lod = .{ .distance1 = 10, .distance2 = 1000 };
    lod.setMesh1("assets/statue.glb");
    try world.setComponent(model, components.Lod, lod);
    const by_hand = try rig.take(&world, standing(60), .detail);
    defer by_hand.deinit();
    try expectEqual(views.Detail.second, try levelIn(by_hand));
}

test "frame views: shadows is a mesh's triangles, times its copies, times the pictures they are drawn into" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var world: World = .init(allocator);
    defer world.deinit();
    const wall = try addWall(&world, 0, .{});
    // With every map drawn anew in every frame.
    rig.renderer.keep_shadow_maps = false;
    // A cube has 12 triangles, and a lamp draws six pictures.
    const lamp = try addLight(&world, math.vec3(0, 0, 4), .{ .kind = .point, .range = 30, .cast_shadows = true });
    const lit = try rig.take(&world, camera, .shadows);
    defer lit.deinit();
    try std.testing.expectApproxEqRel(@as(f16, 12.0 * 6 / 1000.0), lit.middle(), 0.002);

    // Seven more copies of the same mesh, wherever they are.
    for (0..7) |index| _ = try addMesh(&world, "cube", Transform.ident.translate(math.vec3(@as(f32, @floatFromInt(index)) - 3, 3, -3)));
    const many = try rig.take(&world, camera, .shadows);
    defer many.deinit();
    try std.testing.expectApproxEqRel(@as(f16, 8 * 12.0 * 6 / 1000.0), many.middle(), 0.002);

    // The one that casts none adds none, and says so; the others go on.
    world.getComponentMut(wall, components.MeshRenderer).?.cast_shadows = false;
    const off = try rig.take(&world, camera, .shadows);
    defer off.deinit();
    try expectEqual(@as(f16, 0), off.middle());
    // Nor does a window pane, which the light goes through.
    world.getComponentMut(wall, components.MeshRenderer).?.cast_shadows = true;
    try world.setComponent(wall, components.MaterialComponent, .{ .transmission = 1 });
    const pane = try rig.take(&world, camera, .shadows);
    defer pane.deinit();
    try expectEqual(@as(f16, 0), pane.middle());
    world.glass_lets_light_in = false;
    const solid = try rig.take(&world, camera, .shadows);
    defer solid.deinit();
    try std.testing.expectApproxEqRel(@as(f16, 8 * 12.0 * 6 / 1000.0), solid.middle(), 0.002);
    // Nor does any without a light that casts one.
    world.getComponentMut(lamp, components.LightComponent).?.cast_shadows = false;
    const dark = try rig.take(&world, camera, .shadows);
    defer dark.deinit();
    try expectEqual(@as(f64, 0), dark.seen.mean());
}

test "frame views: of shadows that are kept, only what is drawn again counts" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var world: World = .init(allocator);
    defer world.deinit();
    _ = try addWall(&world, 0, .{});
    _ = try addLight(&world, math.vec3(0, 0, 4), .{ .kind = .point, .range = 30, .cast_shadows = true });
    const crate = try addMesh(&world, "sphere", Transform.ident.translate(math.vec3(0, 1, 2)));
    const still = try rig.take(&world, camera, .shadows);
    defer still.deinit();
    try expectEqual(@as(f64, 0), still.seen.sum);
    try expect(still.seen.shadows_kept);

    // One moves: its own triangles count, and a part of what is drawn again
    // under it, which is less than all of the lamp's maps.
    rig.renderer.views.shown = .shadows;
    defer rig.renderer.views.shown = .none;
    for (0..3) |step| {
        world.getComponentMut(crate, Transform).?.position[0] = @as(f32, @floatFromInt(step)) * 0.1;
        try rig.renderer.render(&world, camera.camera(), &rig.target, clock);
    }
    const numbers = try headless.readbackTexture(allocator, rig.device.instance, rig.device.device, rig.device.queue, rig.renderer.views.numbers().?, size, size, frame_views.numbers_pixel_bytes);
    defer allocator.free(numbers);
    var most: f16 = 0;
    var least: f16 = std.math.inf(f16);
    for (std.mem.bytesAsSlice([4]f16, numbers)) |pixel| if (pixel[3] > 0) {
        most = @max(most, pixel[0]);
        least = @min(least, pixel[0]);
    };
    // The wall's cube has 12 triangles, and every map whole would be 0.072.
    try expect(least > 0 and least < 0.05);
    try expect(most > least);
}

fn plainPicture(side: u32) ![]u8 {
    const bytes = try allocator.alloc(u8, @as(usize, side) * side * 4);
    defer allocator.free(bytes);
    @memset(bytes, 200);
    return png.encodeRgba(allocator, side, side, bytes);
}

test "frame views: textures is how many texels lie under a pixel, along one side" {
    var rig: Rig = try .init();
    defer rig.deinit();
    for ([_]struct { u32, []const u8 }{ .{ 512, "large.png" }, .{ 64, "fit.png" }, .{ 16, "small.png" } }) |file| {
        const bytes = try plainPicture(file[0]);
        defer allocator.free(bytes);
        try rig.write(file[1], bytes);
    }
    // Two metres of wall in 64 pixels, wearing each picture once.
    const cases = [_]struct { path: []const u8, repeat: f32 = 1, texels: f16 }{
        .{ .path = "assets/large.png", .texels = 8 },
        .{ .path = "assets/fit.png", .texels = 1 },
        .{ .path = "assets/fit.png", .repeat = 4, .texels = 4 },
        .{ .path = "assets/small.png", .texels = 0.25 },
        .{ .path = "", .texels = 0 },
    };
    for (cases) |case| {
        var world: World = .init(allocator);
        defer world.deinit();
        const wall = try addMesh(&world, "cube", .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(2, 2, 0.1) });
        var material: components.MaterialComponent = .{ .uv_scale = .{ case.repeat, case.repeat, 0, 0 } };
        material.setBaseColorTexture(case.path);
        try world.setComponent(wall, components.MaterialComponent, material);
        const taken = try rig.take(&world, flat_camera, .textures);
        defer taken.deinit();
        errdefer std.debug.print("\"{s}\" x {d}: {d}\n", .{ case.path, case.repeat, taken.middle() });
        try std.testing.expectApproxEqAbs(case.texels, taken.middle(), 0.01 * case.texels);

        // A sprite of the same size says the same.
        const sprite = try world.createEntity();
        try world.setComponent(sprite, Transform, Transform.ident.translate(math.vec3(0, 0, 2)));
        var look: components.Sprite = .{ .size = .{ 2, 2, 0, 0 } };
        look.setTexture(case.path);
        try world.setComponent(sprite, components.Sprite, look);
        const flat = try rig.take(&world, flat_camera, .textures);
        defer flat.deinit();
        errdefer std.debug.print("sprite \"{s}\": {d}\n", .{ case.path, flat.middle() });
        try std.testing.expectApproxEqAbs(case.texels / @as(f16, @floatCast(case.repeat)), flat.middle(), 0.01 * case.texels);
    }
}

test "frame views: textures follows the maps where a surface lays them: in metres, and larger far off" {
    var rig: Rig = try .init();
    defer rig.deinit();
    const bytes = try plainPicture(64);
    defer allocator.free(bytes);
    try rig.write("fit.png", bytes);
    // Of 64 texels, on two metres of wall in 64 pixels.
    const cases = [_]struct { mapping: components.MaterialMapping = .mesh, repeat: f32, far: f32 = 0, texels: f16 }{
        .{ .repeat = 2, .texels = 2 },
        // So many times in each metre, whatever the mesh's layout is.
        .{ .mapping = .world, .repeat = 2, .texels = 4 },
        .{ .mapping = .object, .repeat = 2, .texels = 4 },
        // Sixteen repeats are too small to be told apart: a quarter as many.
        .{ .repeat = 16, .texels = 16 },
        .{ .repeat = 16, .far = 2, .texels = 4 },
        .{ .mapping = .world, .repeat = 8, .far = 2, .texels = 4 },
    };
    for (cases) |case| {
        var world: World = .init(allocator);
        defer world.deinit();
        const wall = try addMesh(&world, "cube", .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(2, 2, 0.1) });
        var material: components.MaterialComponent = .{ .mapping = case.mapping, .far_scale = case.far, .uv_scale = .{ case.repeat, case.repeat, 0, 0 } };
        material.setBaseColorTexture("assets/fit.png");
        try world.setComponent(wall, components.MaterialComponent, material);
        const taken = try rig.take(&world, flat_camera, .textures);
        defer taken.deinit();
        errdefer std.debug.print("{t} x {d}, larger by {d}: {d}\n", .{ case.mapping, case.repeat, case.far, taken.middle() });
        try std.testing.expectApproxEqAbs(case.texels, taken.middle(), 0.02 * case.texels);
        try expectEqual(@as(u64, size * size), taken.seen.drawn());
    }
}

/// The number in the middle of the view that was just drawn.
fn middleOf(renderer: *const world_renderer.WorldRenderer, wide: u32, high: u32) !f32 {
    const shared = try headless.sharedDevice();
    const bytes = try headless.readbackTexture(allocator, shared.instance, shared.device, shared.queue, renderer.views.numbers().?, wide, high, frame_views.numbers_pixel_bytes);
    defer allocator.free(bytes);
    return std.mem.bytesAsSlice([4]f16, bytes)[high / 2 * wide + wide / 2][0];
}

test "frame views: textures is of the levels that are there, while larger ones are on their way" {
    var yard = try Yard.init();
    defer yard.deinit();
    const shared = try headless.sharedDevice();
    var target: world_renderer.ColorTarget = try .create(shared.device, 200, 120);
    defer target.deinit();
    // Close before the wall that is wrapped in one picture.
    yard.camera.pos = .{ -0.6, 1.4, -1.2, 0 };
    const renderer = &yard.renderer;
    renderer.views.shown = .textures;
    renderer.assets.setTextures(.exact);
    try yard.frame(&target);
    const whole = try middleOf(renderer, target.width, target.height);
    try expect(whole > 2);

    // Read from the disk by a host that never waits, like a game's window.
    yard.streamIn(4);
    allocator.free(try yard.shot());
    renderer.setAssetLoading(.background);
    renderer.assets.setTextures(.kept);
    renderer.assets.clear();
    var there: std.StaticBitSet(16) = .empty;
    var found: f32 = 0;
    var sharp: usize = 0;
    for (0..4000) |_| {
        if (sharp > 3) break;
        try yard.frame(&target);
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        const near = (renderer.assets.color_maps.get("assets/near.png") orelse continue) orelse continue;
        found = try middleOf(renderer, target.width, target.height);
        errdefer std.debug.print("from level {d}: {d}, and {d} with all of them\n", .{ near.top, found, whole });
        try std.testing.expectApproxEqRel(whole / @as(f32, @floatFromInt(@as(u32, 1) << @intCast(near.top))), found, 0.01);
        there.set(near.top);
        sharp = if (yard.isSharp()) sharp + 1 else 0;
    } else return error.NeverSharp;
    // It came with its small levels, and got larger ones.
    try expect(there.count() > 1);
    try expect(found > 1);
}

test "frame views: textures says when their budget has no room for what the picture shows" {
    var yard = try Yard.init();
    defer yard.deinit();
    const shared = try headless.sharedDevice();
    // Two walls and a floor, each near enough to show the largest level of its
    // picture: with the bumps of one of them more than a megabyte.
    try Yard.hang(&yard.world, "Beside", "cube", "assets/bumps.png", "", .{ 1, 1 }, .{ .position = math.vec3(1.2, 1.4, -2.6), .scale = math.vec3(1.6, 2.4, 0.3) });
    var target: world_renderer.ColorTarget = try .create(shared.device, 800, 480);
    defer target.deinit();
    const renderer = &yard.renderer;
    renderer.readback = true;
    // All of its pictures take 7 MB, and 5.7 of those are for what it shows.
    for ([_]u32{ 6, 1 }) |megabytes| {
        yard.streamIn(megabytes);
        var shot: Shot = .begin(renderer, .textures);
        defer shot.end();
        try yard.frame(&target);
        const seen = try shot.read(allocator, shared.instance, &yard.world, yard.camera.camera(), &target, 0, yard.settings);
        var buffer: [256]u8 = undefined;
        var says: std.Io.Writer = .fixed(&buffer);
        try seen.writeSays(&says);
        errdefer std.debug.print("{d} MB: {s} {any}\n", .{ megabytes, says.buffered(), renderer.frameStats().textures });
        try expectEqual(megabytes == 1, seen.no_room);
        try expectEqual(megabytes == 1, std.mem.startsWith(u8, says.buffered(), "The textures' budget has no room for all this picture shows: "));
    }
}

/// Pixels of `taken` in the boxes' colour.
fn boxPixels(taken: Taken) usize {
    var count: usize = 0;
    for (0..size) |down| {
        for (0..size) |across| count += @intFromBool(std.mem.eql(u8, &taken.colour(across, down), &views.hidden_box_color));
    }
    return count;
}

test "frame views: hidden draws the box of what stands behind an Occluder, where it stands" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var world: World = .init(allocator);
    defer world.deinit();
    const wall = try addMesh(&world, "cube", .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(6, 6, 0.2) });
    // One behind its left half, and one that can be seen.
    _ = try addMesh(&world, "sphere", Transform.ident.translate(math.vec3(-1.5, 0, -2)));
    _ = try addMesh(&world, "sphere", Transform.ident.translate(math.vec3(3, 0, 3)));

    const open = try rig.take(&world, camera, .hidden);
    defer open.deinit();
    try expect(!open.seen.can_hide);
    try expectEqual(@as(u32, 0), open.seen.hidden);
    try expectEqual(@as(usize, 0), boxPixels(open));

    try world.setComponent(wall, components.Occluder, .{});
    const taken = try rig.take(&world, camera, .hidden);
    defer taken.deinit();
    try expect(taken.seen.can_hide);
    try expectEqual(@as(u32, 1), taken.seen.hidden);
    try expect(boxPixels(taken) > 12);
    // The box is a metre across, 12 m away: about six pixels, left of the middle.
    for (0..size) |down| {
        for (0..size) |across| {
            if (!std.mem.eql(u8, &taken.colour(across, down), &views.hidden_box_color)) continue;
            errdefer std.debug.print("a box's pixel at {d}, {d}\n", .{ across, down });
            try expect(across >= 17 and across <= 28 and down >= 27 and down <= 36);
        }
    }
    // Nothing of it is kept for the next picture.
    world.removeComponent(wall, components.Occluder);
    const after = try rig.take(&world, camera, .hidden);
    defer after.deinit();
    try expectEqual(@as(usize, 0), boxPixels(after));
}

test "frame views: with none asked for, the picture is the one it was and nothing is kept" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var world: World = .init(allocator);
    defer world.deinit();
    _ = try addSun(&world);
    _ = try addWall(&world, -5, .{});
    _ = try addMesh(&world, "sphere", .ident);
    const before = try rig.picture(&world, camera);
    defer allocator.free(before);
    try expect(rig.renderer.views.made == null);
    for (View.all) |view| {
        const taken = try rig.take(&world, camera, view);
        defer taken.deinit();
        try expect(!std.mem.eql(u8, before, taken.pixels));
        try expectEqual(View.none, rig.renderer.views.shown);
        const after = try rig.picture(&world, camera);
        defer allocator.free(after);
        try std.testing.expectEqualSlices(u8, before, after);
        try expect(rig.renderer.views.made == null);
    }
}

/// Six puffs on one another, `away` metres behind the middle of the stage and a
/// metre above its floor.
fn pile(comptime away: []const u8) []const u8 {
    return
    \\{"length": 4, "emitters": [{"name": "puffs", "rate": 0, "burst": 6, "life": 4, "size": 4, "shape": {"kind": "point"}, "speed": 0,
    \\  "color": "#40352c", "sprite": "soft", "offset": [0, 1,
    ++ " -" ++ away ++ "]}]}";
}

/// What lies over the middle of a picture of what plays in `studio`.
fn layersOf(studio: *Studio) !f16 {
    const side = 480;
    allocator.free(try studio.picture(side, side));
    const numbers = try headless.readbackTexture(allocator, studio.device.instance, studio.device.device, studio.device.queue, studio.renderer.views.numbers().?, side, side, frame_views.numbers_pixel_bytes);
    defer allocator.free(numbers);
    return std.mem.bytesAsSlice([4]f16, numbers)[side / 2 * side + side / 2][0];
}

test "frame views: overdraw counts what effects draw, and at half the resolution for a quarter" {
    var studio: Studio = try .init(.day);
    defer studio.deinit();
    const own = &studio.renderer.effect_draw;
    studio.renderer.views.shown = .overdraw;
    const bare = try layersOf(&studio);
    try expect(bare >= 1);
    own.halving = .never;
    try studio.put("pile", pile("0"));
    _ = try studio.play(&.{ .name = "pile" });
    studio.run(10);
    try expectEqual(bare + 6, try layersOf(&studio));
    own.halving = .always;
    try expectEqual(bare + 1.5, try layersOf(&studio));
    try expect(own.halves);
    own.halving = .never;
    // A beam across them, and fire that is worked out in a box round them.
    try studio.put("ray",
        \\{"length": 4, "beams": [{"name": "ray", "toward": "place", "from": [-1.9, 1, 0], "to": [2.1, 1, 0], "color": "#40ff60", "width": 0.4}]}
    );
    _ = try studio.play(&.{ .name = "ray" });
    studio.run(10);
    try expectEqual(bare + 7, try layersOf(&studio));
    try studio.put("flames",
        \\{"length": 4, "fluids": [{"name": "flames", "size": [1.6, 2.4, 1.6], "cells": 24, "pours": [{"radius": 0.3, "fuel": 14}]}]}
    );
    _ = try studio.play(&.{ .name = "flames" });
    studio.run(10);
    try expectEqual(bare + 8, try layersOf(&studio));
    // Behind the wall nothing of it is shaded.
    try studio.put("hidden", pile("6"));
    _ = try studio.play(&.{ .name = "hidden" });
    studio.run(10);
    try expectEqual(bare + 8, try layersOf(&studio));
    // And no view keeps what counted them.
    // And of nothing that turns to the camera, large as it is: not of the ball
    // it stands for either, however near the wall that ball comes. (The wall's
    // back is four metres behind the stage's middle.)
    const hidden = [_][2][]const u8{
        .{ "glow", "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"offset\": [0, 1, -4.4], \"size\": 3, \"sprite\": \"glow\", \"blend\": \"additive\"}]" },
        .{ "puff", "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"offset\": [0, 1, -4.4], \"size\": 3, \"sprite\": \"soft\"}]" },
        .{ "beam", "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [-2, 1, -4.4], \"to\": [2, 1, -4.4], \"width\": 2}]" },
    };
    for ([_]@TypeOf(own.halving){ .never, .always }) |halving| {
        own.halving = halving;
        studio.system.clear();
        const without = try layersOf(&studio);
        for (hidden) |one| {
            errdefer std.debug.print("a {s}, {t} drawn in half as many pixels\n", .{ one[0], halving });
            var text: [512]u8 = undefined;
            try studio.put(one[0], try std.fmt.bufPrint(&text, "{{\"length\": 9, {s}}}", .{one[1]}));
            studio.system.clear();
            _ = try studio.play(&.{ .name = one[0] });
            studio.run(10);
            try expectEqual(without, try layersOf(&studio));
        }
    }
    studio.renderer.views.shown = .none;
    allocator.free(try studio.picture(size, size));
    try expect(studio.renderer.views.made == null);
}

/// Its maps in metres, and larger far off.
const laid: components.MaterialComponent = .{ .mapping = .world, .far_scale = 4 };

/// How many pixels of a view have another number in the two.
fn differing(one: []const u8, other: []const u8) usize {
    var count: usize = 0;
    for (std.mem.bytesAsSlice([4]u16, one), std.mem.bytesAsSlice([4]u16, other)) |left, right| count += @intFromBool(!std.mem.eql(u16, &left, &right));
    return count;
}

/// How many layers lie over all the pixels of the view `overdraw`.
fn layersIn(numbers: []const u8) usize {
    var layers: f32 = 0;
    for (std.mem.bytesAsSlice([4]f16, numbers)) |number| layers += number[0];
    return @round(layers);
}

/// How many pixels are drawn in one of two views and not in the other.
fn drawnInOne(one: []const u8, other: []const u8) usize {
    var count: usize = 0;
    for (std.mem.bytesAsSlice([4]f16, one), std.mem.bytesAsSlice([4]f16, other)) |left, right| count += @intFromBool((left[3] > 0) != (right[3] > 0));
    return count;
}

test "frame views: a view of a window stands still while its picture is rebuilt from frames that do not" {
    var world: World = .init(allocator);
    defer world.deinit();
    _ = try addSun(&world);
    _ = try addWall(&world, -5, .{});
    const glass = try addMesh(&world, "sphere", .{ .position = math.vec3(0.3, 0.2, 0), .scale = math.vec3(2, 2, 2) });
    try world.setComponent(glass, components.MaterialComponent, .{ .alpha = 0.6 });
    const eye = try world.createEntity();
    try world.setComponent(eye, components.CameraComponent, .{});
    try world.setComponent(eye, components.PostProcess, .{ .taa = true });
    var whole: Rig = try .init();
    defer whole.deinit();
    for ([_]View{ .overdraw, .lights }) |view| {
        const expected = try whole.take(&world, near_camera, view);
        defer expected.deinit();
        // The last one is TAA by itself, as it is without a block.
        for ([_]Settings{ .{ .resolution = .{ .scale = 0.5 } }, .{ .resolution = .{} }, .{ .resolution = .{ .scale = 0.5, .upscaler = .spatial } }, .{} }) |settings| {
            var rig: Rig = try .init();
            defer rig.deinit();
            rig.settings = settings;
            rig.renderer.readback = false;
            rig.renderer.views.shown = view;
            for (0..4) |frame| {
                try rig.renderer.renderWithSettings(&world, near_camera.camera(), &rig.target, clock + @as(f32, @floatFromInt(frame)) / 60, rig.settings);
                const numbers = try rig.readNumbers();
                defer allocator.free(numbers);
                errdefer std.debug.print("the {s} view, frame {d} with {any}\n", .{ @tagName(view), frame, settings.resolution });
                try expectEqual(@as(usize, 0), differing(expected.numbers, numbers));
            }
        }
    }
}

/// One thing before the camera, drawn in the way its name says.
const Kind = enum {
    mesh,
    mesh_laid,
    cutout,
    see_through,
    skinned,
    skinned_laid,
    sprite,
    particles,
    ribbon,
    gpu_particles,
    mesh_particles,
    crowd,
    crowd_followers,
    crowd_animated,
    crowd_mid,
    crowd_cards,

    /// Whether only `overdraw` has it.
    fn onlyCounted(self: Kind) bool {
        return switch (self) {
            .particles, .ribbon, .gpu_particles => true,
            else => false,
        };
    }

    fn isCrowd(self: Kind) bool {
        return switch (self) {
            .crowd, .crowd_followers, .crowd_animated, .crowd_mid, .crowd_cards => true,
            else => false,
        };
    }
};

/// What the kinds are made of, into the project folder `dir`.
fn writeKinds(dir: std.Io.Dir) !void {
    try dir.createDirPath(std.testing.io, "assets");
    const models = [_][2][]const u8{
        .{ "assets/fox.glb", @embedFile("../assets/fixtures/Fox.glb") },
        .{ "assets/swarmling.glb", @embedFile("../templates/swarmfall/assets/creatures/swarmling.glb") },
        .{ "assets/swarmling_lod.glb", @embedFile("../templates/swarmfall/assets/creatures/swarmling_lod.glb") },
    };
    for (models) |model| try dir.writeFile(std.testing.io, .{ .sub_path = model[0], .data = model[1] });
    // Every other column of it is not there.
    var bytes: [16 * 16 * 4]u8 = undefined;
    for (0..16 * 16) |index| bytes[index * 4 ..][0..4].* = .{ 200, 200, 200, if (index % 4 < 2) 255 else 0 };
    const encoded = try png.encodeRgba(allocator, 16, 16, &bytes);
    defer allocator.free(encoded);
    try dir.writeFile(std.testing.io, .{ .sub_path = "assets/holes.png", .data = encoded });
}

fn addKind(world: *World, crowds: *crowd.Crowds, kind: Kind, people: u32) !void {
    const middle: Transform = .ident;
    switch (kind) {
        .mesh => _ = try addMesh(world, "sphere", middle),
        .mesh_laid => try world.setComponent(try addMesh(world, "sphere", middle), components.MaterialComponent, laid),
        .cutout => {
            const leaf = try addMesh(world, "sphere", middle);
            var material: components.MaterialComponent = .{ .alpha_mode = .cutout };
            material.setBaseColorTexture("assets/holes.png");
            try world.setComponent(leaf, components.MaterialComponent, material);
        },
        .see_through => {
            const glass = try addMesh(world, "sphere", middle);
            try world.setComponent(glass, components.MaterialComponent, .{ .alpha = 0.6 });
        },
        .skinned, .skinned_laid => {
            const fox = try addMesh(world, "assets/fox.glb", .{ .position = math.vec3(0, -1, 0), .scale = math.vec3(0.03, 0.03, 0.03) });
            if (kind == .skinned_laid) try world.setComponent(fox, components.MaterialComponent, laid);
            var animator: components.Animator = .{ .playing = false, .time = 0.3 };
            animator.setClip("Walk");
            try world.setComponent(fox, components.Animator, animator);
        },
        .sprite => {
            const sprite = try world.createEntity();
            try world.setComponent(sprite, Transform, middle);
            try world.setComponent(sprite, components.Sprite, .{ .size = .{ 2, 2, 0, 0 } });
        },
        .particles, .ribbon, .gpu_particles, .mesh_particles => {
            const fountain = try world.createEntity();
            try world.setComponent(fountain, Transform, middle);
            var emitter: components.ParticleEmitter = .{ .burst = 40, .rate = 60, .seed = 4, .gravity = .{ 0, 0, 0, 0 }, .speed = 1, .lifetime = 5, .size_start = 0.5, .size_end = 0.5 };
            switch (kind) {
                .ribbon => emitter.render = .ribbon,
                .mesh_particles => {
                    emitter.render = .mesh;
                    emitter.setMesh("cube");
                },
                .gpu_particles => emitter.simulation = .gpu,
                else => {},
            }
            try world.setComponent(fountain, components.ParticleEmitter, emitter);
            for (0..20) |_| particles.tick(world, 1.0 / 60.0);
        },
        .crowd, .crowd_followers, .crowd_animated, .crowd_mid, .crowd_cards => {
            const swarm = try world.createEntity();
            try world.setComponent(swarm, Transform, .{ .position = math.vec3(0, -1, 0) });
            var settings: components.Crowd = .{ .capacity = 64, .spawn_at_start = people, .spawn_radius = if (people == 1) 0 else 2, .region_size = 20, .radius = 0.4, .unit_height = 2 };
            switch (kind) {
                .crowd_followers => settings.followers = 2,
                .crowd_cards => settings.impostor_distance = 1,
                .crowd_animated, .crowd_mid => {
                    settings.setModel("assets/swarmling.glb");
                    settings.setWalkClip("walk");
                    settings.setIdleClip("idle");
                    if (kind == .crowd_mid) {
                        settings.setLodModel("assets/swarmling_lod.glb");
                        settings.lod_distance = 1;
                    }
                },
                else => {},
            }
            try world.setComponent(swarm, components.Crowd, settings);
            try crowds.sync(world);
        },
    }
}

test "frame views: every kind of draw there is stands in every view, on the pixels the game draws it on" {
    var rig: Rig = try .init();
    defer rig.deinit();
    try writeKinds(rig.tmp.dir);
    var nothing: World = .init(allocator);
    defer nothing.deinit();
    _ = try addSun(&nothing);
    const bare = try rig.picture(&nothing, near_camera);
    defer allocator.free(bare);

    for (std.enums.values(Kind)) |kind| {
        errdefer std.debug.print("a {s}\n", .{@tagName(kind)});
        var world: World = .init(allocator);
        defer world.deinit();
        var crowds: crowd.Crowds = .init(allocator, std.testing.io);
        defer crowds.deinit();
        crowds.threads = 1;
        _ = try addSun(&world);
        try addKind(&world, &crowds, kind, 12);
        const picture = try rig.picture(&world, near_camera);
        defer allocator.free(picture);

        for (View.all) |view| {
            const taken = try rig.take(&world, near_camera, view);
            defer taken.deinit();
            const there = view == .overdraw or (!kind.onlyCounted() and (kind != .sprite or view == .textures));
            var drawn: usize = 0;
            var missing: usize = 0;
            var extra: usize = 0;
            for (0..size * size) |index| {
                const in_picture = !std.mem.eql(u8, bare[index * 4 ..][0..3], picture[index * 4 ..][0..3]);
                const in_view = std.mem.bytesAsSlice([4]f16, taken.numbers)[index][3] > 0;
                drawn += @intFromBool(in_view);
                missing += @intFromBool(in_picture and !in_view);
                extra += @intFromBool(in_view and !in_picture);
            }
            errdefer std.debug.print("the {s} view: {d} pixels, {d} missing, {d} that the game does not show\n", .{ @tagName(view), drawn, missing, extra });
            // It is as large as the window, with a scene that is drawn at half
            // the size (docs/RENDERING.md → "Render scale") too.
            rig.settings = .{ .resolution = .{ .scale = 0.5 } };
            defer rig.settings = .{};
            const smaller = try rig.take(&world, near_camera, view);
            defer smaller.deinit();
            // The card puts a crowd's people in order, not the same twice, and
            // how often one is drawn over another goes by that (`crowd_cull.wgsl`).
            const in_any_order = view == .overdraw and kind.isCrowd();
            const apart = if (in_any_order) drawnInOne(taken.numbers, smaller.numbers) else differing(taken.numbers, smaller.numbers);
            errdefer std.debug.print("{d} pixels have another number where the scene is drawn at half the size\n", .{apart});
            try expectEqual(@as(usize, 0), apart);
            // By that order a third of the pixels have another number, at one
            // size too, but all the layers together are no more than a sixth
            // apart. "one person of a crowd" has no order to go by.
            const layers = [2]usize{ layersIn(taken.numbers), layersIn(smaller.numbers) };
            errdefer std.debug.print("{d} layers, and {d} at half the size\n", .{ layers[0], layers[1] });
            if (in_any_order) try expect(2 * @max(layers[0], layers[1]) <= 3 * @min(layers[0], layers[1]));
            if (!there) {
                try expectEqual(@as(usize, 0), drawn);
                continue;
            }
            try expect(drawn > 20);
            try expect(missing <= drawn / 50);
            // A particle's rim is too faint to be seen, and is drawn all the
            // same; the holes of a cut-out and of a card are shaded, and are
            // not there.
            if (view == .overdraw and (kind.onlyCounted() or kind == .cutout or kind == .crowd_cards)) continue;
            try expect(extra <= drawn / 50);
        }
    }
}

/// One picture of each view on `renderer`'s own device, with one of everything
/// there is to draw before the camera, so that every pipeline of the views is
/// built and runs. `d3d12_fxc_pipelines_tests.zig` draws them through a compiler
/// that refuses more than the others do. The renderer's project is a folder that
/// is gone afterwards.
pub fn drawThroughEveryPipeline(renderer: *world_renderer.WorldRenderer) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeKinds(tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    renderer.setAssetRoot(root);
    const was_readback = renderer.readback;
    renderer.readback = true;
    defer renderer.readback = was_readback;
    var target: world_renderer.ColorTarget = try .create(renderer.device, size, size);
    defer target.deinit();

    var world: World = .init(allocator);
    defer world.deinit();
    var crowds: crowd.Crowds = .init(allocator, std.testing.io);
    defer crowds.deinit();
    crowds.threads = 1;
    _ = try addSun(&world);
    for (std.enums.values(Kind)) |kind| try addKind(&world, &crowds, kind, 12);
    // Maps in metres alone, and larger far off alone.
    for ([_]components.MaterialComponent{ .{ .mapping = .world }, .{ .far_scale = 4 } }) |material| {
        try world.setComponent(try addMesh(&world, "cube", .ident), components.MaterialComponent, material);
    }
    // Something a wall hides, for the box that is drawn in its place.
    const wall = try addMesh(&world, "cube", .{ .position = math.vec3(0, 0, -6), .scale = math.vec3(6, 6, 0.2) });
    try world.setComponent(wall, components.Occluder, .{});
    _ = try addMesh(&world, "sphere", Transform.ident.translate(math.vec3(-1.5, 0, -8)));

    var stages: std.EnumSet(frame_views.Stage) = .empty;
    var fragments: std.EnumSet(frame_views.Fragment) = .empty;
    for (View.all) |view| {
        errdefer std.debug.print("the {s} view\n", .{@tagName(view)});
        var shot: Shot = .begin(renderer, view);
        defer shot.end();
        try renderer.render(&world, near_camera.camera(), &target, clock);
        const made = &renderer.views.made.?;
        try expect(made.picture != null);
        try expect(view != .hidden or made.boxes != null);
        var keys = made.pipelines.keyIterator();
        while (keys.next()) |key| {
            stages.insert(key.stage);
            fragments.insert(key.fragment);
        }
    }
    for (std.enums.values(frame_views.Stage)) |stage| {
        errdefer std.debug.print("no view drew the {s} stage\n", .{@tagName(stage)});
        try expect(stages.contains(stage));
    }
    for (std.enums.values(frame_views.Fragment)) |fragment| {
        errdefer std.debug.print("no view asked for {s}\n", .{@tagName(fragment)});
        try expect(fragments.contains(fragment));
    }
}

test "frame views: a picture of each builds and runs every pipeline of theirs" {
    const device = try headless.sharedDevice();
    var renderer: world_renderer.WorldRenderer = .init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setInstance(device.instance);
    try drawThroughEveryPipeline(&renderer);
}

test "frame views: one person of a crowd has as many layers in a scene drawn at half the size" {
    var rig: Rig = try .init();
    defer rig.deinit();
    try rig.write("swarmling.glb", @embedFile("../templates/swarmfall/assets/creatures/swarmling.glb"));
    try rig.write("swarmling_lod.glb", @embedFile("../templates/swarmfall/assets/creatures/swarmling_lod.glb"));
    for ([_]Kind{ .crowd, .crowd_animated, .crowd_mid, .crowd_cards }) |kind| {
        errdefer std.debug.print("a {s}\n", .{@tagName(kind)});
        var world: World = .init(allocator);
        defer world.deinit();
        var crowds: crowd.Crowds = .init(allocator, std.testing.io);
        defer crowds.deinit();
        crowds.threads = 1;
        _ = try addSun(&world);
        try addKind(&world, &crowds, kind, 1);
        const picture = try rig.picture(&world, near_camera);
        defer allocator.free(picture);
        const whole = try rig.take(&world, near_camera, .overdraw);
        defer whole.deinit();
        rig.settings = .{ .resolution = .{ .scale = 0.5 } };
        defer rig.settings = .{};
        const half = try rig.take(&world, near_camera, .overdraw);
        defer half.deinit();
        var drawn: usize = 0;
        for (std.mem.bytesAsSlice([4]f16, whole.numbers)) |number| drawn += @intFromBool(number[3] > 0);
        const layers = layersIn(whole.numbers);
        errdefer std.debug.print("{d} pixels, {d} layers, and {d} at half the size\n", .{ drawn, layers, layersIn(half.numbers) });
        try expect(drawn > 20);
        try expectEqual(@as(usize, 0), differing(whole.numbers, half.numbers));
        // A box and a card are one layer everywhere.
        if (kind == .crowd or kind == .crowd_cards) try expectEqual(drawn, layers);
    }
}

test "frame views: thick air and the full sky lie over the game, not over a view of it" {
    var rig: Rig = try .init();
    defer rig.deinit();
    var world: World = .init(allocator);
    defer world.deinit();
    _ = try addSun(&world);
    _ = try addWall(&world, -5, .{});
    _ = try addMesh(&world, "sphere", .ident);
    _ = try addLight(&world, math.vec3(2, 2, 3), .{ .kind = .point, .intensity = 9, .range = 9 });
    const weather = try world.createEntity();
    try world.setComponent(weather, components.Environment, .{ .sky = .atmosphere });
    const clear = try rig.picture(&world, camera);
    defer allocator.free(clear);
    for (View.all) |view| {
        errdefer std.debug.print("the view {t}\n", .{view});
        const environment = world.getComponentMut(weather, components.Environment).?;
        environment.air = false;
        environment.atmosphere_model = .simple;
        const without = try rig.take(&world, camera, view);
        defer without.deinit();
        const again = world.getComponentMut(weather, components.Environment).?;
        again.air = true;
        again.air_density = 0.5;
        again.atmosphere_model = .full;
        const with = try rig.take(&world, camera, view);
        defer with.deinit();
        try std.testing.expectEqualSlices(u8, without.numbers, with.numbers);
        try std.testing.expectEqualSlices(u8, without.pixels, with.pixels);
        try expectEqual(without.seen, with.seen);
    }
    // And the game's own picture has it.
    const foggy = try rig.picture(&world, camera);
    defer allocator.free(foggy);
    try expect(!std.mem.eql(u8, clear, foggy));
}
