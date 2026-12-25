//! **The occluder fade on a real device** (docs/RENDERING.md → "Fading what
//! is in the way"): a wall between the game camera and its `FollowCamera`'s
//! target is drawn through a screen door and the target shows through it;
//! with the fade off, or from any other camera, the frame is
//! the frame with no fade at all; the target never fades; a faded `Occluder`
//! hides nothing; a readback shows every fade settled while a live frame
//! eases toward it.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const fixtures = @import("../assets/fixtures.zig");
const reference_picture = @import("reference_picture.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const width: u32 = 160;
const height: u32 = 120;

/// Where the game camera stands: 3 m up, 6 m back from the player.
const eye = math.vec3(0, 3, 6);

/// A red cube on a white floor, a blue wall halfway to a camera that follows
/// it — the wall hides the cube completely.
const Rig = struct {
    world: World,
    camera: Entity,
    player: Entity,
    wall: Entity,

    fn deinit(self: *Rig) void {
        self.world.deinit();
    }

    fn follow(self: *Rig) *components.FollowCamera {
        return self.world.getComponentMut(self.camera, components.FollowCamera).?;
    }
};

fn addMesh(world: *World, name: []const u8, mesh: []const u8, material: []const u8, transform: Transform) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, transform);
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    renderer.setMaterial(material);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

fn build() !Rig {
    var world = World.init(allocator);
    errdefer world.deinit();
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
    _ = try addMesh(&world, "Floor", "plane", "white", Transform.ident);
    const player = try addMesh(&world, "Player", "cube", "red", Transform.ident.translate(math.vec3(0, 0.5, 0)));
    const wall = try addMesh(&world, "Wall", "cube", "blue", .{ .position = math.vec3(0, 1.75, 3), .scale = math.vec3(3, 2.5, 0.3) });
    const camera = try world.createNamedEntity("Camera");
    // Turned down toward the player, the way `FollowCamera` faces it.
    const pitch = std.math.atan2(@as(f32, 0.5 - 3), @as(f32, 6));
    try world.setComponent(camera, Transform, .{ .position = eye, .rotation = math.quatFromAxisAngle(math.vec3_right, pitch) });
    try world.setComponent(camera, components.CameraComponent, .{ .fov = 55 });
    try world.setComponent(camera, components.FollowCamera, .{ .target = player });
    return .{ .world = world, .camera = camera, .player = player, .wall = wall };
}

/// The game camera's frame, read back (a readback: every fade settled).
fn gameFrame(renderer: *world_renderer.WorldRenderer, world: *const World) ![]u8 {
    const device = try headless.sharedDevice();
    const game = world_renderer.gameCamera(world);
    return headless.renderToPixels(allocator, renderer, device.instance, world, game.camera(), width, height, 0, null);
}

const Counts = struct { red: u32 = 0, blue: u32 = 0, green: u32 = 0 };

/// Pixels that read clearly red (the player), blue (the wall) or green.
fn count(pixels: []const u8) Counts {
    var out: Counts = .{};
    var index: usize = 0;
    while (index + 3 < pixels.len) : (index += 4) {
        const red: u32 = pixels[index];
        const green: u32 = pixels[index + 1];
        const blue: u32 = pixels[index + 2];
        if (red > 90 and red > 2 * green and red > 2 * blue) out.red += 1;
        if (blue > 90 and blue > 2 * red and blue > green + 20) out.blue += 1;
        if (green > 90 and green > 2 * red and green > 2 * blue) out.green += 1;
    }
    return out;
}

test "a wall between the game camera and its target is drawn faded: the target shows through it" {
    const device = try headless.sharedDevice();
    var rig = try build();
    defer rig.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();

    // The reference: no wall at all — how much of the player the camera sees.
    rig.world.getComponentMut(rig.wall, components.MeshRenderer).?.visible = false;
    const open = try gameFrame(&renderer, &rig.world);
    defer allocator.free(open);
    const seen = count(open).red;
    try expect(seen > 100);

    // The wall, not faded: it hides the player completely.
    rig.world.getComponentMut(rig.wall, components.MeshRenderer).?.visible = true;
    rig.follow().fade_occluders = false;
    const hidden = try gameFrame(&renderer, &rig.world);
    defer allocator.free(hidden);
    try expectEqual(@as(u32, 0), count(hidden).red);
    try expectEqual(@as(u32, 0), renderer.frameStats().faded);

    // Faded (the default): three pixels in four of the wall are dropped, so
    // most of the player shows through, and a ghost of the wall stays.
    rig.follow().fade_occluders = true;
    const faded = try gameFrame(&renderer, &rig.world);
    defer allocator.free(faded);
    const through = count(faded);
    try expect(through.red * 2 > seen);
    try expect(through.red <= seen);
    try expect(through.blue * 8 > count(hidden).blue);
    try expect(through.blue * 2 < count(hidden).blue);
    try expectEqual(@as(u32, 1), renderer.frameStats().faded);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), renderer.fadeShareOf(rig.wall), 1e-6);

    // Opacity 0 removes the wall from the picture altogether.
    rig.follow().fade_opacity = 0;
    const gone = try gameFrame(&renderer, &rig.world);
    defer allocator.free(gone);
    try expectEqual(seen, count(gone).red);
}

