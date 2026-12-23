//! Tests for the words of a game's sounds (`project/subtitles.zig`).
const std = @import("std");
const subtitles = @import("subtitles.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const file =
    \\{
    \\  "place": "top",
    \\  "speakers": { "Mira": "#ff8040", "guard": { "name": "@guard", "color": "#0000ff" }, "Old man": {} },
    \\  "sounds": {
    \\    "assets/voice/gate.wav": { "speaker": "Mira", "text": "The gate is open.", "seconds": 3 },
    \\    "assets/sounds/storm.wav": "[thunder]",
    \\    "assets/voice/intro.wav": { "speaker": "guard", "lines": [
    \\      { "at": 2.4, "text": "@intro_2" },
    \\      "We have one night.",
    \\      { "at": 5, "speaker": "Mira", "text": "One night, then." }
    \\    ] }
    \\  }
    \\}
;

/// The file read, with what it has wrong as lines.
fn told(text: []const u8, out: *std.Io.Writer.Allocating) !subtitles.Book {
    var problems: std.ArrayList(subtitles.Problem) = .empty;
    defer subtitles.freeProblems(allocator, &problems);
    var book = try subtitles.read(allocator, text, &problems);
    errdefer book.deinit();
    for (problems.items) |problem| try out.writer.print("{s}: {s}\n", .{ if (problem.severe) "lost" else "so", problem.text });
    return book;
}

test "a sound has its words, who says them and when each line comes" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var book = try told(file, &out);
    defer book.deinit();
    try expectEqualStrings("", out.written());
    try expectEqual(subtitles.Place.top, book.place);
    try expectEqual(@as(usize, 3), book.sounds.len);

    const gate = book.find("assets/voice/gate.wav").?;
    try expectEqual(@as(usize, 1), gate.lines.len);
    try expectEqualStrings("The gate is open.", gate.lines[0].text);
    try expectEqualStrings("Mira", gate.lines[0].speaker);
    try expectEqual(@as(f32, 3), gate.lines[0].seconds);

    const storm = book.find("assets/sounds/storm.wav").?;
    try expectEqualStrings("[thunder]", storm.lines[0].text);
    try expectEqualStrings("", storm.lines[0].speaker);

    // In the order they come, whatever the order they were written in.
    const intro = book.find("assets/voice/intro.wav").?;
    try expectEqual(@as(usize, 3), intro.lines.len);
    try expectEqualStrings("We have one night.", intro.lines[0].text);
    try expectEqualStrings("guard", intro.lines[0].speaker);
    try expectEqualStrings("@intro_2", intro.lines[1].text);
    try expectEqual(@as(f32, 2.4), intro.lines[1].at);
    try expectEqualStrings("Mira", intro.lines[2].speaker);

    try expect(book.find("assets/voice/none.wav") == null);
    try expect(book.find("") == null);
}

test "a sound is known by its file, whether its folder is said or not" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var book = try told(
        \\{ "sounds": { "voice/gate.wav": "The gate is open.", "assets/storm.wav": "[thunder]" } }
    , &out);
    defer book.deinit();
    try expectEqualStrings("", out.written());
    // As the mixer plays them: a scene and a script may leave `assets/` out.
    for ([_][]const u8{ "assets/voice/gate.wav", "voice/gate.wav", "voice\\gate.wav" }) |name| {
        const gate = book.find(name) orelse {
            std.debug.print("no words for {s}\n", .{name});
            return error.NoWords;
        };
        try expectEqualStrings("The gate is open.", gate.lines[0].text);
        try expectEqualStrings("assets/voice/gate.wav", gate.clip);
    }
    try expect(book.find("storm.wav") != null);
    try expect(book.find("gate.wav") == null);
    try expect(book.find("") == null);
    try expect(book.find(&@as([300]u8, @splat('a'))) == null);
}

