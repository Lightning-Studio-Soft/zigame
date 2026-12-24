//! A right-click menu in a game that plays: with the mouse, the keys and a pad, over a
//! game that goes on hearing what is its own (docs/UI.md -> "Menus and questions").
const std = @import("std");
const components = @import("../components/mod.zig");
const kit_mod = @import("screen_test_kit.zig");
const layout = @import("../ui/layout.zig");

const Kit = kit_mod.Kit;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scene = kit_mod.gameScene(
    "\"Screens\":{\"screens\":[{\"name\":\"pause\",\"path\":\"ui/pause.json\"}],\"pause_screen\":\"pause\"}," ++
        "\"Script\":{\"path\":\"scripts/game.lua\"}," ++
        "\"Variables\":{\"vars\":[{\"name\":\"jumps\"},{\"name\":\"shots\"},{\"name\":\"heard\",\"kind\":\"text\",\"text\":\"\"},{\"name\":\"told\",\"kind\":\"text\",\"text\":\"\"}]}",
);
const game_lua =
    \\function on_start()
    \\  zigame.ui.set_items("bag", { { name = "Sword", price = 40, bag = "The long one with letters of a king" }, { name = "Rope", price = 0 } })
    \\end
    \\function on_update()
    \\  if zigame.input.down("north") then zigame.vars.set("jumps", zigame.vars.get("jumps") + 1) end
    \\  if zigame.input.down("Mouse2") then zigame.vars.set("shots", zigame.vars.get("shots") + 1) end
    \\end
    \\zigame.on("ui_menu", function(e) zigame.vars.set("heard", e.screen .. "/" .. e.widget .. ": " .. e.value .. " " .. e.item.name .. " " .. e.row) end)
;
const bag_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Bag","components":{"Screen":{"layer":"window","pauses_world":false,"captures_input":false,"interactive":"focus",
    \\ "reactions":[{"on":"menu","do":"set_variable","target":"told","value":"{menu} of {item.name}"}]}}},
    \\{"id":1,"name":"Things","parent":0,"components":{"List":{"items":"bag","anchor":"top_left","pivot":"top_left","offset":[100,100],"size":[400,400]},
    \\ "ContextMenu":{"title":"{item.name}","options":[{"label":"Sell for {item.price}","value":"sell","when":"{item.price} > 0"},{"label":"Put into {item.bag}","value":"{item.bag}","when":"{item.bag}"},{"label":"Drop","value":"drop"}]}}},
    \\{"id":2,"name":"Name","parent":1,"components":{"Text":{"text":"{item.name}","size":[100,40],"height_mode":"pixels"}}}]}
;
const map_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Map","components":{"Screen":{"layer":"window","pauses_world":false,"captures_input":false,"interactive":"focus"}}},
    \\{"id":1,"name":"Close","parent":0,"components":{"Button":{"label":"Close","anchor":"bottom_right","pivot":"bottom_right","size":[300,80]}}}]}
;
const pause_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Pause","components":{"Screen":{}}},
    \\{"id":1,"name":"Resume","parent":0,"components":{"Button":{"label":"Resume","size":[200,60]}}}]}
;
const files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = scene },
    .{ .path = "scripts/game.lua", .text = game_lua },
    .{ .path = "ui/bag.json", .text = bag_json },
    .{ .path = "ui/map.json", .text = map_json },
    .{ .path = "ui/pause.json", .text = pause_json },
};

fn nodeWith(kit: *Kit, part: layout.Part, text: []const u8) !layout.Node {
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    try kit.session.presentationNodes(1920, 1080, &nodes);
    for (nodes.items) |node| if (node.part == part and (text.len == 0 or std.mem.eql(u8, node.text, text))) return node;
    return error.NoSuchNode;
}

fn row(kit: *Kit, place: u32) !layout.Node {
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    try kit.session.presentationNodes(1920, 1080, &nodes);
    for (nodes.items) |node| if (node.part == .row and node.row_index == place) return node;
    return error.NoRow;
}

