//! Tests for changing a time line's file (`timeline_edit.zig`).
const std = @import("std");
const testing = std.testing;
const file_mod = @import("timeline_file.zig");
const story_json = @import("story_json.zig");
const timeline_edit = @import("timeline_edit.zig");
const timeline_text = @import("timeline_text.zig");

const Op = timeline_edit.Op;

/// `op`, `path`, and the value as somebody types it.
const Typed = struct { Op, []const u8, []const u8 };

const Outcome = struct {
    /// The file afterwards.
    text: []const u8 = "",
    /// `keys[2] shots[0]`: the rows that are not what they were.
    changed: []const u8 = "",
    /// Why it was refused, or nothing.
    refused: []const u8 = "",
};

fn change(arena: std.mem.Allocator, text: []const u8, typed: []const Typed) !Outcome {
    var diag: story_json.Diag = .{};
    var file = try story_json.parseText(arena, text, file_mod.max_bytes, &diag);
    var edits: std.ArrayList(timeline_edit.Edit) = .empty;
    for (typed) |one| try edits.append(arena, .{
        .op = one[0],
        .path = one[1],
        .value = if (one[2].len == 0) .null else try timeline_edit.valueOf(arena, one[2], &diag),
    });
    const done = timeline_edit.apply(arena, &file, edits.items, &diag) catch |err| {
        if (err == error.OutOfMemory) return err;
        return .{ .refused = try arena.dupe(u8, diag.message()) };
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    try timeline_text.write(&out.writer, &file.object);
    var said: std.Io.Writer.Allocating = .init(arena);
    for (done.changed) |row| try said.writer.print("{s}{s}[{d}]", .{ if (said.written().len > 0) " " else "", row.list, row.index });
    if (done.gone > 0) try said.writer.print("{s}{d} gone", .{ if (said.written().len > 0) ", " else "", done.gone });
    // What it says has changed is what is there.
    for (done.changed) |row| try testing.expectEqualDeep(row.row, file.object.get(row.list).?.array.items[row.index]);
    return .{ .text = out.written(), .changed = said.written() };
}

const three_keys =
    \\{ "length": 6, "shots": [ { "at": 0, "name": "yard", "position": [0, 2, 8] }, { "at": 3, "name": "face", "frame": ["Guard"] } ],
    \\  "keys": [ { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [0, 0, 0] },
    \\            { "at": 2, "entity": "Gate", "field": "Transform.position", "value": [0, 1, 0] },
    \\            { "at": 3, "entity": "Gate", "field": "Transform.position", "value": [0, 2, 0] } ] }
;

test "in one call every row is called what it was before it, and the answer says where each is now" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try change(arena, three_keys, &.{
        .{ .set, "keys[0].at", "5" },
        .{ .add, "keys", "{ \"at\": 0.5, \"entity\": \"Lamp\", \"field\": \"Light.intensity\", \"value\": 4 }" },
        .{ .remove, "keys[2]", "" },
        .{ .set, "keys[1].ease", "in_out" },
        .{ .set, "shots[face].size", "close" },
        .{ .set, "shots.yard.fov", "30" },
        .{ .set, "shots[yard].position", "null" },
        .{ .set, "bars", "2.39" },
        .{ .set, "length", "null" },
    });
    try testing.expectEqualStrings("", out.refused);
    try testing.expectEqualStrings(
        \\{
        \\  "bars": 2.39,
        \\  "shots": [
        \\    { "at": 0, "name": "yard", "fov": 30 },
        \\    { "at": 3, "name": "face", "frame": ["Guard"], "size": "close" }
        \\  ],
        \\  "keys": [
        \\    { "at": 0.5, "entity": "Lamp", "field": "Light.intensity", "value": 4 },
        \\    { "at": 2, "entity": "Gate", "field": "Transform.position", "value": [0, 1, 0], "ease": "in_out" },
        \\    { "at": 5, "entity": "Gate", "field": "Transform.position", "value": [0, 0, 0] }
        \\  ]
        \\}
        \\
    , out.text);
    try testing.expectEqualStrings("shots[0] shots[1] keys[0] keys[1] keys[2]", out.changed);
}

