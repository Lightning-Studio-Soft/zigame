//! The `Environment` → shader packing and the CPU fog: all zero without the
//! component, every field where the shader reads it, and no NaN or infinity
//! ever reaching the GPU.
const std = @import("std");
const uniforms = @import("uniforms.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");

const Environment = components.Environment;
const zero_sh: [9][3]f32 = @splat(.{ 0, 0, 0 });

test "no Environment is all zero bytes: the shader's 'as before' path" {
    const bytes = std.mem.asBytes(&uniforms.disabled);
    for (bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "the defaults: image-based lighting on, an analytic sky, no fog, the tent shadow filter" {
    const packed_value = uniforms.pack(&Environment{}, &zero_sh, 5, false);
    try std.testing.expectEqual(uniforms.sky_kind_analytic, packed_value.sky_zenith[3]);
    try std.testing.expectEqual(@as(f32, 1), packed_value.lighting[0]);
    try std.testing.expectEqual(@as(f32, 1), packed_value.lighting[1]);
    try std.testing.expectEqual(@as(f32, 1), packed_value.lighting[2]);
    try std.testing.expectEqual(@as(f32, 0), packed_value.lighting[3]);
    try std.testing.expectEqual(@as(f32, 0), packed_value.fog_color[3]);
    try std.testing.expectEqual(@as(f32, 5), packed_value.rotation[3]);
    // No yaw on an analytic sky.
    try std.testing.expectEqual(@as(f32, 1), packed_value.rotation[0]);
    try std.testing.expectEqual(@as(f32, 0), packed_value.rotation[1]);
}

test "low shadow quality asks for the single-tap filter" {
    const low = uniforms.pack(&Environment{ .shadow_quality = .low }, &zero_sh, 5, false);
    try std.testing.expectEqual(@as(f32, 1), low.lighting[3]);
    const medium = uniforms.pack(&Environment{ .shadow_quality = .medium }, &zero_sh, 5, false);
    try std.testing.expectEqual(@as(f32, 0), medium.lighting[3]);
}

test "sky_intensity scales the sky and its irradiance, not the fog" {
    var sh = zero_sh;
    sh[0] = .{ 2, 4, 6 };
    const bright = uniforms.pack(&Environment{ .sky_intensity = 3, .zenith_color = .{ 0.1, 0.2, 0.3, 1 }, .fog_color = .{ 0.5, 0.5, 0.5, 1 } }, &sh, 5, false);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), bright.sky_zenith[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), bright.sky_zenith[2], 1e-6);
    try std.testing.expectEqual(@as(f32, 6), bright.sh[0][0]);
    try std.testing.expectEqual(@as(f32, 18), bright.sh[0][2]);
    try std.testing.expectEqual(@as(f32, 0.5), bright.fog_color[0]);
    try std.testing.expectEqual(@as(f32, 3), bright.rotation[2]);
}

test "a colour sky is the same colour at zenith, horizon and ground" {
    const packed_value = uniforms.pack(&Environment{ .sky = .color, .sky_color = .{ 0.9, 0.1, 0.2, 1 } }, &zero_sh, 5, false);
    for ([_][4]f32{ packed_value.sky_zenith, packed_value.sky_horizon, packed_value.sky_ground }) |row| {
        try std.testing.expectApproxEqAbs(@as(f32, 0.9), row[0], 1e-6);
        try std.testing.expectApproxEqAbs(@as(f32, 0.2), row[2], 1e-6);
    }
}

test "an HDRI sky carries its yaw, and one that failed to load draws the gradient" {
    const turned = Environment{ .sky = .hdri, .hdri_rotation = 90 };
    const ready = uniforms.pack(&turned, &zero_sh, 5, true);
    try std.testing.expectEqual(uniforms.sky_kind_hdri, ready.sky_zenith[3]);
    try std.testing.expectApproxEqAbs(@as(f32, 0), ready.rotation[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), ready.rotation[1], 1e-6);
    const missing = uniforms.pack(&turned, &zero_sh, 5, false);
    try std.testing.expectEqual(uniforms.sky_kind_analytic, missing.sky_zenith[3]);
    try std.testing.expectEqual(@as(f32, 1), missing.rotation[0]);
}

