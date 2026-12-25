//! **A dropdown with more entries than a person reads at a glance**: the search
//! on top of it, what it leaves, the keys, a small window; and "Add component"
//! found by what people call things.
const std = @import("std");
const dvui = @import("dvui");
const long_list = @import("drawer_long_list.zig");
const drawer_widgets = @import("drawer_widgets.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const search_field_tests = @import("search_field_tests.zig");
const tour_pane_tests = @import("tour_pane_tests.zig");
const ui_dump = @import("ui_dump.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectEqualStrings = std.testing.expectEqualStrings;
const item_tags = drawer_widgets.item_tags;

const names = [_][]const u8{
    "Pick one", "Fruit",  "Apple", "Banana", "Cherry", "Grape", "Lemon", "Tools",
    "Axe",      "Hammer", "Saw",   "Wrench", "Toys",   "Ball",  "Kite",  "Robot",
};
const info: drawer_widgets.EntryInfo = .{
    .headings = &headings,
    .tooltips = &tooltips,
    .also = &also,
    .invitation = true,
    .noun = "thing",
};
const headings = blk: {
    var out: [names.len]bool = @splat(false);
    for ([_]usize{ 1, 7, 12 }) |index| out[index] = true;
    break :blk out;
};
const tooltips = blk: {
    var out: [names.len][]const u8 = @splat("");
    out[9] = "Drives a nail into wood.";
    break :blk out;
};
const also = blk: {
    var out: [names.len][]const u8 = @splat("");
    out[15] = "machine android";
    break :blk out;
};
const field_tag = "the-dropdown";

/// One dropdown at the top of the window, or `lower` down.
const Body = struct {
    choice: usize = 0,
    picks: usize = 0,
    entries: []const []const u8 = &names,
    info: drawer_widgets.EntryInfo = info,
    lower: f32 = 0,

    pub fn draw(self: *Body) void {
        const column = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both, .padding = dvui.Rect.all(8) });
        defer column.deinit();
        drawer_widgets.verticalSpace(@src(), self.lower);
        const cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .min_size_content = .{ .w = 200, .h = 28 },
            .max_size_content = .{ .w = 200, .h = 28 },
        });
        defer cell.deinit();
        if (drawer_widgets.fieldDropdownRich(@src(), 0, &self.choice, self.entries, "", true, field_tag, self.info)) self.picks += 1;
    }
};
const Hand = search_field_tests.Hand(Body);

fn listOf(entries: []const []const u8, about: *const drawer_widgets.EntryInfo) long_list.List {
    return .{ .entries = entries, .info = about, .len = entries.len };
}

test "long list: the keys go over the headings and stop at both ends" {
    const list = listOf(&names, &info);
    var buffer: [list_find.most_grouped]u16 = undefined;
    const all = list_find.grouped("", list, &buffer);
    try expectEqual(names.len - 1, all.len);
    try expectEqual(@as(usize, 3), long_list.walk(all, list, 2, 1));
    try expectEqual(@as(usize, 8), long_list.walk(all, list, 6, 1));
    try expectEqual(@as(usize, 6), long_list.walk(all, list, 8, -1));
    try expectEqual(@as(usize, 2), long_list.walk(all, list, 2, -1));
    try expectEqual(@as(usize, 15), long_list.walk(all, list, 13, 40));
    // The invitation is on no row: the keys start at the first entry.
    try expectEqual(@as(usize, 2), long_list.walk(all, list, 0, 1));
}

test "long list: a row is brought into view and moved no further than it takes" {
    // Ten rows of ten, four of them in view.
    try expectEqual(@as(f32, 0), long_list.offsetFor(0, 40, 3, 10, 10));
    try expectEqual(@as(f32, 10), long_list.offsetFor(0, 40, 4, 10, 10));
    try expectEqual(@as(f32, 60), long_list.offsetFor(0, 40, 9, 10, 10));
    try expectEqual(@as(f32, 20), long_list.offsetFor(50, 40, 2, 10, 10));
    // The first entry shows the heading over it too.
    try expectEqual(@as(f32, 0), long_list.offsetFor(50, 40, 1, 10, 10));
    // The list got shorter than the offset.
    try expectEqual(@as(f32, 0), long_list.offsetFor(50, 40, 0, 3, 10));
}

