//! **One press is one thing** (docs/UI.md -> "Navigation", "Pausing and
//! capturing").
//!
//! The Phase 11 gate (`gate11_tests.zig`) presses everything for exactly ONE
//! stepped frame, and a person never does: a tap on a key or a pad button is
//! 60-120 ms, four to seven frames at 60 Hz, a stick stays over for as long as
//! the thumb does, and a mouse rests where it was left. The live drive of
//! 2026-09-24 (a ViGEm pad, a real keyboard, `zigame run` at three sizes) found
//! three bugs the one-frame gate could not see, and every test here drives a
//! press of a person's length through the same injected input a replay uses:
//!
//!  - **a pause press held for more than one frame** showed the pause screen
//!    and hid it on the very next frame (`screen_shown` 241, `screen_hidden`
//!    242 in the trace): a frozen world skipped the scripts, and the scripts
//!    were the only thing that rolled the input's press edges, so the same
//!    press was new again every frame the menu was up;
//!  - **a pointer resting over a button pinned the focus to it**, so neither
//!    the d-pad nor the arrow keys could move it anywhere;
//!  - **the press that resumed the game was also a jump** — the menu took it,
//!    and the game took it again.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const action_play_tests = @import("action_play_tests.zig");
const components = @import("../components/mod.zig");
const events_mod = @import("../harness/events.zig");
const harness = @import("../harness/harness.zig");
const input_ops = @import("input_ops.zig");
const navigation = @import("../ui/navigation.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Frames a person's quick tap is down for: 90 ms at 60 Hz, the ViGEm drive's
/// `press` and a little over `keybd_event`'s 60 ms hold.
const tap_frames: u32 = 5;

/// The platformer template, playing, with its title screen up — what
/// `zigame run` does at start.
const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Game {
        return initWith(null);
    }

    /// The same, with `ui/title.json` replaced first (a longer menu).
    fn initWith(title_json: ?[]const u8) !Game {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "platformer", "Presses", .{ .git = false });
        if (title_json) |text| try project.writeFile("ui/title.json", text);
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.ui_width = 1280;
        session.ui_height = 720;
        try session.ops().setPlayState(.playing);
        session.showStartScreens();
        try session.ops().step(1);
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Game) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn inject(self: *Game, request: api.InjectInputRequest) !void {
        try self.session.ops().injectInput(request);
    }

    fn step(self: *Game, frames: u32) !void {
        try self.session.ops().step(frames);
    }

    /// Hold `request` down for `frames` stepped frames, then let it go and
    /// step two more — a person's tap, and the frame after it.
    fn hold(self: *Game, request: api.InjectInputRequest, frames: u32) !void {
        var press = request;
        press.phase = .press;
        press.frames = frames;
        try self.inject(press);
        try self.step(frames + 2);
    }

    fn shown(self: *Game, name: []const u8) bool {
        return self.session.screens.isShown(name);
    }

    /// The focused widget's name on screen `screen`.
    fn focus(self: *Game, screen: []const u8) []const u8 {
        const instance = self.session.screens.find(screen) orelse return "";
        return instance.world.getName(instance.focus) orelse "";
    }

    /// Script events since `frame` whose detail mentions every word in `words`.
    fn countEvents(self: *Game, since: u64, words: []const []const u8) usize {
        var records: [events_mod.default_capacity]events_mod.Record = undefined;
        const found = self.session.event_log.collect(.{ .since_frame = since, .kind = .script_event, .max = records.len }, &records);
        var count: usize = 0;
        for (found) |*record| {
            const detail = record.detail();
            const all = for (words) |word| {
                if (std.mem.indexOf(u8, detail, word) == null) break false;
            } else true;
            if (all) count += 1;
        }
        return count;
    }

    /// Past the title with a one-frame press (the gate's own tap) and onto
    /// the ground, so a jump is possible.
    fn startPlaying(self: *Game) !void {
        try self.inject(.{ .kind = .action, .name = "ui_accept", .frames = 1 });
        try self.step(2);
        if (self.shown("title")) return error.TitleStillUp;
        // The player spawns above the floor and lands a few frames later.
        try self.step(60);
    }

    /// Where a button of `screen` is, in the window's pixels.
    fn centreOf(self: *Game, screen: []const u8, widget: []const u8) ![2]f32 {
        const laid = try self.session.ops().screenLayout(allocator, .{ .screen = screen, .width = 1280, .height = 720 });
        defer Session.freeScreenLayout(allocator, laid);
        for (laid.widgets) |found| {
            if (!std.mem.eql(u8, found.name, widget)) continue;
            return .{ found.x + found.w / 2, found.y + found.h / 2 };
        }
        return error.NoSuchWidget;
    }
};

