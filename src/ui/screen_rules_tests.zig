//! What a screen is told, and what to write instead: `screen_rules.zig`.
const std = @import("std");
const button_names = @import("../runtime/button_names.zig");
const button_run = @import("button_run.zig");
const components = @import("../components/mod.zig");
const fonts_mod = @import("fonts.zig");
const layout = @import("layout.zig");
const reach = @import("reach.zig");
const screen_rules = @import("screen_rules.zig");
const setting_rows = @import("setting_rows.zig");
const theme_mod = @import("theme.zig");
const Page = @import("page_test_kit.zig").Page;

const testing = std.testing;

/// The page as it is told in the windows `sizes`, a line for each fault: the rule, the
/// widget, what is wrong and what to write.
fn expectSaid(page: *Page, sizes: []const [2]u32, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fonts = fonts_mod.Fonts.init(testing.allocator, null);
    defer fonts.deinit();
    var report = screen_rules.Report{ .arena = arena, .scratch = testing.allocator };
    _ = try page.frame(.{});
    for (sizes, 0..) |size, index| {
        page.width = size[0];
        page.height = size[1];
        const nodes = try page.layOut();
        try report.judge(&.{
            .world = &page.instance.world,
            .nodes = nodes,
            .theme = &page.theme,
            .fonts = &fonts,
            .scale = layout.scaleOf(&page.theme, size[0], size[1]),
            .window = @intCast(index),
        });
    }
    var out: std.ArrayList(u8) = .empty;
    for (try report.sorted()) |fault| {
        try out.print(arena, "{t} {s}", .{ fault.rule, fault.widget });
        if (fault.others != 0) try out.print(arena, " and {d} more", .{fault.others});
        try out.print(arena, ": {s} -> {s}\n", .{ fault.message, fault.fix });
    }
    try testing.expectEqualStrings(expected, std.mem.trimEnd(u8, out.items, "\n"));
}

fn nodesOf(ctx: *anyopaque) error{OutOfMemory}![]const layout.Node {
    const page: *Page = @ptrCast(@alignCast(ctx));
    return page.layOut();
}

/// What the page is told once somebody has walked all of it with a pad.
fn expectWalked(page: *Page, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fonts = fonts_mod.Fonts.init(testing.allocator, null);
    defer fonts.deinit();
    var report = screen_rules.Report{ .arena = arena, .scratch = testing.allocator };
    _ = try page.frame(.{});
    const scale = layout.scaleOf(&page.theme, page.width, page.height);
    const found = try reach.walk(arena, &page.instance, .{ .ctx = page, .nodes = nodesOf }, .{
        .is_arrows = true,
        .is_pad = true,
        .tables = &page.store,
        .scale = scale,
        .room = .{ @floatFromInt(page.width), @floatFromInt(page.height) },
    });
    try report.judgeReach(&.{ .world = &page.instance.world, .nodes = try page.layOut(), .theme = &page.theme, .fonts = &fonts, .scale = scale }, &found);
    var out: std.ArrayList(u8) = .empty;
    for (try report.sorted()) |fault| try out.print(arena, "{t} {s}: {s} -> {s}\n", .{ fault.rule, fault.widget, fault.message, fault.fix });
    try testing.expectEqualStrings(expected, std.mem.trimEnd(u8, out.items, "\n"));
}

const full_hd = [_][2]u32{.{ 1920, 1080 }};
/// What a game is checked in when nobody says otherwise.
const every = [_][2]u32{ .{ 800, 600 }, .{ 1920, 1080 }, .{ 3440, 1440 }, .{ 3840, 2160 } };

fn textOf(words: []const u8, x: f32, y: f32, wide: f32, tall: f32) components.Text {
    var made = components.Text{ .anchor = .top_left, .pivot = .top_left, .offset = .{ x, y, 0, 0 }, .size = .{ wide, tall, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .wrap = false };
    made.setText(words);
    return made;
}

fn buttonOf(words: []const u8, x: f32, y: f32, wide: f32, tall: f32) components.Button {
    var made = components.Button{ .anchor = .top_left, .pivot = .top_left, .offset = .{ x, y, 0, 0 }, .size = .{ wide, tall, 0, 0 } };
    made.setLabel(words);
    return made;
}

test "ui.screen_rules: a button whose words do not fit says how wide it has to be, or that it can be as wide as its words" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Leave", page.root, buttonOf("Leave the market place", 200, 200, 120, 60));
    try expectSaid(&page, &every,
        \\clipped Leave: "Leave the market place" is 308 px wide and has 120 -> in its Button: "width_mode": "fit", or "size": [310, 60]
    );
}

