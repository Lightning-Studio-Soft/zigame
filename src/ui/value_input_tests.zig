//! A person's hands on what holds a value: a slider, a tick box, tabs, a drop-down and
//! its open list (`interact.zig`).
const std = @import("std");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const World = @import("../ecs/world.zig").World;
const data = @import("data.zig");
const layout = @import("layout.zig");
const values = @import("values.zig");
const Page = @import("page_test_kit.zig").Page;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const setString = components.ui_common.setString;

fn has(events: []const event_bus.Event, kind: event_bus.Kind) usize {
    var many: usize = 0;
    for (events) |event| {
        if (event.kind == kind) many += 1;
    }
    return many;
}

fn on(node: layout.Node) [2]f32 {
    return .{ node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2 };
}

/// What `name` holds now: a slider's number, 1 for on, the place of the chosen one.
fn valueOf(page: *Page, name: []const u8) !f64 {
    return (try page.node(name)).value;
}

fn focusName(page: *Page) []const u8 {
    return page.instance.world.getName(page.instance.focus) orelse "";
}

/// A column of 400 px, its widgets one under the other from the top.
fn column(page: *Page) !u32 {
    return page.add("Column", page.root, components.Panel{ .layout = .column, .gap = 20, .padding = 0, .size = .{ 400, 900, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
}

fn button(page: *Page, name: []const u8, parent: u32) !u32 {
    var made = components.Button{ .size = .{ 200, 40, 0, 0 } };
    made.setLabel(name);
    return page.add(name, parent, made);
}

/// Bag, Map and Quests, and a page of one button for each.
fn pages(page: *Page, shoulders: bool) !void {
    const stack = try column(page);
    var tabs = components.Tabs{ .shoulders = shoulders };
    tabs.setBind("screen.page");
    for ([_][]const u8{ "Bag", "Map", "Quests" }) |name| _ = tabs.add(.of(name, name));
    setString(&tabs.value, &tabs.value_len, "Bag");
    _ = try page.add("Pages", stack, tabs);
    _ = try button(page, "Under", stack);
}

/// Six numbers to choose from between two buttons.
fn numbers(page: *Page) !u32 {
    const stack = try column(page);
    _ = try button(page, "Above", stack);
    var made = components.Dropdown{ .size = .{ 300, 0, 0, 0 } };
    for ([_][]const u8{ "one", "two", "three", "four", "five", "six" }) |name| _ = made.add(.of(name, name));
    setString(&made.value, &made.value_len, "two");
    const entity = try page.add("Number", stack, made);
    _ = try button(page, "Below", stack);
    return entity;
}

fn option(page: *Page, text: []const u8) !layout.Node {
    for (page.nodes) |node| if (node.part == .option and std.mem.eql(u8, node.text, text)) return node;
    return error.NoSuchOption;
}

test "ui.value_input: a slider's knob is dragged, says every new number, and once more when it is let go" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Volume", page.root, components.Slider{ .size = .{ 230, 56, 0, 0 }, .step = 0.1 });
    _ = try page.frame(.{});
    const way = (try page.node("Volume")).fill_rect;
    const left = way.x;
    const tall = way.y + way.h / 2;

    // A press beside the knob brings it there at once.
    var events = try page.frame(.{ .pointer = .{ left + 100, tall }, .pointer_moved = true, .click = true, .held = true });
    try expectEqual(@as(f64, 0.5), try valueOf(&page, "Volume"));
    try expectEqual(@as(usize, 1), has(events, .change));
    try expectEqual(@as(usize, 0), has(events, .submit));
    // On the same step nothing is said again.
    events = try page.frame(.{ .pointer = .{ left + 104, tall }, .pointer_moved = true, .held = true });
    try expectEqual(@as(usize, 0), has(events, .change));
    // Far past its end, and off its line: it still follows the hand.
    events = try page.frame(.{ .pointer = .{ left + 900, tall + 300 }, .pointer_moved = true, .held = true });
    try expectEqual(@as(f64, 1), try valueOf(&page, "Volume"));
    events = try page.frame(.{ .pointer = .{ left + 900, tall + 300 } });
    try expectEqual(@as(usize, 1), has(events, .submit));
    try expectEqual(@as(usize, 0), has(events, .change));
    // Let go is let go.
    _ = try page.frame(.{ .pointer = .{ left, tall }, .pointer_moved = true });
    try expectEqual(@as(f64, 1), try valueOf(&page, "Volume"));
}

test "ui.value_input: left and right move a slider, up and down walk past it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const stack = try column(&page);
    _ = try button(&page, "Above", stack);
    _ = try page.add("Volume", stack, components.Slider{ .step = 0.25, .value = 0.5 });
    _ = try button(&page, "Below", stack);
    _ = try page.frame(.{});
    _ = try page.frame(.{ .down = true });
    try expectEqualStrings("Volume", focusName(&page));

    const events = try page.frame(.{ .right = true });
    try expectEqual(@as(f64, 0.75), try valueOf(&page, "Volume"));
    try expectEqual(@as(usize, 1), has(events, .change));
    try expectEqual(@as(usize, 1), has(events, .submit));
    try expectEqualStrings("Volume", focusName(&page));
    _ = try page.frame(.{ .right = true });
    // At its end it stays: the press goes to nobody else, and changes nothing.
    try expectEqual(@as(usize, 0), has(try page.frame(.{ .right = true }), .change));
    try expectEqual(@as(f64, 1), try valueOf(&page, "Volume"));
    try expectEqualStrings("Volume", focusName(&page));
    _ = try page.frame(.{ .left = true });
    try expectEqual(@as(f64, 0.75), try valueOf(&page, "Volume"));

    _ = try page.frame(.{ .down = true });
    try expectEqualStrings("Below", focusName(&page));
    _ = try page.frame(.{ .up = true });
    try expectEqualStrings("Volume", focusName(&page));
}

test "ui.value_input: a tick box turns with the pointer and with accept, and says it was pressed first" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Shadows", page.root, components.Toggle{});
    _ = try page.frame(.{});
    const at = on(try page.node("Shadows"));
    const events = try page.frame(.{ .pointer = at, .pointer_moved = true, .click = true });
    try expectEqual(@as(f64, 1), try valueOf(&page, "Shadows"));
    var order: [2]event_bus.Kind = undefined;
    var many: usize = 0;
    for (events) |event| if (event.kind == .click or event.kind == .change) {
        order[many] = event.kind;
        many += 1;
    };
    try expectEqual([2]event_bus.Kind{ .click, .change }, order);
    _ = try page.frame(.{ .accept = true });
    try expectEqual(@as(f64, 0), try valueOf(&page, "Shadows"));
}

