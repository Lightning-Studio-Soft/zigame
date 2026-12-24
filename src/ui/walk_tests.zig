//! The walk that follows how a screen is built: `walk.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const Page = @import("page_test_kit.zig").Page;

const testing = std.testing;
const px = struct {
    fn button(wide: f32) components.Button {
        return .{ .size = .{ wide, 60, 0, 0 } };
    }

    fn row() components.Panel {
        return .{ .size = .{ 100, 84, 0, 0 }, .height_mode = .pixels, .layout = .row, .justify = .end, .gap = 20, .padding = 12 };
    }

    fn page(wide: f32, tall: f32) components.Panel {
        return .{ .size = .{ wide, tall, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .layout = .column, .justify = .start, .gap = 10, .padding = 20 };
    }
};

/// The name of what has the focus.
fn focused(page: *Page) []const u8 {
    return page.instance.world.getName(page.instance.focus) orelse "nothing";
}

fn go(page: *Page, way: enum { up, down, left, right }, wanted: []const u8) !void {
    _ = try page.frame(switch (way) {
        .up => .{ .up = true },
        .down => .{ .down = true },
        .left => .{ .left = true },
        .right => .{ .right = true },
    });
    try testing.expectEqualStrings(wanted, focused(page));
}

/// A page of settings: three choices far to the left of what is under them.
fn settings(page: *Page) !void {
    const box = try page.add("Page", page.root, px.page(1000, 600));
    const first = try page.add("Difficulty", box, px.row());
    for ([_][]const u8{ "Easy", "Normal", "Hard" }) |name| {
        var choice = components.Toggle{ .kind = .radio, .size = .{ 200, 60, 0, 0 } };
        choice.setValue(name);
        _ = try page.add(name, first, choice);
    }
    const second = try page.add("Class", box, px.row());
    _ = try page.add("Pick", second, px.button(300));
    const third = try page.add("Invert", box, px.row());
    _ = try page.add("Switch", third, components.Toggle{ .kind = .@"switch", .size = .{ 90, 60, 0, 0 } });
    const fourth = try page.add("Shown", box, px.row());
    for ([_][]const u8{ "Damage", "Names", "Health" }) |name| _ = try page.add(name, fourth, components.Toggle{ .size = .{ 220, 60, 0, 0 } });
    var last = px.row();
    last.justify = .start;
    const ends = try page.add("Ends", box, last);
    _ = try page.add("Done", ends, px.button(200));
}

test "ui.walk: down a page of settings skips no line of it, however far to the side what is in it stands" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    try settings(&page);
    _ = try page.frame(.{});
    try testing.expectEqualStrings("Easy", focused(&page));
    try go(&page, .down, "Pick");
    try go(&page, .down, "Switch");
    // Of several side by side, the one that is the least to the side.
    try go(&page, .down, "Health");
    try go(&page, .down, "Done");
    try go(&page, .down, "Done");
    try go(&page, .up, "Damage");
    try go(&page, .up, "Switch");
    try go(&page, .up, "Pick");
    try go(&page, .up, "Hard");
}

test "ui.walk: at the end of a line right goes nowhere, and not to the line under it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    try settings(&page);
    _ = try page.frame(.{});
    try go(&page, .right, "Normal");
    try go(&page, .right, "Hard");
    // The switch under it has its middle further right.
    try go(&page, .right, "Hard");
    try go(&page, .left, "Normal");
    try go(&page, .left, "Easy");
    try go(&page, .left, "Easy");
}

test "ui.walk: what stands beside is not below, and what comes after both is" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const whole = try page.add("Whole", page.root, px.page(1200, 700));
    const middle = try page.add("Middle", whole, components.Panel{ .size = .{ 100, 480, 0, 0 }, .height_mode = .pixels, .layout = .row, .justify = .start, .gap = 20 });
    const menu = try page.add("Menu", middle, px.page(260, 460));
    for ([_][]const u8{ "One", "Two" }) |name| _ = try page.add(name, menu, px.button(200));
    const sheet = try page.add("Sheet", middle, px.page(600, 460));
    // Lower than the menu's last button, and beside it all the same.
    for ([_][]const u8{ "First", "Second", "Third", "Fourth" }) |name| _ = try page.add(name, sheet, components.Slider{ .size = .{ 400, 60, 0, 0 } });
    var last = px.row();
    last.justify = .center;
    const foot = try page.add("Foot", whole, last);
    _ = try page.add("Close", foot, px.button(200));
    _ = try page.frame(.{});
    try testing.expectEqualStrings("One", focused(&page));
    try go(&page, .down, "Two");
    try go(&page, .down, "Close");
    try go(&page, .up, "Fourth");
    // A slider takes left and right itself, so the way back is over the foot.
    try go(&page, .down, "Close");
    page.instance.focus = (try page.node("Two")).entity;
    try go(&page, .right, "Second");
}

