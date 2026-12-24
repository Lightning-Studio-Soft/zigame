//! `zigame saves`: its words on the command line, and what it prints.
const std = @import("std");
const args = @import("args.zig");
const saves_commands = @import("saves_commands.zig");
const engine_handover = @import("engine_handover.zig");
const manifest_mod = @import("../project/manifest.zig");
const Game = @import("../ops/save_on_load_tests.zig").Game;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

test "saves command: its folder, what it does and to what, and it is this zigame's own" {
    const listed = try args.parse(&.{ "saves", "./my game", "--json" });
    try expectEqual(args.Command.saves, listed.command);
    try expectEqual(args.SavesAction.ls, listed.saves_action.?);
    try expect(listed.json);
    // The question is whether THIS zigame opens them, whatever the project's.
    try expect(engine_handover.projectOf(listed) == null);

    const kept = try args.parse(&.{ "saves", ".", "keep", "slot1", "--name", "v1" });
    try expectEqual(args.SavesAction.keep, kept.saves_action.?);
    try expectEqualStrings("slot1", kept.rest()[0]);
    try expectEqualStrings("v1", kept.name.?);
    try expectEqual(0, (try args.parse(&.{ "saves", ".", "check" })).rest().len);
    try expectEqualStrings("v1", (try args.parse(&.{ "saves", ".", "check", "v1" })).rest()[0]);
    try expectError(error.UnknownSavesAction, args.parse(&.{ "saves", ".", "slot1" }));
    try expectError(error.MissingArgument, args.parse(&.{ "saves", ".", "keep" }));
    try expectError(error.MissingArgument, args.parse(&.{"saves"}));
    try expectError(error.TooManyArguments, args.parse(&.{ "saves", ".", "check", "v1", "v2" }));
}

test "saves command: it lists the saved games, keeps one, and exits 1 when a sample does not load whole" {
    var game = try Game.start("function on_update(self, dt) self.state.coins = 7 end", "scenes/main.json");
    defer game.deinit();
    const arena = game.arena.allocator();
    var said: std.Io.Writer.Allocating = .init(arena);
    const run = struct {
        fn run(of: *Game, out: *std.Io.Writer.Allocating, words: []const []const u8) !u8 {
            out.clearRetainingCapacity();
            return saves_commands.run(of.arena.allocator(), of.session, try args.parse(words), &out.writer);
        }
    }.run;

    try expectEqual(0, try run(&game, &said, &.{ "saves", "game" }));
    try expectEqualStrings("game: no saved games.\n", said.written());
    try expectEqual(1, try run(&game, &said, &.{ "saves", "game", "keep", "before" }));
    try expectEqualStrings("zigame: NotFound: entity, component, scene or file does not exist\n", said.written());

    try game.session.ops().saveGame(.{ .slot = "before" });
    try expectEqual(0, try run(&game, &said, &.{ "saves", "game", "ls" }));
    try expectEqualStrings("game: 1 saved game, the newest first.\n  before: scenes/main.json, 2 entities, 3 variables\n", said.written());
    try expectEqual(0, try run(&game, &said, &.{ "saves", "game", "--json" }));
    try expect(std.mem.indexOf(u8, said.written(), "\"slot\": \"before\"") != null);

    try expectEqual(0, try run(&game, &said, &.{ "saves", "game", "keep", "before", "--name", "v1" }));
    try expect(std.mem.startsWith(u8, said.written(), "tests/saves/v1.json is a sample now: "));
    try expectEqual(0, try run(&game, &said, &.{ "saves", "game", "check" }));
    try expectEqualStrings("game: 1 sample, loads whole.\ntests/saves/v1.json: a saved game of scenes/main.json, 2 entities, by zigame " ++ manifest_mod.engine_version ++ ": loads whole\n", said.written());

    try game.write("scripts/hero.lua", "function on_update(self, dt) error('no bag') end");
    try expectEqual(1, try run(&game, &said, &.{ "saves", "game", "check", "v1" }));
    try expect(std.mem.indexOf(u8, said.written(), "game: 1 of 1 sample does not load whole.\n") != null);
    try expect(std.mem.indexOf(u8, said.written(), "  a script fails: scripts/hero.lua:1: no bag\n") != null);
    try expectEqual(1, try run(&game, &said, &.{ "saves", "game", "check", "--json" }));
    try expect(std.mem.indexOf(u8, said.written(), "\"not_whole\": 1") != null);
}
