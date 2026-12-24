const std = @import("std");
const components = @import("../components/mod.zig");
const data = @import("data.zig");
const kept_mod = @import("kept.zig");
const layout = @import("layout.zig");
const Page = @import("page_test_kit.zig").Page;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Motion = components.Motion;
const Move = components.motion_mod.Move;

fn moving(page: *Page, entity: u32, moves: []const Move) !void {
    var motion = Motion{};
    for (moves) |move| try expect(motion.add(move));
    try page.instance.world.setComponent(entity, Motion, motion);
}

fn text(says: []const u8) components.Text {
    var made = components.Text{ .size = .{ 400, 40, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .text_align = .left };
    made.setText(says);
    return made;
}

fn button(says: []const u8) components.Button {
    var made = components.Button{ .size = .{ 200, 50, 0, 0 } };
    made.setLabel(says);
    return made;
}

/// What the game around a page knows.
const Game = struct {
    health: f64 = 100,
    open: bool = true,

    fn outside(self: *Game) @import("words.zig").Outside {
        return .{ .ctx = self, .lookup = lookup };
    }

    fn lookup(ctx: *anyopaque, name: []const u8, _: []u8) ?data.Value {
        const self: *Game = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, name, "health")) return .{ .number = self.health };
        if (std.mem.eql(u8, name, "open")) return .{ .boolean = self.open };
        return null;
    }
};

fn showWhen(page: *Page, entity: u32, line: []const u8) !void {
    var shown = components.ShowWhen{};
    shown.setWhen(line);
    try page.instance.world.setComponent(entity, components.ShowWhen, shown);
}

test "ui.motion_layout: what comes into sight fades in where it is pressed already" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const play = try page.add("Play", page.root, button("Play"));
    try moving(&page, play, &.{ .{ .seconds = 0.5 }, .{ .kind = .slide, .by = .{ 0, 60, 0, 0 }, .seconds = 0.5 } });
    _ = try page.layOut();
    const at_first = try page.drawn("Play");
    try expectEqual(@as(f32, 0), at_first.drawn.seen);
    try expectEqual([2]f32{ 0, 60 }, at_first.drawn.by);
    // Its rectangle is the one at rest, and a press on that is one on it.
    const place = (try page.node("Play")).rect;
    try expectEqual(place, at_first.rect);
    try page.wait(10);
    const on_its_way = try page.drawn("Play");
    try expect(on_its_way.drawn.seen > 0 and on_its_way.drawn.seen < 1);
    try expectEqual(place, (try page.node("Play")).rect);
    _ = try page.frame(.{ .pointer = .{ place.x + 5, place.y + 5 }, .click = true });
    try expect(page.instance.view.hover.entity == play);
    try page.wait(20);
    try expect((try page.drawn("Play")).drawn.isRest());
    // Nothing is laid out for a movement: only for what is on the screen.
    const passes = page.instance.view.stats.passes;
    _ = try page.frame(.{});
    try expectEqual(passes, page.instance.view.stats.passes);
}

