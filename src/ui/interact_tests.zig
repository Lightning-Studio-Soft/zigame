//! A person's hands on a page of widgets: `interact.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const layout = @import("layout.zig");
const view_mod = @import("view.zig");
const Page = @import("page_test_kit.zig").Page;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// `given` in the middle of the page, 600 x 400 px, showing the table `stock`.
fn stockList(page: *Page, given: components.List) !u32 {
    var made = given;
    made.setItems("stock");
    return page.add("Stock", page.root, made);
}

/// 5,000 things in a list 600 x 400 px of rows 40 px tall, 4 px apart.
fn market(page: *Page, select: components.ui_list_mod.Select) !u32 {
    const list = try stockList(page, .{ .select = select, .row_height = 40 });
    _ = try page.line("Name", list, "{item.name}", 40);
    _ = try page.fill("stock", 5000);
    return list;
}

fn has(events: []const event_bus.Event, kind: event_bus.Kind) ?event_bus.Event {
    for (events) |event| if (event.kind == kind) return event;
    return null;
}

/// The middle of a node.
fn on(node: layout.Node) [2]f32 {
    return .{ node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2 };
}

/// The place of the row with the focus.
fn focused(page: *Page) ?u32 {
    for (page.nodes) |node| if (node.part == .row and node.focused) return node.row_index;
    return null;
}

test "ui.interact: the wheel scrolls the list under the pointer, and the page glides there" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try market(&page, .one);
    _ = try page.frame(.{});
    const at = on(page.row(3).?);

    _ = try page.frame(.{ .pointer = at, .wheel = -1 });
    const held = page.instance.view.lists.get(list).?;
    try expectEqual(@as(f64, 90), held.scroll.target);
    try expect(held.scroll.offset < 90);
    for (0..20) |_| _ = try page.frame(.{ .pointer = at });
    try expectEqual(@as(f64, 90), held.scroll.offset);
    // Beside the list it turns nothing.
    _ = try page.frame(.{ .pointer = .{ 5, 5 }, .wheel = -1 });
    try expectEqual(@as(f64, 90), held.scroll.target);
}

test "ui.interact: a wheel at the end of one page turns the page around it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const outer = try page.add("Outer", page.root, components.Panel{ .size = .{ 700, 500, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .scroll = .vertical, .layout = .column });
    var made = components.List{ .size = .{ 600, 200, 0, 0 }, .row_height = 40 };
    made.setItems("stock");
    const list = try page.add("Stock", outer, made);
    _ = try page.line("Name", list, "{item.name}", 40);
    _ = try page.fill("stock", 8);
    _ = try page.add("Below", outer, components.Panel{ .size = .{ 600, 900, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    _ = try page.frame(.{});
    const at = on(page.row(1).?);
    const inner = page.instance.view.lists.get(list).?;
    const around = page.instance.view.areas.get(outer).?;

    _ = try page.frame(.{ .pointer = at, .wheel = -1 });
    try expectEqual(@as(f64, 90), inner.scroll.target);
    try expectEqual(@as(f64, 0), around.y.target);
    _ = try page.frame(.{ .pointer = at, .wheel = -1 });
    try expect(inner.scroll.isAtEnd());
    _ = try page.frame(.{ .pointer = at, .wheel = -1 });
    try expectEqual(@as(f64, 90), around.y.target);
}

test "ui.interact: a page is dragged by what is in it, goes on when let go, and a drag presses nothing" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try market(&page, .one);
    _ = try page.frame(.{});
    const at = on(page.row(6).?);
    const held = page.instance.view.lists.get(list).?;

    _ = try page.frame(.{ .pointer = at, .pointer_moved = true, .click = true, .held = true });
    try expectEqual(view_mod.Hold.Kind.press, page.instance.view.hold.kind);
    var y = at[1];
    var pressed = false;
    for (0..12) |_| {
        y -= 12;
        const events = try page.frame(.{ .pointer = .{ at[0], y }, .pointer_moved = true, .held = true });
        if (has(events, .click) != null) pressed = true;
    }
    // The first 12 px told a drag from a press; the page went with the rest.
    try expectEqual(@as(f64, 11 * 12), held.scroll.offset);
    const events = try page.frame(.{ .pointer = .{ at[0], y } });
    try expect(!pressed and has(events, .click) == null and has(events, .select) == null);
    try expect(held.scroll.isFlung());
    const left_at = held.scroll.offset;
    try page.wait(90);
    try expect(held.scroll.offset > left_at + 60);
    try expect(!held.scroll.isMoving());
    try expectEqual(@as(usize, 0), held.selected.count());
}

test "ui.interact: a finger on a page that still goes stops it and presses nothing" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try market(&page, .one);
    _ = try page.frame(.{});
    const at = on(page.row(4).?);
    const held = page.instance.view.lists.get(list).?;
    held.scroll.fling(40);
    _ = try page.frame(.{ .pointer = at });
    try expect(held.scroll.isFlung());
    _ = try page.frame(.{ .pointer = at, .click = true, .held = true });
    try expect(!held.scroll.isMoving());
    const events = try page.frame(.{ .pointer = at });
    try expect(has(events, .click) == null);
}

