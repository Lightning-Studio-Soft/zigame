//! The dvui rule the `/history` sheet was broken by, pinned in a frame.
//!
//! **Drawing later puts a widget on top; it does NOT give it the mouse.** dvui
//! hands each event to widgets in DRAW order, and the first one that matches
//! marks it handled — so a panel drawn over a message list is painted above it
//! and clicked below it. A `dvui.textLayout` (every chat message is one) takes
//! `.press` and the mouse capture for its text selection, which is why the
//! sheet's three row buttons never fired while the tooltip they carried
//! appeared perfectly: a `.position` event is not claimed by anybody.
//!
//! A **subwindow** is what changes the routing: `windowFor(mouse_pt)` finds the
//! topmost subwindow under the pointer, tags the event with it, and
//! `eventMatch` refuses the event to every widget in a different subwindow.
//! The `/history` sheet is a `dvui.FloatingWidget` for exactly this reason
//! (`chat_pane.drawHistorySheet`), the same shape the mention popup already had.
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const headless = @import("../gpu/headless.zig");
const reference_picture = @import("../gpu/reference_picture.zig");
const ds = @import("dvui_ds");
const glass_capture = @import("glass_capture.zig");
const theme_dvui = @import("theme_dvui.zig");
const sdl3 = @import("sdl3");
const wgpu = @import("wgpu");

const expectEqual = std.testing.expectEqual;

/// A message list with a panel over it: the shape of the chat column with the
/// `/history` sheet open, in twenty lines.
const Overlapping = struct {
    /// Draw the panel as a subwindow (the fix) or as a sibling of the list.
    floating: bool,
    /// How many times the panel's button reported a click.
    clicks: usize = 0,
    /// How many times the text under it took a press instead.
    text_presses: usize = 0,

    pub fn draw(self: *Overlapping) void {
        var area = dvui.overlay(@src(), .{ .expand = .both });
        defer area.deinit();

        // What the chat's message list is made of: wrapped text that claims
        // `.press` (and the capture) for selection.
        {
            var column = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
            defer column.deinit();
            var layout = dvui.textLayout(@src(), .{ .break_lines = true }, .{ .expand = .both });
            layout.addText("a message that fills the column, exactly as an agent's reply does", .{});
            layout.deinit();
            // "Somebody upstream already took the press." Measured here, right
            // after the text drew and before the panel does: by the END of the
            // frame the capture is gone again (press and release arrive
            // together), so `dvui.captured` would answer no to a press that
            // was very much taken.
            for (dvui.events()) |*event| {
                if (event.evt != .mouse or event.evt.mouse.action != .press) continue;
                if (event.handled) self.text_presses += 1;
            }
        }

        if (self.floating) {
            var panel: dvui.FloatingWidget = undefined;
            panel.init(@src(), .{}, .{
                .rect = .{ .x = 40, .y = 40, .w = 200, .h = 60 },
                .background = true,
            });
            defer panel.deinit();
            if (dvui.button(@src(), "Fork from here", .{}, .{
                .rect = .{ .x = 0, .y = 0, .w = 180, .h = 40 },
                .tag = "probe_button",
            })) self.clicks += 1;
        } else {
            var panel = dvui.box(@src(), .{ .dir = .vertical }, .{
                .rect = .{ .x = 40, .y = 40, .w = 200, .h = 60 },
                .background = true,
            });
            defer panel.deinit();
            if (dvui.button(@src(), "Fork from here", .{}, .{
                .rect = .{ .x = 0, .y = 0, .w = 180, .h = 40 },
                .tag = "probe_button",
            })) self.clicks += 1;
        }
    }
};

test "a button drawn over a message list is painted above it and clicked below it" {
    var harness = try harness_mod.openShared(std.testing.allocator, 400, 300);
    defer harness.deinit();

    var body: Overlapping = .{ .floating = false };
    try harness.settle(&body, 3);

    try harness.open();
    try harness.moveToTag("probe_button");
    try harness.press();
    try harness.release();
    body.draw();
    try harness.close();

    // The press never reached the button: the text under it took it first.
    try expectEqual(@as(usize, 0), body.clicks);
    try std.testing.expect(body.text_presses > 0);
}

