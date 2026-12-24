//! A slider, a tick box, tabs and a closed drop-down as rectangles: `value_layout.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const dump = @import("dump.zig");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const value_layout = @import("value_layout.zig");
const words = @import("words.zig");
const Page = @import("page_test_kit.zig").Page;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const setString = components.ui_common.setString;

/// The first piece `part` of the widget called `name`.
fn piece(page: *Page, name: []const u8, part: layout.Part) !layout.Node {
    for (page.nodes) |node| if (node.part == part and std.mem.eql(u8, node.name, name)) return node;
    std.debug.print("no {s} of \"{s}\"\n", .{ @tagName(part), name });
    return error.NoSuchPiece;
}

/// The tab that says `label`.
fn tabSaying(page: *Page, label: []const u8) !layout.Node {
    for (page.nodes) |node| if (node.part == .tab and std.mem.eql(u8, node.text, label)) return node;
    return error.NoSuchTab;
}

fn middle(node: layout.Node) [2]f32 {
    return .{ node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2 };
}

fn slider(direction: components.ui_common.Direction, value: f32) components.Slider {
    const long = direction == .left_to_right or direction == .right_to_left;
    return .{ .direction = direction, .value = value, .size = if (long) .{ 230, 56, 0, 0 } else .{ 56, 230, 0, 0 } };
}

test "ui.value_layout: a slider's knob stands where its number is, on whichever way it goes" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Right", page.root, slider(.left_to_right, 0.25));
    _ = try page.add("Left", page.root, slider(.right_to_left, 0.25));
    _ = try page.add("Up", page.root, slider(.bottom_to_top, 0.25));
    _ = try page.add("Down", page.root, slider(.top_to_bottom, 0.25));
    _ = try page.layOut();
    // 230 long with a knob of 24 and a ring of 3 round it: its middle goes 200 px, from 15
    // to 215.
    const right = try page.node("Right");
    try expectEqual([2]f32{ right.rect.x + 15 + 50, right.rect.y + 28 }, middle(try piece(&page, "Right", .knob)));
    const left = try page.node("Left");
    try expectEqual([2]f32{ left.rect.x + 215 - 50, left.rect.y + 28 }, middle(try piece(&page, "Left", .knob)));
    const up = try page.node("Up");
    try expectEqual([2]f32{ up.rect.x + 28, up.rect.y + 215 - 50 }, middle(try piece(&page, "Up", .knob)));
    const down = try page.node("Down");
    try expectEqual([2]f32{ down.rect.x + 28, down.rect.y + 15 + 50 }, middle(try piece(&page, "Down", .knob)));
    // What is filled goes from where it begins to the knob.
    const filled = try piece(&page, "Left", .filled);
    try expectEqual(left.rect.right() - 3, filled.rect.right());
    try expectEqual(left.rect.x + 165, filled.rect.x);
    const risen = try piece(&page, "Up", .filled);
    try expectEqual(up.rect.bottom() - 3, risen.rect.bottom());
    // The pointer finds the same number where the knob stands.
    inline for (.{ .{ "Right", .left_to_right }, .{ "Left", .right_to_left }, .{ "Up", .bottom_to_top }, .{ "Down", .top_to_bottom } }) |case| {
        const node = try page.node(case[0]);
        try std.testing.expectApproxEqAbs(@as(f64, 0.25), value_layout.shareAt(case[1], node.fill_rect, middle(try piece(&page, case[0], .knob))), 1e-6);
        try expectEqual(@as(f64, 0.25), node.value);
    }
}

test "ui.value_layout: a slider's number past its ends keeps the knob on it, and the number is still said" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Over", page.root, slider(.left_to_right, 9));
    _ = try page.layOut();
    const node = try page.node("Over");
    const knob = try piece(&page, "Over", .knob);
    try expectEqual(node.rect.right() - 3, knob.rect.right());
    try expectEqual(@as(f64, 9), node.value);
}

test "ui.value_layout: a tick, a switch and a radio button each say what they are without a style" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    inline for (.{ .{ "Tick", .tick }, .{ "Switch", .@"switch" }, .{ "Radio", .radio } }) |case| {
        inline for (.{ false, true }) |on| {
            const panel = try page.add("Group", page.root, components.Panel{});
            var made = components.Toggle{ .kind = case[1], .on = on };
            setString(&made.label, &made.label_len, "Shadows");
            _ = try page.add(case[0] ++ if (on) " on" else " off", panel, made);
        }
    }
    _ = try page.layOut();
    // A tick is there when it is on, and nothing when it is off.
    try expectEqual(layout.Mark.tick, (try piece(&page, "Tick on", .box)).mark);
    try expectEqual(layout.Mark.none, (try piece(&page, "Tick off", .box)).mark);
    // A switch's knob goes from one side to the other.
    const off = try piece(&page, "Switch off", .knob);
    const on = try piece(&page, "Switch on", .knob);
    const box = try piece(&page, "Switch off", .box);
    try expect(on.rect.x > off.rect.x + box.rect.w / 3);
    try expect(!std.meta.eql((try piece(&page, "Switch on", .box)).color, box.color));
    // A radio button's dot is there or not.
    _ = try piece(&page, "Radio on", .knob);
    for (page.nodes) |node| try expect(!(node.part == .knob and std.mem.eql(u8, node.name, "Radio off")));
    // The words begin to the right of the box, and the widget says what it is.
    const node = try page.node("Tick on");
    try expect(node.rect.x + node.runs[0].x >= (try piece(&page, "Tick on", .box)).rect.right());
    try expect(node.selected and node.value == 1);
    try expect(!(try page.node("Tick off")).selected);
}

