//! The engine's runners: `runEditor` opens the editor window — on a project's
//! `Session` or on the welcome sheet until one is chosen (the frame loop below,
//! `editor/project_runtime.zig` for the project half) — `run(Game)` wraps a user
//! game around it, and `runHeadless` ticks a game without a window.
//!
//! Game interface — implement this in your game code:
//!   1. `init(allocator) !Game` — called once at startup
//!   2. `update(*Game, dt) !void` — every frame
//!   3. `render(*Game) !void` — optional; a game with `render` runs inside the editor
//!   4. `deinit(*Game) void` — on shutdown
//!
//! ```zig
//! const zigame = @import("zigame");
//!
//! pub const Game = struct {
//!     world: zigame.ecs.World,
//!
//!     pub fn init(allocator: std.mem.Allocator) !Game { ... }
//!     pub fn update(self: *Game, dt: f32) !void { _ = self; _ = dt; }
//!     pub fn render(self: *Game) !void { _ = self; }
//!     pub fn deinit(self: *Game) void { self.world.deinit(); }
//! };
//! ```
const std = @import("std");
const blocking_io = @import("util/blocking_io.zig");
const open_file_limit = @import("util/open_file_limit.zig");

/// Validates that a type satisfies the Game interface at comptime.
pub fn assertGameInterface(comptime T: type) void {
    if (!@hasDecl(T, "init")) {
        @compileError("Game must declare `pub fn init(std.mem.Allocator) !Game`");
    }
    if (!@hasDecl(T, "update")) {
        @compileError("Game must declare `pub fn update(*Game, f32) !void`");
    }
    if (!@hasDecl(T, "deinit")) {
        @compileError("Game must declare `pub fn deinit(*Game) void`");
    }
    // Optional: render(*T) !void — only needed if GPU feature is enabled
}

/// Run a game. With a `render` method it hosts the editor on the project in the
/// current directory and calls `update`/`render` every frame; without one it
/// runs headless (servers, tools).
pub fn run(comptime GameType: type) !void {
    assertGameInterface(GameType);
    open_file_limit.raise();

    const allocator = std.heap.smp_allocator;

    var game = try GameType.init(allocator);
    defer game.deinit();

    if (@hasDecl(GameType, "render")) {
        var runtime_io: std.Io.Threaded = .init(std.heap.page_allocator, .{});
        blocking_io.inheritProcessEnviron(&runtime_io);
        defer runtime_io.deinit();
        try runEditorWith(.{ .allocator = allocator, .io = runtime_io.io(), .project_dir = "." }, &game);
    } else {
        try runHeadless(&game);
    }
}

/// What `runEditor` needs.
pub const EditorOptions = struct {
    allocator: std.mem.Allocator,
    /// For git, the mailbox and the MCP server.
    io: std.Io,
    /// The project directory (must hold `project.json`), or null to open the
    /// window on the **welcome sheet**: a
    /// double-clicked `zigame.exe` has no project to open yet.
    project_dir: ?[]const u8 = null,
    /// Prefills the welcome sheet's "Open a folder" field (a folder the user
    /// named that turned out not to be a project).
    welcome_path: ?[]const u8 = null,
    /// A line under the welcome header saying why nothing opened.
    welcome_notice: ?[]const u8 = null,
    /// MCP port; 0 picks a free one.
    mcp_port: u16 = 0,
    /// Window title.
    title: [:0]const u8 = "zigame",
    /// Play the scripted conversation instead of hosting the agent (`--demo`).
    demo: bool = false,
    /// Submit this text as the first turn once the agent is up (`--say`, dev).
    say: ?[]const u8 = null,
    /// Cap the agent's turns per user message (dev runs; `--say` sets it).
    agent_max_turns: ?u32 = null,
    /// `--dangerously-skip-permissions`: skip every permission prompt
    /// for this run, in a trusted project only.
    skip_permissions: bool = false,
    /// `--turbo <policy>`: Turbo mode from the start (`editor/chat_turbo.zig`);
    /// a policy that does not load leaves it off and sends no `say`.
    turbo: ?[]const u8 = null,
    /// Which agent CLI hosts the chat (`--agent`); null = the session's own order.
    agent: ?[]const u8 = null,
    /// `--driver FILE`: where the editor's driver writes its port and
    /// token; null means no driver listens.
    driver_file: ?[]const u8 = null,
    /// Which zigame opens a project (`editor/engine_card.zig`); null opens
    /// every one here. When the project's own version takes it, the window
    /// closes with `versions.leave` set.
    versions: ?*@import("editor/engine_card.zig").Versions = null,
};
/// Open the editor window: on the project when `project_dir` names one, else on
/// the welcome sheet until the user picks or creates one. Returns when the
/// window closes.
pub fn runEditor(options: EditorOptions) !void {
    return runEditorWith(options, {});
}