test "ui.screen_rules: words on words, and one button on another, say how far to move the later one" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Gold", page.root, textOf("1,200 gold", 300, 300, 300, 40));
    _ = try page.add("Silver", page.root, textOf("40 silver", 300, 310, 300, 40));
    _ = try page.add("Buy", page.root, buttonOf("Buy", 300, 500, 200, 60));
    _ = try page.add("Sell", page.root, buttonOf("Sell", 470, 500, 200, 60));
    try expectSaid(&page, &full_hd,
        \\overlap Silver: its words are 19 px on those of Gold -> in its Text: "offset": [300, 329]
        \\overlap Sell: lies 31 px on Buy, where a press is of whichever is on top -> in its Button: "offset": [501, 500]
    );
}

test "ui.screen_rules: what leaves the window or its panel is told by how much, and what brings it back" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Close", page.root, buttonOf("Close", 1800, 40, 200, 60));
    const box = try page.add("Bag", page.root, components.Panel{ .size = .{ 300, 200, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .layout = .column, .gap = 10, .padding = 10 });
    for ([_][]const u8{ "Sword", "Rope", "Lamp", "Bread" }) |name| _ = try page.add(name, box, buttonOf(name, 0, 0, 200, 60));
    try expectSaid(&page, &full_hd,
        \\contained Close: goes 80 px past the right edge of the window -> in its Button: "offset": [1720, 40]
        \\contained Bag: what is in it is 270 px tall, and it has room for 180 -> in its Panel: "scroll": "vertical", or "size": [300, 290]
    );
}

test "ui.screen_rules: words that do not stand out are named once for every widget in those colours, with one that does" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const box = try page.add("Box", page.root, components.Panel{ .size = .{ 600, 400, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    for ([_][]const u8{ "Hint", "Note", "Aside" }, 0..) |name, index| {
        var made = textOf(name, 20, 20 + 60 * @as(f32, @floatFromInt(index)), 300, 40);
        components.ui_common.setString(&made.color, &made.color_len, "#3a3f4a");
        _ = try page.add(name, box, made);
    }
    // Over the game itself nobody knows, and an outline is there for just that. Nobody
    // knows what is painted in a picture either.
    _ = try page.add("Health", page.root, textOf("Health", 40, 40, 300, 40));
    var painting = components.Image{ .anchor = .top_left, .pivot = .top_left, .offset = .{ 20, 240, 0, 0 }, .size = .{ 320, 80, 0, 0 } };
    painting.setTexture("assets/painting.png");
    _ = try page.add("Painting", box, painting);
    var name_of_it = textOf("The mill", 30, 260, 300, 40);
    components.ui_common.setString(&name_of_it.color, &name_of_it.color_len, "#3a3f4a");
    _ = try page.add("Mill", box, name_of_it);
    try expectSaid(&page, &full_hd,
        \\contrast Hint and 2 more: its words, #3a3f4a on #212534, have a contrast of 1.4, and 4.5 is the least that is easy to read -> in its Text: "color": "text"
    );
}

test "ui.screen_rules: on a bar less is asked of words, and where they are lost the bar has to be darker, or they have an outline" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var loud = components.Setting{};
    loud.setLabel("Loudness");
    const option = try page.add("Loud", page.root, loud);
    try setting_rows.build(&page.instance.world);
    // As full as the player has it, which is what a session writes there.
    const bar = page.instance.world.getComponentMut(page.instance.world.getChildren(option).?[1], components.Bar).?;
    bar.setSource("");
    bar.value = 1;
    bar.resolved = true;
    try expectSaid(&page, &full_hd, "");
    // The engine's own words have no colour in the file: what is behind them has one.
    page.theme.accent = .{ 1, 0.9, 0.4, 1 };
    page.environment += 1;
    try expectSaid(&page, &full_hd,
        \\contrast Loud: its words, #eceff6 on #ffe666, have a contrast of 1.1, and 2.5 is the least that is easy to read -> in project.json, "theme": {"accent": "#a79743"}
    );
}

test "ui.screen_rules: words that no colour helps, half on a dark bar and half on a light one, are given an outline" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var health = components.Bar{ .value = 0.5, .max = 1, .resolved = true, .safe_area = false, .offset = .{ 300, 300, 0, 0 }, .size = .{ 400, 48, 0, 0 } };
    components.ui_common.setString(&health.color, &health.color_len, "#101010");
    // Neither white nor black nor any colour of the theme is read on both halves.
    components.ui_common.setString(&health.fill_color, &health.fill_color_len, "#cccccc");
    _ = try page.add("Health", page.root, health);
    var words = textOf("48 of 96", 300, 304, 400, 40);
    words.text_align = .center;
    const said = try page.add("Said", page.root, words);
    try expectSaid(&page, &full_hd,
        \\contrast Said: its words, #eceff6 on #cccccc, have a contrast of 1.4, and 2.5 is the least that is easy to read -> in its Text: "outline": 2, which is dark around light words and the other way round
    );
    page.instance.world.getComponentMut(said, components.Text).?.outline = 2;
    try expectSaid(&page, &full_hd, "");
}

