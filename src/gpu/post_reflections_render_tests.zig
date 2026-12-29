//! Screen-space reflections on a device (docs/RENDERING.md → "Screen-space
//! reflections"): a box over a glossy floor under a blue-grey sky, rendered
//! with and without `PostProcess.ssr`. Every probe is a world point projected
//! through the renderer's own view-projection; a mirrored point is projected
//! through the floor (its height negated), which is where its image stands.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const support = @import("render_test_support.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const post_reflections = @import("post_reflections.zig");
const fox_bytes = @embedFile("../assets/fixtures/Fox.glb");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const reference_picture = @import("reference_picture.zig");
const rendering_settings = @import("../project/rendering_settings.zig");

const Settings = rendering_settings.Settings;
const Vec = math.Vec;
const allocator = std.testing.allocator;

const width: u32 = 320;
const height: u32 = 240;

/// A camera 1.4 m up, looking slightly down at the box over the floor.
const front = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.4, 3.4), math.vec3(0, 0.3, 0));

const red = "#e01010";

fn mesh(world: *World, name: []const u8, shape: []const u8, colour: []const u8, position: Vec, scale: Vec, material: components.MaterialComponent) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, .{ .position = position, .scale = scale });
    var renderer = components.MeshRenderer{ .cast_shadows = false, .receive_shadows = false };
    renderer.setMesh(shape);
    renderer.setMaterial(colour);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    try world.setComponent(entity, components.MaterialComponent, material);
    return entity;
}

/// A mirror-like steel floor, the sky a person gets from `Environment{}`, a
/// sun, and the active camera carrying `post`. `roughness` is the floor's.
fn floorWorld(post: components.PostProcess, roughness: f32) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    _ = try mesh(&world, "Floor", "plane", "#c0c0c0", math.vec3(0, 0, 0), math.vec3(1, 1, 1), .{ .metallic = 1, .roughness = roughness });
    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, components.Environment, .{});
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-70)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 1.0, .cast_shadows = false });
    const eye = try world.createNamedEntity("Camera");
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try world.setComponent(eye, components.PostProcess, post);
    return world;
}

/// The box: 1 m, unlit red, its underside 20 cm over the floor.
fn addBox(world: *World, position: Vec) !void {
    _ = try mesh(world, "Box", "cube", red, position, math.vec3(1, 1, 1), .{ .unlit = true });
}

const box_at = math.vec3(0, 0.7, 0);

fn render(world: *const World, view: world_renderer.EntityCamera) ![]u8 {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    return headless.renderToPixels(allocator, &renderer, device.instance, world, view.camera(), width, height, 0, null);
}

/// The picture's column and row `point` projects to, unclamped.
fn project(view: world_renderer.EntityCamera, point: Vec) [2]f32 {
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), zm.mul(view.viewMatrix(), view.projectionMatrix(aspect)));
    return .{
        (clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(width)),
        (0.5 - clip[1] / clip[3] * 0.5) * @as(f32, @floatFromInt(height)),
    };
}

/// Mean colour of the 5×5 pixels around where `point` projects.
fn colorAt(pixels: []const u8, view: world_renderer.EntityCamera, point: Vec) [3]f64 {
    const at = project(view, point);
    std.debug.assert(at[0] >= 3 and at[0] < @as(f32, @floatFromInt(width)) - 3 and at[1] >= 3 and at[1] < @as(f32, @floatFromInt(height)) - 3);
    const column: u32 = @intFromFloat(at[0]);
    const row: u32 = @intFromFloat(at[1]);
    return support.meanColor(pixels, width, column - 2, column + 3, row - 2, row + 3);
}

/// For the printed lines.
fn rounded(color: [3]f64) [3]i32 {
    return .{ @intFromFloat(@round(color[0])), @intFromFloat(@round(color[1])), @intFromFloat(@round(color[2])) };
}

/// How much redder than blue a colour is.
fn redness(color: [3]f64) f64 {
    return color[0] - color[2];
}

/// Where a point over the floor shows in it.
fn mirrored(point: Vec) Vec {
    return math.vec3(point[0], -point[1], point[2]);
}

test "a red box over a glossy floor reads red in the floor" {
    var plain = try floorWorld(.{}, 0.05);
    defer plain.deinit();
    try addBox(&plain, box_at);
    const before = try render(&plain, front);
    defer allocator.free(before);
    var reflecting = try floorWorld(.{ .ssr = 1 }, 0.05);
    defer reflecting.deinit();
    try addBox(&reflecting, box_at);
    const after = try render(&reflecting, front);
    defer allocator.free(after);

    // The middle of the box's face toward the camera, mirrored; open floor
    // far to its side, whose ray meets nothing; the box itself.
    const image = mirrored(math.vec3(0, 0.7, 0.5));
    const open = math.vec3(1.5, 0, 0.6);
    const face = math.vec3(0, 0.7, 0.5);
    const image_before = colorAt(before, front, image);
    const image_after = colorAt(after, front, image);
    const open_before = colorAt(before, front, open);
    const open_after = colorAt(after, front, open);
    std.debug.print("ssr: the box's image in the floor {any} -> {any}, open floor {any} -> {any}, the box {any} -> {any}\n", .{ rounded(image_before), rounded(image_after), rounded(open_before), rounded(open_after), rounded(colorAt(before, front, face)), rounded(colorAt(after, front, face)) });
    try std.testing.expect(redness(image_before) < 0);
    try std.testing.expect(redness(image_after) > 80);
    for (open_before, open_after) |was, now| try std.testing.expectApproxEqAbs(was, now, 1.0);
    for (colorAt(before, front, face), colorAt(after, front, face)) |was, now| try std.testing.expectApproxEqAbs(was, now, 0.0);
}