test "ui.interact: the bar's thumb is dragged, and its track brings the thumb" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try market(&page, .one);
    _ = try page.frame(.{});
    const held = page.instance.view.lists.get(list).?;
    var track: layout.Node = undefined;
    var thumb: layout.Node = undefined;
    for (page.nodes) |node| {
        if (node.part == .scroll_track) track = node;
        if (node.part == .scroll_thumb) thumb = node;
    }
    const grabbed = on(thumb);
    _ = try page.frame(.{ .pointer = grabbed, .click = true, .held = true });
    try expectEqual(@as(f64, 0), held.scroll.offset);
    _ = try page.frame(.{ .pointer = .{ grabbed[0], track.rect.bottom() + 200 }, .held = true });
    try expectEqual(held.scroll.limit(), held.scroll.offset);
    _ = try page.frame(.{ .pointer = .{ grabbed[0], track.rect.bottom() + 200 } });

    // The middle of the track is the middle of the list.
    _ = try page.frame(.{ .pointer = on(track), .click = true, .held = true });
    try std.testing.expectApproxEqAbs(held.scroll.limit() / 2, held.scroll.offset, held.scroll.limit() / 100);
    const events = try page.frame(.{ .pointer = on(track) });
    try expect(has(events, .click) == null);
}

test "ui.interact: a pointer chooses a row, and pressing it twice uses it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try market(&page, .one);
    _ = try page.frame(.{});
    const third = page.row(2).?;
    const at = on(third);
    _ = try page.frame(.{ .pointer = at, .pointer_moved = true });
    try expect(page.row(2).?.hovered and page.row(2).?.focused);
    _ = try page.frame(.{ .pointer = at, .click = true, .held = true });
    var events = try page.frame(.{ .pointer = at });
    const chosen = has(events, .select).?;
    try expectEqual(list, chosen.source);
    try expectEqual(third.row, chosen.row);
    try expect(has(events, .activate) == null);
    try expect(page.row(2).?.selected);
    // Again at once: used. Again much later: only pressed.
    _ = try page.frame(.{ .pointer = at, .click = true, .held = true });
    events = try page.frame(.{ .pointer = at });
    try expect(has(events, .select) == null);
    try expectEqual(third.row, has(events, .activate).?.row);
    for (0..40) |_| _ = try page.frame(.{ .pointer = at });
    _ = try page.frame(.{ .pointer = at, .click = true, .held = true });
    events = try page.frame(.{ .pointer = at });
    try expect(has(events, .click) != null and has(events, .activate) == null);
}

test "ui.interact: a row nobody can choose is used by the first press, with a pointer and with the keys" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try market(&page, .none);
    _ = try page.frame(.{});
    // While nothing happens to it, nobody presses it.
    try expect(!page.row(2).?.focusable);
    const goods = page.instance.world.getComponentMut(list, components.List).?;
    goods.reactions[0] = .{ .on = .activate, .do = .add_to_variable };
    goods.reaction_count = 1;
    _ = try page.frame(.{});
    const third = page.row(2).?;
    _ = try page.frame(.{ .pointer = on(third), .click = true, .held = true });
    var events = try page.frame(.{ .pointer = on(third) });
    try expectEqual(third.row, has(events, .activate).?.row);
    try expect(has(events, .select) == null and !page.row(2).?.selected);
    events = try page.frame(.{ .accept = true });
    try expectEqual(third.row, has(events, .activate).?.row);
}

