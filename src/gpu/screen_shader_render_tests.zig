//! Screen shaders through the same device and renderer as a screenshot.
const std = @import("std");
const first_use = @import("first_use_render_tests.zig");
const gpu_errors = @import("gpu_errors.zig");
const log = @import("../util/log.zig");
const Slow = @import("slow_compiler_fixture.zig").Slow;
const headless = @import("headless.zig");
const pipeline_share = @import("pipeline_share.zig");
const meanwhile = @import("meanwhile.zig");
const world_renderer = @import("world_renderer.zig");
const pixelAt = @import("render_test_support.zig").pixelAt;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const testing = std.testing;
const allocator = testing.allocator;
const path = "assets/shaders/look.wgsl";
const width = 160;
const height = 96;

const Rig = struct {
    device: *headless.HeadlessDevice,
    renderer: world_renderer.WorldRenderer,
    folder: testing.TmpDir,
    world: World,
    camera: Entity,

    fn init(self: *Rig) !void {
        self.device = try headless.sharedDevice();
        self.renderer = .init(allocator, self.device.device, self.device.queue);
        self.folder = testing.tmpDir(.{});
        self.world = .init(allocator);
        errdefer self.deinit();
        try self.folder.dir.createDirPath(testing.io, "assets/shaders");
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.folder.dir.realPath(testing.io, &buffer);
        self.renderer.setAssetRoot(buffer[0..length]);
        self.renderer.setInstance(self.device.instance);
        self.camera = try self.world.createNamedEntity("Lens");
        try self.world.setComponent(self.camera, components.CameraComponent, .{});
        try self.world.setComponent(self.camera, components.PostProcess, .{});
        const box = try self.world.createNamedEntity("Box");
        try self.world.setComponent(box, Transform, Transform.ident);
        var mesh: components.MeshRenderer = .{};
        mesh.setMesh("cube");
        mesh.setMaterial("red");
        try self.world.setComponent(box, components.MeshRenderer, mesh);
    }

    fn deinit(self: *Rig) void {
        self.world.deinit();
        self.renderer.deinit();
        self.folder.cleanup();
    }

    fn shader(self: *Rig, source: []const u8) !void {
        try self.folder.dir.writeFile(testing.io, .{ .sub_path = path, .data = source });
        self.renderer.invalidateAsset(path);
    }

    fn look(self: *Rig, params: components.PostProcess) !void {
        var chosen = params;
        chosen.setShader(path);
        try self.world.setComponent(self.camera, components.PostProcess, chosen);
    }

    fn render(self: *Rig, scale: f32) ![]u8 {
        const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 3), math.vec3(0, 0, 0));
        return headless.renderToPixelsWithSettings(allocator, &self.renderer, self.device.instance, &self.world, camera.camera(), width, height, 0.75, null, .{
            .resolution = if (scale == 1) null else .{ .scale = scale },
        });
    }
};

test "screen shader reads the shown picture, the sky and the front of a cube in metres" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.shader(
        \\fn screen(in: Screen) -> vec3<f32> {
        \\    if (in.sky) { return vec3f(in.time, -in.ray.z, length(in.normal)); }
        \\    let near = abs(in.distance - 2.5) < 0.03 && abs(in.world_position.z - 0.5) < 0.03;
        \\    let same = distance(screen_color(in.uv), in.color) < 0.01 && abs(screen_distance(in.uv) - in.distance) < 0.01;
        \\    return vec3f(select(0.0, 1.0, near && same), screen_normal(in.uv).z, in.pixel_size.x * 80.0);
        \\}
    );
    try rig.look(.{});
    for ([_]f32{ 1, 0.5 }) |scale| {
        const pixels = try rig.render(scale);
        defer allocator.free(pixels);
        try testing.expectEqual(0, rig.renderer.custom_failures);
        const sky = pixelAt(pixels, width, 1, 1);
        try testing.expect(sky[0] == 191 and sky[1] > 110 and sky[2] == 0);
        const center = pixelAt(pixels, width, width / 2, height / 2);
        try testing.expect(center[0] == 255 and center[1] > 250 and center[2] >= 127 and center[2] <= 128);
    }
}

