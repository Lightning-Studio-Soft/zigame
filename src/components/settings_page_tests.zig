const std = @import("std");
const testing = std.testing;
const settings_page = @import("settings_page.zig");
const ui_common = @import("ui_common.zig");

const Page = settings_page.Page;
const SettingsPage = settings_page.SettingsPage;

test "a page lists the pages it names in their order, and every one when it names none" {
    var page: SettingsPage = .{};
    var buffer: [settings_page.page_count]Page = undefined;
    try testing.expectEqualSlices(Page, std.enums.values(Page), page.listed(&buffer));
    ui_common.setString(&page.pages, &page.pages_len, "looking, keyboard,looking");
    try testing.expectEqualSlices(Page, &.{ .looking, .keyboard }, page.listed(&buffer));
    try testing.expect(page.unknownPage() == null);
    ui_common.setString(&page.pages, &page.pages_len, "keyboard,sound");
    try testing.expectEqualSlices(Page, &.{.keyboard}, page.listed(&buffer));
    try testing.expectEqualStrings("sound", page.unknownPage().?);
    // Nothing it names is a page: it has them all rather than none.
    ui_common.setString(&page.pages, &page.pages_len, "sound");
    try testing.expectEqual(settings_page.page_count, page.listed(&buffer).len);
}

test "a page holds as many rows as it has room for" {
    var page: SettingsPage = .{};
    try testing.expectEqual(@as(usize, 11), page.rowSpan());
    page.rows = 0;
    try testing.expectEqual(@as(usize, 1), page.inView());
    page.rows = 200;
    try testing.expectEqual(settings_page.max_rows, page.inView());
}
