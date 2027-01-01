//! `zigame run` — the project playing on its own: one window, the same
//! `WorldRenderer` the editor preview uses, the scene's game camera, and the
//! same key feed, with no dvui, no chat, no MCP server and no agent. This is
//! the "and the same project runs standalone" half of the Phase 4 gate, and the
//! entry `zigame build` reuses: `run(options)` takes a project directory and
//! returns when the window closes, and `runLaunched` is the same loop started
//! from a packaged game's `zigame-launch.json` (docs/PACKAGING.md).
//!
//! Frame shape (fixed step — the systems are deterministic at 60 Hz — drawn
//! between the last two steps, docs/RENDERING.md -> "Smooth motion"):
//!   1. drain SDL events (quit, Esc, resize) and read the keyboard, the
//!      controllers (`platform/gamepad.zig`) and the mouse's movement,
//!   2. feed all of that into the session's script input, where the project's
//!      input map turns it into the game's own actions,
//!   3. `Session.tick(1/60)` from an accumulator, zero or more times; the
//!      accumulator is fed the frame's time through `frame_clock.zig`, which
//!      takes out the compositor's jitter and passes a real hitch through,
//!   4. `Session.pump()` so a script saved on disk reloads under the running game,
//!   5. render the world as it stands between the last two steps (what the
//!      accumulator owes says where), draw the HUD (`Label` components) and
//!      the screens over it on a second encoder, and present (vsync) — into
//!      the swapchain itself when the surface offered `RGBA8Unorm`, else into
//!      an offscreen frame the present pass copies into whatever the surface
//!      did offer (`drawFrame`, docs/RENDERING.md -> "The swapchain").
//!
//! `--headless` keeps the pre-window behaviour (a 60 Hz loop with no GPU) for
//! CI, and `--seconds N` stops after N simulated seconds so a test can run the
//! real thing and still exit.
const std = @import("std");
const sdl3 = @import("sdl3");
const wgpu = @import("wgpu");
const platform = @import("../platform/window_sdl3.zig");
const steam = @import("../native/steam.zig");
const system_voice = @import("../platform/system_voice.zig");
const device_mod = @import("../gpu/device.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const frame_costs = @import("../gpu/frame_costs.zig");
const surface_format = @import("../gpu/surface_format.zig");
const surface_present = @import("../gpu/surface_present.zig");
const pipeline_share = @import("../gpu/pipeline_share.zig");
const hud_dvui = @import("../gpu/hud_dvui.zig");
const ops_mod = @import("../ops/ops.zig");
const World = @import("../ecs/world.zig").World;
const audio_ops = @import("../ops/audio_ops.zig");
const gameflow_ops = @import("../ops/gameflow_ops.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const player_ops = @import("../ops/player_ops.zig");
const screen_files = @import("../project/screen_files.zig");
const window_ops = @import("../ops/window_ops.zig");
const language_ops = @import("../ops/language_ops.zig");
const input_map = @import("input_map.zig");
const local_players = @import("local_players.zig");
const harness = @import("../harness/harness.zig");
const sdl_keys = @import("sdl_keys.zig");
const launch_mod = @import("../package/launch.zig");
const frame_pacer = @import("frame_pacer.zig");
const startup_mod = @import("startup.zig");
const typing_host = @import("typing_host.zig");
const adapter_class = @import("../gpu/adapter_class.zig");
const lit_ahead = @import("../gpu/lit_ahead.zig");
const meanwhile = @import("../gpu/meanwhile.zig");
const pipeline_builder = @import("../gpu/pipeline_builder.zig");
const pacing_mod = @import("../harness/pacing.zig");
const frame_clock_mod = @import("frame_clock.zig");
const frame_steps_mod = @import("frame_steps.zig");
const smooth_motion = @import("../scene/smooth_motion.zig");

const Session = ops_mod.Session;
/// The project logger: `std.log` in a real build; in a test an `err` line
/// (a refused frame, `drawFrame`) is printed rather than failing the run.
const log = @import("../util/log.zig").scoped(.run);

/// Longest real-time step folded into the accumulator: a stall (window drag,
/// breakpoint) must not fast-forward the simulation.
const max_frame_seconds: f64 = 0.25;

/// **How the game window loads assets** (docs/ASSETS.md → "Loading in the
/// background"): off the frame, so a level of big models starts at once and
/// fills in. `--headless`, `--replay` and every test render nothing or render
/// synchronously; what the game SIMULATES never depends on it either way —
/// assets are not world state.
pub const window_asset_loading: @import("../assets/cache.zig").Loading = .background;

/// Install the project's saved icon at launch. SDL copies it before the source
/// surface/pixels are freed; editor metadata changes take effect next launch.
pub fn applyWindowIcon(allocator: std.mem.Allocator, project: *const ops_mod.Project, window: sdl3.video.Window) !void {
    const settings = try project.manifest().metadataSettings();
    if (settings.icon.len == 0) return;
    var source = try @import("../project/icon.zig").load(allocator, project, settings.icon);
    defer source.deinit(allocator);
    var image = try @import("../package/icon_formats.zig").resize(allocator, source, 256);
    defer image.deinit(allocator);
    const surface = try sdl3.surface.Surface.initFrom(image.width, image.height, .array_rgba_32, image.rgba);
    defer surface.deinit();
    try window.setIcon(surface);
}

/// What the standalone runtime needs. Everything but the project directory has
/// a default, so a packaged game is one call with three fields set.
pub const Options = struct {
    allocator: std.mem.Allocator,
    /// For the project's file I/O and the headless loop's sleep.
    io: std.Io,
    /// The project directory (must hold `project.json`).
    project_dir: []const u8 = ".",
    /// No window and no GPU: tick at 60 Hz until `seconds` or Ctrl+C (CI).
    headless: bool = false,
    /// Stop after this many **simulated** seconds; null runs until the window
    /// closes (or Ctrl+C when headless).
    seconds: ?f64 = null,
    /// Window size in pixels.
    width: ?u32 = null,
    height: ?u32 = null,
    /// Open the window full screen at the desktop resolution.
    fullscreen: ?bool = null,
    /// Null inherits project.json; false requests an unlocked present mode.
    vsync: ?bool = null,
    /// Window title; null uses the project's name.
    title: ?[]const u8 = null,
    /// Append " - zigame" to the title. True for `zigame run` (a dev window,
    /// worth labelling); false for a packaged game, whose window carries only
    /// its own name.
    brand_title: bool = true,
    /// The project's native code: `zigame run` builds `src/`
    /// when it changed; a packaged game only loads the `.native/` library its
    /// bundle carries and never looks for a compiler.
    native: @import("../native/native.zig").Mode = .build,
    /// **Watch a recording** (`zigame run --replay r.replay --watch`): the
    /// window plays it in real time in THIS session — its scene, its screens,
    /// its rows injected on their frames exactly as the `replay` op injects
    /// them — instead of taking the keyboard, and closes after its last
    /// frame. What a person sees of a bug report, and how the pacing line is
    /// measured on a real playthrough (docs/RENDERING.md -> "Smooth motion").
    /// Borrowed; a windowed run only.
    watch: ?*const harness.Replay = null,
    /// Headless: called every `Periodic.interval_seconds` of the loop's
    /// seconds (`zigame serve`'s status line).
    periodic: ?Periodic = null,
};

/// A call the headless loop makes now and then.
pub const Periodic = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, session: *Session, seconds: f64) void,
    interval_seconds: f64 = 10,
};