// ─── The pause toggle ──────────────────────────────────────────────────────

test "a pause press held for several frames shows the pause screen once and leaves it up" {
    // The keyboard's Esc, the pad's Start and the action itself: three doors,
    // one toggle, and each held for a person's tap rather than one frame.
    const presses = [_]api.InjectInputRequest{
        .{ .kind = .key, .name = "Escape" },
        .{ .kind = .gamepad_button, .name = "start" },
        .{ .kind = .action, .name = "pause" },
    };
    for (presses) |press| {
        var game = try Game.init();
        defer game.deinit();
        try game.startPlaying();
        const since = game.session.frame;

        try game.hold(press, tap_frames);
        try game.step(20);
        if (!game.shown("pause")) {
            std.debug.print("{s} {s}: pause is not up after a {d}-frame press ({d} shown, {d} hidden)\n", .{
                @tagName(press.kind),
                press.name,
                tap_frames,
                game.countEvents(since, &.{ "screen_shown", "pause" }),
                game.countEvents(since, &.{ "screen_hidden", "pause" }),
            });
            return error.PauseNotUp;
        }
        try expectEqual(@as(usize, 1), game.countEvents(since, &.{ "screen_shown", "pause" }));
        try expectEqual(@as(usize, 0), game.countEvents(since, &.{ "screen_hidden", "pause" }));

        // …and the same press, held again, takes it down exactly once.
        try game.hold(press, tap_frames);
        try game.step(20);
        try expect(!game.shown("pause"));
        try expectEqual(@as(usize, 1), game.countEvents(since, &.{ "screen_shown", "pause" }));
        try expectEqual(@as(usize, 1), game.countEvents(since, &.{ "screen_hidden", "pause" }));
    }
}

// ─── Walking the focus ─────────────────────────────────────────────────────

/// A title with four buttons in a column, so a walk that skips one shows.
const four_buttons =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Screen","parent":null,"components":{"Screen":{"name":"title","pauses_world":true,"captures_input":true,"order":100}}},
    \\{"id":1,"name":"Column","parent":0,"components":{"Panel":{"layout":"column","gap":16,"anchor":"center","pivot":"center","size":[100,100],"width_mode":"percent","height_mode":"percent","color":"none"}}},
    \\{"id":2,"name":"First","parent":1,"components":{"Button":{"label":"First","size":[260,0]}}},
    \\{"id":3,"name":"Second","parent":1,"components":{"Button":{"label":"Second","size":[260,0]}}},
    \\{"id":4,"name":"Third","parent":1,"components":{"Button":{"label":"Third","size":[260,0]}}},
    \\{"id":5,"name":"Fourth","parent":1,"components":{"Button":{"label":"Fourth","size":[260,0]}}}
    \\]}
;

test "a d-pad or arrow press held for a tap moves the focus one widget, never past the next" {
    const presses = [_]api.InjectInputRequest{
        .{ .kind = .gamepad_button, .name = "dpdown" },
        .{ .kind = .key, .name = "Down" },
    };
    for (presses) |press| {
        var game = try Game.initWith(four_buttons);
        defer game.deinit();
        try expectEqualStrings("First", game.focus("title"));
        try game.hold(press, tap_frames);
        try expectEqualStrings("Second", game.focus("title"));
        try game.hold(press, tap_frames);
        try expectEqualStrings("Third", game.focus("title"));
    }
}

test "a held stick walks one widget, then repeats after a pause, one widget at a time" {
    var game = try Game.initWith(four_buttons);
    defer game.deinit();
    try expectEqualStrings("First", game.focus("title"));

    // Pushed down and held: one step at once, and nothing more until the
    // repeat delay has passed — not one widget per frame.
    const delay = navigation.repeat_delay_frames;
    const interval = navigation.repeat_interval_frames;
    try game.inject(.{ .kind = .gamepad_axis, .name = "lefty", .value = 1 });
    try game.step(delay);
    try expectEqualStrings("Second", game.focus("title"));
    // Held one frame longer than the delay: the walk goes on, one at a time.
    try game.step(1);
    try expectEqualStrings("Third", game.focus("title"));
    try game.step(interval - 1);
    try expectEqualStrings("Third", game.focus("title"));
    try game.step(1);
    try expectEqualStrings("Fourth", game.focus("title"));
    // Let go, and nothing more happens.
    try game.inject(.{ .kind = .gamepad_axis, .name = "lefty", .value = 0 });
    try game.step(30);
    try expectEqualStrings("Fourth", game.focus("title"));

    // A stick barely over the menu's threshold and back does not stutter: it
    // is still exactly one step up.
    try game.inject(.{ .kind = .gamepad_axis, .name = "lefty", .value = -0.9 });
    try game.step(6);
    try game.inject(.{ .kind = .gamepad_axis, .name = "lefty", .value = 0 });
    try game.step(2);
    try expectEqualStrings("Third", game.focus("title"));
}

