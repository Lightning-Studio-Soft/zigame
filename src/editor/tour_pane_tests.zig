//! **The tour through the real panes**: every bubble measured against the
//! widget it points at — the composer, the picture, the checkpoint strip and
//! the Play chip, found by their own tags this frame — at 1.0 and 1.75 and in
//! two window sizes, linted, and driven by the keyboard, its buttons and both
//! doors that open it again (`/tour`, the F1 sheet).
const std = @import("std");
const dvui = @import("dvui");
const tour = @import("tour.zig");
const ui_dump = @import("ui_dump.zig");
const chat_pane = @import("chat_pane.zig");
const preview_pane = @import("preview_pane.zig");
const chat_model_picker = @import("chat_model_picker.zig");
const harness_mod = @import("pane_test_harness.zig");
const ops = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Harness = harness_mod.Harness;
const Rect = tour.Rect;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Both panes over a fresh git-backed sandbox (git ON: the checkpoint strip is
/// only drawn over a project with a history of its own).
const Pane = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,
    scene: ui_dump.Scene,
    harness: *Harness,

    fn init(harness: *Harness) !*Pane {
        const self = try allocator.create(Pane);
        errdefer allocator.destroy(self);
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        defer allocator.free(root);
        var project = try ops.Project.createWithOptions(allocator, root, "sandbox3d", "Tour", .{ .git = true });
        project.deinit();
        self.session = try ops.Session.open(allocator, blocking_io.io(), root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        self.scene = try ui_dump.Scene.init(allocator, harness, self.session);
        self.harness = harness;
        return self;
    }

    fn deinit(self: *Pane) void {
        self.scene.deinit();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Pane) void {
        self.scene.draw();
        // What the editor's frame loop hands the next frame: a text entry has
        // the keyboard (`game.zig`).
        self.scene.ctx.text_input_active = self.harness.window().textInputRequested() != null;
    }

    fn settle(self: *Pane, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    fn key(self: *Pane, code: dvui.enums.Key) !void {
        try self.harness.open();
        try self.harness.pressKey(code);
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    fn clickTag(self: *Pane, tag: []const u8) !void {
        try self.harness.open();
        try self.harness.moveToTag(tag);
        try self.harness.press();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    fn typeText(self: *Pane, text: []const u8) !void {
        try self.harness.open();
        try self.harness.typeText(text);
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }
};

/// A tag's rect in logical pixels, as registered by the frame just drawn.
/// Call between `open` and `close`.
fn tagRect(name: []const u8) ?Rect {
    const found = dvui.tagGet(name) orelse return null;
    if (!found.visible) return null;
    return logical(found.rect);
}

fn logical(physical: dvui.Rect.Physical) Rect {
    const rect = dvui.windowRectScale().rectFromPhysical(physical);
    return .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
}

fn near(left: f32, right: f32, slack: f32) bool {
    return @abs(left - right) <= slack;
}

fn sameRect(left: Rect, right: Rect) bool {
    return near(left.x, right.x, 0.01) and near(left.y, right.y, 0.01) and near(left.w, right.w, 0.01) and near(left.h, right.h, 0.01);
}

/// What one frame of the tour measured, next to the real widgets.
const Reading = struct {
    step: tour.Step,
    bubble: Rect,
    side: tour.Side,
    target: ?Rect,
    /// The widget the step names, read from its OWN tag (or the preview).
    widget: ?Rect,
    toolbar: Rect,
    picture: Rect,
    window: Rect,
};

fn read(pane: *Pane) !Reading {
    try pane.harness.open();
    pane.draw();
    const step = pane.scene.tour.step orelse return error.TourClosed;
    const widget: ?Rect = switch (step) {
        .composer => tagRect(chat_pane.composer_tag),
        .preview => if (pane.scene.preview.viewport_rect) |rect| logical(rect) else null,
        .checkpoints => tagRect(chat_pane.checkpoint_strip_tag),
        .play => tagRect(preview_pane.Tool.play.tagName().?),
        // The title bar's caption; this scene has no title bar (it needs an
        // OS window) and a demo chat has no model pill, so nothing.
        .agent => tagRect(chat_model_picker.caption_tag) orelse tagRect(chat_pane.model_pill_tag),
    };
    const reading: Reading = .{
        .step = step,
        .bubble = pane.scene.tour.last_bubble orelse return error.NoBubble,
        .side = pane.scene.tour.last_side,
        .target = pane.scene.tour.last_target,
        .widget = widget,
        .toolbar = tagRect(preview_pane.toolbar_tag) orelse return error.NoToolbar,
        .picture = logical(pane.scene.preview.content_rect orelse return error.NoPicture),
        .window = logical(pane.harness.window().rect_pixels),
    };
    try pane.harness.close();
    return reading;
}

/// One step's bubble against everything it must and must not touch.
fn expectPlaced(reading: Reading, scale: f32) !void {
    const pixel = 1 / scale + 0.01;
    const widget = reading.widget orelse {
        std.debug.print("@{d}: step {s} has no widget on screen\n", .{ scale, @tagName(reading.step) });
        return error.NoTarget;
    };
    // **Anchored to the real widget**: the target the tour used IS the rect
    // that widget registered this frame, not a coordinate.
    const target = reading.target orelse return error.NoTarget;
    try expect(sameRect(target, widget));

    // Inside the window, clear of its frame.
    const inner: Rect = .{ .x = reading.window.x + 1, .y = reading.window.y + 1, .w = reading.window.w - 2, .h = reading.window.h - 2 };
    if (!inner.contains(reading.bubble, 0.01)) {
        std.debug.print("@{d} {s}: bubble {any} outside the window {any}\n", .{ scale, @tagName(reading.step), reading.bubble, inner });
        return error.OutsideWindow;
    }
    // Never over the chrome: the tool bar, and the status strip under the
    // picture (everything in the preview's column below the picture).
    try expect(!reading.bubble.overlaps(reading.toolbar));
    const under_picture: Rect = .{ .x = reading.picture.x, .y = reading.picture.bottom(), .w = reading.window.right() - reading.picture.x, .h = reading.window.bottom() - reading.picture.bottom() };
    try expect(!reading.bubble.overlaps(under_picture));

    switch (reading.side) {
        .above => {
            try expect(!reading.bubble.overlaps(widget));
            try expect(near(reading.bubble.bottom() + tour.arrow_size, widget.y, pixel));
        },
        .below => {
            try expect(!reading.bubble.overlaps(widget));
            try expect(near(reading.bubble.y - tour.arrow_size, widget.bottom(), pixel));
        },
        .left, .right => try expect(!reading.bubble.overlaps(widget)),
        .inside => try expect(widget.contains(reading.bubble, pixel)),
        .centred => {
            std.debug.print("@{d} {s}: fell back to the middle\n", .{ scale, @tagName(reading.step) });
            return error.NotAnchored;
        },
    }
    // The side each step is designed for.
    const wanted: tour.Side = switch (reading.step) {
        .composer => .above,
        .preview => .inside,
        .checkpoints => .below,
        .play => .below,
        .agent => .below,
    };
    try expectEqual(wanted, reading.side);
}

/// The tour's own subtree, linted at the harness's scale.
fn lintTour(pane: *Pane) !usize {
    var dump = try ui_dump.captureUi(allocator, pane.harness, pane, .{ .pane = .tour, .scale = pane.harness.scale });
    defer dump.deinit();
    try expect(dump.frame.widgets.len > 0);
    var findings = try dump.lint(allocator, .{});
    defer findings.deinit();
    for (findings.items) |finding| {
        std.debug.print("tour @{d}: {s}:{d} {s}: {s}\n", .{ pane.harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    }
    return findings.items.len;
}

test "every tooltip points at its real widget, inside the window and off the chrome, at 1.0 and 1.75 in two window sizes" {
    // The headless editor's 1400 x 860, and a person's 1280 x 720 window at
    // 175 % (731 x 411 logical: the smallest the tour is ever drawn in).
    const sizes = [_][2]u32{ .{ 1400, 860 }, .{ 731, 411 } };
    for (sizes) |size| {
        for (ui_dump.scales) |scale| {
            const width: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(size[0])) * scale));
            const height: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(size[1])) * scale));
            var harness = try harness_mod.openShared(allocator, width, height);
            defer harness.deinit();
            harness.scale = scale;
            harness.fixed_clock = true;
            const pane = try Pane.init(&harness);
            defer pane.deinit();

            pane.scene.tour.start();
            try pane.settle(ui_dump.Run.settle_frames);
            var bubbles: [tour.Step.count]Rect = undefined;
            for (0..tour.Step.count) |index| {
                try pane.settle(3);
                const reading = try read(pane);
                try expectEqual(@as(tour.Step, @fromBackingInt(@intCast(index))), reading.step);
                // The agent step points into the title bar, which this scene
                // does not draw: `tour_tests` places it under a caption.
                if (reading.step != .agent) expectPlaced(reading, scale) catch |err| {
                    std.debug.print("  window {d}x{d} @{d}: {any}\n", .{ size[0], size[1], scale, reading });
                    return err;
                };
                try expectEqual(@as(usize, 0), try lintTour(pane));
                bubbles[index] = reading.bubble;
                pane.scene.tour.next();
            }
            // Four places, not one bubble that never moved.
            for (bubbles, 0..) |bubble, index| {
                for (bubbles[0..index]) |other| try expect(!sameRect(bubble, other));
            }
            try expect(!pane.scene.tour.isOpen());
            // The frame after it ends is the one that remembers it.
            try pane.settle(1);
            try expect(pane.scene.tour_done);
        }
    }
}

