//! The shade where things touch (docs/RENDERING.md → "Bounced light", `light_picture.zig`):
//! it takes only from light that has bounced. How dark it is, against a path traced picture,
//! is in `bounced_light_tests.zig`.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const support = @import("trace_test_support.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const width = 160;
const height = 120;

/// Three posts in a row on a white floor under an even sky: a white one, one without light
/// of its own or others', and a black one that glows.
const Row = struct {
    world: World,
    renderer: world_renderer.WorldRenderer,
    sky: Entity,
    camera: Entity,

    fn create() !*Row {
        const device = try headless.sharedDevice();
        const row = try allocator.create(Row);
        errdefer allocator.destroy(row);
        row.* = .{ .world = .init(allocator), .renderer = .init(allocator, device.device, device.queue), .sky = undefined, .camera = undefined };
        // A software card follows their rays for minutes, and how dark a shade is doesn't hang on how well they know the light.
        if (device.software) row.renderer.bounced.rounds = 1;
        const white = components.MaterialComponent{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 };
        try row.stand(.{ 0, -0.5, 0 }, .{ 30, 1, 30 }, white);
        try row.stand(.{ -1.4, 0.4, 0 }, .{ 0.8, 0.8, 0.8 }, white);
        try row.stand(.{ 0, 0.4, 0 }, .{ 0.8, 0.8, 0.8 }, .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .unlit = true });
        try row.stand(.{ 1.4, 0.4, 0 }, .{ 0.8, 0.8, 0.8 }, .{ .base_color = .{ 0, 0, 0, 1 }, .roughness = 1, .emissive = .{ 0.5, 0.5, 0.5, 1 } });
        // It is out: a scene without a lamp gets a sun from the renderer.
        const lamp = try row.world.createEntity();
        try row.world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(0, 5, 0)));
        try row.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 0 });
        row.sky = try row.world.createEntity();
        row.camera = try row.world.createEntity();
        return row;
    }

    fn destroy(self: *Row) void {
        self.renderer.deinit();
        self.world.deinit();
        allocator.destroy(self);
    }

    fn stand(self: *Row, position: [3]f32, scale: [3]f32, material: components.MaterialComponent) !void {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, Transform, .{ .position = math.vec3(position[0], position[1], position[2]), .rotation = Transform.ident.rotation, .scale = math.vec3(scale[0], scale[1], scale[2]) });
        var renderer = components.MeshRenderer{};
        renderer.setMesh("cube");
        try self.world.setComponent(entity, components.MeshRenderer, renderer);
        try self.world.setComponent(entity, components.MaterialComponent, material);
    }

    fn picture(self: *Row, bounced: components.EnvironmentBouncedLight) ![]u8 {
        const device = try headless.sharedDevice();
        try self.world.setComponent(self.sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.5, 0.5, 0.5, 1 }, .bounced_light = bounced });
        const view = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.6, 4.4), math.vec3(0, 0.3, 0));
        return headless.renderToPixels(allocator, &self.renderer, device.instance, &self.world, view.camera(), width, height, 0, null);
    }
};

/// The green of a pixel, `across` and `down` from 0 to 1.
fn at(picture: []const u8, across: f32, down: f32) i32 {
    const column: usize = @intFromFloat(across * width);
    const row: usize = @intFromFloat(down * height);
    return picture[(row * width + column) * 4 + 1];
}

test "light_contact: a pixel without bounced light keeps what it has, and every one is solid again" {
    const row = try Row.create();
    defer row.destroy();
    const off = try row.picture(.off);
    defer allocator.free(off);
    try expect(row.renderer.light_picture == null);
    const on = try row.picture(.low);
    defer allocator.free(on);
    try expect(row.renderer.light_picture != null);
    // The unlit post to the last value, down to the floor; the one that glows but for the
    // little that its black still mirrors.
    var plain: usize = 0;
    var glows: usize = 0;
    for (0..width * height) |pixel| {
        try expect(on[pixel * 4 + 3] == 255);
        const across = @as(f32, @floatFromInt(pixel % width)) / width;
        const before: i32 = off[pixel * 4 + 1];
        const after: i32 = on[pixel * 4 + 1];
        const is_plain = off[pixel * 4] == off[pixel * 4 + 1] and before == at(off, 0.5, 0.55);
        if (across > 0.45 and across < 0.55 and is_plain) {
            plain += 1;
            try expect(before == after);
        }
        if (across > 0.72 and across < 0.78 and @abs(before - at(off, 0.75, 0.55)) <= 2) {
            glows += 1;
            try expect(@abs(before - after) <= 8);
        }
    }
    errdefer std.debug.print("\n[light contact] {d} pixels unlit, {d} that glow\n", .{ plain, glows });
    try expect(plain > 200 and glows > 100);
}

test "light_contact: as dark in a picture that is tone mapped as it is drawn as in one with light in it still" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const row = try Row.create();
    defer row.destroy();
    const shown = try row.picture(.low);
    defer allocator.free(shown);
    try row.world.setComponent(row.camera, components.CameraComponent, .{ .active = true });
    try row.world.setComponent(row.camera, components.PostProcess, .{});
    const light = try row.picture(.low);
    defer allocator.free(light);
    try support.lab.showPictures("the shade where things touch, both ways", width, height, &.{ shown, light });
    var apart: i32 = 0;
    // Not the unlit post: that one is tone mapped only where the light is still in it.
    for (shown, light, 0..) |one, other, value| {
        const across = @as(f32, @floatFromInt(value / 4 % width)) / width;
        if (across < 0.38 or across > 0.62) apart = @max(apart, @as(i32, @intCast(@abs(@as(i32, one) - other))));
    }
    errdefer std.debug.print("\n[light contact] {d} of 255 apart\n", .{apart});
    try expect(apart <= 6);
}
