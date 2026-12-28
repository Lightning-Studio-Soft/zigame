//! Screen shaders through the same device and renderer as a screenshot.
const std = @import("std");
const headless = @import("headless.zig");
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
    const log = @import("../util/log.zig");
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
