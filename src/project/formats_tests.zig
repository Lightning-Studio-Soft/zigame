//! The numbers of zigame's file formats and the steps between them
//! (docs/PROJECT_FORMAT.md -> "Every file's number"), over made-up steps: no
//! release has one yet. `src/ops/old_files_tests.zig` puts every real reader
//! through one.
const std = @import("std");
const museum = @import("museum");
const museum_paths = @import("museum_paths");
const formats = @import("formats.zig");
const json_rewrite = @import("../util/json_rewrite.zig");
const folder_walk = @import("../util/folder_walk.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const expectError = testing.expectError;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

/// 1.2.0 called a line's `text` its `line`; 1.3.0 keeps the credits in a list
/// of their own.
pub const made_up = [_]formats.Step{
    .{ .which = .credits, .since = "1.2.0", .what = "a credit's name is its title", .run = nameToTitle },
    .{ .which = .scene, .since = "1.2.0", .what = "a scene's things are its entities", .run = thingsToEntities },
    .{ .which = .credits, .since = "1.3.0", .what = "the credits say who counted them", .run = countCredits },
};

fn nameToTitle(arena: Allocator, file: *Value) error{OutOfMemory}!void {
    const list = file.object.get("credits") orelse return;
    if (list != .array) return;
    for (list.array.items) |*entry| {
        if (entry.* != .object) continue;
        const moved = entry.object.fetchOrderedRemove("name") orelse continue;
        try entry.object.put(arena, "title", moved.value);
    }
}

fn thingsToEntities(arena: Allocator, file: *Value) error{OutOfMemory}!void {
    const moved = file.object.fetchOrderedRemove("things") orelse return;
    try file.object.put(arena, "entities", moved.value);
}

fn countCredits(arena: Allocator, file: *Value) error{OutOfMemory}!void {
    const list = file.object.get("credits") orelse return;
    if (list != .array) return;
    try file.object.put(arena, "count", .{ .integer = @intCast(list.array.items.len) });
}

fn parse(arena: Allocator, bytes: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .parse_numbers = false });
}

/// `bytes`, a file of `which`, as this zigame reads it.
fn read(arena: Allocator, which: formats.Which, bytes: []const u8) ![]const u8 {
    return json_rewrite.encode(arena, try formats.today(arena, which, try parse(arena, bytes)));
}

test "formats: a number is one and one more for each step, and nothing written today says a number 1.0.0 did not" {
    for (formats.table) |format| {
        // A recording may hold the game's actions since 1.1.0, and says 1 without them (`replay.zig`).
        if (format.which == .replay) continue;
        try expectEqual(@as(u32, 1), formats.released(format.which));
        try expectEqual(if (format.says == .from_two) null else @as(?u32, 1), formats.said(format.which));
    }
    try expectEqual(@as(u32, 2), formats.released(.replay));
    // It only adds: no project has a file to look for.
    try expect(formats.none());
    const before = formats.pretend(&made_up);
    defer _ = formats.pretend(before);
    try expectEqual(@as(u32, 3), formats.number(.credits));
    try expectEqual(@as(?u32, 3), formats.said(.credits));
    try expectEqual(@as(u32, 2), formats.number(.scene));
    try expectEqual(@as(u32, 1), formats.number(.strings));
    try expectEqual(@as(?u32, null), formats.said(.strings));
}

test "formats: a file is read through every step it is behind, and one at today's number is left as it is" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = formats.pretend(&made_up);
    defer _ = formats.pretend(before);
    const brought =
        \\{
        \\  "credits": [
        \\    {
        \\      "path": "assets/tree.glb",
        \\      "title": "Tree"
        \\    }
        \\  ],
        \\  "count": 1
        \\}
        \\
    ;
    // The first number says nothing; the second has had the first step.
    try expectEqualStrings(brought, try read(arena, .credits, "{\"credits\":[{\"path\":\"assets/tree.glb\",\"name\":\"Tree\"}]}"));
    try expectEqualStrings(brought, try read(arena, .credits, "{\"zigame_credits\":2,\"credits\":[{\"path\":\"assets/tree.glb\",\"title\":\"Tree\"}]}"));
    // A step the file has had is not run again: this one never counted.
    try expectEqualStrings("{\n  \"credits\": []\n}\n", try read(arena, .credits, "{\"zigame_credits\":3,\"credits\":[]}"));
    // A format that always said its number says today's.
    try expectEqualStrings("{\n  \"zigame_scene\": 2,\n  \"entities\": []\n}\n", try read(arena, .scene, "{\"zigame_scene\":1,\"things\":[]}"));
}

