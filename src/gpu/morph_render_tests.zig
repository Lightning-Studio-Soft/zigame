//! Morph targets, rendered (docs/RENDERING.md → "Animation" → "Morph
//! targets"): the fixture quad's top edge drawn where its weights put it — by
//! the component, by the clip — and a quad whose weights are all zero drawn
//! from the shared buffer, exactly as before morphs existed. A morphed copy keeps
//! its mesh's painted colours and its outline. Needs a GPU.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");

const allocator = std.testing.allocator;
const width: u32 = 160;
const height: u32 = 160;

const MorphDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !MorphDir {
        var dir: MorphDir = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer dir.tmp.cleanup();
        dir.len = try dir.tmp.dir.realPath(std.testing.io, &dir.buffer);
        try dir.tmp.dir.createDirPath(std.testing.io, "assets");
        const bytes = try anim_fixtures.morphGlb(allocator);
        defer allocator.free(bytes);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/morph.glb", .data = bytes });
        const pair = try anim_fixtures.morphPairGlb(allocator);
        defer allocator.free(pair);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/morph_pair.glb", .data = pair });
        const painted = try anim_fixtures.paintedMorphGlb(allocator);
        defer allocator.free(painted);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/painted.glb", .data = painted });
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/paint.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> { return in.color; }\n" });
        return dir;
    }

    fn root(self: *const MorphDir) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *MorphDir) void {
        self.tmp.cleanup();
    }
};

fn camera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0, 0.8, 3), math.vec3(0, 0.8, 0));
}

/// The picture's column and row a world point is at.
fn pixelOf(point: math.Vec) [2]usize {
    const view = camera();
    const view_proj = math.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, width) / @as(f32, height)));
    const clip = math.mul(math.vec4(point[0], point[1], point[2], 1), view_proj);
    return .{
        @intFromFloat((clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, width)),
        @intFromFloat((0.5 - clip[1] / clip[3] * 0.5) * @as(f32, height)),
    };
}

/// Mean red channel of a 3×3 patch at a world point (the quad is yellow,
/// red ~ 240; the clear colour's red about 19).
fn redAt(pixels: []const u8, point: math.Vec) f32 {
    const column, const row = pixelOf(point);
    var total: f32 = 0;
    for (0..3) |dy| {
        for (0..3) |dx| total += @floatFromInt(pixels[((row + dy - 1) * width + (column + dx - 1)) * 4]);
    }
    return total / 9.0;
}

const Setup = struct {
    morph: ?components.Morph = null,
    clip_time: ?f32 = null,
    mesh: []const u8 = "assets/morph.glb",
    shader: ?[]const u8 = null,
    outline: ?components.Outline = null,
};

fn quadWorld(setup: Setup) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, Transform.ident);
    var renderer = components.MeshRenderer{ .cast_shadows = false };
    renderer.setMesh(setup.mesh);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    if (setup.morph) |morph| try world.setComponent(entity, components.Morph, morph);
    if (setup.shader) |path| {
        var material = components.MaterialComponent{};
        material.setShader(path);
        try world.setComponent(entity, components.MaterialComponent, material);
    }
    if (setup.outline) |outline| try world.setComponent(entity, components.Outline, outline);
    if (setup.clip_time) |time| {
        var state = components.Animator{ .time = time, .loop = false };
        state.setClip("Grow");
        try world.setComponent(entity, components.Animator, state);
    }
    return world;
}

const Frame = struct { pixels: []u8, morphed: usize };

fn render(device: *headless.HeadlessDevice, dir: *const MorphDir, world: *const World) !Frame {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(dir.root());
    const view = camera();
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, world, view.camera(), width, height, 0, null);
    return .{ .pixels = pixels, .morphed = renderer.morph_buffers.count() };
}

test "morph targets: Grow at weight 1 raises the quad's top edge by half a metre" {
    const device = try headless.sharedDevice();
    var dir = try MorphDir.init();
    defer dir.deinit();
    var flat = try quadWorld(.{});
    defer flat.deinit();
    var grown = try quadWorld(.{ .morph = .{ .weights = .{ 1, 0, 0, 0 } } });
    defer grown.deinit();
    const before = try render(device, &dir, &flat);
    defer allocator.free(before.pixels);
    const after = try render(device, &dir, &grown);
    defer allocator.free(after.pixels);

    const above_top = math.vec3(0, 1.3, 0);
    const inside = math.vec3(0, 0.5, 0);
    try std.testing.expect(redAt(before.pixels, inside) > 150.0);
    try std.testing.expect(redAt(before.pixels, above_top) < 60.0);
    try std.testing.expect(redAt(after.pixels, above_top) > 150.0);
    // Weights all zero: the shared buffer, no per-entity copy.
    try std.testing.expectEqual(@as(usize, 0), before.morphed);
    try std.testing.expectEqual(@as(usize, 1), after.morphed);
}

