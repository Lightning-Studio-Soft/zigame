const std = @import("std");
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const Page = @import("page_test_kit.zig").Page;

const testing = std.testing;
const Tooltip = components.Tooltip;

fn says(text: []const u8, delay: f32) Tooltip {
    var made = Tooltip{ .delay = delay };
    made.setText(text);
    return made;
}

fn slot(x: f32, y: f32) components.Button {
    return .{ .anchor = .top_left, .pivot = .top_left, .offset = .{ x, y, 0, 0 }, .size = .{ 60, 60, 0, 0 } };
}

fn middle(node: layout.Node) [2]f32 {
    return .{ node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2 };
}

/// What the one tooltip that is up says; null when none is.
fn said(page: *const Page) ?[]const u8 {
    for (page.nodes) |node| if (node.part == .tip) return node.text;
    return null;
}

/// The pointer rests on a widget.
fn rest(page: *Page, name: []const u8, frames: usize) !void {
    _ = try page.layOut();
    const at = middle(try page.node(name));
    _ = try page.frame(.{ .pointer = at, .pointer_moved = true });
    for (1..frames) |_| _ = try page.frame(.{ .pointer = at });
}

test "ui.tip_input: it waits, the next one comes at once, and it goes with the pointer" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const first = try page.add("First", page.root, slot(100, 100));
    const second = try page.add("Second", page.root, slot(100, 300));
    _ = try page.add("Plain", page.root, slot(100, 500));
    try page.instance.world.setComponent(first, Tooltip, says("One", 0.5));
    try page.instance.world.setComponent(second, Tooltip, says("Two", 0.5));

    try rest(&page, "First", 30);
    try testing.expectEqual(@as(?[]const u8, null), said(&page));
    try rest(&page, "First", 1);
    try testing.expectEqualStrings("One", said(&page).?);
    // Right after one the next does not wait.
    try rest(&page, "Second", 1);
    try testing.expectEqualStrings("Two", said(&page).?);
    try rest(&page, "Plain", 1);
    try testing.expectEqual(@as(?[]const u8, null), said(&page));
    // A while later it does again.
    try rest(&page, "Plain", 30);
    try rest(&page, "First", 2);
    try testing.expectEqual(@as(?[]const u8, null), said(&page));
}

test "ui.tip_input: a press goes through it to what it covers" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const first = try page.add("First", page.root, slot(100, 100));
    try page.instance.world.setComponent(first, Tooltip, says("A long line about the first slot", 0));
    _ = try page.add("Covered", page.root, slot(180, 100));
    try rest(&page, "First", 1);
    const covered = try page.node("Covered");
    const box = for (page.nodes) |node| {
        if (node.part == .tip) break node;
    } else return error.NoTip;
    try testing.expect(box.rect.holds(middle(covered)[0], middle(covered)[1]));
    var was_pressed = false;
    for (try page.frame(.{ .pointer = middle(covered), .pointer_moved = true, .click = true })) |event| {
        if (event.kind == .click and event.source == covered.entity) was_pressed = true;
    }
    try testing.expect(was_pressed);
}

test "ui.tip_input: with the keys it is of what has the focus, once somebody has walked there" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const first = try page.add("First", page.root, slot(100, 100));
    const second = try page.add("Second", page.root, slot(100, 300));
    try page.instance.world.setComponent(first, Tooltip, says("One", 0.1));
    try page.instance.world.setComponent(second, Tooltip, says("Two", 0.1));
    // A menu that has just come up says nothing.
    try page.wait(20);
    try testing.expectEqual(@as(?[]const u8, null), said(&page));
    _ = try page.frame(.{ .down = true });
    try page.wait(6);
    try testing.expectEqualStrings("Two", said(&page).?);
    // The pointer takes over when it moves, and not while it lies there.
    _ = try page.frame(.{ .up = true, .pointer = .{ 900, 900 } });
    try testing.expectEqualStrings("One", said(&page).?);
    _ = try page.frame(.{ .pointer = .{ 901, 900 }, .pointer_moved = true });
    try testing.expectEqual(@as(?[]const u8, null), said(&page));
}

