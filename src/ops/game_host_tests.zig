//! **A scene load in a running game** (docs/UI.md -> "`show_on_start` is the
//! GAME host's", "Pausing and capturing").
//!
//! The coordinator's closing drive of Phase 11 (2026-09-24): a platformer whose
//! only start screen is `game_over`; a click on Retry (`hide_screen
//! game_over`, `load_scene scenes/main.json`) reloaded the scene, the host put
//! the start screen back up, and the same click — still held, re-fed by the
//! host into a snapshot the load had just cleared — pressed Retry again on
//! frame 0: an endless reload loop. In the real template the same Retry landed
//! on the TITLE, and only the title's Play sitting where Retry was hid it.
//!
//! These tests drive the session the way `zigame run` does — a `KeyFeed` over
//! the host's held set, `tick`, then the host's "play stopped" branch — so a
//! press is a person's, held across the frame the load happens on:
//!
//!  - G1: a reload of the scene that is already open (Retry, restart) keeps
//!    playing and does NOT put the start screens back; the screens that take
//!    no input and were up (the HUD) come back; a load of a DIFFERENT scene
//!    shows that scene's start screens;
//!  - G2: a scene load consumes every input edge — the click or the accept
//!    that asked for it is not a press on the new scene's first frame.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const input_map = @import("../runtime/input_map.zig");
const events_mod = @import("../harness/events.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A person's tap, in stepped frames.
const tap_frames: usize = 5;

/// The platformer, with a second level (a copy of the first, so it has the
/// same start card) and — for `onlyGameOverOnStart` — the coordinator's
/// project: game over as the only start screen.
const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    feed: input_map.KeyFeed = .{},
    held: input_map.HostInput = .{},
    loads: usize = 0,

    const Options = struct {
        /// Make `game_over` the only `show_on_start` screen.
        game_over_on_start: bool = false,
        /// Where Retry's `load_scene` row goes.
        retry_target: []const u8 = "scenes/main.json",
    };

    fn open(options: Options) !*Game {
        const self = try allocator.create(Game);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "platformer", "Host", .{ .git = false });
        {
            defer project.deinit();
            var scene = try project.readFile(allocator, "scenes/main.json", 1 << 20);
            defer allocator.free(scene);
            if (options.game_over_on_start) {
                const swapped = try swapStartScreen(scene);
                allocator.free(scene);
                scene = swapped;
                try project.writeFile("scenes/main.json", scene);
            }
            try project.writeFile("scenes/level2.json", scene);
            const over = try project.readFile(allocator, "ui/game_over.json", 1 << 20);
            defer allocator.free(over);
            const target = try std.fmt.allocPrint(allocator, "\"target\": \"{s}\"", .{options.retry_target});
            defer allocator.free(target);
            const retargeted = try std.mem.replaceOwned(u8, allocator, over, "\"target\": \"scenes/main.json\"", target);
            defer allocator.free(retargeted);
            try project.writeFile("ui/game_over.json", retargeted);
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.ui_width = 1280;
        session.ui_height = 720;
        self.* = .{ .tmp = tmp, .root = root, .session = session };
        try session.startGame();
        return self;
    }

    /// `game_over` on start instead of `title`, in the scene file's own words.
    fn swapStartScreen(scene: []const u8) ![]u8 {
        const title_on = "\"path\": \"ui/title.json\",\n              \"show_on_start\": true";
        const over_off = "\"path\": \"ui/game_over.json\",\n              \"show_on_start\": false";
        const step = try std.mem.replaceOwned(u8, allocator, scene, title_on, "\"path\": \"ui/title.json\",\n              \"show_on_start\": false");
        defer allocator.free(step);
        if (std.mem.indexOf(u8, step, over_off) == null) return error.TemplateChanged;
        return std.mem.replaceOwned(u8, allocator, step, over_off, "\"path\": \"ui/game_over.json\",\n              \"show_on_start\": true");
    }

    fn close(self: *Game) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    /// One host frame, as `zigame run` does it: the held set into the
    /// snapshot, one stepped frame, then the host's "play stopped" branch.
    fn frame(self: *Game) void {
        if (self.session.scriptInput()) |snapshot| self.feed.apply(snapshot, &self.held);
        self.session.tick(Session.fixed_dt);
        if (self.session.play_state != .playing) {
            self.loads += 1;
            self.session.resumeGameAfterLoad();
        }
    }

    fn frames(self: *Game, count: usize) void {
        for (0..count) |_| self.frame();
    }

    /// Hold the pointer over `point` with the main button down for a tap,
    /// then let go (the pointer stays).
    fn click(self: *Game, point: [2]f32) void {
        self.held.clear();
        self.held.pointer(point[0], point[1], .{ false, false, false });
        self.frame();
        self.held.clear();
        self.held.pointer(point[0], point[1], .{ true, false, false });
        self.frames(tap_frames);
        self.held.clear();
        self.held.pointer(point[0], point[1], .{ false, false, false });
        self.frames(2);
    }

    /// Hold a key for a tap.
    fn key(self: *Game, name: []const u8) void {
        const pointer = self.pointerAxes();
        self.held.clear();
        if (pointer) |point| self.held.pointer(point[0], point[1], .{ false, false, false });
        self.held.add(name);
        self.frames(tap_frames);
        self.held.clear();
        if (pointer) |point| self.held.pointer(point[0], point[1], .{ false, false, false });
        self.frames(2);
    }

    fn pointerAxes(self: *Game) ?[2]f32 {
        if (self.held.axis(input_map.mouse_inside_axis) == 0) return null;
        return .{ self.held.axis(input_map.mouse_x_axis), self.held.axis(input_map.mouse_y_axis) };
    }

    fn shown(self: *Game, name: []const u8) bool {
        return self.session.screens.isShown(name);
    }

    fn centreOf(self: *Game, screen: []const u8, widget: []const u8) ![2]f32 {
        const laid = try self.session.ops().screenLayout(allocator, .{ .screen = screen, .width = 1280, .height = 720 });
        defer Session.freeScreenLayout(allocator, laid);
        for (laid.widgets) |found| {
            if (!std.mem.eql(u8, found.name, widget)) continue;
            return .{ found.x + found.w / 2, found.y + found.h / 2 };
        }
        return error.NoSuchWidget;
    }

    fn sceneIs(self: *Game, path: []const u8) bool {
        return std.mem.eql(u8, self.session.scene_path orelse "", path);
    }

    fn report(self: *Game, what: []const u8) void {
        std.debug.print("{s}: scene {s}, {d} load(s), play {s}, shown:", .{ what, self.session.scene_path orelse "?", self.loads, @tagName(self.session.play_state) });
        for (self.session.screens.shown()) |instance| std.debug.print(" {s}", .{instance.name()});
        std.debug.print("\n", .{});
    }
};

