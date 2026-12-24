//! Tests for the ParticleEmitter component (struct + descriptors only — the
//! simulation lives in `particles/system.zig`, tested there).
const std = @import("std");
const components = @import("mod.zig");

test "ParticleEmitter defaults" {
    const emitter = components.ParticleEmitter{};
    try std.testing.expectEqualStrings("", emitter.getTexture());
    try std.testing.expectEqual(@as(f32, 8.0), emitter.rate);
    try std.testing.expectEqual(@as(u32, 0), emitter.burst);
    try std.testing.expectEqual(components.ParticleShape.point, emitter.shape);
    try std.testing.expectEqual(components.ParticleBlend.alpha, emitter.blend);
    try std.testing.expect(emitter.looping);
    try std.testing.expect(emitter.playing);
    try std.testing.expect(!emitter.local_space);
    try std.testing.expectEqual(@as(u32, 256), emitter.max_particles);
}

test "ParticleEmitter get/set texture" {
    var emitter = components.ParticleEmitter{};
    emitter.setTexture("assets/spark.png");
    try std.testing.expectEqualStrings("assets/spark.png", emitter.getTexture());
}

test "ParticleEmitter set texture truncates at 127 bytes" {
    var emitter = components.ParticleEmitter{};
    const long_name: [200]u8 = @splat('x');
    emitter.setTexture(&long_name);
    try std.testing.expectEqual(@as(u8, 127), emitter.texture_len);
    const expected: [127]u8 = @splat('x');
    try std.testing.expectEqualStrings(&expected, emitter.getTexture());
}

test "particle_emitter_meta describes every field" {
    try std.testing.expectEqualStrings("ParticleEmitter", components.particle_emitter_meta.name);
    try std.testing.expectEqualStrings("Effects", components.particle_emitter_meta.category);
    try std.testing.expectEqual(@as(usize, 41), components.particle_emitter_meta.fields.len);
}
