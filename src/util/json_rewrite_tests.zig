const std = @import("std");
const json_rewrite = @import("json_rewrite.zig");
const folder_walk = @import("folder_walk.zig");
const museum = @import("museum");
const museum_paths = @import("museum_paths");

const testing = std.testing;
const expect = testing.expect;
const expectEqualStrings = testing.expectEqualStrings;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

fn parse(arena: Allocator, bytes: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .parse_numbers = false });
}

/// `bytes` with the value at `path` set to `to` (its key removed when null),
/// written again.
fn expectSet(expected: []const u8, bytes: []const u8, path: []const []const u8, to: ?[]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var file = try parse(arena, bytes);
    var at = &file;
    for (path[0 .. path.len - 1]) |step| {
        at = if (at.* == .array) &at.array.items[try std.fmt.parseInt(usize, step, 10)] else at.object.getPtr(step).?;
    }
    const last = path[path.len - 1];
    if (at.* == .array) {
        const index = try std.fmt.parseInt(usize, last, 10);
        if (to == null) {
            _ = at.array.orderedRemove(index);
        } else if (index == at.array.items.len) {
            try at.array.append(try parse(arena, to.?));
        } else at.array.items[index] = try parse(arena, to.?);
    } else if (to) |text| try at.object.put(arena, last, try parse(arena, text)) else _ = at.object.orderedRemove(last);
    const written = try json_rewrite.rewrite(arena, bytes, file);
    try expectEqualStrings(expected, written);
    // It says what it was changed to.
    try expectEqualStrings(try json_rewrite.encode(arena, file), try json_rewrite.encode(arena, try parse(arena, written)));
}

test "json_rewrite: a value changes in its place, and nothing else of the file does" {
    const by_hand =
        \\{ "name":  "Juniper",
        \\
        \\  "moves": [
        \\    {"id": "jab",  "startup": 4,  "hit": {"damage": 5}},
        \\    {"id": "kick", "startup": 11, "hit": {"damage": 9}}
        \\  ],
        \\  "walk": 0.0290
        \\}
    ;
    try expectSet(
        \\{ "name":  "Juniper",
        \\
        \\  "moves": [
        \\    {"id": "jab",  "startup": 4,  "hit": {"damage": 5}},
        \\    {"id": "kick", "startup": 12, "hit": {"damage": 9}}
        \\  ],
        \\  "walk": 0.0290
        \\}
    , by_hand, &.{ "moves", "1", "startup" }, "12");
    // One that goes takes its own comma and line.
    try expectSet(
        \\{ "name":  "Juniper",
        \\
        \\  "moves": [
        \\    {"id": "jab",  "startup": 4,  "hit": {"damage": 5}},
        \\    {"id": "kick", "hit": {"damage": 9}}
        \\  ],
        \\  "walk": 0.0290
        \\}
    , by_hand, &.{ "moves", "1", "startup" }, null);
    try expectSet(
        \\{ "moves": [
        \\    {"id": "jab",  "startup": 4,  "hit": {"damage": 5}},
        \\    {"id": "kick", "startup": 11, "hit": {"damage": 9}}
        \\  ],
        \\  "walk": 0.0290
        \\}
    , by_hand, &.{"name"}, null);
    try expectSet(
        \\{ "name":  "Juniper",
        \\
        \\  "moves": [
        \\    {"id": "kick", "startup": 11, "hit": {"damage": 9}}
        \\  ],
        \\  "walk": 0.0290
        \\}
    , by_hand, &.{ "moves", "0" }, null);
}