test "words a sound has a second time are left out, and that is told" {
    const twice = "{ \"sounds\": { \"storm.wav\": \"[rain]\", \"assets/storm.wav\": \"[thunder]\" } }";
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var book = try told(twice, &out);
    defer book.deinit();
    try expectEqualStrings("lost: the sound \"assets/storm.wav\" has words twice: the first are said\n", out.written());
    try expectEqual(@as(usize, 1), book.sounds.len);
    try expectEqualStrings("[rain]", book.find("assets/storm.wav").?.lines[0].text);

    // Writing the file sorts it, and it still says the same.
    const sorted = try subtitles.edited(allocator, twice, .{ .say = .{ .clip = "assets/a.wav", .line = .{ .text = "Hello." } } });
    defer allocator.free(sorted);
    var after = try subtitles.read(allocator, sorted, null);
    defer after.deinit();
    try expectEqual(@as(usize, 2), after.sounds.len);
    try expectEqualStrings("[rain]", after.find("assets/storm.wav").?.lines[0].text);
    // The first is the one an edit changes, and silence is silence.
    const line = try subtitles.edited(allocator, twice, .{ .say = .{ .clip = "assets/storm.wav", .line = .{ .text = "[hail]" } } });
    defer allocator.free(line);
    var hail = try subtitles.read(allocator, line, null);
    defer hail.deinit();
    try expectEqualStrings("[hail]", hail.find("assets/storm.wav").?.lines[0].text);
    try expectEdited(twice, .{ .silence = .{ .clip = "assets/storm.wav" } }, "{\n  \"sounds\": {}\n}\n");
}

test "a name no sound can have is left out, and that is told" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var book = try told("{ \"sounds\": { \"\": \"One.\", \"" ++ @as([250]u8, @splat('a')) ++ "\": \"Two.\", \"b.wav\": \"Three.\" } }", &out);
    defer book.deinit();
    try expectEqualStrings("lost: the sound \"\": its name is its file, up to 256 letters (\"assets/voice/gate.wav\")\n" ++
        "lost: the sound \"" ++ @as([96]u8, @splat('a')) ++ "\": its name is its file, up to 256 letters (\"assets/voice/gate.wav\")\n", out.written());
    try expectEqual(@as(usize, 1), book.sounds.len);
}

test "a speaker has the color the file gives them, and one that stays theirs without" {
    var book = try subtitles.read(allocator, file, null);
    defer book.deinit();
    const mira = book.colorOf("Mira");
    try expectEqual(@as(f32, 1), mira[0]);
    try expect(@abs(mira[1] - 0.502) < 0.01 and @abs(mira[2] - 0.251) < 0.01);
    try expectEqualStrings("@guard", book.speaker("guard").?.name);
    try expectEqualStrings("Old man", book.speaker("Old man").?.name);
    try expectEqual(subtitles.own_colors[2], book.colorOf("Old man"));
    // Somebody the file does not list.
    try expect(book.speaker("A stranger") == null);
    try expectEqual(book.colorOf("A stranger"), book.colorOf("A stranger"));
}

test "a project without the file, and one with an empty one, has no words" {
    var none = subtitles.empty(allocator);
    defer none.deinit();
    try expect(none.isEmpty() and none.find("assets/a.wav") == null);
    var blank = try subtitles.read(allocator, " \n", null);
    defer blank.deinit();
    try expect(blank.isEmpty());
    var braces = try subtitles.read(allocator, "{}", null);
    defer braces.deinit();
    try expect(braces.isEmpty());
}

