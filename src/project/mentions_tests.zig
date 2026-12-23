//! `mentions.zig`: a name is found wherever a file of the project says it, and
//! only where it is said.
const std = @import("std");
const mentions = @import("mentions.zig");

const testing = std.testing;

const paths = [_][]const u8{
    "assets/Boss.glb",
    "assets/kit/part 1.glb",
    "assets/kit/part 11.glb",
    "assets/map.png",
    "assets/faces/01.png",
    "assets/music/thème.ogg",
};

/// Who speaks of each of `paths` when a file called `name` has `text` in it.
fn found(arena: std.mem.Allocator, name: []const u8, text: []const u8) ![]const ?mentions.Mention {
    return foundBy(arena, name, text, .spoken_of);
}

fn foundBy(arena: std.mem.Allocator, name: []const u8, text: []const u8, how: mentions.How) ![]const ?mentions.Mention {
    return foundReading(mentions.chunk_bytes, arena, name, text, how);
}

fn foundReading(at_once: usize, arena: std.mem.Allocator, name: []const u8, text: []const u8, how: mentions.How) ![]const ?mentions.Mention {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    if (std.fs.path.dirnamePosix(name)) |folder| try tmp.dir.createDirPath(testing.io, folder);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text });
    return mentions.findReading(at_once, arena, testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", arena), &.{}, &paths, how);
}

test "mentions: whoever asks for names gets no words, and no file of the same name in another folder" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The line `part 11.glb` is named on; none where it is not.
    const cases = [_]struct { text: []const u8, line: ?u32 = null }{
        .{ .text = "part 11.glb", .line = 1 },
        .{ .text = "a\n\n\"PART 11.glb\"", .line = 3 },
        .{ .text = "a\r\nkit/part 11.glb", .line = 2 },
        .{ .text = "./assets/kit/part 11.glb", .line = 1 },
        .{ .text = "assets\\\\kit\\\\part 11.glb", .line = 1 },
        .{ .text = "../kit/part 11.glb", .line = 1 },
        // A folder that is put in as the game runs.
        .{ .text = "%s/part 11.glb %02d/part 11.glb", .line = 1 },
        .{ .text = "{folder}/part 11.glb", .line = 1 },
        .{ .text = "folder .. \"/part 11.glb\"", .line = 1 },
        .{ .text = "x/part 11.glb\nx/kit/part 11.glb\nmykit/part 11.glb\nkit/part 11.glb", .line = 4 },
        .{ .text = "other/part 11.glb, x/kit/part 11.glb and assets/kit2/part 11.glb" },
        // A package has assets of its own.
        .{ .text = "packages/x/assets/kit/part 11.glb\nmy/assets/kit/part 11.glb", .line = 2 },
        .{ .text = "part 11, part 11.png and part 111.glb" },
    };
    for (&cases) |*case| {
        errdefer std.debug.print("in \"{s}\"\n", .{case.text});
        const said = (try foundBy(arena, "notes.txt", case.text, .named))[2];
        try testing.expectEqual(case.line, if (said) |mention| mention.line else null);
    }
    // One without an ending is a word like another, until its folder is there.
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    for ([_]struct { []const u8, bool }{ .{ "the license of it", false }, .{ "see assets/kit/license", true } }) |case| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = case[0] });
        const said = try mentions.find(arena, testing.io, root, &.{}, &.{"assets/kit/LICENSE"}, .named);
        try testing.expectEqual(case[1], said[0] != null);
    }
}

test "mentions: by name in any folder and any letters, or by the name without its ending as a word of its own" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Which of `paths`, and what it is called there.
    const cases = [_]struct { text: []const u8, place: ?usize = null, word: []const u8 = "" }{
        .{ .text = "see assets/Boss.glb.", .place = 0, .word = "Boss.glb" },
        .{ .text = "BOSS.GLB", .place = 0, .word = "Boss.glb" },
        .{ .text = "x,boss,3", .place = 0, .word = "Boss" },
        .{ .text = "the boss. He is big", .place = 0, .word = "Boss" },
        .{ .text = "boss.hp = 3", .place = 0, .word = "Boss" },
        .{ .text = "boss.png, bosses, miniboss, boss_2, big-boss and boss-2.glb" },
        .{ .text = "\"part 11.glb\"", .place = 2, .word = "part 11.glb" },
        .{ .text = "part 1.glb", .place = 1, .word = "part 1.glb" },
        // Too short to be looked for without its ending.
        .{ .text = "the map, and 01" },
        .{ .text = "map.png", .place = 3, .word = "map.png" },
        .{ .text = "faces/01.png", .place = 4, .word = "01.png" },
        .{ .text = "le thème", .place = 5, .word = "thème" },
        .{ .text = "bos" },
        .{ .text = "" },
    };
    for (&cases) |*case| {
        errdefer std.debug.print("in \"{s}\"\n", .{case.text});
        for (try found(arena, "design/notes.txt", case.text), 0..) |mention, place| {
            errdefer std.debug.print("of {s}\n", .{paths[place]});
            try testing.expectEqual(case.place == place, mention != null);
            const said = mention orelse continue;
            try testing.expectEqualStrings("design/notes.txt", said.file);
            try testing.expectEqualStrings(case.word, said.word.?);
        }
    }
}