test "the same button inside a subwindow gets the mouse" {
    var harness = try harness_mod.openShared(std.testing.allocator, 400, 300);
    defer harness.deinit();

    var body: Overlapping = .{ .floating = true };
    try harness.settle(&body, 3);

    try harness.open();
    try harness.moveToTag("probe_button");
    try harness.press();
    try harness.release();
    body.draw();
    try harness.close();

    try expectEqual(@as(usize, 1), body.clicks);
    try expectEqual(@as(usize, 0), body.text_presses);
}

test "a frame that is only measured lays out and answers a click as a drawn one does, and draws nothing" {
    for ([_]bool{ true, false }) |drawn| {
        var harness = try harness_mod.openShared(std.testing.allocator, 400, 300);
        defer harness.deinit();
        harness.drawn = drawn;
        var body: Overlapping = .{ .floating = true };
        try harness.settle(&body, 3);
        const button = try tagRectOf(&harness, &body, "probe_button");
        try expectEqual(dvui.Rect.Physical{ .x = 40, .y = 40, .w = 180, .h = 40 }, button);
        try harness.clickAt(&body, button.x + 20, button.y + 20);
        try expectEqual(@as(usize, 1), body.clicks);
        const pixels = try targetPixels(&harness);
        defer std.testing.allocator.free(pixels);
        try expectEqual(drawn, !std.mem.allEqual(u8, pixels, 0));
    }
}