test "ui.walk: down into a table is its first row and not a column's title, and up from that is the title" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const box = try page.add("Page", page.root, px.page(900, 700));
    const top = try page.add("Top", box, px.row());
    _ = try page.add("Search", top, px.button(300));
    var list = components.List{ .size = .{ 100, 300, 0, 0 }, .width_mode = .percent, .select = .one, .row_height = 40, .layout = .table };
    list.setItems("stock");
    _ = list.addColumn("Name", "name", 0);
    _ = list.addColumn("Price", "price", 200);
    _ = try page.add("Stock", box, list);
    const foot = try page.add("Foot", box, px.row());
    _ = try page.add("Buy", foot, px.button(200));
    _ = try page.fill("stock", 4);
    _ = try page.frame(.{});
    try testing.expectEqualStrings("Search", focused(&page));
    try go(&page, .down, "Stock");
    try testing.expectEqual(page.row(0).?.row, page.instance.view.focus_row);
    try go(&page, .up, "Stock");
    try testing.expect(page.instance.view.focus_row >= @import("view.zig").first_piece);
    try go(&page, .up, "Search");
    for (0..4) |_| try go(&page, .down, "Stock");
    try go(&page, .down, "Buy");
    try go(&page, .up, "Stock");
    try testing.expectEqual(page.row(3).?.row, page.instance.view.focus_row);
}

test "ui.walk: a screen of buttons alone is walked by their middles, as it always was" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const box = try page.add("Page", page.root, px.page(1000, 400));
    _ = try page.add("Play", box, px.button(300));
    var line = px.row();
    line.justify = .spread;
    const row = try page.add("Row", box, line);
    for ([_][]const u8{ "Left", "Right" }) |name| _ = try page.add(name, row, px.button(200));
    _ = try page.add("Quit", box, px.button(300));
    _ = try page.frame(.{});
    try testing.expectEqualStrings("Play", focused(&page));
    // The two far out are skipped, which is what 1.0.0 did.
    try go(&page, .down, "Quit");
    try go(&page, .up, "Play");
    // With one of the newer widgets on it, it goes line by line: the second of three is
    // under the middle now.
    _ = try page.add("Loud", row, components.Slider{ .size = .{ 200, 60, 0, 0 } });
    try go(&page, .down, "Right");
    try go(&page, .down, "Quit");
}

/// A window at 200, 200 whose content is laid out as `flow`, with three buttons in it.
fn windowed(page: *Page, flow: components.panel_mod.Layout, window: components.Window) !u32 {
    const box = try page.add("Bag", page.root, components.Panel{ .anchor = .top_left, .pivot = .top_left, .offset = .{ 200, 200, 0, 0 }, .size = .{ 700, 400, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .layout = flow, .justify = .start, .padding = 10, .gap = 10 });
    var made = window;
    made.setTitle("Bag");
    try page.instance.world.setComponent(box, components.Window, made);
    for ([_][]const u8{ "First", "Second", "Third" }) |name| _ = try page.add(name, box, px.button(200));
    try page.wait(1);
    return box;
}

/// What part of what has the focus: `Bag.title_bar`, or the name alone.
fn expectAt(page: *Page, wanted: []const u8) !void {
    var buffer: [64]u8 = undefined;
    for (page.nodes) |node| if (node.focused) {
        const found = if (node.part == .none) node.name else try std.fmt.bufPrint(&buffer, "{s}.{t} {t}", .{ node.name, node.part, node.mark });
        return testing.expectEqualStrings(wanted, found);
    };
    try testing.expectEqualStrings(wanted, "nothing");
}

fn step(page: *Page, way: enum { up, down, left, right }, wanted: []const u8) !void {
    _ = try page.frame(switch (way) {
        .up => .{ .up = true },
        .down => .{ .down = true },
        .left => .{ .left = true },
        .right => .{ .right = true },
    });
    try expectAt(page, wanted);
}

test "ui.walk: up from what is in a window is its bar, and along that are its lock and its cross" {
    for ([_]components.panel_mod.Layout{ .column, .row }) |flow| {
        var page = try Page.init(1920, 1080);
        defer page.deinit();
        _ = try windowed(&page, flow, .{ .locks = true });
        try expectAt(&page, "First");
        if (flow == .column) {
            try step(&page, .down, "Second");
            try step(&page, .up, "First");
        } else {
            try step(&page, .right, "Second");
        }
        try step(&page, .up, "Bag.title_bar none");
        // Over the bar there is nothing.
        try step(&page, .up, "Bag.title_bar none");
        try step(&page, .left, "Bag.title_bar none");
        try step(&page, .right, "Bag.window_button unlock");
        try step(&page, .right, "Bag.window_button cross");
        try step(&page, .right, "Bag.window_button cross");
        try step(&page, .left, "Bag.window_button unlock");
        try step(&page, .left, "Bag.title_bar none");
        _ = try page.frame(.{ .down = true });
        try testing.expect(page.instance.world.getComponent(page.instance.focus, components.Button) != null);
    }
}

test "ui.walk: the bar of a locked window is passed over, and its lock is still come to" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const bag = try windowed(&page, .column, .{ .locks = true });
    try page.instance.view.windows.put(page.instance.view.allocator, bag, .{ .is_locked = true });
    page.instance.view.touch();
    try step(&page, .up, "Bag.window_button lock");
    try step(&page, .left, "Bag.window_button lock");
    try step(&page, .right, "Bag.window_button cross");
    try step(&page, .down, "First");
}

test "ui.walk: a window with nothing in it to press begins on its bar" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const box = try page.add("Note", page.root, components.Panel{ .size = .{ 400, 300, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    var made = components.Window{};
    made.setTitle("Note");
    try page.instance.world.setComponent(box, components.Window, made);
    try page.wait(2);
    try expectAt(&page, "Note.title_bar none");
}
