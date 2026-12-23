/// Platform windowing via SDL3.
/// Provides window creation, event polling, hit-test CSD, and wgpu surface bridge.
const std = @import("std");
const builtin = @import("builtin");
const sdl3 = @import("sdl3");
const wgpu = @import("wgpu");
const corner_radius = @import("corner_radius.zig");
const macos_window = @import("macos_window.zig");
const close_request = @import("close_request.zig");
const libc_environ = @import("../util/libc_environ.zig");

/// Where a window's wgpu surface comes from (docs/RENDERING.md -> "The
/// surface, per platform").
pub const SurfaceRoute = enum {
    /// Windows, Wayland and X11: the native handles SDL publishes in the
    /// window's properties (an HWND, a `wl_surface`, an X11 window).
    window_handles,
    /// macOS: nothing wgpu can draw into exists until SDL makes it — a
    /// `CAMetalLayer`-backed view attached to the window
    /// (`SDL_Metal_CreateView`), whose layer wgpu wraps.
    metal_layer,
};

/// The route for an operating system.
pub fn surfaceRoute(os: std.Target.Os.Tag) SurfaceRoute {
    return switch (os) {
        .macos => .metal_layer,
        else => .window_handles,
    };
}

/// This build's route: comptime, so the Metal branch of `createWgpuSurface`
/// is not even analysed where it cannot run.
pub const surface_route = surfaceRoute(builtin.os.tag);

/// Whether a host creates its window with `SDL_WINDOW_METAL` — exactly where
/// the surface is a Metal layer. SDL fails `SDL_CreateWindow` when the flag
/// names a system without Metal, so it is never set anywhere else.
pub const metal_window = surface_route == .metal_layer;

pub const FramebufferSize = struct {
    width: u32,
    height: u32,
};

/// A rectangle in physical framebuffer pixels (what dvui reports for widgets).
pub const PixelRect = struct { x: f32, y: f32, w: f32, h: f32 };

/// A rectangle in SDL window coordinates (what the hit-test callback receives).
const WindowRect = struct {
    x: c_int,
    y: c_int,
    w: c_int,
    h: c_int,

    fn contains(self: WindowRect, px: c_int, py: c_int) bool {
        return px >= self.x and py >= self.y and px < self.x + self.w and py < self.y + self.h;
    }
};

/// Client-side decoration geometry for the hit-test callback, in SDL window
/// coordinates. The shell updates it every frame from the dvui layout
/// (`Window.setTitleBar`) so the OS drag strip follows the drawn title bar and
/// the window-control buttons keep receiving clicks.
const DragRegions = struct {
    /// Everything above this (and below the resize border) drags the window.
    titlebar_height: c_int = 38,
    /// Invisible resize border along every edge.
    resize_border: c_int = 6,
    /// Interactive rects inside the title bar (window controls, agent picker).
    exclusions: [max_exclusions]WindowRect = undefined,
    exclusion_count: usize = 0,

    const max_exclusions = 4;
};

/// The one window's regions; the SDL hit-test callback carries no user data here.
var drag_regions: DragRegions = .{};

/// Start SDL's subsystems: the one door every host goes through, the editor's
/// window, the game window, the headless renderer's hidden windows and the
/// gamepads alike. On Linux it first detaches libc's environment from the array
/// std counted at start-up, because SDL's Wayland backend clears
/// `XDG_ACTIVATION_TOKEN` when it shows a window (util/libc_environ.zig). A
/// bare `sdl3.init` anywhere else fails `libc_environ_tests`' scan.
///
/// On Linux it also asks for Wayland before X11, for every host: SDL on its
/// own picks X11 (Xwayland) on a compositor without the fifo protocol, which
/// is what the game window did on a person's COSMIC desktop while the editor
/// (which set this hint itself) drew on Wayland. `SDL_VIDEODRIVER` in the
/// environment still wins, as a normal-priority hint always yields to it.
///
/// A host that asks for no `.events` (the headless renderer and the HUD
/// overlay in `zigame mcp`, `screenshot`, `play`) never reads SDL's event
/// queue, so SDL must not catch SIGINT and SIGTERM there: its handlers turn
/// them into a quit event nobody reads, and `zigame mcp` went on serving
/// after Ctrl+C. A host with a window asks for `.events` and keeps them.
/// On macOS such a host is a background app too (`staysInBackground`): SDL
/// otherwise makes any program that starts its video a regular one, and
/// `zigame bench` or `mcp` put an icon in the person's Dock.
pub fn startSdl(flags: sdl3.InitFlags) !void {
    libc_environ.detach();
    if (comptime builtin.os.tag == .linux) {
        if (flags.video) sdl3.hints.set(.video_driver, "wayland,x11") catch {};
    }
    sdl3.hints.set(.no_signal_handlers, if (flags.events) "0" else "1") catch {};
    if (staysInBackground(flags, sdl3.wasInit(.{ .video = true }).video)) sdl3.hints.set(.mac_background_app, "1") catch {};
    try sdl3.init(flags);
}