/// What the harness's target holds, whether or not the last frame was drawn:
/// only this file looks past `Harness.readback`.
fn targetPixels(harness: *const harness_mod.Harness) ![]u8 {
    return headless.readback(std.testing.allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
}

test "the pixels of a frame that was not drawn are never handed over, not even an older frame's" {
    var harness = try harness_mod.openShared(std.testing.allocator, 400, 300);
    defer harness.deinit();
    harness.refusal_expected = true;
    // Nothing was drawn yet at all.
    try std.testing.expectError(error.FrameNotDrawn, harness.readback(std.testing.allocator));
    var body: Overlapping = .{ .floating = true };
    harness.drawn = true;
    try harness.settle(&body, 3);
    const pixels = try harness.readback(std.testing.allocator);
    std.testing.allocator.free(pixels);
    // The target still holds that picture after a frame that is only measured.
    harness.drawn = false;
    try harness.settle(&body, 1);
    try std.testing.expectError(error.FrameNotDrawn, harness.readback(std.testing.allocator));
}

test "a harness in another size keeps its window, and hands over no picture until two frames of that size are drawn" {
    var harness = try harness_mod.openShared(std.testing.allocator, 400, 300);
    defer harness.deinit();
    harness.refusal_expected = true;
    harness.drawn = true;
    var body: Overlapping = .{ .floating = true };
    try harness.settle(&body, 3);
    try harness.resize(600, 500, 2);
    for (0..2) |_| {
        try std.testing.expectError(error.FrameNotDrawn, harness.readback(std.testing.allocator));
        try harness.settle(&body, 1);
    }
    const pixels = try harness.readback(std.testing.allocator);
    defer std.testing.allocator.free(pixels);
    try expectEqual(@as(usize, 600 * 500 * 4), pixels.len);
    try expectEqual(dvui.Rect.Physical{ .x = 80, .y = 80, .w = 360, .h = 80 }, try tagRectOf(&harness, &body, "probe_button"));
}

/// White bars and a line of text under a pane of glass that blurs them.
const Frosted = struct {
    pub fn draw(_: *Frosted) void {
        const area: dvui.Rect = .{ .w = 480, .h = 240 };
        const scene = glass_capture.begin(ds.glassScene(@src()).witness(1).rect(area));
        {
            var page = dvui.box(@src(), .{}, .{ .rect = area, .background = true, .color_fill = .{ .color = .black } });
            defer page.deinit();
            for (0..8) |index| {
                var bar = dvui.box(@src(), .{}, .{
                    .id_extra = index,
                    .rect = .{ .x = @floatFromInt(index * 60), .w = 30, .h = 240 },
                    .background = true,
                    .color_fill = .{ .color = .white },
                });
                bar.deinit();
            }
            dvui.labelNoFmt(@src(), "over the bars", .{}, .{ .rect = .{ .x = 10, .y = 10, .w = 200, .h = 30 } });
        }
        var panel = ds.glass(@src()).rect(.{ .x = 100, .y = 60, .w = 280, .h = 120 }).scene(scene.handle).draw();
        panel.deinit();
        scene.end();
    }
};

test "the second drawn frame after measured ones is whole, its blur and its text too; the first has no blur yet and is refused" {
    theme_dvui.setBackdropCapture(true);
    defer theme_dvui.setBackdropCapture(null);
    var pictures: [2][]u8 = undefined;
    var taken: usize = 0;
    defer for (pictures[0..taken]) |picture| std.testing.allocator.free(picture);
    for ([_]bool{ true, false }) |always_drawn| {
        var harness = try harness_mod.openShared(std.testing.allocator, 480, 240);
        defer harness.deinit();
        harness.fixed_clock = true;
        harness.drawn = always_drawn;
        harness.refusal_expected = !always_drawn;
        var body: Frosted = .{};
        try harness.settle(&body, 13);
        harness.drawn = true;
        try harness.settle(&body, 1);
        if (!always_drawn) {
            try std.testing.expectError(error.FrameNotDrawn, harness.readback(std.testing.allocator));
            const first = try targetPixels(&harness);
            defer std.testing.allocator.free(first);
            try reference_picture.expectNotSame(pictures[0], first);
        }
        try harness.settle(&body, 1);
        pictures[taken] = try harness.readback(std.testing.allocator);
        taken += 1;
    }
    // The bars show through the glass softened: neither black nor white there.
    const under_glass = pictures[0][(120 * 480 + 240) * 4];
    try std.testing.expect(under_glass > 5 and under_glass < 250);
    try reference_picture.expectSame(pictures[0], pictures[1]);
}

// ─── The gestures, and the tape ─────────────────────────────────────────────

/// Where a tagged widget is. ⚠ `dvui.tagGet` only answers between
/// `Window.begin` and `end` (it reads `currentWindow()`, which panics outside a
/// frame), so the rect comes from inside one and the mouse that aims at it from
/// the next — which is fine once the layout has settled.
fn tagRectOf(harness: *harness_mod.Harness, body: anytype, name: []const u8) !dvui.Rect.Physical {
    try harness.open();
    body.draw();
    const found = dvui.tagGet(name);
    try harness.close();
    const tagged = found orelse return error.TagNotFound;
    return tagged.rect;
}

/// A text entry and a button, so a test can drive a whole gesture at one and
/// read the answer off the other.
const Field = struct {
    buffer: [32]u8 = @splat(0),
    clicks: usize = 0,
    /// Where the pointer was on the last frame that drew, so a drag can be
    /// followed frame by frame.
    path: [64]dvui.Point.Physical = @splat(.{}),
    path_len: usize = 0,

    pub fn draw(self: *Field) void {
        var column = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
        defer column.deinit();
        var entry = dvui.textEntry(@src(), .{ .text = .{ .buffer = &self.buffer } }, .{
            .tag = "probe_entry",
            .expand = .horizontal,
        });
        entry.deinit();
        if (dvui.button(@src(), "press me", .{}, .{
            .tag = "probe_button",
            .min_size_content = .{ .w = 160, .h = 40 },
        })) self.clicks += 1;
        if (self.path_len < self.path.len) {
            self.path[self.path_len] = dvui.currentWindow().mouse_pt;
            self.path_len += 1;
        }
    }

    fn text(self: *const Field) []const u8 {
        return std.mem.sliceTo(&self.buffer, 0);
    }
};

test "the shared device serves a second harness, and the first one keeps its own dvui state" {
    // A fresh `HeadlessDevice` per harness is a real driver-level device and a
    // suite that opens dozens crashes inside the vendor DLL, so a test that
    // runs a scenario three times over takes one device and three windows.
    var first = try harness_mod.openShared(std.testing.allocator, 320, 240);
    defer first.deinit();
    var second = try harness_mod.openShared(std.testing.allocator, 320, 240);
    defer second.deinit();
    try std.testing.expect(!first.owns_device);
    try std.testing.expect(first.device.device == second.device.device);
    try std.testing.expect(first.window() != second.window());

    var body: Field = .{};
    try first.settle(&body, 3);
    try second.settle(&body, 3);
}

test "clickAt and dragTo are whole gestures: a click fires, a drag does not" {
    var harness = try harness_mod.openShared(std.testing.allocator, 320, 240);
    defer harness.deinit();
    var body: Field = .{};
    try harness.settle(&body, 4);

    const middle = (try tagRectOf(&harness, &body, "probe_button")).center();
    try harness.clickAt(&body, middle.x, middle.y);
    try expectEqual(@as(usize, 1), body.clicks);

    // The same button, pressed and released 90 px apart: a drag, not a click.
    body.path_len = 0;
    try harness.dragTo(&body, middle.x, middle.y, middle.x + 90, middle.y + 60, 5);
    try expectEqual(@as(usize, 1), body.clicks);
    // …and the pointer really travelled: the frames in between saw it move.
    try std.testing.expect(body.path_len > 5);
    try std.testing.expect(body.path[body.path_len - 1].x > body.path[0].x);
}

test "a chord types nothing and a modifier is put back after it" {
    var harness = try harness_mod.openShared(std.testing.allocator, 320, 240);
    defer harness.deinit();
    var body: Field = .{};
    try harness.settle(&body, 4);

    // Click the entry, type, then select-all + backspace — the sequence that
    // empties a field whose caret a click left at 0.
    try harness.open();
    try harness.moveToTag("probe_entry");
    try harness.press();
    try harness.release();
    body.draw();
    try harness.close();
    try harness.settle(&body, 2);

    try harness.open();
    try harness.typeText("hello");
    body.draw();
    try harness.close();
    try harness.settle(&body, 1);
    try std.testing.expectEqualStrings("hello", body.text());

    try harness.open();
    try harness.selectAll();
    body.draw();
    try harness.close();
    try harness.settle(&body, 1);
    try harness.open();
    try harness.pressKey(.backspace);
    body.draw();
    try harness.close();
    try harness.settle(&body, 1);
    try std.testing.expectEqualStrings("", body.text());

    // The chord released its modifier (Cmd on macOS, Ctrl elsewhere): a plain
    // click after it is a plain click.
    try std.testing.expect(!harness.window().modifiers.control());
    try std.testing.expect(!harness.window().modifiers.command());
}

test "a recording replays: the same gesture, on the same frames, from a file" {
    var harness = try harness_mod.openShared(std.testing.allocator, 320, 240);
    defer harness.deinit();

    var tape: harness_mod.Recording = .{};
    var body: Field = .{};
    try harness.settle(&body, 4);
    const middle = (try tagRectOf(&harness, &body, "probe_button")).center();

    const entry = (try tagRectOf(&harness, &body, "probe_entry")).center();

    harness.tape = &tape;
    try harness.clickAt(&body, middle.x, middle.y);
    try harness.clickAt(&body, entry.x, entry.y);
    try harness.open();
    try harness.typeText("x");
    body.draw();
    try harness.close();
    try harness.settle(&body, 1);
    harness.tape = null;
    try expectEqual(@as(usize, 1), body.clicks);
    try std.testing.expectEqualStrings("x", body.text());
    try std.testing.expect(tape.len >= 4);
    try expectEqual(@as(usize, 0), tape.dropped);

    // The file a bug report carries.
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try tape.writeJsonLines(&out.writer, "a click and a letter");
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "{\"zigame_pane_replay\":1"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"event\":\"press\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"text\":\"x\"") != null);

    // Replayed against a fresh window, the same gesture happens again.
    var again = try harness_mod.openShared(std.testing.allocator, 320, 240);
    defer again.deinit();
    var replayed: Field = .{};
    try again.settle(&replayed, 4);
    try tape.replay(&again, &replayed);
    try expectEqual(@as(usize, 1), replayed.clicks);
    try std.testing.expectEqualStrings("x", replayed.text());
}

