//! The window's wgpu surface, per platform — the parts that are pure enough to
//! check on a machine that is not the platform. The Metal branch (macOS) is
//! written against SDL's `SDL_Metal_CreateView` / `SDL_Metal_GetLayer` and
//! wgpu's `WGPUSurfaceSourceMetalLayer`; nothing here can make a real Metal
//! surface, so what is checked is (1) that the comptime switch sends macOS,
//! and only macOS, down the Metal route; (2) the chained struct wgpu reads —
//! its `sType`, its empty `next`, SDL's layer passed through untouched, and
//! the descriptor pointing at it; (3) who owns the view when a step fails,
//! through stand-ins for SDL and wgpu; and (4) against the real SDL on this
//! machine, that the branch compiles, links and fails cleanly where SDL has
//! no Metal. docs/RENDERING.md -> "The surface, per platform".
const std = @import("std");
const builtin = @import("builtin");
const sdl3 = @import("sdl3");
const wgpu = @import("wgpu");
const window_sdl3 = @import("window_sdl3.zig");
const window_test_support = @import("window_test_support.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A pointer's address, 0 for null: a missing pointer then fails an
/// `expectEqual` with numbers instead of panicking the whole test binary.
fn addressOf(pointer: anytype) usize {
    return if (pointer) |present| @intFromPtr(present) else 0;
}

test "macOS takes the Metal layer route and every other desktop keeps the window's native handles" {
    try expectEqual(window_sdl3.SurfaceRoute.metal_layer, window_sdl3.surfaceRoute(.macos));
    try expectEqual(window_sdl3.SurfaceRoute.window_handles, window_sdl3.surfaceRoute(.windows));
    try expectEqual(window_sdl3.SurfaceRoute.window_handles, window_sdl3.surfaceRoute(.linux));
    // This build's own route and window flag follow the target: on the
    // Windows and Linux machines the suite runs on, neither changes — the
    // editor's and a game's window are created exactly as before.
    try expectEqual(window_sdl3.surfaceRoute(builtin.os.tag), window_sdl3.surface_route);
    try expectEqual(builtin.os.tag == .macos, window_sdl3.metal_window);
}

test "the Metal source is webgpu.h's SurfaceSourceMetalLayer, ends the chain and carries SDL's layer as it is" {
    var layer_storage: u8 = 0;
    const layer: *anyopaque = &layer_storage;
    const source = window_sdl3.metalLayerSource(layer);
    // webgpu.h: `WGPUSType_SurfaceSourceMetalLayer = 0x00000004`.
    try expectEqual(@as(c_int, 4), wgpu.WGPUSType_SurfaceSourceMetalLayer);
    try expectEqual(@as(@TypeOf(source.chain.sType), @intCast(wgpu.WGPUSType_SurfaceSourceMetalLayer)), source.chain.sType);
    try expect(source.chain.next == null);
    try expectEqual(@intFromPtr(layer), addressOf(source.layer));
}

test "the translated Metal source has webgpu.h's layout: the chain, then the layer pointer" {
    // `{ WGPUChainedStruct chain; void *layer; }`, the chain being a pointer and
    // a 32-bit enum: no `alignas`, so translate-c may own it — held here anyway,
    // since wgpu-native reads it on a platform no test runs on.
    const Source = wgpu.WGPUSurfaceSourceMetalLayer;
    try expectEqual(@as(usize, 0), @offsetOf(Source, "chain"));
    try expectEqual(2 * @sizeOf(usize), @offsetOf(Source, "layer"));
    try expectEqual(3 * @sizeOf(usize), @sizeOf(Source));
}

/// Stands in for SDL (the view and its layer) and for wgpu (the surface), and
/// writes down what the Metal branch asked of each — the descriptor as wgpu
/// would read it at the moment of the call.
const FakeMetal = struct {
    view: ?*anyopaque,
    layer: ?*anyopaque,
    surface: wgpu.WGPUSurface,
    views_made: usize = 0,
    layers_asked: usize = 0,
    views_destroyed: usize = 0,
    destroyed_view: ?*anyopaque = null,
    surfaces_asked: usize = 0,
    seen_stype: ?c_int = null,
    seen_next_is_null: bool = false,
    seen_layer: ?*anyopaque = null,
    seen_label: [16]u8 = @splat(0),
    seen_label_len: usize = 0,

    pub fn createView(self: *FakeMetal) ?*anyopaque {
        self.views_made += 1;
        return self.view;
    }

    pub fn layerOf(self: *FakeMetal, view: *anyopaque) ?*anyopaque {
        self.layers_asked += 1;
        std.debug.assert(addressOf(self.view) == @intFromPtr(view));
        return self.layer;
    }

    pub fn destroyView(self: *FakeMetal, view: *anyopaque) void {
        self.views_destroyed += 1;
        self.destroyed_view = view;
    }

    pub fn createSurface(self: *FakeMetal, descriptor: *const wgpu.WGPUSurfaceDescriptor) wgpu.WGPUSurface {
        self.surfaces_asked += 1;
        const label = descriptor.label.data[0..descriptor.label.length];
        @memcpy(self.seen_label[0..label.len], label);
        self.seen_label_len = label.len;
        const first: ?*const wgpu.WGPUChainedStruct = descriptor.nextInChain;
        const chain = first orelse return self.surface;
        self.seen_stype = @intCast(chain.sType);
        self.seen_next_is_null = chain.next == null;
        if (chain.sType == wgpu.WGPUSType_SurfaceSourceMetalLayer) {
            const source: *const wgpu.WGPUSurfaceSourceMetalLayer = @fieldParentPtr("chain", chain);
            self.seen_layer = source.layer;
        }
        return self.surface;
    }
};

test "the Metal branch hands wgpu SDL's layer through the descriptor and keeps the view for the surface" {
    var view_storage: u8 = 0;
    var layer_storage: u8 = 0;
    var surface_storage: u8 = 0;
    var fake = FakeMetal{
        .view = &view_storage,
        .layer = &layer_storage,
        .surface = @ptrCast(&surface_storage),
    };
    const made = window_sdl3.buildMetalSurface(&fake) orelse return error.TestExpectedSurface;

    try expectEqual(@as(usize, 1), fake.surfaces_asked);
    try expectEqual(@as(?c_int, wgpu.WGPUSType_SurfaceSourceMetalLayer), fake.seen_stype);
    try expect(fake.seen_next_is_null);
    try expectEqual(@intFromPtr(&layer_storage), addressOf(fake.seen_layer));
    try expectEqualStrings("metal", fake.seen_label[0..fake.seen_label_len]);
    try expectEqual(@intFromPtr(&surface_storage), addressOf(made.surface));
    // The view is the surface's now: destroyed after it, never here.
    try expectEqual(@intFromPtr(&view_storage), addressOf(made.view.metal));
    try expectEqual(@as(usize, 0), fake.views_destroyed);
}

test "a window SDL cannot make a Metal view for gets no surface and nothing to destroy" {
    var surface_storage: u8 = 0;
    var fake = FakeMetal{ .view = null, .layer = null, .surface = @ptrCast(&surface_storage) };
    try expect(window_sdl3.buildMetalSurface(&fake) == null);
    try expectEqual(@as(usize, 1), fake.views_made);
    try expectEqual(@as(usize, 0), fake.layers_asked);
    try expectEqual(@as(usize, 0), fake.surfaces_asked);
    try expectEqual(@as(usize, 0), fake.views_destroyed);
}

test "a Metal view with no layer is destroyed again before the window is left without a surface" {
    var view_storage: u8 = 0;
    var surface_storage: u8 = 0;
    var fake = FakeMetal{ .view = &view_storage, .layer = null, .surface = @ptrCast(&surface_storage) };
    try expect(window_sdl3.buildMetalSurface(&fake) == null);
    try expectEqual(@as(usize, 0), fake.surfaces_asked);
    try expectEqual(@as(usize, 1), fake.views_destroyed);
    try expectEqual(@intFromPtr(&view_storage), addressOf(fake.destroyed_view));
}

test "when wgpu refuses the Metal layer the view is destroyed and no surface is reported" {
    var view_storage: u8 = 0;
    var layer_storage: u8 = 0;
    var fake = FakeMetal{ .view = &view_storage, .layer = &layer_storage, .surface = null };
    try expect(window_sdl3.buildMetalSurface(&fake) == null);
    try expectEqual(@as(usize, 1), fake.surfaces_asked);
    try expectEqual(@as(usize, 1), fake.views_destroyed);
    try expectEqual(@intFromPtr(&view_storage), addressOf(fake.destroyed_view));
}

test "a surface with no Metal view destroys nothing" {
    var view: window_sdl3.SurfaceView = .{};
    view.destroy();
    try expect(view.metal == null);
}

test "a test of a real window steps aside for SDL's offscreen and dummy drivers alone" {
    for ([_][]const u8{ "offscreen", "dummy" }) |driver| try expect(window_test_support.isWindowless(driver));
    for ([_]?[]const u8{ "cocoa", "windows", "x11", "wayland", null }) |driver| try expect(!window_test_support.isWindowless(driver));
}

test "off macOS the surface still comes from the window's own handles and carries no view" {
    if (comptime window_sdl3.surface_route != .window_handles) return error.SkipZigTest;
    sdl3.init(.{ .video = true }) catch return error.SkipZigTest;
    defer sdl3.quit(.{ .video = true });
    try window_test_support.needRealWindow("native window handles");
    const handle = sdl3.video.Window.init("zigame surface test", 64, 64, .{ .hidden = true }) catch return error.SkipZigTest;
    defer handle.deinit();
    var window = window_sdl3.Window{ .handle = handle };
    const instance = wgpu.wgpuCreateInstance(&.{}) orelse return error.SkipZigTest;
    defer wgpu.wgpuInstanceRelease(instance);

    var made = window_sdl3.createWgpuSurface(instance, &window) orelse return error.TestExpectedSurface;
    defer made.view.destroy();
    try expect(made.surface != null);
    wgpu.wgpuSurfaceRelease(made.surface);
    try expect(made.view.metal == null);
    try expect(!handle.getFlags().metal);
}

test "the real Metal branch compiles and links here, and on a system without Metal leaves the window as it was" {
    if (comptime window_sdl3.surface_route == .metal_layer) return error.SkipZigTest; // a Mac makes a real view
    sdl3.init(.{ .video = true }) catch return error.SkipZigTest;
    // Only the reference taken here; never `sdl3.shutdown()` in a test
    // (platform/gamepad_tests.zig says why).
    defer sdl3.quit(.{ .video = true });
    const handle = sdl3.video.Window.init("zigame metal test", 64, 64, .{ .hidden = true }) catch return error.SkipZigTest;
    defer handle.deinit();
    var window = window_sdl3.Window{ .handle = handle };

    // SDL's own answer on a video driver with no Metal is no view — before it
    // touches the window's flags — so the branch reports no surface and never
    // reaches wgpu (a null instance proves it: it is never used).
    try expect(window_sdl3.createMetalSurface(null, &window) == null);
    try expect(!handle.getFlags().metal);
}

test "startSdl prefers Wayland over X11 on Linux for every host when SDL_VIDEODRIVER is unset" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    // A driver named in the environment wins over the hint (CI's software-GPU jobs name
    // `offscreen`), so the test takes both of SDL's names for it out while it runs.
    const hidden = [_]HiddenVariable{ try .hide("SDL_VIDEO_DRIVER"), try .hide("SDL_VIDEODRIVER") };
    defer for (hidden) |variable| variable.restore();
    sdl3.hints.reset(.video_driver) catch {};
    defer sdl3.hints.reset(.video_driver) catch {};
    window_sdl3.startSdl(.{ .video = true }) catch |err| switch (err) {
        else => {},
    };
    defer sdl3.quit(.{ .video = true });
    const driver_hint = sdl3.hints.get(.video_driver) orelse return error.ExpectedVideoDriverHint;
    try std.testing.expectEqualStrings("wayland,x11", driver_hint);
}