test "custom_mirror: a red box reflects until the pixel opts out or the shader loses mirror" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "assets/shaders");
    const path = "assets/shaders/floor.wgsl";
    const plain =
        \\const sky = vec3f(0.03, 0.08, 0.25);
        \\fn surface(s: Surface) -> vec4f { return vec4f(sky, 1); }
        \\
    ;
    const shiny = plain ++
        \\fn mirror(s: Surface) -> Mirror {
        \\    return Mirror(s.normal, 0.08, vec3f(0.9) * max(s.normal.y, 0.0), sky);
        \\}
    ;
    const dry = plain ++
        \\fn mirror(s: Surface) -> Mirror { return Mirror(s.normal, 0.0, vec3f(1), sky); }
    ;
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root[0..try tmp.dir.realPath(std.testing.io, &root)]);
    // The material's own roughness would exclude the floor. Only mirror decides.
    var world = try floorWorld(.{ .ssr = 1 }, 0.95);
    defer world.deinit();
    const floor = world.entitiesWith(components.MaterialComponent)[0];
    const material = world.getComponentMut(floor, components.MaterialComponent).?;
    material.setShader(path);
    material.double_sided = true;
    try addBox(&world, box_at);
    const image = mirrored(math.vec3(0, 0.7, 0.5));
    const open = math.vec3(1.5, 0, 0.6);
    var base: [3]f64 = undefined;
    var side: [3]f64 = undefined;
    // Only what looks up is wet. From its back the floor is seen as from its front.
    const Case = enum { original, wet, wet_back, removed, dry_pixel, too_rough };
    for ([_]Case{ .original, .wet, .wet_back, .removed, .dry_pixel, .too_rough }) |case| {
        const source: []const u8 = switch (case) {
            .original, .removed => plain,
            .wet, .wet_back, .too_rough => shiny,
            .dry_pixel => dry,
        };
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = source });
        renderer.invalidateAsset(path);
        world.getComponentMut(floor, Transform).?.rotation = if (case == .wet_back) math.quatFromAxisAngle(math.vec3_right, std.math.pi) else Transform.ident.rotation;
        if (case == .too_rough) try setPost(&world, .{ .ssr = 1, .ssr_max_roughness = 0.05 });
        const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, front.camera(), width, height, 0, null);
        defer allocator.free(pixels);
        try std.testing.expectEqual(0, renderer.custom_failures);
        const center = colorAt(pixels, front, image);
        const clear = colorAt(pixels, front, open);
        std.debug.print("custom mirror {t}: box image {any}, open floor {any}\n", .{ case, rounded(center), rounded(clear) });
        if (case == .original) {
            try std.testing.expect(renderer.reflections == null);
            try std.testing.expect(redness(center) < 0);
            base = center;
            side = clear;
        } else if (case == .wet or case == .wet_back) {
            try std.testing.expect(redness(center) > 80);
        } else {
            try std.testing.expect(apart(base, center) <= 1);
        }
        try std.testing.expect(apart(side, clear) <= 1);
    }

    // The same shader over both kinds of flat terrain.
    try setPost(&world, .{ .ssr = 1 });
    world.removeComponent(floor, components.MeshRenderer);
    const height_map = @import("../terrain/height_map.zig");
    const samples = try allocator.alloc(u16, 33 * 33);
    @memset(samples, 0);
    var map = try height_map.HeightMap.init(allocator, 33, samples);
    defer map.deinit();
    for ([_]bool{ false, true }) |mapped| {
        var terrain = components.Terrain{ .size = 16, .height = 0, .cast_shadows = false };
        if (mapped) {
            terrain.height = 1;
            terrain.setHeightmap("flat.r16");
            try world.setComponent(floor, height_map.Handle, .{ .map = &map, .id = 1 });
        }
        try world.setComponent(floor, components.Terrain, terrain);
        const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, front.camera(), width, height, 0, null);
        defer allocator.free(pixels);
        try std.testing.expect(redness(colorAt(pixels, front, image)) > 80);
        try std.testing.expect(apart(side, colorAt(pixels, front, open)) <= 1);
    }
}

/// The active camera's `PostProcess`, for a world already built.
fn setPost(world: *World, post: components.PostProcess) !void {
    const eye = components.camera_mod.activeEntity(world) orelse return error.NoCamera;
    try world.setComponent(eye, components.PostProcess, post);
}

