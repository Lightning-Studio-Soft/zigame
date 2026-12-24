//! A person's hands on what can be done with a thing: `menus.zig` and what `interact.zig`
//! does with it.
const std = @import("std");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const data = @import("data.zig");
const kept_mod = @import("kept.zig");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const Page = @import("page_test_kit.zig").Page;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const ContextMenu = components.ContextMenu;

const things = [_][]const data.Field{
    &.{ .{ .name = "name", .value = .{ .text = "Sword" } }, .{ .name = "price", .value = .{ .number = 40 } }, .{ .name = "slot", .value = .{ .text = "hand" } } },
    &.{ .{ .name = "name", .value = .{ .text = "Bread" } }, .{ .name = "price", .value = .{ .number = 3 } } },
    &.{ .{ .name = "name", .value = .{ .text = "Key" } }, .{ .name = "price", .value = .{ .number = 0 } }, .{ .name = "locked", .value = .{ .boolean = true } } },
};

/// What can be done with a thing in the bag: wear it when it is worn anywhere, sell it
/// when somebody pays for it, lock it.
fn ofThings() ContextMenu {
    var menu = ContextMenu{};
    menu.setTitle("{item.name}");
    _ = menu.add(.of("Wear", "wear", "{item.slot}"));
    _ = menu.add(.of("Sell for {item.price}", "sell", "{item.price} > 0"));
    menu.options[1].effect = .enable;
    _ = menu.add(.of("Lock", "lock", "{item.locked}"));
    menu.options[2].effect = .select;
    _ = menu.add(.of("Destroy", "destroy", ""));
    return menu;
}

/// A bag of three things, 400 wide, with the menu on it.
fn bag(page: *Page) !u32 {
    const set = try page.store.open("bag");
    try set.replace(&things);
    const list = try page.list("Bag", "bag", 400, 600);
    page.instance.world.getComponentMut(list, components.List).?.select = .one;
    page.instance.world.getComponentMut(list, components.List).?.offset = .{ 100, 100, 0, 0 };
    _ = try page.line("Name", list, "{item.name}", 50);
    try page.instance.world.setComponent(list, ContextMenu, ofThings());
    return list;
}

fn frameOf(page: *const Page) ?layout.Node {
    for (page.nodes) |node| if (node.part == .popup) return node;
    return null;
}

fn lineOf(page: *const Page, text: []const u8) ?layout.Node {
    for (page.nodes) |node| if (node.part == .option and std.mem.eql(u8, node.text, text)) return node;
    return null;
}

/// What its lines say, one after the other.
fn said(page: *const Page, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    for (page.nodes) |node| if (node.part == .option) {
        if (writer.end != 0) writer.writeAll(" | ") catch break;
        writer.writeAll(node.text) catch break;
    };
    return writer.buffered();
}

fn on(node: layout.Node) [2]f32 {
    return .{ @floor(node.rect.x + node.rect.w / 2), @floor(node.rect.y + node.rect.h / 2) };
}

fn only(events: []const event_bus.Event, kind: event_bus.Kind) ?event_bus.Event {
    var found: ?event_bus.Event = null;
    for (events) |event| if (event.kind == kind) {
        if (found != null) return null;
        found = event;
    };
    return found;
}

test "ui.menus: the right button opens what can be done with that row, where the pointer is" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try bag(&page);
    _ = try page.frame(.{});
    const at = on(page.row(0).?);
    _ = try page.frame(.{ .pointer = at, .menu_click = true });
    const frame = frameOf(&page).?;
    try expectEqual(at, [2]f32{ frame.rect.x, frame.rect.y });
    try expect(frame.over);
    var buffer: [200]u8 = undefined;
    try expectEqualStrings("Wear | Sell for 40 | Lock | Destroy", said(&page, &buffer));
    // The row it is of has the focus, and nothing in the menu is meant yet.
    try expectEqual(list, page.instance.focus);
    try expectEqual(page.row(0).?.row, page.instance.view.focus_row);
    for (page.nodes) |node| if (node.part == .option) try expect(!node.focused);
    // What it is of stands over the lines.
    const title = for (page.nodes) |node| {
        if (node.part == .words and std.mem.eql(u8, node.text, "Sword")) break node;
    } else return error.NoTitle;
    try expect(title.rect.bottom() <= lineOf(&page, "Wear").?.rect.y);

    // Another row, beside the menu, and other things can be done with it.
    const other = page.row(2).?;
    _ = try page.frame(.{ .pointer = .{ other.rect.x + 20, on(other)[1] }, .menu_click = true });
    try expectEqualStrings("Sell for 0 | Lock | Destroy", said(&page, &buffer));
    try expect(!lineOf(&page, "Sell for 0").?.enabled);
    try expectEqual(layout.Mark.tick, lineOf(&page, "Lock").?.mark);
    try expectEqual(layout.Mark.none, lineOf(&page, "Destroy").?.mark);
}