fn variable(kit: *Kit, name: []const u8) *const components.variables_mod.Variable {
    return components.variables_mod.tableConst(&kit.session.world).?.get(name).?;
}

fn click(kit: *Kit, button: []const u8, node: layout.Node) !void {
    try kit.tap(.{ .kind = .mouse_button, .name = button, .x = node.rect.x + 40, .y = node.rect.y + node.rect.h / 2 }, 2);
}

fn press(kit: *Kit, name: []const u8) !void {
    try kit.tap(.{ .kind = .gamepad_button, .name = name }, 2);
}

test "ops.menu: a right click on a row of the bag offers what can be done with it, and a script and a row hear what was taken" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("bag");
    try kit.step(2);
    try click(&kit, "right", try row(&kit, 0));
    try click(&kit, "left", try nodeWith(&kit, .option, "Sell for 40"));
    try expectEqualStrings("bag/Things: sell Sword 1", variable(&kit, "heard").getText());
    try expectEqualStrings("sell of Sword", variable(&kit, "told").getText());
    try std.testing.expectError(error.NoSuchNode, nodeWith(&kit, .popup, ""));
    // A longer word than an event's name has room for is whole all the same.
    try click(&kit, "right", try row(&kit, 0));
    try click(&kit, "left", try nodeWith(&kit, .option, "Put into The long one with letters of a king"));
    try expectEqualStrings("The long one with letters of a king of Sword", variable(&kit, "told").getText());
    // The game never heard the button over the bag; beside it the button is the game's.
    try expectEqual(@as(f64, 0), variable(&kit, "shots").number);
    try kit.tap(.{ .kind = .mouse_button, .name = "right", .x = 1500, .y = 800 }, 2);
    try expect(variable(&kit, "shots").number > 0);
}

test "ops.menu: with a pad north opens it over a window that has one, and is the game's button over any other" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("map");
    try kit.step(2);
    try press(&kit, "north");
    const jumps = variable(&kit, "jumps").number;
    try expect(jumps > 0);
    try kit.session.ops().hideScreen(.{ .name = "map" });
    try kit.show("bag");
    try kit.step(2);
    try press(&kit, "dpdown");
    try press(&kit, "north");
    try expectEqual(jumps, variable(&kit, "jumps").number);
    // Rope has no price and goes into no bag.
    try expect((try nodeWith(&kit, .option, "Drop")).focused);
    try press(&kit, "south");
    try expectEqualStrings("bag/Things: drop Rope 2", variable(&kit, "heard").getText());
    try expect(kit.shown("bag"));
}

test "ops.menu: the menu key and Shift+F10 open it, and Escape closes it before the window and before the game pauses" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("bag");
    try kit.step(2);
    try kit.tap(.{ .kind = .key, .name = "Down" }, 2);
    try kit.tap(.{ .kind = .key, .name = "Application" }, 2);
    try expectEqualStrings("Drop", (try nodeWith(&kit, .option, "")).text);
    try kit.tap(.{ .kind = .key, .name = "Escape" }, 2);
    try std.testing.expectError(error.NoSuchNode, nodeWith(&kit, .popup, ""));
    try expect(kit.shown("bag") and !kit.shown("pause"));
    try kit.inject(.{ .kind = .key, .name = "Left Shift", .phase = .hold });
    try kit.tap(.{ .kind = .key, .name = "F10" }, 2);
    try kit.inject(.{ .kind = .key, .name = "Left Shift", .phase = .release });
    try kit.step(1);
    _ = try nodeWith(&kit, .popup, "");
    try kit.tap(.{ .kind = .key, .name = "Escape" }, 2);
    try kit.tap(.{ .kind = .key, .name = "Escape" }, 2);
    try expect(!kit.shown("bag") and !kit.shown("pause"));
    try expectEqualStrings("", variable(&kit, "heard").getText());
}