/// Longest simulated step: a stall (window drag, breakpoint) must not teleport things.
const max_dt: f64 = 0.1;
/// Seconds between frame-time reports in the log.
const report_interval: f64 = 5.0;

/// The editor frame. The window, the GPU device and the dvui context live for
/// the whole run; what they show is one of two **stages** — the welcome sheet
/// (`editor/welcome.zig`) until a project is chosen, then the project's
/// `ProjectRuntime` (session + MCP server + agent + two-pane shell). The switch
/// happens at the end of a frame so both passes below always draw the same tree.
///
/// Order per frame:
///   1. poll OS events into dvui; with a project open, run the ops queued by
///      other threads and the watcher's reloads (`pump`) and fold the agent's
///      events into the chat;
///   2. layout-settle pass: draw the stage with rendering disabled — handles this
///      frame's input and warms every widget's size cache, so content that appears
///      this frame (streamed text, a re-sized pane) is laid out correctly right away
///      instead of popping in a frame late (immediate mode measures during the
///      frame and caches for the next one; the design system's `App` runner does the
///      same);
///   3. simulate: the session ticks its world while playing, then the game's
///      `update`/`render` (when hosting one) and the shell's own animation;
///   4. preview: size the offscreen target to the settled pane rect and render the
///      session's world into it with the forward pipeline; then ask for the swapchain's
///      image, which holds the editor back to its graphics card (first, once that is late);
///   5. visible pass: draw the stage again into the swapchain (no events left, same
///      layout), then end the pass, submit, present;
///   6. if the welcome sheet picked a project, start its runtime.
pub fn runEditorWith(options: EditorOptions, game: anytype) !void {
    const platform = @import("platform_mod.zig");
    const rendering = @import("rendering.zig");
    const wgpu = rendering.wgpu;
    const dvui = @import("dvui");
    const ds = @import("dvui_ds");
    const Context = @import("editor/context.zig").Context;
    const runtime_mod = @import("editor/project_runtime.zig");
    const ProjectRuntime = runtime_mod.ProjectRuntime;
    const driver_capture = @import("editor/driver_capture.zig");
    const Shell = @import("editor/shell.zig").Shell;
    const Welcome = @import("editor/welcome.zig").Welcome;
    const child_run = @import("util/child_run.zig");
    const title_bar = @import("editor/title_bar.zig");
    const window_corners = @import("gpu/window_corners.zig");
    const adapter_class = @import("gpu/adapter_class.zig");
    const meanwhile = @import("gpu/meanwhile.zig");
    const sdl3 = @import("sdl3");
    const theme = @import("editor/theme_dvui.zig").tokens;
    const appearance = @import("editor/appearance.zig");
    const editor_settings = @import("editor/settings.zig");
    const user_paths = @import("editor/user_paths.zig");
    const crash_report = @import("util/crash_report.zig");
    const frame_phases = @import("editor/frame_phases.zig");
    const update_edge = @import("package/update_engine_run.zig").Edge;
    const pacing_mod = @import("harness/pacing.zig");
    const frame_clock_mod = @import("runtime/frame_clock.zig");
    const has_game = @TypeOf(game) != void;
    const allocator = options.allocator;

    // The two panes are designed for 1280x720; the welcome sheet is a one-time
    // full-page form, and at 175 % DPI a 720-pixel window leaves only ~410
    // logical pixels — not enough to reach Create without scrolling. Opening
    // taller costs nothing (960 still fits a 1080p screen under its taskbar)
    // and the size is the user's from then on.
    const window_height: u32 = if (options.project_dir == null) 960 else 720;
    var window = try platform.Window.init(1280, window_height, options.title);
    defer window.deinit();
    // The editor's icon on its window: the taskbar's on Windows, a Linux
    // compositor's; never on macOS, whose Dock shows the .app's icns.
    @import("editor/window_icon.zig").apply(allocator, window.handle) catch |err|
        std.log.warn("the editor's window has no icon: {s}", .{@errorName(err)});

    // The swapchain in a format the surface offers (docs/RENDERING.md -> "The
    // swapchain"): BGRA8Unorm or RGBA8Unorm straight in, as it always was;
    // an sRGB-only surface through the present pass, which decodes so dvui's
    // display-referred colours are not encoded twice.
    var gpu_device = try rendering.GpuDevice.init(&window);
    defer gpu_device.deinit();
    // The preview may wait for seconds for its driver there, and not for the
    // window, which answers its system meanwhile (docs/RENDERING.md -> "Spikes").
    if (adapter_class.current().compilesSlowly()) meanwhile.hook = &sdl3.events.pump;
    defer meanwhile.hook = null;
    var presenter = rendering.surface_present.Presenter.init(gpu_device.device, gpu_device.queue, gpu_device.plan);
    defer presenter.deinit();
    // A transparent window's round corners, cut after each frame
    // (docs/RENDERING.md → "The window's corners").
    var corners: ?window_corners.Corners = if (window.transparent)
        window_corners.Corners.init(gpu_device.device, gpu_device.queue, presenter.renderFormat())
    else
        null;
    defer if (corners) |*pass| pass.deinit();

    // dvui: SDL3 platform backend + wgpu renderer (both from the design system).
    var dvui_backend = dvui.backend.init(allocator, window.handle, window.content_scale);
    defer dvui_backend.deinit();

    // Built for the format the FRAME is drawn in: the swapchain's on the
    // direct route, the offscreen frame's on the present-pass route.
    var dvui_renderer = try dvui.render_backend.init(
        allocator,
        gpu_device.device,
        gpu_device.queue,
        presenter.renderFormat(),
    );
    defer dvui_renderer.deinit();

    // The design system takes the editor tokens; the dvui theme derives from them.
    ds.init(theme);

    // **The person's interface size and theme before any project is open**:
    // the welcome sheet is drawn at the
    // size and in the palette they chose, not only the shell. Settings on the
    // welcome sheet writes it, each change at once; the shell reads the file
    // again and owns it once a project opens, and this store changes no more.
    var startup_settings = editor_settings.Store.load(allocator);
    defer startup_settings.deinit();
    @import("editor/theme_dvui.zig").applyPreference(startup_settings.current.reduced_transparency);

    // **Where an opt-in crash report would go, and what it must not say**
    // (docs/PRIVACY.md): resolved once, handed to `crash_report.configure`
    // every frame with the person's switch and the open project's folder.
    const crash_folder: ?[]u8 = blk: {
        const config_dir = user_paths.configDir(allocator) orelse break :blk null;
        defer allocator.free(config_dir);
        break :blk crash_report.folderIn(allocator, config_dir);
    };
    defer if (crash_folder) |folder| allocator.free(folder);
    const home_dir = user_paths.homeDir(allocator);
    defer if (home_dir) |home| allocator.free(home);

    var dvui_window = try dvui.Window.init(
        @src(),
        allocator,
        dvui.Backend.init(&dvui_backend, &dvui_renderer),
        .{ .theme = ds.tokens.dvuiTheme() },
    );
    defer dvui_window.deinit();

    // The two stages, declared after the renderer so they are torn down first
    // (the shell unwraps its preview texture). Exactly one is live at a time.
    const runtime_options: runtime_mod.Options = .{
        .allocator = allocator,
        .io = options.io,
        .project_dir = "",
        .mcp_port = options.mcp_port,
        .demo = options.demo,
        .say = options.say,
        .agent_max_turns = options.agent_max_turns,
        .skip_permissions = options.skip_permissions,
        .turbo = options.turbo,
        .agent = options.agent,
        .driver_file = options.driver_file,
        .device = gpu_device.device,
        .queue = gpu_device.queue,
        .instance = gpu_device.instance,
        .renderer = &dvui_renderer,
    };
    var project: ?*ProjectRuntime = null;
    // Real elapsed time decides HOW MANY fixed steps a frame takes, never how
    // big one is (docs/TESTING.md -> "Determinism"). The steps owed live in
    // the project's Session (`Session.advance`), so a new project never
    // inherits a partial step.
    defer if (project) |live| live.destroy();
    // The window goes at once, not when a busy card has answered at last.
    defer if (gpu_device.waitsForCard()) window.hide();
    var sheet: ?Welcome = null;
    defer if (sheet) |*live| {
        live.settings.endQuestions();
        live.deinit();
    };

    // An older project's version may have to be asked about first.
    const first: @import("editor/engine_card.zig").Versions.Answer = if (options.project_dir) |dir| try askVersion(options.versions, dir) else .open;
    if (first == .leave) return;
    if (options.project_dir) |dir| if (first == .open) {
        var attempt = runtime_options;
        attempt.project_dir = dir;
        project = ProjectRuntime.start(attempt) catch |err| blk: {
            std.log.err("{s} not opened: {s}", .{ dir, @errorName(err) });
            break :blk null;
        };
    };
    if (project == null) {
        // Its Settings ask the agents' programs too (`endQuestions`).
        child_run.open();
        sheet = Welcome.init(allocator, options.io, .{
            .notice = options.welcome_notice,
            .open_path = options.welcome_path,
        });
        sheet.?.settings.store = &startup_settings;
        if (first == .ask) sheet.?.askEngine(options.versions.?, first.ask);
    }

    // SDL window units are pixels on Windows/X11 and logical points where the
    // framebuffer is HiDPI, so the minimum size scales accordingly.
    const unit_scale: f32 = if (window.pixelsPerWindowUnit() > 1.0) 1.0 else window.content_scale;
    // …and by the person's interface size: at 200 % a logical pixel is two
    // of them, so the smallest window that fits both panes is twice as big.
    // Re-set whenever the size changes.
    var minimum_for_percent: u16 = 0;

    const start_time = window.getTime();
    var last_time = start_time;
    var last_report = start_time;
    var frame_ms_avg: f32 = 1000.0 / 60.0;
    var text_input_active = false;
    var frames_since_report: u32 = 0;
    // **Where the frame goes**, by part of this loop and by pane, said in the
    // report line below (`editor/frame_phases.zig`): run 2's 10 fps was the
    // chat pane, and nothing the editor logged could say so.
    var phases: frame_phases.FramePhases = .{};
    // **How evenly the frames reach the screen** (`harness/pacing.zig`, docs/
    // RENDERING.md -> "Smooth motion"): the intervals' percentiles, the steps
    // each frame ran and how far its motion strayed, said beside the frame line.
    var pacing: pacing_mod.Pacing(frame_phases.Phase) = .{};
    // **The time the game is told passed** (`runtime/frame_clock.zig`): each
    // frame is one refresh of the display, however unevenly the compositor
    // wakes this loop; a real hitch is passed through whole.
    var frame_clock: frame_clock_mod.FrameClock = .{};

    std.log.info("editor shell ready: {d}x{d} px, content scale {d:.2}", .{ gpu_device.width, gpu_device.height, window.content_scale });

    // Who asks the window to close, and whether anyone could answer a question.
    const close_request = @import("platform/close_request.zig");
    const closing_question = @import("editor/closing_question.zig");
    close_request.watch();
    defer close_request.unwatch();
    const scripted = options.driver_file != null or options.say != null or options.demo;

    while (true) {
        // The frame's own span, top of the loop to after its present: the
        // time between two presents, split into exactly the phases below.
        const frame_top = window.getTime();
        var lap = frame_top;
        // 1. Events, then the ops other threads queued (mailbox → watcher), then
        //    the agent's events into the chat, before the UI reads any of it.
        dvui_backend.addAllEvents(&dvui_window);
        if (dvui_backend.quit) {
            const asker = close_request.take();
            const live = project orelse break;
            if (closing_question.asked(&live.shell, if (scripted) .system else asker)) break;
            dvui_backend.quit = false;
        }
        if (project) |live| {
            if (closing_question.answered(&live.shell)) break;
            live.pump();
        }

        // 1b. **Files dragged onto the window** (docs/ASSETS.md → the drop
        //     target). A drag-and-drop is not a dvui event — SDL spreads one
        //     drop over four event kinds and dvui's list is the mouse and the
        //     keyboard — so the backend collects it (`ds.drop`) and the preview
        //     is told, once a frame, through the one function the Phase 9 gate
        //     also calls with synthetic paths (`PreviewPane.dropFiles`).
        if (project) |live| {
            var slots: [ds.drop.max_files][]const u8 = undefined;
            const dropped = dvui_backend.droppedFiles(&slots);
            live.shell.preview.dropHover(
                dropped.files,
                if (dropped.hovering) .{ .x = dropped.x, .y = dropped.y } else null,
            );
            if (dropped.completed and dropped.files.len > 0) {
                live.shell.preview.dropFiles(dropped.files, .{ .x = dropped.x, .y = dropped.y });
            }
        }

        const now = window.getTime();
        const interval = now - last_time;
        const dt: f32 = @floatCast(@min(interval, max_dt));
        last_time = now;
        var frame_steps: u32 = 0;
        frame_ms_avg += (dt * 1000.0 - frame_ms_avg) * 0.05;
        // Known before the panes read the game's input: a look with the mouse
        // is shared by the steps this makes.
        const game_seconds: f64 = if (project != null) frame_clock.next(@min(interval, max_dt)) else 0;

        var ctx = Context{
            .window = &window,
            .now = now - start_time,
            .dt = dt,
            .game_seconds = game_seconds,
            .settle_pass = true,
            .text_input_active = text_input_active,
            .fps = 1000.0 / frame_ms_avg,
            .frame_ms = frame_ms_avg,
            .frame_phases = &phases,
        };

        // What the first screen's Settings could not write yet, for another
        // zigame was writing: before the project's own, whose choice is the newer one.
        if (project != null) startup_settings.save();

        // 1c. **The interface size and the theme, BETWEEN frames**
        //     (`appearance.apply`): `Window.begin` reads the content scale, and
        //     a palette swapped in the middle of a frame would paint half the
        //     panes in each. The shell's store once a project is open (the
        //     Settings sheet writes it), the startup read before that.
        const preferences = if (project) |live|
            live.shell.settings.current.appearancePreferences()
        else
            startup_settings.current.appearancePreferences();
        _ = appearance.apply(&dvui_window, preferences);
        if (preferences.ui_scale_percent != minimum_for_percent) {
            minimum_for_percent = preferences.ui_scale_percent;
            const interface = appearance.factor(minimum_for_percent);
            window.setMinimumSize(
                @intFromFloat(@ceil(Shell.min_window_width * unit_scale * interface)),
                @intFromFloat(@ceil(Shell.min_window_height * unit_scale * interface)),
            );
        }
        // The crash-report switch, the same way: OFF unless the person turned
        // it on, and the project's folder named so a report can scrub it.
        crash_report.configure(.{
            .enabled = if (project) |live| live.shell.settings.current.crash_reports else startup_settings.current.crash_reports,
            .directory = crash_folder,
            .project_root = if (project) |live| live.session.project.root else null,
            .home = home_dir,
        });

        // 2. Layout-settle pass: no render targets, so draw calls no-op; only layout,
        //    input handling and glyph uploads run. dvui clears the events in end().
        lap = lapInto(&phases, .events, &window, lap);
        dvui_renderer.current_pass = null;
        dvui_renderer.command_encoder = null;
        try dvui_window.begin(dvui_backend.nanoTime());
        if (project) |live| live.shell.draw(&ctx) else if (sheet) |*live| live.draw(&ctx);
        _ = try dvui_window.end(.{ .manage_backend = false });
        // Cursor / text-input requests are made while handling events, i.e. here.
        const cursor = dvui_window.cursorRequested();
        const text_input = dvui_window.textInputRequested();
        text_input_active = text_input != null;
        lap = lapInto(&phases, .ui, &window, lap);

        // 3. Simulate (nothing to tick on the welcome sheet)
        if (project) |live| {
            // ⚠ The FIXED step, from the session's own accumulator. This used
            // to be one `session.tick(dt)` per rendered frame with the real
            // dt, which meant the editor was the one host that did not
            // simulate at 1/60 s: a `.replay` recorded here diverged from its
            // own headless re-run at the first digest checkpoint, with no
            // input in between. `advance` is also where the time controls
            // live — slow motion and fast-forward change how many steps a
            // real second holds, never how long one is (docs/TESTING.md ->
            // "Time controls").
            frame_steps = live.shell.stepPreview(game_seconds);
            if (has_game) try game.update(dt);
            live.shell.update(dt);
            if (has_game) try game.render();
            lap = lapInto(&phases, .tick, &window, lap);
        }

        // 4. The swapchain's image, which holds the editor back to its card, and the preview.
        //    The preview goes first, so that the card has it to do while the image is waited
        //    for. ⚠ Not once the card is late (`GpuDevice.late`): every turn that got no image
        //    sent it one more (`gpu/frames_ahead.zig`).
        const fb = window.framebufferSize();
        if (fb.width != gpu_device.width or fb.height != gpu_device.height) {
            gpu_device.resize(fb.width, fb.height);
        }
        const image_first = gpu_device.late;
        var image = if (image_first) gpu_device.currentTexture() else null;
        lap = lapInto(&phases, .waiting, &window, lap);

        //    Preview → offscreen texture, sized to the settled pane rect; also of a window
        //    nobody sees, for an agent may ask for its picture.
        if (project) |live| {
            if (!image_first or image != null or !gpu_device.waitsForCard()) {
                live.shell.renderPreview(&ctx) catch |err| std.log.err("preview render failed: {s}", .{@errorName(err)});
            } else {
                // The steps it took are a frame all the same (`PreviewPane.drawFrame`).
                live.shell.preview.endFrame();
            }
            lap = lapInto(&phases, .render, &window, lap);
        }
        if (!image_first) {
            image = gpu_device.currentTexture();
            lap = lapInto(&phases, .waiting, &window, lap);
        }

        // 5. The visible pass
        const surface_texture = image orelse {
            gpu_device.resize(gpu_device.width, gpu_device.height);
            continue;
        };
        const surface_view = wgpu.wgpuTextureCreateView(surface_texture.texture, null);
        defer wgpu.wgpuTextureViewRelease(surface_view);
        // Where the UI is drawn: the swapchain itself, or the offscreen frame
        // the present pass copies into it after the UI pass (below).
        const frame = presenter.target(.{
            .texture = surface_texture.texture,
            .view = surface_view,
            .width = gpu_device.width,
            .height = gpu_device.height,
        }) catch |err| {
            std.log.err("frame target not created: {s}", .{@errorName(err)});
            gpu_device.present();
            continue;
        };
        const view = frame.view;

        const encoder = gpu_device.createEncoder();
        // The page under everything, in the palette this frame is drawn in;
        // nothing on a transparent window, whose frame covers all of it but
        // the corners outside its arcs (docs/RENDERING.md → "The window's corners").
        const page = title_bar.pageColor(window.transparent);
        const clear = wgpu.WGPUColor{
            .r = @as(f64, @floatFromInt(page.r)) / 255.0,
            .g = @as(f64, @floatFromInt(page.g)) / 255.0,
            .b = @as(f64, @floatFromInt(page.b)) / 255.0,
            .a = @as(f64, @floatFromInt(page.a)) / 255.0,
        };
        const color_attachment = wgpu.WGPURenderPassColorAttachment{
            .view = view,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Clear,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = clear,
        };
        const render_pass_desc = wgpu.WGPURenderPassDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "ui", .length = 2 },
            .colorAttachmentCount = 1,
            .colorAttachments = &color_attachment,
            .depthStencilAttachment = null,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        };
        const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &render_pass_desc);

        dvui_renderer.setViewportSize(.{
            .width = @floatFromInt(gpu_device.width),
            .height = @floatFromInt(gpu_device.height),
        });
        dvui_renderer.setRenderPass(pass);
        dvui_renderer.setCommandEncoder(encoder, view);

        ctx.settle_pass = false;
        lap = lapInto(&phases, .present, &window, lap);
        try dvui_window.begin(dvui_backend.nanoTime());
        if (project) |live| live.shell.draw(&ctx) else if (sheet) |*live| live.draw(&ctx);
        _ = try dvui_window.end(.{ .manage_backend = false });
        lap = lapInto(&phases, .ui, &window, lap);

        dvui_backend.setCursor(cursor);
        dvui_backend.textInputRect(text_input);

        // End whichever pass is active (a render target may have swapped it).
        if (dvui_renderer.current_pass) |active_pass| {
            wgpu.wgpuRenderPassEncoderEnd(active_pass);
            wgpu.wgpuRenderPassEncoderRelease(active_pass);
            dvui_renderer.current_pass = null;
        } else {
            wgpu.wgpuRenderPassEncoderEnd(pass);
            wgpu.wgpuRenderPassEncoderRelease(pass);
        }
        // What the title bar and the panes drew past the frame's arcs, cut away.
        if (corners) |*cut| if (title_bar.edgeOf(&window) == .round)
            cut.encode(encoder, view, title_bar.cornerShape(gpu_device.width, gpu_device.height, dvui_window.natural_scale, window.isFocused()));
        // The present-pass route: the finished frame into the swapchain's
        // own format (nothing on the direct route).
        presenter.encode(encoder, surface_view);

        gpu_device.submit(encoder);
        gpu_device.present();
        _ = lapInto(&phases, .present, &window, lap);
        // The updater window waiting for this editor closes once a frame is up.
        update_edge.noteFrameShown();

        // The driver's `editor_capture`: the frame just shown, drawn
        // once more into a texture that can be read back (the swapchain
        // cannot be), on this thread, after its present.
        if (project) |live| if (live.driver) |driver| driver.notePresented();
        if (project) |live| if (live.driver) |driver| if (driver.pendingCapture()) |path| {
            const Drawer = struct {
                shell: *Shell,
                ctx: *Context,
                pub fn draw(self: @This()) void {
                    self.shell.draw(self.ctx);
                }
            };
            const gpu: driver_capture.Gpu = .{
                .instance = gpu_device.instance,
                .device = gpu_device.device,
                .queue = gpu_device.queue,
                .format = presenter.renderFormat(),
                .width = gpu_device.width,
                .height = gpu_device.height,
            };
            if (driver_capture.capture(allocator, options.io, gpu, &dvui_renderer, &dvui_window, dvui_backend.nanoTime(), clear, Drawer{ .shell = &live.shell, .ctx = &ctx }, path)) {
                driver.finishCapture(.{ .written = .{ .width = gpu.width, .height = gpu.height } });
            } else |err| driver.finishCapture(.{ .failed = @errorName(err) });
        };

        // 6. The welcome sheet picked a project: bring its runtime up now that
        //    both passes of this frame have drawn the same tree.
        if (sheet) |*live| {
            if (live.takeOpened()) |chosen| switch (try askVersion(options.versions, chosen)) {
                .leave => {},
                .ask => |question| live.askEngine(options.versions.?, question),
                .open => {
                    var attempt = runtime_options;
                    attempt.project_dir = chosen;
                    live.settings.endQuestions();
                    if (ProjectRuntime.start(attempt)) |started| {
                        live.deinit();
                        sheet = null;
                        project = started;
                        last_time = window.getTime();
                    } else |err| {
                        live.fail("Could not open {s}: {s}", .{ chosen, @errorName(err) });
                    }
                },
            };
        }
        // The project's own version opens it, once this window is gone.
        if (options.versions) |versions| if (versions.leave != null) break;

        pacing.note(.{
            .interval_ns = @intFromFloat(@max(window.getTime() - frame_top, 0) * 1e9),
            .steps = frame_steps,
            .shown_ns = if (project) |live| live.session.shownNanoseconds(live.session.presentation()) else null,
            .time_scale = if (project) |live| live.session.stepScale() else 1,
            .parts_ns = phases.takeFrame(),
        });
        frames_since_report += 1;
        if (now - last_report >= report_interval) {
            const seconds: f32 = @floatCast(now - last_report);
            const fps = @as(f32, @floatFromInt(frames_since_report)) / seconds;
            if (project) |live| {
                std.log.info("frame {d:.2} ms avg, {d:.1} fps over {d:.1} s ({d} frames), preview {d}x{d}, {d} entities, {s}; {f}", .{
                    frame_ms_avg,
                    fps,
                    seconds,
                    frames_since_report,
                    live.shell.preview.wanted_width,
                    live.shell.preview.wanted_height,
                    live.session.world.entityCount(),
                    @tagName(live.session.play_state),
                    phases.report(frames_since_report),
                });
                std.log.info("{f}", .{pacing.summary()});
            } else {
                std.log.info("frame {d:.2} ms avg, {d:.1} fps over {d:.1} s ({d} frames), welcome sheet", .{
                    frame_ms_avg,
                    fps,
                    seconds,
                    frames_since_report,
                });
            }
            last_report = now;
            frames_since_report = 0;
            phases.reset();
            pacing.reset();
        }
    }
    runtime_mod.close(&window, project);
    project = null;
}

/// Which zigame opens `dir`.
fn askVersion(versions: anytype, dir: []const u8) !@import("editor/engine_card.zig").Versions.Answer {
    return if (versions) |known| known.ask(dir) else .open;
}

/// Bill the time since `since` to `phase` and answer when the next lap starts.
fn lapInto(phases: anytype, phase: anytype, window: anytype, since: f64) f64 {
    const now = window.getTime();
    phases.add(phase, now - since);
    return now;
}

/// Tick a game without a window at a fixed 60 Hz until `update` fails.
fn runHeadless(game: anytype) !void {
    while (true) {
        try game.update(1.0 / 60.0);
        std.Io.sleep(blocking_io.io(), .fromMilliseconds(16), .awake) catch break;
    }
}
