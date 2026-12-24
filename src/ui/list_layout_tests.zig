//! A list as rectangles: `src/ui/list_layout.zig`.
const std = @import("std");
const testing = std.testing;
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const data = @import("data.zig");
const words = @import("words.zig");
const theme_mod = @import("theme.zig");
const Page = @import("page_test_kit.zig").Page;

const allocator = testing.allocator;

/// A list of things 400 tall, its rows 40 tall and 4 apart: ten fit, or nine and
/// a piece.
fn thingPage(count: usize) !struct { page: Page, list: u32 } {
    var page = try Page.init(1920, 1080);
    errdefer page.deinit();
    const list = try page.list("Things", "things", 600, 400);
    _ = try page.line("Name", list, "{index}. {item.name}", 40);
    _ = try page.fill("things", count);
    return .{ .page = page, .list = list };
}

test "a list of five thousand rows lays out only the ones in sight" {
    var made = try thingPage(5000);
    defer made.page.deinit();
    const page = &made.page;
    const nodes = try page.layOut();
    try testing.expectEqual(@as(usize, 10), page.pieces(.row));
    try testing.expect(nodes.len < 30);
    try testing.expectEqual(@as(f32, 0), page.row(0).?.rect.y);
    try testing.expectEqual(@as(f32, 44), page.row(1).?.rect.y);
    try testing.expectEqual(@as(f32, 40), page.row(1).?.rect.h);
    try testing.expect(page.row(10) == null);
    var buffer: [64]u8 = undefined;
    try testing.expectStringStartsWith(page.said("Name", &buffer), "1. Thing 1 | 2. Thing 2 | ");

    // Half way down it is as quick: the row there is a division away.
    const held = page.instance.view.lists.get(made.list).?;
    held.scroll.jump(44 * 2500);
    page.instance.view.touch();
    _ = try page.layOut();
    try testing.expectEqual(@as(f32, 0), page.row(2500).?.rect.y);
    try testing.expectEqual(@as(usize, 10), page.pieces(.row));
    try testing.expectStringStartsWith(page.said("Name", &buffer), "2501. Thing 2501 | ");
}

test "nothing is laid out again when nothing changed, and one row when one did" {
    var made = try thingPage(5000);
    defer made.page.deinit();
    const page = &made.page;
    _ = try page.layOut();
    try testing.expectEqual(@as(u64, 1), page.instance.view.stats.passes);
    const first = page.instance.view.stats.rows_laid;
    for (0..100) |_| _ = try page.layOut();
    try testing.expectEqual(@as(u64, 1), page.instance.view.stats.passes);
    try testing.expectEqual(@as(u64, 100), page.instance.view.stats.unchanged);

    // One price changes: one row is made again, the others are only put back.
    const set = page.store.find("things").?;
    try set.update(3, &.{.{ .name = "price", .value = .{ .number = 5 } }});
    _ = try page.layOut();
    try testing.expectEqual(first + 1, page.instance.view.stats.rows_laid);
    try testing.expectEqual(@as(u64, 9), page.instance.view.stats.rows_kept);

    // One out of sight: not even that.
    try set.update(4000, &.{.{ .name = "price", .value = .{ .number = 5 } }});
    _ = try page.layOut();
    try testing.expectEqual(first + 1, page.instance.view.stats.rows_laid);

    // The whole table handed over again, the same: nothing at all.
    const passes = page.instance.view.stats.passes;
    _ = try page.fill("things", 5000);
    const again = page.store.find("things").?;
    try again.update(3, &.{.{ .name = "price", .value = .{ .number = 5 } }});
    _ = try page.layOut();
    try testing.expect(page.instance.view.stats.rows_laid <= first + 3);
    try testing.expect(page.instance.view.stats.passes <= passes + 1);
}

test "scrolling makes only the rows that come into sight" {
    var made = try thingPage(5000);
    defer made.page.deinit();
    const page = &made.page;
    _ = try page.layOut();
    const first = page.instance.view.stats.rows_laid;
    const held = page.instance.view.lists.get(made.list).?;
    try testing.expect(held.scroll.by(90));
    while (page.instance.view.step()) _ = try page.layOut();
    // Two rows and a piece further: three new ones, however many frames it took.
    try testing.expect(page.instance.view.stats.rows_laid - first <= 3);
    try testing.expectEqual(@as(f32, -2), page.row(2).?.rect.y);
    // And back: they are still made.
    const there = page.instance.view.stats.rows_laid;
    try testing.expect(held.scroll.by(-90));
    while (page.instance.view.step()) _ = try page.layOut();
    try testing.expectEqual(there, page.instance.view.stats.rows_laid);
    try testing.expectEqual(@as(f32, 0), page.row(0).?.rect.y);
}

