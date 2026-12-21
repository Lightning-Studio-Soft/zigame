//! `zigame upgrade`: its words on the command line, and a try through the
//! command with step 1's fake engines and a player that starts nothing.
const std = @import("std");
const args = @import("args.zig");
const upgrade_commands = @import("upgrade_commands.zig");
const engine_handover = @import("engine_handover.zig");
const Bench = @import("../ops/upgrade_ops_tests.zig").Bench;

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn expectSays(text: []const u8, wanted: []const u8) !void {
    if (std.mem.indexOf(u8, text, wanted) != null) return;
    std.debug.print("\"{s}\" is not in:\n{s}\n", .{ wanted, text });
    return error.NotSaid;
}

test "upgrade command: its folder, its step, --to and --try, and it is this zigame's own" {
    const tried = try args.parse(&.{ "upgrade", "./my game", "--to", "1.1.0", "--try", "--json" });
    try expectEqual(args.Command.upgrade, tried.command);
    try expectEqualStrings("./my game", tried.dir.?);
    try expectEqual(args.UpgradeAction.start, tried.upgrade_action.?);
    try expectEqualStrings("1.1.0", tried.to.?);
    try expect(tried.try_only);
    try expect(tried.json);
    // Never handed to the project's own version, which has no such command.
    try expect(engine_handover.projectOf(tried) == null);

    const taken = try args.parse(&.{ "upgrade", ".", "take" });
    try expectEqual(args.UpgradeAction.take, taken.upgrade_action.?);
    try std.testing.expectError(error.UnknownUpgradeAction, args.parse(&.{ "upgrade", ".", "now" }));
    try std.testing.expectError(error.MissingArgument, args.parse(&.{"upgrade"}));
}

test "upgrade command: --try prints the report worst first and how to take it, and takes nothing" {
    var bench: Bench = .{};
    try bench.init(.{});
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var words: std.Io.Writer.Allocating = .init(arena);
    const invocation = try args.parse(&.{ "upgrade", bench.root, "--try" });
    const code = try upgrade_commands.runWith(arena, io, bench.session, invocation, &words.writer);
    try expectEqual(0, code);
    const text = words.written();
    try expectSays(text, "zigame 1.0.0 → 1.2.0, tried on a copy");
    try expectSays(text, "1 difference, the worst first:");
    try expectSays(text, "  broken    test jumps: passed on 1.0.0, fails on 1.2.0");
    try expectSays(text, "Take it: `zigame upgrade ");
    try expectEqualStrings("1.0.0", try bench.engineOnDisk(arena));

    var left: std.Io.Writer.Allocating = .init(arena);
    const leave = try args.parse(&.{ "upgrade", bench.root, "leave" });
    try expectEqual(0, try upgrade_commands.runWith(arena, io, bench.session, leave, &left.writer));
    try expectSays(left.written(), "the copy is deleted");
}

test "upgrade command: without --try the result is taken, and a refusal exits 1" {
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var words: std.Io.Writer.Allocating = .init(arena);
    const invocation = try args.parse(&.{ "upgrade", bench.root });
    try expectEqual(0, try upgrade_commands.runWith(arena, io, bench.session, invocation, &words.writer));
    try expectSays(words.written(), "the project runs on zigame 1.2.0 now, as one checkpoint");
    try expectSays(words.written(), "Undo it with `zigame undo ");
    try expectEqualStrings("1.2.0", try bench.engineOnDisk(arena));

    var again: std.Io.Writer.Allocating = .init(arena);
    try expectEqual(1, try upgrade_commands.runWith(arena, io, bench.session, invocation, &again.writer));
    try expectSays(again.written(), "zigame: the project is already on zigame 1.2.0");
}