// ─── The pointer ───────────────────────────────────────────────────────────

test "a pointer resting over a button does not pin the focus; moving it does focus" {
    var game = try Game.init();
    defer game.deinit();
    const play = try game.centreOf("title", "PlayButton");

    // The mouse is left over Play — where a window opened under it, or where
    // it was put down before the person picked up the pad.
    try game.inject(.{ .kind = .mouse_move, .x = play[0], .y = play[1] });
    try game.step(2);
    try expectEqualStrings("PlayButton", game.focus("title"));

    try game.hold(.{ .kind = .gamepad_button, .name = "dpdown" }, tap_frames);
    try expectEqualStrings("QuitButton", game.focus("title"));
    try game.step(30);
    try expectEqualStrings("QuitButton", game.focus("title"));
    try game.hold(.{ .kind = .key, .name = "Up" }, tap_frames);
    try expectEqualStrings("PlayButton", game.focus("title"));
    try game.hold(.{ .kind = .key, .name = "Down" }, tap_frames);
    try expectEqualStrings("QuitButton", game.focus("title"));

    // Moving the mouse, even a few pixels over the same button, is the
    // person reaching for it: the focus follows the pointer again.
    try game.inject(.{ .kind = .mouse_move, .x = play[0] + 3, .y = play[1] });
    try game.step(2);
    try expectEqualStrings("PlayButton", game.focus("title"));
}

test "a click presses the button under the pointer even when the focus is on another" {
    var game = try Game.init();
    defer game.deinit();
    const play = try game.centreOf("title", "PlayButton");
    try game.inject(.{ .kind = .mouse_move, .x = play[0], .y = play[1] });
    try game.step(2);
    try game.hold(.{ .kind = .gamepad_button, .name = "dpdown" }, tap_frames);
    try expectEqualStrings("QuitButton", game.focus("title"));

    // The click lands on Play. Pressing the FOCUSED button would quit.
    try game.inject(.{ .kind = .mouse_button, .name = "left", .x = play[0], .y = play[1], .frames = tap_frames });
    try game.step(tap_frames + 2);
    try expect(!game.session.quit_requested);
    try expect(!game.shown("title"));
    try expect(game.shown("hud"));
}

// ─── The game does not get the menu's press ────────────────────────────────

test "the press that resumes the game or starts it is not also a jump" {
    // South is `ui_accept` AND `jump` in the built-in map, so A on Resume is
    // a jump waiting to happen on the frame the menu goes away.
    var game = try Game.init();
    defer game.deinit();
    var since = game.session.frame;
    try game.hold(.{ .kind = .gamepad_button, .name = "south" }, tap_frames);
    try expect(!game.shown("title"));
    try game.step(60);
    try expectEqual(@as(usize, 0), game.countEvents(since, &.{"\"jumped\""}));

    try game.inject(.{ .kind = .action, .name = "pause", .frames = 1 });
    try game.step(3);
    try expect(game.shown("pause"));
    try expectEqualStrings("ResumeButton", game.focus("pause"));
    since = game.session.frame;
    try game.hold(.{ .kind = .gamepad_button, .name = "south" }, tap_frames);
    try expect(!game.shown("pause"));
    try game.step(30);
    try expectEqual(@as(usize, 0), game.countEvents(since, &.{"\"jumped\""}));

    // The control: the NEXT press of the same button, with no menu up, jumps.
    // Without it this test would pass on a game whose jump is broken.
    since = game.session.frame;
    try game.hold(.{ .kind = .gamepad_button, .name = "south" }, tap_frames);
    try game.step(10);
    try expectEqual(@as(usize, 1), game.countEvents(since, &.{"\"jumped\""}));
}