test "ui.menus: a line that is pressed says which it was, of which row, and the menu goes" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try bag(&page);
    _ = try page.frame(.{});
    const row = page.row(1).?;
    _ = try page.frame(.{ .pointer = on(row), .menu_click = true });
    const sell = on(lineOf(&page, "Sell for 3").?);
    _ = try page.frame(.{ .pointer = sell, .pointer_moved = true });
    try expect(lineOf(&page, "Sell for 3").?.focused);
    // Off the lines again, none is meant.
    _ = try page.frame(.{ .pointer = .{ 1500, 900 }, .pointer_moved = true });
    try expect(!lineOf(&page, "Sell for 3").?.focused);

    const events = try page.frame(.{ .pointer = sell, .pointer_moved = true, .click = true, .held = true });
    const told = only(events, .menu) orelse return error.NothingTold;
    try expectEqualStrings("sell", told.name());
    try expectEqual(list, told.source);
    try expectEqual(row.row, told.row);
    try expectEqualStrings("sell", page.instance.view.followed.items);
    try expectEqual(null, page.instance.view.popup);
    try expectEqual(@as(usize, 0), page.pieces(.option));
    // It pressed nothing that was under the menu.
    try expectEqual(null, only(events, .click));
}

test "ui.menus: a line that is grey is not taken, and a press beside the menu only closes it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try bag(&page);
    _ = try page.frame(.{});
    _ = try page.frame(.{ .pointer = on(page.row(2).?), .menu_click = true });
    const grey = on(lineOf(&page, "Sell for 0").?);
    const events = try page.frame(.{ .pointer = grey, .pointer_moved = true, .click = true, .held = true });
    try expectEqual(@as(usize, 0), events.len);
    try expect(page.instance.view.popup != null);
    try expectEqual(null, page.instance.view.popup.?.lit);

    const beside = try page.frame(.{ .pointer = on(page.row(0).?), .pointer_moved = true, .click = true, .held = true });
    try expectEqual(null, page.instance.view.popup);
    try expectEqual(@as(usize, 0), beside.len);
}

test "ui.menus: with the keys it stands under what has the focus, and a step goes over what is grey" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try bag(&page);
    _ = try page.frame(.{});
    _ = try page.frame(.{ .down = true });
    _ = try page.frame(.{ .down = true });
    try expectEqual(page.row(2).?.row, page.instance.view.focus_row);
    _ = try page.frame(.{ .menu = true });
    const row = page.row(2).?;
    try expectEqual(row.rect.bottom() + 4, frameOf(&page).?.rect.y);
    try expectEqual(row.rect.x, frameOf(&page).?.rect.x);
    // "Sell" is grey for a thing without a price, so it begins at the next one.
    try expect(lineOf(&page, "Lock").?.focused);
    _ = try page.frame(.{ .up = true });
    try expect(lineOf(&page, "Lock").?.focused);
    _ = try page.frame(.{ .down = true });
    try expect(lineOf(&page, "Destroy").?.focused);
    _ = try page.frame(.{ .down = true });
    try expect(lineOf(&page, "Destroy").?.focused);
    // The list under it was not walked.
    try expectEqual(row.row, page.instance.view.focus_row);
    const events = try page.frame(.{ .accept = true });
    try expectEqualStrings("destroy", only(events, .menu).?.name());
    try expectEqual(row.row, only(events, .menu).?.row);

    // The same key again, and back, close it and say nothing.
    for ([_]bool{ true, false }) |by_menu| {
        _ = try page.frame(.{ .menu = true });
        try expect(frameOf(&page) != null);
        const closed = try page.frame(.{ .menu = by_menu, .back = !by_menu });
        try expectEqual(@as(usize, 0), closed.len);
        try expectEqual(null, page.instance.view.popup);
    }
}