test "a list filters and sorts by what the game says, and only when that changes" {
    var made = try thingPage(200);
    defer made.page.deinit();
    const page = &made.page;
    const list = page.instance.world.getComponentMut(made.list, components.List).?;
    list.setFilter("name ~ {search}");
    list.setSort("-price");
    const Game = struct {
        var search: []const u8 = "";
        fn lookup(_: *anyopaque, name: []const u8, _: []u8) ?data.Value {
            return if (std.mem.eql(u8, name, "search")) .{ .text = search } else null;
        }
    };
    page.outside = .{ .ctx = undefined, .lookup = Game.lookup };
    Game.search = "";
    _ = try page.layOut();
    const held = page.instance.view.lists.get(made.list).?;
    try testing.expectEqual(@as(usize, 200), held.order.items.len);
    Game.search = "thing 19";
    _ = try page.layOut();
    // 19 and 190 to 199.
    try testing.expectEqual(@as(usize, 11), held.order.items.len);
    const orders = page.instance.view.stats.orders;
    for (0..10) |_| _ = try page.layOut();
    page.instance.view.touch();
    _ = try page.layOut();
    try testing.expectEqual(orders, page.instance.view.stats.orders);
    var last: f64 = std.math.inf(f64);
    for (0..11) |position| {
        const price = held.rowAt(page.store.find("things").?, position).?.get("price").number;
        try testing.expect(price <= last);
        last = price;
    }
}

test "a list goes by what a drop-down says, and by a column that was pressed since" {
    var made = try thingPage(30);
    defer made.page.deinit();
    const page = &made.page;
    page.instance.world.getComponentMut(made.list, components.List).?.setSort("{Order.value}");
    const Game = struct {
        var order: []const u8 = "";
        fn lookup(_: *anyopaque, name: []const u8, _: []u8) ?data.Value {
            return if (std.mem.eql(u8, name, "Order.value")) .{ .text = order } else null;
        }
        fn first(on: *Page, list: u32) !f64 {
            _ = try on.layOut();
            const held = on.instance.view.lists.get(list).?;
            return held.rowAt(on.store.find("things").?, 0).?.get("id").number;
        }
    };
    page.outside = .{ .ctx = undefined, .lookup = Game.lookup };
    // A word no row has: as they stand in the table.
    Game.order = "found";
    try testing.expectEqual(@as(f64, 1), try Game.first(page, made.list));
    Game.order = "-id";
    try testing.expectEqual(@as(f64, 30), try Game.first(page, made.list));
    // The column that was pressed goes before it...
    const held = page.instance.view.lists.get(made.list).?;
    held.sortFrom("price");
    page.instance.view.touch();
    try testing.expectEqual(@as(f64, 1), try Game.first(page, made.list));
    try testing.expectEqualStrings("price", held.sortNow());
    // ... until the drop-down says something else.
    Game.order = "-level, name";
    try testing.expectEqual(@as(f64, 30), try Game.first(page, made.list));
    try testing.expectEqualStrings("-level, name", held.sortNow());
    // A press on the column it goes by already turns it round.
    held.sortFrom("level");
    try testing.expectEqualStrings("level", held.sortNow());
    Game.order = "price";
    _ = try Game.first(page, made.list);
    held.sortFrom("price");
    try testing.expectEqualStrings("-price", held.sortNow());
}

test "what a person reads stays where it is when rows come in above it" {
    var made = try thingPage(300);
    defer made.page.deinit();
    const page = &made.page;
    _ = try page.layOut();
    const held = page.instance.view.lists.get(made.list).?;
    held.scroll.jump(44 * 100 + 10);
    page.instance.view.touch();
    _ = try page.layOut();
    var buffer: [64]u8 = undefined;
    try testing.expectStringStartsWith(page.said("Name", &buffer), "101. Thing 101 | ");
    const top = page.row(100).?.rect.y;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const set = page.store.find("things").?;
    for (0..5) |index| try set.insert(0, try Page.thing(arena.allocator(), 1000 + index));
    _ = try page.layOut();
    try testing.expectStringStartsWith(page.said("Name", &buffer), "106. Thing 101 | ");
    try testing.expectEqual(top, page.row(105).?.rect.y);
    // At the very top it is the newest that a person wants to see.
    held.scroll.jump(0);
    page.instance.view.touch();
    _ = try page.layOut();
    try set.insert(0, try Page.thing(arena.allocator(), 2000));
    _ = try page.layOut();
    try testing.expectStringStartsWith(page.said("Name", &buffer), "1. Thing 2001 | ");
}

