//! The conversation format: what a file means, and what is said about one with
//! a mistake in it.
const std = @import("std");
const talk_file = @import("talk_file.zig");

const Diag = talk_file.Diag;
const Goal = talk_file.Goal;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const gate =
    \\{
    \\  "speakers": [ { "id": "guard", "name": "@guard", "entity": "Guard", "speaking": "Talk", "listening": "Idle" },
    \\                { "id": "hero", "entity": "Hero", "color": [1, 0.8, 0.2] } ],
    \\  "lines": [
    \\    { "if": "met_guard", "who": "guard", "say": "You again.", "go": "ask" },
    \\    { "who": "guard", "say": "@guard.hello", "voice": "assets/voice/hello.wav", "do": "met_guard = true", "once": true },
    \\    { "id": "ask", "who": "guard", "say": "Do you have the key?", "choices": [
    \\      { "say": "Here it is.", "if": "has_key", "do": ["has_key = false", "emit gate_open"], "go": "thanks" },
    \\      { "say": "What key?", "once": true },
    \\      { "say": "Not yet.", "go": "end" } ] },
    \\    { "who": "guard", "say": "The one on the hook.", "go": "ask", "for": 2 },
    \\    { "id": "thanks", "who": "guard", "say": "Go through.", "shot": { "frame": ["Guard"], "size": "close" } },
    \\    { "do": "coins += 1" }
    \\  ]
    \\}
;

test "a conversation is read with every name in it looked up" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: Diag = .{};
    const talk = talk_file.parse(arena.allocator(), gate, &diag) catch |err| {
        std.debug.print("{s}\n", .{diag.message()});
        return err;
    };
    const goals = [_]Goal{ .{ .line = 2 }, .{ .line = 2 }, .{ .line = 3 }, .{ .line = 2 }, .{ .line = 5 }, .end };
    for (goals, talk.goals) |wanted, found| try expectEqual(wanted, found);
    try expectEqual(Goal{ .line = 4 }, talk.choice_goals[2][0]);
    try expectEqual(Goal{ .line = 3 }, talk.choice_goals[2][1]);
    try expectEqual(Goal.end, talk.choice_goals[2][2]);
    try expectEqual(@as(u8, 0), talk.onces[1]);
    try expectEqual(@as(u8, 1), talk.choice_onces[2][1]);
    try expectEqual(talk_file.no_once, talk.onces[0]);
    try expectEqualStrings("Guard", talk.speakerOf(0).?.entity);
    try expectEqual(null, talk.speakerOf(5));
    try expectEqual(@as(?usize, 4), talk.find("thanks"));
    try expectEqual(null, talk.find(""));
    // A line waits, unless it says how long it stays or says nothing at all.
    try expectEqual(null, talk.stays(0));
    try expectEqual(@as(?f64, 2), talk.stays(3));
    try expectEqual(@as(?f64, 0), talk.stays(5));
    try expect(talk.file.lines[4].shot.?.size == .close);
    // The hero has no line of its own, and is whom the guard speaks to.
    for (0..5) |line| try expectEqualStrings("hero", talk.listenerOf(line).?.id);
    try expectEqual(null, talk.listenerOf(5));
    try expect(talk.names.indexOf("Guard") != null and talk.names.indexOf("Hero") != null and talk.names.count() == 2);
    try expect(talk.films());
}

test "a line is said to whoever of the others spoke last" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: Diag = .{};
    const talk = try talk_file.parse(arena.allocator(),
        \\{ "speakers": [ { "id": "voice" }, { "id": "a", "entity": "A" }, { "id": "b", "entity": "B" }, { "id": "c", "entity": "C" } ],
        \\  "lines": [ { "who": "a", "say": "1" }, { "who": "b", "say": "2" }, { "who": "voice", "say": "3" },
        \\             { "who": "b", "say": "4" }, { "who": "c", "say": "5" }, { "who": "a", "say": "6" } ] }
    , &diag);
    // The first speaks to who is next; a voice from nowhere is spoken to by nobody.
    for ([_][]const u8{ "b", "a", "b", "a", "b", "c" }, 0..) |wanted, line| try expectEqualStrings(wanted, talk.listenerOf(line).?.id);
}

test "what is said in passing goes on by itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: Diag = .{};
    const talk = try talk_file.parse(arena.allocator(),
        \\{ "aside": true, "lines": [ { "say": "Mind the step there." } ] }
    , &diag);
    try expect(talk.stays(0).? > 1.4 and talk.stays(0).? < 3);
}

