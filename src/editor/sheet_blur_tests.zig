//! **What a sheet covers is blurred, every sheet, in the editor's own frame**
//! (docs/EDITOR.md → "Sheets"). The pixels beside the sheet are read back: a
//! blur takes away the picture's fine detail, a dim alone only darkens it.
//!
//! ⚠ These frames have both of the editor's passes, the layout pass first
//! (`Harness.openSettle`). The blur was lost between the two, so a test that
//! draws the visible pass alone cannot see it.
//!
//! A new sheet over the picture is a member of `preview_sheets.Sheet`, or the
//! test that reads `PreviewPane.drawPanels` fails; a member that the switch in
//! `openSheet` does not open does not compile.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const theme_dvui = @import("theme_dvui.zig");
const glass_capture = @import("glass_capture.zig");
const preview_pane_mod = @import("preview_pane.zig");
const preview_sheets = @import("preview_sheets.zig");
const settings = @import("settings.zig");
const harness_mod = @import("pane_test_harness.zig");
const headless = @import("../gpu/headless.zig");
const ui_dump = @import("ui_dump.zig");
const lane_views_demo = @import("lane_views_demo.zig");
const ops_mod = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const PreviewPane = preview_pane_mod.PreviewPane;
const Sheet = preview_sheets.Sheet;

/// The most of the bare picture's detail that is left behind a blur. The dim
/// alone leaves 0.6 of it (reduced transparency) or 0.75 (a blur that failed).
pub const most_left: f32 = 0.2;

/// The whole window over a project, drawn as `game.zig` draws a frame: the
/// layout pass, the picture's render, the visible pass.
pub const Editor = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    harness: harness_mod.Harness,
    scene: ui_dump.Scene,
    store: settings.Store,

    /// A window `width` x `height` in logical pixels, drawn at `scale`, over a
    /// new project of `template` with its first scene open.
    pub fn create(template: []const u8, width: f32, height: f32, scale: f32) !*Editor {
        const self = try createEmpty(template, width, height, scale);
        errdefer self.destroy();
        try self.session.loadDefaultScene();
        return self;
    }

    /// A wall of thin bars behind everything: hard edges all over the picture,
    /// where a sky has none to lose to a blur.
    fn hangBars(self: *Editor) !void {
        for (0..100) |index| {
            var json: [160]u8 = undefined;
            const up = (@as(f32, @floatFromInt(index)) - 50) * 0.5;
            const components = try std.fmt.bufPrint(&json, "{{\"Transform\":{{\"position\":[0,{d},-12],\"scale\":[300,0.25,0.1]}},\"MeshRenderer\":{{\"mesh\":\"cube\",\"material\":\"red\"}}}}", .{up});
            _ = try self.session.ops().spawn(.{ .name = "Bar", .components_json = components });
        }
    }

    /// The same with no scene open yet.
    pub fn createEmpty(template: []const u8, width: f32, height: f32, scale: f32) !*Editor {
        const self = try allocator.create(Editor);
        self.tmp = std.testing.tmpDir(.{});
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        var project = try ops_mod.Project.createWithOptions(allocator, self.root, template, "Sky Jumper", .{ .git = false });
        project.deinit();
        self.session = try ops_mod.Session.open(allocator, blocking_io.io(), self.root);
        self.harness = try harness_mod.openShared(allocator, @intFromFloat(@round(width * scale)), @intFromFloat(@round(height * scale)));
        self.harness.scale = scale;
        self.harness.fixed_clock = true;
        self.scene = try ui_dump.Scene.init(allocator, &self.harness, self.session);
        self.scene.live_preview = true;
        self.scene.title_bar = true;
        self.store = .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} };
        self.scene.preview.settings_store = &self.store;
        return self;
    }

    pub fn destroy(self: *Editor) void {
        self.scene.deinit();
        self.harness.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    /// One frame. Whatever `input` puts in the window's queue lands in the
    /// layout pass, as a person's does.
    pub fn frameWith(self: *Editor, input: anytype) !void {
        self.scene.pass = .settle;
        try self.harness.openSettle();
        try input.send(&self.harness);
        self.scene.draw();
        try self.harness.closeSettle();
        self.scene.pass = .visible;
        try self.harness.open();
        self.scene.draw();
        try self.harness.close();
    }

    pub fn frames(self: *Editor, count: usize) !void {
        for (0..count) |_| try self.frameWith(NoInput{});
    }

    /// A click on what is tagged `name`.
    pub fn click(self: *Editor, name: []const u8) !void {
        const target = self.harness.window().tags.get(name) orelse return error.TagNotFound;
        const Click = struct {
            at: dvui.Point.Physical,
            fn send(input: @This(), harness: *harness_mod.Harness) !void {
                try harness.moveTo(input.at.x, input.at.y);
                try harness.press();
                try harness.release();
            }
        };
        try self.frameWith(Click{ .at = target.rect.center() });
        try self.frames(1);
    }

    /// One key with `mod` held.
    pub fn press(self: *Editor, key: dvui.enums.Key, mod: dvui.enums.Mod) !void {
        const Press = struct {
            key: dvui.enums.Key,
            mod: dvui.enums.Mod,
            fn send(input: @This(), harness: *harness_mod.Harness) !void {
                try harness.pressKeyMod(input.key, input.mod);
            }
        };
        try self.frameWith(Press{ .key = key, .mod = mod });
    }

    pub fn save(self: *Editor, comptime format: []const u8, args: anytype) !void {
        try saveShot(&self.harness, format, args);
    }

    /// The margin every sheet leaves at the picture's left edge, the widest
    /// one too.
    fn beside(self: *Editor) !dvui.Rect.Physical {
        const picture = self.scene.preview.content_rect orelse return error.NoPicture;
        const scale = self.harness.naturalScale();
        return .{ .x = picture.x + 2 * scale, .y = picture.y + 60 * scale, .w = 8 * scale, .h = picture.h - 120 * scale };
    }

    fn detailBeside(self: *Editor) !f32 {
        return detail(&self.harness, try self.beside());
    }

    /// The same with no sheet up: enough that a blur of it shows.
    fn bareDetail(self: *Editor) !f32 {
        const bare = try self.detailBeside();
        try expect(bare > 4);
        return bare;
    }
};