/// Whether the program `flags` starts SDL for shows no window of its own. A
/// host that already runs SDL's video (the editor, when its HUD starts) has
/// said what it is.
pub fn staysInBackground(flags: sdl3.InitFlags, video_runs: bool) bool {
    return flags.video and !flags.events and !video_runs;
}

/// Whether the editor's window asks for a transparent surface: borderless, on
/// Linux, under SDL's Wayland driver (`Window.transparent`).
pub fn transparentSurface(os: std.Target.Os.Tag, os_frame: bool, video_driver: ?[]const u8) bool {
    if (os != .linux or os_frame) return false;
    return std.mem.eql(u8, video_driver orelse return false, "wayland");
}

/// Whether the OS draws the window's close, minimise and zoom buttons (macOS,
/// at the top left) instead of the shell's title bar (`macos_window.zig`).
pub const native_window_buttons = macos_window.available;

/// Where AppKit put the window buttons (`Window.nativeButtons`).
pub const NativeButtons = macos_window.Buttons;

/// The `NSWindow` behind an SDL window, on macOS.
fn nsWindow(window: sdl3.video.Window) ?*anyopaque {
    const props = window.getProperties() catch return null;
    const cocoa = props.cocoa_window orelse return null;
    return cocoa.value;
}

pub const Window = struct {
    handle: sdl3.video.Window,
    maximized: bool = false,
    content_scale: f32 = 1.0,
    /// macOS: the title bar is AppKit's, made invisible but for its buttons.
    native_title_bar: bool = false,
    /// macOS: the frame the window last stood still at (`macos_window.Keeper`).
    native_keeper: macos_window.Keeper = .{},
    /// **The surface shows nothing where the app draws nothing** (docs/RENDERING.md
    /// -> "The window's corners"): asked for at creation where the compositor
    /// honours a surface's alpha (Wayland), kept by `GpuDevice` only when the
    /// swapchain offers premultiplied alpha. The editor then clears every frame
    /// to transparent and its frame's round corners are the window's own; without
    /// it they are square (`title_bar.edgeOf`).
    transparent: bool = false,
    /// `setCompositorCornerRadius` has run.
    compositor_corner_radius_set: bool = false,

    pub fn init(width: u32, height: u32, title: [:0]const u8) !Window {
        // SDL clears XDG_ACTIVATION_TOKEN when it shows this window; libc must do
        // that to a copy, never to the array std counted (`startSdl`, which also
        // prefers Wayland over X11 on Linux).
        try startSdl(.{ .video = true, .events = true });

        // Client-side decorations (the shell draws its own title bar). ZIGAME_BORDERED=1
        // keeps the OS frame: on Windows a borderless swapchain window scans out
        // directly and GDI screen captures of it come back black, so screenshot-based
        // verification runs bordered.
        //
        // On macOS too, as far as SDL knows; AppKit's title bar is then added on
        // top and made invisible but for the three window buttons, which only
        // AppKit draws (`macos_window.zig`): the shell's bar leaves them room.
        const os_frame = std.c.getenv("ZIGAME_BORDERED") != null;
        // A borderless window on Wayland is transparent where the app draws
        // nothing: outside its frame's round corners. Without the flag SDL
        // declares the whole surface opaque and a compositor may ignore the
        // alpha. X11 shows alpha only under a compositing manager, so there
        // the window stays opaque and its corners square.
        const transparent = transparentSurface(builtin.os.tag, os_frame, sdl3.video.getCurrentDriverName());
        const window = try sdl3.video.Window.init(title, width, height, .{
            .borderless = !os_frame,
            .resizable = true,
            .high_pixel_density = true,
            .metal = metal_window,
            .transparent = transparent,
        });

        // Set up hit-test for custom titlebar (CSD)
        try window.setHitTest(void, &hitTestCallback, null);
        const native_title_bar = native_window_buttons and !os_frame;
        if (native_title_bar) if (nsWindow(window)) |ns_window| macos_window.adoptTitleBar(ns_window);

        // Detect content scale — try multiple methods
        const scale = detectContentScale(window);

        // Log display scale and sizes
        const fb_pixels = try window.getSizeInPixels();
        const win_size = try window.getSize();
        std.log.info("SDL3: scale={d:.2} fb={d}x{d} win={d}x{d}", .{
            scale, fb_pixels[0], fb_pixels[1], win_size[0], win_size[1],
        });

        return .{ .handle = window, .content_scale = scale, .native_title_bar = native_title_bar, .transparent = transparent };
    }

    /// Tell cosmic-comp the radius of the window's corners, in logical pixels,
    /// so the edge it draws around the window follows the app's own (0: square).
    /// After `GpuDevice` has settled `transparent`, and once per window: each
    /// request makes a protocol object that lives as long as the window, so a
    /// later call does nothing. Nothing off Wayland or on a compositor without
    /// `cosmic_corner_radius_manager_v1`.
    pub fn setCompositorCornerRadius(self: *Window, radius: u32) void {
        if (self.compositor_corner_radius_set) return;
        self.compositor_corner_radius_set = true;
        // Linux/Wayland only: the helper dlopens libwayland-client, which does not
        // exist elsewhere and must not even be analysed on Windows/macOS.
        if (comptime builtin.os.tag != .linux) return;
        const props = self.handle.getProperties() catch return;
        const display = props.wayland_display orelse return;
        const toplevel = props.wayland_xdg_toplevel orelse return;
        const surface = props.wayland_surface orelse return;
        _ = corner_radius.setCornerRadius(display.value.?, toplevel.value.?, surface.value.?, radius);
    }

    /// True while the window fills its display in full screen.
    pub fn isFullscreen(self: *Window) bool {
        return self.handle.getFlags().fullscreen;
    }

    pub fn shouldClose(_: *Window) bool {
        // SDL3 doesn't have a "should close" flag like GLFW.
        // We check for quit events in pollEvents() and return via a flag.
        // For now, this is handled by the event loop directly.
        return false;
    }

    pub fn pollEvents(_: *Window) void {
        // Events are polled in the game loop directly via sdl3.events.poll()
    }

    pub fn framebufferSize(self: *Window) FramebufferSize {
        const pixels = self.handle.getSizeInPixels() catch .{ 0, 0 };
        const win = self.handle.getSize() catch .{ 0, 0 };
        return framebufferFor(
            .{ .width = @intCast(pixels[0]), .height = @intCast(pixels[1]) },
            .{ .width = @intCast(win[0]), .height = @intCast(win[1]) },
            self.content_scale,
        );
    }

    /// **The swapchain is the window's own pixels, on every desktop.** The
    /// dvui-ds backend draws into `SDL_GetWindowSizeInPixels` (its
    /// `pixelSize`, which "MUST match" the swapchain) and applies the display
    /// scale itself, so a swapchain of any other size puts the UI in a corner
    /// of it, and dvui's scissor rects with it. Linux used to scale the
    /// window's units by `content_scale` whenever SDL reported no HiDPI
    /// framebuffer; that scale is detected once, when the window opens, so a
    /// display going from 175 % to 100 % under an open editor left a
    /// swapchain 1.75 times the window with the editor in its top-left 57 %
    /// (the first-hour walk, 2026-12-05, F4). `win_size` and `content_scale`
    /// stay parameters so the test can name the stale scale it refuses.
    pub fn framebufferFor(pixels: FramebufferSize, win_size: FramebufferSize, content_scale: f32) FramebufferSize {
        _ = win_size;
        _ = content_scale;
        return pixels;
    }

    pub fn windowSize(self: *Window) struct { width: u32, height: u32 } {
        const size = self.handle.getSize() catch .{ 0, 0 };
        return .{
            .width = @intCast(size[0]),
            .height = @intCast(size[1]),
        };
    }

    pub fn getDisplayScale(self: *Window) f32 {
        return self.content_scale;
    }

    /// How many pictures a second the screen this window is on shows; 0 when
    /// the system does not say.
    pub fn refreshRate(self: *const Window) f32 {
        const display = self.handle.getDisplayForWindow() catch return 0;
        const mode = display.getCurrentMode() catch return 0;
        return mode.refresh_rate orelse 0;
    }

    pub fn getTime(_: *Window) f64 {
        const counter = sdl3.timer.getPerformanceCounter();
        const freq = sdl3.timer.getPerformanceFrequency();
        return @as(f64, @floatFromInt(counter)) / @as(f64, @floatFromInt(freq));
    }

    /// Toggle maximize/restore.
    pub fn toggleMaximize(self: *Window) void {
        if (self.isMaximized()) {
            self.handle.restore() catch {};
            self.maximized = false;
        } else {
            self.handle.maximize() catch {};
            self.maximized = true;
        }
    }

    /// True while the OS reports the window maximized (also via drag-to-top etc.).
    pub fn isMaximized(self: *Window) bool {
        return self.handle.getFlags().maximized;
    }

    /// True while the OS gives this window keyboard focus. The shell dims the
    /// window frame's inner ring when it is false, so an unfocused window
    /// visibly recedes (`ds.windowFrame().focused(...)`).
    pub fn isFocused(self: *Window) bool {
        return self.handle.getFlags().input_focus;
    }

    /// Minimize the window.
    pub fn minimize(self: *Window) void {
        self.handle.minimize() catch {};
    }

    /// macOS: where AppKit put the close, minimise and zoom buttons, in window
    /// units (points) from the window's top-left corner; null on a window
    /// without them. `title_bar.zig` leaves that much room at its left.
    pub fn nativeButtons(self: *Window) ?NativeButtons {
        if (!self.native_title_bar) return null;
        return macos_window.buttons(nsWindow(self.handle) orelse return null);
    }

    /// macOS: whether the window is in the Mac's own full screen, where the
    /// OS's buttons are off the window and the bar needs no room for them.
    pub fn nativeFullscreen(self: *Window) bool {
        if (!self.native_title_bar) return false;
        return macos_window.isFullScreen(nsWindow(self.handle) orelse return false);
    }

    /// macOS: keep the title bar invisible (SDL rebuilds the window's style
    /// when it leaves full screen), and show the OS buttons only while the
    /// app's own bar is drawn. Once a frame.
    pub fn refreshNativeTitleBar(self: *Window, bar_shown: bool) void {
        if (!self.native_title_bar) return;
        const ns_window = nsWindow(self.handle) orelse return;
        macos_window.keepTitleBar(ns_window, &self.native_keeper);
        macos_window.setButtonsHidden(ns_window, !bar_shown);
    }

    /// Ask the event loop to quit (same path as the OS close button).
    pub fn requestClose(_: *Window) void {
        close_request.ask() catch |err| std.log.warn("the window did not close: {s}", .{@errorName(err)});
    }

    /// **Take the window off the screen now.** SDL only queues it on Wayland:
    /// the pump sends it, or it would stay up until the window is destroyed.
    pub fn hide(self: *Window) void {
        self.handle.hide() catch |err| return std.log.warn("the window was not hidden: {s}", .{@errorName(err)});
        sdl3.events.pump();
    }

    /// Smallest size the user can resize to, in window coordinates.
    pub fn setMinimumSize(self: *Window, width: u32, height: u32) void {
        self.handle.setMinimumSize(width, height) catch {};
    }

    /// Lock and hide the cursor and report unbounded relative motion (fly camera
    /// look). Read the deltas with `sdl3.mouse.getRelativeState()`.
    pub fn setRelativeMouse(self: *Window, enabled: bool) void {
        sdl3.mouse.setWindowRelativeMode(self.handle, enabled) catch {};
    }

    /// Physical pixels per SDL window unit (1 on Windows/X11, the scale on Wayland/macOS).
    pub fn pixelsPerWindowUnit(self: *Window) f32 {
        const fb = self.framebufferSize();
        const win = self.windowSize();
        if (win.width == 0 or fb.width == 0) return 1.0;
        return @as(f32, @floatFromInt(fb.width)) / @as(f32, @floatFromInt(win.width));
    }

    /// Configure the OS drag strip from the drawn title bar: `height_px` is the
    /// bar's height in physical pixels; `exclusions_px` are rects inside it that
    /// must keep receiving clicks (window controls). Call every frame after layout.
    pub fn setTitleBar(self: *Window, height_px: f32, exclusions_px: []const PixelRect) void {
        const ratio = self.pixelsPerWindowUnit();
        drag_regions.titlebar_height = @intFromFloat(@round(height_px / ratio));
        drag_regions.exclusion_count = @min(exclusions_px.len, DragRegions.max_exclusions);
        for (exclusions_px[0..drag_regions.exclusion_count], 0..) |rect, index| {
            drag_regions.exclusions[index] = .{
                .x = @intFromFloat(@floor(rect.x / ratio)),
                .y = @intFromFloat(@floor(rect.y / ratio)),
                .w = @intFromFloat(@ceil(rect.w / ratio)),
                .h = @intFromFloat(@ceil(rect.h / ratio)),
            };
        }
    }

    pub fn deinit(self: *Window) void {
        self.handle.deinit();
        sdl3.quit(.{ .video = true, .events = true });
        sdl3.shutdown();
    }
};

