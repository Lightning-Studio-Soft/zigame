//! Things dragged in a game that plays: from a bag onto the hero and onto an action bar,
//! with a mouse and with a pad alone (docs/UI.md -> "Drag and drop").
const std = @import("std");
const carry_ops = @import("carry_ops.zig");
const components = @import("../components/mod.zig");
const kit_mod = @import("screen_test_kit.zig");
const layout = @import("../ui/layout.zig");
const player_ops = @import("player_ops.zig");
const timeline_control = @import("../story/timeline_control.zig");
const ui = @import("../ui/mod.zig");

const Kit = kit_mod.Kit;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scene = kit_mod.gameScene(
    "\"Screens\":{\"screens\":[{\"name\":\"pause\",\"path\":\"ui/pause.json\"}],\"pause_screen\":\"pause\"}," ++
        "\"Script\":{\"path\":\"scripts/game.lua\"}," ++
        "\"Variables\":{\"vars\":[{\"name\":\"heard\",\"kind\":\"text\",\"text\":\"\"},{\"name\":\"told\",\"kind\":\"text\",\"text\":\"\"}," ++
        "{\"name\":\"holds\",\"kind\":\"text\",\"text\":\"\"},{\"name\":\"west\"},{\"name\":\"stick\"},{\"name\":\"heard_count\"}]}",
);
const game_lua =
    \\function on_start()
    \\  zigame.ui.set_items("bag", {
    \\    { id = 11, name = "Sword", slot = "hand" }, { id = 12, name = "Boots", slot = "feet" },
    \\    { id = 13, name = "Arrow", count = 15 }, {} })
    \\  zigame.ui.set_items("worn", { { place = "hand" }, { place = "feet" } })
    \\  zigame.ui.set_items("bar", { { key = "1" }, { key = "2" } })
    \\end
    \\function on_update()
    \\  if zigame.input.down("west") then zigame.vars.set("west", zigame.vars.get("west") + 1) end
    \\  if zigame.input.down("leftstick") then zigame.vars.set("stick", zigame.vars.get("stick") + 1) end
    \\  local held = zigame.ui.carried()
    \\  zigame.vars.set("holds", held and (held.item.name .. " " .. held.list .. " " .. held.row) or "nothing")
    \\end
    \\for _, name in ipairs({ "ui_drag", "ui_drop", "ui_refuse", "ui_discard" }) do
    \\  zigame.on(name, function(e)
    \\    zigame.vars.set("heard_count", zigame.vars.get("heard_count") + 1)
    \\    zigame.vars.set("heard", name .. " " .. e.drag.item.name .. " " .. e.drag.screen .. e.drag.row .. ">" .. e.screen .. "/" .. e.widget .. e.row)
    \\  end)
    \\end
;
fn window(comptime name: []const u8, comptime rows: []const u8, comptime list: []const u8) []const u8 {
    return "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"" ++ name ++ "\",\"components\":{\"Screen\":{\"layer\":\"window\",\"pauses_world\":false," ++
        "\"captures_input\":false,\"interactive\":\"focus\",\"reactions\":[" ++ rows ++ "]}}}," ++
        "{\"id\":1,\"name\":\"Things\",\"parent\":0,\"components\":{" ++ list ++ "}}," ++
        "{\"id\":2,\"name\":\"Words\",\"parent\":1,\"components\":{\"Text\":{\"text\":\"{item.name}\",\"size\":[100,40],\"height_mode\":\"pixels\"}}}," ++
        "{\"id\":3,\"name\":\"Hint\",\"parent\":0,\"components\":{\"Text\":{\"text\":\"\",\"anchor\":\"bottom\",\"pivot\":\"bottom\",\"size\":[900,40],\"width_mode\":\"pixels\",\"height_mode\":\"pixels\"}}}]}";
}
const bag_json = window(
    "Bag",
    "",
    "\"List\":{\"items\":\"bag\",\"select\":\"one\",\"anchor\":\"top_left\",\"pivot\":\"top_left\",\"offset\":[100,100],\"size\":[400,300],\"row_height\":60}," ++
        "\"Draggable\":{\"value\":\"{item.name}\"},\"DropSlot\":{\"adds\":\"count\",\"most\":\"20\"}",
);
const hero_json = window(
    "Hero",
    "{\"on\":\"drop\",\"do\":\"set_variable\",\"target\":\"told\",\"value\":\"{drag.name} on the {item.place}\"}," ++
        "{\"on\":\"refuse\",\"do\":\"set_variable\",\"target\":\"told\",\"value\":\"No {drag.name} on the {item.place}\"}," ++
        "{\"on\":\"refuse\",\"do\":\"show_text\",\"target\":\"Hint\",\"value\":\"{drag.name} does not go there\"}",
    "\"List\":{\"items\":\"worn\",\"anchor\":\"top_left\",\"pivot\":\"top_left\",\"offset\":[700,100],\"size\":[400,300],\"row_height\":60}," ++
        "\"Draggable\":{},\"DropSlot\":{\"accepts\":\"{drag.slot} = {item.place}\",\"keeps\":\"place\"}",
);
const bar_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Bar","components":{"Screen":{"layer":"hud","pauses_world":false,"captures_input":false,"interactive":"pointer"}}},
    \\{"id":1,"name":"Actions","parent":0,"components":{"List":{"items":"bar","anchor":"top_left","pivot":"top_left","offset":[100,800],"size":[400,200],"row_height":60},
    \\ "Draggable":{"away":"clear"},"DropSlot":{"does":"copy","keeps":"key"}}}]}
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
    .{ .path = "ui/hero.json", .text = hero_json },
    .{ .path = "ui/bar.json", .text = bar_json },
    .{ .path = "ui/pause.json", .text = pause_json },
};

