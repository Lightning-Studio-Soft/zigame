//! **A question to an agent's program leaves nothing open**, whichever part of the editor
//! asks: whether it is signed in as a chat opens, which agents are here, how every account
//! stands. And however it goes: a program that answers, one that fails, one that is not
//! there. (`console_process_tests.zig` has the first, `sign_in_ways_tests.zig` the ways
//! to sign in, `host_open_files_tests.zig` the chats.)
const std = @import("std");
const account_look = @import("account_look.zig");
const accounts = @import("accounts.zig");
const api = @import("api.zig");
const open_files = @import("../harness/open_files.zig");
const setup = @import("setup.zig");
const Patience = @import("../harness/patience.zig").Patience;
const StandIn = @import("setup_stand_ins.zig").StandIn;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;

/// What is on the computer, and what the question then has to find.
const Case = struct {
    program: enum { answers, fails, missing },
    condition: setup.Condition,

    const all = [_]Case{
        .{ .program = .answers, .condition = .ready },
        .{ .program = .fails, .condition = .does_not_start },
        .{ .program = .missing, .condition = .missing },
    };

    /// Two agents of this kind: each is asked in words of its own.
    fn put(case: Case, computer: *StandIn) !void {
        for ([_]api.Provider{ .claude, .codex }) |provider| switch (case.program) {
            .answers => try computer.put(provider, .{ .version = "9.9.9" }),
            .fails => try computer.put(provider, .{ .version = "9.9.9", .broken = true }),
            .missing => {},
        };
    }
};

/// Fewer than for a chat: each time starts two programs for each agent.
const times = 4;

test "a look at which agents are here leaves nothing open" {
    for (Case.all) |case| {
        errdefer std.debug.print("a program that is: {t}\n", .{case.program});
        var computer = try StandIn.init();
        defer computer.deinit();
        try case.put(&computer);
        const Look = struct {
            options: setup.Options,
            condition: setup.Condition,

            fn once(self: *const @This()) !void {
                const looker = try setup.Looker.start(allocator, self.options, .{});
                defer looker.destroy();
                var patience: Patience = .start(io, "the look at this computer");
                var found = while (true) {
                    if (looker.poll()) |answer| break answer;
                    _ = patience.due();
                    try io.sleep(.fromMilliseconds(2), .awake);
                };
                defer found.deinit();
                try testing.expectEqual(self.condition, found.of(.claude).condition);
            }
        };
        try open_files.expectNoneKept(times, &Look{ .options = try computer.options(), .condition = case.condition }, Look.once);
    }
}

test "a look at how every account stands leaves nothing open" {
    for (Case.all) |case| {
        errdefer std.debug.print("a program that is: {t}\n", .{case.program});
        var computer = try StandIn.init();
        defer computer.deinit();
        try case.put(&computer);
        const place: accounts.Place = .{ .folder = try computer.join("settings"), .home = computer.path };
        const Look = struct {
            options: setup.Options,
            place: accounts.Place,
            condition: setup.Condition,

            fn once(self: *const @This()) !void {
                const asked = try account_look.Asked.start(allocator, self.options, self.place);
                defer asked.destroy();
                var patience: Patience = .start(io, "how every account stands");
                while (!asked.isDone()) {
                    _ = patience.due();
                    try io.sleep(.fromMilliseconds(2), .awake);
                }
                var found = asked.take() orelse return error.NeverAnswered;
                defer found.deinit();
                try testing.expectEqual(self.condition, found.all[0].condition.?);
            }
        };
        try open_files.expectNoneKept(times, &Look{ .options = try computer.options(), .place = place, .condition = case.condition }, Look.once);
    }
}