test "long list: it opens under its dropdown, over it, or over the window's whole height" {
    const window: dvui.Rect.Natural = .{ .x = 0, .y = 0, .w = 640, .h = 360 };
    const under = long_list.placeFor(.{ .x = 20, .y = 20, .w = 200, .h = 28 }, .{ .w = 260, .h = 200 }, window);
    try expectEqual(@as(f32, 48), under.y);
    try expectEqual(@as(f32, 20), under.x);
    const over = long_list.placeFor(.{ .x = 20, .y = 300, .w = 200, .h = 28 }, .{ .w = 260, .h = 200 }, window);
    try expectEqual(@as(f32, 100), over.y);
    // Taller than the window, from a dropdown at its right edge.
    const whole = long_list.placeFor(.{ .x = 600, .y = 180, .w = 40, .h = 28 }, .{ .w = 260, .h = 3000 }, window);
    try expectEqual(dvui.Rect.Natural{ .x = 372, .y = 8, .w = 260, .h = 344 }, whole);
}

test "long list: a dropdown of more than ten opens with a search, and typing leaves what is found under its headings" {
    for ([_]f32{ 1.0, 1.75 }) |scale| {
        var harness = try search_field_tests.openHarness(480, 640, scale);
        defer harness.deinit();
        var body: Body = .{};
        const hand: Hand = .{ .harness = &harness, .body = &body };
        try harness.settle(&body, 4);
        try hand.click(field_tag);
        try expect(hand.shown(long_list.search_tag) != null);
        for (item_tags[2..names.len], 2..) |tag, index| try expectEqual(!headings[index], hand.shown(tag) != null);
        // The invitation is no entry.
        try expect(hand.shown(item_tags[0]) == null);
        const tall = hand.shown(long_list.list_tag).?.h;

        // "Banana" by its name, "Robot" by another word for it.
        try hand.typeText("an");
        for (item_tags[2..names.len], 2..) |tag, index| try expectEqual(index == 3 or index == 15, hand.shown(tag) != null);
        try expect(hand.shown(item_tags[3]).?.y < hand.shown(item_tags[15]).?.y);
        // Two entries and their two headings.
        try expect(hand.shown(long_list.list_tag).?.h < tall);
        try std.testing.expectApproxEqAbs(4 * 28 * scale, hand.shown(long_list.list_tag).?.h, 1);

        try hand.key(.enter);
        try expectEqual(@as(usize, 3), body.choice);
        try expectEqual(@as(usize, 1), body.picks);
        try expect(hand.shown(long_list.search_tag) == null);

        // Open again: no words, and the choice is where the keys are.
        try hand.click(field_tag);
        try expect(hand.shown(item_tags[2]) != null);
        try hand.key(.down);
        try hand.key(.enter);
        try expectEqual(@as(usize, 4), body.choice);
    }
}

test "long list: found by its description, taken with a click" {
    var harness = try search_field_tests.openHarness(480, 640, 1);
    defer harness.deinit();
    var body: Body = .{};
    const hand: Hand = .{ .harness = &harness, .body = &body };
    try harness.settle(&body, 4);
    try hand.click(field_tag);
    try hand.typeText("nail");
    try expect(hand.shown(item_tags[8]) == null);
    try hand.click(item_tags[9]);
    try expectEqual(@as(usize, 9), body.choice);
    try expect(hand.shown(long_list.search_tag) == null);
    // A click outside closes it and changes nothing.
    try hand.click(field_tag);
    try expect(hand.shown(long_list.search_tag) != null);
    try harness.clickAt(&body, 470, 630);
    try harness.settle(&body, 3);
    try expect(hand.shown(long_list.search_tag) == null);
    try expectEqual(@as(usize, 9), body.choice);
}

test "long list: nothing found says so; Esc clears the words, and Esc again closes" {
    var harness = try search_field_tests.openHarness(480, 640, 1);
    defer harness.deinit();
    var body: Body = .{ .choice = 5 };
    const hand: Hand = .{ .harness = &harness, .body = &body };
    try harness.settle(&body, 4);
    try hand.click(field_tag);
    try hand.typeText("zebra");
    try expect(hand.shown(search_field.nothing_tag) != null);
    try hand.key(.enter);
    try expect(hand.shown(long_list.search_tag) != null);
    try hand.key(.escape);
    try expect(hand.shown(search_field.nothing_tag) == null);
    for (item_tags[2..names.len], 2..) |tag, index| try expectEqual(!headings[index], hand.shown(tag) != null);
    // The keyboard is still in the field.
    try hand.typeText("saw");
    try expect(hand.shown(item_tags[10]) != null and hand.shown(item_tags[8]) == null);
    try hand.click(long_list.clear_tag);
    try expect(hand.shown(item_tags[8]) != null);
    try hand.key(.escape);
    try expect(hand.shown(long_list.search_tag) == null);
    try expectEqual(@as(usize, 5), body.choice);
    try expectEqual(@as(usize, 0), body.picks);
}

