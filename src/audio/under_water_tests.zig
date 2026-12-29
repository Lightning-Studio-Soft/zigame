//! Tests for `under_water.zig`: a listener under a water one sees into hears the
//! low tones and hardly the high ones, and in the dry every sample is what it was.
const std = @import("std");
const audio = @import("audio.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const occlusion_tests = @import("occlusion_tests.zig");
const Transform = @import("../math/transform.zig").Transform;

const allocator = std.testing.allocator;
const Block = [800 * 2]f32;

/// The last of a fifth of a second of `clip`, the listener at the origin, with the
/// surface of a water `over` metres above them, or none.
fn hear(fixture: *occlusion_tests.Fixture, clip: []const u8, over: ?f32) !Block {
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var world = World.init(allocator);
    defer world.deinit();
    _ = try occlusion_tests.scene(&world, clip, null);
    if (over) |level| {
        const lake = try world.createNamedEntity("Lake");
        try world.setComponent(lake, Transform, .{ .position = math.vec3(0, level, 0) });
        try world.setComponent(lake, components.Water, .{ .wave_height = 0, .clarity = 4 });
    }
    var block: Block = undefined;
    try occlusion_tests.play(engine, &world, 12, &block);
    return block;
}

test "under water the high tones are gone, and with the head out nothing is changed" {
    var fixture = try occlusion_tests.Fixture.init();
    defer fixture.deinit();
    const rms = occlusion_tests.rms;
    const dry = try hear(&fixture, "assets/high.wav", null);
    const out = try hear(&fixture, "assets/high.wav", -0.3);
    try std.testing.expect(rms(&dry) > 0.05);
    try std.testing.expectEqualSlices(f32, &dry, &out);
    const high = rms(&try hear(&fixture, "assets/high.wav", 1)) / rms(&dry);
    const low = rms(&try hear(&fixture, "assets/low.wav", 1)) / rms(&try hear(&fixture, "assets/low.wav", null));
    errdefer std.debug.print("\n[under water] {d:.3} of a high tone, {d:.3} of a low one\n", .{ high, low });
    try std.testing.expect(high < 0.05);
    try std.testing.expect(low > 0.8);
}
