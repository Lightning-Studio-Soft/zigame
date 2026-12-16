//! `SaveSlots` as DATA: its defaults, its descriptors, and the runtime rows it
//! keeps out of the scene file. What it DOES is `src/ui/save_slots.zig` and,
//! end to end through the ops, `src/ops/save_picker_tests.zig`.
const std = @import("std");
const components = @import("mod.zig");
const ui_common = @import("ui_common.zig");
const serialization = @import("../scene/serialization.zig");

const SaveSlots = components.SaveSlots;
const save_slots_mod = components.save_slots_mod;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "SaveSlots defaults are a working list: newest first, load and delete, asked twice" {
    const slots = SaveSlots{};
    try expectEqual(components.SaveSlotsMode.list, slots.mode);
    try expectEqualStrings("{slot} · {playtime}", slots.getRowText());
    try expectEqualStrings("No saved games", slots.getEmptyText());
    try expectEqualStrings("Delete", slots.getDeleteText());
    try expectEqualStrings("Confirm", slots.getConfirmText());
    try expectEqualStrings("Delete {slot}?", slots.getPromptText());
    try expectEqual(@as(u8, 4), slots.max_rows);
    // 0 is the theme's button height, the convention every widget follows.
    try expectEqual(@as(f32, 0), slots.row_height);
    try expect(slots.visible);
    // Nothing made yet: a screen FILE holds none of the rows.
    try expect(!slots.expanded);
    try expectEqual(@as(usize, 0), slots.shownRows().len);
    try expectEqual(save_slots_mod.no_row, slots.armed);
}

test "SaveSlots is a widget: the shared eight, a reactions table, and every field described" {
    const box = ui_common.boxOf(SaveSlots{});
    try expect(box.visible);
    const fields = save_slots_mod.fields;
    const tail = fields[fields.len - ui_common.common_fields.len ..];
    for (tail, ui_common.common_fields) |actual, expected| try expectEqualStrings(expected.name, actual.name);
    for (components.save_slots_meta.fields) |descriptor| {
        try expect(descriptor.tooltip.len > 0);
        try expect(descriptor.display_name.len > 0);
    }
    try expect(components.save_slots_meta.rowTable("reactions") != null);
    try expectEqualStrings("UI", components.save_slots_meta.category);

    // Every serialised field has a descriptor; the rest is named here on
    // purpose: five string lengths, the reaction count, and the runtime state
    // (expanded, revision, collapsed, shown, shown_count, empty_entity, armed,
    // armed_frames, kept_label, kept_label_len) that must never reach a file
    // or the digest.
    const runtime = 10;
    const lengths = 5 + 1;
    try expectEqual(
        @typeInfo(SaveSlots).@"struct".field_names.len - runtime - lengths - 1,
        fields.len,
    );
    try expectEqual(@as(f64, 1), components.save_slots_meta.field("max_rows").?.min);
    try expectEqual(@as(f64, save_slots_mod.max_rows_limit), components.save_slots_meta.field("max_rows").?.max);
    const mode = components.save_slots_meta.field("mode").?;
    try expectEqual(@as(usize, 2), mode.enum_names.len);
    try expectEqualStrings("list", mode.enum_names[0]);
    try expectEqualStrings("latest", mode.enum_names[1]);
}

test "a SaveSlots round-trips through scene JSON, and its runtime rows do not" {
    var slots = SaveSlots{ .mode = .latest, .max_rows = 3, .gap = 20 };
    slots.setRowText("Continue");
    slots.setEmptyText("");
    // Runtime state a shown screen would have: none of it may be written.
    slots.expanded = true;
    slots.shown_count = 1;
    slots.armed = 0;

    const json = try serialization.componentToJson(allocator, &components.save_slots_meta, @ptrCast(std.mem.asBytes(&slots)));
    defer allocator.free(json);
    try expect(std.mem.indexOf(u8, json, "expanded") == null);
    try expect(std.mem.indexOf(u8, json, "armed") == null);
    try expect(std.mem.indexOf(u8, json, "\"latest\"") != null);

    var back = SaveSlots{};
    var diag: serialization.Diag = .{};
    try serialization.applyComponentJsonText(allocator, &components.save_slots_meta, @ptrCast(std.mem.asBytes(&back)), json, &diag);
    try expectEqual(components.SaveSlotsMode.latest, back.mode);
    try expectEqualStrings("Continue", back.getRowText());
    try expectEqualStrings("", back.getEmptyText());
    try expectEqual(@as(u8, 3), back.max_rows);
    try expect(!back.expanded);

    // Nine rows is not a menu: refused by name.
    try std.testing.expectError(error.InvalidValue, serialization.applyComponentJsonText(
        allocator,
        &components.save_slots_meta,
        @ptrCast(std.mem.asBytes(&back)),
        "{\"max_rows\":9}",
        &diag,
    ));
    try expect(std.mem.indexOf(u8, diag.message(), "SaveSlots.max_rows") != null);
}

test "the span a SaveSlots reserves: its rows once made, its most before" {
    var slots = SaveSlots{ .max_rows = 3 };
    // In the editor (not made yet) it reserves the most it will show…
    try expectEqual(@as(usize, 3), slots.rowSpan());
    // …once made, what it made (the empty line is one row)…
    slots.expanded = true;
    try expectEqual(@as(usize, 1), slots.rowSpan());
    slots.shown_count = 2;
    try expectEqual(@as(usize, 2), slots.rowSpan());
    // …and Continue is always one.
    slots.mode = .latest;
    try expectEqual(@as(usize, 1), slots.rowSpan());
}

test "a generated entity names its row and whether it is the delete" {
    var slots = SaveSlots{ .expanded = true, .shown_count = 2 };
    slots.shown[0] = .{ .container = 10, .load = 11, .delete = 12 };
    slots.shown[1] = .{ .container = 13, .load = 14, .delete = 15 };
    const load = slots.rowOf(14).?;
    try expectEqual(@as(u8, 1), load.index);
    try expect(!load.delete);
    const delete = slots.rowOf(12).?;
    try expectEqual(@as(u8, 0), delete.index);
    try expect(delete.delete);
    try expect(slots.rowOf(99) == null);
    try expect(slots.rowOf(save_slots_mod.null_entity) == null);
}
