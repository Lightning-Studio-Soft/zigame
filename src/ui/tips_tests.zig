const std = @import("std");
const components = @import("../components/mod.zig");
const data = @import("data.zig");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const tips = @import("tips.zig");
const Page = @import("page_test_kit.zig").Page;

const testing = std.testing;
const Tooltip = components.Tooltip;

fn says(text: []const u8) Tooltip {
    var made = Tooltip{ .delay = 0 };
    made.setText(text);
    return made;
}

fn slot(x: f32, y: f32) components.Button {
    return .{ .anchor = .top_left, .pivot = .top_left, .offset = .{ x, y, 0, 0 }, .size = .{ 60, 60, 0, 0 } };
}

/// The pointer on the middle of the first widget called `name`, for one frame.
fn pointAt(page: *Page, name: []const u8) !void {
    _ = try page.layOut();
    const node = try page.node(name);
    _ = try page.frame(.{ .pointer = .{ node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2 }, .pointer_moved = true });
}

fn boxes(page: *const Page, out: *[4]layout.Node) []const layout.Node {
    var count: usize = 0;
    for (page.nodes) |node| if (node.part == .tip and count < out.len) {
        out[count] = node;
        count += 1;
    };
    return out[0..count];
}

fn countOf(page: *const Page, name: []const u8) usize {
    var many: usize = 0;
    for (page.nodes) |node| if (std.mem.eql(u8, node.name, name)) {
        many += 1;
    };
    return many;
}

fn put(page: *Page, name: []const u8, rows: []const []const data.Field) !void {
    const set = try page.store.open(name);
    try set.replace(rows);
}

test "ui.tips: it stands beside its widget, on the side that has room, and always in the window" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const near = try page.add("Near", page.root, slot(100, 100));
    try page.instance.world.setComponent(near, Tooltip, says("An iron sword"));
    const far = try page.add("Far", page.root, slot(1850, 1010));
    try page.instance.world.setComponent(far, Tooltip, says("A long sword that somebody left behind, and never came back for"));
    var above = says("Up here");
    above.side = .above;
    const high = try page.add("High", page.root, slot(900, 500));
    try page.instance.world.setComponent(high, Tooltip, above);

    var room: [4]layout.Node = undefined;
    try pointAt(&page, "Near");
    var shown = boxes(&page, &room);
    try testing.expectEqual(@as(usize, 1), shown.len);
    try testing.expectEqualStrings("An iron sword", shown[0].text);
    try testing.expectEqual(@as(f32, 170), shown[0].rect.x);
    try testing.expectEqual(@as(f32, 100), shown[0].rect.y);
    // It is over everything and nothing of it is pressed.
    for (page.nodes) |node| if (node.over) try testing.expect(node.is_ghost and !node.focusable);

    try pointAt(&page, "Far");
    shown = boxes(&page, &room);
    try testing.expectEqual(@as(usize, 1), shown.len);
    try testing.expectEqual(@as(f32, 1840), shown[0].rect.right());
    try testing.expect(shown[0].rect.bottom() <= 1080 - 8);
    // Its words are broken at its width.
    try testing.expect(shown[0].rect.w <= 420);

    try pointAt(&page, "High");
    shown = boxes(&page, &room);
    try testing.expectEqual(@as(f32, 490), shown[0].rect.bottom());
    try testing.expectEqual(@as(f32, 900), shown[0].rect.x);
}

