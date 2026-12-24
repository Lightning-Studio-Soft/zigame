//! What seldom happens to a screen, and happened: two windows over each other, the last thing
//! of a column that goes, letters with a tower of accents, a list with anything done to it.
const std = @import("std");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const Edit = @import("edit.zig").Edit;
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const typing = @import("typing.zig");
const Page = @import("page_test_kit.zig").Page;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Rect = layout.Rect;

fn button(says: []const u8) components.Button {
    var made = components.Button{ .size = .{ 200, 50, 0, 0 } };
    made.setLabel(says);
    return made;
}

fn on(rect: Rect) [2]f32 {
    return .{ rect.x + rect.w / 2, rect.y + rect.h / 2 };
}

fn clicked(page: *Page, at: [2]f32) !?u32 {
    _ = try page.frame(.{ .pointer = at, .pointer_moved = true });
    var hit: ?u32 = null;
    for (try page.frame(.{ .pointer = at, .click = true, .held = true })) |event| if (event.kind == .click) {
        hit = event.source;
    };
    for (try page.frame(.{ .pointer = at })) |event| if (event.kind == .click) {
        hit = event.source;
    };
    return hit;
}

// ─── Two windows, one over the other ─────────────────────────────────────────

fn window(page: *Page, name: []const u8, left: f32, top: f32) !u32 {
    const entity = try page.add(name, page.root, components.Panel{ .anchor = .top_left, .pivot = .top_left, .offset = .{ left, top, 0, 0 }, .size = .{ 400, 300, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .layout = .column, .justify = .start, .padding = 10, .gap = 10 });
    var made = components.Window{};
    made.setTitle(name);
    try page.instance.world.setComponent(entity, components.Window, made);
    return entity;
}

test "ui.corner_cases: a press on an empty part of the front window does not press the one behind it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const back = try window(&page, "Back", 200, 200);
    const sell = try page.add("Sell all", back, button("Sell all"));
    _ = try window(&page, "Front", 250, 180);
    _ = try page.frame(.{});
    const where = on((try page.node("Sell all")).rect);
    const cover = (try page.node("Front")).rect;
    try expect(cover.x < where[0] and where[0] < cover.right() and cover.y + 60 < where[1] and where[1] < cover.bottom());
    _ = try page.frame(.{ .pointer = where, .pointer_moved = true });
    const lit = page.instance.view.hover.entity;
    const hit = try clicked(&page, where);
    try expect(hit == null);
    try expect(lit != sell);
}

test "ui.corner_cases: a press on words of the front window does not press the one behind it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const back = try window(&page, "Back", 200, 200);
    _ = try page.add("Sell all", back, button("Sell all"));
    const front = try window(&page, "Front", 200, 200);
    var text = components.Text{ .size = .{ 380, 200, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels };
    text.setText("A letter to read");
    _ = try page.add("Letter", front, text);
    _ = try page.frame(.{});
    const hit = try clicked(&page, on((try page.node("Sell all")).rect));
    try expect(hit == null);
}

// ─── A style with a picture ──────────────────────────────────────────────────

test "ui.corner_cases: a style's picture is on a button too, and on none of a game made with 1.0" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    page.theme = try theme_mod.overlay(theme_mod.default(),
        \\{"styles":{"seat":{"image":"assets/ui/card.png","image_slice":24}}}
    );
    var made = button("Play");
    components.ui_common.setString(&made.style, &made.style_len, "seat");
    _ = try page.add("Play", page.root, made);
    _ = try page.layOut();
    try expectEqualStrings("assets/ui/card.png", (try page.node("Play")).texture);
    page.theme.draws_as_written = false;
    page.environment += 1;
    _ = try page.layOut();
    const plain = try page.node("Play");
    try expectEqualStrings("", plain.texture);
    try expectEqual(@as(f32, 0), plain.image_inset);
}