fn strip(way: components.tabs_mod.Way) components.Tabs {
    var made = components.Tabs{ .way = way, .width_mode = .pixels, .size = if (way == .row) .{ 900, 56, 0, 0 } else .{ 220, 400, 0, 0 } };
    setString(&made.value, &made.value_len, "map");
    _ = made.add(.of("Bag", "bag"));
    _ = made.add(.of("Map", "map"));
    _ = made.add(.of("A much longer name", "long"));
    return made;
}

test "ui.value_layout: tabs are as wide as their words, share a strip out, or are squeezed into it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const entity = try page.add("Pages", page.root, strip(.row));
    _ = try page.layOut();
    const bag = try tabSaying(&page, "Bag");
    const map = try tabSaying(&page, "Map");
    const long = try tabSaying(&page, "A much longer name");
    try expect(long.rect.w > bag.rect.w * 1.5);
    try expectEqual(bag.rect.right() + 4, map.rect.x);
    try expect(map.selected and !bag.selected);
    try expectEqual(@as(f64, 1), (try page.node("Pages")).value);

    page.instance.world.getComponentMut(entity, components.Tabs).?.fill = true;
    _ = try page.layOut();
    try std.testing.expectApproxEqAbs((try tabSaying(&page, "Bag")).rect.w, (try tabSaying(&page, "A much longer name")).rect.w, 1);
    try std.testing.expectApproxEqAbs((try page.node("Pages")).rect.right(), (try tabSaying(&page, "A much longer name")).rect.right(), 1);

    // Too many for the strip: every one is there, and none is outside it.
    const tabs = page.instance.world.getComponentMut(entity, components.Tabs).?;
    tabs.fill = false;
    tabs.size = .{ 240, 56, 0, 0 };
    _ = try page.layOut();
    const node = try page.node("Pages");
    try expectEqual(@as(usize, 3), page.pieces(.tab));
    for (page.nodes) |tab| if (tab.part == .tab) try expect(tab.rect.x >= node.rect.x and tab.rect.right() <= node.rect.right() + 1);
}

test "ui.value_layout: a tab whose condition fails is not there, and the next takes its place" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var made = strip(.column);
    setString(&made.tabs[0].when, &made.tabs[0].when_len, "{quests} > 0");
    _ = try page.add("Pages", page.root, made);
    var quests = Quests{ .number = 0 };
    page.outside = quests.outside();
    _ = try page.layOut();
    try expectEqual(@as(usize, 2), page.pieces(.tab));
    const node = try page.node("Pages");
    try expectEqual(node.rect.y, (try tabSaying(&page, "Map")).rect.y);
    // Its number is its place in the file, whoever is there.
    try expectEqual(@as(u8, 2), (try tabSaying(&page, "Map")).piece);

    quests.number = 2;
    page.environment += 1;
    _ = try page.layOut();
    try expectEqual(@as(usize, 3), page.pieces(.tab));
    try expectEqual(node.rect.y, (try tabSaying(&page, "Bag")).rect.y);
}

/// A game that knows how many quests there are.
const Quests = struct {
    number: f64,

    fn outside(self: *Quests) words.Outside {
        return .{ .ctx = self, .lookup = lookup };
    }

    fn lookup(ctx: *anyopaque, name: []const u8, buffer: []u8) ?@import("data.zig").Value {
        _ = buffer;
        const self: *Quests = @ptrCast(@alignCast(ctx));
        return if (std.mem.eql(u8, name, "quests")) .{ .number = self.number } else null;
    }
};

test "ui.value_layout: a closed drop-down says what is chosen, or what to do while nothing is" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var made = components.Dropdown{ .size = .{ 300, 56, 0, 0 } };
    setString(&made.placeholder, &made.placeholder_len, "Choose a class");
    _ = made.add(.of("Mage", "mage"));
    _ = made.add(.of("Archer", "archer"));
    const entity = try page.add("Class", page.root, made);
    _ = try page.layOut();
    try expectEqualStrings("Choose a class", (try page.node("Class")).text);
    try expectEqual(@as(f64, -1), (try page.node("Class")).value);
    try expectEqual(layout.Mark.down, (try page.node("Class")).mark);

    const dropdown = page.instance.world.getComponentMut(entity, components.Dropdown).?;
    setString(&dropdown.value, &dropdown.value_len, "archer");
    _ = try page.layOut();
    const node = try page.node("Class");
    try expectEqualStrings("Archer", node.text);
    try expectEqual(@as(f64, 1), node.value);
    // Its words stop before the mark.
    try expect(node.rect.x + node.runs[0].x + node.runs[0].w <= node.mark_rect.x);
}

