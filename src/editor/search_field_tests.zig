//! `search_field.zig`: what every list of the editor does with the words typed
//! over it, on a plain list of names. The sheets' own tests are in
//! `searchable_lists_tests.zig`.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const keyboard_focus = @import("keyboard_focus.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A real mouse and a real keyboard over `body`, a frame at a time.
pub fn Hand(comptime Drawn: type) type {
    return struct {
        const Self = @This();

        harness: *harness_mod.Harness,
        body: *Drawn,

        pub fn key(self: Self, code: dvui.enums.Key) !void {
            try self.harness.open();
            try self.harness.pressKey(code);
            self.body.draw();
            try self.harness.close();
            try self.harness.settle(self.body, 3);
        }

        pub fn typeText(self: Self, words: []const u8) !void {
            try self.harness.open();
            try self.harness.typeText(words);
            self.body.draw();
            try self.harness.close();
            try self.harness.settle(self.body, 3);
        }

        pub fn click(self: Self, name: []const u8) !void {
            const at = (self.shown(name) orelse {
                std.debug.print("no \"{s}\" on screen to click\n", .{name});
                return error.TagNotFound;
            }).center();
            try self.harness.clickAt(self.body, at.x, at.y);
            try self.harness.settle(self.body, 3);
        }

        /// Where `name` is on screen, in physical pixels; null when it is not.
        pub fn shown(self: Self, name: []const u8) ?dvui.Rect.Physical {
            const found = self.harness.window().tags.get(name) orelse return null;
            return if (found.visible) found.rect else null;
        }
    };
}

pub fn openHarness(width: f32, height: f32, scale: f32) !harness_mod.Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(width * scale)), @intFromFloat(@round(height * scale)));
    harness.scale = scale;
    return harness;
}

const names = [_][]const u8{
    "apple", "banana",  "cherry", "damson", "elder", "fig",    "grape",  "hazel",
    "iris",  "juniper", "kiwi",   "lemon",  "mango", "nutmeg", "orange", "pineapple",
};
const row_tags = blk: {
    var out: [names.len][]const u8 = undefined;
    for (&out, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("row-{d}", .{index});
    break :blk out;
};
const search_tag = "names.search";
const clear_tag = "names.search.clear";

fn entryOf(name: *const []const u8) list_find.Entry {
    return .{ .name = name.* };
}

/// A list as a sheet draws one: Esc, the field, what is left, the line that says
/// nothing is.
const Body = struct {
    search: search_field.Search = .{},
    total: usize = names.len,
    taken: ?usize = null,
    closed: bool = false,

    pub fn draw(self: *Body) void {
        if (self.closed) return;
        if (self.search.escaped()) {
            self.search.reset();
            self.closed = true;
            return;
        }
        const column = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
        defer column.deinit();
        self.search.draw(@src(), self.total, .{ .tag = search_tag, .clear_tag = clear_tag });
        const scroll = ds.scrollArea(@src()).expand(.both).draw();
        defer scroll.deinit();
        var left = list_find.order(self.search.text(), []const u8, names[0..self.total], entryOf);
        const entered = self.search.settle(left.count());
        var position: usize = 0;
        while (left.next()) |index| : (position += 1) {
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .id_extra = index,
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = 28 },
                .tag = row_tags[index],
            });
            defer row.deinit();
            self.search.mark(position, row.data());
            dvui.labelNoFmt(@src(), names[index], .{}, .{});
            if (entered == position or dvui.clicked(row.data(), .{})) self.taken = index;
        }
        if (position == 0) search_field.nothing(@src(), "fruit", self.search.text());
    }
};

test "search field: a step goes to the first row or the last, and stops at both ends" {
    try expectEqual(@as(?usize, null), search_field.step(null, 0, 5));
    try expectEqual(@as(?usize, 0), search_field.step(null, 1, 5));
    try expectEqual(@as(?usize, 1), search_field.step(null, 2, 5));
    try expectEqual(@as(?usize, 4), search_field.step(null, -1, 5));
    try expectEqual(@as(?usize, 3), search_field.step(2, 1, 5));
    try expectEqual(@as(?usize, 4), search_field.step(3, 9, 5));
    try expectEqual(@as(?usize, 0), search_field.step(3, -9, 5));
    // The list got shorter under it.
    try expectEqual(@as(?usize, 1), search_field.step(7, 0, 2));
    try expectEqual(@as(?usize, null), search_field.step(3, 1, 0));
}

test "search field: the list opens with the keyboard in it, and typing leaves what is found" {
    for ([_]f32{ 1.0, 1.75 }) |scale| {
        var harness = try openHarness(420, 640, scale);
        defer harness.deinit();
        var body: Body = .{};
        const hand: Hand(Body) = .{ .harness = &harness, .body = &body };
        try harness.settle(&body, 4);
        try expect(hand.shown(search_tag) != null);
        try expect(hand.shown(clear_tag) == null);
        try hand.typeText("apple");
        // The name that starts with it, then the one that holds it, and no other.
        const first = hand.shown(row_tags[0]) orelse return error.NotFound;
        const second = hand.shown(row_tags[15]) orelse return error.NotFound;
        try expect(first.y < second.y);
        for (row_tags[1..15]) |tag| try expect(hand.shown(tag) == null);
        // Its height is the one a sheet counts with (`search_field.height`).
        const field = hand.shown(search_tag).?;
        try std.testing.expectApproxEqAbs(36 * scale, field.h, 0.5);
        // The keyboard's ring goes round the whole field, with its glyph and its
        // button, not round the words in it.
        const window = harness.window();
        const panel = window.subwindows.focused().?;
        const ring = keyboard_focus.ringRect(window.tab_index.items, panel.id, panel.focused_widget_id.?) orelse return error.NotFound;
        try std.testing.expectApproxEqAbs(field.x, ring.x, 0.5);
        try std.testing.expectApproxEqAbs(field.w, ring.w, 0.5);
        try std.testing.expectApproxEqAbs(28 * scale, ring.h, 0.5);

        // The button brings it all back, and the keyboard stays.
        try hand.click(clear_tag);
        for (row_tags) |tag| try expect(harness.window().tags.get(tag) != null);
        try hand.typeText("kiw");
        try expectEqualStrings("kiw", body.search.text());
        try expect(body.taken == null);
    }
}

