//! What `zigame screen <dir> check` prints: what is wrong with a game's screens, file by
//! file, and what to write instead (docs/UI.md -> "Checking every screen").
const std = @import("std");
const api = @import("../ops/api.zig");

const Writer = std.Io.Writer;

/// A heading with what was looked at, a line and an arrow for each fault, and the count.
pub fn write(checked: api.ScreenCheck, out: *Writer) Writer.Error!void {
    if (checked.screens.len == 0) return out.writeAll("no screens: this project has no ui/*.json\n");
    try out.print("{d} screen{s} at ", .{ checked.screens.len, if (checked.screens.len == 1) "" else "s" });
    for (checked.sizes, 0..) |size, index| try out.print("{s}{d}x{d}", .{ if (index == 0) "" else ", ", size[0], size[1] });
    try out.writeAll(" in ");
    for (checked.languages, 0..) |language, index| try out.print("{s}{s}", .{ if (index == 0) "" else ", ", language });
    try out.writeAll("\n");
    var file: []const u8 = "";
    for (checked.faults) |fault| {
        if (!std.mem.eql(u8, fault.file, file)) try out.print("\n{s}\n", .{fault.file});
        file = fault.file;
        try out.print("  {s:<9}{s}", .{ fault.severity, fault.widget });
        if (fault.others != 0) try out.print(" and {d} more", .{fault.others});
        try out.print(": {s}", .{fault.message});
        if (fault.where.len != 0) try out.print(" ({s})", .{fault.where});
        try out.print("\n           -> {s}\n", .{fault.fix});
    }
    if (checked.notes.len != 0) try out.writeAll("\n");
    for (checked.notes) |note| try out.print("note: {s}\n", .{note});
    if (checked.faults.len != 0) try out.writeAll("\n");
    const errors = errorsIn(checked);
    try out.print("{s}: {d} error(s), {d} warning(s)\n", .{ if (errors == 0) "ok" else "failed", errors, checked.faults.len - errors });
}

/// How many of its faults are errors: the command fails for one, and not for a warning.
pub fn errorsIn(checked: api.ScreenCheck) usize {
    var count: usize = 0;
    for (checked.faults) |fault| count += @intFromBool(std.mem.eql(u8, fault.severity, "error"));
    return count;
}

test "cli.screen_check: each file's faults stand under it, with where they are and what to write" {
    var faults = [_]api.ScreenFault{
        .{ .rule = "clipped", .severity = "error", .screen = "shop", .file = "ui/shop.json", .widget = "Buy", .message = "\"Kaufen\" is 90 px wide and has 60", .fix = "in its Button: \"width_mode\": \"fit\"", .where = "in de at 800x600" },
        .{ .rule = "contrast", .severity = "warning", .screen = "shop", .file = "ui/shop.json", .widget = "Hint", .others = 2, .message = "its words do not stand out", .fix = "in its Text: \"color\": \"text\"" },
        .{ .rule = "pad", .severity = "error", .screen = "map", .file = "ui/map.json", .widget = "Home", .message = "no direction leads to it", .fix = "one Panel around it and Zoom" },
    };
    const checked = api.ScreenCheck{
        .screens = &.{ "shop", "map" },
        .sizes = &.{ .{ 800, 600 }, .{ 1920, 1080 } },
        .languages = &.{ "en", "de" },
        .faults = &faults,
        .notes = &.{"shop: Goods had no rows"},
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(checked, &out.writer);
    try std.testing.expectEqualStrings(
        \\2 screens at 800x600, 1920x1080 in en, de
        \\
        \\ui/shop.json
        \\  error    Buy: "Kaufen" is 90 px wide and has 60 (in de at 800x600)
        \\           -> in its Button: "width_mode": "fit"
        \\  warning  Hint and 2 more: its words do not stand out
        \\           -> in its Text: "color": "text"
        \\
        \\ui/map.json
        \\  error    Home: no direction leads to it
        \\           -> one Panel around it and Zoom
        \\
        \\note: shop: Goods had no rows
        \\
        \\failed: 2 error(s), 1 warning(s)
        \\
    , out.written());
    try std.testing.expectEqual(@as(usize, 2), errorsIn(checked));

    out.clearRetainingCapacity();
    try write(.{ .screens = &.{"map"}, .sizes = &.{.{ 800, 600 }}, .languages = &.{"en"} }, &out.writer);
    try std.testing.expectEqualStrings("1 screen at 800x600 in en\nok: 0 error(s), 0 warning(s)\n", out.written());

    out.clearRetainingCapacity();
    try write(.{}, &out.writer);
    try std.testing.expectEqualStrings("no screens: this project has no ui/*.json\n", out.written());
}