/// What the run did — the CLI prints it and tests assert on it.
pub const Summary = struct {
    /// Rendered frames (0 when headless).
    frames: u64 = 0,
    /// Fixed simulation steps taken.
    steps: u64 = 0,
    /// Simulated seconds (`steps` × 1/60).
    simulated_seconds: f64 = 0,
    /// Whole steps a frame owed and dropped because its steps had already
    /// cost a step's worth of real time (`frame_steps.zig`): the game ran
    /// slower than real time.
    dropped_steps: u64 = 0,
    /// The window was closed or Esc was pressed (rather than `seconds` elapsing).
    quit_requested: bool = false,
    /// CPU nanoseconds spent drawing the HUD over the whole run (0 when no
    /// scene had a visible `Label`). Divided by `frames` in the closing log
    /// line, this is what a HUD costs per frame.
    hud_ns: u64 = 0,
    /// Process start to the first frame on screen, phase by phase
    /// (`runtime/startup.zig`); complete once a windowed run drew a frame.
    startup: startup_mod.Timeline = .{},
    /// How evenly the whole run's frames reached the screen (`FramePacing`).
    pacing: FramePacing.Summary = .{},
    /// A watched recording: the frames it ran and the state digest after the
    /// last — the number `zigame run --replay` (no window) prints for the
    /// same file.
    watched_frames: u64 = 0,
    final_digest: ?u64 = null,
};

/// **The game window's frame, in parts** (the pacing line's worst frame,
/// `harness/pacing.zig`): reading the keys and pads, the fixed steps and the
/// hot reload, acquiring the swapchain image (vsync, or a GPU still busy),
/// drawing the world and the HUD, and presenting.
pub const FramePart = enum { input, tick, wait, draw, present };

/// The game window's pacing record.
pub const FramePacing = pacing_mod.Pacing(FramePart);

/// Seconds between the game window's pacing lines in the log.
const pacing_report_seconds: f64 = 5.0;

/// What this runner adds to the errors the session itself can return
/// (`Session.OpenError` from `run`, `api.Error` from the play op).
pub const Error = error{
    /// SDL could not open a window (no display, no video driver).
    WindowCreate,
    /// wgpu could not reach a GPU through that window.
    DeviceCreate,
    /// The project's first scene is missing or holds something this engine
    /// cannot read; the log says what.
    SceneNotLoaded,
};

/// Open `options.project_dir`, load its default scene and play it. The entry a
/// packaged game calls (through `runLaunched`); `zigame run` uses `runSession`
/// so it can report a bad project directory in its own words.
pub fn run(options: Options) !Summary {
    const session = try Session.openWith(options.allocator, options.io, options.project_dir, sessionOptions(options));
    defer session.deinit();
    session.loadDefaultScene() catch |err| {
        log.err("{s} did not load ({s}); there is nothing to play", .{ session.project.defaultScenePath(), @errorName(err) });
        return @as(Error, error.SceneNotLoaded);
    };
    return runSession(session, options);
}

/// **What this host says about the session it opens** (docs/AUDIO.md →
/// "Devices"): a game window — `zigame run`'s, or a packaged game's, which is
/// this same host — has a person in front of it, so its session opens the
/// platform's sound device; `--headless` opens none. `ZIGAME_AUDIO` still
/// overrides either (`none` mutes a run), and a device that will not open
/// leaves the game silent, never unstarted.
pub fn sessionOptions(options: Options) Session.OpenOptions {
    return .{ .audio_host = if (options.headless) .headless else .window, .native = options.native };
}

/// Play an already-open session (its default scene is expected to be loaded).
pub fn runSession(session: *Session, options: Options) !Summary {
    const window = try windowOptions(session.project.manifest(), options);
    // A headless game only needs a GPU if a script asks for a photo.
    if (comptime !windowless) if (options.headless and session.renderer == null) {
        var camera = HeadlessCamera{ .host = session };
        camera.attach();
        defer camera.deinit();
        return runHeadless(session, options, window);
    };
    if (options.headless) return runHeadless(session, options, window);
    if (comptime windowless) return @as(Error, error.WindowCreate);
    return runWindowed(session, options, window);
}

/// **A binary with no window code** (`zigame-server`, `src/server_main.zig`):
/// its root says `zigame_windowless`, and then `runSession` never reaches the
/// window, so SDL3, wgpu and the renderer are not compiled into it — its module
/// does not even have them (docs/NETWORKING.md -> "The container"). Asked for
/// a window anyway, it answers `error.WindowCreate`, as a machine with no
/// display does.
pub const windowless = @hasDecl(@import("root"), "zigame_windowless") and @import("root").zigame_windowless;

/// A GPU opened only if a script takes a picture in a headless run,
/// including a test or the second session that plays a recording. In a binary
/// with no graphics code there is none to open: this attaches nothing, and a
/// script that takes a photo is told so (`photo_file.reason`).
pub const HeadlessCamera = struct {
    host: *Session,
    renderer: if (windowless) void else ?@import("../gpu/headless.zig").SessionRenderer = if (windowless) {} else null,

    /// The host outlives the sessions that borrow this camera.
    pub fn attach(self: *HeadlessCamera) void {
        if (comptime windowless) return;
        self.host.photos.camera = .{ .ctx = self, .draw = draw };
    }

    /// Release the camera before the host's allocator.
    pub fn deinit(self: *HeadlessCamera) void {
        if (comptime windowless) return;
        self.host.photos.camera = null;
        if (self.renderer) |*renderer| renderer.deinit();
    }

    fn draw(ctx: *anyopaque, allocator: std.mem.Allocator, session: *Session, width: u32, height: u32) ![]u8 {
        const self: *HeadlessCamera = @ptrCast(@alignCast(ctx));
        if (self.renderer == null) self.renderer = try @import("../gpu/headless.zig").SessionRenderer.init(self.host.allocator, self.host.project.root);
        return self.renderer.?.renderer().renderSession(allocator, session, .game, width, height);
    }
};

pub fn windowOptions(manifest: *const @import("../project/manifest.zig").Manifest, options: Options) !@import("../project/manifest.zig").Window {
    var window = manifest.window orelse @import("../project/manifest.zig").Window{};
    if (options.title) |title| window.title = title;
    if (options.width) |width| window.width = width;
    if (options.height) |height| window.height = height;
    if (options.fullscreen) |fullscreen| window.fullscreen = fullscreen;
    if (options.vsync) |vsync| window.vsync = vsync;
    try window.validate();
    if (window.title.len == 0) window.title = manifest.name;
    return window;
}

/// What a packaged game's command line may still say; everything else about
/// the window comes from the launch file.
pub const LaunchOverrides = struct {
    /// `--headless`: tick with no window (what a packaging test uses).
    headless: bool = false,
    /// `--seconds N`: stop after N simulated seconds.
    seconds: ?f64 = null,
};