test "screen shader runs before or after the tone curve with live values and repeating pictures" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const png = @import("../image/png.zig");
    const first = try png.encodeRgba(allocator, 2, 1, &.{ 255, 0, 0, 255, 0, 0, 0, 255 });
    defer allocator.free(first);
    const second = try png.encodeRgba(allocator, 2, 1, &.{ 0, 0, 0, 255, 0, 255, 0, 255 });
    defer allocator.free(second);
    try rig.folder.dir.writeFile(testing.io, .{ .sub_path = "assets/first.png", .data = first });
    try rig.folder.dir.writeFile(testing.io, .{ .sub_path = "assets/second.png", .data = second });
    try rig.shader(
        \\fn screen(in: Screen) -> vec3f {
        \\    let a = textureSampleLevel(shader_texture1, shader_sampler, vec2f(1.25, 0.5), 0.0);
        \\    let b = textureSampleLevel(shader_texture2, shader_sampler, vec2f(-0.25, 0.5), 0.0);
        \\    return vec3f(a.r * in.values[0], b.g * in.values[15], a.g + b.r);
        \\}
    );
    var look: components.PostProcess = .{ .fxaa = true, .tonemap = .none, .exposure = 1, .shader_value_count = 16 };
    const one = "assets/first.png";
    const two = "assets/second.png";
    @memcpy(look.shader_texture1[0..one.len], one);
    look.shader_texture1_len = one.len;
    @memcpy(look.shader_texture2[0..two.len], two);
    look.shader_texture2_len = two.len;
    look.shader_values[0].value = 0.25;
    look.shader_values[15].value = 0.5;
    try rig.look(look);
    const shown = try rig.render(1);
    defer allocator.free(shown);
    const display = pixelAt(shown, width, 4, 4);
    try testing.expect(@abs(@as(i32, display[0]) - 64) <= 1 and @abs(@as(i32, display[1]) - 128) <= 1 and display[2] == 0);
    look.shader_stage = .before_tonemap;
    try rig.look(look);
    const linear = try rig.render(0.5);
    defer allocator.free(linear);
    const after = pixelAt(linear, width, 4, 4);
    try testing.expect(@abs(@as(i32, after[0]) - 186) <= 1 and after[1] == 255 and after[2] == 0);
    look.shader_values[0].value = 0;
    try rig.look(look);
    const updated = try rig.render(1);
    defer allocator.free(updated);
    try testing.expectEqual(0, pixelAt(updated, width, 4, 4)[0]);
    try testing.expectEqual(0, rig.renderer.custom_failures);
}

test "screen shader waits, reports a broken line once, reloads and leaves other cameras byte identical" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const params: components.PostProcess = .{ .film_grain = 0.1, .fxaa = true };
    try rig.world.setComponent(rig.camera, components.PostProcess, params);
    const before = try rig.render(1);
    defer allocator.free(before);
    try testing.expect(rig.renderer.screen_shaders.layout == null);
    try rig.shader("fn screen(in: Screen) -> vec3f {\n  return mystery(in.color);\n}\n");
    try rig.look(params);
    rig.renderer.shaders_unheard = true;
    const pending = try rig.render(1);
    defer allocator.free(pending);
    try testing.expectEqualSlices(u8, before, pending);
    try testing.expectEqual(0, rig.renderer.custom_failures);
    var buffer: [1024]u8 = undefined;
    _ = log.last.take(&buffer);
    rig.renderer.shaders_unheard = false;
    for (0..2) |frame| {
        const broken = try rig.render(1);
        defer allocator.free(broken);
        try testing.expectEqualSlices(u8, before, broken);
        try testing.expectEqual(1, rig.renderer.custom_failures);
        const line = log.last.take(&buffer);
        if (frame == 0) {
            try testing.expect(std.mem.startsWith(u8, line, path ++ ":2: "));
            try testing.expect(std.mem.indexOfScalar(u8, line, '\n') == null);
        } else try testing.expectEqual(0, line.len);
    }
    try rig.shader("fn screen(in: Screen) -> vec3f { return vec3f(0.1, 0.9, 0.4); }");
    const repaired = try rig.render(1);
    defer allocator.free(repaired);
    try testing.expect(pixelAt(repaired, width, 5, 5)[1] > 215);
    const other = try rig.world.createNamedEntity("Cut");
    try rig.world.setComponent(other, components.CameraComponent, .{ .priority = 1 });
    try rig.world.setComponent(other, components.PostProcess, params);
    const cut = try rig.render(1);
    defer allocator.free(cut);
    try testing.expectEqualSlices(u8, before, cut);
    try testing.expectEqual(1, rig.renderer.custom_failures);
}

test "screen shader identity is byte exact after grading and before FXAA" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const params: components.PostProcess = .{ .exposure = 1, .vignette = 0.3, .fxaa = true };
    try rig.world.setComponent(rig.camera, components.PostProcess, params);
    const before = try rig.render(1);
    defer allocator.free(before);
    try rig.shader("fn screen(in: Screen) -> vec3f { return in.color; }");
    try rig.look(params);
    const after = try rig.render(1);
    defer allocator.free(after);
    try testing.expectEqualSlices(u8, before, after);
    try testing.expectEqual(0, rig.renderer.custom_failures);
}

