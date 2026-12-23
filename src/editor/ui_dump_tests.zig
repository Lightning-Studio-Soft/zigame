//! **The dump, against a layout whose numbers are known in advance.**
//!
//! A toy pane of four boxes is drawn through the real harness, so every step
//! the dump depends on is exercised for real: dvui's frame capture, the tag
//! map, the min-size map, the physical-to-logical conversion at a fractional
//! scale, and the subtree filter. The toy's rects are chosen so the assertions
//! are arithmetic, not "it looks about right".
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const theme_dvui = @import("theme_dvui.zig");

const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expect = std.testing.expect;

/// A row of two fixed-size boxes inside a tagged container, plus one label.
/// Everything is given an explicit rect, so the dump's numbers are the ones
/// written here.
const Toy = struct {
    pub fn draw(self: *Toy) void {
        _ = self;
        var outer = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .rect = .{ .x = 10, .y = 20, .w = 200, .h = 40 },
            .background = true,
            .tag = "toy_root",
            .name = "Box",
        });
        defer outer.deinit();
        var left = dvui.box(@src(), .{ .dir = .vertical }, .{
            .rect = .{ .x = 0, .y = 0, .w = 60, .h = 20 },
            .name = "Box",
        });
        left.deinit();
        var right = dvui.box(@src(), .{ .dir = .vertical }, .{
            .rect = .{ .x = 64, .y = 0, .w = 60, .h = 20 },
            .name = "Box",
        });
        right.deinit();
        dvui.labelNoFmt(@src(), "a label that is much too long for sixty pixels", .{}, .{
            .rect = .{ .x = 0, .y = 22, .w = 60, .h = 16 },
        });
    }
};

fn dumpToy(scale: f32) !ui_dump.Dump {
    var harness = try harness_mod.openShared(allocator, 400, 200);
    defer harness.deinit();
    harness.scale = scale;
    var toy: Toy = .{};
    // Two passes: dvui's layout is two-pass, and a min size is the PREVIOUS
    // frame's until it is not.
    for (0..3) |_| {
        try harness.open();
        toy.draw();
        try harness.close();
    }
    return ui_dump.captureUi(allocator, &harness, &toy, .{ .pane = .shell, .scale = scale });
}

test "the dump names every widget with its source line and its rects" {
    var dump = try dumpToy(1);
    defer dump.deinit();
    try expect(dump.frame.widgets.len >= 5);

    var found: ?ui_lint.Widget = null;
    for (dump.frame.widgets) |widget| {
        if (std.mem.eql(u8, widget.tag, "toy_root")) found = widget;
    }
    const root = found orelse return error.TagMissing;
    try std.testing.expectEqualStrings("ui_dump_tests.zig", root.src_file);
    try std.testing.expectEqualStrings("draw", root.src_fn);
    try expect(root.src_line > 0);
    try expectEqual(@as(f32, 10), root.border.x);
    try expectEqual(@as(f32, 20), root.border.y);
    try expectEqual(@as(f32, 200), root.border.w);
    try expect(root.background);
    // The window's own root is above it, and the toy's boxes are below it.
    try expect(root.parent != null);
    var children: usize = 0;
    for (dump.frame.widgets, 0..) |widget, index| {
        _ = index;
        if (widget.parent) |parent| {
            if (dump.frame.widgets[parent].id == root.id) children += 1;
        }
    }
    try expectEqual(@as(usize, 3), children);
}

test "the dump records what a widget asked for, which is what elision is read from" {
    var dump = try dumpToy(1);
    defer dump.deinit();
    var label: ?ui_lint.Widget = null;
    for (dump.frame.widgets) |widget| {
        if (widget.min_size == null) continue;
        if (widget.border.w == 60 and widget.border.h == 16) label = widget;
    }
    const found = label orelse return error.LabelMissing;
    // The text is far wider than the sixty pixels the rect gives it.
    try expect(found.min_size.?.w > 100);

    var findings = try dump.lint(allocator, .{});
    defer findings.deinit();
    var elisions: usize = 0;
    for (findings.items) |finding| {
        if (finding.rule == .elided and std.mem.eql(u8, finding.src_file, "ui_dump_tests.zig")) elisions += 1;
    }
    try expectEqual(@as(usize, 1), elisions);
}

