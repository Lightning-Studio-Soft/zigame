//! **The drawer gives a small picture back, and its width is the person's.**
//!
//! The inspect drawer was a fixed 360 logical px, which is 46 % of the picture
//! at the editor's default 1280 x 720 window and nearly all of it at 175 %
//!. It now takes two fifths of the
//! picture between `min_width` (the narrowest every built-in card still fits
//! its label column and its lanes) and 360, and a person can drag its left edge
//! to any width up to `max_width` — kept in the editor's settings.
//!
//! Also here: the scene title at the bar's left never meets the chips, the
//! selection pill or the drawer, at any window (the same polish list said it
//! collided at small widths; the tool bar became a row above the picture in
//! eaee594, and this is the proof that it stays apart).
//!
//! Everything is measured from what the panes report: the drawer's own rect
//! (`InspectDrawer.drawerMeasure`), the picture's (`PreviewPane.content_rect`)
//! and the tagged widgets of a UI dump — never a rect the test computes.
const std = @import("std");
const dvui = @import("dvui");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const harness_mod = @import("pane_test_harness.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const preview_pane = @import("preview_pane.zig");
const settings_mod = @import("settings.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = project_mod.Project;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

// ─── The rule, pure ─────────────────────────────────────────────────────────

test "the drawer takes two fifths of the picture, never under its floor or over 360" {
    // The picture every fixture and the lint baseline are measured in keeps
    // the drawer it always had, at both scales.
    try expectEqual(@as(f32, 360), inspect_drawer.widthFor(958, null, 1));
    try expectApproxEqAbs(@as(f32, 360), inspect_drawer.widthFor(958, null, 1.75), 1e-4);
    // A 1280-wide window's picture gets its share back…
    try expectEqual(@as(f32, 340), inspect_drawer.widthFor(850, null, 1));
    // …down to the floor, and a tiny picture is covered rather than the grid
    // eliding its names.
    try expectEqual(inspect_drawer.min_width, inspect_drawer.widthFor(780, null, 1));
    try expectEqual(inspect_drawer.min_width, inspect_drawer.widthFor(405, null, 1));
    // A huge picture does not get a huge drawer on its own.
    try expectEqual(inspect_drawer.width, inspect_drawer.widthFor(2500, null, 1));
    // Every width lands on a whole physical pixel.
    const odd = inspect_drawer.widthFor(851, null, 1.75);
    try expectApproxEqAbs(@round(odd * 1.75), odd * 1.75, 1e-3);
    // Nonsense in, the plain width out.
    try expectEqual(inspect_drawer.width, inspect_drawer.widthFor(std.math.nan(f32), null, 1));
    try expectEqual(inspect_drawer.width, inspect_drawer.widthFor(0, null, 1));
}

test "a dragged width is the person's, inside its own clamps" {
    try expectEqual(@as(f32, 500), inspect_drawer.widthFor(958, 500, 1));
    // Never past `max_width`…
    try expectEqual(inspect_drawer.max_width, inspect_drawer.widthFor(2000, 900, 1));
    // …nor past three quarters of the picture it inspects…
    try expectEqual(@as(f32, 450), inspect_drawer.widthFor(600, 500, 1));
    // …nor under the floor, however far it was dragged.
    try expectEqual(inspect_drawer.min_width, inspect_drawer.widthFor(958, 100, 1));
    // The floor wins over the share when the picture is tiny.
    try expectEqual(inspect_drawer.min_width, inspect_drawer.widthFor(300, 500, 1));
    try expectEqual(inspect_drawer.width, inspect_drawer.widthFor(958, std.math.inf(f32), 1));
}

test "a narrower drawer budgets its rows from the width it is drawn at" {
    // The row math follows the drawn width, and at `width` it is exactly the
    // row it always was.
    try expectEqual(inspect_drawer.fieldRowWidth(), inspect_drawer.fieldRowWidthAt(inspect_drawer.width));
    const narrow = inspect_drawer.fieldRowWidthAt(inspect_drawer.min_width);
    try expectEqual(inspect_drawer.fieldRowWidth() - (inspect_drawer.width - inspect_drawer.min_width), narrow);
    // At the floor a vec3 row's lanes still fit beside a column wide enough
    // for the longest built-in name the sandbox's cards carry (the lint over
    // the real panes below is the measurement; this is the arithmetic).
    try expect(narrow - inspect_drawer.laneCellsWidth(3) >= 88);
    // The column's ceiling tracks the row: narrower drawer, never a wider one.
    try expect(inspect_drawer.columnWidthIn(narrow, 1000, 3, 1) <= inspect_drawer.columnWidthFor(1000, 3, 1));
    try expect(inspect_drawer.columnWidthIn(narrow, 1000, 3, 1) + inspect_drawer.laneCellsWidth(3) <= narrow);
}

// ─── The panes, measured ────────────────────────────────────────────────────

/// A sandbox3d project, the whole editor shell over it at one window size, and
/// the drawer open on the Cube.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    harness: Harness,
    scene: *ui_dump.Scene,

    /// `width` x `height` are PHYSICAL pixels; the logical window is that over
    /// `scale`, exactly as a real DPI change makes it.
    fn open(width: u32, height: u32, scale: f32) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        // With git: the chat's history strip then says what it says in a real
        // project rather than "not a git repository", whose wrapped line is a
        // chat-pane measurement, not this test's.
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "DrawerWidth", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();

        var harness = try harness_mod.openShared(allocator, width, height);
        errdefer harness.deinit();
        harness.scale = scale;
        // dvui's own fades run on the wall clock; a settle that lands on a
        // different point of one is a different layout.
        harness.fixed_clock = true;
        const scene = try ui_dump.Scene.create(allocator, &harness, session);
        errdefer scene.destroy();
        var fixture: Fixture = .{ .tmp = tmp, .root = root, .session = session, .harness = harness, .scene = scene };
        try fixture.settle(ui_dump.Run.settle_frames);
        try fixture.select("Cube");
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.scene.destroy();
        self.harness.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn drawer(self: *Fixture) *inspect_drawer.InspectDrawer {
        return &self.scene.preview.drawer;
    }

    fn settle(self: *Fixture, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness.open();
            self.scene.draw();
            try self.harness.close();
        }
    }

    fn select(self: *Fixture, name: []const u8) !void {
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (!std.mem.eql(u8, found, name)) continue;
            self.drawer().state.selectAndOpen(entity);
            self.drawer().reveal = 1;
            return self.settle(ui_dump.Run.settle_frames);
        }
        return error.NoSuchEntity;
    }

    /// The picture's width in logical pixels, as the preview measured it.
    fn pictureWidth(self: *Fixture) !f32 {
        const picture = self.scene.preview.content_rect orelse return error.NoPicture;
        return picture.w / self.harness.scale;
    }

    /// The drawer's drawn rect, physical.
    fn drawerRect(self: *Fixture) dvui.Rect.Physical {
        return self.drawer().drawerMeasure().drawer;
    }
};

