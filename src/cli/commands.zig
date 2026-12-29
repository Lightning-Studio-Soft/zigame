//! The `zigame` command runner: a 1:1 mapping of subcommands onto the ops.
//! Each command opens a `Session` on the project, calls one or
//! two ops, prints the result and exits; `editor` hands over to the shell and
//! `mcp` serves the ops over HTTP until Ctrl+C. Nothing here implements
//! behaviour — that lives in `ops/ops.zig` (and, for packaging, in
//! `package/bundle.zig`).
//!
//! One rule comes before the subcommands: **the launcher rule**. When this
//! executable is started with no command and either carries a payload
//! (`build --single-file`) or has a `zigame-launch.json` next to it, it is not
//! the engine, it is a packaged game — it plays that project and never opens
//! the editor or the welcome sheet (docs/PACKAGING.md).
//!
//! This file is the dispatch (`run`, `execute`) and the commands too small to
//! move; the subcommands live in one file per area (`scene_commands.zig`,
//! `asset_commands.zig`, `settings_commands.zig`, `game_commands.zig`,
//! `play_commands.zig`, `test_commands.zig`, `build_commands.zig`,
//! `history_commands.zig`, `ui_command.zig`, `launched_game.zig` for the
//! launcher rule), and the way each one opens its project in
//! `command_session.zig`.
const std = @import("std");
const args_mod = @import("args.zig");
const project_mod = @import("../project/project.zig");
const manifest_mod = @import("../project/manifest.zig");
const agent_files = @import("../project/agent_files.zig");
const play_look_command = @import("play_look_command.zig");
const agent_setup_command = @import("agent_setup_command.zig");
const features_command = @import("features_command.zig");
const game = @import("../game.zig");
const headless = @import("../gpu/headless.zig");
const trusted_projects = @import("../editor/trusted_projects.zig");
const editor_settings = @import("../editor/settings.zig");
const package = @import("../package/package.zig");
const updater_window = @import("../updater/window.zig");
const mcp = @import("../mcp/server.zig");
const components = @import("../components/mod.zig");
const component_docs = @import("../components/docs.zig");
const effect_docs = @import("../effects/reference.zig");
const engine_version = @import("../version.zig");
const shell_word = @import("../util/shell_word.zig");
const package_commands = @import("package_commands.zig");
const lua_command = @import("lua_command.zig");
const blender_command = @import("blender_command.zig");
const tripo_command = @import("tripo_command.zig");
const tripo_key = @import("../tripo/key.zig");
const drive_command = @import("drive_command.zig");
const permissions_command = @import("permissions_command.zig");
const turbo_command = @import("turbo_command.zig");
const lanes_commands = @import("lanes_commands.zig");
const console_release = @import("console_release.zig");
const trust_open = @import("trust_open.zig");
const trust_scan = @import("../project/trust.zig");
const command_session = @import("command_session.zig");
const settings_commands = @import("settings_commands.zig");
const input_commands = @import("input_commands.zig");
const player_commands = @import("player_commands.zig");
const subtitle_commands = @import("subtitle_commands.zig");
const color_commands = @import("color_commands.zig");
const perf_commands = @import("perf_commands.zig");
const game_commands = @import("game_commands.zig");
const animation_commands = @import("animation_commands.zig");
const nav_commands = @import("nav_commands.zig");
const body_commands = @import("body_commands.zig");
const play_commands = @import("play_commands.zig");
const launched_game = @import("launched_game.zig");
const build_commands = @import("build_commands.zig");
const engine_commands = @import("engine_commands.zig");
const upgrade_commands = @import("upgrade_commands.zig");
const behaviour_commands = @import("behaviour_commands.zig");
const saves_commands = @import("saves_commands.zig");
const engine_handover = @import("engine_handover.zig");
const engine_card = @import("../editor/engine_card.zig");
const engine_store_start = @import("../package/engine_store_start.zig");
const test_commands = @import("test_commands.zig");
const ui_command = @import("ui_command.zig");
const scene_commands = @import("scene_commands.zig");
const asset_commands = @import("asset_commands.zig");
const history_commands = @import("history_commands.zig");

const old_name = @import("../ecs/old_name.zig");
const old_commands = args_mod.old_commands;

const Project = project_mod.Project;
const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const openSession = command_session.openSession;
const openLoaded = command_session.openLoaded;
const describeOpsError = command_session.describeOpsError;
const printDiagnostic = command_session.printDiagnostic;

/// Reported by `zigame --version`: the engine's (`version.zig`).
pub const version = engine_version.engine;

/// The default port of `zigame net host` / `join` (`game_commands.zig`).
pub const default_net_port = game_commands.default_net_port;
/// How long `zigame sound` plays (`game_commands.zig`).
pub const sound_seconds = game_commands.sound_seconds;
/// Where `zigame run --trace` writes by default (`play_commands.zig`).
pub const default_trace_path = play_commands.default_trace_path;

/// Exit codes.
pub const exit_ok: u8 = 0;
pub const exit_failure: u8 = 1;
pub const exit_usage: u8 = 2;

/// `editor --say` caps the hosted agent at this many steps a turn unless
/// `--max-turns` names another (a dev run costs money; `args.agentMaxTurns`).
pub const say_max_turns = args_mod.say_max_turns;