/// Detect content scale using multiple fallback methods.
/// SDL3 on X11 often fails to report the correct scale factor.
fn detectContentScale(window: sdl3.video.Window) f32 {
    // 1. SDL3's window display scale (works on Wayland, sometimes X11)
    if (window.getDisplayScale()) |scale| {
        if (scale > 1.0) return scale;
    } else |_| {}

    // 2. SDL3's pixel density (pixels / window coords)
    if (window.getPixelDensity()) |density| {
        if (density > 1.0) return density;
    } else |_| {}

    // 3. SDL3's display content scale
    if (window.getDisplayForWindow()) |display| {
        if (display.getContentScale()) |scale| {
            if (scale > 1.0) return scale;
        } else |_| {}
    } else |_| {}

    // 4. Environment variables (GDK_SCALE, QT_SCALE_FACTOR)
    if (getenvSlice("GDK_SCALE")) |val| {
        if (std.fmt.parseFloat(f32, val)) |scale| {
            if (scale > 1.0) return scale;
        } else |_| {}
    }
    if (getenvSlice("QT_SCALE_FACTOR")) |val| {
        if (std.fmt.parseFloat(f32, val)) |scale| {
            if (scale > 1.0) return scale;
        } else |_| {}
    }

    // 5. Xft.dpi via GDK_DPI_SCALE or XCURSOR_SIZE heuristic
    if (getenvSlice("GDK_DPI_SCALE")) |val| {
        if (std.fmt.parseFloat(f32, val)) |scale| {
            if (scale > 1.0) return scale;
        } else |_| {}
    }

    // 6. XCURSOR_SIZE heuristic: default is 24, so 48=2x, 36=1.5x
    if (getenvSlice("XCURSOR_SIZE")) |val| {
        if (std.fmt.parseInt(u32, val, 10)) |size| {
            if (size > 24) {
                const scale = @as(f32, @floatFromInt(size)) / 24.0;
                if (scale >= 1.5) return @round(scale); // round to nearest integer scale
            }
        } else |_| {}
    }

    return 1.0;
}

