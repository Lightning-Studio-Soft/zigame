//! A real dvui frame with nothing on screen: what an editor **pane** has to be
//! driven through to be tested at all.
//!
//! Two holes this closes, both paid for on 2026-09-04:
//!
//! 1. **`zig build test:all` does not compile a pane's `draw`.** Nothing calls
//!    one from a test and `refAllDecls` never forces a function body, so type
//!    errors in pane code pass the whole suite and fail `zig build`. A test that
//!    draws through this harness is the same gate `zig build` is.
//! 2. **Half of a pane's behaviour is dvui's event routing, not our arithmetic.**
//!    Whether a button fires depends on what else drew over it, which subwindow
//!    the mouse is in, and who took the capture — none of which a pure model can
//!    answer. The `/history` sheet's three row buttons were dead for a whole gate
//!    run because the message list under them ate the press; the test that proves
//!    the fix has to press a real mouse button at a real point in a real frame.
//!
//! The window is dvui's, the backend is the hidden-SDL + wgpu pair `HudOverlay`
//! already owns for HUD text (`gpu/hud_dvui.zig`), and the frame renders into an
//! offscreen colour target. `init` answers `error.NoGpu` on a machine without a
//! headless adapter, which every test here turns into `SkipZigTest`.
const std = @import("std");
const wgpu = @import("wgpu");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const theme_dvui = @import("theme_dvui.zig");
const headless = @import("../gpu/headless.zig");
const submit = @import("../gpu/submit.zig");
const gpu_errors = @import("../gpu/gpu_errors.zig");
const hud_dvui = @import("../gpu/hud_dvui.zig");
const world_renderer = @import("../gpu/world_renderer.zig");

const ColorTarget = world_renderer.ColorTarget;

pub const Error = error{ NoGpu, FrameFailed, OutOfMemory };

/// One frame of the synthetic clock, in nanoseconds: 1/60 s, the same step
/// every host simulates at (`Session.fixed_dt`).
pub const frame_step_ns: i128 = 16_666_667;

