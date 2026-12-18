//! **The updater window** (docs/PACKAGING.md -> "The updater window"): the
//! small window, like Steam's, that shows an update going in, a Go back, or
//! the return after failed starts, and stays until the started zigame shows
//! its own window. It is the door `update_engine_window.current` names for
//! the edges of an editor session and `zigame update finish-msi`; the work is
//! theirs (the swap, Windows Installer), run on a worker thread while this
//! draws.
//!
//! It draws with no GPU: `view.zig` paints a CPU picture and SDL's software
//! renderer shows it, in an ordinary window with the system's frame that
//! never raises itself. With no display it does not open, and the update
//! goes in as before; in a test it never opens at all.
const std = @import("std");
const builtin = @import("builtin");
const sdl3 = @import("sdl3");
const engine_window = @import("../package/update_engine_window.zig");
const handover = @import("../package/update_engine_handover.zig");
const window_sdl3 = @import("../platform/window_sdl3.zig");
const blocking_io = @import("../util/blocking_io.zig");
const model = @import("model.zig");
const raster = @import("raster.zig");
const text = @import("text.zig");
const view = @import("view.zig");

const log = std.log.scoped(.updater_window);

/// How often the window looks at the started program's ticket.
const look_every_ms = 100;
/// A frame while work runs.
const frame_ms = 33;

