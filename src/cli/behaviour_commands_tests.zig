//! `zigame behaviour`: its words on the command line, and what it prints.
const std = @import("std");
const args = @import("args.zig");
const behaviour_commands = @import("behaviour_commands.zig");
const engine_handover = @import("engine_handover.zig");
const behaviour = @import("../project/behaviour.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "behaviour command: its folder, what it does and to what, and it is this zigame's own" {
    const listed = try args.parse(&.{ "behaviour", "./my game", "--json" });
    try expectEqual(args.Command.behaviour, listed.command);
    try expectEqual(args.BehaviourAction.ls, listed.behaviour_action.?);
    try expect(listed.json);
    // An older version has no such command.
    try expect(engine_handover.projectOf(listed) == null);

    const turned = try args.parse(&.{ "behaviour", ".", "on", "strict_save_keys" });
    try expectEqual(args.BehaviourAction.on, turned.behaviour_action.?);
    try expectEqualStrings("strict_save_keys", turned.rest()[0]);
    try std.testing.expectError(error.UnknownBehaviourAction, args.parse(&.{ "behaviour", ".", "strict_save_keys" }));
    try std.testing.expectError(error.MissingArgument, args.parse(&.{ "behaviour", ".", "off" }));
    try std.testing.expectError(error.MissingArgument, args.parse(&.{"behaviour"}));
}

test "behaviour command: it prints each change with both ways, and turns the one named" {
    const made_up = [_]behaviour.Change{
        .{ .name = "soft_landing", .title = "A soft landing", .since = "1.0.1", .now = "a fall ends softly", .before = "a fall ends hard" },
        .{ .name = "slow_doors", .title = "Slow doors", .since = "1.1.0", .now = "a door takes a second", .before = "a door opens at once" },
    };
    behaviour.pretended = &made_up;
    defer behaviour.pretended = &.{};
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try std.fs.path.join(arena, &.{ buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)], "game" });
    {
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Game", .{ .git = false });
        defer project.deinit();
        try project.setManifestKey(allocator, behaviour.key, "{\"as\":\"1.0.0\"}");
    }
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();

    var said: std.Io.Writer.Allocating = .init(arena);
    try expectEqual(0, try behaviour_commands.run(arena, session, try args.parse(&.{ "behaviour", "game" }), &said.writer));
    try expectEqualStrings(
        \\game: 2 of 2 are still the way zigame 1.0.0 did it.
        \\  off soft_landing (since 1.0.1)
        \\      on:  a fall ends softly
        \\      off: a fall ends hard
        \\  off slow_doors (since 1.1.0)
        \\      on:  a door takes a second
        \\      off: a door opens at once
        \\
    , said.written());

    said.clearRetainingCapacity();
    try expectEqual(0, try behaviour_commands.run(arena, session, try args.parse(&.{ "behaviour", "game", "on", "slow_doors" }), &said.writer));
    try expect(std.mem.startsWith(u8, said.written(), "game: slow_doors is on; 1 of 2 is still the way zigame 1.0.0 did it.\n"));
    try expect(std.mem.indexOf(u8, said.written(), "  on  slow_doors (since 1.1.0)\n") != null);

    // Turned off by hand in a game that is as this zigame does it: no version
    // to name, and never this one.
    try session.project.setManifestKey(allocator, behaviour.key, "{\"slow_doors\":false}");
    said.clearRetainingCapacity();
    try expectEqual(0, try behaviour_commands.run(arena, session, try args.parse(&.{ "behaviour", "game" }), &said.writer));
    try expect(std.mem.startsWith(u8, said.written(), "game: 1 of 2 is still the way an older zigame did it.\n"));

    said.clearRetainingCapacity();
    try expectEqual(1, try behaviour_commands.run(arena, session, try args.parse(&.{ "behaviour", "game", "on", "doors" }), &said.writer));
}