test "the keyboard walks the tour, and never takes a key from the composer while it is being typed in" {
    var harness = try harness_mod.openShared(allocator, 1400, 860);
    defer harness.deinit();
    const pane = try Pane.init(&harness);
    defer pane.deinit();
    pane.scene.tour.start();
    try pane.settle(ui_dump.Run.settle_frames);

    try pane.key(.enter);
    try expectEqual(@as(?tour.Step, .preview), pane.scene.tour.step);
    try pane.key(.right);
    try expectEqual(@as(?tour.Step, .checkpoints), pane.scene.tour.step);
    try pane.key(.left);
    try expectEqual(@as(?tour.Step, .preview), pane.scene.tour.step);

    // Into the composer: typing and Enter are the message's, not the tour's.
    try pane.clickTag(chat_pane.composer_tag);
    try expect(pane.scene.ctx.text_input_active);
    const sent_before = pane.scene.chat.convo.entries.items.len;
    try pane.typeText("hi");
    try pane.key(.enter);
    try expectEqual(@as(?tour.Step, .preview), pane.scene.tour.step);
    try expect(pane.scene.chat.convo.entries.items.len > sent_before);

    // A click on the bubble gives the tour the keys back; Esc closes it and
    // the shell's setting is written.
    try pane.clickTag(tour.Step.preview.tagName());
    try expect(!pane.scene.ctx.text_input_active);
    try expect(!pane.scene.tour_done);
    try pane.key(.escape);
    try expect(!pane.scene.tour.isOpen());
    try expect(pane.scene.tour_done);
    // Closed, Esc is somebody else's again.
    try pane.key(.escape);
    try expect(!pane.scene.tour.isOpen());
}

