//! **`/help <words>` and `zigame features` answer what the agent answers**: every
//! question of `asked.zig` finds its row here too, with no agent and nothing of
//! the API in the way.
const std = @import("std");
const about = @import("about.zig");
const asked = @import("asked.zig");
const facts = @import("../project/facts.zig");
const features = @import("../project/features.zig");
const help = @import("help.zig");

const testing = std.testing;
const expect = testing.expect;

fn keyOf(row: anytype) []const u8 {
    return switch (row.entry.source) {
        .feature => |feature| feature.key,
        .fact => |fact| fact.key,
        else => "",
    };
}

test "help: what people ask of zigame has its row among the three a person is shown" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const list: about.List = try .build(arena);
    var missed: usize = 0;
    for (asked.all) |question| {
        const found = try help.find(arena, &list, question.asks);
        const wants_everything = std.mem.eql(u8, question.rows[0], asked.overview);
        const answered = if (wants_everything or found.everything) wants_everything == found.everything else for (question.rows) |wanted| {
            for (found.rows) |row| {
                if (std.mem.eql(u8, keyOf(row), wanted)) break;
            } else break false;
        } else true;
        if (answered) continue;
        missed += 1;
        std.debug.print("\"{s}\" wants {s}; got", .{ question.asks, question.rows[0] });
        for (found.rows) |row| std.debug.print(" [{s}]", .{keyOf(row)});
        std.debug.print("\n", .{});
    }
    if (missed != 0) std.debug.print("{d} of {d} questions miss their row\n", .{ missed, asked.all.len });
    try testing.expectEqual(@as(usize, 0), missed);
}

test "help: an answer begins with what was asked for, which is where its link leads" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const list: about.List = try .build(arena);
    var wrong: usize = 0;
    for ([_][2][]const u8{
        // Whoever has a model is never sent to a service that costs money.
        .{ "use my own 3d model", "import" },
        .{ "I already have a 3d model", "import" },
        .{ "how do I add my own model", "import" },
        .{ "put my own 3d character in the game", "import" },
        .{ "can I use my own character", "import" },
        .{ "import a blender file", "import" },
        // Whoever has a picture is.
        .{ "make a model from a photo", "tripo" },
        .{ "make a model from my own picture", "tripo" },
        .{ "turn my drawing into a model", "tripo" },
        .{ "how do I get 3D models", "blender" },
        .{ "do I need an api key", "agents" },
        .{ "how do I change the model", "agent" },
        .{ "is my code sent anywhere", "internet" },
        .{ "is my game sent to anybody", "internet" },
        .{ "turn off the tips", "appearance" },
        .{ "make the editor text bigger", "appearance" },
        .{ "add a jump sound", "sounds" },
        .{ "a hero who jumps", "character" },
        .{ "how do I play my game", "play" },
        .{ "how do I pause the game", "play" },
        .{ "make a pause menu", "screens" },
        // Slower because somebody wants it so, or because something is wrong.
        .{ "make the game slower", "play" },
        .{ "how do I slow it down", "play" },
        .{ "please slow the game down", "play" },
        .{ "make it a bit slower", "play" },
        .{ "it is too fast, make it slower", "play" },
        .{ "the game got slower", "performance" },
        .{ "why does it slow down", "performance" },
        // Whatever somebody blames, why the game is slow is what they ask.
        .{ "rain makes my game slow", "performance" },
        .{ "shadows make my game slow", "performance" },
        .{ "the crowd makes it lag", "performance" },
        .{ "since the storm the game stutters", "performance" },
        .{ "the game is slow when it rains", "performance" },
        .{ "rain causes lag", "performance" },
        .{ "fps drops in the rain", "performance" },
        .{ "the game freezes when a zombie spawns", "performance" },
        // A slow thing is a question about the thing.
        .{ "make my car slower", "vehicles" },
        .{ "the car in my game is too slow", "vehicles" },
        .{ "make the rain slower", "weather" },
        .{ "slow rain", "weather" },
        .{ "the rain in my game is too slow", "weather" },
        .{ "how do I make it rain", "weather" },
        .{ "how do I make the wolves slower", "performance" },
        .{ "put it on itch.io", "itch" },
    }) |pair| {
        const found = try help.find(arena, &list, pair[0]);
        const first = if (found.rows.len > 0) keyOf(found.rows[0]) else "nothing";
        if (std.mem.eql(u8, first, pair[1])) continue;
        wrong += 1;
        std.debug.print("\"{s}\" wants {s} first; got {s}\n", .{ pair[0], pair[1], first });
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

fn answerOf(asks: []const u8, here: about.Here) ![]u8 {
    return help.answer(testing.allocator, .terminal, asks, here);
}

fn noTripo(_: ?*anyopaque, _: std.mem.Allocator, need: features.Need) ?features.Need.Look {
    return if (need == .tripo) .{ .is_here = false } else null;
}

/// A computer with nothing on it.
fn nothingHere(_: ?*anyopaque, _: std.mem.Allocator, need: features.Need) ?features.Need.Look {
    return switch (need) {
        .agent, .claude_code, .web_space => null,
        .git, .blender, .tripo, .certificate, .itch, .ffmpeg => .{ .is_here = false },
    };
}

test "help: an answer says where to click, what it needs and what is missing here, then the next best in a line each" {
    const text = try answerOf("photo to 3d?", .{ .look = &noTripo });
    defer testing.allocator.free(text);
    errdefer std.debug.print("{s}\n", .{text});
    const tripo = features.find("tripo").?;
    try expect(std.mem.startsWith(u8, text, tripo.name));
    try expect(std.mem.indexOf(u8, text, tripo.how) != null);
    try expect(std.mem.indexOf(u8, text, "On this computer: no Tripo key yet (Settings → Art tools).") != null);
    try expect(std.mem.indexOf(u8, text, "\nAlso:\n- ") != null);
    // Where to read on is for an agent.
    for ([_][]const u8{ ".zigame/docs", ".zigame/recipes" }) |place| try expect(std.mem.indexOf(u8, text, place) == null);
}

test "help: somebody without an agent or without git hears that a thing needs one where they ask for it" {
    const allocator = testing.allocator;
    for ([_][2][]const u8{
        .{ "make a game from my idea", "an agent of your own: Claude Code, Codex (a free ChatGPT account will do) or Antigravity CLI (a free Google account will do), or Gemini CLI with a paid API key; its maker sets the price." },
        .{ "a car i can drive", "an agent of your own: Claude Code, " },
        .{ "several agents at once", "Claude Code as the agent." },
        .{ "several agents at once", "Git, a free program (git-scm.com). On this computer: no git, so no Undo and no history yet." },
        .{ "undo", "On this computer: no git, so no Undo and no history yet." },
    }) |row| for ([_]help.Door{ .chat, .terminal }) |door| {
        const text = try help.answer(allocator, door, row[0], .{ .look = &nothingHere });
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, row[1]) != null) continue;
        std.debug.print("\"{s}\" is not told \"{s}\":\n{s}\n", .{ row[0], row[1], text });
        return error.NotSaid;
    };
}

