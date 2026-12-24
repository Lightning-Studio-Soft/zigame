const std = @import("std");
const context_menu = @import("context_menu.zig");
const event_bus = @import("event_bus.zig");

test "components.context_menu: an option is called by its value, or by its words when it has none" {
    var menu = context_menu.ContextMenu{};
    try std.testing.expect(menu.add(.of("Sell for {item.price}", "sell", "{item.price} > 0")));
    try std.testing.expect(menu.add(.of("Drop", "", "")));
    try std.testing.expectEqual(@as(usize, 2), menu.getOptions().len);
    try std.testing.expectEqualStrings("sell", menu.getOptions()[0].getValue());
    try std.testing.expectEqualStrings("{item.price} > 0", menu.getOptions()[0].getWhen());
    try std.testing.expectEqualStrings("Drop", menu.getOptions()[1].getValue());
    try std.testing.expectEqual(context_menu.Effect.show, menu.getOptions()[1].effect);
    // It is full at its limit, and says so.
    while (menu.option_count < context_menu.max_options) try std.testing.expect(menu.add(.of("More", "", "")));
    try std.testing.expect(!menu.add(.of("Too many", "", "")));
    for (context_menu.fields) |field| try std.testing.expect(field.tooltip.len > 20);
}

test "components.context_menu: what a menu, a link and a question say is heard by what is round them, a click is not" {
    for ([_]event_bus.Kind{ .link, .menu, .yes, .no }) |kind| {
        try std.testing.expect(kind.isHeardAround());
        try std.testing.expect(std.mem.startsWith(u8, kind.screenEventName().?, "ui_"));
    }
    try std.testing.expect(!event_bus.Kind.click.isHeardAround());
    try std.testing.expectEqual(null, event_bus.Kind.timer.screenEventName());
}
