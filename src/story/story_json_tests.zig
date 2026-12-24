//! Tests for the story files' reader (`story_json.zig`): what it reads, and
//! that every refusal says where and why.
const std = @import("std");
const testing = std.testing;
const story_json = @import("story_json.zig");

const Colour = enum { red, green };

const Row = struct {
    at: f64 = 0,
    name: []const u8 = "",
    colour: Colour = .red,
    place: ?[3]f32 = null,
    names: []const []const u8 = &.{},
    points: []const [2]f32 = &.{},
    count: u32 = 1,
    on: bool = false,

    pub const longest = .{ .name = 12 };
    pub const most = .{ .points = 2 };
    pub const required = [_][]const u8{"name"};
    pub const ranges = .{ .at = .{ 0, 10 }, .count = .{ 0, 5 }, .place = .{ -100, 100 } };
    pub const about = .{ .at = "when" };
};

const Sheet = struct {
    rows: []const Row = &.{},
    title: []const u8 = "",
};

fn read(arena: std.mem.Allocator, text: []const u8, diag: *story_json.Diag) story_json.Error!Sheet {
    const value = try story_json.parseText(arena, text, 4096, diag);
    var reader: story_json.Reader = .{ .arena = arena, .diag = diag };
    return reader.read(Sheet, value);
}

test "a sheet of rows is read into plain structs, with defaults for what it leaves out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diag: story_json.Diag = .{};
    const sheet = try read(arena.allocator(),
        \\{ "title": "one", "rows": [
        \\  { "name": "a", "at": 2.5, "colour": "green", "place": [1, 2, 3.5], "names": ["x", "y"], "points": [[1, 2], [3, 4]], "count": 3, "on": true },
        \\  { "name": "b" }
        \\] }
    , &diag);
    try testing.expectEqualStrings("one", sheet.title);
    try testing.expectEqual(@as(usize, 2), sheet.rows.len);
    const first = sheet.rows[0];
    try testing.expectEqual(@as(f64, 2.5), first.at);
    try testing.expectEqual(Colour.green, first.colour);
    try testing.expectEqual([3]f32{ 1, 2, 3.5 }, first.place.?);
    try testing.expectEqualStrings("y", first.names[1]);
    try testing.expectEqual([2]f32{ 3, 4 }, first.points[1]);
    try testing.expectEqual(@as(u32, 3), first.count);
    try testing.expect(first.on);
    try testing.expectEqual(@as(?[3]f32, null), sheet.rows[1].place);
    try testing.expectEqual(@as(u32, 1), sheet.rows[1].count);
}

test "a refusal names the place in the file and what it takes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cases = [_][2][]const u8{
        .{ "{ \"rows\": [ { \"name\": \"a\", \"colur\": \"red\" } ] }", "rows[0] has no \"colur\" (did you mean \"colour\"?)" },
        .{ "{ \"rows\": [ { \"name\": \"a\", \"zoom\": 1 } ] }", "rows[0] has no \"zoom\"; it takes at, name, colour, place, names, points, count, on" },
        .{ "{ \"rows\": [ { \"name\": \"a\" }, { \"at\": 1 } ] }", "rows[1] needs \"name\"" },
        .{ "{ \"rows\": [ { \"name\": \"a\", \"at\": 11 } ] }", "rows[0].at is 11; it goes from 0 to 10" },
        .{ "{ \"rows\": [ { \"name\": \"a\", \"at\": \"soon\" } ] }", "rows[0].at must be a number from 0 to 10" },
        .{ "{ \"rows\": [ { \"name\": \"a\", \"colour\": \"blue\" } ] }", "rows[0].colour must be one of red, green" },
        .{ "{ \"rows\": [ { \"name\": \"a\", \"place\": [1, 2] } ] }", "rows[0].place must be a list of 3 numbers" },
        .{ "{ \"rows\": [ { \"name\": \"a\", \"place\": [1, 2, \"x\"] } ] }", "rows[0].place[2] must be a number from -100 to 100" },
        .{ "{ \"rows\": [ { \"name\": \"a\", \"names\": [\"x\", 2] } ] }", "rows[0].names[1] must be text in quotes" },
        .{ "{ \"rows\": [ { \"name\": \"a\", \"count\": 1.5 } ] }", "rows[0].count must be a whole number" },
        .{ "{ \"rows\": [ { \"name\": \"a\", \"on\": 1 } ] }", "rows[0].on must be true or false" },
        .{ "{ \"rows\": [ 7 ] }", "rows[0] must be an object with keys (at, ...)" },
        .{ "{ \"rows\": [ { \"name\": \"a\", \"points\": [[1, 2], [3, 4], [5, 6]] } ] }", "rows[0].points is a list of 3; 2 is the most" },
        .{ "{ \"rows\": {} }", "rows must be a list" },
        .{ "{ \"title\": 1 }", "title must be text in quotes" },
    };
    for (cases) |case| {
        var diag: story_json.Diag = .{};
        try testing.expectError(error.InvalidField, read(arena.allocator(), case[0], &diag));
        try testing.expectEqualStrings(case[1], diag.message());
    }
}