/// The largest difference between two colours' channels.
fn apart(left: [3]f64, right: [3]f64) f64 {
    var most: f64 = 0;
    for (left, right) |one, other| most = @max(most, @abs(one - other));
    return most;
}

/// `world` with `post`, and without reflections, from `view`.
const Pair = struct {
    off: []u8,
    on: []u8,

    fn take(world: *World, post: components.PostProcess, view: world_renderer.EntityCamera) !Pair {
        var plain = post;
        plain.ssr = 0;
        try setPost(world, plain);
        const off = try render(world, view);
        errdefer allocator.free(off);
        try setPost(world, post);
        return .{ .off = off, .on = try render(world, view) };
    }

    fn deinit(self: Pair) void {
        allocator.free(self.off);
        allocator.free(self.on);
    }
};

test "no reflections is the picture there always was, and builds nothing" {
    const device = try headless.sharedDevice();
    var world = try floorWorld(.{}, 0.05);
    defer world.deinit();
    try addBox(&world, box_at);
    const before = try render(&world, front);
    defer allocator.free(before);

    // The switch at 0, whatever the other numbers say.
    try setPost(&world, .{ .ssr = 0, .ssr_distance = 5, .ssr_thickness = 3, .ssr_max_roughness = 1 });
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const off = try headless.renderToPixels(allocator, &renderer, device.instance, &world, front.camera(), width, height, 0, null);
    defer allocator.free(off);
    try reference_picture.expectSame(before, off);
    try std.testing.expect(renderer.reflections == null);

    // Asked for where nothing is glossy: the same picture, still nothing built.
    var matte = try floorWorld(.{}, 0.8);
    defer matte.deinit();
    try addBox(&matte, box_at);
    const matte_before = try render(&matte, front);
    defer allocator.free(matte_before);
    try setPost(&matte, .{ .ssr = 1 });
    const matte_on = try headless.renderToPixels(allocator, &renderer, device.instance, &matte, front.camera(), width, height, 0, null);
    defer allocator.free(matte_on);
    try reference_picture.expectSame(matte_before, matte_on);
    try std.testing.expect(renderer.reflections == null);
}

test "what is off the screen keeps the sky's reflection, or the probe's where there is one" {
    // A 2 m box above the frame, whose image in the floor is in it.
    const high = math.vec3(0, 4.2, -6);
    const image = mirrored(high + math.vec3(0, 0, 1));
    var world = try floorWorld(.{}, 0.05);
    defer world.deinit();
    _ = try mesh(&world, "High", "cube", red, high, math.vec3(2, 2, 2), .{ .unlit = true });
    try std.testing.expect(project(front, high - math.vec3(0, 1, -1))[1] < 0);
    const sky = try Pair.take(&world, .{ .ssr = 1 }, front);
    defer sky.deinit();

    // A mirror facing the camera, the red behind the camera, and a probe
    // between them.
    const ahead = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.4, 3.4), math.vec3(0, 1.4, 0));
    var room = try floorWorld(.{}, 0.8);
    defer room.deinit();
    _ = try mesh(&room, "Mirror", "cube", "#c0c0c0", math.vec3(0, 1.4, -2), math.vec3(8, 6, 0.2), .{ .metallic = 1, .roughness = 0.05 });
    _ = try mesh(&room, "Behind", "cube", red, math.vec3(0, 1.4, 7), math.vec3(16, 16, 0.2), .{ .unlit = true });
    const probe = try room.createNamedEntity("Probe");
    try room.setComponent(probe, Transform, Transform.ident.translate(math.vec3(0, 1.4, 1)));
    try room.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 20, 20, 20, 0 }, .resolution = 64 });
    const probed = try Pair.take(&room, .{ .ssr = 1 }, ahead);
    defer probed.deinit();
    const wall = math.vec3(0.6, 1.9, -1.9);

    std.debug.print("ssr: off screen, under the sky {any} -> {any}, with a probe {any} -> {any}\n", .{ rounded(colorAt(sky.off, front, image)), rounded(colorAt(sky.on, front, image)), rounded(colorAt(probed.off, ahead, wall)), rounded(colorAt(probed.on, ahead, wall)) });
    try std.testing.expectApproxEqAbs(0, apart(colorAt(sky.off, front, image), colorAt(sky.on, front, image)), 1.0);
    try std.testing.expect(redness(colorAt(sky.on, front, image)) < 0);
    try std.testing.expect(redness(colorAt(probed.off, ahead, wall)) > 60);
    try std.testing.expectApproxEqAbs(0, apart(colorAt(probed.off, ahead, wall), colorAt(probed.on, ahead, wall)), 1.0);
}

/// How many columns the box's image takes to go from a tenth to nine tenths
/// of its redness, on the row its middle is mirrored in.
fn edgeWidth(pixels: []const u8) usize {
    const row: u32 = @intFromFloat(project(front, mirrored(math.vec3(0, 0.95, 0.5)))[1]);
    const middle: u32 = width / 2;
    const full = redness(support.meanColor(pixels, width, middle - 2, middle + 3, row - 1, row + 2));
    const open = redness(support.meanColor(pixels, width, width - 30, width - 10, row - 1, row + 2));
    var columns: usize = 0;
    for (middle..width - 10) |column| {
        const at: u32 = @intCast(column);
        const share = (redness(support.meanColor(pixels, width, at, at + 1, row - 1, row + 2)) - open) / (full - open);
        if (share > 0.1 and share < 0.9) columns += 1;
    }
    return columns;
}