/// One lint finding, by what and where — enough to tell two runs apart.
const FindingKey = struct { rule: ui_lint.Rule, line: u32 };

/// The lint's findings in the drawer's and the preview's own files — the two
/// this change draws in — as keys, printing each under `what`.
fn paneFindings(fixture: *Fixture, what: []const u8, keys: *std.ArrayList(FindingKey)) !void {
    var dump = try ui_dump.captureUi(allocator, &fixture.harness, fixture.scene, .{ .scale = fixture.harness.scale });
    defer dump.deinit();
    var findings = try dump.lint(allocator, .{});
    defer findings.deinit();
    for (findings.items) |finding| {
        const ours = inspect_drawer.isOwnSource(finding.src_file) or
            preview_pane.ownsSourceFile(finding.src_file);
        if (!ours) continue;
        try keys.append(allocator, .{ .rule = finding.rule, .line = finding.src_line });
        std.debug.print("{s}: {s}:{d} {t} {s}\n", .{ what, finding.src_file, finding.src_line, finding.rule, finding.message });
    }
}

/// How many findings `paneFindings` makes.
fn paneFindingCount(fixture: *Fixture, what: []const u8) !usize {
    var keys: std.ArrayList(FindingKey) = .empty;
    defer keys.deinit(allocator);
    try paneFindings(fixture, what, &keys);
    return keys.items.len;
}

