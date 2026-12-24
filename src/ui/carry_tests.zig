//! What may go where, what a drop does to the two tables, and how all of it looks
//! (docs/UI.md -> "Drag and drop").
const std = @import("std");
const carry = @import("carry.zig");
const components = @import("../components/mod.zig");
const data = @import("data.zig");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const view_mod = @import("view.zig");
const Page = @import("page_test_kit.zig").Page;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Field = data.Field;
const Slot = components.DropSlot;

fn text(name: []const u8, value: []const u8) Field {
    return .{ .name = name, .value = .{ .text = value } };
}

fn number(name: []const u8, value: f64) Field {
    return .{ .name = name, .value = .{ .number = value } };
}

/// A bag and what is worn, side by side: two lists of 60 px rows, each of them a slot.
const Shelves = struct {
    page: Page,
    bag: u32,
    worn: u32,
    held: ?carry.Carried = null,

    fn init(bag_slot: ?Slot, worn_slot: ?Slot) !Shelves {
        var out = Shelves{ .page = try .init(1920, 1080), .bag = 0, .worn = 0 };
        errdefer out.page.deinit();
        out.bag = try out.shelf("Bag", "bag", 0, bag_slot);
        out.worn = try out.shelf("Worn", "worn", 600, worn_slot);
        return out;
    }

    fn deinit(self: *Shelves) void {
        if (self.held) |*held| held.deinit();
        self.page.deinit();
    }

    fn shelf(self: *Shelves, name: []const u8, items: []const u8, left: f32, slot: ?Slot) !u32 {
        const world = &self.page.instance.world;
        const list = try self.page.list(name, items, 500, 600);
        const shown = world.getComponentMut(list, components.List).?;
        shown.offset = .{ left, 0, 0, 0 };
        shown.row_height = 60;
        try world.setComponent(list, components.Draggable, .{});
        if (slot) |own| try world.setComponent(list, Slot, own);
        _ = try self.page.line("Words", list, "{item.name}", 40);
        return list;
    }

    fn give(self: *Shelves, name: []const u8, rows: []const []const Field) !*data.Set {
        const set = try self.page.store.open(name);
        try set.replace(rows);
        return set;
    }

    fn placeOf(self: *Shelves, list: u32, items: []const u8, index: ?usize) carry.Place {
        var out = carry.Place{ .world = &self.page.instance.world, .spot = .{ .entity = list } };
        const at = index orelse return out;
        const set = self.page.store.find(items).?;
        out.row = &set.rows.items[at];
        out.index = at;
        out.spot.row = set.rows.items[at].identity;
        return out;
    }

    /// Take the row at `index` of a list into the hand.
    fn take(self: *Shelves, list: u32, items: []const u8, index: usize) !*carry.Carried {
        if (self.held) |*held| held.deinit();
        self.held = null;
        const place = self.placeOf(list, items, index);
        self.held = try .of(allocator, &place, items, "it");
        return &self.held.?;
    }

    /// What the rows of a table say of `name`, one after the other.
    fn said(self: *Shelves, items: []const u8, name: []const u8, buffer: []u8) []const u8 {
        var writer: std.Io.Writer = .fixed(buffer);
        for (self.page.store.find(items).?.rows.items, 0..) |*row, index| {
            if (index != 0) writer.writeAll(" ") catch {};
            if (row.get(name) == .none) writer.writeAll("-") catch {} else row.get(name).write(&writer) catch {};
        }
        return writer.buffered();
    }

    fn expectRows(self: *Shelves, items: []const u8, name: []const u8, wanted: []const u8) !void {
        var buffer: [256]u8 = undefined;
        try expectEqualStrings(wanted, self.said(items, name, &buffer));
    }
};

fn slotOf(accepts: []const u8, does: components.drop_slot_mod.Does) Slot {
    var slot = Slot{ .does = does };
    slot.setAccepts(accepts);
    return slot;
}

const helmet = [_]Field{ text("name", "Helmet"), text("slot", "head"), number("level", 5) };
const boots = [_]Field{ text("name", "Boots"), text("slot", "feet"), number("level", 1) };
const crown = [_]Field{ text("name", "Crown"), text("slot", "head"), number("level", 60) };

