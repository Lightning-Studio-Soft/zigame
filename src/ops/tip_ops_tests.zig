//! Tooltips in a game that plays: rows that compare themselves with what is worn, pinned
//! with the mouse and with a pad, and what back does then (docs/UI.md -> "Tooltips").
const std = @import("std");
const kit_mod = @import("screen_test_kit.zig");
const layout = @import("../ui/layout.zig");

const Kit = kit_mod.Kit;
const gameScene = kit_mod.gameScene;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scene = gameScene(
    "\"Screens\":{\"screens\":[{\"name\":\"pause\",\"path\":\"ui/pause.json\"}],\"pause_screen\":\"pause\"}," ++
        "\"Script\":{\"path\":\"scripts/game.lua\"}," ++
        "\"Variables\":{\"vars\":[{\"name\":\"seen\"},{\"name\":\"heard\",\"kind\":\"text\",\"text\":\"\"}]}",
);
const game_lua =
    \\function on_start()
    \\  zigame.ui.set_items("bag", { { item = "sword" }, { item = "rope" } })
    \\  zigame.ui.set_items("worn", { { slot = "hand", name = "Dagger", damage = 5 } })
    \\end
    \\function on_update()
    \\  if zigame.input.down("rightstick") then zigame.vars.set("seen", zigame.vars.get("seen") + 1) end
    \\end
    \\zigame.on("ui_link", function(e) zigame.vars.set("heard", e.value .. " of " .. (e.item and e.item.name or "nothing")) end)
;
const items_json =
    \\[{"id":"sword","name":"Long sword","slot":"hand","damage":14,"text":"Made of [link=iron]iron[/link]"},
    \\ {"id":"rope","name":"Rope","text":"Ten feet of it"}]
;
const bag_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Bag","components":{"Screen":{"layer":"window","pauses_world":false,"captures_input":false,"interactive":"focus"}}},
    \\{"id":1,"name":"Things","parent":0,"components":{"List":{"items":"bag","anchor":"top_left","pivot":"top_left","offset":[100,100],"size":[400,400]},
    \\ "Tooltip":{"items":"data/items.json","where":"id = {item.item}","text":"[b]{item.name}[/b] {item.damage - other.damage:+} {item.text:rich}","compare":"worn","compare_where":"slot = {item.slot}","compare_title":"Worn","delay":0.1}}},
    \\{"id":2,"name":"Name","parent":1,"components":{"Text":{"text":"{item.item}","size":[100,40],"height_mode":"pixels"}}}]}
;
const notes_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Notes","components":{"Screen":{"layer":"window","pauses_world":false,"captures_input":false,"interactive":"pointer"}}},
    \\{"id":1,"name":"Paper","parent":0,"components":{"Panel":{"anchor":"top_left","pivot":"top_left","offset":[520,100],"size":[600,400],"width_mode":"pixels","height_mode":"pixels","color":"#202030ff"}}},
    \\{"id":2,"name":"Tear","parent":1,"components":{"Button":{"label":"Tear","anchor":"top_left","pivot":"top_left","size":[300,300]}}}]}
;
const pause_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Pause","components":{"Screen":{}}},
    \\{"id":1,"name":"Resume","parent":0,"components":{"Button":{"label":"Resume","size":[200,60]}}}]}
;
const files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = scene },
    .{ .path = "scripts/game.lua", .text = game_lua },
    .{ .path = "data/items.json", .text = items_json },
    .{ .path = "ui/bag.json", .text = bag_json },
    .{ .path = "ui/notes.json", .text = notes_json },
    .{ .path = "ui/pause.json", .text = pause_json },
};

const Shown = struct {
    kit: *Kit,
    nodes: std.ArrayList(layout.Node) = .empty,

    fn deinit(self: *Shown) void {
        self.nodes.deinit(std.testing.allocator);
    }

    fn draw(self: *Shown) !void {
        self.nodes.clearRetainingCapacity();
        try self.kit.session.presentationNodes(1920, 1080, &self.nodes);
    }

    /// The place of the `count`th tooltip's box among what is drawn.
    fn tip(self: *Shown, count: usize) !?usize {
        try self.draw();
        var found: usize = 0;
        for (self.nodes.items, 0..) |node, index| if (node.part == .tip) {
            if (found == count) return index;
            found += 1;
        };
        return null;
    }

    fn row(self: *Shown, place: u32) !layout.Node {
        try self.draw();
        for (self.nodes.items) |node| if (node.part == .row and node.row_index == place) return node;
        return error.NoRow;
    }

    fn at(self: *Shown, name: []const u8) !usize {
        try self.draw();
        for (self.nodes.items, 0..) |node, index| if (std.mem.eql(u8, node.name, name)) return index;
        return error.NoSuchNode;
    }
};

fn text(kit: *Kit, name: []const u8) []const u8 {
    return @import("../components/mod.zig").variables_mod.tableConst(&kit.session.world).?.get(name).?.getText();
}

