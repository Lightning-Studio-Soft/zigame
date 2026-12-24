//! The prefab card's words and its listing rule (`prefab_card.zig`). The card
//! itself is driven with a real mouse in `prefab_editor_tests.zig`.
const std = @import("std");
const prefab_card = @import("prefab_card.zig");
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

test {
    _ = @import("prefab_editor_tests.zig");
}