/// **Launcher mode** — the entry of a packaged game (`zigame build`,
/// docs/PACKAGING.md). The executable found a `zigame-launch.json` next to
/// itself, so it plays the project that file names, in the window that file
/// describes, with no editor, no MCP server and no agent. It is `run` with the
/// launch file's fields filled in; *when* to take this path is the CLI's
/// decision (`cli/commands.zig`).
pub fn runLaunched(allocator: std.mem.Allocator, io: std.Io, found: *const launch_mod.Found, overrides: LaunchOverrides) !Summary {
    return run(launchedOptions(allocator, io, found, overrides));
}

/// What `runLaunched` runs: the launch file's window, no brand, and native
/// code only as the bundle's prebuilt library (D30 (9)).
pub fn launchedOptions(allocator: std.mem.Allocator, io: std.Io, found: *const launch_mod.Found, overrides: LaunchOverrides) Options {
    const config = found.config();
    return .{
        .allocator = allocator,
        .io = io,
        .project_dir = found.project_dir,
        .headless = overrides.headless,
        .seconds = overrides.seconds,
        .width = config.width,
        .height = config.height,
        .fullscreen = config.fullscreen,
        .vsync = config.vsync,
        .title = if (config.title.len > 0) config.title else null,
        .brand_title = false,
        .native = .prebuilt,
    };
}

/// The pre-window behaviour: tick at a fixed 60 Hz with no GPU, for CI and for
/// machines with no display.
fn runHeadless(session: *Session, options: Options, window: @import("../project/manifest.zig").Window) !Summary {
    var summary = Summary{};
    session.ui_width = window.width;
    session.ui_height = window.height;
    // A game starts at its title screen (docs/UI.md -> "Screens"). The editor
    // and a play test load the same scene without one; this host IS the game.
    try session.startGame();
    try recordStartUi(session);
    // Real time, frame by frame against a deadline (`frame_pacer.zig`): a
    // fixed sleep after each frame ran at half speed on Windows' timer.
    var system_clock = frame_pacer.SystemClock.init(options.io);
    defer system_clock.deinit();
    var pacer = frame_pacer.Pacer.start(system_clock.clock().now(), frame_pacer.period_60hz_ns);
    var next_periodic: f64 = if (options.periodic) |periodic| periodic.interval_seconds else 0;
    while (true) {
        // One step a turn, whatever speed the game asks for, and what is left of a
        // film the player skipped. A live network session runs the ticks at the
        // peers' pace (docs/NETWORKING.md); the seconds then count the loop's own.
        if (session.net_live != null) {
            summary.steps += session.advance(Session.fixed_dt);
        } else {
            session.tick(Session.fixed_dt);
            summary.steps += 1 + session.playSkipped(null);
        }
        summary.simulated_seconds += Session.fixed_dt;
        if (options.periodic) |periodic| {
            if (summary.simulated_seconds >= next_periodic) {
                next_periodic += periodic.interval_seconds;
                periodic.call(periodic.ctx, session, summary.simulated_seconds);
            }
        }
        _ = session.pump();
        // The same "a load stopped play" branch as the window: headless used
        // to stay stopped after a `load_scene` row, which a window never did.
        if (session.play_state != .playing) session.resumeGameAfterLoad();
        if (session.quit_requested) {
            summary.quit_requested = true;
            return summary;
        }
        if (options.seconds) |limit| {
            if (summary.simulated_seconds >= limit) return summary;
        }
        pacer.wait(system_clock.clock()) catch {
            summary.quit_requested = true;
            return summary;
        };
    }
}