test "what cannot be used is left out, each with a sentence of its own" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const long = comptime blk: {
        var words: [subtitles.max_text + 20]u8 = @splat('w');
        words[10] = ' ';
        const kept = words;
        break :blk kept;
    };
    const text = try std.fmt.allocPrint(allocator,
        \\{{ "place": "left", "sound": {{}}, "speakers": {{ "Mira": "red", "": "#ffffff", "Bo": {{ "colour": "#ffffff", "name": 3 }} }},
        \\  "sounds": {{ "a.wav": 3, "b.wav": "", "c.wav": {{ "speaker": "Mira" }}, "d.wav": {{ "text": "Hello", "seconds": -1, "when": 2 }},
        \\    "e.wav": {{ "lines": [] }}, "f.wav": {{ "lines": [ {{ "at": "now", "text": "One" }}, 7 ] }}, "g.wav": "{s}", "h.wav": {{ "speaker": "Moira", "text": "Hm." }} }} }}
    , .{long});
    defer allocator.free(text);
    var book = try told(text, &out);
    defer book.deinit();
    try expectEqualStrings(
        \\so: "place" is "bottom" or "top"
        \\so: "sound" is none of its keys: they are "place", "speakers" and "sounds"
        \\so: the speaker "Mira": a color is written "#ffd37a"
        \\so: the speaker "": a name has 1 to 47 letters
        \\so: the speaker "Bo": "name" is what the player reads, up to 47 letters (or an @key of strings.json)
        \\so: the speaker "Bo" has no "colour"
        \\lost: the sound "a.wav" is its words, or {"speaker": "Mira", "text": "The gate is open."}
        \\lost: the sound "b.wav" has a line without words ("text")
        \\lost: the sound "c.wav" has a line without words ("text")
        \\so: the sound "d.wav" has no "when"
        \\so: the sound "d.wav": "seconds" is how long its words stay, 0 to 60 (0 goes by how long they take to read)
        \\lost: the sound "e.wav": "lines" is a list: [{"at": 0, "text": "We have one night."}]
        \\so: the sound "f.wav": "at" is seconds after it starts, 0 to 3600
        \\lost: the sound "f.wav" has a line without words ("text")
        \\lost: the sound "g.wav": "wwwwwwwwww wwwwwwwwwwwww…" is cut off after 191 letters: give it "lines"
        \\so: the sound "assets/h.wav" is said by "Moira", who is not in "speakers"
        \\
    , out.written());
    // The rest of the file is there.
    try expectEqual(@as(usize, 4), book.sounds.len);
    try expectEqualStrings("Hello", book.find("d.wav").?.lines[0].text);
    try expectEqualStrings("One", book.find("f.wav").?.lines[0].text);
    try expectEqual(subtitles.max_text, book.find("g.wav").?.lines[0].text.len);
}

test "a line too long says how many of its letters are read, in any language" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try text.writer.writeAll("{\"sounds\":{\"a.wav\":\"");
    for (0..80) |_| try text.writer.writeAll("ก");
    try text.writer.writeAll("\"}}");
    var book = try told(text.written(), &out);
    defer book.deinit();
    try expectEqualStrings("lost: the sound \"a.wav\": \"กกกกกกกก…\" is cut off after 63 letters: give it \"lines\"\n", out.written());
    try expectEqual(@as(usize, 63 * 3), book.sounds[0].lines[0].text.len);
}

test "no more lines than a sound has room for" {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try text.writer.writeAll("{\"sounds\":{\"a.wav\":{\"lines\":[");
    for (0..subtitles.max_lines + 5) |index| try text.writer.print("{s}{{\"at\":{d},\"text\":\"Line {d}\"}}", .{ if (index == 0) "" else ",", index, index });
    try text.writer.writeAll("]}}}");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var book = try told(text.written(), &out);
    defer book.deinit();
    try expectEqual(@as(usize, subtitles.max_lines), book.sounds[0].lines.len);
    try expectEqualStrings("lost: the sound \"a.wav\" has more than 64 lines: the rest is left out\n", out.written());
}

test "a file that is no JSON object is refused, however deep it is" {
    try std.testing.expectError(error.NotJson, subtitles.read(allocator, "[1, 2", null));
    try std.testing.expectError(error.NotJson, subtitles.read(allocator, "[]", null));
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(allocator);
    try deep.appendSlice(allocator, "{\"sounds\":");
    try deep.appendNTimes(allocator, '[', 100_000);
    try std.testing.expectError(error.NotJson, subtitles.read(allocator, deep.items, null));
    try std.testing.expectError(error.NotJson, subtitles.edited(allocator, "{ \"sounds\": ", .{ .place = .top }));
}

fn expectEdited(before: []const u8, edit: subtitles.Edit, after: []const u8) !void {
    const text = try subtitles.edited(allocator, before, edit);
    defer allocator.free(text);
    try expectEqualStrings(after, text);
}