/// Entry point for `main`: parse the command line and run it.
pub fn run(init: std.process.Init) u8 {
    const arena = init.arena.allocator();
    const raw = init.minimal.args.toSlice(arena);
    const argv: []const []const u8 = if (raw) |words| blk: {
        const list = arena.alloc([]const u8, words.len -| 1) catch return exit_usage;
        for (list, 0..) |*arg, index| arg.* = words[index + 1];
        break :blk list;
    } else |_| &.{};
    // The old names this command line says, and what it opens (`old_name.zig`):
    // each is told once, on stderr.
    var heard: old_name.Heard = .{};
    _ = old_name.listen(&heard);
    defer _ = old_name.listen(null);
    const parsed = args_mod.parse(argv);
    // Before anything touches stdout or stderr: a double-clicked zigame about
    // to show a window lets go of the console Windows made for it alone, and
    // of the handles into it (`console_release.zig`).
    // From a terminal nothing changes.
    const readable = if (raw) |_| true else |_| false;
    if (parsed) |invocation| {
        if (readable) console_released = console_release.releaseIfOnlyOwner(invocation);
    } else |_| {}

    var out_buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};

    _ = raw catch |err| {
        out.print("zigame: cannot read arguments ({s})\n", .{@errorName(err)}) catch {};
        return exit_usage;
    };
    const invocation = parsed catch |err| {
        args_mod.writeMistake(out, argv, err) catch {};
        return exit_usage;
    };
    // The person's answer to the trust question, given ahead (`openSessionWith`).
    command_session.trust_flag = invocation.trust or if (init.environ_map.get("ZIGAME_TRUST")) |value| std.mem.eql(u8, value, "1") else false;
    // The launcher rule, ahead of every other one: a packaged game plays itself.
    if (launched_game.isLauncherInvocation(invocation)) {
        const launched = launched_game.runLaunchedGame(init, invocation, out) catch |err| {
            // A GUI launcher has no console: this is a box too (`launcher.zig`).
            var exe_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var name_buffer: [package.name.max_len]u8 = undefined;
            const title = if (launched_game.currentExecutable(init.io, &exe_path_buffer)) |exe| package.launcher.exeTitle(&name_buffer, exe.name) else "zigame";
            launched_game.launcherTeller(invocation, out).refuse(title, "This game could not start ({s}).", .{@errorName(err)});
            return exit_failure;
        };
        if (launched) |code| return code;
    }

    // An older project is its own version's to run (`engine_handover.zig`).
    if (engine_handover.projectOf(invocation)) |dir| {
        const handed = handOver(init, invocation, dir) catch |err| {
            std.debug.print("zigame: {s}\n", .{@errorName(err)});
            return exit_failure;
        };
        if (handed) |code| return code;
    }
    var said = sayOldNames(init, &heard, 0);
    // The editor's doors say their own: nobody reads its stderr.
    if (invocation.command == .editor) _ = old_name.listen(null);
    defer said = sayOldNames(init, &heard, said);
    return execute(init, invocation, out) catch |err| {
        out.flush() catch {};
        std.debug.print("zigame: {s}\n", .{@errorName(err)});
        return exit_failure;
    };
}

fn sayOldNames(init: std.process.Init, heard: *const old_name.Heard, from: usize) usize {
    if (heard.len == from) return from;
    var buffer: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &buffer);
    return old_commands.say(&stderr.interface, "zigame", heard, from);
}

/// Whether `run` let go of the console Windows made for this zigame alone: an
/// engine it starts then gets none either.
var console_released: bool = false;

/// Run this command line in the version `dir`'s project names; null when the
/// project is this zigame's to open.
fn handOver(init: std.process.Init, invocation: Invocation, dir: []const u8) !?u8 {
    const arena = init.arena.allocator();
    const store = engine_commands.personStore(init);
    const argv = try init.minimal.args.toSlice(arena);
    var buffer: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &buffer);
    defer stderr.interface.flush() catch {};
    return engine_handover.handOver(.{
        .allocator = init.gpa,
        .arena = arena,
        .store = &store,
        .argv = argv,
        .environ = init.environ_map,
        .this_engine = engine_handover.asksForThisEngine(invocation, init.environ_map),
        .hide_console = console_released,
    }, dir, argv[@min(1, argv.len)..], &stderr.interface);
}

/// Another version takes over this start: for the updater that is an editor
/// that came up and closed. A new version on trial did start, the window that
/// waited for it closes, and this copy is nobody's to wait for.
fn leaveEdge(ctx: *anyopaque) void {
    const edge: *package.update_engine_run.Edge = @ptrCast(@alignCast(ctx));
    edge.noteShown();
    _ = edge.end();
    edge.close();
}