test "a rougher floor blurs the reflection, and one past the limit has none" {
    var widths: [3]usize = undefined;
    var depths: [3]f64 = undefined;
    for ([_]f32{ 0.05, 0.15, 0.24 }, &widths, &depths) |roughness, *edge, *depth| {
        var world = try floorWorld(.{ .ssr = 1 }, roughness);
        defer world.deinit();
        try addBox(&world, box_at);
        const pixels = try render(&world, front);
        defer allocator.free(pixels);
        edge.* = edgeWidth(pixels);
        depth.* = redness(colorAt(pixels, front, mirrored(math.vec3(0, 0.7, 0.5))));
    }
    std.debug.print("ssr: edge of the image at roughness 0.05, 0.15, 0.24: {any} columns, redness {d:.0} {d:.0} {d:.0}\n", .{ widths, depths[0], depths[1], depths[2] });
    try std.testing.expect(widths[0] <= 4);
    try std.testing.expect(widths[1] > widths[0]);
    try std.testing.expect(widths[2] > widths[1] + 2);
    // Blurred, not faded: half the limit is still whole.
    try std.testing.expect(depths[2] > 0.6 * depths[0]);

    var rough = try floorWorld(.{}, 0.5);
    defer rough.deinit();
    try addBox(&rough, box_at);
    const past = try Pair.take(&rough, .{ .ssr = 1 }, front);
    defer past.deinit();
    try reference_picture.expectSame(past.off, past.on);
    const let = try Pair.take(&rough, .{ .ssr = 1, .ssr_max_roughness = 1 }, front);
    defer let.deinit();
    try std.testing.expect(redness(colorAt(let.on, front, mirrored(math.vec3(0, 0.3, 0.5)))) > redness(colorAt(let.off, front, mirrored(math.vec3(0, 0.3, 0.5)))) + 20);
}

test "a near object leaves no halo in the reflections beside it" {
    // A red wall the floor mirrors, and a green post close to the camera.
    var pictures: [2][]u8 = undefined;
    for ([_]bool{ false, true }, &pictures) |post_there, *pixels| {
        var world = try floorWorld(.{ .ssr = 1 }, 0.2);
        defer world.deinit();
        _ = try mesh(&world, "Wall", "cube", red, math.vec3(0, 1, -2), math.vec3(12, 2, 0.2), .{ .unlit = true });
        if (post_there) _ = try mesh(&world, "Post", "cube", "#10e010", math.vec3(0.1, 1, 2), math.vec3(0.12, 2, 0.12), .{ .unlit = true });
        pixels.* = try render(&world, front);
    }
    defer for (pictures) |pixels| allocator.free(pixels);
    // The post's columns at the rows of the floor's reflections, and the most
    // any pixel within 12 of either side of it changed.
    const right_edge: u32 = @intFromFloat(@ceil(project(front, math.vec3(0.16, 0.5, 2.06))[0]));
    const left_edge: u32 = @intFromFloat(@floor(project(front, math.vec3(0.04, 0.5, 2.06))[0]));
    var worst: f64 = 0;
    var sum: f64 = 0;
    var count: f64 = 0;
    for (height / 2 + 20..height - 60) |row| {
        for ([_]u32{ left_edge - 14, right_edge + 2 }) |from| {
            for (from..from + 12) |column| {
                const x: u32 = @intCast(column);
                const y: u32 = @intCast(row);
                const change = apart(support.meanColor(pictures[0], width, x, x + 1, y, y + 1), support.meanColor(pictures[1], width, x, x + 1, y, y + 1));
                worst = @max(worst, change);
                sum += change;
                count += 1;
            }
        }
    }
    std.debug.print("ssr: beside a near post the floor changed by {d:.1} at most, {d:.2} on average\n", .{ worst, sum / count });
    try std.testing.expect(sum / count < 2);
    try std.testing.expect(worst < 32);
}

test "the part of a wall something hides leaves no hole in its reflection" {
    // The floor at `point` mirrors the red wall at `met`, which a small box
    // nearer the camera covers: the ray goes behind the box and the wall both.
    var world = try floorWorld(.{}, 0.05);
    defer world.deinit();
    _ = try mesh(&world, "Wall", "cube", red, math.vec3(0, 1, -2), math.vec3(6, 2, 0.2), .{ .unlit = true });
    _ = try mesh(&world, "Box", "cube", "#10e010", math.vec3(0, 1.31, 1.5), math.vec3(0.5, 0.3, 0.1), .{ .unlit = true });
    const pair = try Pair.take(&world, .{ .ssr = 1 }, front);
    defer pair.deinit();
    const point = math.vec3(0, 0, 0.5);
    const met = math.vec3(0, 1.16, -1.9);
    const cover = colorAt(pair.on, front, met);
    std.debug.print("ssr: the floor under what hides the wall {any} -> {any}, beside it {any}\n", .{ rounded(colorAt(pair.off, front, point)), rounded(colorAt(pair.on, front, point)), rounded(colorAt(pair.on, front, math.vec3(1.5, 0, 0.5))) });
    try std.testing.expect(cover[1] > cover[0] + 100);
    try std.testing.expect(redness(colorAt(pair.off, front, point)) < 10);
    try std.testing.expect(redness(colorAt(pair.on, front, point)) > 100);
}