test "at 1.75 the logical rects move by under a pixel and the physical ones land on pixels" {
    var one = try dumpToy(1);
    defer one.deinit();
    var high = try dumpToy(1.75);
    defer high.deinit();

    var logical_one: f32 = -1;
    var logical_high: f32 = -1;
    var physical_high: f32 = -1;
    for (one.frame.widgets) |widget| {
        if (std.mem.eql(u8, widget.tag, "toy_root")) logical_one = widget.border.x;
    }
    for (high.frame.widgets) |widget| {
        if (std.mem.eql(u8, widget.tag, "toy_root")) {
            logical_high = widget.border.x;
            physical_high = widget.physical.x;
        }
    }
    try expectEqual(@as(f32, 10), logical_one);
    // 10 logical is 17.5 physical at 175 %. dvui rounds every laid-out border
    // rect to whole physical pixels under `snap_to_pixels` (half UP), so the
    // box starts on pixel 18 — 10.29 logical, under one physical pixel from
    // where it was asked to be. Before the 2026-09-24 pin this read 17.5: a
    // soft left edge, which is what `snapped` exists to find.
    try expectEqual(@as(f32, 18), physical_high);
    try std.testing.expectApproxEqAbs(@as(f32, 18.0 / 1.75), logical_high, 0.0001);
    try std.testing.expect(@abs(logical_high - 10) < 1 / high.frame.scale);
    try expectEqual(@as(f32, 1.75), high.frame.scale);
}

test "the tree is one dense line per widget, with the file and the line on it" {
    var harness = try harness_mod.openShared(allocator, 400, 200);
    defer harness.deinit();
    var toy: Toy = .{};
    for (0..3) |_| {
        try harness.open();
        toy.draw();
        try harness.close();
    }
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    try harness.dumpUi(&toy, &buffer.writer, .tree);
    const text = buffer.written();
    try expect(std.mem.indexOf(u8, text, "# zigame ui dump — pane=shell scale=1.00") != null);
    try expect(std.mem.indexOf(u8, text, "#toy_root draw@ui_dump_tests.zig:") != null);
    try expect(std.mem.indexOf(u8, text, "b=10.00,20.00,200.00,40.00") != null);
    // Every line after the two header lines starts with a depth.
    var lines = std.mem.splitScalar(u8, text, '\n');
    var counted: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        try expect(std.ascii.isDigit(line[0]) or line[0] == ' ');
        counted += 1;
    }
    try expect(counted >= 5);
}

test "the JSON dump parses, nests and carries the augmented fields" {
    var dump = try dumpToy(1);
    defer dump.deinit();
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    try ui_dump.write(&dump, &buffer.writer, .json);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, buffer.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("shell", parsed.value.object.get("pane").?.string);
    const roots = parsed.value.object.get("widgets").?.array;
    try expectEqual(@as(usize, 1), roots.items.len);
    const first = roots.items[0].object;
    try expect(first.get("border") != null);
    try expect(first.get("min_size") != null);
    try expect(first.get("tag") != null);
    try expect(first.get("children").?.array.items.len > 0);
}

test "a pane filter keeps the subtree and rebases it, or answers empty" {
    var harness = try harness_mod.openShared(allocator, 400, 200);
    defer harness.deinit();
    var toy: Toy = .{};
    for (0..3) |_| {
        try harness.open();
        toy.draw();
        try harness.close();
    }
    // The toy draws nothing from `chat_pane.zig`, so that pane is empty rather
    // than the whole frame — a filter that silently matched everything would be
    // the worst possible answer.
    var empty = try ui_dump.captureUi(allocator, &harness, &toy, .{ .pane = .chat });
    defer empty.deinit();
    try expectEqual(@as(usize, 0), empty.frame.widgets.len);
}