test "formats: reading an older file changes nothing of the one it was read from" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = formats.pretend(&made_up);
    defer _ = formats.pretend(before);
    const file = try parse(arena, "{\"credits\":[{\"path\":\"a\",\"name\":\"Tree\"}]}");
    const was = try json_rewrite.encode(arena, file);
    _ = try formats.today(arena, .credits, file);
    try expectEqualStrings(was, try json_rewrite.encode(arena, file));
}

test "formats: a newer number, and a file without the number its format always says, are refused in words" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [256]u8 = undefined;

    const newer = try parse(arena, "{\"zigame_scene\":3,\"entities\":[]}");
    try expectError(error.NewerFile, formats.today(arena, .scene, newer));
    try expectEqualStrings(
        "a newer zigame wrote this scene (its zigame_scene is 3, and this one reads up to 1): open it with that zigame, or update this one",
        formats.why(&buffer, .scene, newer, error.NewerFile),
    );
    try expectError(error.NewerFile, formats.today(arena, .prompts, try parse(arena, "{\"zigame_prompts\":2}")));
    try expectError(error.NewerFile, formats.text(arena, .prompts, "{\"zigame_prompts\":2}"));
    // A number no `i64` holds is some newer zigame's too.
    try expectError(error.NewerFile, formats.today(arena, .save, try parse(arena, "{\"zigame_save\":99999999999999999999}")));

    for ([_][]const u8{ "{}", "{\"zigame_save\":0}", "{\"zigame_save\":-3}", "{\"zigame_save\":-99999999999999999999}", "{\"zigame_save\":1.5}", "{\"zigame_save\":\"1\"}" }) |bytes| {
        const file = try parse(arena, bytes);
        try expectError(error.NoNumber, formats.today(arena, .save, file));
        try expectEqualStrings("not a saved game: it has no \"zigame_save\" number (this zigame writes 1)", formats.why(&buffer, .save, file, error.NoNumber));
    }
    // What is not an object is its reader's to refuse.
    try expect((try formats.today(arena, .save, .{ .integer = 4 })) == .integer);
    try expectEqualStrings("[1, 2", try formats.text(arena, .prompts, "[1, 2"));
}

test "formats: a file read as text is itself until a step changes it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prompts = "{\"prompts\":[\"Add a river\"]}";
    try expect((try formats.text(arena, .prompts, prompts)).ptr == prompts.ptr);
    const before = formats.pretend(&made_up);
    defer _ = formats.pretend(before);
    try expect((try formats.text(arena, .prompts, prompts)).ptr == prompts.ptr);
    try expectEqualStrings(
        "{\n  \"credits\": [\n    {\n      \"title\": \"Tree\"\n    }\n  ],\n  \"count\": 1\n}\n",
        try formats.text(arena, .credits, "{\"credits\":[{\"name\":\"Tree\"}]}"),
    );
}

test "formats: a writer that has no word for the number gets it written first, once its files say one" {
    const cases = [_][2][]const u8{
        .{ "{\n  \"credits\": []\n}\n", "{\n  \"zigame_credits\": 3,\n  \"credits\": []\n}\n" },
        .{ "{\"credits\": []}", "{\"zigame_credits\": 3, \"credits\": []}" },
        .{ "{}\n", "{\n  \"zigame_credits\": 3\n}\n" },
        .{ "{\n}\n", "{\n  \"zigame_credits\": 3\n}\n" },
    };
    for (cases) |case| {
        const plain = try formats.stamp(testing.allocator, .credits, try testing.allocator.dupe(u8, case[0]));
        defer testing.allocator.free(plain);
        try expectEqualStrings(case[0], plain);
        const before = formats.pretend(&made_up);
        defer _ = formats.pretend(before);
        const stamped = try formats.stamp(testing.allocator, .credits, try testing.allocator.dupe(u8, case[0]));
        defer testing.allocator.free(stamped);
        try expectEqualStrings(case[1], stamped);
    }
}