/// One offscreen dvui window a test drives frame by frame.
pub const Harness = struct {
    allocator: std.mem.Allocator,
    device: headless.HeadlessDevice,
    /// Heap-allocated: `dvui.Window` keeps pointers into it.
    overlay: *hud_dvui.HudOverlay,
    target: ColorTarget,
    width: u32,
    height: u32,
    /// Set between `open` and `close`; the pass a drawn frame renders into, null
    /// in a measured one.
    encoder: wgpu.WGPUCommandEncoder = null,
    pass: wgpu.WGPURenderPassEncoder = null,
    /// False when the device belongs to somebody else (`initOn`): a shared
    /// device is never released, because every `HeadlessDevice.init` is a real
    /// driver-level device and a suite that opens dozens crashes inside the
    /// vendor DLL (`gpu/headless.zig` → `sharedDevice`).
    owns_device: bool = true,
    /// **A clock that advances one frame per frame, not one nanosecond per
    /// nanosecond.** dvui's own animations (a button's hover fade, a card
    /// sliding in) are driven by `Window.begin`'s timestamp, so with a real
    /// clock the same twenty-five frames land at a different point of every
    /// animation on a slower or busier machine — which is invisible in a
    /// geometry dump and shows up as a handful of differing pixels in a
    /// rendered fixture. With this on, frame N is always
    /// `start + N x 1/60 s`. Off by default so an existing test keeps the
    /// timing it was written against; `ui_dump.Run` turns it on.
    fixed_clock: bool = false,
    /// What that clock moves by from one pass to the next: another screen's
    /// frame time, set before the first frame.
    step_ns: i128 = frame_step_ns,
    /// The fixed clock's origin, taken from the platform on the first frame
    /// (dvui promises its frame time never goes backwards).
    clock_start: i128 = 0,
    /// Physical pixels per logical pixel — the window's `natural_scale`.
    /// **1 by default**, so a test names a point in the same numbers the layout
    /// uses; set it to 1.75 or 2 to measure what a person's 4K display shows
    /// (`ui_dump.zig`, `ui_lint.snapped`). The window is `width x height`
    /// PHYSICAL pixels either way, so a higher scale is a smaller logical
    /// window, exactly as a real DPI change is.
    scale: f32 = 1.0,
    /// Frames opened so far. A recorded event carries this, so a `Recording`
    /// replays with the same events on the same frames.
    frame_number: u64 = 0,
    /// Where injected events are written down, or null (the default: a test
    /// that only drives does not pay for a tape).
    tape: ?*Recording = null,
    /// What every frame starts from, as the editor clears its window
    /// (`title_bar.pageColor`): opaque black unless a test sets it.
    clear: dvui.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 },
    /// **Animations run (true) or are still (false, the default).** A test
    /// opens a sheet and clicks in it, or dumps the frame after a few, and
    /// expects it where it lands: still, every change shows its last state on
    /// the frame it is asked for, exactly as under the person's "Reduced
    /// motion" (docs/EDITOR.md → "Motion"). Set on every `open`, so no test
    /// leaves motion on for the next; a test of a transition sets this, and
    /// `fixed_clock` so frame N is always the same point of it.
    motion: bool = false,
    /// **Only measured (false, the default) or drawn.** A measured frame is the
    /// editor's own layout pass (`openSettle`): it is laid out, answers its input
    /// and uploads its glyphs and textures, and every draw call does nothing. Most
    /// tests ask where things are, and where the GPU is the CPU the drawing costs
    /// ten times all the rest. A test that looks at pixels, or at what drawing
    /// leaves behind (a blur, GPU objects, a GPU error), sets this true before the
    /// frames it needs, or takes its picture with `drawPicture`. After measured
    /// frames the second drawn one is whole, not the first: a blur is captured in
    /// one frame and shown from the next (`glass_capture.zig`). `readback` fails
    /// on any other.
    drawn: bool = false,
    /// This test asks for pixels it must not get: `readback` refuses in silence.
    /// What is printed shows up under the next test that fails, and would send
    /// its reader to the wrong one.
    refusal_expected: bool = false,
    /// What the last frame closed left in the target (`readback`).
    picture: enum {
        /// No frame yet.
        nothing,
        /// The frame was only measured.
        measured,
        /// Drawn, right after a measured one: a blur may be missing.
        first,
        whole,
    } = .nothing,
    /// The queue's indices of the last two frames this harness submitted, the
    /// older first: `close` waits for the older (pacing, as a present does).
    in_flight: [2]?wgpu.WGPUSubmissionIndex = .{ null, null },

    /// A `width × height` window at scale 1 (one dvui unit is one pixel, so a
    /// test can name a point in the same numbers the layout uses).
    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32) Error!Harness {
        var device = headless.HeadlessDevice.init() catch return error.NoGpu;
        errdefer device.deinit();
        var harness = try Harness.initOn(allocator, device, width, height);
        harness.owns_device = true;
        return harness;
    }

    /// The same window on a device somebody else owns — `headless.sharedDevice`
    /// in a test binary. The dvui window and the target are still this
    /// harness's, so two runs share a GPU and share no UI state.
    pub fn initOn(
        allocator: std.mem.Allocator,
        device: headless.HeadlessDevice,
        width: u32,
        height: u32,
    ) Error!Harness {
        const overlay = hud_dvui.HudOverlay.create(
            allocator,
            device.device,
            device.queue,
            world_renderer.target_format,
            true,
        ) catch return error.NoGpu;
        errdefer overlay.destroy();
        const target = ColorTarget.create(device.device, width, height) catch return error.NoGpu;
        // ⚠ **The editor's own theme, or the measurement is of a different
        // editor.** `ds.tokens.current` is a process global that `src/game.zig`
        // fills with `theme_dvui.tokens` when the editor starts, and nothing
        // filled it here — so every pane test, every `zigame ui dump|lint|shots`
        // and every PNG fixture was drawn with the design system's DEFAULT
        // radii, font sizes and icon scale: a layout and a picture of an editor
        // nobody runs (found 2026-09-05, Phase 7.5 "Green"). The dvui window
        // gets the derived theme too, because dvui's own menu items and
        // dropdown labels size themselves from its fonts.
        ds.init(theme_dvui.tokens);
        overlay.win.theme = ds.tokens.dvuiTheme();
        return .{
            .allocator = allocator,
            .device = device,
            .overlay = overlay,
            .target = target,
            .width = width,
            .height = height,
            .owns_device = false,
        };
    }

    pub fn deinit(self: *Harness) void {
        self.target.deinit();
        // The still flag is a process global too (`motion`): a test after
        // this one that never opens a harness starts from the editor's default.
        ds.motion.setReduced(false);
        // ⚠ **A destroyed window must not stay current.** `dvui.current_window`
        // is a process global that `Window.begin` sets and nothing clears, so
        // after this harness is gone it pointed into freed memory — and a later
        // PURE test that asks "is there a frame?" (`welcome.templateCardWidth`
        // checks `dvui.current_window == null`) dereferenced it and crashed
        // with a segmentation fault (found 2026-09-26, the first harness test
        // in `welcome_tests.zig`).
        if (dvui.current_window == &self.overlay.win) dvui.current_window = null;
        self.overlay.destroy();
        if (self.owns_device) self.device.deinit();
    }

    /// The dvui window, for the odd test that asks it something directly.
    pub fn window(self: *Harness) *dvui.Window {
        return &self.overlay.win;
    }

    /// **Physical pixels per logical pixel, as the frame is drawn**: `scale`
    /// (the display's) times the window's `content_scale` (the person's
    /// interface size, `appearance.apply`). 1 unless a test asked for either.
    pub fn naturalScale(self: *const Harness) f32 {
        const interface = self.overlay.win.content_scale;
        return self.scale * (if (interface > 0) interface else 1);
    }

    /// **The open window in another size**, in physical pixels, on a screen of that
    /// `scale`: what is open in it stays open. Its new target holds no picture, so
    /// `readback` asks for two drawn frames again, as after measured ones.
    pub fn resize(self: *Harness, width: u32, height: u32, scale: f32) Error!void {
        const target = ColorTarget.create(self.device.device, width, height) catch return error.FrameFailed;
        self.target.deinit();
        self.target = target;
        self.width = width;
        self.height = height;
        self.scale = scale;
        self.picture = .measured;
    }

    /// Start a frame. Events injected after this land in THIS frame, exactly as
    /// a backend's would (`dvui.Window.begin` is what clears the last frame's).
    pub fn open(self: *Harness) Error!void {
        self.frame_number += 1;
        self.encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device.device, &wgpu.WGPUCommandEncoderDescriptor{
            .nextInChain = null,
            .label = .{ .data = "pane-test", .length = 9 },
        }) orelse return error.FrameFailed;
        if (self.drawn) self.beginPass() else {
            self.overlay.renderer.current_pass = null;
            self.overlay.renderer.command_encoder = null;
        }
        try self.beginWindow();
    }

    /// The pass a drawn frame renders into: the target, cleared.
    fn beginPass(self: *Harness) void {
        const attachment = wgpu.WGPURenderPassColorAttachment{
            .view = self.target.view,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Clear,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{
                .r = @as(f64, @floatFromInt(self.clear.r)) / 255.0,
                .g = @as(f64, @floatFromInt(self.clear.g)) / 255.0,
                .b = @as(f64, @floatFromInt(self.clear.b)) / 255.0,
                .a = @as(f64, @floatFromInt(self.clear.a)) / 255.0,
            },
        };
        self.pass = wgpu.wgpuCommandEncoderBeginRenderPass(self.encoder, &wgpu.WGPURenderPassDescriptor{
            .nextInChain = null,
            .label = .{ .data = "pane-test", .length = 9 },
            .colorAttachmentCount = 1,
            .colorAttachments = &attachment,
            .depthStencilAttachment = null,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        self.overlay.renderer.setViewportSize(.{
            .width = @floatFromInt(self.width),
            .height = @floatFromInt(self.height),
        });
        self.overlay.renderer.setRenderPass(self.pass);
        self.overlay.renderer.setCommandEncoder(self.encoder, self.target.view);
    }

    /// `dvui.Window.begin`, and the window told what the target is.
    fn beginWindow(self: *Harness) Error!void {
        ds.motion.setReduced(!self.motion);
        self.overlay.win.begin(self.frameTime()) catch return error.FrameFailed;
        // The window describes the TARGET, not the hidden 64×64 SDL window
        // dvui just measured — the three assignments `HudOverlay.beginFrame`
        // documents, and the clip must be the target exactly.
        const rect: dvui.Rect.Physical = .{
            .x = 0,
            .y = 0,
            .w = @floatFromInt(self.width),
            .h = @floatFromInt(self.height),
        };
        // The DISPLAY's scale times the person's interface size — what
        // `Window.begin` folds together from the backend's content scale and
        // `Window.content_scale` (`appearance.apply`), so a test that turns
        // the interface up gets the smaller logical window a person would.
        const natural = self.naturalScale();
        self.overlay.win.natural_scale = natural;
        self.overlay.win.rect_pixels = rect;
        self.overlay.win.data().rect = .{
            .x = 0,
            .y = 0,
            .w = rect.w / natural,
            .h = rect.h / natural,
        };
        dvui.clipSet(rect);
        // â  The BASE SUBWINDOW carries its own copy of that rect, and
        // `Window.begin` filled it in from the backend â the hidden 64Ã64 SDL
        // window. `windowFor(mouse_pt)` asks the subwindow stack which window a
        // point is in, so every injected click outside 64Ã64 came back as
        // subwindow `.zero`, `eventMatch` refused it to every widget in the
        // window ("floating window above"), and a test could not tell a button
        // that was covered from one the harness never reached.
        if (self.overlay.win.subwindows.get(self.overlay.win.data().id)) |base| {
            base.rect = self.overlay.win.data().rect;
            base.rect_pixels = rect;
        }
        if (self.frame_number == 1) try self.forgetLastInput();
    }

    /// **Nothing was pressed yet.** Whether the last input was a key is a
    /// process global too (`ds.focusVisible`), read from the frame's events and
    /// from nowhere else: after a test that ended on a key, the next one's
    /// picture had a focus ring that it lacks when it runs alone. One press,
    /// read and taken back before any widget sees it.
    fn forgetLastInput(self: *Harness) Error!void {
        const win = &self.overlay.win;
        const before = win.events.items.len;
        win.events.append(win.arena(), .{ .evt = .{ .mouse = .{
            .action = .press,
            .button = .left,
            .mod = .none,
            .p = .{},
            .floating_win = win.data().id,
        } } }) catch return error.FrameFailed;
        _ = ds.focusVisible();
        win.events.shrinkRetainingCapacity(before);
    }

    /// **Start the editor's LAYOUT pass**: a frame with no render target, which
    /// is how the editor's own loop draws every frame first (`game.zig` →
    /// "Layout-settle pass"). Layout, input and glyph uploads run; every draw
    /// call is a no-op. Events injected after this land in it, as a person's
    /// do. Close it with `closeSettle`, then draw the visible pass with
    /// `open` / `close`.
    ///
    /// A test that only ever draws the visible pass cannot see what the layout
    /// pass does to anything cached between the two: a backdrop captured in it
    /// is blank (`glass_capture.zig`).
    pub fn openSettle(self: *Harness) Error!void {
        self.frame_number += 1;
        self.overlay.renderer.current_pass = null;
        self.overlay.renderer.command_encoder = null;
        try self.beginWindow();
    }

    /// Finish the layout pass: nothing was recorded, so nothing is submitted.
    pub fn closeSettle(self: *Harness) Error!void {
        _ = self.overlay.win.end(.{ .manage_backend = false }) catch return error.FrameFailed;
    }

    /// **The last frame's pixels**, tightly packed RGBA8, rows top to bottom.
    /// The caller frees them. The one way a test reads this harness's target
    /// (`pane_test_harness_scan_tests.zig` looks for any other): a frame that
    /// was not drawn left an older picture there, or none, so asking for it
    /// fails, and so does asking for the first one drawn after it (`drawn`).
    pub fn readback(self: *const Harness, allocator: std.mem.Allocator) (headless.ReadbackError || error{FrameNotDrawn})![]u8 {
        const refusal = switch (self.picture) {
            .whole => return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &self.target),
            .nothing, .measured => "the last frame was not drawn; this test looks at pixels: set harness.drawn = true",
            .first => "only the last frame was drawn, and a blur shows from the second on; this test looks at pixels: set harness.drawn = true a frame earlier",
        };
        if (!self.refusal_expected) std.debug.print("{s}\n", .{refusal});
        return error.FrameNotDrawn;
    }

    /// **The next pictures of `body`, one a frame**: what a test of something that moves or fades
    /// looks at. Each is `readback`'s, so `drawn` is on; the caller frees them.
    pub fn film(self: *Harness, allocator: std.mem.Allocator, body: anytype, pictures: [][]u8) !void {
        for (pictures, 0..) |*picture, taken| {
            errdefer for (pictures[0..taken]) |earlier| allocator.free(earlier);
            try self.frame(body);
            picture.* = try self.readback(allocator);
        }
    }

    /// **What is drawn in `rect` fades in over `pictures`** (`film`): some of them show it partly,
    /// and the last shows it whole. `error.NoFade` for what is there at once, or never.
    pub fn expectFadesIn(self: *const Harness, pictures: []const []const u8, rect: anytype) !void {
        const whole = self.contrast(pictures[pictures.len - 1], rect);
        var partly: usize = 0;
        for (pictures) |pixels| {
            const shown = self.contrast(pixels, rect);
            if (shown > 0.05 * whole and shown < 0.95 * whole) partly += 1;
        }
        if (whole > 40 and partly >= 3) return;
        std.debug.print("the contrast in {d:.0},{d:.0} {d:.0}x{d:.0}, picture by picture:", .{ rect.x, rect.y, rect.w, rect.h });
        for (pictures) |pixels| std.debug.print(" {d:.0}", .{self.contrast(pixels, rect)});
        std.debug.print("\n", .{});
        return error.NoFade;
    }

    /// The brightest pixel of `rect` less its darkest (0 to 255) in a picture of this window.
    fn contrast(self: *const Harness, pixels: []const u8, rect: anytype) f32 {
        const left: usize = @intFromFloat(@max(0, rect.x));
        const top: usize = @intFromFloat(@max(0, rect.y));
        const right: usize = @min(self.width, @as(usize, @intFromFloat(@max(0, rect.x + rect.w))));
        const bottom: usize = @min(self.height, @as(usize, @intFromFloat(@max(0, rect.y + rect.h))));
        var darkest: f32 = 255;
        var brightest: f32 = 0;
        for (top..@max(top, bottom)) |y| for (left..@max(left, right)) |x| {
            const pixel = pixels[(y * self.width + x) * 4 ..][0..3];
            const luma = 0.2126 * @as(f32, @floatFromInt(pixel[0])) + 0.7152 * @as(f32, @floatFromInt(pixel[1])) + 0.0722 * @as(f32, @floatFromInt(pixel[2]));
            darkest = @min(darkest, luma);
            brightest = @max(brightest, luma);
        };
        return @max(0, brightest - darkest);
    }

    /// The timestamp this frame is drawn at: the platform's clock, or the
    /// synthetic one (`fixed_clock`).
    fn frameTime(self: *Harness) i128 {
        if (!self.fixed_clock) return self.overlay.platform.nanoTime();
        if (self.clock_start == 0) self.clock_start = self.overlay.platform.nanoTime();
        return self.clock_start + @as(i128, @intCast(self.frame_number)) * self.step_ns;
    }

    /// Finish the frame: dvui renders, the pass ends, the queue takes it.
    pub fn close(self: *Harness) Error!void {
        _ = self.overlay.win.end(.{ .manage_backend = false }) catch return error.FrameFailed;
        self.picture = if (self.pass == null) .measured else if (self.picture == .measured) .first else .whole;
        // Drawing into a texture may have put another pass in this one's place.
        if (self.pass != null) {
            const active = self.overlay.renderer.current_pass orelse self.pass;
            wgpu.wgpuRenderPassEncoderEnd(active);
            wgpu.wgpuRenderPassEncoderRelease(active);
        }
        self.overlay.renderer.current_pass = null;
        self.overlay.renderer.command_encoder = null;
        // A measured frame's encoder is empty, and submitted all the same: what
        // the frame uploaded goes with it.
        const submitted = submit.submitEncoderForIndex(self.device.queue, self.encoder, "pane-test");
        self.pass = null;
        self.encoder = null;
        // ⚠ **Poll, or nothing the frame released is ever actually freed.**
        // wgpu-native keeps a resource alive until its lifetime tracker runs,
        // and that only happens on a poll (a windowed host gets one for free
        // out of `wgpuSurfacePresent`, which a headless one never calls). Every
        // frosted panel creates ~10 render targets per capture and hands them
        // to dvui's texture trash, which destroys them at the top of the next
        // frame — and without this line those destroys queue up behind a
        // tracker that never runs. The gate-7 scenario died at
        // `wgpuDeviceCreateTexture 'dvui_target': Not enough memory left` a few
        // thousand frames in, the first time the blur was on by default
        // (2026-09-05). Never on a lost device: wgpu-native's poll is fatal when
        // it fails, and it fails on a device the driver lost.
        //
        // ⚠ **…and wait for the frame two before this one**, as a window's
        // present waits for its swapchain, which keeps two frames in flight.
        // Nothing else paces a test: on a GPU that runs on the CPU (WARP,
        // lavapipe) a test recorded frames far faster than they were drawn,
        // every frame's targets stayed alive until it was, and the glass
        // benchmark ran a CI runner out of memory. On a real GPU that frame
        // is long done and this returns at once.
        if (!gpu_errors.deviceLost()) {
            if (self.in_flight[0]) |oldest| {
                _ = wgpu.wgpuDevicePoll(self.device.device, @intFromBool(true), &oldest);
            } else _ = wgpu.wgpuDevicePoll(self.device.device, @intFromBool(false), null);
        }
        if (submitted) |index| self.in_flight = .{ self.in_flight[1], index };
    }

    /// One whole frame drawn by `body.draw()` — the shape most tests want
    /// (settle a layout, then look at what it reported).
    pub fn frame(self: *Harness, body: anytype) Error!void {
        try self.open();
        body.draw();
        try self.close();
    }

    /// **Draw from here on, so the next frame is whole** (`drawn`): one more
    /// frame of `body` if the last was only measured. For what draws the frame it
    /// looks at itself; it puts `drawn` back after.
    pub fn drawPicture(self: *Harness, body: anytype) Error!void {
        self.drawn = true;
        if (self.picture == .measured) try self.frame(body);
    }

    /// Draw `frames` frames so dvui's two-pass layout settles (a widget's rect
    /// is its min size from the PREVIOUS frame; nothing is where it belongs on
    /// the first one).
    pub fn settle(self: *Harness, body: anytype, frames: usize) Error!void {
        for (0..frames) |_| try self.frame(body);
    }

    /// Move the pointer to a physical point (== a logical one at scale 1).
    pub fn moveTo(self: *Harness, x: f32, y: f32) Error!void {
        self.note(.{ .kind = .move, .x = x, .y = y });
        _ = self.overlay.win.addEventMouseMotion(.{ .pt = .{ .x = x, .y = y } }) catch return error.OutOfMemory;
    }

    /// Move the pointer to the middle of a tagged widget's rect.
    pub fn moveToTag(self: *Harness, name: []const u8) !void {
        const found = dvui.tagGet(name) orelse return error.TagNotFound;
        if (!found.visible) return error.TagNotVisible;
        const middle = found.rect.center();
        try self.moveTo(middle.x, middle.y);
    }

    /// Type text into whatever has the keyboard, the way a backend hands over
    /// an IME/SDL text event (a key event alone types nothing).
    pub fn typeText(self: *Harness, text: []const u8) Error!void {
        self.note(.{ .kind = .text, .text = text });
        _ = self.overlay.win.addEventText(.{ .text = text }) catch return error.OutOfMemory;
    }

    /// Press and release one key with no modifiers.
    pub fn pressKey(self: *Harness, code: dvui.enums.Key) Error!void {
        return self.pressKeyMod(code, .none);
    }

    /// Press and release one key with `mod` held — a chord
    /// (`editor/shortcuts.zig` matches a chord EXACTLY, so `Ctrl+Z` and
    /// `Ctrl+Shift+Z` are two different bindings).
    ///
    /// ⚠ dvui takes the modifier state from the KEY event
    /// (`Window.addEventKey` assigns `self.modifiers`), and every later mouse
    /// event carries whatever it was left as. So a chord ends by putting the
    /// modifiers back to `.none`, and a Ctrl-held DRAG is `holdMod` around it
    /// rather than a flag on the mouse call.
    pub fn pressKeyMod(self: *Harness, code: dvui.enums.Key, mod: dvui.enums.Mod) Error!void {
        self.note(.{ .kind = .key_down, .key = code, .mod = mod });
        _ = self.overlay.win.addEventKey(.{ .code = code, .mod = mod, .action = .down }) catch return error.OutOfMemory;
        self.note(.{ .kind = .key_up, .key = code, .mod = mod });
        _ = self.overlay.win.addEventKey(.{ .code = code, .mod = mod, .action = .up }) catch return error.OutOfMemory;
        if (mod != .none) try self.releaseMod(mod);
    }

    /// Hold a modifier down: dvui remembers it and stamps every following
    /// event with it until `releaseMod`.
    pub fn holdMod(self: *Harness, mod: dvui.enums.Mod) Error!void {
        self.note(.{ .kind = .key_down, .key = keyForMod(mod), .mod = mod });
        _ = self.overlay.win.addEventKey(.{ .code = keyForMod(mod), .mod = mod, .action = .down }) catch return error.OutOfMemory;
    }

    pub fn releaseMod(self: *Harness, mod: dvui.enums.Mod) Error!void {
        self.note(.{ .kind = .key_up, .key = keyForMod(mod), .mod = .none });
        _ = self.overlay.win.addEventKey(.{ .code = keyForMod(mod), .mod = .none, .action = .up }) catch return error.OutOfMemory;
    }

    /// **A text field's select-all, as this platform spells it**: dvui's own
    /// keybinds make it Cmd+A on macOS and Ctrl+A elsewhere, and on a Mac
    /// Ctrl+A moves the caret to the start of the line instead — so a test that
    /// empties a field with a hard-coded Ctrl+A left the text in place and 18
    /// editor tests failed on the first macOS run (2026-11-11). The editor's
    /// own chords are `shortcuts.zig`'s, pressed as that file says.
    pub const select_all_mod: dvui.enums.Mod = if (@import("builtin").os.tag.isDarwin()) .lcommand else .lcontrol;

    /// Select all in the focused text field (`select_all_mod`).
    pub fn selectAll(self: *Harness) Error!void {
        return self.pressKeyMod(.a, select_all_mod);
    }

    fn keyForMod(mod: dvui.enums.Mod) dvui.enums.Key {
        if (mod.command()) return .left_command;
        if (mod.control()) return .left_control;
        if (mod.shift()) return .left_shift;
        if (mod.alt()) return .left_alt;
        return .left_control;
    }

    /// One wheel notch at the current pointer position.
    pub fn wheel(self: *Harness, ticks: f32) Error!void {
        self.note(.{ .kind = .wheel, .ticks = ticks });
        _ = self.overlay.win.addEventMouseWheel(ticks, .vertical, .mouse) catch return error.OutOfMemory;
    }

    pub fn press(self: *Harness) Error!void {
        return self.pressButton(.left);
    }

    pub fn release(self: *Harness) Error!void {
        return self.releaseButton(.left);
    }

    /// Press any button — `.right` is what a context menu answers to, and it
    /// does NOT travel the same route as `.left`: `dvui.clickedEx` captures
    /// only `Button.pointer()` buttons (left and touch), while the `.focus`
    /// event dvui synthesises in front of every press is claimed by whoever
    /// matches it first, whatever the button.
    pub fn pressButton(self: *Harness, button: dvui.enums.Button) Error!void {
        self.note(.{ .kind = .press, .button = button });
        _ = self.overlay.win.addEventMouseButton(button, .press) catch return error.OutOfMemory;
    }

    pub fn releaseButton(self: *Harness, button: dvui.enums.Button) Error!void {
        self.note(.{ .kind = .release, .button = button });
        _ = self.overlay.win.addEventMouseButton(button, .release) catch return error.OutOfMemory;
    }

    // ─── Whole gestures ─────────────────────────────────────────────────────
    //
    // `body` is anything with `pub fn draw(self)` — the same shape `frame` and
    // `settle` take. These exist because a gesture is a sequence of FRAMES, not
    // a sequence of events: dvui delivers what was injected before the frame
    // that draws, and a widget that reads the pointer a frame late (the scene
    // tree's drop target does, on purpose) needs the pointer to have been there
    // for a whole frame.

    /// Move, press and release on one point, then settle — a click.
    pub fn clickAt(self: *Harness, body: anytype, x: f32, y: f32) !void {
        try self.open();
        try self.moveTo(x, y);
        try self.press();
        try self.release();
        body.draw();
        try self.close();
        try self.settle(body, 2);
    }

    /// A press at `from`, `steps` frames of motion along the straight line to
    /// `to`, two frames resting on the target, then the release — one drag.
    ///
    /// The rest at the end is not padding: the tree's reparent reads the row
    /// under the pointer as of the END of the previous frame (a release belongs
    /// to the widget that captured the press, so `hovered` is useless during a
    /// drag), and a gizmo drag wants at least one frame that is only motion.
    pub fn dragTo(
        self: *Harness,
        body: anytype,
        from_x: f32,
        from_y: f32,
        to_x: f32,
        to_y: f32,
        steps: usize,
    ) !void {
        try self.open();
        try self.moveTo(from_x, from_y);
        try self.press();
        body.draw();
        try self.close();

        const count = @max(steps, 1);
        for (1..count + 1) |step| {
            const fraction = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(count));
            try self.open();
            try self.moveTo(from_x + (to_x - from_x) * fraction, from_y + (to_y - from_y) * fraction);
            body.draw();
            try self.close();
        }
        try self.settle(body, 2);

        try self.open();
        try self.release();
        body.draw();
        try self.close();
        try self.settle(body, 2);
    }

    /// Wheel over the middle of the widget tagged `container` until the
    /// widget tagged `tag` is in it with `margin` physical pixels to spare
    /// above its bottom edge, then let the glide stop: a drag aimed at the
    /// widget's middle then lands on it, wherever a row added above moved it.
    /// `error.TagNotVisible` after 40 notches.
    pub fn wheelIntoView(self: *Harness, body: anytype, container: []const u8, tag: []const u8, margin: f32) !void {
        for (0..40) |_| {
            const outer = self.window().tags.get(container) orelse return error.TagNotFound;
            if (self.window().tags.get(tag)) |found| {
                if (found.visible and found.rect.y + found.rect.h <= outer.rect.y + outer.rect.h - margin) {
                    return self.settle(body, 4);
                }
            }
            const middle = outer.rect.center();
            try self.open();
            try self.moveTo(middle.x, middle.y);
            try self.wheel(-100);
            body.draw();
            try self.close();
        }
        return error.TagNotVisible;
    }

    // âââ The UI dump and lint (docs/TESTING.md) ââââââââââââââââââ
    //
    // Both draw ONE more frame of `body` with dvui's widget capture armed, so a
    // caller settles first and then asks what the layout became. `ui_dump.zig`
    // holds the work; these are the doors a test reaches for.

    /// Dump the frame `body` draws as an indented tree or as JSON.
    pub fn dumpUi(
        self: *Harness,
        body: anytype,
        writer: *std.Io.Writer,
        format: @import("ui_dump.zig").Format,
    ) !void {
        const ui_dump = @import("ui_dump.zig");
        return ui_dump.dumpUi(self, body, writer, format, .{ .scale = self.naturalScale() });
    }

    /// Lint the frame `body` draws. The caller owns both halves and must
    /// `deinit` them (the dump owns the strings the findings point at).
    pub fn lintUi(self: *Harness, body: anytype, allocator: std.mem.Allocator) !@import("ui_dump.zig").LintResult {
        const ui_dump = @import("ui_dump.zig");
        return ui_dump.lintUi(allocator, self, body, .{ .scale = self.naturalScale() });
    }

    /// Write one event down, when a tape is attached.
    fn note(self: *Harness, event: Recording.Event) void {
        const tape = self.tape orelse return;
        tape.add(self.frame_number, event);
    }
};