test "an action held through a menu reads as up until it is let go" {
    // The snapshot's own view, which a script's `zigame.input.action_down` and
    // every behaviour read: `jump` stays up for the rest of the hold that the
    // menu took, and comes back with the next press.
    var game = try Game.init();
    defer game.deinit();
    try game.inject(.{ .kind = .gamepad_button, .name = "south", .phase = .hold });
    try game.step(3);
    try expect(!game.shown("title"));
    const snapshot = game.session.scriptInput().?;
    try expect(!snapshot.actionDown("jump"));
    try game.step(10);
    try expect(!snapshot.actionDown("jump"));
    try game.inject(.{ .kind = .gamepad_button, .name = "south", .phase = .release });
    try game.step(2);
    try game.inject(.{ .kind = .gamepad_button, .name = "south", .frames = 3 });
    try game.step(1);
    try expect(snapshot.actionDown("jump"));
}

test "a direction held through a menu moves the player in the very tick the menu goes" {
    // As it was before an action had a trigger or a context, so a recording
    // that pauses while moving is still the same game.
    var game = try Game.init();
    defer game.deinit();
    try game.startPlaying();
    const session = game.session;
    const snapshot = session.scriptInput().?;
    try game.inject(.{ .kind = .key, .name = "D", .phase = .hold });
    try game.step(20);
    const before = playerX(session);
    try game.step(1);
    const stride = playerX(session) - before;
    try expect(stride > 0.01);
    try game.inject(.{ .kind = .action, .name = "pause", .frames = 1 });
    try game.step(3);
    try expect(game.shown("pause"));
    try expectEqual(@as(f32, 0), input_ops.actionValue(session, "Horizontal"));
    const still = playerX(session);
    try game.inject(.{ .kind = .gamepad_button, .name = "south", .frames = 1 });
    for (0..10) |_| {
        try expectEqual(still, playerX(session));
        try game.step(1);
        if (!game.shown("pause")) break;
    }
    try expect(!game.shown("pause"));
    // A script reads the menu's 0 in that tick, and the direction in the next.
    try expectEqual(@as(f32, 0), snapshot.axis("Horizontal"));
    const gone = playerX(session);
    try game.step(1);
    try expectEqual(@as(f32, 1), snapshot.axis("Horizontal"));
    // A whole stride in both: the speed of the second was set in the first.
    const after = playerX(session) - gone;
    errdefer std.debug.print("a stride is {d:.4}: {d:.4} as the menu went, {d:.4} in the tick after it\n", .{ stride, gone - still, after });
    try std.testing.expectApproxEqAbs(stride, gone - still, stride * 0.01);
    try std.testing.expectApproxEqAbs(stride, after, stride * 0.01);
}

fn playerX(session: *Session) f32 {
    const player = session.findEntityByName("Player").?;
    return session.world.getComponent(player, components.Transform).?.position[0];
}

test "a recording that pauses while a direction is held is the same play, run again and watched" {
    var game = try Game.init();
    defer game.deinit();
    const session = game.session;
    const ops = session.ops();
    // Without the title, which a Stop leaves up: a recording's header would
    // have to name it. And with a script that adds up what it is told.
    try ops.setPlayState(.stopped);
    session.screens.clear();
    try session.project.writeFile("scripts/told.lua",
        \\function on_update(self, dt)
        \\  local at = self:get("Transform").position
        \\  at.y = at.y + zigame.input.axis("Horizontal")
        \\  self:set("Transform", { position = at })
        \\end
    );
    _ = try ops.spawn(.{ .name = "Told", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/told.lua\"}}" });
    try ops.saveScene("scenes/main.json");
    try ops.setPlayState(.playing);
    var recording = try harness.Replay.init(allocator, .{ .project = "Presses", .scene = "scenes/main.json", .seed = session.seed, .actions = true });
    defer recording.deinit();
    session.recorder = &recording;
    defer session.recorder = null;
    var keys: action_play_tests.HostKeys = .{ .session = session };
    // The first and the last frame the menu was up in.
    var paused: [2]usize = .{ 0, 0 };
    for (0..160) |frame| {
        keys.held.clear();
        if (frame >= 60 and frame < 140) keys.held.add("D");
        if (frame >= 80 and frame < 84) keys.held.add("Escape");
        if (frame >= 100 and frame < 104) keys.held.add("Return");
        try keys.feed(&recording);
        try recording.addDigest(session.frame, session.stateDigest());
        try ops.step(1);
        if (!game.shown("pause")) continue;
        if (paused[0] == 0) paused[0] = frame;
        paused[1] = frame;
    }
    try expectEqual([2]usize{ 80, 99 }, paused);
    // The 20 ticks before the menu and the 39 after the one it went in.
    const told = session.world.getComponent(session.findEntityByName("Told").?, components.Transform).?.position[1];
    try expectEqual(@as(f32, 59), told);
    try recording.addDigest(session.frame, session.stateDigest());
    session.recorder = null;
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/paused.replay", text);
    const again = try ops.replay(allocator, .{ .path = "replays/paused.replay" });
    defer Session.freeReplayResult(allocator, again);
    try expectEqual(@as(?u64, null), again.diverged_frame);
    try ops.setPlayState(.stopped);
    try ops.loadScene("scenes/main.json");
    try action_play_tests.expectSameSeen(session, "replays/paused.replay", again.final_digest);
}