test "a mirror behind a card does not show the card's face, which only the camera sees" {
    var world = try floorWorld(.{}, 0.8);
    defer world.deinit();
    _ = try mesh(&world, "Mirror", "cube", "#c0c0c0", math.vec3(0, 1, -1.5), math.vec3(6, 3, 0.2), .{ .metallic = 1, .roughness = 0.05 });
    // Off the middle, so the mirror shows its back beside it.
    _ = try mesh(&world, "Card", "cube", red, math.vec3(-1.2, 1.2, 0), math.vec3(0.6, 0.6, 0.02), .{ .unlit = true });
    const pair = try Pair.take(&world, .{ .ssr = 1 }, front);
    defer pair.deinit();
    // Its mirror image, the wall's face at z = -1.4.
    const image = math.vec3(-1.2, 1.2, -2.8);
    std.debug.print("ssr: the card's back in the mirror {any} -> {any}\n", .{ rounded(colorAt(pair.off, front, image)), rounded(colorAt(pair.on, front, image)) });
    try std.testing.expect(redness(colorAt(pair.on, front, image)) < 20);
}

test "water and glass mirror the screen, over what shows through them" {
    var world = try floorWorld(.{}, 0.8);
    defer world.deinit();
    try addBox(&world, math.vec3(0, 1.0, -0.5));
    const lake = try world.createNamedEntity("Lake");
    try world.setComponent(lake, Transform, Transform.ident.translate(math.vec3(0, 0.2, 0)));
    try world.setComponent(lake, components.Water, .{ .size = .{ 20, 20, 0, 0 }, .resolution = 9, .wave_height = 0, .roughness = 0.05, .color = .{ 0.02, 0.05, 0.08, 0.9 } });
    // The box's face, mirrored in the water's plane (y = 0.2). Water mirrors
    // a few per cent looking down and most of the light at a grazing angle.
    const low = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0.7, 4.5), math.vec3(0, 0.5, 0));
    const image = math.vec3(0, 0.4 - 0.75, 0);
    const pair = try Pair.take(&world, .{ .ssr = 1 }, low);
    defer pair.deinit();
    std.debug.print("ssr: the box in the water {any} -> {any}\n", .{ rounded(colorAt(pair.off, low, image)), rounded(colorAt(pair.on, low, image)) });
    try std.testing.expect(redness(colorAt(pair.on, low, image)) > redness(colorAt(pair.off, low, image)) + 20);

    // Over a mirror floor both runs work on the frame, and the water's goes last.
    var both = try floorWorld(.{}, 0.05);
    defer both.deinit();
    try addBox(&both, math.vec3(0, 1.0, -0.5));
    _ = try mesh(&both, "Pane", "cube", "#ffffff", math.vec3(1.2, 0.5, 1.0), math.vec3(0.8, 0.8, 0.05), .{ .roughness = 0.05, .alpha = 0.15 });
    try setPost(&both, .{ .ssr = 1 });
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const two = try headless.renderToPixels(allocator, &renderer, device.instance, &both, front.camera(), width, height, 0, null);
    defer allocator.free(two);
    try std.testing.expectEqual(@as(u64, 2), renderer.reflections.?.runs);
    try std.testing.expect(redness(colorAt(two, front, mirrored(math.vec3(0, 1.0, 0)))) > 80);
}

test "a decal on the floor stays paint, and one on a wall shows in the floor" {
    var world = try floorWorld(.{}, 0.05);
    defer world.deinit();
    _ = try mesh(&world, "Wall", "cube", "#101010", math.vec3(0, 1, -1), math.vec3(4, 2, 0.2), .{ .unlit = true });
    const poster = try world.createNamedEntity("Poster");
    try world.setComponent(poster, Transform, Transform.ident.translate(math.vec3(0, 0.8, -0.9)).withRotation(math.vec3_right, math.toRadians(90)));
    try world.setComponent(poster, components.Decal, .{ .color = .{ 1, 0.02, 0.02, 1 }, .size = .{ 1, 0.4, 1, 0 }, .normal_fade = 0 });
    const paint = try world.createNamedEntity("Paint");
    try world.setComponent(paint, Transform, Transform.ident.translate(math.vec3(1.1, 0, 1)));
    try world.setComponent(paint, components.Decal, .{ .color = .{ 0.02, 1, 0.02, 1 }, .size = .{ 0.6, 0.4, 0.6, 0 }, .normal_fade = 0 });
    const pair = try Pair.take(&world, .{ .ssr = 1 }, front);
    defer pair.deinit();
    const in_floor = mirrored(math.vec3(0, 0.8, -0.9));
    const on_floor = math.vec3(1.1, 0, 1);
    std.debug.print("ssr: the poster in the floor {any} -> {any}, the paint on it {any} -> {any}\n", .{ rounded(colorAt(pair.off, front, in_floor)), rounded(colorAt(pair.on, front, in_floor)), rounded(colorAt(pair.off, front, on_floor)), rounded(colorAt(pair.on, front, on_floor)) });
    try std.testing.expect(redness(colorAt(pair.on, front, in_floor)) > 80);
    try std.testing.expectApproxEqAbs(0, apart(colorAt(pair.off, front, on_floor), colorAt(pair.on, front, on_floor)), 1.0);
}