/// **Every event a test injected, so a run can be replayed from a file.**
///
/// A `.replay` (`harness/replay.zig`) records the GAME's input — actions and
/// keys at a frame, with digest checkpoints. This is its editor-side sibling:
/// the mouse and keys a person aimed at the UI, at the frame they arrived, in
/// the same JSON Lines shape. It exists so a defect found by a live drive (or by
/// this scenario) can be handed over as a file rather than as a paragraph.
///
/// Fixed storage, no allocation: a `Recording` is a field of a test fixture and
/// a run that overflows it says so (`dropped`) instead of growing under a drag.
pub const Recording = struct {
    /// Enough for a whole scenario: the Phase 7 gate injects 1,022 events over
    /// ~1,300 frames (measured 2026-09-05). A `Recording` is half a megabyte,
    /// so it belongs on the heap rather than in a stack frame.
    pub const capacity: usize = 8192;
    pub const max_text_len: usize = 32;
    /// Bumped when a row's meaning changes.
    pub const version: u32 = 1;

    pub const Kind = enum { move, press, release, text, key_down, key_up, wheel };

    /// What a caller passes to `add`; the frame comes from the harness.
    pub const Event = struct {
        kind: Kind,
        x: f32 = 0,
        y: f32 = 0,
        button: dvui.enums.Button = .left,
        key: dvui.enums.Key = .a,
        mod: dvui.enums.Mod = .none,
        text: []const u8 = "",
        ticks: f32 = 0,
    };

    pub const Row = struct {
        frame: u64 = 0,
        kind: Kind = .move,
        x: f32 = 0,
        y: f32 = 0,
        button: dvui.enums.Button = .left,
        key: dvui.enums.Key = .a,
        mod: dvui.enums.Mod = .none,
        text_buffer: [max_text_len]u8 = @splat(0),
        text_len: u8 = 0,
        ticks: f32 = 0,

        pub fn text(self: *const Row) []const u8 {
            return self.text_buffer[0..self.text_len];
        }
    };

    rows: [capacity]Row = @splat(.{}),
    len: usize = 0,
    /// Events that did not fit.
    dropped: usize = 0,

    pub fn add(self: *Recording, frame: u64, event: Event) void {
        if (self.len == capacity) {
            self.dropped += 1;
            return;
        }
        var row: Row = .{
            .frame = frame,
            .kind = event.kind,
            .x = event.x,
            .y = event.y,
            .button = event.button,
            .key = event.key,
            .mod = event.mod,
            .ticks = event.ticks,
        };
        const length = @min(event.text.len, max_text_len);
        @memcpy(row.text_buffer[0..length], event.text[0..length]);
        row.text_len = @intCast(length);
        self.rows[self.len] = row;
        self.len += 1;
    }

    pub fn slice(self: *const Recording) []const Row {
        return self.rows[0..self.len];
    }

    pub fn clear(self: *Recording) void {
        self.len = 0;
        self.dropped = 0;
    }

    /// JSON Lines: a header, then one line per event — the shape
    /// `harness/replay.zig` uses, so the two files read alike.
    pub fn writeJsonLines(self: *const Recording, writer: *std.Io.Writer, label: []const u8) !void {
        try writer.print(
            "{{\"zigame_pane_replay\":{d},\"label\":{f},\"events\":{d},\"dropped\":{d}}}\n",
            .{ version, std.json.fmt(label, .{}), self.len, self.dropped },
        );
        for (self.slice()) |row| {
            try writer.print("{{\"frame\":{d},\"event\":\"{s}\"", .{ row.frame, @tagName(row.kind) });
            switch (row.kind) {
                .move => try writer.print(",\"x\":{d:.2},\"y\":{d:.2}", .{ row.x, row.y }),
                .press, .release => try writer.print(",\"button\":\"{s}\"", .{@tagName(row.button)}),
                .text => try writer.print(",\"text\":{f}", .{std.json.fmt(row.text(), .{})}),
                .key_down, .key_up => try writer.print(
                    ",\"key\":\"{s}\",\"mod\":{d}",
                    .{ @tagName(row.key), @as(u16, @backingInt(row.mod)) },
                ),
                .wheel => try writer.print(",\"ticks\":{d:.2}", .{row.ticks}),
            }
            try writer.writeAll("}\n");
        }
    }

    /// Re-inject every row, frame by frame, into a fresh harness: the recorded
    /// gesture happens again, on the same frames, against `body`.
    pub fn replay(self: *const Recording, harness: *Harness, body: anytype) !void {
        if (self.len == 0) return;
        var index: usize = 0;
        // Every frame between the first event and the last, not only the ones
        // carrying an event: the frames in between are where dvui's layout
        // settles and where a widget that reads the pointer a frame late gets
        // its answer. Skipping them is a different gesture.
        var frame: u64 = self.rows[0].frame;
        const last = self.rows[self.len - 1].frame;
        while (frame <= last) : (frame += 1) {
            try harness.open();
            while (index < self.len and self.rows[index].frame == frame) : (index += 1) {
                const row = self.rows[index];
                switch (row.kind) {
                    .move => try harness.moveTo(row.x, row.y),
                    .press => try harness.pressButton(row.button),
                    .release => try harness.releaseButton(row.button),
                    .text => try harness.typeText(row.text()),
                    .key_down => _ = harness.overlay.win.addEventKey(.{
                        .code = row.key,
                        .mod = row.mod,
                        .action = .down,
                    }) catch return error.OutOfMemory,
                    .key_up => _ = harness.overlay.win.addEventKey(.{
                        .code = row.key,
                        .mod = row.mod,
                        .action = .up,
                    }) catch return error.OutOfMemory,
                    .wheel => try harness.wheel(row.ticks),
                }
            }
            body.draw();
            try harness.close();
        }
    }
};

