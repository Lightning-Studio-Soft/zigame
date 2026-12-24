//! What a game's screens show, through a playing Session: `ui_ops.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const ui = @import("../ui/mod.zig");
const kit_mod = @import("screen_test_kit.zig");

const Kit = kit_mod.Kit;
const gameScene = kit_mod.gameScene;

/// A screen with one list of `items`, 40 px rows with a name and a price.
fn listScreen(comptime items: []const u8) []const u8 {
    return "{\"zigame_scene\":1,\"entities\":[" ++
        "{\"id\":0,\"name\":\"Stock\",\"components\":{\"List\":{\"items\":\"" ++ items ++ "\"," ++
        "\"size\":[400,300],\"width_mode\":\"pixels\",\"height_mode\":\"pixels\",\"row_height\":40}}}," ++
        "{\"id\":1,\"name\":\"Row\",\"parent\":0,\"components\":{\"Panel\":{\"layout\":\"row\",\"padding\":0,\"size\":[100,40],\"width_mode\":\"percent\"}}}," ++
        "{\"id\":2,\"name\":\"Name\",\"parent\":1,\"components\":{\"Text\":{\"text\":\"{item.name}\",\"size\":[200,40],\"width_mode\":\"pixels\",\"height_mode\":\"pixels\"}}}," ++
        "{\"id\":3,\"name\":\"Price\",\"parent\":1,\"components\":{\"Text\":{\"text\":\"{item.price}\",\"size\":[100,40],\"width_mode\":\"pixels\",\"height_mode\":\"pixels\"}}}]}";
}

fn screens(comptime name: []const u8) []const u8 {
    return gameScene("\"Screens\":{\"screens\":[{\"name\":\"" ++ name ++ "\",\"path\":\"ui/" ++ name ++ ".json\"}]}");
}

/// The text of every node called `name`, in the order they are drawn.
fn said(kit: *Kit, screen: []const u8, name: []const u8, buffer: []u8) ![]const u8 {
    const nodes = try nodesOf(kit, screen);
    var writer = std.Io.Writer.fixed(buffer);
    for (nodes) |node| {
        if (!std.mem.eql(u8, node.name, name) or !node.isSeen()) continue;
        if (writer.end > 0) try writer.writeByte(' ');
        try writer.writeAll(node.text);
    }
    return writer.buffered();
}

fn nodesOf(kit: *Kit, screen: []const u8) ![]const ui.layout.Node {
    const session = kit.session;
    const instance = session.screens.find(screen) orelse return error.NotShown;
    return @import("ui_ops.zig").layoutOf(session, &instance.world, &instance.view, instance.focus, session.ui_width, session.ui_height, .player, null);
}

test "ui.ops: a list shows the rows of a file of the project" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = comptime screens("shop") },
        .{ .path = "ui/shop.json", .text = comptime listScreen("data/stock.json#wares") },
        .{ .path = "data/stock.json", .text =
        \\{"wares":[{"id":"sword","name":"Sword","price":120},{"id":"rope","name":"Rope","price":4}]}
        },
    });
    defer kit.deinit();
    try kit.show("shop");
    try kit.step(1);
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("Sword Rope", try said(&kit, "shop", "Name", &buffer));
    try std.testing.expectEqualStrings("120 4", try said(&kit, "shop", "Price", &buffer));
}

test "ui.ops: a list shows a component of the game's, and follows it" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = comptime gameScene(
            "\"Screens\":{\"screens\":[{\"name\":\"bag\",\"path\":\"ui/bag.json\"}]}," ++
                "\"Levels\":{\"levels\":[{\"name\":\"Meadow\",\"scene\":\"scenes/main.json\"},{\"name\":\"Canyon\",\"scene\":\"scenes/main.json\"}]}",
        ) },
        .{ .path = "ui/bag.json", .text = comptime listScreen("Game/Levels.levels") },
    });
    defer kit.deinit();
    try kit.show("bag");
    try kit.step(1);
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("Meadow Canyon", try said(&kit, "bag", "Name", &buffer));

    // Not one row is read again while the component is as it was, whatever else
    // the world does.
    const world = &kit.session.world;
    const set = kit.session.screen_state.tables.find("Game/Levels.levels").?;
    const revision = set.revision;
    _ = try world.createEntity();
    try kit.step(30);
    try std.testing.expectEqual(revision, set.revision);

    const levels = world.getComponentMut(world.entitiesWith(components.Levels)[0], components.Levels).?;
    levels.levels[1].name_len = 3;
    try kit.step(1);
    try std.testing.expectEqualStrings("Meadow Can", try said(&kit, "bag", "Name", &buffer));
}

