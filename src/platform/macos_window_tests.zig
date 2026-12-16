//! `macos_window.zig` where there is no AppKit to ask: off a Mac every call does
//! nothing and measures nothing. What AppKit really does with the window is the
//! Mac's live check.
const std = @import("std");
const macos_window = @import("macos_window.zig");

test "off a Mac every call is a no-op and nothing is measured" {
    if (macos_window.available) return error.SkipZigTest;
    var nothing: u8 = 0;
    macos_window.adoptTitleBar(&nothing);
    var keeper: macos_window.Keeper = .{};
    macos_window.keepTitleBar(&nothing, &keeper);
    try std.testing.expect(keeper.remembered == null);
    macos_window.setButtonsHidden(&nothing, true);
    try std.testing.expect(macos_window.buttons(&nothing) == null);
}

test "a frame is remembered once the window has stood still at it, and a moving one never is" {
    // What `keepTitleBar` gives the window back after SDL's style reset must
    // be a frame a person left it at: not one of the animation's on the way
    // into or out of full screen, and not the shrunken one right after the
    // reset (720 -> 688 -> 656 over two trips, before this).
    const Keeper = macos_window.Keeper;
    var keeper: Keeper = .{};
    const home: macos_window.Frame = .{ .x = 215, .y = 221, .width = 1280, .height = 720 };

    // Not on sight: one frame short of standing still, nothing is kept.
    for (0..Keeper.steady_frames - 1) |_| keeper.note(home);
    try std.testing.expect(keeper.remembered == null);
    keeper.note(home);
    try std.testing.expectEqual(@as(f64, 720), keeper.remembered.?.height);

    // An animation: a different frame every call, for a long time. The
    // remembered one does not move.
    for (0..200) |step| {
        const grown: f64 = @floatFromInt(step);
        keeper.note(.{ .x = 215 - grown, .y = 221 - grown, .width = 1280 + 2 * grown, .height = 720 + grown });
    }
    try std.testing.expectEqual(@as(f64, 720), keeper.remembered.?.height);
    try std.testing.expectEqual(@as(f64, 215), keeper.remembered.?.x);

    // The shrunken frame seen for a few calls before it is put right is not
    // kept either…
    const shrunken: macos_window.Frame = .{ .x = 215, .y = 221, .width = 1280, .height = 688 };
    for (0..5) |_| keeper.note(shrunken);
    try std.testing.expectEqual(@as(f64, 720), keeper.remembered.?.height);

    // …but a size the person really left the window at is, once it has stood.
    const resized: macos_window.Frame = .{ .x = 100, .y = 100, .width = 1440, .height = 900 };
    for (0..Keeper.steady_frames) |_| keeper.note(resized);
    try std.testing.expectEqual(@as(f64, 900), keeper.remembered.?.height);
}

test "the buttons' middle is the middle of their box" {
    const row: macos_window.Buttons = .{ .left = 12, .top = 13, .right = 72, .bottom = 27, .hidden = false };
    try std.testing.expectEqual(@as(f32, 20), row.centreY());
}