/// A row of the bag, of what is worn, of the bar: its middle.
fn bagRow(place: f32) [2]f32 {
    return .{ 300, 130 + place * 64 };
}
fn wornRow(place: f32) [2]f32 {
    return .{ 900, 130 + place * 64 };
}
fn barRow(place: f32) [2]f32 {
    return .{ 300, 830 + place * 64 };
}

fn open(names: []const []const u8) !Kit {
    var kit = try Kit.init(&files);
    errdefer kit.deinit();
    for (names) |name| try kit.show(name);
    try kit.step(2);
    return kit;
}

fn variable(kit: *Kit, name: []const u8) *const components.variables_mod.Variable {
    return components.variables_mod.tableConst(&kit.session.world).?.get(name).?;
}

/// What the rows of a table say of `name`, one after the other.
fn expectRows(kit: *Kit, items: []const u8, name: []const u8, wanted: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    for (kit.session.screen_state.tables.find(items).?.rows.items, 0..) |*row, index| {
        if (index != 0) writer.writeAll(" ") catch {};
        if (row.get(name) == .none) writer.writeAll("-") catch {} else row.get(name).write(&writer) catch {};
    }
    try expectEqualStrings(wanted, writer.buffered());
}

fn move(kit: *Kit, at: [2]f32) !void {
    try kit.inject(.{ .kind = .mouse_move, .x = at[0], .y = at[1] });
    try kit.step(1);
}

/// The button goes down at `from`, and the pointer is at `to` with it.
fn pull(kit: *Kit, from: [2]f32, to: [2]f32) !void {
    try move(kit, from);
    try kit.inject(.{ .kind = .mouse_button, .name = "left", .phase = .hold, .x = from[0], .y = from[1] });
    try kit.step(1);
    try move(kit, .{ from[0] + 20, from[1] });
    try move(kit, to);
}

fn letGo(kit: *Kit, at: [2]f32) !void {
    try kit.inject(.{ .kind = .mouse_button, .name = "left", .phase = .release, .x = at[0], .y = at[1] });
    try kit.step(2);
}

fn drag(kit: *Kit, from: [2]f32, to: [2]f32) !void {
    try pull(kit, from, to);
    try letGo(kit, to);
}

fn press(kit: *Kit, name: []const u8) !void {
    try kit.tap(.{ .kind = .gamepad_button, .name = name }, 2);
}

fn nodesOf(kit: *Kit, nodes: *std.ArrayList(layout.Node)) ![]const layout.Node {
    try kit.session.presentationNodes(1920, 1080, nodes);
    return nodes.items;
}