test "a screen shader that only the graphics driver refuses leaves the picture alone, the first one too, and says why once" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const before = try rig.render(1);
    defer allocator.free(before);
    // The module compiles, and no pipeline of it: nobody says how strong.
    try rig.shader("override strength: f32;\nfn screen(in: Screen) -> vec3f { return in.color * strength; }");
    try rig.look(.{});
    const dropped = gpu_errors.droppedSubmits();
    var buffer: [1024]u8 = undefined;
    _ = log.last.take(&buffer);
    for ([_]bool{ true, false }) |is_first| {
        const after = try rig.render(1);
        defer allocator.free(after);
        try testing.expectEqualSlices(u8, before, after);
        const line = log.last.take(&buffer);
        try testing.expectEqual(is_first, std.mem.indexOf(u8, line, "strength") != null and std.mem.startsWith(u8, line, path));
    }
    try testing.expectEqual(1, rig.renderer.custom_failures);
    try testing.expectEqual(dropped, gpu_errors.droppedSubmits());
}

test "film grain is as strong with a screen shader as without one" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const params: components.PostProcess = .{ .film_grain = 0.6 };
    try rig.world.setComponent(rig.camera, components.PostProcess, params);
    const before = try rig.render(1);
    defer allocator.free(before);
    try rig.shader("fn screen(in: Screen) -> vec3f { return in.color; }");
    try rig.look(params);
    const after = try rig.render(1);
    defer allocator.free(after);
    var furthest: u8 = 0;
    for (before, after) |one, other| furthest = @max(furthest, @max(one, other) - @min(one, other));
    // The picture it reads has 256 steps already, and they are wide in the dark.
    errdefer std.debug.print("the furthest is {d} away\n", .{furthest});
    try testing.expect(furthest <= 10);
}

test "screen shader keeps a receding floor level across output pixels at half scale" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const floor = try rig.world.createNamedEntity("Floor");
    try rig.world.setComponent(floor, Transform, .{ .position = math.vec3(0, -1, 0), .scale = math.vec3(100, 1, 100) });
    var mesh: components.MeshRenderer = .{};
    mesh.setMesh("plane");
    try rig.world.setComponent(floor, components.MeshRenderer, mesh);
    try rig.shader(
        \\fn screen(in: Screen) -> vec3f {
        \\    return vec3f(select(0.0, 1.0, abs(in.world_position.y + 1.0) < 0.001));
        \\}
    );
    try rig.look(.{});
    const pixels = try rig.render(0.5);
    defer allocator.free(pixels);
    // Every pair on this scan down the screen shares a single depth texel.
    // Repeating the centre's distance puts the two sides above and below the floor.
    for (58..86) |row| {
        try testing.expectEqual(255, pixelAt(pixels, width, 20, @intCast(row))[0]);
    }
}

test "screen shader: water lies where it is, kilometres from the world's middle" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const sea = try rig.world.createNamedEntity("Sea");
    try rig.world.setComponent(sea, Transform, .{ .position = math.vec3(7498, 189.7, 2077) });
    try rig.world.setComponent(sea, components.Water, .{ .size = .{ 4000, 4000, 0, 0 }, .resolution = 2, .wave_height = 0, .clarity = 3, .chop = 0, .wetness = 0 });
    // Green where its place is right to a finger's breadth, near and a hundred metres off.
    try rig.shader(
        \\fn screen(in: Screen) -> vec3f {
        \\    let right = !in.sky && abs(in.world_position.y - 189.7) < 0.03;
        \\    return vec3f(select(1.0, 0.0, right), select(0.0, 1.0, right), 0.0);
        \\}
    );
    try rig.look(.{});
    var camera = world_renderer.EntityCamera.lookingAt(math.vec3(7498, 210.3, 2077), math.vec3(7458, 189.7, 2080));
    camera.near = 0.1;
    camera.far = 100000;
    const pixels = try headless.renderToPixelsWithSettings(allocator, &rig.renderer, rig.device.instance, &rig.world, camera.camera(), width, height, 0.75, null, .{});
    defer allocator.free(pixels);
    var wrong: usize = 0;
    for (height / 3..height) |y| for (0..width) |x| {
        if (pixels[(y * width + x) * 4 + 1] < 255) wrong += 1;
    };
    errdefer std.debug.print("\n[screen shader] {d} pixels of the water lie somewhere else\n", .{wrong});
    try testing.expectEqual(0, wrong);
}