test "ui.motion_layout: what goes is drawn where it was, takes no room and is pressed no more" {
    var game = Game{};
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    page.outside = game.outside();
    const column = try page.add("Column", page.root, components.Panel{ .layout = .column, .gap = 10, .justify = .start });
    _ = try page.add("First", column, button("First"));
    const second = try page.add("Second", column, button("Second"));
    _ = try page.add("Third", column, button("Third"));
    try showWhen(&page, second, "{open}");
    try moving(&page, second, &.{.{ .on = .hide, .seconds = 0.5, .ease = .linear }});
    page.instance.setFocus(second);
    page.instance.focus_seeded = true;
    try page.wait(2);
    const was = (try page.node("Second")).rect;
    try expectEqual(was.y + 60, (try page.node("Third")).rect.y);

    game.open = false;
    try page.wait(1);
    const going = try page.node("Second");
    try expectEqual(was, going.rect);
    try expect(going.leaves and going.is_ghost and !going.focusable);
    // The third is where the second was, at once.
    try expectEqual(was.y, (try page.node("Third")).rect.y);
    _ = try page.frame(.{ .pointer = .{ was.x + 5, was.y + 5 } });
    try expectEqualStrings("Third", page.instance.world.getName(page.instance.view.hover.entity).?);
    // It is drawn between those it stood between.
    var order: [3][]const u8 = undefined;
    var count: usize = 0;
    for (page.nodes) |node| if (node.kind == .button) {
        order[count] = node.name;
        count += 1;
    };
    try expectEqualStrings("First", order[0]);
    try expectEqualStrings("Second", order[1]);
    try page.wait(12);
    const half = (try page.drawn("Second")).drawn.seen;
    try expect(half > 0.4 and half < 0.6);
    // Back before it had gone: it is there again, from where it was.
    game.open = true;
    try page.wait(1);
    try expect(!(try page.node("Second")).leaves);
    try expectEqual(was, (try page.node("Second")).rect);

    game.open = false;
    try page.wait(31);
    try std.testing.expectError(error.NoSuchNode, silently(&page, "Second"));
}

/// `Page.node` that says nothing when there is none.
fn silently(page: *Page, name: []const u8) !layout.Node {
    for (page.nodes) |found| if (std.mem.eql(u8, found.name, name)) return found;
    return error.NoSuchNode;
}

test "ui.motion_layout: a row that is new in its table comes, and one that is scrolled into sight is there" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const set = try page.fill("sale", 100);
    const list = try page.list("Sale", "sale", 600, 400);
    const line = try page.line("Name", list, "{item.name}", 40);
    try moving(&page, line, &.{.{ .seconds = 0.5 }});
    page.instance.world.getComponentMut(list, components.List).?.row_height = 40;
    _ = try page.frame(.{});
    // The list comes into sight, and its rows with it.
    try expectEqual(@as(f32, 0), (try page.drawn("Name")).drawn.seen);
    try page.wait(31);
    try expect((try page.drawn("Name")).drawn.isRest());

    const view = page.instance.view.lists.get(list).?;
    view.scroll.jump(400);
    page.instance.view.touch();
    try page.wait(1);
    try expectEqual(@as(u32, 9), (try page.node("Name")).row_index);
    try expect((try page.drawn("Name")).drawn.isRest());

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try set.insert(0, try Page.thing(arena.allocator(), 500));
    view.scroll.jump(0);
    page.instance.view.touch();
    try page.wait(1);
    var out: std.ArrayList(layout.Node) = .empty;
    defer out.deinit(allocator);
    try page.paint(&out);
    var seen: [2]f32 = undefined;
    var count: usize = 0;
    for (out.items) |node| if (std.mem.eql(u8, node.name, "Name") and count < 2) {
        seen[count] = node.drawn.seen;
        count += 1;
    };
    try expect(seen[0] < 0.2);
    try expectEqual(@as(f32, 1), seen[1]);
}

test "ui.motion_layout: rows are kept while what is in them moves, and laid out only while a number runs" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const set = try page.fill("sale", 8);
    const list = try page.list("Sale", "sale", 600, 400);
    const line = try page.line("Price", list, "{item.price}", 40);
    page.instance.world.getComponentMut(list, components.List).?.row_height = 40;
    try moving(&page, line, &.{ .{ .seconds = 0.2 }, .{ .on = .change, .kind = .count, .seconds = 0.5, .ease = .linear } });
    try page.wait(2);
    var laid = page.instance.view.stats.rows_laid;
    page.instance.view.touch();
    try page.wait(1);
    try expectEqual(laid, page.instance.view.stats.rows_laid);
    try page.wait(20);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const second = set.rows.items[1].identity;
    const was = set.rows.items[1].get("price").asNumber().?;
    try set.update(1, &.{.{ .name = "price", .value = .{ .number = was - 900 } }});
    laid = page.instance.view.stats.rows_laid;
    try page.wait(11);
    // One row a frame, and that is the one whose number runs.
    try expectEqual(laid + 11, page.instance.view.stats.rows_laid);
    for (page.nodes) |node| if (std.mem.eql(u8, node.name, "Price") and node.row == second) {
        const shown = try std.fmt.parseFloat(f64, node.text);
        try expect(shown < was and shown > was - 900);
        try expectEqual(@round(shown), shown);
    };
    try page.wait(25);
    laid = page.instance.view.stats.rows_laid;
    try page.wait(3);
    try expectEqual(laid, page.instance.view.stats.rows_laid);
    for (page.nodes) |node| if (std.mem.eql(u8, node.name, "Price") and node.row == second) {
        try expectEqual(was - 900, try std.fmt.parseFloat(f64, node.text));
    };
}

