//! Tests for the quest file: what it reads, what it refuses and why, and where a
//! step is by what a `Quests` keeps of it.
const std = @import("std");
const quest_file = @import("quest_file.zig");
const quests_mod = @import("../components/mod.zig").quests_mod;

const Diag = quest_file.Diag;
const StepState = quest_file.StepState;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The quest of the file's own example.
pub const harbour_json =
    \\{
    \\  "title": "The way to the harbour",
    \\  "text": "The gate is shut after dark. Somebody has the key.",
    \\  "when": "met_guard",
    \\  "steps": [
    \\    { "id": "key", "text": "Find the key", "when": "has_key" },
    \\    { "id": "coins", "text": "Pick up three coins", "on": "collect Coin", "times": 3 },
    \\    { "id": "gate", "text": "Open the gate", "on": "gate_open", "do": "coins -= 3" },
    \\    { "id": "quiet", "text": "Wake nobody", "fail_on": "alarm", "optional": true }
    \\  ],
    \\  "do": "emit harbour_open"
    \\}
;

fn read(arena: std.mem.Allocator, text: []const u8) !quest_file.Plan {
    var diag: Diag = .{};
    return quest_file.parse(arena, text, &diag) catch |err| {
        std.debug.print("{s}\n", .{diag.message()});
        return err;
    };
}

fn expectStates(plan: *const quest_file.Plan, quest: *const quests_mod.Quest, expected: []const StepState) !void {
    var found: [quest_file.max_steps]StepState = undefined;
    for (plan.file.steps, 0..) |_, index| found[index] = plan.stateOf(quest, index);
    try std.testing.expectEqualSlices(StepState, expected, found[0..plan.file.steps.len]);
}

test "a quest is read, and an event says whose it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plan = try read(arena.allocator(), harbour_json);
    try expectEqualStrings("The way to the harbour", plan.file.title);
    try expectEqual(@as(usize, 4), plan.file.steps.len);
    const coins = &plan.file.steps[plan.find("coins").?];
    try expectEqualStrings("collect", coins.on.name);
    try expectEqualStrings("Coin", coins.on.whose);
    try expectEqual(@as(u32, 3), coins.times);
    const gate = &plan.file.steps[plan.find("gate").?];
    try expectEqualStrings("gate_open", gate.on.name);
    try expectEqualStrings("", gate.on.whose);
    try expect(plan.hears and plan.file.steps[3].isPromise() and !plan.file.steps[0].isPromise());
    try expectEqual(null, plan.find("window"));

    // Whose it is may have spaces in it.
    const spaced = try read(arena.allocator(), "{ \"title\": \"T\", \"steps\": [ { \"on\": \" enter  North Gate \" } ] }");
    try expectEqualStrings("enter", spaced.file.steps[0].on.name);
    try expectEqualStrings("North Gate", spaced.file.steps[0].on.whose);
    const quiet = try read(arena.allocator(), "{ \"title\": \"T\", \"steps\": [ { \"when\": \"has_key\" } ] }");
    try expect(!quiet.hears);
}

test "a step is there to do once those before it are done, and the optional ones hold nothing up" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plan = try read(arena.allocator(), harbour_json);
    var quest: quests_mod.Quest = .{};
    try expectStates(&plan, &quest, &.{ .off, .off, .off, .off });
    quest.state = .on;
    // What not to do is watched from the start.
    try expectStates(&plan, &quest, &.{ .on, .off, .off, .on });
    quest.setStep(0, quests_mod.step_done);
    quest.setStep(1, 2);
    try expectStates(&plan, &quest, &.{ .done, .on, .off, .on });
    quest.setStep(1, quests_mod.step_done);
    quest.setStep(3, quests_mod.step_failed);
    try expectStates(&plan, &quest, &.{ .done, .done, .on, .failed });
    try expect(!plan.isFinished(&quest));
    quest.setStep(2, quests_mod.step_done);
    try expect(plan.isFinished(&quest));

    const free = try read(arena.allocator(),
        \\{ "title": "T", "any_order": true, "steps": [ { "id": "a" }, { "id": "b", "optional": true }, { "id": "c" } ] }
    );
    quest = .{ .state = .on };
    try expectStates(&free, &quest, &.{ .on, .on, .on });
    const ordered = try read(arena.allocator(),
        \\{ "title": "T", "steps": [ { "id": "a", "optional": true }, { "id": "b" }, { "id": "c", "optional": true }, { "id": "d" } ] }
    );
    try expectStates(&ordered, &quest, &.{ .on, .on, .off, .off });
    quest.setStep(1, quests_mod.step_done);
    try expectStates(&ordered, &quest, &.{ .on, .done, .on, .on });
}