test "ui.ops: a screen at rest is laid out once" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = comptime screens("shop") },
        .{ .path = "ui/shop.json", .text = comptime listScreen("data/stock.json#wares") },
        .{ .path = "data/stock.json", .text =
        \\{"wares":[{"id":"sword","name":"Sword","price":120},{"id":"rope","name":"Rope","price":4}]}
        },
    });
    defer kit.deinit();
    try kit.show("shop");
    try kit.step(5);
    const instance = kit.session.screens.find("shop").?;
    const passes = instance.view.stats.passes;
    const unchanged = instance.view.stats.unchanged;
    try kit.step(60);
    try std.testing.expectEqual(passes, instance.view.stats.passes);
    try std.testing.expect(instance.view.stats.unchanged >= unchanged + 60);
}

/// Widgets a script writes to, as a game's HUD often is.
const hud_files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = gameScene("\"Health\":{\"current\":10,\"max\":40},\"Screens\":{\"screens\":[{\"name\":\"hud\",\"path\":\"ui/hud.json\"}]}") },
    .{ .path = "ui/hud.json", .text =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Life","components":{"Bar":{"source":"Game/Health.current","max_source":"Game/Health.max"}}},
    \\{"id":1,"name":"Wind","components":{"Bar":{"max_source":"Game/Health.max"}}},
    \\{"id":2,"name":"Score","components":{"Text":{"text":"0"}}},
    \\{"id":3,"name":"Face","components":{"Image":{"texture":"assets/calm.png"}}},
    \\{"id":4,"name":"Stop","components":{"Button":{"label":"Stop"}}},
    \\{"id":5,"name":"Note","components":{"TextField":{"offset":[24,300]}}}]}
    },
};

/// How full the bar called `name` of the `hud` is.
fn fullness(kit: *Kit, name: []const u8) !f32 {
    for (try nodesOf(kit, "hud")) |node| if (std.mem.eql(u8, node.name, name)) return node.fill;
    return error.NoSuchBar;
}

test "ui.ops: a bar a script fills is full where the script says, or else where the game does" {
    var kit = try Kit.init(&hud_files);
    defer kit.deinit();
    try kit.show("hud");
    try kit.step(1);
    try std.testing.expectEqual(@as(f32, 0.25), try fullness(&kit, "Life"));
    // For one of them it knows how much there can be as well.
    try kit.expectLua("return zigame.ui.set_bar(\"hud\", \"Life\", 60, 120) and zigame.ui.set_bar(\"Wind\", 10)", "true");
    try kit.step(1);
    try std.testing.expectEqual(@as(f32, 0.5), try fullness(&kit, "Life"));
    try std.testing.expectEqual(@as(f32, 0.25), try fullness(&kit, "Wind"));
    const world = &kit.session.world;
    world.getComponentMut(world.entitiesWith(components.Health)[0], components.Health).?.max = 20;
    try kit.step(1);
    try std.testing.expectEqual(@as(f32, 0.5), try fullness(&kit, "Life"));
    try std.testing.expectEqual(@as(f32, 0.5), try fullness(&kit, "Wind"));
}

test "ui.ops: a script that says the same every frame has nothing laid out again" {
    var kit = try Kit.init(&hud_files);
    defer kit.deinit();
    try kit.show("hud");
    try kit.step(5);
    const stats = &kit.session.screens.find("hud").?.view.stats;
    const says =
        \\zigame.ui.set_text("hud", "Score", "12")
        \\zigame.ui.set_text("hud", "Stop", "Go on")
        \\zigame.ui.set_text("hud", "Note", "the mill")
        \\zigame.ui.set_image("hud", "Face", "assets/glad.png")
        \\zigame.ui.set_visible("hud", "Wind", false)
        \\zigame.ui.set_bar("hud", "Life", 30, 40)
        \\return zigame.ui.get_text("hud", "Score") .. " " .. zigame.ui.get_text("hud", "Stop")
    ;
    const before = stats.passes;
    try kit.expectLua(says, "\"12 Go on\"");
    try kit.step(1);
    const passes = stats.passes;
    try std.testing.expect(passes > before);
    for (0..20) |_| {
        try kit.expectLua(says, "\"12 Go on\"");
        try kit.step(1);
    }
    try std.testing.expectEqual(passes, stats.passes);
    try std.testing.expectEqual(@as(f32, 0.75), try fullness(&kit, "Life"));
    try std.testing.expectError(error.NoSuchBar, fullness(&kit, "Wind"));
}

