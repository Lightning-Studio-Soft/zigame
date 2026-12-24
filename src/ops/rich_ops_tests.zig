//! A rich text in a game that plays: what its links run, and what a script hears of one
//! (docs/UI.md -> "Rich text").
const std = @import("std");
const components = @import("../components/mod.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const kit_mod = @import("screen_test_kit.zig");
const layout = @import("../ui/layout.zig");

const Kit = kit_mod.Kit;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scene = kit_mod.gameScene(
    "\"Screens\":{\"screens\":[]},\"Script\":{\"path\":\"scripts/game.lua\"}," ++
        "\"Variables\":{\"vars\":[{\"name\":\"heard\",\"kind\":\"text\",\"text\":\"\"},{\"name\":\"opened\",\"kind\":\"text\",\"text\":\"\"},{\"name\":\"mill\"},{\"name\":\"who\",\"kind\":\"text\",\"text\":\"[b]Mel\"},{\"name\":\"coins\",\"number\":3}]}",
);
const game_lua =
    \\function on_start()
    \\  zigame.ui.set_items("chat", { { id = "one", who = "Ada", line = "I sell [Axe]", item = "axe" }, { id = "two", who = "Bo", line = "And I [Bow]", item = "bow" } })
    \\end
    \\zigame.on("ui_link", function(e)
    \\  zigame.vars.set("heard", (e.screen == "letter" and "" or "?") .. e.widget .. "=" .. e.value .. (e.item and " of " .. e.item.who or ""))
    \\end)
;
/// A letter with two links, and a chat whose rows each have one.
const letter_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Root","components":{"Screen":{"reactions":[
    \\  {"on":"link","do":"set_variable","target":"opened","value":"{link}"},
    \\  {"on":"link","event":"quest:mill","do":"add_to_variable","target":"mill","value":"1"}]}}},
    \\{"id":1,"name":"Letter","parent":0,"components":{"Text":{"rich":true,"text":"{who}[b] has {coins}[/b] [link=quest:mill]of the mill's[/link] coins, says [link=who:the keeper of the inn by the river]a note[/link].","size":[900,60],"width_mode":"pixels","height_mode":"pixels","anchor":"top_left","pivot":"top_left"}}},
    \\{"id":2,"name":"Chat","parent":0,"components":{"List":{"items":"chat","anchor":"top_left","pivot":"top_left","offset":[0,200],"size":[700,300],"reactions":[{"on":"link","do":"set_variable","target":"opened","value":"{item.item} from {item.who}, {link}"}]}}},
    \\{"id":3,"name":"Said","parent":2,"components":{"Text":{"rich":true,"text":"[b]{item.who}[/b]: [link=item:{item.item}]{item.line}[/link]","size":[100,40],"height_mode":"pixels"}}}]}
;
const files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = scene },
    .{ .path = "scripts/game.lua", .text = game_lua },
    .{ .path = "ui/letter.json", .text = letter_json },
};

fn variable(kit: *Kit, name: []const u8) *const components.Variable {
    return components.variables_mod.tableConst(&kit.session.world).?.get(name).?;
}

/// The piece of a text that leads to `where`.
fn link(kit: *Kit, nodes: *std.ArrayList(layout.Node), where: []const u8) !layout.Node {
    nodes.clearRetainingCapacity();
    try kit.session.presentationNodes(1920, 1080, nodes);
    for (nodes.items) |node| if (node.part == .link and std.mem.eql(u8, node.leads_to, where)) return node;
    std.debug.print("no link to \"{s}\"\n", .{where});
    return error.NoSuchLink;
}

fn click(kit: *Kit, node: layout.Node) !void {
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = node.rect.x + node.rect.w / 2, .y = node.rect.y + node.rect.h / 2 }, 2);
}

test "ops.rich: a link runs the rows of its screen, and a script hears what it stands for" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    try kit.show("letter");
    try kit.step(2);
    try click(&kit, try link(&kit, &nodes, "quest:mill"));
    try expectEqualStrings("Letter=quest:mill", variable(&kit, "heard").getText());
    try expectEqualStrings("quest:mill", variable(&kit, "opened").getText());
    try expectEqual(1, variable(&kit, "mill").number);
    // A long one is whole for a script and in `{link}`; only a row's `event` is short.
    try click(&kit, try link(&kit, &nodes, "who:the keeper of the inn by the river"));
    try expectEqualStrings("Letter=who:the keeper of the inn by the river", variable(&kit, "heard").getText());
    try expectEqualStrings("who:the keeper of the inn by the river", variable(&kit, "opened").getText());
    try expectEqual(1, variable(&kit, "mill").number);
}

test "ops.rich: a link in a list's row runs the list's rows and the screen's, with what the row says" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    try kit.show("letter");
    try kit.step(2);
    try click(&kit, try link(&kit, &nodes, "item:bow"));
    try expectEqualStrings("Said=item:bow of Bo", variable(&kit, "heard").getText());
    // The list's row ran first and the screen's after it.
    try expectEqualStrings("item:bow", variable(&kit, "opened").getText());
}

test "ops.rich: a value in a rich text brings no marks of its own" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    try kit.show("letter");
    try kit.step(2);
    _ = try link(&kit, &nodes, "item:axe");
    var has_name = false;
    for (nodes.items) |node| {
        if (node.part == .words and std.mem.eql(u8, node.text, "[b]Mel")) {
            has_name = true;
            try expect(!node.bold);
        }
        if (node.part == .words and std.mem.eql(u8, node.text, " has 3")) try expect(node.bold);
        if (node.part == .link and std.mem.eql(u8, node.leads_to, "item:axe")) try expectEqualStrings("I sell [Axe]", node.text);
    }
    try expect(has_name);
}
