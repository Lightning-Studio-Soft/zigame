//! Several windows open over a game that plays: which of them the keys and a pad work
//! (docs/UI.md -> "Navigation").
const std = @import("std");
const kit_mod = @import("screen_test_kit.zig");

const Kit = kit_mod.Kit;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

const scene = kit_mod.gameScene("\"Screens\":{\"screens\":[]}");

fn window(comptime name: []const u8, comptime left: []const u8, comptime screen: []const u8) []const u8 {
    return "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"" ++ name ++ "\",\"components\":{\"Screen\":{" ++ screen ++ "}}}," ++
        "{\"id\":1,\"name\":\"First\",\"parent\":0,\"components\":{\"Button\":{\"label\":\"First\",\"anchor\":\"top_left\",\"pivot\":\"top_left\",\"offset\":[" ++ left ++ ",100],\"size\":[200,60]}}}," ++
        "{\"id\":2,\"name\":\"Second\",\"parent\":0,\"components\":{\"Button\":{\"label\":\"Second\",\"anchor\":\"top_left\",\"pivot\":\"top_left\",\"offset\":[" ++ left ++ ",200],\"size\":[200,60]}}}]}";
}
const over_game = "\"layer\":\"window\",\"pauses_world\":false,\"captures_input\":false,\"interactive\":\"focus\"";
const files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = scene },
    .{ .path = "ui/bag.json", .text = window("Bag", "100", over_game) },
    .{ .path = "ui/map.json", .text = window("Map", "500", over_game) },
    .{ .path = "ui/quest.json", .text = window("Quest", "900", over_game) },
    .{ .path = "ui/shop.json", .text = window("Shop", "1300", "\"pauses_world\":false") },
};

/// The window that has the keys.
fn worked(kit: *Kit) []const u8 {
    return (kit.session.screens.keys() orelse return "none").name();
}

fn press(kit: *Kit, name: []const u8) !void {
    try kit.tap(.{ .kind = .gamepad_button, .name = name }, 2);
}

test "ops.window: the left stick pressed and F6 go on to the next window, and each keeps the place its focus had" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    for ([_][]const u8{ "bag", "map", "quest" }) |name| {
        try kit.show(name);
        try kit.step(2);
        try expectEqualStrings(name, worked(&kit));
    }
    try press(&kit, "dpdown");
    try expectEqualStrings("Second", kit.focus("quest"));
    for ([_][]const u8{ "bag", "map", "quest" }) |name| {
        try press(&kit, "leftstick");
        try expectEqualStrings(name, worked(&kit));
    }
    try expectEqualStrings("Second", kit.focus("quest"));
    try expectEqualStrings("First", kit.focus("bag"));
    try kit.tap(.{ .kind = .key, .name = "F6" }, 2);
    try expectEqualStrings("bag", worked(&kit));
    // The one that is worked is over the others too, and closed first.
    try expectEqualStrings("bag", kit.session.screens.top().?.name());
    try press(&kit, "east");
    try expect(!kit.shown("bag") and kit.shown("map") and kit.shown("quest"));
}

test "ops.window: a press gives a window the keys, one that comes up takes them, and a menu keeps them all" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("bag");
    try kit.show("map");
    try kit.step(2);
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = 200, .y = 130 }, 2);
    try expectEqualStrings("bag", worked(&kit));
    try kit.show("quest");
    try kit.step(2);
    try expectEqualStrings("quest", worked(&kit));
    try kit.show("shop");
    try kit.step(2);
    try press(&kit, "leftstick");
    try expectEqualStrings("shop", worked(&kit));
    try kit.session.ops().hideScreen(.{ .name = "shop" });
    try kit.step(2);
    try expectEqualStrings("quest", worked(&kit));
}

test "ops.window: a window worked last keeps the keys though another is on a layer over it" {
    var kit = try Kit.init(&.{
        files[0],                                                                                                                                                   files[1],
        .{ .path = "ui/map.json", .text = window("Map", "500", "\"layer\":\"dialog\",\"pauses_world\":false,\"captures_input\":false,\"interactive\":\"focus\"") },
    });
    defer kit.deinit();
    try kit.show("bag");
    try kit.show("map");
    try kit.step(2);
    try expectEqualStrings("map", worked(&kit));
    try press(&kit, "leftstick");
    try expectEqualStrings("bag", worked(&kit));
    try expectEqualStrings("map", kit.session.screens.top().?.name());
    try press(&kit, "dpdown");
    try expectEqualStrings("Second", kit.focus("bag"));
    try expectEqualStrings("First", kit.focus("map"));
    try press(&kit, "leftstick");
    try expectEqualStrings("map", worked(&kit));
}