/// One label with a margin that differs on every side, and one text entry
/// showing its placeholder — the two things the dump learned from dvui's
/// capture in 2026-09: the margin rect and the text.
const Labelled = struct {
    var entry_buffer: [16]u8 = @splat(0);

    pub fn draw(self: *Labelled) void {
        _ = self;
        var outer = dvui.box(@src(), .{ .dir = .vertical }, .{
            .rect = .{ .x = 10, .y = 20, .w = 300, .h = 120 },
            .name = "Box",
        });
        defer outer.deinit();
        dvui.labelNoFmt(@src(), "Cast Shadows", .{}, .{
            .tag = "caption",
            .margin = .{ .x = 3, .y = 5, .w = 7, .h = 11 },
        });
        var entry = dvui.textEntry(@src(), .{
            .text = .{ .buffer = &entry_buffer },
            .placeholder = "Filter",
        }, .{ .tag = "filter" });
        entry.deinit();
    }
};

fn dumpLabelled(scale: f32) !ui_dump.Dump {
    var harness = try harness_mod.openShared(allocator, 400, 200);
    defer harness.deinit();
    harness.scale = scale;
    var labelled: Labelled = .{};
    for (0..3) |_| {
        try harness.open();
        labelled.draw();
        try harness.close();
    }
    return ui_dump.captureUi(allocator, &harness, &labelled, .{ .pane = .shell, .scale = scale });
}

test "the dump carries each widget's margin rect and the text dvui saw it draw" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var dump = try dumpLabelled(scale);
        defer dump.deinit();

        var caption: ?ui_lint.Widget = null;
        var saw_filter = false;
        for (dump.frame.widgets) |widget| {
            if (std.mem.eql(u8, widget.tag, "caption")) caption = widget;
            if (std.mem.eql(u8, widget.text, "Filter")) saw_filter = true;
        }
        const found = caption orelse return error.CaptionMissing;
        // The label says what it shows, with no call site having to register it…
        try std.testing.expectEqualStrings("Cast Shadows", found.text);
        // …and a text entry's placeholder is on the dump too (on its text layout).
        try expect(saw_filter);

        // The margin rect is the border rect grown by exactly the margin, in
        // LOGICAL pixels at either scale.
        const margin = found.margin orelse return error.MarginMissing;
        const border = found.border;
        try std.testing.expectApproxEqAbs(@as(f32, 3), border.x - margin.x, 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, 5), border.y - margin.y, 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, 7), margin.right() - border.right(), 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, 11), margin.bottom() - border.bottom(), 0.01);

        // Both doors print them: the JSON as a `margin` rect and a `text`…
        var json: std.Io.Writer.Allocating = .init(allocator);
        defer json.deinit();
        try ui_dump.write(&dump, &json.writer, .json);
        try expect(std.mem.indexOf(u8, json.written(), "\"margin\":{\"x\":") != null);
        try expect(std.mem.indexOf(u8, json.written(), "\"text\":\"Cast Shadows\"") != null);
        // …and the tree as `m=` beside `b=`, and the text in quotes.
        var tree: std.Io.Writer.Allocating = .init(allocator);
        defer tree.deinit();
        try ui_dump.write(&dump, &tree.writer, .tree);
        var caption_line: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, tree.written(), '\n');
        while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, "#caption ") != null) caption_line = line;
        }
        const line = caption_line orelse return error.CaptionLineMissing;
        try expect(std.mem.indexOf(u8, line, " m=") != null);
        try expect(std.mem.indexOf(u8, line, "\"Cast Shadows\"") != null);
    }
}