/// Get an environment variable as a slice (wraps std.c.getenv).
fn getenvSlice(name: [*:0]const u8) ?[]const u8 {
    const ptr = std.c.getenv(name) orelse return null;
    return std.mem.sliceTo(ptr, 0);
}

/// What a surface draws into besides the window itself, kept exactly as long
/// as the surface: on macOS the `CAMetalLayer`-backed view SDL attached to
/// the window (`SDL_Metal_CreateView`); nothing on the other routes.
pub const SurfaceView = struct {
    /// The `SDL_MetalView` (a `void *` in SDL's header), or null.
    metal: ?*anyopaque = null,

    /// Destroy it: after `wgpuSurfaceRelease`, before the window is destroyed
    /// (SDL's rule for `SDL_Metal_DestroyView`). Nothing to do when there is
    /// no view, so a host calls it on every platform.
    pub fn destroy(self: *SurfaceView) void {
        const view = self.metal orelse return;
        sdl3.MetalView.deinit(.{ .value = view });
        self.metal = null;
    }
};

/// A wgpu surface over an SDL window and the view it draws into —
/// `GpuDevice` keeps both and releases them in that order.
pub const WindowSurface = struct {
    surface: wgpu.WGPUSurface,
    view: SurfaceView = .{},
    /// True when backed by a Wayland `wl_surface` (whose compositor withholds
    /// frame callbacks while hidden/minimized, so FIFO acquire would block).
    is_wayland: bool = false,
    /// The `wl_display` and `wl_surface` behind it, for the frame callbacks
    /// that tell `GpuDevice` whether the compositor drew the last frame
    /// (`wayland_frames.zig`); null off Wayland.
    wayland: ?WaylandHandles = null,
};

