//! Tests for what a project says of its controllers (`runtime/pad_settings.zig`).
const std = @import("std");
const action_map = @import("action_map.zig");
const pad_settings = @import("pad_settings.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

fn mapOf(input: []const u8) !action_map.ActionMap {
    const text = try std.fmt.allocPrint(allocator, "{{\"name\":\"Pads\",\"input\":{s}}}", .{input});
    defer allocator.free(text);
    return action_map.fromManifestJson(allocator, text);
}

fn written(map: *const action_map.ActionMap) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try jws.beginObject();
    try map.pads.write(&jws);
    try jws.endObject();
    return out.toOwnedSlice();
}

const settings = [_][]const u8{ "rumbles", "lights", "lost_controller", "drop_in" };

test "a project's settings for its controllers are read, written and read again" {
    var map = try mapOf(
        \\{"rumbles":[{"name":"cannon","beats":[[1,0.6,0.15],[0.4,0.1,0.3,0,1]]}],"lost_controller":"pause","drop_in":true,"lights":["#2B7BFF","#ff4030"],"jump":{"keys":["Space"]}}
    );
    defer map.deinit();
    try expectEqual(@as(usize, 2), map.pads.rumbles.find("cannon").?.len);
    try expectEqual(pad_settings.Lost.pause, map.pads.lost);
    try expect(map.pads.drop_in);
    try expectEqual([3]u8{ 0xff, 0x40, 0x30 }, map.pads.lights.of(2).?);
    try expect(map.pads.lights.of(3) == null);
    // None of the four became an action.
    try expect(map.find("jump") != null);
    for (settings) |name| try expect(map.find(name) == null);
    const text = try written(&map);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(
        \\{"lost_controller":"pause","drop_in":true,"lights":["#2b7bff","#ff4030"],"rumbles":[{"name":"cannon","beats":[[1,0.6,0.15],[0.4,0.1,0.3,0,1]]}]}
    , text);
    var again = try mapOf(text);
    defer again.deinit();
    const second = try written(&again);
    defer allocator.free(second);
    try std.testing.expectEqualStrings(text, second);
}

test "a project that says nothing of its controllers writes nothing, and its actions are the engine's" {
    var map = try mapOf("{\"lost_controller\":\"go_on\",\"drop_in\":false,\"rumbles\":[],\"lights\":[]}");
    defer map.deinit();
    const text = try written(&map);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("{}", text);
    try expect(map.find("LookX") != null);
}

test "a map that already had an action of one of these names keeps it" {
    var map = try mapOf("{\"rumbles\":{\"keys\":[\"R\"]},\"drop_in\":{\"keys\":[\"I\"]},\"lost_controller\":{\"keys\":[\"L\"]},\"lights\":{\"keys\":[\"H\"]}}");
    defer map.deinit();
    for (settings) |name| try expect(map.find(name) != null);
    try expectEqual(pad_settings.Lost.go_on, map.pads.lost);
}

/// What `zigame check` would print, a line each.
const Said = struct {
    text: std.ArrayList(u8) = .empty,

    pub fn add(self: *Said, severity: enum { err, warn }, path: []const u8, line: ?u32, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        _ = .{ path, line };
        try self.text.print(allocator, "{s}: " ++ fmt ++ "\n", .{@tagName(severity)} ++ args);
    }
};

test "a setting that is not what it should be stays at its default, and check says which" {
    var map = try mapOf("{\"rumbles\":[{\"name\":\"ok\",\"beats\":[[1,1,0.1]]},{\"name\":\"bad\",\"beats\":[[2,1,0.1]]}],\"lost_controller\":\"wait\",\"drop_in\":\"yes\",\"lights\":[\"#ff0000\",\"blue\"]}");
    defer map.deinit();
    try expectEqual(pad_settings.Lost.go_on, map.pads.lost);
    try expectEqual(@as(u8, 1), map.pads.lights.count);
    try expect(!map.pads.drop_in and map.pads.rumbles.find("ok") != null and map.pads.rumbles.find("bad") == null);
    var said: Said = .{};
    defer said.text.deinit(allocator);
    try map.pads.check(&said, "project.json");
    for ([_][]const u8{ "input.rumbles, row 2: a beat is", "input.lost_controller is \"pause\" or \"go_on\"", "input.drop_in is whether", "input.lights is up to 8 colours" }) |line| {
        try expect(std.mem.indexOf(u8, said.text.items, line) != null);
    }
    var wrong = try mapOf("{\"rumbles\":7}");
    defer wrong.deinit();
    said.text.clearRetainingCapacity();
    try wrong.pads.check(&said, "project.json");
    try expect(std.mem.indexOf(u8, said.text.items, "input.rumbles, row 1: a row is") != null);
}