test "the dump of a live frame is the editor's, not the HUD's of the game in its picture" {
    const ops_mod = @import("../ops/ops.zig");
    const tags = [_][]const u8{ @import("preview_pane.zig").toolbar_tag, @import("chat_pane.zig").composer_tag };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "game" });
    defer allocator.free(root);
    // Its HUD counts the coins, in a dvui window of its own.
    var project = try ops_mod.Project.createWithOptions(allocator, root, "platformer", "Live", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, @import("../util/blocking_io.zig").io(), root);
    defer session.deinit();
    try session.loadDefaultScene();
    var run = try ui_dump.Run.openWith(allocator, session, .shell, .{ .scale = 1, .live_preview = true });
    defer run.deinit();
    var dump = try run.capture(allocator);
    defer dump.deinit();
    var found: [tags.len]usize = @splat(0);
    for (dump.frame.widgets) |*widget| {
        errdefer std.debug.print("{d} widgets, one says \"{s}\"\n", .{ dump.frame.widgets.len, widget.text });
        try expect(std.mem.indexOf(u8, widget.text, "Coins:") == null);
        for (tags, &found) |tag, *count| count.* += @intFromBool(std.mem.eql(u8, widget.tag, tag));
    }
    try expectEqual([tags.len]usize{ 1, 1 }, found);
}

/// What opening the editor may take of a stack. A program's first thread has 16 MB,
/// and what called it lies on it as well.
const most_stack = 4 * 1024 * 1024;

/// The editor, opened and closed again each way there is.
const Opened = struct {
    const ops_mod = @import("../ops/ops.zig");
    const Shell = @import("shell.zig").Shell;

    session: *ops_mod.Session,
    harness: *harness_mod.Harness,
    /// Where the editor keeps its shell: on the heap (`ProjectRuntime`).
    shell: *Shell,

    fn panes(self: Opened) !void {
        var run = try ui_dump.Run.openWith(allocator, self.session, .drawer, .{});
        run.deinit();
    }

    fn sheet(self: Opened) !void {
        var run = try ui_dump.Run.openWith(allocator, self.session, .graph, .{});
        run.deinit();
    }

    fn editor(self: Opened) !void {
        const device = self.harness.device;
        try self.shell.init(allocator, device.device, device.queue, device.instance, &self.harness.overlay.renderer, self.session, null, null);
        self.shell.deinit();
    }
};

test "the editor opens in a small part of a program's stack: its panes, a sheet over them, and the editor's own shell" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "game" });
    defer allocator.free(root);
    var project = try Opened.ops_mod.Project.createWithOptions(allocator, root, "sandbox3d", "Stack", .{ .git = false });
    project.deinit();
    const session = try Opened.ops_mod.Session.open(allocator, @import("../util/blocking_io.zig").io(), root);
    defer session.deinit();
    try session.loadDefaultScene();
    var harness = try harness_mod.openShared(allocator, 400, 200);
    defer harness.deinit();
    const shell = try allocator.create(Opened.Shell);
    defer allocator.destroy(shell);

    const opened: Opened = .{ .session = session, .harness = &harness, .shell = shell };
    inline for (.{ "panes", "sheet", "editor" }) |way| {
        // A room deeper than the panes ever went (12 MB): what goes below its room can leave
        // the room's last words as they were, and is then said to take less than the room.
        const taken = try @import("../harness/stack_depth.zig").of(4 * most_stack, opened, @field(Opened, way));
        errdefer std.debug.print("{s}: {d} KB or more of the stack\n", .{ way, taken / 1024 });
        try expect(taken < most_stack);
    }
}

test "the text registry is a widget-id lookup, and it is emptied between dumps" {
    ui_dump.clearText();
    ui_dump.noteText(1234, "Cast Shadows");
    var harness = try harness_mod.openShared(allocator, 400, 200);
    defer harness.deinit();
    var toy: Toy = .{};
    for (0..3) |_| {
        try harness.open();
        toy.draw();
        try harness.close();
    }
    var dump = try ui_dump.captureUi(allocator, &harness, &toy, .{});
    defer dump.deinit();
    // No widget in the toy has that id, so nothing carries the registered text
    // — the registry never guesses. (The toy's label still says what it
    // draws: that comes from dvui's capture, not from the registry.)
    var labelled: usize = 0;
    for (dump.frame.widgets) |widget| {
        try expect(!std.mem.eql(u8, widget.text, "Cast Shadows"));
        if (widget.text.len > 0) {
            try std.testing.expectEqualStrings("a label that is much too long for sixty pixels", widget.text);
            labelled += 1;
        }
    }
    try expectEqual(@as(usize, 1), labelled);
    ui_dump.clearText();
}