pub const WaylandHandles = struct { display: *anyopaque, surface: *anyopaque };

/// Create a wgpu surface from an SDL3 window: SDL's `CAMetalLayer` on macOS,
/// the window's own handles (Win32, Wayland or X11) everywhere else.
pub fn createWgpuSurface(instance: wgpu.WGPUInstance, window: *Window) ?WindowSurface {
    if (comptime surface_route == .metal_layer) return createMetalSurface(instance, window);
    return surfaceFromWindowHandles(instance, window);
}

/// The chained struct wgpu makes a Metal surface from (webgpu.h's
/// `WGPUSurfaceSourceMetalLayer`): SDL's `CAMetalLayer`, passed through as it
/// is. Chain it onto a descriptor that outlives the `wgpuInstanceCreateSurface`
/// call.
pub fn metalLayerSource(layer: *anyopaque) wgpu.WGPUSurfaceSourceMetalLayer {
    return .{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_SurfaceSourceMetalLayer },
        .layer = layer,
    };
}

/// The Metal branch's four steps over a seam. `calls` makes the view
/// (`createView() ?*anyopaque`), reads its layer (`layerOf(view)
/// ?*anyopaque`), destroys a view (`destroyView(view)`) and makes the surface
/// (`createSurface(*const WGPUSurfaceDescriptor) WGPUSurface`):
/// `createMetalSurface` passes SDL's and wgpu's own, a test passes stand-ins —
/// which is how this runs on a machine that is not a Mac. A view whose
/// surface fails is destroyed here; one whose surface is made belongs to the
/// returned `WindowSurface`.
pub fn buildMetalSurface(calls: anytype) ?WindowSurface {
    const view = calls.createView() orelse return null;
    const layer = calls.layerOf(view) orelse {
        calls.destroyView(view);
        return null;
    };
    const source = metalLayerSource(layer);
    const descriptor = wgpu.WGPUSurfaceDescriptor{
        .nextInChain = @constCast(&source.chain),
        .label = wgpu.WGPUStringView{ .data = "metal", .length = 5 },
    };
    const surface = calls.createSurface(&descriptor);
    if (surface == null) {
        calls.destroyView(view);
        return null;
    }
    return .{ .surface = surface, .view = .{ .metal = view } };
}