/// The window: SDL + wgpu + the shared `WorldRenderer`, on the scene's camera.
fn runWindowed(session: *Session, options: Options, settings: @import("../project/manifest.zig").Window) !Summary {
    // Startup, phase by phase (docs/TESTING.md -> "Targets": under a second).
    const entered = std.Io.Timestamp.now(options.io, .awake).nanoseconds;
    var timeline = startup_mod.Timeline.begin(startup_mod.process_started_ns orelse entered);
    timeline.mark(.session, entered);
    var title_buffer: [@import("../project/manifest.zig").Window.max_title_bytes + 16]u8 = undefined;
    const title = windowTitle(&title_buffer, settings.title, options.brand_title);

    // Through the one door: SDL clears XDG_ACTIVATION_TOKEN when it shows a
    // Wayland window, which libc must do to a copy of the environment.
    platform.startSdl(.{ .video = true, .events = true }) catch return error.WindowCreate;
    defer {
        sdl3.quit(.{ .video = true, .events = true });
        sdl3.shutdown();
    }

    // A real game window: the OS frame and title bar, unlike the editor's
    // client-side decorations (`platform.Window.init`, which also installs a
    // title-bar hit test that would eat clicks at the top of the game).
    // Metal-ready from the start on macOS, where the surface is SDL's
    // `CAMetalLayer` (`platform.createWgpuSurface`); never elsewhere.
    const handle = sdl3.video.Window.init(title, settings.width, settings.height, .{
        .resizable = true,
        .high_pixel_density = true,
        .fullscreen = settings.fullscreen,
        .metal = platform.metal_window,
    }) catch return error.WindowCreate;
    defer handle.deinit();
    applyWindowIcon(options.allocator, &session.project, handle) catch |err| {
        log.warn("game icon could not be loaded ({s})", .{@errorName(err)});
    };
    var window = platform.Window{ .handle = handle, .content_scale = handle.getDisplayScale() catch 1.0 };
    timeline.mark(.window, std.Io.Timestamp.now(options.io, .awake).nanoseconds);

    // A watched recording is never interactive play. On a direct launch
    // Steam needs to hook the overlay before the graphics device exists.
    session.interactive_play = options.watch == null;
    var service: if (steam.enabled) steam.Client else void = if (steam.enabled) .{} else {};
    if (comptime steam.enabled) service.start(session);
    defer if (comptime steam.enabled) service.stop(session);

    // The swapchain in a format the surface offers: the world's own when it
    // can (drawn straight in), else one the present pass copies the frame to.
    var gpu = device_mod.GpuDevice.initWithOptions(&window, .{
        .vsync = settings.vsync,
        .direct_formats = &surface_format.world_direct,
    }) catch return error.DeviceCreate;
    defer gpu.deinit();
    timeline.mark(.gpu, std.Io.Timestamp.now(options.io, .awake).nanoseconds);
    // The 3D models on a screen have a renderer of their own (`gpu/model_views.zig`): with
    // the pipelines shared, none is compiled again on the frame the first is shown. And light
    // that bounces comes in behind the frames through what is kept there (`gpu/light_behind.zig`).
    const has_models = screen_files.doesAnySay(options.allocator, &session.project, "\"ModelView\"");
    pipeline_share.enable(gpu.device, gpu.instance) catch {};
    defer pipeline_share.disable(gpu.device);
    // A frame may wait for seconds there, and not for the window or for the match.
    // So may what is made before the first.
    if (adapter_class.current().compilesSlowly()) Halted.follow(session);
    defer Halted.unfollow();
    var graphics = Graphics.init(options.allocator, gpu.device, gpu.queue, gpu.plan, session.project.root, &session.world, session.project.manifest().rendering orelse .{});
    defer graphics.deinit();
    session.photos.camera = graphics.photoCamera(gpu.instance);
    session.photos.desktop = @import("../platform/photo_desktop.zig").desktop;
    defer {
        session.photos.camera = null;
        session.photos.desktop = null;
    }
    defer if (endsLater(session, &graphics.renderer, gpu.waitsForCard())) window.hide();
    // A recording is shown as a still picture has it, however long that takes.
    if (options.watch != null) graphics.renderer.bounced.behind.patience = null;
    if (has_models) lit_ahead.expectModels(&graphics.renderer.pipeline);
    graphics.renderer.setAssetLoading(window_asset_loading);
    graphics.renderer.setAssetUse(if (options.native == .build) .live else .packaged);
    // A person watches this window: it may draw smaller to hold the frame rate
    // the project or the player asks for, as far as its screen shows it
    // (docs/RENDERING.md -> "Holding a frame rate").
    graphics.renderer.frame_rate.on = true;
    if (settings.vsync) graphics.renderer.frame_rate.screen = window.refreshRate();
    timeline.mark(.renderer, std.Io.Timestamp.now(options.io, .awake).nanoseconds);

    session.ui_width = gpu.width;
    session.ui_height = gpu.height;
    // The window's controllers are the game's rumble too (docs/PROJECT_FORMAT.md
    // -> "Rumble"); the headless loop has none, so its requests are only rows.
    session.setHaptics(sdl_keys.hapticsDevice());
    defer session.setHaptics(null);
    // …and the system's voice reads its menus to a player who asks for it
    // (docs/CONTROLS.md -> "Read aloud"); nothing is started until then.
    var voice = system_voice.SystemVoice.init(options.allocator, options.io);
    defer voice.deinit();
    session.setVoice(voice.voice());
    defer session.setVoice(null);
    // A person watches this window: every frame is drawn between the last
    // two fixed steps (docs/RENDERING.md -> "Smooth motion").
    session.present_smoothly = true;
    // People hold the controllers, so a local match begins on the join screen.
    session.local_people = options.watch == null;
    if (options.watch) |recording| {
        try startWatching(session, recording);
    } else {
        tellLanguages(session);
        try session.startGame();
        try recordStartUi(session);
    }
    // The player's full-screen choice (their options), now and when it moves.
    var display = gameflow_ops.DisplayFollower{};
    timeline.mark(.start, std.Io.Timestamp.now(options.io, .awake).nanoseconds);
    if (startup_mod.modeNote(@import("builtin").mode)) |note| log.info("{s}", .{note});
    log.info("{s}: playing standalone at {d}x{d} ({d} entities); close the window to quit", .{
        session.project.manifest().name,
        gpu.width,
        gpu.height,
        session.world.entityCount(),
    });

    var feed = input_map.KeyFeed{};
    var held = input_map.HostInput{};
    // The same for everyone but player 1 at this machine.
    var others = local_players.OtherPlayers{};
    // What the recorder has already written down (`zigame run --record`), so an
    // input is recorded once when it goes down and once when it comes up rather
    // than every frame it is held.
    var recorded = local_players.Recorded{};
    // Keys whose `key_down` arrived this frame, and the wheel's notches; merged
    // into `held` so a tap that is already back up by the time the state is
    // polled is not lost.
    var quick = input_map.Quick{};
    var look = input_map.Look{};
    var summary = Summary{};
    var accumulator: f64 = 0;
    // The time each frame is told passed: one refresh, however unevenly the
    // compositor wakes the loop; a real hitch whole (`frame_clock.zig`).
    var frame_clock: frame_clock_mod.FrameClock = .{};
    var last_time = window.getTime();
    // The pacing line every five seconds, and the whole run's in the closing
    // line (docs/RENDERING.md -> "Smooth motion").
    var pacing_window: FramePacing = .{};
    var pacing_run: FramePacing = .{};
    var last_report = last_time;
    var watching: ?frame_steps_mod.Watching = if (options.watch) |recording| .{ .recording = recording } else null;
    var last_cursor_locked = false;
    var last_cursor_visible = true;
    var typing: typing_host.TypingHost = .init(session.host_allocator, window.handle);
    typing.connect(session);
    defer typing.deinit(session);

    while (true) {
        if (comptime steam.enabled) service.pump();
        var parts: [FramePacing.part_count]u64 = @splat(0);
        // The frame's own span, top of the loop to after its present: the
        // time between two presents, split into exactly the parts below.
        const frame_top = window.getTime();
        var lap = frame_top;
        // 1. Events. The held set is polled below; a key that goes down and up
        //    inside one frame is caught here so a tap is never lost.
        var quit = false;
        while (sdl3.events.poll()) |event| switch (event) {
            .quit, .terminating, .window_close_requested => quit = true,
            .key_down => |key| {
                if (key.key == .escape and escapeQuits(session)) quit = true;
                sdl_keys.noteDown(&quick.down, key.scancode);
                if (options.watch == null) typing.take(session, event);
            },
            .text_input, .text_editing => if (options.watch == null) typing.take(session, event),
            .mouse_button_down => |mouse| switch (mouse.button) {
                .left => quick.down.add("Mouse1"),
                .right => quick.down.add("Mouse2"),
                .middle => quick.down.add("Mouse3"),
                else => {},
            },
            .mouse_wheel => |wheel| {
                quick.wheel += wheel.scroll_y;
            },
            else => {},
        };
        if (quit) {
            summary.quit_requested = true;
            break;
        }

        // Apply cursor lock/visibility requested by scripts (`zigame.input.set_cursor_*`),
        // given back while a menu or a window over the game is up.
        const cursor = Cursor.of(session);
        if (cursor.is_locked != last_cursor_locked) {
            window.setRelativeMouse(cursor.is_locked);
            _ = sdl3.mouse.getRelativeState();
            last_cursor_locked = cursor.is_locked;
        }
        if (cursor.is_visible != last_cursor_visible) {
            if (cursor.is_visible) sdl3.mouse.show() catch {} else sdl3.mouse.hide() catch {};
            last_cursor_visible = cursor.is_visible;
        }

        // 2. Input → scripts (the whole window owns the keyboard, the
        //    controllers and the mouse here).
        // A watched recording says which controllers there are, too.
        if (options.watch == null) sdl_keys.collectPlayers(.{
            .controllers = &session.controllers,
            .first = &held,
            .others = &others,
            .match = session.matchPlayer() != null,
        }) else held.clear();
        quick.into(&held);
        if (options.watch == null and session.isTyping()) typing_host.spell(&held, typing_host.written);
        const mouse = sdl3.mouse.getState();
        const logical = window.handle.getSize() catch .{ 1, 1 };
        const physical = window.framebufferSize();
        if (logical[0] > 0 and logical[1] > 0) {
            held.pointer(mouse[1] * @as(f32, @floatFromInt(physical.width)) / @as(f32, @floatFromInt(logical[0])), mouse[2] * @as(f32, @floatFromInt(physical.height)) / @as(f32, @floatFromInt(logical[1])), .{ mouse[0].left, mouse[0].right, mouse[0].middle });
        }
        session.ui_width = physical.width;
        session.ui_height = physical.height;
        if (options.watch == null) {
            session.setEdges(coveredEdges(window.handle, logical, .{ physical.width, physical.height }));
            typing.follow(session, logical);
        }
        // The real time this frame simulates, known before its steps: they share the look.
        const now = window.getTime();
        const interval = now - last_time;
        const real_seconds = frame_clock.next(@min(interval, max_frame_seconds));
        last_time = now;
        look.into(&held, mouseMotion(), frame_steps_mod.due(session, accumulator, real_seconds), session.even_look);
        // A watched recording is the only input: the person's keys would
        // play a different game than the one recorded.
        if (options.watch == null) {
            // The keys to the keyboard's seat (the join screen); the pointer stays player 1's.
            (local_players.Frame{ .controllers = &session.controllers, .first = &held, .others = &others, .match = session.matchPlayer() != null }).finish();
            if (session.scriptInput()) |snapshot| feed.apply(snapshot, &held);
            others.apply(session);
            // 2b. …and into the recording, if one is running. This is what makes a
            //     `.replay` a record of a PERSON playing, not only of injected
            //     input: the same rows a test or the agent would have written.
            recordInput(session, &recorded, &held, &others);
        }

        // The steps below and the picture are one frame to the perf monitor,
        // however many steps it owes (docs/TESTING.md → "The perf monitor").
        session.beginHostFrame();
        // 3. Fixed simulation steps from the real elapsed time.
        lap = lapPart(&parts, .input, &window, lap);
        var over_time = false;
        const steps_before = summary.steps;
        var frame_dropped: u32 = 0;
        if (watching) |*recorded_run| {
            const stepped = try frame_steps_mod.watch(session, recorded_run, real_seconds, &accumulator, &summary.simulated_seconds);
            summary.steps += stepped.steps;
        } else if (session.net_live != null) {
            // The live driver decides how many ticks the peers allow; the
            // seconds count the loop's own (a match waiting for a player
            // still ends when asked).
            accumulator += real_seconds;
            summary.steps += session.advance(accumulator);
            summary.simulated_seconds += accumulator;
            accumulator = 0;
            if (options.seconds) |limit| {
                if (summary.simulated_seconds >= limit) over_time = true;
            }
        } else {
            // As many steps as it owes, until they have cost a step's worth
            // of real time: a game whose steps cost more slows down rather
            // than owing every frame more (`frame_steps.zig`).
            const stepped = frame_steps_mod.run(session, real_seconds, &accumulator, &summary.simulated_seconds, options.seconds);
            summary.steps += stepped.steps;
            summary.dropped_steps += stepped.dropped;
            frame_dropped = stepped.dropped;
            if (stepped.over_time) over_time = true;
        }
        quick.stepped(summary.steps - steps_before);
        look.stepped(summary.steps - steps_before);

        // 4. Hot reload: a saved script re-runs in place; a saved scene file
        //    replaces the world (which stops play, so play again).
        _ = session.pump();
        // A scene load (a reaction row, a hot reload) stops play and takes
        // every screen down; the session says what comes back up — a new
        // scene's start screens, or, for a reload of the open one (Retry), the
        // HUD and no start screen (`Session.resumeGameAfterLoad`). A watched
        // recording steps on like the `replay` op does.
        if (session.play_state != .playing and options.watch == null) session.resumeGameAfterLoad();
        // A `quit_game` reaction row closed the game.
        if (session.quit_requested) {
            summary.quit_requested = true;
            break;
        }
        _ = display.follow(session, @ptrCast(@constCast(&handle)), switchFullscreen);

        lap = lapPart(&parts, .tick, &window, lap);
        const frame_steps: u32 = @intCast(@min(summary.steps - steps_before, std.math.maxInt(u32)));
        // How far into the next step real time is: where between the last
        // two steps this frame draws the world.
        const presentation = session.presentationAt(accumulator / Session.fixed_dt);

        // 5. Render the world into the swapchain and present.
        const size = window.framebufferSize();
        if (size.width != gpu.width or size.height != gpu.height) gpu.resize(size.width, size.height);
        // Timed on the session's clock, less the wait for a swapchain image
        // (vsync, the compositor: not the game's work), and billed to the
        // next frame the tick closes, so `get_perf` and the timings split
        // carry the render as they do in the editor (docs/TESTING.md → "The
        // perf monitor").
        const render_clock = session.perfClock();
        const render_started = render_clock.now();
        const waited_before = parts[@backingInt(FramePart.wait)];
        var render_ns: u64 = 0;
        graphics.renderer.work = .{ .clock = if (session.perf.enabled) render_clock else null };
        if (renderFrame(session, &graphics, &gpu, &window, &parts, presentation)) {
            summary.frames += 1;
            if (summary.frames == 1) {
                timeline.mark(.frame, std.Io.Timestamp.now(options.io, .awake).nanoseconds);
                summary.startup = timeline;
                var line_buffer: [192]u8 = undefined;
                var line = std.Io.Writer.fixed(&line_buffer);
                timeline.write(&line) catch {};
                log.info("startup: {s}", .{line.buffered()});
            }
            if (graphics.overlay) |live| summary.hud_ns += live.last_draw_ns;
            const stats = graphics.renderer.frameStats();
            const render_elapsed = render_clock.now() - render_started;
            const waited: i96 = @intCast(parts[@backingInt(FramePart.wait)] - waited_before);
            render_ns = if (render_elapsed > waited) @intCast(render_elapsed - waited) else 0;
            session.noteRender(.{
                .ns = render_ns,
                .made = frame_costs.madeBy(&graphics.renderer),
                .work = graphics.renderer.work.times,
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
            });
            const frame: FramePacing.Frame = .{
                .interval_ns = @intFromFloat(@max(window.getTime() - frame_top, 0) * 1e9),
                .steps = frame_steps,
                .dropped = frame_dropped,
                .shown_ns = session.shownNanoseconds(presentation),
                .time_scale = session.windowScale(),
                .parts_ns = parts,
            };
            pacing_window.note(frame);
            pacing_run.note(frame);
        }
        // The frame to the perf monitor: everything between two pictures but
        // the wait for the swapchain — the frames really on screen, not each
        // step on its own (a 100,000-sprite game read 38 ms a frame while its
        // pictures came 400 ms apart, 2026-12-08).
        var frame_ns: u64 = 0;
        for (parts, 0..) |part_ns, index| {
            if (index != @backingInt(FramePart.wait)) frame_ns += part_ns;
        }
        session.endHostFrame(frame_ns, render_ns);
        if (now - last_report >= pacing_report_seconds) {
            log.info("{f}", .{pacing_window.summary()});
            const rate = &graphics.renderer.frame_rate;
            const hold = &rate.hold;
            if (rate.quality.request != null) {
                const scene = &graphics.renderer.pipeline;
                log.info("picture quality {t}, scene {d} x {d} on {d} x {d}", .{ graphics.renderer.picture_quality, scene.width, scene.height, gpu.width, gpu.height });
            }
            if (!rate.quality.frozen) {
                if (hold.usual()) |milliseconds| log.info("holding {d:.0} frames a second: drawn at {d:.2} of the screen's side, {d:.1} ms of GPU work a frame of the {d:.1} it may take", .{ hold.asked.frame_rate, hold.scale, milliseconds, hold.budget() });
            }
            // The window may be on another screen by now.
            if (settings.vsync) graphics.renderer.frame_rate.screen = window.refreshRate();
            pacing_window.reset();
            last_report = now;
        }

        const watched_all = if (watching) |*recorded_run| recorded_run.over else false;
        if (over_time or watched_all) break;
    }
    // A frame cut short by a quit is not judged.
    session.perf.host_frame = null;
    summary.pacing = pacing_run.summary();
    if (options.watch != null) {
        summary.watched_frames = session.frame;
        summary.final_digest = session.stateDigest();
    }

    if (session.scriptInput()) |snapshot| feed.release(snapshot);
    sdl_keys.closeGamepads();
    log.info("standalone stopped: {d} frames, {d} steps, {d:.2} simulated seconds, HUD {d:.3} ms/frame", .{
        summary.frames,
        summary.steps,
        summary.simulated_seconds,
        hudMsPerFrame(summary),
    });
    log.info("whole run {f}", .{summary.pacing});
    return summary;
}