test "ui.value_layout: a widget takes its pieces' styles by its own style's name, else by theirs" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    page.theme = try theme_mod.fromJson(
        \\{"styles":{
        \\"knob":{"fill":"#ff0000","size":30},
        \\"gold_knob":{"fill":"#ffcc00","size":40},
        \\"slider":{"fill":"#222222","size":10}}}
    );
    _ = try page.add("Plain", page.root, slider(.left_to_right, 0.5));
    var gold = slider(.left_to_right, 0.5);
    setString(&gold.style, &gold.style_len, "gold");
    _ = try page.add("Gold", page.root, gold);
    _ = try page.layOut();
    const plain = try piece(&page, "Plain", .knob);
    try expectEqual(@as(f32, 30), plain.rect.w);
    try expectEqual([4]f32{ 1, 0, 0, 1 }, plain.color);
    try expectEqual(@as(f32, 10), (try piece(&page, "Plain", .track)).rect.h);
    const golden = try piece(&page, "Gold", .knob);
    try expectEqual(@as(f32, 40), golden.rect.w);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), golden.color[1], 0.01);
}

test "ui.value_layout: one that is off is grey, takes no focus, and still says what it holds" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var off = slider(.left_to_right, 0.5);
    off.enabled = false;
    _ = try page.add("Off", page.root, off);
    _ = try page.add("On", page.root, slider(.left_to_right, 0.5));
    _ = try page.layOut();
    const node = try page.node("Off");
    try expect(!node.focusable and !node.enabled);
    try expectEqual(@as(f64, 0.5), node.value);
    try expectEqual(page.theme.muted, (try piece(&page, "Off", .knob)).color);
    try expect(!std.meta.eql(page.theme.muted, (try piece(&page, "On", .knob)).color));
}

test "ui.value_layout: with no height in the file one is as tall as a button, and in a column too" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const column = try page.add("Column", page.root, components.Panel{ .layout = .column, .size = .{ 400, 600, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .padding = 0 });
    _ = try page.add("Slider", column, components.Slider{});
    _ = try page.add("Toggle", column, components.Toggle{});
    _ = try page.add("Dropdown", column, components.Dropdown{});
    _ = try page.add("Tabs", column, components.Tabs{});
    _ = try page.add("Alone", page.root, components.Toggle{});
    _ = try page.layOut();
    for ([_][]const u8{ "Slider", "Toggle", "Dropdown", "Tabs", "Alone" }) |name| {
        std.testing.expectEqual(page.theme.button_height, (try page.node(name)).rect.h) catch |err| {
            std.debug.print("{s}\n", .{name});
            return err;
        };
    }
}

test "ui.value_layout: the lint finds nothing wrong with any of them, and says which words are cut" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const column = try page.add("Column", page.root, components.Panel{ .layout = .column, .gap = 10, .padding = 20, .size = .{ 500, 700, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    _ = try page.add("Volume", column, components.Slider{ .value = 0.5 });
    inline for (.{ .tick, .@"switch", .radio }) |kind| {
        var made = components.Toggle{ .kind = kind, .on = true };
        setString(&made.label, &made.label_len, "Shadows");
        _ = try page.add(@tagName(kind), column, made);
    }
    var pages = components.Tabs{};
    for ([_][]const u8{ "Bag", "Map", "Quests" }) |name| _ = pages.add(.of(name, ""));
    _ = try page.add("Pages", column, pages);
    var made = components.Dropdown{};
    for (0..12) |_| _ = made.add(.of("Mage", ""));
    const entity = try page.add("Class", column, made);
    page.instance.view.popup = .{ .owner = .{ .entity = entity }, .lit = 6 };
    _ = try page.layOut();
    _ = try page.layOut();
    var clean = try dump.lint(allocator, page.nodes, "ui/page.json");
    defer clean.deinit();
    for (clean.items) |finding| std.debug.print("{s} {s}: {s}\n", .{ @tagName(finding.rule), finding.widget, finding.message });
    try expectEqual(@as(usize, 0), clean.items.len);

    // A label with no room for it is one a person cannot read.
    const toggle = page.instance.world.getComponentMut(for (page.nodes) |node| {
        if (std.mem.eql(u8, node.name, "tick")) break node.entity;
    } else return error.NoSuchNode, components.Toggle).?;
    toggle.size = .{ 90, 0, 0, 0 };
    _ = try page.layOut();
    var cut = try dump.lint(allocator, page.nodes, "ui/page.json");
    defer cut.deinit();
    try expectEqual(@as(usize, 1), cut.items.len);
    try expectEqualStrings("tick", cut.items[0].widget);
    try std.testing.expectStringStartsWith(cut.items[0].message, "shows \"Shadows\", which needs ");
}