/// macOS: a surface over the `CAMetalLayer` of a view SDL attaches to the
/// window (docs/RENDERING.md -> "The surface, per platform"). Null, with
/// nothing left behind, when SDL makes no view (a video driver without Metal)
/// or wgpu refuses the layer. Compiled on every platform (the tests link it
/// against SDL on Windows); only a macOS build calls it.
pub fn createMetalSurface(instance: wgpu.WGPUInstance, window: *Window) ?WindowSurface {
    std.log.info("Creating Metal wgpu surface via SDL3", .{});
    return buildMetalSurface(SdlMetal{ .instance = instance, .window = window.handle });
}

/// SDL's and wgpu's own calls for `buildMetalSurface`.
const SdlMetal = struct {
    instance: wgpu.WGPUInstance,
    window: sdl3.video.Window,

    fn createView(self: SdlMetal) ?*anyopaque {
        const view = sdl3.MetalView.init(self.window) orelse {
            std.log.warn("SDL made no Metal view for the window: {s}", .{sdl3.errors.get() orelse "no reason given"});
            return null;
        };
        return view.value;
    }

    fn layerOf(_: SdlMetal, view: *anyopaque) ?*anyopaque {
        return sdl3.MetalView.getLayer(.{ .value = view }) orelse {
            std.log.warn("SDL's Metal view has no CAMetalLayer: {s}", .{sdl3.errors.get() orelse "no reason given"});
            return null;
        };
    }

    fn destroyView(_: SdlMetal, view: *anyopaque) void {
        sdl3.MetalView.deinit(.{ .value = view });
    }

    fn createSurface(self: SdlMetal, descriptor: *const wgpu.WGPUSurfaceDescriptor) wgpu.WGPUSurface {
        return wgpu.wgpuInstanceCreateSurface(self.instance, descriptor);
    }
};