pub const UpdaterWindow = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    shown: ?Shown = null,
    state: model.State = undefined,
    /// The step the worker reached last (`no_step` for none), read here.
    reached: std.atomic.Value(u8) = .init(no_step),
    /// The worker's work has ended.
    done: std.atomic.Value(bool) = .init(false),
    hover: ?view.Target = null,
    dirty: bool = true,
    /// A window could not open once: none is tried again.
    unavailable: bool = false,

    const no_step = std.math.maxInt(u8);

    const Shown = struct {
        window: sdl3.video.Window,
        renderer: sdl3.render.Renderer,
        fonts: text.Fonts,
        /// Physical pixels per logical pixel.
        scale: f32,
        /// Physical pixels per SDL window unit.
        density: f32,
        /// The logical height the window is sized for.
        height: f32 = 0,
        canvas: ?raster.Canvas = null,
        texture: ?sdl3.render.Texture = null,
        layout: view.Layout = .{},
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io) UpdaterWindow {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn door(self: *UpdaterWindow) engine_window.Door {
        return .{ .context = self, .vtable = &vtable };
    }

    pub fn deinit(self: *UpdaterWindow) void {
        self.closeWindow();
    }

    const vtable: engine_window.Door.VTable = .{
        .open = open,
        .run = run,
        .step = step,
        .fail = fail,
        .hand_over = handOver,
        .close = close,
    };

    fn of(context: *anyopaque) *UpdaterWindow {
        return @ptrCast(@alignCast(context));
    }

    fn open(context: *anyopaque, opening: engine_window.Opening) bool {
        const self = of(context);
        if (builtin.is_test or self.unavailable) return false;
        self.state = .init(opening);
        self.reached.store(no_step, .release);
        self.hover = null;
        self.dirty = true;
        if (self.shown == null) {
            self.shown = create() orelse {
                self.unavailable = true;
                return false;
            };
        }
        _ = self.frame();
        return true;
    }

    fn run(context: *anyopaque, work: engine_window.Work) void {
        const self = of(context);
        self.done.store(false, .release);
        const progress: engine_window.Progress = .{ .context = self, .tell_fn = tellFromWorker };
        const thread = std.Thread.spawn(.{}, runWork, .{ self, work, progress }) catch {
            runWork(self, work, progress);
            return;
        };
        // Never stopped half way: a close asked for now is not answered.
        while (!self.done.load(.acquire)) {
            _ = self.frame();
            sdl3.timer.delayMilliseconds(frame_ms);
        }
        thread.join();
        _ = self.frame();
    }

    fn runWork(self: *UpdaterWindow, work: engine_window.Work, progress: engine_window.Progress) void {
        // A worker's own `Io`: the caller's is single-caller. The work may
        // spawn (codesign, msiexec), so it carries the environment.
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
        defer threaded.deinit();
        blocking_io.inheritProcessEnviron(&threaded);
        work.run_fn(work.context, threaded.io(), progress);
        self.done.store(true, .release);
    }

    fn tellFromWorker(context: *anyopaque, reached: engine_window.Step) void {
        const self = of(context);
        self.reached.store(@backingInt(reached), .release);
    }

    fn step(context: *anyopaque, reached: engine_window.Step) void {
        const self = of(context);
        self.state.reach(reached);
        self.dirty = true;
        _ = self.frame();
    }

    fn fail(context: *anyopaque, failure: engine_window.Failure, kept: engine_window.Version) engine_window.Choice {
        const self = of(context);
        self.takeReached();
        self.state.fail(failure, kept);
        self.dirty = true;
        while (true) {
            switch (self.frame()) {
                .none => _ = sdl3.events.waitTimeout(look_every_ms),
                .close => return .close,
                .button => |button| switch (button) {
                    .go_back => return .go_back,
                    .close => return .close,
                    .release_page => self.openPage(),
                },
            }
        }
    }

    fn handOver(context: *anyopaque, ticket: *const handover.Ticket, kept: engine_window.Version) engine_window.Handed {
        const self = of(context);
        self.takeReached();
        const started = sdl3.timer.getMillisecondsSinceInit();
        var looked: u64 = 0;
        while (true) {
            switch (self.frame()) {
                .none => {},
                .close => return .{ .chose = .close },
                .button => |button| switch (button) {
                    .go_back => return .{ .chose = .go_back },
                    .close => return .{ .chose = .close },
                    .release_page => self.openPage(),
                },
            }
            const now = sdl3.timer.getMillisecondsSinceInit();
            const ended = if (self.state.failure) |failure| failure == .exited else false;
            if (now - looked >= look_every_ms and !ended) {
                looked = now;
                const elapsed: i64 = @intCast((now - started) / 1000);
                switch (handover.verdict(ticket.check(self.allocator, self.io), elapsed)) {
                    .keep_waiting => {},
                    .shown => {
                        self.closeWindow();
                        return .shown;
                    },
                    .exited => self.showFailure(.exited, kept),
                    // Said once; it keeps watching, and closes when the
                    // program shows its window after all.
                    .too_long => if (self.state.failure == null) self.showFailure(.too_long, kept),
                }
            }
            _ = sdl3.events.waitTimeout(look_every_ms);
        }
    }

    fn close(context: *anyopaque) void {
        of(context).closeWindow();
    }

    fn showFailure(self: *UpdaterWindow, failure: engine_window.Failure, kept: engine_window.Version) void {
        self.state.fail(failure, kept);
        self.dirty = true;
    }

    fn takeReached(self: *UpdaterWindow) void {
        const reached = self.reached.swap(no_step, .acq_rel);
        if (reached == no_step) return;
        self.state.reach(@fromBackingInt(@intCast(reached)));
        self.dirty = true;
    }

    /// The version's notes, or its release page, in the person's browser.
    fn openPage(self: *UpdaterWindow) void {
        var words: [256]u8 = undefined;
        const page = self.state.notesPage(words[0 .. words.len - 1]);
        words[page.len] = 0;
        sdl3.openURL(words[0..page.len :0]) catch |err| log.warn("could not open the release page: {s}", .{@errorName(err)});
    }

    const Action = union(enum) { none, close, button: model.Button };

    /// Read the window's events and draw it if anything changed.
    fn frame(self: *UpdaterWindow) Action {
        if (self.shown == null) return .none;
        const shown = &self.shown.?;
        self.takeReached();
        var action: Action = .none;
        while (sdl3.events.poll()) |event| switch (event) {
            .quit, .window_close_requested => action = .close,
            .mouse_motion => |motion| {
                const over = shown.layout.at(motion.x * shown.density, motion.y * shown.density);
                if (!std.meta.eql(over, self.hover)) {
                    self.hover = over;
                    self.dirty = true;
                }
            },
            .mouse_button_up => |button| if (shown.layout.at(button.x * shown.density, button.y * shown.density)) |target| switch (target) {
                .notes => self.openPage(),
                .button => |pressed| action = .{ .button = pressed },
            },
            .window_display_scale_changed => {
                measure(shown);
                shown.height = 0;
                self.dirty = true;
            },
            .window_exposed, .window_pixel_size_changed => self.dirty = true,
            else => {},
        };
        if (self.dirty) {
            self.dirty = false;
            self.paint(shown) catch |err| log.warn("could not draw the updater window: {s}", .{@errorName(err)});
        }
        return action;
    }

    fn paint(self: *UpdaterWindow, shown: *Shown) !void {
        const paint_with: view.Paint = .{ .state = &self.state, .scale = shown.scale, .hover = self.hover };
        const measured = view.lay(&shown.fonts, paint_with);
        if (measured.height != shown.height or shown.canvas == null) {
            shown.height = measured.height;
            try shown.window.setSize(units(view.width, shown), units(measured.height, shown));
            if (shown.canvas) |*canvas| canvas.deinit(self.allocator);
            shown.canvas = null;
            if (shown.texture) |texture| texture.deinit();
            shown.texture = null;
            const pixels_wide: u32 = @intFromFloat(@ceil(view.width * shown.scale));
            const pixels_high: u32 = @intFromFloat(@ceil(measured.height * shown.scale));
            shown.canvas = try raster.Canvas.init(self.allocator, pixels_wide, pixels_high);
            shown.texture = try shown.renderer.createTexture(sdl3.pixels.Format.array_rgba_32, .streaming, pixels_wide, pixels_high);
        }
        const canvas = &shown.canvas.?;
        shown.layout = view.draw(canvas, &shown.fonts, paint_with);
        const texture = shown.texture.?;
        try texture.update(null, canvas.pixels.ptr, @as(usize, canvas.width) * 4);
        try shown.renderer.clear();
        try shown.renderer.renderTexture(texture, null, null);
        try shown.renderer.present();
    }

    fn closeWindow(self: *UpdaterWindow) void {
        var shown = self.shown orelse return;
        if (shown.texture) |texture| texture.deinit();
        if (shown.canvas) |*canvas| canvas.deinit(self.allocator);
        shown.renderer.deinit();
        shown.window.deinit();
        shown.fonts.deinit();
        self.shown = null;
        sdl3.quit(.{ .video = true, .events = true });
    }
};