/// A shop played with a script beside it: what is chosen, what is bought and what
/// is used each leave a word in a variable.
const shop_files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = gameScene(
        "\"Screens\":{\"screens\":[{\"name\":\"shop\",\"path\":\"ui/shop.json\"}]}," ++
            "\"Script\":{\"path\":\"scripts/shop.lua\"}," ++
            "\"Variables\":{\"vars\":[{\"name\":\"picked\",\"kind\":\"text\"},{\"name\":\"bought\",\"kind\":\"text\"},{\"name\":\"used\",\"kind\":\"text\"},{\"name\":\"coins\",\"number\":7}]}",
    ) },
    .{ .path = "scripts/shop.lua", .text =
    \\function on_start(self)
    \\  local rows = {}
    \\  for index = 1, 300 do rows[index] = { id = "thing" .. index, name = "Thing " .. index, price = index * 10 } end
    \\  zigame.ui.set_items("stock", rows)
    \\  zigame.on("ui_activate", function(event)
    \\    zigame.vars.set("used", event.screen .. "/" .. event.widget .. " " .. event.item.id .. " at " .. event.row)
    \\  end)
    \\end
    },
    .{ .path = "ui/shop.json", .text =
    \\{"zigame_scene":1,"entities":[
    \\ {"id":0,"name":"Stock","components":{"List":{"items":"stock","select":"one","row_height":40,"size":[600,400],
    \\   "reactions":[{"on":"select","do":"set_variable","target":"picked","value":"{item.name} of {Stock.count}, {coins}"}]}}},
    \\ {"id":1,"name":"Row","parent":0,"components":{"Panel":{"layout":"row","justify":"start","size":[100,40],"height_mode":"pixels"}}},
    \\ {"id":2,"name":"Name","parent":1,"components":{"Text":{"text":"{item.name}","size":[300,40],"width_mode":"pixels","text_align":"left"}}},
    \\ {"id":3,"name":"Buy","parent":1,"components":{"Button":{"label":"{item.price} gold","size":[160,40],
    \\   "reactions":[{"on":"click","do":"set_variable","target":"bought","value":"{item.id} #{index}"}]}}},
    \\ {"id":4,"name":"Detail","components":{"Text":{"text":"{Stock.selected.name}","anchor":"bottom","pivot":"bottom","size":[400,40]}}}
    \\]}
    },
};

fn variable(kit: *Kit, name: []const u8) []const u8 {
    const table = components.variables_mod.tableConst(&kit.session.world) orelse return "";
    return if (table.get(name)) |found| found.getText() else "";
}

test "ui.ops: a pad alone walks a list, chooses, buys and uses, and rows and scripts know which" {
    var kit = try Kit.init(&shop_files);
    defer kit.deinit();
    try kit.show("shop");
    try kit.step(3);
    for (0..24) |_| try kit.tap(.{ .kind = .gamepad_button, .name = "dpdown" }, 4);
    try kit.tap(.{ .kind = .gamepad_button, .name = "south" }, 4);
    try std.testing.expectEqualStrings("Thing 25 of 300, 7", variable(&kit, "picked"));
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings("Thing 25", try said(&kit, "shop", "Detail", &buffer));

    // Again on the chosen one: used, and the script is told which.
    try kit.tap(.{ .kind = .gamepad_button, .name = "south" }, 4);
    try std.testing.expectEqualStrings("shop/Stock thing25 at 25", variable(&kit, "used"));

    // To the row's own button, and one row on with it.
    try kit.tap(.{ .kind = .gamepad_button, .name = "dpright" }, 4);
    try kit.tap(.{ .kind = .gamepad_button, .name = "dpdown" }, 4);
    try kit.tap(.{ .kind = .gamepad_button, .name = "south" }, 4);
    try std.testing.expectEqualStrings("thing26 #26", variable(&kit, "bought"));
    try std.testing.expectEqualStrings("Thing 26 of 300, 7", variable(&kit, "picked"));
}