test "ops.carry: a sword goes from the bag into the hand with the mouse, and a row and a script hear of it" {
    var kit = try open(&.{ "bag", "hero" });
    defer kit.deinit();
    try pull(&kit, bagRow(0), wornRow(0));
    try expectEqualStrings("Sword bag 1", variable(&kit, "holds").getText());
    try expectEqualStrings("ui_drag Sword bag1>bag/Things1", variable(&kit, "heard").getText());
    // Nothing has moved yet.
    try expectRows(&kit, "worn", "name", "- -");
    try letGo(&kit, wornRow(0));
    try expectRows(&kit, "worn", "name", "Sword -");
    try expectRows(&kit, "worn", "place", "hand feet");
    try expectRows(&kit, "bag", "name", "- Boots Arrow -");
    try expectEqualStrings("Sword on the hand", variable(&kit, "told").getText());
    try expectEqualStrings("ui_drop Sword bag1>hero/Things1", variable(&kit, "heard").getText());
    try expectEqualStrings("nothing", variable(&kit, "holds").getText());
    // And back into an empty slot of the bag.
    try drag(&kit, wornRow(0), bagRow(3));
    try expectRows(&kit, "bag", "name", "- Boots Arrow Sword");
    try expectRows(&kit, "bag", "place", "- - - -");
    try expectRows(&kit, "worn", "name", "- -");
}

test "ops.carry: a slot that refuses leaves it where it was and says so, and the room of a window only puts it back" {
    var kit = try open(&.{ "bag", "hero" });
    defer kit.deinit();
    try drag(&kit, bagRow(0), wornRow(1));
    try expectRows(&kit, "worn", "name", "- -");
    try expectRows(&kit, "bag", "name", "Sword Boots Arrow -");
    try expectEqualStrings("No Sword on the feet", variable(&kit, "told").getText());
    try expectEqualStrings("ui_refuse Sword bag1>hero/Things2", variable(&kit, "heard").getText());
    // The label goes on saying it once nothing is in the hand.
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    var hint: []const u8 = "";
    for (try nodesOf(&kit, &nodes)) |node| if (std.mem.eql(u8, node.name, "Hint") and node.text.len != 0) {
        hint = node.text;
    };
    try expectEqualStrings("Sword does not go there", hint);
    try expectEqual(@as(f64, 2), variable(&kit, "heard_count").number);
    // The room under the last slot of the hero: only the taking was heard.
    try drag(&kit, bagRow(0), .{ 900, 350 });
    try expectRows(&kit, "bag", "name", "Sword Boots Arrow -");
    try expectEqual(@as(f64, 3), variable(&kit, "heard_count").number);
    try expect(!carry_ops.isCarrying(kit.session));
}

test "ops.carry: a pad alone takes it with west, carries it to the other window, and puts it on" {
    var kit = try open(&.{ "hero", "bag" });
    defer kit.deinit();
    try press(&kit, "dpdown");
    try press(&kit, "west");
    try expectEqualStrings("Boots bag 2", variable(&kit, "holds").getText());
    try press(&kit, "leftstick");
    try expectEqualStrings("Things", kit.focus("hero"));
    // On the hand it is refused and stays in the pad's grip; on the feet it goes.
    try press(&kit, "south");
    try expectEqualStrings("No Boots on the hand", variable(&kit, "told").getText());
    try expectEqualStrings("Boots bag 2", variable(&kit, "holds").getText());
    try press(&kit, "dpdown");
    try press(&kit, "south");
    try expectRows(&kit, "worn", "name", "- Boots");
    try expectRows(&kit, "bag", "name", "Sword - Arrow -");
    try expectEqualStrings("Boots on the feet", variable(&kit, "told").getText());
    // None of it was the game's.
    try expectEqual(@as(f64, 0), variable(&kit, "west").number);
    try expectEqual(@as(f64, 0), variable(&kit, "stick").number);
}

test "ops.carry: west and the left stick are the game's where nothing can be taken and there is nowhere to go" {
    var kit = try open(&.{"bar"});
    defer kit.deinit();
    try press(&kit, "west");
    try press(&kit, "leftstick");
    try expect(variable(&kit, "west").number > 0);
    try expect(variable(&kit, "stick").number > 0);
}

test "ops.carry: a press that goes nowhere is a press, and an empty slot has nothing to take" {
    var kit = try open(&.{ "bag", "hero" });
    defer kit.deinit();
    const at = bagRow(1);
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = at[0], .y = at[1] }, 2);
    const bag = kit.session.screens.find("bag").?;
    const things = ui.bindings.findByName(&bag.world, "Things").?;
    const chosen = kit.session.screen_state.tables.find("bag").?.rows.items[1].identity;
    try expect((try bag.view.listOf(things)).isSelected(chosen));
    try drag(&kit, bagRow(3), bagRow(1));
    try expectRows(&kit, "bag", "name", "Sword Boots Arrow -");
    try expectEqual(@as(f64, 0), variable(&kit, "heard_count").number);
}