const NoInput = struct {
    fn send(_: NoInput, _: *harness_mod.Harness) !void {}
};

/// The frame just drawn, as a PNG for a person to look at.
pub fn saveShot(harness: *harness_mod.Harness, comptime format: []const u8, args: anytype) !void {
    const image = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
    defer allocator.free(image);
    var name: [200]u8 = undefined;
    try ui_dump.writeShot(allocator, .{ .pixels = image, .width = harness.width, .height = harness.height }, try std.fmt.bufPrint(&name, ".zig-cache/ui-review/" ++ format, args));
}

/// How far a pixel of `area` is from its right and lower neighbours, on
/// average: large for sharp edges, near nothing for a blur of them.
pub fn detail(harness: *harness_mod.Harness, area: dvui.Rect.Physical) !f32 {
    const image = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
    defer allocator.free(image);
    const width = harness.width;
    var sum: u64 = 0;
    var count: u64 = 0;
    const top: u32 = @intFromFloat(area.y);
    const bottom: u32 = @intFromFloat(area.y + area.h);
    const left: u32 = @intFromFloat(area.x);
    const right: u32 = @intFromFloat(area.x + area.w);
    for (top..bottom - 1) |row| {
        for (left..right - 1) |column| {
            const at = (row * width + column) * 4;
            sum += difference(image, at, at + 4) + difference(image, at, at + width * 4);
            count += 1;
        }
    }
    return @floatCast(@as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(@max(count, 1))));
}

fn difference(image: []const u8, one: usize, other: usize) u64 {
    var sum: u64 = 0;
    for (0..3) |channel| sum += @abs(@as(i32, image[one + channel]) - image[other + channel]);
    return sum;
}

/// Fails, saying which sheet and when, unless `left` of `bare` is a blur.
pub fn expectBlurred(what: []const u8, scale: f32, bare: f32, left: f32) !void {
    if (left <= bare * most_left) return;
    std.debug.print("{s} at {d}: {d:.2} of the picture's {d:.2} detail is left beside it ({d:.2}; a blur leaves at most {d:.2})\n", .{ what, scale, left, bare, left / bare, most_left });
    return error.NotBlurred;
}