test "json_rewrite: what is new is laid out as what is beside it" {
    const scene =
        \\{
        \\  "zigame_scene": 1,
        \\  "entities": [
        \\    {
        \\      "id": 1
        \\    }
        \\  ]
        \\}
        \\
    ;
    try expectSet(
        \\{
        \\  "zigame_scene": 1,
        \\  "entities": [
        \\    {
        \\      "id": 1,
        \\      "at": {
        \\        "position": [0, 1.5, 0],
        \\        "rows": [
        \\          {
        \\            "on": true
        \\          }
        \\        ]
        \\      }
        \\    }
        \\  ]
        \\}
        \\
    , scene, &.{ "entities", "0", "at" }, "{\"position\":[0,1.5,0],\"rows\":[{\"on\":true}]}");
    try expectSet(
        \\{
        \\  "zigame_scene": 1,
        \\  "entities": [
        \\    {
        \\      "id": 1
        \\    },
        \\    {
        \\      "id": 2
        \\    }
        \\  ]
        \\}
        \\
    , scene, &.{ "entities", "1" }, "{\"id\":2}");
    // On the line ends the file has.
    try expectSet("{\r\n  \"a\": 1,\r\n  \"b\": {\r\n    \"c\": true\r\n  }\r\n}\r\n", "{\r\n  \"a\": 1\r\n}\r\n", &.{"b"}, "{\"c\":true}");
    try expectSet("{\"a\":1, \"b\":{\"c\":[2]}}", "{\"a\":1}", &.{"b"}, "{\"c\":[2]}");
    try expectSet("{\"a\": [1, 2, 3]}", "{\"a\": [1, 2]}", &.{ "a", "2" }, "3");
    try expectSet("{\"a\": [1, 3]}", "{\"a\": [1]}", &.{ "a", "1" }, "3");
    try expectSet("{\n  \"b\": 1\n}", "{}", &.{"b"}, "1");
    try expectSet("[]", "[7]", &.{"0"}, null);
}

test "json_rewrite: a text that is no JSON, or nested past any file's depth, is printed whole" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqualStrings("3\n", try json_rewrite.rewrite(arena, "{\"a\":", .{ .integer = 3 }));
    try expectEqualStrings("3\n", try json_rewrite.rewrite(arena, "{} {}", .{ .integer = 3 }));
    try expectEqualStrings("3\n", try json_rewrite.rewrite(arena, &@as([100_000]u8, @splat('[')), .{ .integer = 3 }));
}

/// The first string that is a value of `file`, the deepest first.
fn someString(value: *Value) ?*Value {
    switch (value.*) {
        .object => |object| for (object.values()) |*member| if (someString(member)) |found| return found,
        .array => |array| for (array.items) |*item| if (someString(item)) |found| return found,
        .string => return value,
        else => {},
    }
    return null;
}

test "json_rewrite: every JSON file a release wrote keeps its bytes but for the value that changed" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const root = std.fs.path.dirname(museum_paths.games_file).?;
    var files: usize = 0;
    for (museum.games) |game| {
        const folder = try std.fs.path.join(testing.allocator, &.{ root, game.version, game.name });
        defer testing.allocator.free(folder);
        var dir = try std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(testing.allocator);
        defer folder_walk.end(&walker, io);
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".json")) continue;
            errdefer std.debug.print("{s}/{s}\n", .{ game.name, entry.path });
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();
            const bytes = try dir.readFileAlloc(io, entry.path, arena, .limited(8 << 20));
            var file = try parse(arena, bytes);
            try expect((try json_rewrite.rewrite(arena, bytes, file)).ptr == bytes.ptr);
            const string = someString(&file) orelse continue;
            const was = string.string.len;
            string.* = .{ .string = "changed" };
            const written = try json_rewrite.rewrite(arena, bytes, file);
            const before = std.mem.indexOfDiff(u8, bytes, written) orelse continue;
            var after: usize = 0;
            while (after < bytes.len - before and after < written.len - before and bytes[bytes.len - 1 - after] == written[written.len - 1 - after]) after += 1;
            try expect(bytes.len - before - after <= was);
            try expect(written.len - before - after <= "changed".len);
            files += 1;
        }
    }
    try expect(files > 100);
}