fn execute(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    switch (invocation.command) {
        .help => {
            try args_mod.usage(out);
            return exit_ok;
        },
        .version => {
            try out.print("{s}\n", .{engine_version.caption});
            return exit_ok;
        },
        .editor => return runEditor(init, invocation, out),
        .new => return runNew(init, invocation, out),
        .run => return play_commands.runPlay(init, invocation, out),
        .build => return build_commands.runBuild(init, invocation, out),
        .check => return test_commands.runCheck(init, invocation, out),
        .screenshot => return scene_commands.runScreenshot(init, invocation, out),
        .capture => return scene_commands.runCapture(init, invocation, out),
        .play_look => return play_look_command.run(init, invocation, out),
        .sound => return game_commands.runSound(init, invocation, out),
        .rumble => return game_commands.runRumble(init, invocation, out),
        .fighter => return game_commands.runFighter(init, invocation, out),
        .vat => return game_commands.runVat(init, invocation, out),
        .sfx => return game_commands.runSfx(init, invocation, out),
        .music => return game_commands.runMusic(init, invocation, out),
        .texture => return game_commands.runTexture(init, invocation, out),
        .timeline => return @import("timeline_command.zig").run(init, invocation, out),
        .effect => return @import("effect_commands.zig").run(init, invocation, out),
        .remove_file => return asset_commands.runRemoveFile(init, invocation, out),
        .scene => return scene_commands.runScene(init, invocation, out),
        .mcp => return runMcp(init, invocation, out),
        .schema => return runSchema(init, invocation, out),
        .how_to => return runHowTo(init, invocation, out),
        .eval => return runEval(init, invocation, out),
        .lua => return runLua(init, invocation, out),
        .native => return runNative(init, invocation, out),
        .blender => return runBlender(init, invocation, out),
        .tripo => return runTripo(init, invocation, out),
        .drive => return runDrive(init, invocation, out),
        .checkpoint => return history_commands.runCheckpoint(init, invocation, out),
        .undo => return history_commands.runUndo(init, invocation, out),
        .redo => return history_commands.runRedo(init, invocation, out),
        .@"test" => return test_commands.runTests(init, invocation, out),
        .events => return test_commands.runEvents(init, invocation, out),
        .bench => return test_commands.runBench(init, invocation, out),
        .snapshot => return test_commands.runSnapshot(init, invocation, out),
        .replay => return play_commands.runReplayList(init, invocation, out),
        .history => return history_commands.runHistory(init, invocation, out),
        .start_history => return history_commands.runStartHistory(init, invocation, out),
        .trail => return history_commands.runTrail(init, invocation, out),
        .rollback => return history_commands.runRollback(init, invocation, out),
        .version_history => return history_commands.runVersion(init, invocation, out),
        .fork => return history_commands.runFork(init, invocation, out),
        .aside => return history_commands.runAside(init, invocation, out),
        .asset => return asset_commands.runAsset(init, invocation, out),
        .prefab => return scene_commands.runPrefab(init, invocation, out),
        .scenes => return scene_commands.runScenes(init, invocation, out),
        .vars => return game_commands.runVars(init, invocation, out),
        .input => return input_commands.runInput(init, invocation, out),
        .screen => return game_commands.runScreen(init, invocation, out),
        .theme => return settings_commands.runTheme(init, invocation, out),
        .planet => return game_commands.runPlanet(init, invocation, out),
        .copies => return game_commands.runCopies(init, invocation, out),
        .window => return settings_commands.runWindowSettings(init, invocation, out),
        .physics => return settings_commands.runPhysicsSettings(init, invocation, out),
        .audio => return settings_commands.runAudioSettings(init, invocation, out),
        .rendering => return settings_commands.runRenderingSettings(init, invocation, out),
        .perf => return perf_commands.runPerf(init, invocation, out),
        .network => return settings_commands.runNetworkSettings(init, invocation, out),
        .crowd => return game_commands.runCrowd(init, invocation, out),
        .cloth => return game_commands.runCloth(init, invocation, out),
        .animation => return animation_commands.runAnimation(init, invocation, out),
        .limbs => return game_commands.runLimbs(init, invocation, out),
        .check_creature => return @import("creature_commands.zig").run(init, invocation, out),
        .nav => return nav_commands.runNav(init, invocation, out),
        .ragdolls => return body_commands.runRagdolls(init, invocation, out),
        .body => return body_commands.run(init, invocation, out),
        .progress => return game_commands.runProgress(init, invocation, out),
        .player => return player_commands.runPlayer(init, invocation, out),
        .signing => return settings_commands.runSigning(init, invocation, out),
        .trust => return runTrust(init, invocation, out),
        .turbo => return turbo_command.run(init, invocation, out),
        .lanes => return runLanes(init, invocation, out),
        .worker => return @import("../lanes/worker.zig").run(init, invocation.dir.?, out),
        .metadata => return settings_commands.runMetadataSettings(init, invocation, out),
        .snap => return settings_commands.runSnapSettings(init, invocation, out),
        .environment => return settings_commands.runEnvironment(init, invocation, out),
        .weather => return settings_commands.runWeather(init, invocation, out),
        .style => return settings_commands.runStyle(init, invocation, out),
        .camera => return settings_commands.runCameraBookmarks(init, invocation, out),
        .tags => return settings_commands.runTagColors(init, invocation, out),
        .permissions => return runPermissions(init, invocation, out),
        .net => return game_commands.runNet(init, invocation, out),
        .strings => return settings_commands.runStrings(init, invocation, out),
        .subtitles => return subtitle_commands.runSubtitles(init, invocation, out),
        .colorblind => return color_commands.runColorblind(init, invocation, out),
        .docs => return runDocs(init, invocation, out),
        .features => return features_command.run(init, invocation, out),
        .agent_setup => return agent_setup_command.run(init, invocation, out),
        .doctor => return agent_setup_command.doctor(init, invocation, out),
        .ui => return ui_command.runUi(init, invocation, out),
        .update_check => return launched_game.runUpdateCheck(init, invocation, out),
        .update => return runUpdate(init, invocation, out),
        .runtimes => return build_commands.runRuntimes(init, invocation, out),
        .engine => return engine_commands.run(init, invocation, out),
        .upgrade => return upgrade_commands.run(init, invocation, out),
        .behaviour => {
            const session = (try command_session.openSession(init, invocation.dir.?, out)) orelse return exit_failure;
            defer session.deinit();
            return behaviour_commands.run(init.arena.allocator(), session, invocation, out);
        },
        .saves => {
            const session = (try command_session.openSession(init, invocation.dir.?, out)) orelse return exit_failure;
            defer session.deinit();
            return saves_commands.run(init.arena.allocator(), session, invocation, out);
        },
        .publish_workflow => return build_commands.runPublishWorkflow(init, invocation, out),
        .agent_files => return runAgentFiles(init, invocation, out),
        .agent_model => return runAgentModel(init, invocation, out),
        .publish => return build_commands.runPublish(init, invocation, out),
        .add => return runAdd(init, invocation, out),
        .packages => return runPackages(init, invocation, out),
        .tool => return runTool(init, invocation, out),
    }
}

