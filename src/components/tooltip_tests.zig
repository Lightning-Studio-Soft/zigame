const std = @import("std");
const tooltip = @import("tooltip.zig");

test "components.tooltip: it begins with a short wait, room on any side, and the theme's own style" {
    var made = tooltip.Tooltip{};
    try std.testing.expectEqualStrings("tooltip", made.getStyle());
    try std.testing.expectEqual(tooltip.Side.auto, made.side);
    try std.testing.expect(made.delay > 0 and made.pin);
    made.setText("[b]{item.name}[/b]");
    made.setTemplate("ItemTip");
    try std.testing.expectEqualStrings("[b]{item.name}[/b]", made.getText());
    try std.testing.expectEqualStrings("ItemTip", made.getTemplate());
    // Everything an author sets has a tooltip of its own.
    for (tooltip.fields) |field| try std.testing.expect(field.tooltip.len > 20);
}
