//! Tests for the time line file (`timeline_file.zig`).
const std = @import("std");
const testing = std.testing;
const file_mod = @import("timeline_file.zig");

fn parse(arena: std.mem.Allocator, text: []const u8, diag: *file_mod.Diag) file_mod.ParseError!file_mod.File {
    return file_mod.parse(arena, text, diag);
}

test "a time line reads: rows in the order of time, seconds, a length of its own" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diag: file_mod.Diag = .{};
    const file = try parse(arena.allocator(),
        \\{ "keys": [
        \\    { "at": 4, "entity": "Gate", "field": "Transform.position", "value": [0, 3, 0], "ease": "out" },
        \\    { "at": 2, "entity": "Gate", "field": "Transform.position", "value": [0, 0, 0] },
        \\    { "at": 2, "entity": "Gate", "field": "Light.intensity", "value": 2 },
        \\    { "at": 3, "entity": "Gate", "field": "Light.active", "value": false },
        \\    { "at": 3, "entity": "Gate", "field": "Label.text", "value": "open" } ],
        \\  "shots": [ { "at": 0, "name": "yard", "position": [0, 6, 14], "look_at": "Gate" },
        \\             { "at": 6, "camera": "game", "blend": 2 } ],
        \\  "lines": [ { "at": 5, "for": 3.5, "who": "Guard", "text": "@guard.welcome" } ] }
    , &diag);
    try testing.expectEqual(@as(f64, 2), file.keys[0].at);
    try testing.expectEqualStrings("Transform.position", file.keys[0].field);
    // Two at one time keep the file's order.
    try testing.expectEqualStrings("Light.intensity", file.keys[1].field);
    try testing.expectEqual(@as(f64, 2), file.keys[1].value.number);
    try testing.expectEqual(false, file.keys[2].value.flag);
    try testing.expectEqualStrings("open", file.keys[3].value.text);
    try testing.expectEqual(@as(u8, 3), file.keys[4].value.lanes.count);
    try testing.expect(file.shots[1].isGame());
    // The line ends last.
    try testing.expectEqual(null, file.length);
    try testing.expectEqual(@as(f64, 8.5), file_mod.lastMoment(&file));
}

test "with fps every time in the file is a frame number" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diag: file_mod.Diag = .{};
    const file = try parse(arena.allocator(),
        \\{ "fps": 30, "length": 300,
        \\  "shots": [ { "at": 60, "blend": 15, "points": [[0, 1, 0], [1, 1, 0]], "seconds": 90 } ],
        \\  "clips": [ { "at": 30, "entity": "Guard", "clip": "Wave", "fade": 6, "from": 3 } ],
        \\  "fades": [ { "at": 0, "for": 30 } ],
        \\  "effects": [ { "at": 0, "for": 45, "entity": "Dust" }, { "at": 1, "entity": "Dust" } ] }
    , &diag);
    try testing.expectApproxEqAbs(@as(f64, 10), file.length.?, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 2), file.shots[0].at, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.5), file.shots[0].blend, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 3), file.shots[0].seconds.?, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.2), file.clips[0].fade, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.1), file.clips[0].from, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1), file.fades[0].@"for", 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1.5), file.effects[0].@"for".?, 1e-9);
    try testing.expectEqual(@as(?f64, null), file.effects[1].@"for");
}

test "a wrong time line says which row and why" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cases = [_][2][]const u8{
        .{ "{ \"keys\": [ { \"at\": 1, \"entity\": \"A\", \"field\": \"Transform.position\" } ] }", "keys[0] needs \"value\"" },
        .{ "{ \"keys\": [ { \"entity\": \"A\", \"field\": \"Transform.position\", \"value\": [1] } ] }", "keys[0].value is a list of 1; a vector has 2, 3 or 4 numbers" },
        .{ "{ \"keys\": [ { \"entity\": \"A\", \"field\": \"Transform.position\", \"value\": null } ] }", "keys[0].value must be a number, true or false, text, or a list of 2 to 4 numbers" },
        .{ "{ \"shots\": [ { \"at\": 1, \"look\": \"Gate\" } ] }", "shots[0] has no \"look\" (did you mean \"look_at\"?)" },
        .{ "{ \"shots\": [ { \"at\": -1 } ] }", "shots[0].at is -1; it goes from 0 to 864000" },
        .{ "{ \"sound\": [] }", "has no \"sound\" (did you mean \"sounds\"?)" },
        .{ "[]", "a time line is an object with length, shots, keys, sounds and so on" },
        .{ "{ \"timelines\": [ { \"timeline\": \"x\", \"speed\": 0 } ] }", "timelines[0].speed is 0; it goes from 0.05 to 20" },
    };
    for (cases) |case| {
        var diag: file_mod.Diag = .{};
        if (parse(arena.allocator(), case[0], &diag)) |_| return error.TestExpectedError else |_| {}
        try testing.expectEqualStrings(case[1], diag.message());
    }
}

test "a file has as many rows as it may, all its lists together, and not one more" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]usize{ 0, 1 }) |more| {
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena, "{\"events\":[{\"event\":\"bell\"}");
        for (1..file_mod.max_rows / 2) |_| try text.appendSlice(arena, ",{\"event\":\"bell\"}");
        try text.appendSlice(arena, "],\"effects\":[{\"entity\":\"Dust\"}");
        for (1..file_mod.max_rows / 2 + more) |_| try text.appendSlice(arena, ",{\"entity\":\"Dust\"}");
        try text.appendSlice(arena, "]}");
        var diag: file_mod.Diag = .{};
        if (more == 1) {
            try testing.expectError(error.InvalidField, parse(arena, text.items, &diag));
            try testing.expectEqualStrings("20001 rows; a file holds at most 20000", diag.message());
            continue;
        }
        const file = try parse(arena, text.items, &diag);
        try testing.expectEqual(file_mod.max_rows, file.events.len + file.effects.len);
    }
}

test "the format describes every list it has" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try file_mod.describe(&out.writer);
    inline for (file_mod.lists) |list| {
        try testing.expect(std.mem.find(u8, out.written(), "Each row of " ++ list ++ " has:") != null);
    }
    try testing.expect(std.mem.find(u8, out.written(), "side (number) -360 to 360: degrees round them") != null);
}