test "with the fade off, or nothing in the way, the frame is the frame with no FollowCamera at all" {
    const device = try headless.sharedDevice();
    var rig = try build();
    defer rig.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();

    rig.follow().fade_occluders = false;
    const off = try gameFrame(&renderer, &rig.world);
    defer allocator.free(off);
    // Moved aside, the wall is in nobody's way: the fade runs and fades nothing.
    rig.world.getComponentMut(rig.wall, Transform).?.position = math.vec3(4, 1.75, 3);
    rig.follow().fade_occluders = true;
    const aside_on = try gameFrame(&renderer, &rig.world);
    defer allocator.free(aside_on);
    try expectEqual(@as(u32, 0), renderer.frameStats().faded);

    rig.world.removeComponent(rig.camera, components.FollowCamera);
    const aside_none = try gameFrame(&renderer, &rig.world);
    defer allocator.free(aside_none);
    try reference_picture.expectSame(aside_none, aside_on);
    rig.world.getComponentMut(rig.wall, Transform).?.position = math.vec3(0, 1.75, 3);
    const none = try gameFrame(&renderer, &rig.world);
    defer allocator.free(none);
    try reference_picture.expectSame(none, off);
}

test "only the game camera fades: the editor's fly camera draws the wall whole" {
    const device = try headless.sharedDevice();
    var rig = try build();
    defer rig.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    // A fly camera a little off the game camera, the wall still in its way.
    const fly = world_renderer.EntityCamera.lookingAt(math.vec3(0.3, 3.2, 6.5), math.vec3(0, 0.5, 0));
    const flown = try headless.renderToPixels(allocator, &renderer, device.instance, &rig.world, fly.camera(), width, height, 0, null);
    defer allocator.free(flown);
    try expectEqual(@as(u32, 0), renderer.frameStats().faded);
    try expectEqual(@as(u32, 0), count(flown).red);
    rig.follow().fade_occluders = false;
    const reference = try headless.renderToPixels(allocator, &renderer, device.instance, &rig.world, fly.camera(), width, height, 0, null);
    defer allocator.free(reference);
    try reference_picture.expectSame(reference, flown);
}

test "the target and everything it carries never fade, even inside the near distance" {
    const device = try headless.sharedDevice();
    var rig = try build();
    defer rig.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const hat = try addMesh(&rig.world, "Hat", "sphere", "green", Transform.ident.translate(math.vec3(0, 0.7, 0)).withScale(0.4));
    try rig.world.setParent(hat, rig.player);
    // Everything within 20 m of the lens counts as in the way.
    rig.follow().fade_near = 20;
    const frame = try gameFrame(&renderer, &rig.world);
    defer allocator.free(frame);
    try expectEqual(@as(f32, 0), renderer.fadeShareOf(rig.player));
    try expectEqual(@as(f32, 0), renderer.fadeShareOf(hat));
    try expect(renderer.fadeShareOf(rig.wall) > 0);
}

test "a faded Occluder hides nothing: the target behind it is still drawn" {
    const device = try headless.sharedDevice();
    var rig = try build();
    defer rig.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    try rig.world.setComponent(rig.wall, components.Occluder, .{});
    // Not faded, the marked wall takes the player out of the draw lists.
    rig.follow().fade_occluders = false;
    const hidden = try gameFrame(&renderer, &rig.world);
    defer allocator.free(hidden);
    try expect(renderer.frameStats().culled.occluded > 0);
    rig.follow().fade_occluders = true;
    const faded = try gameFrame(&renderer, &rig.world);
    defer allocator.free(faded);
    try expectEqual(@as(u32, 0), renderer.frameStats().culled.occluded);
    try expect(count(faded).red > 100);
}