test "a list is given anew, filled with several rows, or taken out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try change(arena, three_keys, &.{
        .{ .set, "shots", "[ { \"at\": 2, \"camera\": \"game\" }, { \"at\": 0, \"frame\": [\"Hero\"] } ]" },
        .{ .remove, "keys", "" },
        .{ .add, "events", "[ { \"at\": 4, \"event\": \"shut\" }, { \"at\": 1, \"event\": \"open\" } ]" },
    });
    try testing.expectEqualStrings(
        \\{
        \\  "length": 6,
        \\  "shots": [
        \\    { "at": 0, "frame": ["Hero"] },
        \\    { "at": 2, "camera": "game" }
        \\  ],
        \\  "events": [
        \\    { "at": 1, "event": "open" },
        \\    { "at": 4, "event": "shut" }
        \\  ]
        \\}
        \\
    , out.text);
    try testing.expectEqualStrings("shots[0] shots[1] events[0] events[1], 3 gone", out.changed);
}

test "a list nobody touched stays in the order somebody wrote it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "{ \"events\": [ { \"at\": 4, \"event\": \"shut\" }, { \"at\": 1, \"event\": \"open\" } ], \"keys\": [] }";
    const out = try change(arena, text, &.{.{ .set, "hud", "true" }});
    const shut = std.mem.find(u8, out.text, "shut").?;
    try testing.expect(shut < std.mem.find(u8, out.text, "open").?);
    try testing.expectEqualStrings("", out.changed);
    // Two rows of one moment keep the file's order.
    const same = try change(arena, text, &.{.{ .set, "events[1].at", "4" }});
    try testing.expect(std.mem.find(u8, same.text, "shut").? < std.mem.find(u8, same.text, "open").?);
}

test "a file that counts frames says every time anew when it counts another way, and plays the same" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\{ "length": 6, "shots": [ { "at": 1.5, "frame": ["Guard"], "seconds": 2, "blend": 0.5 } ],
        \\  "music": [ { "at": 1, "for": 2, "music": "sounds/a.ogg", "fade": 0.5 } ] }
    ;
    const frames = try change(arena, text, &.{.{ .set, "fps", "24" }});
    try testing.expectEqualStrings(
        \\{
        \\  "length": 144,
        \\  "fps": 24,
        \\  "shots": [
        \\    { "at": 36, "frame": ["Guard"], "seconds": 48, "blend": 12 }
        \\  ],
        \\  "music": [
        \\    { "at": 24, "for": 48, "music": "sounds/a.ogg", "fade": 12 }
        \\  ]
        \\}
        \\
    , frames.text);
    var diag: story_json.Diag = .{};
    const before = try file_mod.parse(arena, text, &diag);
    const after = try file_mod.parse(arena, frames.text, &diag);
    try testing.expectEqualDeep(before.shots, after.shots);
    try testing.expectEqualDeep(before.music, after.music);
    try testing.expectEqual(before.length, after.length);
    const back = try change(arena, frames.text, &.{.{ .remove, "fps", "" }});
    try testing.expectEqualDeep(before.shots, (try file_mod.parse(arena, back.text, &diag)).shots);
}