test "a mistake in a quest is named with its place" {
    const title = "{ \"title\": \"T\", \"steps\": ";
    const cases = [_][2][]const u8{
        .{ "[]", "is an object with a title and steps" },
        .{ "{ \"steps\": [ {} ] }", "needs \"title\"" },
        .{ "{ \"title\": \"\", \"steps\": [ {} ] }", "title is empty" },
        .{ title ++ "[] }", "nothing to do" },
        .{ title ++ "[ { \"optional\": true }, { \"fail_on\": \"alarm\" } ] }", "nothing is left to do" },
        .{ title ++ "[ { \"id\": \"a\" }, { \"id\": \"a\" } ] }", "steps[1].id \"a\" is steps[0]'s already" },
        .{ title ++ "[ { \"id\": \"done\" } ] }", "steps[0].id can't be \"done\"" },
        .{ title ++ "[ { \"id\": \"the key\" } ] }", "letters, digits and _ only" },
        .{ title ++ "[ { \"times\": 3 } ] }", "steps[0].times counts how often something happened" },
        .{ title ++ "[ { \"on\": \"hit\", \"times\": 251 } ] }", "steps[0].times is 251; it goes from 1 to 250" },
        .{ title ++ "[ { \"count\": \"coins\" } ] }", "steps[0] counts coins up to nothing" },
        .{ title ++ "[ { \"to\": 3 } ] }", "steps[0].to needs count" },
        .{ title ++ "[ { \"on\": \"hit\", \"count\": \"coins\", \"to\": 3 } ] }", "one of them" },
        .{ title ++ "[ {}, { \"fail_on\": \"alarm\", \"do\": \"coins += 1\" } ] }", "steps[1] only says what fails it" },
        .{ title ++ "[ { \"on\": \"\" } ] }", "steps[0].on names no event" },
        .{ title ++ "[ { \"on\": \"an_event_whose_name_is_far_too_long\" } ] }", "longer than an event's name can be (31 letters)" },
        .{ title ++ "[ { \"on\": \"variable coins\" } ] }", "steps[0].on waits for a variable, which is no event: ask for what it is, \"when\": \"coins >= 3\"" },
        .{ title ++ "[ { \"when\": \"coins >\" } ] }", "steps[0].when \"coins >\" needs a number" },
        .{ title ++ "[ { \"txt\": \"Hi\" } ] }", "did you mean \"text\"?" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var diag: Diag = .{};
        if (quest_file.parse(arena.allocator(), case[0], &diag)) |_| {
            std.debug.print("{s} was read\n", .{case[0]});
            return error.WasRead;
        } else |_| {}
        if (std.mem.indexOf(u8, diag.message(), case[1]) == null) {
            std.debug.print("{s}\nsaid: {s}\nwanted: {s}\n", .{ case[0], diag.message(), case[1] });
            return error.WrongWords;
        }
    }
}

test "as many steps as there is room for, and one more is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]usize{ quest_file.max_steps, quest_file.max_steps + 1 }) |count| {
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena.allocator(), "{ \"title\": \"T\", \"steps\": [ {}");
        for (1..count) |_| try text.appendSlice(arena.allocator(), ", {}");
        try text.appendSlice(arena.allocator(), " ] }");
        var diag: Diag = .{};
        const was_read = if (quest_file.parse(arena.allocator(), text.items, &diag)) |_| true else |_| false;
        try expectEqual(count == quest_file.max_steps, was_read);
    }
}

test "the format describes itself" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try quest_file.describe(&out.writer);
    for ([_][]const u8{ "  steps (list)", "  on (\"collect Coin\" | \"gate_open\"): done when this happened", "  times (whole number) 1 to 250", "  hidden (true or false)" }) |line| {
        if (std.mem.indexOf(u8, out.written(), line) == null) {
            std.debug.print("no \"{s}\" in:\n{s}\n", .{ line, out.written() });
            return error.TestUnexpectedResult;
        }
    }
}
