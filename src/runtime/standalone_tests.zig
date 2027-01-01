//! `zigame run`, headless — the standalone half of the Phase 10 gate
//! (step 14).
//!
//! `src/ops/gate10_tests.zig` drives the same finished game through the
//! `replay` op, which is the door `zigame run --replay` takes and which lives
//! in the core tier. These tests drive the OTHER entry — `standalone.run`, the
//! real loop a person and a packaged game use — with a gamepad held down
//! through the harness, because "the game plays standalone with a controller"
//! is a claim about that loop and not about the op.
const std = @import("std");
const player_ops = @import("../ops/player_ops.zig");
const replay_watch = @import("../ops/replay_watch.zig");
const standalone = @import("standalone.zig");
const frame_steps = @import("frame_steps.zig");
const sdl_keys = @import("sdl_keys.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const api = @import("../ops/api.zig");
const audio = @import("../audio/audio.zig");
const museum_paths = @import("museum_paths");
const tree = @import("../package/tree.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

test "project metadata installs the saved icon on a hidden native game window" {
    const sdl3 = @import("sdl3");
    var game = try Game.init();
    defer game.deinit();
    const pixels: [16 * 16 * 4]u8 = @splat(255);
    const png = try @import("../image/png.zig").encodeRgba(allocator, 16, 16, &pixels);
    defer allocator.free(png);
    try game.session.project.writeFile("assets/icon.png", png);
    try game.session.ops().setMetadataSettings("{\"icon\":\"assets/icon.png\"}");
    try sdl3.init(.{ .video = true });
    // Only the reference taken here: `sdl3.shutdown()` (`SDL_Quit`) would tear
    // down the video subsystem `headless.sharedDevice` holds for the whole test
    // binary (see `platform/gamepad_tests.zig`).
    defer sdl3.quit(.{ .video = true });
    try @import("../platform/window_test_support.zig").needRealWindow("window icons");
    const window = try sdl3.video.Window.init("Icon regression", 100, 100, .{ .hidden = true });
    defer window.deinit();
    try standalone.applyWindowIcon(allocator, &game.session.project, window);
    if (@import("builtin").os.tag == .windows) {
        const native = struct {
            extern "user32" fn SendMessageW(?*anyopaque, u32, usize, isize) callconv(.winapi) isize;
        };
        const properties = try window.getProperties();
        const hwnd = properties.win32_hwnd.?.value;
        // WM_GETICON / ICON_BIG: the actual window owns a copied HICON after
        // the source PNG pixels and SDL surface have been freed.
        try expect(native.SendMessageW(hwnd, 0x7f, 1, 0) != 0);
    }
    try game.session.project.writeFile("assets/icon.png", "damaged after saving");
    try std.testing.expectError(error.InvalidIconImage, standalone.applyWindowIcon(allocator, &game.session.project, window));
}

test "a game whose first scene cannot be read does not play an empty world" {
    var game = try Game.init();
    defer game.deinit();
    try game.session.project.writeFile(game.session.project.defaultScenePath(), "{\"zigame_scene\":1,\"entities\":[");
    try std.testing.expectError(error.SceneNotLoaded, standalone.run(.{ .allocator = allocator, .io = std.testing.io, .project_dir = game.root, .headless = true, .seconds = 0.1 }));
}

test "window settings reach the standalone host and its first recorded UI viewport" {
    var game = try Game.init();
    defer game.deinit();
    try game.session.ops().setWindowSettings("{\"title\":\"Moon game\",\"width\":800,\"height\":600,\"fullscreen\":true,\"vsync\":false}");
    const options = standalone.Options{ .allocator = allocator, .io = std.testing.io, .project_dir = game.root, .headless = true, .seconds = 0.02 };
    const window = try standalone.windowOptions(game.session.project.manifest(), options);
    try std.testing.expectEqualStrings("Moon game", window.title);
    try std.testing.expectEqual(@as(u32, 800), window.width);
    try expect(window.fullscreen and !window.vsync);
    var override = options;
    override.width = 1024;
    override.fullscreen = false;
    override.vsync = true;
    const overridden = try standalone.windowOptions(game.session.project.manifest(), override);
    try std.testing.expectEqual(@as(u32, 1024), overridden.width);
    try std.testing.expectEqual(@as(u32, 600), overridden.height);
    try expect(!overridden.fullscreen and overridden.vsync);
    override.width = 0;
    try std.testing.expectError(error.InvalidWindowSettings, standalone.windowOptions(game.session.project.manifest(), override));

    const replay = @import("../harness/replay.zig");
    var recording = try replay.Replay.init(allocator, .{ .scene = "scenes/main.json" });
    defer recording.deinit();
    game.session.setRecorder(&recording);
    defer game.session.setRecorder(null);
    _ = try standalone.runSession(game.session, options);
    try std.testing.expectEqual([2]u32{ 800, 600 }, recording.header.viewport);
    try std.testing.expectEqualStrings("title", recording.header.screens[0]);
    try std.testing.expectEqual(@as(u32, 800), game.session.ui_width);
    try std.testing.expectEqual(@as(u32, 600), game.session.ui_height);
}

test "Escape is delivered to a configured pause menu instead of closing the game" {
    var game = try Game.init();
    defer game.deinit();
    try expect(!standalone.escapeQuits(game.session));
}

test "a window over the game gets the cursor and Escape, and a bar that stays gets neither" {
    const kit_mod = @import("../ops/screen_test_kit.zig");
    const window =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Bag","components":
        \\ {"Screen":{"captures_input":false,"pauses_world":false,"interactive":"pointer","layer":"LAYER"}}}]}
    ;
    // No pause screen, as in a small game: Escape there closes the window it is in.
    var kit = try kit_mod.Kit.init(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[]}") },
        .{ .path = "ui/bag.json", .text = comptime replaceLayer(window, "window") },
        .{ .path = "ui/bar.json", .text = comptime replaceLayer(window, "hud") },
    });
    defer kit.deinit();
    kit.session.cursor_locked = true;
    kit.session.cursor_visible = false;
    try expect(standalone.escapeQuits(kit.session));
    try kit.show("bar");
    try expect(standalone.escapeQuits(kit.session));
    try std.testing.expectEqual(standalone.Cursor{ .is_locked = true, .is_visible = false }, standalone.Cursor.of(kit.session));
    try kit.show("bag");
    try expect(!standalone.escapeQuits(kit.session));
    try std.testing.expectEqual(standalone.Cursor{ .is_locked = false, .is_visible = true }, standalone.Cursor.of(kit.session));
    try kit.tap(.{ .kind = .key, .name = "Escape" }, 2);
    try expect(standalone.escapeQuits(kit.session));
    try std.testing.expectEqual(standalone.Cursor{ .is_locked = true, .is_visible = false }, standalone.Cursor.of(kit.session));
}