test "ui.menus: a panel's menu is that of everything in it, and a box hides the menu of what is behind it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var plain = ContextMenu{};
    _ = plain.add(.of("Close", "close", ""));
    var panel = components.Panel{ .anchor = .top_left, .pivot = .top_left, .size = .{ 400, 400, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels };
    panel.setColor("#203040");
    const window = try page.add("Window", page.root, panel);
    try page.instance.world.setComponent(window, ContextMenu, plain);
    var words = components.Text{ .anchor = .top_left, .pivot = .top_left, .size = .{ 200, 40, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels };
    words.setText("Things");
    _ = try page.add("Words", window, words);
    panel.offset = .{ 200, 200, 0, 0 };
    _ = try page.add("Before", page.root, panel);
    _ = try page.frame(.{});

    const events = try page.frame(.{ .pointer = .{ 100, 20 }, .menu_click = true });
    try expectEqual(@as(usize, 0), events.len);
    try expect(lineOf(&page, "Close") != null);
    const taken = try page.frame(.{ .pointer = on(lineOf(&page, "Close").?), .menu_click = true });
    try expectEqual(window, only(taken, .menu).?.source);
    try expectEqual(@as(u32, 0), only(taken, .menu).?.row);

    // Over the other window, which has none; and where there is nothing.
    for ([_][2]f32{ .{ 300, 300 }, .{ 1500, 900 } }) |at| {
        _ = try page.frame(.{ .pointer = at, .menu_click = true });
        try expectEqual(null, page.instance.view.popup);
    }
}

test "ui.menus: a list's menu is of its rows and not of the room under them, and none opens empty" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try bag(&page);
    _ = try page.frame(.{});
    _ = try page.frame(.{ .pointer = .{ 200, 550 }, .menu_click = true });
    try expectEqual(null, page.instance.view.popup);

    // None of what could be done can be done with this one.
    var never = ContextMenu{};
    _ = never.add(.of("Wear", "wear", "{item.slot}"));
    try page.instance.world.setComponent(list, ContextMenu, never);
    _ = try page.frame(.{ .pointer = on(page.row(1).?), .menu_click = true });
    try expectEqual(@as(usize, 0), page.pieces(.popup));
    _ = try page.frame(.{});
    try expectEqual(null, page.instance.view.popup);
}

test "ui.menus: at the window's edges it opens the other way, and what does not fit scrolls" {
    var page = try Page.init(800, 600);
    defer page.deinit();
    var many = ContextMenu{};
    for (0..24) |index| {
        var buffer: [24]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "Thing number {d}", .{index + 1});
        try expect(many.add(.of(text, "", "")));
    }
    var short = ContextMenu{ .width = 100 };
    _ = short.add(.of("A line that is much longer than the menu is wide", "", ""));
    var corner = components.Button{ .anchor = .bottom_right, .pivot = .bottom_right, .size = .{ 120, 60, 0, 0 } };
    corner.setLabel("Corner");
    const button = try page.add("Corner", page.root, corner);
    try page.instance.world.setComponent(button, ContextMenu, short);
    _ = try page.frame(.{});
    const at = on(try page.node("Corner"));
    _ = try page.frame(.{ .pointer = at, .menu_click = true });
    const frame = frameOf(&page).?;
    try expectEqual(at[0], frame.rect.right());
    try expectEqual(at[1], frame.rect.bottom());
    // As wide as its words, whole.
    const line = lineOf(&page, "A line that is much longer than the menu is wide").?;
    try expectEqual(@as(usize, 1), line.runs.len);
    try expect(line.runs[0].x + line.runs[0].w <= line.rect.w);

    try page.instance.world.setComponent(button, ContextMenu, many);
    _ = try page.frame(.{ .back = true });
    _ = try page.frame(.{ .menu = true });
    const tall = frameOf(&page).?;
    try expect(tall.rect.y >= 0 and tall.rect.bottom() <= 600);
    try expectEqual(@as(usize, 1), page.pieces(.scroll_thumb));
    _ = try page.frame(.{ .edge = 1 });
    try page.wait(30);
    const last = lineOf(&page, "Thing number 24").?;
    try expect(last.focused and last.rect.bottom() <= tall.rect.bottom());
}

test "ui.menus: a theme dresses the box, the lines and the title, and a menu may have a style of its own" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    page.theme = try theme_mod.fromJson(
        \\{ "styles": {
        \\  "menu": { "fill": "#102030" }, "option": { "color": "#aabbcc", "focus": { "fill": "#ff0000" }, "disabled": { "color": "#010203" } },
        \\  "menu_title": { "color": "#00ff00" },
        \\  "red": { "fill": "#300000" }, "red_option": { "color": "#ffeeee" } } }
    );
    const list = try bag(&page);
    _ = try page.frame(.{});
    _ = try page.frame(.{ .pointer = on(page.row(2).?), .menu_click = true });
    try expectEqual(theme_mod.parseHex("#102030").?, frameOf(&page).?.color);
    try expectEqual(theme_mod.parseHex("#010203").?, lineOf(&page, "Sell for 0").?.text_color);
    try expectEqual(theme_mod.parseHex("#aabbcc").?, lineOf(&page, "Lock").?.text_color);
    _ = try page.frame(.{ .down = true });
    try expectEqual(theme_mod.parseHex("#ff0000").?, lineOf(&page, "Lock").?.color);

    components.ui_common.setString(&page.instance.world.getComponentMut(list, ContextMenu).?.style, &page.instance.world.getComponentMut(list, ContextMenu).?.style_len, "red");
    _ = try page.frame(.{ .back = true });
    _ = try page.frame(.{ .menu = true });
    try expectEqual(theme_mod.parseHex("#300000").?, frameOf(&page).?.color);
    try expectEqual(theme_mod.parseHex("#ffeeee").?, lineOf(&page, "Lock").?.text_color);
}