test "ui.carry: a slot takes what its rule lets in, and what is there must fit where the other was" {
    var worn = slotOf("{drag.slot} = {item.place}; {drag.level} <= 10", .swap);
    worn.setKeeps("place");
    var shelves = try Shelves.init(.{}, worn);
    defer shelves.deinit();
    _ = try shelves.give("bag", &.{ &helmet, &boots, &crown, &.{} });
    _ = try shelves.give("worn", &.{ &.{text("place", "head")}, &.{text("place", "feet")} });
    var held = try shelves.take(shelves.bag, "bag", 0);
    try expectEqual(carry.Answer.takes, held.answer(&shelves.placeOf(shelves.worn, "worn", 0)));
    try expectEqual(carry.Answer.refuses, held.answer(&shelves.placeOf(shelves.worn, "worn", 1)));
    try expectEqual(carry.Answer.home, held.answer(&shelves.placeOf(shelves.bag, "bag", 0)));
    try expectEqual(carry.Answer.takes, held.answer(&shelves.placeOf(shelves.bag, "bag", 3)));
    // The room under rows that are the slots is none.
    try expectEqual(carry.Answer.none, held.answer(&shelves.placeOf(shelves.worn, "worn", null)));
    // The crown is for the head as well, and for somebody of a higher level.
    held = try shelves.take(shelves.bag, "bag", 2);
    try expectEqual(carry.Answer.refuses, held.answer(&shelves.placeOf(shelves.worn, "worn", 0)));

    // The helmet is worn now. Boots are no trade for it: they do not fit on the head.
    held = try shelves.take(shelves.bag, "bag", 0);
    _ = try held.put(&shelves.page.store, &shelves.placeOf(shelves.worn, "worn", 0));
    held = try shelves.take(shelves.worn, "worn", 0);
    try expectEqual(carry.Answer.refuses, held.answer(&shelves.placeOf(shelves.bag, "bag", 1)));
    try expectEqual(carry.Answer.takes, held.answer(&shelves.placeOf(shelves.bag, "bag", 0)));
}

test "ui.carry: what changes places is the thing, and what belongs to the place stays there" {
    var worn = slotOf("{drag.slot} = {item.place}", .swap);
    worn.setKeeps("place");
    var shelves = try Shelves.init(.{}, worn);
    defer shelves.deinit();
    const other = [_]Field{ text("name", "Hood"), text("slot", "head") };
    _ = try shelves.give("bag", &.{ &helmet, &other });
    _ = try shelves.give("worn", &.{&.{text("place", "head")}});
    var held = try shelves.take(shelves.bag, "bag", 0);
    const landed = try held.put(&shelves.page.store, &shelves.placeOf(shelves.worn, "worn", 0));
    try expectEqual(shelves.page.store.find("worn").?.rows.items[0].identity, landed);
    try shelves.expectRows("worn", "name", "Helmet");
    try shelves.expectRows("worn", "place", "head");
    // Its row in the bag is an empty slot, not gone.
    try shelves.expectRows("bag", "name", "- Hood");
    // The hood for the helmet: the two change places, and neither takes the place along.
    held = try shelves.take(shelves.bag, "bag", 1);
    _ = try held.put(&shelves.page.store, &shelves.placeOf(shelves.worn, "worn", 0));
    try shelves.expectRows("worn", "name", "Hood");
    try shelves.expectRows("worn", "place", "head");
    try shelves.expectRows("bag", "name", "- Helmet");
    try shelves.expectRows("bag", "place", "- -");
}

