//! **A sheet that fits what is in it, while it opens, closes and changes**
//! (docs/EDITOR.md → "Sheets", "Motion"). `sheet_fit_tests.zig` measures sheets
//! at rest; here are the frames between: a closing sheet keeps its height, a
//! list scrolls only once the window is full, what was clicked stays under the
//! pointer, and the smallest window keeps the buttons in reach.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const theme_dvui = @import("theme_dvui.zig");
const fixture = @import("sheet_blur_tests.zig");
const harness_mod = @import("pane_test_harness.zig");
const preview_sheets = @import("preview_sheets.zig");
const preview_pane = @import("preview_pane.zig");
const prefabs_sheet = @import("prefabs_sheet.zig");
const scenes_sheet = @import("scenes_sheet.zig");
const camera_sheet = @import("camera_sheet.zig");
const sound_sheet = @import("sound_sheet.zig");
const style_sheet = @import("style_sheet.zig");
const screens_sheet = @import("screens_sheet.zig");
const state_graph_sheet = @import("state_graph_sheet.zig");
const upgrade_card = @import("upgrade_card.zig");
const merge_sheet = @import("merge_sheet.zig");
const lane_views_demo = @import("lane_views_demo.zig");
const ui_lint = @import("ui_lint.zig");
const console = @import("console.zig");
const keyboard_focus = @import("keyboard_focus.zig");
const log_buffer = @import("../ops/log_buffer.zig");
const layout = @import("layout.zig");
const upgrade = @import("../project/upgrade.zig");
const upgrade_ops = @import("../ops/upgrade_ops.zig");
const Shell = @import("shell.zig").Shell;
const Session = @import("../ops/ops.zig").Session;

const allocator = std.testing.allocator;
const Editor = fixture.Editor;
const Harness = harness_mod.Harness;
const Sheet = preview_sheets.Sheet;
const Rect = dvui.Rect.Physical;

/// A sheet as tall as what is in it: its panel's tag and, when it has them, its
/// list's and that of the button under it.
const Fitted = struct {
    sheet: Sheet,
    tag: []const u8,
    list: ?[]const u8 = null,
    button: ?[]const u8 = null,

    fn name(self: Fitted) []const u8 {
        return @tagName(self.sheet);
    }
};

const sheets = [_]Fitted{
    .{ .sheet = .scenes, .tag = scenes_sheet.sheet_tag, .list = scenes_sheet.list_tag, .button = scenes_sheet.new_tag },
    .{ .sheet = .camera, .tag = camera_sheet.sheet_tag, .list = camera_sheet.list_tag, .button = camera_sheet.save_tag },
    .{ .sheet = .prefabs, .tag = prefabs_sheet.sheet_tag, .list = prefabs_sheet.list_tag, .button = prefabs_sheet.make_tag },
    .{ .sheet = .sound, .tag = sound_sheet.sheet_tag, .list = sound_sheet.list_tag, .button = sound_sheet.save_tag },
    .{ .sheet = .style, .tag = style_sheet.sheet_tag },
    .{ .sheet = .screens, .tag = screens_sheet.sheet_tag },
    .{ .sheet = .snapshots, .tag = preview_pane.snapshot_sheet_tag },
    .{ .sheet = .@"state-graph", .tag = state_graph_sheet.sheet_tag },
    .{ .sheet = .upgrade, .tag = upgrade_card.card_tag },
};

/// Frames a sheet needs to come in, to fit what is in it and to come to rest.
const settled = 24;

/// The room every sheet leaves between itself and the picture's edges, both
/// sides together, in logical pixels.
const margins: f32 = 24;

/// The tallest band with nothing in it that a sheet may have (`sheet_fit_tests`).
const most_empty: f32 = 40;

// ─── What a test does and reads ─────────────────────────────────────────────

/// A press and a release at a point, in one frame.
const Click = struct {
    at: dvui.Point.Physical,

    pub fn send(self: Click, harness: *Harness) !void {
        try harness.moveTo(self.at.x, self.at.y);
        try harness.press();
        try harness.release();
    }
};

/// The wheel turned down at a point.
const Wheel = struct {
    at: dvui.Point.Physical,

    pub fn send(self: Wheel, harness: *Harness) !void {
        try harness.moveTo(self.at.x, self.at.y);
        try harness.wheel(-100);
    }
};

/// Where the widget tagged `tag` is in the frame just drawn; null when that
/// frame has none (a tag is kept one frame longer).
fn drawn(editor: *Editor, tag: []const u8) ?Rect {
    const found = editor.harness.window().tags.map.get(tag) orelse return null;
    return if (found.used) found.inner.rect else null;
}

/// How tall that widget is, in logical pixels.
fn heightOf(editor: *Editor, tag: []const u8) ?f32 {
    const rect = drawn(editor, tag) orelse return null;
    return rect.h / editor.harness.naturalScale();
}

/// The height it asked for, in logical pixels.
fn asked(editor: *Editor, tag: []const u8) ?f32 {
    const window = editor.harness.window();
    const found = window.tags.get(tag) orelse return null;
    const size = window.min_sizes.get(found.id) orelse return null;
    return size.h;
}

/// The height a sheet needs to show all that is in it.
fn neededBy(editor: *Editor, one: Fitted) !f32 {
    const panel = asked(editor, one.tag) orelse return error.NoSheet;
    const list = if (one.list) |tag| (asked(editor, tag) orelse return error.NoList) - layout.list_viewport else 0;
    return panel + @max(0, list);
}

/// How many of the words in `panel` end in "…" for want of room, and which.
fn cutWordsIn(widgets: []const ui_lint.Widget, panel: Rect, what: []const u8, scale: f32) usize {
    var count: usize = 0;
    for (widgets) |*widget| {
        if (!widget.visible) continue;
        const middle = widget.physical.y + widget.physical.h / 2;
        const centre = widget.physical.x + widget.physical.w / 2;
        if (middle < panel.y or middle > panel.y + panel.h or centre < panel.x or centre > panel.x + panel.w) continue;
        const cut = ui_lint.wordsCut(widgets, widget);
        if (cut == 0) continue;
        std.debug.print("{s} at {d}: \"{s}\" ({s}:{d}) is cut by {d:.1} px\n", .{ what, scale, widget.text[0..@min(widget.text.len, 60)], widget.src_file, widget.src_line, cut });
        count += 1;
    }
    return count;
}

/// The same for the frame just drawn.
fn cutWords(editor: *Editor, tag: []const u8, what: []const u8) !usize {
    const panel = drawn(editor, tag) orelse return error.NoSheet;
    var result = try editor.harness.lintUi(editor.scene, allocator);
    defer result.dump.deinit();
    defer result.findings.deinit();
    return cutWordsIn(result.dump.frame.widgets, panel, what, editor.harness.scale);
}

/// The height the window has for a sheet.
fn roomIn(editor: *Editor) !f32 {
    const picture = editor.scene.preview.content_rect orelse return error.NoPicture;
    return picture.h / editor.harness.naturalScale() - margins;
}

/// The middle of the close cross: the last square of the panel's first row.
fn crossOf(editor: *Editor, panel: Rect) dvui.Point.Physical {
    const inset = 31 * editor.harness.naturalScale();
    return .{ .x = panel.x + panel.w - inset, .y = panel.y + inset };
}

fn openAndSettle(editor: *Editor, sheet: Sheet) !void {
    fixture.openSheet(&editor.scene.preview, sheet);
    try editor.frames(settled);
}

fn closeAndSettle(editor: *Editor) !void {
    editor.scene.preview.closeSheets();
    try editor.frames(settled);
}

/// One frame in whose layout pass `sheet` is asked for once the panes are
/// drawn, as a command typed in the chat asks for it (`Shell.handOverSheets`).
fn askFor(editor: *Editor, sheet: Sheet) !void {
    const harness = &editor.harness;
    editor.scene.pass = .settle;
    try harness.openSettle();
    editor.scene.draw();
    fixture.openSheet(&editor.scene.preview, sheet);
    try harness.closeSettle();
    editor.scene.pass = .visible;
    try harness.open();
    editor.scene.draw();
    try harness.close();
}

const long_name: [100]u8 = @splat('a');

/// `count` rows in a sheet's list, named with two digits and `letters` more.
fn fill(editor: *Editor, sheet: Sheet, count: usize, letters: usize) !void {
    const preview = &editor.scene.preview;
    var buffer: [128]u8 = undefined;
    switch (sheet) {
        .scenes => {
            const list = &preview.scenes_sheet;
            list.count = @min(count, list.rows.len);
            for (list.rows[0..list.count], 0..) |*row, index| {
                const path = try std.fmt.bufPrint(&buffer, "scenes/{s}{d:0>2}.json", .{ long_name[0..letters], index });
                row.* = .{};
                @memcpy(row.path_text[0..path.len], path);
                row.path_len = @intCast(path.len);
            }
        },
        .prefabs => {
            const list = &preview.prefabs_sheet;
            list.count = @min(count, list.rows.len);
            for (list.rows[0..list.count], 0..) |*row, index| {
                const path = try std.fmt.bufPrint(&buffer, "prefabs/{s}{d:0>2}.json", .{ long_name[0..letters], index });
                row.* = .{ .entities = 1 };
                @memcpy(row.path_buffer[0..path.len], path);
                row.path_len = path.len;
            }
        },
        .screens => {
            const list = &preview.screens_sheet;
            list.count = @min(count, list.rows.len);
            for (list.rows[0..list.count], 0..) |*row, index| {
                row.* = .{};
                _ = try std.fmt.bufPrint(&row.name, "{s}{d:0>2}", .{ long_name[0..letters], index });
                _ = try std.fmt.bufPrint(&row.path, "scenes/screen{d:0>2}.json", .{index});
            }
        },
        .snapshots => {
            preview.snapshot_row_count = @min(count, preview.snapshot_rows.len);
            for (preview.snapshot_rows[0..preview.snapshot_row_count], 0..) |*row, index| {
                row.* = .{};
                row.name_len = (try std.fmt.bufPrint(&row.name, "{s}{d:0>2}", .{ long_name[0..letters], index })).len;
                row.detail_len = (try std.fmt.bufPrint(&row.detail, "scenes/main.json · frame {d}", .{index * 100})).len;
            }
        },
        .camera => for (preview.camera_sheet.rows[0..@min(count, preview.camera_sheet.rows.len)], 0..) |*row, index| {
            row.* = .{ .filled = true };
            const name = try std.fmt.bufPrint(&buffer, "{s}{d:0>2}", .{ long_name[0..letters], index });
            @memcpy(row.name_text[0..name.len], name);
            row.name_len = @intCast(name.len);
        },
        else => {},
    }
}