test "a chosen row stays chosen wherever it goes, and is forgotten when it is gone" {
    var made = try thingPage(50);
    defer made.page.deinit();
    const page = &made.page;
    page.instance.world.getComponentMut(made.list, components.List).?.select = .one;
    _ = try page.layOut();
    const held = page.instance.view.lists.get(made.list).?;
    const set = page.store.find("things").?;
    try held.selected.put(allocator, set.rows.items[4].identity, {});
    page.instance.view.touch();
    _ = try page.layOut();
    try testing.expect(page.row(4).?.selected);
    try testing.expect(page.row(4).?.color[3] > 0);
    held.sortBy("name");
    page.instance.view.touch();
    _ = try page.layOut();
    const position = held.positionOf(set, set.rows.items[4].identity).?;
    try testing.expect(position != 4);
    try testing.expect(!page.row(4).?.selected);
    try set.remove(4);
    _ = try page.layOut();
    try testing.expectEqual(@as(usize, 0), held.selected.count());
}

test "a chat's rows are as tall as their words, and it stays at the newest" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Chat", "chat", 400, 200);
    page.instance.world.getComponentMut(list, components.List).?.follow = true;
    var template = components.Text{ .size = .{ 100, 0, 0, 0 }, .height_mode = .fit, .text_align = .left, .text_size = 20 };
    template.setText("{item}");
    _ = try page.add("Line", list, template);
    const set = try page.store.open("chat");
    const long = "a rather long thing to say that does not fit on one line of four hundred pixels and so goes on to a second and perhaps a third";
    for (0..200) |index| {
        try set.insert(index, &.{.{ .name = "value", .value = .{ .text = if (index % 3 == 0) long else "short" } }});
    }
    _ = try page.layOut();
    // The newest is the last thing in sight, and rows do not lie on each other.
    const last = page.row(199).?;
    try testing.expectEqual(@as(f32, 200), last.rect.bottom());
    var bottom: f32 = -1000;
    var tallest: f32 = 0;
    var shortest: f32 = 1000;
    for (page.nodes) |node| {
        if (node.part != .row) continue;
        try testing.expect(node.rect.y >= bottom);
        bottom = node.rect.bottom();
        tallest = @max(tallest, node.rect.h);
        shortest = @min(shortest, node.rect.h);
    }
    try testing.expect(tallest >= shortest * 3);

    // Another line comes: the list goes to it.
    try set.insert(200, &.{.{ .name = "value", .value = .{ .text = "the newest" } }});
    _ = try page.layOut();
    while (page.instance.view.step()) _ = try page.layOut();
    try testing.expectEqual(@as(f32, 200), page.row(200).?.rect.bottom());

    // Not when the player has scrolled up to read.
    const held = page.instance.view.lists.get(list).?;
    held.follows = false;
    held.scroll.jump(held.scroll.offset - 500);
    page.instance.view.touch();
    _ = try page.layOut();
    const reading = held.anchor;
    for (0..20) |index| try set.insert(201 + index, &.{.{ .name = "value", .value = .{ .text = long } }});
    _ = try page.layOut();
    try testing.expectEqual(reading, held.anchor);
}

test "a row taller than its list is shown from its start, and the list comes to rest there" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Chat", "chat", 400, 50);
    var template = components.Text{ .size = .{ 100, 0, 0, 0 }, .height_mode = .fit, .text_align = .left, .text_size = 20 };
    template.setText("{item}");
    _ = try page.add("Line", list, template);
    const set = try page.store.open("chat");
    const long = "a rather long thing to say that does not fit on one line of four hundred pixels and so goes on to a second and perhaps a third";
    for (0..9) |index| try set.insert(index, &.{.{ .name = "value", .value = .{ .text = if (index == 4) long else "short" } }});
    _ = try page.layOut();
    const held = page.instance.view.lists.get(list).?;
    // What the keys do when they come to a row.
    held.wanted = set.rows.items[4].identity;
    page.instance.view.touch();
    _ = try page.layOut();
    var frames: usize = 0;
    while (frames < 200 and page.instance.view.step()) : (frames += 1) _ = try page.layOut();
    try testing.expect(frames < 200);
    const row = page.row(4).?;
    try testing.expect(row.rect.h > 50);
    try testing.expectEqual(@as(f32, 0), row.rect.y);
    try testing.expectEqual(@as(u32, 0), held.wanted);
}