fn replaceLayer(comptime text: []const u8, comptime layer: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, text, "LAYER").?;
    return text[0..at] ++ layer ++ text[at + "LAYER".len ..];
}

test "a standalone recording preserves the title screen that pauses its first frames" {
    var game = try Game.init();
    defer game.deinit();
    const replay_mod = @import("../harness/replay.zig");
    var recording = try replay_mod.Replay.init(allocator, .{ .scene = "scenes/main.json" });
    defer recording.deinit();
    game.session.setRecorder(&recording);
    defer game.session.setRecorder(null);
    try game.session.ops().injectInput(.{ .kind = .key, .name = "D", .phase = .hold });
    _ = try standalone.runSession(game.session, .{ .allocator = allocator, .io = std.testing.io, .project_dir = game.root, .headless = true, .seconds = 0.2 });
    try std.testing.expectEqualStrings("title", recording.header.screens[0]);
    try recording.addDigest(game.session.frame, game.session.stateDigest());
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try game.session.project.writeFile("replays/title.replay", text);
    const result = try game.session.ops().replay(allocator, .{ .path = "replays/title.replay" });
    defer Session.freeReplayResult(allocator, result);
    try expect(result.reproduced());
}

test "a watched recording steps the same game the replay op re-runs, to the same final digest" {
    var game = try Game.init();
    defer game.deinit();
    sdl_keys.poll_gamepads = false;
    defer sdl_keys.poll_gamepads = true;
    const replay_mod = @import("../harness/replay.zig");
    var recording = try replay_mod.Replay.init(allocator, .{ .scene = "scenes/main.json" });
    defer recording.deinit();
    // A walk, a stop and a turn spread over frames: the shape a person's
    // recording has, two rows on one frame included.
    try recording.addInput(3, .{ .kind = .gamepad_axis, .name = "leftx", .phase = .hold, .value = 1 });
    try recording.addInput(3, .{ .kind = .gamepad_axis, .name = "lefty", .phase = .hold, .value = 0.3 });
    try recording.addInput(40, .{ .kind = .gamepad_axis, .name = "leftx", .phase = .hold, .value = 0 });
    try recording.addInput(70, .{ .kind = .gamepad_axis, .name = "leftx", .phase = .hold, .value = -0.5 });
    try recording.addInput(90, .{ .kind = .gamepad_axis, .name = "lefty", .phase = .hold, .value = 0 });
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try game.session.project.writeFile("replays/walk.replay", text);
    const result = try game.session.ops().replay(allocator, .{ .path = "replays/walk.replay" });
    defer Session.freeReplayResult(allocator, result);

    // What the window does with --watch, frame by frame (`runWindowed`): the
    // recording's scene and screens, then each frame's rows and one step. It
    // flashes as much as whoever looks at it wants.
    const theirs = try game.session.ops().playerSettings(allocator, .{ .option = "flash", .value = "0" });
    theirs.deinit();
    try standalone.startWatching(game.session, &recording);
    const start_x = try game.playerX();
    var watching: frame_steps.Watching = .{ .recording = &recording };
    var seconds: f64 = 0;
    while (!watching.over) {
        var owed: f64 = 0;
        _ = try frame_steps.watch(game.session, &watching, Session.fixed_dt, &owed, &seconds);
    }
    try std.testing.expectEqual(result.frames, game.session.frame);
    try std.testing.expectEqual(result.final_digest, game.session.stateDigest());
    try std.testing.expectEqual(@as(f32, 0), game.session.world.viewer.flash);
    // …and the recording moved the player: two idle worlds would agree too.
    try expect(@abs(try game.playerX() - start_x) > 0.5);
}