test "ui.carry: equal things become one row up to the limit, and what is left stays where it was" {
    var stacks = Slot{};
    stacks.setAdds("count");
    stacks.setMost("{drag.stack}");
    var shelves = try Shelves.init(stacks, stacks);
    defer shelves.deinit();
    const arrows = [_]Field{ text("name", "Arrow"), number("count", 15), number("stack", 20) };
    const more = [_]Field{ text("name", "Arrow"), number("count", 8), number("stack", 20) };
    const bolts = [_]Field{ text("name", "Bolt"), number("count", 8), number("stack", 20) };
    _ = try shelves.give("bag", &.{ &arrows, &more, &bolts, &.{} });
    _ = try shelves.give("worn", &.{});
    var held = try shelves.take(shelves.bag, "bag", 1);
    try expectEqual(carry.Answer.takes, held.answer(&shelves.placeOf(shelves.bag, "bag", 0)));
    _ = try held.put(&shelves.page.store, &shelves.placeOf(shelves.bag, "bag", 0));
    try shelves.expectRows("bag", "count", "20 3 8 -");
    // It is full now, and says so.
    held = try shelves.take(shelves.bag, "bag", 1);
    try expectEqual(carry.Answer.refuses, held.answer(&shelves.placeOf(shelves.bag, "bag", 0)));
    // Bolts are no arrows: the two change places.
    _ = try held.put(&shelves.page.store, &shelves.placeOf(shelves.bag, "bag", 2));
    try shelves.expectRows("bag", "name", "Arrow Bolt Arrow -");
}

test "ui.carry: half of what is counted is taken, and the other half stays" {
    var stacks = Slot{};
    stacks.setAdds("count");
    var shelves = try Shelves.init(stacks, .{});
    defer shelves.deinit();
    _ = try shelves.give("bag", &.{ &.{ text("name", "Arrow"), number("count", 15) }, &.{}, &.{ text("name", "Bolt"), number("count", 4) }, &.{ text("name", "Key"), number("count", 1) } });
    var held = try shelves.take(shelves.bag, "bag", 0);
    try held.halve();
    try expectEqual(@as(f64, 8), held.named().get("count").number);
    // Half of a stack is no trade for something else.
    try expectEqual(carry.Answer.refuses, held.answer(&shelves.placeOf(shelves.bag, "bag", 2)));
    _ = try held.put(&shelves.page.store, &shelves.placeOf(shelves.bag, "bag", 1));
    try shelves.expectRows("bag", "count", "7 8 4 1");
    try shelves.expectRows("bag", "name", "Arrow Arrow Bolt Key");
    // One of a kind stays one.
    held = try shelves.take(shelves.bag, "bag", 3);
    try held.halve();
    try expectEqual(@as(f64, 1), held.named().get("count").number);
    _ = try held.put(&shelves.page.store, &shelves.placeOf(shelves.bag, "bag", 2));
    try shelves.expectRows("bag", "name", "Arrow Arrow Key Bolt");
}

test "ui.carry: an order is changed by moving, from one list to another and to its end" {
    var shelves = try Shelves.init(slotOf("", .move), slotOf("", .move));
    defer shelves.deinit();
    _ = try shelves.give("bag", &.{ &.{text("name", "a")}, &.{text("name", "b")}, &.{text("name", "c")}, &.{text("name", "d")} });
    _ = try shelves.give("worn", &.{ &.{text("name", "x")}, &.{text("name", "y")} });
    var held = try shelves.take(shelves.bag, "bag", 0);
    _ = try held.put(&shelves.page.store, &shelves.placeOf(shelves.bag, "bag", 2));
    try shelves.expectRows("bag", "name", "b c a d");
    held = try shelves.take(shelves.bag, "bag", 3);
    _ = try held.put(&shelves.page.store, &shelves.placeOf(shelves.bag, "bag", 0));
    try shelves.expectRows("bag", "name", "d b c a");
    // Into the other list, before the one it is put on, or on its room at the end.
    held = try shelves.take(shelves.bag, "bag", 1);
    _ = try held.put(&shelves.page.store, &shelves.placeOf(shelves.worn, "worn", 1));
    try shelves.expectRows("worn", "name", "x b y");
    try shelves.expectRows("bag", "name", "d c a");
    held = try shelves.take(shelves.bag, "bag", 0);
    try expectEqual(carry.Answer.takes, held.answer(&shelves.placeOf(shelves.worn, "worn", null)));
    const landed = try held.put(&shelves.page.store, &shelves.placeOf(shelves.worn, "worn", null));
    try shelves.expectRows("worn", "name", "x b y d");
    try expectEqual(shelves.page.store.find("worn").?.rows.items[3].identity, landed);
    try shelves.expectRows("bag", "name", "c a");
}

