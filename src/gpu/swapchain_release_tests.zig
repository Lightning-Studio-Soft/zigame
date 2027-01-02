//! **A window frame gives its swapchain image back** (docs/RENDERING.md →
//! "The swapchain").
//!
//! wgpu-native's `wgpuSurfaceGetCurrentTexture` hands the caller a REFERENCE
//! to the swapchain image, to be released after the present. Every window loop
//! — the editor, `zigame run`, a packaged game — took one a frame and released
//! only its view ("the texture belongs to the surface"), so wgpu's registry
//! grew by one texture a frame for as long as the window was open. A person's
//! editor, left open overnight on 2026-10-14, held about two million of them,
//! its preview render had climbed from under a millisecond to 1.4 s, and the
//! editor read 0.6 fps. The headless census tests never saw it: they have no
//! surface. This one opens a real (hidden) window.
const std = @import("std");
const sdl3 = @import("sdl3");
const window_sdl3 = @import("../platform/window_sdl3.zig");
const device_mod = @import("device.zig");
const headless = @import("headless.zig");
const frame_gate = @import("frame_gate.zig");
const bench = @import("../harness/bench.zig");

fn frame(gpu: *device_mod.GpuDevice) void {
    _ = gpu.currentTexture() orelse return;
    gpu.present();
}

test "a window that presents frames keeps the same number of live textures" {
    sdl3.init(.{ .video = true }) catch return error.SkipZigTest;
    // Only the reference taken here; never `sdl3.shutdown()` in a test.
    defer sdl3.quit(.{ .video = true });
    const handle = sdl3.video.Window.init("zigame swapchain test", 64, 64, .{ .hidden = true }) catch return error.SkipZigTest;
    defer handle.deinit();
    var window = window_sdl3.Window{ .handle = handle };
    var gpu = device_mod.GpuDevice.init(&window) catch return error.SkipZigTest;
    defer gpu.deinit();

    // Warm up: the surface's own images are made on the first frames.
    for (0..3) |_| frame(&gpu);
    const guard = headless.CensusGuard.take(gpu.instance);
    for (0..30) |_| frame(&gpu);
    try guard.expectFlat("30 presented window frames");
}

test "a frame that never presents gives its image back when the next one is taken" {
    sdl3.init(.{ .video = true }) catch return error.SkipZigTest;
    defer sdl3.quit(.{ .video = true });
    const handle = sdl3.video.Window.init("zigame swapchain test", 64, 64, .{ .hidden = true }) catch return error.SkipZigTest;
    defer handle.deinit();
    var window = window_sdl3.Window{ .handle = handle };
    var gpu = device_mod.GpuDevice.init(&window) catch return error.SkipZigTest;
    defer gpu.deinit();

    for (0..3) |_| frame(&gpu);
    const guard = headless.CensusGuard.take(gpu.instance);
    // A frame the world could not draw: acquired, then abandoned (the game
    // window's `renderFrame` returns false without presenting).
    for (0..10) |_| {
        _ = gpu.currentTexture() orelse continue;
    }
    frame(&gpu);
    try guard.expectFlat("ten abandoned frames and one presented");
}

test "a surface at its own size is left alone while the graphics card is busy, and set up anew once an idle card gives it nothing for `patience` frames" {
    if (comptime @import("builtin").os.tag.isDarwin()) return error.SkipZigTest;
    sdl3.init(.{ .video = true }) catch return error.SkipZigTest;
    defer sdl3.quit(.{ .video = true });
    const handle = sdl3.video.Window.init("zigame busy card test", 64, 64, .{ .hidden = true }) catch return error.SkipZigTest;
    defer handle.deinit();
    var window = window_sdl3.Window{ .handle = handle };
    var gpu = device_mod.GpuDevice.init(&window) catch return error.SkipZigTest;
    defer gpu.deinit();
    const patience = device_mod.GpuDevice.patience;
    // `resize` forgets the frames without an image when it sets the surface up, and only then.
    gpu.timeouts = patience;
    gpu.resize(gpu.width, gpu.height);
    try std.testing.expectEqual(patience, gpu.timeouts);
    gpu.resize(gpu.width + 1, gpu.height);
    try std.testing.expectEqual(0, gpu.timeouts);
    gpu.timeouts = patience + 1;
    gpu.resize(gpu.width, gpu.height);
    try std.testing.expectEqual(0, gpu.timeouts);
}