/// `zigame docs components|effects [--out <file>]` — the built-in component
/// table, from the component metadata this binary carries
/// (`components/docs.zig`), or the effect file's tables, from the declarations
/// its parser reads (`effects/reference.zig`). No project and no session: it
/// is documentation of the ENGINE, not of a game. `zigame docs features` is
/// the page on what zigame can do.
fn runDocs(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    if (invocation.docs_what == .features) return features_command.writePage(init, invocation, out);
    const of_effects = invocation.docs_what == .effects;
    const table = if (of_effects) try effect_docs.blockText(init.gpa) else try component_docs.componentTable(init.gpa, &components.builtin_metas);
    defer init.gpa.free(table);
    const path = invocation.out orelse {
        try out.writeAll(table);
        return 0;
    };
    const io = init.io;
    const existing = std.Io.Dir.cwd().readFileAlloc(io, path, init.gpa, .limited(8 * 1024 * 1024)) catch |err| {
        try out.print("zigame: cannot read {s} ({s})\n", .{ path, @errorName(err) });
        return 1;
    };
    defer init.gpa.free(existing);
    const updated = (if (of_effects) try effect_docs.replaceBlock(init.gpa, existing, table) else try component_docs.replaceBlock(init.gpa, existing, table)) orelse {
        try out.print("zigame: {s} has no generated block ({s} ... {s})\n", .{ path, if (of_effects) effect_docs.begin_marker else component_docs.begin_marker, component_docs.end_marker });
        return 1;
    };
    defer init.gpa.free(updated);
    if (std.mem.eql(u8, existing, updated)) {
        try out.print("{s} is already up to date\n", .{path});
        return 0;
    }
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = updated }) catch |err| {
        try out.print("zigame: cannot write {s} ({s})\n", .{ path, @errorName(err) });
        return 1;
    };
    if (of_effects) try out.print("{s}: effect tables updated\n", .{path}) else try out.print("{s}: component table updated ({d} components)\n", .{ path, components.builtin_metas.len });
    return 0;
}

/// `zigame update check`: is a newer zigame out? The same check as the
/// editor's **Check for updates** (`package/engine_release.zig`'s `refresh`):
/// one GET of the latest release's `runtimes.json`, asked now because a person
/// typed it, whatever the daily setting. What it read goes into the person's
/// own `editor.json`, never a project. Nothing installs.
fn runUpdate(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    if (invocation.update_action.? != .check) return @import("update_commands.zig").run(init, invocation, out);
    const engine_release = package.engine_release;
    var store = editor_settings.Store.load(init.gpa);
    defer store.deinit();
    const state = &store.current.update_check;
    var http = package.update.HttpFetcher{ .allocator = init.gpa, .io = init.io, .budget_ms = engine_release.budget_ms, .user_agent = engine_release.user_agent };
    const now = std.Io.Timestamp.now(init.io, .real).toSeconds();
    const done = engine_release.refresh(init.gpa, state, http.fetcher(), now, .now);
    store.save();
    if (invocation.json) {
        const json = try engine_release.reportJson(init.gpa, state, done, engine_version.engine);
        defer init.gpa.free(json);
        try out.print("{s}\n", .{json});
    } else {
        try engine_release.writeWords(out, state, done, engine_version.engine);
    }
    return switch (engine_release.verdict(done.fetched.?, engine_version.engine)) {
        .newer, .newest => exit_ok,
        .unreadable, .offline => exit_failure,
    };
}

fn runTrust(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const store_file = trusted_projects.filePath(init.gpa) orelse {
        try out.writeAll("zigame: no per-user config directory here, so there is no trusted list to keep\n");
        return exit_failure;
    };
    defer init.gpa.free(store_file);
    switch (invocation.trust_action.?) {
        .ls => {
            var list = trusted_projects.loadFile(init.gpa, init.io, store_file);
            defer list.deinit();
            if (list.items().len == 0) {
                try out.print("no trusted folders ({s})\n", .{store_file});
                return exit_ok;
            }
            for (list.items()) |entry| try out.print("{s}  (digest {s})\n", .{ entry.path, entry.digest[0..@min(entry.digest.len, 12)] });
            try out.print("{d} trusted folder(s) in {s}\n", .{ list.items().len, store_file });
        },
        .add => {
            const root = std.Io.Dir.cwd().realPathFileAlloc(init.io, invocation.rest()[0], init.gpa) catch {
                try out.print("zigame: no such folder: {s}\n", .{invocation.rest()[0]});
                return exit_failure;
            };
            defer init.gpa.free(root);
            var report = try trust_scan.scan(init.gpa, init.io, root);
            defer report.deinit();
            const digest = report.digestHex();
            if (!trusted_projects.remember(init.gpa, init.io, store_file, root, &digest)) {
                try out.print("zigame: {s} could not be written; see the log above\n", .{store_file});
                return exit_failure;
            }
            try out.print("trusted {s} as it is now ({d} thing(s) it could run):\n", .{ root, report.items.len });
            for (report.items) |item| try out.print("  - {s}  ({s})\n", .{ trust_scan.shorten(item.text), item.file });
            try out.writeAll("A change to what it could run asks again; `zigame trust rm <dir>` takes it back.\n");
        },
        .rm => {
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var root_writer: std.Io.Writer = .fixed(&root_buffer);
            const listed = try trust_open.forget(init.gpa, init.io, store_file, invocation.rest()[0], &root_writer);
            const root = root_writer.buffered();
            if (!listed) {
                try out.print("{s} was not in the trusted list\n", .{root});
                return exit_failure;
            }
            try out.print("forgot {s}: the next command that opens it asks again\n", .{root});
        },
    }
    return exit_ok;
}