test "ui.tip_input: a picture that says something is come to with a pad, after what is pressed" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const poison = try page.add("Poison", page.root, components.Image{ .anchor = .top_left, .pivot = .top_left, .offset = .{ 100, 40, 0, 0 }, .size = .{ 40, 40, 0, 0 } });
    try page.instance.world.setComponent(poison, Tooltip, says("Poisoned: 3 a second", 0.5));
    _ = try page.add("Play", page.root, slot(100, 200));
    // A picture with none is no place to stop.
    _ = try page.add("Plain", page.root, components.Image{ .anchor = .top_left, .pivot = .top_left, .offset = .{ 100, 120, 0, 0 }, .size = .{ 40, 40, 0, 0 } });
    try page.wait(1);
    try testing.expectEqualStrings("Play", page.instance.world.getName(page.instance.focus).?);
    _ = try page.frame(.{ .up = true });
    try testing.expectEqual(poison, page.instance.focus);
    // The ring says where the focus is.
    try testing.expectEqual(@as(usize, 1), page.pieces(.row_ring));
    // Accept asks for it at once, then keeps it, then lets it go; it is no press.
    for (try page.frame(.{ .accept = true })) |event| try testing.expect(event.kind != .click);
    try testing.expectEqualStrings("Poisoned: 3 a second", said(&page).?);
    _ = try page.frame(.{ .accept = true });
    try testing.expectEqual(@as(usize, 1), page.instance.view.tips.pinned.items.len);
    _ = try page.frame(.{ .down = true });
    try testing.expectEqualStrings("Poisoned: 3 a second", said(&page).?);
    _ = try page.frame(.{ .up = true });
    _ = try page.frame(.{ .accept = true });
    try testing.expectEqual(@as(usize, 0), page.instance.view.tips.pinned.items.len);
}

test "ui.tip_input: a row with nothing to press is come to for what it says, and one with a button through that" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.fill("bag", 30);
    const list = try page.list("Bag", "bag", 300, 200);
    const row = try page.add("Row", list, components.Panel{ .size = .{ 100, 50, 0, 0 }, .height_mode = .pixels });
    _ = try page.line("Name", row, "{item.name}", 40);
    // Nobody chooses a row of it, so without a word to say none is stopped at.
    try page.wait(2);
    try testing.expect(!page.row(0).?.focusable);
    try page.instance.world.setComponent(list, Tooltip, says("About {item.name}", 0));
    try page.wait(2);
    try testing.expectEqual(list, page.instance.focus);
    _ = try page.frame(.{ .down = true });
    try page.wait(2);
    try testing.expectEqualStrings("About Thing 2", said(&page).?);
    // Past what is in sight the list comes along.
    for (0..6) |_| {
        _ = try page.frame(.{ .down = true });
        _ = try page.frame(.{});
    }
    try page.wait(30);
    try testing.expectEqualStrings("About Thing 8", said(&page).?);
    // One of the rows has something to press: the focus is on that, and the row still says
    // what it is.
    const use = try page.add("Use", row, components.Button{ .anchor = .top_left, .pivot = .top_left, .size = .{ 60, 40, 0, 0 } });
    var when = components.ShowWhen{};
    when.setWhen("{item.id} = 9");
    try page.instance.world.setComponent(use, components.ShowWhen, when);
    _ = try page.frame(.{ .down = true });
    try page.wait(2);
    try testing.expectEqual(use, page.instance.focus);
    try testing.expectEqualStrings("About Thing 9", said(&page).?);
    _ = try page.frame(.{ .down = true });
    try page.wait(2);
    try testing.expectEqual(list, page.instance.focus);
    try testing.expectEqualStrings("About Thing 10", said(&page).?);
}