test "a watched recording is played with the keys and the options its player had" {
    var game = try Game.init();
    defer game.deinit();
    sdl_keys.poll_gamepads = false;
    defer sdl_keys.poll_gamepads = true;
    const session = game.session;
    const ops = session.ops();
    try ops.setPlayState(.playing);
    // They walk right with K, so D, the game's own key for it, does nothing.
    for ([_]api.PlayerSettingsRequest{ .{ .control = "Horizontal", .input = "K" }, .{ .option = "text.size", .value = "1.5" } }) |wish| {
        const settings = try ops.playerSettings(allocator, wish);
        settings.deinit();
    }
    const replay_mod = @import("../harness/replay.zig");
    var recording = try replay_mod.Replay.init(allocator, .{ .scene = "scenes/main.json", .seed = session.seed, .actions = true });
    defer recording.deinit();
    session.setRecorder(&recording);
    var keys: @import("../ops/action_play_tests.zig").HostKeys = .{ .session = session };
    const start_x = try game.playerX();
    for (0..90) |frame| {
        keys.held.clear();
        if (frame >= 5 and frame < 35) keys.held.add("K");
        if (frame >= 50 and frame < 85) keys.held.add("D");
        try keys.feed(&recording);
        try ops.step(1);
    }
    session.setRecorder(null);
    const walked = try game.playerX() - start_x;
    const digest = session.stateDigest();
    try expect(walked > 0.5);

    try standalone.startWatching(session, &recording);
    while (session.frame < 90) {
        replay_watch.inject(session, &recording, session.frame);
        try ops.step(1);
    }
    try std.testing.expectApproxEqAbs(walked, try game.playerX() - start_x, 1e-4);
    try std.testing.expectEqual(digest, session.stateDigest());
    try std.testing.expectEqual(@as(f32, 1.5), player_ops.optionOf(session, 1, .text_size));
}

/// A throwaway top-down project whose player is a `PlayerController` on a
/// `CharacterBody` — the collect-and-avoid template as the gate leaves it.
const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Game {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "top_down_2d", "Standalone", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Game) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn find(self: *Game, name: []const u8) !api.Entity {
        var iter = self.session.world.entityIterator();
        while (iter.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        return error.NoSuchEntity;
    }

    fn playerX(self: *Game) !f32 {
        const player = try self.find("Player");
        return self.session.world.getComponent(player, components.Transform).?.position[0];
    }
};