test "a mistake in the JSON is placed by line, and a file too large or too deep is not parsed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diag: story_json.Diag = .{};
    try testing.expectError(error.InvalidJson, read(arena.allocator(), "{\n  \"title\": \"a\",\n  \"rows\": [ { ] }\n}", &diag));
    try testing.expect(std.mem.startsWith(u8, diag.message(), "line 3, column "));

    const large = try arena.allocator().alloc(u8, 5000);
    @memset(large, ' ');
    try testing.expectError(error.InvalidJson, read(arena.allocator(), large, &diag));
    try testing.expectEqualStrings("the file is 5000 bytes; at most 4096 are read", diag.message());

    var deep: std.ArrayList(u8) = .empty;
    try deep.appendNTimes(arena.allocator(), '[', 200);
    try deep.appendNTimes(arena.allocator(), ']', 200);
    try testing.expectError(error.InvalidJson, read(arena.allocator(), deep.items, &diag));
}

test "a number that is not finite, or a text too long, is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diag: story_json.Diag = .{};
    try testing.expectError(error.InvalidField, read(arena.allocator(), "{ \"rows\": [ { \"name\": \"a\", \"at\": 1e999 } ] }", &diag));
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena.allocator(), "{ \"title\": \"");
    try text.appendNTimes(arena.allocator(), 'x', story_json.max_text + 1);
    try text.appendSlice(arena.allocator(), "\" }");
    try testing.expectError(error.InvalidField, read(arena.allocator(), text.items, &diag));
}

test "a text a screen shows is refused when it is longer than one shows at once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diag: story_json.Diag = .{};
    const fits = try read(arena.allocator(), "{ \"rows\": [ { \"name\": \"twelve bytes\" } ] }", &diag);
    try testing.expectEqualStrings("twelve bytes", fits.rows[0].name);
    try testing.expectError(error.InvalidField, read(arena.allocator(), "{ \"rows\": [ { \"name\": \"b\" }, { \"name\": \"thirteen byte\" } ] }", &diag));
    try testing.expectEqualStrings("rows[1].name is 13 bytes long; 12 is the most a screen shows at once", diag.message());
}

test "the format describes itself" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try story_json.describe(&out.writer, Row, "  ");
    try testing.expect(std.mem.find(u8, out.written(), "  at (number) 0 to 10: when\n") != null);
    try testing.expect(std.mem.find(u8, out.written(), "  name (text) up to 12 bytes\n") != null);
    try testing.expect(std.mem.find(u8, out.written(), "  colour (red | green)\n") != null);
    try testing.expect(std.mem.find(u8, out.written(), "  points (list of points) up to 2\n") != null);
}
