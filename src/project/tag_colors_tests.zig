//! The tag-colour model (`tag_colors.zig`): the palette, the automatic colour
//! a tag gets from its name, the lenient read, the strict patch and what
//! `check` is told about a bad entry.
const std = @import("std");
const tag_colors = @import("tag_colors.zig");
const json_patch = @import("json_patch.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// `project.json`'s `editor` block from a whole manifest, parsed into `arena`.
fn editorOf(arena: std.mem.Allocator, manifest: []const u8) !?std.json.Value {
    const document = try std.json.parseFromSliceLeaky(std.json.Value, arena, manifest, .{});
    return document.object.get("editor");
}

test "tag colours: a palette name or #rrggbb is a colour, any case; nothing else is" {
    try expectEqual(@as(u8, 0xE8), tag_colors.parseColor("red").?.r);
    try expectEqual(@as(u8, 0xE8), tag_colors.parseColor("RED").?.r);
    const custom = tag_colors.parseColor("#C0c0C0").?;
    try expectEqual(@as(u8, 0xC0), custom.r);
    try expectEqual(@as(u8, 0xC0), custom.b);
    for ([_][]const u8{ "", "chartreuse", "#fff", "#c0c0c0ff", "c0c0c0", "#gg0000", "red ", "auto" }) |bad| {
        try expect(tag_colors.parseColor(bad) == null);
    }
    var buffer: [7]u8 = undefined;
    try expectEqualStrings("yellow", tag_colors.normalized(&buffer, "Yellow").?);
    try expectEqualStrings("#c0ffee", tag_colors.normalized(&buffer, "#C0FFEE").?);
    try expect(tag_colors.normalized(&buffer, "#c0ffe") == null);
}

test "tag colours: the palette has eight distinct names and colours, and says them in order" {
    try expectEqual(@as(usize, 8), tag_colors.palette.len);
    for (tag_colors.palette, 0..) |swatch, index| {
        for (tag_colors.palette[index + 1 ..]) |other| {
            try expect(!std.mem.eql(u8, swatch.name, other.name));
            try expect(!std.meta.eql(swatch.rgb, other.rgb));
        }
    }
    try expectEqualStrings("red, orange, yellow, green, teal, blue, purple, pink", tag_colors.palette_names);
}

test "tag colours: an uncoloured tag gets a stable colour from its name, the same in any case" {
    // Pinned: a change to the hash or the palette order recolours every
    // project's uncoloured tags, which must be a decision, not an accident.
    try expectEqualStrings("red", tag_colors.automatic("player").name);
    try expectEqualStrings("green", tag_colors.automatic("enemy").name);
    try expectEqualStrings("teal", tag_colors.automatic("coin").name);
    try expectEqualStrings(tag_colors.automatic("enemy").name, tag_colors.automatic("Enemy").name);
    try expectEqualStrings(tag_colors.automatic("enemy").name, tag_colors.automatic("ENEMY").name);
    // …and the names spread over the palette rather than piling on one.
    var used: [tag_colors.palette.len]bool = @splat(false);
    for ([_][]const u8{ "player", "enemy", "coin", "pickup", "static", "loot", "door", "wall", "npc", "hazard", "goal", "boss" }) |tag| {
        for (tag_colors.palette, 0..) |swatch, index| {
            if (std.mem.eql(u8, swatch.name, tag_colors.automatic(tag).name)) used[index] = true;
        }
    }
    var distinct: usize = 0;
    for (used) |hit| {
        if (hit) distinct += 1;
    }
    try expect(distinct >= 5);
}

test "tag colours: the read is lenient — a saved entry wins, a bad one reads as the automatic colour" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const editor = try editorOf(arena,
        \\{"name":"x","editor":{"snap":{"grid":1},"tag_colors":{"enemy":"red","loot":"#C0C0C0","coin":"chartreuse","door":7}}}
    );
    const enemy = tag_colors.resolve(editor, "enemy");
    try expect(enemy.saved);
    try expectEqualStrings("red", enemy.color);
    try expectEqual(tag_colors.swatchNamed("red").?.rgb, enemy.rgb);
    const loot = tag_colors.resolve(editor, "loot");
    try expect(loot.saved);
    try expectEqual(@as(u8, 0xC0), loot.rgb.g);
    // Not a colour, and not a string: both fall back, neither fails.
    for ([_][]const u8{ "coin", "door" }) |tag| {
        const fallback = tag_colors.resolve(editor, tag);
        try expect(!fallback.saved);
        try expectEqualStrings(tag_colors.automatic(tag).name, fallback.color);
    }
    // No entry, no block, no editor at all.
    try expect(!tag_colors.resolve(editor, "player").saved);
    try expect(!tag_colors.resolve(null, "enemy").saved);
    const odd = try editorOf(arena, "{\"name\":\"x\",\"editor\":{\"tag_colors\":[1,2]}}");
    try expect(!tag_colors.resolve(odd, "enemy").saved);
}