fn tint(window: *first_use.Window, stage: components.post_process_mod.ShaderStage) !void {
    try window.slab.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/tint.wgsl", .data = "fn screen(in: Screen) -> vec3f { return vec3f(1.0, in.color.g, 0.0); }" });
    const eye = try window.slab.world.createNamedEntity("Lens");
    try window.slab.world.setComponent(eye, components.CameraComponent, .{ .active = true });
    var look: components.PostProcess = .{ .shader_stage = stage };
    look.setShader("assets/tint.wgsl");
    try window.slab.world.setComponent(eye, components.PostProcess, look);
}

test "a window goes on without a screen shader that a slow driver compiles, and has it when it is there" {
    var window: first_use.Window = undefined;
    try window.initOn(false);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    try window.settle();
    Slow.begin();
    defer Slow.end();
    // A script names it in the middle of the game.
    try tint(&window, .after_tonemap);
    for (0..3) |_| try window.frame();
    const without = try window.shown();
    defer without.deinit();
    try testing.expect(!Slow.on_the_window.load(.monotonic));
    try testing.expectEqual(0, renderer.custom_failures);
    try testing.expect(!isTinted(without));
    try testing.expect(try Slow.hasBegun());
    Slow.end();
    const tinted = for (0..4000) |_| {
        try window.frame();
        const now = try window.shown();
        defer now.deinit();
        if (isTinted(now)) break true;
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    } else false;
    try testing.expect(tinted);
    // Just the one that is shown was made.
    try testing.expectEqual(1, Slow.begun.load(.monotonic));
    const shown = try window.shown();
    defer shown.deinit();
    const still = try window.still();
    defer still.deinit();
    try testing.expect(shown.furthest(still) <= 1);
}

test "a scene's first frame has its screen shader, and a compiler that never ends holds up neither the scene nor its end" {
    for ([_]bool{ false, true }) |ends_never| {
        var window: first_use.Window = undefined;
        try window.initOn(false);
        var is_there = true;
        defer if (is_there) window.deinit();
        try tint(&window, .before_tonemap);
        if (ends_never) Slow.begin();
        defer if (ends_never) Slow.end();
        window.slab.renderer.screen_shaders.first_frame_ms = if (ends_never) 20 else 60_000;
        try window.frame();
        const first = try window.shown();
        defer first.deinit();
        try testing.expectEqual(!ends_never, isTinted(first));
        // The renderer goes, and the compiler is at work still.
        window.deinit();
        is_there = false;
    }
}

/// The scene is gray, and the shader leaves no blue. The tone curve bends what comes before it.
fn isTinted(shot: first_use.Shot) bool {
    return shot.pixels[0] > 150 and shot.pixels[2] < 50;
}

test "a screen shader whose loop would never end gives a picture" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // The step comes to nothing, as in a ray march that has met a wall.
    try rig.shader(
        \\fn screen(in: Screen) -> vec3f {
        \\    var along = 0.0;
        \\    while (along < 1.0) { for (var i = 0; i < 64; i++) { along += in.color.r * 0.0; } }
        \\    loop { along += 0.0; }
        \\    return vec3f(along, 1.0, 0.0);
        \\}
    );
    try rig.look(.{});
    const pixels = try rig.render(1);
    defer allocator.free(pixels);
    try testing.expectEqualSlices(u8, &.{ 0, 255, 0 }, pixels[0..3]);
    try testing.expectEqual(0, rig.renderer.custom_failures);
}

/// How often somebody who waits for the compiler looked up.
var looks: u32 = 0;

fn lookUp() void {
    looks += 1;
}

test "a compiler that never ends holds up one whole picture, and none after it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    Slow.begin();
    defer Slow.end();
    try rig.shader("fn screen(in: Screen) -> vec3f { return vec3f(1.0, in.color.g, 0.0); }");
    try rig.look(.{});
    const shaders = &rig.renderer.screen_shaders;
    shaders.whole_picture_ms = 300;
    // Whoever can take the picture later is told to.
    try testing.expect(shaders.isMaking(&rig.renderer, &rig.world));
    const before = meanwhile.hook;
    meanwhile.hook = &lookUp;
    defer meanwhile.hook = before;
    for ([_]bool{ true, false, false }) |waits| {
        looks = 0;
        const pixels = try rig.render(1);
        defer allocator.free(pixels);
        try testing.expectEqual(waits, looks > 0);
        try testing.expect(pixels[2] != 0);
    }
    try testing.expect(!shaders.isMaking(&rig.renderer, &rig.world));
    try testing.expectEqual(0, rig.renderer.custom_failures);
    Slow.end();
    // It ended after all: the next picture has it.
    const has_it = for (0..4000) |_| {
        const pixels = try rig.render(1);
        defer allocator.free(pixels);
        if (pixels[2] == 0) break true;
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    } else false;
    try testing.expect(has_it);
}