/// `zigame [editor] [dir]`. A folder that holds a `project.json` opens straight
/// into the two panes; anything else opens the **welcome sheet** (a
/// double-clicked `zigame.exe` is the case that matters). When the user named a
/// folder, the sheet's "Open a folder" field is prefilled with it and a line
/// says why it did not open.
fn runEditor(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const dir = invocation.dir orelse ".";
    const is_project = isProjectDir(init.io, dir);
    var notice_buffer: [std.Io.Dir.max_path_bytes + 96]u8 = undefined;
    const notice: ?[]const u8 = if (is_project or invocation.implicit)
        null
    else if (directoryExists(init.io, dir))
        std.fmt.bufPrint(&notice_buffer, "{s} is not a zigame project (no {s}).", .{ dir, manifest_mod.file_name }) catch null
    else
        std.fmt.bufPrint(&notice_buffer, "There is no folder called {s}.", .{dir}) catch null;

    // `--driver FILE`: absolute, and never inside the project.
    var driver_arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer driver_arena.deinit();
    const driver_file: ?[]const u8 = if (invocation.driver) |file|
        drive_command.editorDriverFile(driver_arena.allocator(), init.io, file, if (is_project) dir else null) catch |err| {
            switch (err) {
                error.InsideProject => try out.print("zigame: --driver {s} is inside the project; the agent can read the project, so name a file outside it\n", .{file}),
                else => try out.print("zigame: --driver {s}: {s}\n", .{ file, @errorName(err) }),
            }
            return exit_usage;
        }
    else
        null;

    // zigame updating itself, at the session's edges (docs/PACKAGING.md →
    // "zigame updates itself"): a waiting update goes in before the window
    // opens, and Update and restart starts the new program after it closed,
    // on the same project and nothing else of this command line.
    const own_args = init.minimal.args.toSlice(init.arena.allocator()) catch &.{};
    // The updater window shows the swap and stays until the new editor is up
    // (docs/PACKAGING.md -> "The updater window").
    var updater = updater_window.UpdaterWindow.init(init.gpa, init.io);
    defer updater.deinit();
    updater_window.install(&updater);
    defer package.update_engine_window.current = null;
    var edge = package.update_engine_run.edge(init.gpa, init.io, init.environ_map);
    defer edge.deinit();
    edge.project_dir = if (is_project) dir else null;
    switch (edge.begin()) {
        .run => {},
        // Nothing of this command line has acted yet: the new program gets
        // all of it.
        .relaunch => if (edge.relaunch(own_args)) return exit_ok,
        // The new program did not start: this one opens instead.
        .handoff => return exit_ok,
    }
    // After the update's own start, which a trial counts.
    const store = engine_commands.personStore(init);
    var versions: engine_card.Versions = .init(init.gpa, store);
    defer versions.deinit();
    versions.this_engine = engine_handover.asksForThisEngine(invocation, init.environ_map);
    versions.started = engine_store_start.startedByZigame(init.environ_map);
    // The project's own version is here: no window of this one. A version
    // that is not is the first screen's to ask about.
    if (is_project and try versions.ask(dir) == .leave) return leaveTo(init, &versions, own_args, &edge);
    package.update_engine_run.Edge.current = &edge;

    try out.flush();
    try game.runEditor(.{
        .allocator = init.gpa,
        .io = init.io,
        .project_dir = if (is_project) dir else null,
        .welcome_path = if (is_project or invocation.implicit) null else dir,
        .welcome_notice = notice,
        .mcp_port = invocation.port orelse 0,
        .demo = invocation.demo,
        .say = invocation.say,
        .agent = invocation.agent,
        .driver_file = driver_file,
        // A scripted first turn is a dev run: cap what it may cost, as high
        // as the person's `--max-turns` says.
        .agent_max_turns = args_mod.agentMaxTurns(invocation),
        .skip_permissions = invocation.dangerously_skip_permissions,
        .turbo = invocation.turbo,
        .versions = &versions,
    });
    if (versions.leave) |leave| {
        // The command line's own project keeps the whole of it; one picked on
        // the first screen is opened and nothing more, as after an update.
        const on_line = is_project and std.mem.eql(u8, leave.project, dir);
        return leaveTo(init, &versions, if (on_line) own_args else &.{ "zigame", leave.project }, &edge);
    }
    _ = edge.end();
    return exit_ok;
}

/// **The project's own version opens it**, in place of this editor.
fn leaveTo(init: std.process.Init, versions: *const engine_card.Versions, argv: []const []const u8, edge: *package.update_engine_run.Edge) !u8 {
    const leave = versions.leave.?;
    var said: std.Io.Writer.Allocating = .init(init.arena.allocator());
    const code = try engine_handover.startIt(.{
        .allocator = init.gpa,
        .arena = init.arena.allocator(),
        .store = &versions.store,
        .argv = argv,
        .environ = init.environ_map,
        .hide_console = console_released,
        .before = .{ .ctx = edge, .call = leaveEdge },
    }, leave.engine, &said.writer);
    if (said.written().len > 0) {
        // Nobody may be reading a terminal: the box on Windows too.
        std.debug.print("{s}", .{said.written()});
        package.launcher.message_box.show("zigame", said.written());
    }
    return code;
}

fn directoryExists(io: std.Io, dir: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, dir, .{}) catch return false;
    return stat.kind == .directory;
}

fn isProjectDir(io: std.Io, dir: []const u8) bool {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buffer, "{s}{c}{s}", .{ dir, std.fs.path.sep, manifest_mod.file_name }) catch return false;
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn runNew(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const dir = invocation.dir.?;
    const name = invocation.name orelse std.fs.path.basename(dir);
    // An example is made exactly like a template: a copy of what the binary
    // carries (docs/TEMPLATES.md -> "Examples").
    const source = if (invocation.example) |example| @tagName(example) else @tagName(invocation.template);
    var project = Project.createWithOptions(init.gpa, dir, source, name, .{
        .mcp_port = invocation.port orelse (project_mod.CreateOptions{}).mcp_port,
    }) catch |err| switch (err) {
        error.AlreadyExists => {
            try out.print("zigame: {s} already holds a project\n", .{dir});
            return exit_failure;
        },
        error.InvalidProjectName => {
            try out.writeAll("zigame: the project name is empty (use --name)\n");
            return exit_failure;
        },
        else => return err,
    };
    defer project.deinit();
    // The person just made it, so the editor will not ask its trust card
    // (docs/PRIVACY.md -> "Trusting a project").
    trusted_projects.trustNewProject(init.gpa, init.io, project.root);
    try out.print("created {s}\n  {s} {s}\n  scene:    {s}\n  next:     zigame editor {f}   (or `claude` in that folder, .mcp.json is written)\n", .{
        project.root,
        if (invocation.example != null) "example: " else "template:",
        source,
        project.defaultScenePath(),
        shell_word.of(dir),
    });
    return exit_ok;
}