/// Windows, Wayland and X11: a surface from the native handles in the
/// window's SDL properties.
fn surfaceFromWindowHandles(instance: wgpu.WGPUInstance, window: *Window) ?WindowSurface {
    const props = window.handle.getProperties() catch return null;

    // Windows: wgpu wants the HWND plus the module HINSTANCE (null is accepted).
    if (props.win32_hwnd) |hwnd| {
        const from_win32 = wgpu.WGPUSurfaceSourceWindowsHWND{
            .chain = .{ .next = null, .sType = wgpu.WGPUSType_SurfaceSourceWindowsHWND },
            .hinstance = if (props.win32_instance) |inst| inst.value else null,
            .hwnd = hwnd.value,
        };
        const desc = wgpu.WGPUSurfaceDescriptor{
            .nextInChain = @ptrCast(@constCast(&from_win32)),
            .label = wgpu.WGPUStringView{ .data = "win32", .length = 5 },
        };
        std.log.info("Creating Win32 wgpu surface via SDL3", .{});
        const surface = wgpu.wgpuInstanceCreateSurface(instance, &desc) orelse return null;
        return .{ .surface = surface };
    }

    // Try Wayland first
    if (props.wayland_display) |display| {
        if (props.wayland_surface) |wl_surface| {
            const from_wayland = wgpu.WGPUSurfaceSourceWaylandSurface{
                .chain = .{ .next = null, .sType = wgpu.WGPUSType_SurfaceSourceWaylandSurface },
                .display = display.value,
                .surface = wl_surface.value,
            };
            const desc = wgpu.WGPUSurfaceDescriptor{
                .nextInChain = @ptrCast(@constCast(&from_wayland)),
                .label = wgpu.WGPUStringView{ .data = "wayland", .length = 7 },
            };
            std.log.info("Creating Wayland wgpu surface via SDL3", .{});
            const surface = wgpu.wgpuInstanceCreateSurface(instance, &desc) orelse return null;
            return .{ .surface = surface, .is_wayland = true, .wayland = .{ .display = display.value.?, .surface = wl_surface.value.? } };
        }
    }

    // X11 fallback
    if (props.x11_display) |display| {
        if (props.x11_window) |x11_win| {
            const from_x11 = wgpu.WGPUSurfaceSourceXlibWindow{
                .chain = .{ .next = null, .sType = wgpu.WGPUSType_SurfaceSourceXlibWindow },
                .display = display.value,
                .window = @intCast(x11_win),
            };
            const desc = wgpu.WGPUSurfaceDescriptor{
                .nextInChain = @ptrCast(@constCast(&from_x11)),
                .label = wgpu.WGPUStringView{ .data = "x11", .length = 3 },
            };
            std.log.info("Creating X11 wgpu surface via SDL3", .{});
            const surface = wgpu.wgpuInstanceCreateSurface(instance, &desc) orelse return null;
            return .{ .surface = surface };
        }
    }

    return null;
}

/// Hit-test callback for CSD (client-side decorations): resize edges around the
/// window and the drag strip configured by `Window.setTitleBar`.
fn hitTestCallback(window: sdl3.video.Window, area: sdl3.rect.IPoint, _: ?*void) sdl3.video.HitTestResult {
    const x = area.x;
    const y = area.y;
    const border = drag_regions.resize_border;

    if (!window.getFlags().maximized) {
        const size = window.getSize() catch .{ 0, 0 };
        const width: c_int = @intCast(size[0]);
        const height: c_int = @intCast(size[1]);
        const left = x < border;
        const right = x >= width - border;
        const top = y < border;
        const bottom = y >= height - border;
        if (top and left) return .resize_top_left;
        if (top and right) return .resize_top_right;
        if (bottom and left) return .resize_bottom_left;
        if (bottom and right) return .resize_bottom_right;
        if (top) return .resize_top;
        if (bottom) return .resize_bottom;
        if (left) return .resize_left;
        if (right) return .resize_right;
    }

    if (y < drag_regions.titlebar_height) {
        for (drag_regions.exclusions[0..drag_regions.exclusion_count]) |rect| {
            if (rect.contains(x, y)) return .normal;
        }
        return .draggable;
    }

    return .normal;
}

test {
    _ = @import("window_sdl3_tests.zig");
    _ = @import("macos_window_tests.zig");
    _ = close_request;
}