test "ops.carry: an action bar takes a copy, and what is thrown beside every window leaves it" {
    var kit = try open(&.{ "bag", "bar" });
    defer kit.deinit();
    try drag(&kit, bagRow(0), barRow(1));
    try expectRows(&kit, "bar", "name", "- Sword");
    try expectRows(&kit, "bag", "name", "Sword Boots Arrow -");
    try drag(&kit, barRow(1), barRow(0));
    try expectRows(&kit, "bar", "name", "Sword -");
    try expectRows(&kit, "bar", "key", "1 2");
    // From the bag it is only said; the bar's own is gone.
    try drag(&kit, bagRow(0), .{ 1500, 600 });
    try expectEqualStrings("ui_discard Sword bag1>bag/Things1", variable(&kit, "heard").getText());
    try expectRows(&kit, "bag", "name", "Sword Boots Arrow -");
    try drag(&kit, barRow(0), .{ 1500, 600 });
    try expectRows(&kit, "bar", "name", "- -");
    try expectRows(&kit, "bar", "key", "1 2");
}

test "ops.carry: back or a right click puts it back, before a window closes and before the game pauses" {
    var kit = try open(&.{ "bag", "hero" });
    defer kit.deinit();
    try pull(&kit, bagRow(0), wornRow(0));
    try kit.tap(.{ .kind = .key, .name = "Escape" }, 2);
    try expectEqualStrings("nothing", variable(&kit, "holds").getText());
    try expect(kit.shown("bag") and kit.shown("hero") and !kit.shown("pause"));
    // The button comes up over the slot: there is nothing to put there any more.
    try letGo(&kit, wornRow(0));
    try expectRows(&kit, "worn", "name", "- -");
    try pull(&kit, bagRow(0), wornRow(0));
    try kit.tap(.{ .kind = .mouse_button, .name = "right", .x = 900, .y = 130 }, 2);
    try letGo(&kit, wornRow(0));
    try expectRows(&kit, "worn", "name", "- -");
    // With a pad B, and the window is still there to be closed after that.
    try press(&kit, "west");
    try expect(carry_ops.isCarrying(kit.session));
    try press(&kit, "east");
    try expect(!carry_ops.isCarrying(kit.session));
    try expect(kit.shown("bag") and kit.shown("hero"));
    try press(&kit, "east");
    try expect(kit.shown("bag") != kit.shown("hero"));
}

test "ops.carry: Shift takes half of a stack, a pad's second west does, and the halves become one again" {
    var kit = try open(&.{"bag"});
    defer kit.deinit();
    try kit.inject(.{ .kind = .key, .name = "Left Shift", .phase = .hold });
    try drag(&kit, bagRow(2), bagRow(3));
    try kit.inject(.{ .kind = .key, .name = "Left Shift", .phase = .release });
    try kit.step(1);
    try expectRows(&kit, "bag", "count", "- - 7 8");
    try drag(&kit, bagRow(3), bagRow(2));
    try expectRows(&kit, "bag", "count", "- - 15 -");
    // The focus is where the last one was put.
    try press(&kit, "west");
    try expectEqualStrings("Arrow bag 3", variable(&kit, "holds").getText());
    try press(&kit, "west");
    try press(&kit, "dpdown");
    try press(&kit, "south");
    try expectRows(&kit, "bag", "count", "- - 7 8");
}

test "ops.carry: the thing goes with the pointer over both windows, and every slot says whether it takes it" {
    var kit = try open(&.{ "bag", "hero" });
    defer kit.deinit();
    try pull(&kit, bagRow(0), wornRow(0));
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    var held: ?layout.Node = null;
    var takes: usize = 0;
    var refuses: usize = 0;
    for (try nodesOf(&kit, &nodes)) |node| {
        if (node.part == .held) held = node;
        if (node.offer == .takes) takes += 1;
        if (node.offer == .refuses) refuses += 1;
    }
    // Where the pointer has hold of it: 200 px from its left edge and 30 from its top.
    try expectEqual(@as(f32, 700), held.?.rect.x);
    try expectEqual(@as(f32, 100), held.?.rect.y);
    try expect(held.?.over);
    // Over every screen: it is painted last, with its words.
    try expectEqualStrings("Sword", nodes.items[nodes.items.len - 1].text);
    // The hand takes it, and so do the bag's other rows but those it cannot change places
    // with; the feet refuse it.
    try expectEqual(@as(usize, 4), takes);
    try expectEqual(@as(usize, 1), refuses);
}