test "ui.value_input: of the radio buttons in a panel exactly one is on, and it is not turned off" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const stack = try column(&page);
    for ([_][]const u8{ "Easy", "Normal", "Hard" }, 0..) |name, index| {
        var made = components.Toggle{ .kind = .radio, .on = index == 1 };
        setString(&made.label, &made.label_len, name);
        _ = try page.add(name, stack, made);
    }
    _ = try page.frame(.{});
    try expectEqual(@as(f64, 1), try valueOf(&page, "Normal"));
    _ = try page.frame(.{ .pointer = on(try page.node("Hard")), .pointer_moved = true, .click = true });
    try expectEqual(@as(f64, 0), try valueOf(&page, "Easy"));
    try expectEqual(@as(f64, 0), try valueOf(&page, "Normal"));
    try expectEqual(@as(f64, 1), try valueOf(&page, "Hard"));
    const again = try page.frame(.{ .accept = true });
    try expectEqual(@as(f64, 1), try valueOf(&page, "Hard"));
    try expectEqual(@as(usize, 0), has(again, .change));
}

test "ui.value_input: a walk into tabs comes to the open one, and accept opens the one it stands on" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    try pages(&page, false);
    _ = try page.frame(.{});
    // The pages come first: the focus begins on them.
    try expectEqualStrings("Under", focusName(&page));
    _ = try page.frame(.{ .pointer = on(for (page.nodes) |node| {
        if (node.part == .tab and std.mem.eql(u8, node.text, "Map")) break node;
    } else return error.NoSuchTab), .pointer_moved = true, .click = true });
    try expectEqual(@as(f64, 1), try valueOf(&page, "Pages"));
    _ = try page.frame(.{ .down = true });
    try expectEqualStrings("Under", focusName(&page));
    _ = try page.frame(.{ .up = true });
    try expectEqualStrings("Pages", focusName(&page));
    try expectEqual(@as(u8, 2), page.instance.view.focus_piece);

    // Walking along them opens nothing; accept does.
    _ = try page.frame(.{ .right = true });
    try expectEqual(@as(u8, 3), page.instance.view.focus_piece);
    try expectEqual(@as(f64, 1), try valueOf(&page, "Pages"));
    const events = try page.frame(.{ .accept = true });
    try expectEqual(@as(f64, 2), try valueOf(&page, "Pages"));
    try expectEqual(@as(usize, 1), has(events, .change));
    // On the open one it opens nothing again.
    try expectEqual(@as(usize, 0), has(try page.frame(.{ .accept = true }), .change));
}