test "a command without a window stays out of the Mac's Dock, a window's program does not" {
    try expect(window_sdl3.staysInBackground(.{ .video = true }, false));
    try expect(!window_sdl3.staysInBackground(.{ .video = true, .events = true }, false));
    // The editor's HUD starts video a second time, inside a program with a window.
    try expect(!window_sdl3.staysInBackground(.{ .video = true }, true));
    try expect(!window_sdl3.staysInBackground(.{ .gamepad = true }, false));

    if (sdl3.wasInit(.{ .video = true }).video) return;
    if (std.c.getenv("SDL_MAC_BACKGROUND_APP") != null) return;
    sdl3.hints.reset(.mac_background_app) catch {};
    defer sdl3.hints.reset(.mac_background_app) catch {};
    window_sdl3.startSdl(.{ .video = true }) catch return error.SkipZigTest;
    defer sdl3.quit(.{ .video = true });
    try std.testing.expectEqualStrings("1", sdl3.hints.get(.mac_background_app) orelse return error.NoHint);
}

test "startSdl without events leaves SIGINT and SIGTERM as they were, so Ctrl+C stops `zigame mcp`" {
    // `zigame mcp` (and every headless host) starts SDL's video for the HUD
    // overlay and never reads SDL's event queue. SDL's own handlers would turn
    // Ctrl+C and TERM into a quit event nobody reads, and the server would
    // go on answering after the person pressed Ctrl+C.
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const posix = std.posix;
    var int_before: posix.Sigaction = undefined;
    var term_before: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &int_before);
    posix.sigaction(.TERM, null, &term_before);
    window_sdl3.startSdl(.{ .video = true }) catch return error.SkipZigTest;
    defer sdl3.quit(.{ .video = true });
    var int_after: posix.Sigaction = undefined;
    var term_after: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &int_after);
    posix.sigaction(.TERM, null, &term_after);
    try expectEqual(@intFromPtr(int_before.handler.handler), @intFromPtr(int_after.handler.handler));
    try expectEqual(@intFromPtr(term_before.handler.handler), @intFromPtr(term_after.handler.handler));
}