test "an outline on a faded mesh drops the same pixels its mesh does" {
    const device = try headless.sharedDevice();
    var rig = try build();
    defer rig.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    try rig.world.setComponent(rig.wall, components.Outline, .{ .width = 32, .color = math.vec4(0, 1, 0, 1) });
    rig.follow().fade_occluders = false;
    const whole = try gameFrame(&renderer, &rig.world);
    defer allocator.free(whole);
    const inked = count(whole).green;
    try expect(inked > 50);
    rig.follow().fade_occluders = true;
    const faded = try gameFrame(&renderer, &rig.world);
    defer allocator.free(faded);
    try expect(count(faded).green * 2 < inked);
}

/// A temp project root holding the models a test writes into `assets/`.
const AssetDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !AssetDir {
        var dir: AssetDir = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer dir.tmp.cleanup();
        dir.len = try dir.tmp.dir.realPath(std.testing.io, &dir.buffer);
        try dir.tmp.dir.createDirPath(std.testing.io, "assets");
        return dir;
    }

    fn write(self: *AssetDir, sub_path: []const u8, parts: []const fixtures.BoxPart) !void {
        const bytes = try fixtures.boxesGlb(allocator, parts, .{ 0.2, 0.6, 0.25 });
        defer allocator.free(bytes);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = bytes });
    }

    fn root(self: *const AssetDir) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *AssetDir) void {
        self.tmp.cleanup();
    }
};

test "a model whose box holds the target fades only when its own triangles cross the line" {
    const device = try headless.sharedDevice();
    var rig = try build();
    defer rig.deinit();
    rig.world.getComponentMut(rig.wall, components.MeshRenderer).?.visible = false;
    var dir = try AssetDir.init();
    defer dir.deinit();
    // A tree over the player: its trunk beside it, its canopy above. The
    // model's box holds the player, but nothing of it is between the player
    // and the camera.
    const trunk = fixtures.BoxPart{ .center = .{ 1.2, 0.5, 0 }, .half = .{ 0.1, 0.5, 0.1 } };
    try dir.write("assets/over.glb", &.{ trunk, .{ .center = .{ 0, 2.0, 0 }, .half = .{ 1.5, 0.3, 1.5 } } });
    // The same tree with its canopy reaching toward the camera, across the line.
    try dir.write("assets/across.glb", &.{ trunk, .{ .center = .{ 0, 1.6, 2.5 }, .half = .{ 1.5, 0.3, 1.5 } } });
    const tree = try addMesh(&rig.world, "Tree", "assets/over.glb", "", Transform.ident);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(dir.root());

    const clear = try gameFrame(&renderer, &rig.world);
    defer allocator.free(clear);
    try expectEqual(@as(f32, 0), renderer.fadeShareOf(tree));
    try expect(count(clear).red > 100);

    rig.world.getComponentMut(tree, components.MeshRenderer).?.setMesh("assets/across.glb");
    const across = try gameFrame(&renderer, &rig.world);
    defer allocator.free(across);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), renderer.fadeShareOf(tree), 1e-6);
}

test "a live frame eases the fade by the scene clock; a readback shows it settled and leaves the easing alone" {
    const device = try headless.sharedDevice();
    var rig = try build();
    defer rig.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    const game = world_renderer.gameCamera(&rig.world);

    // The first live frame starts settled: fully faded.
    try renderer.render(&rig.world, game.camera(), &target, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), renderer.fadeShareOf(rig.wall), 1e-6);
    // The wall moves out of the way: a tenth of a second later it is partway back.
    rig.world.getComponentMut(rig.wall, Transform).?.position = math.vec3(4, 1.75, 3);
    try renderer.render(&rig.world, game.camera(), &target, 1.1);
    const partway = renderer.fadeShareOf(rig.wall);
    try expect(partway > 0 and partway < 0.75);
    // A screenshot now shows where it is going (not faded), and changes nothing.
    const shot = try gameFrame(&renderer, &rig.world);
    defer allocator.free(shot);
    try expectEqual(@as(f32, 0), renderer.fadeShareOf(rig.wall));
    // The next live frame carries on from `partway`, not from the screenshot.
    try renderer.render(&rig.world, game.camera(), &target, 1.15);
    const later = renderer.fadeShareOf(rig.wall);
    try expect(later > 0 and later < partway);
    // Paused: the clock stands still and so does the fade.
    try renderer.render(&rig.world, game.camera(), &target, 1.15);
    try expectEqual(later, renderer.fadeShareOf(rig.wall));
}

