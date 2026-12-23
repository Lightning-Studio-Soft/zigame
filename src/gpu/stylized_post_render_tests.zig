//! The stylized post stages on a real device (docs/RENDERING.md → "Stylized
//! post", "Presentation"): each one measured against the same frame with the
//! stage off — a LUT warms a grey, pixel blocks collapse the colour count,
//! posterize leaves two values, dither moves pixels across them, halftone
//! prints ink, the CRT darkens alternate rows and blackens the corners past
//! its glass, the paint flattens detail, the edge pass inks silhouettes, the
//! god rays brighten the sky by the sun, the speed lines brighten the border
//! and not the centre, an impact frame inverts and then ends, and a hit
//! flash brightens its mesh and fades. Every stage at its default renders
//! what a `PostProcess{}` renders.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const render_test_support = @import("render_test_support.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const toon_fixtures = @import("../assets/toon_fixtures.zig");
const fixtures = @import("../assets/fixtures.zig");
const reference_picture = @import("reference_picture.zig");

const allocator = std.testing.allocator;

const width: u32 = 320;
const height: u32 = 180;

/// The paint test's size: a 1080p-authored radius of 8 is 1 px at 180 tall
/// (a 2x2 window flattens nothing), 5 px at 720.
const paint_width: u32 = 1280;
const paint_height: u32 = 720;

/// A temp project root holding the warm LUT.
const AssetDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !AssetDir {
        var dir: AssetDir = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer dir.tmp.cleanup();
        dir.len = try dir.tmp.dir.realPath(std.testing.io, &dir.buffer);
        try dir.tmp.dir.createDirPath(std.testing.io, "assets/looks");
        const warm = try toon_fixtures.warmCube(allocator, 16);
        defer allocator.free(warm);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/looks/warm.cube", .data = warm });
        // Fine detail for the paint to flatten: a 32x32-cell checker.
        const checker = try fixtures.checkerPng(allocator, 32, 8, .{ 235, 235, 235, 255 }, .{ 30, 30, 34, 255 });
        defer allocator.free(checker);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/checker.png", .data = checker });
        return dir;
    }

    fn root(self: *const AssetDir) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *AssetDir) void {
        self.tmp.cleanup();
    }
};

/// The rig: a grey floor, a white crate and a tall blue slab under a sun that
/// shines toward the camera (so the sun stands in the picture, above the
/// slab), seen from a camera entity that carries `post`.
fn rigWorld(post: components.PostProcess) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const camera = try world.createNamedEntity("Camera");
    try world.setComponent(camera, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-12)).translate(math.vec3(0, 1.6, 6)));
    try world.setComponent(camera, components.CameraComponent, .{ .fov = 55, .near = 0.1, .far = 200 });
    try world.setComponent(camera, components.PostProcess, post);
    const sun = try world.createNamedEntity("Sun");
    // Toward +Z and down: the light comes from far ahead and above.
    try world.setComponent(sun, Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(math.vec3(0.15, -0.35, 1))) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.0, .cast_shadows = false });
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, Transform.ident);
    var floor_renderer = components.MeshRenderer{ .cast_shadows = false };
    floor_renderer.setMesh("plane");
    floor_renderer.setMaterial("ground");
    try world.setComponent(floor, components.MeshRenderer, floor_renderer);
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, Transform, Transform.ident.translate(math.vec3(-1.2, 0.5, 1)));
    var crate_renderer = components.MeshRenderer{ .cast_shadows = false };
    crate_renderer.setMesh("cube");
    crate_renderer.setMaterial("white");
    try world.setComponent(crate, components.MeshRenderer, crate_renderer);
    const slab = try world.createNamedEntity("Slab");
    try world.setComponent(slab, Transform, Transform.ident.withScale(1.5).translate(math.vec3(1.2, 0.75, -1)));
    var slab_renderer = components.MeshRenderer{ .cast_shadows = false };
    slab_renderer.setMesh("cube");
    slab_renderer.setMaterial("blue");
    try world.setComponent(slab, components.MeshRenderer, slab_renderer);
    return world;
}

/// The floor tiled with the fine checker (`AssetDir`'s), 8 times across.
fn textureFloor(world: *World) !void {
    const floor = world.entitiesWith(components.MeshRenderer)[0];
    world.getComponentMut(floor, components.MeshRenderer).?.setMaterial("assets/checker.png");
    try world.setComponent(floor, components.MaterialComponent, .{ .uv_scale = .{ 8, 8, 0, 0 } });
}