test "at 1280x720 the drawer gives the picture back, at 1.0 and 1.75" {
    for ([_]f32{ 1.0, 1.75 }) |scale| {
        var fixture = Fixture.open(1280, 720, scale) catch |err| switch (err) {
            error.SkipZigTest => return error.SkipZigTest,
            else => return err,
        };
        defer fixture.deinit();
        const picture = try fixture.pictureWidth();
        const drawn = fixture.drawerRect().w / scale;
        // Narrower than the 360 it was, by the rule, and what it covers is
        // what it reports to the preview's input and sheets.
        try expect(drawn < inspect_drawer.width - 1);
        try expectApproxEqAbs(inspect_drawer.widthFor(picture, null, scale), drawn, 0.01);
        try expectApproxEqAbs(drawn, fixture.drawer().coverWidth(), 0.01);
        // ⚠ At 175 % this window is 411 logical px tall and the drawer gets
        // 320 of them (the tool bar's row took the rest, eaee594). The tree
        // asked for three rows and the footer paid: Delete entity was crushed
        // to 0.57 px. Ruled 2026-09-24: the footer is always whole, and the
        // tree gives rows back (`treeListHeight`) — here, it shows two.
        try expectEqual(@as(usize, 0), try paneFindingCount(&fixture, if (scale == 1) "1280x720 at 1.0" else "1280x720 at 1.75"));
        const measure = fixture.drawer().drawerMeasure();
        try expect(measure.treeRows(scale) >= inspect_drawer.tree_rows_least);
        try expect(measure.contains(fixture.drawer().panelMeasure().footer));
    }
}

test "a big window keeps the 360 px drawer, and the fixtures' window is untouched" {
    const sizes = [_]struct { width: u32, height: u32, scale: f32 }{
        // `ui_dump.window_width` x `window_height`, the window every fixture
        // and the lint baseline are measured in.
        .{ .width = 1400, .height = 860, .scale = 1.0 },
        .{ .width = 2450, .height = 1505, .scale = 1.75 },
        .{ .width = 2560, .height = 1440, .scale = 1.0 },
        .{ .width = 3840, .height = 2160, .scale = 1.75 },
    };
    for (sizes) |size| {
        var fixture = Fixture.open(size.width, size.height, size.scale) catch |err| switch (err) {
            error.SkipZigTest => return error.SkipZigTest,
            else => return err,
        };
        defer fixture.deinit();
        try expectApproxEqAbs(inspect_drawer.width, fixture.drawerRect().w / size.scale, 0.01);
        try expectEqual(@as(usize, 0), try paneFindingCount(&fixture, "big window"));
    }
}

/// Drag the drawer's left edge by `dx` physical pixels (negative is left,
/// which is wider), a few frames of motion, the way a person's mouse does.
fn dragEdge(fixture: *Fixture, dx: f32) !void {
    const rect = fixture.drawerRect();
    const start_x = rect.x + 2;
    const y = rect.y + rect.h / 2;
    try fixture.harness.open();
    try fixture.harness.moveTo(start_x, y);
    fixture.scene.draw();
    try fixture.harness.close();
    try fixture.harness.open();
    try fixture.harness.press();
    fixture.scene.draw();
    try fixture.harness.close();
    const steps: usize = 4;
    for (1..steps + 1) |step| {
        try fixture.harness.open();
        try fixture.harness.moveTo(start_x + dx * @as(f32, @floatFromInt(step)) / steps, y);
        fixture.scene.draw();
        try fixture.harness.close();
    }
    try fixture.harness.open();
    try fixture.harness.release();
    fixture.scene.draw();
    try fixture.harness.close();
    try fixture.settle(2);
}

/// An editor settings store over a file in the test's own folder, never the
/// person's real one.
fn tempStore(fixture: *Fixture) !settings_mod.Store {
    const folder = try std.fs.path.join(allocator, &.{ fixture.root, ".zigame" });
    defer allocator.free(folder);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, folder);
    const path = try std.fs.path.joinZ(allocator, &.{ folder, "editor-test.json" });
    return .{ .allocator = allocator, .path = path, .current = .{}, .saved = .{} };
}