test "ui.corner_cases: a game made with 1.0 keeps its pictures and its right-to-left words as they were" {
    const says = "\u{5D0}\u{5D1} 17";
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Picture", page.root, components.Image{});
    _ = try page.add("Board", page.root, components.Panel{});
    var words = components.Text{};
    words.setText(says);
    _ = try page.add("Plain", page.root, words);
    words.width_mode = .fit;
    _ = try page.add("Fitted", page.root, words);
    for ([_]bool{ true, false }) |is_new| {
        page.theme.draws_as_written = is_new;
        page.environment += 1;
        _ = try page.layOut();
        try expectEqual(is_new, (try page.node("Picture")).as_written);
        try expectEqual(is_new, (try page.node("Board")).as_written);
        try expectEqualStrings(if (is_new) "17 \u{5D1}\u{5D0}" else says, (try page.node("Fitted")).runs[0].text);
        // Words that stand as written are the painter's to break, as they were.
        try expectEqual(is_new, (try page.node("Plain")).runs.len != 0);
    }
}

// ─── Letters ─────────────────────────────────────────────────────────────────

test "ui.corner_cases: a field for digits takes no accents, typed or pasted" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var made = components.TextField{ .anchor = .top_left, .pivot = .top_left, .max_length = 4 };
    components.ui_common.setString(&made.allow, &made.allow_len, "0-9");
    const field = try page.add("Price", page.root, made);
    page.instance.setFocus(field);
    page.instance.focus_seeded = true;
    _ = try page.frame(.{ .accept = true });
    const typed = typing.Keys{ .text = "1\u{301}\u{302}\u{303}2" };
    _ = try page.frame(.{ .typed = &typed });
    const says = page.instance.view.fields.get(field).?.edit.getText();
    try expectEqualStrings("12", says);
    // A letter that is refused takes its accent with it, whatever stands before.
    var edit = Edit.init(allocator);
    defer edit.deinit();
    _ = try edit.insert("a5\u{301}b\u{301}", .{ .allow = "a-z" });
    try expectEqualStrings("ab\u{301}", edit.getText());
    // For letters it takes them, on the letters it takes.
    const letters = page.instance.world.getComponentMut(field, components.TextField).?;
    components.ui_common.setString(&letters.allow, &letters.allow_len, "a-z");
    const more = typing.Keys{ .text = "E\u{301}be\u{301}" };
    _ = try page.frame(.{ .typed = &more });
    try expectEqualStrings("12be\u{301}", page.instance.view.fields.get(field).?.edit.getText());
}

test "ui.corner_cases: how much four letters may hold when each has many accents" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const field = try page.add("Name", page.root, components.TextField{ .anchor = .top_left, .pivot = .top_left, .max_length = 4 });
    page.instance.setFocus(field);
    page.instance.focus_seeded = true;
    _ = try page.frame(.{ .accept = true });
    var tower: [4001]u8 = undefined;
    tower[0] = 'a';
    for (0..2000) |index| @memcpy(tower[1 + index * 2 ..][0..2], "\u{301}");
    const typed = typing.Keys{ .text = &tower };
    _ = try page.frame(.{ .typed = &typed });
    const says = page.instance.view.fields.get(field).?.edit.getText();
    // A letter of any language has a handful of marks at most.
    try expect(says.len <= 4 * 64);
}

// ─── Lists ───────────────────────────────────────────────────────────────────

test "ui.corner_cases: a sum with the row's place in it follows a row that goes" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Stock", "stock", 600, 400);
    _ = try page.line("Said", list, "{item.level + index}", 40);
    const set = try page.fill("stock", 4);
    _ = try page.frame(.{});
    _ = try set.remove(0);
    _ = try page.frame(.{});
    var after: [128]u8 = undefined;
    const now = page.said("Said", &after);
    // Another page that has only ever seen the three rows says what is right.
    var fresh = try Page.init(1920, 1080);
    defer fresh.deinit();
    const again = try fresh.list("Stock", "stock", 600, 400);
    _ = try fresh.line("Said", again, "{item.level + index}", 40);
    const rows = try fresh.fill("stock", 4);
    _ = try rows.remove(0);
    _ = try fresh.frame(.{});
    var right: [128]u8 = undefined;
    try expectEqualStrings(fresh.said("Said", &right), now);
}