// ─── G1: which screens a load brings up ───────────────────────────────────

test "Retry of the open scene keeps playing: no start screen, the HUD back, one load" {
    const game = try Game.open(.{});
    defer game.close();
    // Past the title with Enter, onto the HUD.
    try expect(game.shown("title"));
    game.key("Return");
    try expect(!game.shown("title"));
    try expect(game.shown("hud"));
    game.frames(30);

    // Game over, and Retry by keyboard (Retry is its first button).
    try game.session.ops().showScreen(.{ .name = "game_over" });
    game.frames(2);
    game.key("Return");
    game.frames(30);
    if (game.loads != 1 or game.shown("title") or game.shown("game_over") or !game.shown("hud") or game.session.play_state != .playing) {
        game.report("after Retry");
        return error.RetryDidNotKeepPlaying;
    }
    try expect(game.sceneIs("scenes/main.json"));
}

test "a slow motion ends with the scene it began in, on Retry and on the next level" {
    for ([_][]const u8{ "scenes/main.json", "scenes/level2.json" }) |target| {
        const game = try Game.open(.{ .retry_target = target });
        defer game.close();
        game.session.time_scale = 0.25;
        try game.session.ops().loadScene(target);
        try expect(game.session.play_state != .playing);
        game.session.resumeGameAfterLoad();
        try expectEqual(@as(f32, 1), game.session.time_scale);
        try expectEqual(@as(f32, 1), game.session.stepScale());
    }
}