test "ui.motion_layout: a number runs in words, on a button, in a rich text and in a bar" {
    var game = Game{};
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    page.outside = game.outside();
    const counts = [_]Move{.{ .on = .change, .kind = .count, .seconds = 0.5, .ease = .linear }};
    const line = try page.add("Line", page.root, text("{health:,} left"));
    const press = try page.add("Press", page.root, button("{health}"));
    var rich = text("[b]{health}[/b]");
    rich.rich = true;
    const richer = try page.add("Rich", page.root, rich);
    const plain = try page.add("Plain", page.root, text("{health}"));
    _ = plain;
    for ([_]u32{ line, press, richer }) |entity| try moving(&page, entity, &counts);
    try page.wait(1);
    try expectEqualStrings("100 left", (try page.node("Line")).text);
    game.health = 5100;
    try page.wait(16);
    const shown = try std.fmt.parseFloat(f64, (try page.node("Press")).text);
    try expect(shown > 1000 and shown < 4100);
    try expect(std.mem.indexOfScalar(u8, (try page.node("Line")).text, ',') != null);
    try expectEqualStrings("5100", (try page.node("Plain")).text);
    for (page.nodes) |node| if (std.mem.eql(u8, node.name, "Rich") and node.part == .words) {
        try expectEqual(shown, try std.fmt.parseFloat(f64, node.text));
    };
    try page.wait(20);
    try expectEqualStrings("5,100 left", (try page.node("Line")).text);
    try expectEqualStrings("5100", (try page.node("Press")).text);
}

test "ui.motion_layout: a bar runs to where it is, and begins empty when it says so" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const bar = try page.add("Health", page.root, components.Bar{ .max = 200, .value = 100, .resolved = true });
    try moving(&page, bar, &.{ .{ .kind = .count, .seconds = 0.5, .ease = .linear }, .{ .on = .change, .kind = .count, .seconds = 0.5, .ease = .linear } });
    _ = try page.layOut();
    try expectEqual(@as(f32, 0), (try page.node("Health")).fill);
    try page.wait(15);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), (try page.node("Health")).fill, 0.01);
    try page.wait(16);
    try expectEqual(@as(f32, 0.5), (try page.node("Health")).fill);
    page.instance.world.getComponentMut(bar, components.Bar).?.value = 200;
    try page.wait(16);
    const half_way = (try page.node("Health")).fill;
    try expect(half_way > 0.7 and half_way < 0.8);
}

test "ui.motion_layout: a widget shakes for what it shows, or for what it is told to watch" {
    var game = Game{};
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    page.outside = game.outside();
    const line = try page.add("Line", page.root, text("{health} left"));
    try moving(&page, line, &.{.{ .on = .fall, .kind = .shake, .seconds = 0.4 }});
    const heart = try page.add("Heart", page.root, components.Image{ .size = .{ 40, 40, 0, 0 } });
    var watching = Move{ .on = .fall, .kind = .pulse, .seconds = 0.4 };
    watching.setOf("{health}");
    watching.setWhen("{health} < 50");
    try moving(&page, heart, &.{watching});
    try page.wait(3);
    try expect((try page.drawn("Line")).drawn.isRest());
    game.health = 60;
    try page.wait(3);
    try expect((try page.drawn("Line")).drawn.by[0] != 0);
    try expect((try page.drawn("Heart")).drawn.isRest());
    game.health = 40;
    try page.wait(5);
    try expect((try page.drawn("Heart")).drawn.zoom > 1);
    // More is no fall.
    try page.wait(30);
    game.health = 90;
    try page.wait(3);
    try expect((try page.drawn("Line")).drawn.isRest() and (try page.drawn("Heart")).drawn.isRest());
}