test "ui.ops: the mouse's wheel and a press reach the row that is under it then" {
    var kit = try Kit.init(&shop_files);
    defer kit.deinit();
    try kit.show("shop");
    try kit.step(3);
    try kit.inject(.{ .kind = .mouse_move, .x = 760, .y = 400 });
    try kit.step(2);
    for (0..3) |_| {
        try kit.inject(.{ .kind = .gamepad_axis, .name = "MouseWheel", .value = -1 });
        try kit.step(1);
    }
    try kit.inject(.{ .kind = .gamepad_axis, .name = "MouseWheel", .value = 0 });
    try kit.step(20);
    const session = kit.session;
    const instance = session.screens.find("shop").?;
    const held = instance.view.lists.values()[0];
    try std.testing.expectEqual(@as(f64, 270), held.scroll.offset);
    const pointed = instance.view.hover_row.row;
    try std.testing.expect(pointed != 0);
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = 760, .y = 400 }, 3);
    try std.testing.expect(held.isSelected(pointed));
    // Dragged by the page, nothing else is chosen.
    try kit.inject(.{ .kind = .mouse_button, .name = "left", .x = 760, .y = 400, .frames = 12 });
    try kit.step(2);
    for (0..8) |step| {
        try kit.inject(.{ .kind = .mouse_move, .x = 760, .y = 400 - @as(f32, @floatFromInt(step)) * 15 });
        try kit.step(1);
    }
    try kit.step(10);
    try std.testing.expect(held.scroll.offset > 300);
    try std.testing.expect(held.isSelected(pointed));
}

test "ui.ops: a script chooses rows by their place, is told every one of them, and no place that is not there is one" {
    var kit = try Kit.init(&shop_files);
    defer kit.deinit();
    const many = try std.mem.replaceOwned(u8, std.testing.allocator, shop_files[2].text, "\"select\":\"one\"", "\"select\":\"many\"");
    defer std.testing.allocator.free(many);
    try kit.save("ui/shop.json", many);
    try kit.show("shop");
    try kit.step(2);
    try kit.expectLua("for place = 1, 300 do assert(zigame.ui.select('Stock', place)) end return #zigame.ui.selected_places('Stock')", "300");
    try kit.expectLua("local places = zigame.ui.selected_places('shop', 'Stock') return places[1] == 1 and places[257] == 257 and places[300] == 300", "true");
    try kit.expectLua("local row, place = zigame.ui.selected('Stock') return row.id == 'thing1' and place == 1", "true");
    try kit.expectLua(
        \\for _, place in ipairs({ 0, 301, -1, math.maxinteger, math.mininteger }) do
        \\  assert(not zigame.ui.select("Stock", place) and not zigame.ui.scroll_to("Stock", place))
        \\end
        \\return #zigame.ui.selected_places("Stock")
    , "300");
    try kit.expectLua("return zigame.ui.select('Stock', nil) and zigame.ui.selected('Stock') == nil and #zigame.ui.selected_places('Stock') == 0", "true");
    try kit.expectLua("return zigame.ui.scroll_to('Stock', 200)", "true");
    try kit.step(90);
    var buffer: [512]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, try said(&kit, "shop", "Name", &buffer), "Thing 200") != null);
}

test "ui.ops: a shop at rest is laid out once, and its frames allocate nothing" {
    var kit = try Kit.init(&shop_files);
    defer kit.deinit();
    try kit.show("shop");
    try kit.step(30);
    const view = &kit.session.screens.find("shop").?.view;
    const passes = view.stats.passes;
    const before = kit.session.counting.count;
    try kit.step(60);
    try std.testing.expectEqual(passes, view.stats.passes);
    try std.testing.expectEqual(before, kit.session.counting.count);
}

test "ui.ops: a screen edited while it is up keeps the row at the top, what is chosen and the focus" {
    var kit = try Kit.init(&shop_files);
    defer kit.deinit();
    try kit.show("shop");
    try kit.step(2);
    // Eleven rows are in sight: forty rows down, one of them chosen.
    for (0..40) |_| try kit.tap(.{ .kind = .gamepad_button, .name = "dpdown" }, 1);
    try kit.tap(.{ .kind = .gamepad_button, .name = "south" }, 1);
    try kit.step(40);
    const session = kit.session;
    const instance = session.screens.find("shop").?;
    const focus_row = instance.view.focus_row;
    const list = instance.view.lists.values()[0];
    const top = list.anchor;
    try std.testing.expect(focus_row != 0 and top > 20 and list.isSelected(focus_row));

    const taller = try std.mem.replaceOwned(u8, std.testing.allocator, shop_files[2].text, "\"row_height\":40", "\"row_height\":56");
    defer std.testing.allocator.free(taller);
    // The list is another entity now, too.
    const other = try std.mem.replaceOwned(u8, std.testing.allocator, taller, "{\"zigame_scene\":1,\"entities\":[", "{\"zigame_scene\":1,\"entities\":[{\"id\":9,\"name\":\"Title\",\"components\":{\"Text\":{\"text\":\"Shop\"}}},");
    defer std.testing.allocator.free(other);
    try kit.save("ui/shop.json", other);
    try kit.step(2);
    try std.testing.expectEqual(@as(u32, 1), session.hot_reload.screen_reloads);
    const after = instance.view.lists.values()[0];
    try std.testing.expectEqual(@as(f64, 60), after.geometry.pitch);
    try std.testing.expectEqual(top, after.anchor);
    try std.testing.expect(after.isSelected(focus_row));
    try std.testing.expectEqual(focus_row, instance.view.focus_row);
    try std.testing.expectEqualStrings("Stock", kit.focus("shop"));
    // And it is walked on from there.
    try kit.tap(.{ .kind = .gamepad_button, .name = "dpdown" }, 1);
    try std.testing.expectEqual(focus_row + 1, instance.view.focus_row);
}