test "ui.screen_rules: what the engine makes out of one widget is told as that widget, which is what the file has" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var loud = components.Setting{ .size = .{ 400, 0, 0, 0 } };
    loud.setLabel("How loud the music of the towns is");
    const option = try page.add("Loud", page.root, loud);
    try setting_rows.build(&page.instance.world);
    const world = &page.instance.world;
    world.getComponentMut(world.getChildren(option).?[2], components.Button).?.setLabel("80%");
    try expectSaid(&page, &full_hd,
        \\clipped Loud: "How loud the music of the towns is" is 449 px wide and has 176 -> in its Setting: "size": [1030, 0], or shorter words
    );
}

test "ui.screen_rules: one change that mends several is told once, with how many there are" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    for ([_][]const u8{ "Invert", "Shake", "Subtitles" }, 0..) |name, index| {
        const line = try page.add(name, page.root, components.Panel{ .anchor = .top_left, .pivot = .top_left, .offset = .{ 100, 100 + 100 * @as(f32, @floatFromInt(index)), 0, 0 }, .size = .{ 600, 40, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .layout = .row, .padding = 0 });
        var tick = components.Toggle{ .size = .{ 320, 56, 0, 0 } };
        tick.setLabel(name);
        _ = try page.add("Tick", line, tick);
    }
    try expectSaid(&page, &full_hd,
        \\contained Tick and 2 more: goes 8 px past the top edge of Invert -> in its Toggle: "height_mode": "fill", "size": [320, 40]
    );
}

test "ui.screen_rules: what is wrong in other windows is told for itself, though the same line mends it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Small", page.root, buttonOf("", 200, 200, 20, 20));
    _ = try page.add("Less", page.root, buttonOf("", 300, 200, 40, 40));
    try expectSaid(&page, &every,
        \\hit_target Small: is 11 x 11 pixels on the screen there, and a finger needs 24 x 24 -> in its Button: "size": [44, 44]
        \\hit_target Less: is 22 x 22 pixels on the screen there, and a finger needs 24 x 24 -> in its Button: "size": [44, 44]
    );
}

