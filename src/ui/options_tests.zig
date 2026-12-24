//! What a drop-down has to choose from: `options.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const data = @import("data.zig");
const options = @import("options.zig");
const words = @import("words.zig");

const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Options = options.Options;

test "ui.options: written options are found by what they stand for" {
    var dropdown = components.Dropdown{};
    _ = dropdown.add(.of("Low", "1"));
    _ = dropdown.add(.of("High", "2"));
    _ = dropdown.add(.of("Ultra", ""));
    const given = Options.of(&dropdown, null);
    var buffer: [words.value_room]u8 = undefined;
    try expectEqual(@as(usize, 3), given.count());
    try expectEqualStrings("High", given.labelAt(1, &.{}, &buffer));
    try expectEqualStrings("2", given.valueAt(1, &.{}, &buffer));
    // One that says no value stands for its label, and one with a blank for nothing.
    try expectEqualStrings("Ultra", given.valueAt(2, &.{}, &buffer));
    var kinds = components.Dropdown{};
    _ = kinds.add(.of("Everything", " "));
    try expectEqualStrings(" ", Options.of(&kinds, null).valueAt(0, &.{}, &buffer));
    try expectEqual(@as(?usize, 0), Options.of(&kinds, null).find(.{ .text = " " }, &.{}));
    try expectEqual(@as(?usize, 1), given.find(.{ .number = 2 }, &.{}));
    try expectEqual(@as(?usize, 2), given.find(.{ .text = "Ultra" }, &.{}));
    try expectEqual(@as(?usize, null), given.find(.{ .text = "Medium" }, &.{}));
    try expectEqual(@as(?usize, null), given.find(.none, &.{}));
    // Past the last there is nothing to say, and nothing is read there.
    try expectEqualStrings("", given.valueAt(3, &.{}, &buffer));
    try expectEqualStrings("", given.labelAt(99, &.{}, &buffer));
}

test "ui.options: a table's rows are the options, by the lines the widget says" {
    var store = data.Store.init(allocator);
    defer store.deinit();
    const set = try store.open("heroes");
    try set.replace(&.{
        &.{ .{ .name = "id", .value = .{ .text = "ada" } }, .{ .name = "name", .value = .{ .text = "Ada" } }, .{ .name = "level", .value = .{ .number = 60 } } },
        &.{ .{ .name = "id", .value = .{ .text = "bo" } }, .{ .name = "name", .value = .{ .text = "Bo" } }, .{ .name = "level", .value = .{ .number = 12 } } },
    });
    var dropdown = components.Dropdown{};
    components.ui_common.setString(&dropdown.items, &dropdown.items_len, "heroes");
    components.ui_common.setString(&dropdown.item_label, &dropdown.item_label_len, "{item.name} ({item.level})");
    // Options written beside a table are not mixed into it.
    _ = dropdown.add(.of("Nobody", "none"));
    const given = Options.of(&dropdown, &store);
    var buffer: [words.value_room]u8 = undefined;
    try expectEqual(@as(usize, 2), given.count());
    try expectEqualStrings("Bo (12)", given.labelAt(1, &.{}, &buffer));
    try expectEqualStrings("bo", given.valueAt(1, &.{}, &buffer));
    try expectEqual(@as(?usize, 0), given.find(.{ .text = "ada" }, &.{}));
}

test "ui.options: a table that is not there yet is an empty list" {
    var store = data.Store.init(allocator);
    defer store.deinit();
    var dropdown = components.Dropdown{};
    components.ui_common.setString(&dropdown.items, &dropdown.items_len, "heroes");
    _ = dropdown.add(.of("Nobody", "none"));
    try expectEqual(@as(usize, 0), Options.of(&dropdown, &store).count());
    try expectEqual(@as(usize, 0), Options.of(&dropdown, null).count());
    try expectEqual(@as(?usize, null), Options.of(&dropdown, &store).find(.{ .text = "none" }, &.{}));
}