test "reflections without an Environment, and through an orthographic camera" {
    var bare = World.init(allocator);
    defer bare.deinit();
    _ = try mesh(&bare, "Floor", "plane", "#c0c0c0", math.vec3(0, 0, 0), math.vec3(1, 1, 1), .{ .metallic = 1, .roughness = 0.05 });
    try addBox(&bare, box_at);
    const eye = try bare.createNamedEntity("Camera");
    try bare.setComponent(eye, components.CameraComponent, .{ .active = true });
    const image = mirrored(math.vec3(0, 0.7, 0.5));
    const pair = try Pair.take(&bare, .{ .ssr = 1 }, front);
    defer pair.deinit();
    var flat = front;
    flat.mode = .orthographic;
    flat.ortho_size = 2;
    var lit = try floorWorld(.{}, 0.05);
    defer lit.deinit();
    try addBox(&lit, box_at);
    const square = try Pair.take(&lit, .{ .ssr = 1 }, flat);
    defer square.deinit();
    std.debug.print("ssr: no Environment {any} -> {any}, orthographic {any} -> {any}\n", .{ rounded(colorAt(pair.off, front, image)), rounded(colorAt(pair.on, front, image)), rounded(colorAt(square.off, flat, image)), rounded(colorAt(square.on, flat, image)) });
    try std.testing.expect(redness(colorAt(pair.on, front, image)) > redness(colorAt(pair.off, front, image)) + 80);
    try std.testing.expect(redness(colorAt(square.on, flat, image)) > 80);
}

test "reflections hold still under TAA and beside the other effects" {
    const device = try headless.sharedDevice();
    var world = try floorWorld(.{ .ssr = 1 }, 0.1);
    defer world.deinit();
    try addBox(&world, box_at);
    const still = try render(&world, front);
    defer allocator.free(still);
    try setPost(&world, .{ .ssr = 1, .taa = true, .ssao = 0.6, .motion_blur = 0.5 });
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const image = mirrored(math.vec3(0, 0.7, 0.5));
    var low = [3]f64{ 255, 255, 255 };
    var high = [3]f64{ 0, 0, 0 };
    for (0..32) |frame| {
        const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, front.camera(), width, height, 0, null);
        defer allocator.free(pixels);
        if (frame < 16) continue;
        for (colorAt(pixels, front, image), &low, &high) |channel, *least, *most| {
            least.* = @min(least.*, channel);
            most.* = @max(most.*, channel);
        }
    }
    std.debug.print("ssr: under TAA the image stays within {any}..{any}, without {any}\n", .{ rounded(low), rounded(high), rounded(colorAt(still, front, image)) });
    try std.testing.expect(apart(low, high) < 3);
    try std.testing.expect(apart(low, colorAt(still, front, image)) < 12);
}

/// How much redder than `without` a part of a picture `side` times as wide and high is,
/// in pixels' worth of full red, however thinly it is spread. `part` is in the
/// picture's own columns and rows.
fn redIn(pixels: []const u8, without: []const u8, side: u32, part: struct { left: u32 = 0, right: u32 = width, top: u32 = 0, bottom: u32 = height }) f64 {
    var light: [256]f64 = undefined;
    for (&light, 0..) |*value, code| value.* = std.math.pow(f64, @as(f64, @floatFromInt(code)) / 255, 2.2);
    var sum: f64 = 0;
    for (part.top * side..part.bottom * side) |row| for (part.left * side..part.right * side) |column| {
        const index = (row * width * side + column) * 4;
        sum += light[pixels[index]] - light[pixels[index + 2]] - light[without[index]] + light[without[index + 2]];
    };
    return sum / @as(f64, @floatFromInt(side * side));
}

/// The red light the floor has of its own beside the lamps standing on it.
fn redOnFloor(pixels: []const u8, without: []const u8, side: u32) f64 {
    const foot: u32 = @intFromFloat(project(front, math.vec3(0, 0, lamps_at))[1]);
    return redIn(pixels, without, side, .{ .top = foot + 2 });
}

const lamps_at: f32 = -3.4;

fn addLamp(world: *World, index: usize) !Entity {
    const across = (@as(f32, @floatFromInt(index)) - 4) * 0.47;
    return mesh(world, "Lamp", "sphere", red, math.vec3(across, 0.6 + 0.013 * @as(f32, @floatFromInt(index)), lamps_at), math.splat3(0.055), .{ .unlit = true });
}