test "rows measured for the first time do not move what is in sight" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Chat", "chat", 400, 200);
    var template = components.Text{ .size = .{ 100, 0, 0, 0 }, .height_mode = .fit, .text_align = .left, .text_size = 20 };
    template.setText("{item}");
    _ = try page.add("Line", list, template);
    const set = try page.store.open("chat");
    var random = std.Random.DefaultPrng.init(5);
    var text: [400]u8 = undefined;
    for (&text, 0..) |*char, index| char.* = if (index % 7 == 6) ' ' else 'x';
    for (0..400) |index| {
        const length = random.random().intRangeAtMost(usize, 1, 400);
        try set.insert(index, &.{.{ .name = "value", .value = .{ .text = text[0..length] } }});
    }
    _ = try page.layOut();
    const held = page.instance.view.lists.get(list).?;
    held.scroll.jump(9000);
    page.instance.view.touch();
    _ = try page.layOut();
    // Up again a little at a time: the row in sight goes down by exactly as much
    // as the list was scrolled, though the ones coming in were never seen.
    for (0..100) |_| {
        const anchor = held.anchor;
        const before = held.anchor_by;
        const position = held.positionOf(set, anchor).?;
        const y = page.row(position).?.rect.y;
        if (before < 8) {
            held.scroll.jump(held.scroll.offset - 8);
            page.instance.view.touch();
            _ = try page.layOut();
            try testing.expectApproxEqAbs(y + 8, page.row(position).?.rect.y, 1.01);
        } else {
            held.scroll.jump(held.scroll.offset - @min(before, 8));
            page.instance.view.touch();
            _ = try page.layOut();
        }
    }
}

test "a grid puts as many cells side by side as fit, or as many as it says" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Bag", "things", 330, 220);
    page.instance.world.getComponentMut(list, components.List).?.layout = .grid;
    page.instance.world.getComponentMut(list, components.List).?.gap = 6;
    _ = try page.add("Slot", list, components.Panel{ .size = .{ 64, 64, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .padding = 0 });
    _ = try page.fill("things", 300);
    _ = try page.layOut();
    // 330 less the scroll bar is room for four of 64 and three gaps of 6 (274).
    const held = page.instance.view.lists.get(list).?;
    try testing.expectEqual(@as(usize, 4), held.geometry.across);
    try testing.expectEqual(page.row(0).?.rect.y, page.row(3).?.rect.y);
    try testing.expectEqual(page.row(0).?.rect.x, page.row(4).?.rect.x);
    try testing.expectEqual(@as(f32, 70), page.row(4).?.rect.y);
    try testing.expectEqual(@as(f32, 70), page.row(1).?.rect.x - page.row(0).?.rect.x);
    // Whole lines only, and only the lines in sight.
    try testing.expectEqual(@as(usize, 16), page.pieces(.row));

    page.instance.world.getComponentMut(list, components.List).?.across = 3;
    _ = try page.layOut();
    try testing.expectEqual(@as(usize, 3), held.geometry.across);
    try testing.expectEqual(page.row(0).?.rect.x, page.row(3).?.rect.x);
}

test "a table has a header, its columns line up, and what does not fit ends in dots" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const entity = try page.list("Sales", "things", 500, 300);
    const list = page.instance.world.getComponentMut(entity, components.List).?;
    list.layout = .table;
    list.setSort("-price");
    try testing.expect(list.addColumn("Name", "name", 0));
    try testing.expect(list.addColumn("Price", "{item.price:,} gold", 160));
    try testing.expect(list.addColumn("Level", "level", 80));
    list.columns[1].text_align = .right;
    const set = try page.fill("things", 40);
    try set.update(0, &.{.{ .name = "name", .value = .{ .text = "A thing with a name far too long for its column" } }});
    try set.update(0, &.{.{ .name = "price", .value = .{ .number = 1234567 } }});
    _ = try page.layOut();
    var name: ?layout.Node = null;
    var price: ?layout.Node = null;
    var heads: usize = 0;
    var name_head: ?layout.Node = null;
    var price_head: ?layout.Node = null;
    for (page.nodes) |node| {
        if (node.part == .header_cell) {
            heads += 1;
            if (std.mem.eql(u8, node.name, "Name")) name_head = node;
            if (std.mem.eql(u8, node.name, "Price")) price_head = node;
        }
        if (node.part != .cell or node.row_index != 0) continue;
        if (std.mem.eql(u8, node.name, "Name")) name = node;
        if (std.mem.eql(u8, node.name, "Price")) price = node;
    }
    try testing.expectEqual(@as(usize, 3), heads);
    try testing.expectEqualStrings("1,234,567 gold", price.?.text);
    try testing.expectEqual(price.?.rect.right(), price_head.?.rect.right() - 8);
    try testing.expect(std.mem.endsWith(u8, name.?.runs[0].text, "\u{2026}"));
    try testing.expect(name.?.runs[0].w <= name.?.rect.w);
    // The words say all of it, for whoever reads the screen aloud or checks it.
    try testing.expect(std.mem.endsWith(u8, name.?.text, "column"));
    // It is sorted by price from the dearest: the header says so.
    try testing.expectEqual(layout.Mark.down, price_head.?.mark);
    try testing.expect(price_head.?.mark_rect.right() <= price_head.?.rect.x + price_head.?.runs[0].x);
    try testing.expect(price_head.?.mark_rect.x >= price_head.?.rect.x);
    // A title stands right over the words of its column, at the left and at the right.
    try testing.expectEqual(name.?.rect.x + name.?.runs[0].x, name_head.?.rect.x + name_head.?.runs[0].x);
    try testing.expectApproxEqAbs(price.?.rect.x + price.?.runs[0].x + price.?.runs[0].w, price_head.?.rect.x + price_head.?.runs[0].x + price_head.?.runs[0].w, 1);
    // The rows start under the header.
    try testing.expectEqual(price_head.?.rect.bottom(), page.row(0).?.rect.y);
}