test "ops.carry: in a narrow window that shows everything smaller the thing is under the pointer too" {
    var kit = try Kit.initSized(&files, 390, 844);
    defer kit.deinit();
    try kit.session.ops().setTheme(.{ .json = "{\"min_width\":1200}" });
    for ([_][]const u8{ "bag", "hero" }) |name| try kit.show(name);
    try kit.step(2);
    // What is 1200 wide in the files is 390 here.
    const small: f32 = 390.0 / 1200.0;
    const from = bagRow(0);
    const to = wornRow(0);
    try pull(&kit, .{ from[0] * small, from[1] * small }, .{ to[0] * small, to[1] * small });
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    try kit.session.presentationNodes(390, 844, &nodes);
    const held = for (nodes.items) |node| {
        if (node.part == .held) break node.rect;
    } else return error.NothingHeld;
    try std.testing.expectApproxEqAbs(700 * small, held.x, 1.5);
    try std.testing.expectApproxEqAbs(100 * small, held.y, 1.5);
}

test "ops.carry: for a player who asked for larger words the thing is as large in the hand as in its list, and goes where it is let go" {
    var kit = try open(&.{ "bag", "hero" });
    defer kit.deinit();
    const larger = 1.25;
    player_ops.setOption(kit.session, 1, .text_size, larger);
    try kit.step(1);
    const from = [2]f32{ bagRow(0)[0] * larger, bagRow(0)[1] * larger };
    const to = [2]f32{ wornRow(0)[0] * larger, wornRow(0)[1] * larger };
    try pull(&kit, from, to);
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    const held = for (try nodesOf(&kit, &nodes)) |node| {
        if (node.part == .held) break node.rect;
    } else return error.NothingHeld;
    try std.testing.expectApproxEqAbs(700 * larger, held.x, 1.5);
    try std.testing.expectApproxEqAbs(100 * larger, held.y, 1.5);
    try std.testing.expectApproxEqAbs(400 * larger, held.w, 1.5);
    try std.testing.expectApproxEqAbs(60 * larger, held.h, 1.5);
    try letGo(&kit, to);
    try expectRows(&kit, "worn", "name", "Sword -");
}

test "ops.carry: a window that goes away takes what is in the hand with it, and a rollback puts nothing twice" {
    var kit = try open(&.{ "bag", "hero" });
    defer kit.deinit();
    try pull(&kit, bagRow(0), wornRow(0));
    try kit.session.ops().hideScreen(.{ .name = "bag" });
    try kit.step(2);
    try expect(!carry_ops.isCarrying(kit.session));
    try letGo(&kit, wornRow(0));
    try expectRows(&kit, "worn", "name", "- -");
    try kit.show("bag");
    try kit.step(2);
    try pull(&kit, bagRow(0), wornRow(0));
    kit.session.resimulating = true;
    try kit.inject(.{ .kind = .mouse_button, .name = "left", .phase = .release, .x = 900, .y = 130 });
    try kit.step(1);
    kit.session.resimulating = false;
    try expectRows(&kit, "worn", "name", "- -");
    try kit.step(1);
    try expectRows(&kit, "worn", "name", "Sword -");
}

test "ops.carry: a film takes the windows it hides out of the player's hands, with what is in them, and gives them back" {
    var kit = try open(&.{ "bag", "hero" });
    defer kit.deinit();
    try pull(&kit, bagRow(0), wornRow(0));
    try expect(carry_ops.isCarrying(kit.session));
    const film = try kit.film();
    try expect(!carry_ops.isCarrying(kit.session));
    try letGo(&kit, wornRow(0));
    // Nobody works a window that is not seen.
    try drag(&kit, bagRow(1), wornRow(1));
    try expect(!carry_ops.isCarrying(kit.session) and kit.shown("bag"));
    try expectRows(&kit, "bag", "name", "Sword Boots Arrow -");
    try expectRows(&kit, "worn", "name", "- -");
    timeline_control.stop(&kit.session.world, film);
    try kit.step(2);
    try drag(&kit, bagRow(1), wornRow(1));
    try expectRows(&kit, "bag", "name", "Sword - Arrow -");
    try expectRows(&kit, "worn", "name", "- Boots");
}