fn number(kit: *Kit, name: []const u8) f64 {
    return @import("../components/mod.zig").variables_mod.tableConst(&kit.session.world).?.get(name).?.number;
}

fn pointAt(kit: *Kit, node: layout.Node) !void {
    try kit.inject(.{ .kind = .mouse_move, .x = node.rect.x + 30, .y = node.rect.y + node.rect.h / 2 });
}

test "ops.tip: a row of the bag says how much better it is than what is worn, from a table of all items" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    var shown = Shown{ .kit = &kit };
    defer shown.deinit();
    try kit.show("bag");
    try kit.step(2);
    try pointAt(&kit, try shown.row(0));
    try kit.step(12);
    const first = (try shown.tip(0)).?;
    try expectEqualStrings("Long sword +9 Made of iron", shown.nodes.items[first].text);
    const second = (try shown.tip(1)).?;
    try expectEqualStrings("Dagger  ", shown.nodes.items[second].text);
    // Rope is worn nowhere.
    try pointAt(&kit, try shown.row(1));
    try kit.step(3);
    try expectEqualStrings("Rope  Ten feet of it", shown.nodes.items[(try shown.tip(0)).?].text);
    try expectEqual(@as(?usize, null), try shown.tip(1));
}

test "ops.tip: a pinned one is over every window, its link is heard with its row, and Escape takes it down before the window" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    var shown = Shown{ .kit = &kit };
    defer shown.deinit();
    try kit.show("bag");
    try kit.show("notes");
    try kit.step(2);
    try pointAt(&kit, try shown.row(0));
    try kit.step(12);
    try kit.tap(.{ .kind = .mouse_button, .name = "middle" }, 2);
    // The window beside the bag is drawn after it, and the tooltip after both.
    const box = (try shown.tip(0)).?;
    try expect(box > try shown.at("Tear"));
    try expect(shown.nodes.items[box].rect.x >= 500);
    const link = for (shown.nodes.items) |node| {
        if (node.part == .link) break node;
    } else return error.NoLink;
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = link.rect.x + link.rect.w / 2, .y = link.rect.y + link.rect.h / 2 }, 2);
    try expectEqualStrings("iron of Long sword", text(&kit, "heard"));

    try kit.tap(.{ .kind = .key, .name = "Escape" }, 2);
    try expectEqual(@as(?usize, null), try shown.tip(0));
    try expect(kit.shown("bag") and kit.shown("notes") and !kit.shown("pause"));
    // Pressing it brought its own window to the front, and that is the next to go.
    try kit.tap(.{ .kind = .key, .name = "Escape" }, 2);
    try expect(kit.shown("notes") and !kit.shown("bag") and !kit.shown("pause"));
}

test "ops.tip: a menu that comes up covers what was pinned" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    var shown = Shown{ .kit = &kit };
    defer shown.deinit();
    try kit.show("bag");
    try kit.step(2);
    try pointAt(&kit, try shown.row(0));
    try kit.step(12);
    try kit.tap(.{ .kind = .mouse_button, .name = "middle" }, 2);
    try kit.show("pause");
    try kit.step(1);
    try expect((try shown.tip(0)).? < try shown.at("Pause"));
    // Back is the menu's now.
    try kit.tap(.{ .kind = .key, .name = "Escape" }, 2);
    try expect(!kit.shown("pause") and kit.shown("bag"));
    try expect((try shown.tip(0)) != null);
}

test "ops.tip: with a pad it is pinned by the right stick, which the game does not hear, and back takes it down" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    var shown = Shown{ .kit = &kit };
    defer shown.deinit();
    try kit.show("bag");
    try kit.step(2);
    try kit.tap(.{ .kind = .gamepad_button, .name = "dpdown" }, 2);
    try kit.tap(.{ .kind = .gamepad_button, .name = "dpup" }, 2);
    try kit.step(10);
    try expect((try shown.tip(0)) != null);
    try kit.tap(.{ .kind = .gamepad_button, .name = "rightstick" }, 2);
    // On to the next row: the first stays, and the second has its own.
    try kit.tap(.{ .kind = .gamepad_button, .name = "dpdown" }, 2);
    try kit.step(10);
    try expect((try shown.tip(2)) != null);
    try kit.tap(.{ .kind = .gamepad_button, .name = "east" }, 2);
    try expect(kit.shown("bag"));
    try expectEqualStrings("Rope  Ten feet of it", shown.nodes.items[(try shown.tip(0)).?].text);
    try expectEqual(@as(f64, 0), number(&kit, "seen"));
    // With no window up the button is the game's.
    try kit.tap(.{ .kind = .gamepad_button, .name = "east" }, 2);
    try expect(!kit.shown("bag"));
    try kit.tap(.{ .kind = .gamepad_button, .name = "rightstick" }, 2);
    try expect(number(&kit, "seen") > 0);
}