test "a title that sorts is tall enough for a finger in a small window, and one that only tells is as tall as its words" {
    var page = try Page.init(800, 600);
    defer page.deinit();
    page.theme = try theme_mod.fromJson("{\"styles\":{\"list_header\":{\"size\":16}}}");
    const list = try page.list("Sales", "things", 600, 400);
    page.instance.world.getComponentMut(list, components.List).?.layout = .table;
    try testing.expect(page.instance.world.getComponentMut(list, components.List).?.addColumn("Name", "name", 0));
    _ = try page.fill("things", 3);
    _ = try page.layOut();
    try testing.expectEqual(layout.finger, (try page.node("Name")).rect.h);
    page.instance.world.getComponentMut(list, components.List).?.columns[0].sort = false;
    _ = try page.layOut();
    try testing.expectEqual(@as(f32, 20), (try page.node("Name")).rect.h);
}

test "a row looks the way its style says while it is chosen or pointed at" {
    var made = try thingPage(20);
    defer made.page.deinit();
    const page = &made.page;
    page.instance.world.getComponentMut(made.list, components.List).?.select = .one;
    page.theme = try theme_mod.fromManifestJson(allocator,
        \\{"theme": {"styles": {
        \\  "row": {"fill": "none", "selected": {"fill": "#ff0000ff"}, "hover": {"fill": "#00ff00ff"}},
        \\  "text": {"selected": {"color": "#0000ffff"}}
        \\}}}
    );
    page.environment = 1;
    _ = try page.layOut();
    try testing.expectEqual(@as(f32, 0), page.row(2).?.color[3]);
    const laid = page.instance.view.stats.rows_laid;
    const held = page.instance.view.lists.get(made.list).?;
    const identity = page.store.find("things").?.rows.items[2].identity;
    try held.selected.put(allocator, identity, {});
    page.instance.view.touch();
    _ = try page.layOut();
    // Only that row was made again.
    try testing.expectEqual(laid + 1, page.instance.view.stats.rows_laid);
    try testing.expectEqual(theme_mod.parseHex("#ff0000ff").?, page.row(2).?.color);
    for (page.nodes) |node| {
        if (node.kind != .text) continue;
        const blue = theme_mod.parseHex("#0000ffff").?;
        try testing.expectEqual(node.row == identity, std.meta.eql(node.text_color, blue));
    }
    page.instance.view.setHover(.{ .entity = made.list, .row = identity }, .{ .entity = made.list, .row = identity });
    _ = try page.layOut();
    try testing.expectEqual(theme_mod.parseHex("#00ff00ff").?, page.row(2).?.color);
}

test "a widget in a row is there only while what it waits for is so" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Bag", "things", 600, 400);
    const cell = try page.add("Cell", list, components.Panel{ .size = .{ 100, 40, 0, 0 }, .height_mode = .pixels, .layout = .row });
    _ = try page.line("Name", cell, "{item.name}", 40);
    const count = try page.line("Count", cell, "{item.level}", 40);
    var shown = components.ShowWhen{};
    shown.setWhen("{item.level} > 1");
    try page.instance.world.setComponent(count, components.ShowWhen, shown);
    _ = try page.fill("things", 5);
    _ = try page.layOut();
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("2 | 3 | 4", page.said("Count", &buffer));
}

test "a row that says no picture has none" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Bag", "things", 600, 400);
    var icon = components.Image{ .size = .{ 40, 40, 0, 0 } };
    icon.setTexture("art/{item.icon}.png");
    _ = try page.add("Icon", list, icon);
    const things = try page.store.open("things");
    try things.replace(&.{
        &.{.{ .name = "icon", .value = .{ .text = "sword" } }},
        &.{.{ .name = "name", .value = .{ .text = "a bare thing" } }},
        &.{.{ .name = "icon", .value = .{ .text = "" } }},
    });
    var seen: usize = 0;
    for (try page.layOut()) |node| {
        if (node.kind != .image) continue;
        try testing.expectEqualStrings(if (seen == 0) "art/sword.png" else "", node.texture);
        seen += 1;
    }
    try testing.expectEqual(@as(usize, 3), seen);
}