test "ui.ops: a list follows its file as it is saved, and keeps its rows while the file is half written" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = comptime screens("shop") },
        .{ .path = "ui/shop.json", .text = comptime listScreen("data/stock.json") },
        .{ .path = "data/stock.json", .text =
        \\[{"id":"sword","name":"Sword","price":120}]
        },
    });
    defer kit.deinit();
    try kit.show("shop");
    try kit.step(1);
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("Sword", try said(&kit, "shop", "Name", &buffer));
    try kit.save("data/stock.json", "[{\"id\":\"sword\",\"name\":\"Swo");
    try kit.step(1);
    try std.testing.expectEqualStrings("Sword", try said(&kit, "shop", "Name", &buffer));
    try kit.save("data/stock.json",
        \\[{"id":"sword","name":"Sword","price":90},{"id":"rope","name":"Rope","price":4}]
    );
    try kit.step(1);
    try std.testing.expectEqualStrings("Sword Rope", try said(&kit, "shop", "Name", &buffer));
    try std.testing.expectEqualStrings("90 4", try said(&kit, "shop", "Price", &buffer));
}

/// 60 swords, the odd ones cheap.
fn manySwords(allocator: std.mem.Allocator) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("[");
    for (0..60) |place| {
        if (place > 0) try out.writer.writeAll(",");
        try out.writer.print("{{\"id\":\"s{d}\",\"name\":\"Sword {d}\",\"price\":{d}}}", .{ place, place, if (place % 2 == 0) @as(u32, 900) else 10 });
    }
    try out.writer.writeAll("]");
    return out.toOwnedSlice();
}

test "ui.ops: the layout answer says what a list holds, and shows one of its rows" {
    const allocator = std.testing.allocator;
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = comptime screens("shop") },
        .{ .path = "ui/shop.json", .text = comptime listScreen("data/stock.json") },
        .{ .path = "ui/bag.json", .text = comptime listScreen("bag") },
        .{ .path = "data/stock.json", .text = "[]" },
    });
    defer kit.deinit();
    const stock = try manySwords(allocator);
    defer allocator.free(stock);
    try kit.save("data/stock.json", stock);
    const session = kit.session;
    const ops = session.ops();

    // Not up: measured from the file all the same.
    const cold = try ops.screenLayout(allocator, .{ .screen = "shop", .width = 1920, .height = 1080 });
    defer @TypeOf(session.*).freeScreenLayout(allocator, cold);
    try std.testing.expectEqual(@as(usize, 1), cold.lists.len);
    const list = cold.lists[0];
    try std.testing.expectEqualStrings("Stock", list.name);
    try std.testing.expectEqualStrings("data/stock.json", list.items);
    try std.testing.expectEqual(@as(?u32, 60), list.rows);
    try std.testing.expectEqual(@as(u32, 60), list.shown);
    // 300 px of rows 40 px tall, 4 px apart: most of the seventh.
    try std.testing.expectEqual([2]u32{ 1, 7 }, .{ list.first, list.last });
    try std.testing.expectEqual(@as(usize, 1), countNamed(cold, "Name"));
    try expectNothingWrong(cold);

    const every = try ops.screenLayout(allocator, .{ .screen = "shop", .width = 1920, .height = 1080, .detail = true });
    defer @TypeOf(session.*).freeScreenLayout(allocator, every);
    try std.testing.expectEqual(@as(usize, 7), countNamed(every, "Name"));

    // A script fills this one, and none has: its row is measured all the same, by
    // what the template says.
    const bag = try ops.screenLayout(allocator, .{ .screen = "bag", .width = 1920, .height = 1080 });
    defer @TypeOf(session.*).freeScreenLayout(allocator, bag);
    try std.testing.expectEqual(@as(?u32, null), bag.lists[0].rows);
    try std.testing.expectEqual(@as(usize, 1), countNamed(bag, "Name"));
    try expectNothingWrong(bag);

    // Up, and scrolled: what is in sight now.
    try kit.show("shop");
    try kit.step(1);
    const instance = session.screens.find("shop").?;
    const held = instance.view.lists.values()[0];
    held.wanted = session.screen_state.tables.find("data/stock.json").?.rows.items[20].identity;
    instance.view.touch();
    // It glides there, and a little of the next row shows that there is one.
    try kit.step(40);
    const up = try ops.screenLayout(allocator, .{ .screen = "shop", .width = session.ui_width, .height = session.ui_height });
    defer @TypeOf(session.*).freeScreenLayout(allocator, up);
    try std.testing.expectEqual([2]u32{ 16, 21 }, .{ up.lists[0].first, up.lists[0].last });
    for (up.widgets) |widget| {
        if (std.mem.eql(u8, widget.name, "Name")) try std.testing.expectEqual(@as(u32, 15), widget.row);
    }
}

