//! **The finished-game scenario** (the gameflow stream's gate, 2026-10-14):
//! a fresh `platformer_game` project played the way `zigame run` plays it —
//! a person's taps held for five frames, one stepped frame at a time — from the
//! title, through a won level, back to the menu, into the next level, through
//! the level select and the options, then quit and launched again:
//!
//!   menu → level 1 → win → level 2 unlocked → quit to menu → Play continues
//!   at level 2 → pause → quit to menu → the level select shows 1 done, 2
//!   open, 3 locked → options: the music two steps down → a new Session (a
//!   relaunch): the progress and the volume are still the player's, and the
//!   mixer starts at it.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A person's tap, in stepped frames.
const tap_frames: u32 = 5;

const Player = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn create() !Player {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "finished" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "platformer_game", "Finished", .{ .git = false });
        project.deinit();
        var self = Player{ .tmp = tmp, .root = root, .session = undefined };
        self.session = try self.launch();
        return self;
    }

    /// What double-clicking the game does: open, the start scene, the game.
    fn launch(self: *Player) !*Session {
        const session = try Session.open(allocator, std.testing.io, self.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.ui_width = 1280;
        session.ui_height = 720;
        try session.startGame();
        try session.ops().step(1);
        return session;
    }

    fn quitAndLaunch(self: *Player) !void {
        self.session.deinit();
        self.session = try self.launch();
    }

    fn deinit(self: *Player) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// A tap of an action, held as a person holds one, and two frames after.
    fn tap(self: *Player, action: []const u8) !void {
        try self.session.ops().injectInput(.{ .kind = .action, .name = action, .phase = .press, .frames = tap_frames });
        try self.session.ops().step(tap_frames + 2);
    }

    /// Hold an action for `seconds` of play, then let it go.
    fn hold(self: *Player, action: []const u8, seconds: f32) !void {
        const frames: u32 = @intFromFloat(@round(seconds * 60));
        try self.session.ops().injectInput(.{ .kind = .action, .name = action, .phase = .press, .frames = frames });
        try self.session.ops().step(frames + 10);
    }

    fn shown(self: *Player, screen: []const u8) bool {
        return self.session.screens.isShown(screen);
    }

    fn focus(self: *Player, screen: []const u8) []const u8 {
        const instance = self.session.screens.find(screen) orelse return "";
        return instance.world.getName(instance.focus) orelse "";
    }

    fn level(self: *Player) ?u8 {
        return self.session.gameflow.current;
    }

    fn progress(self: *Player) *const @import("../save/progress.zig").Progress {
        return gameflow_ops.progressOf(self.session);
    }
};

test "the finished game: menu, a level won, the next unlocked, back to the menu, continue, the level select, the options, a relaunch" {
    var player = try Player.create();
    defer player.deinit();

    // The title, with the first level frozen behind it.
    try expect(player.shown("title"));
    try expectEqualStrings("PlayButton", player.focus("title"));
    try expect(player.level() == null);

    // Play → level 1, the HUD up, three lives.
    try player.tap("ui_accept");
    try expectEqual(@as(?u8, 0), player.level());
    try expect(player.shown("hud") and !player.shown("title"));

    // Run to the flag: the level is won, the coins and the time kept, level 2 open.
    try player.hold("right", 2.6);
    try expect(player.session.gameflow.finished);
    try expect(player.shown("level_complete"));
    try expect(player.progress().completed("scenes/level1.json"));
    try expectEqual(@as(?f64, 3), player.progress().level("scenes/level1.json").?.best_score);
    const list = components.levels_mod.find(&player.session.world).?;
    try expect(gameflow_ops.isUnlocked(list, player.progress(), 1));
    try expect(!gameflow_ops.isUnlocked(list, player.progress(), 2));

    // Menu (the third button) → the title, no level.
    try player.tap("ui_down");
    try player.tap("ui_down");
    try expectEqualStrings("MenuButton", player.focus("level_complete"));
    try player.tap("ui_accept");
    try expect(player.shown("title") and !player.shown("level_complete"));
    try expect(player.level() == null);

    // Play continues where the player left off: level 2.
    try player.tap("ui_accept");
    try expectEqual(@as(?u8, 1), player.level());

    // Pause → Quit to menu (the fourth button).
    try player.tap("pause");
    try expect(player.shown("pause"));
    for (0..3) |_| try player.tap("ui_down");
    try expectEqualStrings("MenuButton", player.focus("pause"));
    try player.tap("ui_accept");
    try expect(player.shown("title") and !player.shown("pause") and !player.shown("hud"));
    try expect(player.level() == null);

    // The level select: 1 done, 2 open, 3 locked.
    try player.tap("ui_down");
    try player.tap("ui_accept");
    try expect(player.shown("levels"));
    const levels = player.session.screens.find("levels").?;
    var rows: usize = 0;
    var open: usize = 0;
    for (levels.world.entitiesWith(components.LevelSelect)) |entity| {
        const select = levels.world.getComponent(entity, components.LevelSelect).?;
        for (select.shownRows()) |row| {
            rows += 1;
            if (!row.locked) open += 1;
        }
    }
    try expectEqual(@as(usize, 3), rows);
    try expectEqual(@as(usize, 2), open);
    try player.tap("ui_back");
    try expect(!player.shown("levels") and player.shown("title"));

    // Options: the music two steps down.
    try player.tap("ui_down");
    try player.tap("ui_accept");
    try expect(player.shown("options"));
    try player.tap("ui_down");
    try expectEqualStrings("Music.value", player.focus("options"));
    try player.tap("ui_left");
    try player.tap("ui_left");
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), gameflow_ops.volumeShare(player.session, "music"), 1e-5);

    // Quit, launch again: the progress and the options are the player's.
    try player.quitAndLaunch();
    try expect(player.progress().completed("scenes/level1.json"));
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), gameflow_ops.volumeShare(player.session, "music"), 1e-5);
    const buses = try player.session.ops().getBuses(allocator);
    defer Session.freeBuses(allocator, buses);
    for (buses) |bus| {
        if (std.mem.eql(u8, bus.name, "music")) try std.testing.expectApproxEqAbs(@as(f32, 0.8), bus.volume, 1e-5);
    }
    try player.tap("ui_accept");
    try expectEqual(@as(?u8, 1), player.level());
}

test "the platformer_game template checks clean and passes its own play tests" {
    var player = try Player.create();
    defer player.deinit();
    try player.session.ops().setPlayState(.stopped);
    const run = try player.session.ops().runTests(allocator, .{});
    defer Session.freeTestRunResult(allocator, run);
    for (run.cases) |case| {
        if (case.outcome == .failed) std.debug.print("platformer_game: FAIL {s}: {s}\n", .{ case.name, case.message });
    }
    try expectEqual(@as(u32, 0), run.failed);
    try expect(run.passed >= 8);

    const checked = try player.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, checked);
    for (checked.diagnostics) |diagnostic| {
        std.debug.print("platformer_game: check: {s}: {s}\n", .{ diagnostic.path orelse "-", diagnostic.message });
    }
    try expect(checked.ok);
    try expectEqual(@as(usize, 0), checked.diagnostics.len);
}