test "ui.tips: a row of a list tells of itself, beside the one that is worn there" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    try put(&page, "bag", &.{
        &.{ .{ .name = "name", .value = .{ .text = "Long sword" } }, .{ .name = "slot", .value = .{ .text = "hand" } }, .{ .name = "damage", .value = .{ .number = 14 } } },
        &.{ .{ .name = "name", .value = .{ .text = "Old boots" } }, .{ .name = "slot", .value = .{ .text = "feet" } }, .{ .name = "damage", .value = .{ .number = 0 } } },
    });
    try put(&page, "worn", &.{
        &.{ .{ .name = "name", .value = .{ .text = "Iron helm" } }, .{ .name = "slot", .value = .{ .text = "head" } }, .{ .name = "damage", .value = .{ .number = 1 } } },
        &.{ .{ .name = "name", .value = .{ .text = "Dagger" } }, .{ .name = "slot", .value = .{ .text = "hand" } }, .{ .name = "damage", .value = .{ .number = 5 } } },
    });
    const list = try page.list("Bag", "bag", 300, 400);
    _ = try page.line("Name", list, "{item.name}", 40);
    var made = says("[b]{item.name}[/b] {item.damage} ({item.damage - other.damage:+})");
    @memcpy(made.compare[0..4], "worn");
    made.compare_len = 4;
    const where = "slot = {item.slot}";
    @memcpy(made.compare_where[0..where.len], where);
    made.compare_where_len = where.len;
    @memcpy(made.compare_title[0..4], "Worn");
    made.compare_title_len = 4;
    try page.instance.world.setComponent(list, Tooltip, made);

    try pointAt(&page, "Name");
    var room: [4]layout.Node = undefined;
    const shown = boxes(&page, &room);
    try testing.expectEqual(@as(usize, 2), shown.len);
    try testing.expectEqualStrings("Long sword 14 (+9)", shown[0].text);
    try testing.expectEqualStrings("Dagger 5 ()", shown[1].text);
    // The one it is about is next to it, and what is said over the other is over it.
    try testing.expectEqual(shown[0].rect.right() + 6, shown[1].rect.x);
    const title = for (page.nodes) |node| {
        if (node.over and node.part == .words and std.mem.eql(u8, node.text, "Worn")) break node;
    } else return error.NoTitle;
    try testing.expectEqual(shown[1].rect.x, title.rect.x);
    try testing.expectEqual(shown[1].rect.y, title.rect.bottom());
    // Its plate is no wider than the word, and what is behind does not show through.
    try testing.expect(title.rect.w < shown[1].rect.w);
    const plate = for (page.nodes) |node| {
        if (node.over and node.part == .box) break node;
    } else return error.NoPlate;
    try testing.expectEqual(title.rect, plate.rect);
    try testing.expectEqual(shown[1].color, plate.color);

    // Nothing is worn on the feet: one box, and nothing to add to or take from.
    const boots = page.row(1).?;
    _ = try page.frame(.{ .pointer = .{ boots.rect.x + 20, boots.rect.y + 20 }, .pointer_moved = true });
    const alone = boxes(&page, &room);
    try testing.expectEqual(@as(usize, 1), alone.len);
    try testing.expectEqualStrings("Old boots 0 ()", alone[0].text);

    // What is worn says the same of itself, and is not held against itself.
    page.instance.world.getComponentMut(list, components.List).?.setItems("worn");
    _ = try page.layOut();
    const dagger = page.row(1).?;
    _ = try page.frame(.{ .pointer = .{ dagger.rect.x + 40, dagger.rect.y + 20 }, .pointer_moved = true });
    const itself = boxes(&page, &room);
    try testing.expectEqual(@as(usize, 1), itself.len);
    try testing.expectEqualStrings("Dagger 5 ()", itself[0].text);
}

test "ui.tips: a panel of the screen is laid out for the row, and shows what only a comparison has" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    try put(&page, "bag", &.{
        &.{ .{ .name = "name", .value = .{ .text = "Long sword" } }, .{ .name = "about", .value = .{ .text = "Long and sharp, and a little too heavy for most people who ever tried to lift it." } } },
        &.{ .{ .name = "name", .value = .{ .text = "Dagger" } }, .{ .name = "about", .value = .{ .text = "Short." } } },
    });
    const list = try page.list("Bag", "bag", 300, 400);
    _ = try page.line("Name", list, "{item.name}", 40);
    var made = Tooltip{ .delay = 0 };
    made.setTemplate("ItemTip");
    try page.instance.world.setComponent(list, Tooltip, made);
    const card = try page.add("ItemTip", page.root, components.Panel{ .visible = false, .layout = .column, .width_mode = .pixels, .size = .{ 300, 0, 0, 0 }, .height_mode = .fit, .padding = 10 });
    var about = components.Text{ .width_mode = .fill, .height_mode = .fit, .text_align = .left };
    about.setText("{item.about}");
    _ = try page.add("About", card, about);
    var gain = components.Text{ .width_mode = .fill, .height_mode = .pixels, .size = .{ 0, 30, 0, 0 } };
    gain.setText("more than {other.name}");
    const more = try page.add("More", card, gain);
    var when = components.ShowWhen{};
    @memcpy(when.when[0..12], "{other.name}");
    when.when_len = 12;
    try page.instance.world.setComponent(more, components.ShowWhen, when);

    // The panel is not on the screen by itself.
    _ = try page.layOut();
    try testing.expectError(error.NoSuchNode, page.node("ItemTip"));
    try pointAt(&page, "Name");
    const long = try page.node("ItemTip");
    try testing.expect(long.over and long.is_ghost);
    try testing.expectEqual(@as(f32, 300), long.rect.w);
    try testing.expectEqualStrings("Long and sharp, and a little too heavy for most people who ever tried to lift it.", (try page.node("About")).text);
    try testing.expectError(error.NoSuchNode, page.node("More"));
    // It is as high as its words are.
    const second = page.row(1).?;
    _ = try page.frame(.{ .pointer = .{ second.rect.x + 20, second.rect.y + 20 }, .pointer_moved = true });
    const short = try page.node("ItemTip");
    try testing.expectEqualStrings("Short.", (try page.node("About")).text);
    try testing.expect(short.rect.h < long.rect.h);
}