test "ui.menus: pictures before the words stand in a column of their own" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try bag(&page);
    const menu = page.instance.world.getComponentMut(list, ContextMenu).?;
    components.ui_common.setString(&menu.options[3].icon, &menu.options[3].icon_len, "assets/fire.png");
    _ = try page.frame(.{});
    _ = try page.frame(.{ .pointer = on(page.row(0).?), .menu_click = true });
    const picture = for (page.nodes) |node| {
        if (node.part == .picture) break node;
    } else return error.NoPicture;
    const with = lineOf(&page, "Destroy").?;
    const without = lineOf(&page, "Wear").?;
    try expectEqualStrings("assets/fire.png", picture.texture);
    try expect(picture.over and picture.rect.y >= with.rect.y and picture.rect.bottom() <= with.rect.bottom());
    try expect(with.rect.x + with.runs[0].x >= picture.rect.right());
    try expectEqual(with.runs[0].x, without.runs[0].x);
}

test "ui.menus: a picture of the screen at another size changes nothing of what is open" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try bag(&page);
    _ = try page.frame(.{});
    _ = try page.frame(.{ .pointer = on(page.row(0).?), .menu_click = true });
    const held = page.instance.view.popup.?;
    _ = try kept_mod.nodes(std.testing.allocator, &page.instance.world, .{
        .width = 640,
        .height = 360,
        .theme = &page.theme,
        .focus = page.instance.focus,
        .view = &page.instance.view,
        .data = &page.store,
    }, false);
    try expectEqual(held.count, page.instance.view.popup.?.count);
    try expectEqual(held.line, page.instance.view.popup.?.line);
    try expectEqual(held.lines, page.instance.view.popup.?.lines);
}

test "ui.menus: a frame of a match that runs again opens none" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try bag(&page);
    _ = try page.frame(.{});
    _ = try page.frame(.{ .pointer = on(page.row(0).?), .menu_click = true, .is_rerun = true });
    try expectEqual(null, page.instance.view.popup);
}

test "ui.menus: a line's value may be one of the row's, and the event has it whole" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try bag(&page);
    var send = ContextMenu{};
    _ = send.add(.of("Send", "to the friend of {item.name}, the first", ""));
    _ = send.add(.of("Look at {item.name}", "", ""));
    try page.instance.world.setComponent(list, ContextMenu, send);
    _ = try page.frame(.{});
    for ([_][2][]const u8{ .{ "Send", "to the friend of Bread, the first" }, .{ "Look at Bread", "Look at Bread" } }) |case| {
        _ = try page.frame(.{ .pointer = on(page.row(1).?), .menu_click = true });
        const taken = try page.frame(.{ .pointer = on(lineOf(&page, case[0]).?), .pointer_moved = true, .click = true, .held = true });
        try expectEqualStrings(case[1], page.instance.view.followed.items);
        try expectEqualStrings(case[1][0..@min(case[1].len, event_bus.max_name_len)], only(taken, .menu).?.name());
    }
}

test "ui.menus: what nobody presses is come to with the keys for its menu, and a press on it opens that" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try bag(&page);
    page.instance.world.getComponentMut(list, components.List).?.select = .none;
    var throw = ContextMenu{};
    _ = throw.add(.of("Throw away", "throw", ""));
    var trash = components.Image{ .anchor = .top_left, .pivot = .top_left, .offset = .{ 700, 100, 0, 0 }, .size = .{ 80, 80, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels };
    trash.setTexture("art/trash.png");
    const picture = try page.add("Trash", page.root, trash);
    try page.instance.world.setComponent(picture, ContextMenu, throw);
    _ = try page.frame(.{});
    _ = try page.frame(.{ .down = true });
    try expect(page.row(1).?.focused);
    _ = try page.frame(.{ .accept = true });
    try expect(lineOf(&page, "Sell for 3").?.focused);
    _ = try page.frame(.{ .back = true });
    _ = try page.frame(.{ .right = true });
    try expectEqual(picture, page.instance.focus);
    _ = try page.frame(.{ .menu = true });
    try expect(lineOf(&page, "Throw away") != null);
    _ = try page.frame(.{ .back = true });

    // A finger has no other button.
    const at = [2]f32{ 720, 120 };
    _ = try page.frame(.{ .pointer = at, .pointer_moved = true, .click = true, .held = true });
    try expectEqual(at, [2]f32{ frameOf(&page).?.rect.x, frameOf(&page).?.rect.y });
}