const Hands = @import("stack.zig").Input;

/// Anything a player and a game may do to a page with a list, one after the other.
fn monkey(seed: u64, rounds: usize) !void {
    var random_state = std.Random.DefaultPrng.init(seed);
    const random = random_state.random();
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const varying = random.boolean();
    const list = try page.list("Stock", "stock", 600, 400);
    {
        const made = page.instance.world.getComponentMut(list, components.List).?;
        made.select = random.enumValue(components.ui_list_mod.Select);
        made.layout = random.enumValue(@TypeOf(made.layout));
        made.row_height = if (varying) 0 else 40;
        made.follow = random.boolean();
    }
    _ = try page.line("Name", list, "{index}. {item.name}", 40);
    if (random.boolean()) _ = try page.add("Buy", list, components.Button{ .size = .{ 80, 30, 0, 0 } });
    // A second list of the same table, sorted its own way.
    const other = try page.list("Other", "stock", 300, 300);
    page.instance.world.getComponentMut(other, components.List).?.offset = .{ 900, 0, 0, 0 };
    page.instance.world.getComponentMut(other, components.List).?.setSort("-price");
    _ = try page.line("Price", other, "{item.price}", 30);
    _ = try page.add("Beside", page.root, components.Button{ .anchor = .bottom, .pivot = .bottom, .size = .{ 200, 60, 0, 0 } });
    var held = false;
    var at: [2]f32 = .{ 300, 200 };
    for (0..rounds) |round| {
        errdefer std.debug.print("seed {d}, round {d}\n", .{ seed, round });
        switch (random.uintLessThan(u32, 24)) {
            0 => _ = try page.fill("stock", ([_]usize{ 0, 1, 2, 7, 60, 5000 })[random.uintLessThan(usize, 6)]),
            1, 2 => if (page.store.find("stock")) |set| if (set.rows.items.len != 0) {
                _ = try set.remove(random.uintLessThan(usize, set.rows.items.len));
            },
            3 => page.instance.world.getComponentMut(list, components.List).?.setSort(([_][]const u8{ "", "price", "-name", "level,price", "nothing" })[random.uintLessThan(usize, 5)]),
            4 => page.instance.world.getComponentMut(list, components.List).?.setFilter(([_][]const u8{ "", "price > 500", "level = 3", "price < 0", "nothing = 1" })[random.uintLessThan(usize, 5)]),
            5 => page.width = ([_]u32{ 320, 800, 1920, 3440 })[random.uintLessThan(usize, 4)],
            6 => page.height = ([_]u32{ 240, 600, 1080, 2160 })[random.uintLessThan(usize, 4)],
            else => {},
        }
        var input = Hands{};
        switch (random.uintLessThan(u32, 14)) {
            0, 1 => input.down = true,
            2 => input.up = true,
            3 => input.left = true,
            4 => input.right = true,
            5 => input.accept = true,
            6 => input.page = if (random.boolean()) 1 else -1,
            7 => input.edge = if (random.boolean()) 1 else -1,
            8 => input.wheel = @as(f32, @floatFromInt(random.intRangeAtMost(i32, -9, 9))),
            9, 10 => {
                held = !held;
                input.click = held;
            },
            11, 12 => {
                at = .{ random.float(f32) * 1300, random.float(f32) * 900 };
                input.pointer_moved = true;
            },
            else => {},
        }
        input.shift = random.uintLessThan(u32, 6) == 0;
        input.held = held;
        input.pointer = at;
        _ = try page.frame(input);
        try sound(&page);
    }
}