// ─── The live editor's `/ui-dump` ───────────────────────────────────────────

test "/ui-dump arms a capture and writes the tree and the JSON two frames later" {
    const ops_mod = @import("../ops/ops.zig");
    const project_mod = @import("../project/project.zig");
    const blocking_io = @import("../util/blocking_io.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try project_mod.Project.createWithOptions(allocator, root, "sandbox3d", "UiLive", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();

    var run = try ui_dump.Run.open(allocator, session, .shell, 1, .rest);
    defer run.deinit();
    // The live editor's window IS dvui's primary one; the harness's is not, and
    // only a primary window starts a capture (`captureUi` flips it for the same
    // reason).
    const window = run.harness.window();
    const was_primary = window.is_primary;
    window.is_primary = true;
    defer window.is_primary = was_primary;

    run.scene.chat.ui_dump.arm();
    // Frame one fills the capture, frame two reads it at the top of
    // `ChatPane.draw`.
    try run.settle(3);

    var tree_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tree_path = try std.fmt.bufPrint(&tree_path_buffer, "{s}/.zigame/ui/frame-1.tree", .{root});
    const tree = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, tree_path, allocator, .limited(4 << 20));
    defer allocator.free(tree);
    try expect(std.mem.indexOf(u8, tree, "# zigame ui dump — pane=shell") != null);
    try expect(std.mem.indexOf(u8, tree, "chat_pane.zig:") != null);

    var json_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const json_path = try std.fmt.bufPrint(&json_path_buffer, "{s}/.zigame/ui/frame-1.json", .{root});
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, json_path, allocator, .limited(16 << 20));
    defer allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    try expect(parsed.value.object.get("count").?.integer > 10);

    // The capture is spent: a second poll writes nothing new.
    try expectEqual(@as(u32, 1), run.scene.chat.ui_dump.written);
    try run.settle(2);
    try expectEqual(@as(u32, 1), run.scene.chat.ui_dump.written);
}

// ─── Words a label cuts with "…" ────────────────────────────────────────────

/// The words the conflict sheet's note said until 587cf962: an explanation
/// with no full stop at its end.
const unpunctuated_note = "both changed the same lines; a choice keeps that side's lines there and both sides' changes everywhere else";

/// That note as the sheet drew it: an ellipsized label expanding across a row
/// far narrower than its words (`merge_sheet.zig`, 2026-12-11).
const CutNote = struct {
    pub fn draw(self: *CutNote) void {
        _ = self;
        var row = dvui.box(@src(), .{ .dir = .vertical }, .{
            .rect = .{ .x = 10, .y = 10, .w = 160, .h = 40 },
            .name = "Box",
        });
        defer row.deinit();
        dvui.labelNoFmt(@src(), unpunctuated_note, .{ .ellipsize = true }, .{ .expand = .horizontal });
    }
};

/// The frame `body` draws, captured after dvui's two layout passes settle.
fn dumpBody(body: anytype, scale: f32) !ui_dump.Dump {
    var harness = try harness_mod.openShared(allocator, 400, 200);
    defer harness.deinit();
    harness.scale = scale;
    for (0..3) |_| {
        try harness.open();
        body.draw();
        try harness.close();
    }
    return ui_dump.captureUi(allocator, &harness, body, .{ .pane = .shell, .scale = scale });
}

/// The one label in `dump` that shows `text`.
fn labelShowing(dump: *const ui_dump.Dump, text: []const u8) !*const ui_lint.Widget {
    for (dump.frame.widgets) |*widget| {
        if (std.mem.eql(u8, widget.name, "Label") and std.mem.eql(u8, widget.text, text)) return widget;
    }
    return error.LabelMissing;
}

