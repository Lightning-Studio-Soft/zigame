const std = @import("std");
const ui_common = @import("ui_common.zig");
const window = @import("window.zig");

test "components.window: one that says nothing moves by its title, closes and is remembered" {
    var made = window.Window{};
    try std.testing.expect(made.moves and made.closes and made.keeps);
    try std.testing.expect(!made.resizes and !made.locks);
    try std.testing.expectEqualStrings("", made.getTitle());
    try std.testing.expectEqualStrings("window", made.getStyle());
    made.setTitle("@bag.title");
    made.setHandle("Heading");
    try std.testing.expectEqualStrings("@bag.title", made.getTitle());
    try std.testing.expectEqualStrings("Heading", made.getHandle());
    for (window.fields) |field| try std.testing.expect(field.tooltip.len > 20);
    try std.testing.expect(made.getStyle().len <= ui_common.max_style_len);
}
