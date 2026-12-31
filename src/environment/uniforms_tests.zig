//! The `Environment` → shader packing and the CPU fog: all zero without the
//! component, every field where the shader reads it, and no NaN or infinity
//! ever reaching the GPU.
const std = @import("std");
const uniforms = @import("uniforms.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const zm = @import("zmath");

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

/// The way a pixel at `ndc` looks, as `sky_direction` in `shaders/sky.wgsl` has it.
fn wayOf(inverse: math.Mat, ndc: [2]f32) math.Vec {
    const near = math.mul(math.vec4(ndc[0], ndc[1], 0, 1), inverse);
    const far = math.mul(math.vec4(ndc[0], ndc[1], 1, 1), inverse);
    return math.normalize3(far / math.splat(far[3]) - near / math.splat(near[3]));
}

/// Degrees between two unit vectors that are close to each other.
fn between(one: math.Vec, other: math.Vec) f32 {
    return math.length3(one - other)[0] * (180.0 / std.math.pi);
}

test "a pixel of the sky looks the same way five kilometres from zero as at zero" {
    const near: f32 = 0.1;
    const far: f32 = 60_000;
    const lenses = [_]math.Mat{ math.perspectiveFovRh(math.toRadians(55.0), 16.0 / 9.0, near, far), math.orthographicOffCenterRh(-35, 35, 20, -20, near, far) };
    for (lenses, 0..) |lens, kind| for (0..200) |turn| {
        const angle = std.math.tau * @as(f32, @floatFromInt(turn)) / 200;
        const forward = math.normalize3(math.vec3(@sin(angle), 0.3 * @sin(3 * angle), -@cos(angle)));
        const here = zm.inverse(uniforms.skyProjection(math.lookToRh(math.vec3(3, 2, -5), forward, math.vec3_up), lens));
        const away = zm.inverse(uniforms.skyProjection(math.lookToRh(math.vec3(5003, 2, -5005), forward, math.vec3_up), lens));
        for ([_][2]f32{ .{ 0, 0 }, .{ 0.8, -0.6 }, .{ -0.9, 0.9 } }) |ndc| {
            const off = between(wayOf(here, ndc), wayOf(away, ndc));
            errdefer std.debug.print("[sky] lens {d}, turn {d}, at {d:.1},{d:.1}: {d:.4} degrees apart\n", .{ kind, turn, ndc[0], ndc[1], off });
            try std.testing.expect(off < 0.002);
        }
        const ahead = between(wayOf(away, .{ 0, 0 }), forward);
        errdefer std.debug.print("[sky] lens {d}, turn {d}: {d:.4} degrees from straight ahead\n", .{ kind, turn, ahead });
        try std.testing.expect(ahead < 0.002);
    };
}

/// A field as the shader names it, and where it begins.
const Place = struct { []const u8, usize };

/// A block's fields in their order. A part with fields of its own (`air`, `clouds`) is written out there: `air_grid`.
fn placesOf(comptime Part: type, comptime before: []const u8, comptime from: usize) []const Place {
    var places: []const Place = &.{};
    const fields = @typeInfo(Part).@"struct";
    for (fields.field_names, fields.field_types) |name, Field| {
        const at = from + @offsetOf(Part, name);
        const own = if (std.mem.eql(u8, name, "full_sky")) "sky" else name;
        places = places ++ if (@typeInfo(Field) == .@"struct") placesOf(Field, own ++ "_", at) else &[_]Place{.{ before ++ name, at }};
    }
    return places;
}

test "the shader's environment block has the same fields in the same order at the same places" {
    const places = comptime placesOf(uniforms.EnvUniforms, "", 0);
    const shader = @embedFile("../shaders/scene_uniforms.wgsl");
    const begins = std.mem.indexOf(u8, shader, "struct EnvUniforms {").?;
    var lines = std.mem.tokenizeAny(u8, shader[begins..std.mem.indexOfPos(u8, shader, begins, "\n}").?], "\r\n");
    _ = lines.next();
    var count: usize = 0;
    var at: usize = 0;
    while (lines.next()) |line| {
        const field = std.mem.trim(u8, line[0 .. std.mem.indexOf(u8, line, "//") orelse line.len], " \t,");
        if (field.len == 0) continue;
        errdefer std.debug.print("field {d} of the shader's `EnvUniforms`, {d} bytes in: `{s}`\n", .{ count, at, field });
        const name, const kind = std.mem.cut(u8, field, ": ").?;
        try std.testing.expect(count < places.len);
        try std.testing.expectEqualStrings(places[count][0], name);
        try std.testing.expectEqual(places[count][1], at);
        // Each of these begins at a multiple of 16 bytes, so they lie one after the other.
        at += if (std.mem.eql(u8, kind, "vec4<f32>")) 16 else if (std.mem.eql(u8, kind, "mat4x4<f32>")) 64 else many: {
            const lanes = std.mem.cutPrefix(u8, kind, "array<vec4<f32>, ") orelse return error.KindThisTestDoesNotKnow;
            break :many 16 * try std.fmt.parseInt(usize, std.mem.trimEnd(u8, lanes, ">"), 10);
        };
        count += 1;
    }
    try std.testing.expectEqual(places.len, count);
    try std.testing.expectEqual(@sizeOf(uniforms.EnvUniforms), at);
}
