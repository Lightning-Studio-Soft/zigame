//! **A script starts behind its title screen** (docs/UI.md -> "Pausing and
//! capturing", docs/SCRIPTING.md).
//!
//! A screen that `pauses_world` freezes the scripts — but until 2026-10-13 it
//! froze them before they had even started: with the title up from the first
//! frame, no script was loaded and no `on_start` ran until Play hid the title.
//! A game that sets itself up in `on_start` then did it on the frame Play was
//! pressed, and Fox Islands — the run-2 dogfood game, whose `on_start` puts
//! its title up — showed the title again on that same frame, so the first
//! press of Play never started the game (docs/GAME_QUALITY.md). `on_start`
//! is "once, the first frame the script is loaded": a pausing screen now
//! stops `on_update`, timers and events, never the loading.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The platformer (its title is a `show_on_start` screen that pauses the
/// world) with one more scripted entity, started the way `zigame run` starts
/// a game.
const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn open(script: []const u8) !Game {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "platformer", "Title", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.ui_width = 1280;
        session.ui_height = 720;
        try session.project.writeFile("scripts/setup.lua", script);
        _ = try session.ops().spawn(.{ .name = "Setup", .components_json = "{\"Script\":{\"path\":\"scripts/setup.lua\"}}" });
        try session.startGame();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn close(self: *Game) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn frames(self: *Game, count: usize) void {
        for (0..count) |_| self.session.tick(Session.fixed_dt);
    }

    /// How many times a script called `zigame.emit(name)`: the row written
    /// at the call (the reactions write a second one, with the source
    /// entity, when the engine bus delivers it — a frame the world is not
    /// frozen for).
    fn emitted(self: *Game, name: []const u8) !usize {
        const rows = try self.session.ops().events(allocator, .{ .kind = "script_event", .max = 500 });
        defer Session.freeEventRecords(allocator, rows);
        var detail_buffer: [64]u8 = undefined;
        const detail = try std.fmt.bufPrint(&detail_buffer, "{{\"event\":\"{s}\"}}", .{name});
        var count: usize = 0;
        for (rows) |row| {
            if (std.mem.eql(u8, row.detail_json, detail)) count += 1;
        }
        return count;
    }
};

test "behind a pausing title a script has started, and has not updated" {
    var game = try Game.open(
        \\function on_start(self)
        \\  zigame.emit("started")
        \\end
        \\function on_update(self, dt)
        \\  zigame.emit("updated")
        \\end
    );
    defer game.close();
    try expect(game.session.screens.isShown("title"));
    try expect(game.session.screens.pausesWorld());

    game.frames(10);
    try expectEqual(@as(usize, 1), try game.emitted("started"));
    try expectEqual(@as(usize, 0), try game.emitted("updated"));
    try expect(game.session.screens.isShown("title"));

    // Play: the title goes, the script updates, and it never starts twice.
    try game.session.ops().hideScreen(.{ .name = "title" });
    game.frames(5);
    try expectEqual(@as(usize, 1), try game.emitted("started"));
    try expect(try game.emitted("updated") >= 4);
}

test "a game whose on_start shows its title starts on the first press of Play" {
    // Fox Islands' shape: `on_start` resets the game, and the reset shows the
    // title. Run before the title went, that is a title already up.
    var game = try Game.open(
        \\function on_start(self)
        \\  zigame.ui.show("title")
        \\end
        \\function on_update(self, dt)
        \\  zigame.emit("playing")
        \\end
    );
    defer game.close();
    game.frames(10);
    try expect(game.session.screens.isShown("title"));

    try game.session.ops().hideScreen(.{ .name = "title" });
    game.frames(5);
    try expect(!game.session.screens.isShown("title"));
    try expect(try game.emitted("playing") >= 4);
}

test "a pausing screen still freezes a script's timers" {
    var game = try Game.open(
        \\function on_start(self)
        \\  zigame.after(0.05, function() zigame.emit("fired") end)
        \\end
    );
    defer game.close();
    game.frames(30);
    try expectEqual(@as(usize, 0), try game.emitted("fired"));
    try game.session.ops().hideScreen(.{ .name = "title" });
    game.frames(10);
    try expectEqual(@as(usize, 1), try game.emitted("fired"));
}