/// `zigame native <dir> [--force] [--json]` — the `build_native` op (docs/PROJECT_FORMAT.md -> "Native code"). Opening the session already builds
/// `src/` when it changed, so the op answers from that build unless `--force`
/// compiles again. Exit 1 when there is no native code or it does not build.
fn runNative(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const result = session.ops().buildNative(arena, .{ .force = invocation.force }) catch |err| return describeOpsError(err, out);
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
        try json.write(result);
        try out.writeAll("\n");
        return if (result.ok) exit_ok else exit_failure;
    }
    if (!result.present) {
        try out.print("{s}: no native code (a project's Zig lives in src/root.zig; docs/PROJECT_FORMAT.md -> \"Native code\")\n", .{invocation.dir.?});
        return exit_failure;
    }
    for (result.diagnostics) |diagnostic| try printDiagnostic(out, diagnostic);
    if (result.library.len > 0) {
        // Opening the session already built a changed src/, so "up to date"
        // is what a plain run says; --force (or a failed open) compiles here.
        if (result.compiled) {
            try out.print("native: {s} (compiled, {d} ms)\n", .{ result.library, result.milliseconds });
        } else {
            try out.print("native: {s} (up to date)\n", .{result.library});
        }
    } else {
        try out.writeAll("native: nothing loaded\n");
    }
    for (result.components) |component| {
        try out.print("  component {s}:", .{component.name});
        for (component.fields) |field| try out.print(" {s}", .{field});
        try out.writeAll("\n");
    }
    for (result.systems) |system| try out.print("  system {s}\n", .{system});
    if (result.fault.len > 0) try out.print("  failed: {s}\n", .{result.fault});
    try out.print("{s}\n", .{if (result.ok) "ok" else "failed"});
    return if (result.ok) exit_ok else exit_failure;
}

/// `zigame blender <dir> status|setup|run|render|export|check` — the art
/// pipeline's doors (docs/ASSETS.md → "The art pipeline"). The session is
/// opened here; what is printed is `cli/blender_command.zig` (core tier, so
/// its tests run in the fast `zig build test`). A `run` reads its script
/// file here too: the op takes the Python itself.
fn runBlender(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    var script: ?[]const u8 = null;
    if (invocation.blender_action.? == .run and invocation.rest().len > 0) {
        const path = invocation.rest()[0];
        script = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(4 << 20)) catch |err| {
            try out.print("zigame: cannot read the script {s} ({s})\n", .{ path, @errorName(err) });
            return exit_failure;
        };
    }
    // `stage <stage> <file>` and `stages [stage]`: the stage is the first word.
    const action = invocation.blender_action.?;
    const words = invocation.rest();
    const named_stage = action == .stage or action == .stages;
    return blender_command.blender(arena, session.ops(), .{
        .action = action,
        .check = invocation.blender_check,
        .file = switch (action) {
            .run => invocation.file,
            .stage => if (words.len > 1) words[1] else null,
            .stages => null,
            else => if (words.len > 0) words[0] else null,
        },
        .script = script,
        .stage = if (named_stage) (if (words.len > 0) words[0] else null) else invocation.stage,
        .params = invocation.params,
        .spawn = invocation.spawn,
        .views = invocation.views,
        .to = invocation.to,
        .object = invocation.object,
        .width = invocation.width,
        .height = invocation.height,
        .background = invocation.background,
        .force = invocation.force,
        .json = invocation.json,
    }, out);
}

/// `zigame drive <file> <action>`: one call to the driver of a running
/// editor, its answer printed. No project and no session: the editor that
/// wrote `<file>` holds them (`cli/drive_command.zig`).
fn runDrive(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    return drive_command.run(arena_state.allocator(), init.io, .{
        .file = invocation.drive_file.?,
        .action = invocation.drive_action.?,
        .words = invocation.rest(),
        .since = invocation.since,
        .detail = invocation.detail,
    }, out);
}

/// `zigame tripo key …` (the person's own key) and `zigame tripo <dir> …` (a
/// job's steps, docs/ASSETS.md → "Tripo"). What is asked and printed is
/// `cli/tripo_command.zig`; here are the terminal, the key's per-user path
/// and the session. No project code runs, so the project is opened untrusted
/// and nothing asks about trust before the command's own question.
fn runTripo(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const stdin_file = std.Io.File.stdin();
    const interactive = stdin_file.isTty(init.io) catch false;
    var in_buffer: [1024]u8 = undefined;
    var stdin = stdin_file.readerStreaming(init.io, &in_buffer);
    var terminal: tripo_command.Terminal = .{ .reader = &stdin.interface, .interactive = interactive };
    if (invocation.tripo_key_action) |action| {
        var environ = try package.signing.readEnviron(init.gpa);
        defer environ.deinit();
        const path = tripo_key.pathFrom(init.gpa, &environ);
        defer if (path) |owned| init.gpa.free(owned);
        const before = if (action == .set and interactive) tripo_command.hideTyping() else null;
        defer if (before) |settings| tripo_command.showTyping(settings);
        terminal.hidden = before != null;
        return tripo_command.key(init.gpa, init.io, action, path, terminal, out);
    }
    const session = (try command_session.openSessionUntrusted(init, invocation.dir.?, out, .{})) orelse return exit_failure;
    defer session.deinit();
    // `clean` draws the cleaned model the engine's way (render_asset's
    // studio); with no GPU it still cleans and says nothing was drawn.
    var renderer: ?headless.SessionRenderer = if (invocation.tripo_action.? == .clean)
        headless.SessionRenderer.init(init.gpa, session.project.root) catch null
    else
        null;
    defer if (renderer) |*live| live.deinit();
    if (renderer) |*live| session.setRenderer(live.renderer());
    return tripo_command.project(init.arena.allocator(), session, .{
        .action = invocation.tripo_action.?,
        .words = invocation.rest(),
        .name = invocation.name,
        .into = invocation.into,
        .fit_height = invocation.fit_height,
        .turn_degrees = invocation.turn_degrees,
    }, terminal, out);
}