test "zigame run plays the template standalone, and a held stick walks the player" {
    var game = try Game.init();
    defer game.deinit();
    // No real controller in a test run; the harness is the controller.
    sdl_keys.poll_gamepads = false;
    defer sdl_keys.poll_gamepads = true;

    const before = try game.playerX();
    // **Past the title screen first.** `zigame run` is the host that starts a
    // GAME, so it puts up whatever the scene marks `show_on_start`, and the
    // top-down template starts on its title (docs/UI.md → "Screens"). The
    // gamepad's south button is `ui_accept`, so this is a player pressing A.
    try game.session.ops().injectInput(.{ .kind = .gamepad_button, .name = "south", .phase = .press, .frames = 2 });
    // The left stick, held over. The project's input map turns it into
    // `Horizontal`, which is what the template's `PlayerController` reads —
    // and nothing about the player mentions a stick, a key or a device.
    try game.session.ops().injectInput(.{ .kind = .gamepad_axis, .name = "leftx", .phase = .hold, .value = 1 });

    const summary = try standalone.runSession(game.session, .{
        .allocator = allocator,
        .io = std.testing.io,
        .project_dir = game.root,
        .headless = true,
        .seconds = 1.0,
    });
    try expect(summary.steps >= 59);
    try expect(!summary.quit_requested);
    try expect(try game.playerX() > before + 1.0);
}

test "the same run with nothing held leaves the player where it was" {
    var game = try Game.init();
    defer game.deinit();
    sdl_keys.poll_gamepads = false;
    defer sdl_keys.poll_gamepads = true;

    const before = try game.playerX();
    const summary = try standalone.runSession(game.session, .{
        .allocator = allocator,
        .io = std.testing.io,
        .project_dir = game.root,
        .headless = true,
        .seconds = 1.0,
    });
    try expect(summary.steps >= 59);
    // The control: without the injection the player does not wander, so the
    // test above is measuring the stick and not the passage of time.
    try expect(@abs(try game.playerX() - before) < 0.05);
}

test "two standalone runs of the same injected input end in the same state" {
    var digest: u64 = 0;
    for (0..2) |run| {
        var game = try Game.init();
        defer game.deinit();
        sdl_keys.poll_gamepads = false;
        defer sdl_keys.poll_gamepads = true;

        try game.session.ops().injectInput(.{ .kind = .gamepad_axis, .name = "leftx", .phase = .hold, .value = 0.6 });
        try game.session.ops().injectInput(.{ .kind = .action, .name = "jump", .phase = .press, .frames = 4 });
        _ = try standalone.runSession(game.session, .{
            .allocator = allocator,
            .io = std.testing.io,
            .project_dir = game.root,
            .headless = true,
            .seconds = 1.5,
        });
        const state = try game.session.ops().getState(allocator, .{});
        defer Session.freeStateResult(allocator, state);
        if (run == 0) digest = state.digest else if (state.digest != digest) {
            std.debug.print("standalone run {d}: digest {x} != {x}\n", .{ run, state.digest, digest });
            return error.NotDeterministic;
        }
    }
}

test "a game window asks for the sound device; a headless run asks for none" {
    // `zigame run` in a window, and a packaged game (`runLaunched` is `run`
    // with the launch file's fields and no brand): a person is listening.
    const windowed = standalone.sessionOptions(.{ .allocator = allocator, .io = std.testing.io });
    try std.testing.expectEqual(audio.host_mode.Host.window, windowed.audio_host);
    const packaged = standalone.sessionOptions(.{ .allocator = allocator, .io = std.testing.io, .project_dir = "game", .brand_title = false, .fullscreen = true });
    try std.testing.expectEqual(audio.host_mode.Host.window, packaged.audio_host);
    // `--headless` (CI, a packaging test): nobody is.
    const headless = standalone.sessionOptions(.{ .allocator = allocator, .io = std.testing.io, .headless = true, .seconds = 2 });
    try std.testing.expectEqual(audio.host_mode.Host.headless, headless.audio_host);
    // No mode forced by name, so `ZIGAME_AUDIO` still decides in the end; with
    // it unset, a real build's window is the platform's device.
    try std.testing.expectEqual(@as(?audio.Mode, null), windowed.audio);
    try std.testing.expectEqual(audio.Mode.device, audio.host_mode.chooseIn(.program, windowed.audio_host, null));
    try std.testing.expectEqual(audio.Mode.no_device, audio.host_mode.chooseIn(.program, headless.audio_host, null));
}