test "ui.interact: keys walk rows that are not drawn yet, and the list follows" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try market(&page, .one);
    _ = try page.frame(.{});
    try expectEqual(@as(?u32, 0), focused(&page));
    for (0..30) |_| _ = try page.frame(.{ .down = true });
    try page.wait(20);
    try expectEqual(@as(?u32, 30), focused(&page));
    const row = page.row(30).?;
    const box = try page.node("Stock");
    try expect(row.rect.y >= box.rect.y and row.rect.bottom() <= box.rect.bottom());

    _ = try page.frame(.{ .edge = 1 });
    try page.wait(40);
    try expectEqual(@as(?u32, 4999), focused(&page));
    _ = try page.frame(.{ .page = -1 });
    try page.wait(40);
    // 400 px hold nine rows of 44: a page is eight, one row less.
    try expectEqual(@as(?u32, 4999 - 8), focused(&page));
    _ = try page.frame(.{ .edge = -1 });
    try page.wait(40);
    try expectEqual(@as(?u32, 0), focused(&page));

    // Accept chooses the row; on a chosen one it uses it.
    var events = try page.frame(.{ .accept = true });
    try expect(has(events, .select) != null and has(events, .activate) == null);
    events = try page.frame(.{ .accept = true });
    try expect(has(events, .select) == null and has(events, .activate) != null);
    _ = list;
}

test "ui.interact: accept on a row scrolled out of sight brings it back and presses nothing" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try market(&page, .one);
    _ = try page.frame(.{});
    const held = page.instance.view.lists.get(list).?;
    held.scroll.jump(4000);
    page.instance.view.touch();
    _ = try page.frame(.{});
    try expectEqual(@as(?u32, null), focused(&page));
    const events = try page.frame(.{ .accept = true });
    try expect(has(events, .click) == null);
    try page.wait(40);
    try expectEqual(@as(?u32, 0), focused(&page));
}

test "ui.interact: a list that follows its focus is chosen by the keys and by a press, not by passing over it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try market(&page, .focused);
    var events = try page.frame(.{});
    const held = page.instance.view.lists.get(list).?;
    try expectEqual(page.row(0).?.row, has(events, .select).?.row);
    events = try page.frame(.{ .down = true });
    try expectEqual(page.row(1).?.row, has(events, .select).?.row);
    events = try page.frame(.{ .pointer = on(page.row(4).?), .pointer_moved = true });
    try expect(has(events, .select) == null);
    try expect(held.isSelected(page.row(1).?.row));
}

test "ui.interact: many rows are chosen one by one, and with Shift all between" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try market(&page, .many);
    _ = try page.frame(.{});
    const held = page.instance.view.lists.get(list).?;
    _ = try page.frame(.{ .pointer = on(page.row(1).?), .click = true, .held = true });
    _ = try page.frame(.{ .pointer = on(page.row(1).?) });
    _ = try page.frame(.{ .pointer = on(page.row(5).?), .click = true, .held = true, .shift = true });
    _ = try page.frame(.{ .pointer = on(page.row(5).?), .shift = true });
    try expectEqual(@as(usize, 5), held.selected.count());
    try page.wait(30);
    _ = try page.frame(.{ .pointer = on(page.row(3).?), .click = true, .held = true });
    _ = try page.frame(.{ .pointer = on(page.row(3).?) });
    try expectEqual(@as(usize, 4), held.selected.count());
    try expect(!page.row(3).?.selected and page.row(2).?.selected);
}