test "ui.tips: a list in the panel shows what is about the row, and each of two cards has its own" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    try put(&page, "bag", &.{
        &.{ .{ .name = "id", .value = .{ .text = "sword" } }, .{ .name = "name", .value = .{ .text = "Long sword" } } },
    });
    try put(&page, "worn", &.{
        &.{ .{ .name = "id", .value = .{ .text = "dagger" } }, .{ .name = "name", .value = .{ .text = "Dagger" } } },
    });
    try put(&page, "bonuses", &.{
        &.{ .{ .name = "of", .value = .{ .text = "dagger" } }, .{ .name = "says", .value = .{ .text = "+3 speed" } } },
        &.{ .{ .name = "of", .value = .{ .text = "sword" } }, .{ .name = "says", .value = .{ .text = "+9 damage" } } },
        &.{ .{ .name = "of", .value = .{ .text = "sword" } }, .{ .name = "says", .value = .{ .text = "+2 reach" } } },
    });
    const list = try page.list("Bag", "bag", 300, 400);
    _ = try page.line("Name", list, "{item.name}", 40);
    var made = Tooltip{ .delay = 0 };
    made.setTemplate("ItemTip");
    @memcpy(made.compare[0..4], "worn");
    made.compare_len = 4;
    try page.instance.world.setComponent(list, Tooltip, made);
    const card = try page.add("ItemTip", page.root, components.Panel{ .visible = false, .layout = .column, .width_mode = .pixels, .size = .{ 300, 0, 0, 0 }, .height_mode = .fit, .padding = 10 });
    var bonuses = components.List{ .size = .{ 100, 0, 0, 0 }, .width_mode = .percent, .height_mode = .fit, .gap = 0, .padding = 0 };
    bonuses.setItems("bonuses");
    bonuses.setFilter("of = {item.id}");
    const inner = try page.add("Bonuses", card, bonuses);
    _ = try page.line("Bonus", inner, "{item.says}", 20);

    try pointAt(&page, "Name");
    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings("+9 damage | +2 reach | +3 speed", page.said("Bonus", &buffer));
    var tall: [2]f32 = undefined;
    var count: usize = 0;
    for (page.nodes) |node| if (std.mem.eql(u8, node.name, "ItemTip") and node.kind == .panel) {
        tall[count] = node.rect.h;
        count += 1;
    };
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expectEqual([2]f32{ 60, 40 }, tall);
}

test "ui.tips: what stands in a list in a list's row tells of itself to a pointer, and no pad stops there" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    try put(&page, "party", &.{
        &.{.{ .name = "id", .value = .{ .text = "ann" } }},
        &.{.{ .name = "id", .value = .{ .text = "ben" } }},
    });
    try put(&page, "buffs", &.{
        &.{ .{ .name = "who", .value = .{ .text = "ben" } }, .{ .name = "name", .value = .{ .text = "Haste" } }, .{ .name = "left", .value = .{ .number = 12 } } },
    });
    const list = try page.list("Party", "party", 300, 400);
    const member = try page.add("Member", list, components.Panel{ .size = .{ 100, 60, 0, 0 }, .height_mode = .pixels, .padding = 0 });
    var buffs = components.List{ .size = .{ 200, 40, 0, 0 }, .gap = 0, .padding = 0 };
    buffs.setItems("buffs");
    buffs.setFilter("who = {item.id}");
    const inner = try page.add("Buffs", member, buffs);
    const icon = try page.line("Icon", inner, "{item.name}", 40);
    try page.instance.world.setComponent(icon, Tooltip, says("{item.name}, {item.left} s"));

    try pointAt(&page, "Icon");
    var room: [4]layout.Node = undefined;
    const shown = boxes(&page, &room);
    try testing.expectEqual(@as(usize, 1), shown.len);
    try testing.expectEqualStrings("Haste, 12 s", shown[0].text);
    try testing.expect(!(try page.node("Icon")).focusable);
}