fn readSettings(store: *const settings_mod.Store) !settings_mod.Settings {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, store.path.?, allocator, .limited(1 << 16));
    defer allocator.free(bytes);
    return settings_mod.parse(allocator, bytes);
}

test "dragging the drawer's edge widens it, and the editor's settings keep the width" {
    for ([_]f32{ 1.0, 1.75 }) |scale| {
        const width: u32 = @intFromFloat(@round(1400 * scale));
        const height: u32 = @intFromFloat(@round(860 * scale));
        var fixture = Fixture.open(width, height, scale) catch |err| switch (err) {
            error.SkipZigTest => return error.SkipZigTest,
            else => return err,
        };
        defer fixture.deinit();
        var store = try tempStore(&fixture);
        defer store.deinit();
        fixture.scene.preview.settings_store = &store;
        try fixture.settle(2);
        const selected = fixture.drawer().state.selected();

        // 80 logical px to the left: the drawer is that much wider.
        try dragEdge(&fixture, -80 * scale);
        try expectApproxEqAbs(@as(f32, 440), fixture.drawerRect().w / scale, 0.6);
        try expectApproxEqAbs(@as(f32, 440), fixture.drawer().chosen_width.?, 0.6);
        // The press on the edge was the drawer's: nothing in the picture was
        // picked or deselected under it.
        try expectEqual(selected, fixture.drawer().state.selected());
        // The file has it.
        try expectApproxEqAbs(@as(f32, 440), (try readSettings(&store)).drawer_width.?, 0.6);

        // Dragged back to within a few pixels of its own share, the drawer
        // follows the picture again — and the file says so.
        try dragEdge(&fixture, 78 * scale);
        try expectEqual(@as(?f32, null), fixture.drawer().chosen_width);
        try expectApproxEqAbs(inspect_drawer.width, fixture.drawerRect().w / scale, 0.01);
        try expectEqual(@as(?f32, null), (try readSettings(&store)).drawer_width);

        // Wide again, and a fresh editor over the same settings starts there.
        try dragEdge(&fixture, -80 * scale);
        try expectApproxEqAbs(@as(f32, 440), (try readSettings(&store)).drawer_width.?, 0.6);
        const reopened = try ui_dump.Scene.create(allocator, &fixture.harness, fixture.session);
        defer reopened.destroy();
        reopened.preview.settings_store = &store;
        reopened.preview.drawer.state.open = true;
        reopened.preview.drawer.reveal = 1;
        for (0..ui_dump.Run.settle_frames) |_| {
            try fixture.harness.open();
            reopened.draw();
            try fixture.harness.close();
        }
        try expectApproxEqAbs(@as(f32, 440), reopened.preview.drawer.drawn_width, 0.6);
    }
}

test "a drag cannot make the drawer swallow the picture, nor squeeze its grid" {
    var fixture = Fixture.open(1400, 860, 1.0) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();
    const picture = try fixture.pictureWidth();
    try dragEdge(&fixture, -900);
    const drawn = fixture.drawerRect().w;
    try expect(drawn <= inspect_drawer.max_width + 0.01);
    try expect(drawn <= picture * inspect_drawer.max_picture_share + 1);
    try expectEqual(@as(usize, 0), try paneFindingCount(&fixture, "dragged wide"));
    try dragEdge(&fixture, 400);
    try expectApproxEqAbs(inspect_drawer.min_width, fixture.drawerRect().w, 0.01);
    try expectEqual(@as(usize, 0), try paneFindingCount(&fixture, "dragged narrow"));
}

// ─── The scene title ────────────────────────────────────────────────────────

fn taggedRect(dump: *const ui_dump.Dump, tag: []const u8) ?ui_lint.Rect {
    for (dump.frame.widgets) |widget| {
        if (!widget.visible) continue;
        if (std.mem.eql(u8, widget.tag, tag)) return widget.physical;
    }
    return null;
}

fn overlaps(one: ui_lint.Rect, other: ui_lint.Rect) bool {
    return one.overlapArea(other) > 0.25;
}

