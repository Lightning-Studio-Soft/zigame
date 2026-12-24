//! Tests for shots in words (`shot_words.zig`).
const std = @import("std");
const testing = std.testing;
const story_json = @import("story_json.zig");
const shot_words = @import("shot_words.zig");
const timeline_text = @import("timeline_text.zig");
const file_mod = @import("timeline_file.zig");

const scene = [_]shot_words.Name{
    .{ .name = "Guard" },
    .{ .name = "Hero" },
    .{ .name = "Old Gate" },
    .{ .name = "Player" },
    .{ .name = "Camera", .is_camera = true },
    .{ .name = "Yard Cam", .is_camera = true },
};

/// Every row the words make, a line each; or why they make none.
fn rows(arena: std.mem.Allocator, words: []const u8) ![]const u8 {
    var diag: story_json.Diag = .{};
    var out: std.Io.Writer.Allocating = .init(arena);
    const made = shot_words.read(arena, words, &scene, &diag) catch |err| {
        if (err == error.OutOfMemory) return err;
        return std.fmt.allocPrint(arena, "refused: {s}", .{diag.message()});
    };
    for (made.shots) |shot| {
        var plain = shot;
        plain.note = "";
        try out.writer.writeAll("shot ");
        try timeline_text.writeInline(&out.writer, try timeline_text.valueOf(arena, file_mod.Shot, &plain));
        try out.writer.writeAll("\n");
    }
    for (made.lines) |line| {
        try out.writer.writeAll("line ");
        try timeline_text.writeInline(&out.writer, try timeline_text.valueOf(arena, file_mod.Line, &line));
        try out.writer.writeAll("\n");
    }
    for (made.fades) |fade| {
        try out.writer.writeAll("fade ");
        try timeline_text.writeInline(&out.writer, try timeline_text.valueOf(arena, file_mod.Fade, &fade));
        try out.writer.writeAll("\n");
    }
    if (made.bars) |bars| try out.writer.print("bars {d}\n", .{bars});
    try out.writer.print("length {d}\n", .{@round(made.length * 1000) / 1000});
    for (made.told) |told| try out.writer.print("told {d}: {s}\n", .{ told.shot, told.words });
    return out.written();
}

test "a scene in five lines: who is in each picture, how it moves, what is said, and the way back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text = try rows(arena_state.allocator(),
        \\# The gate, at dusk
        \\Bars 2.39.
        \\1. Wide of the old gate from above, slow push in, 4 s. Fade in.
        \\2. Two-shot of Guard and Hero, handheld.
        \\   Guard: "Nobody goes through here after dark."
        \\3. Over Hero's shoulder on Guard, focus on Guard, 3 s
        \\4. Close on Hero from the left. Hero: "Then I will wait."
        \\5. Back to the player over 1.5 s
    );
    try testing.expectEqualStrings(
        \\shot { "at": 0, "frame": ["Old Gate"], "size": "wide", "height": 5, "zoom_end": 1.15 }
        \\shot { "at": 4, "frame": ["Guard", "Hero"], "handheld": 1 }
        \\shot { "at": 8, "frame": ["Guard"], "over": "Hero", "focus": "Guard" }
        \\shot { "at": 11, "frame": ["Hero"], "size": "close", "side": 60 }
        \\shot { "at": 13.733, "blend": 1.5, "camera": "game" }
        \\line { "at": 4.4, "who": "Guard", "text": "Nobody goes through here after dark.", "entity": "Guard" }
        \\line { "at": 11.4, "who": "Hero", "text": "Then I will wait.", "entity": "Hero" }
        \\fade { "at": 0, "from": 1, "to": 0 }
        \\bars 2.39
        \\length 15.233
        \\
    , text);
}

test "the words film people use" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][2][]const u8{
        .{ "Extreme close-up of the guard's eyes", "\"frame\": [\"Guard\"], \"size\": \"detail\"" },
        .{ "Full shot, Player, low angle", "\"frame\": [\"Player\"], \"size\": \"full\", \"height\": -1.3" },
        .{ "Medium on Guard as he looks at Hero", "\"frame\": [\"Guard\"] }" },
        .{ "Wide, looking at the OldGate from behind", "\"frame\": [\"Old Gate\"], \"size\": \"wide\", \"side\": 180" },
        .{ "From behind Hero, on Guard", "\"frame\": [\"Guard\"], \"over\": \"Hero\"" },
        .{ "From behind the hero", "\"frame\": [\"Hero\"], \"side\": 180" },
        .{ "Over the shoulder of Hero", "\"frame\": [\"Hero\"], \"side\": 180" },
        .{ "From over the shoulder of the hero, close", "\"frame\": [\"Hero\"], \"size\": \"close\", \"side\": 180" },
        .{ "OTS Hero", "\"frame\": [\"Hero\"], \"side\": 180" },
        .{ "OTS Hero on Guard", "\"frame\": [\"Guard\"], \"over\": \"Hero\"" },
        .{ "Over the shoulder of the Hero, on the Guard", "\"frame\": [\"Guard\"], \"over\": \"Hero\"" },
        .{ "Close-up of Guard, shallow focus, slightly handheld", "\"size\": \"close\", \"focus\": \"Guard\", \"handheld\": 0.5" },
        .{ "Guard, pull back quickly", "\"zoom\": 1.6, \"zoom_end\": 1" },
        .{ "Bird\u{2019}s-eye view of Guard, wide", "\"height\": 14" },
        .{ "Yard Cam", "\"camera\": \"Yard Cam\"" },
        .{ "The camera pushes in on Guard", "\"frame\": [\"Guard\"], \"zoom_end\": 1.3" },
        .{ "Player from the right in profile", "\"frame\": [\"Player\"], \"side\": -90" },
        .{ "Hero from their right", "\"frame\": [\"Hero\"], \"side\": -60" },
        .{ "From the right, a three-quarter close-up of Guard", "\"frame\": [\"Guard\"], \"size\": \"close\", \"side\": -45" },
        .{ "Guard and Hero from the left", "\"frame\": [\"Guard\", \"Hero\"], \"side\": 90" },
        .{ "Over Hero's shoulder on Guard, from the left", "\"frame\": [\"Guard\"], \"over\": \"Hero\" }" },
        .{ "The player's camera", "\"camera\": \"game\"" },
        .{ "Both of them, medium", "refused: \"Both of them, medium\" names nobody to film; the scene has Guard, Hero, Old Gate, Player, Camera, Yard Cam" },
        .{ "4-second wide of the gate", "\"frame\": [\"Old Gate\"], \"size\": \"wide\" }\nlength 4" },
        .{ "Guard and Hero, Hero in focus", "\"frame\": [\"Guard\", \"Hero\"], \"focus\": \"Hero\"" },
        .{ "Hero walks past the guard and moves to the gate, wide", "\"frame\": [\"Hero\", \"Guard\", \"Old Gate\"], \"size\": \"wide\" }" },
    };
    for (cases) |case| {
        const text = try rows(arena, case[0]);
        if (std.mem.find(u8, text, case[1]) != null) continue;
        std.debug.print("{s}\n  wanted: {s}\n  made:   {s}\n", .{ case[0], case[1], text });
        return error.TestUnexpectedResult;
    }
}

