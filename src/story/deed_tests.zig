//! What a line may do, as text, and the answer to one that does not read.
const std = @import("std");
const deed = @import("deed.zig");
const story_json = @import("story_json.zig");

const Deed = deed.Deed;
const Deeds = deed.Deeds;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn read(arena: std.mem.Allocator, text: []const u8, diag: *story_json.Diag) !Deeds {
    const value = try story_json.parseText(arena, text, 4096, diag);
    var reader: story_json.Reader = .{ .arena = arena, .diag = diag };
    return reader.read(Deeds, value);
}

test "a do is one deed or a list of them, each a line of text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: story_json.Diag = .{};
    const one = try read(arena.allocator(), "\"coins += 5\"", &diag);
    try expectEqual(@as(usize, 1), one.list.len);
    try expectEqual(@as(f64, 5), one.list[0].add.amount);

    const many = (try read(arena.allocator(),
        \\["coins -= 2.5", "has_key = true", "hero = \"Mira of the Gate\"", "coins=0", "mood = sad",
        \\ "emit gate_open", "emit gate_open 3", "play intro", "skip timelines/end.timeline.json",
        \\ "start gate", "fail gate", "start = 2", "play += 1"]
    , &diag)).list;
    try expectEqual(@as(f64, -2.5), many[0].add.amount);
    try expect(many[1].set.value.flag);
    try expectEqualStrings("Mira of the Gate", many[2].set.value.text);
    try expectEqual(@as(f64, 0), many[3].set.value.number);
    try expectEqualStrings("sad", many[4].set.value.text);
    try expectEqual(@as(f64, 0), many[5].emit.number);
    try expectEqualStrings("gate_open", many[6].emit.name);
    try expectEqual(@as(f64, 3), many[6].emit.number);
    try expectEqualStrings("intro", many[7].play);
    try expectEqualStrings("timelines/end.timeline.json", many[8].skip);
    try expectEqualStrings("gate", many[9].start);
    try expectEqualStrings("gate", many[10].fail);
    // A variable may be called what a deed is.
    try expectEqualStrings("start", many[11].set.name);
    try expectEqualStrings("play", many[12].add.name);
}

test "a deed that does not read says what to write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][2][]const u8{
        .{ "\"\"", "is not something a line does" },
        .{ "\"open the gate\"", "write open = …" },
        .{ "\"coins == 3\"", "write coins = …" },
        .{ "\"coins += lots\"", "needs a number to add" },
        .{ "\"coins =\"", "needs a number, true, false or a word" },
        .{ "\"emit\"", "does not say what to emit" },
        .{ "\"emit gate open\"", "more than one thing in it" },
        .{ "\"coins = 3; keys = 2\"", "make it a list" },
        .{ "[\"coins = 1\", 3]", "[1] must be text" },
    };
    for (cases) |case| {
        var diag: story_json.Diag = .{};
        try std.testing.expectError(error.InvalidField, read(arena.allocator(), case[0], &diag));
        if (std.mem.indexOf(u8, diag.message(), case[1]) == null) {
            std.debug.print("{s} said: {s}\nwanted: {s}\n", .{ case[0], diag.message(), case[1] });
            return error.WrongWords;
        }
    }
}