test "a mesh that starts to fade is drawn by a pipeline that can drop pixels in that same frame, and nothing is compiled for it" {
    // A shader with a `discard` in it costs every pixel of what it draws, so
    // only a draw that fades or cuts out goes through one
    // (`LitVariant.holes`). The wall slides in front of the player mid-game.
    const device = try headless.sharedDevice();
    var rig = try build();
    defer rig.deinit();
    const game = world_renderer.gameCamera(&rig.world);
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    // What a game window draws with, and a renderer that was never warmed up:
    // every one of its pipelines can drop pixels, so it is what each frame of
    // the other must look like.
    var warmed = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer warmed.deinit();
    // With all of them made at the start, whatever card this is.
    warmed.pipeline.sparing = false;
    warmed.warmUp();
    var full = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer full.deinit();
    const built = warmed.pipeline.lit.built;

    const in_front = rig.world.getComponent(rig.wall, Transform).?.position;
    var last_share: f32 = 0;
    var partly: u32 = 0;
    for ([_]f32{ 4, 0, 0, 0, 4, 4, 4, 4, 4, 4 }, 0..) |aside, frame| {
        rig.world.getComponentMut(rig.wall, Transform).?.position = in_front + math.vec3(aside, 0, 0);
        const time = 1.0 + 0.05 * @as(f32, @floatFromInt(frame));
        try warmed.render(&rig.world, game.camera(), &target, time);
        const share = warmed.fadeShareOf(rig.wall);
        var with_holes: u32 = 0;
        for (warmed.draws.items) |draw| {
            if (warmed.pipeline.litVariant(draw, false).holes) with_holes += 1;
        }
        // The very frame it starts in, and no longer than it lasts.
        try expectEqual(share > 0, with_holes > 0);
        if (share > 0 and share < 0.75) partly += 1;
        if (frame == 0) try expectEqual(@as(f32, 0), share);
        if (frame == 1) try expect(share > 0);
        last_share = share;
        const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        defer allocator.free(pixels);
        try full.render(&rig.world, game.camera(), &target, time);
        try expectEqual(share, full.fadeShareOf(rig.wall));
        const expected = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        defer allocator.free(expected);
        // Two compiles of one arithmetic may round a step of 255 apart.
        for (expected, pixels) |left, right| try expect(@max(left, right) - @min(left, right) <= 1);
    }
    try expect(partly >= 2);
    try expectEqual(@as(f32, 0), last_share);
    try expectEqual(built, warmed.pipeline.lit.built);

    // An alpha test needs the pipeline too, and only the mesh that has one.
    try rig.world.setComponent(rig.wall, components.MaterialComponent, .{ .alpha_mode = .cutout, .alpha_cutoff = 0.5 });
    try warmed.render(&rig.world, game.camera(), &target, 2);
    var cut: u32 = 0;
    var whole: u32 = 0;
    for (warmed.draws.items) |draw| {
        if (warmed.pipeline.litVariant(draw, false).holes) cut += draw.instance_count else whole += draw.instance_count;
    }
    try expectEqual(@as(u32, 1), cut);
    try expectEqual(@as(u32, 2), whole);
}

test "a varnished mesh that starts to fade is cut away too, by a pipeline its first frame built" {
    // A surface with layers has pipelines of its own (`layered_pipeline.zig`),
    // the same two of each: one with no `discard` in it, and its twin.
    const device = try headless.sharedDevice();
    var rig = try build();
    defer rig.deinit();
    try rig.world.setComponent(rig.wall, components.MaterialComponent, .{ .clearcoat = 1, .clearcoat_roughness = 0.2 });
    const game = world_renderer.gameCamera(&rig.world);
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    var warmed = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer warmed.deinit();
    // With all of them made at the start, whatever card this is.
    warmed.pipeline.sparing = false;
    warmed.warmUp();
    var full = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer full.deinit();

    const in_front = rig.world.getComponent(rig.wall, Transform).?.position;
    var built: u32 = 0;
    for ([_]f32{ 4, 0, 0, 0 }, 0..) |aside, frame| {
        rig.world.getComponentMut(rig.wall, Transform).?.position = in_front + math.vec3(aside, 0, 0);
        const time = 1.0 + 0.05 * @as(f32, @floatFromInt(frame));
        try warmed.render(&rig.world, game.camera(), &target, time);
        try expectEqual(frame > 0, warmed.fadeShareOf(rig.wall) > 0);
        if (frame == 0) built = warmed.pipeline.layered.built;
        try expect(built > 0);
        try expectEqual(built, warmed.pipeline.layered.built);
        for (warmed.draws.items) |draw| {
            if (!draw.layers.eql(.empty)) try expectEqual(frame > 0, warmed.pipeline.litVariant(draw, false).holes);
        }
        const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        defer allocator.free(pixels);
        try full.render(&rig.world, game.camera(), &target, time);
        const expected = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        defer allocator.free(expected);
        for (expected, pixels) |left, right| try expect(@max(left, right) - @min(left, right) <= 1);
    }
}