test "an edit changes its own line, keeps the rest and writes the file sorted" {
    try expectEdited("", .{ .say = .{ .clip = "b.wav", .line = .{ .text = "[thunder]" } } },
        \\{
        \\  "sounds": {
        \\    "b.wav": "[thunder]"
        \\  }
        \\}
        \\
    );
    const before =
        \\{ "note": "ours", "sounds": { "b.wav": "[thunder]", "c.wav": { "speaker": "Mira", "lines": [ { "at": 0, "text": "One." }, { "at": 2.4, "text": "Two." } ] } } }
    ;
    try expectEdited(before, .{ .say = .{ .clip = "a.wav", .line = .{ .text = "Hello.", .speaker = "Mira", .seconds = 1.5 } } },
        \\{
        \\  "note": "ours",
        \\  "sounds": {
        \\    "a.wav": {
        \\      "speaker": "Mira",
        \\      "text": "Hello.",
        \\      "seconds": 1.5
        \\    },
        \\    "b.wav": "[thunder]",
        \\    "c.wav": {
        \\      "speaker": "Mira",
        \\      "lines": [
        \\        {
        \\          "at": 0,
        \\          "text": "One."
        \\        },
        \\        {
        \\          "at": 2.4,
        \\          "text": "Two."
        \\        }
        \\      ]
        \\    }
        \\  }
        \\}
        \\
    );
    // The line at 2.4 is another one, and one after it said by somebody else.
    const second = try subtitles.edited(allocator, before, .{ .say = .{ .clip = "c.wav", .at = 2.4, .line = .{ .text = "Too late.", .speaker = "Mira" } } });
    defer allocator.free(second);
    const third = try subtitles.edited(allocator, second, .{ .say = .{ .clip = "c.wav", .at = 4, .line = .{ .text = "Who is there?", .speaker = "guard" } } });
    defer allocator.free(third);
    var book = try subtitles.read(allocator, third, null);
    defer book.deinit();
    const lines = book.find("c.wav").?.lines;
    try expectEqual(@as(usize, 3), lines.len);
    try expectEqualStrings("One.", lines[0].text);
    try expectEqualStrings("Mira", lines[0].speaker);
    try expectEqualStrings("Too late.", lines[1].text);
    try expectEqualStrings("guard", lines[2].speaker);
    // Without the line at 4 it is as it was before it.
    try expectEdited(third, .{ .silence = .{ .clip = "c.wav", .at = 4 } }, second);
    // Without any it is gone.
    try expectEdited("{\"sounds\":{\"a.wav\":\"Hello.\"}}", .{ .silence = .{ .clip = "a.wav" } }, "{\n  \"sounds\": {}\n}\n");
}

test "an edit changes a sound under the name the file has for it" {
    const short = "{ \"sounds\": { \"voice/gate.wav\": \"The gate is open.\" } }";
    const shut = try subtitles.edited(allocator, short, .{ .say = .{ .clip = "assets/voice/gate.wav", .line = .{ .text = "The gate is shut." } } });
    defer allocator.free(shut);
    try expectEqualStrings(
        \\{
        \\  "sounds": {
        \\    "voice/gate.wav": "The gate is shut."
        \\  }
        \\}
        \\
    , shut);
    const quiet = try subtitles.edited(allocator, short, .{ .silence = .{ .clip = "assets/voice/gate.wav" } });
    defer allocator.free(quiet);
    try expect(std.mem.indexOf(u8, quiet, "gate") == null);
}

test "a speaker's color and name are changed one at a time, and the place is only written when it is not the usual one" {
    const painted = try subtitles.edited(allocator, "", .{ .speaker = .{ .id = "Mira", .color = "#ffd37a" } });
    defer allocator.free(painted);
    try expectEqualStrings("{\n  \"speakers\": {\n    \"Mira\": \"#ffd37a\"\n  }\n}\n", painted);
    const named = try subtitles.edited(allocator, painted, .{ .speaker = .{ .id = "Mira", .name = "@mira" } });
    defer allocator.free(named);
    var book = try subtitles.read(allocator, named, null);
    defer book.deinit();
    try expectEqualStrings("@mira", book.speaker("Mira").?.name);
    try expect(book.speaker("Mira").?.color != null);
    const gone = try subtitles.edited(allocator, named, .{ .remove_speaker = "Mira" });
    defer allocator.free(gone);
    try expectEqualStrings("{\n  \"speakers\": {}\n}\n", gone);

    try expectEdited("{}", .{ .place = .top }, "{\n  \"place\": \"top\"\n}\n");
    try expectEdited("{ \"place\": \"top\" }", .{ .place = .bottom }, "{}\n");
}