// ─── The owning door ────────────────────────────────────────────────────────

test "the owning door makes its own device and gives it back" {
    // `open` — as against `openShared` — is the only path left in the suite that
    // calls `HeadlessDevice.init`, and `Harness.deinit` releases that device
    // only because `init` set `owns_device`. Every other pane test draws on the
    // shared one now (`gpu/shared_device_scan_tests.zig` keeps them there), so
    // without this test nothing would notice if the owning path stopped
    // working — which is why it is that scan's one allow-listed site in this
    // file rather than a deleted function.
    //
    // Two devices in one process is not the trap. The crash inside
    // `nvoglv64.dll` takes DOZENS of them; what buys it is a device PER TEST
    // (docs/TESTING.md).
    const shared = try headless.sharedDevice();
    const before = headless.census(shared.instance);

    var harness = try harness_mod.open(std.testing.allocator, 320, 240);
    try std.testing.expect(harness.owns_device);
    try std.testing.expect(harness.device.device != shared.device);
    var body: Field = .{};
    try harness.settle(&body, 3);
    // Held past the harness, so that it can still be asked.
    const instance = harness.device.instance;
    wgpu.wgpuInstanceAddRef(instance);
    defer wgpu.wgpuInstanceRelease(instance);
    try expectEqual(@as(usize, 1), headless.census(instance).devices);
    harness.deinit();

    // Its instance, its device, its window and its target: the SHARED device
    // never saw any of them, and its own census is what says so.
    const after = headless.census(shared.instance);
    try expectEqual(before.devices, after.devices);
    try expectEqual(before.textures, after.textures);
    try expectEqual(before.texture_views, after.texture_views);
    // And its own instance has none of them left.
    const left = headless.census(instance);
    try expectEqual(@as(usize, 0), left.devices);
    try expectEqual(@as(usize, 0), left.textures);
    try expectEqual(@as(usize, 0), left.texture_views);
}

