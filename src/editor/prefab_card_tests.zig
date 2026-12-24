//! The prefab card's words and its listing rule (`prefab_card.zig`). The card
//! itself is driven with a real mouse in `prefab_editor_tests.zig`; here only the
//! search over many overrides.
const std = @import("std");
const dvui = @import("dvui");
const prefab_card = @import("prefab_card.zig");
const search_field = @import("search_field.zig");
const search_field_tests = @import("search_field_tests.zig");
const prefab = @import("../scene/prefab.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "an override reads as Component.field, an added or removed component, or the name" {
    var buffer: [96]u8 = undefined;
    try expectEqualStrings("MeshRenderer.material", prefab_card.markText(&buffer, .{ .component = "MeshRenderer", .field = "material", .kind = .changed }));
    try expectEqualStrings("Spinner (added)", prefab_card.markText(&buffer, .{ .component = "Spinner", .field = "", .kind = .added }));
    try expectEqualStrings("Collider (removed)", prefab_card.markText(&buffer, .{ .component = "Collider", .field = "", .kind = .removed }));
    try expectEqualStrings("Name", prefab_card.markText(&buffer, .{ .component = "", .field = "name", .kind = .renamed }));
    try expectEqualStrings("Matches the prefab", prefab_card.summaryText(&buffer, 0));
    try expectEqualStrings("1 override", prefab_card.summaryText(&buffer, 1));
    try expectEqualStrings("3 overrides", prefab_card.summaryText(&buffer, 3));
}

test "a root's placement is not listed or marked; the same field on a member is" {
    var marks = [_]prefab.Mark{
        .{ .component = "Transform", .field = "position", .kind = .changed },
        .{ .component = "Transform", .field = "scale", .kind = .changed },
        .{ .component = "MeshRenderer", .field = "material", .kind = .changed },
    };
    const info = prefab.Info{ .root = 1, .source = "prefabs/x.json", .local = 0, .marks = &marks };
    try expectEqual(@as(usize, 2), prefab_card.listedCount(&info, true));
    try expectEqual(@as(usize, 3), prefab_card.listedCount(&info, false));
    try expect(!prefab_card.fieldMarked(&info, true, "Transform", "position"));
    try expect(prefab_card.fieldMarked(&info, false, "Transform", "position"));
    try expect(prefab_card.fieldMarked(&info, true, "Transform", "scale"));
    try expect(!prefab_card.fieldMarked(&info, true, "MeshRenderer", "mesh"));
    try expectEqualStrings("prefab.revert.0", prefab_card.revertTag(0));
    try expectEqualStrings("prefab.revert.11", prefab_card.revertTag(11));
}

/// The card alone over twenty overrides: more than it draws at once.
const Body = struct {
    info: prefab.Info,
    search: search_field.Search = .{ .opening = false },
    action: prefab_card.Action = .none,

    pub fn draw(self: *Body) void {
        const column = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both, .padding = dvui.Rect.all(8) });
        defer column.deinit();
        const drawn = prefab_card.draw(&self.info, false, false, &self.search);
        if (drawn.action != .none) self.action = drawn.action;
    }
};

test "prefab_card: an override past the ones drawn is found by typing, and its Revert is that one's" {
    const parts = [_][]const u8{
        "Anvil", "Barrel", "Cart",  "Drum", "Easel", "Flask", "Gate",  "Hammer", "Inkwell", "Jug",
        "Kite",  "Lamp",   "Medal", "Nail", "Oar",   "Plank", "Quill", "Rope",   "Saddle",  "Tent",
    };
    var marks: [parts.len]prefab.Mark = undefined;
    for (parts, &marks) |part, *mark| mark.* = .{ .component = part, .field = "size", .kind = .changed };
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try search_field_tests.openHarness(420, 700, scale);
        defer harness.deinit();
        var body: Body = .{ .info = .{ .root = 1, .source = "prefabs/x.json", .local = 0, .marks = &marks } };
        const hand: search_field_tests.Hand(Body) = .{ .harness = &harness, .body = &body };
        try harness.settle(&body, 4);
        // Twelve of them, and none of the rows after.
        try expect(hand.shown(prefab_card.revertTag(11)) != null);
        try hand.click(prefab_card.search_tag);
        try hand.typeText("saddle");
        try expect(hand.shown(prefab_card.revertTag(0)) != null);
        try expect(hand.shown(prefab_card.revertTag(1)) == null);
        // Enter is not the key for an edit nobody asked for.
        try hand.key(.enter);
        try expect(body.action == .none);
        try hand.click(prefab_card.revertTag(0));
        try expectEqual(@as(usize, 18), body.action.revert);
        // Nothing found says so; the clear button brings all of them back.
        try hand.click(prefab_card.search_tag);
        try hand.typeText(" zebra");
        try expect(hand.shown(search_field.nothing_tag) != null);
        try hand.click(prefab_card.search_clear_tag);
        try expect(hand.shown(search_field.nothing_tag) == null);
        try expect(hand.shown(prefab_card.revertTag(11)) != null);
        // Ten are read at a glance.
        body.info.marks = marks[0..10];
        try harness.settle(&body, 3);
        try expect(hand.shown(prefab_card.search_tag) == null);
    }
}

test {
    _ = @import("prefab_editor_tests.zig");
}