/// Bill the time since `since` to `part` and answer when the next lap starts.
fn lapPart(parts: *[FramePacing.part_count]u64, part: FramePart, window: *platform.Window, since: f64) f64 {
    const now = window.getTime();
    parts[@backingInt(part)] += @intFromFloat(@max(now - since, 0) * 1e9);
    return now;
}

/// **The start of a watched recording**, as the `replay` op starts its
/// second session: the recording's scene loaded fresh (frame 0), playing, and
/// the screens it was recorded with up — never the game's start screen, which
/// the recording either has in its header or never saw.
pub fn startWatching(session: *Session, recording: *const harness.Replay) !void {
    if (recording.header.scene.len != 0) {
        try session.ops().loadScene(recording.header.scene);
    } else {
        try session.loadDefaultScene();
    }
    session.players.watched = true;
    try session.ops().setPlayState(.playing);
    window_ops.playAgain(session, recording);
    for (recording.header.screens) |name| if (name.len != 0) try session.showScreenNamed(name, false);
    player_ops.playAsRecorded(session, &recording.header);
}

/// Average HUD CPU cost per rendered frame, in milliseconds.
fn hudMsPerFrame(summary: Summary) f64 {
    if (summary.frames == 0) return 0;
    return @as(f64, @floatFromInt(summary.hud_ns)) / @as(f64, @floatFromInt(summary.frames)) / 1_000_000.0;
}