test "a mistake is told in the caller's own words, and nothing comes of it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { Typed, []const u8 }{
        .{ .{ .set, "key[0].at", "2" }, "a time line has no \"key\" (did you mean \"keys\"?)" },
        .{ .{ .set, "speed", "2" }, "a time line has no \"speed\"; it has length, fps, bars, hud, note, and lists: shots, keys, lines and so on" },
        .{ .{ .set, "keys[3].at", "2" }, "keys[3].at: the last of the keys is keys[2]" },
        .{ .{ .set, "lines[0].text", "Hello" }, "lines[0].text: the file has no lines" },
        .{ .{ .set, "shots[yart].fov", "30" }, "shots[yart].fov: none of the shots is called that (did you mean \"yard\"?)" },
        .{ .{ .set, "keys[Gate].at", "2" }, "keys[Gate].at: none of the keys is called that; say which by its number (keys[0])" },
        .{ .{ .set, "keys[0", "2" }, "keys[0: the ] is missing" },
        .{ .{ .set, "keys[0]at", "2" }, "keys[0]at: after a row comes a dot and one of its keys (keys[0].at)" },
        .{ .{ .set, "keys[0].when", "2" }, "keys[0] has no \"when\"" },
        .{ .{ .set, "keys.1.when", "2" }, "keys.1 has no \"when\"" },
        .{ .{ .set, "keys.", "2" }, "keys.: none of the keys is called that" },
        .{ .{ .set, "keys[0].at", "\"soon\"" }, "keys[0].at must be a number" },
        .{ .{ .remove, "keys[0].entity", "" }, "keys[0] needs \"entity\"" },
        .{ .{ .set, "shots[yard].size", "closer" }, "shots[yard].size" },
        .{ .{ .set, "keys", "{ \"at\": 2 }" }, "keys is a list: name one of its rows (keys[0]), or add this one" },
        .{ .{ .add, "keys", "{ \"at\": 2 }" }, "the new row of keys needs \"entity\"" },
        .{ .{ .add, "keys", "[ { \"at\": 1, \"entity\": \"Gate\", \"field\": \"a.b\", \"value\": 1 }, 7 ]" }, "new row 1 of keys must be" },
        .{ .{ .add, "keys", "7" }, "keys: a row is an object with keys, such as {\"at\": 2}" },
        .{ .{ .add, "keys[0]", "{ \"at\": 2 }" }, "keys[0]: a row is added to the list, \"keys\"" },
        .{ .{ .add, "length", "7" }, "length is not a list: only a list is added to" },
        .{ .{ .set, "length", "-1" }, "length" },
    };
    for (cases) |case| {
        const out = try change(arena, three_keys, &.{case[0]});
        if (std.mem.startsWith(u8, out.refused, case[1])) continue;
        std.debug.print("{s} {s}\n  wanted: {s}\n  told:   {s}\n", .{ case[0][1], case[0][2], case[1], out.refused });
        return error.TestUnexpectedResult;
    }
    const twice = try change(arena, three_keys, &.{ .{ .remove, "keys[1]", "" }, .{ .set, "keys[1].at", "4" } });
    try testing.expectEqualStrings("keys[1].at: that row is taken out in the same call", twice.refused);
    const named = try change(arena, three_keys, &.{ .{ .set, "shots[face].name", "yard" }, .{ .set, "shots[yard].fov", "20" } });
    try testing.expectEqualStrings("shots[yard].fov: more than one of the shots is called that; say which by its number", named.refused);
}

test "a file that does not read is put right by an edit, and a wrong one elsewhere in it is told" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "{ \"shots\": [ { \"at\": 0, \"fow\": 30 }, 7 ], \"events\": [ { \"at\": 1, \"event\": \"open\" } ] }";
    const still = try change(arena, text, &.{.{ .set, "events[0].at", "2" }});
    try testing.expect(std.mem.startsWith(u8, still.refused, "shots[0] has no \"fow\""));
    const right = try change(arena, text, &.{ .{ .remove, "shots[0].fow", "" }, .{ .set, "shots[0].fov", "30" }, .{ .remove, "shots[1]", "" } });
    try testing.expectEqualStrings("", right.refused);
    try testing.expectEqualStrings("shots[0], 1 gone", right.changed);
}

test "what somebody types is JSON, or a word" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: story_json.Diag = .{};
    try testing.expectEqualStrings("close", (try timeline_edit.valueOf(arena, " close ", &diag)).string);
    try testing.expectEqualStrings("true to you", (try timeline_edit.valueOf(arena, "true to you", &diag)).string);
    try testing.expectEqual(true, (try timeline_edit.valueOf(arena, "true", &diag)).bool);
    try testing.expectEqual(@as(usize, 3), (try timeline_edit.valueOf(arena, "[0, 1, 2]", &diag)).array.items.len);
    try testing.expectError(error.InvalidJson, timeline_edit.valueOf(arena, "[0, 1, 2", &diag));
    try testing.expectError(error.InvalidField, timeline_edit.valueOf(arena, "  ", &diag));
}
