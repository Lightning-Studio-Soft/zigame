//! **A picture drawn to be measured** (docs/TESTING.md → "Why is it slow?",
//! "GPU time, pass by pass"): a session with its screens, into a target kept
//! from one picture to the next, every pass timed on the graphics card's own
//! clock. `bench --render` and the frame report draw this way, through the
//! headless renderer and through the editor's.
const wgpu = @import("wgpu");
const perf = @import("../harness/perf.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const hud_dvui = @import("hud_dvui.zig");
const lit_ahead = @import("lit_ahead.zig");
const world_renderer = @import("world_renderer.zig");
const frame_costs = @import("frame_costs.zig");
const Camera = @import("../scene/camera/camera.zig").Camera;
const Session = @import("../ops/ops.zig").Session;

const ColorTarget = world_renderer.ColorTarget;

/// Whose renderer draws it, and with what.
pub const Host = struct {
    world: *world_renderer.WorldRenderer,
    /// The layer the game's screens are drawn with. Null: none are.
    overlay: ?*hud_dvui.HudOverlay,
    /// Kept between pictures, so what is measured is a picture's drawing and
    /// not its target's making. The host's to release.
    target: *?ColorTarget,
};

/// Draw `session` from `camera`, then wait for the graphics card, so the time
/// the caller measures is the picture's whole cost (encode, submit, execute)
/// and not its CPU half alone. No readback: a player's window shows a
/// picture, it does not copy 8 MB back each frame.
pub fn draw(host: Host, session: *Session, camera: Camera, width: u32, height: u32) !perf.RenderStats {
    if (host.target.*) |*kept| if (kept.width != width or kept.height != height) {
        kept.deinit();
        host.target.* = null;
    };
    if (host.target.* == null) host.target.* = try ColorTarget.create(host.world.device, width, height);
    const target = &host.target.*.?;
    const outer = session.perfClock();
    const asked = outer.now();
    host.world.pipeline.builder.catchUp();
    lit_ahead.catchUp(&host.world.pipeline);
    const aside = outer.now() - asked;
    const clock = session.workClock();
    const began = clock.now();
    const timers = &host.world.frame_clock;
    timers.begin(host.world.allocator, host.world.device, host.world.queue);
    host.world.work = .{ .clock = clock };
    defer host.world.work = .{};
    host.world.chunk_source = &session.procgen.registry;
    host.world.chunk_stream_on_render = true;
    const settings: rendering_settings.Settings = session.project.manifest().rendering orelse .{};
    const measured = host.world.measured;
    host.world.measured = true;
    defer host.world.measured = measured;
    // Warm the same motion history that will draw this picture.
    host.world.warmScene(&session.world, &session.prefabs, settings, true);
    try host.world.renderWithSettings(&session.world, camera, target, session.sceneClock(), settings);
    if (host.overlay) |live| @import("screen_overlay.zig").draw(session, live, host.world, target.view, width, height);
    timers.end();
    const encoded = clock.now() - began;
    _ = wgpu.wgpuDevicePoll(host.world.device, @intFromBool(true), null);
    timers.finish();
    const stats = host.world.frameStats();
    return .{
        .encode_ns = @intCast(@max(encoded, 0)),
        .aside_ns = @intCast(@max(aside, 0)),
        .made = frame_costs.madeBy(host.world),
        .work = host.world.work.times,
        .gpu = timers.latest(),
        .draw_calls = stats.draw_calls,
        .triangles = stats.triangles,
        .heaviest_entity = stats.heaviest_entity,
        .heaviest_triangles = stats.heaviest_triangles,
        .texture_bytes = stats.texture_bytes,
        .mesh_bytes = stats.mesh_bytes,
        .textures = stats.textures,
        .crowd_meshes = stats.crowd.mesh,
        .crowd_lod_meshes = stats.crowd.lod,
        .crowd_cards = stats.crowd.impostor,
        .crowd_culled = stats.crowd.culled(),
        .crowd_occluded = stats.crowd.occluded,
    };
}

test {
    _ = @import("measured_frame_tests.zig");
    _ = @import("measured_kept_tests.zig");
}