test "formats: a file nested deeper than any zigame writes is read without going down it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = formats.pretend(&made_up);
    defer _ = formats.pretend(before);
    const deep = 200_000;
    const bytes = try std.mem.concat(arena, u8, &.{ "{\"credits\":[],\"x\":", &@as([deep]u8, @splat('[')), &@as([deep]u8, @splat(']')), "}" });
    const file = try parse(arena, bytes);
    const read_now = try formats.today(arena, .credits, file);
    try expectEqual(@as(i64, 0), read_now.object.get("count").?.integer);
    // Its text is not written anew: the reader of the text refuses it.
    try expect((try formats.text(arena, .credits, bytes)).ptr == bytes.ptr);
}

test "formats: what a project keeps where" {
    const Case = struct { []const u8, ?formats.Which };
    for ([_]Case{
        .{ "project.json", .project },
        .{ "scenes/main.json", .scene },
        .{ "scenes/act one/cave.json", .scene },
        .{ "ui/title.json", .scene },
        .{ "prefabs/crate.json", .scene },
        .{ "saves/progress.json", .progress },
        .{ "saves/slot1.json", .save },
        .{ "snapshots/boss.json", .snapshot },
        .{ "replays/run.replay", .replay },
        .{ "play.replay", .replay },
        .{ "bench/baseline.json", .baseline },
        .{ "strings.json", .strings },
        .{ "strings.de.json", .strings },
        .{ "strings.zh-Hans.json", .strings },
        .{ "packages/coins/strings.de.json", .strings },
        .{ "assets/hero.states.json", .machine },
        .{ "assets/models/tree.glb.import.json", .import_settings },
        .{ "assets/blip.wav.recipe.json", .recipe },
        .{ "assets/materials/gold.json", .material },
        .{ "effects/fire.effect.json", .effect },
        .{ "effects/traps/spikes.effect.json", .effect },
        .{ "art/hero.blend.export.json", .art_export },
        .{ "art/tripo/budget.json", .tripo_budget },
        .{ "art/tripo/lantern/job.json", .tripo_job },
        .{ "packages/coins/package.json", .package },
        .{ "packages/coins/scenes/shop.json", .scene },
        .{ "packages/coins/credits.json", .credits },
        // Not zigame's own.
        .{ "scripts/coin.lua", null },
        .{ "notes.json", null },
        .{ "art/hero.json", null },
        .{ "assets/tree.glb", null },
        .{ "effects/fire.png", null },
        .{ "scenes/.json", null },
        .{ "strings..json", null },
        .{ "strings.old/notes.json", null },
        .{ "packages/coins", null },
        .{ "", null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try expectEqual(case[1], formats.whichAt(case[0]));
    }
}

test "formats: every file of 1.0.0's games is known, and says the first number" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const root = std.fs.path.dirname(museum_paths.games_file).?;
    var seen: std.EnumSet(formats.Which) = .empty;
    for (museum.games) |game| {
        const folder = try std.fs.path.join(testing.allocator, &.{ root, game.version, game.name });
        defer testing.allocator.free(folder);
        var dir = try std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(testing.allocator);
        defer folder_walk.end(&walker, io);
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();
            const path = try arena.dupe(u8, entry.path);
            std.mem.replaceScalar(u8, path, '\\', '/');
            errdefer std.debug.print("{s}/{s}\n", .{ game.name, path });
            const which = formats.whichAt(path) orelse {
                // An artist's own notes, for the script that makes the model.
                try expect(!std.mem.endsWith(u8, path, ".json") or std.mem.startsWith(u8, path, "art/"));
                continue;
            };
            seen.insert(which);
            if (which == .replay) continue;
            const bytes = try dir.readFileAlloc(io, entry.path, arena, .limited(8 << 20));
            const file = try parse(arena, bytes);
            try expectEqual(@as(u32, 1), try formats.numberIn(which, file));
        }
    }
    // The rest are in `tests/museum/files/`; state machines came with 1.1.
    for ([_]formats.Which{ .project, .scene, .replay, .strings, .prompts, .credits, .material, .moves, .generator, .tiles, .edits, .recipe, .art_export, .package }) |which| {
        errdefer std.debug.print("no game of 1.0.0's has {s}\n", .{formats.formatOf(which).one});
        try expect(seen.contains(which));
    }
}