/// **What the game window draws with**, built for the surface's `plan`
/// (docs/RENDERING.md -> "The swapchain"): the world renderer, the HUD and
/// screens overlay, and the presenter that takes the frame to the swapchain.
/// Every pipeline in it but the present pass is built for
/// `plan.renderFormat()` — the world renderer's `RGBA8Unorm` on either route —
/// and never for the swapchain's, which on the present-pass route is another.
/// `runWindowed` builds one per window; the frame tests build theirs the same
/// way (`standalone_surface_tests.zig`).
pub const Graphics = struct {
    /// Lend the game's device for player photos, including in packaged games.
    pub fn photoCamera(self: *Graphics, instance: wgpu.WGPUInstance) @import("../ops/photo_ops.zig").Camera {
        self.renderer.setInstance(instance);
        return .{ .ctx = self, .draw = drawPhoto };
    }

    fn drawPhoto(ctx: *anyopaque, allocator: std.mem.Allocator, session: *Session, width: u32, height: u32) ![]u8 {
        const self: *Graphics = @ptrCast(@alignCast(ctx));
        self.renderer.chunk_source = &session.procgen.registry;
        var camera = world_renderer.gameCamera(&session.world);
        return @import("../gpu/headless.zig").renderSessionToPixels(allocator, &self.renderer, self.renderer.instance.?, session, camera.camera(), width, height, self.overlay);
    }

    renderer: world_renderer.WorldRenderer,
    presenter: surface_present.Presenter,
    /// HUD text and the screens; null on a host that could not give dvui
    /// its hidden window — the game then draws no HUD, and the overlay said why.
    overlay: ?*hud_dvui.HudOverlay,

    /// `asset_root` is the project's root, where models, textures and a
    /// screen's `Image` files are read from; `world` and
    /// `settings` are the scene it begins with and the project's.
    pub fn init(allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, plan: surface_format.Plan, asset_root: []const u8, world: *const World, settings: @import("../project/rendering_settings.zig").Settings) Graphics {
        var renderer = world_renderer.WorldRenderer.init(allocator, device, queue);
        renderer.setAssetRoot(asset_root);
        // Before the first frame, never on the frame a skinned mesh or
        // post-processing first appears (`WorldRenderer.warmUp`).
        renderer.warmUpFor(world, settings);
        const presenter = surface_present.Presenter.init(device, queue, plan);
        const overlay: ?*hud_dvui.HudOverlay = hud_dvui.HudOverlay.create(allocator, device, queue, presenter.renderFormat(), true) catch null;
        if (overlay) |live| live.asset_root = asset_root;
        return .{ .renderer = renderer, .presenter = presenter, .overlay = overlay };
    }

    /// Release all three; before the device.
    pub fn deinit(self: *Graphics) void {
        if (self.overlay) |live| live.destroy();
        self.renderer.deinit();
        self.presenter.deinit();
        self.* = undefined;
    }
};

/// One frame into the current swapchain texture (`drawFrame`), presented.
/// Returns false when the swapchain had nothing to give (minimised,
/// mid-resize) or the world could not be rendered.
fn renderFrame(session: *Session, graphics: *Graphics, gpu: *device_mod.GpuDevice, window: *platform.Window, parts: *[FramePacing.part_count]u64, presentation: ?smooth_motion.Presentation) bool {
    var lap = window.getTime();
    const surface_texture = gpu.currentTexture() orelse {
        gpu.resize(gpu.width, gpu.height);
        return false;
    };
    lap = lapPart(parts, .wait, window, lap);
    session.pictureBegins();
    const view = wgpu.wgpuTextureCreateView(surface_texture.texture, null) orelse return false;
    defer wgpu.wgpuTextureViewRelease(view);

    // The swapchain image as a render target: never `deinit`ed here — the
    // device holds the reference and `gpu.present()` gives it back.
    const surface = world_renderer.ColorTarget{
        .texture = surface_texture.texture,
        .view = view,
        .width = gpu.width,
        .height = gpu.height,
    };
    if (!drawFrameAt(session, graphics, surface, presentation)) return false;
    lap = lapPart(parts, .draw, window, lap);
    gpu.present();
    _ = lapPart(parts, .present, window, lap);
    return true;
}

/// **Everything the game window shows, into one swapchain texture**: the
/// world, then the HUD and the screens over it (a scene fade last), drawn into
/// `presenter.target(surface)` — the swapchain itself when the surface offered
/// the world's `RGBA8Unorm`, else the offscreen frame — and then the present
/// pass that takes that frame into the surface's own format.
///
/// Split from `renderFrame` so a test can hand it a texture standing in for a
/// swapchain a real machine offers (`standalone_surface_tests.zig`). Returns
/// false when the frame could not be drawn — including a frame whose format
/// the world renderer or the HUD is not built for, which is refused rather
/// than handed to wgpu.
pub fn drawFrame(session: *Session, graphics: *Graphics, surface: world_renderer.ColorTarget) bool {
    return drawFrameAt(session, graphics, surface, null);
}