/// Open `sheet` the way its command or button does.
fn openSheet(preview: *PreviewPane, sheet: Sheet) void {
    switch (sheet) {
        .shortcuts => if (!preview.show_shortcuts) preview.toggleShortcuts(),
        .snapshots => if (!preview.show_snapshots) preview.toggleSnapshots(),
        .assets => preview.openAssets(""),
        .input => preview.openInput(""),
        .settings => preview.openSettings(),
        .theme => preview.openTheme(),
        .style => preview.openStyle(),
        .camera => preview.openCamera(),
        .prefabs => preview.openPrefabs(),
        .sound => preview.openSounds(),
        .@"state-graph" => preview.openStateGraph(null),
        .screens => preview.openScreens(),
        .scenes => preview.openScenes(),
        .publish => preview.openPublish(),
        .upgrade => preview.openUpgrade(),
    }
}

/// How many sheets are up.
fn openCount(preview: *const PreviewPane) usize {
    var count: usize = 0;
    for (std.enums.values(Sheet)) |sheet| count += @intFromBool(sheet.isOpen(preview));
    return count;
}

test "sheet_blur: one sheet at a time: the shortcuts give way to any other, and any other to them" {
    const editor = try Editor.create("platformer_game", 1280, 720, 1);
    defer editor.destroy();
    editor.scene.claim_window_keys = true;
    const preview = &editor.scene.preview;
    try editor.frames(4);
    var stacked: usize = 0;
    for (std.enums.values(Sheet)) |sheet| {
        if (sheet == .shortcuts) continue;
        preview.closeSheets();
        try editor.press(.f1, .none);
        try expect(Sheet.shortcuts.isOpen(preview));
        openSheet(preview, sheet);
        try expect(sheet.isOpen(preview));
        if (openCount(preview) != 1) {
            std.debug.print("{s} opened over the shortcuts, which stayed under it\n", .{@tagName(sheet)});
            stacked += 1;
        }
        preview.closeSheets();
        openSheet(preview, sheet);
        try editor.press(.f1, .none);
        try expect(Sheet.shortcuts.isOpen(preview));
        if (openCount(preview) != 1) {
            std.debug.print("the shortcuts opened under {s}\n", .{@tagName(sheet)});
            stacked += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), stacked);
}

/// The colour at each corner of the picture, a pixel in from its rect: outside
/// the arc, so the frame's own.
fn cornerColors(editor: *Editor) ![4][3]u8 {
    const picture = editor.scene.preview.content_rect orelse return error.NoPicture;
    const harness = &editor.harness;
    const image = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
    defer allocator.free(image);
    const left: usize = @intFromFloat(@round(picture.x) + 1);
    const top: usize = @intFromFloat(@round(picture.y) + 1);
    const right: usize = @intFromFloat(@round(picture.x + picture.w) - 2);
    const bottom: usize = @intFromFloat(@round(picture.y + picture.h) - 2);
    var colors: [4][3]u8 = undefined;
    for ([_][2]usize{ .{ left, top }, .{ right, top }, .{ left, bottom }, .{ right, bottom } }, &colors) |at, *color| {
        const offset = (at[1] * harness.width + at[0]) * 4;
        color.* = image[offset..][0..3].*;
    }
    return colors;
}

test "sheet_blur: the picture keeps its rounded corners under a sheet" {
    theme_dvui.setBackdropCapture(true);
    defer theme_dvui.setBackdropCapture(null);
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try Editor.create("platformer_game", 1280, 720, scale);
        defer editor.destroy();
        try editor.frames(settled);
        const bare = try cornerColors(editor);
        editor.scene.preview.openSettings();
        try editor.frames(settled);
        const covered = try cornerColors(editor);
        for (bare, covered, 0..) |one, other, corner| {
            for (one, other) |before, after| {
                if (@abs(@as(i32, before) - @as(i32, after)) <= 6) continue;
                std.debug.print("at {d}, corner {d} of the picture is {any} and {any} under a sheet\n", .{ scale, corner, one, other });
                return error.SquareCorner;
            }
        }
    }
}

/// Frames a sheet needs to fade all the way in.
const settled = 20;