test "the pause action does nothing while another menu has the input" {
    // Found live (2026-09-24, `zigame run` at 800x600): Esc on the TITLE put the
    // pause menu over it, and Resume then dropped the player back onto the
    // title. The pause screen is the game's; a menu that already has the input
    // (the title, game over) is not paused over.
    var game = try Game.init();
    defer game.deinit();
    try expect(game.shown("title"));
    const since = game.session.frame;
    try game.hold(.{ .kind = .key, .name = "Escape" }, tap_frames);
    try game.hold(.{ .kind = .gamepad_button, .name = "start" }, tap_frames);
    try game.step(10);
    try expect(!game.shown("pause"));
    try expectEqual(@as(usize, 0), game.countEvents(since, &.{ "screen_shown", "pause" }));

    // Past the title, over the HUD (which does not take input), it pauses.
    try game.startPlaying();
    try game.hold(.{ .kind = .key, .name = "Escape" }, tap_frames);
    try expect(game.shown("pause"));
    try game.hold(.{ .kind = .key, .name = "Escape" }, tap_frames);
    try expect(!game.shown("pause"));

    // Game over has the input too.
    try game.session.ops().showScreen(.{ .name = "game_over" });
    try game.step(2);
    try game.hold(.{ .kind = .gamepad_button, .name = "start" }, tap_frames);
    try expect(!game.shown("pause"));
}

test "ui_back closes the pause screen once, and does nothing on the title" {
    // `ui_back` is "Menu: go back" in the built-in map (B / Circle, Backspace,
    // Esc) and nothing read it: the coordinator's pad drive pressed B on the
    // pause menu and stayed paused (`dry-pad-1280b/09-b-backs-out.png`).
    const backs = [_]api.InjectInputRequest{
        .{ .kind = .gamepad_button, .name = "east" },
        .{ .kind = .key, .name = "Backspace" },
    };
    for (backs) |back| {
        var game = try Game.init();
        defer game.deinit();
        // On the title, back goes nowhere: the title is where the game starts.
        try game.hold(back, tap_frames);
        try expect(game.shown("title"));
        try game.startPlaying();

        try game.inject(.{ .kind = .action, .name = "pause", .frames = 1 });
        try game.step(3);
        try expect(game.shown("pause"));
        const since = game.session.frame;
        try game.hold(back, tap_frames);
        try game.step(10);
        if (game.shown("pause")) {
            std.debug.print("{s}: the pause screen is still up after back\n", .{back.name});
            return error.BackDidNotClose;
        }
        try expectEqual(@as(usize, 1), game.countEvents(since, &.{ "screen_hidden", "pause" }));
        try expectEqual(@as(usize, 0), game.countEvents(since, &.{ "screen_shown", "pause" }));
    }

    // Esc is `pause` AND `ui_back`: one press still opens the pause screen and
    // leaves it up (back must not undo the press that opened it), and the
    // next press closes it once.
    var game = try Game.init();
    defer game.deinit();
    try game.startPlaying();
    const since = game.session.frame;
    try game.hold(.{ .kind = .key, .name = "Escape" }, tap_frames);
    try game.step(10);
    try expect(game.shown("pause"));
    try game.hold(.{ .kind = .key, .name = "Escape" }, tap_frames);
    try game.step(10);
    try expect(!game.shown("pause"));
    try expectEqual(@as(usize, 1), game.countEvents(since, &.{ "screen_shown", "pause" }));
    try expectEqual(@as(usize, 1), game.countEvents(since, &.{ "screen_hidden", "pause" }));
}