/// What the picture of a panel says of its layout, in logical pixels.
const Measured = struct {
    /// The tallest band in which every pixel is the panel's own colour.
    band: f32,
    /// How far from the panel's left edge its title starts, and the first of
    /// everything on it.
    title: f32,
    left: f32,
};

/// Measures `area` in the frame just drawn.
fn measure(editor: *Editor, area: Rect) !Measured {
    const harness = &editor.harness;
    const image = try harness.readback(allocator);
    defer allocator.free(image);
    const scale = harness.naturalScale();
    const inset = 8 * scale;
    const left: usize = @intFromFloat(area.x + inset);
    const right: usize = @intFromFloat(area.x + area.w - inset);
    var tallest: usize = 0;
    var band: usize = 0;
    var lines: usize = 0;
    var title: usize = right;
    var leftmost: usize = right;
    for (@as(usize, @intFromFloat(area.y + inset))..@as(usize, @intFromFloat(area.y + area.h - inset))) |row| {
        const plain = image[(row * harness.width + left) * 4 ..][0..3].*;
        const first: ?usize = for (left..right) |column| {
            const here = image[(row * harness.width + column) * 4 ..][0..3].*;
            for (here, plain) |one, other| {
                if (@abs(@as(i32, one) - @as(i32, other)) > 3) break;
            } else continue;
            break column;
        } else null;
        if (first) |column| {
            if (band > 0) lines += 1;
            leftmost = @min(leftmost, column);
            if (lines == 1) title = @min(title, column);
        }
        band = if (first == null) band + 1 else 0;
        tallest = @max(tallest, band);
    }
    return .{
        .band = @as(f32, @floatFromInt(tallest)) / scale,
        .title = (@as(f32, @floatFromInt(title)) - area.x) / scale,
        .left = (@as(f32, @floatFromInt(leftmost)) - area.x) / scale,
    };
}

// ─── Closing ────────────────────────────────────────────────────────────────

/// The heights a panel is drawn at from the frame just drawn until it is gone.
const WayOut = struct {
    first: f32 = 0,
    smallest: f32 = std.math.floatMax(f32),
    tallest: f32 = 0,
    frames: usize = 0,

    fn watch(editor: *Editor, tag: []const u8) !WayOut {
        var out: WayOut = .{};
        while (out.frames < settled) : (out.frames += 1) {
            const height = heightOf(editor, tag) orelse break;
            if (out.frames == 0) out.first = height;
            out.smallest = @min(out.smallest, height);
            out.tallest = @max(out.tallest, height);
            try editor.frames(1);
        }
        return out;
    }

    /// Whether the panel was as tall as before on every frame of it.
    fn kept(self: WayOut, before: f32) bool {
        return self.frames > 0 and @abs(self.smallest - before) <= 1 and @abs(self.tallest - before) <= 1;
    }
};