test "a glide, a cut, times that are given, and the dark between two shots" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text = try rows(arena_state.allocator(),
        \\Fade from white
        \\0-2s: Guard. Fade to black.
        \\2–5s: glide to Hero over 2 s
        \\5–6s: cut to both
        \\Move to the gate, close; the player's camera, 1 s
        \\Fade to black
    );
    try testing.expectEqualStrings(
        \\shot { "at": 0, "frame": ["Guard"] }
        \\shot { "at": 2, "blend": 2, "frame": ["Hero"] }
        \\shot { "at": 5, "frame": ["Hero", "Guard"] }
        \\shot { "at": 6, "blend": 1, "frame": ["Old Gate"], "size": "close" }
        \\shot { "at": 9, "blend": 1.5, "camera": "game" }
        \\fade { "at": 0, "from": 1, "to": 0, "color": [1, 1, 1] }
        \\fade { "at": 1 }
        \\fade { "at": 2, "for": 0.5, "from": 1, "to": 0 }
        \\fade { "at": 9.5 }
        \\length 10.5
        \\
    , text);
}

test "who speaks, however it is written" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][2][]const u8{
        .{ "Close on Guard: \"Halt; who is it?\"", "\"who\": \"Guard\", \"text\": \"Halt; who is it?\", \"entity\": \"Guard\"" },
        .{ "Two-shot of Guard and Hero. The hero says \u{201C}Good evening.\u{201D}", "\"who\": \"Hero\", \"text\": \"Good evening.\", \"entity\": \"Hero\"" },
        .{ "Guard, medium. \"Nobody goes through,\" says the guard", "\"who\": \"Guard\", \"text\": \"Nobody goes through,\"" },
        .{ "Guard, medium. A voice behind the door: \"Let me in!\"", "\"who\": \"A voice behind the door\", \"text\": \"Let me in!\" }" },
        .{ "Guard, medium. \"Halt.\"", "\"who\": \"Guard\", \"text\": \"Halt.\"" },
    };
    for (cases) |case| {
        const text = try rows(arena, case[0]);
        if (std.mem.find(u8, text, case[1]) != null) continue;
        std.debug.print("{s}\n  wanted: {s}\n  made:   {s}\n", .{ case[0], case[1], text });
        return error.TestUnexpectedResult;
    }
}

test "words that make no shot are refused by what they say, and words that mean nothing are told" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("refused: there is no shot in these words", try rows(arena, " \n# nothing\n"));
    try testing.expectEqualStrings("refused: \"The sun goes down\" is no shot: say how much it shows and of whom (\"close on Guard\"), or begin the line with # when it is a note", try rows(arena, "The sun goes down"));
    const text = try rows(arena, "Orbit the Guard while thunder rolls, wide");
    try testing.expect(std.mem.endsWith(u8, text, "told 0: Orbit while thunder rolls\n"));
    var long: std.ArrayList(u8) = .empty;
    for (0..shot_words.max_shots + 1) |_| try long.appendSlice(arena, "Close on Guard\n");
    try testing.expectEqualStrings("refused: more than 200 shots", try rows(arena, long.items));
}

test "a hundred thousand odd letters are read without a fault" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var random: std.Random.DefaultPrng = .init(7);
    const parts = [_][]const u8{ "Guard", "over", "\"", "\u{201C}", "-", "4 s", "2.", ":", ";", "\n", "\u{2019}", "'", "s", "\xE2", "\xE2\x80", "Hero", "both", "says", "behind", "9999999999999999999999999999", ".", "(", "fade", "bars", "player s camera" };
    for (0..400) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var words: std.ArrayList(u8) = .empty;
        for (0..random.random().uintLessThan(usize, 60)) |_| {
            try words.appendSlice(arena, parts[random.random().uintLessThan(usize, parts.len)]);
            if (random.random().boolean()) try words.append(arena, ' ');
        }
        _ = try rows(arena, words.items);
    }
}