/// A world filmed by a renderer of its own, `side` times as wide and high. What a thing
/// adds to a floor is told from a film of the empty floor drawn the same way: the floor
/// alone is a hair bluer rebuilt than drawn once, and there is a lot of floor.
const Film = struct {
    renderer: world_renderer.WorldRenderer,
    world: *const World,
    settings: Settings,
    side: u32 = 1,
    frame: u32 = 0,

    fn of(world: *const World, settings: Settings, side: u32) !Film {
        const device = try headless.sharedDevice();
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        renderer.film = true;
        return .{ .renderer = renderer, .world = world, .settings = settings, .side = side };
    }

    fn deinit(self: *Film) void {
        self.renderer.deinit();
    }

    /// The next picture, 1/60 s after the last one. The caller frees it.
    fn next(self: *Film) ![]u8 {
        const device = try headless.sharedDevice();
        defer self.frame += 1;
        return headless.renderToPixelsWithSettings(allocator, &self.renderer, device.instance, self.world, front.camera(), width * self.side, height * self.side, @as(f32, @floatFromInt(self.frame)) / 60.0, null, self.settings);
    }
};

const half_enlarged: Settings = .{ .resolution = .{ .scale = 0.5, .upscaler = .spatial } };
const half_rebuilt: Settings = .{ .resolution = .{ .scale = 0.5 } };

test "a lamp down the street has its reflection however small it is drawn" {
    // Which way a face is turned was told from the pixels beside it. A lamp a pixel
    // or two across has the sky beside it, and most of its light was left out.
    var world = try floorWorld(.{ .ssr = 1 }, 0.12);
    defer world.deinit();
    for (0..9) |index| _ = try addLamp(&world, index);
    var empty = try floorWorld(.{ .ssr = 1 }, 0.12);
    defer empty.deinit();
    // `least` is the share of the first one's light it has to have. One frame at half
    // the side meets a lamp a pixel wide by luck: 57 to 64 % on the GPUs tried.
    const Way = struct { name: []const u8, settings: Settings, side: u32 = 1, frames: u32 = 1, least: f64 = 0 };
    const ways = [_]Way{
        .{ .name = "sixteen samples a pixel", .settings = .{ .resolution = .{ .upscaler = .spatial } }, .side = 4 },
        .{ .name = "every pixel", .settings = .{ .resolution = .{ .upscaler = .spatial } }, .least = 0.8 },
        .{ .name = "half the side, enlarged", .settings = half_enlarged, .least = 0.45 },
        .{ .name = "half the side, rebuilt", .settings = half_rebuilt, .frames = 40, .least = 0.6 },
    };
    var light: [ways.len]f64 = undefined;
    for (ways, &light) |way, *sum| {
        var film = try Film.of(&world, way.settings, way.side);
        defer film.deinit();
        var dark = try Film.of(&empty, way.settings, way.side);
        defer dark.deinit();
        for (0..way.frames) |_| {
            const pixels = try film.next();
            defer allocator.free(pixels);
            const without = try dark.next();
            defer allocator.free(without);
            sum.* = redOnFloor(pixels, without, way.side);
        }
        std.debug.print("ssr: small lamps, {s}: {d:.2} pixels of red light on the floor\n", .{ way.name, sum.* });
    }
    for (ways[1..], light[1..]) |way, sum| {
        try std.testing.expect(sum > light[0] * way.least);
        try std.testing.expect(sum < light[0] * 1.6);
    }
}

test "a lamp that goes out leaves the floor within half a second" {
    // The rays of the last frames are averaged in a picture rebuilt over time.
    var world = try floorWorld(.{ .ssr = 1 }, 0.12);
    defer world.deinit();
    var lamps: [9]Entity = undefined;
    for (&lamps, 0..) |*lamp, index| lamp.* = try addLamp(&world, index);
    var empty = try floorWorld(.{ .ssr = 1 }, 0.12);
    defer empty.deinit();
    var film = try Film.of(&world, half_rebuilt, 1);
    defer film.deinit();
    var dark = try Film.of(&empty, half_rebuilt, 1);
    defer dark.deinit();
    var light: [56]f64 = undefined;
    for (&light, 0..) |*sum, frame| {
        if (frame == 24) for (lamps) |lamp| world.destroyEntity(lamp);
        const pixels = try film.next();
        defer allocator.free(pixels);
        const without = try dark.next();
        defer allocator.free(without);
        sum.* = redOnFloor(pixels, without, 1);
    }
    const lit = light[23];
    std.debug.print("ssr: lamps give the floor {d:.2} pixels of red light, {d:.2} a frame after they go out, {d:.2} after eight and {d:.2} after 24\n", .{ lit, light[24], light[32], light[48] });
    try std.testing.expect(lit > 2);
    try std.testing.expect(light[32] < lit * 0.65);
    try std.testing.expect(light[48] < lit * 0.15);
}