test "an empty list says so, and a list whose table is not there yet says nothing wrong" {
    var made = try thingPage(3);
    defer made.page.deinit();
    const page = &made.page;
    const list = page.instance.world.getComponentMut(made.list, components.List).?;
    components.ui_common.setString(&list.empty_text, &list.empty_text_len, "Nothing for sale");
    page.store.find("things").?.clear();
    _ = try page.layOut();
    try testing.expectEqual(@as(usize, 1), page.pieces(.empty));
    try testing.expectEqual(@as(usize, 0), page.pieces(.row));
    _ = page.store.drop("things");
    _ = try page.layOut();
    try testing.expectEqual(@as(usize, 1), page.pieces(.empty));
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("", page.said("Name", &buffer));
}

test "a list in a file being looked at shows its template once, as it is written" {
    var made = try thingPage(3);
    defer made.page.deinit();
    const page = &made.page;
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    try layout.layout(allocator, &page.instance.world, .{ .width = 1920, .height = 1080, .theme = &page.theme }, &nodes);
    var found: usize = 0;
    for (nodes.items) |node| if (node.kind == .text) {
        found += 1;
        try testing.expectEqualStrings("{index}. {item.name}", node.text);
        try testing.expectEqual(@as(f32, 600), node.rect.w);
        try testing.expectEqual(@as(f32, 40), node.rect.h);
    };
    try testing.expectEqual(@as(usize, 1), found);
}

test "a list as tall as its rows grows with them, up to its room" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Party", "things", 300, 0);
    page.instance.world.getComponentMut(list, components.List).?.height_mode = .fit;
    _ = try page.line("Name", list, "{item.name}", 40);
    _ = try page.fill("things", 3);
    _ = try page.layOut();
    try testing.expectEqual(@as(f32, 128), (try page.node("Party")).rect.h);
    try testing.expectEqual(@as(usize, 0), page.pieces(.scroll_track));
    _ = try page.fill("things", 100);
    _ = try page.layOut();
    try testing.expectEqual(@as(f32, 1080), (try page.node("Party")).rect.h);
    try testing.expectEqual(@as(usize, 1), page.pieces(.scroll_track));
}

test "a table of a hundred thousand rows is right to the pixel at its end" {
    var made = try thingPage(0);
    defer made.page.deinit();
    const page = &made.page;
    page.height = 2160;
    page.width = 3840;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const given = try arena.allocator().alloc([]const data.Field, data.max_rows);
    for (given) |*fields| fields.* = &.{.{ .name = "name", .value = .{ .text = "same" } }};
    try (try page.store.open("things")).replace(given);
    _ = try page.layOut();
    const held = page.instance.view.lists.get(made.list).?;
    held.scroll.jump(held.scroll.limit());
    page.instance.view.touch();
    _ = try page.layOut();
    const last = page.row(data.max_rows - 1).?;
    try testing.expectEqual(@as(f32, 800), last.rect.bottom());
    try testing.expectEqual(@as(f32, 80), last.rect.h);
    try testing.expectEqual(last.rect.y - 88, page.row(data.max_rows - 2).?.rect.y);
}

