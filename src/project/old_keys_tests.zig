//! An old key of `project.json`, with settings and renames made up here:
//! nothing real is renamed.
const std = @import("std");
const old_keys = @import("old_keys.zig");
const old_name = @import("../ecs/old_name.zig");
const manifest = @import("manifest.zig");
const formats = @import("formats.zig");
const project_mod = @import("project.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Pane = struct {
    full_screen: bool = false,
    size: [2]u32 = .{ 1280, 720 },
    pub const was = [_]old_keys.Was{.{ .key = "fullscreen", .now = "full_screen", .since = "1.2.0" }};
};
const Button = struct {
    does: []const u8 = "",
    pub const was = [_]old_keys.Was{.{ .key = "action", .now = "does", .since = "1.2.0" }};
};
const Made = struct {
    name: []const u8 = "",
    pane: ?Pane = null,
    buttons: []const Button = &.{},
    /// A key's own JSON, as `project.json` keeps some: nothing to look into.
    raw: ?std.json.Value = null,
    pub const was = [_]old_keys.Was{.{ .key = "window", .now = "pane", .since = "1.3.0" }};
};
const keys = old_keys.of(Made);

test "old_keys: a rename beside the new key is found wherever the settings hold it" {
    try expectEqual(@as(usize, 3), keys.len);
    for ([_][]const u8{ "window", "pane.fullscreen", "buttons[].action" }, [_][]const u8{ "pane", "full_screen", "does" }, keys) |path, now, key| {
        try expectEqualStrings(path, key.path);
        try expectEqualStrings(now, key.now);
    }
    // Nothing of the real file is renamed yet, and that costs nothing.
    try expectEqual(@as(usize, 0), manifest.renamed.len);
}

test "old_keys: each old key is named with its line, and only its own bytes are rewritten" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before =
        \\{
        \\  "name": "window",
        \\  "window": { "fullscreen": true,   "size": [640,360] },
        \\  "buttons": [
        \\    { "does": "jump" },
        \\    { "action": "window" }
        \\  ],
        \\  "raw": { "window": 1 }
        \\}
    ;
    const found = try old_keys.find(arena, keys, before);
    try expectEqual(@as(usize, 3), found.len);
    const said = [_][]const u8{
        "project.json's \"window\" is called \"pane\" since zigame 1.3.0",
        "project.json's \"pane.fullscreen\" is called \"pane.full_screen\" since zigame 1.2.0",
        "project.json's \"buttons[].action\" is called \"buttons[].does\" since zigame 1.2.0",
    };
    for (found, said, [_]usize{ 3, 3, 6 }) |one, sentence, line| {
        try expectEqualStrings(sentence, try std.fmt.allocPrint(arena, "{f}", .{one.use}));
        try expectEqual(line, one.line);
    }
    const now = try old_keys.rewrite(arena, keys, before);
    try expectEqualStrings(
        \\{
        \\  "name": "window",
        \\  "pane": { "full_screen": true,   "size": [640,360] },
        \\  "buttons": [
        \\    { "does": "jump" },
        \\    { "does": "window" }
        \\  ],
        \\  "raw": { "window": 1 }
        \\}
    , now);
    // Rewritten once: there is nothing left, and the same text is answered.
    try expectEqual(now.ptr, (try old_keys.rewrite(arena, keys, now)).ptr);
}

test "old_keys: where a file says both names the new one is kept, whichever comes first" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kept = [_][2][]const u8{
        .{ "{\"window\":{\"size\":[1,2]}, \"pane\":{\"size\":[3,4]}}", "{\"pane\":{\"size\":[3,4]}}" },
        .{ "{\"pane\":{\"size\":[3,4]}, \"window\":{\"size\":[1,2]}}", "{\"pane\":{\"size\":[3,4]}}" },
        .{ "{\"name\":\"a\", \"window\":{}, \"raw\":1, \"pane\":{}}", "{\"name\":\"a\", \"raw\":1, \"pane\":{}}" },
    };
    for (kept) |pair| {
        const now = try old_keys.rewrite(arena, keys, pair[0]);
        try expectEqualStrings(pair[1], now);
        const parsed = try std.json.parseFromSliceLeaky(Made, arena, now, .{});
        try expect(parsed.pane != null);
    }
}

/// A key with two old names, as after two renames.
const twice = [_]old_keys.OldKey{
    .{ .path = "window", .now = "pane", .since = "1.3.0" },
    .{ .path = "frame", .now = "pane", .since = "1.2.0" },
    .{ .path = "pane.wide", .now = "size", .since = "1.2.0" },
};