test "ui.carry: an action bar takes a copy with its own key, and what is thrown away leaves the slot empty" {
    var bar = slotOf("{drag.kind} = spell", .copy);
    bar.setKeeps("key");
    var shelves = try Shelves.init(null, bar);
    defer shelves.deinit();
    const spark = [_]Field{ text("name", "Spark"), text("kind", "spell") };
    const frost = [_]Field{ text("name", "Frost"), text("kind", "spell") };
    _ = try shelves.give("bag", &.{ &spark, &frost, &.{ text("name", "Rope"), text("kind", "thing") } });
    _ = try shelves.give("worn", &.{ &.{text("key", "1")}, &.{text("key", "2")} });
    var held = try shelves.take(shelves.bag, "bag", 2);
    try expectEqual(carry.Answer.refuses, held.answer(&shelves.placeOf(shelves.worn, "worn", 0)));
    for (0..2) |index| {
        held = try shelves.take(shelves.bag, "bag", index);
        _ = try held.put(&shelves.page.store, &shelves.placeOf(shelves.worn, "worn", index));
    }
    try shelves.expectRows("worn", "name", "Spark Frost");
    try shelves.expectRows("bag", "name", "Spark Frost Rope");
    // Two of the bar's own change places, and the keys stay.
    held = try shelves.take(shelves.worn, "worn", 0);
    _ = try held.put(&shelves.page.store, &shelves.placeOf(shelves.worn, "worn", 1));
    try shelves.expectRows("worn", "name", "Frost Spark");
    try shelves.expectRows("worn", "key", "1 2");
    held = try shelves.take(shelves.worn, "worn", 1);
    try held.clear(&shelves.page.store);
    try shelves.expectRows("worn", "name", "Frost -");
    try shelves.expectRows("worn", "key", "1 2");
}

test "ui.carry: a row that went away while it was in the hand is put nowhere" {
    var shelves = try Shelves.init(.{}, .{});
    defer shelves.deinit();
    const bag = try shelves.give("bag", &.{ &helmet, &boots });
    _ = try shelves.give("worn", &.{&.{}});
    var held = try shelves.take(shelves.bag, "bag", 0);
    try bag.remove(0);
    try std.testing.expectError(error.NoSuchRow, held.put(&shelves.page.store, &shelves.placeOf(shelves.worn, "worn", 0)));
    try shelves.expectRows("bag", "name", "Boots");
    try shelves.expectRows("worn", "name", "-");
}

// ─── How it looks, and what takes it ─────────────────────────────────────────

/// The box of a row where it lies, and the words in it.
fn drawn(shelves: *Shelves, list: u32, items: []const u8, index: usize) ![2]layout.Node {
    const identity = shelves.page.store.find(items).?.rows.items[index].identity;
    const nodes = try shelves.page.layOut();
    for (nodes, 0..) |node, at| {
        if (node.part == .row and node.list == list and node.row == identity and !node.over) return .{ node, nodes[at + 1] };
    }
    return error.NoSuchRow;
}

fn worldOf(shelves: *Shelves) *@import("../ecs/world.zig").World {
    return &shelves.page.instance.world;
}