test "ui.value_input: the shoulder buttons turn the pages from anywhere and go round, when the tabs say so" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    try pages(&page, true);
    _ = try page.frame(.{});
    for ([_]f64{ 1, 2, 0, 1 }) |wanted| {
        _ = try page.frame(.{ .tab = 1 });
        try expectEqual(wanted, try valueOf(&page, "Pages"));
    }
    for ([_]f64{ 0, 2 }) |wanted| {
        _ = try page.frame(.{ .tab = -1 });
        try expectEqual(wanted, try valueOf(&page, "Pages"));
    }
    try expectEqualStrings("Under", focusName(&page));

    var still = try Page.init(1920, 1080);
    defer still.deinit();
    try pages(&still, false);
    _ = try still.frame(.{});
    _ = try still.frame(.{ .tab = 1 });
    try expectEqual(@as(f64, 0), try valueOf(&still, "Pages"));
}

test "ui.value_input: a drop-down is opened, walked and taken from with the keys alone" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const entity = try numbers(&page);
    _ = try page.frame(.{});
    _ = try page.frame(.{ .down = true });
    try expectEqualStrings("Number", focusName(&page));
    _ = try page.frame(.{ .accept = true });
    try expect((try option(&page, "two")).focused);

    // Down goes to the next of them and not to the button below, and stops at the last.
    _ = try page.frame(.{ .down = true });
    _ = try page.frame(.{ .down = true });
    try expect((try option(&page, "four")).focused);
    try expectEqualStrings("Number", focusName(&page));
    _ = try page.frame(.{ .edge = 1 });
    _ = try page.frame(.{ .down = true });
    try expect((try option(&page, "six")).focused);
    _ = try page.frame(.{ .up = true });
    try expectEqual(@as(f64, 1), try valueOf(&page, "Number"));

    const events = try page.frame(.{ .accept = true });
    try expectEqual(@as(usize, 1), has(events, .change));
    try expectEqual(@as(f64, 4), try valueOf(&page, "Number"));
    try expectEqualStrings("five", (try page.node("Number")).text);
    try expectEqual(null, page.instance.view.popup);
    try expectEqual(entity, page.instance.focus);
    // Closed, down walks on.
    _ = try page.frame(.{ .down = true });
    try expectEqualStrings("Below", focusName(&page));
}

test "ui.value_input: back leaves a drop-down as it was, and a press beside its list does nothing else" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try numbers(&page);
    _ = try page.frame(.{});
    const at = on(try page.node("Number"));
    _ = try page.frame(.{ .pointer = at, .pointer_moved = true, .click = true });
    try expect(page.instance.view.popup != null);
    _ = try page.frame(.{ .down = true });
    _ = try page.frame(.{ .back = true });
    try expectEqual(null, page.instance.view.popup);
    try expectEqual(@as(f64, 1), try valueOf(&page, "Number"));

    _ = try page.frame(.{ .pointer = at, .pointer_moved = true, .click = true });
    const above = on(try page.node("Above"));
    const events = try page.frame(.{ .pointer = above, .pointer_moved = true, .click = true });
    try expectEqual(null, page.instance.view.popup);
    try expectEqual(@as(usize, 0), has(events, .click));
    // The next press is the button's again.
    try expectEqual(@as(usize, 1), has(try page.frame(.{ .pointer = above, .click = true }), .click));
}

test "ui.value_input: the pointer lights what it is on and takes it, and a line over a button hides it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try numbers(&page);
    _ = try page.frame(.{});
    _ = try page.frame(.{ .pointer = on(try page.node("Number")), .pointer_moved = true, .click = true });
    const three = on(try option(&page, "three"));
    _ = try page.frame(.{ .pointer = three, .pointer_moved = true });
    try expect((try option(&page, "three")).focused);
    const events = try page.frame(.{ .pointer = three, .click = true });
    try expectEqual(@as(f64, 2), try valueOf(&page, "Number"));
    try expectEqual(@as(usize, 1), has(events, .change));
    // Below stood under the open list all the time and heard nothing.
    try expectEqual(@as(usize, 0), has(events, .click));
}

