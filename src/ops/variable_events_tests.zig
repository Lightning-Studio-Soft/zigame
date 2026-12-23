//! **Whoever writes a game variable, the game hears it** (docs/PROJECT_FORMAT.md → "Variables":
//! "every write emits a `variable` event and a `variable_changed` row"). A script (`zigame.vars.set`,
//! `add`) and an op (`set_variable`, the drawer) write outside the behaviour phase, when this frame's
//! events were already handled: the event used to go into that spent queue, and the next frame threw
//! it away, so no reaction row, no `zigame.on` and no trace row ever saw a script's score.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const behaviour = @import("../project/behaviour.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The variables, with a row that counts the changes of the score. (Any behaviour carries rows: this
/// timer never fires in a test.)
const game_json =
    \\{"Variables":{"vars":[{"name":"score","number":0},{"name":"won","number":0},{"name":"heard","number":0},
    \\                      {"name":"clock","number":0},{"name":"boss_down","number":0}]},
    \\ "Timer":{"duration":3600,"reactions":[{"on":"variable","event":"score","do":"add_to_variable","target":"won","value":"1"}]}}
;

/// The script, with a row for what it says itself.
const writer_json =
    \\{"Script":{"path":"scripts/writer.lua"},
    \\ "Timer":{"duration":3600,"reactions":[{"on":"custom","event":"boss","do":"add_to_variable","target":"boss_down","value":"1"}]}}
;

const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    /// An empty project with the variables above and one script, playing.
    fn play(source: []const u8) !Game {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Heard", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        _ = try session.ops().spawn(.{ .name = "Game", .components_json = game_json });
        try session.project.writeFile("scripts/writer.lua", source);
        _ = try session.ops().spawn(.{ .name = "Writer", .components_json = writer_json });
        try session.ops().setPlayState(.playing);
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

    fn variable(self: *Game, name: []const u8) f64 {
        return components.variables_mod.getNumber(&self.session.world, name) orelse -1;
    }

    /// The trace's `variable_changed` rows that name `name`, from `since` on. Caller frees with
    /// `Session.freeEventRecords`.
    fn rows(self: *Game, name: []const u8, since: ?u64) !Rows {
        const list = try self.session.ops().events(allocator, .{ .kind = "variable_changed", .since_frame = since, .max = 1000 });
        var found: Rows = .{ .list = list };
        var quoted: [64]u8 = undefined;
        const needle = try std.fmt.bufPrint(&quoted, "\"name\":\"{s}\"", .{name});
        for (list) |record| if (std.mem.indexOf(u8, record.detail_json, needle) != null) {
            found.count += 1;
            found.last = record.detail_json;
        };
        return found;
    }

    const Rows = struct {
        list: []api.EventRecord,
        count: usize = 0,
        last: []const u8 = "",

        fn deinit(self: Rows) void {
            Session.freeEventRecords(allocator, self.list);
        }
    };
};

test "a variable a script writes is heard by the game's rows, by zigame.on and by the trace, once" {
    var game = try Game.play(
        \\function on_start(self)
        \\  self.state.frame = 0
        \\  zigame.on("variable", function(event)
        \\    if event.event == "score" then zigame.vars.add("heard", event.value) end
        \\  end)
        \\end
        \\function on_update(self, dt)
        \\  self.state.frame = self.state.frame + 1
        \\  if self.state.frame == 3 then zigame.vars.add("score", 5) end
        \\end
    );
    defer game.close();
    game.frames(10);
    try expectEqual(@as(f64, 5), game.variable("score"));
    try expectEqual(@as(f64, 1), game.variable("won"));
    try expectEqual(@as(f64, 5), game.variable("heard"));
    const rows = try game.rows("score", null);
    defer rows.deinit();
    try expectEqual(@as(usize, 1), rows.count);
    try expectEqualStrings("{\"name\":\"score\",\"value\":5}", rows.last);
}

test "behaviour hear_script_variables: a game of 1.0.0 hears what its reactions write and no script, as it did, and both once that is on" {
    for ([_]?[]const u8{ null, "{\"hear_script_variables\":true}" }, [_]f64{ 0, 1 }) |block, heard| {
        var game = try Game.play(
            \\function on_start(self)
            \\  self.state.frame = 0
            \\  zigame.on("variable", function(event)
            \\    if event.event == "boss_down" then zigame.vars.add("heard", 1) end
            \\  end)
            \\end
            \\function on_update(self, dt)
            \\  self.state.frame = self.state.frame + 1
            \\  if self.state.frame == 3 then
            \\    zigame.vars.add("score", 5)
            \\    zigame.emit("boss")
            \\  end
            \\end
        );
        defer game.close();
        try game.session.ops().setPlayState(.stopped);
        try game.session.project.setManifestKey(allocator, "engine", "\"1.0.0\"");
        if (block) |said| try game.session.project.setManifestKey(allocator, behaviour.key, said);
        try game.session.ops().setPlayState(.playing);
        game.frames(10);
        try expectEqual(@as(f64, 5), game.variable("score"));
        // The script's write, by a reaction; the reaction's, by the script.
        try expectEqual(heard, game.variable("won"));
        try expectEqual(@as(f64, 1), game.variable("boss_down"));
        try expectEqual(heard, game.variable("heard"));
    }
}