test "the swapchain is the window's own pixels whatever scale was detected at start, so a display going from 175 % to 100 % does not draw the editor in a corner" {
    // The first-hour walk (2026-12-05, F4, `F-scale-change-corner.png`):
    // `swaymsg output … scale 1` under a window opened at 1.75. SDL then
    // reports pixels == window units, and the swapchain was sized window x the
    // 1.75 detected at START, while dvui's backend draws into
    // `getSizeInPixels()` — so the whole editor sat in the top-left 57 % of a
    // swapchain 1.75 times too big. It is what moving the window from a
    // Retina display to an external monitor does.
    const Window = window_sdl3.Window;
    const units: window_sdl3.FramebufferSize = .{ .width = 1280, .height = 800 };
    for ([_]f32{ 1, 1.25, 1.75, 2 }) |stale_scale| {
        // At 100 % the pixels are the units, whatever was detected before.
        try expectEqual(units, Window.framebufferFor(units, units, stale_scale));
        // A HiDPI framebuffer is its own pixels.
        const hidpi: window_sdl3.FramebufferSize = .{ .width = 2240, .height = 1400 };
        try expectEqual(hidpi, Window.framebufferFor(hidpi, units, stale_scale));
    }
}

/// A variable taken out of SDL's own copy of the environment, which is what a hint yields to
/// (libc's copy is not read again once SDL has started), and put back as it was.
const HiddenVariable = struct {
    name: [:0]const u8,
    value: ?[:0]u8,

    fn hide(name: [:0]const u8) !HiddenVariable {
        const environment = try sdl3.getEnvironment();
        const value = if (environment.getVariable(name)) |found| try std.testing.allocator.dupeSentinel(u8, found, 0) else null;
        errdefer if (value) |copy| std.testing.allocator.free(copy);
        try environment.unsetVariable(name);
        return .{ .name = name, .value = value };
    }

    fn restore(self: HiddenVariable) void {
        const value = self.value orelse return;
        defer std.testing.allocator.free(value);
        const environment = sdl3.getEnvironment() catch return;
        environment.setVariable(self.name, value, true) catch {};
    }
};

test "a variable hidden from SDL for a test is gone while hidden and back after, as it was" {
    const environment = try sdl3.getEnvironment();
    const name = "ZIGAME_HIDDEN_VARIABLE_TEST";
    try environment.setVariable(name, "offscreen", true);
    defer environment.unsetVariable(name) catch {};
    const hidden = try HiddenVariable.hide(name);
    try expect(environment.getVariable(name) == null);
    hidden.restore();
    try expectEqualStrings("offscreen", environment.getVariable(name) orelse return error.NotRestored);

    try environment.unsetVariable(name);
    const absent = try HiddenVariable.hide(name);
    absent.restore();
    try expect(environment.getVariable(name) == null);
}