fn renderRigSized(device: *headless.HeadlessDevice, world: *const World, root: ?[]const u8, target_width: u32, target_height: u32) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    if (root) |path| renderer.setAssetRoot(path);
    const camera = world_renderer.gameCamera(world);
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), target_width, target_height, 0.5, null);
}

fn renderRig(device: *headless.HeadlessDevice, world: *const World, root: ?[]const u8) ![]u8 {
    return renderRigSized(device, world, root, width, height);
}

fn renderPost(device: *headless.HeadlessDevice, post: components.PostProcess, root: ?[]const u8) ![]u8 {
    var world = try rigWorld(post);
    defer world.deinit();
    return renderRig(device, &world, root);
}

fn meanColor(pixels: []const u8) [3]f64 {
    return render_test_support.meanColor(pixels, width, 0, width, 0, height);
}

fn distinctColors(pixels: []const u8) !usize {
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(allocator);
    var index: usize = 0;
    while (index + 3 < pixels.len) : (index += 4) {
        try seen.put(allocator, std.mem.readInt(u32, pixels[index..][0..4], .little), {});
    }
    return seen.count();
}

/// Mean absolute luma step between horizontal neighbours: the picture's sharpness.
fn sharpness(pixels: []const u8, target_width: u32, target_height: u32) f64 {
    var total: f64 = 0;
    var count: f64 = 0;
    for (0..target_height) |y| {
        for (0..target_width - 1) |x| {
            total += @abs(render_test_support.meanLuma(pixels, target_width, @intCast(x), @intCast(x + 1), @intCast(y), @intCast(y + 1)) - render_test_support.meanLuma(pixels, target_width, @intCast(x + 1), @intCast(x + 2), @intCast(y), @intCast(y + 1)));
            count += 1;
        }
    }
    return total / count;
}

/// How many aligned `block`-pixel squares hold more than one colour. A
/// pixelated frame reads every pixel of a block from the block's centre, so
/// the answer is 0; the plain frame's edges cross blocks.
fn mixedBlocks(pixels: []const u8, block: usize) usize {
    var mixed: usize = 0;
    var y0: usize = 0;
    while (y0 < height) : (y0 += block) {
        var x0: usize = 0;
        while (x0 < width) : (x0 += block) {
            const first = pixels[(y0 * width + x0) * 4 ..][0..4];
            var uniform = true;
            for (y0..@min(y0 + block, height)) |y| {
                for (x0..@min(x0 + block, width)) |x| {
                    if (!std.mem.eql(u8, first, pixels[(y * width + x) * 4 ..][0..4])) uniform = false;
                }
            }
            if (!uniform) mixed += 1;
        }
    }
    return mixed;
}

test "a LUT warms the frame; strength 0 leaves it as without one" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();
    const plain = try renderPost(device, .{}, assets.root());
    defer allocator.free(plain);
    var graded_post = components.PostProcess{};
    graded_post.setLut("assets/looks/warm.cube");
    const graded = try renderPost(device, graded_post, assets.root());
    defer allocator.free(graded);
    const before = meanColor(plain);
    const after = meanColor(graded);
    std.debug.print("\n[post] LUT: mean {d:.1},{d:.1},{d:.1} -> {d:.1},{d:.1},{d:.1}\n", .{ before[0], before[1], before[2], after[0], after[1], after[2] });
    try std.testing.expect(after[0] > before[0] + 3);
    try std.testing.expect(after[2] < before[2] - 3);
    try std.testing.expect(@abs(after[1] - before[1]) < 2);
    graded_post.lut_strength = 0;
    const off = try renderPost(device, graded_post, assets.root());
    defer allocator.free(off);
    try reference_picture.expectSame(plain, off);
}