test "sheet_fit: a sheet closed with Esc or its cross keeps its height until it is gone" {
    var failed: usize = 0;
    const editor = try Editor.create("platformer_game", 1280, 720, 1);
    defer editor.destroy();
    // Motion on, as the editor starts: a closed sheet is drawn while it fades.
    editor.harness.motion = true;
    try editor.frames(4);
    for (sheets) |one| {
        for ([_]enum { escape, cross }{ .escape, .cross }) |way| {
            try openAndSettle(editor, one.sheet);
            const before = drawn(editor, one.tag) orelse return error.NoSheet;
            const pictured = one.sheet == .scenes and way == .escape;
            if (pictured) {
                editor.harness.drawn = true;
                try editor.frames(3);
                try editor.save("sheets-fit-review/closing-0-open.png", .{});
            }
            switch (way) {
                .escape => try editor.press(.escape, .none),
                .cross => try editor.frameWith(Click{ .at = crossOf(editor, before) }),
            }
            if (pictured) {
                try editor.save("sheets-fit-review/closing-1-the-frame-it-closes.png", .{});
                editor.harness.drawn = false;
            }
            if (one.sheet.isOpen(&editor.scene.preview)) {
                std.debug.print("{s}: {s} does not close it\n", .{ one.name(), @tagName(way) });
                failed += 1;
                try closeAndSettle(editor);
                continue;
            }
            const out = try WayOut.watch(editor, one.tag);
            if (out.kept(before.h)) continue;
            std.debug.print("{s} closed by {s}: {d:.0} px tall, {d:.0} on the frame it closes\n", .{ one.name(), @tagName(way), before.h, out.first });
            failed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "sheet_fit: a sheet a row of which is picked keeps its height until it is gone" {
    var failed: usize = 0;
    const editor = try Editor.create("platformer_game", 1280, 720, 1);
    defer editor.destroy();
    editor.harness.motion = true;
    const ops = editor.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(10);
    for ([_][]const u8{ "one", "two", "three", "four" }) |name| try ops.snapshot(.{ .name = name });
    try ops.setPlayState(.stopped);
    try editor.frames(4);
    const picks = [_]struct { sheet: Sheet, tag: []const u8, row: []const u8 }{
        .{ .sheet = .screens, .tag = screens_sheet.sheet_tag, .row = "screens.first" },
        .{ .sheet = .snapshots, .tag = preview_pane.snapshot_sheet_tag, .row = preview_pane.snapshot_row_tag },
    };
    for (picks) |one| {
        try openAndSettle(editor, one.sheet);
        const before = heightOf(editor, one.tag) orelse return error.NoSheet;
        const row = drawn(editor, one.row) orelse return error.NoRow;
        try editor.frameWith(Click{ .at = row.center() });
        try std.testing.expect(!one.sheet.isOpen(&editor.scene.preview));
        const out = try WayOut.watch(editor, one.tag);
        if (out.kept(before)) continue;
        std.debug.print("{s}: {d:.0} px tall, {d:.0} on the frame a row is picked\n", .{ @tagName(one.sheet), before, out.first });
        failed += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

// ─── Opening ────────────────────────────────────────────────────────────────

test "sheet_fit: a sheet has its height on the first frame a person sees of it" {
    var failed: usize = 0;
    for ([_]bool{ true, false }) |motion| {
        const editor = try Editor.create("platformer_game", 1280, 720, 1);
        defer editor.destroy();
        editor.harness.motion = motion;
        try editor.frames(4);
        for (sheets) |one| {
            try askFor(editor, one.sheet);
            // With motion the first frame is where the fade starts: nothing shows.
            if (motion) try editor.frames(1);
            // Out of the window, or not there yet, nothing shows of it either.
            const seen = if (drawn(editor, one.tag)) |rect| rect.y + rect.h > 0 else false;
            const first = if (seen) heightOf(editor, one.tag).? else 0;
            try editor.frames(1);
            const second = heightOf(editor, one.tag) orelse return error.NoSheet;
            try editor.frames(settled);
            const last = heightOf(editor, one.tag) orelse return error.NoSheet;
            if ((seen and @abs(first - last) > 1) or @abs(second - last) > 1) {
                std.debug.print("{s}, motion {}: {d:.0} px on the first frame, {d:.0} on the second, {d:.0} at rest\n", .{ one.name(), motion, first, second, last });
                failed += 1;
            }
            try closeAndSettle(editor);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

// ─── Room ───────────────────────────────────────────────────────────────────

test "sheet_fit: a list scrolls only when the window has no room for it" {
    var failed: usize = 0;
    const cases = [_]struct { height: f32, scenes: usize, prefabs: usize, screens: usize, snapshots: usize }{
        .{ .height = 720, .scenes = 12, .prefabs = 8, .screens = 12, .snapshots = 10 },
        .{ .height = 1600, .scenes = 24, .prefabs = 24, .screens = 24, .snapshots = 24 },
    };
    for (cases) |case| {
        const editor = try Editor.create("empty", 1280, case.height, 1);
        defer editor.destroy();
        try editor.frames(4);
        for (sheets) |one| {
            const rows = switch (one.sheet) {
                .scenes => case.scenes,
                .prefabs => case.prefabs,
                .screens => case.screens,
                .snapshots => case.snapshots,
                else => 0,
            };
            fixture.openSheet(&editor.scene.preview, one.sheet);
            try fill(editor, one.sheet, rows, 5);
            try editor.framesToPicture(settled);
            try editor.save("sheets-fit-review/{s}-{d}-rows-in-{d}.png", .{ one.name(), rows, case.height });
            const height = heightOf(editor, one.tag) orelse return error.NoSheet;
            const needed = try neededBy(editor, one);
            const room = try roomIn(editor);
            if (height + 1 >= @min(needed, room)) continue;
            std.debug.print("{s} with {d} rows in a window {d} px tall: the sheet stops at {d:.0} px, {d:.0} would show every row and {d:.0} are free\n", .{ one.name(), rows, case.height, height, needed, room });
            failed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

const small_machine =
    \\{
    \\  "parameters": [{ "name": "speed" }],
    \\  "states": [{ "name": "Idle", "clip": "Idle" }, { "name": "Walk", "clip": "Walk" }],
    \\  "transitions": [
    \\    { "from": "Idle", "to": "Walk", "when": "speed > 0.1" },
    \\    { "from": "Walk", "to": "Idle", "when": "speed <= 0.1" }
    \\  ]
    \\}
;

/// Opens the state graph on a character with `components` and returns the tallest
/// empty band of the sheet.
fn graphBand(editor: *Editor, name: []const u8, components: []const u8) !f32 {
    const hero = try editor.session.ops().spawn(.{ .name = "Hero", .components_json = components });
    editor.scene.preview.openStateGraph(hero);
    try editor.framesToPicture(settled);
    try editor.save("sheets-fit-review/state-graph-{s}.png", .{name});
    const panel = drawn(editor, state_graph_sheet.sheet_tag) orelse return error.NoSheet;
    const band = (try measure(editor, panel)).band;
    std.debug.print("state graph, machine {s}: {d:.0} px of its {d:.0} are empty in one piece\n", .{ name, band, panel.h });
    return band;
}

test "sheet_fit: the state graph says in a small sheet that a machine is missing or not set" {
    theme_dvui.setBackdropCapture(false);
    defer theme_dvui.setBackdropCapture(null);
    const editor = try Editor.create("empty", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(4);
    const missing = try graphBand(editor, "missing", "{\"AnimationStates\":{\"machine\":\"assets/animations/none.states.json\"}}");
    const not_set = try graphBand(editor, "not-set", "{\"AnimationStates\":{}}");
    try std.testing.expect(missing <= most_empty and not_set <= most_empty);
}

test "sheet_fit: the state graph of a machine of two states has no hole in it" {
    theme_dvui.setBackdropCapture(false);
    defer theme_dvui.setBackdropCapture(null);
    const editor = try Editor.create("empty", 1280, 720, 1);
    defer editor.destroy();
    try editor.session.project.writeFile("assets/animations/small.states.json", small_machine);
    try editor.frames(4);
    try std.testing.expect(try graphBand(editor, "small", "{\"AnimationStates\":{\"machine\":\"assets/animations/small.states.json\"}}") <= most_empty);
}

// ─── Changing ───────────────────────────────────────────────────────────────

test "sheet_fit: what was clicked stays under the pointer when a sheet's content changes" {
    var failed: usize = 0;
    // Room for the tallest of them.
    const editor = try Editor.create("platformer_game", 1280, 840, 1);
    defer editor.destroy();
    try editor.frames(4);
    const clicks = [_]struct { sheet: Sheet, tag: []const u8, clicked: []const u8 }{
        .{ .sheet = .sound, .tag = sound_sheet.sheet_tag, .clicked = "sounds.mode.music" },
        .{ .sheet = .sound, .tag = sound_sheet.sheet_tag, .clicked = "sounds.mode.sound" },
        .{ .sheet = .style, .tag = style_sheet.sheet_tag, .clicked = "style.toon" },
        .{ .sheet = .style, .tag = style_sheet.sheet_tag, .clicked = "style.painterly" },
        .{ .sheet = .scenes, .tag = scenes_sheet.sheet_tag, .clicked = "scenes.duplicate.0" },
    };
    for (clicks) |one| {
        if (!one.sheet.isOpen(&editor.scene.preview)) try openAndSettle(editor, one.sheet);
        const before = heightOf(editor, one.tag) orelse return error.NoSheet;
        const at = drawn(editor, one.clicked) orelse return error.NoButton;
        try editor.frameWith(Click{ .at = at.center() });
        try editor.framesToPicture(settled);
        try editor.save("sheets-fit-review/after-{s}.png", .{one.clicked});
        const after = heightOf(editor, one.tag) orelse return error.NoSheet;
        const now = drawn(editor, one.clicked) orelse return error.NoButton;
        if (@abs(now.y - at.y) <= 1) continue;
        std.debug.print("{s}: the sheet goes from {d:.0} to {d:.0} px and the button {d:.0} px away from the pointer\n", .{ one.clicked, before, after, now.y - at.y });
        failed += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "sheet_fit: a rename field is whole on the frame it opens" {
    var failed: usize = 0;
    const editor = try Editor.create("platformer_game", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(4);
    const renames = [_]struct { sheet: Sheet, button: []const u8, field: []const u8 }{
        .{ .sheet = .scenes, .button = "scenes.rename.0", .field = scenes_sheet.name_field_tag },
        .{ .sheet = .camera, .button = "camera.rename.1", .field = camera_sheet.name_field_tag },
    };
    for (renames) |one| {
        fixture.openSheet(&editor.scene.preview, one.sheet);
        if (one.sheet == .camera) try fill(editor, .camera, 3, 5);
        try editor.frames(settled);
        const button = drawn(editor, one.button) orelse return error.NoButton;
        try editor.frameWith(Click{ .at = button.center() });
        const first = heightOf(editor, one.field) orelse 0;
        try editor.frames(settled);
        const last = heightOf(editor, one.field) orelse return error.NoField;
        if (first + 1 >= last) continue;
        std.debug.print("{s}: the field is {d:.0} px tall on the frame it opens, {d:.0} at rest\n", .{ @tagName(one.sheet), first, last });
        failed += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

// ─── The edges: the smallest window, long names, the keyboard, every scale ──

/// How many sheets lose what they must keep in the smallest window: their place
/// in the picture, a whole button, or room for a row of their list.
pub fn faultsInTheSmallestWindow(scales: []const f32) !usize {
    var failed: usize = 0;
    for (scales) |scale| {
        const editor = try Editor.create("platformer_game", Shell.min_window_width, Shell.min_window_height, scale);
        defer editor.destroy();
        try editor.frames(4);
        for (sheets) |one| {
            fixture.openSheet(&editor.scene.preview, one.sheet);
            if (one.sheet == .prefabs) try fill(editor, .prefabs, 3, 5);
            try editor.framesToPicture(settled);
            try editor.save("sheets-fit-review/smallest-{s}@{d}.png", .{ one.name(), scale });
            const panel = drawn(editor, one.tag) orelse return error.NoSheet;
            const picture = editor.scene.preview.content_rect orelse return error.NoPicture;
            if (panel.y < picture.y or panel.y + panel.h > picture.y + picture.h) {
                std.debug.print("{s} at {d}: the sheet leaves the picture\n", .{ one.name(), scale });
                failed += 1;
            }
            switch (one.sheet) {
                // Under these lists stands a hint of one line, which is cut there.
                .scenes, .camera, .prefabs => {},
                else => failed += try cutWords(editor, one.tag, one.name()),
            }
            const foot = drawn(editor, one.button orelse continue) orelse return error.NoButton;
            // What the list is left with once everything else has its height.
            const list = panel.h / scale - (asked(editor, one.tag) orelse return error.NoSheet) + layout.list_viewport;
            // A button pushed out has no height left, and still ends inside the sheet.
            const button = foot.h / scale;
            if (button + 1 >= layout.control_height and foot.y + foot.h <= panel.y + panel.h and list >= layout.control_height) continue;
            std.debug.print("{s} at {d}: {d:.0} px of its button and {d:.0} px of its list are in sight\n", .{ one.name(), scale, button, list });
            failed += 1;
        }
    }
    return failed;
}

test "sheet_fit: the smallest window keeps every sheet's buttons, a row of its list and its words in sight" {
    try std.testing.expectEqual(@as(usize, 0), try faultsInTheSmallestWindow(&.{ 1, 1.75, 2 }));
}

/// What Art style says after a click in a game of a few levels, and in a large one.
const said_after_a_click = "Toon: 26 surfaces and 26 outlines changed, 2 other scenes restyled. Undo takes it back.";
const said_after_a_click_in_a_large_game = "Painterly: 126 surfaces and 126 outlines changed, 12 other scenes restyled. Undo takes it back.";

fn sayInArtStyle(editor: *Editor, text: []const u8) void {
    const sheet = &editor.scene.preview.style_sheet;
    @memcpy(sheet.result[0..text.len], text);
    sheet.result_len = text.len;
}

/// The picture of the first style, and how tall a style's picture is
/// (`style_sheet.plate_height`).
const first_plate = "style.thumb." ++ style_sheet.choices[0].name();
const plate_height: f32 = 99;

/// How much of the first style's picture a person sees, in logical pixels: the
/// rows from its top that show its plate.
fn styleInSight(editor: *Editor) !f32 {
    const plate = drawn(editor, first_plate) orelse return error.NoPlate;
    const harness = &editor.harness;
    const image = try harness.readback(allocator);
    defer allocator.free(image);
    const surface = ds.tokens.current.surface_2;
    const colour = [3]u8{ surface.r, surface.g, surface.b };
    const column: usize = @intFromFloat(plate.x + plate.w / 2);
    const top: usize = @intFromFloat(@ceil(plate.y));
    const end: usize = @intFromFloat(plate.y + plate.h);
    var row = top;
    rows: while (row < end) : (row += 1) {
        const here = image[(row * harness.width + column) * 4 ..][0..3].*;
        for (here, colour) |one, other| {
            if (@abs(@as(i32, one) - @as(i32, other)) > 3) break :rows;
        }
    }
    return @as(f32, @floatFromInt(row - top)) / harness.naturalScale();
}

test "sheet_fit: Art style keeps half a picture of a style in sight in the smallest window once one is picked" {
    var failed: usize = 0;
    const editor = try Editor.create("platformer_game", Shell.min_window_width, Shell.min_window_height, 2);
    defer editor.destroy();
    try editor.frames(4);
    fixture.openSheet(&editor.scene.preview, .style);
    for ([_][]const u8{ "", said_after_a_click }) |text| {
        const when = if (text.len > 0) "picked" else "open";
        if (text.len > 0) {
            allocator.free(try editor.session.ops().setArtStyle(allocator, .{ .style = "toon" }));
            sayInArtStyle(editor, text);
        }
        try editor.framesToPicture(settled);
        try editor.save("sheets-fit-review/smallest-style-{s}.png", .{when});
        const seen = try styleInSight(editor);
        if (seen >= plate_height / 2) continue;
        std.debug.print("Art style in the smallest window, {s}: {d:.0} px of a style's {d:.0} px picture are in sight\n", .{ when, seen, plate_height });
        failed += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "sheet_fit: Art style says whole what a click did" {
    var failed: usize = 0;
    const windows = [_][2]f32{ .{ 1280, 840 }, .{ Shell.min_window_width, Shell.min_window_height } };
    for (windows) |window| {
        const editor = try Editor.create("platformer_game", window[0], window[1], 1);
        defer editor.destroy();
        try editor.frames(4);
        fixture.openSheet(&editor.scene.preview, .style);
        for ([_][]const u8{ said_after_a_click, said_after_a_click_in_a_large_game }) |text| {
            sayInArtStyle(editor, text);
            try editor.framesToPicture(settled);
            try editor.save("sheets-fit-review/style-said-{d}-in-{d}.png", .{ text.len, window[0] });
            failed += try cutOff(editor, style_sheet.result_tag);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

/// 1 when a part of the words tagged `tag` is out of sight, and what is missing.
fn cutOff(editor: *Editor, tag: []const u8) !usize {
    const given = heightOf(editor, tag) orelse return error.NoLine;
    const wanted = asked(editor, tag) orelse return error.NoLine;
    var result = try editor.harness.lintUi(editor.scene, allocator);
    defer result.dump.deinit();
    defer result.findings.deinit();
    const widgets = result.dump.frame.widgets;
    const cut = for (widgets) |*widget| {
        if (std.mem.eql(u8, widget.tag, tag)) break ui_lint.wordsCut(widgets, widget);
    } else return error.NoLine;
    if (cut == 0 and given + 1 >= wanted) return 0;
    std.debug.print("in a window {d} px wide \"{s}\" is cut by {d:.0} px and has {d:.0} of its {d:.0} px of height\n", .{ editor.harness.width, tag, cut, given, wanted });
    return 1;
}

/// Turns the wheel over the sound designer's list. Where the list was before, from the top of the window.
fn listScrolledAway(editor: *Editor) !f32 {
    try editor.frames(settled);
    const sheet = drawn(editor, sound_sheet.sheet_tag) orelse return error.NoSheet;
    const top = (drawn(editor, sound_sheet.list_tag) orelse return error.NoList).y;
    try editor.frameWith(Wheel{ .at = .{ .x = sheet.x + sheet.w / 2, .y = sheet.y + sheet.h / 2 } });
    try editor.frames(settled);
    try std.testing.expect((drawn(editor, sound_sheet.list_tag) orelse return error.NoList).y < top - 20);
    return top;
}

test "sheet_fit: Screens and the sound designer say whole what went wrong" {
    var failed: usize = 0;
    const windows = [_][2]f32{ .{ 1280, 840 }, .{ Shell.min_window_width, Shell.min_window_height } };
    for (windows) |window| {
        const editor = try Editor.create("platformer_game", window[0], window[1], 1);
        defer editor.destroy();
        try editor.frames(4);
        const preview = &editor.scene.preview;
        fixture.openSheet(preview, .screens);
        preview.screens_sheet.problem = "Changes could not be saved. The current scene is still open.";
        try editor.framesToPicture(settled);
        try editor.save("sheets-fit-review/screens-problem-in-{d}.png", .{window[0]});
        failed += try cutOff(editor, screens_sheet.problem_tag);

        fixture.openSheet(preview, .sound);
        const smallest = window[0] == Shell.min_window_width;
        const top = if (smallest) try listScrolledAway(editor) else 0;
        try editor.frames(settled);
        const one_line = if (smallest) 0 else asked(editor, sound_sheet.status_tag) orelse return error.NoLine;
        preview.sound_sheet.say(true, "assets/sounds/a_door_that_closes_slowly.wav could not be written: the disk is full. Free some room, then press Save again.", .{});
        try editor.framesToPicture(settled);
        try editor.save("sheets-fit-review/sound-problem-in-{d}.png", .{window[0]});
        failed += try cutOff(editor, sound_sheet.status_tag);
        if (!smallest) {
            // One line there is as tall as its letters, less than the way to
            // the second: any taller, it stands above the buttons' middle.
            const two_lines = asked(editor, sound_sheet.status_tag) orelse return error.NoLine;
            try std.testing.expect(one_line < two_lines - one_line);
            continue;
        }
        // No room beside the buttons there: it stands first in the list, which is back at its top.
        const said = drawn(editor, sound_sheet.status_tag) orelse return error.NoLine;
        const kinds = drawn(editor, "sounds.mode.sound") orelse return error.NoKinds;
        try std.testing.expectApproxEqAbs(top, said.y, 2);
        try std.testing.expect(said.y + said.h <= kinds.y);
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "sheet_fit: Scenes and the snapshots say how many their lists leave out" {
    const editor = try Editor.create("platformer_game", 1280, 840, 1);
    defer editor.destroy();
    const session = editor.session;
    const preview = &editor.scene.preview;
    for (0..scenes_sheet.max_rows) |index| {
        var path: [32]u8 = undefined;
        try session.ops().createScene(try std.fmt.bufPrint(&path, "scenes/room{d:0>2}.json", .{index}));
    }
    for (0..preview_pane.max_snapshot_rows + 3) |index| {
        var path: [32]u8 = undefined;
        try session.project.writeFile(try std.fmt.bufPrint(&path, "snapshots/try{d:0>2}.json", .{index}), "{}");
    }
    try editor.frames(4);
    const scenes = try session.ops().listScenes(allocator);
    defer Session.freeSceneList(allocator, scenes);

    fixture.openSheet(preview, .scenes);
    try editor.framesToPicture(settled);
    try editor.save("sheets-fit-review/scenes-left-out.png", .{});
    try std.testing.expectEqual(scenes_sheet.max_rows, preview.scenes_sheet.count);
    try std.testing.expectEqual(scenes.len - scenes_sheet.max_rows, preview.scenes_sheet.left_out);
    try std.testing.expect(preview.scenes_sheet.left_out > 0 and drawn(editor, theme_dvui.left_out_tag) != null);

    fixture.openSheet(preview, .snapshots);
    try editor.framesToPicture(settled);
    try editor.save("sheets-fit-review/snapshots-left-out.png", .{});
    try std.testing.expectEqual(@as(usize, 3), preview.snapshots_left_out);
    try std.testing.expect(drawn(editor, theme_dvui.left_out_tag) != null);

    // A list with a row for everything has no such line.
    fixture.openSheet(preview, .prefabs);
    try editor.frames(settled);
    try std.testing.expect(drawn(editor, theme_dvui.left_out_tag) == null);
}

test "sheet_fit: a search over many scenes leaves the smallest window a whole row, the field for a new scene and its button" {
    var failed: usize = 0;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try Editor.create("platformer_game", Shell.min_window_width, Shell.min_window_height, scale);
        defer editor.destroy();
        for (0..scenes_sheet.max_rows) |index| {
            var path: [32]u8 = undefined;
            try editor.session.ops().createScene(try std.fmt.bufPrint(&path, "scenes/room{d:0>2}.json", .{index}));
        }
        try editor.frames(4);
        fixture.openSheet(&editor.scene.preview, .scenes);
        try editor.framesToPicture(settled);
        try editor.save("sheets-fit-review/smallest-scenes-with-a-search@{d}.png", .{scale});
        try std.testing.expect(drawn(editor, scenes_sheet.search_tag) != null);
        const panel = drawn(editor, scenes_sheet.sheet_tag) orelse return error.NoSheet;
        const list = drawn(editor, scenes_sheet.list_tag) orelse return error.NoList;
        const last = drawn(editor, "scenes.rename.0") orelse return error.NoButton;
        const row = (last.y + last.h - list.y) / scale;
        // What the list is left with once everything else has its height: with
        // less than it asks for, the field and the button under it are squeezed.
        const room = panel.h / scale - (asked(editor, scenes_sheet.sheet_tag) orelse return error.NoSheet) + layout.list_viewport;
        if (room + 1 < row) {
            std.debug.print("Scenes with a search at {d}: {d:.0} px are left for a row of {d:.0}\n", .{ scale, room, row });
            failed += 1;
        }
        failed += try cutWords(editor, scenes_sheet.sheet_tag, "Scenes with a search");
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "sheet_fit: the longest name a sheet takes leaves every button of its row whole" {
    var failed: usize = 0;
    const editor = try Editor.create("empty", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(4);
    // `most`: the longest name the sheet itself takes, by its own words.
    const rows = [_]struct { sheet: Sheet, tag: []const u8, last: []const u8, most: usize }{
        .{ .sheet = .scenes, .tag = scenes_sheet.sheet_tag, .last = "scenes.rename.0", .most = 47 },
        .{ .sheet = .camera, .tag = camera_sheet.sheet_tag, .last = "camera.delete.1", .most = 48 },
        .{ .sheet = .prefabs, .tag = prefabs_sheet.sheet_tag, .last = "prefabs.place.0", .most = 47 },
    };
    for (rows) |one| {
        fixture.openSheet(&editor.scene.preview, one.sheet);
        try editor.frames(settled);
        const panel = drawn(editor, one.tag) orelse return error.NoSheet;
        var whole: f32 = 0;
        const longest = for (3..one.most + 1) |length| {
            // Two of a name's characters are its number.
            try fill(editor, one.sheet, 3, length - 2);
            try editor.frames(3);
            const last = drawn(editor, one.last) orelse return error.NoButton;
            if (length == 3) whole = last.w;
            if (last.w < whole - 1 or last.x + last.w > panel.x + panel.w) break length - 1;
        } else one.most;
        try editor.framesToPicture(3);
        try editor.save("sheets-fit-review/long-names-{s}-{d}.png", .{ @tagName(one.sheet), longest + 1 });
        if (longest == one.most) continue;
        std.debug.print("{s}: {s} is whole up to a name of {d} characters; the sheet takes {d}\n", .{ @tagName(one.sheet), one.last, longest, one.most });
        failed += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

/// What a person presses in a sheet's rows.
const Pressed = struct { sheet: Sheet, buttons: []const []const u8 };

const every_style = blk: {
    var tags: [style_sheet.choices.len][]const u8 = undefined;
    for (&tags, style_sheet.choices) |*tag, choice| tag.* = style_sheet.buttonTag(choice);
    break :blk tags;
};

/// How many of those buttons are narrower than the smallest button is, in
/// windows from the smallest one on. A row with too little room gives what is
/// drawn last nothing, and no sheet scrolls sideways.
fn outOfReach(rows: []const Pressed) !usize {
    var failed: usize = 0;
    for ([_]f32{ Shell.min_window_width, 760, 900, 1040 }) |width| {
        const editor = try Editor.create("platformer_game", width, 720, 1);
        defer editor.destroy();
        try editor.frames(4);
        for (rows) |one| {
            fixture.openSheet(&editor.scene.preview, one.sheet);
            // Names of eight characters: nothing in the row is long.
            try fill(editor, one.sheet, 3, 6);
            try editor.framesToPicture(settled);
            try editor.save("sheets-fit-review/narrow-{s}-in-{d:.0}.png", .{ @tagName(one.sheet), width });
            const picture = editor.scene.preview.content_rect orelse return error.NoPicture;
            for (one.buttons) |button| {
                const wide = if (drawn(editor, button)) |there| there.w else 0;
                if (wide + 1 >= layout.control_height) continue;
                std.debug.print("window {d:.0} px wide, picture {d:.0}: {s} is {d:.0} px wide\n", .{ width, picture.w, button, wide });
                failed += 1;
            }
        }
    }
    return failed;
}

test "sheet_fit: a narrow window leaves every style of Art style in reach" {
    try std.testing.expectEqual(@as(usize, 0), try outOfReach(&.{.{ .sheet = .style, .buttons = &every_style }}));
}

test "sheet_fit: a narrow window leaves every button of a row in reach" {
    try std.testing.expectEqual(@as(usize, 0), try outOfReach(&.{
        .{ .sheet = .scenes, .buttons = &.{ "scenes.open.0", "scenes.add.0", "scenes.start.0", "scenes.duplicate.0", "scenes.rename.0" } },
        .{ .sheet = .camera, .buttons = &.{ "camera.go.1", "camera.rename.1", "camera.overwrite.1", "camera.delete.1" } },
        .{ .sheet = .prefabs, .buttons = &.{"prefabs.place.0"} },
    }));
}

test "sheet_fit: the rows of a sheet start on its title's line" {
    theme_dvui.setBackdropCapture(false);
    defer theme_dvui.setBackdropCapture(null);
    var failed: usize = 0;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try Editor.create("empty", 1280, 720, scale);
        defer editor.destroy();
        try editor.frames(4);
        for (sheets) |one| {
            switch (one.sheet) {
                .scenes, .prefabs, .camera, .screens, .snapshots => {},
                else => continue,
            }
            fixture.openSheet(&editor.scene.preview, one.sheet);
            try fill(editor, one.sheet, 3, 5);
            try editor.framesToPicture(settled);
            try editor.save("sheets-fit-review/rows-{s}@{d}.png", .{ one.name(), scale });
            const panel = drawn(editor, one.tag) orelse return error.NoSheet;
            const starts = try measure(editor, panel);
            // A letter starts up to two pixels into its own box.
            if (starts.left >= starts.title - 2) continue;
            std.debug.print("{s} with 3 rows at {d}: something starts {d:.1} px from the edge, the title {d:.1}\n", .{ one.name(), scale, starts.left, starts.title });
            failed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

/// Where the keyboard is: the tag and the place of the focused widget, when it
/// has a tag and was drawn in the last frame.
fn keyboardStop(editor: *Editor) ?struct { tag: []const u8, rect: Rect } {
    const window = editor.harness.window();
    const focused = (window.subwindows.focused() orelse return null).focused_widget_id orelse return null;
    var tags = window.tags.map.iterator();
    while (tags.next()) |entry| {
        if (entry.value_ptr.used and entry.value_ptr.inner.id == focused) return .{ .tag = entry.key_ptr.*, .rect = entry.value_ptr.inner.rect };
    }
    return null;
}

test "sheet_fit: Tab through a long list keeps the stop in sight" {
    var failed: usize = 0;
    const editor = try Editor.create("empty", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(4);
    for (sheets) |one| {
        if (one.sheet != .scenes and one.sheet != .prefabs) continue;
        const list = one.list orelse continue;
        fixture.openSheet(&editor.scene.preview, one.sheet);
        try fill(editor, one.sheet, 24, 5);
        try editor.frames(settled);
        const panel = drawn(editor, one.tag) orelse return error.NoSheet;
        const top = (drawn(editor, list) orelse return error.NoList).y;
        const bottom = top + panel.h - (asked(editor, one.tag) orelse return error.NoSheet) + layout.list_viewport;
        // The keyboard goes into the sheet with a press on its title.
        try editor.frameWith(Click{ .at = .{ .x = panel.x + panel.w / 2, .y = panel.y + 31 } });
        try editor.frames(2);
        var in_rows: usize = 0;
        var hidden: usize = 0;
        for (0..160) |press| {
            try editor.press(.tab, .none);
            try editor.frames(2);
            const stop = keyboardStop(editor) orelse continue;
            // The close cross is in the header, over a list that is scrolled down.
            if (std.mem.endsWith(u8, stop.tag, ".close")) continue;
            const rows = drawn(editor, list) orelse return error.NoList;
            if (stop.rect.y < rows.y or stop.rect.y + stop.rect.h > rows.y + rows.h or stop.rect.x < rows.x or stop.rect.x + stop.rect.w > rows.x + rows.w) continue;
            in_rows += 1;
            if (stop.rect.y >= top - 1 and stop.rect.y + stop.rect.h <= bottom + 1) continue;
            hidden += 1;
            const at = stop.rect.y - top;
            try editor.frames(12);
            const later = keyboardStop(editor) orelse continue;
            std.debug.print("{s}: press {d}: {s} at {d:.0} of the {d:.0} px in sight, {d:.0} after 12 more frames\n", .{ one.name(), press, stop.tag, at, bottom - top, later.rect.y - top });
        }
        if (in_rows < 24 or hidden > 0) {
            std.debug.print("{s}: {d} stops in the rows, {d} of them out of sight\n", .{ one.name(), in_rows, hidden });
            failed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

/// The files the fitted sheets are drawn in.
const own_files = [_][]const u8{
    "scenes_sheet.zig",      "camera_sheet.zig", "prefabs_sheet.zig", "sound_sheet.zig", "style_sheet.zig", "screens_sheet.zig",
    "state_graph_sheet.zig", "preview_play.zig",
};

fn isOwn(file: []const u8) bool {
    for (own_files) |name| if (std.mem.endsWith(u8, file, name)) return true;
    return false;
}

test "sheet_fit: the fitted sheets lint clean and cut no words at every scale" {
    var failed: usize = 0;
    for ([_]f32{ 1, 1.25, 1.5, 1.75, 2 }) |scale| {
        const editor = try Editor.create("platformer_game", 1280, 720, scale);
        defer editor.destroy();
        try editor.frames(4);
        for (sheets) |one| {
            try openAndSettle(editor, one.sheet);
            const panel = drawn(editor, one.tag) orelse return error.NoSheet;
            var result = try editor.harness.lintUi(editor.scene, allocator);
            defer result.dump.deinit();
            defer result.findings.deinit();
            for (result.findings.items) |finding| {
                if (!isOwn(finding.src_file)) continue;
                std.debug.print("{s} at {d}: {s}:{d}: {s}: {s}\n", .{ one.name(), scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
                failed += 1;
            }
            failed += cutWordsIn(result.dump.frame.widgets, panel, one.name(), scale);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

// ─── In a narrow window: the cross, the merge sheet, a sound played again ───

/// 1 when a press where the cross belongs does not close the sheet that is open.
fn crossIsGone(editor: *Editor, one: Fitted, what: []const u8) !usize {
    const panel = drawn(editor, one.tag) orelse return error.NoSheet;
    try editor.frameWith(Click{ .at = crossOf(editor, panel) });
    if (!one.sheet.isOpen(&editor.scene.preview)) {
        try editor.frames(settled);
        return 0;
    }
    std.debug.print("{s} in a window of {d}x{d}: no cross at the end of its title's row\n", .{ what, editor.harness.width, editor.harness.height });
    try closeAndSettle(editor);
    return 1;
}

test "sheet_fit_cross: every sheet has its cross in a narrow window, the state graph of a long path too" {
    var failed: usize = 0;
    const windows = [_][2]f32{ .{ Shell.min_window_width, Shell.min_window_height }, .{ 760, 720 }, .{ 900, 720 }, .{ 1280, 720 } };
    for (windows) |window| {
        const editor = try Editor.create("platformer_game", window[0], window[1], 1);
        defer editor.destroy();
        try editor.session.project.writeFile("assets/animations/small.states.json", small_machine);
        try editor.frames(4);
        for (sheets) |one| {
            try openAndSettle(editor, one.sheet);
            failed += try crossIsGone(editor, one, one.name());
        }
        // One whose file is not there, and one that is drawn.
        for ([_][]const u8{ "none", "small" }) |machine| {
            var json: [128]u8 = undefined;
            const components = try std.fmt.bufPrint(&json, "{{\"AnimationStates\":{{\"machine\":\"assets/animations/{s}.states.json\"}}}}", .{machine});
            editor.scene.preview.openStateGraph(try editor.session.ops().spawn(.{ .name = "Hero", .components_json = components }));
            try editor.framesToPicture(settled);
            try editor.save("sheets-fit-review/cross-of-{s}-in-{d}x{d}.png", .{ machine, window[0], window[1] });
            failed += try crossIsGone(editor, .{ .sheet = .@"state-graph", .tag = state_graph_sheet.sheet_tag }, machine);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "sheet_fit_merge: the merge sheet keeps the buttons of each of its pages and a row of its list in a narrow window, and cuts no words" {
    var failed: usize = 0;
    const pages = [_]struct { page: merge_sheet.Page, buttons: []const []const u8 }{
        .{ .page = .planning, .buttons = &.{merge_sheet.cancel_tag} },
        .{ .page = .parts, .buttons = &.{ merge_sheet.next_tag, merge_sheet.cancel_tag } },
        .{ .page = .conflicts, .buttons = &.{ merge_sheet.go_tag, merge_sheet.cancel_tag, merge_sheet.back_tag, merge_sheet.all_main_tag, merge_sheet.all_lane_tag } },
    };
    for ([_][2]f32{ .{ Shell.min_window_width, Shell.min_window_height }, .{ Shell.min_window_width, 720 }, .{ 760, 720 } }) |window| {
        const editor = try Editor.create("platformer_game", window[0], window[1], 1);
        defer editor.destroy();
        const preview = &editor.scene.preview;
        const views = try lane_views_demo.uiDumpViews(allocator, editor.session.io, editor.session.project.root);
        preview.lane_views = views;
        const demo: *lane_views_demo.Demo = @ptrCast(@alignCast(views.source.ctx));
        demo.merge_conflicts = 2;
        demo.merge_hold = true;
        try editor.frames(8);
        preview.openMergeSheet("fox-flee");
        for (pages) |one| {
            if (one.page == .parts) demo.merge_hold = false;
            if (one.page == .conflicts) preview.merge_sheet.page = .conflicts;
            try editor.framesToPicture(settled);
            try std.testing.expectEqual(one.page, preview.merge_sheet.page);
            try editor.save("sheets-fit-review/merge-{s}-in-{d}x{d}.png", .{ @tagName(one.page), window[0], window[1] });
            const panel = drawn(editor, merge_sheet.sheet_tag) orelse return error.NoSheet;
            failed += try cutWords(editor, merge_sheet.sheet_tag, @tagName(one.page));
            for (one.buttons) |tag| {
                const button = drawn(editor, tag) orelse Rect{};
                if (@min(button.w, button.h) + 1 >= layout.control_height and button.y + button.h <= panel.y + panel.h) continue;
                std.debug.print("the merge sheet's {s} in a window of {d}x{d}: {s} is {d:.0}x{d:.0} px\n", .{ @tagName(one.page), window[0], window[1], tag, button.w, button.h });
                failed += 1;
            }
            if (one.page == .planning) continue;
            // What the list is left with once everything else has its height.
            const list = panel.h - (asked(editor, merge_sheet.sheet_tag) orelse return error.NoSheet) + layout.list_viewport;
            if (list + 1 >= layout.control_height) continue;
            std.debug.print("the merge sheet's {s} in a window of {d}x{d}: {d:.0} px are left for its list\n", .{ @tagName(one.page), window[0], window[1], list });
            failed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "sheet_fit_upgrade: the Upgrade card keeps the buttons of each of its pages in the smallest window, and its words scroll" {
    var failed: usize = 0;
    const differences = [_]upgrade.Difference{
        .{ .severity = .broken, .kind = .@"test", .name = "jumps", .what = "it fails now: the player never leaves the ground" },
        .{ .severity = .looks, .kind = .picture, .name = "scenes/level1.json", .what = "3.0% of the pixels differ, the most by 20% at 0,0" },
    };
    const steps = [_]upgrade.Step{ .{ .from = "1.0.0", .to = "1.1.0" }, .{ .from = "1.1.0", .to = "1.2.0" } };
    const report: upgrade.Report = .{ .from = "1.0.0", .to = "1.2.0", .differences = &differences, .steps = &steps, .compared = .{ .missed = 2 }, .one_sided = true, .one_sided_reason = "zigame 1.0.0 is not on this computer." };
    const put_back = "zigame was closed while it was writing this upgrade into the project. Changed since, so left as you have it: scripts/player.lua (the checkpoint before has what it was).";
    const pages = [_]struct { name: []const u8, answer: upgrade_ops.Answer, buttons: []const []const u8 }{
        .{ .name = "start", .answer = .{ .state = "none", .note = "", .from = "1.0.0", .to = "1.2.0" }, .buttons = &.{ upgrade_card.done_tag, upgrade_card.try_tag } },
        .{ .name = "elsewhere", .answer = .{ .state = "running", .note = "", .phase = upgrade_ops.played_elsewhere, .from = "1.0.0", .to = "1.2.0" }, .buttons = &.{upgrade_card.done_tag} },
        .{ .name = "report", .answer = .{ .state = "reported", .note = "", .from = "1.0.0", .to = "1.2.0", .copy = "copy", .put_back = put_back, .report = report }, .buttons = &.{ upgrade_card.leave_tag, upgrade_card.again_tag, upgrade_card.take_tag } },
        .{ .name = "failed", .answer = .{ .state = "failed", .note = "zigame 1.2.0 cannot read the project's own scripts/player.lua: line 12: 'end' expected near <eof>", .from = "1.0.0", .to = "1.2.0", .copy = "copy", .put_back = put_back }, .buttons = &.{ upgrade_card.done_tag, upgrade_card.leave_tag, upgrade_card.again_tag } },
        .{ .name = "taken", .answer = .{ .state = "taken", .note = "", .from = "1.0.0", .to = "1.2.0", .put_back = put_back }, .buttons = &.{upgrade_card.done_tag} },
    };
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try Editor.create("platformer_game", Shell.min_window_width, Shell.min_window_height, scale);
        defer editor.destroy();
        const card = &editor.scene.preview.upgrade_card;
        try editor.frames(4);
        for (pages) |one| {
            fixture.openSheet(&editor.scene.preview, .upgrade);
            card.nothing = null;
            card.answer = one.answer;
            // Never asked how far the other zigame is.
            card.asked_ns = std.math.maxInt(i64);
            try editor.framesToPicture(settled);
            try editor.save("sheets-fit-review/upgrade-{s}@{d}.png", .{ one.name, scale });
            failed += try cutWords(editor, upgrade_card.card_tag, one.name);
            const panel = drawn(editor, upgrade_card.card_tag) orelse return error.NoSheet;
            var top = panel.y + panel.h;
            for (one.buttons) |tag| {
                const button = drawn(editor, tag) orelse Rect{};
                top = @min(top, button.y);
                if (@min(button.w, button.h) / scale + 1 >= layout.control_height and button.x >= panel.x and button.x + button.w <= panel.x + panel.w and button.y + button.h <= panel.y + panel.h) continue;
                std.debug.print("Upgrade's page {s} at {d}: {s} is {d:.0}x{d:.0} px in sight\n", .{ one.name, scale, tag, button.w / scale, button.h / scale });
                failed += 1;
            }
            for (0..12) |_| try editor.frameWith(Wheel{ .at = .{ .x = panel.x + panel.w / 2, .y = panel.y + panel.h / 2 } });
            try editor.frames(settled);
            const words = drawn(editor, upgrade_card.words_tag) orelse return error.NoWords;
            if (words.y + words.h <= top + 1) continue;
            std.debug.print("Upgrade's page {s} at {d}: its words end {d:.0} px under its buttons' top\n", .{ one.name, scale, (words.y + words.h - top) / scale });
            failed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "sheet_fit_sound: in a narrow, tall window the sound designer is as tall as the window lets it, and Play moves nothing in it" {
    var failed: usize = 0;
    const one = for (sheets) |one| {
        if (one.sheet == .sound) break one;
    } else unreachable;
    for ([_][2]f32{ .{ Shell.min_window_width, 1100 }, .{ 760, 900 }, .{ 760, 1100 } }) |window| {
        const editor = try Editor.create("platformer_game", window[0], window[1], 1);
        defer editor.destroy();
        try editor.frames(4);
        const sound = &editor.scene.preview.sound_sheet;
        fixture.openSheet(&editor.scene.preview, .sound);
        for ([_]sound_sheet.Mode{ .sound, .music }) |mode| {
            sound.mode = mode;
            sound.status_len = 0;
            try editor.framesToPicture(settled);
            try editor.save("sheets-fit-review/tall-{s}-in-{d}x{d}.png", .{ @tagName(mode), window[0], window[1] });
            const height = heightOf(editor, one.tag) orelse return error.NoSheet;
            const needed = try neededBy(editor, one);
            const room = try roomIn(editor);
            if (height + 1 < @min(needed, room)) {
                std.debug.print("{s} in a window of {d}x{d}: the sheet stops at {d:.0} px, {d:.0} would show all of it and {d:.0} are free\n", .{ @tagName(mode), window[0], window[1], height, needed, room });
                failed += 1;
            }
            const button = drawn(editor, sound_sheet.play_tag) orelse return error.NoButton;
            const list = drawn(editor, sound_sheet.list_tag) orelse return error.NoList;
            try editor.click(sound_sheet.play_tag);
            try editor.framesToPicture(settled);
            try editor.save("sheets-fit-review/tall-{s}-played-in-{d}x{d}.png", .{ @tagName(mode), window[0], window[1] });
            try std.testing.expect(sound.status_len > 0);
            const button_after = drawn(editor, sound_sheet.play_tag) orelse return error.NoButton;
            const list_after = drawn(editor, sound_sheet.list_tag) orelse return error.NoList;
            if (@abs(button_after.y - button.y) <= 1 and @abs(list_after.h - list.h) <= 1) continue;
            std.debug.print("{s} in a window of {d}x{d}: Play moves the buttons by {d:.0} px and makes the list {d:.0} px taller\n", .{ @tagName(mode), window[0], window[1], button_after.y - button.y, list_after.h - list.h });
            failed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "sheet_fit_played: a sound played again leaves the sound designer's list where it was" {
    const editor = try Editor.create("platformer_game", Shell.min_window_width, Shell.min_window_height, 1);
    defer editor.destroy();
    try editor.frames(4);
    const sound = &editor.scene.preview.sound_sheet;
    fixture.openSheet(&editor.scene.preview, .sound);
    try editor.frames(settled);
    // The first answer takes its line at the top of the list.
    try editor.click(sound_sheet.play_tag);
    _ = try listScrolledAway(editor);
    const before = (drawn(editor, sound_sheet.list_tag) orelse return error.NoList).y;
    try editor.click(sound_sheet.play_tag);
    try editor.framesToPicture(settled);
    try editor.save("sheets-fit-review/sound-played-again.png", .{});
    try std.testing.expect(!sound.refused and std.mem.startsWith(u8, sound.statusText(), "Playing"));
    const after = (drawn(editor, sound_sheet.list_tag) orelse return error.NoList).y;
    try std.testing.expectApproxEqAbs(before, after, 1);
}

// ─── The log drawer, as tall as what stands over its list ───────────────────

/// What stands over the log's list, in a box as tall as all of it.
const over_tag = "preview.log-over";

/// The pointer put at a point.
const Move = struct {
    at: dvui.Point.Physical,

    pub fn send(self: Move, harness: *Harness) !void {
        try harness.moveTo(self.at.x, self.at.y);
    }
};

/// The wheel turned up at a point.
const WheelUp = struct {
    at: dvui.Point.Physical,

    pub fn send(self: WheelUp, harness: *Harness) !void {
        try harness.moveTo(self.at.x, self.at.y);
        try harness.wheel(100);
    }
};

const Over = struct {
    table: bool = false,
    watches: usize = 0,
    errors: usize = 0,

    fn name(self: Over, buffer: []u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{s}-{d}-watches-{d}-errors", .{ if (self.table) "table" else "no-table", self.watches, self.errors }) catch "?";
    }
};

const everything: Over = .{ .table = true, .watches = console.max_watches, .errors = 12 };

/// The log drawer open on a full log, with `over` over its list.
fn openLog(editor: *Editor, over: Over) !void {
    const preview = &editor.scene.preview;
    log_buffer.clear();
    for (0..log_buffer.capacity - over.errors) |_| log_buffer.push(.info, "a line of the log");
    for (0..over.errors) |_| log_buffer.push(.err, "a line of the log");
    while (preview.console.watch_count > 0) preview.console.removeWatch(0);
    for (0..over.watches) |_| preview.console.addWatch("Player.Transform.position.x");
    preview.show_logs = true;
    preview.show_perf_table = over.table;
    preview.log_view = if (over.errors > 0) .run_errors else .all;
    // Out of the drawer.
    if (preview.content_rect) |picture| try editor.frameWith(Move{ .at = .{ .x = picture.x + picture.w / 2, .y = picture.y + 4 } });
    try editor.frames(8);
}

/// How tall the drawer is, from under the strip to the foot of its line.
fn logHeight(editor: *Editor) !f32 {
    const strip = drawn(editor, preview_pane.logs_toggle_tag) orelse return error.NoStrip;
    const line = drawn(editor, console.row_tag) orelse return error.NoLine;
    return (line.y + line.h - strip.y - strip.h) / editor.harness.naturalScale();
}

fn physical(rect: ui_lint.Rect) Rect {
    return .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
}

/// Where the widget is whose words are `text`, or start with it.
fn saying(editor: *Editor, text: []const u8, whole: bool) !?Rect {
    var result = try editor.harness.lintUi(editor.scene, allocator);
    defer result.dump.deinit();
    defer result.findings.deinit();
    for (result.dump.frame.widgets) |widget| {
        if (!widget.visible) continue;
        const same = if (whole) std.mem.eql(u8, widget.text, text) else std.mem.startsWith(u8, widget.text, text);
        if (same) return physical(widget.physical);
    }
    return null;
}

/// What stands over the list needs this many physical pixels and is given
/// these, and where they are.
const RoomOver = struct { needed: f32, given: f32, view: Rect };

fn roomOver(editor: *Editor) !RoomOver {
    var result = try editor.harness.lintUi(editor.scene, allocator);
    defer result.dump.deinit();
    defer result.findings.deinit();
    const widgets = result.dump.frame.widgets;
    for (widgets) |widget| {
        if (!std.mem.eql(u8, widget.tag, over_tag)) continue;
        const view = physical(widgets[widget.parent orelse return error.NoParent].physical);
        return .{ .needed = widget.physical.h, .given = view.h, .view = view };
    }
    return error.NothingOver;
}

test "log_room_clicks: the watches go one by one under a pointer held still" {
    var stopped: usize = 0;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try Editor.create("platformer_game", 1280, 800, scale);
        defer editor.destroy();
        const preview = &editor.scene.preview;
        try editor.frames(4);
        const all = console.max_watches;
        try openLog(editor, .{ .watches = all });
        const cross = (drawn(editor, console.unwatch_tag) orelse return error.NoCross).center();
        const clicks = for (0..all) |index| {
            try editor.frameWith(Click{ .at = cross });
            try editor.frames(4);
            if (!preview.show_logs or preview.console.watch_count != all - index - 1) break index;
        } else all;
        std.debug.print("log_room measured: at {d}: {d} of {d} clicks at one place took a watch away, the drawer is {s}\n", .{ scale, clicks, all, if (preview.show_logs) "open" else "closed" });
        if (clicks < all) {
            stopped += 1;
            continue;
        }
        // With the pointer out of it the drawer is as low as without a watch.
        const picture = preview.content_rect orelse return error.NoPicture;
        try editor.frameWith(Move{ .at = .{ .x = picture.x + picture.w / 2, .y = picture.y + 4 } });
        try editor.frames(4);
        try std.testing.expectApproxEqAbs(preview_pane.drawer_height, try logHeight(editor), 3);
    }
    try std.testing.expectEqual(@as(usize, 0), stopped);
}

test "log_room_hide: a second press where the table's hide was stays in the log drawer" {
    var outside: usize = 0;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try Editor.create("platformer_game", 1280, 800, scale);
        defer editor.destroy();
        try editor.frames(4);
        try openLog(editor, .{ .table = true });
        const hide = (try saying(editor, "hide", true) orelse return error.NoHide).center();
        try editor.frameWith(Click{ .at = hide });
        try editor.frames(4);
        try std.testing.expect(!editor.scene.preview.show_perf_table);
        const strip = drawn(editor, preview_pane.logs_toggle_tag) orelse return error.NoStrip;
        const above = (strip.y + strip.h - hide.y) / scale;
        std.debug.print("log_room measured: at {d}: after hide the pointer is {d:.0} px above the drawer's top\n", .{ scale, above });
        if (above > 0) outside += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), outside);
}

test "log_room_bar: what fits over the log gets no scroll bar" {
    var short: usize = 0;
    for ([_]f32{ 1, 1.25, 1.5, 1.75, 2 }) |scale| {
        const editor = try Editor.create("platformer_game", 1280, 800, scale);
        defer editor.destroy();
        try editor.frames(4);
        for ([_]Over{ .{ .table = true }, .{ .watches = 5 }, .{ .table = true, .watches = 2 } }) |over| {
            try openLog(editor, over);
            const room = try roomOver(editor);
            var words: [64]u8 = undefined;
            std.debug.print("log_room measured: at {d}, {s}: {d:.0} px for the {d:.0} that are needed, the drawer is {d:.1} px tall\n", .{ scale, over.name(&words), room.given, room.needed, try logHeight(editor) });
            if (room.needed - room.given >= 0.5) short += 1;
            if (scale != 1.75 or over.watches != 2) continue;
            try editor.frameWith(Move{ .at = room.view.center() });
            try editor.framesToPicture(settled);
            try editor.save("log-room/pointer-over-the-table@{d}.png", .{scale});
        }
    }
    try std.testing.expectEqual(@as(usize, 0), short);
}

/// 1 when a part of a sheet's button, or the room for a row of its list, is lost.
fn squeezed(editor: *Editor, one: Fitted, what: []const u8) !usize {
    const scale = editor.harness.naturalScale();
    const panel = drawn(editor, one.tag) orelse return error.NoSheet;
    const foot = drawn(editor, one.button orelse return 0) orelse return error.NoButton;
    const list = panel.h / scale - (asked(editor, one.tag) orelse return error.NoSheet) + layout.list_viewport;
    const button = foot.h / scale;
    if (button + 1 >= layout.control_height and foot.y + foot.h <= panel.y + panel.h and list >= layout.control_height) return 0;
    std.debug.print("log_room measured: {s}, {s}: {d:.0} px of its button and {d:.0} px of its list are in sight\n", .{ what, one.name(), button, list });
    return 1;
}

test "log_room_sheets: a sheet keeps its button and a row of its list over a log drawer with much in it" {
    var failed: usize = 0;
    const windows = [_]struct { width: f32, height: f32, scale: f32 }{
        .{ .width = 1097, .height = 617, .scale = 1.75 },
        .{ .width = 1280, .height = 720, .scale = 1 },
    };
    for (windows) |window| {
        const editor = try Editor.create("platformer_game", window.width, window.height, window.scale);
        defer editor.destroy();
        const preview = &editor.scene.preview;
        try editor.frames(4);
        for ([_]Over{ .{}, .{ .table = true }, .{ .table = true, .watches = console.max_watches } }) |over| {
            try openLog(editor, over);
            var words: [64]u8 = undefined;
            const what = over.name(&words);
            std.debug.print("log_room measured: {d}x{d} at {d}, {s}: the drawer is {d:.0} px tall, a sheet has {d:.0}\n", .{ window.width, window.height, window.scale, what, try logHeight(editor), try roomIn(editor) });
            for (sheets) |one| {
                fixture.openSheet(preview, one.sheet);
                if (one.sheet == .prefabs) try fill(editor, .prefabs, 3, 5);
                try editor.frames(settled);
                failed += try squeezed(editor, one, what);
                const seen = one.sheet == .scenes or one.sheet == .sound;
                if (!seen or window.scale != 1.75 or over.table != (over.watches > 0)) continue;
                try editor.framesToPicture(4);
                try editor.save("log-room/{s}-over-{s}.png", .{ one.name(), what });
            }
            for ([_]Sheet{ .settings, .publish }) |sheet| {
                try openAndSettle(editor, sheet);
                std.debug.print("log_room measured: {s} with {s}: a sheet has {d:.0} px\n", .{ @tagName(sheet), what, try roomIn(editor) });
                if (window.scale != 1.75 or over.table != (over.watches > 0)) continue;
                try editor.framesToPicture(4);
                try editor.save("log-room/{s}-over-{s}.png", .{ @tagName(sheet), what });
            }
            try closeAndSettle(editor);
            std.debug.print("log_room measured: {s}, no sheet: the drawer is {d:.0} px tall\n", .{ what, try logHeight(editor) });
        }
        if (window.scale != 1.75) continue;
        editor.scene.openDrawer();
        try openLog(editor, everything);
        try editor.framesToPicture(settled);
        try editor.save("log-room/inspect-beside-everything.png", .{});
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "log_room_small: every word and button of the log drawer is whole in the smallest window" {
    var failed: usize = 0;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try Editor.create("platformer_game", Shell.min_window_width, Shell.min_window_height, scale);
        defer editor.destroy();
        try editor.frames(4);
        for ([_]Over{ .{}, .{ .table = true }, .{ .watches = 2 }, .{ .errors = 12 }, everything }) |over| {
            editor.session.log_mark_cause = .reload;
            try openLog(editor, over);
            var words: [64]u8 = undefined;
            const what = over.name(&words);
            std.debug.print("log_room measured: smallest at {d}, {s}: the drawer is {d:.0} px tall, a sheet has {d:.0}\n", .{ scale, what, try logHeight(editor), try roomIn(editor) });
            var result = try editor.harness.lintUi(editor.scene, allocator);
            defer result.dump.deinit();
            defer result.findings.deinit();
            for (result.findings.items) |finding| {
                if (!inTheDrawer(finding.src_file)) continue;
                std.debug.print("log_room measured: smallest at {d}, {s}: {s}:{d} {s}: {s}\n", .{ scale, what, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
                failed += 1;
            }
            for (result.dump.frame.widgets) |widget| {
                const wanted = widget.min_size orelse continue;
                if (!inTheDrawer(widget.src_file) or widget.text.len == 0 or widget.border.w + 1 >= wanted.w) continue;
                std.debug.print("log_room measured: smallest at {d}, {s}: \"{s}\" has {d:.0} of its {d:.0} px\n", .{ scale, what, widget.text, widget.border.w, wanted.w });
            }
            try editor.framesToPicture(4);
            try editor.save("log-room/smallest-{s}@{d}.png", .{ what, scale });
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

fn inTheDrawer(file: []const u8) bool {
    return std.mem.eql(u8, file, "preview_status.zig") or std.mem.eql(u8, file, "console.zig");
}

test "log_room_frames: the table asked for with a press on the frame time, while the game plays" {
    const editor = try Editor.create("platformer_game", 1280, 800, 1);
    defer editor.destroy();
    const preview = &editor.scene.preview;
    log_buffer.clear();
    for (0..log_buffer.capacity) |_| log_buffer.push(.info, "a line of the log");
    try editor.session.ops().setPlayState(.playing);
    try editor.frames(40);
    for ([_]bool{ false, true }) |open| {
        preview.show_logs = open;
        preview.show_perf_table = false;
        try editor.frames(8);
        const line = (try saying(editor, "sim ", false) orelse return error.NoFrameTime).center();
        try editor.frameWith(Click{ .at = line });
        for (0..4) |frame| {
            const strip = drawn(editor, preview_pane.logs_toggle_tag) orelse return error.NoStrip;
            std.debug.print("log_room measured: {s}, frame {d} after the press: the drawer is {d:.0} px tall, the strip at {d:.0}\n", .{ if (open) "in an open drawer" else "in a closed one", frame, try logHeight(editor), strip.y });
            try editor.frames(1);
        }
        try std.testing.expect(preview.show_logs and preview.show_perf_table);
    }
    const room = try roomOver(editor);
    try std.testing.expectApproxEqAbs(room.needed, room.given, 1);
    try editor.framesToPicture(8);
    try editor.save("log-room/table-while-playing.png", .{});
}

test "log_room_wheel: the wheel moves the table or the log, whichever it is over, and the last cross works at the end of the strip" {
    const editor = try Editor.create("platformer_game", 1280, 720, 1);
    defer editor.destroy();
    const preview = &editor.scene.preview;
    try editor.frames(4);
    try openLog(editor, .{ .table = true, .watches = console.max_watches });
    const room = try roomOver(editor);
    try std.testing.expect(room.needed > room.given + 40);
    const row = drawn(editor, console.row_tag) orelse return error.NoLine;
    const over_the_log: dvui.Point.Physical = .{ .x = row.x + row.w / 2, .y = row.y - 30 };
    const table = (drawn(editor, over_tag) orelse return error.NothingOver).y;
    const list = (drawn(editor, preview_pane.log_list_tag) orelse return error.NoLog).y;
    for (0..30) |_| try editor.frameWith(Wheel{ .at = room.view.center() });
    try editor.frames(settled);
    const table_down = (drawn(editor, over_tag) orelse return error.NothingOver).y;
    const list_then = (drawn(editor, preview_pane.log_list_tag) orelse return error.NoLog).y;
    std.debug.print("log_room measured: the wheel over the table moved it by {d:.0} of {d:.0} px and the log by {d:.0}\n", .{ table - table_down, room.needed - room.given, list - list_then });
    try std.testing.expectApproxEqAbs(room.needed - room.given, table - table_down, 2);
    try std.testing.expectApproxEqAbs(list, list_then, 1);
    for (0..3) |_| try editor.frameWith(WheelUp{ .at = over_the_log });
    try editor.frames(settled);
    const list_up = (drawn(editor, preview_pane.log_list_tag) orelse return error.NoLog).y;
    std.debug.print("log_room measured: the wheel over the log moved it by {d:.0} px and the table by {d:.0}\n", .{ list_up - list_then, (drawn(editor, over_tag) orelse return error.NothingOver).y - table_down });
    try std.testing.expect(list_up > list_then + 20 and !preview.log_follow.following);
    try std.testing.expectApproxEqAbs(table_down, (drawn(editor, over_tag) orelse return error.NothingOver).y, 1);
    try editor.framesToPicture(4);
    try editor.save("log-room/scrolled-both.png", .{});

    // The last watch, at the end of the strip.
    const strip = drawn(editor, over_tag) orelse return error.NothingOver;
    try editor.frameWith(Click{ .at = .{ .x = strip.x + strip.w - 26, .y = strip.y + strip.h - 15 } });
    for (0..4) |frame| {
        const box = drawn(editor, over_tag) orelse return error.NothingOver;
        std.debug.print("log_room measured: frame {d} after the last cross: {d:.0} px under the strip\n", .{ frame, room.view.y + room.view.h - box.y - box.h });
        try editor.frames(1);
    }
    try editor.frames(40);
    try std.testing.expectEqual(console.max_watches - 1, preview.console.watch_count);
    const box = drawn(editor, over_tag) orelse return error.NothingOver;
    try std.testing.expectApproxEqAbs(room.view.y + room.view.h, box.y + box.h, 2);
}

test "log_room_tab: Tab from the console's line reaches every button of the drawer, each in sight" {
    const editor = try Editor.create("platformer_game", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(4);
    try openLog(editor, everything);
    try editor.click(console.input_tag);
    var hidden: usize = 0;
    var in_the_drawer: usize = 0;
    for (0..13) |press| {
        try editor.press(.tab, .none);
        try editor.frames(12);
        const window = editor.harness.window();
        const panel = window.subwindows.focused() orelse return error.NoPanel;
        const focused = panel.focused_widget_id orelse continue;
        const stop = keyboard_focus.ringStop(window.tab_index.items, panel.id, focused) orelse continue;
        const rect = stop.rect orelse continue;
        const clip = stop.clip orelse continue;
        const strip = drawn(editor, preview_pane.logs_toggle_tag) orelse return error.NoStrip;
        const whole = rect.y >= clip.y - 1 and rect.y + rect.h <= clip.y + clip.h + 1;
        std.debug.print("log_room measured: Tab {d}: {d:.0},{d:.0}, {d:.0}x{d:.0}, {d:.0} under the strip{s}\n", .{ press + 1, rect.x, rect.y, rect.w, rect.h, rect.y - strip.y - strip.h, if (whole) "" else ", not in sight" });
        if (rect.y < strip.y + strip.h or rect.x < strip.x - 600) continue;
        in_the_drawer += 1;
        if (!whole) hidden += 1;
    }
    std.debug.print("log_room measured: {d} stops in the drawer, {d} of them not in sight\n", .{ in_the_drawer, hidden });
    try std.testing.expectEqual(@as(usize, 0), hidden);
    try editor.framesToPicture(4);
    try editor.save("log-room/after-tab.png", .{});
}

test "log_room_all: every sheet opens in the smallest window over a log drawer with everything in it" {
    const editor = try Editor.create("platformer_game", Shell.min_window_width, Shell.min_window_height, 1);
    defer editor.destroy();
    try editor.frames(4);
    for ([_]bool{ false, true }) |inspect| {
        if (inspect) editor.scene.openDrawer();
        try openLog(editor, everything);
        for (std.enums.values(Sheet)) |sheet| {
            try openAndSettle(editor, sheet);
            try closeAndSettle(editor);
        }
    }
}