test "NaN and infinity never reach the shader" {
    var nasty = Environment{
        .sky_intensity = std.math.nan(f32),
        .ambient_intensity = std.math.inf(f32),
        .reflection_intensity = -std.math.inf(f32),
        .hdri_rotation = std.math.nan(f32),
        .fog = .exponential,
        .fog_density = std.math.inf(f32),
        .fog_start = std.math.nan(f32),
        .fog_height = -std.math.inf(f32),
        .zenith_color = .{ std.math.nan(f32), 1, 1, 1 },
        .sky = .hdri,
    };
    var sh = zero_sh;
    sh[4] = .{ std.math.nan(f32), std.math.inf(f32), 1 };
    const packed_value = uniforms.pack(&nasty, &sh, 5, true);
    const floats: *const [@sizeOf(uniforms.EnvUniforms) / 4]f32 = @ptrCast(&packed_value);
    for (floats) |value| try std.testing.expect(std.math.isFinite(value));
    // A NaN intensity is the no-op 1, not the maximum.
    try std.testing.expectEqual(@as(f32, 1), packed_value.rotation[2]);
    try std.testing.expectEqual(@as(f32, 0.02), packed_value.fog_params[2]);
    nasty.fog = .linear;
    nasty.fog_start = 50;
    nasty.fog_end = 20;
    const backwards = uniforms.pack(&nasty, &sh, 5, true);
    // End before start (which check refuses) still divides by something.
    try std.testing.expect(backwards.fog_params[1] > backwards.fog_params[0]);
}

test "linear fog: clear before the start, complete at the end, halfway between" {
    const packed_value = uniforms.pack(&Environment{ .fog = .linear, .fog_start = 10, .fog_end = 30 }, &zero_sh, 5, false);
    const camera = [3]f32{ 0, 1, 0 };
    try std.testing.expectEqual(@as(f32, 0), uniforms.fogFactor(&packed_value, camera, .{ 0, 1, -5 }));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), uniforms.fogFactor(&packed_value, camera, .{ 0, 1, -20 }), 1e-5);
    try std.testing.expectEqual(@as(f32, 1), uniforms.fogFactor(&packed_value, camera, .{ 0, 1, -300 }));
    // No fog is no fog at any distance.
    const clear = uniforms.pack(&Environment{}, &zero_sh, 5, false);
    try std.testing.expectEqual(@as(f32, 0), uniforms.fogFactor(&clear, camera, .{ 0, 1, -9000 }));
}

test "exponential fog: 1 - e^(-density x distance), thinning with height" {
    const packed_value = uniforms.pack(&Environment{ .fog = .exponential, .fog_density = 0.02 }, &zero_sh, 5, false);
    const camera = [3]f32{ 0, 0, 0 };
    try std.testing.expectApproxEqAbs(@as(f32, 1 - @exp(@as(f32, -3))), uniforms.fogFactor(&packed_value, camera, .{ 0, 0, -150 }), 1e-5);
    try std.testing.expect(uniforms.fogFactor(&packed_value, camera, .{ 0, 0, -10 }) < uniforms.fogFactor(&packed_value, camera, .{ 0, 0, -40 }));

    const layered = uniforms.pack(&Environment{ .fog = .exponential, .fog_density = 0.05, .fog_height = 0, .fog_height_falloff = 0.5 }, &zero_sh, 5, false);
    const eye = [3]f32{ 0, 1, 0 };
    // The same 40 m looking up crosses thinner fog than looking along the ground.
    const level = uniforms.fogFactor(&layered, eye, .{ 0, 1, -40 });
    const upward = uniforms.fogFactor(&layered, eye, .{ 0, 41, 0 });
    try std.testing.expect(upward < level * 0.5);
    // A camera far below the fog's base stays finite.
    const deep = uniforms.fogFactor(&layered, .{ 0, -5000, 0 }, .{ 0, -5000, -10 });
    try std.testing.expect(std.math.isFinite(deep) and deep >= 0 and deep <= 1);
}

test "the colour a component stores is linear radiance: the gradient is read straight through" {
    const gradient = uniforms.gradientOf(&Environment{ .zenith_color = math.vec4(0.1, 0.2, 0.3, 1) });
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), gradient.zenith[1], 1e-6);
}