/// `drawFrame`, with the world (and the game camera, and the scene clock)
/// drawn between the last two fixed steps as `presentation` says
/// (`Session.presentationAt`, docs/RENDERING.md -> "Smooth motion"); null
/// draws them exactly as the last step left them.
pub fn drawFrameAt(session: *Session, graphics: *Graphics, surface: world_renderer.ColorTarget, presentation: ?smooth_motion.Presentation) bool {
    graphics.presenter.readBack(player_ops.colorChange(session) != null);
    const frame = graphics.presenter.target(surface) catch |err| {
        log.err("frame target not created: {s}", .{@errorName(err)});
        return false;
    };
    // The one check between a wiring mistake and an abort. A pass in another
    // format than its pipeline's is rejected at `wgpuCommandEncoderFinish`,
    // and wgpu-native's `wgpuQueueSubmit` of that command buffer is FATAL —
    // no error scope holds it (the Phase 15 Linux run died exactly there). So
    // a frame the world renderer or the HUD cannot draw into is refused.
    const frame_format = wgpu.wgpuTextureGetFormat(frame.texture);
    const hud_format = if (graphics.overlay) |live| live.targetFormat() else frame_format;
    if (frame_format != world_renderer.target_format or hud_format != frame_format) {
        log.err("the frame is {s}, the world renderer draws {s} and the HUD {s}; not drawn", .{
            surface_format.name(frame_format),
            surface_format.name(world_renderer.target_format),
            surface_format.name(hud_format),
        });
        return false;
    }
    var camera = world_renderer.gameCameraAt(&session.world, presentation);
    // The procedural worlds stream in `session.pump` around the game camera.
    graphics.renderer.chunk_source = &session.procgen.registry;
    graphics.renderer.assets.showPhotos(&session.photos.album);
    graphics.renderer.presentation = presentation;
    defer graphics.renderer.presentation = null;
    const settings = gameflow_ops.renderingSettings(session);
    // Before a scene's first frame, never on the one that first shows a thing.
    graphics.renderer.warmScene(&session.world, &session.prefabs, settings, true);
    graphics.renderer.renderWithSettings(&session.world, camera.camera(), &frame, session.shownElapsed(presentation), settings) catch |err| {
        log.err("render failed: {s}", .{@errorName(err)});
        return false;
    };
    // The HUD loads what the world pass just wrote, on its own encoder — and
    // the screens go over it the same way (docs/UI.md -> "Screens").
    if (graphics.overlay) |live| {
        session.ui_width = frame.width;
        session.ui_height = frame.height;
        @import("../gpu/screen_overlay.zig").draw(session, live, &graphics.renderer, frame.view, frame.width, frame.height);
    }
    graphics.presenter.submit(surface.view);
    return true;
}

/// **What goes on while a frame waits for the graphics driver**
/// (`gpu/meanwhile.zig`). The window keeps its last picture and answers its
/// system: Windows calls one dead that is silent for five seconds. A match hears
/// that this side is still there: it drops whoever is silent for as long. Nothing
/// of it reaches the game: what is pressed stays in the queue for the next frame,
/// and what the others sent stays on the wire.
pub const Halted = struct {
    /// Whose frames these are.
    threadlocal var playing: ?*Session = null;

    pub fn follow(session: *Session) void {
        playing = session;
        meanwhile.hook = &answer;
    }

    pub fn unfollow() void {
        meanwhile.hook = null;
        playing = null;
    }

    fn answer() void {
        sdl3.events.pump();
        const session = playing orelse return;
        if (session.net_live) |live| live.stillHere(sdl3.timer.getMillisecondsSinceInit());
    }
};

/// Whether the end of a run waits: for pipelines that are being made behind the
/// frames, each for seconds on a card whose driver is slow, or for a graphics
/// card that is busy (`GpuDevice.waitsForCard`). Not in front of a
/// player, who has closed the game: its sound ends here and it leaves its match,
/// its window is the caller's to hide.
pub fn endsLater(session: *Session, renderer: *const world_renderer.WorldRenderer, card_busy: bool) bool {
    const builder = &renderer.pipeline.builder;
    if (!card_busy and builder.inHand() == 0 and !builder.busy() and !renderer.bounced.behind.isAtWork()) return false;
    audio_ops.stopAudio(session);
    session.netLeave();
    return true;
}

/// The window caption, truncated to fit its buffer and NUL-terminated for SDL.
fn windowTitle(buffer: []u8, name: []const u8, branded: bool) [:0]const u8 {
    const suffix = if (branded) " - zigame" else "";
    const room = buffer.len - suffix.len - 1;
    const shown = name[0..@min(name.len, room)];
    const written = std.fmt.bufPrint(buffer, "{s}{s}\x00", .{ shown, suffix }) catch {
        buffer[0] = 0;
        return buffer[0..0 :0];
    };
    return written[0 .. written.len - 1 :0];
}

test "the window title carries the project name and never overflows" {
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Sandbox - zigame", windowTitle(&buffer, "Sandbox", true));
    // A packaged game's window carries only what the game is called.
    try std.testing.expectEqualStrings("Sandbox", windowTitle(&buffer, "Sandbox", false));
    const long: [200]u8 = @splat('x');
    const title = windowTitle(&buffer, &long, true);
    try std.testing.expect(title.len < buffer.len);
    try std.testing.expect(std.mem.endsWith(u8, title, "- zigame"));
}

/// How far the mouse moved since the last frame, in pixels (`input_map.Look`).
fn mouseMotion() [2]f32 {
    const state = sdl3.mouse.getRelativeState();
    return .{ state[1], state[2] };
}

/// The window into or out of full screen, as the player's options ask
/// (`gameflow_ops.DisplayFollower`).
fn switchFullscreen(ctx: *anyopaque, fullscreen: bool) void {
    const handle: *const sdl3.video.Window = @ptrCast(@alignCast(ctx));
    handle.setFullscreen(fullscreen) catch |err| log.warn("full screen not switched ({s})", .{@errorName(err)});
}

/// How the host's cursor is to be: as the game's scripts asked, and free and
/// seen while something a player points at is up (`Stack.wantsCursor`).
pub const Cursor = struct {
    is_locked: bool,
    is_visible: bool,

    pub fn of(session: *const Session) Cursor {
        const is_wanted = session.screens.wantsCursor();
        return .{ .is_locked = session.cursor_locked and !is_wanted, .is_visible = session.cursor_visible or is_wanted };
    }
};

/// What of the window its machine says is not to be used, in its pixels: under a notch,
/// past what a television shows (docs/UI.md -> "Every window").
fn coveredEdges(window: sdl3.video.Window, logical: [2]usize, physical: [2]u32) [4]f32 {
    const safe = window.getSafeArea() catch return @splat(0);
    return edgesAround(.{ safe.x, safe.y, safe.w, safe.h }, logical, physical);
}

