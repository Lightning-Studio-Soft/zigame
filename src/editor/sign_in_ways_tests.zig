//! What a program's sign-in takes, asked beside the window (`Ask`). How the list looks and
//! what a click does: `agent_card_tests.zig`, `accounts_settings_tests.zig`.
const std = @import("std");
const open_files = @import("../harness/open_files.zig");
const sign_in_ways = @import("sign_in_ways.zig");
const stand_ins = @import("../agent/setup_stand_ins.zig");
const Patience = @import("../harness/patience.zig").Patience;

const testing = std.testing;
const io = testing.io;

test "which ways a program takes is asked and leaves nothing open, whether it answers, fails or is not there" {
    var computer = try stand_ins.StandIn.init();
    defer computer.deinit();
    try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
    try computer.put(.claude, .{ .version = "", .broken = true, .folder = "broken" });
    const arena = computer.arena.allocator();
    const name = stand_ins.nameOf(.claude);
    const Case = struct { executable: []const u8, answers: bool };
    for ([_]Case{
        .{ .executable = try std.fs.path.join(arena, &.{ computer.bin, name }), .answers = true },
        .{ .executable = try std.fs.path.join(arena, &.{ computer.path, "broken", name }), .answers = false },
        .{ .executable = "/no/such/agent", .answers = false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.executable});
        try open_files.expectNoneKept(8, case, struct {
            fn ask(asked: Case) !void {
                const question = try sign_in_ways.Ask.start(testing.allocator, .claude, asked.executable, null);
                defer question.destroy();
                var patience: Patience = .start(io, "which ways the program takes");
                const help = while (true) {
                    if (question.answer()) |help| break help;
                    _ = patience.due();
                    try io.sleep(.fromMilliseconds(2), .awake);
                };
                try testing.expectEqual(asked.answers, help.len > 0);
            }
        }.ask);
    }
}
