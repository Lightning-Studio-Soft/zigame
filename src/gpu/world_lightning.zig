//! What a `WorldRenderer` does about lightning (docs/RENDERING.md →
//! "Lightning"): asks which strike is seen this frame, tells the clouds where
//! it is inside them, and adds its light to what comes from all around, so the
//! land, the haze, the rain and what shines in wet ground light up together.
//! `environment/lightning.zig` says when and where.
const std = @import("std");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const env_uniforms = @import("../environment/uniforms.zig");
const lightning = @import("../environment/lightning.zig");
const sky_clouds = @import("../environment/clouds.zig");
const cloud_cover = @import("../environment/cloud_cover.zig");
const downfall = @import("../environment/downfall.zig");
const world_air = @import("world_air.zig");
const world_renderer = @import("world_renderer.zig");
const WorldRenderer = world_renderer.WorldRenderer;

/// What a whole flash sends out of the cloud over it, and onto the land there.
const in_clouds: f32 = 3.2;
const on_land: f32 = 0.55;
/// Metres from it to where the land has half as much.
const half_way: f32 = 2200;
const color = [3]f32{ 0.74, 0.84, 1 };
/// A bolt is white-hot: brighter than anything around it.
const bolt_color = [3]f32{ 9, 10, 13 };
/// How much brighter a sky shines in things in the most of it: at night it is
/// thousands of times.
const most_shine: f32 = 24;

/// One strike as this frame has it.
pub const Flash = struct {
    /// Where in the clouds, and the ground under it.
    from: [3]f32,
    to: [3]f32,
    light: f32,
    bolt: bool,
    number: u32,

    /// As the drops' pass draws it, or null where it stays in the clouds.
    pub fn asBolt(self: *const Flash) ?downfall.Bolt {
        if (!self.bolt) return null;
        return .{ .from = self.from, .to = self.to, .color = bolt_color, .hides = @min(self.light * 2, 1), .number = self.number };
    }
};

/// The strike to draw, or null. A reflection probe keeps its picture, and no
/// flash belongs in it.
pub fn flashOf(self: *const WorldRenderer, input: *const world_air.Input) ?Flash {
    if (self.capturing) return null;
    const planet = world_renderer.planetOf(input.world, &self.world_matrices);
    const ground: cloud_cover.Ground = if (planet) |found| .{ .centre = found.center, .radius = @max(env_uniforms.finite(found.radius, 1), 1) } else .flat(input.world);
    const eye: [4]f32 = input.camera.position();
    return flashIn(input.world, eye[0..3].*, ground, input.time);
}

fn flashIn(world: *const World, eye: [3]f32, ground: cloud_cover.Ground, seconds: f32) ?Flash {
    const shown = lightning.shown(world, eye, .of(world, ground)) orelse return null;
    const sky = sky_clouds.of(world, seconds) orelse return null;
    const height = sky.bottom + (sky.top - sky.bottom) * 0.3;
    var from: [3]f32 = undefined;
    for (&from, shown.strike.place, shown.strike.up) |*out, place, up| out.* = place + up * height;
    return .{ .from = from, .to = shown.strike.place, .light = shown.light, .bolt = shown.strike.bolt, .number = shown.strike.number };
}

/// Its light into `uniforms`, which hold what the clouds leave of the sky's.
pub fn begin(self: *const WorldRenderer, input: world_air.Input, uniforms: *env_uniforms.EnvUniforms) void {
    const flash = flashOf(self, &input) orelse return;
    const eye: [4]f32 = input.camera.position();
    light(uniforms, &flash, eye[0..3].*);
}

fn light(uniforms: *env_uniforms.EnvUniforms, flash: *const Flash, eye: [3]f32) void {
    uniforms.lightning = .{ flash.from[0], flash.from[1], flash.from[2], flash.light * in_clouds };
    var toward: [3]f32 = undefined;
    for (&toward, flash.from, eye) |*out, there, here| out.* = there - here;
    const far = @sqrt(toward[0] * toward[0] + toward[1] * toward[1] + toward[2] * toward[2]);
    const strong = flash.light * on_land / (1 + (far * far) / (half_way * half_way));
    const before = (uniforms.sh[0][0] + uniforms.sh[0][1] + uniforms.sh[0][2]) / 3 * world_air.mean_of_sh;
    for (0..3) |channel| {
        const added = strong * color[channel];
        // As `sh_irradiance` reads them: from all sides, most from its own.
        uniforms.sh[0][channel] += added / 0.282095;
        const directed = 0.7 * added / 0.488603 / @max(far, 1);
        uniforms.sh[1][channel] += toward[1] * directed;
        uniforms.sh[2][channel] += toward[2] * directed;
        uniforms.sh[3][channel] += toward[0] * directed;
        uniforms.air.ambient[channel] += added;
    }
    uniforms.lighting[2] *= 1 + @min(strong / @max(before, 1e-4), most_shine);
    // Where light probes are asked instead, all that sees the sky has it (`probe_matte`).
    uniforms.probe_flags[3] = strong;
}

test {
    _ = @import("lightning_render_tests.zig");
}

test "a flash lights the land from its side, the nearer the more, and a dark sky changes nothing" {
    var near = env_uniforms.EnvUniforms{ .lighting = .{ 1, 1, 1, 0 } };
    near.sh[0] = .{ 0.1, 0.1, 0.1, 0 };
    var far = near;
    const flash = Flash{ .from = .{ 600, 900, 0 }, .to = .{ 600, 0, 0 }, .light = 1, .bolt = true, .number = 3 };
    light(&near, &flash, .{ 0, 0, 0 });
    light(&far, &flash, .{ -5000, 0, 0 });
    try std.testing.expect(near.sh[0][2] > far.sh[0][2] and far.sh[0][2] > 0.1);
    try std.testing.expect(near.sh[3][0] > 0 and near.sh[1][0] > 0 and near.sh[2][0] == 0);
    try std.testing.expect(near.lighting[2] > 1 and near.lighting[2] <= 1 + most_shine);

    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try std.testing.expectEqual(null, flashIn(&world, .{ 0, 0, 0 }, .{}, 0));
    const entity = try world.createNamedEntity("Weather");
    try world.setComponent(entity, components.Weather, .{ .kind = .storm });
    // Nobody plays yet.
    try std.testing.expectEqual(null, flashIn(&world, .{ 0, 0, 0 }, .{}, 0));
}