test "ui.carry: where it would go is marked, a slot that refuses is faint, and so is the place it was taken from" {
    var worn = slotOf("{drag.slot} = {item.place}", .swap);
    worn.setKeeps("place");
    var shelves = try Shelves.init(.{}, worn);
    defer shelves.deinit();
    const coat = [_]Field{ text("name", "Coat"), text("slot", "chest"), text("place", "chest") };
    _ = try shelves.give("bag", &.{ &helmet, &boots });
    _ = try shelves.give("worn", &.{ &.{text("place", "head")}, &coat });
    const theme = &shelves.page.theme;
    const plain = try drawn(&shelves, shelves.worn, "worn", 1);
    const held = try shelves.take(shelves.bag, "bag", 0);
    held.at = .{ 640, 20 };
    held.size = .{ 500, 60 };
    const head = shelves.placeOf(shelves.worn, "worn", 0).spot;
    shelves.page.instance.view.setCarried(held, head);

    const takes = try drawn(&shelves, shelves.worn, "worn", 0);
    try expectEqual(carry.Answer.takes, takes[0].offer);
    try expectEqual(theme.accent, takes[0].border_color);
    try expect(takes[0].border > 0 and takes[0].color[3] > 0);
    const refuses = try drawn(&shelves, shelves.worn, "worn", 1);
    try expectEqual(carry.Answer.refuses, refuses[0].offer);
    try expectEqual(@as(f32, 0), refuses[0].border);
    try expectEqual(plain[1].text_color, refuses[1].text_color);
    try expectEqual(@as(f32, 0.45), refuses[1].drawn.seen);
    const home = try drawn(&shelves, shelves.bag, "bag", 0);
    try expectEqual(@as(f32, 0.35), home[1].drawn.seen);
    // Another slot of the bag takes it as well, with an edge and no more.
    const other = try drawn(&shelves, shelves.bag, "bag", 1);
    try expectEqual(theme.accent, other[0].border_color);
    try expect(other[0].color[3] < takes[0].color[3]);

    // The thing itself is over everything, where the hand is, and in nobody's way.
    var said: usize = 0;
    for (shelves.page.nodes) |node| {
        if (node.part == .held) {
            try expectEqual(layout.Rect{ .x = 640, .y = 20, .w = 500, .h = 60 }, node.rect);
            try expect(node.over and node.is_ghost);
        }
        if (node.over and std.mem.eql(u8, node.text, "Helmet")) said += 1;
    }
    try expectEqual(@as(usize, 1), shelves.page.pieces(.held));
    try expectEqual(@as(usize, 1), said);

    // Over the slot that refuses it, that says so.
    shelves.page.instance.view.setCarried(held, shelves.placeOf(shelves.worn, "worn", 1).spot);
    const wrong = try drawn(&shelves, shelves.worn, "worn", 1);
    try expectEqual(theme.danger, wrong[0].border_color);
    try expect(wrong[1].drawn.isRest());

    // With nothing in the hand all of it is as it was.
    shelves.page.instance.view.setCarried(null, .{});
    const after = try drawn(&shelves, shelves.worn, "worn", 1);
    try expectEqual(plain[0].border_color, after[0].border_color);
    try expect(after[1].drawn.isRest());
    try expectEqual(@as(usize, 0), shelves.page.pieces(.held));
}

test "ui.carry: a theme says takes and refuses in its own way" {
    var shelves = try Shelves.init(.{}, slotOf("{drag.slot} = {item.place}", .swap));
    defer shelves.deinit();
    shelves.page.theme = try theme_mod.fromJson(
        \\{ "styles": { "slot": { "fill": "#101010ff", "takes": { "fill": "#00ff00ff" }, "refuses": { "fill": "#ff0000ff" } } } }
    );
    const list = worldOf(&shelves).getComponentMut(shelves.worn, components.List).?;
    components.ui_common.setString(&list.row_style, &list.row_style_len, "slot");
    _ = try shelves.give("bag", &.{&helmet});
    _ = try shelves.give("worn", &.{ &.{text("place", "head")}, &.{text("place", "feet")} });
    const held = try shelves.take(shelves.bag, "bag", 0);
    shelves.page.instance.view.setCarried(held, .{});
    const takes = try drawn(&shelves, shelves.worn, "worn", 0);
    try expectEqual(theme_mod.Color{ 0, 1, 0, 1 }, takes[0].color);
    try expectEqual(@as(f32, 0), takes[0].border);
    const refuses = try drawn(&shelves, shelves.worn, "worn", 1);
    try expectEqual(theme_mod.Color{ 1, 0, 0, 1 }, refuses[0].color);
    try expectEqual(@as(f32, 0.45), refuses[0].drawn.seen);
}

