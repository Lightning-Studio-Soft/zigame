//! `behaviour_ops.zig`, and what each change of `project/behaviour.zig` does
//! with a real game: 1.0.0's own answer is in the museum
//! (`tests/museum/files/1.0.0/`), and a project on the old way has to get it.
const std = @import("std");
const museum_paths = @import("museum_paths");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const behaviour_ops = @import("behaviour_ops.zig");
const behaviour = @import("../project/behaviour.zig");
const manifest_mod = @import("../project/manifest.zig");
const tree = @import("../package/tree.zig");

const allocator = std.testing.allocator;
const Session = ops_mod.Session;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn expectSays(text: []const u8, wanted: []const u8) !void {
    if (std.mem.indexOf(u8, text, wanted) != null) return;
    std.debug.print("\"{s}\" is not in:\n{s}\n", .{ wanted, text });
    return error.NotSaid;
}

/// A project in a folder of its own.
const Bench = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    session: *Session,

    /// A copy of a museum project (`from`, under `tests/museum/`), or a new
    /// one with a history when it is null.
    fn start(from: ?[]const u8) !Bench {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try std.fs.path.join(arena.allocator(), &.{ buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)], "game" });
        if (from) |relative| {
            const museum = std.fs.path.dirname(museum_paths.games_file).?;
            _ = try tree.copyDir(allocator, std.testing.io, try std.fs.path.join(arena.allocator(), &.{ museum, relative }), root);
        } else {
            var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Game", .{ .git = true });
            project.deinit();
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.ops().loadScene("scenes/main.json");
        return .{ .arena = arena, .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Bench) void {
        self.session.deinit();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    /// What a host does between a file's change and the next frame.
    fn sync(self: *Bench) void {
        const watcher = self.session.watcher.?;
        watcher.scanOnce();
        watcher.scanOnce();
        _ = self.session.pump();
    }

    fn act(self: *Bench, request: api.BehaviourRequest) !behaviour_ops.Answer {
        return behaviour_ops.act(self.session, self.arena.allocator(), request);
    }

    fn file(self: *Bench, path: []const u8) ![]const u8 {
        return self.session.project.readFile(self.arena.allocator(), path, 1 << 20);
    }

    /// The version the project says it is on, and its block.
    fn write(self: *Bench, key: []const u8, json: ?[]const u8) !void {
        try self.session.project.setManifestKey(allocator, key, json);
    }

    /// Play the game for ten frames, from the start, and stop.
    fn play(self: *Bench) !void {
        try self.session.ops().setPlayState(.playing);
        for (0..10) |_| _ = self.session.advance(1.0 / 60.0);
        try self.session.ops().setPlayState(.stopped);
    }
};

test "behaviour strict_save_keys: a game of 1.0.0 loads its player's save as 1.0.0 did, and the new way once that is on" {
    // The save is from before the hero and the lever had a key. The game reads
    // it on its second frame and saves again on its fourth, which is how
    // 1.0.0's own answer (`saves/after.json`) was made.
    var bench: Bench = try .start("files/1.0.0/keys");
    defer bench.deinit();
    const theirs = try bench.file("saves/after.json");
    try expectSays(theirs, "\"player\"");

    try expect(!behaviour.of(bench.session.project.manifest()).strict_save_keys);
    try bench.play();
    try expectSaved(theirs, try bench.file("saves/after.json"));

    // Moved to this version it goes on so, whatever its `engine` says.
    try bench.write("engine", "\"" ++ manifest_mod.engine_version ++ "\"");
    try bench.write(behaviour.key, "{\"as\":\"1.0.0\"}");
    try bench.play();
    try expectSaved(theirs, try bench.file("saves/after.json"));

    // Turned on, the save's hero is another one than the scene's, which had a
    // tag: the new hero has what the save says and nothing else.
    const answer = try bench.act(.{ .turn = "strict_save_keys" });
    try expect(answer.changes[0].on);
    try bench.play();
    const ours = try bench.file("saves/after.json");
    try expect(std.mem.indexOf(u8, ours, "\"player\"") == null);
    try expectSays(ours, "\"current\": 40");
}

test "behaviour keep_new_variables: a game of 1.0.0 loses a variable its player's save is older than, as it did, and keeps it once that is on" {
    // The game has counted stamina since; the save has only the coins. It is
    // read and written again on the same frames as the one above.
    var bench: Bench = try .start("files/1.0.0/gained");
    defer bench.deinit();
    const theirs = try bench.file("saves/after.json");
    try expect(std.mem.indexOf(u8, theirs, "stamina") == null);
    try bench.play();
    try expectSaved(theirs, try bench.file("saves/after.json"));

    const answer = try bench.act(.{ .turn = "keep_new_variables" });
    try expect(answer.changes[1].on and !answer.changes[0].on);
    try bench.play();
    const ours = try bench.file("saves/after.json");
    const kept = std.mem.indexOf(u8, ours, "\"name\": \"stamina\"") orelse return error.VariableLost;
    try expectSays(ours[kept..], "\"number\": 50");
    try expectSays(ours[0..kept], "\"number\": 7");
}

/// The same save, but for the version that wrote it.
fn expectSaved(theirs: []const u8, ours: []const u8) !void {
    const line = "  \"engine\": \"" ++ manifest_mod.engine_version ++ "\",\n";
    const at = std.mem.indexOf(u8, ours, line) orelse return error.NoEngine;
    const as_theirs = try std.mem.concat(allocator, u8, &.{ ours[0..at], "  \"engine\": \"1.0.0\",\n", ours[at + line.len ..] });
    defer allocator.free(as_theirs);
    try expectEqualStrings(theirs, as_theirs);
}

test "behaviour: a new project has every change, one turned off is one checkpoint, and undo turns it on again" {
    var bench: Bench = try .start(null);
    defer bench.deinit();
    const before = try bench.file("project.json");
    const listed = try bench.act(.{});
    try expectEqual(behaviour.table.len, listed.changes.len);
    for (listed.changes) |change| try expect(change.on);
    try expectEqualStrings("it does everything the way the newest zigame does", listed.note);

    const off = try bench.act(.{ .turn = "strict_save_keys", .on = false });
    try expect(!off.changes[0].on);
    try expectSays(off.note, "strict_save_keys is off; 1 of ");
    try expect(off.checkpoint.?.commit.len != 0);
    try expectEqual(1, off.checkpoint.?.files_changed);
    try expectSays(try bench.file("project.json"), "\"behaviour\": {\n    \"strict_save_keys\": false\n  }");
    try expect(!behaviour.of(bench.session.project.manifest()).strict_save_keys);

    // Nothing to do makes no checkpoint.
    const again = try bench.act(.{ .turn = "strict_save_keys", .on = false });
    try expectSays(again.note, "strict_save_keys is off already");
    try expect(again.checkpoint == null);

    const undone = try bench.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);
    try expectEqualStrings(before, try bench.file("project.json"));

    // And all at once, which leaves nothing in the file.
    _ = try bench.act(.{ .turn = behaviour_ops.every, .on = false });
    _ = try bench.act(.{ .turn = behaviour_ops.every });
    try expectEqualStrings(before, try bench.file("project.json"));
}

