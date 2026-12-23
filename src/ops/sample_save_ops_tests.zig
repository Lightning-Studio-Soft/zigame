//! `sample_save_ops.zig` with real games: a game keeps what a player saved,
//! changes, and is told what that player would lose.
const std = @import("std");
const museum_paths = @import("museum_paths");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const sample = @import("../save/sample.zig");
const sample_save_ops = @import("sample_save_ops.zig");
const manifest_mod = @import("../project/manifest.zig");
const behaviour = @import("../project/behaviour.zig");
const tree = @import("../package/tree.zig");
const Game = @import("save_on_load_tests.zig").Game;

const allocator = std.testing.allocator;
const io = std.testing.io;
const Dir = std.Io.Dir;
const Session = ops_mod.Session;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// Counts coins, and saves by itself whenever the game starts.
const first_version =
    \\function on_start(self) zigame.save.write("auto") end
    \\function on_update(self, dt) self.state.coins = 7 end
;

fn act(game: *Game, request: api.SampleSavesRequest) !sample_save_ops.Answer {
    return sample_save_ops.act(game.session, game.arena.allocator(), request);
}

fn read(game: *Game, path: []const u8) ![]const u8 {
    return game.session.project.readFile(game.arena.allocator(), path, 1 << 20);
}

fn there(game: *Game, path: []const u8) bool {
    const full = std.fs.path.join(game.arena.allocator(), &.{ game.root, path }) catch return false;
    Dir.cwd().access(io, full, .{}) catch return false;
    return true;
}

/// The check's words, for a person: what a failed expectation prints too.
fn wordsOf(game: *Game, answer: sample_save_ops.Answer) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(game.arena.allocator());
    for (answer.samples) |one| try sample.writeWords(&out.writer, one, 100);
    return out.written();
}

fn expectWords(game: *Game, answer: sample_save_ops.Answer, wanted: []const []const u8) !void {
    const words = try wordsOf(game, answer);
    for (wanted) |each| {
        if (std.mem.indexOf(u8, words, each) != null) continue;
        std.debug.print("\"{s}\" is not in:\n{s}\n", .{ each, words });
        return error.NotSaid;
    }
}

test "sample saves: a saved game is kept as a sample, loads whole, and a check touches no save of the project's" {
    var game = try Game.start(first_version, "scenes/main.json");
    defer game.deinit();
    try game.session.project.setManifestKey(allocator, "version", "\"1\"");
    try game.session.ops().saveGame(.{ .slot = "before" });
    try game.session.ops().setPlayState(.stopped);
    try game.session.ops().loadScene("scenes/main.json");

    // A project with none says how to make one.
    const none = try act(&game, .{});
    try expectEqual(0, none.samples.len);
    try expect(std.mem.indexOf(u8, none.note, "keep_save") != null);

    const kept = try act(&game, .{ .action = .keep, .slot = "before", .name = "v1" });
    try expectEqualStrings("tests/saves/v1.json", kept.kept.?);
    try expectEqualStrings(try read(&game, "saves/before.json"), try read(&game, "tests/saves/v1.json"));

    // The game saves by itself as it starts. A check starts it.
    try Dir.cwd().deleteFile(io, try std.fs.path.join(game.arena.allocator(), &.{ game.root, "saves", "auto.json" }));
    const before = game.session.world.write_revision;
    const answer = try act(&game, .{});
    try expectEqual(1, answer.samples.len);
    try expectEqual(0, answer.not_whole);
    const one = answer.samples[0];
    errdefer std.debug.print("{s}\n", .{wordsOf(&game, answer) catch "?"});
    try expect(one.whole());
    try expectEqualStrings("tests/saves/v1.json", one.file);
    try expectEqual(sample.Kind.save, one.kind);
    try expectEqualStrings(manifest_mod.engine_version, one.engine);
    try expectEqualStrings("1", one.version);
    try expectEqualStrings("scenes/main.json", one.scene);
    try expectEqual(2, one.holds);

    try expect(!there(&game, "saves/auto.json"));
    try expect(!there(&game, "saves/progress.json"));
    try expectEqual(before, game.session.world.write_revision);
    var folder = try Dir.cwd().openDir(io, try std.fs.path.join(game.arena.allocator(), &.{ game.root, ".zigame" }), .{ .iterate = true });
    defer folder.close(io);
    var entries = folder.iterate();
    while (try entries.next(io)) |entry| try expect(!std.mem.startsWith(u8, entry.name, "save-check"));
}