test "pixelate collapses the colour count; posterize leaves two values per channel; dither moves pixels between them" {
    const device = try headless.sharedDevice();
    const plain = try renderPost(device, .{}, null);
    defer allocator.free(plain);
    // 48 px at 1080p is 8 px at 180 tall: every aligned 8x8 block one colour.
    const blocky = try renderPost(device, .{ .pixelate = 48 }, null);
    defer allocator.free(blocky);
    const plain_colors = try distinctColors(plain);
    const blocky_colors = try distinctColors(blocky);
    const plain_mixed = mixedBlocks(plain, 8);
    const blocky_mixed = mixedBlocks(blocky, 8);
    std.debug.print("\n[post] distinct colours: {d} -> {d} pixelated; mixed 8x8 blocks {d} -> {d}\n", .{ plain_colors, blocky_colors, plain_mixed, blocky_mixed });
    try std.testing.expect(blocky_colors < plain_colors);
    try std.testing.expect(plain_mixed > 20);
    try std.testing.expectEqual(@as(usize, 0), blocky_mixed);

    const two = try renderPost(device, .{ .posterize = 2 }, null);
    defer allocator.free(two);
    var index: usize = 0;
    while (index + 3 < two.len) : (index += 4) {
        for (0..3) |channel| try std.testing.expect(two[index + channel] == 0 or two[index + channel] == 255);
    }
    const dithered = try renderPost(device, .{ .posterize = 2, .dither = 1 }, null);
    defer allocator.free(dithered);
    index = 0;
    while (index + 3 < dithered.len) : (index += 4) {
        for (0..3) |channel| try std.testing.expect(dithered[index + channel] == 0 or dithered[index + channel] == 255);
    }
    try std.testing.expect(render_test_support.differingBytes(two, dithered) > 200);
}

test "halftone prints ink; the CRT darkens alternate rows and blackens the corners past its glass" {
    const device = try headless.sharedDevice();
    const plain = try renderPost(device, .{}, null);
    defer allocator.free(plain);
    const dotted = try renderPost(device, .{ .halftone = 1, .halftone_size = 8 }, null);
    defer allocator.free(dotted);
    var ink_plain: usize = 0;
    var ink_dotted: usize = 0;
    var index: usize = 0;
    while (index + 3 < plain.len) : (index += 4) {
        if (plain[index] < 12 and plain[index + 1] < 12 and plain[index + 2] < 12) ink_plain += 1;
        if (dotted[index] < 12 and dotted[index + 1] < 12 and dotted[index + 2] < 12) ink_dotted += 1;
    }
    std.debug.print("\n[post] ink pixels: {d} plain, {d} halftone\n", .{ ink_plain, ink_dotted });
    try std.testing.expect(ink_dotted > ink_plain + 500);

    const crt = try renderPost(device, .{ .crt = 1 }, null);
    defer allocator.free(crt);
    // Over the floor, rows alternate: the even rows darker than the odd (or the reverse).
    var even: f64 = 0;
    var odd: f64 = 0;
    var rows: f64 = 0;
    var y: u32 = 120;
    while (y + 1 < 170) : (y += 2) {
        even += render_test_support.meanLuma(crt, width, 40, 280, y, y + 1);
        odd += render_test_support.meanLuma(crt, width, 40, 280, y + 1, y + 2);
        rows += 1;
    }
    std.debug.print("[post] CRT rows: even {d:.1}, odd {d:.1}\n", .{ even / rows, odd / rows });
    try std.testing.expect(@abs(even - odd) / rows > 8);
    const curved = try renderPost(device, .{ .crt_curvature = 1 }, null);
    defer allocator.free(curved);
    const corner = render_test_support.pixelAt(curved, width, 0, 0);
    const plain_corner = render_test_support.pixelAt(plain, width, 0, 0);
    try std.testing.expect(corner[0] == 0 and corner[1] == 0 and corner[2] == 0);
    try std.testing.expect(plain_corner[0] > 0 or plain_corner[1] > 0 or plain_corner[2] > 0);
}