test "ui.tips: an empty slot has no card, and a ShowWhen on the card has the last word" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    try put(&page, "bag", &.{
        &.{.{ .name = "name", .value = .{ .text = "Rope" } }},
        &.{.{ .name = "count", .value = .{ .number = 0 } }},
        &.{},
    });
    const list = try page.list("Bag", "bag", 300, 400);
    _ = try page.line("Name", list, "{item.name}", 40);
    var made = Tooltip{ .delay = 0 };
    made.setTemplate("ItemTip");
    try page.instance.world.setComponent(list, Tooltip, made);
    const card = try page.add("ItemTip", page.root, components.Panel{ .visible = false, .layout = .column, .width_mode = .pixels, .size = .{ 300, 0, 0, 0 }, .height_mode = .fit });
    _ = try page.line("What", card, "It is {item.name}", 30);

    const expected = [_]usize{ 1, 0, 0 };
    for (expected, 0..) |many, position| {
        _ = try page.layOut();
        const row = page.row(position).?;
        _ = try page.frame(.{ .pointer = .{ row.rect.x + 20, row.rect.y + 20 }, .pointer_moved = true });
        try testing.expectEqual(many, countOf(&page, "What"));
    }
    // One that waits for something else says so itself.
    var when = components.ShowWhen{};
    when.setWhen("{item.count} = 0");
    try page.instance.world.setComponent(card, components.ShowWhen, when);
    for ([_]usize{ 0, 1, 0 }, 0..) |many, position| {
        _ = try page.layOut();
        const row = page.row(position).?;
        _ = try page.frame(.{ .pointer = .{ row.rect.x + 20, row.rect.y + 20 }, .pointer_moved = true });
        try testing.expectEqual(many, countOf(&page, "What"));
    }
}

test "ui.tips: one that is kept is told by its edge or by the theme, and a row picks the style" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    page.theme = try theme_mod.fromJson(
        \\{"accent":"#ff0000ff","styles":{"tip_epic":{"fill":"#200040ff","border":3,"border_color":"#8040ffff"},
        \\"card":{"fill":"#101010ff","border":1,"border_color":"#808080ff","selected":{"border_color":"#ffff00ff"}}}}
    );
    try put(&page, "bag", &.{&.{ .{ .name = "name", .value = .{ .text = "Crown" } }, .{ .name = "rarity", .value = .{ .text = "epic" } } }});
    const list = try page.list("Bag", "bag", 300, 400);
    _ = try page.line("Name", list, "{item.name}", 40);
    var made = says("{item.name}");
    const style = "tip_{item.rarity}";
    @memcpy(made.style[0..style.len], style);
    made.style_len = style.len;
    try page.instance.world.setComponent(list, Tooltip, made);
    try pointAt(&page, "Name");
    var room: [4]layout.Node = undefined;
    const looked_at = boxes(&page, &room)[0];
    try testing.expectEqual(@as(f32, 3), looked_at.border);
    try testing.expectEqual(theme_mod.parseHex("#8040ffff").?, looked_at.border_color);
    _ = try page.frame(.{ .pin = true });
    const kept = boxes(&page, &room)[0];
    try testing.expectEqual(@as(f32, 2), kept.border);
    try testing.expectEqual(page.theme.accent, kept.border_color);
    _ = try page.frame(.{ .pin = true });

    // A card says it with its panel, and nothing in it looks chosen.
    const card = try page.add("Card", page.root, styled("card"));
    _ = try page.add("Take", card, components.Button{});
    made = .{ .delay = 0 };
    made.setTemplate("Card");
    try page.instance.world.setComponent(list, Tooltip, made);
    try page.wait(1);
    try pointAt(&page, "Name");
    try testing.expectEqual(theme_mod.parseHex("#808080ff").?, (try page.node("Card")).border_color);
    _ = try page.frame(.{ .pin = true });
    try testing.expectEqual(theme_mod.parseHex("#ffff00ff").?, (try page.node("Card")).border_color);
    try testing.expect(!(try page.node("Take")).selected);
}