test "search field: Enter takes the row the keys are on, and a click takes any" {
    var harness = try openHarness(420, 640, 1);
    defer harness.deinit();
    var body: Body = .{};
    const hand: Hand(Body) = .{ .harness = &harness, .body = &body };
    try harness.settle(&body, 4);
    // Nobody pointed at a row yet.
    try hand.key(.enter);
    try expectEqual(@as(?usize, null), body.taken);
    try hand.key(.down);
    try hand.key(.down);
    try hand.key(.enter);
    try expectEqual(@as(?usize, 1), body.taken);
    try hand.key(.up);
    try hand.key(.up);
    try hand.key(.enter);
    try expectEqual(@as(?usize, 0), body.taken);

    try hand.typeText("an");
    // banana, mango, orange: the first of them, then the next.
    try hand.key(.enter);
    try expectEqual(@as(?usize, 1), body.taken);
    try hand.key(.down);
    try hand.key(.enter);
    try expectEqual(@as(?usize, 12), body.taken);
    try hand.click(row_tags[14]);
    try expectEqual(@as(?usize, 14), body.taken);
}

test "search field: the row the keys are on is always in view" {
    for ([_]f32{ 1.0, 1.75 }) |scale| {
        // Room for five rows.
        var harness = try openHarness(420, 180, scale);
        defer harness.deinit();
        var body: Body = .{};
        const hand: Hand(Body) = .{ .harness = &harness, .body = &body };
        try harness.settle(&body, 4);
        const under = hand.shown(search_tag).?;
        for (0..2 * names.len) |press| {
            try hand.key(if (press < names.len) .down else .up);
            const at = body.search.at orelse return error.NoRow;
            const row = hand.shown(row_tags[at]) orelse {
                std.debug.print("row {d} is out of view after {d} presses\n", .{ at, press + 1 });
                return error.OutOfView;
            };
            try expect(row.y >= under.y + under.h - 1);
            try expect(row.y + row.h <= 180 * scale + 1);
        }
        try expectEqual(@as(?usize, 0), body.search.at);
    }
}

test "search field: nothing found says so, Esc brings it all back, and Esc again closes" {
    var harness = try openHarness(420, 640, 1);
    defer harness.deinit();
    var body: Body = .{};
    const hand: Hand(Body) = .{ .harness = &harness, .body = &body };
    try harness.settle(&body, 4);
    try hand.typeText("wrench");
    try expect(hand.shown(search_field.nothing_tag) != null);
    try hand.key(.enter);
    try expectEqual(@as(?usize, null), body.taken);
    try hand.key(.escape);
    try expect(!body.closed);
    try expect(hand.shown(search_field.nothing_tag) == null);
    try expect(hand.shown(row_tags[0]) != null);
    // The words are gone and the keyboard is still there.
    try hand.typeText("fig");
    try expectEqualStrings("fig", body.search.text());
    try hand.key(.escape);
    try hand.key(.escape);
    try expect(body.closed);
}

test "search field: a list of ten entries has none, and one of eleven has" {
    var harness = try openHarness(420, 640, 1);
    defer harness.deinit();
    var body: Body = .{ .total = 10 };
    const hand: Hand(Body) = .{ .harness = &harness, .body = &body };
    try harness.settle(&body, 4);
    try expect(hand.shown(search_tag) == null);
    try expect(hand.shown(row_tags[0]) != null);
    // It grows while it is open: the field comes without taking the keyboard.
    body.total = 11;
    try harness.settle(&body, 4);
    try expect(hand.shown(search_tag) != null);
    try hand.typeText("fig");
    try expectEqualStrings("", body.search.text());
    try hand.click(search_tag);
    try hand.typeText("fig");
    try expectEqualStrings("fig", body.search.text());
    // And shrinks: the words go with the field.
    body.total = 9;
    try harness.settle(&body, 3);
    try expect(hand.shown(search_tag) == null);
    try expect(hand.shown(row_tags[0]) != null);
}

/// The chat's sheet and the preview's, both up and both without an entry left.
const TwoEmptyLists = struct {
    pub fn draw(_: *TwoEmptyLists) void {
        const column = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
        defer column.deinit();
        search_field.nothing(@src(), "checkpoint", "wrench");
        search_field.nothing(@src(), "key", "wrench");
    }
};

// dvui outlines a second widget of one tag in red and logs an error, and a test
// that logs one fails.
test "search field: two lists in one window can both say that nothing is left" {
    var harness = try openHarness(420, 640, 1);
    defer harness.deinit();
    var body: TwoEmptyLists = .{};
    const hand: Hand(TwoEmptyLists) = .{ .harness = &harness, .body = &body };
    try harness.settle(&body, 4);
    try expect(hand.shown(search_field.nothing_tag) != null);
}
