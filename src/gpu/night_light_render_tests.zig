//! `NightLight`, drawn: by day a lamp's light and glow are not there at all, by
//! night they are the lamp as it was made, and between it is dimmer.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const reference_picture = @import("reference_picture.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;

const allocator = std.testing.allocator;
const size: u32 = 96;

const Street = struct {
    device: *headless.HeadlessDevice,
    renderer: world_renderer.WorldRenderer,
    world: World,
    sky: Entity,
    lamp: Entity,

    fn init() !Street {
        const device = headless.sharedDevice() catch return error.SkipZigTest;
        var world = World.init(allocator);
        errdefer world.deinit();
        const sky = try world.createNamedEntity("Sky");
        try world.setComponent(sky, components.Environment, .{ .sky = .atmosphere, .time_of_day = 12 });
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, Transform, .ident);
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2, .cast_shadows = false });
        const floor = try world.createNamedEntity("Floor");
        try world.setComponent(floor, Transform, Transform.ident.withScale(20).translate(.{ 0, -10, 0, 0 }));
        var cube = components.MeshRenderer{};
        cube.setMesh("cube");
        cube.setMaterial("white");
        try world.setComponent(floor, components.MeshRenderer, cube);
        const lamp = try world.createNamedEntity("Lamp");
        try world.setComponent(lamp, Transform, Transform.ident.withScale(0.5).translate(.{ 0, 1.5, 0, 0 }));
        try world.setComponent(lamp, components.MeshRenderer, cube);
        var street = Street{ .device = device, .renderer = .init(allocator, device.device, device.queue), .world = world, .sky = sky, .lamp = lamp };
        try street.burn(8);
        return street;
    }

    fn deinit(self: *Street) void {
        self.renderer.deinit();
        self.world.deinit();
    }

    /// The lamp as its maker has it, `strength` strong.
    fn burn(self: *Street, strength: f32) !void {
        try self.world.setComponent(self.lamp, components.LightComponent, .{ .kind = .point, .intensity = strength, .range = 8, .cast_shadows = false });
        try self.world.setComponent(self.lamp, components.MaterialComponent, .{ .emissive = .{ 1, 0.7, 0.3, 1 }, .emissive_strength = strength / 8 });
    }

    fn picture(self: *Street, hour: f32) ![]u8 {
        self.world.getComponentMut(self.sky, components.Environment).?.time_of_day = hour;
        var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 2, 5, 1 }, .{ 0, 1, 0, 1 });
        return headless.renderToPixels(allocator, &self.renderer, self.device.instance, &self.world, camera.camera(), size, size, 0, null);
    }
};

fn red(pixels: []const u8) u64 {
    var sum: u64 = 0;
    for (pixels, 0..) |value, index| if (index % 4 == 0) {
        sum += value;
    };
    return sum;
}

test "a lamp with a NightLight is off at noon, itself at midnight, and dimmer at dusk" {
    var street = try Street.init();
    defer street.deinit();
    const always_noon = try street.picture(12);
    defer allocator.free(always_noon);
    const always_night = try street.picture(0);
    defer allocator.free(always_night);
    const always_dusk = try street.picture(18);
    defer allocator.free(always_dusk);

    // From five degrees up to five under: half way at 18:00.
    try street.world.setComponent(street.lamp, components.NightLight, .{ .sun_below = 5, .fade = 10, .spread = 0 });
    const noon = try street.picture(12);
    defer allocator.free(noon);
    const lights_by_day = street.renderer.builder.lights.items.len;
    const night = try street.picture(0);
    defer allocator.free(night);
    const dusk = try street.picture(18);
    defer allocator.free(dusk);

    try street.burn(0);
    const without = try street.picture(12);
    defer allocator.free(without);
    const dark_dusk = try street.picture(18);
    defer allocator.free(dark_dusk);
    std.debug.print("a lamp's red: noon {d} of {d}, dusk {d} between {d} and {d}\n", .{ red(noon), red(always_noon), red(dusk), red(dark_dusk), red(always_dusk) });

    try reference_picture.expectSame(without, noon);
    try std.testing.expectEqual(@as(usize, 1), lights_by_day);
    try reference_picture.expectSame(always_night, night);
    try std.testing.expect(red(always_noon) > red(noon));
    try std.testing.expect(red(dusk) > red(dark_dusk) and red(dusk) < red(always_dusk));
}