test "long list: Tab leaves the field for the entries" {
    var harness = try search_field_tests.openHarness(480, 640, 1);
    defer harness.deinit();
    var body: Body = .{};
    const hand: Hand = .{ .harness = &harness, .body = &body };
    try harness.settle(&body, 4);
    try hand.click(field_tag);
    const field = harness.window().subwindows.focused().?.focused_widget_id;
    try expect(field != null);
    try hand.key(.tab);
    try expect(harness.window().subwindows.focused().?.focused_widget_id != field);
    try expect(hand.shown(long_list.search_tag) != null);
}

test "long list: ten entries are a plain dropdown, as before" {
    var harness = try search_field_tests.openHarness(480, 640, 1);
    defer harness.deinit();
    var body: Body = .{ .entries = names[0..10], .info = .{ .headings = headings[0..10] } };
    // Two headings and an entry that is a choice here: eight.
    try expectEqual(@as(usize, 8), long_list.choicesIn(body.entries, &body.info));
    const hand: Hand = .{ .harness = &harness, .body = &body };
    try harness.settle(&body, 4);
    try hand.click(field_tag);
    try expect(hand.shown(long_list.search_tag) == null);
    try hand.click(item_tags[4]);
    try expectEqual(@as(usize, 4), body.choice);
}

/// More entries than have a tag: every entity a field can name.
const Many = struct {
    storage: [900][16]u8 = undefined,
    entries: [900][]const u8 = undefined,

    fn fill(self: *Many) void {
        for (&self.entries, &self.storage, 0..) |*entry, *storage, index| {
            entry.* = std.fmt.bufPrint(storage, "thing {d}", .{index}) catch unreachable;
        }
    }
};

test "long list: nine hundred entries are searched, and only what is in view is drawn" {
    var harness = try search_field_tests.openHarness(480, 640, 1);
    defer harness.deinit();
    const many = try allocator.create(Many);
    defer allocator.destroy(many);
    many.fill();
    var body: Body = .{ .entries = &many.entries, .info = .{}, .choice = 100 };
    const hand: Hand = .{ .harness = &harness, .body = &body };
    try harness.settle(&body, 4);
    try hand.click(field_tag);
    // It opens where the choice is.
    try expect(hand.shown(item_tags[100]) != null);
    try expect(harness.window().tags.get(item_tags[0]) == null);
    try hand.typeText("87");
    try hand.key(.enter);
    // "thing 87" before "thing 187": the list's own order.
    try expectEqual(@as(usize, 87), body.choice);
    try hand.click(field_tag);
    try hand.typeText("thing 877");
    try hand.key(.enter);
    try expectEqual(@as(usize, 877), body.choice);
}

test "long list: it fits a small window, and the row the keys are on is always in view" {
    for ([_]f32{ 1.0, 1.75 }) |scale| {
        var harness = try search_field_tests.openHarness(642, 360, scale);
        defer harness.deinit();
        var body: Body = .{ .lower = 170 };
        const hand: Hand = .{ .harness = &harness, .body = &body };
        try harness.settle(&body, 4);
        try hand.click(field_tag);
        const field = hand.shown(long_list.search_tag) orelse return error.NoSearch;
        const list = hand.shown(long_list.list_tag) orelse return error.NoList;
        try expect(field.y >= 0 and list.y + list.h <= 360 * scale);
        for (0..names.len) |_| {
            try hand.key(.down);
        }
        const last = hand.shown(item_tags[15]) orelse return error.OutOfView;
        try expect(last.y >= list.y - 1 and last.y + last.h <= list.y + list.h + 1);
        // The field stays where it opened while the list gets shorter.
        try hand.typeText("saw");
        try expectEqual(field.y, hand.shown(long_list.search_tag).?.y);
        try hand.key(.enter);
        try expectEqual(@as(usize, 10), body.choice);
    }
}

