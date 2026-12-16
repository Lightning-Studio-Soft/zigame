//! What the sky looks like in one direction — the CPU half of the one formula
//! the GPU draws (`shaders/environment.wgsl`'s `sky_gradient` and
//! `equirect_uv`). The image-based lighting is built from THIS function
//! (`ibl.zig`), so a metal sphere reflects exactly the sky the background
//! pass paints behind it; the two must never drift, and
//! `environment_render_tests.zig` probes both sides.
//!
//! Directions are world space, +Y up, -Z forward (the engine's convention).
//! Colours are linear radiance.
const std = @import("std");
const hdr = @import("../image/hdr.zig");

/// Three floats: a direction or an RGB radiance.
pub const Vec3 = [3]f32;

/// The analytic sky: `color` is the gradient with all three colours equal.
pub const Gradient = struct {
    zenith: Vec3,
    horizon: Vec3,
    ground: Vec3,

    /// One colour in every direction.
    pub fn uniform(color: Vec3) Gradient {
        return .{ .zenith = color, .horizon = color, .ground = color };
    }

    /// The sky seen along a direction whose vertical component is `y`
    /// (-1 straight down, 0 the horizon, 1 straight up): the horizon colour
    /// blends to the zenith above and to the ground below, with
    /// `sqrt(|y|)` as the blend — a band that stays bright near eye level
    /// the way a real sky does. `shaders/environment.wgsl`'s `sky_gradient`
    /// is this line for line.
    pub fn at(self: Gradient, y: f32) Vec3 {
        const clamped = std.math.clamp(y, -1.0, 1.0);
        const blend = @sqrt(@abs(clamped));
        const far = if (clamped >= 0) self.zenith else self.ground;
        return .{
            self.horizon[0] + (far[0] - self.horizon[0]) * blend,
            self.horizon[1] + (far[1] - self.horizon[1]) * blend,
            self.horizon[2] + (far[2] - self.horizon[2]) * blend,
        };
    }
};

/// Where `direction` lands on an equirectangular (2:1 latitude-longitude)
/// panorama: `u` runs 0..1 around the vertical axis with -Z (forward) at the
/// centre, `v` 0 straight up to 1 straight down. `direction` need not be
/// normalised.
pub fn equirectUv(direction: Vec3) [2]f32 {
    const length = @sqrt(direction[0] * direction[0] + direction[1] * direction[1] + direction[2] * direction[2]);
    if (!(length > 0)) return .{ 0.5, 0.5 };
    const y = std.math.clamp(direction[1] / length, -1.0, 1.0);
    const u = 0.5 + std.math.atan2(direction[0], -direction[2]) / (2.0 * std.math.pi);
    const v = std.math.acos(y) / std.math.pi;
    return .{ u, v };
}

/// The unit direction a panorama coordinate looks along — `equirectUv`'s
/// inverse.
pub fn directionOfUv(u: f32, v: f32) Vec3 {
    const theta = v * std.math.pi;
    const phi = (u - 0.5) * 2.0 * std.math.pi;
    const sin_theta = @sin(theta);
    return .{ sin_theta * @sin(phi), @cos(theta), -sin_theta * @cos(phi) };
}

/// The panorama-space direction for a world-space one when the panorama is
/// turned `yaw` radians about +Y: what the sky shows at `direction` is what
/// the file holds at the returned direction. `cos_yaw`/`sin_yaw` are what the
/// shader receives (`EnvUniforms.rotation.xy`).
pub fn unrotate(direction: Vec3, cos_yaw: f32, sin_yaw: f32) Vec3 {
    return .{
        cos_yaw * direction[0] - sin_yaw * direction[2],
        direction[1],
        sin_yaw * direction[0] + cos_yaw * direction[2],
    };
}

/// A float RGB panorama, rows top (straight up) to bottom (straight down).
pub const Panorama = struct {
    width: u32,
    height: u32,
    /// Three floats per texel, row-major.
    rgb: []f32,

    /// One texel, clamped to the image; `x` wraps (the panorama is a loop).
    pub fn texel(self: *const Panorama, x: i64, y: i64) Vec3 {
        const width: i64 = self.width;
        const height: i64 = self.height;
        const column: usize = @intCast(@mod(x, width));
        const row: usize = @intCast(std.math.clamp(y, 0, height - 1));
        const index = (row * self.width + column) * 3;
        return .{ self.rgb[index], self.rgb[index + 1], self.rgb[index + 2] };
    }

    /// Bilinear sample at a panorama coordinate (`u` repeats, `v` clamps) —
    /// what the GPU's sampler does with `Repeat`/`ClampToEdge`.
    pub fn sample(self: *const Panorama, u: f32, v: f32) Vec3 {
        const x = u * @as(f32, @floatFromInt(self.width)) - 0.5;
        const y = v * @as(f32, @floatFromInt(self.height)) - 0.5;
        const x0 = @floor(x);
        const y0 = @floor(y);
        const fx = x - x0;
        const fy = y - y0;
        const column: i64 = if (std.math.isFinite(x0)) @intFromFloat(std.math.clamp(x0, -1.0e9, 1.0e9)) else 0;
        const row: i64 = if (std.math.isFinite(y0)) @intFromFloat(std.math.clamp(y0, -1.0e9, 1.0e9)) else 0;
        const a = self.texel(column, row);
        const b = self.texel(column + 1, row);
        const c = self.texel(column, row + 1);
        const d = self.texel(column + 1, row + 1);
        var out: Vec3 = undefined;
        for (0..3) |channel| {
            const top = a[channel] + (b[channel] - a[channel]) * fx;
            const bottom = c[channel] + (d[channel] - c[channel]) * fx;
            out[channel] = top + (bottom - top) * fy;
        }
        return out;
    }

    /// The sky along `direction` (panorama space).
    pub fn along(self: *const Panorama, direction: Vec3) Vec3 {
        const uv = equirectUv(direction);
        return self.sample(uv[0], uv[1]);
    }

    /// View a decoded `.hdr` as a panorama (no copy).
    pub fn fromHdr(image: *const hdr.Image) Panorama {
        return .{ .width = image.width, .height = image.height, .rgb = image.pixels };
    }
};

test {
    _ = @import("sky_tests.zig");
}