/// Which languages the person reads, as their machine is set: what a game that speaks
/// several begins in for a player who has not chosen one (docs/UI.md).
fn tellLanguages(session: *Session) void {
    const wished = sdl3.Locale.getPreferred() catch return;
    defer sdl3.free(wished);
    var buffer: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    for (wished) |one| {
        out.print("{s}{s}{s},", .{ one.language, if (one.country == null) "" else "-", one.country orelse "" }) catch break;
    }
    language_ops.setWished(session, out.buffered());
}

/// The same as numbers: `safe` is a rectangle in the window's own units.
fn edgesAround(safe: [4]c_int, logical: [2]usize, physical: [2]u32) [4]f32 {
    if (safe[2] <= 0 or safe[3] <= 0 or logical[0] == 0 or logical[1] == 0) return @splat(0);
    var out: [4]f32 = undefined;
    for (0..2) |axis| {
        const long: f32 = @floatFromInt(logical[axis]);
        const pixels = @as(f32, @floatFromInt(physical[axis])) / long;
        const from: f32 = @floatFromInt(safe[axis]);
        const size: f32 = @floatFromInt(safe[axis + 2]);
        out[axis] = @max(from, 0) * pixels;
        out[axis + 2] = @max(long - from - size, 0) * pixels;
    }
    return out;
}

/// Whether Escape closes the game: only when it has nothing else to do, no menu,
/// no window over the game to close, no field to leave and no pause screen to show.
pub fn escapeQuits(session: *const Session) bool {
    if (session.screens.capturesInput() or session.screens.window() != null or session.isTyping()) return false;
    const screens = @import("../components/mod.zig").screens_mod.find(&session.world) orelse return true;
    return screens.getPauseScreen().len == 0;
}

/// Write this frame's input changes into the session's recording. A key or a
/// gamepad button that went down becomes a `hold` row and one that came up a
/// `release` row; an axis that CHANGED becomes a `gamepad_axis` row at its new
/// value. Replaying the file therefore reproduces exactly the keyboard **and**
/// the controller the player used (docs/TESTING.md → "Replays").
fn recordInput(session: *Session, recorded: *local_players.Recorded, held: *const input_map.HostInput, others: *const local_players.OtherPlayers) void {
    const recording = session.recorder orelse return;
    recording.recordViewport(session.frame, .{ session.ui_width, session.ui_height }) catch return;
    recording.recordEdges(session.frame, session.screen_state.edges) catch return;
    recorded.note(recording, session.frame, held, others, &session.controllers) catch return;
}

fn recordStartUi(session: *Session) !void {
    const recording = session.recorder orelse return;
    var names: [harness.replay.max_initial_screens][]const u8 = @splat("");
    session.screens.namesOfGame(&names);
    try recording.setInitialScreens(names);
    recording.header.viewport = .{ session.ui_width, session.ui_height };
    window_ops.record(session, recording);
}

test "what a machine leaves of its window is told as what it covers, in pixels" {
    const whole = [2]usize{ 800, 400 };
    // A window at twice the pixels, a notch 40 of its units wide on its left and a bar of 20
    // under it.
    try std.testing.expectEqual([4]f32{ 80, 0, 0, 40 }, edgesAround(.{ 40, 0, 760, 380 }, whole, .{ 1600, 800 }));
    // Most machines leave all of it, and one that says nonsense takes nothing.
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, edgesAround(.{ 0, 0, 800, 400 }, whole, .{ 1600, 800 }));
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, edgesAround(.{ 0, 0, 0, 0 }, whole, .{ 1600, 800 }));
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, edgesAround(.{ -5, -5, 900, 500 }, whole, .{ 800, 400 }));
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, edgesAround(.{ 0, 0, 800, 400 }, .{ 0, 0 }, .{ 0, 0 }));
}

test "a recording gets one row when an input goes down and one when it comes up" {
    // `recordKeys` is the whole of `--record` for a played session, and it is
    // pure over a Session and two key sets — so it is testable without SDL.
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..len], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();

    var recording = try harness.Replay.init(allocator, .{ .scene = "scenes/main.json" });
    defer recording.deinit();
    session.recorder = &recording;

    var recorded = local_players.Recorded{};
    var others = local_players.OtherPlayers{};
    var held = input_map.HostInput{};
    held.add("D");
    recordInput(session, &recorded, &held, &others);
    // Held again the next frame: still one row, not one per frame.
    recordInput(session, &recorded, &held, &others);
    try std.testing.expectEqual(@as(usize, 1), recording.entries.items.len);
    try std.testing.expectEqualStrings("D", recording.entries.items[0].name());
    try std.testing.expectEqual(harness.input.Phase.hold, recording.entries.items[0].phase);

    held.clear();
    recordInput(session, &recorded, &held, &others);
    try std.testing.expectEqual(@as(usize, 2), recording.entries.items.len);
    try std.testing.expectEqual(harness.input.Phase.release, recording.entries.items[1].phase);

    // Nothing held, nothing new: an idle frame writes no rows at all.
    recordInput(session, &recorded, &held, &others);
    try std.testing.expectEqual(@as(usize, 2), recording.entries.items.len);

    // A stick is recorded when it MOVES: one row over, one row back — which is
    // what makes a `.replay` of a controller as small as one of a keyboard.
    held.setAxis("leftx", 1);
    recordInput(session, &recorded, &held, &others);
    recordInput(session, &recorded, &held, &others);
    try std.testing.expectEqual(@as(usize, 3), recording.entries.items.len);
    try std.testing.expectEqual(harness.input.Kind.gamepad_axis, recording.entries.items[2].kind);
    try std.testing.expectEqual(@as(f32, 1), recording.entries.items[2].value);
    held.clear();
    recordInput(session, &recorded, &held, &others);
    try std.testing.expectEqual(@as(usize, 4), recording.entries.items.len);
    try std.testing.expectEqual(@as(f32, 0), recording.entries.items[3].value);
    held.setAxis("leftx", 1);
    recordInput(session, &recorded, &held, &others);
    held.clear();
    held.setAxis("leftx", 0.5);
    recordInput(session, &recorded, &held, &others);
    try std.testing.expectEqual(@as(usize, 6), recording.entries.items.len);

    // Everyone else at this machine, under their own player; and the
    // controllers themselves, once each.
    _ = session.controllers.plugIn(.{ .handle = 7, .key = 7 }, "Test Pad");
    session.controllers.setPlayers(2);
    others.heldBy(2).?.add("south");
    for (0..2) |_| recordInput(session, &recorded, &held, &others);
    try std.testing.expectEqual(@as(usize, 8), recording.entries.items.len);
    try std.testing.expectEqual(harness.input.Kind.controller, recording.entries.items[6].kind);
    try std.testing.expectEqualStrings("Test Pad", recording.entries.items[6].name());
    try std.testing.expectEqual(@as(u8, 2), recording.entries.items[6].player);
    try std.testing.expectEqual(@as(u8, 2), recording.entries.items[7].player);
    try std.testing.expectEqualStrings("south", recording.entries.items[7].name());
}

test {
    _ = @import("frame_steps_story_tests.zig");
    _ = @import("standalone_tests.zig");
    // The frame on every swapchain format a surface may offer (Phase 15).
    _ = @import("standalone_surface_tests.zig");
}