test "mentions: what only lists the files there are speaks of none, nor does what is no part of the project" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "credits.json",          "CREDITS.md",              "assets/Boss.glb.import.json", "assets/hop.wav.recipe.json", "replays/a.replay.perf.json",
        ".zigame/log.txt",       ".git/index",              "dist/game/notes.txt",         "assets/other.png",           "art/boss.blend",
        "scripts/.zigame/a.txt", "art/tripo/boss/job.json",
    }) |name| {
        errdefer std.debug.print("in {s}\n", .{name});
        for (try found(arena, name, "Boss.glb map.png")) |mention| try testing.expectEqual(null, mention);
    }
    // The same words where they are somebody's.
    for ([_][]const u8{ "assets/credits.json", "scripts/dist/a.txt", ".github/notes.md", "assets/notes", "data/table.bin", "art/tripo/boss/notes.md" }) |name| {
        errdefer std.debug.print("in {s}\n", .{name});
        const said = try found(arena, name, "\x00Boss.glb\x00map.png");
        try testing.expectEqualStrings(name, said[0].?.file);
        try testing.expectEqualStrings("map.png", said[3].?.word.?);
        try testing.expectEqual(null, said[1]);
    }
}

test "mentions: a file that has its own name in it speaks of the others alone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "scripts");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "scripts/coin.lua", .data = "-- coin.lua: spins\n-- purse.lua counts them\n" });
    const scripts = [_][]const u8{ "scripts/coin.lua", "scripts/purse.lua" };
    const said = try mentions.find(arena, testing.io, root, &.{}, &scripts, .named);
    try testing.expectEqual(null, said[0]);
    try testing.expectEqual(2, said[1].?.line);
}

test "mentions: a scene that is open is read as it is, and its file besides only when it counts too" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "scenes");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "scenes/main.json", .data = "Boss.glb" });
    for ([_]bool{ false, true }) |saved_too| {
        const open = [_]mentions.Open{
            .{ .path = "scenes/main.json", .text = "a\nMAP.png", .saved_too = saved_too },
            .{ .path = "", .text = "part 11.glb", .saved_too = saved_too },
        };
        const said = try mentions.find(arena, testing.io, root, &open, &paths, .named);
        try testing.expectEqual(saved_too, said[0] != null);
        try testing.expectEqualStrings("scenes/main.json", said[3].?.file);
        try testing.expectEqual(2, said[3].?.line);
        try testing.expectEqualStrings("the open scene", said[2].?.file);
    }
}

test "mentions: the agent guide is a person's outside of the engine's own part" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ours = "<!-- zigame:guide engine=1.0.0 digest=1f | -->\nassets/Boss.glb\n<!-- /zigame:guide -->\n";
    for ([_][]const u8{ "AGENTS.md", ".claude/CLAUDE.md" }) |name| {
        try testing.expectEqual(null, (try found(arena, name, ours))[0]);
        try testing.expectEqualStrings("Boss.glb", (try found(arena, name, "# Mine\n" ++ ours ++ "Keep boss.glb.\n"))[0].?.word.?);
        try testing.expectEqualStrings("Boss.glb", (try found(arena, name, "Keep boss.glb.\n" ++ ours))[0].?.word.?);
    }
    try testing.expectEqualStrings("Boss.glb", (try found(arena, "docs/AGENTS.md", ours))[0].?.word.?);
}

test "mentions: a name across two parts of a long file is found, at every place it can be cut" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Small parts: a search of a megabyte for each place takes minutes.
    const part = 4096;
    const long = try arena.alloc(u8, 2 * part + 100);
    for (0..40) |step| {
        @memset(long, ' ');
        const at = part + step;
        @memcpy(long[at..][0..11], "part 11.glb");
        // Whole, and as the end of another word.
        try testing.expectEqualStrings("part 11.glb", (try foundReading(part, arena, "notes.txt", long, .spoken_of))[2].?.word.?);
        long[at - 1] = 'x';
        try testing.expectEqual(null, (try foundReading(part, arena, "notes.txt", long, .spoken_of))[2]);
        // The folder it is in, and the lines before it.
        for ([_]u32{ 10, part / 2, part - 60 }) |end| long[end] = '\n';
        @memcpy(long[at - 6 ..][0..6], "other/");
        try testing.expectEqual(null, (try foundReading(part, arena, "notes.txt", long, .named))[2]);
        @memcpy(long[at - 11 ..][0..11], "assets/kit/");
        try testing.expectEqual(4, (try foundReading(part, arena, "notes.txt", long, .named))[2].?.line);
    }
    // And once in a part as large as they are.
    const longer = try arena.alloc(u8, mentions.chunk_bytes + 100);
    @memset(longer, ' ');
    @memcpy(longer[mentions.chunk_bytes + 15 ..][0..11], "part 11.glb");
    try testing.expectEqualStrings("part 11.glb", (try found(arena, "notes.txt", longer))[2].?.word.?);
}

test "mentions: a file that cannot be read may speak of any" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "map.png" });
    // A link to a file is that file; one to a folder is not followed.
    try tmp.dir.symLink(testing.io, "notes.txt", "same.txt", .{});
    try testing.expectEqual(null, (try mentions.find(arena, testing.io, root, &.{}, &paths, .spoken_of))[0]);
    try tmp.dir.symLink(testing.io, ".", "round", .{});
    const said = try mentions.find(arena, testing.io, root, &.{}, &paths, .spoken_of);
    try testing.expectEqualStrings("map.png", said[3].?.word.?);
    try testing.expectEqualStrings("round", said[0].?.file);
    try testing.expectEqual(null, said[0].?.word);
    try testing.expectEqual(0, (try mentions.find(arena, testing.io, root, &.{}, &.{}, .spoken_of)).len);
    const gone = try mentions.find(arena, testing.io, try std.fs.path.join(arena, &.{ root, "gone" }), &.{}, &paths, .spoken_of);
    try testing.expectEqual(null, gone[3].?.word);
}