test "ui.ops: a list in a list's row answers for the row it stands in, and no script chooses in it" {
    const allocator = std.testing.allocator;
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = comptime screens("party") },
        .{ .path = "ui/party.json", .text =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Root","components":{"Screen":{}}},
        \\{"id":1,"name":"Party","parent":0,"components":{"List":{"items":"data/party.json","select":"one","size":[600,400]}}},
        \\{"id":2,"name":"Member","parent":1,"components":{"Panel":{"layout":"column","size":[100,0],"height_mode":"fit","padding":0,"gap":0}}},
        \\{"id":3,"name":"Name","parent":2,"components":{"Text":{"text":"{item.name}","size":[100,40],"height_mode":"pixels"}}},
        \\{"id":4,"name":"Buffs","parent":2,"components":{"List":{"items":"data/buffs.json","filter":"who = {item.id}","size":[100,0],"width_mode":"percent","height_mode":"fit","gap":0}}},
        \\{"id":5,"name":"Buff","parent":4,"components":{"Text":{"text":"{item.name}","size":[100,30],"height_mode":"pixels"}}}]}
        },
        .{ .path = "data/party.json", .text =
        \\[{"id":"ann","name":"Ann"},{"id":"ben","name":"Ben"}]
        },
        .{ .path = "data/buffs.json", .text =
        \\[{"who":"ann","name":"Haste"},{"who":"ben","name":"Thorns"},{"who":"ann","name":"Shield"}]
        },
    });
    defer kit.deinit();
    try kit.show("party");
    try kit.step(1);
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("Haste Shield Thorns", try said(&kit, "party", "Buff", &buffer));

    const ops = kit.session.ops();
    const laid = try ops.screenLayout(allocator, .{ .screen = "party", .width = 1920, .height = 1080 });
    defer @TypeOf(kit.session.*).freeScreenLayout(allocator, laid);
    try std.testing.expectEqual(@as(usize, 2), laid.lists.len);
    const buffs = laid.lists[1];
    try std.testing.expectEqualStrings("Buffs", buffs.name);
    try std.testing.expectEqual(@as(?u32, 3), buffs.rows);
    try std.testing.expectEqual([3]u32{ 2, 1, 2 }, .{ buffs.shown, buffs.first, buffs.last });
    // One row of each, which is one person with one buff.
    for ([_][]const u8{ "Name", "Buff" }) |name| try std.testing.expectEqual(@as(usize, 1), countNamed(laid, name));
    try expectNothingWrong(laid);
    const every = try ops.screenLayout(allocator, .{ .screen = "party", .width = 1920, .height = 1080, .detail = true });
    defer @TypeOf(kit.session.*).freeScreenLayout(allocator, every);
    try std.testing.expectEqual(@as(usize, 3), every.lists.len);
    try std.testing.expectEqual(@as(u32, 1), every.lists[2].shown);
    for (every.widgets) |widget| if (std.mem.eql(u8, widget.text, "Shield")) try std.testing.expectEqual(@as(u32, 2), widget.row);

    try kit.expectLua("return zigame.ui.select('Party', 2) and zigame.ui.selected('Party').name", "\"Ben\"");
    try kit.expectLua("return zigame.ui.select('Buffs', 1)", "false");
}

