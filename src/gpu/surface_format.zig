//! **Which format a window's swapchain is configured in, and how a frame gets
//! there** — the one rule every host that presents to a real surface follows
//! (the editor, `zigame run`, a packaged game; docs/RENDERING.md → "The
//! swapchain").
//!
//! A host draws with pipelines built for ONE colour format, and wgpu refuses a
//! pass whose attachment has another: a validation error that wgpu-native's
//! default handler turns into an abort. A surface offers what its driver
//! offers — D3D12 and Vulkan on Windows give `RGBA8Unorm` and `BGRA8Unorm`,
//! Metal and Mesa's Vulkan drivers on X11/Wayland give **`BGRA8` only**, and a
//! surface may offer nothing but sRGB formats. `zigame run` used to assume
//! `RGBA8Unorm` and a packaged game aborted on the Phase 15 Linux run
//! (llvmpipe offered `[Bgra8UnormSrgb, Bgra8Unorm]`). So a host never assumes:
//! it asks `choose` with the formats it can draw straight into and gets a plan.
//!
//! - **`direct`** — the surface is configured in one of those formats and the
//!   frame is drawn into the swapchain itself, exactly as before.
//! - **`present_pass`** — the frame is drawn into an offscreen `RGBA8Unorm`
//!   target (`offscreen_format`, the world renderer's own) and one full-screen
//!   pass copies it into the surface (`gpu/surface_present.zig`). A non-sRGB
//!   `BGRA8Unorm`/`RGBA8Unorm` is preferred; when the surface offers only an
//!   sRGB format the pass DECODES first (`decode_srgb`), so the hardware's
//!   encode on write gives back the display-referred values the frame holds
//!   and nothing is gamma'd twice.
//!
//! Pure — no wgpu import — so the choice runs in the fast `zig build test`. The
//! numbers are webgpu.h's `WGPUTextureFormat` values, asserted against the
//! binding in `gpu/surface_present.zig`.
const std = @import("std");

/// A `WGPUTextureFormat` value: webgpu.h's numbering, and its C enum's type,
/// so a surface's capability list is a slice of these as it comes.
pub const Format = c_uint;

pub const rgba8_unorm: Format = 22;
pub const rgba8_unorm_srgb: Format = 23;
pub const bgra8_unorm: Format = 27;
pub const bgra8_unorm_srgb: Format = 28;

/// What a frame is drawn in when it cannot be drawn in the surface's format:
/// `world_renderer.target_format`, display-referred (docs/RENDERING.md).
pub const offscreen_format: Format = rgba8_unorm;

/// The format `choose` assumes when the surface would not say what it offers:
/// the one every desktop backend has (and what the editor always configured).
pub const assumed_format: Format = bgra8_unorm;

/// What the world renderer draws into — `zigame run` and a packaged game.
pub const world_direct = [_]Format{rgba8_unorm};

/// What the editor's dvui renderer can be built for, in preference order.
/// dvui has no format of its own (it is created with whatever the swapchain
/// is), so either 8-bit non-sRGB order goes straight to the screen; BGRA first
/// because it is what the editor has always used.
pub const ui_direct = [_]Format{ bgra8_unorm, rgba8_unorm };

/// How a frame reaches the surface.
pub const Route = enum {
    /// Drawn into the swapchain texture itself.
    direct,
    /// Drawn offscreen in `offscreen_format`, then copied by one full-screen pass.
    present_pass,
};

/// The answer: what to configure and how to draw.
pub const Plan = struct {
    /// The format the surface is configured with.
    surface_format: Format,
    route: Route,
    /// Present pass only: the surface is sRGB, so the pass decodes the frame
    /// to linear and the hardware's encode on write restores it.
    decode_srgb: bool = false,

    /// The format every pipeline that draws the frame must be built for — the
    /// world renderer, the HUD and the screens, the editor's dvui renderer.
    pub fn renderFormat(self: Plan) Format {
        return switch (self.route) {
            .direct => self.surface_format,
            .present_pass => offscreen_format,
        };
    }
};

/// Pick the surface's format and route from the formats it `offered` and the
/// ones this host can draw `direct`ly into (in preference order). An empty
/// `offered` means the surface would not say; `assumed_format` stands in.
pub fn choose(offered: []const Format, direct: []const Format) Plan {
    const known: []const Format = if (offered.len == 0) &.{assumed_format} else offered;
    for (direct) |format| {
        if (contains(known, format)) return .{ .surface_format = format, .route = .direct };
    }
    for ([_]Format{ bgra8_unorm, rgba8_unorm }) |format| {
        if (contains(known, format)) return .{ .surface_format = format, .route = .present_pass };
    }
    for ([_]Format{ bgra8_unorm_srgb, rgba8_unorm_srgb }) |format| {
        if (contains(known, format)) return .{ .surface_format = format, .route = .present_pass, .decode_srgb = true };
    }
    // Neither 8-bit order at all (a 10-bit or half-float surface): the pass
    // writes unorm values into it as they are.
    return .{ .surface_format = known[0], .route = .present_pass };
}

/// A format's webgpu.h name, for the log line a host writes at start-up.
pub fn name(format: Format) []const u8 {
    return switch (format) {
        rgba8_unorm => "RGBA8Unorm",
        rgba8_unorm_srgb => "RGBA8UnormSrgb",
        bgra8_unorm => "BGRA8Unorm",
        bgra8_unorm_srgb => "BGRA8UnormSrgb",
        else => "another format",
    };
}

fn contains(formats: []const Format, wanted: Format) bool {
    return std.mem.indexOfScalar(Format, formats, wanted) != null;
}

test {
    _ = @import("surface_format_tests.zig");
}