test "ui.interact: a grid is walked in both ways, and down from its last full line ends on the last cell" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var made = components.List{ .size = .{ 420, 400, 0, 0 }, .layout = .grid, .across = 4, .gap = 4, .padding = 0, .select = .one };
    made.setItems("bag");
    const list = try page.add("Bag", page.root, made);
    _ = try page.add("Cell", list, components.Panel{ .size = .{ 100, 100, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    _ = try page.fill("bag", 10);
    _ = try page.frame(.{});
    try expectEqual(@as(?u32, 0), focused(&page));
    _ = try page.frame(.{ .right = true });
    _ = try page.frame(.{ .right = true });
    _ = try page.frame(.{ .right = true });
    try expectEqual(@as(?u32, 3), focused(&page));
    // The edge of a line is an edge, not the next line.
    _ = try page.frame(.{ .right = true });
    try expectEqual(@as(?u32, 3), focused(&page));
    _ = try page.frame(.{ .down = true });
    try expectEqual(@as(?u32, 7), focused(&page));
    _ = try page.frame(.{ .down = true });
    try expectEqual(@as(?u32, 9), focused(&page));
    _ = try page.frame(.{ .up = true });
    _ = try page.frame(.{ .left = true });
    try expectEqual(@as(?u32, 4), focused(&page));
}

test "ui.interact: a row's own buttons are reached from the row, and say which row they are of" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try stockList(&page, .{ .select = .one, .row_height = 40 });
    const row = try page.add("Row", list, components.Panel{ .layout = .row, .justify = .start, .size = .{ 100, 40, 0, 0 }, .height_mode = .pixels });
    _ = try page.add("Buy", row, components.Button{ .size = .{ 120, 40, 0, 0 } });
    _ = try page.add("Watch", row, components.Button{ .size = .{ 120, 40, 0, 0 } });
    _ = try page.fill("stock", 50);
    _ = try page.frame(.{});
    const buy = (try page.node("Buy")).entity;
    const watch = (try page.node("Watch")).entity;
    _ = try page.frame(.{ .down = true });
    _ = try page.frame(.{ .right = true });
    try expectEqual(buy, page.instance.focus);
    _ = try page.frame(.{ .right = true });
    try expectEqual(watch, page.instance.focus);
    // Down is the same button one row on, and so on past what is drawn.
    for (0..20) |_| _ = try page.frame(.{ .down = true });
    try page.wait(20);
    try expectEqual(watch, page.instance.focus);
    const events = try page.frame(.{ .accept = true });
    const click = has(events, .click).?;
    try expectEqual(watch, click.source);
    const set = page.store.find("stock").?;
    try expectEqual(set.rows.items[21].identity, click.row);
    // The row of a button that is pressed is the chosen one.
    try expectEqual(click.row, has(events, .select).?.row);
    // Left is the first button, then the row.
    _ = try page.frame(.{ .left = true });
    try expectEqual(buy, page.instance.focus);
    _ = try page.frame(.{ .left = true });
    try expectEqual(list, page.instance.focus);
}

test "ui.interact: the row that is sold leaves its place and the focus to the next" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try market(&page, .one);
    _ = try page.frame(.{});
    for (0..3) |_| _ = try page.frame(.{ .down = true });
    try expectEqual(@as(?u32, 3), focused(&page));
    const set = page.store.find("stock").?;
    const next = set.rows.items[4].identity;
    _ = try set.remove(3);
    _ = try page.frame(.{});
    try expectEqual(@as(?u32, 3), focused(&page));
    try expectEqual(next, page.instance.view.focus_row);
    // The last one of all: the one before it.
    set.clear();
    _ = try page.frame(.{});
    try expectEqual(@as(?u32, null), focused(&page));
}

test "ui.interact: a header is reached from the first row, and pressing it sorts" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var made = components.List{ .size = .{ 600, 400, 0, 0 }, .layout = .table, .select = .one, .row_height = 40 };
    made.setItems("stock");
    _ = made.addColumn("Name", "name", 0);
    _ = made.addColumn("Price", "{item.price:,} gold", 200);
    const list = try page.add("Stock", page.root, made);
    _ = try page.fill("stock", 100);
    _ = try page.frame(.{});
    // The first focus is a row, though the header is above it.
    try expectEqual(@as(?u32, 0), focused(&page));
    _ = try page.frame(.{ .up = true });
    try expectEqual(view_mod.header_row, page.instance.view.focus_row & 0xFFFF_FF00);
    _ = try page.frame(.{ .right = true });
    try expectEqual(view_mod.header_row + 1, page.instance.view.focus_row);
    _ = try page.frame(.{ .accept = true });
    const held = page.instance.view.lists.get(list).?;
    try std.testing.expectEqualStrings("price", held.getSort());
    _ = try page.frame(.{ .accept = true });
    try std.testing.expectEqualStrings("-price", held.getSort());
    _ = try page.frame(.{ .down = true });
    try expectEqual(@as(?u32, 0), focused(&page));
}

test "ui.interact: the stick scrolls the biggest page when nothing in it can be focused" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try market(&page, .none);
    _ = try page.add("Close", page.root, components.Button{ .anchor = .bottom, .pivot = .bottom });
    _ = try page.frame(.{});
    try expectEqual((try page.node("Close")).entity, page.instance.focus);
    for (0..10) |_| _ = try page.frame(.{ .stick = .{ 0, 1 } });
    const held = page.instance.view.lists.get(list).?;
    try expectEqual(@as(f64, 220), held.scroll.offset);
    _ = try page.frame(.{ .page = 1 });
    try expect(held.scroll.target > 500);
}