test "sheet_blur: every sheet over the picture blurs it, at 1.0 and 1.75" {
    theme_dvui.setBackdropCapture(true);
    defer theme_dvui.setBackdropCapture(null);
    var failed: usize = 0;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try Editor.create("platformer_game", 1500, 900, scale);
        defer editor.destroy();
        const preview = &editor.scene.preview;
        try editor.hangBars();
        try editor.frames(30);
        const bare = try editor.bareDetail();
        for (std.enums.values(Sheet)) |sheet| {
            openSheet(preview, sheet);
            try editor.frames(settled);
            try expect(sheet.isOpen(preview));
            try editor.save("sheets/{s}@{d}.png", .{ @tagName(sheet), scale });
            expectBlurred(@tagName(sheet), scale, bare, try editor.detailBeside()) catch {
                failed += 1;
            };
        }
        // And gone with it.
        preview.closeSheets();
        try editor.frames(settled);
        try expect(try editor.detailBeside() > bare * 0.9);
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "sheet_blur: the blur stays while the view under it changes: an edit, the drawer, Play, Stop, another interface size" {
    theme_dvui.setBackdropCapture(true);
    defer theme_dvui.setBackdropCapture(null);
    var failed: usize = 0;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try Editor.create("platformer_game", 1500, 900, scale);
        defer editor.destroy();
        const preview = &editor.scene.preview;
        try editor.hangBars();
        try editor.frames(30);
        for ([_]Sheet{ .settings, .scenes }) |sheet| {
            preview.closeSheets();
            try editor.frames(settled);
            const bare = try editor.bareDetail();
            const Step = enum { opened, edited, drawer, drawer_closed, playing, stopped, larger, reopened };
            for (std.enums.values(Step)) |step| {
                switch (step) {
                    .opened => openSheet(preview, sheet),
                    .edited => _ = try editor.session.ops().spawn(.{ .name = "Edit", .components_json = "{\"Transform\":{\"position\":[1,2,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"blue\"}}" }),
                    .drawer => editor.scene.openDrawer(),
                    .drawer_closed => {
                        preview.drawer.state.open = false;
                        preview.drawer.state.selection.clear();
                    },
                    .playing => preview.scene.play(),
                    .stopped => preview.scene.stop(),
                    .larger => editor.harness.overlay.win.content_scale = 1.1,
                    .reopened => {
                        editor.harness.overlay.win.content_scale = 1;
                        preview.closeSheets();
                        try editor.frames(settled);
                        openSheet(preview, sheet);
                    },
                }
                try editor.frames(settled);
                var what: [64]u8 = undefined;
                const name = try std.fmt.bufPrint(&what, "{s}, {s}", .{ @tagName(sheet), @tagName(step) });
                expectBlurred(name, scale, bare, try editor.detailBeside()) catch {
                    failed += 1;
                };
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "sheet_blur: a project with no scene open yet has its sheets on glass too" {
    theme_dvui.setBackdropCapture(true);
    defer theme_dvui.setBackdropCapture(null);
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try Editor.createEmpty("platformer_game", 1500, 900, scale);
        defer editor.destroy();
        const preview = &editor.scene.preview;
        try editor.hangBars();
        try editor.frames(30);
        const bare = try editor.bareDetail();
        for ([_]Sheet{ .scenes, .settings }) |sheet| {
            openSheet(preview, sheet);
            try editor.frames(settled);
            try editor.save("sheets/no-scene-{s}@{d}.png", .{ @tagName(sheet), scale });
            try expectBlurred(@tagName(sheet), scale, bare, try editor.detailBeside());
        }
    }
}

test "sheet_blur: under reduced transparency a sheet has the dim alone" {
    theme_dvui.setBackdropCapture(false);
    defer theme_dvui.setBackdropCapture(null);
    const editor = try Editor.create("platformer_game", 1500, 900, 1);
    defer editor.destroy();
    try editor.hangBars();
    try editor.frames(30);
    const bare = try editor.bareDetail();
    openSheet(&editor.scene.preview, .settings);
    try editor.frames(settled);
    const left = try editor.detailBeside();
    try expect(left > bare * most_left and left < bare * 0.8);
}

test "sheet_blur: over the lanes, the merge sheet and a sheet over one lane's view blur the grid" {
    theme_dvui.setBackdropCapture(true);
    defer theme_dvui.setBackdropCapture(null);
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try Editor.create("platformer_game", 1500, 900, scale);
        defer editor.destroy();
        const preview = &editor.scene.preview;
        preview.lane_views = try lane_views_demo.uiDumpViews(allocator, editor.session.io, editor.session.project.root);
        try editor.frames(30);
        const views = preview.lane_views.?;
        const whole = views.grid_rect orelse return error.NoGrid;
        const strip: dvui.Rect.Physical = .{ .x = whole.x + 10 * scale, .y = whole.y + 10 * scale, .w = 80 * scale, .h = whole.h - 20 * scale };
        const bare = try detail(&editor.harness, strip);
        try expect(bare > 0.5);
        preview.openMergeSheet("fox-flee");
        try editor.frames(settled);
        try editor.save("sheets/merge@{d}.png", .{scale});
        try expectBlurred("merge", scale, bare, try detail(&editor.harness, strip));

        // One lane's view has the pane: the main picture is not drawn.
        preview.merge_sheet.close();
        views.toggleMaximise(1);
        try editor.frames(settled);
        try expect(!views.mainShown());
        const alone = try detail(&editor.harness, strip);
        preview.openScenes();
        try editor.frames(settled);
        try editor.save("sheets/lane-scenes@{d}.png", .{scale});
        try expectBlurred("scenes over a lane's view", scale, alone, try detail(&editor.harness, strip));
    }
}

test "sheet_blur: every sheet the pane draws is one the scrim is under" {
    const source = @embedFile("preview_pane.zig");
    var drawn: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, "motion.present(\"") orelse continue;
        if (std.mem.indexOf(u8, line, ", .sheet)") == null) continue;
        const rest = line[at + "motion.present(\"".len ..];
        const name = rest[0..std.mem.indexOfScalar(u8, rest, '"').?];
        // Over the lane grid, on a scrim of its own.
        if (std.mem.eql(u8, name, "merge")) continue;
        if (std.meta.stringToEnum(Sheet, name) == null) {
            std.debug.print("\"{s}\" is not in preview_sheets.Sheet, so it has no scrim\n", .{name});
            return error.SheetWithoutScrim;
        }
        drawn += 1;
    }
    try std.testing.expectEqual(std.enums.values(Sheet).len, drawn);
}

