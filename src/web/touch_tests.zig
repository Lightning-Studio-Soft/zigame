const std = @import("std");
const touch = @import("touch.zig");
const keys = @import("keys.zig");
const touch_layout = @import("../project/touch_layout.zig");
const action_map = @import("../runtime/action_map.zig");
const theme_mod = @import("../ui/theme.zig");

const allocator = std.testing.allocator;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The page's JSON for the layout `text` (a whole `project.json`) asks for.
fn pageJson(text: []const u8) ![]u8 {
    return pageJsonAs(text, .{});
}

fn pageJsonAs(text: []const u8, look: touch.Look) ![]u8 {
    const map = try action_map.fromManifestJson(allocator, text);
    const layout = try touch_layout.fromManifestJson(allocator, text, &map, null);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try touch.write(&layout, look, &theme_mod.Theme{}, &out.writer);
    return out.toOwnedSlice();
}

test "the default layout reaches the page as Standard Gamepad buttons on the left stick" {
    const json = try pageJson(
        \\{"name":"p"}
    );
    defer allocator.free(json);
    try expectEqualStrings(
        \\{"enabled":true,"stick":{"kind":"axes","side":"left"},"buttons":[{"action":"jump","label":"Jump","pad":0},{"action":"fire","label":"Fire","pad":2},{"action":"interact","label":"Interact","pad":3}],"top":[{"action":"pause","label":"Pause","pad":9}],"skip":"Skip","theme":{"accent":"#528df1","surface":"#212534","text":"#eceff6"}}
    , json);
}

test "a key reaches the page as its index in the key table, a trigger by its side" {
    const json = try pageJson(
        \\{"name":"p","input":{"dash":{"keys":["Left Shift"]},"gas":{"axes":["lefttrigger"]},"warp":{"keys":["F13"]}},
        \\ "web":{"touch":{"stick":{"left":"A","right":"D"},"buttons":["dash","gas","warp"],"top":[]}}}
    );
    defer allocator.free(json);
    const shift = keys.indexOfName("Left Shift").?;
    const a = keys.indexOfName("A").?;
    const d = keys.indexOfName("D").?;
    const expected = try std.fmt.allocPrint(allocator,
        \\{{"enabled":true,"stick":{{"kind":"keys","keys":[{d},{d},-1,-1]}},"buttons":[{{"action":"dash","label":"Dash","key":{d}}},{{"action":"gas","label":"Gas","trigger":"left"}}],"top":[],"skip":"Skip","theme":{{"accent":"#528df1","surface":"#212534","text":"#eceff6"}}}}
    , .{ a, d, shift });
    defer allocator.free(expected);
    // "F13" is no key a page can send: that button is left out.
    try expectEqualStrings(expected, json);
}

test "how large, how clear and on which side the player has them reaches the page, and nothing while it is as it was" {
    const manifest =
        \\{"name":"p","input":{"dash":{"keys":["Left Shift"]}}}
    ;
    const json = try pageJsonAs(manifest, .{ .size = 1.3, .opacity = 0.6, .mirrored = true });
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"top\":[],\"skip\":\"Skip\",\"size\":1.3,\"opacity\":0.6,\"mirrored\":true,\"theme\":{") != null);
    const plain = try pageJson(manifest);
    defer allocator.free(plain);
    for ([_][]const u8{ "size", "opacity", "mirrored" }) |field| try std.testing.expect(std.mem.indexOf(u8, plain, field) == null);
}

test "the button that comes and goes has one number for what it sends" {
    const map = try action_map.fromManifestJson(allocator,
        \\{"name":"p","input":{"pad":{"keys":["F"],"buttons":["east"]},"pull":{"axes":["righttrigger"]},"key":{"keys":["F"]},"odd":{"keys":["F13"]},"mouse":{"keys":["Mouse1"]}}}
    );
    const f = keys.indexOfName("F").?;
    for ([_][]const u8{ "pad", "pull", "key", "odd" }, [_]u32{ 2, 102, 1001 + f, 0 }) |name, code| {
        try std.testing.expectEqual(code, touch.codeOf(&touch_layout.sendFor(map.find(name).?).?));
    }
}

test "touch false reaches the page as no controls at all" {
    const json = try pageJson(
        \\{"name":"p","web":{"touch":false}}
    );
    defer allocator.free(json);
    try expectEqualStrings(
        \\{"enabled":false}
    , json);
}

test "a d-pad stick and no stick" {
    const dpad = try pageJson(
        \\{"name":"p","web":{"touch":{"stick":"dpad","buttons":[],"top":[]}}}
    );
    defer allocator.free(dpad);
    try std.testing.expect(std.mem.indexOf(u8, dpad, "\"stick\":{\"kind\":\"dpad\"}") != null);
    const none = try pageJson(
        \\{"name":"p","web":{"touch":{"stick":"none"}}}
    );
    defer allocator.free(none);
    try std.testing.expect(std.mem.indexOf(u8, none, "\"stick\":null") != null);
}