test "ui.motion_layout: it answers the pointer on anything in it, the focus and a press" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const card = try page.add("Card", page.root, components.Panel{ .size = .{ 300, 200, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    try moving(&page, card, &.{.{ .on = .hover, .kind = .grow, .amount = 1.2, .seconds = 0.1 }});
    const inner = try page.add("Buy", card, button("Buy"));
    try moving(&page, inner, &.{ .{ .on = .press, .kind = .grow, .amount = 0.9, .seconds = 0.1 }, .{ .on = .focus, .kind = .slide, .by = .{ 10, 0, 0, 0 }, .seconds = 0.1 } });
    try page.wait(2);
    try expect((try page.drawn("Card")).drawn.isRest());
    const place = (try page.node("Buy")).rect;
    const on_it = [2]f32{ place.x + 10, place.y + 10 };
    for (0..8) |_| _ = try page.frame(.{ .pointer = on_it });
    try expectEqual(@as(f32, 1.2), (try page.drawn("Card")).drawn.zoom);
    for (0..8) |_| _ = try page.frame(.{ .pointer = .{ 5, 5 } });
    try expect((try page.drawn("Card")).drawn.isRest());

    page.instance.setFocus(inner);
    page.instance.focus_seeded = true;
    try page.wait(8);
    try expectEqual([2]f32{ 10, 0 }, (try page.drawn("Buy")).drawn.by);
}

test "ui.motion_layout: another picture of the screen says nothing and shows it at rest" {
    var game = Game{};
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    page.outside = game.outside();
    const line = try page.add("Line", page.root, text("{health}"));
    try showWhen(&page, line, "{open}");
    try moving(&page, line, &.{ .{ .on = .change, .kind = .count, .seconds = 1 }, .{ .on = .hide } });
    try page.wait(1);
    const Look = struct {
        fn small(of: *Page) ![]const layout.Node {
            return kept_mod.nodes(allocator, &of.instance.world, .{
                .width = 1280,
                .height = 720,
                .theme = &of.theme,
                .view = &of.instance.view,
                .data = &of.store,
                .outside = of.outside,
            }, false);
        }
    };
    _ = try Look.small(&page);
    game.health = 500;
    for (try Look.small(&page)) |node| if (std.mem.eql(u8, node.name, "Line")) try expectEqualStrings("500", node.text);
    try expect(!page.instance.view.motions.is_counting);
    try page.wait(3);
    try expect(page.instance.view.motions.is_counting);
    for (try Look.small(&page)) |node| if (std.mem.eql(u8, node.name, "Line")) try expectEqualStrings("500", node.text);
    game.open = false;
    try page.wait(1);
    try expect((try page.node("Line")).leaves);
    for (try Look.small(&page)) |node| try expect(!std.mem.eql(u8, node.name, "Line"));
}

test "ui.motion_layout: an edited screen does not come a second time" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const line = try page.add("Line", page.root, text("Hello"));
    try moving(&page, line, &.{.{ .seconds = 0.5 }});
    try page.wait(31);
    try expect((try page.drawn("Line")).drawn.isRest());

    var other = try Page.init(1920, 1080);
    defer other.instance.view.deinit();
    defer other.store.deinit();
    defer other.instance.bus.deinit();
    _ = try other.add("New", other.root, text("New"));
    const same = try other.add("Line", other.root, text("Hello"));
    try moving(&other, same, &.{.{ .seconds = 0.5 }});
    page.instance.replaceWorld(other.instance.world);
    try page.wait(1);
    try expect((try page.drawn("Line")).drawn.isRest());
}