fn countNamed(laid: @import("api.zig").ScreenLayout, name: []const u8) usize {
    var count: usize = 0;
    for (laid.widgets) |widget| count += @intFromBool(std.mem.eql(u8, widget.name, name));
    return count;
}

fn expectNothingWrong(laid: @import("api.zig").ScreenLayout) !void {
    for (laid.findings) |finding| std.debug.print("{s}: {s} {s}\n", .{ finding.rule, finding.widget, finding.detail });
    try std.testing.expectEqual(@as(usize, 0), laid.findings.len);
}

/// The first block of `language` after `heading` in docs/UI.md.
fn blockOf(heading: []const u8, language: []const u8) ![]const u8 {
    const doc = @import("../project/engine_docs.zig").find("UI.md") orelse return error.NoDoc;
    const section = std.mem.indexOf(u8, doc.bytes, heading) orelse return error.NoHeading;
    var fence_buffer: [32]u8 = undefined;
    const fence = try std.fmt.bufPrint(&fence_buffer, "```{s}\n", .{language});
    const start = (std.mem.indexOfPos(u8, doc.bytes, section, fence) orelse return error.NoBlock) + fence.len;
    const end = std.mem.indexOfPos(u8, doc.bytes, start, "```") orelse return error.NoBlock;
    return doc.bytes[start..end];
}

test "ui.ops: the bag in the docs works as it is written" {
    const allocator = std.testing.allocator;
    const rows = try blockOf("### Where the rows come from", "lua");
    const script = try std.mem.concat(allocator, u8, &.{ "function on_start(self)\n", rows, "end\n" });
    defer allocator.free(script);
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = comptime gameScene("\"Script\":{\"path\":\"scripts/bag.lua\"},\"Variables\":{\"vars\":[{\"name\":\"use\",\"kind\":\"text\"}]}") },
        .{ .path = "scripts/bag.lua", .text = script },
        .{ .path = "ui/bag.json", .text = try blockOf("\n## Lists\n", "json") },
    });
    defer kit.deinit();
    try kit.show("bag");
    try kit.step(3);
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Sword Arrow", try said(&kit, "bag", "Name", &buffer));
    // One sword shows no count.
    try std.testing.expectEqualStrings("x39", try said(&kit, "bag", "Count", &buffer));
    try std.testing.expectEqualStrings("Bag (2)", try said(&kit, "bag", "Title", &buffer));
    const Session = @TypeOf(kit.session.*);
    for ([_][2]u32{ .{ 800, 600 }, .{ 1920, 1080 }, .{ 3440, 1440 } }) |size| {
        const laid = try kit.session.ops().screenLayout(allocator, .{ .screen = "bag", .width = size[0], .height = size[1] });
        defer Session.freeScreenLayout(allocator, laid);
        try expectNothingWrong(laid);
    }
    // The game plays on, and the pad works the window: down to the arrow, used.
    try std.testing.expect(!kit.session.screens.pausesWorld());
    try kit.tap(.{ .kind = .gamepad_button, .name = "dpdown" }, 3);
    try kit.tap(.{ .kind = .gamepad_button, .name = "south" }, 3);
    try kit.tap(.{ .kind = .gamepad_button, .name = "south" }, 3);
    try std.testing.expectEqualStrings("arrow", variable(&kit, "use"));

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const checked = try kit.session.ops().check(arena.allocator());
    for (checked.diagnostics) |found| {
        if (std.mem.indexOf(u8, found.path orelse "", "ui/bag.json") == null) continue;
        std.debug.print("{s}: {s}\n", .{ found.path.?, found.message });
        return error.CheckComplains;
    }
}

/// What a script can call for its screens (`zigame.ui.…`), as a Lua list of names.
fn screenCalls(arena: std.mem.Allocator) ![]const u8 {
    const older = @embedFile("../scripting/bindings.zig");
    const from = std.mem.indexOf(u8, older, "// `zigame.ui.*`") orelse return error.NoScreenCalls;
    const to = std.mem.indexOfPos(u8, older, from, "lua.setField(-2, \"ui\")") orelse return error.NoScreenCalls;
    var out: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ older[from..to], @embedFile("../scripting/ui_bindings.zig") }) |source| {
        var lines = std.mem.splitSequence(u8, source, "setFn(lua, \"");
        _ = lines.next();
        while (lines.next()) |line| try out.print(arena, "\"{s}\",", .{line[0 .. std.mem.indexOfScalar(u8, line, '"') orelse 0]});
    }
    return out.items;
}

