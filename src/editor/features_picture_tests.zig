//! **The recorded picture of "What zigame can do"** (`tests/ui/features_sheet@1.75.png`):
//! its rows are the text of `project/features.zig`, so a row that says something else
//! changes it. In a file of its own, for `tools/ci/plan.sh` runs it with every change
//! to that file, and the sheet's other tests take minutes.
const std = @import("std");
const features = @import("../project/features.zig");
const features_sheet = @import("features_sheet.zig");
const title_bar = @import("title_bar.zig");
const ui_dump = @import("ui_dump.zig");
const reference_picture = @import("../gpu/reference_picture.zig");
const openSheet = @import("features_sheet_tests.zig").openSheet;
const wantsPictures = @import("tour_pane_tests.zig").wantsPictures;

const allocator = std.testing.allocator;

test "features_sheet: looks like its recorded picture" {
    // The game of a run for pictures shows through the sheet's glass.
    if (wantsPictures()) return error.SkipZigTest;
    // The sheet is as tall as the room under the title bar, which is taller on a
    // Mac: the window is too, so that one picture stands for every system.
    const room = 684;
    const editor = try openSheet(1280, room + title_bar.height, 1.75);
    defer editor.destroy();
    editor.harness.drawn = true;
    editor.scene.preview.features_sheet.reach(features.find("tripo").?);
    try editor.frames(ui_dump.Run.settle_frames);
    const full = try editor.harness.readback(allocator);
    defer allocator.free(full);
    const sheet = editor.physical(features_sheet.sheet_tag) orelse return error.SheetNotOnScreen;
    var image = try ui_dump.crop(allocator, full, editor.harness.width, editor.harness.height, .{ .x = sheet.x, .y = sheet.y, .w = sheet.w, .h = sheet.h });
    defer image.deinit(allocator);
    try reference_picture.expect(.ui, "features_sheet@1.75", image.picture());
}