test "help: in the chat the same answer is Markdown, with a title, a line for each thing to know, and what is typed as code" {
    const allocator = testing.allocator;
    const text = try help.answer(allocator, .chat, "photo to 3d?", .{ .look = &noTripo });
    defer allocator.free(text);
    errdefer std.debug.print("{s}\n", .{text});
    try expect(std.mem.startsWith(u8, text, "### "));
    try expect(std.mem.startsWith(u8, text[4..], features.find("tripo").?.name));
    for ([_][]const u8{ "\n- **Where:** ", "\n- **Needs:** ", "On this computer: no Tripo key yet", "\n- **Say:** ", "\nAlso:\n- **" }) |part| try expect(std.mem.indexOf(u8, text, part) != null);

    const record = try help.answer(allocator, .chat, "trailer", .{});
    defer allocator.free(record);
    try expect(std.mem.indexOf(u8, record, "`.zigame/videos`") != null);

    const everything = try help.answer(allocator, .chat, "what can it do", .{});
    defer allocator.free(everything);
    for (std.enums.values(features.Area)) |area| try expect(std.mem.indexOf(u8, everything, area.title()) != null);
    // A path the chat opens on a click.
    try expect(std.mem.endsWith(u8, everything, "All of them: `.zigame/docs/FEATURES.md`\n"));
}

test "help: a slip of the finger is read right, what zigame has not is said, and everything is one answer" {
    const misspelt = try answerOf("/publsih", .{});
    defer testing.allocator.free(misspelt);
    try expect(std.mem.startsWith(u8, misspelt, "(Read \"publsih\" as \"publish\".)\n"));
    try expect(std.mem.indexOf(u8, misspelt, features.find("publish").?.how) != null);

    const nothing = try answerOf("xylophone", .{});
    defer testing.allocator.free(nothing);
    try testing.expectEqualStrings("Nothing here is about \"xylophone\". Try another word for it, or zigame features for everything.\n", nothing);
    const in_the_chat = try help.answer(testing.allocator, .chat, "xylophone", .{});
    defer testing.allocator.free(in_the_chat);
    try testing.expectEqualStrings("Nothing here is about \"xylophone\". Try another word for it, or ask your agent.\n", in_the_chat);

    const everything = try answerOf("what can it do", .{});
    defer testing.allocator.free(everything);
    for (std.enums.values(features.Area)) |area| try expect(std.mem.indexOf(u8, everything, area.title()) != null);
}