test "words a label cuts with an ellipsis are a wordsCut finding, full stop or not" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var note: CutNote = .{};
        var dump = try dumpBody(&note, scale);
        defer dump.deinit();
        const label = try labelShowing(&dump, unpunctuated_note);
        // The dump sees the cut: the label asked for its whole words and was
        // given the row's 160 px…
        const cut = ui_lint.labelCut(label);
        try expect(cut > 300);
        // …and the check every blessed surface runs reports all of it.
        try std.testing.expectEqual(cut, ui_lint.wordsCut(dump.frame.widgets, label));
        try expect(!label.may_cut);
    }
}

const long_path = "assets/models/characters/the_knight_in_rusted_armour/the_knight_in_rusted_armour.glb";
const cut_sentence = "Both sides changed these lines, so a choice keeps one side's lines here.";

/// A path and a full-stopped sentence, each drawn as words that stay on one
/// line (`theme_dvui.oneLine`) in a row far narrower than they are.
const OneLines = struct {
    pub fn draw(self: *OneLines) void {
        _ = self;
        var row = dvui.box(@src(), .{ .dir = .vertical }, .{
            .rect = .{ .x = 10, .y = 10, .w = 160, .h = 80 },
            .name = "Box",
        });
        defer row.deinit();
        theme_dvui.oneLine(@src(), long_path, .{}, .{ .expand = .horizontal });
        theme_dvui.oneLine(@src(), cut_sentence, .{}, .{ .expand = .horizontal });
    }
};

test "a path drawn as one line may end in an ellipsis, a sentence drawn so may not" {
    var lines: OneLines = .{};
    var dump = try dumpBody(&lines, 1.75);
    defer dump.deinit();

    const path = try labelShowing(&dump, long_path);
    try expect(path.may_cut);
    try expect(ui_lint.labelCut(path) > 100);
    try std.testing.expectEqual(@as(f32, 0), ui_lint.wordsCut(dump.frame.widgets, path));

    const sentence = try labelShowing(&dump, cut_sentence);
    try expect(sentence.may_cut);
    try expect(ui_lint.wordsCut(dump.frame.widgets, sentence) > 100);

    // Both doors say which labels were drawn so.
    var json: std.Io.Writer.Allocating = .init(allocator);
    defer json.deinit();
    try ui_dump.write(&dump, &json.writer, .json);
    try expect(std.mem.indexOf(u8, json.written(), "\"may_cut\":true") != null);
    var tree: std.Io.Writer.Allocating = .init(allocator);
    defer tree.deinit();
    try ui_dump.write(&dump, &tree.writer, .tree);
    var marked: usize = 0;
    var lines_of_tree = std.mem.splitScalar(u8, tree.written(), '\n');
    while (lines_of_tree.next()) |line| {
        if (std.mem.startsWith(u8, line, "#")) continue;
        if (std.mem.indexOf(u8, line, " one-line") != null) marked += 1;
    }
    try expectEqual(@as(usize, 2), marked);

    // The mark is the frame's: a dump of a frame that drew none has none.
    var note: CutNote = .{};
    var plain = try dumpBody(&note, 1.75);
    defer plain.deinit();
    for (plain.frame.widgets) |widget| try expect(!widget.may_cut);
}

test "the CLI's pane names and the dump's are the same list" {
    // `cli/args.zig` is core-tier and may not import the editor, so it mirrors
    // `Pane` by hand; this is the test that says so out loud.
    const args = @import("../cli/args.zig");
    const cli_names = std.meta.fieldNames(args.UiPane);
    const dump_names = std.meta.fieldNames(ui_dump.Pane);
    try expectEqual(dump_names.len, cli_names.len);
    for (cli_names, dump_names) |from_cli, from_dump| {
        try std.testing.expectEqualStrings(from_dump, from_cli);
    }
}