test "the paint flattens detail; the edge pass inks silhouettes in its colour" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();
    // The Kuwahara keeps edges and flattens texture, so the floor wears a
    // fine checker (a few pixels a cell at 720) that a 5 px radius erases.
    var detailed = try rigWorld(.{});
    defer detailed.deinit();
    try textureFloor(&detailed);
    const crisp = try renderRigSized(device, &detailed, assets.root(), paint_width, paint_height);
    defer allocator.free(crisp);
    var detailed_painted = try rigWorld(.{ .painterly = 8 });
    defer detailed_painted.deinit();
    try textureFloor(&detailed_painted);
    const painted = try renderRigSized(device, &detailed_painted, assets.root(), paint_width, paint_height);
    defer allocator.free(painted);
    const plain_sharp = sharpness(crisp, paint_width, paint_height);
    const painted_sharp = sharpness(painted, paint_width, paint_height);
    std.debug.print("\n[post] sharpness {d:.3} -> {d:.3} painted\n", .{ plain_sharp, painted_sharp });
    try std.testing.expect(painted_sharp < plain_sharp * 0.8);

    const plain = try renderPost(device, .{}, null);
    defer allocator.free(plain);
    const inked = try renderPost(device, .{ .edges = 1, .edge_color = .{ 1, 0, 0, 1 }, .edge_thickness = 2 }, null);
    defer allocator.free(inked);
    var red_plain: usize = 0;
    var red_inked: usize = 0;
    var index: usize = 0;
    while (index + 3 < plain.len) : (index += 4) {
        if (plain[index] > 150 and plain[index + 1] < 60 and plain[index + 2] < 60) red_plain += 1;
        if (inked[index] > 150 and inked[index + 1] < 60 and inked[index + 2] < 60) red_inked += 1;
    }
    std.debug.print("[post] red edge pixels: {d} plain, {d} inked\n", .{ red_plain, red_inked });
    try std.testing.expectEqual(@as(usize, 0), red_plain);
    try std.testing.expect(red_inked > 150);
}

test "god rays brighten the sky around the sun; speed lines brighten the border and not the centre" {
    const device = try headless.sharedDevice();
    const plain = try renderPost(device, .{}, null);
    defer allocator.free(plain);
    const rays = try renderPost(device, .{ .god_rays = 1 }, null);
    defer allocator.free(rays);
    // The sun is high and ahead: the top band of the picture is sky it lights.
    const sky_plain = render_test_support.meanLuma(plain, width, 100, 220, 0, 30);
    const sky_rays = render_test_support.meanLuma(rays, width, 100, 220, 0, 30);
    std.debug.print("\n[post] sky by the sun {d:.1} -> {d:.1} with god rays\n", .{ sky_plain, sky_rays });
    try std.testing.expect(sky_rays > sky_plain + 8);

    const streaked = try renderPost(device, .{ .speed_lines = 1 }, null);
    defer allocator.free(streaked);
    const border_plain = render_test_support.meanLuma(plain, width, 0, width, 0, 12);
    const border_streaked = render_test_support.meanLuma(streaked, width, 0, width, 0, 12);
    const centre_plain = render_test_support.meanLuma(plain, width, 140, 180, 80, 100);
    const centre_streaked = render_test_support.meanLuma(streaked, width, 140, 180, 80, 100);
    std.debug.print("[post] speed lines: border {d:.1} -> {d:.1}, centre {d:.1} -> {d:.1}\n", .{ border_plain, border_streaked, centre_plain, centre_streaked });
    try std.testing.expect(border_streaked > border_plain + 6);
    try std.testing.expect(@abs(centre_streaked - centre_plain) <= 2);
}

test "an impact frame inverts the picture and ends when the count runs out" {
    const device = try headless.sharedDevice();
    const plain = try renderPost(device, .{}, null);
    defer allocator.free(plain);
    var world = try rigWorld(.{ .impact_frames = 2, .impact_style = .invert });
    defer world.deinit();
    const inverted = try renderRig(device, &world, null);
    defer allocator.free(inverted);
    // The clear colour is dark: inverted it is bright.
    const sky_plain = render_test_support.pixelAt(plain, width, 5, 5);
    const sky_inverted = render_test_support.pixelAt(inverted, width, 5, 5);
    std.debug.print("\n[post] impact: sky {d},{d},{d} -> {d},{d},{d}\n", .{ sky_plain[0], sky_plain[1], sky_plain[2], sky_inverted[0], sky_inverted[1], sky_inverted[2] });
    try std.testing.expect(sky_inverted[0] > 200 and sky_plain[0] < 60);
    // Two ticks later the frames are spent and the picture is the plain one.
    components.presentation.tick(&world, 1.0 / 60.0);
    components.presentation.tick(&world, 1.0 / 60.0);
    const spent = try renderRig(device, &world, null);
    defer allocator.free(spent);
    try reference_picture.expectSame(plain, spent);
    // Posterize style: every pixel black or white.
    const stark = try renderPost(device, .{ .impact_frames = 1, .impact_style = .posterize }, null);
    defer allocator.free(stark);
    var index: usize = 0;
    while (index + 3 < stark.len) : (index += 4) {
        try std.testing.expect(stark[index] == 0 or stark[index] == 255);
        try std.testing.expect(stark[index] == stark[index + 1] and stark[index] == stark[index + 2]);
    }
}