test "sample saves: a game that has changed since hears each thing its player would lose, and why" {
    var game = try Game.start(first_version, "scenes/main.json");
    defer game.deinit();
    try game.session.ops().saveGame(.{ .slot = "before" });
    try game.session.ops().setPlayState(.stopped);
    _ = try act(&game, .{ .action = .keep, .slot = "before" });
    // A mod's component, which this copy of the game does not have, on the
    // chest; and a save from a level that has been taken out since.
    const text = try read(&game, "saves/before.json");
    const chest = std.mem.indexOf(u8, text, "\"name\": \"Chest\"").?;
    const opening = std.mem.indexOfPos(u8, text, chest, "\"components\": {").? + "\"components\": {".len;
    try game.write("tests/saves/mod.json", try std.mem.concat(game.arena.allocator(), u8, &.{ text[0..opening], " \"Weather\": { \"rain\": 1 },", text[opening..] }));
    try game.write("tests/saves/old-level.json", try std.mem.replaceOwned(u8, game.arena.allocator(), text, "scenes/main.json", "scenes/cave.json"));

    // The next version counts stamina, and its script expects a bag. It goes on
    // as 1.0.0 did, which took a new variable away.
    try game.session.project.setManifestKey(allocator, behaviour.key, "{\"keep_new_variables\":false}");
    try game.write("scenes/main.json", try std.mem.replaceOwned(u8, game.arena.allocator(), try read(&game, "scenes/main.json"), "{ \"name\": \"coins\", \"number\": 0 },", "{ \"name\": \"coins\", \"number\": 0 }, { \"name\": \"stamina\", \"number\": 5 },"));
    try game.write("scripts/hero.lua",
        \\function on_start(self) self.state.bag = { size = 3 } end
        \\function on_update(self, dt) self.state.room = self.state.bag.size - 1 end
    );
    const answer = try act(&game, .{});
    try expectEqual(3, answer.samples.len);
    try expectEqual(3, answer.not_whole);
    try expect(std.mem.indexOf(u8, answer.note, "3 of 3 samples do not load whole") != null);
    try expectWords(&game, answer, &.{
        "tests/saves/before.json: a saved game of scenes/main.json, 2 entities",
        "lost: the variable stamina: the save is from before the game had it",
        "a script fails: scripts/hero.lua:2: ",
        "lost: Chest: Weather: the game has no such component",
        "lost: the scene scenes/cave.json: the game has no such scene",
    });

    // One of them, asked for by name.
    const only = try act(&game, .{ .name = "mod" });
    try expectEqual(1, only.samples.len);
    try expectEqualStrings("tests/saves/mod.json", only.samples[0].file);
    try expectError(error.NotFound, act(&game, .{ .name = "nobody" }));

    // The new way keeps the variable, and the script brings its own part
    // forward: this save loads whole.
    try game.session.project.setManifestKey(allocator, behaviour.key, null);
    try game.write("scripts/hero.lua",
        \\function on_start(self)
        \\  self.state.bag = { size = 3 }
        \\  zigame.save.on_load(function(saved)
        \\    self.state.bag = { size = saved.variables.coins + 3 }
        \\    zigame.vars.add("stamina", 1)
        \\  end)
        \\end
        \\function on_update(self, dt) self.state.room = self.state.bag.size - 1 end
    );
    const mended = try act(&game, .{ .name = "before" });
    try expectWords(&game, mended, &.{"2 entities, by zigame " ++ manifest_mod.engine_version ++ ": loads whole"});
}

test "sample saves: a hero whose key the scene has changed since is a loss, whichever way the game finds the entities of a save" {
    for ([_][]const u8{ "{\"strict_save_keys\":false}", "{\"strict_save_keys\":true}" }) |way| {
        var game = try Game.start(first_version, "scenes/main.json");
        defer game.deinit();
        try game.session.ops().saveGame(.{ .slot = "before" });
        try game.session.ops().setPlayState(.stopped);
        _ = try act(&game, .{ .action = .keep, .slot = "before" });
        try game.session.project.setManifestKey(allocator, behaviour.key, way);
        const text = try std.mem.replaceOwned(u8, game.arena.allocator(), try read(&game, "scenes/main.json"), "\"key\": \"hero\"", "\"key\": \"champion\"");
        try game.write("scenes/main.json", try std.mem.replaceOwned(u8, game.arena.allocator(), text, "\"Persist\": {} } }",
            \\"Persist": {} } },
            \\  { "id": 3, "name": "Sword", "parent": 1, "components": { "Transform": {} } }
        ));
        const checked = try act(&game, .{});
        try expect(!checked.samples[0].whole());
        try expectWords(&game, checked, &.{
            "lost: Hero: a load takes the scene's own away and makes a new one, without Sword, which is under it in the scene: its key was \"hero\" and is \"champion\" now\n",
        });
    }
}