test "a grid that is exactly as big as its cells keeps every one of them at any window size" {
    // Ten cells of 74 and nine gaps of 8 are 812, and a line of 76 is as tall as its list.
    const sizes = [_][2]u32{ .{ 1920, 1080 }, .{ 800, 600 }, .{ 1280, 720 }, .{ 1366, 768 }, .{ 2560, 1440 }, .{ 3440, 1440 }, .{ 3840, 2160 }, .{ 1600, 900 }, .{ 1280, 800 } };
    for (sizes) |size| {
        var page = try Page.init(size[0], size[1]);
        defer page.deinit();
        const list = try page.list("Actions", "things", 812, 76);
        page.instance.world.getComponentMut(list, components.List).?.layout = .grid;
        page.instance.world.getComponentMut(list, components.List).?.gap = 8;
        _ = try page.add("Slot", list, components.Panel{ .size = .{ 74, 76, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .padding = 0 });
        const buffs = try page.list("Buffs", "things", 330, 208);
        page.instance.world.getComponentMut(buffs, components.List).?.layout = .grid;
        page.instance.world.getComponentMut(buffs, components.List).?.gap = 8;
        page.instance.world.getComponentMut(buffs, components.List).?.across = 5;
        _ = try page.add("Buff", buffs, components.Panel{ .size = .{ 60, 100, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .padding = 0 });
        _ = try page.fill("things", 10);
        _ = try page.layOut();
        try testing.expectEqual(@as(usize, 10), page.instance.view.lists.get(list).?.geometry.across);
        // Nothing to scroll, so no bar that takes the room of a cell.
        try testing.expectEqual(@as(usize, 0), page.pieces(.scroll_track));
        const box = try page.node("Actions");
        for (page.nodes) |node| if (node.part == .row and node.entity == list) {
            try testing.expect(node.rect.right() <= box.rect.right() and node.rect.bottom() <= box.rect.bottom());
        };
    }
}

/// Three people, and under each name what works on them: `Buffs` is a list in the row of
/// `Party`, and shows the rows of its own table that are about that person.
const PartyPage = struct {
    page: Page,
    party: u32,
    buffs: u32,
    line: u32,

    fn init() !PartyPage {
        var page = try Page.init(1920, 1080);
        errdefer page.deinit();
        const party = try page.list("Party", "party", 600, 400);
        const member = try page.add("Member", party, components.Panel{ .size = .{ 100, 0, 0, 0 }, .height_mode = .fit, .layout = .column, .justify = .start, .gap = 0, .padding = 0 });
        _ = try page.line("Name", member, "{item.name}", 40);
        var made = components.List{ .size = .{ 100, 0, 0, 0 }, .width_mode = .percent, .height_mode = .fit, .gap = 0, .padding = 0 };
        made.setItems("buffs");
        made.setFilter("who = {item.id}");
        const buffs = try page.add("Buffs", member, made);
        const line = try page.line("Buff", buffs, "{index}. {item.name}", 20);
        const people = try page.store.open("party");
        try people.replace(&.{ &person("ann", "Ann"), &person("ben", "Ben"), &person("cleo", "Cleo") });
        const on = try page.store.open("buffs");
        try on.replace(&.{ &buff("ann", "Haste"), &buff("cleo", "Haste"), &buff("ann", "Shield") });
        return .{ .page = page, .party = party, .buffs = buffs, .line = line };
    }

    fn person(id: []const u8, name: []const u8) [2]data.Field {
        return .{ .{ .name = "id", .value = .{ .text = id } }, .{ .name = "name", .value = .{ .text = name } } };
    }

    fn buff(who: []const u8, name: []const u8) [2]data.Field {
        return .{ .{ .name = "who", .value = .{ .text = who } }, .{ .name = "name", .value = .{ .text = name } } };
    }

    /// Let `count` things called by their number work on Ann.
    fn give(self: *PartyPage, comptime count: usize) !void {
        var given: [count][2]data.Field = undefined;
        var rows: [count][]const data.Field = undefined;
        var numbers: [count][8]u8 = undefined;
        for (&given, &rows, &numbers, 0..) |*fields, *row, *number, index| {
            fields.* = buff("ann", try std.fmt.bufPrint(number, "{d}", .{index + 1}));
            row.* = fields;
        }
        try self.page.store.find("buffs").?.replace(&rows);
    }

    /// Where the row at `position` of a list is: of its first one, when it is there often.
    fn rowOf(self: *const PartyPage, list: u32, position: usize) !layout.Rect {
        for (self.page.nodes) |node| if (node.part == .row and node.entity == list and node.row_index == position) return node.rect;
        return error.NoRow;
    }
};

test "a list in a list's row shows what is about that row, as tall as that is, and follows its own table" {
    var made = try PartyPage.init();
    const page = &made.page;
    defer page.deinit();
    var buffer: [128]u8 = undefined;
    _ = try page.layOut();
    try testing.expectEqualStrings("1. Haste | 2. Shield | 1. Haste", page.said("Buff", &buffer));
    for ([_][2]f32{ .{ 0, 80 }, .{ 84, 40 }, .{ 128, 60 } }, 0..) |place, position| {
        const box = try made.rowOf(made.party, position);
        try testing.expectEqual(place, [2]f32{ box.y, box.h });
    }
    // The second is under the first, and as wide as the row they stand in.
    const shield = try made.rowOf(made.buffs, 1);
    try testing.expectEqual([2]f32{ 60, 20 }, [2]f32{ shield.y, shield.h });
    try testing.expectEqual((try made.rowOf(made.party, 0)).w, shield.w);

    // Nobody in the party has changed. What works on them has, and nothing else says so.
    const on = page.store.find("buffs").?;
    try on.replace(&.{ &PartyPage.buff("ben", "Thorns"), &PartyPage.buff("ann", "Ward"), &PartyPage.buff("ann", "Haste") });
    _ = try page.layOut();
    try testing.expectEqualStrings("1. Ward | 2. Haste | 1. Thorns", page.said("Buff", &buffer));
    try testing.expectEqual(@as(f32, 40), (try made.rowOf(made.party, 2)).h);

    // Nothing is kept of it: a hundred quiet frames cost nothing, and one person who changes
    // is one row of theirs.
    const before = page.instance.view.stats;
    for (0..100) |_| _ = try page.layOut();
    try testing.expectEqual(before.rows_laid, page.instance.view.stats.rows_laid);
    try testing.expectEqual(@as(usize, 1), page.instance.view.lists.count());
}

test "a list in a list's row shows as many as it has room for, a hundred at most, and no bar" {
    var made = try PartyPage.init();
    const page = &made.page;
    defer page.deinit();
    const world = &page.instance.world;
    try made.give(150);
    const list = world.getComponentMut(made.buffs, components.List).?;
    list.height_mode = .pixels;
    list.size[1] = 90;
    _ = try page.layOut();
    var buffer: [64]u8 = undefined;
    // Four rows and a half, and the last of them with `follow`.
    try testing.expectEqualStrings("1. 1 | 2. 2 | 3. 3 | 4. 4 | 5. 5", page.said("Buff", &buffer));
    world.getComponentMut(made.buffs, components.List).?.follow = true;
    _ = try page.layOut();
    try testing.expectEqualStrings("96. 146 | 97. 147 | 98. 148 | 99. 149 | 100. 150", page.said("Buff", &buffer));
}

test "a list in a list's row is as wide as the row: nobody could scroll it" {
    var made = try PartyPage.init();
    const page = &made.page;
    defer page.deinit();
    try made.give(12);
    const list = page.instance.world.getComponentMut(made.buffs, components.List).?;
    list.height_mode = .pixels;
    list.size[1] = 90;
    _ = try page.layOut();
    try testing.expectEqual((try made.rowOf(made.party, 0)).w, (try made.rowOf(made.buffs, 0)).w);
    for (page.nodes) |node| try testing.expect(node.entity != made.buffs or (node.part != .scroll_track and node.part != .scroll_thumb));
}

test "a list in a row of a list in a row has none: it would be there for every row of every row" {
    var made = try PartyPage.init();
    const page = &made.page;
    defer page.deinit();
    var deeper = components.List{ .size = .{ 100, 60, 0, 0 }, .width_mode = .percent, .row_height = 20, .gap = 0 };
    deeper.setItems("party");
    const third = try page.add("Deeper", made.line, deeper);
    _ = try page.line("Deep", third, "{item.name}", 20);
    _ = try page.layOut();
    var buffer: [64]u8 = undefined;
    try testing.expectError(error.NoRow, made.rowOf(third, 0));
    try testing.expectEqualStrings("", page.said("Deep", &buffer));
}

test "what is in a list in a list's row is only looked at: a press and a pad mean the row it stands in" {
    var made = try PartyPage.init();
    const page = &made.page;
    defer page.deinit();
    const world = &page.instance.world;
    // As much to press as there can be: its rows, a header that sorts, and a button in each.
    world.getComponentMut(made.party, components.List).?.select = .one;
    const list = world.getComponentMut(made.buffs, components.List).?;
    list.select = .one;
    list.layout = .table;
    try testing.expect(list.addColumn("Name", "name", 0));
    try world.setComponent(made.buffs, components.Draggable, .{});
    _ = try page.add("Drop", made.line, components.Button{ .size = .{ 60, 20, 0, 0 } });
    _ = try page.frame(.{});
    for (page.nodes) |node| if (node.list == made.buffs) {
        try testing.expect(!node.focusable and !node.lifts and !node.tells and node.offer == .none);
    };
    const second = try made.rowOf(made.buffs, 1);
    const events = try page.frame(.{ .pointer = .{ second.x + second.w / 2, second.y + second.h / 2 }, .pointer_moved = true, .click = true, .held = true });
    const chosen = for (events) |event| {
        if (event.kind == .select) break event;
    } else return error.NothingChosen;
    try testing.expectEqual(made.party, chosen.source);
    try testing.expectEqual(page.store.find("party").?.rows.items[0].identity, chosen.row);
    // With a pad it is one step to the next of them, and none into the buffs.
    for ([_]usize{ 1, 2 }) |position| {
        _ = try page.frame(.{ .right = true });
        _ = try page.frame(.{ .down = true });
        try testing.expectEqual(made.party, page.instance.focus);
        try testing.expectEqual(page.store.find("party").?.rows.items[position].identity, page.instance.view.focus_row);
    }
}