test "what moves has its reflection where it is, and none where it was" {
    var world = try floorWorld(.{ .ssr = 1 }, 0.12);
    defer world.deinit();
    const box = try mesh(&world, "Box", "cube", red, math.vec3(-1, 0.4, -0.5), math.splat3(0.4), .{ .unlit = true });
    var empty = try floorWorld(.{ .ssr = 1 }, 0.12);
    defer empty.deinit();
    var whole: [2]f64 = undefined;
    var trail: [2]f64 = undefined;
    for ([_]Settings{ half_enlarged, half_rebuilt }, &whole, &trail) |settings, *all, *behind| {
        var film = try Film.of(&world, settings, 1);
        defer film.deinit();
        var dark = try Film.of(&empty, settings, 1);
        defer dark.deinit();
        for (0..40) |frame| {
            // Two or three pixels a frame to the right.
            const at = math.vec3(-1 + 0.045 * @as(f32, @floatFromInt(frame)), 0.4, -0.5);
            world.getComponentMut(box, Transform).?.position = at;
            const picture = try film.next();
            defer allocator.free(picture);
            const without = try dark.next();
            defer allocator.free(without);
            // Below the box's own foot, and left of it.
            const foot: u32 = @intFromFloat(project(front, at + math.vec3(0, -0.2, 0.2))[1]);
            const left: u32 = @intFromFloat(project(front, at + math.vec3(-0.2, 0, 0.2))[0]);
            all.* = redIn(picture, without, 1, .{ .top = foot + 2 });
            behind.* = redIn(picture, without, 1, .{ .top = foot + 2, .right = left -| 4 });
        }
    }
    std.debug.print("ssr: a box that moves has {d:.1} pixels of red light in the floor from one frame, {d:.1} rebuilt, and {d:.1} and {d:.1} where it was\n", .{ whole[0], whole[1], trail[0], trail[1] });
    try std.testing.expect(whole[0] > 20);
    try std.testing.expectApproxEqRel(whole[0], whole[1], 0.25);
    // Of the reflection, 3.5 % is still there on a software Vulkan, 4.1 % on Direct3D's.
    try std.testing.expect(trail[1] < trail[0] + whole[0] * 0.06);
}

test "a skinned mesh can be the mirror, through the pose the frame drew" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    try tmp.dir.createDirPath(std.testing.io, "assets");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/fox.glb", .data = fox_bytes });

    var world = try floorWorld(.{}, 0.8);
    defer world.deinit();
    const fox = try mesh(&world, "Fox", "assets/fox.glb", "#c0c0c0", math.vec3(0, 0, 0), math.vec3(0.02, 0.02, 0.02), .{ .metallic = 1, .roughness = 0.1 });
    var animator = components.Animator{ .speed = 1, .playing = false, .loop = false, .time = 0.35 };
    animator.setClip("Walk");
    try world.setComponent(fox, components.Animator, animator);
    // Beside it, so its flank mirrors the red.
    _ = try mesh(&world, "Wall", "cube", red, math.vec3(0, 1, -1.2), math.vec3(8, 3, 0.2), .{ .unlit = true });
    const beside = world_renderer.EntityCamera.lookingAt(math.vec3(1.6, 2.2, 1.6), math.vec3(0, 0.8, 0));
    var pictures: [2][]u8 = undefined;
    for ([_]f32{ 0, 1 }, &pictures) |ssr, *pixels| {
        try setPost(&world, .{ .ssr = ssr });
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.setAssetRoot(root);
        pixels.* = try headless.renderToPixels(allocator, &renderer, device.instance, &world, beside.camera(), width, height, 0, null);
    }
    defer for (pictures) |pixels| allocator.free(pixels);
    var changed: usize = 0;
    var redder: usize = 0;
    for (0..width * height) |index| {
        const off = pictures[0][index * 4 ..][0..4];
        const on = pictures[1][index * 4 ..][0..4];
        if (!std.mem.eql(u8, off, on)) changed += 1;
        if (@as(i32, on[0]) - on[2] > @as(i32, off[0]) - off[2] + 20) redder += 1;
    }
    std.debug.print("ssr: on the fox {d} pixels changed, {d} of them redder\n", .{ changed, redder });
    try std.testing.expect(redder > 100);
}

/// wgpu-native's own count of live textures.
fn liveTextures(instance: wgpu.WGPUInstance) usize {
    var report: wgpu.WGPUGlobalReport = .{};
    wgpu.wgpuGenerateReport(instance, &report);
    return report.hub.textures.numAllocated;
}

test "resizing with reflections on leaks no textures" {
    const device = try headless.sharedDevice();
    var reflections = post_reflections.Reflections.init(device.device, device.queue);
    defer reflections.deinit();
    const frame = post_reflections.Frame{ .width = 64, .height = 48, .params = .{ .ssr = 1 }, .projection = front.projectionMatrix(1), .view = front.viewMatrix() };
    reflections.beginFrame(frame);
    const settled = liveTextures(device.instance);
    for (0..40) |step| {
        var next = frame;
        next.width += @intCast(step * 4);
        reflections.beginFrame(next);
    }
    try std.testing.expect(liveTextures(device.instance) <= settled + 14);
}