/// SDL window units for `logical` pixels.
fn units(logical: f32, shown: *const UpdaterWindow.Shown) usize {
    return @intFromFloat(@round(logical * shown.scale / shown.density));
}

/// Read the display's scale, and how many pixels an SDL window unit is
/// (1 on Windows and X11, the scale on Wayland and macOS).
fn measure(shown: *UpdaterWindow.Shown) void {
    shown.scale = std.math.clamp(shown.window.getDisplayScale() catch 1, 1, 4);
    const pixels = shown.window.getSizeInPixels() catch return;
    const size = shown.window.getSize() catch return;
    if (size[0] == 0 or pixels[0] == 0) return;
    shown.density = @max(1, @as(f32, @floatFromInt(pixels[0])) / @as(f32, @floatFromInt(size[0])));
}

/// Whether a window can show at all: a display to show it on.
fn displayPresent() bool {
    if (builtin.os.tag != .linux) return true;
    const wayland = std.c.getenv("WAYLAND_DISPLAY");
    const x11 = std.c.getenv("DISPLAY");
    return (wayland != null and wayland.?[0] != 0) or (x11 != null and x11.?[0] != 0);
}

fn create() ?UpdaterWindow.Shown {
    if (!displayPresent()) return null;
    window_sdl3.startSdl(.{ .video = true, .events = true }) catch |err| {
        log.info("no updater window: {s}", .{@errorName(err)});
        return null;
    };
    var started = false;
    defer if (!started) sdl3.quit(.{ .video = true, .events = true });
    var fonts = text.Fonts.init() catch return null;
    const window = sdl3.video.Window.init("zigame", @intFromFloat(view.width), 200, .{ .hidden = true, .high_pixel_density = true }) catch |err| {
        log.info("no updater window: {s}", .{@errorName(err)});
        fonts.deinit();
        return null;
    };
    const renderer = sdl3.render.Renderer.init(window, "software") catch |err| {
        log.info("no updater window: {s}", .{@errorName(err)});
        window.deinit();
        fonts.deinit();
        return null;
    };
    var shown: UpdaterWindow.Shown = .{ .window = window, .renderer = renderer, .fonts = fonts, .scale = 1, .density = 1 };
    measure(&shown);
    window.show() catch {};
    started = true;
    return shown;
}

/// Show the window for this process's update work: the door the command
/// line sets before an editor session and `zigame update finish-msi`.
pub fn install(updater: *UpdaterWindow) void {
    engine_window.current = updater.door();
}

test "the updater window never opens in a test, so the update goes in without it" {
    var updater: UpdaterWindow = .init(std.testing.allocator, std.testing.io);
    defer updater.deinit();
    const door = updater.door();
    try std.testing.expect(!door.open(.{ .job = .update, .kind = .linux_folder, .from = .of("1.1.0"), .to = .of("1.1.1") }));
    try std.testing.expect(updater.shown == null);
}