/// Whoever keeps the game's values, for a test: it writes down what it is told.
const Notes = struct {
    changes: [8]values.Change = undefined,
    count: usize = 0,

    fn writer(self: *Notes) values.Writer {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: *anyopaque, screen: *const World, change: *const values.Change) bool {
        _ = screen;
        const self: *Notes = @ptrCast(@alignCast(ctx));
        self.changes[self.count] = change.*;
        self.count += 1;
        return true;
    }
};

/// A game that takes nothing: a match that is the same on every machine.
const Deaf = struct {
    asked: usize = 0,

    fn call(ctx: *anyopaque, _: *const World, _: *const values.Change) bool {
        const self: *Deaf = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        return false;
    }
};

test "ui.value_input: what the game refuses is not told as a change, however long the knob is held" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var slider = components.Slider{ .size = .{ 230, 56, 0, 0 }, .step = 0.1 };
    components.ui_common.setString(&slider.bind, &slider.bind_len, "power");
    _ = try page.add("Power", page.root, slider);
    _ = try page.frame(.{});
    const way = (try page.node("Power")).fill_rect;
    var deaf = Deaf{};
    const writer = values.Writer{ .ctx = &deaf, .call = Deaf.call };
    for (0..30) |frame| {
        const events = try page.frame(.{ .pointer = .{ way.x + 100, way.y + way.h / 2 }, .pointer_moved = frame == 0, .click = frame == 0, .held = true, .writer = writer });
        try expectEqual(@as(usize, 0), has(events, .change));
    }
    try expect(deaf.asked != 0);
}

test "ui.value_input: what is bound to the game is given to the game and kept nowhere here" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var made = components.Toggle{};
    setString(&made.bind, &made.bind_len, "setting.fullscreen");
    _ = try page.add("Fullscreen", page.root, made);
    _ = try page.frame(.{});
    var notes = Notes{};
    const events = try page.frame(.{ .accept = true, .writer = notes.writer() });
    try expectEqual(@as(usize, 1), notes.count);
    try expectEqualStrings("setting.fullscreen", notes.changes[0].place.outside);
    try expectEqual(data.Value{ .boolean = true }, notes.changes[0].value);
    try expectEqual(@as(usize, 1), has(events, .change));
    try expectEqual(@as(usize, 0), page.instance.view.values.own.count());
    // With nobody to write it, it is not changed, and nobody is told that it is.
    try expectEqual(@as(usize, 0), has(try page.frame(.{ .accept = true }), .change));
}

test "ui.value_input: a frame of a match that runs again changes the game's values and not the screen's" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const stack = try column(&page);
    _ = try page.add("Own", stack, components.Toggle{});
    var made = components.Toggle{};
    setString(&made.bind, &made.bind_len, "ready");
    _ = try page.add("Game", stack, made);
    _ = try page.frame(.{});
    var notes = Notes{};
    _ = try page.frame(.{ .accept = true, .writer = notes.writer(), .is_rerun = true });
    try expectEqual(@as(f64, 0), try valueOf(&page, "Own"));
    _ = try page.frame(.{ .down = true, .writer = notes.writer() });
    _ = try page.frame(.{ .accept = true, .writer = notes.writer(), .is_rerun = true });
    try expectEqual(@as(usize, 1), notes.count);
}

test "ui.value_input: a slider in a page that scrolls is moved, and the page stays" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const area = try page.add("Page", page.root, components.Panel{ .layout = .column, .scroll = .vertical, .padding = 0, .size = .{ 400, 300, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    _ = try page.add("Volume", area, components.Slider{ .size = .{ 230, 56, 0, 0 } });
    _ = try page.add("Tall", area, components.Panel{ .size = .{ 300, 2000, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    _ = try page.frame(.{});
    const way = (try page.node("Volume")).fill_rect;
    _ = try page.frame(.{ .pointer = .{ way.x + 50, way.y + 10 }, .pointer_moved = true, .click = true, .held = true });
    for (0..10) |step| _ = try page.frame(.{ .pointer = .{ way.x + 50, way.y + 10 - 20 * @as(f32, @floatFromInt(step)) }, .pointer_moved = true, .held = true });
    _ = try page.frame(.{ .pointer = .{ way.x + 50, way.y - 190 } });
    try expectEqual(@as(f64, 0), page.instance.view.areas.get(area).?.y.target);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), try valueOf(&page, "Volume"), 1e-4);
}