test "ui.interact: a walk stays in a scrolled panel to its end, then leaves it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const area = try page.add("Area", page.root, components.Panel{ .size = .{ 300, 300, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .scroll = .vertical, .layout = .column, .justify = .start, .gap = 10 });
    const names = [_][]const u8{ "One", "Two", "Three", "Four", "Five", "Six" };
    for (names) |name| _ = try page.add(name, area, components.Button{ .size = .{ 200, 90, 0, 0 } });
    // Under the panel, and nearer to its third button than the fourth is drawn.
    _ = try page.add("Close", page.root, components.Button{ .size = .{ 200, 40, 0, 0 }, .offset = .{ 0, 180, 0, 0 } });
    _ = try page.frame(.{});
    for (names) |name| {
        try expectEqual((try page.node(name)).entity, page.instance.focus);
        try page.wait(20);
        const node = try page.node(name);
        const box = try page.node("Area");
        try expect(node.rect.y >= box.rect.y - 0.5 and node.rect.bottom() <= box.rect.bottom() + 0.5);
        _ = try page.frame(.{ .down = true });
    }
    try expectEqual((try page.node("Close")).entity, page.instance.focus);
    // Back in: at something in sight, never at what is scrolled away under it.
    _ = try page.frame(.{ .up = true });
    try expectEqual((try page.node("Six")).entity, page.instance.focus);
}

test "ui.interact: a button outside a page is pressed as the pointer goes down, as it always was" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const play = try page.add("Play", page.root, components.Button{});
    _ = try page.frame(.{});
    const at = on(try page.node("Play"));
    var events = try page.frame(.{ .pointer = at, .click = true, .held = true });
    try expectEqual(play, has(events, .click).?.source);
    events = try page.frame(.{ .pointer = at });
    try expect(has(events, .click) == null);
}

test "ui.interact: hands at rest change nothing and allocate nothing" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try market(&page, .one);
    _ = try page.add("Play", page.root, components.Button{ .anchor = .bottom_left });
    const at = [2]f32{ 960, 540 };
    for (0..3) |_| _ = try page.frame(.{ .pointer = at, .pointer_moved = true });
    const passes = page.instance.view.stats.passes;
    for (0..60) |_| _ = try page.frame(.{ .pointer = at });
    try expectEqual(passes, page.instance.view.stats.passes);
}

test "ui.interact: what is past an edge that does not scroll is pressed all the same" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try stockList(&page, .{ .row_height = 40 });
    const row = try page.add("Row", list, components.Panel{ .layout = .row, .justify = .start, .size = .{ 100, 40, 0, 0 }, .height_mode = .pixels });
    _ = try page.add("Wide", row, components.Panel{ .size = .{ 700, 40, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    const buy = try page.add("Buy", row, components.Button{ .size = .{ 120, 40, 0, 0 } });
    _ = try page.fill("stock", 5);
    _ = try page.frame(.{});
    // Out of sight, it is not where the focus starts; asked for, it is.
    page.instance.focus = buy;
    page.instance.view.setFocusPlace(page.store.find("stock").?.rows.items[0].identity, 0);
    page.instance.focus_seeded = true;
    const events = try page.frame(.{ .accept = true });
    try expectEqual(buy, has(events, .click).?.source);
}

test "ui.interact: a screen begins where it says, and writes in no field it only fell back on" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const find = try page.add("Find", page.root, components.TextField{ .anchor = .top, .pivot = .top });
    const list = try stockList(&page, .{ .anchor = .bottom_left, .pivot = .bottom_left, .select = .focused, .row_height = 40, .size = .{ 300, 400, 0, 0 } });
    const foot = try page.add("Foot", page.root, components.Panel{ .anchor = .bottom_right, .pivot = .bottom_right, .size = .{ 300, 60, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .layout = .row });
    const sell = try page.add("Sell", foot, components.Button{ .size = .{ 120, 40, 0, 0 } });
    const screen = page.instance.world.getComponentMut(page.root, components.Screen).?;

    // Nobody said: the first thing there is, and that one is typed in.
    _ = try page.frame(.{});
    try expectEqual(find, page.instance.view.typing);

    screen.setFocus("Stock");
    page.instance.view.typing = 0xFFFF_FFFF;
    page.instance.focus_seeded = false;
    // It has no rows yet, so the focus is on the field, and nothing is written there.
    _ = try page.frame(.{});
    try expectEqual(find, page.instance.focus);
    try expectEqual(@as(u32, 0xFFFF_FFFF), page.instance.view.typing);
    _ = try page.fill("stock", 5);
    page.instance.focus_seeded = false;
    _ = try page.frame(.{});
    try expectEqual(list, page.instance.focus);
    try expectEqual(page.store.find("stock").?.rows.items[0].identity, page.instance.view.focus_row);

    // A panel is the first thing in it.
    screen.setFocus("Foot");
    page.instance.focus_seeded = false;
    _ = try page.frame(.{});
    try expectEqual(sell, page.instance.focus);
    // Walking there and back is as it was: it only begins there.
    page.instance.focus = list;
    page.instance.view.setFocusPlace(page.store.find("stock").?.rows.items[2].identity, 0);
    _ = try page.frame(.{});
    try expectEqual(list, page.instance.focus);
}