test "a packaged game opens its native code prebuilt and never looks for a compiler; zigame run builds src/" {
    // the rule (9): what a launch file starts is a player's machine.
    const launch = @import("../package/launch.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const launch_json = try launch.render(allocator, .{ .project = "game" });
    defer allocator.free(launch_json);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = launch.file_name, .data = launch_json });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    var found = (try launch.findIn(allocator, std.testing.io, buffer[0..len])) orelse return error.NoLaunchFile;
    defer found.deinit(allocator);
    const launched = standalone.launchedOptions(allocator, std.testing.io, &found, .{ .headless = true });
    try std.testing.expectEqual(@import("../native/native.zig").Mode.prebuilt, standalone.sessionOptions(launched).native);
    const run = standalone.sessionOptions(.{ .allocator = allocator, .io = std.testing.io });
    try std.testing.expectEqual(@import("../native/native.zig").Mode.build, run.native);
}

test "the game window loads assets in the background; the frame never waits on a file" {
    // docs/ASSETS.md -> "Loading in the background". The frame tests build
    // their `Graphics` the same way and stay synchronous; only `runWindowed`
    // switches, right after building its own.
    try std.testing.expectEqual(@import("../assets/cache.zig").Loading.background, standalone.window_asset_loading);
}

test "a headless run takes a step a turn, whatever speed the game asks for: a game of 1.0.0 did, and one of today does" {
    for ([_]bool{ true, false }) |old| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try std.fs.path.join(allocator, &.{ buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)], "game" });
        defer allocator.free(root);
        const frozen = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(museum_paths.games_file).?, "1.0.0", "empty" });
        defer allocator.free(frozen);
        _ = try tree.copyDir(allocator, std.testing.io, frozen, root);
        const session = try Session.open(allocator, std.testing.io, root);
        defer session.deinit();
        if (!old) try session.project.setManifestKey(allocator, "engine", null);
        try session.loadDefaultScene();
        // A quarter of the speed, from the first step on. A person sees that in the
        // window; a run with none of its own (CI, a server) counts its steps.
        try session.project.writeFile("scripts/slow.lua", "function on_start(self) zigame.time.set_scale(0.25) end\n");
        _ = try session.ops().spawn(.{ .name = "Slow", .components_json = "{\"Script\":{\"path\":\"scripts/slow.lua\"}}" });
        const summary = try standalone.runSession(session, .{
            .allocator = allocator,
            .io = std.testing.io,
            .project_dir = root,
            .headless = true,
            .seconds = 0.5,
        });
        errdefer std.debug.print("a game of {s}: {d} steps in half a second, at speed {d}\n", .{ if (old) "1.0.0" else "today", summary.steps, session.time_scale });
        try std.testing.expectApproxEqAbs(30, @as(f64, @floatFromInt(summary.steps)), 1);
    }
}

test "a headless run of a trusted game leaves Steam alone even with an App ID and library" {
    const steam = @import("../native/steam.zig");
    if (comptime !steam.enabled) return error.SkipZigTest;
    steam.Probe.attempts = 0;
    defer steam.Probe.attempts = 0;
    var game = try Game.init();
    defer game.deinit();
    sdl_keys.poll_gamepads = false;
    defer sdl_keys.poll_gamepads = true;
    const relative = "runtime/" ++ @import("../project/steam_settings.zig").file_name;
    try game.session.project.setManifestKey(allocator, "steam", "{\"app_id\":12345,\"directory\":\"runtime\"}");
    try game.session.project.writeFile(relative, @embedFile("steam_fixture"));
    try expect(game.session.trusted);
    _ = try standalone.runSession(game.session, .{ .allocator = allocator, .io = std.testing.io, .project_dir = game.root, .headless = true, .seconds = 0.2 });
    try std.testing.expectEqual(0, steam.Probe.attempts);
    try expect(!game.session.interactive_play);

    // The normal entry records an attempt without opening even a working fixture.
    game.session.interactive_play = true;
    var client = steam.Client{};
    defer {
        client.stop(game.session);
        if (client.lib) |*lib| lib.close();
    }
    client.start(game.session);
    try std.testing.expectEqual(1, steam.Probe.attempts);
    try expect(client.lib == null);
    client.startFixture(game.session);
    try expect(client.info.reason == null);
}