test "a variable the drawer or the agent sets while the game plays is heard the same way" {
    var game = try Game.play("function on_update(self, dt) end");
    defer game.close();
    game.frames(3);
    try game.session.ops().setVariable(.{ .name = "score", .number = 7 });
    game.frames(3);
    try expectEqual(@as(f64, 1), game.variable("won"));
    const rows = try game.rows("score", null);
    defer rows.deinit();
    try expectEqual(@as(usize, 1), rows.count);
}

test "a variable edited while the game is stopped is where the next run starts, not something that happens in it" {
    var game = try Game.play("function on_update(self, dt) end");
    defer game.close();
    game.frames(3);
    const ops = game.session.ops();
    try ops.setPlayState(.stopped);
    try ops.setVariable(.{ .name = "score", .number = 7 });
    try ops.setPlayState(.playing);
    game.frames(3);
    try expectEqual(@as(f64, 7), game.variable("score"));
    try expectEqual(@as(f64, 0), game.variable("won"));
    const rows = try game.rows("score", null);
    defer rows.deinit();
    try expectEqual(@as(usize, 0), rows.count);
}

test "a write of what the variable holds already changes nothing, so it says nothing" {
    var game = try Game.play(
        \\function on_update(self, dt)
        \\  zigame.vars.set("score", 0)
        \\end
    );
    defer game.close();
    game.frames(20);
    try game.session.ops().setVariable(.{ .name = "score", .number = 0 });
    game.frames(3);
    try expectEqual(@as(f64, 0), game.variable("won"));
    const rows = try game.rows("score", null);
    defer rows.deinit();
    try expectEqual(@as(usize, 0), rows.count);
}

test "a clock a script writes every frame has eight rows and the last one grows, so what else happened stays in the trace" {
    var game = try Game.play(
        \\function on_start(self)
        \\  self.state.frame = 0
        \\  zigame.on("variable", function(change) self.state.heard = change.value end)
        \\end
        \\function on_update(self, dt)
        \\  self.state.frame = self.state.frame + 1
        \\  if self.state.frame == 2 then zigame.emit("boss") end
        \\  zigame.vars.set("clock", self.state.frame)
        \\end
    );
    defer game.close();
    // More frames than the trace has rows.
    game.frames(Session.event_capacity + 100);
    const rows = try game.rows("clock", null);
    defer rows.deinit();
    try expectEqual(@as(usize, 8), rows.count);
    // Its newest value, how many changes the row stands for and the last frame it changed on: the
    // drain hears a script's write one frame later.
    const frames = Session.event_capacity + 100;
    var buffer: [128]u8 = undefined;
    try expectEqualStrings(
        try std.fmt.bufPrint(&buffer, "{{\"name\":\"clock\",\"value\":{d},\"changes\":{d},\"until\":{d}}}", .{ frames - 1, frames - 8, frames - 1 }),
        rows.last,
    );
    // Asked for the last frames only, the row is there: it is still changing.
    const late = try game.rows("clock", frames - 10);
    defer late.deinit();
    try expectEqual(@as(usize, 1), late.count);
    // The boss fell on frame 2, and the trace still says so.
    const events = try game.session.ops().events(allocator, .{ .kind = "script_event", .max = 1000 });
    defer Session.freeEventRecords(allocator, events);
    try expect(events.len > 0);
    try expect(std.mem.indexOf(u8, events[0].detail_json, "boss") != null);
    // Nor does a script that listens fill it: the change has its row already.
    for (events) |record| try expect(std.mem.indexOf(u8, record.detail_json, "\"variable\"") == null);
}

test "a variable that rests and changes again gets a row of its own each time" {
    var game = try Game.play(
        \\function on_start(self) self.state.frame = 0 end
        \\function on_update(self, dt)
        \\  self.state.frame = self.state.frame + 1
        \\  if self.state.frame % 5 == 0 then zigame.vars.add("score", 1) end
        \\end
    );
    defer game.close();
    game.frames(22);
    try expectEqual(@as(f64, 4), game.variable("won"));
    const rows = try game.rows("score", null);
    defer rows.deinit();
    try expectEqual(@as(usize, 4), rows.count);
}

test "a script that writes a variable a thousand times in one frame is heard once, and leaves room for the rest" {
    var game = try Game.play(
        \\function on_start(self) self.state.frame = 0 end
        \\function on_update(self, dt)
        \\  self.state.frame = self.state.frame + 1
        \\  if self.state.frame ~= 2 then return end
        \\  for index = 1, 1000 do zigame.vars.add("score", 1) end
        \\  zigame.emit("boss")
        \\end
    );
    defer game.close();
    game.frames(6);
    try expectEqual(@as(f64, 1000), game.variable("score"));
    try expectEqual(@as(f64, 1), game.variable("won"));
    try expectEqual(@as(f64, 1), game.variable("boss_down"));
    try expectEqual(@as(u32, 0), game.session.bus.dropped);
}
