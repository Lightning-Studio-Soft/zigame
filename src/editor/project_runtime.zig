//! Everything that exists only while a project is open: the `Session`, the MCP
//! server on its port, the hosted agent and the two-pane `Shell`. The window,
//! the GPU device and the dvui context outlive it — `game.runEditorWith` owns
//! those and switches between the welcome sheet and one of these.
//!
//! Splitting it out is what lets the editor start with **no** project (the
//! welcome sheet) and gain one later without recreating the window: `start`
//! builds the whole stack in the order the pieces depend on each other, and
//! `destroy` unwinds it in exactly the reverse order the frame loop used to
//! encode in its `defer`s:
//!
//! 1. what must be kept is written: the scene, unless the close wrote it with
//!    the window still up (`closing_question.zig`), the agent's last words, the
//!    chat, the edit trail,
//! 2. everything the editor started is asked to end, all at once, and what
//!    only answers a question is killed,
//! 3. the mailbox closes, failing anything still waiting instead of
//!    deadlocking the listener join, and the MCP server's listener joins, so
//!    its port is free,
//! 4. what was asked to end is collected, in one grace for all of it
//!    (`agent/process_tree.zig` `Grace`), and the last hand edit and the turn it
//!    stopped get their checkpoints and those a picture,
//! 5. the renderer is unhooked from the session (it points into the shell) and
//!    the shell is released (before the dvui renderer it borrows), then the
//!    session goes.
//!
//! The window is off the screen before the first of them (`game.runEditorWith`).
//! A second editor that opens the project meanwhile waits for them
//! (`closing_lock.zig`).
//!
//! Opening a project is also the one place that records it in the user's recent
//! list (`recent.zig`), so every door — the sheet, `zigame editor <dir>`, a
//! freshly created project — updates it exactly once.
const std = @import("std");
const dvui = @import("dvui");
const wgpu = @import("wgpu");
const mcp = @import("../mcp/server.zig");
const project_mod = @import("../project/project.zig");
const project_port = @import("../mcp/project_port.zig");
const lane_workers_mod = @import("../lanes/workers.zig");
const lane_hooks_mod = @import("../lanes/hooks.zig");
const codex_lanes_mod = @import("../lanes/codex_lanes.zig");
const ops_mod = @import("../ops/ops.zig");
const checkpoint_pictures = @import("../ops/checkpoint_pictures.zig");
const blender_background = @import("../ops/blender_background.zig");
const recent = @import("recent.zig");
const chat_turbo = @import("chat_turbo.zig");
const sdl_keys = @import("../runtime/sdl_keys.zig");
const shell_mod = @import("shell.zig");
const agent_session = @import("agent_session.zig");
const agent_api = @import("../agent/api.zig");
const asset_cache = @import("../assets/cache.zig");
const trust_card = @import("trust_card.zig");
const driver_mod = @import("driver.zig");
const closing_lock = @import("closing_lock.zig");
const cut_off = @import("../history/cut_off.zig");
const closing_question = @import("closing_question.zig");
const child_run = @import("../util/child_run.zig");
const process_tree = @import("../agent/process_tree.zig");

const Session = ops_mod.Session;
const Shell = shell_mod.Shell;
const AgentSession = agent_session.AgentSession;
const log = @import("../util/log.zig").scoped(.editor);

/// What `start` needs: the project, the dev switches, and the live GPU/dvui
/// handles the shell draws with.
pub const Options = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// The project directory (must hold `project.json`).
    project_dir: []const u8,
    /// MCP port; 0 means "the port the project's `.mcp.json` already names".
    mcp_port: u16 = 0,
    /// Play the scripted conversation instead of hosting the agent (`--demo`).
    demo: bool = false,
    /// Submit this text as the first turn once the agent is up (`--say`, dev).
    say: ?[]const u8 = null,
    /// Cap the agent's turns per user message (dev runs).
    agent_max_turns: ?u32 = null,
    /// `--dangerously-skip-permissions`: skip every permission prompt
    /// for this run, in a trusted project only.
    skip_permissions: bool = false,
    /// `--turbo <policy>`: Turbo mode from the start (`editor/chat_turbo.zig`);
    /// a policy that does not load leaves it off and sends no `say`.
    turbo: ?[]const u8 = null,
    /// Which agent CLI hosts the chat ("claude", "codex", "gemini",
    /// "antigravity"); null = the
    /// session's own order (project setting, last used, whichever is installed).
    agent: ?[]const u8 = null,
    /// **The editor's driver** (`--driver FILE`): an absolute path
    /// outside the project the driver's port and token are written to. Null
    /// (the default) means nothing more listens.
    driver_file: ?[]const u8 = null,

    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    instance: wgpu.WGPUInstance,
    renderer: *dvui.render_backend,
};

