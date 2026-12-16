//! A `Credits` widget with no Session: the lines it becomes from the records
//! of `credits.json` (docs/UI.md -> "Credits").
const std = @import("std");
const credits_rows = @import("credits_rows.zig");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");

const World = world_mod.World;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const records = [_]credits_rows.Record{
    .{ .title = "Platformer Kit", .author = "Kenney", .license = "CC0 1.0 Universal" },
    .{ .title = "Fox", .author = "PixelMannen", .license = "CC-BY-4.0", .attribution = "\"Fox\" by PixelMannen and tomkranis, CC BY 4.0" },
    .{ .title = "theme.ogg" },
};

test "a line is the record's attribution when it has one, else title, author and licence" {
    var buffer: [192]u8 = undefined;
    try expectEqualStrings("Platformer Kit by Kenney (CC0 1.0 Universal)", credits_rows.format("{credit}", records[0], &buffer));
    try expectEqualStrings("\"Fox\" by PixelMannen and tomkranis, CC BY 4.0", credits_rows.format("{credit}", records[1], &buffer));
    try expectEqualStrings("theme.ogg", credits_rows.format("{credit}", records[2], &buffer));
    try expectEqualStrings("Fox / PixelMannen / CC-BY-4.0 / {other}", credits_rows.format("{title} / {author} / {license} / {other}", records[1], &buffer));
}

test "one line per record, stacked from the widget's top, and the empty line when there is none" {
    var world = World.init(allocator);
    defer world.deinit();
    const root = try world.createNamedEntity("Screen");
    var screen = components.Screen{};
    screen.setName("credits");
    try world.setComponent(root, components.Screen, screen);
    const list = try world.createNamedEntity("List");
    try world.setParent(list, root);
    try world.setComponent(list, components.Credits, .{});
    var empty_widget = components.Credits{};
    empty_widget.empty_text_len = @intCast("Nothing to credit".len);
    @memcpy(empty_widget.empty_text[0.."Nothing to credit".len], "Nothing to credit");
    const empty = try world.createNamedEntity("Empty");
    try world.setParent(empty, root);
    try world.setComponent(empty, components.Credits, empty_widget);

    try expect(credits_rows.needsBuild(&world));
    try credits_rows.build(&world, &records, null);
    try expect(!credits_rows.needsBuild(&world));
    const lines = world.getChildren(list).?;
    try expectEqual(@as(usize, 3), lines.len);
    try expectEqualStrings("Platformer Kit by Kenney (CC0 1.0 Universal)", world.getComponent(lines[0], components.Text).?.getTemplate());

    // The other widget had its own empty line only because it was built with
    // records too: build again with none for a widget not yet made.
    var fresh = World.init(allocator);
    defer fresh.deinit();
    const lone = try fresh.createNamedEntity("Empty");
    try fresh.setComponent(lone, components.Credits, empty_widget);
    try credits_rows.build(&fresh, &.{}, null);
    const said = fresh.getChildren(lone).?;
    try expectEqual(@as(usize, 1), said.len);
    try expectEqualStrings("Nothing to credit", fresh.getComponent(said[0], components.Text).?.getTemplate());

    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    const theme = theme_mod.default();
    try layout.layout(allocator, &world, .{ .width = 1280, .height = 720, .theme = &theme, .measure = layout.syntheticMeasure() }, &nodes);
    var last_y: f32 = -1;
    var texts: usize = 0;
    for (nodes.items) |node| {
        if (node.kind != .text) continue;
        if (node.parent == null) continue;
        if (nodes.items[node.parent.?].entity != list) continue;
        texts += 1;
        try expect(node.rect.y > last_y);
        last_y = node.rect.y;
    }
    try expectEqual(@as(usize, 3), texts);
}