/// Each function of `zigame.ui` for each name of the screen, with one odd value (`{d}`, 0 is
/// nil) and another beside it.
const odd_calls =
    \\local names = {{ {s} }}
    \\local places = {{ "bag", "Items", "Find", "Loud", "Pages", "Box", "Life", "Hero", "nobody" }}
    \\local odd = {{ 0/0, 1/0, -1/0, -1, 0, 1.5, 2^53, 1e30, math.mininteger, "", "bag", "nan", "1e30", "\255\254", string.rep("long ", 2000), true, {{}},
    \\  {{ 1, nil, 3 }}, {{ [7] = "seven" }}, {{ x = 1e30, y = -1e30, w = -5, h = 0 }}, {{ x = 0/0 }},
    \\  {{ {{ name = "Sword", id = 0/0, count = 1/0 }}, {{ name = "\255", id = "a" }} }}, function() end }}
    \\local at = {d}
    \\local value, other = odd[at], odd[at * 7 % #odd + 1]
    \\for _, name in ipairs(names) do
    \\  local call = zigame.ui[name]
    \\  assert(type(call) == "function", name)
    \\  for _, first in ipairs((name == "show" or name == "toggle") and {{ "bag" }} or places) do
    \\    if not zigame.ui.shown("bag") then assert(zigame.ui.show("bag")) end
    \\    pcall(call, first, value)
    \\    pcall(call, "bag", first, value, other)
    \\    pcall(call, "bag", first, other, value)
    \\  end
    \\  pcall(call, value, other)
    \\end
    \\if not zigame.ui.shown("bag") then assert(zigame.ui.show("bag")) end
    \\for _, name in ipairs(places) do zigame.ui.set_visible("bag", name, true) end
    \\return {{ #names, #odd }}
;

test "ui.ops: a script may call anything for its screens with anything, and what is there can be drawn" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = comptime screens("bag") },
        .{ .path = "ui/bag.json", .text =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Bag","components":{"Screen":{"layer":"window","captures_input":false,"interactive":"focus","pauses_world":false}}},
        \\{"id":1,"name":"Box","parent":0,"components":{"Panel":{"layout":"column","size":[600,700],"width_mode":"pixels","height_mode":"pixels"},"Window":{"title":"Bag","resizes":true}}},
        \\{"id":2,"name":"Items","parent":1,"components":{"List":{"items":"bag","select":"many","row_height":40,"size":[100,200],"width_mode":"percent","height_mode":"pixels"}}},
        \\{"id":3,"name":"Name","parent":2,"components":{"Text":{"text":"{item.name} {item.count:,}"}}},
        \\{"id":4,"name":"Find","parent":1,"components":{"TextField":{"size":[100,40],"width_mode":"percent"}}},
        \\{"id":5,"name":"Loud","parent":1,"components":{"Slider":{"size":[100,40],"width_mode":"percent"}}},
        \\{"id":6,"name":"Pages","parent":1,"components":{"Tabs":{"tabs":[{"label":"One","value":"one"},{"label":"Two","value":"two"}],"size":[100,40],"width_mode":"percent"}}},
        \\{"id":7,"name":"Life","parent":1,"components":{"Bar":{"size":[100,20],"width_mode":"percent"},"Motion":{"moves":[{"on":"call","kind":"pulse"}]}}},
        \\{"id":8,"name":"Hero","parent":1,"components":{"ModelView":{"model":"art/hero.glb","size":[100,100],"width_mode":"percent","height_mode":"pixels"}}}]}
        },
    });
    defer kit.deinit();
    const names = try screenCalls(arena.allocator());
    // Every function there is, and every odd value: a count that moves is one to look at.
    const counts = try std.fmt.allocPrint(arena.allocator(), "[{d},23]", .{std.mem.count(u8, names, ",")});
    for (0..24) |at| {
        errdefer std.debug.print("with odd value {d}\n", .{at});
        try kit.expectLua(try std.fmt.allocPrint(arena.allocator(), odd_calls, .{ names, at }), counts);
        try kit.step(3);
        const nodes = try nodesOf(&kit, "bag");
        try std.testing.expect(nodes.len > 8);
        for (nodes) |node| for ([_]f64{ node.rect.x, node.rect.y, node.rect.w, node.rect.h, node.fill, node.value }) |number| {
            errdefer std.debug.print("\"{s}\" is at {any}, full {d}, holds {d}\n", .{ node.name, node.rect, node.fill, node.value });
            try std.testing.expect(std.math.isFinite(number));
        };
    }
}