test "macOS: a window nobody can see is never asked for a texture, so wgpu-native's per-acquire leak never starts" {
    // wgpu-native's Metal backend leaves one texture object alive for every
    // `Occluded` acquire (an Apple M5, 2026-11-11: +30 over 30 frames of this
    // hidden window). `GpuDevice.mayAcquire` does not ask.
    if (comptime !@import("builtin").os.tag.isDarwin()) return error.SkipZigTest;
    sdl3.init(.{ .video = true }) catch return error.SkipZigTest;
    defer sdl3.quit(.{ .video = true });
    const handle = sdl3.video.Window.init("zigame swapchain test", 64, 64, .{ .hidden = true }) catch return error.SkipZigTest;
    defer handle.deinit();
    var window = window_sdl3.Window{ .handle = handle };
    var gpu = device_mod.GpuDevice.init(&window) catch return error.SkipZigTest;
    defer gpu.deinit();
    const guard = headless.CensusGuard.take(gpu.instance);
    for (0..30) |_| try std.testing.expect(gpu.currentTexture() == null);
    try guard.expectFlat("30 frames of a hidden window");
}

test "Wayland: a hidden window is never asked for a texture, so FIFO acquire never blocks forever" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    sdl3.init(.{ .video = true }) catch return error.SkipZigTest;
    defer sdl3.quit(.{ .video = true });
    const handle = sdl3.video.Window.init("zigame wayland swapchain test", 64, 64, .{ .hidden = true }) catch return error.SkipZigTest;
    defer handle.deinit();
    var window = window_sdl3.Window{ .handle = handle };
    var gpu = device_mod.GpuDevice.init(&window) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (!gpu.wayland_surface) return error.SkipZigTest;
    const guard = headless.CensusGuard.take(gpu.instance);
    for (0..30) |_| try std.testing.expect(gpu.currentTexture() == null);
    try guard.expectFlat("30 frames of a hidden Wayland window");
}

test "Wayland: a window the compositor never draws takes no image after its first frame, and no frame waits past the gate's cap" {
    // An editor on a hidden sway workspace waited forever in the driver's
    // present: SDL called its window neither hidden, minimized nor occluded,
    // and the compositor never said it drew the last frame.
    // A hidden SDL window is never drawn either; forgetting its
    // handle takes SDL's flags out of the question, so only the compositor's
    // word (`frame_gate.zig`, through real frame callbacks) decides.
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    // The hosts' own start: Wayland before X11, which SDL alone would pick
    // on a compositor without the fifo protocol (sway 1.12).
    window_sdl3.startSdl(.{ .video = true }) catch return error.SkipZigTest;
    defer sdl3.quit(.{ .video = true });
    const handle = sdl3.video.Window.init("zigame wayland frame gate test", 64, 64, .{ .hidden = true }) catch return error.SkipZigTest;
    defer handle.deinit();
    var window = window_sdl3.Window{ .handle = handle };
    var gpu = device_mod.GpuDevice.init(&window) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (!gpu.wayland_surface) return error.SkipZigTest;
    try std.testing.expect(gpu.frame_gate.source != null);
    gpu.window_handle = null;

    // The first frame has nothing outstanding: an image, and a present the
    // compositor will never draw.
    try std.testing.expect(gpu.currentTexture() != null);
    gpu.present();
    const io = @import("../util/blocking_io.zig").io();
    const start = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const frames = 5;
    for (0..frames) |_| {
        try std.testing.expect(gpu.currentTexture() == null);
    }
    const waited_ms = @divFloor(std.Io.Timestamp.now(io, .awake).nanoseconds - start, std.time.ns_per_ms);
    try std.testing.expect(gpu.unseen);
    std.debug.print("swapchain: {d} gated frames of a window never drawn took {d} ms\n", .{ frames, waited_ms });
    // Each frame waited about the cap, never forever. At least half the cap
    // holds on any machine (a slow one only waits longer); ten caps a frame is
    // far past any idle machine's late wake-up and far short of waiting for
    // the compositor, so that bound is held only on a clock
    // `bench.clockVerdict` trusts (a frame that waited forever never returns
    // at all, which CI's hang stop names).
    try std.testing.expect(waited_ms >= frames * frame_gate.FrameGate.wait_ms / 2);
    if (bench.clockVerdict().trusted) try std.testing.expect(waited_ms < frames * frame_gate.FrameGate.wait_ms * 10);
}

test "a frame that took an image and drew nothing, and then a new size" {
    sdl3.init(.{ .video = true }) catch return error.SkipZigTest;
    defer sdl3.quit(.{ .video = true });
    const handle = sdl3.video.Window.init("zigame swapchain test", 64, 64, .{ .hidden = true }) catch return error.SkipZigTest;
    defer handle.deinit();
    var window = window_sdl3.Window{ .handle = handle };
    var gpu = device_mod.GpuDevice.init(&window) catch return error.SkipZigTest;
    defer gpu.deinit();
    frame(&gpu);
    // ⚠ wgpu ended the program here: "`SurfaceOutput` must be dropped before a new `Surface` is made".
    if (gpu.currentTexture() == null) return;
    gpu.resize(96, 64);
    try std.testing.expect(gpu.acquired == null and gpu.width == 96);
    frame(&gpu);
}