test "ui.screen_rules: a number on a corner of its picture is where it was put, and words that run into the next ones are too long" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const cell = try page.add("Cell", page.root, components.Panel{ .size = .{ 80, 80, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .padding = 0 });
    _ = try page.add("Gem", cell, components.Panel{ .anchor = .center, .pivot = .center, .size = .{ 40, 40, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    var count = textOf("12", 0, 0, 50, 24);
    count.text_size = 18;
    count.anchor = .bottom_right;
    count.pivot = .bottom_right;
    _ = try page.add("Count", cell, count);
    const line = try page.add("Line", page.root, components.Panel{ .layout = .row, .justify = .start, .padding = 0, .anchor = .top_left, .pivot = .top_left, .offset = .{ 100, 100, 0, 0 }, .size = .{ 400, 60, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    _ = try page.add("Name", line, textOf("The sword of kings", 0, 0, 100, 40));
    _ = try page.add("Price", line, textOf("1,200 gold", 0, 0, 200, 40));
    // Moving the price would do nothing in a row: the name is told, once.
    try expectSaid(&page, &full_hd,
        \\clipped Name: "The sword of kings" is 241 px wide and has 100 -> in its Text: "width_mode": "fit", or "size": [250, 40]
    );
}

test "ui.screen_rules: a line of an open list is made bigger in the theme, which has its size, and a narrow column in its list" {
    var page = try Page.init(800, 600);
    defer page.deinit();
    page.theme = try theme_mod.fromJson("{\"button_height\":48,\"styles\":{\"list_header\":{\"size\":16}}}");
    var quality = components.Dropdown{ .anchor = .top_left, .pivot = .top_left, .offset = .{ 100, 100, 0, 0 }, .size = .{ 320, 56, 0, 0 } };
    _ = quality.add(.of("Low", "low"));
    const entity = try page.add("Quality", page.root, quality);
    page.instance.view.popup = .{ .owner = .{ .entity = entity }, .lit = 0 };
    var goods = components.List{ .layout = .table, .row_height = 56 };
    goods.setItems("goods");
    _ = goods.addColumn("Name", "{item.name}", 0);
    _ = goods.addColumn("Level", "{item.level}", 40);
    _ = try page.add("Goods", page.root, goods);
    _ = try page.fill("goods", 3);
    try expectSaid(&page, &.{.{ 800, 600 }},
        \\hit_target Goods: its column "Level" is 22 x 24 pixels on the screen there, and a finger needs 24 x 24 -> in that column of its List: "width": 44
        \\hit_target Quality: its line "Low" is 171 x 21 pixels on the screen there, and a finger needs 24 x 24 -> in project.json, "theme": {"button_height": 55}
    );
}

test "ui.screen_rules: rows and cells that a finger misses are made bigger in their list, or in what they are made of" {
    var rows = try Page.init(800, 600);
    defer rows.deinit();
    const goods = try rows.list("Goods", "goods", 400, 300);
    const list = rows.instance.world.getComponentMut(goods, components.List).?;
    list.select = .one;
    list.row_height = 40;
    _ = try rows.line("Name", goods, "{item.name}", 40);
    _ = try rows.fill("goods", 3);
    try expectSaid(&rows, &.{.{ 800, 600 }},
        \\hit_target a row of Goods: is 222 x 22 pixels on the screen there, and a finger needs 24 x 24 -> in its List: "row_height": 44
    );

    var cells = try Page.init(800, 600);
    defer cells.deinit();
    const bag = try cells.list("Bag", "goods", 400, 300);
    const grid = cells.instance.world.getComponentMut(bag, components.List).?;
    grid.select = .one;
    grid.layout = .grid;
    _ = try cells.add("Slot", bag, components.Panel{ .size = .{ 40, 40, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    _ = try cells.fill("goods", 3);
    try expectSaid(&cells, &.{.{ 800, 600 }},
        \\hit_target a row of Bag: is 22 x 22 pixels on the screen there, and a finger needs 24 x 24 -> in Slot, the Panel it is made of: "size": [44, 44]
    );
    // High enough by the list's own word, and too narrow: the list's row has nothing to do with it.
    cells.instance.world.getComponentMut(bag, components.List).?.row_height = 60;
    try expectSaid(&cells, &.{.{ 800, 600 }},
        \\hit_target a row of Bag: is 22 x 33 pixels on the screen there, and a finger needs 24 x 24 -> in Slot, the Panel it is made of: "size": [44, 40]
    );
}

test "ui.screen_rules: what goes into the air a panel has round it is no fault, and what goes past the panel is" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const line = try page.add("Line", page.root, components.Panel{ .size = .{ 300, 52, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .layout = .row, .padding = 10 });
    var find = buttonOf("Find", 0, 0, 120, 44);
    find.anchor = .left;
    find.pivot = .left;
    const search = try page.add("Find", line, find);
    // As big as the panel it stands in, a pixel more or less once both are rounded.
    const dial = try page.add("Dial", page.root, components.Panel{ .anchor = .top_left, .pivot = .top_left, .offset = .{ 31, 47, 0, 0 }, .size = .{ 141, 141, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    _ = try page.add("Heat", dial, components.Bar{ .value = 0.5, .max = 1, .resolved = true, .safe_area = false, .anchor = .center, .pivot = .center, .offset = @splat(0), .size = .{ 141, 141, 0, 0 } });
    try expectSaid(&page, &every, "");
    page.instance.world.getComponentMut(search, components.Button).?.size[1] = 60;
    try expectSaid(&page, &full_hd,
        \\contained Find: goes 4 px past the top edge of Line -> in its Button: "height_mode": "fill", "size": [120, 32]
    );
}

test "ui.screen_rules: a player's window is right in every size, its title and its buttons too, until it holds more than it has room for" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const bag = try page.add("Bag", page.root, components.Panel{ .size = .{ 600, 500, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .layout = .column, .justify = .start, .gap = 10, .padding = 20 });
    var window = components.Window{ .locks = true };
    window.setTitle("The bag");
    try page.instance.world.setComponent(bag, components.Window, window);
    for ([_][]const u8{ "Sort", "Sell" }) |name| _ = try page.add(name, bag, buttonOf(name, 0, 0, 200, 60));
    try expectSaid(&page, &every, "");

    for ([_][]const u8{ "One", "Two", "Three", "Four", "Five", "Six" }) |name| _ = try page.add(name, bag, buttonOf(name, 0, 0, 200, 60));
    page.width = 1920;
    page.height = 1080;
    _ = try page.layOut();
    const room = (try page.node("Bag")).content.h;
    var buffer: [256]u8 = undefined;
    // Its title takes some of the room, so it has to grow by more than the buttons are over 500.
    try expectSaid(&page, &full_hd, try std.fmt.bufPrint(&buffer, "contained Bag: what is in it is 550 px tall, and it has room for {d} -> in its Panel: \"scroll\": \"vertical\", or \"size\": [600, {d}]", .{ room, @ceil((500 + 550 - room) / 10) * 10 }));
}

test "ui.screen_rules: letters no font of the game has are named once for each font" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Play", page.root, textOf("\u{904A}\u{3076}", 300, 300, 300, 40));
    _ = try page.add("Quit", page.root, textOf("\u{3084}\u{3081}\u{308B} (q)", 300, 400, 300, 40));
    // Room between words and signs that are not drawn are missed by nobody.
    _ = try page.add("Plain", page.root, textOf("A\u{3000}heart\u{FE0F}\u{E0061}", 300, 500, 300, 40));
    // The picture of a button in a line is no letter either.
    var line_buffer: [64]u8 = undefined;
    var line: std.Io.Writer = .fixed(&line_buffer);
    try line.writeAll("Hold ");
    try button_run.write(&line, button_names.lookOf("Space", false, .keyboard, .{}));
    _ = try page.add("Hint", page.root, textOf(line.buffered(), 300, 600, 300, 40));
    try expectSaid(&page, &full_hd, "letters Play and 1 more: its font sans has no \u{904A}\u{3076}\u{3084}\u{3081}\u{308B}, and a box stands for each -> " ++
        "a font that has them, in assets/fonts, as \"font\" in project.json or in the theme's style");
}

test "ui.screen_rules: a slider beside a button is come to with a pad and never left, and belongs under it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Play", page.root, buttonOf("Play", 200, 100, 200, 60));
    const place = components.Slider{ .anchor = .top_left, .pivot = .top_left, .offset = .{ 600, 100, 0, 0 }, .size = .{ 300, 60, 0, 0 }, .value = 0.5 };
    const volume = try page.add("Volume", page.root, place);
    try expectWalked(&page, "pad Volume: once a pad or the arrow keys come to it, no direction leads back to Play, where the screen begins" ++
        " -> one Panel with \"layout\": \"column\" around it and Play");
    // Under the button it is left by the other two directions.
    page.instance.world.getComponentMut(volume, components.Slider).?.offset = .{ 200, 200, 0, 0 };
    try expectWalked(&page, "");
}

test "ui.screen_rules: a screen as they are made has nothing wrong with it in any window" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const box = try page.add("Page", page.root, components.Panel{ .size = .{ 900, 900, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .layout = .column, .justify = .start, .gap = 12, .padding = 24 });
    var title = textOf("Options", 0, 0, 800, 60);
    title.text_size = 40;
    _ = try page.add("Title", box, title);
    var tabs = components.Tabs{};
    _ = tabs.add(.of("Sound", "sound"));
    _ = tabs.add(.of("Picture", "picture"));
    _ = try page.add("Pages", box, tabs);
    _ = try page.add("Volume", box, components.Slider{ .value = 0.5 });
    var inverted = components.Toggle{};
    inverted.setLabel("Turn the stick round");
    _ = try page.add("Invert", box, inverted);
    var quality = components.Dropdown{};
    _ = quality.add(.of("Low", "low"));
    _ = quality.add(.of("High", "high"));
    _ = try page.add("Quality", box, quality);
    var name = components.TextField{};
    name.setPlaceholder("Your name");
    _ = try page.add("Name", box, name);
    _ = try page.add("Done", box, buttonOf("Done", 0, 0, 260, 0));
    try expectSaid(&page, &every, "");
}