test "ui.carry: a press that moves takes the row where it was taken hold of, and one that stays chooses it" {
    var shelves = try Shelves.init(null, null);
    defer shelves.deinit();
    const list = worldOf(&shelves).getComponentMut(shelves.bag, components.List).?;
    list.select = .one;
    _ = try shelves.give("bag", &.{ &helmet, &boots, &.{} });
    const view = &shelves.page.instance.view;
    _ = try shelves.page.frame(.{});
    const boots_row = shelves.placeOf(shelves.bag, "bag", 1).spot;
    const at = [2]f32{ 100, 80 };
    _ = try shelves.page.frame(.{ .pointer = at, .pointer_moved = true, .click = true, .held = true });
    try expect(!(try view.listOf(shelves.bag)).isSelected(boots_row.row));
    // Not far enough to mean it.
    _ = try shelves.page.frame(.{ .pointer = .{ at[0] + 6, at[1] }, .pointer_moved = true, .held = true });
    try expectEqual(@as(?view_mod.Taken, null), view.taken);
    _ = try shelves.page.frame(.{ .pointer = .{ at[0] + 6, at[1] } });
    try expect((try view.listOf(shelves.bag)).isSelected(boots_row.row));

    _ = try shelves.page.frame(.{ .pointer = at, .click = true, .held = true });
    _ = try shelves.page.frame(.{ .pointer = .{ at[0] + 20, at[1] + 4 }, .pointer_moved = true, .held = true, .shift = true });
    const taken = view.taken.?;
    try expect(taken.spot.is(boots_row) and !taken.by_keys);
    try expectEqual([2]f32{ 500, 60 }, taken.size);
    // The second row begins at 64: 60 px of the first, and 4 between them.
    try expectEqual([2]f32{ 100, 16 }, taken.grip);
    // An empty slot has nothing to take.
    _ = try shelves.page.frame(.{});
    _ = try shelves.page.frame(.{ .pointer = .{ 100, 150 }, .pointer_moved = true, .click = true, .held = true });
    _ = try shelves.page.frame(.{ .pointer = .{ 160, 150 }, .pointer_moved = true, .held = true });
    try expectEqual(@as(?view_mod.Taken, null), view.taken);
}

test "ui.carry: a pad comes to a thing that can only be dragged, and accept takes it as west does" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const crate = try page.add("Crate", page.root, components.Panel{ .size = .{ 200, 100, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    try page.instance.world.setComponent(crate, components.Draggable, .{});
    _ = try page.frame(.{});
    _ = try page.frame(.{});
    try expectEqual(crate, page.instance.focus);
    _ = try page.frame(.{ .accept = true });
    try expect(page.instance.view.taken.?.by_keys and page.instance.view.taken.?.spot.entity == crate);
    _ = try page.frame(.{});
    try expectEqual(@as(?view_mod.Taken, null), page.instance.view.taken);
    _ = try page.frame(.{ .grab = true, .shift = true });
    try expect(page.instance.view.taken.?.by_keys and page.instance.view.taken.?.is_half);
    // Its line says when it can be: not now.
    var never = components.Draggable{};
    never.setWhen("1 = 2");
    try page.instance.world.setComponent(crate, components.Draggable, never);
    _ = try page.frame(.{});
    _ = try page.frame(.{ .grab = true });
    try expectEqual(@as(?view_mod.Taken, null), page.instance.view.taken);
}

test "ui.carry: a row of a table with columns goes along as its first value" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Things", "things", 600, 400);
    const shown = page.instance.world.getComponentMut(list, components.List).?;
    try expect(shown.addColumn("Name", "{item.name} x{item.level}", 200));
    try expect(shown.addColumn("Price", "price", 100));
    try page.instance.world.setComponent(list, components.Draggable, .{});
    const set = try page.fill("things", 3);
    const place = carry.Place{ .world = &page.instance.world, .spot = .{ .entity = list, .row = set.rows.items[1].identity }, .row = &set.rows.items[1], .index = 1 };
    var held = try carry.Carried.of(allocator, &place, "things", "2");
    defer held.deinit();
    held.at = .{ 700, 300 };
    held.size = .{ 600, 40 };
    page.instance.view.setCarried(&held, .{});
    const nodes = try page.layOut();
    const last = nodes[nodes.len - 1];
    try expectEqual(layout.Part.words, last.part);
    try expectEqualStrings("Thing 2 x1", last.text);
    try expect(last.over and last.is_ghost);
}