/// A project's session, without a window.
const Project = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,

    fn open(template: []const u8) !Project {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, template, "proj", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn close(self: *Project) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

test "Add component: what people call a thing finds it first" {
    var project = try Project.open("empty");
    defer project.close();
    const entity = try project.session.world.createNamedEntity("Thing");
    const drawer = try allocator.create(inspect_drawer.InspectDrawer);
    defer allocator.destroy(drawer);
    drawer.* = .{};
    defer drawer.deinit(allocator);
    const count = drawer.fillAddChoicesForTest(project.session, entity);
    const about: drawer_widgets.EntryInfo = .{
        .tooltips = drawer.add_tooltips[0..count],
        .headings = drawer.add_headings[0..count],
        .also = drawer.add_also[0..count],
        .invitation = true,
    };
    const list = listOf(drawer.add_names[0..count], &about);
    var buffer: [list_find.most_grouped]u16 = undefined;
    const cases = [_]struct { words: []const u8, first: []const u8 }{
        .{ .words = "light", .first = "Light" },
        .{ .words = "lamp", .first = "Light" },
        .{ .words = "collision", .first = "Collider" },
        .{ .words = "collis", .first = "Collider" },
        .{ .words = "camera shake", .first = "FollowCamera" },
        .{ .words = "health", .first = "Health" },
        .{ .words = "hp", .first = "Health" },
        .{ .words = "text", .first = "Text" },
        .{ .words = "gun", .first = "Shooter" },
        .{ .words = "follow camera", .first = "FollowCamera" },
        .{ .words = "inventory", .first = "List" },
        .{ .words = "drag and drop", .first = "Draggable" },
        .{ .words = "checkbox", .first = "Toggle" },
        .{ .words = "3d preview", .first = "ModelView" },
        .{ .words = "hide", .first = "ShowWhen" },
        .{ .words = "pathfinding", .first = "NavAgent" },
        .{ .words = "enemy ai", .first = "NavAgent" },
        .{ .words = "guard", .first = "NavAgent" },
        .{ .words = "ladder", .first = "NavLink" },
        .{ .words = "mud", .first = "NavArea" },
        .{ .words = "walkable", .first = "NavMesh" },
        .{ .words = "fire", .first = "Effect" },
        .{ .words = "explosion", .first = "Effect" },
        .{ .words = "smoke", .first = "Effect" },
    };
    for (cases) |case| {
        errdefer std.debug.print("\"{s}\" does not find {s} first\n", .{ case.words, case.first });
        const rows = list_find.grouped(case.words, list, &buffer);
        // The first row is the heading of what follows.
        try expect(rows.len >= 2);
        try expect(list.isHeading(rows[0]));
        try expectEqualStrings(case.first, drawer.add_names[rows[1]]);
    }
}

test "Add component: typed, taken with Enter, in the smallest window" {
    const windows = [_]struct { width: f32, height: f32, scale: f32 }{
        .{ .width = 642, .height = 360, .scale = 1 },
        .{ .width = 1280, .height = 800, .scale = 1.75 },
    };
    for (windows) |window| {
        const editor = try tour_pane_tests.Editor.create("platformer", window.width, window.height, window.scale);
        defer editor.destroy();
        const session = editor.session;
        const ground = session.findEntityByName("Ground") orelse return error.NoGround;
        editor.scene.preview.drawer.state.selectAndOpen(ground);
        editor.scene.preview.drawer.reveal = 1;
        try editor.frames(8);
        const health = session.registry.getMetaByName("Health") orelse return error.NoHealth;
        try expect(!session.world.hasComponentByMeta(ground, health));
        try editor.click(inspect_drawer.add_component_tag);
        const list = editor.physical(long_list.list_tag) orelse return error.NoList;
        try expect(list.y + list.h <= window.height * window.scale);
        try expect(editor.physical(long_list.search_tag).?.y >= 0);
        try editor.typeText("hit points");
        try editor.frames(2);
        try editor.key(.enter);
        try expect(session.world.hasComponentByMeta(ground, health));
        try expect(editor.physical(long_list.search_tag) == null);
        // The list was opened, not a field of the game's: Esc closes it alone.
        try editor.click(inspect_drawer.add_component_tag);
        try editor.typeText("zebra");
        try editor.frames(2);
        try expect(editor.physical(search_field.nothing_tag) != null);
        try editor.key(.escape);
        try expect(editor.physical(search_field.nothing_tag) == null);
        try editor.key(.escape);
        try expect(editor.physical(long_list.search_tag) == null);
        try expect(editor.scene.preview.drawer.state.open);
    }
}
