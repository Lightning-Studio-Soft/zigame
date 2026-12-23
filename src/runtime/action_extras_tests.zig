//! Tests for what an action says beyond its buttons (`runtime/action_extras.zig`).
const std = @import("std");
const action_map = @import("action_map.zig");
const extras = @import("action_extras.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

const whole =
    \\{"input":{
    \\  "contexts":[{"name":"on_foot","on":true},{"name":"driving","priority":1,"alone":true}],
    \\  "sprint":{"keys":["Left Shift"],"trigger":"hold","seconds":0.25,"contexts":["on_foot"],"label":"@sprint"},
    \\  "photo":{"keys":["Left Ctrl+P"],"mouse":["Left Ctrl+left"],"player":false},
    \\  "lean":{"keys":["Q"],"held":true,"player":true},
    \\  "next":{"keys":["Tab"],"trigger":"repeat","seconds":0.15,"delay":0.5},
    \\  "fireball":{"combo":["down","right","fire"],"seconds":0.5},
    \\  "LookX":{"kind":"axis","axes":["rightx","mousedx"],"curve":2,"reach":0.9,"round":true,"mouse_scale":1.5,"mouse_curve":1.2}
    \\}}
;

fn written(map: *const action_map.ActionMap, name: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    try jws.beginObject();
    try extras.writeContexts(&jws, &map.contexts);
    try extras.write(&jws, map, map.find(name).?);
    try jws.endObject();
    return out.toOwnedSlice();
}

test "every field is read out of project.json and written back as it was" {
    var map = try action_map.fromManifestJson(allocator, whole);
    defer map.deinit();
    const contexts = "{\"contexts\":[{\"name\":\"on_foot\",\"on\":true},{\"name\":\"driving\",\"priority\":1,\"alone\":true}]";
    const rows = [_][2][]const u8{
        .{ "sprint", ",\"trigger\":\"hold\",\"seconds\":0.25,\"contexts\":[\"on_foot\"],\"label\":\"@sprint\"}" },
        .{ "photo", ",\"player\":false}" },
        .{ "lean", ",\"held\":true}" },
        .{ "next", ",\"trigger\":\"repeat\",\"seconds\":0.15,\"delay\":0.5}" },
        .{ "fireball", ",\"combo\":[\"down\",\"right\",\"fire\"],\"seconds\":0.5}" },
        .{ "LookX", ",\"reach\":0.9,\"curve\":2,\"mouse_scale\":1.5,\"mouse_curve\":1.2,\"round\":true}" },
    };
    for (rows) |row| {
        const text = try written(&map, row[0]);
        defer allocator.free(text);
        try expect(!map.find(row[0]).?.trouble.any());
        try expectEqualStrings(contexts, text[0..contexts.len]);
        try expectEqualStrings(row[1], text[contexts.len..]);
    }
    // The chord is one binding of the source it was listed under.
    const photo = map.find("photo").?;
    try expectEqualStrings("Left Ctrl+P", photo.slice()[0].getName());
    try expectEqualStrings("P", photo.slice()[0].main());
    try expectEqualStrings("Left Ctrl", photo.slice()[0].held(0));
    try expectEqualStrings("Left Ctrl+Mouse1", photo.slice()[1].getName());
}

test "an action that says none of it is written with none of it" {
    const map = action_map.builtin();
    for (map.slice()) |*action| {
        const text = try written(&map, action.getName());
        defer allocator.free(text);
        try expectEqualStrings("{}", text);
    }
    try expect(!map.remembers());
}

test "a value that cannot be costs its own field and never the map" {
    const cases = [_]struct { row: []const u8, trouble: extras.Trouble }{
        .{ .row = "\"trigger\":\"squeeze\"", .trouble = .{ .trigger = true } },
        .{ .row = "\"trigger\":7", .trouble = .{ .trigger = true } },
        .{ .row = "\"trigger\":\"hold\",\"seconds\":-1", .trouble = .{ .time = true } },
        .{ .row = "\"seconds\":\"long\"", .trouble = .{ .time = true } },
        .{ .row = "\"delay\":1e30", .trouble = .{ .time = true } },
        .{ .row = "\"contexts\":[\"flying\"]", .trouble = .{ .context = true } },
        .{ .row = "\"contexts\":{\"a\":1}", .trouble = .{ .context = true } },
        .{ .row = "\"combo\":[\"left\"]", .trouble = .{ .combo = true } },
        .{ .row = "\"combo\":[\"a\",\"b\",\"c\",\"d\",\"e\",\"f\",\"g\",\"h\",\"i\"]", .trouble = .{ .combo = true } },
        .{ .row = "\"combo\":[1,2]", .trouble = .{ .combo = true } },
        .{ .row = "\"curve\":0", .trouble = .{ .shape = true } },
        .{ .row = "\"reach\":3", .trouble = .{ .shape = true } },
        .{ .row = "\"round\":\"yes\"", .trouble = .{ .shape = true } },
        .{ .row = "\"label\":\"a label of a good many more letters than one may have\"", .trouble = .{ .label = true } },
        .{ .row = "\"player\":\"no\"", .trouble = .{ .label = true } },
        .{ .row = "\"held\":1", .trouble = .{ .label = true } },
    };
    for (cases) |case| {
        const text = try std.fmt.allocPrint(allocator, "{{\"input\":{{\"a\":{{\"keys\":[\"X\"],{s}}},\"b\":{{\"keys\":[\"Y\"]}}}}}}", .{case.row});
        defer allocator.free(text);
        var map = try action_map.fromManifestJson(allocator, text);
        defer map.deinit();
        const action = map.find("a").?;
        errdefer std.debug.print("row: {s}\n", .{case.row});
        try expectEqual(case.trouble, action.trouble);
        try expectEqualStrings("X", action.slice()[0].getName());
        try expectEqualStrings("Y", map.find("b").?.slice()[0].getName());
        try expectEqual(@as(f32, 1), action.curve);
        try expectEqual(@as(f32, 1), action.reach);
    }
}

test "a map that had an action called contexts keeps it" {
    var map = try action_map.fromManifestJson(allocator, "{\"input\":{\"contexts\":{\"keys\":[\"C\"]}}}");
    defer map.deinit();
    try expectEqualStrings("C", map.find("contexts").?.slice()[0].getName());
    try expectEqual(@as(u8, 0), map.contexts.count);
}