test "a flash is as bright as the person who looks wants, and none at all when they want none" {
    const device = try headless.sharedDevice();
    const plain = try renderPost(device, .{}, null);
    defer allocator.free(plain);
    var world = try rigWorld(.{ .impact_frames = 2, .impact_style = .invert });
    defer world.deinit();
    const slab = world.entitiesWith(components.MeshRenderer)[2];
    try world.setComponent(slab, components.HitFlash, .{ .strength = 1.5, .decay = 60 });
    const whole = try renderRig(device, &world, null);
    defer allocator.free(whole);
    world.viewer.flash = 0;
    const none = try renderRig(device, &world, null);
    defer allocator.free(none);
    try reference_picture.expectSame(plain, none);
    // A quarter of the impact frame: the sky a quarter of the way to white.
    world.viewer.flash = 0.25;
    const quarter = try renderRig(device, &world, null);
    defer allocator.free(quarter);
    const sky_plain: f32 = @floatFromInt(render_test_support.pixelAt(plain, width, 5, 5)[0]);
    const sky_whole: f32 = @floatFromInt(render_test_support.pixelAt(whole, width, 5, 5)[0]);
    const sky_quarter: f32 = @floatFromInt(render_test_support.pixelAt(quarter, width, 5, 5)[0]);
    try std.testing.expect(sky_whole > sky_plain + 100);
    try std.testing.expect(sky_quarter > sky_plain and sky_quarter < sky_plain + (sky_whole - sky_plain) / 2);
    // The hit alone, the slab a little brighter instead of white.
    var hit_world = try rigWorld(.{});
    defer hit_world.deinit();
    const hit_slab = hit_world.entitiesWith(components.MeshRenderer)[2];
    try hit_world.setComponent(hit_slab, components.HitFlash, .{ .strength = 1.5, .decay = 60 });
    var lit: [3]f64 = undefined;
    for (&lit, [_]f32{ 0, 0.25, 1 }) |*luma, share| {
        hit_world.viewer.flash = share;
        const picture = try renderRig(device, &hit_world, null);
        defer allocator.free(picture);
        luma.* = render_test_support.meanLuma(picture, width, 175, 205, 62, 88);
    }
    try std.testing.expect(lit[1] > lit[0] + 5 and lit[2] > lit[1] + 20);
}

test "a hit flash brightens its mesh and fades; at rest it changes nothing" {
    const device = try headless.sharedDevice();
    var world = try rigWorld(.{});
    defer world.deinit();
    const plain = try renderRig(device, &world, null);
    defer allocator.free(plain);
    const slab = world.entitiesWith(components.MeshRenderer)[2];
    try world.setComponent(slab, components.HitFlash, .{ .strength = 0, .decay = 60 });
    const at_rest = try renderRig(device, &world, null);
    defer allocator.free(at_rest);
    try reference_picture.expectSame(plain, at_rest);
    world.getComponentMut(slab, components.HitFlash).?.strength = 1.5;
    const flashing = try renderRig(device, &world, null);
    defer allocator.free(flashing);
    // The slab's face, projected: its centre lands near (189, 75) and it
    // spans about 171..207 by 56..93 at 320x180, so this window is all slab.
    const slab_plain = render_test_support.meanLuma(plain, width, 175, 205, 62, 88);
    const slab_flash = render_test_support.meanLuma(flashing, width, 175, 205, 62, 88);
    std.debug.print("\n[post] hit flash: slab {d:.1} -> {d:.1}\n", .{ slab_plain, slab_flash });
    try std.testing.expect(slab_flash > slab_plain + 40);
    // One tick at decay 60 a second takes the whole flash away.
    components.presentation.tick(&world, 1.0 / 30.0);
    const faded = try renderRig(device, &world, null);
    defer allocator.free(faded);
    try reference_picture.expectSame(plain, faded);
}

test "every stylized field at its default renders as a plain PostProcess" {
    const device = try headless.sharedDevice();
    const plain = try renderPost(device, .{}, null);
    defer allocator.free(plain);
    const explicit = try renderPost(device, .{ .edges = 0, .pixelate = 1, .posterize = 0, .dither = 0, .halftone = 0, .painterly = 0, .crt = 0, .crt_curvature = 0, .god_rays = 0, .speed_lines = 0, .impact_frames = 0 }, null);
    defer allocator.free(explicit);
    try reference_picture.expectSame(plain, explicit);
}