/// What the project and the world that is drawn say of `row`, which have to be one.
fn drawnWith(session: *const Session, comptime row: []const u8) !bool {
    const does = @field(behaviour.of(session.project.manifest()), row);
    try expectEqual(does, @field(session.world, row));
    return does;
}

test "behaviour: how shadows and glass look changes in the preview at once, by a switch, by undo and by hand" {
    var bench: Bench = try .start(null);
    defer bench.deinit();
    inline for (.{ "shadows_meet_casters", "glass_lets_light_in" }) |row| {
        const other = if (comptime std.mem.eql(u8, row, "glass_lets_light_in")) "shadows_meet_casters" else "glass_lets_light_in";
        try expect(try drawnWith(bench.session, row));
        _ = try bench.act(.{ .turn = row, .on = false });
        try expect(!try drawnWith(bench.session, row));
        try expect(try drawnWith(bench.session, other));
        // A run has it too, and what stands there after it.
        try bench.session.ops().setPlayState(.playing);
        _ = bench.session.advance(1.0 / 60.0);
        try expect(!try drawnWith(bench.session, row));
        try bench.session.ops().setPlayState(.stopped);
        try expect(!try drawnWith(bench.session, row));
        const undone = try bench.session.undoLastCheckpoint(allocator);
        defer Session.freeUndoResult(allocator, undone);
        bench.sync();
        try expect(try drawnWith(bench.session, row));
    }

    // Written into the file by hand.
    const written = try bench.file("project.json");
    const last = std.mem.lastIndexOfScalar(u8, written, '}').?;
    const more = ",\n  \"behaviour\": { \"shadows_meet_casters\": false, \"glass_lets_light_in\": false }\n}\n";
    const text = try std.mem.concat(bench.arena.allocator(), u8, &.{ std.mem.trimEnd(u8, written[0..last], "\n "), more });
    try bench.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "game/project.json", .data = text });
    bench.sync();
    try expect(!try drawnWith(bench.session, "shadows_meet_casters"));
    try expect(!try drawnWith(bench.session, "glass_lets_light_in"));

    // And a project whose file says so is opened with it.
    const session = try Session.open(allocator, std.testing.io, bench.root);
    defer session.deinit();
    try session.ops().loadScene("scenes/main.json");
    try expect(!try drawnWith(session, "shadows_meet_casters"));
    try expect(!try drawnWith(session, "glass_lets_light_in"));
}

test "behaviour: a name nobody knows and a game that plays are refused, and an older project is told when it counts" {
    var bench: Bench = try .start("files/1.0.0/keys");
    defer bench.deinit();
    const before = try bench.file("project.json");
    try std.testing.expectError(error.InvalidField, bench.act(.{ .turn = "strict_keys" }));
    try bench.session.ops().setPlayState(.playing);
    try std.testing.expectError(error.PlayInProgress, bench.act(.{ .turn = "strict_save_keys" }));
    try bench.session.ops().setPlayState(.stopped);
    try expectEqualStrings(before, try bench.file("project.json"));

    const listed = try bench.act(.{});
    try expectEqualStrings("1.0.0", listed.as);
    try expectSays(listed.note, "the project is on zigame 1.0.0, which came before some of these");

    // The JSON is what the tool answers.
    const json = try bench.session.ops().behaviour(allocator, .{});
    defer allocator.free(json);
    try expectSays(json, "\"name\": \"strict_save_keys\",\n      \"on\": false,\n      \"since\": \"1.1.0\"");
}