/// **What the editor says about the session it opens** (docs/AUDIO.md →
/// "Devices"): a host a person sits in front of, so the game in the preview —
/// and the agent's `play_sound` — is heard on the platform's sound device.
/// `ZIGAME_AUDIO=none` mutes it; a device that will not open leaves the
/// editor silent, never unopened.
///
/// **And untrusted** (docs/PRIVACY.md → "Trusting a project"): nothing of
/// the project's own code runs until `start` has asked the trust card —
/// a trusted folder is trusted a moment later, before its scene loads.
pub const session_options: Session.OpenOptions = .{ .audio_host = .window, .trusted = false };

/// **How the preview loads assets** (docs/ASSETS.md → "Loading in the
/// background"): off the frame, so opening a scene of big models never
/// freezes the window — a model draws as a grey box until its decode lands.
/// The agent's `screenshot` through this renderer still resolves everything
/// first (`gpu/headless.zig`).
pub const preview_asset_loading: asset_cache.Loading = .background;

pub const ProjectRuntime = struct {
    allocator: std.mem.Allocator,
    session: *Session,
    /// The hosted agent, or null in demo mode / when discovery failed.
    agent: ?*AgentSession,
    /// The MCP server, or null when it could not bind a port.
    server: ?*mcp.Server,
    shell: Shell,
    /// The lanes' worker processes, or null when this
    /// executable's path could not be read.
    lane_workers: ?*lane_workers_mod.Workers = null,
    /// Claude Code's lane hooks (`lanes/hooks.zig`), served on the MCP
    /// server: its subagents become lanes. Null without workers.
    lane_hooks: ?*lane_hooks_mod.Hooks = null,
    /// A Codex session per lane (`lanes/codex_lanes.zig`): `lane_agent`
    /// starts one. Null without workers.
    codex_lanes: ?*codex_lanes_mod.CodexLanes = null,
    /// The driver (`--driver`), or null: nothing listens for it.
    driver: ?*driver_mod.Driver = null,
    /// In the recent list.
    noted: bool = false,

    /// Open the project and bring up its whole stack. On any failure nothing is
    /// left running and the caller stays on the welcome sheet.
    pub fn start(options: Options) !*ProjectRuntime {
        const allocator = options.allocator;

        // A zigame that has the project open may still be closing.
        const waited = closing_lock.waitFor(allocator, options.io, options.project_dir, closing_lock.wait_ms);
        // What is started for one answer from here on ends with the editor.
        child_run.open();

        // Before anything reads the project: its files may be the ones that go back.
        var mending: std.heap.ArenaAllocator = .init(allocator);
        defer mending.deinit();
        const mended = cut_off.mend(mending.allocator(), options.io, options.project_dir);

        const session = try Session.openWith(allocator, options.io, options.project_dir, session_options);
        errdefer session.deinit();
        session.links_open = true;
        // **The trust card** (`trust_card.zig`), before anything of the
        // project's own runs: a folder this person trusted, listing what it
        // listed then, is trusted now (its native code builds here, before
        // the scene that may need it); any other gets the card in the chat,
        // and the agent CLI waits for the answer.
        const trust_prompt = try trust_card.Prompt.forFolder(allocator, options.io, session.project.root);
        var prompt_owned = true;
        errdefer if (prompt_owned) if (trust_prompt) |prompt| prompt.destroy();
        if (trust_prompt == null) session.trustProject();
        try session.keepFrames();
        session.loadDefaultScene() catch |err| {
            log.err("default scene not loaded ({s}); starting with an empty world", .{@errorName(err)});
        };
        // The editor is the one host where a person is watching: a script
        // error pauses the game on its frame with the entity selected
        // (docs/TESTING.md -> "Time controls"). The time menu, `set_time_controls`
        // and the agent can switch it off; headless hosts never turn it on.
        session.pause_on_error = true;
        // …and the one where a person watches the game move on a real
        // display: every frame is drawn between the last two fixed steps
        // (docs/RENDERING.md -> "Smooth motion"), so motion is as even as
        // the clock at 60, 59.94 or 144 Hz. Headless hosts never turn it on.
        session.present_smoothly = true;
        // A person plays the preview: its game may host or join a match,
        // once the project is trusted (`net_ops.gameNetworkRefusal`).
        session.interactive_play = true;
        session.photos.desktop = @import("../platform/photo_desktop.zig").desktop;
        // …and holds its controllers: a local match begins on the join screen.
        session.local_people = true;

        // The agent host (not looked for yet: the setup card does that beside the
        // window, and starts it once the MCP server is up).
        // Its `approve` bridge must exist before the server starts.
        const agent: ?*AgentSession = if (options.demo) null else AgentSession.create(allocator, &session.project, .{
            .max_turns = options.agent_max_turns,
            .skip_permissions = options.skip_permissions,
            .look_first = options.say != null or options.turbo != null,
            .provider = if (options.agent) |name| std.meta.stringToEnum(agent_api.Provider, name) else null,
        }) catch |err| blk: {
            log.err("agent session not created: {s}", .{@errorName(err)});
            break :blk null;
        };
        errdefer if (agent) |live| live.destroy();
        if (agent) |live| {
            if (trust_prompt != null) live.trust = .pending;
        }

        // The MCP server calls the ops from its listener thread through the
        // mailbox; the frame loop's `pump` runs them between frames. It binds
        // the port the project's `.mcp.json` names (a free one when another
        // program holds it), and the committed agent files keep naming the
        // project's port, so a launch leaves `git status` as it found it
        // (`mcp/project_port.zig`; docs/PROJECT_FORMAT.md -> "The MCP port").
        // Lanes: a worker process per lane, started by lane_new.
        const lane_workers = startLaneWorkers(allocator, options.io);
        errdefer if (lane_workers) |workers| workers.destroy();
        if (lane_workers) |workers| session.lanes.workers = workers.laneWorkers();
        // The project's play tests run in processes of their own, off the frame.
        session.play_tests.allowHelpers(options.io);
        // Claude Code's subagents as lanes: its hooks post to this server.
        const lane_hooks: ?*lane_hooks_mod.Hooks = if (lane_workers) |workers| lane_hooks_mod.Hooks.create(allocator, options.io, .{
            .project_root = session.project.root,
            .ops = session.threadSafeOps(),
            .router = workers.router(),
        }) catch null else null;
        errdefer if (lane_hooks) |hooks| hooks.destroy();
        if (lane_hooks) |hooks| if (agent) |live| live.useLaneHooks(hooks);
        // Under Codex, a session per lane (`lane_agent`); Stop and Remove in
        // a lane's view stop it with its worker.
        const codex_lanes: ?*codex_lanes_mod.CodexLanes = if (lane_workers) |workers| codex_lanes_mod.CodexLanes.create(allocator, options.io, .{
            .ops = session.threadSafeOps(),
            .router = workers.router(),
            .project_root = session.project.root,
            .workers = workers.laneWorkers(),
        }) catch null else null;
        errdefer if (codex_lanes) |lanes| lanes.destroy();
        if (codex_lanes) |lanes| {
            session.lanes.workers = lanes.laneWorkers();
            if (agent) |live| live.useCodexLanes(lanes);
        }
        const server_options: mcp.Options = .{
            .port = options.mcp_port,
            .io = options.io,
            .project_dir = session.project.root,
            .approve = if (agent) |live| live.approveHandler() else null,
            .gate = if (agent) |live| live.toolGate() else null,
            .reminder = if (agent) |live| &live.checkpoint_reminder else null,
            .lanes = if (lane_workers) |workers| workers.router() else null,
            .hooks = if (lane_hooks) |hooks| hooks.handler() else null,
            .lane_sessions = if (codex_lanes) |lanes| lanes.sessionsHandler() else null,
            // What the person changes in this copy, told on the agent's next
            // answer (docs/HISTORY.md → "The edit trail").
            .edit_trail = &session.edit_trail,
            // What Blender made meanwhile, the same (docs/ASSETS.md → "Side by side").
            .job_note = .{ .ctx = &session.blender_jobs.news, .take = blender_background.takeNews },
        };
        const launched: ?project_port.Launched = project_port.launch(allocator, &session.project, server_options, session.threadSafeOps(), .editor) catch |err| blk: {
            log.err("MCP server not started: {s}", .{@errorName(err)});
            break :blk null;
        };
        const server: ?*mcp.Server = if (launched) |live| live.server else null;
        errdefer if (server) |live| {
            session.mailbox.close();
            live.stop();
        };

        const mcp_port: ?u16 = if (server) |live| live.port() else null;
        if (launched) |live| {
            log.info("MCP server: http://127.0.0.1:{d}/mcp", .{live.server.port()});
            if (live.elsewhere) log.warn("this editor listens on port {d} and hands it to its own agent; the project's .mcp.json names {d}, so a `claude` started in a terminal in this folder reaches that port, not this editor (the files are left as they are)", .{ live.server.port(), live.files_port });
        }
        // Spawn the agent against the running server (the `.mcp.json` above is
        // for a terminal `claude`; the hosted one gets the URL on its command line).
        if (agent) |live| {
            if (server) |running| {
                const url = try running.url(allocator);
                defer allocator.free(url);
                try live.setMcpUrl(url);
                if (live.available() and live.trust != .pending) {
                    live.spawn() catch |err| log.err("agent not started: {s}", .{@errorName(err)});
                }
            }
        }

        const runtime = try allocator.create(ProjectRuntime);
        errdefer allocator.destroy(runtime);
        runtime.* = .{
            .allocator = allocator,
            .session = session,
            .agent = agent,
            .server = server,
            .lane_workers = lane_workers,
            .lane_hooks = lane_hooks,
            .codex_lanes = codex_lanes,
            .shell = undefined,
        };
        try runtime.shell.init(allocator, options.device, options.queue, options.instance, options.renderer, session, mcp_port, agent);
        runtime.shell.preview.scene.renderer.setAssetLoading(preview_asset_loading);
        runtime.shell.preview.scene.renderer.setAssetUse(.live);
        // The pipelines built on first use, built now: Play never stalls on
        // a shader compile (`WorldRenderer.warmUp`).
        runtime.shell.preview.scene.renderer.warmUpFor(&session.world, session.project.manifest().rendering orelse .{});
        runtime.shell.preview.scene.warm(true);
        // The chat owns the card from here (and frees it when answered).
        runtime.shell.chat.trust_prompt = trust_prompt;
        if (trust_prompt == null) runtime.shell.chat.restoreChat();
        if (waited.sentence()) |words| runtime.shell.chat.convo.appendSystem(words) catch |err| log.warn("the wait for another zigame was not said: {s}", .{@errorName(err)});
        if (mended) |done| if (done.any()) try runtime.shell.chat.convo.appendSystemFmt("{f}{s}", .{ done, if (done.keeps()) " It is in /history." else "" });
        prompt_owned = false;
        // Screenshots render with the preview's renderer on the live device;
        // the pointer is into `runtime.shell`.
        session.setRenderer(runtime.shell.preview.scene.sessionRenderer());
        // `animation_graph` draws the state graph sheet's own picture.
        @import("state_graph_png.zig").install(session);
        // The editor's controllers answer the game's rumble and the agent's
        // `rumble` tool (docs/PROJECT_FORMAT.md -> "Rumble").
        session.setHaptics(sdl_keys.hapticsDevice());
        runtime.note(false);
        // `--turbo <policy>` before the first message, so `--say`'s turn is
        // the run's first; a policy that does not load sends nothing.
        const turbo_ready = if (options.turbo) |name| chat_turbo.turnOn(&runtime.shell.chat, name) else true;
        if (options.say) |text| if (turbo_ready) runtime.shell.chat.say(text);
        runtime.driver = startDriver(options, session.project.root);
        if (runtime.driver) |driver| {
            // What the frame thread runs for the agent (a timeout names the
            // tool), and the tour the driver may close as Esc does.
            driver.mailbox = &session.mailbox;
            driver.tour = &runtime.shell.tour;
        }
        return runtime;
    }

    /// **The driver, when `--driver` named a file**:
    /// null without one, and null —
    /// with the reason in the log — when it cannot start, so a bad file never
    /// keeps the project from opening.
    pub fn startDriver(options: Options, project_root: []const u8) ?*driver_mod.Driver {
        const file = options.driver_file orelse return null;
        return driver_mod.Driver.start(.{
            .allocator = options.allocator,
            .io = options.io,
            .file = file,
            .project_root = project_root,
        }) catch |err| {
            log.err("editor driver not started ({s}): {s}", .{ @errorName(err), file });
            return null;
        };
    }

    /// The project goes into the recent list, unless it is in it: another zigame may have been writing the list until now.
    fn note(self: *ProjectRuntime, last: bool) void {
        if (!self.noted) self.noted = recent.note(self.allocator, self.session.io, self.session.project.root, self.session.project.manifest().name, last);
    }

    /// Tear the stack down (see the file header for the order).
    pub fn destroy(self: *ProjectRuntime) void {
        self.destroyIn(.start(self.session.io));
    }

    /// `destroy`, with what is stopped given `grace` to end by itself.
    pub fn destroyIn(self: *ProjectRuntime, grace: process_tree.Grace) void {
        // Held to the end: the session may still finish a merge or an art
        // export, and a second editor must not read files half written.
        var lock: closing_lock.Lock = .take(self.allocator, self.session.io, &self.session.project);
        defer lock.release();
        // What must be kept, before anything is asked to end; the files first,
        // unless the close wrote them while its window was up.
        closing_question.settle(&self.shell);
        const turn_running = self.shell.chat.isBusy();
        self.shell.chat.keepLast();
        self.session.keepEditTrail();
        self.note(true);
        // Then all of it at once. None of these waits.
        child_run.endAll();
        if (self.agent) |live| live.askToStop(turn_running);
        if (self.lane_workers) |workers| workers.askToStop();
        // The driver while the chat it drives still exists: a call it holds is
        // answered and its file removed.
        if (self.driver) |driver| driver.stop();
        // The MCP listener holds the agent session (the tool gate, the approve
        // bridge), which `askToStop` woke: close the mailbox, join the
        // listener, and only THEN free the agent. A CLI inside a call of ours
        // hears that it failed instead of waiting for a frame that never comes.
        self.session.mailbox.close();
        if (self.server) |live| live.stop();
        // The lanes' Codex sessions after the listener: no token is asked
        // about any more.
        if (self.codex_lanes) |lanes| lanes.askToStop();
        if (self.agent) |live| live.stopBy(grace);
        if (self.codex_lanes) |lanes| lanes.stopBy(grace);
        if (self.lane_workers) |workers| workers.stopBy(grace);
        // The checkpoints of what was written, now that no one writes more.
        self.shell.preview.commitLastEdit();
        self.shell.chat.endClosedTurn();
        // Their picture, which the next frame would have taken.
        checkpoint_pictures.step(self.session);
        self.session.setHaptics(null);
        self.session.setRenderer(null);
        self.shell.deinit();
        // Freed before the workers their checkpoints go to.
        if (self.codex_lanes) |lanes| {
            if (self.lane_workers) |workers| self.session.lanes.workers = workers.laneWorkers();
            if (self.agent) |live| live.useCodexLanes(null);
            lanes.destroy();
        }
        // The lanes' workers after the listener: no call is forwarded any more.
        if (self.lane_workers) |workers| workers.destroy();
        if (self.lane_hooks) |hooks| hooks.destroy();
        if (self.agent) |live| live.destroy();
        self.session.deinit();
        self.allocator.destroy(self);
    }

    /// Run what other threads queued (mailbox → watcher) and fold the agent's
    /// events into the chat, before the UI reads any of it.
    pub fn pump(self: *ProjectRuntime) void {
        self.note(false);
        _ = self.session.pump();
        self.shell.pumpAgent();
        // What the driver queued runs here, on the frame thread, through the
        // chat's own click and key paths.
        if (self.driver) |driver| driver.pump(&self.shell.chat);
    }
};

/// **The editor closes** (docs/EDITOR.md -> "Closing the editor"): the window
/// goes first, whatever still runs, then the project is torn down. What the
/// editor started may take a moment to end, and nobody waits through that.
pub fn close(window: anytype, project: ?*ProjectRuntime) void {
    window.hide();
    if (project) |live| live.destroy();
}

/// The lanes' supervisor, started from this executable (`zigame worker`);
/// null, and no lanes served, when its path cannot be read.
fn startLaneWorkers(allocator: std.mem.Allocator, io: std.Io) ?*lane_workers_mod.Workers {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = std.process.executablePath(io, &buffer) catch |err| {
        log.warn("lanes not served: this executable's path is unreadable ({s})", .{@errorName(err)});
        return null;
    };
    return lane_workers_mod.Workers.create(allocator, io, .{ .exe_path = buffer[0..length] }) catch null;
}

test {
    _ = @import("project_runtime_tests.zig");
    // How this launch binds its port and leaves the committed files alone.
    _ = @import("../mcp/project_port.zig");
    _ = @import("driver.zig");
    _ = @import("closing_lock.zig");
    _ = @import("closing_tests.zig");
}
