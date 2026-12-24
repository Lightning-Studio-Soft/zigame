//! A player's windows in a file (docs/UI.md -> "Windows a player arranges").
const std = @import("std");
const windows = @import("windows.zig");
const WindowPlaces = @import("window_places.zig").WindowPlaces;
const places_mod = @import("window_places.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn written(places: *const WindowPlaces) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try places.write(&json);
    return out.toOwnedSlice();
}

fn readFrom(text: []const u8) !WindowPlaces {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    return WindowPlaces.read(parsed.value);
}

test "ui.window_places: what was put somewhere is written by name, and read back as it was" {
    var places = WindowPlaces{};
    try expect(places.put("map", "Map", .{ .offset = .{ -30.3, 12 }, .is_locked = true }));
    try expect(places.put("bag", "Bag", .{ .offset = .{ 120, -40 }, .size = .{ 500, 600 } }));
    // The same again changes nothing, so nothing is to be written.
    try expect(!places.put("bag", "Bag", .{ .offset = .{ 120, -40 }, .size = .{ 500, 600 } }));
    const text = try written(&places);
    defer allocator.free(text);
    try expectEqualStrings(
        \\[{"screen":"bag","window":"Bag","offset":[120,-40],"size":[500,600]},{"screen":"map","window":"Map","offset":[-30.25,12],"locked":true}]
    , text);
    const again = try readFrom(text);
    try expectEqual(places.get("map", "Map").?, again.get("map", "Map").?);
    try expectEqual(places.get("bag", "Bag").?, again.get("bag", "Bag").?);
    try expectEqual(@as(?windows.Place, null), again.get("bag", "Map"));
    // Back where its file has it, it is forgotten.
    try expect(places.put("map", "Map", .{}));
    try expect(!places.put("map", "Map", .{}));
    try expectEqual(@as(usize, 1), places.all().len);
}

test "ui.window_places: with no room left the one put somewhere longest ago gives way" {
    var places = WindowPlaces{};
    var buffer: [16]u8 = undefined;
    for (0..places_mod.max_windows) |index| {
        try expect(places.put("hud", try std.fmt.bufPrint(&buffer, "Window {d}", .{index}), .{ .offset = .{ 1, 0 } }));
    }
    // The first is moved again, so the second is the oldest now.
    try expect(places.put("hud", "Window 0", .{ .offset = .{ 2, 0 } }));
    try expect(places.put("hud", "One more", .{ .offset = .{ 3, 0 } }));
    try expectEqual(places_mod.max_windows, places.all().len);
    try expect(places.get("hud", "Window 0") != null and places.get("hud", "One more") != null);
    try expectEqual(@as(?windows.Place, null), places.get("hud", "Window 1"));
}

test "ui.window_places: what a stranger wrote is passed over, or held to what a screen can have" {
    const places = try readFrom(
        \\[ 7, {"screen":"a"}, {"screen":1,"window":"W"}, {"screen":"a","window":"W","offset":"left"},
        \\  {"screen":"a","window":"Far","offset":[1e39,-1e300],"size":[-5,1e12]},
        \\  {"screen":"a","window":"Long","offset":[3,4,5,6],"size":[7],"locked":"yes"},
        \\  {"screen":"0123456789012345678901234567890123456789012345678901234567890123","window":"W","offset":[1,1]} ]
    );
    try expectEqual(@as(usize, 2), places.all().len);
    const far = places.get("a", "Far").?;
    for ([_]f32{ far.offset[0], far.offset[1], far.size[0], far.size[1] }) |number| try expect(@abs(number) <= 65536);
    try expectEqual(@as(f32, 0), far.size[0]);
    try expectEqual(windows.Place{ .offset = .{ 3, 4 }, .size = .{ 7, 0 } }, places.get("a", "Long").?);
    for ([_][]const u8{ "{}", "null", "[[],{}]", "\"windows\"" }) |text| try expect((try readFrom(text)).isEmpty());
}
