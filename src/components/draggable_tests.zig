const std = @import("std");
const draggable = @import("draggable.zig");
const drop_slot = @import("drop_slot.zig");
const event_bus = @import("event_bus.zig");
const theme = @import("../ui/theme.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "components.draggable: a slot knows which values stay at its place, by their whole names" {
    var slot = drop_slot.DropSlot{};
    try expectEqual(drop_slot.Does.swap, slot.does);
    try expect(!slot.stays("place"));
    slot.setKeeps("place, key");
    try expect(slot.stays("place"));
    try expect(slot.stays("key"));
    try expect(!slot.stays("keys"));
    try expect(!slot.stays("pla"));
    try expect(!slot.stays(""));
    for (drop_slot.fields) |field| try expect(field.tooltip.len > 20);
    for (draggable.fields) |field| try expect(field.tooltip.len > 20);
}

test "components.draggable: what is dragged and dropped is heard by what is round it, and by scripts" {
    for ([_]event_bus.Kind{ .drag, .drop, .refuse, .discard }) |kind| {
        try expect(kind.isHeardAround());
        try expect(std.mem.startsWith(u8, kind.screenEventName().?, "ui_"));
    }
}

test "components.draggable: a theme can say how a slot looks that takes the thing, and one that refuses it" {
    const read = try theme.fromJson(
        \\{"styles":{"cell":{"color":"#101010","takes":{"border_color":"#40ff40"},"refuses":{"color":"#401010"}}}}
    );
    try expect(read.styleIn("cell", .takes) != null);
    try expect(read.styleIn("cell", .refuses) != null);
    try expectEqual(null, read.styleIn("cell", .pressed));
}