/// What has to be so of every page after every frame.
fn sound(page: *Page) !void {
    // Only what shows is laid out.
    try expect(page.nodes.len < 700);
    for (page.nodes) |*node| {
        for ([_]f32{ node.rect.x, node.rect.y, node.rect.w, node.rect.h }) |number| try expect(std.math.isFinite(number));
    }
    var lists = page.instance.view.lists.iterator();
    while (lists.next()) |entry| {
        const held = entry.value_ptr.*;
        try expect(held.scroll.offset >= -0.5 and std.math.isFinite(held.scroll.offset));
    }
    // The row with the focus is one of the table.
    const instance = &page.instance;
    if (instance.world.getComponent(instance.focus, components.List) == null) return;
    const wanted = instance.view.focus_row;
    const set = page.store.find("stock") orelse return;
    if (wanted == 0) return;
    for (set.rows.items) |*row| if (row.identity == wanted) return;
    return error.TheFocusIsOnARowThatIsGone;
}

test "ui.corner_cases: a list stays whole whatever a player and a game do to it" {
    for (0..200) |seed| try monkey(seed, 160);
}

test "ui.corner_cases: a hundred thousand rows are laid out as few as show, and cost nothing at rest" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Stock", "stock", 600, 400);
    page.instance.world.getComponentMut(list, components.List).?.row_height = 40;
    page.instance.world.getComponentMut(list, components.List).?.select = .one;
    _ = try page.line("Name", list, "{item.name}", 40);
    _ = try page.fill("stock", 100_000);
    _ = try page.frame(.{});
    try expect(page.pieces(.row) < 14);
    _ = try page.frame(.{ .edge = 1 });
    try page.wait(60);
    var buffer: [512]u8 = undefined;
    const last = page.said("Name", &buffer);
    try expect(std.mem.endsWith(u8, last, "Thing 100000"));
    const stats = page.instance.view.stats;
    try page.wait(30);
    try expectEqual(stats.passes, page.instance.view.stats.passes);
    try expectEqual(stats.orders, page.instance.view.stats.orders);
    try expectEqual(stats.rows_laid, page.instance.view.stats.rows_laid);
    // A filter that leaves two rows, asked for on the last page: they are there.
    page.instance.world.getComponentMut(list, components.List).?.setFilter("id < 3");
    try page.wait(2);
    try expectEqualStrings("Thing 1 | Thing 2", page.said("Name", &buffer));
}

// ─── What goes, alone in its column ──────────────────────────────────────────

fn lastOneGoes(scroll: components.ui_common.ScrollMode, flow: @FieldType(components.Panel, "layout")) !void {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const column = try page.add("Column", page.root, components.Panel{ .layout = flow, .gap = 10, .scroll = scroll, .size = .{ 400, 300, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    const only = try page.add("Only", column, button("Only"));
    var motion = components.Motion{};
    try expect(motion.add(.{ .on = .hide, .seconds = 0.5, .ease = .linear }));
    try page.instance.world.setComponent(only, components.Motion, motion);
    try page.wait(2);
    const was = (try page.node("Only")).rect;
    page.instance.world.getComponentMut(only, components.Button).?.visible = false;
    try page.wait(1);
    const going = try page.node("Only");
    try expect(going.leaves);
    try expectEqual(was, going.rect);
    try page.wait(60);
    try std.testing.expectError(error.NoSuchNode, page.node("Only"));
}

test "ui.corner_cases: the only thing of a panel fades out" {
    try lastOneGoes(.none, .absolute);
}

test "ui.corner_cases: the only line of a column fades out" {
    try lastOneGoes(.none, .column);
}

test "ui.corner_cases: the only line of a column that scrolls fades out" {
    try lastOneGoes(.vertical, .column);
}

test "ui.corner_cases: the only cell of a grid that scrolls fades out" {
    try lastOneGoes(.vertical, .grid);
}

test "ui.corner_cases: the only thing of a row fades out" {
    try lastOneGoes(.none, .row);
}