test "ui.tip_input: a link says what it stands for, and the words round it nothing" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const set = try page.store.open("words");
    try set.replace(&.{
        &.{ .{ .name = "id", .value = .{ .text = "sword" } }, .{ .name = "text", .value = .{ .text = "Made of [link=iron]iron[/link]." } } },
        &.{ .{ .name = "id", .value = .{ .text = "iron" } }, .{ .name = "text", .value = .{ .text = "A grey metal." } } },
    });
    var chat = components.Text{ .rich = true, .anchor = .top_left, .pivot = .top_left, .offset = .{ 100, 100, 0, 0 }, .size = .{ 600, 60, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .text_align = .left };
    chat.setText("Selling my [link=sword]old sword[/link] today");
    const line = try page.add("Chat", page.root, chat);
    var made = says("{item.text:rich}", 0);
    @memcpy(made.items[0..5], "words");
    made.items_len = 5;
    @memcpy(made.where[0..11], "id = {link}");
    made.where_len = 11;
    try page.instance.world.setComponent(line, Tooltip, made);

    _ = try page.layOut();
    const link = for (page.nodes) |node| {
        if (node.part == .link) break node;
    } else return error.NoLink;
    const words = for (page.nodes) |node| {
        if (node.part == .words) break node;
    } else return error.NoWords;
    _ = try page.frame(.{ .pointer = middle(words), .pointer_moved = true });
    try testing.expectEqual(@as(?[]const u8, null), said(&page));
    _ = try page.frame(.{ .pointer = middle(link), .pointer_moved = true });
    try testing.expectEqualStrings("Made of iron.", said(&page).?);

    // Pinned, its own link says more, and is pressed.
    _ = try page.frame(.{ .pointer = middle(link), .pin_click = true });
    const inner = for (page.nodes) |node| {
        if (node.part == .link and node.over) break node;
    } else return error.NoInnerLink;
    try testing.expect(inner.focusable);
    var followed = false;
    for (try page.frame(.{ .pointer = middle(inner), .pointer_moved = true, .click = true })) |event| {
        if (event.kind == .link) followed = true;
    }
    try testing.expect(followed);
    try testing.expectEqualStrings("iron", page.instance.view.followed.items);
    try testing.expectEqual(@as(usize, 2), page.pieces(.tip));
    // The first one that goes is the one that was asked for last.
    _ = try page.frame(.{ .pointer = .{ 1500, 900 }, .pointer_moved = true });
    try testing.expectEqual(@as(usize, 1), page.pieces(.tip));
}

test "ui.tip_input: a pinned one is a wall, stays where it stands, and a middle click takes it down" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const first = try page.add("First", page.root, slot(100, 100));
    try page.instance.world.setComponent(first, Tooltip, says("A long line about the first slot", 0));
    const covered = try page.add("Covered", page.root, slot(180, 100));
    try rest(&page, "First", 1);
    const at = middle(try page.node("Covered"));
    _ = try page.frame(.{ .pointer = middle(try page.node("First")), .pin_click = true });
    const pinned = for (page.nodes) |node| {
        if (node.part == .tip) break node;
    } else return error.NoTip;
    try testing.expect(pinned.over and !pinned.is_ghost);
    // It says that it stays.
    try testing.expectEqual(page.theme.accent, pinned.border_color);
    for (try page.frame(.{ .pointer = at, .pointer_moved = true, .click = true })) |event| {
        try testing.expect(event.source != covered or event.kind != .click);
    }
    try testing.expect(@import("interact.zig").isOverAll(page.nodes, at));
    // On its own widget nothing comes twice.
    _ = try page.frame(.{ .pointer = middle(try page.node("First")), .pointer_moved = true });
    try testing.expectEqual(@as(usize, 1), page.pieces(.tip));
    _ = try page.frame(.{ .pointer = at, .pointer_moved = true, .pin_click = true });
    try testing.expectEqual(@as(usize, 0), page.pieces(.tip));
}