fn styled(style: []const u8) components.Panel {
    var made = components.Panel{ .visible = false, .layout = .column, .width_mode = .pixels, .size = .{ 300, 0, 0, 0 }, .height_mode = .fit };
    @memcpy(made.style[0..style.len], style);
    made.style_len = @intCast(style.len);
    return made;
}

test "ui.tips: with nothing to say there is none, and one that asks for a row that is not there has nothing" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const button = try page.add("Slot", page.root, slot(100, 100));
    var made = says("{item.name}");
    @memcpy(made.items[0..3], "bag");
    made.items_len = 3;
    @memcpy(made.where[0..6], "id = 7");
    made.where_len = 6;
    try page.instance.world.setComponent(button, Tooltip, made);
    try put(&page, "bag", &.{&.{ .{ .name = "id", .value = .{ .number = 1 } }, .{ .name = "name", .value = .{ .text = "Rope" } } }});
    try pointAt(&page, "Slot");
    try testing.expectEqual(@as(usize, 0), page.pieces(.tip));
    // The row comes, and so does the tooltip, with nobody moving.
    try put(&page, "bag", &.{&.{ .{ .name = "id", .value = .{ .number = 7 } }, .{ .name = "name", .value = .{ .text = "Rope" } } }});
    _ = try page.layOut();
    try testing.expectEqual(@as(usize, 1), page.pieces(.tip));
}

test "ui.tips: two that do not fit side by side stand one under the other" {
    var page = try Page.init(500, 1080);
    defer page.deinit();
    try put(&page, "worn", &.{&.{.{ .name = "name", .value = .{ .text = "A dagger with a name nobody can read any more" } }}});
    const button = try page.add("Slot", page.root, slot(20, 20));
    var made = says("Something long enough to be as wide as it may be, {other.name}");
    @memcpy(made.compare[0..4], "worn");
    made.compare_len = 4;
    try page.instance.world.setComponent(button, Tooltip, made);
    try pointAt(&page, "Slot");
    var room: [4]layout.Node = undefined;
    const shown = boxes(&page, &room);
    try testing.expectEqual(@as(usize, 1), shown.len);
    made.setText("Something long enough to be as wide as it may be");
    try page.instance.world.setComponent(button, Tooltip, made);
    try page.wait(1);
    try pointAt(&page, "Slot");
    const both = boxes(&page, &room);
    try testing.expectEqual(@as(usize, 2), both.len);
    try testing.expectEqual(both[0].rect.x, both[1].rect.x);
    try testing.expectEqual(both[0].rect.bottom() + 6, both[1].rect.y);
}

test "ui.tips: a screen with no tooltip on it is laid out as it was" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Slot", page.root, slot(100, 100));
    _ = try page.add("Picture", page.root, components.Image{ .anchor = .top_left, .pivot = .top_left, .size = .{ 60, 60, 0, 0 } });
    try pointAt(&page, "Slot");
    try page.wait(60);
    for (page.nodes) |node| try testing.expect(!node.tells and !node.over and !node.is_ghost);
    try testing.expect(!(try page.node("Picture")).focusable);
}

test "ui.tips: only so many stay, and each is told from the others" {
    var held = tips.Tips{};
    defer held.deinit(testing.allocator);
    for (0..tips.max_pinned + 2) |index| {
        try held.show(testing.allocator, .{ .spot = .{ .entity = @intCast(index + 1) } }, null);
        try testing.expect(try held.pin(testing.allocator));
    }
    try testing.expectEqual(tips.max_pinned, held.pinned.items.len);
    try testing.expectEqual(@as(u32, 3), held.pinned.items[0].spot.entity);
    for (held.pinned.items, 0..) |*tip, index| {
        try testing.expectEqual(index, held.pinnedWith(tips.first_row + tip.number * 2 + 1).?);
    }
    try testing.expectEqual(@as(?usize, null), held.pinnedWith(3));
}