test "morph targets: the Grow clip's weights channel drives the same edge" {
    const device = try headless.sharedDevice();
    var dir = try MorphDir.init();
    defer dir.deinit();
    var start = try quadWorld(.{ .clip_time = 0 });
    defer start.deinit();
    var end = try quadWorld(.{ .clip_time = 1 });
    defer end.deinit();
    const first = try render(device, &dir, &start);
    defer allocator.free(first.pixels);
    const last = try render(device, &dir, &end);
    defer allocator.free(last.pixels);
    try std.testing.expect(redAt(first.pixels, math.vec3(0, 1.3, 0)) < 60.0);
    try std.testing.expect(redAt(last.pixels, math.vec3(0, 1.3, 0)) > 150.0);
}

test "morph targets: Lean moves the top edge sideways, the bottom stays" {
    const device = try headless.sharedDevice();
    var dir = try MorphDir.init();
    defer dir.deinit();
    var leaning = try quadWorld(.{ .morph = .{ .weights = .{ 0, 1, 0, 0 } } });
    defer leaning.deinit();
    const frame = try render(device, &dir, &leaning);
    defer allocator.free(frame.pixels);
    // Near the top, just past the rest right edge (x 0.5): covered now.
    try std.testing.expect(redAt(frame.pixels, math.vec3(0.65, 0.95, 0)) > 150.0);
    // Near the bottom, the same x: still outside.
    try std.testing.expect(redAt(frame.pixels, math.vec3(0.65, 0.05, 0)) < 60.0);
}

test "morph targets by name: Grow named in the Morph raises the edge as its index does" {
    const device = try headless.sharedDevice();
    var dir = try MorphDir.init();
    defer dir.deinit();
    var grow = components.Morph{};
    grow.setNamed("Grow=1");
    var grown = try quadWorld(.{ .morph = grow });
    defer grown.deinit();
    const frame = try render(device, &dir, &grown);
    defer allocator.free(frame.pixels);
    try std.testing.expect(redAt(frame.pixels, math.vec3(0, 1.3, 0)) > 150.0);
    try std.testing.expectEqual(@as(usize, 1), frame.morphed);
}

test "morph targets: an entity drawing one part (#Left) morphs that part only, not its sibling" {
    const device = try headless.sharedDevice();
    var dir = try MorphDir.init();
    defer dir.deinit();
    // Both nodes carry the morphed mesh; the entity draws `Left` alone.
    var left = try quadWorld(.{ .mesh = "assets/morph_pair.glb#Left", .morph = .{ .weights = .{ 1, 0, 0, 0 } } });
    defer left.deinit();
    const frame = try render(device, &dir, &left);
    defer allocator.free(frame.pixels);
    // One morphed copy: the part it draws. Before the fix, every morphed
    // primitive of the file got one, drawn or not.
    try std.testing.expectEqual(@as(usize, 1), frame.morphed);
}

test "morph targets: a painted box keeps its colours and its outline whatever its weights are" {
    const device = try headless.sharedDevice();
    var dir = try MorphDir.init();
    defer dir.deinit();
    for ([_]f32{ 0, 1 }) |weight| {
        errdefer std.debug.print("at weight {d}\n", .{weight});
        var painted = try quadWorld(.{
            .mesh = "assets/painted.glb",
            .shader = "assets/paint.wgsl",
            .morph = .{ .weights = .{ weight, 0, 0, 0 } },
            .outline = .{ .width = 32, .color = .{ 0, 1, 0, 1 } },
        });
        defer painted.deinit();
        const frame = try render(device, &dir, &painted);
        defer allocator.free(frame.pixels);
        try std.testing.expectEqual(@as(usize, if (weight == 0) 0 else 1), frame.morphed);
        // Its corners are red on the left and blue on the right, and its front goes from one to
        // the other. Without its paint a mesh is white.
        for ([_]f32{ -0.4, 0.4 }, [_]usize{ 0, 2 }, [_]usize{ 2, 0 }) |x, own, other| {
            const column, const row = pixelOf(math.vec3(x, 0.5, 0.25));
            const pixel = frame.pixels[(row * width + column) * 4 ..][0..4];
            errdefer std.debug.print("{d} m along x: {any}\n", .{ x, pixel });
            try std.testing.expect(@as(i32, pixel[own]) - pixel[other] > 60);
        }
        // Green goes all the way round it, four pixels wide.
        var line: usize = 0;
        for (0..width * height) |index| {
            const pixel = frame.pixels[index * 4 ..][0..4];
            if (pixel[1] > 150 and pixel[0] < 90 and pixel[2] < 90) line += 1;
        }
        errdefer std.debug.print("{d} pixels of its line\n", .{line});
        try std.testing.expect(line > 300);
    }
}