test "a game whose only start screen is game over: Retry reloads once and plays" {
    // The coordinator's project: `game_over` is the start card, and Retry
    // reloads the open scene. It looped for ever, re-showing game over.
    const game = try Game.open(.{ .game_over_on_start = true });
    defer game.close();
    try expect(game.shown("game_over"));
    const retry = try game.centreOf("game_over", "RetryButton");
    game.click(retry);
    game.frames(60);
    if (game.loads != 1 or game.shown("game_over") or game.session.play_state != .playing) {
        game.report("after the Retry click");
        return error.RetryLooped;
    }
}

test "a load of a different scene shows that scene's start screen" {
    const game = try Game.open(.{ .retry_target = "scenes/level2.json" });
    defer game.close();
    game.key("Return");
    try expect(game.shown("hud"));
    try game.session.ops().showScreen(.{ .name = "game_over" });
    game.frames(2);
    game.key("Return");
    game.frames(10);
    if (!game.sceneIs("scenes/level2.json") or !game.shown("title") or game.loads != 1) {
        game.report("after Retry into level 2");
        return error.NewSceneWithoutItsStartScreen;
    }
}

// ─── G2: the press that asked for the load is spent ───────────────────────

test "the click that loaded a scene does not press the button under the pointer on the new scene" {
    // Retry goes to level 2, whose start card is the title; the pointer rests
    // where Retry was, over whatever the title has there.
    const game = try Game.open(.{ .retry_target = "scenes/level2.json" });
    defer game.close();
    game.key("Return");
    try game.session.ops().showScreen(.{ .name = "game_over" });
    game.frames(2);
    const retry = try game.centreOf("game_over", "RetryButton");
    game.click(retry);
    game.frames(30);
    if (!game.sceneIs("scenes/level2.json") or !game.shown("title") or game.loads != 1 or game.session.quit_requested) {
        game.report("after the Retry click into level 2");
        return error.ClickPressedTheNewScene;
    }
}

test "the accept that loaded a scene does not press the new scene's focused button" {
    const game = try Game.open(.{ .retry_target = "scenes/level2.json" });
    defer game.close();
    game.key("Return");
    try game.session.ops().showScreen(.{ .name = "game_over" });
    game.frames(2);
    // Enter held for a tap: the first frame presses Retry, the next four are
    // on level 2's title, whose first button has the focus.
    game.key("Return");
    game.frames(30);
    if (!game.sceneIs("scenes/level2.json") or !game.shown("title") or game.loads != 1) {
        game.report("after Enter into level 2");
        return error.AcceptPressedTheNewScene;
    }
    // …and a fresh Enter on the title is a press again.
    game.key("Return");
    try expect(!game.shown("title"));
}

test "an action held across a load is down but not pressed on the new scene's first frame" {
    const game = try Game.open(.{ .retry_target = "scenes/level2.json" });
    defer game.close();
    game.key("Return");
    try game.session.ops().showScreen(.{ .name = "game_over" });
    game.frames(2);
    // Space is `ui_accept` AND `jump`: held from the Retry press through the
    // load, it must not also be a fresh `jump` / `ui_accept` edge after it.
    game.held.clear();
    game.held.add("Space");
    game.frame();
    try expect(game.sceneIs("scenes/level2.json"));
    const snapshot = game.session.scriptInput().?;
    game.frame();
    try expect(!snapshot.actionPressed("ui_accept"));
    try expect(!snapshot.actionPressed("jump"));
    try expect(!snapshot.pressed("Space"));
    try expect(snapshot.isDown("Space"));
    try expect(game.shown("title"));
}