/// `zigame agent-files <dir>` — the `write_agent_files` op: the project's
/// agent guide regenerated from this engine's descriptions (docs/PROJECT_FORMAT.md
/// -> "The agent guide"), the door `check`'s stale-guide warning names.
fn runAgentFiles(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const result = session.ops().writeAgentFiles() catch |err| return describeOpsError(err, out);
    var hex: [16]u8 = undefined;
    const digest = agent_files.digestHex(&hex, result.digest);
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
        try json.beginObject();
        try json.objectField("before");
        try json.write(@tagName(result.before));
        try json.objectField("files");
        try json.write(agent_files.written_files);
        try json.objectField("port");
        try json.write(result.port);
        try json.objectField("engine");
        try json.write(agent_files.engine_version);
        try json.objectField("digest");
        try json.write(digest);
        try json.objectField("guide_bytes");
        try json.write(result.guide_bytes);
        try json.objectField("kept_bytes");
        try json.write(result.kept_bytes);
        try json.endObject();
        try out.writeAll("\n");
        return exit_ok;
    }
    const was: []const u8 = switch (result.before) {
        .missing => "there was none",
        .fresh => "it was already current",
        .stale => "it was older than this engine's descriptions",
        .legacy => "it predated guide stamps",
        .no_block => "the file had no zigame block; yours now follows it",
    };
    try out.print("agent guide written to AGENTS.md and .claude/CLAUDE.md: {d} bytes, engine {s}, digest {s} ({s})\n", .{ result.guide_bytes, agent_files.engine_version, digest, was });
    if (result.kept_bytes > 0) try out.print("  kept {d} bytes of your own text outside the zigame:guide markers\n", .{result.kept_bytes});
    try out.print("  .mcp.json on port {d}; .zigame/SCRIPTING.md, .zigame/TESTING.md, the recipes, the component and fighting files and the engine's docs in .zigame/docs/ refreshed\n", .{result.port});
    return exit_ok;
}

/// `zigame agent-model <dir> [<model>|default] [--effort <level>|default]
/// [--agent claude|codex|gemini|antigravity]` — the `set_agent_model` op: the model and
/// reasoning effort the project's agent CLI starts with. With neither it
/// says the current choice. Nothing of the project runs, so an untrusted
/// folder is not asked about.
fn runAgentModel(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try command_session.openSessionUntrusted(init, invocation.dir.?, out, .{ .trusted = false })) orelse return exit_failure;
    defer session.deinit();
    const rest = invocation.rest();
    const choice = session.ops().setAgentModel(init.arena.allocator(), .{
        .provider = invocation.agent,
        .model = if (rest.len > 0) rest[0] else null,
        .effort = invocation.effort,
    }) catch |err| switch (err) {
        error.InvalidField => {
            try out.writeAll("zigame: not a model or effort a CLI takes (letters, digits and . _ - : / [ ], not starting with -; effort is one lowercase word)\n");
            return exit_failure;
        },
        else => return describeOpsError(err, out),
    };
    if (invocation.json) {
        try std.json.Stringify.value(choice, .{ .whitespace = .indent_2 }, out);
        try out.writeAll("\n");
        return exit_ok;
    }
    try out.print("{s}: model {s}, effort {s}\n", .{
        choice.provider,
        choice.model orelse "default (the CLI's own)",
        choice.effort orelse "default (the CLI's own)",
    });
    return exit_ok;
}

// ─── Packages and project tools (docs/PROJECT_FORMAT.md) ────────────────
//
// The session is opened here; what is printed is `cli/package_commands.zig`
// (core tier, so its tests run in the fast `zig build test`).

/// `zigame add [dir] <url>[#rev] [--rev R]`: `packages add` by its short name.
fn runAdd(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    var packages_invocation = invocation;
    packages_invocation.packages_action = .add;
    return runPackages(init, packages_invocation, out);
}

/// `zigame packages [dir] ls|add|update|rm`.
fn runPackages(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir orelse ".", out)) orelse return exit_failure;
    defer session.deinit();
    const rest = invocation.rest();
    return package_commands.packages(init.arena.allocator(), session.ops(), .{
        .action = invocation.packages_action.?,
        .target = if (rest.len > 0) rest[0] else "",
        .rev = invocation.rev,
        .force = invocation.force,
        .json = invocation.json,
    }, out);
}

/// `zigame tool <dir> ls | <name> [json]`.
fn runTool(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const rest = invocation.rest();
    return package_commands.tool(init.arena.allocator(), session.ops(), .{
        .dir = invocation.dir.?,
        .name = rest[0],
        .arguments = if (rest.len > 1) rest[1] else null,
        .json = invocation.json,
        .scene_path = session.project.defaultScenePath(),
    }, out);
}

