//! The doors of the list, opened over the real preview: each opens the place it
//! names, a second time too, and a command opens nothing. Whether the control on
//! it is on screen is `tour_pane_tests.zig`'s ("Show me" of every feature).
const std = @import("std");
const features = @import("../project/features.zig");
const feature_door = @import("feature_door.zig");
const sheet_blur_tests = @import("sheet_blur_tests.zig");

const Door = features.Door;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "feature_doors: two doors are the same only when they open the same thing" {
    const page: Door = .{ .settings = .{ .page = "art_tools", .row = "tripo" } };
    try expect(feature_door.same(page, .{ .settings = .{ .page = "art_tools", .row = "tripo" } }));
    try expect(!feature_door.same(page, .{ .settings = .{ .page = "art_tools", .row = "blender" } }));
    try expect(!feature_door.same(page, .{ .sheet = "settings" }));
    try expect(feature_door.same(.{ .sheet = "sound" }, .{ .sheet = "sound" }));
    try expect(!feature_door.same(.{ .sheet = "sound" }, .{ .sheet = "style" }));
    try expect(feature_door.same(.none, .none));
}

test "feature_doors: every door of the list opens its place, and a command opens nothing" {
    const editor = try sheet_blur_tests.Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    const preview = &editor.scene.preview;
    editor.scene.live_preview = false;
    try editor.frames(4);
    for (features.all) |*feature| {
        errdefer std.debug.print("the door of \"{s}\"\n", .{feature.key});
        const door = feature.opens;
        preview.closeSheets();
        try editor.frames(1);
        try expect(!feature_door.isOpen(door, preview));
        feature_door.open(door, preview, false);
        switch (door) {
            .none, .command => {
                try expectEqual(@as(?feature_door.Sheet, null), feature_door.sheetOf(door));
                try expect(!preview.sheetOpen());
            },
            .sheet, .settings => {
                try expectEqual(feature_door.sheetOf(door).?, preview.openedSheet().?);
                try expect(feature_door.isOpen(door, preview));
                // Open already: it stays as it is.
                feature_door.open(door, preview, false);
                try expect(feature_door.isOpen(door, preview));
            },
        }
        try editor.frames(1);
    }
}

test "feature_doors: Tripo is connected once its key is set, and nothing else counts as that" {
    const editor = try sheet_blur_tests.Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    const preview = &editor.scene.preview;
    editor.scene.live_preview = false;
    try editor.frames(2);
    const tripo = features.find("tripo").?.opens;
    feature_door.open(tripo, preview, false);
    try editor.frames(2);
    try expect(!feature_door.isConnected(tripo, preview));
    preview.settings_sheet.tripo_page.state = .set;
    try expect(feature_door.isConnected(tripo, preview));
    try expect(!feature_door.isConnected(features.find("blender").?.opens, preview));
    try expect(!feature_door.isConnected(.{ .sheet = "sound" }, preview));
}