test "old_keys: of two old names of one key the newer counts, and the new one before both" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kept = [_][2][]const u8{
        .{ "{\"frame\":1, \"window\":2, \"pane\":3}", "{\"pane\":3}" },
        .{ "{\"frame\":1, \"window\":2, \"name\":\"a\", \"pane\":3}", "{\"name\":\"a\", \"pane\":3}" },
        .{ "{\"pane\":3, \"frame\":1, \"window\":2}", "{\"pane\":3}" },
        .{ "{\"frame\":1, \"pane\":3, \"window\":2}", "{\"pane\":3}" },
        .{ "{\"window\":2, \"frame\":1}", "{\"pane\":2}" },
        .{ "{\"frame\":1, \"window\":2}", "{\"pane\":2}" },
        .{ "{\"frame\":1, \"name\":\"a\", \"window\":{\"wide\":2}}", "{\"name\":\"a\", \"pane\":{\"size\":2}}" },
        // What an old one holds goes with it.
        .{ "{\"window\":{\"wide\":2}, \"frame\":{\"wide\":1}, \"name\":\"a\"}", "{\"pane\":{\"size\":2}, \"name\":\"a\"}" },
        // A key that only looks like one of them, by the dot in it.
        .{ "{\"pane.wide\":1, \"window\":{\"wide\":2}}", "{\"pane.wide\":1, \"pane\":{\"size\":2}}" },
    };
    for (kept) |pair| {
        const now = try old_keys.rewrite(arena, &twice, pair[0]);
        try expectEqualStrings(pair[1], now);
        try expectEqual(@as(usize, 0), (try old_keys.find(arena, &twice, now)).len);
        _ = try std.json.parseFromSliceLeaky(std.json.Value, arena, now, .{});
    }
}

test "old_keys: a key that is there twice stays as it is, and the others get their names" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kept = [_][2][]const u8{
        .{ "{\"//\":1, \"//\":2, \"window\":{\"fullscreen\":true}}", "{\"//\":1, \"//\":2, \"pane\":{\"full_screen\":true}}" },
        .{ "{\"window\":{\"//\":1, \"fullscreen\":true, \"//\":2}}", "{\"pane\":{\"//\":1, \"full_screen\":true, \"//\":2}}" },
        .{ "{\"window\":0, \"pane\":{\"fullscreen\":true}, \"window\":1}", "{\"window\":0, \"pane\":{\"full_screen\":true}, \"window\":1}" },
    };
    for (kept) |pair| {
        const now = try old_keys.rewrite(arena, keys, pair[0]);
        try expectEqualStrings(pair[1], now);
        const parsed = try std.json.parseFromSliceLeaky(Made, arena, now, .{ .ignore_unknown_fields = true });
        try expect(parsed.pane.?.full_screen);
        try expectEqual(now.ptr, (try old_keys.rewrite(arena, keys, now)).ptr);
    }
    // Nor does it stand in the way of an older name of the same key.
    try expectEqualStrings("{\"window\":1, \"pane\":3, \"window\":2}", try old_keys.rewrite(arena, &twice, "{\"window\":1, \"frame\":3, \"window\":2}"));
}

test "old_keys: what is no JSON, or not an object, is left as it is" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "", "{", "[\"window\"]", "\"window\"", "{\"window\":", "{\"window\" 1}" }) |text| {
        try expectEqualStrings(text, try old_keys.rewrite(arena, keys, text));
    }
}

/// `project.json` with two keys pretended to have been called something else.
const real_keys = [_]old_keys.OldKey{
    .{ .path = "title", .now = "name", .since = "1.2.0" },
    .{ .path = "window.wide", .now = "width", .since = "1.2.0" },
};

test "old_keys: a project that says an old key is opened, read and written as if it said the new one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const written = "{\n  \"title\": \"Old\",\n  \"window\": { \"wide\": 900, \"height\": 500 }\n}\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project.json", .data = written });

    // Without the rename it is a project with no name.
    {
        const bytes = try tmp.dir.readFileAlloc(std.testing.io, "project.json", allocator, .limited(4096));
        defer allocator.free(bytes);
        try std.testing.expectError(error.MissingField, manifest.parse(allocator, bytes));
    }
    manifest.pretend_renamed = &real_keys;
    defer manifest.pretend_renamed = &.{};
    var project = try project_mod.Project.open(allocator, root);
    defer project.deinit();
    try expectEqualStrings("Old", project.manifest().name);
    try expectEqual(@as(?u32, 900), project.manifest().window.?.width);

    const read = try project.readFile(allocator, "project.json", 4096);
    defer allocator.free(read);
    try expectEqualStrings("{\n  \"name\": \"Old\",\n  \"window\": { \"width\": 900, \"height\": 500 }\n}\n", read);
}