test "tag colours: check is told every entry the reader ignores, and nothing about good ones" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var found: [8]tag_colors.Problem = undefined;

    const good = try editorOf(arena, "{\"name\":\"x\",\"editor\":{\"tag_colors\":{\"enemy\":\"red\",\"loot\":\"#c0c0c0\"}}}");
    try expectEqual(@as(usize, 0), tag_colors.problems(good, &found));
    try expectEqual(@as(usize, 0), tag_colors.problems(null, &found));

    const bad = try editorOf(arena,
        \\{"name":"x","editor":{"tag_colors":{"coin":"chartreuse","":"red","enemy":"red","door":7,"a-tag-that-is-far-too-long-to-fit":"blue"}}}
    );
    const count = tag_colors.problems(bad, &found);
    try expectEqual(@as(usize, 4), count);
    try expectEqual(tag_colors.Problem.Kind.bad_color, found[0].kind);
    try expectEqualStrings("coin", found[0].tag);
    try expectEqualStrings("chartreuse", found[0].value);
    try expectEqual(tag_colors.Problem.Kind.bad_tag, found[1].kind);
    try expectEqual(tag_colors.Problem.Kind.bad_color, found[2].kind);
    try expectEqualStrings("door", found[2].tag);
    try expectEqual(tag_colors.Problem.Kind.bad_tag, found[3].kind);

    const not_object = try editorOf(arena, "{\"name\":\"x\",\"editor\":{\"tag_colors\":\"red\"}}");
    try expectEqual(@as(usize, 1), tag_colors.problems(not_object, &found));
    try expectEqual(tag_colors.Problem.Kind.not_an_object, found[0].kind);
}

/// Apply `patch` to `manifest` the way `Project.manifestWithPatch` does.
fn applied(manifest: []const u8, patch: []const u8) ![]u8 {
    return json_patch.mergeBytes(allocator, manifest, patch);
}

test "tag colours: a write is checked strictly, stored normalised, and keeps everything else in the file" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const start =
        \\{"name":"x","editor":{"snap":{"grid":0.25},"tag_colors":{"enemy":"red"}}}
    ;
    const editor = try editorOf(arena, start);

    for ([_]?[]const u8{ "chartreuse", "#fff", "", "red!" }) |bad| {
        try expectError(error.InvalidTagColor, tag_colors.setPatch(allocator, editor, "loot", bad));
    }
    for ([_][]const u8{ "", "a-tag-that-is-far-too-long-to-fit", "bad\x01tag", "\xff\xfe" }) |bad_tag| {
        try expectError(error.InvalidTagColor, tag_colors.setPatch(allocator, editor, bad_tag, "red"));
    }

    const patch = try tag_colors.setPatch(allocator, editor, "loot", "#C0C0C0");
    defer allocator.free(patch);
    try expectEqualStrings("{\"editor\":{\"tag_colors\":{\"loot\":\"#c0c0c0\"}}}", patch);
    const merged = try applied(start, patch);
    defer allocator.free(merged);
    const after = try editorOf(arena, merged);
    try expectEqualStrings("red", tag_colors.resolve(after, "enemy").color);
    try expectEqualStrings("#c0c0c0", tag_colors.resolve(after, "loot").color);
    // The rest of `editor` is untouched.
    try expect(std.mem.indexOf(u8, merged, "\"grid\": 0.25") != null);

    // A palette name, any case, is stored as its name.
    const named = try tag_colors.setPatch(allocator, after, "enemy", "Purple");
    defer allocator.free(named);
    try expectEqualStrings("{\"editor\":{\"tag_colors\":{\"enemy\":\"purple\"}}}", named);
}

test "tag colours: auto or null removes one entry, and removing the last removes tag_colors" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const start =
        \\{"name":"x","editor":{"snap":{"grid":0.25},"tag_colors":{"enemy":"red","loot":"blue"}}}
    ;
    const two = try editorOf(arena, start);
    const drop_enemy = try tag_colors.setPatch(allocator, two, "enemy", "auto");
    defer allocator.free(drop_enemy);
    try expectEqualStrings("{\"editor\":{\"tag_colors\":{\"enemy\":null}}}", drop_enemy);
    const one_left = try applied(start, drop_enemy);
    defer allocator.free(one_left);
    try expect(!tag_colors.resolve(try editorOf(arena, one_left), "enemy").saved);
    try expect(tag_colors.resolve(try editorOf(arena, one_left), "loot").saved);

    const drop_loot = try tag_colors.setPatch(allocator, try editorOf(arena, one_left), "loot", null);
    defer allocator.free(drop_loot);
    try expectEqualStrings("{\"editor\":{\"tag_colors\":null}}", drop_loot);
    const none_left = try applied(one_left, drop_loot);
    defer allocator.free(none_left);
    try expect(std.mem.indexOf(u8, none_left, "tag_colors") == null);
    try expect(std.mem.indexOf(u8, none_left, "\"grid\": 0.25") != null);

    // Clearing a tag that has no entry, in a file with none: harmless.
    const nothing = try tag_colors.setPatch(allocator, null, "enemy", null);
    defer allocator.free(nothing);
    try expectEqualStrings("{\"editor\":{\"tag_colors\":null}}", nothing);
}