fn runMcp(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();

    // Screenshots need a GPU; without one the tool answers NotSupported.
    var renderer: ?headless.SessionRenderer = headless.SessionRenderer.init(init.gpa, session.project.root) catch |err| blk: {
        try out.print("note: no GPU ({s}); the screenshot tool is unavailable\n", .{@errorName(err)});
        break :blk null;
    };
    defer if (renderer) |*live| live.deinit();
    if (renderer) |*live| session.setRenderer(live.renderer());
    // The state graph's picture (`animation_graph`): a GPU of its own per call.
    @import("../editor/state_graph_png.zig").install(session);

    // Lanes: a worker process per lane, started by lane_new.
    const lane_workers = try @import("../lanes/workers.zig").Workers.create(init.gpa, init.io, .{ .exe_path = try selfExePath(arena, init.io) });
    defer lane_workers.destroy();
    session.lanes.workers = lane_workers.laneWorkers();
    session.play_tests.allowHelpers(init.io);

    // The port `.mcp.json` names (or `--port`), so the committed files stay
    // as they are; rewritten only when that port was taken
    // (`mcp/project_port.zig`; docs/PROJECT_FORMAT.md -> "The MCP port").
    const launched = try @import("../mcp/project_port.zig").launch(init.gpa, &session.project, .{
        .port = invocation.port orelse 0,
        .io = init.io,
        .project_dir = session.project.root,
        .lanes = lane_workers.router(),
        // Blender's jobs run beside the calls (docs/ASSETS.md → "Side by side"):
        // this loop steps them, and an answer says what they came to.
        .job_note = .{ .ctx = &session.blender_jobs.news, .take = @import("../ops/blender_background.zig").takeNews },
    }, session.threadSafeOps(), .terminal);
    session.blender_jobs.host_steps = true;
    const server = launched.server;
    defer server.stop();
    defer session.mailbox.close();
    if (!launched.files_written) {
        try out.writeAll("error: the project's .mcp.json could not be written (see the log above)\n");
        return exit_failure;
    }

    const url = try server.url(arena);
    try out.print("zigame MCP server for {s}: {s}\n  .mcp.json written; run `claude` in {s}. Ctrl+C to stop\n", .{
        session.project.manifest().name,
        url,
        session.project.root,
    });
    try out.flush();
    while (true) _ = session.pumpBlocking();
}

fn runSchema(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const component: ?[]const u8 = if (invocation.rest().len > 0) invocation.rest()[0] else null;
    const text = session.ops().schema(arena, component) catch |err| return describeOpsError(err, out);
    try out.print("{s}\n", .{text});
    return exit_ok;
}

/// `zigame how-to <dir> "<question>"`: the `how_to` op, the same text the tool
/// answers.
fn runHowTo(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const about = try std.mem.join(arena, " ", invocation.rest());
    const text = session.ops().howTo(arena, .{ .about = about, .detail = invocation.detail }) catch |err| return describeOpsError(err, out);
    try out.writeAll(text);
    return exit_ok;
}

/// `zigame eval <dir> <expression>`: the `eval` op on the default scene,
/// stopped — read-only, as every door but the editor's console is. The
/// value on stdout; a Lua error on stdout too, and exit 1.
fn runEval(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const result = session.ops().eval(arena, .{ .source = invocation.rest()[0] }) catch |err| return describeOpsError(err, out);
    if (result.err.len > 0) {
        try out.print("error: {s}\n", .{result.err});
        return exit_failure;
    }
    try out.print("{s}\n", .{result.value});
    return exit_ok;
}

/// `zigame lua <dir> "<chunk>"`: the `run_lua` op on the default scene; what
/// is printed is `cli/lua_command.zig` (core tier, tested in `zig build test`).
/// `zigame permissions <dir> ls [--json] | rm <tool> | reset` — what the
/// person always allows in the project, through the ops no agent reaches
/// (`permissions_command.zig`).
fn runPermissions(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const target: permissions_command.Target = .{
        .tool = if (invocation.rest().len > 0) invocation.rest()[0] else "",
        .all_projects = invocation.all_projects,
    };
    const action: permissions_command.Action = switch (invocation.permissions_action.?) {
        .ls => .{ .ls = .{ .json = invocation.json } },
        .rm => if (invocation.all_projects) .{ .rm_all_projects = target.tool } else .{ .rm = target.tool },
        .reset => .reset,
        .add => .{ .add = target },
        .deny => .{ .deny = target },
        .bypass => blk: {
            if (std.mem.eql(u8, target.tool, "on")) break :blk .{ .bypass = true };
            if (std.mem.eql(u8, target.tool, "off")) break :blk .{ .bypass = false };
            try out.print("zigame: bypass takes on or off (`zigame permissions {f} bypass off`)\n", .{shell_word.of(invocation.dir.?)});
            return exit_failure;
        },
    };
    return permissions_command.run(init.arena.allocator(), session.ops(), action, out);
}

/// `zigame lanes <dir> [ls] | new | stop | rm | merge | keep` — the project's lanes
/// (`lanes_commands.zig`). The session opens untrusted: a
/// terminal runs no lane's worker, so nothing of the project's own runs.
fn runLanes(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try command_session.openSessionUntrusted(init, invocation.dir.?, out, .{ .trusted = false })) orelse return exit_failure;
    defer session.deinit();
    const first = if (invocation.rest().len > 0) invocation.rest()[0] else "";
    const action: lanes_commands.Action = switch (invocation.lanes_action orelse .ls) {
        .ls => .ls,
        .new => .{ .new = .{
            .name = if (first.len > 0) first else null,
            .agent_id = invocation.agent_id orelse "",
            .label = invocation.label orelse "",
        } },
        .stop => .{ .stop = first },
        .rm => .{ .rm = .{ .name = first, .force = invocation.force, .discard = if (invocation.dirty_choice) |choice| choice == .discard else false } },
        .merge => .{ .merge = .{
            .name = first,
            .plan = invocation.merge_plan,
            .take = invocation.merge_take,
            .files = invocation.merge_files,
            .entities = invocation.merge_entities,
        } },
        .keep => .{ .keep = .{ .max_kept = invocation.max_kept, .upload = if (invocation.upload) true else if (invocation.no_upload) false else null } },
    };
    return lanes_commands.run(init.arena.allocator(), session.ops(), action, invocation.json, out);
}

fn runLua(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    return lua_command.lua(init.arena.allocator(), session.ops(), .{
        .source = invocation.rest()[0],
        .json = invocation.json,
        .scene_path = session.project.defaultScenePath(),
    }, out);
}

/// This executable's absolute path: what a lane's worker is started from.
fn selfExePath(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try std.process.executablePath(io, &buffer);
    return arena.dupe(u8, buffer[0..length]);
}