/// One byte more than a widget holds.
const too_long: [talk_file.max_words + 1]u8 = @splat('a');

test "a mistake in a conversation is named with its place" {
    const cases = [_][2][]const u8{
        .{ "[]", "is an object with speakers and lines" },
        .{ "{}", "needs \"lines\"" },
        .{ "{ \"lines\": [] }", "nothing is said" },
        .{ "{ \"lines\": [ { \"who\": \"guard\", \"say\": \"Hi\" } ] }", "lines[0].who: no speaker is called \"guard\"" },
        .{ "{ \"speakers\": [ { \"id\": \"guard\" } ], \"lines\": [ { \"who\": \"gard\", \"say\": \"Hi\" } ] }", "did you mean \"guard\"?" },
        .{ "{ \"speakers\": [ { \"id\": \"a\" }, { \"id\": \"a\" } ], \"lines\": [ {} ] }", "speakers[1]: \"a\" is there twice" },
        .{ "{ \"lines\": [ { \"id\": \"end\" } ] }", "can't be \"end\"" },
        .{ "{ \"lines\": [ { \"id\": \"a\" }, { \"id\": \"a\" } ] }", "lines[1].id \"a\" is lines[0]'s already" },
        .{ "{ \"lines\": [ { \"id\": \"thanks\" }, { \"go\": \"thank\" } ] }", "lines[1].go: no line is called \"thank\" (did you mean \"thanks\"?)" },
        .{ "{ \"lines\": [ { \"choices\": [ { \"say\": \"Yes\", \"go\": \"nowhere\" } ] } ] }", "lines[0].choices[0].go: no line is called \"nowhere\"" },
        .{ "{ \"lines\": [ { \"choices\": [ { \"go\": \"end\" } ] } ] }", "lines[0].choices[0] needs \"say\"" },
        .{ "{ \"lines\": [ { \"if\": \"coins >\" } ] }", "lines[0].if \"coins >\" needs a number" },
        .{ "{ \"lines\": [ { \"do\": \"open the gate\" } ] }", "lines[0].do \"open the gate\"" },
        .{ "{ \"aside\": true, \"lines\": [ { \"choices\": [ { \"say\": \"Yes\" } ] } ] }", "nobody answers what is said in passing" },
        .{ "{ \"lines\": [ { \"sya\": \"Hi\" } ] }", "did you mean \"say\"?" },
        .{ "{ \"lines\": [ { \"say\": \"" ++ too_long ++ "\" } ] }", "lines[0].say is 192 bytes long; 191 is the most a screen shows at once" },
        .{ "{ \"lines\": [ { \"choices\": [ { \"say\": \"" ++ too_long ++ "\" } ] } ] }", "lines[0].choices[0].say is 192 bytes long" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var diag: Diag = .{};
        if (talk_file.parse(arena.allocator(), case[0], &diag)) |_| {
            std.debug.print("{s} was read\n", .{case[0]});
            return error.WasRead;
        } else |_| {}
        if (std.mem.indexOf(u8, diag.message(), case[1]) == null) {
            std.debug.print("{s}\nsaid: {s}\nwanted: {s}\n", .{ case[0], diag.message(), case[1] });
            return error.WrongWords;
        }
    }
}

test "as many choices and once rows as there is room for, and one more is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { usize, usize, bool }{ .{ 8, 16, true }, .{ 9, 1, false }, .{ 8, 17, false } }) |case| {
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena.allocator(), "{ \"lines\": [");
        for (0..case[1]) |line| {
            try text.appendSlice(arena.allocator(), if (line > 0) ", { \"choices\": [" else "{ \"choices\": [");
            for (0..case[0]) |choice| try text.appendSlice(arena.allocator(), if (choice > 0) ", { \"say\": \"A\", \"once\": true }" else "{ \"say\": \"A\", \"once\": true }");
            try text.appendSlice(arena.allocator(), "] }");
        }
        try text.appendSlice(arena.allocator(), "] }");
        var diag: Diag = .{};
        const read = if (talk_file.parse(arena.allocator(), text.items, &diag)) |_| true else |_| false;
        if (read != case[2]) {
            std.debug.print("{d} choices on {d} lines: {s}\n", .{ case[0], case[1], diag.message() });
            return error.WrongLimit;
        }
    }
}
