//! **Photo mode, as a pane scenario** (Phase 22, docs/RENDERING.md →
//! "Capture"): F11 from anywhere hides the chrome — the chat, the title bar,
//! the tool bar, the status strip — and the picture fills the window; F11
//! again brings everything back exactly as it was; Shift+F11 writes a 4K
//! still through the `capture` op into `.zigame/captures/`, or says what
//! refused. Real keys through the pane harness, at 1.0 and 1.75.
const std = @import("std");
const perf_fixture = @import("perf_test_fixture.zig");
const preview_pane = @import("preview_pane.zig");
const dvui = @import("dvui");
const shortcuts = @import("shortcuts.zig");

const Fixture = perf_fixture.Fixture;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// What is held with F11 on this platform: nothing, or Cmd on macOS, where a
/// bare F11 is the system's Show Desktop key (`shortcuts.f11_is_the_systems`).
const photo_mod: dvui.enums.Mod = if (shortcuts.f11_is_the_systems) shortcuts.primary_mod else .none;
const photo_shift_mod: dvui.enums.Mod = @fromBackingInt(@intCast(@backingInt(photo_mod) | @backingInt(dvui.enums.Mod.lshift)));

/// The photo-mode key, pressed as this platform has it, and settled.
fn pressPhotoKey(fixture: *Fixture) !void {
    try fixture.harness().open();
    try fixture.harness().pressKeyMod(.f11, photo_mod);
    fixture.draw();
    try fixture.harness().close();
    try fixture.settle(2);
}

/// Whether the dump holds a widget carrying `tag`.
fn hasTag(dump: *const @import("ui_dump.zig").Dump, tag: []const u8) bool {
    return perf_fixture.tagged(dump, tag) != null;
}

test "F11 hides the chrome and fills the window with the picture; F11 again restores it, at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const fixture = Fixture.open(scale, false) catch |err| switch (err) {
            error.NoGpu => return error.SkipZigTest,
            else => return err,
        };
        defer fixture.deinit();
        // The pane fixture draws the panes itself and claims the window
        // chords (F11 is one) only when asked, as `keyboard_nav_tests` asks.
        fixture.run.scene.claim_window_keys = true;
        const preview = &fixture.run.scene.preview;
        try expect(!preview.photo_mode);
        var before = try fixture.capture();
        defer before.deinit();
        try expect(hasTag(&before, preview_pane.Tool.play.tagName().?));
        const chrome_viewport = preview.viewport_rect orelse return error.NoViewport;

        try pressPhotoKey(fixture);
        try expect(preview.photo_mode);
        var photo = try fixture.capture();
        defer photo.deinit();
        // No tool bar chip is drawn, and the picture is wider than it was
        // beside the chat.
        try expect(!hasTag(&photo, preview_pane.Tool.play.tagName().?));
        const photo_viewport = preview.viewport_rect orelse return error.NoViewport;
        std.debug.print("\n[photo] scale {d}: viewport {d:.0}x{d:.0} -> {d:.0}x{d:.0}\n", .{ scale, chrome_viewport.w, chrome_viewport.h, photo_viewport.w, photo_viewport.h });
        try expect(photo_viewport.w > chrome_viewport.w * 1.3);
        try expect(photo_viewport.h > chrome_viewport.h);

        try pressPhotoKey(fixture);
        try expect(!preview.photo_mode);
        var after = try fixture.capture();
        defer after.deinit();
        try expect(hasTag(&after, preview_pane.Tool.play.tagName().?));
        const restored = preview.viewport_rect orelse return error.NoViewport;
        try expectEqual(chrome_viewport.w, restored.w);
        try expectEqual(chrome_viewport.h, restored.h);
    }
}

test "Shift+F11 writes a 4K still into .zigame/captures, or names what refused" {
    const fixture = Fixture.open(1, false) catch |err| switch (err) {
        error.NoGpu => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();
    fixture.run.scene.claim_window_keys = true;
    const preview = &fixture.run.scene.preview;
    try expectEqual(@as(u32, 0), preview.last_photo_capture);
    try fixture.harness().open();
    try fixture.harness().pressKeyMod(.f11, photo_shift_mod);
    fixture.draw();
    try fixture.harness().close();
    try fixture.settle(2);
    if (fixture.session.renderer == null) {
        // A pane fixture without a session renderer: the op refuses, the
        // notice says so, nothing is written.
        try expectEqual(@as(u32, 0), preview.last_photo_capture);
        return;
    }
    try expectEqual(@as(u32, 1), preview.last_photo_capture);
    const folder = try std.fs.path.join(allocator, &.{ fixture.root, ".zigame", "captures" });
    defer allocator.free(folder);
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, folder, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var iterator = dir.iterate();
    var stills: usize = 0;
    while (try iterator.next(std.testing.io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".png")) continue;
        stills += 1;
        const path = try std.fs.path.join(allocator, &.{ folder, entry.name });
        defer allocator.free(path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(128 * 1024 * 1024));
        defer allocator.free(bytes);
        var image = try @import("../image/png.zig").decode(allocator, bytes);
        defer image.deinit(allocator);
        try expectEqual(preview_pane.photo_width, image.width);
        try expectEqual(preview_pane.photo_height, image.height);
    }
    try expectEqual(@as(usize, 1), stills);
}