test "the scene title never meets the chips, the selection pill or the drawer" {
    // A long scene name and a selection, so the bar has all three things to
    // fit, from the fixtures' window down to narrower than the default.
    const sizes = [_]struct { width: u32, height: u32, scale: f32 }{
        .{ .width = 1400, .height = 860, .scale = 1.0 },
        .{ .width = 1280, .height = 720, .scale = 1.0 },
        .{ .width = 1280, .height = 720, .scale = 1.75 },
        .{ .width = 1024, .height = 640, .scale = 1.0 },
        .{ .width = 800, .height = 600, .scale = 1.0 },
        .{ .width = 2450, .height = 1505, .scale = 1.75 },
    };
    for (sizes) |size| {
        var fixture = Fixture.open(size.width, size.height, size.scale) catch |err| switch (err) {
            error.SkipZigTest => return error.SkipZigTest,
            else => return err,
        };
        defer fixture.deinit();
        try fixture.session.ops().saveScene("scenes/the_whole_boss_fight_level_for_chapter_two.json");
        try fixture.settle(ui_dump.Run.settle_frames);

        var dump = try ui_dump.captureUi(allocator, &fixture.harness, fixture.scene, .{ .scale = size.scale });
        defer dump.deinit();
        const bar = taggedRect(&dump, preview_pane.toolbar_tag) orelse return error.NoToolbar;
        const drawer = fixture.drawerRect();
        // The drawer hangs under the bar, never over it.
        try expect(drawer.y >= bar.bottom() - 0.5);

        // Whatever the title takes, the chips keep their row: the last one
        // (Inspect, in both the wide and the narrow set) is drawn, whole, inside
        // the bar. A title that took what its text wanted pushed the chips off
        // the end, where they are clipped away rather than overlapped — which
        // no overlap check can see (mutation-checked).
        const last = taggedRect(&dump, preview_pane.Tool.inspect.tagName().?) orelse {
            std.debug.print("{d}x{d}@{d:.2}: the Inspect chip fell off the bar\n", .{ size.width, size.height, size.scale });
            return error.ChipOffTheBar;
        };
        try expect(last.right() <= bar.right() + 0.5);
        // …and the bar's own lint says nothing in it overlaps or spills out
        // of the row, whether or not the title is drawn.
        var findings = try dump.lint(allocator, .{});
        defer findings.deinit();
        for (findings.items) |finding| {
            if (!preview_pane.ownsSourceFile(finding.src_file)) continue;
            if (finding.rule != .overlap and finding.rule != .contained) continue;
            std.debug.print("{d}x{d}@{d:.2}: {s}:{d} {t} {s}\n", .{ size.width, size.height, size.scale, finding.src_file, finding.src_line, finding.rule, finding.message });
            return error.BarOverlaps;
        }

        // The scene switcher is drawn at every one of these sizes, its name
        // readable: the chips fold into `⋯` before the name shortens
        // (`planBar`), so it is never the stub "the_…" it was cut to.
        const title = taggedRect(&dump, preview_pane.scene_title_tag) orelse {
            std.debug.print("{d}x{d}@{d:.2}: no scene switcher on the bar\n", .{ size.width, size.height, size.scale });
            return error.NoSceneSwitcher;
        };
        if (title.w < preview_pane.titleMinWidth(size.scale) * size.scale - 1) {
            std.debug.print("{d}x{d}@{d:.2}: the scene switcher is {d:.1} px, under the readable {d:.1}\n", .{ size.width, size.height, size.scale, title.w, preview_pane.titleMinWidth(size.scale) * size.scale });
            return error.SceneNameStub;
        }
        try expect(title.x >= bar.x - 0.5 and title.right() <= bar.right() + 0.5);
        try expect(!overlaps(title, .{ .x = drawer.x, .y = drawer.y, .w = drawer.w, .h = drawer.h }));
        if (taggedRect(&dump, preview_pane.selection_pill_tag)) |pill| try expect(!overlaps(title, pill));
        for (std.enums.values(preview_pane.Tool)) |tool| {
            if (tool.tagName()) |name| {
                if (taggedRect(&dump, name)) |chip| {
                    if (overlaps(title, chip)) {
                        std.debug.print("{d}x{d}@{d:.2}: the title overlaps the {s} chip\n", .{ size.width, size.height, size.scale, name });
                        return error.TitleOverlapsChip;
                    }
                }
            }
        }
    }
}