/// `Harness.init`, or `error.SkipZigTest` on a machine with no headless GPU —
/// the same courtesy the render tests extend to a CI runner without one.
pub fn open(allocator: std.mem.Allocator, width: u32, height: u32) !Harness {
    return Harness.init(allocator, width, height) catch |err| {
        std.debug.print("no headless GPU for the pane harness ({s}); skipping\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
}

/// The same, on the **one device the test binary shares**
/// (`gpu/headless.sharedDevice`). Use this wherever a test opens more than one
/// harness — a scenario run three times over, say: a fresh `HeadlessDevice` per
/// harness is a real driver-level device, and a suite that opens dozens crashes
/// inside the vendor DLL long before any engine code runs.
pub fn openShared(allocator: std.mem.Allocator, width: u32, height: u32) !Harness {
    const device = try headless.sharedDevice();
    return Harness.initOn(allocator, device.*, width, height) catch |err| {
        std.debug.print("no headless GPU for the pane harness ({s}); skipping\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
}

test {
    _ = @import("pane_test_harness_tests.zig");
    _ = @import("pane_test_harness_scan_tests.zig");
    // The UI dump and the layout lint are driven through this harness, and a
    // plain `@import` never pulls in a file's test block â name them here or
    // `ui_lint_tests.zig`, `ui_dump_tests.zig`, the ratchet and the fixture
    // comparison never run (docs/TESTING.md â "The UI dump and lint").
    _ = @import("ui_lint.zig");
    _ = @import("ui_dump.zig");
    // A grep over `src/editor/` run as a test: no pane may build an accent
    // surface out of its own alpha. It needs the `ui_paths` build option to
    // find the source tree, so it belongs to the FULL test module — and it is
    // named here for the same reason as the two above.
    _ = @import("theme_accent_tests.zig");
    _ = @import("theme_words_tests.zig");
}