test "help: whoever says that something is wrong hears how to find out, and what to do when it is zigame itself" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const list: about.List = try .build(arena);
    for ([_][3][]const u8{
        .{ "it does not work", "faults", "trouble" },
        .{ "it doesn't work", "faults", "trouble" },
        .{ "nothing happens", "faults", "trouble" },
        .{ "something is wrong", "faults", "trouble" },
        .{ "zigame does not start", "trouble", "faults" },
        .{ "the editor is broken", "trouble", "faults" },
    }) |row| {
        errdefer std.debug.print("\"{s}\"\n", .{row[0]});
        const found = try help.find(arena, &list, row[0]);
        try expect(!found.everything);
        try testing.expectEqual(@as(usize, 2), found.rows.len);
        for (found.rows, row[1..]) |hit, wanted| try testing.expectEqualStrings(wanted, keyOf(hit));
    }
    // What is named is looked up: a door has a row of its own.
    try testing.expectEqualStrings("behaviours", keyOf((try help.find(arena, &list, "the door does not open")).rows[0]));
    for ([_]help.Door{ .chat, .terminal }) |door| {
        const text = try help.answer(testing.allocator, door, "it does not work", .{});
        defer testing.allocator.free(text);
        for ([_][]const u8{ features.find("faults").?.name, facts.find("trouble").?.name }) |name| try expect(std.mem.indexOf(u8, text, name) != null);
    }
}

test "help: a real word is never read as another one" {
    for ([_][]const u8{ "crouch", "stream", "streaming", "plane", "flight", "monkey", "stats", "reply", "movies" }) |word| {
        const text = try answerOf(word, .{});
        defer testing.allocator.free(text);
        errdefer std.debug.print("{s}\n", .{text});
        try expect(!std.mem.startsWith(u8, text, "(Read "));
    }
}

test "help: a row with words for less than half of a question is called the nearest, not the answer" {
    for ([_][]const u8{ "let twitch chat control the game", "translate this letter to my landlord", "convert a word document to pdf" }) |asks| {
        const text = try answerOf(asks, .{});
        defer testing.allocator.free(text);
        errdefer std.debug.print("{s}\n", .{text});
        try expect(std.mem.startsWith(u8, text, "Nothing here is quite \""));
    }
}

test "help: the name of another game after \"like\" is not missed, and what stands beside it is found" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const list: about.List = try .build(arena_state.allocator());
    for ([_][2][]const u8{
        .{ "can i make a game like zelda", "describe" },
        .{ "make something like the pokemon games", "describe" },
        .{ "a racing game like gran turismo", "vehicles" },
        // A name the rows have is what is meant.
        .{ "a game like minecraft", "planets" },
        .{ "is it like godot", "other_engines" },
    }) |pair| {
        errdefer std.debug.print("\"{s}\"\n", .{pair[0]});
        const found = try help.find(arena_state.allocator(), &list, pair[0]);
        try expect(found.rows.len != 0);
        try testing.expectEqualStrings(pair[1], keyOf(found.rows[0]));
        try testing.expectEqual(@as(f32, 1), found.rows[0].covered);
    }
    // Without the "like" nothing says that it is a game.
    try expect((try help.find(arena_state.allocator(), &list, "xylophone")).rows.len == 0);
}

test "help: a word of a web address finds nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const list: about.List = try .build(arena_state.allocator());
    // The page for faults and wishes is at github.com/Lightning-Studio-Soft.
    const found = try help.find(arena_state.allocator(), &list, "what about lightning");
    try expect(found.rows.len != 0);
    for (found.rows) |row| for ([_][]const u8{ "report", "trouble" }) |key| try expect(!std.mem.eql(u8, keyOf(row), key));
}

test "help: the whole list names every feature under its area, and every question under theirs" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try help.writeAll(&out.writer);
    var at: usize = 0;
    for (std.enums.values(features.Area)) |area| {
        at = std.mem.indexOfPos(u8, out.written(), at, area.title()) orelse return error.AreaMissing;
        for (features.all) |*feature| {
            if (feature.area == area) at = std.mem.indexOfPos(u8, out.written(), at, feature.name) orelse return error.FeatureMissing;
        }
    }
    for (facts.all) |*fact| at = std.mem.indexOfPos(u8, out.written(), at, fact.name) orelse return error.FactMissing;
}