test "ui.tip_input: a pad pins it, goes into it for its links and out again" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const first = try page.add("First", page.root, slot(100, 100));
    try page.instance.world.setComponent(first, Tooltip, says("Made of [link=iron]iron[/link]", 0));
    _ = try page.add("Second", page.root, slot(100, 300));
    try page.wait(1);
    _ = try page.frame(.{ .down = true });
    _ = try page.frame(.{ .up = true });
    try testing.expectEqualStrings("Made of iron", said(&page).?);
    _ = try page.frame(.{ .pin = true });
    try testing.expectEqual(@as(usize, 1), page.instance.view.tips.pinned.items.len);
    try testing.expectEqual(first, page.instance.focus);
    // Again: into it. The link has the focus, and accept follows it.
    _ = try page.frame(.{ .pin = true });
    const link = for (page.nodes) |node| {
        if (node.part == .link) break node;
    } else return error.NoLink;
    try testing.expect(link.focused);
    var followed = false;
    for (try page.frame(.{ .accept = true })) |event| {
        if (event.kind == .link) followed = true;
    }
    try testing.expect(followed);
    // Again: back to whose it is, and it stays.
    _ = try page.frame(.{ .pin = true });
    try testing.expectEqual(first, page.instance.focus);
    try testing.expectEqual(@as(u32, 0), page.instance.view.focus_row);
    try testing.expectEqual(@as(usize, 1), page.instance.view.tips.pinned.items.len);
    // It goes while the focus is in it: that is back where it came from.
    _ = try page.frame(.{ .pin = true });
    page.instance.view.tips.unpin(page.instance.view.allocator, 0);
    page.instance.view.touch();
    _ = try page.frame(.{});
    try testing.expectEqual(first, page.instance.focus);
    try testing.expectEqual(@as(u32, 0), page.instance.view.focus_row);
}

test "ui.tip_input: Shift with accept keeps what is up, and presses where nothing is" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const first = try page.add("First", page.root, slot(100, 100));
    try page.instance.world.setComponent(first, Tooltip, says("One", 0));
    _ = try page.add("Second", page.root, slot(100, 300));
    try page.wait(1);
    _ = try page.frame(.{ .down = true });
    var presses: usize = 0;
    for (try page.frame(.{ .accept = true, .shift = true })) |event| presses += @intFromBool(event.kind == .click);
    try testing.expectEqual(@as(usize, 1), presses);
    _ = try page.frame(.{ .up = true });
    for (try page.frame(.{ .accept = true, .shift = true })) |event| presses += @intFromBool(event.kind == .click);
    try testing.expectEqual(@as(usize, 1), presses);
    try testing.expectEqual(@as(usize, 1), page.instance.view.tips.pinned.items.len);
}

test "ui.tip_input: a box says nothing of what is behind it, and one that may not be pinned is not" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const first = try page.add("First", page.root, slot(100, 100));
    var made = says("One", 0);
    made.pin = false;
    try page.instance.world.setComponent(first, Tooltip, made);
    try rest(&page, "First", 1);
    _ = try page.frame(.{ .pointer = middle(try page.node("First")), .pin_click = true });
    try testing.expectEqual(@as(usize, 0), page.instance.view.tips.pinned.items.len);
    var cover = components.Panel{ .anchor = .top_left, .pivot = .top_left, .offset = .{ 90, 90, 0, 0 }, .size = .{ 90, 90, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels };
    cover.setColor("#101020ff");
    _ = try page.add("Cover", page.root, cover);
    try rest(&page, "First", 2);
    try testing.expectEqual(@as(?[]const u8, null), said(&page));
}

test "ui.tip_input: nothing is said while something is dragged, or in a tick that is run again" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const slider = try page.add("Volume", page.root, components.Slider{ .anchor = .top_left, .pivot = .top_left, .offset = .{ 100, 100, 0, 0 }, .size = .{ 300, 40, 0, 0 } });
    try page.instance.world.setComponent(slider, Tooltip, says("How loud", 0));
    try rest(&page, "Volume", 1);
    try testing.expectEqualStrings("How loud", said(&page).?);
    const at = middle(try page.node("Volume"));
    _ = try page.frame(.{ .pointer = at, .click = true, .held = true });
    try testing.expectEqual(@as(?[]const u8, null), said(&page));
    _ = try page.frame(.{ .pointer = at });
    const before = page.instance.view.tips.since;
    _ = try page.frame(.{ .pointer = at, .is_rerun = true });
    try testing.expectEqual(before, page.instance.view.tips.since);
}