test "sample saves: only a saved game this zigame reads is kept, under a name that is free" {
    var game = try Game.start(first_version, "scenes/main.json");
    defer game.deinit();
    try expectError(error.InvalidField, act(&game, .{ .action = .keep }));
    try expectError(error.NotFound, act(&game, .{ .action = .keep, .slot = "nobody" }));
    try expectError(error.InvalidField, act(&game, .{ .action = .keep, .slot = "../project" }));
    try expectError(error.InvalidField, act(&game, .{ .action = .keep, .slot = "auto", .name = "../../scenes/main" }));
    _ = try act(&game, .{ .action = .keep, .slot = "auto" });
    try expectError(error.InvalidField, act(&game, .{ .action = .keep, .slot = "auto" }));
    try game.write("saves/half.json", "{ \"zigame_save\": 1, ");
    try expectError(error.InvalidJson, act(&game, .{ .action = .keep, .slot = "half" }));
    try game.write("saves/later.json", "{ \"zigame_save\": 99 }");
    try expectError(error.InvalidJson, act(&game, .{ .action = .keep, .slot = "later" }));
    try expect(!there(&game, "tests/saves/half.json") and !there(&game, "tests/saves/later.json"));

    // Put there by hand, they are samples that do not load, and say why.
    try game.write("tests/saves/half.json", "{ \"zigame_save\": 1, ");
    try game.write("tests/saves/later.json", "{ \"zigame_save\": 99 }");
    try game.write("tests/saves/list.json", "[]");
    try game.write("tests/saves/notes.txt", "what these are");
    const answer = try act(&game, .{});
    try expectEqual(4, answer.samples.len);
    try expectEqual(3, answer.not_whole);
    try expectWords(&game, answer, &.{
        "tests/saves/half.json: ",                             "does not load: it is not JSON",
        "does not load: a newer zigame wrote this saved game", "does not load: it is no saved game and no player's progress",
    });
}

test "sample saves: a folder that is a link out of the project is not written through" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var game = try Game.start(first_version, "scenes/main.json");
    defer game.deinit();
    const outside = try std.fs.path.join(game.arena.allocator(), &.{ std.fs.path.dirname(game.root).?, "outside" });
    const tests = try std.fs.path.join(game.arena.allocator(), &.{ game.root, "tests" });
    try Dir.cwd().createDirPath(io, outside);
    try Dir.cwd().deleteTree(io, tests);
    try Dir.cwd().symLink(io, outside, tests, .{});
    try expectError(error.IoFailed, act(&game, .{ .action = .keep, .slot = "auto" }));
    var folder = try Dir.cwd().openDir(io, outside, .{ .iterate = true });
    defer folder.close(io);
    var entries = folder.iterate();
    try expect(try entries.next(io) == null);
}

test "sample saves: a player's progress is one too, and a level the game no longer has is lost" {
    var game = try Game.start(first_version, "scenes/main.json");
    defer game.deinit();
    const museum = std.fs.path.dirname(museum_paths.games_file).?;
    const real = try Dir.cwd().readFileAlloc(io, try std.fs.path.join(game.arena.allocator(), &.{ museum, "files", "1.0.0", "progress.json" }), game.arena.allocator(), .limited(1 << 20));
    try game.write("saves/progress.json", real);
    const kept = try act(&game, .{ .action = .keep, .slot = "progress", .name = "v1-levels" });
    try expectEqualStrings("tests/saves/v1-levels.json", kept.kept.?);

    const answer = try act(&game, .{});
    try expectEqual(sample.Kind.progress, answer.samples[0].kind);
    try expectEqual(1, answer.not_whole);
    try expectWords(&game, answer, &.{ "a player's progress in 1 level", "scenes/level1.json" });
    try game.write("scenes/level1.json", "{ \"zigame_scene\": 1, \"entities\": [] }");
    try expectEqual(0, (try act(&game, .{})).not_whole);
}

test "sample saves: a save 1.0.0 made loads whole as 1.0.0 loaded it, and the switch that would lose it is told on" {
    // The save is from before the hero and the lever had a key; 1.0.0 gave it
    // to them all the same (`project/behaviour.zig`: strict_save_keys).
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const root = try std.fs.path.join(arena, &.{ buffer[0..try tmp.dir.realPath(io, &buffer)], "game" });
    const museum = std.fs.path.dirname(museum_paths.games_file).?;
    _ = try tree.copyDir(allocator, io, try std.fs.path.join(arena, &.{ museum, "files", "1.0.0", "keys" }), root);
    const session = try Session.open(allocator, io, root);
    defer session.deinit();
    _ = try sample_save_ops.act(session, arena, .{ .action = .keep, .slot = "before", .name = "v1" });

    try expect(!behaviour.of(session.project.manifest()).strict_save_keys);
    const as_before = try sample_save_ops.act(session, arena, .{});
    try expectEqual(0, as_before.not_whole);
    try expectEqual(0, as_before.samples[0].removed.len);
    try expectEqualStrings("1.0.0", as_before.samples[0].engine);

    // Turned on, the scene's own hero is not the save's: it goes, which is
    // what this player would lose.
    try session.project.setManifestKey(allocator, behaviour.key, "{\"as\":\"1.0.0\",\"strict_save_keys\":true}");
    const strict = try sample_save_ops.act(session, arena, .{});
    try expectEqual(1, strict.not_whole);
    try expectEqual(0, strict.samples[0].removed.len);
    try expectEqual(2, strict.samples[0].lost.len);
    try expectEqualStrings("Hero", strict.samples[0].lost[0].of);
    try expectEqualStrings("a load takes the scene's own away and makes a new one, without Sword, which is under it in the scene: it had no key and has \"hero\" now", strict.samples[0].lost[0].why);
    try expectEqualStrings("a load takes the scene's own away and makes a new one: it had no key and has \"lever\" now", strict.samples[0].lost[1].why);
}