test "SDL's video subsystem survives a harness closing" {
    // **The other process-lifetime resource a test must not take and give
    // back.** `hud_dvui.HudOverlay.create` calls `sdl3.init(.{ .video = true })`
    // and `destroy` the matching `quit`, and SDL refcounts subsystems — so in a
    // test binary the count returns to ZERO between tests and SDL tears the
    // video subsystem down and builds it again, hundreds of times over one run.
    //
    // On Windows that teardown races SDL's own device-hotplug thread: a
    // `zig build test:all` at HEAD died with *"Illegal instruction"* inside
    // `SDL_GetKeyboardIndex`, from `WIN_CheckKeyboardAndMouseHotplug` on
    // `DeviceHotplugThread`, between two innocent tests (2026-09-06). It is the
    // device-per-test defect wearing SDL's clothes, and it kills a DIFFERENT
    // test each run. `headless.sharedDevice` therefore takes ONE video
    // reference for the life of the process and never gives it back.
    const shared = try headless.sharedDevice();
    _ = shared;

    var harness = try harness_mod.openShared(std.testing.allocator, 320, 240);
    var body: Field = .{};
    try harness.settle(&body, 2);
    harness.deinit();

    // The harness's own `sdl3.quit` ran; the subsystem is still up, so nothing
    // was torn down under the hotplug thread.
    try std.testing.expect(sdl3.wasInit(.{ .video = true }).video);
}