test "the bubble's own buttons: Next, Back, Done and close" {
    for (ui_dump.scales) |scale| {
        const width: u32 = @intFromFloat(@round(1400 * scale));
        const height: u32 = @intFromFloat(@round(860 * scale));
        var harness = try harness_mod.openShared(allocator, width, height);
        defer harness.deinit();
        harness.scale = scale;
        const pane = try Pane.init(&harness);
        defer pane.deinit();
        pane.scene.tour.start();
        try pane.settle(ui_dump.Run.settle_frames);

        // Back is there but does nothing on the first step.
        try pane.clickTag(tour.back_tag);
        try expectEqual(@as(?tour.Step, .composer), pane.scene.tour.step);
        for (1..tour.Step.count) |index| {
            try pane.clickTag(tour.next_tag);
            try expectEqual(@as(?tour.Step, @fromBackingInt(@intCast(index))), pane.scene.tour.step);
        }
        try pane.clickTag(tour.back_tag);
        try expectEqual(@as(?tour.Step, .play), pane.scene.tour.step);
        try pane.clickTag(tour.next_tag);
        // The last step's button is Done.
        try pane.clickTag(tour.next_tag);
        try expect(!pane.scene.tour.isOpen());
        try expect(pane.scene.tour_done);

        pane.scene.tour.start();
        try pane.settle(4);
        try pane.clickTag(tour.close_tag);
        try expect(!pane.scene.tour.isOpen());
    }
}

test "/tour in the chat and Take the tour on the F1 sheet both open it again" {
    var harness = try harness_mod.openShared(allocator, 1400, 860);
    defer harness.deinit();
    const pane = try Pane.init(&harness);
    defer pane.deinit();
    try pane.settle(8);
    try expect(!pane.scene.tour.isOpen());

    try pane.clickTag(chat_pane.composer_tag);
    try pane.typeText("/tour");
    try pane.key(.enter);
    try expectEqual(@as(?tour.Step, .composer), pane.scene.tour.step);
    try pane.clickTag(tour.close_tag);
    try expect(!pane.scene.tour.isOpen());

    pane.scene.preview.show_shortcuts = true;
    try pane.settle(4);
    try pane.clickTag(preview_pane.shortcut_tour_tag);
    try expectEqual(@as(?tour.Step, .composer), pane.scene.tour.step);
    try expect(!pane.scene.preview.show_shortcuts);
}

test "a closed tour draws nothing and takes no key" {
    var harness = try harness_mod.openShared(allocator, 1400, 860);
    defer harness.deinit();
    const pane = try Pane.init(&harness);
    defer pane.deinit();
    try pane.settle(8);
    var dump = try ui_dump.captureUi(allocator, pane.harness, pane, .{ .pane = .tour, .scale = 1 });
    defer dump.deinit();
    try expectEqual(@as(usize, 0), dump.frame.widgets.len);
}
