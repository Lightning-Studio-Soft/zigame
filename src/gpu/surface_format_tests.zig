//! The swapchain format rule (`surface_format.choose`), over the format lists
//! real surfaces offer. The GPU half — that each route presents the same
//! pixels — is `gpu/surface_present_tests.zig` and
//! `runtime/standalone_surface_tests.zig`.
const std = @import("std");
const surface_format = @import("surface_format.zig");

const Plan = surface_format.Plan;
const choose = surface_format.choose;
const world = &surface_format.world_direct;
const ui = &surface_format.ui_direct;
const rgba = surface_format.rgba8_unorm;
const rgba_srgb = surface_format.rgba8_unorm_srgb;
const bgra = surface_format.bgra8_unorm;
const bgra_srgb = surface_format.bgra8_unorm_srgb;
/// webgpu.h's `RGB10A2Unorm` and `RGBA16Float`: what a 10-bit or HDR surface adds.
const rgb10a2: surface_format.Format = 30;
const rgba16float: surface_format.Format = 40;

fn expectPlan(expected: Plan, actual: Plan) !void {
    try std.testing.expectEqual(expected.surface_format, actual.surface_format);
    try std.testing.expectEqual(expected.route, actual.route);
    try std.testing.expectEqual(expected.decode_srgb, actual.decode_srgb);
}

test "a BGRA-only surface (Mesa's Vulkan, the Phase 15 Linux run) presents the world through the pass, in non-sRGB BGRA8" {
    // llvmpipe under Xvfb offered exactly these two, sRGB first. `zigame run`
    // used to keep `BGRA8Unorm` and draw its RGBA8 pipelines straight into it.
    const plan = choose(&.{ bgra_srgb, bgra }, world);
    try expectPlan(.{ .surface_format = bgra, .route = .present_pass }, plan);
    // Everything that draws the frame is built for the world's own format.
    try std.testing.expectEqual(rgba, plan.renderFormat());
    // Listed the other way round, the sRGB format still does not win.
    try expectPlan(plan, choose(&.{ bgra, bgra_srgb }, world));
}

test "a surface that offers RGBA8Unorm takes the world straight into the swapchain" {
    // Windows' D3D12 and Vulkan: the route every packaged game took until now.
    const windows = [_]surface_format.Format{ bgra, bgra_srgb, rgba, rgba_srgb, rgba16float, rgb10a2 };
    const plan = choose(&windows, world);
    try expectPlan(.{ .surface_format = rgba, .route = .direct }, plan);
    try std.testing.expectEqual(rgba, plan.renderFormat());
    try expectPlan(plan, choose(&.{ rgba, bgra_srgb }, world));
}

test "an sRGB-only surface is presented through the pass with a decode, so nothing is gamma'd twice" {
    const plan = choose(&.{bgra_srgb}, world);
    try expectPlan(.{ .surface_format = bgra_srgb, .route = .present_pass, .decode_srgb = true }, plan);
    try std.testing.expectEqual(rgba, plan.renderFormat());
    try expectPlan(.{ .surface_format = rgba_srgb, .route = .present_pass, .decode_srgb = true }, choose(&.{rgba_srgb}, world));
    // The editor too: dvui cannot draw into an sRGB target without washing out.
    try expectPlan(.{ .surface_format = bgra_srgb, .route = .present_pass, .decode_srgb = true }, choose(&.{ rgba16float, bgra_srgb }, ui));
}

test "Metal's list has no RGBA8 at all, so a game there takes the pass too" {
    try expectPlan(.{ .surface_format = bgra, .route = .present_pass }, choose(&.{ bgra, bgra_srgb, rgba16float, rgb10a2 }, world));
}

test "the editor keeps BGRA8Unorm straight into the swapchain wherever it is offered" {
    try expectPlan(.{ .surface_format = bgra, .route = .direct }, choose(&.{ bgra_srgb, bgra }, ui));
    try expectPlan(.{ .surface_format = bgra, .route = .direct }, choose(&.{ rgba, bgra, bgra_srgb }, ui));
    // A surface with RGBA8 only (wgpu's GL backend): the editor used to
    // configure BGRA8Unorm regardless — a validation error at configure.
    const gl = choose(&.{ rgba, rgba_srgb }, ui);
    try expectPlan(.{ .surface_format = rgba, .route = .direct }, gl);
    try std.testing.expectEqual(rgba, gl.renderFormat());
}

test "a surface that will not say what it offers is assumed to offer BGRA8Unorm" {
    try expectPlan(.{ .surface_format = bgra, .route = .present_pass }, choose(&.{}, world));
    try expectPlan(.{ .surface_format = bgra, .route = .direct }, choose(&.{}, ui));
}

test "a surface with no 8-bit format still gets a present pass into what it has" {
    try expectPlan(.{ .surface_format = rgb10a2, .route = .present_pass }, choose(&.{ rgb10a2, rgba16float }, world));
}

test "a format's name is webgpu.h's, for the start-up log line" {
    try std.testing.expectEqualStrings("BGRA8Unorm", surface_format.name(bgra));
    try std.testing.expectEqualStrings("RGBA8UnormSrgb", surface_format.name(rgba_srgb));
    try std.testing.expectEqualStrings("another format", surface_format.name(rgb10a2));
}