test "sheet_blur: every glass scene of the editor is opened by glass_capture" {
    var folder = try std.Io.Dir.cwd().openDir(io, "src/editor", .{ .iterate = true });
    defer folder.close(io);
    var entries = folder.iterate();
    var scenes: usize = 0;
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        if (std.mem.endsWith(u8, entry.name, "_tests.zig")) continue;
        const source = try folder.readFileAlloc(io, entry.name, allocator, .limited(4 << 20));
        defer allocator.free(source);
        scenes += std.mem.count(u8, source, "glass_capture.begin(");
        // `ds.glassScene(…)` is a plan; only the helper begins one.
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, source, from, "ds.glassScene(")) |at| {
            from = at + 1;
            const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..at], '\n')) |found| found + 1 else 0;
            const statement_end = std.mem.indexOfScalarPos(u8, source, at, ';') orelse source.len;
            const line = std.mem.trim(u8, source[line_start..statement_end], " ");
            if (std.mem.startsWith(u8, line, "//")) continue;
            if (std.mem.indexOf(u8, line, ".begin()") == null and !try begunLater(source, line)) continue;
            std.debug.print("{s}: open this glass scene with glass_capture.begin: {s}\n", .{ entry.name, line });
            return error.GlassOutsideTheHelper;
        }
    }
    try expect(scenes >= 5);
}

/// Whether the plan `statement` keeps in a variable is begun by itself somewhere
/// in its file.
fn begunLater(source: []const u8, statement: []const u8) !bool {
    var words = std.mem.tokenizeScalar(u8, statement, ' ');
    const keyword = words.next() orelse return false;
    if (!std.mem.eql(u8, keyword, "var") and !std.mem.eql(u8, keyword, "const")) return false;
    const name = std.mem.trimEnd(u8, words.next() orelse return false, ":");
    const opening = try std.fmt.allocPrint(allocator, "{s}.begin()", .{name});
    defer allocator.free(opening);
    return std.mem.indexOf(u8, source, opening) != null;
}

test {
    _ = glass_capture;
    _ = ds;
}
