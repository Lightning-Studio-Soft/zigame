//! **The chrome, measured**: the window frame's
//! two hairlines, the floating tool bar's rect inside the preview frame, the
//! glass drawer's surface, and the tool bar's chips.
//!
//! Two kinds of assertion, on purpose:
//!
//!  - **Pixels**, for the things that are a COLOUR rather than a rectangle. A
//!    double border is two lines one pixel apart in two different colours; no
//!    dump can say whether they are there, and a screenshot only says "looks
//!    right to me". So the window frame is read out of a rendered frame, at 1.0
//!    and at 1.75, by probing the row through the middle of the window.
//!  - **Rects from the dump**, for everything that is geometry — through the
//!    widget TAGS (`preview_pane.toolbar_tag` …), never a hard-coded coordinate,
//!    so a look change moves the control and the test follows it.
//!
//! A machine with no headless GPU adapter skips, like every other pane test.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const wgpu = @import("wgpu");

const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const preview_pane = @import("preview_pane.zig");
const PreviewPane = preview_pane.PreviewPane;
const inspect_drawer = @import("inspect_drawer.zig");
const shortcuts = @import("shortcuts.zig");
const theme_dvui = @import("theme_dvui.zig");
const title_bar = @import("title_bar.zig");
const host_look = @import("host_look.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const bench = @import("../harness/bench.zig");
const harness_mod = @import("pane_test_harness.zig");
const hud = @import("../gpu/hud.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const headless = @import("../gpu/headless.zig");

const Session = ops_mod.Session;
const Project = project_mod.Project;
const allocator = std.testing.allocator;

/// One RGBA pixel out of a full-window readback.
const Pixel = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8,

    /// Perceptual-enough brightness for "is this line lighter than that one".
    fn luma(self: Pixel) f32 {
        return 0.299 * @as(f32, @floatFromInt(self.r)) +
            0.587 * @as(f32, @floatFromInt(self.g)) +
            0.114 * @as(f32, @floatFromInt(self.b));
    }
};

fn pixelAt(shot: ui_dump.Shot, x: u32, y: u32) Pixel {
    const index = (@as(usize, y) * shot.width + x) * 4;
    return .{
        .r = shot.pixels[index],
        .g = shot.pixels[index + 1],
        .b = shot.pixels[index + 2],
        .a = shot.pixels[index + 3],
    };
}

/// A scratch project the panes can be drawn over. The caller owns the path.
fn makeProject(root_out: *[]u8) !void {
    var tmp = std.testing.tmpDir(.{});
    // Deliberately NOT cleaned up here: the caller keeps the path for the whole
    // test and `tmpDir` cleans the whole tree when the process ends.
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    var project = try Project.createWithOptions(allocator, root, "sandbox3d", "Chrome", .{ .git = false });
    project.deinit();
    root_out.* = root;
}

/// Find the first widget with `tag` in a dump, or null.
fn taggedRect(dump: *const ui_dump.Dump, tag: []const u8) ?ui_lint.Rect {
    for (dump.frame.widgets) |widget| {
        if (std.mem.eql(u8, widget.tag, tag)) return widget.physical;
    }
    return null;
}

test "the window frame draws two hairlines at the window edge, at 1.0 and 1.75" {
    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);

    const theme = ds.tokens.current;
    const surface = theme.surface_0;

    for ([_]f32{ 1.0, 1.75 }) |scale| {
        const session = try Session.open(allocator, blocking_io.io(), root);
        defer session.deinit();
        try session.loadDefaultScene();
        var run = try ui_dump.Run.open(allocator, session, .shell, scale, .rest);
        defer run.deinit();
        var shot = try run.shot(allocator);
        defer shot.deinit(allocator);

        // One physical pixel at 1.0, two at 1.75 — `ds.hairline` is what the
        // frame is drawn with, so it is what the probe steps by.
        const line: u32 = @intFromFloat(@round(ds.hairline(scale) * scale));
        try std.testing.expect(line >= 1);
        // Halfway down the LEFT edge: past the rounded corners, on the straight
        // run where both rings are a full-strength vertical line.
        const row = shot.height / 2;

        // 1. The outer ring is near-black — darker than the app surface behind
        //    it, which is what separates the window from the desktop.
        var outer_darkest: f32 = 255;
        for (0..line) |offset| {
            outer_darkest = @min(outer_darkest, pixelAt(shot, @intCast(offset), row).luma());
        }
        try std.testing.expect(outer_darkest < @as(f32, @floatFromInt(surface.r)));

        // 2. The inner ring is white at ~10 %, so it is LIGHTER than the
        //    surface it sits on. This is the line that lifts the app off the
        //    dark ring; without it the frame reads as a smudge.
        var inner_brightest: f32 = 0;
        for (line..2 * line) |offset| {
            inner_brightest = @max(inner_brightest, pixelAt(shot, @intCast(offset), row).luma());
        }
        try std.testing.expect(inner_brightest > outer_darkest + 8);
        try std.testing.expect(inner_brightest > @as(f32, @floatFromInt(surface.r)) + 6);

        // 3. And inside both rings the app's own surface takes over again: the
        //    frame is two lines, not a gradient.
        const inside = pixelAt(shot, 2 * line + 1, row).luma();
        try std.testing.expect(inside < inner_brightest);
    }
}

test "on a Mac the OS draws the window's edge, so the app draws no frame inside it" {
    // Measured on any machine: the look is `host_look.system`, not the build's.
    host_look.system = .macos;
    defer host_look.system = host_look.pictured;
    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);
    for ([_]f32{ 1.0, 1.75 }) |scale| {
        const session = try Session.open(allocator, blocking_io.io(), root);
        defer session.deinit();
        try session.loadDefaultScene();
        var run = try ui_dump.Run.open(allocator, session, .shell, scale, .rest);
        defer run.deinit();
        var shot = try run.shot(allocator);
        defer shot.deinit(allocator);
        // The picture starts with the app's surface: the same at the very edge
        // as further in.
        const line: u32 = @intFromFloat(@round(ds.hairline(scale) * scale));
        const row = shot.height / 2;
        const edge = pixelAt(shot, 0, row).luma();
        const further_in = pixelAt(shot, 2 * line + 1, row).luma();
        try std.testing.expectApproxEqAbs(further_in, edge, 2);
    }
}

test "the tool bar holds its chips, the scene's name and the selection, on one centre line" {
    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);

    const theme = ds.tokens.current;
    for ([_]f32{ 1.0, 1.75 }) |scale| {
        const session = try Session.open(allocator, blocking_io.io(), root);
        defer session.deinit();
        try session.loadDefaultScene();
        var run = try ui_dump.Run.open(allocator, session, .preview, scale, .rest);
        defer run.deinit();
        // Something selected, so the bar's right-hand pill is drawn at all.
        run.scene.openDrawer();
        run.scene.preview.drawer.state.open = false;
        try run.settle(4);
        var dump = try run.capture(allocator);
        defer dump.deinit();

        const bar = taggedRect(&dump, preview_pane.toolbar_tag) orelse return error.NoToolbar;
        const title = taggedRect(&dump, preview_pane.scene_title_tag) orelse return error.NoSceneTitle;
        const pill = taggedRect(&dump, preview_pane.selection_pill_tag) orelse return error.NoSelectionPill;

        // One `ds.chip` per tool, each `chrome_chip_size` square, all of them
        // inside the bar — a horizontal box wider than its parent does not
        // shrink, it drops its last children silently.
        //
        // Found **by tag**, never by a rectangle: the row is the pane's full
        // width now, so "a button of preview_pane.zig inside the bar's x span"
        // also catches the status strip's own buttons below the picture.
        const chip = theme.chrome_chip_size * scale;
        var chips: usize = 0;
        var chips_left: f32 = std.math.floatMax(f32);
        var chips_right: f32 = 0;
        for (std.meta.tags(preview_pane.Tool)) |slot| {
            const name = slot.tagName() orelse continue;
            const found = taggedRect(&dump, name) orelse continue;
            chips += 1;
            chips_left = @min(chips_left, found.x);
            chips_right = @max(chips_right, found.right());
            try std.testing.expectApproxEqAbs(chip, found.w, 1.0);
            try std.testing.expectApproxEqAbs(chip, found.h, 1.0);
            try std.testing.expect(found.x >= bar.x - 0.5);
            try std.testing.expect(found.right() <= bar.right() + 0.5);
            try std.testing.expect(found.y >= bar.y - 0.5);
            try std.testing.expect(found.bottom() <= bar.bottom() + 0.5);
            // Every chip on the row's centre line, within one physical pixel.
            try std.testing.expectApproxEqAbs(bar.centerY(), found.centerY(), 1.5);
        }
        // Play, Pause, Stop, Step, Speed, Move, Rotate, Scale, Axes, Camera,
        // HUD, Debug draw, Screenshot, Record, Snapshot, Load, Performance,
        // Inspect. (`⋯` is not in a bar this wide.)
        try std.testing.expectEqual(@as(usize, 18), chips);

        // Left to right: the scene's name, the chips, the selection.
        try std.testing.expect(title.right() <= chips_left + 0.5);
        try std.testing.expect(pill.x >= chips_right - 0.5);
        // …and all three share the row's centre line, which is what makes a bar
        // read as one row rather than as three things that happen to be near
        // each other (`ui_lint.row_centre` says the same about every child).
        try std.testing.expectApproxEqAbs(bar.centerY(), title.centerY(), 1.5);
        try std.testing.expectApproxEqAbs(bar.centerY(), pill.centerY(), 1.5);
    }
}

test "the bar's ladder: the least-used chips fold into More first, then the pill goes, then the compact strip; the scene's name shortens last" {
    // Pure arithmetic over `planBar`, so the whole ladder is asserted without a
    // frame. The numbers are a stand-in for one bar: 300 px of chips wide, 160
    // with the least-used folded into `⋯`, 120 compact, a 120 px scene
    // switcher, an 80 px pill, 4 px gaps. The scene's name is what the bar is
    // about: cut to "ma…" it said nothing, and the chips it made room for were
    // the ones nobody reaches for.
    const title: f32 = 120;
    const room = struct {
        fn at(width: f32) preview_pane.BarRoom {
            return .{
                .room = width,
                .title = title,
                .pill = 80,
                .chips_wide = 300,
                .chips_narrow = 160,
                .chips_compact = 120,
                .gap = 4,
            };
        }
    };

    // Everything fits: 120 + 300 + 80 and three gaps is 512.
    const roomy = preview_pane.planBar(room.at(700));
    try std.testing.expect(!roomy.narrow);
    try std.testing.expectEqual(title, roomy.title_width);
    try std.testing.expect(roomy.show_pill);

    // 1. Squeezed, the least-used chips fold into `⋯` FIRST; the name and the
    //    pill keep their room.
    const squeezed = preview_pane.planBar(room.at(500));
    try std.testing.expect(squeezed.narrow and !squeezed.compact);
    try std.testing.expectEqual(title, squeezed.title_width);
    try std.testing.expect(squeezed.show_pill);

    // 2. Then the pill, which is a readout and not a control.
    const tight = preview_pane.planBar(room.at(340));
    try std.testing.expect(tight.narrow and !tight.compact);
    try std.testing.expect(!tight.show_pill);
    try std.testing.expectEqual(title, tight.title_width);

    // 3. Then Speed, the axes and the camera fold in too.
    const cramped = preview_pane.planBar(room.at(270));
    try std.testing.expect(cramped.compact);
    try std.testing.expectEqual(title, cramped.title_width);

    // 4. Only then does the name shorten.
    const last = preview_pane.planBar(room.at(230));
    try std.testing.expect(last.compact);
    try std.testing.expect(last.title_width > 0 and last.title_width < title);

    // The ladder is monotone: nothing that has yielded comes back at a narrower
    // width, or the bar rearranges itself twice while a window is dragged.
    var previous = preview_pane.planBar(room.at(700));
    var width: f32 = 700;
    while (width > 120) : (width -= 5) {
        const step = preview_pane.planBar(room.at(width));
        try std.testing.expect(step.title_width <= previous.title_width + 0.001);
        try std.testing.expect(!step.show_pill or previous.show_pill);
        try std.testing.expect(step.narrow or !previous.narrow);
        try std.testing.expect(step.compact or !previous.compact);
        previous = step;
    }
}

test "the tool bar is a row ABOVE the picture, not a panel floating over it" {
    // **The rule**: the game's picture is the game's. The
    // bar used to be a `ds.glass` panel centred over the top of the picture,
    // which put it on top of whatever the game draws in that corner — the
    // top-down template's `Pickups: 0 / 3` and the sandbox's `Sandbox` both
    // live there. It is a row of the pane now: full pane width, above the
    // picture, with a gutter below it.
    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);

    const theme = ds.tokens.current;
    for ([_]f32{ 1.0, 1.75, 2.0 }) |scale| {
        const session = try Session.open(allocator, blocking_io.io(), root);
        defer session.deinit();
        try session.loadDefaultScene();
        var run = try ui_dump.Run.open(allocator, session, .preview, scale, .rest);
        defer run.deinit();
        var dump = try run.capture(allocator);
        defer dump.deinit();

        const bar = taggedRect(&dump, preview_pane.toolbar_tag) orelse
            return error.NoToolbar;
        const picture = lintRect(run.scene.preview.content_rect orelse return error.NoPicture);

        // 1. Entirely above the picture: not one shared pixel.
        try std.testing.expectEqual(@as(f32, 0), bar.overlapArea(picture));
        try std.testing.expect(bar.bottom() <= picture.y + 0.5);
        // 2. The picture has the same gutter above it as on its sides.
        //    a screenshot caught the missing top inset.
        try std.testing.expectApproxEqAbs(@round(theme.preview_inset * scale), picture.y - bar.bottom(), 1.0);
        // 3. The pane's full width, so it is wider than the framed picture
        //    (which keeps a gutter on all four sides).
        try std.testing.expect(bar.x <= picture.x + 0.5);
        try std.testing.expect(bar.right() >= picture.right() - 0.5);

        // 4. `chrome_toolbar_height` plus the hairline it is separated from the
        //    picture by — and whole physical pixels at every scale, or the
        //    hairline is grey and everything under it starts on a fraction.
        const drawn = (theme.chrome_toolbar_height + ds.hairline(scale)) * scale;
        try std.testing.expectApproxEqAbs(drawn, bar.h, 1.0);
        try std.testing.expectApproxEqAbs(@round(bar.y), bar.y, 0.02);
        try std.testing.expectApproxEqAbs(@round(bar.bottom()), bar.bottom(), 0.02);
    }
}

test "the tool bar starts at the preview inset without a centering spacer" {
    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);
    for ([_]f32{ 1, 1.75, 2 }) |scale| {
        const session = try Session.open(allocator, blocking_io.io(), root);
        defer session.deinit();
        try session.loadDefaultScene();
        var run = try ui_dump.Run.open(allocator, session, .preview, scale, .rest);
        defer run.deinit();
        var dump = try run.capture(allocator);
        defer dump.deinit();
        const picture = lintRect(run.scene.preview.content_rect.?);
        const play = taggedRect(&dump, preview_pane.Tool.play.tagName().?).?;
        if (taggedRect(&dump, preview_pane.scene_title_tag)) |title| {
            try std.testing.expectApproxEqAbs(picture.x, title.x, 1.0);
            try std.testing.expect(play.x - title.right() <= 2 * ds.tokens.current.space_2xs * scale + 1);
        } else try std.testing.expectApproxEqAbs(picture.x, play.x, 1.0);
        const narrow = preview_pane.planBar(.{ .room = 390, .title = 90, .pill = 0, .chips_wide = 650, .chips_narrow = 320, .gap = 4, .scale = scale });
        try std.testing.expectEqual(@as(f32, 0), narrow.lead);
    }
}

test "the picture belongs to the game: the pane draws no widget over it" {
    // The general form of the report. The bar, the status pills and
    // every readout used to float INSIDE the picture, so anything the game drew
    // there was under the editor's own chrome. The picture is the game's now:
    // the pane's widgets are the row above it and the strip below it, and the
    // only things allowed over the picture are the ones that are ABOUT it —
    // the drop pill while a file is dragged, and the drawer, which is another
    // file and is shut here.
    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);

    for ([_]f32{ 1.0, 1.75 }) |scale| {
        const session = try Session.open(allocator, blocking_io.io(), root);
        defer session.deinit();
        try session.loadDefaultScene();
        var run = try ui_dump.Run.open(allocator, session, .preview, scale, .hover);
        defer run.deinit();
        var dump = try run.capture(allocator);
        defer dump.deinit();

        const picture = lintRect(run.scene.preview.content_rect orelse return error.NoPicture);
        try expectPaneClearOf(&dump, picture, picture);
    }
}

test "nothing the editor draws covers the game's own HUD corner" {
    // **A small window** (1280 x 720 physical at 175 %, 731 x 411
    // logical): the floating bar sat straight on top of `Pickups: 0 / 3`, the
    // one thing the top-down template's HUD has to say. It reproduces at THIS
    // size and not at the 1400 x 860 every other pane measurement uses — the
    // bar is centred, so a wider pane moves it clear of the corner and the
    // defect disappears from the measurement while staying in the product.
    var fixture = try HudFixture.open();
    defer fixture.deinit();
    try fixture.harness.drawPicture(&fixture.scene);

    var dump = try ui_dump.captureUi(allocator, &fixture.harness, &fixture.scene, .{
        .pane = .preview,
        .scale = report_scale,
    });
    defer dump.deinit();

    const picture = lintRect(fixture.scene.preview.content_rect orelse return error.NoPicture);
    const corner = hudCorner(&fixture.session.world, picture) orelse return error.NoHudLabel;
    try expectPaneClearOf(&dump, corner, picture);

    // …and the label is really THERE. A free rectangle is not a visible label:
    // the picture is rendered from the game's camera with the game's HUD on, so
    // the corner is counted for the label's own colour — `[1, 0.85, 0.4]`, the
    // template's amber, which nothing in the editor's neutral chrome is near.
    var shot = try readWindow(&fixture.harness);
    defer shot.deinit(allocator);
    const amber = countAmber(shot, corner);
    if (amber < min_label_pixels) {
        std.debug.print(
            "the HUD label draws {d} amber pixels in its corner, under the {d} a line of text takes\n",
            .{ amber, min_label_pixels },
        );
        return error.HudLabelNotVisible;
    }
}

/// The fewest amber pixels a rendered `Pickups: 0 / 3` leaves in its corner. A
/// floor, not a count: the glyphs' coverage depends on the font and the target
/// size, and what the test is about is "a line of text is drawn here" versus
/// "a grey panel is".
const min_label_pixels: usize = 40;

/// The whole window as pixels, for a fixture that owns its own harness rather
/// than a `ui_dump.Run`.
fn readWindow(harness: *harness_mod.Harness) !ui_dump.Shot {
    const pixels = try harness.readback(allocator);
    return .{ .pixels = pixels, .width = harness.width, .height = harness.height };
}

/// How many pixels of `area` are the HUD label's amber. Deliberately loose —
/// a glyph's edges are blended with whatever is behind them — and deliberately
/// far from anything the editor's neutral chrome draws.
fn countAmber(shot: ui_dump.Shot, area: ui_lint.Rect) usize {
    var count: usize = 0;
    const left: u32 = @intFromFloat(@max(0, @floor(area.x)));
    const top: u32 = @intFromFloat(@max(0, @floor(area.y)));
    const right: u32 = @min(shot.width, @as(u32, @intFromFloat(@max(0, @ceil(area.right())))));
    const bottom: u32 = @min(shot.height, @as(u32, @intFromFloat(@max(0, @ceil(area.bottom())))));
    var y = top;
    while (y < bottom) : (y += 1) {
        var x = left;
        while (x < right) : (x += 1) {
            const pixel = pixelAt(shot, x, y);
            // ⚠ Widened first: `pixel.b + 60` is u8 arithmetic and panics on a
            // bright blue, which is a pixel this rule is meant to REJECT — the
            // test crashed rather than failing the day a mutation put the grey
            // tool bar back over the corner.
            const red: u16 = pixel.r;
            const green: u16 = pixel.g;
            const blue: u16 = pixel.b;
            if (red < 150) continue;
            if (green < 110 or green > red) continue;
            if (blue + 60 > red) continue;
            count += 1;
        }
    }
    return count;
}

/// Fail when any widget the PREVIEW PANE drew covers `area`. `picture` is what
/// tells a container from a cover: the image and every box it is nested in hold
/// the whole picture, and they are the thing being covered rather than a cover.
fn expectPaneClearOf(dump: *const ui_dump.Dump, area: ui_lint.Rect, picture: ui_lint.Rect) !void {
    for (dump.frame.widgets) |widget| {
        if (!widget.visible or widget.physical.empty()) continue;
        // Only the editor's own chrome: the design system's frame boxes are
        // another file, and so is the drawer (shut in this pane).
        if (!preview_pane.ownsSourceFile(widget.src_file)) continue;
        if (contains(widget.physical, picture)) continue;
        // The drop pill is ABOUT the picture — it says what dropping the file
        // under the pointer will do — so it is allowed to be over it. Nothing
        // is dragging in these runs, so it is not drawn either.
        if (std.mem.eql(u8, widget.tag, preview_pane.drop_pill_tag)) continue;
        // …and "preparing preview…" is the picture's own stand-in, drawn where
        // the picture will be rather than on top of one.
        if (std.mem.eql(u8, widget.tag, preview_pane.placeholder_tag)) continue;
        const shared = widget.physical.overlapArea(area);
        if (shared <= 0.25) continue;
        std.debug.print(
            "{s}@{s}:{d} covers {d:.0} square px of the game's picture\n",
            .{ widget.name, widget.src_file, widget.src_line, shared },
        );
        return error.PictureCovered;
    }
}

/// A display.
const report_scale: f32 = 1.75;
/// **The editor's default window, in PHYSICAL pixels** — the size a report
/// was made at. `Harness` takes physical and divides by the scale.
const report_width: u32 = 1280;
const report_height: u32 = 720;

/// The whole shell over a top-down 2-D project at the person's window size.
const HudFixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    harness: harness_mod.Harness,
    scene: ui_dump.Scene,

    fn open() !HudFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "topdown" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "top_down_2d", "Corner", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();

        var harness = try harness_mod.openShared(allocator, report_width, report_height);
        errdefer harness.deinit();
        harness.scale = report_scale;
        harness.fixed_clock = true;
        var scene = try ui_dump.Scene.init(allocator, &harness, session);
        errdefer scene.deinit();
        var fixture: HudFixture = .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .harness = harness,
            .scene = scene,
        };
        // The picture the PLAYER gets: the game's own camera, the game's own
        // HUD, really rendered — so the probe below asks whether the label is
        // VISIBLE, not merely whether a rectangle is free.
        fixture.scene.live_preview_2d = true;
        for (0..ui_dump.Run.settle_frames) |_| {
            try fixture.harness.open();
            fixture.scene.draw();
            try fixture.harness.close();
        }
        return fixture;
    }

    fn deinit(self: *HudFixture) void {
        self.scene.deinit();
        self.harness.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

test "the compact toolbar at 1.75 aligns with the game and leaves a visible gutter" {
    var fixture = try HudFixture.open();
    defer fixture.deinit();
    try fixture.harness.drawPicture(&fixture.scene);
    // The game texture is already rendered. Capture just the editor window:
    // a nested HUD render owns another dvui window and another capture frame.
    fixture.scene.live_preview_2d = false;
    var measured = try ui_dump.lintUi(allocator, &fixture.harness, &fixture.scene, .{ .pane = .preview, .scale = report_scale });
    defer measured.findings.deinit();
    defer measured.dump.deinit();
    const picture = lintRect(fixture.scene.preview.content_rect.?);
    const bar = taggedRect(&measured.dump, preview_pane.toolbar_tag) orelse return error.NoToolbar;
    // The bar's first control, the scene switcher, starts where the picture
    // does: the scene's name stays at this size, and the chips fold first.
    const lead = taggedRect(&measured.dump, preview_pane.scene_title_tag) orelse return error.NoSceneSwitcher;
    try std.testing.expectApproxEqAbs(picture.x, lead.x, 1);
    try std.testing.expectApproxEqAbs(@round(ds.tokens.current.preview_inset * report_scale), picture.y - bar.bottom(), 1);
    try std.testing.expectEqual(@as(usize, 0), measured.findings.items.len);
    const pixels = try fixture.harness.readback(allocator);
    defer allocator.free(pixels);
    try ui_dump.writeShot(allocator, .{ .width = report_width, .height = report_height, .pixels = pixels }, ".zig-cache/ui-review/toolbar-175.png");
}

/// The HUD's top-left label as a rectangle of the window, from the engine's own
/// layout. Deliberately NARROWER than the text really is (half an em a
/// character, where even a mono face is nearer six tenths): a probe that
/// over-claims fails on something that is not covering anything.
fn hudCorner(world: *const World, picture: ui_lint.Rect) ?ui_lint.Rect {
    const width: u32 = @intFromFloat(@max(1, @round(picture.w)));
    const height: u32 = @intFromFloat(@max(1, @round(picture.h)));
    for (world.entitiesWith(components.Label)) |entity| {
        const label = world.getComponent(entity, components.Label) orelse continue;
        if (label.anchor != .top_left) continue;
        const item = hud.itemFor(label, width, height) orelse continue;
        const em: f32 = @floatFromInt(item.size_px);
        return .{
            .x = picture.x + item.x,
            .y = picture.y + item.y,
            .w = em * 0.5 * @as(f32, @floatFromInt(item.text.len)),
            .h = em,
        };
    }
    return null;
}

/// A physical rect as the lint's plain one, so a widget from the dump and a
/// rect the pane measured can be compared with the same arithmetic.
fn lintRect(rect: dvui.Rect.Physical) ui_lint.Rect {
    return .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
}

/// True when `outer` holds all of `inner` — how a container is told from a
/// cover.
fn contains(outer: ui_lint.Rect, inner: ui_lint.Rect) bool {
    return outer.x <= inner.x + 0.5 and
        outer.y <= inner.y + 0.5 and
        outer.right() >= inner.right() - 0.5 and
        outer.bottom() >= inner.bottom() - 0.5;
}

test "the inspect drawer is a glass panel over the picture, not a box beside it" {
    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);

    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();
    var run = try ui_dump.Run.open(allocator, session, .drawer, 1.0, .rest);
    defer run.deinit();
    var dump = try run.capture(allocator);
    defer dump.deinit();

    const panel = taggedRect(&dump, inspect_drawer.glass_tag) orelse return error.NoDrawer;
    const picture = run.scene.preview.content_rect orelse return error.NoPicture;

    // **Over the picture**: its right edge is the picture's right edge, and it
    // takes the picture's full height. The old drawer was a plain box inside
    // the preview's overlay; this one is a `dvui.FloatingWidget` placed in
    // WINDOW coordinates, and getting that conversion wrong puts it off screen.
    try std.testing.expectApproxEqAbs(picture.x + picture.w, panel.right(), 1.5);
    try std.testing.expectApproxEqAbs(picture.y, panel.y, 1.5);
    try std.testing.expectApproxEqAbs(picture.h, panel.h, 1.5);
    try std.testing.expect(panel.x > picture.x);

    // …and it is a SUBWINDOW: the drawer's own widgets are drawn under a
    // `Floating`, which is what makes its text fields and row menus reachable
    // once the panel is focused on a press (`InspectDrawer.focusOnPress`).
    var floating = false;
    for (dump.frame.widgets) |widget| {
        if (std.mem.eql(u8, widget.name, "Floating")) floating = true;
    }
    try std.testing.expect(floating);
}

test "the blur is on by default, and both opt-outs turn it off" {
    // The design system's fallback is a DESIGNED state, not a failure: with no
    // capture a glass panel paints `glass_alpha_opaque` and keeps its tint, its
    // hairline and its top edge highlight. It has to actually be near-opaque,
    // or "glass" is a transparent hole over a live 3-D view.
    const theme = ds.tokens.current;
    try std.testing.expect(theme.glass_alpha_opaque > theme.glass_alpha);
    try std.testing.expect(theme.glass_alpha_opaque >= 245);

    // **On by default**, since dvui's wgpu render target renders
    // (`theme_dvui.backdropCapture` tells the whole story).
    theme_dvui.setBackdropCapture(null);
    try std.testing.expect(theme_dvui.backdropCapture());

    // Opt-out one: the persisted preference the shell applies at startup.
    theme_dvui.applyPreference(true);
    try std.testing.expect(!theme_dvui.backdropCapture());
    theme_dvui.applyPreference(false);
    try std.testing.expect(theme_dvui.backdropCapture());

    // A test (and the measuring arms below) can still force either answer.
    theme_dvui.setBackdropCapture(false);
    try std.testing.expect(!theme_dvui.backdropCapture());
    theme_dvui.setBackdropCapture(true);
    try std.testing.expect(theme_dvui.backdropCapture());
    theme_dvui.setBackdropCapture(null);
}

test "the tool bar's width is the sum of its slots, so no chip falls off the end" {
    // Pure arithmetic over `Tool`, at every scale: a horizontal box in dvui
    // does not shrink when it is too wide, it overflows and its last children
    // are simply not drawn — so the width the ladder weighs has to be the width
    // the strip really takes.
    const theme = ds.tokens.current;
    const slots = [_]preview_pane.Tool{
        .play,      .pause,  .stop,     .separator, .move,      .rotate,
        .scale,     .space,  .camera,   .hud,       .debug,     .screenshot,
        .separator, .record, .snapshot, .load,      .separator, .inspect,
    };
    for ([_]f32{ 1.0, 1.75, 2.0 }) |scale| {
        var content: f32 = 0;
        for (slots, 0..) |slot, index| {
            if (index > 0) content += theme.space_2xs;
            content += slot.width(scale);
        }
        const measured = preview_pane.toolbarWidth(&slots, scale);
        try std.testing.expectApproxEqAbs(content, measured, 1.0);
        // The row is `chrome_toolbar_height` plus its hairline, and both edges
        // land on whole physical pixels — the picture starts at the bottom one.
        const height = preview_pane.barHeight(scale);
        try std.testing.expect(height > theme.chrome_toolbar_height);
        try std.testing.expect(height >= theme.chrome_chip_size);
        try std.testing.expect(ds.isSnapped(height, scale));
    }
}

test "the glass surfaces cost less than a millisecond a frame" {
    // **The Phase 7.5 gate's number**, now that the blur actually renders.
    //
    // Four arms over the same three rects, 200 frames each, on the real wgpu
    // device:
    //
    //   * `plain` — opaque boxes. The baseline: what the same rectangles cost
    //     with no glass at all.
    //   * `surface` — `ds.glass` with no capture, the design system's
    //     near-opaque fallback. The tint, the hairline and the top-edge
    //     highlight, each in its own subwindow.
    //   * `cached` — the frosted look with a WITNESS THAT DOES NOT MOVE: one
    //     capture, then a textured quad per panel per frame. This is a stopped
    //     preview, which is most of an editing session.
    //   * `capturing` — the witness moving every frame, so the backdrop is
    //     re-blurred every frame. This is a PLAYING preview, and it is the
    //     expensive arm: a capture replays the background's render commands and
    //     then runs ~2·log2(radius) resampling passes over the captured area.
    //
    // The gate is the LOOK: cached glass against plain boxes, under 1 ms. The
    // capturing arm is reported and is what the witness rule
    // (`PreviewPane.glassWitness`) exists to avoid paying for.
    // Both scales the editor is ever run at: the window is 1400 x 860 LOGICAL
    // either way, so 175 % is the same layout over 2.4 million more pixels —
    // and a capture is measured in pixels.
    // Two hundred frames an arm make a time worth judging; where the clock is
    // not judged (`bench.clockVerdict`), a dozen still give the ring-slot
    // counts, and on a GPU that runs on the CPU every frame is drawn there.
    const frames: usize = if (bench.clockVerdict().trusted) 200 else 12;
    for ([_]f32{ 1.0, 1.75 }) |scale| {
        const pixels_w: u32 = @intFromFloat(@round(1400 * scale));
        const pixels_h: u32 = @intFromFloat(@round(860 * scale));
        var harness = try harness_mod.openShared(allocator, pixels_w, pixels_h);
        defer harness.deinit();
        harness.drawn = true;
        harness.scale = scale;

        var body: Surfaces = .{};
        const plain_ms = try timeBody(&harness, &body, frames, .plain);
        const surface_ms = try timeBody(&harness, &body, frames, .surface);
        const cached_ms = try timeBody(&harness, &body, frames, .cached);
        // A COUNT, read right after the arm that produced it: how many slots of
        // the renderer's uniform ring the last frame took. It is the witness
        // rule as a number, and it is the same on any machine.
        const slots_cached = harness.overlay.renderer.uniform_slots_used;
        const capturing_ms = try timeBody(&harness, &body, frames, .capturing);
        const slots_capturing = harness.overlay.renderer.uniform_slots_used;
        const throttled_ms = try timeBody(&harness, &body, frames, .throttled);

        std.debug.print(
            "glass cost at {d:.2}x ({d}x{d} px, {d} frames, 3 panels): plain {d:.4} ms/frame, opaque surface {d:.4} (+{d:.4}), blurred+cached {d:.4} (+{d:.4}), playing every {d}th frame {d:.4} (+{d:.4}), playing every frame {d:.4} (+{d:.4})\n",
            .{
                scale,                 pixels_w,
                pixels_h,              frames,
                plain_ms,              surface_ms,
                surface_ms - plain_ms, cached_ms,
                cached_ms - plain_ms,  PreviewPane.play_witness_period,
                throttled_ms,          throttled_ms - plain_ms,
                capturing_ms,          capturing_ms - plain_ms,
            },
        );
        std.debug.print(
            "glass ring slots at {d:.2}x: {d} cached (a frozen witness), {d} capturing\n",
            .{ scale, slots_cached, slots_capturing },
        );

        // ── What is true on ANY machine, asserted unconditionally ──────────
        //
        // A ring slot is a COUNT: the same on a quiet machine, on a loaded one
        // and on a shared CI runner, which is exactly what a clock is not. A
        // frozen witness must cost ONE capture however long the frame took,
        // and a moving one must cost more than one and must not run the ring
        // dry — that is the witness rule itself, stated as a number
        // (`PreviewPane.glassWitness`).
        try std.testing.expect(glassSlotsOk(slots_cached, slots_capturing));

        // ── The BUDGET, only where the clock means anything (`bench.clockVerdict`:
        // not on CI, not with ZIGAME_NO_PERF_ASSERTS, not beside another build) ──
        const verdict = bench.clockVerdict();
        if (!verdict.trusted) {
            std.debug.print("glass budget not asserted at {d:.2}x: {s}\n", .{ scale, verdict.reason });
            continue;
        }
        // The ordering the whole design rests on — capturing is the expensive
        // arm, which is why the throttle exists — is a WALL CLOCK comparison
        // too, and a parallel build inverts it by a millisecond (2026-09-05: a
        // second `test:all` in another worktree made the throttled arm 0.9 ms
        // dearer than the capturing one). It belongs under this gate with the
        // budgets, not above it with the counts.
        try std.testing.expect(capturing_ms >= throttled_ms - clock_slop_ms);
        // The look, cached — a stopped preview, which is most of a session.
        try expectUnderBudget(&harness, &body, frames, .cached, plain_ms, cached_ms);
        // …the fallback is never the expensive one, or the opt-out would cost
        // more than the thing it opts out of…
        try expectUnderBudget(&harness, &body, frames, .surface, plain_ms, surface_ms);
        // …and the PLAYING arm, which is the one the throttle exists for. An
        // unthrottled capture is 2.3 ms a frame at 175 % — over the budget on
        // its own, which is why `play_witness_period` is not 1.
        try expectUnderBudget(&harness, &body, frames, .throttled, plain_ms, throttled_ms);
    }
}

/// The per-frame budget one glass surface layer may add, in milliseconds.
const glass_budget_ms: f64 = 1.0;
/// How much two wall-clock measurements of the same work may disagree by
/// before the difference means anything. A comparison of two timings is still a
/// clock, so the ORDERING assertions carry it too.
const clock_slop_ms: f64 = 0.5;

/// **Whether the renderer's uniform ring behaved**, whatever the machine was
/// doing. A COUNT, so it is the same on a quiet machine, on a loaded one and on
/// a shared CI runner — which is exactly what a wall clock is not. Pure, so the
/// rule is a function a test can hand both answers to
/// (`the glass budget is gated on the clock…`).
///
/// Two things have to hold every frame, on any machine:
///
///  * **the ring is never run dry.** `uniform_slot_count` is 256 in the wgpu
///    backend and a frame that asks for more silently reuses a slot the GPU is
///    still reading, which is a flicker nobody can reproduce.
///  * **a moving witness takes more than one.** The renderer counts from one,
///    so one slot is a frame that was never drawn, and its clock says nothing.
///  * **a frozen witness never costs MORE than a moving one.** Re-blurring is
///    the expensive arm by construction, and if freezing it ever cost more,
///    `PreviewPane.glassWitness` — the whole throttle — would be backwards.
fn glassSlotsOk(cached: u32, capturing: u32) bool {
    return cached > 0 and capturing > 1 and cached < 256 and capturing < 256 and cached <= capturing;
}

/// **A budget breached once may be a scheduling stall; breached twice, it is a
/// budget breach.** The first measurement is already in hand; only a failing
/// one pays for a second opinion, so the common case costs nothing and the
/// flaky case is re-run rather than reported.
fn expectUnderBudget(
    harness: *harness_mod.Harness,
    body: *Surfaces,
    frames: usize,
    mode: Surfaces.Mode,
    plain_ms: f64,
    measured_ms: f64,
) !void {
    if (measured_ms - plain_ms < glass_budget_ms) return;
    const plain_again = try timeBody(harness, body, frames, .plain);
    const again = try timeBody(harness, body, frames, mode);
    const delta = @min(measured_ms - plain_ms, again - plain_again);
    if (delta < glass_budget_ms) {
        std.debug.print(
            "{s}: {d:.4} ms over plain on the first pass, {d:.4} on the second — taking the second\n",
            .{ @tagName(mode), measured_ms - plain_ms, again - plain_again },
        );
        return;
    }
    std.debug.print(
        "{s}: {d:.4} ms over plain, twice (budget {d:.4})\n",
        .{ @tagName(mode), delta, glass_budget_ms },
    );
    return error.GlassOverBudget;
}

test "the glass budget is gated on the clock; the slot counts never are" {
    // **The gate itself, as a test.** The budget is asserted only where
    // `bench.clockVerdict` trusts the clock (not on CI, not with the explicit
    // opt-out, not with `ZIGAME_BUSY`; `bench_tests` holds its rule), and a
    // budget it skips says why, so a skipped assertion is never silent. The
    // ring-slot rule is asserted in every case, because a count does not care
    // what else the machine was doing.
    const verdict = bench.clockVerdict();
    try std.testing.expect(verdict.trusted or verdict.reason.len > 0);

    // The count rule can say yes and can say no, whatever the clock says.
    try std.testing.expect(glassSlotsOk(12, 12));
    try std.testing.expect(glassSlotsOk(1, 12));
    // A frozen witness costing MORE than a moving one is the throttle backwards.
    try std.testing.expect(!glassSlotsOk(13, 12));
    // A frame that filled the ring would reuse a slot the GPU is still reading.
    try std.testing.expect(!glassSlotsOk(12, 256));
    try std.testing.expect(!glassSlotsOk(256, 300));
    // …and frames that were only measured take none, and none counts as one.
    try std.testing.expect(!glassSlotsOk(0, 12));
    try std.testing.expect(!glassSlotsOk(1, 1));
}

/// The editor's three floating surfaces — a tool bar, a status row and a
/// drawer — over a gradient, drawn one of four ways.
const Surfaces = struct {
    mode: Mode = .plain,
    /// Frames drawn so far, which the witness is derived from.
    frames: u64 = 0,
    /// What is passed to `ds.glassScene`: frozen in the cached arm, the frame
    /// number in the capturing arm, the frame number over the throttle period
    /// in the throttled arm.
    witness: u64 = 0,

    const Mode = enum {
        /// Opaque boxes: the baseline.
        plain,
        /// `ds.glass` with no capture — the design system's near-opaque
        /// fallback, which is also what the reduced-transparency opt-out draws.
        surface,
        /// The frosted look with a witness that does not move: one capture,
        /// then a textured quad per panel per frame. A stopped preview.
        cached,
        /// The witness moving every frame: a capture per frame. A playing
        /// preview with the throttle turned off.
        capturing,
        /// The witness moving every `PreviewPane.play_witness_period` frames:
        /// what a playing preview actually passes.
        throttled,
    };

    const rects = [3]dvui.Rect{
        .{ .x = 520, .y = 24, .w = 520, .h = 40 },
        .{ .x = 600, .y = 780, .w = 240, .h = 40 },
        .{ .x = 1040, .y = 8, .w = 360, .h = 840 },
    };

    pub fn draw(self: *Surfaces) void {
        const theme = ds.tokens.current;
        self.frames += 1;
        self.witness = switch (self.mode) {
            .plain, .surface, .cached => 0,
            .capturing => self.frames,
            .throttled => PreviewPane.playWitness(self.frames),
        };

        // The editor's own shape: one `ds.glassScene` over the picture that
        // every panel samples, opened with no rect when there is no blur.
        var plan = ds.glassScene(@src()).witness(self.witness);
        if (self.mode != .plain and self.mode != .surface) {
            plan = plan.rect(.{ .x = 0, .y = 0, .w = 1400, .h = 860 });
        }
        const scene = plan.begin();

        var page = dvui.box(@src(), .{}, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.surface_0 },
        });
        page.deinit();

        inline for (rects, 0..) |rect, index| {
            if (self.mode == .plain) {
                var floater: dvui.FloatingWidget = undefined;
                floater.init(@src(), .{}, .{ .rect = rect, .id_extra = index });
                var surface = dvui.box(@src(), .{}, .{
                    .expand = .both,
                    .background = true,
                    .color_fill = .{ .color = theme.surface_1 },
                    .corners = dvui.CornerRect.round(theme.radius_md),
                    .border = ds.border(theme.border_width),
                    .color_border = .{ .color = theme.border },
                });
                surface.deinit();
                floater.deinit();
            } else {
                var surface = ds.glass(@src())
                    .rect(rect)
                    .scene(scene)
                    .idExtra(index)
                    .radius(theme.radius_md)
                    .draw();
                surface.deinit();
            }
        }
        scene.end();
    }
};

test "the render backend hands its views back: a capture a frame holds the same count" {
    // **The leak, watched — and now watched at the source.** dvui's wgpu
    // backend keeps a render view per target in `target_views`, and
    // `textureDestroy` used to release only two of its three registries: one
    // blurred backdrop orphaned ~10 views a capture, a live view holds its
    // texture open, and `zig build test:all` died mid-gate-7 with
    // "wgpuDeviceCreateTexture 'dvui_target': Not enough memory left" the day
    // the blur went on. The editor carried a stopgap (`purgeRenderTargets`,
    // called at the end of every frame) until dvui `6589479` fixed
    // `releaseRegistries`; this is what replaced it.
    //
    // The claim is not "the map is empty" — dvui is free to keep a cache — it
    // is that a STEADY UI does not grow: the same three glass panels, a
    // capture every frame, and both counts identical frame after frame.
    var harness = try harness_mod.openShared(allocator, 1400, 860);
    defer harness.deinit();
    harness.drawn = true;

    // The synthetic clock, because dvui's own animations run on
    // `Window.begin`'s timestamp and a panel that is still fading in captures
    // differently from a settled one: with the real clock the warm-up finished
    // at a different point of the fade on every run and the reference count
    // came out 11 or 12 depending on the machine's mood.
    harness.fixed_clock = true;

    var body: Surfaces = .{ .mode = .capturing };
    // Warm-up: the first frames create the panels' textures, the blur chain's
    // targets and dvui's own caches, and the surfaces' fade-in has to finish.
    // That growth is not a leak; what follows it must be flat.
    try harness.settle(&body, 20);
    const targets = harness.overlay.renderer.renderTargetViewCount();
    const textures = harness.overlay.renderer.textureViewCount();
    try std.testing.expect(targets > 0 and textures > 0);
    for (0..30) |frame| {
        try harness.frame(&body);
        const now_targets = harness.overlay.renderer.renderTargetViewCount();
        const now_textures = harness.overlay.renderer.textureViewCount();
        if (now_targets != targets or now_textures != textures) {
            std.debug.print(
                "frame {d}: {d} render-target views (was {d}), {d} texture views (was {d})\n",
                .{ frame, now_targets, targets, now_textures, textures },
            );
            return error.RenderViewsLeaked;
        }
    }
    std.debug.print(
        "render views over 30 capturing frames: {d} render targets, {d} textures, flat\n",
        .{ targets, textures },
    );
}

test "headless frames are paced: each waits for the GPU to finish the one two before it, as a present does" {
    // **Nothing else paces a test's frames.** A window's present waits for its
    // swapchain, which keeps two frames in flight; the harness's offscreen
    // frame only submitted and polled, so on a GPU that runs on the CPU (WARP,
    // lavapipe) a test recorded frames far faster than they were drawn, and
    // each frame's capture targets stayed alive until it was. The glass
    // benchmark at 175 % grew its process by gigabytes that way, and a CI
    // runner's next texture failed with "wgpuDeviceCreateTexture
    // 'dvui_target': Not enough memory left".
    //
    // The witness is wgpu's own: a work-done callback asked for just before a
    // frame covers every frame before it, and once the frame after that one
    // has closed it has run. Capturing glass at 175 % is the heaviest frame
    // this file draws.
    var harness = try harness_mod.openShared(allocator, 2450, 1505);
    defer harness.deinit();
    harness.drawn = true;
    harness.scale = 1.75;
    var body: Surfaces = .{ .mode = .capturing };
    try harness.settle(&body, 2);
    for (0..8) |frame| {
        const asked = frames_drawn.load(.acquire);
        _ = wgpu.wgpuQueueOnSubmittedWorkDone(harness.device.queue, .{
            .nextInChain = null,
            .mode = wgpu.WGPUCallbackMode_AllowSpontaneous,
            .callback = &countDrawn,
            .userdata1 = null,
            .userdata2 = null,
        });
        try harness.frame(&body);
        try harness.frame(&body);
        if (frames_drawn.load(.acquire) == asked) {
            std.debug.print("frame {d}: the frames two before it were still being drawn when it ended\n", .{frame * 2 + 1});
            return error.FramesNotPaced;
        }
    }
}

/// How many work-done callbacks have run (`headless frames are paced…`). A
/// global, not the test's stack: a callback that runs after a failed test
/// returned still has somewhere to write.
var frames_drawn = std.atomic.Value(u32).init(0);

fn countDrawn(_: wgpu.WGPUQueueWorkDoneStatus, _: wgpu.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    _ = frames_drawn.fetchAdd(1, .acq_rel);
}

test "harness open/close cycles with glass leave the device exactly as they found it" {
    // **The harness's half of the contract.** The suite shares ONE headless
    // device (`headless.sharedDevice`), so anything a pane test leaves on it is
    // paid for by every test that runs afterwards — and the bill arrives as
    // *"wgpuDeviceCreateTexture, label = 'dvui_target': Not enough memory
    // left"* in whichever test happens to ask for the biggest texture, which
    // is this file's glass benchmark at 175 %.
    //
    // A blurred backdrop is the expensive case on purpose: one capture is a
    // full-resolution grab plus the dual-Kawase down/up chain, ~10 render
    // targets, and every one of them has to be handed back when the window
    // goes. The count asserted is `numAllocated` — what wgpu-native's registry
    // still HOLDS, not merely what we still have a handle to — and it is read
    // through `headless.census`, which allocates nothing and polls nothing, so
    // reading it cannot change what it measures.
    //
    // This was written while hunting the leak that killed `test:all`, and it
    // has never been red: the harness is innocent, and the numbers say so
    // (0 textures, 0 views, 0 buffers, fifty times). It can still say no —
    // skipping `self.target.deinit()` in `Harness.deinit` fails it on cycle 0
    // with "2 textures (was 1), 2 views (was 1)".
    //
    // Fifty are for a graphics driver, which has run out of its own things after
    // dozens. A software adapter has no such driver and takes up to twenty
    // seconds for each, so there are five of them there.
    var body: Surfaces = .{ .mode = .capturing };
    const device = try headless.sharedDevice();
    const cycles: usize = if (device.software) 5 else 50;

    // One whole cycle first: the design system's fonts, dvui's own caches and
    // the renderer's pipelines are built once and belong in the baseline.
    {
        var warm = try harness_mod.openShared(allocator, 700, 500);
        warm.fixed_clock = true;
        warm.drawn = true;
        try warm.settle(&body, 12);
        warm.deinit();
    }
    const settled = headless.census(device.instance);

    for (0..cycles) |cycle| {
        var harness = try harness_mod.openShared(allocator, 700, 500);
        harness.fixed_clock = true;
        harness.drawn = true;
        body = .{ .mode = .capturing };
        try harness.settle(&body, 12);
        harness.deinit();
        const now = headless.census(device.instance);
        if (now.textures != settled.textures or now.texture_views != settled.texture_views or now.buffers != settled.buffers) {
            std.debug.print(
                "cycle {d}: {d} textures (was {d}), {d} views (was {d}), {d} buffers (was {d})\n",
                .{ cycle, now.textures, settled.textures, now.texture_views, settled.texture_views, now.buffers, settled.buffers },
            );
            return error.HarnessLeftSomethingOnTheDevice;
        }
    }
    std.debug.print(
        "{d} capturing harness cycles: {d} textures, {d} views, {d} buffers, flat\n",
        .{ cycles, settled.textures, settled.texture_views, settled.buffers },
    );
}

/// Mean wall-clock milliseconds of one frame of `body` in `mode`, after eight
/// settling frames. `std.time.Timer` is gone on this master: monotonic time is
/// `std.Io.Timestamp.now(io, .awake)` plus `durationTo` (zig-toolchain skill).
fn timeBody(harness: *harness_mod.Harness, body: *Surfaces, frames: usize, mode: Surfaces.Mode) !f64 {
    body.mode = mode;
    try harness.settle(body, 8);
    const io = blocking_io.io();
    const started: std.Io.Timestamp = .now(io, .awake);
    try harness.settle(body, frames);
    const elapsed = started.durationTo(.now(io, .awake));
    const nanoseconds: f64 = @floatFromInt(elapsed.toNanoseconds());
    return nanoseconds / @as(f64, @floatFromInt(frames)) / @as(f64, std.time.ns_per_ms);
}

test "the drawer's footer keeps its room, whatever is stacked above it" {
    // **Found on the live drive** (175 %, maximised, the Cube selected so the
    // panel holds Transform + MeshRenderer + Spinner): the add-component
    // dropdown and Delete entity were drawn ON TOP OF ONE ANOTHER in a 40 px
    // strip at the bottom edge. dvui's scroll container reports its whole
    // CONTENT height as its minimum size, so a tall stack of component cards
    // claims every pixel of the panel and the footer under it gets whatever is
    // left — nothing, or not enough for two rows.
    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);

    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();
    var run = try ui_dump.Run.open(allocator, session, .drawer, 1.75, .rest);
    defer run.deinit();
    // The entity with the most cards in the sandbox: Transform, MeshRenderer
    // and Spinner, which is what filled the panel on the live drive.
    var iterator = session.world.entityIterator();
    while (iterator.next()) |entity| {
        const name = session.world.getName(entity) orelse continue;
        if (!std.mem.eql(u8, name, "Cube")) continue;
        run.scene.preview.drawer.state.selection.set(entity);
        break;
    }
    try run.settle(ui_dump.Run.settle_frames);
    var dump = try run.capture(allocator);
    defer dump.deinit();

    var add: ?ui_lint.Rect = null;
    var remove: ?ui_lint.Rect = null;
    for (dump.frame.widgets) |widget| {
        if (!inspect_drawer.isOwnSource(widget.src_file)) continue;
        if (!widget.visible or widget.physical.h < 1) continue;
        if (std.mem.eql(u8, widget.src_fn, "drawAddComponent")) add = widget.physical;
        if (std.mem.eql(u8, widget.src_fn, "drawDelete")) remove = widget.physical;
    }
    const dropdown = add orelse return error.NoAddComponent;
    const delete = remove orelse return error.NoDeleteEntity;
    // Both on screen with a real height…
    try std.testing.expect(dropdown.h > 1);
    try std.testing.expect(delete.h > 1);
    // …and one below the other, never over it.
    try std.testing.expect(delete.y >= dropdown.bottom() - 0.5);
}

// ─── The blur ────────────────────────────────────────────────────────────────

/// A backdrop with ONE hard vertical edge, and one glass panel over it.
///
/// A blur is not simply "different pixels" — a tint changes pixels too. What a
/// blur does to a STEP is spread it, so the backdrop here is near-black on the
/// left and near-white on the right, and the panel sits astride the seam.
/// Inside the panel the blurred arm has to show a RAMP tens of pixels wide;
/// the fallback arm shows the design system's near-opaque tint, through which
/// only a few levels of that step survive.
const BlurProbe = struct {
    /// False is the fallback arm: `.solid(true)`, no capture, no blur — what
    /// every glass panel drew before dvui's render target was fixed.
    blurred: bool = true,
    width: f32,
    height: f32,
    /// Bumped every frame while `moving`, which is what the editor passes while
    /// a scene is PLAYING; frozen otherwise, which is what it passes while the
    /// scene is stopped and nothing has changed.
    witness_value: u64 = 0,
    moving: bool = true,

    /// Near-black and near-white, so the step is the biggest one a frame can
    /// hold and the arithmetic below is not fighting the noise floor.
    const dark: dvui.Color = .{ .r = 8, .g = 8, .b = 8, .a = 255 };
    const light: dvui.Color = .{ .r = 235, .g = 235, .b = 235, .a = 255 };

    /// The panel, in logical window coordinates: half the window, centred, so
    /// the seam runs down its middle and its edges are far from the probe.
    fn panelRect(self: BlurProbe) dvui.Rect {
        const across = @round(self.width / 2);
        const down = @round(self.height / 2);
        return .{
            .x = @round((self.width - across) / 2),
            .y = @round((self.height - down) / 2),
            .w = across,
            .h = down,
        };
    }

    pub fn draw(self: *BlurProbe) void {
        // **The editor's own shape** (`preview_pane.drawGlassScene`): one
        // `ds.glassScene` capture that every panel over the picture samples,
        // and the opt-out is that the scene is opened with NO rect — then
        // `Scene.begin` hands back a null backdrop and every panel falls back
        // to `glass_alpha_opaque` on its own.
        var page = dvui.box(@src(), .{ .dir = .horizontal, .gap = 0 }, .{ .expand = .both });

        if (self.moving) self.witness_value += 1;
        var plan = ds.glassScene(@src()).witness(self.witness_value);
        if (self.blurred) plan = plan.rect(.{ .x = 0, .y = 0, .w = self.width, .h = self.height });
        const scene = plan.begin();

        // ⚠ Inside the bracket, or there is nothing to blur: an open capture is
        // what makes dvui defer the panel's own drawing above this content.
        var left = dvui.box(@src(), .{}, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = dark },
        });
        left.deinit();
        var right = dvui.box(@src(), .{}, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = light },
        });
        right.deinit();

        var surface = ds.glass(@src())
            .rect(self.panelRect())
            .scene(scene)
            .radius(ds.tokens.current.radius_lg)
            .draw();
        surface.deinit();

        // Last of the bracket, after every panel that samples it.
        scene.end();
        page.deinit();
    }
};

/// Luma along one horizontal run of a readback, left to right.
fn lumaRow(out: []f32, shot: ui_dump.Shot, from_x: u32, y: u32) void {
    for (out, 0..) |*sample, step| {
        sample.* = pixelAt(shot, from_x + @as(u32, @intCast(step)), y).luma();
    }
}

/// Luma down one vertical run of a readback, top to bottom.
fn lumaColumn(out: []f32, shot: ui_dump.Shot, x: u32, from_y: u32) void {
    for (out, 0..) |*sample, step| {
        sample.* = pixelAt(shot, x, from_y + @as(u32, @intCast(step))).luma();
    }
}

const Spread = struct {
    low: f32,
    high: f32,
    /// Samples strictly inside the middle half of the range: how many pixels
    /// the transition is smeared over. A hard step has one or two; a 24 px blur
    /// has tens.
    middle: usize,

    fn range(self: Spread) f32 {
        return self.high - self.low;
    }
};

fn spread(samples: []const f32) Spread {
    var low: f32 = std.math.floatMax(f32);
    var high: f32 = -std.math.floatMax(f32);
    for (samples) |sample| {
        low = @min(low, sample);
        high = @max(high, sample);
    }
    const span = high - low;
    var middle: usize = 0;
    for (samples) |sample| {
        if (sample > low + span * 0.25 and sample < high - span * 0.25) middle += 1;
    }
    return .{ .low = low, .high = high, .middle = middle };
}

/// Every wgpu validation error raised between `push` and `pop`, counted.
///
/// zigame's headless device passes `callback = null` for uncaptured errors, and
/// wgpu-native's default handler ABORTS the process — so an uncounted
/// validation error would show up as a dead test binary rather than as a red
/// test. An error scope catches them before they get there, which is both a
/// count and a safety net.
const ErrorScope = struct {
    device: wgpu.WGPUDevice,
    instance: wgpu.WGPUInstance,

    fn push(device: wgpu.WGPUDevice, instance: wgpu.WGPUInstance) ErrorScope {
        wgpu.wgpuDevicePushErrorScope(device, wgpu.WGPUErrorFilter_Validation);
        return .{ .device = device, .instance = instance };
    }

    const Reply = struct { errors: usize = 0, settled: bool = false };

    fn pop(self: ErrorScope) usize {
        var reply: Reply = .{};
        _ = wgpu.wgpuDevicePopErrorScope(self.device, .{
            .nextInChain = null,
            .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
            .callback = &struct {
                fn cb(
                    _: wgpu.WGPUPopErrorScopeStatus,
                    error_type: wgpu.WGPUErrorType,
                    message: wgpu.WGPUStringView,
                    userdata1: ?*anyopaque,
                    _: ?*anyopaque,
                ) callconv(.c) void {
                    const out: *Reply = @ptrCast(@alignCast(userdata1));
                    out.settled = true;
                    if (error_type == wgpu.WGPUErrorType_NoError) return;
                    out.errors += 1;
                    const text: []const u8 = if (message.data) |data| data[0..message.length] else "(no message)";
                    std.debug.print("wgpu validation error: {s}\n", .{text});
                }
            }.cb,
            .userdata1 = @ptrCast(&reply),
            .userdata2 = null,
        });
        var polls: u32 = 0;
        while (!reply.settled and polls < 4096) : (polls += 1) {
            wgpu.wgpuInstanceProcessEvents(self.instance);
        }
        return reply.errors;
    }
};

/// One frame's colour target, read back as RGBA. The caller frees it.
fn readShot(harness: *harness_mod.Harness) !ui_dump.Shot {
    const pixels = try harness.readback(allocator);
    return .{ .pixels = pixels, .width = harness.width, .height = harness.height };
}

test "a glass panel blurs the step behind it, and the fallback does not" {
    // **The blur, proved on the real wgpu device.** The two arms draw the same
    // frame — same backdrop, same panel, same rect — and differ only in whether
    // the backdrop is captured. Before dvui's render target was fixed (or with
    // `theme_dvui.backdropCapture()` false) they are the same picture, because
    // `ds.glass` falls back to `glass_alpha_opaque` when there is no capture,
    // and this test is red.
    var harness = try harness_mod.openShared(allocator, 800, 600);
    defer harness.deinit();
    harness.drawn = true;

    const scope = ErrorScope.push(harness.device.device, harness.device.instance);

    var body: BlurProbe = .{ .width = 800, .height = 600, .blurred = true };
    const panel = body.panelRect();
    // Well inside the panel's own padding, clear of the hairline and the top
    // edge highlight; the row runs through its middle, across the seam.
    const inset: f32 = 24;
    const from_x: u32 = @intFromFloat(panel.x + inset);
    const width: u32 = @intFromFloat(panel.w - 2 * inset);
    const row: u32 = @intFromFloat(panel.y + panel.h / 2);

    const blurred = try allocator.alloc(f32, width);
    defer allocator.free(blurred);
    const solid = try allocator.alloc(f32, width);
    defer allocator.free(solid);

    // Sixteen frames an arm, with the witness moving — the editor's PLAYING
    // rule, one capture a frame. The first capture of any laid-out content
    // legitimately comes back empty (min sizes are still unknown), and
    // `ds.glass` asks for another frame until it is not.
    try harness.settle(&body, 16);
    const slots_capturing = harness.overlay.renderer.uniform_slots_used;

    // …then FROZEN, which is what the editor passes while the scene is
    // stopped: the cached blur is redrawn and nothing is captured.
    body.moving = false;
    try harness.settle(&body, 4);
    const slots_cached = harness.overlay.renderer.uniform_slots_used;

    var shot_blurred = try readShot(&harness);
    defer shot_blurred.deinit(allocator);
    lumaRow(blurred, shot_blurred, from_x, row);

    body.blurred = false;
    body.moving = true;
    try harness.settle(&body, 16);
    var shot_solid = try readShot(&harness);
    defer shot_solid.deinit(allocator);
    lumaRow(solid, shot_solid, from_x, row);

    const with = spread(blurred);
    const without = spread(solid);
    std.debug.print(
        "glass blur: probe range {d:.1} ({d:.1}..{d:.1}, {d} px of ramp) vs opaque {d:.1} ({d:.1}..{d:.1}); ring slots {d} capturing, {d} cached\n",
        .{ with.range(), with.low, with.high, with.middle, without.range(), without.low, without.high, slots_capturing, slots_cached },
    );

    // 1. The two arms are not the same picture.
    var differing: usize = 0;
    for (blurred, solid) |lit, flat| {
        if (@abs(lit - flat) > 1) differing += 1;
    }
    try std.testing.expect(differing > width / 4);

    // 2. The blurred arm really shows what is behind it: the step survives as a
    //    range of levels, where the near-opaque fallback flattens it.
    try std.testing.expect(with.range() > 20);
    try std.testing.expect(without.range() < 10);
    try std.testing.expect(with.range() > without.range() * 3);

    // 3. …and it is a BLUR, not a copy: the step is spread over tens of pixels.
    //    A sharp copy of the same backdrop would leave one or two samples
    //    between the two levels.
    try std.testing.expect(with.middle >= 8);

    // 4. No validation error in any of those 32 frames. wgpu answers one by
    //    rejecting the whole command buffer, so a frame that raises one has
    //    already lost — and with the default handler it takes the process too.
    try std.testing.expectEqual(@as(usize, 0), scope.pop());

    // 5. A capture is render-target switches — one per blur pass — and the ring
    //    holds 256 of them. A CACHED frame takes none: slot 0 is the window's
    //    and the ring starts after it, so `1` is "nothing was captured", which
    //    is the whole point of the witness.
    try std.testing.expect(slots_capturing > 1);
    try std.testing.expect(slots_capturing < 256);
    try std.testing.expectEqual(@as(u32, 1), slots_cached);
}

/// One arm of the drawer-over-a-live-scene comparison: the shell drawn with the
/// backdrop capture on or off, read back as pixels.
const DrawerArm = struct {
    column: []f32,
    x: u32,
    height: u32,

    fn deinit(self: *DrawerArm) void {
        allocator.free(self.column);
    }
};

/// Draw the drawer over a REAL rendered scene and read one column of pixels
/// out of the strip of bare glass along its left edge.
///
/// The panel's rect comes from the PICTURE rather than from the dump: the
/// drawer is a `dvui.FloatingWidget` docked to the picture's right edge over
/// its full height (which is what the geometry test above asserts), and a
/// dump taken while a backdrop capture is open comes back empty.
fn drawerArm(session: *Session, capture: bool, scale: f32) !DrawerArm {
    theme_dvui.setBackdropCapture(capture);
    var run = try ui_dump.Run.open(allocator, session, .drawer, scale, .rest);
    defer run.deinit();
    run.harness.drawn = true;
    run.scene.live_preview = true;
    run.scene.preview.drawer.reveal = 1;
    // Long enough for the resize debounce, the render target and the first
    // backdrop capture (which is empty by construction) to settle.
    try run.settle(ui_dump.Run.settle_frames * 2);

    var shot = try run.shot(allocator);
    defer shot.deinit(allocator);

    const picture = run.scene.preview.content_rect orelse return error.NoPicture;
    // A column in the margin along the drawer's left edge: past the hairline,
    // inside every card's own inset, so what it reads is the SURFACE — the
    // tint over whatever the glass reveals. The scene behind runs from a dark
    // sky at the top to a bright ground plane at the bottom, so a blurred
    // backdrop is a long vertical ramp where an opaque one is a flat wash.
    const panel_x = picture.x + picture.w - inspect_drawer.width * scale;
    const inset = @round(8 * scale);
    const x: u32 = @intFromFloat(panel_x + inset);
    const from_y: u32 = @intFromFloat(picture.y + inset);
    const height: u32 = @intFromFloat(picture.h - 2 * inset);
    const column = try allocator.alloc(f32, height);
    errdefer allocator.free(column);
    lumaColumn(column, shot, x, from_y);
    return .{ .column = column, .x = x, .height = height };
}

test "the inspect drawer blurs the picture it is docked over" {
    // **The editor's own surface, over the editor's own picture.** The panel is
    // `ds.glass` sampling the preview's `ds.glassScene`, the scene behind it is
    // the sandbox rendered by the real forward pipeline, and the only
    // difference between the two arms is `theme_dvui.backdropCapture()` — the
    // flag this phase turned on.
    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);
    defer theme_dvui.setBackdropCapture(null);

    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();
    // The measurement wants a dark sky over a bright ground — the plain
    // background the sandbox had before it gained an `Environment`. Its pale
    // noon sky is too close to the ground for a column to show a ramp.
    if (components.environment_mod.owner(&session.world)) |sky| session.world.destroyEntity(sky);

    var lit = drawerArm(session, true, 1.75) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer lit.deinit();
    var flat = try drawerArm(session, false, 1.75);
    defer flat.deinit();

    // Same panel in both arms, or the two columns are not comparable.
    try std.testing.expectEqual(lit.x, flat.x);
    try std.testing.expectEqual(lit.height, flat.height);
    try std.testing.expectEqual(lit.column.len, flat.column.len);

    // **Where the opaque arm proves there is nothing drawn.** The drawer has no
    // padding of its own, so a column down its left margin still crosses a card
    // edge here and there. Take the samples where the OPAQUE arm sits at its
    // resting level — bare glass, nothing of the drawer's own over it — and ask
    // what the blurred arm does at those same positions. On bare glass the
    // opaque arm is a flat wash by construction; anything the blurred arm shows
    // there came through the panel.
    const resting = spread(flat.column).low;
    var bare = try std.ArrayList(f32).initCapacity(allocator, flat.column.len);
    defer bare.deinit(allocator);
    // The largest step from one pixel of bare glass to the next.
    var steepest: f32 = 0;
    var above: ?f32 = null;
    for (lit.column, flat.column) |through, wash| {
        if (@abs(wash - resting) > 1) {
            above = null;
            continue;
        }
        if (above) |before| steepest = @max(steepest, @abs(through - before));
        above = through;
        try bare.append(allocator, through);
    }

    const with = spread(lit.column);
    const without = spread(flat.column);
    const revealed = spread(bare.items);
    std.debug.print(
        "drawer glass over a live scene: whole column {d:.1} blurred vs {d:.1} opaque over {d} px; on the {d} px of BARE glass the blur reveals {d:.1} ({d:.1}..{d:.1}), {d:.2} at most from one pixel to the next\n",
        .{ with.range(), without.range(), lit.column.len, bare.items.len, revealed.range(), revealed.low, revealed.high, steepest },
    );

    // The probe has to be looking at real bare glass for any of this to mean
    // anything.
    try std.testing.expect(bare.items.len > lit.column.len / 4);

    // 1. The two arms are not the same picture.
    var differing: usize = 0;
    for (lit.column, flat.column) |through, wash| {
        if (@abs(through - wash) > 1) differing += 1;
    }
    try std.testing.expect(differing > lit.column.len / 4);

    // 2. And what differs is the SCENE: where the opaque arm is flat, the
    //    blurred one carries the picture's own light.
    try std.testing.expect(revealed.range() > 10);

    // 3. BLURRED: the light changes over many pixels. A panel that shows an old
    //    or a sharp scene steps by about two at the scene's edges.
    try std.testing.expect(steepest < 1);
}

test "every glass surface in the editor is open at once without exhausting the uniform ring" {
    // Each render-target switch takes one 256-byte slot of the frame's uniform
    // ring (`dvui.render.nextRingSlot`, 256 of them, slot 0 reserved for the
    // window). One `ds.glassScene` capture is a handful of passes; the danger
    // is a frame that opens several captures, so this one has the drawer, the
    // floating tool bar, the status pills, the F1 sheet and the Load-snapshot
    // sheet all up at the same time — every glass surface the preview owns.
    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);
    defer theme_dvui.setBackdropCapture(null);
    theme_dvui.setBackdropCapture(true);

    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();

    var run = try ui_dump.Run.open(allocator, session, .shell, 1.75, .hover);
    defer run.deinit();
    run.harness.drawn = true;
    const scope = ErrorScope.push(run.harness.device.device, run.harness.device.instance);
    run.scene.live_preview = true;
    run.scene.openDrawer();
    run.scene.preview.drawer.reveal = 1;
    run.scene.preview.show_shortcuts = true;
    run.scene.preview.show_snapshots = true;
    // Play, so the witness moves and every frame really captures — the
    // expensive arm, and the only one where the ring can fill up.
    try session.ops().setPlayState(.playing);
    try run.settle(ui_dump.Run.settle_frames * 2);

    // The witness is throttled while playing (`play_witness_period`), so only
    // one frame in four actually captures: take the WORST of a period's worth
    // rather than whatever the last frame happened to be.
    var slots: u32 = 0;
    for (0..2 * PreviewPane.play_witness_period) |_| {
        try run.settle(1);
        slots = @max(slots, run.harness.overlay.renderer.uniform_slots_used);
    }
    std.debug.print("every glass surface open, playing: {d} of 256 uniform ring slots\n", .{slots});
    try std.testing.expect(slots > 1);
    try std.testing.expect(slots < 256);
    try std.testing.expectEqual(@as(usize, 0), scope.pop());
}

// ─── The borderless window's chrome ──────────────────────────────────────────

/// The title bar alone, so the regions it declares can be measured. It needs no
/// project and no session — only a `Context`, and the only field it reads is
/// `settle_pass` (`ctx.window` is touched on a close click, which no test
/// performs, and by `installChrome`, which the shell and the welcome sheet call
/// rather than the bar).
const TitleBarOnly = struct {
    captions: []const title_bar.Caption = &.{},

    pub fn draw(self: *TitleBarOnly) void {
        var context: context_mod.Context = .{
            .window = undefined,
            .now = 1,
            .dt = 1.0 / 60.0,
            .settle_pass = true,
            .text_input_active = false,
            .fps = 60,
            .frame_ms = 16,
        };
        var page = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
        defer page.deinit();
        title_bar.draw(&context, "Sandbox", self.captions);
    }
};

/// `ds.windowChrome`'s live state, built from what the bar declared, in the SDL
/// window units its hit test answers in (one per logical pixel at scale 1).
fn chromeState(declared: title_bar.Declared, width: f32, height: f32) ds.windowChrome.State {
    var state: ds.windowChrome.State = .{
        .active = true,
        .resizable = true,
        .drag = declared.drag,
        .button_count = declared.button_count,
        .resize_margin = declared.resize_margin,
        .width = width,
        .height = height,
    };
    for (declared.buttons[0..declared.button_count], 0..) |button, index| state.buttons[index] = button;
    return state;
}

/// Everything that has to be true of the bar's declaration, whatever is in it.
fn assertChromeContract(declared: title_bar.Declared, width: f32, height: f32) !void {
    try std.testing.expect(declared.drag.w > 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0), declared.drag.x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), declared.drag.y, 0.5);
    // The bar's height plus the hairline it is separated from the panes by:
    // the drag region is the whole DRAWN bar, border and all.
    try std.testing.expectApproxEqAbs(title_bar.height + ds.hairline(1), declared.drag.h, 0.5);
    try std.testing.expectEqual(@as(f32, 6), declared.resize_margin);

    // 1. Every caption button is a real rect INSIDE the drag region — a hole in
    //    it, not a neighbour of it. Where the OS draws the window's buttons
    //    (macOS) the bar declares none: the whole bar drags.
    if (title_bar.native_window_buttons) {
        try std.testing.expectEqual(@as(usize, 0), declared.button_count);
    } else {
        try std.testing.expectEqual(@as(usize, 3), declared.button_count);
        var right_edge: f32 = 0;
        for (declared.buttons) |button| {
            try std.testing.expect(button.w >= 24);
            try std.testing.expect(button.h >= 24);
            try std.testing.expect(button.x >= declared.drag.x);
            try std.testing.expect(button.y >= declared.drag.y);
            try std.testing.expect(button.x + button.w <= declared.drag.x + declared.drag.w + 0.5);
            try std.testing.expect(button.y + button.h <= declared.drag.y + declared.drag.h + 0.5);
            right_edge = @max(right_edge, button.x + button.w);
        }
        // …in bar order, left to right, with none on top of another.
        try std.testing.expect(declared.buttons[0].x + declared.buttons[0].w <= declared.buttons[1].x + 0.5);
        try std.testing.expect(declared.buttons[1].x + declared.buttons[1].w <= declared.buttons[2].x + 0.5);
        // Close is the last thing in the row, so the bar ends with it.
        try std.testing.expect(right_edge > declared.drag.x + declared.drag.w - 40);
    }

    // 2. What the OS is told, point by point.
    const state = chromeState(declared, width, height);
    const middle_y = declared.drag.y + declared.drag.h / 2;

    // The wordmark end of the bar drags the window.
    try std.testing.expectEqual(ds.windowChrome.Hit.drag, ds.windowChrome.classify(300, middle_y, state));
    // Each caption button is normal, so its click reaches the widget.
    for (declared.buttons[0..declared.button_count]) |button| {
        const x = button.x + button.w / 2;
        const y = button.y + button.h / 2;
        try std.testing.expectEqual(ds.windowChrome.Hit.normal, ds.windowChrome.classify(x, y, state));
    }
    // Under the bar is the app, not the title bar.
    try std.testing.expectEqual(ds.windowChrome.Hit.normal, ds.windowChrome.classify(300, title_bar.height + 10, state));
    // The resize borders beat the bar: the top edge and the corners.
    try std.testing.expectEqual(ds.windowChrome.Hit.resize_top, ds.windowChrome.classify(300, 1, state));
    try std.testing.expectEqual(ds.windowChrome.Hit.resize_top_left, ds.windowChrome.classify(1, 1, state));
    try std.testing.expectEqual(ds.windowChrome.Hit.resize_bottom_right, ds.windowChrome.classify(width - 1, height - 1, state));
    // …including over a caption button that touches the top edge, which is why
    // the order in `classify` is resize, then buttons, then drag.
    if (declared.button_count == 3) {
        const close = declared.buttons[2];
        try std.testing.expectEqual(ds.windowChrome.Hit.resize_top, ds.windowChrome.classify(close.x + close.w / 2, 1, state));
    }
}

test "where the OS draws the window's buttons the bar draws none and starts clear of them" {
    // **macOS**.
    // AppKit draws close, minimise and zoom over the
    // bar's left end, so the bar must draw none of its own and must not put
    // its mark or its name under them. The harness has no AppKit window, so
    // the room is the measured default; `installChrome` replaces it with what
    // the real window reports.
    if (!title_bar.native_window_buttons) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 1400, 200);
    defer harness.deinit();

    var body: TitleBarOnly = .{ .captions = &.{.{ .text = "MCP :4141", .mono = true }} };
    title_bar.declared = .{};
    title_bar.native_buttons_extent = title_bar.native_buttons_default_extent;
    try harness.settle(&body, 4);

    const window = harness.window();
    for ([_][]const u8{ title_bar.minimise_tag, title_bar.maximise_tag, title_bar.close_tag }) |tag| {
        try std.testing.expect(window.tags.get(tag) == null);
    }
    try std.testing.expectEqual(@as(usize, 0), title_bar.declared.button_count);

    // The room reaches past the last button by the gap (scale 1: a physical
    // pixel is a logical one), less the row's own gap to what follows it.
    const room = window.tags.get(title_bar.native_buttons_tag) orelse return error.NoRoomForTheButtons;
    const room_end = room.rect.x + room.rect.w;
    const clear_of = title_bar.native_buttons_extent + title_bar.native_buttons_gap - ds.tokens.current.space_sm;
    try std.testing.expect(room_end >= clear_of - 0.5);
    try std.testing.expect(room_end <= clear_of + 2);

    // The wordmark is lifted by `text_optical_lift`: its box grew downwards by
    // twice that and is centred, so its middle is the bar's plus the lift and
    // its text the bar's minus it.
    const wordmark = window.tags.get(title_bar.wordmark_tag) orelse return error.NoWordmark;
    const wordmark_middle = wordmark.rect.y + wordmark.rect.h / 2;
    try std.testing.expectApproxEqAbs(title_bar.height / 2, wordmark_middle, 0.5);
    try std.testing.expectEqual(@as(f32, 1), title_bar.text_optical_lift);

    // In the Mac's full screen the buttons are off the window: no room is
    // left, and the mark starts at the bar's own padding.
    title_bar.native_buttons_extent = 0;
    try harness.settle(&body, 4);
    const none = harness.window().tags.get(title_bar.native_buttons_tag) orelse return error.NoRoomForTheButtons;
    try std.testing.expectApproxEqAbs(@as(f32, 0), none.rect.w, 0.5);

    // A wider set of buttons (a larger interface size) moves the bar's start
    // with it: the room is what the window reports, not a constant.
    title_bar.native_buttons_extent = 120;
    defer title_bar.native_buttons_extent = title_bar.native_buttons_default_extent;
    try harness.settle(&body, 4);
    const wider = harness.window().tags.get(title_bar.native_buttons_tag) orelse return error.NoRoomForTheButtons;
    try std.testing.expect(wider.rect.x + wider.rect.w >= 120 + title_bar.native_buttons_gap - ds.tokens.current.space_sm - 0.5);
}

test "the title bar declares a drag region with its caption buttons cut out" {
    // **The contract of a borderless window**, asserted on the rects the bar
    // really laid out. The declaration itself disappears into a C hit-test
    // callback nothing can ask afterwards, so `title_bar.declared` is what it
    // said and `ds.windowChrome.classify` — a pure function with its own tests
    // in the design system — is what the OS will do with it.
    var harness = try harness_mod.openShared(allocator, 1400, 200);
    defer harness.deinit();

    // The shell's bar: a project name and two readouts on the right.
    var body: TitleBarOnly = .{ .captions = &.{
        .{ .text = "MCP :4141", .mono = true },
        .{ .text = "Agent: Claude Code", .icon = ds.Source.namedIcon("bot", ds.icons.bot) },
    } };
    title_bar.declared = .{};
    try harness.settle(&body, 4);
    try assertChromeContract(title_bar.declared, 1400, 200);
}

test "the same bar with no captions — the welcome screen's — declares the same regions" {
    // A window that cannot be moved until a project is open is a window nobody
    // can move on first run. The welcome sheet draws this bar with no captions
    // at all, which is a different row layout (the spacer takes the whole
    // middle), so the declaration is measured again rather than assumed.
    var harness = try harness_mod.openShared(allocator, 1400, 200);
    defer harness.deinit();

    var body: TitleBarOnly = .{};
    title_bar.declared = .{};
    try harness.settle(&body, 4);
    try assertChromeContract(title_bar.declared, 1400, 200);
}

test "a sheet over the picture centres on the free area, clear of the open drawer" {
    // **Found on the live drive** (2026-09-05, 175 %, drawer open): F1 was
    // centred on the whole picture, so its left half sat UNDER the drawer —
    // and a drawer is a floating subwindow drawn before the sheet, so what the
    // sheet covered was simply gone, labels and all. The free area is what
    // `ds.previewFrame().reserve(.right, drawer)` answers, and the floating
    // tool bar has centred on it since the look landed.
    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);

    const scale: f32 = 1.75;
    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();

    var run = try ui_dump.Run.open(allocator, session, .preview, scale, .rest);
    defer run.deinit();
    run.scene.openDrawer();
    run.scene.preview.drawer.reveal = 1;
    run.scene.preview.show_shortcuts = true;
    run.scene.preview.show_snapshots = true;
    try run.settle(ui_dump.Run.settle_frames);

    var dump = try run.capture(allocator);
    defer dump.deinit();
    const picture = run.scene.preview.content_rect orelse return error.NoPicture;
    // The drawer is docked to the picture's right edge over its full height
    // (the geometry test above asserts exactly that), so this is where the free
    // area ends.
    const drawer_left = picture.x + picture.w - inspect_drawer.width * scale;
    const free_centre = picture.x + (drawer_left - picture.x) / 2;

    for ([_][]const u8{ preview_pane.shortcut_sheet_tag, preview_pane.snapshot_sheet_tag }) |tag| {
        const sheet = taggedRect(&dump, tag) orelse {
            std.debug.print("no sheet tagged {s}\n", .{tag});
            return error.NoSheet;
        };
        // 1. Nothing of the sheet is under the drawer.
        try std.testing.expect(sheet.right() <= drawer_left + 0.5);
        // 2. …and it is CENTRED on what is left, not merely pushed off the
        //    drawer: a sheet shoved left would pass (1) and look wrong.
        try std.testing.expectApproxEqAbs(free_centre, sheet.x + sheet.w / 2, 2.0);
        // 3. Still inside the picture on the other three sides.
        try std.testing.expect(sheet.x >= picture.x - 0.5);
        try std.testing.expect(sheet.y >= picture.y - 0.5);
        try std.testing.expect(sheet.bottom() <= picture.y + picture.h + 0.5);
    }
}

test "text on glass is the same style one rung up, and the drawer never names a colour" {
    // The rule used to be a paragraph at the top of `inspect_drawer.zig` and a
    // habit at every call site ("write text_muted where you mean text_ghost").
    // It is `ds.onGlass` now, reached as `theme_dvui.onGlass(style)`, so a new
    // label gets it for free instead of remembering it.
    const theme = ds.tokens.current;
    try std.testing.expectEqual(theme.text_muted, theme_dvui.onGlass(.weak));
    try std.testing.expectEqual(theme.text_secondary, theme_dvui.onGlass(.muted));
    try std.testing.expectEqual(theme.text_primary, theme_dvui.onGlass(.secondary));
    // The strong end has nowhere to go, and the two semantic styles are not on
    // the ladder at all.
    try std.testing.expectEqual(theme.text_primary, theme_dvui.onGlass(.primary));
    try std.testing.expectEqual(theme.accent, theme_dvui.onGlass(.accent));
    try std.testing.expectEqual(theme.destructive, theme_dvui.onGlass(.danger));

    // …and the shift is a real one: every rung is brighter than the one it
    // replaces, which is the whole reason the rule exists.
    try std.testing.expect(ds.labelColor(.weak).r < theme_dvui.onGlass(.weak).r);
    try std.testing.expect(ds.labelColor(.muted).r < theme_dvui.onGlass(.muted).r);

    // The hierarchy survives the shift — a caption still reads quieter than a
    // title, which a flat "use .secondary on glass" rule would collapse.
    try std.testing.expect(theme_dvui.onGlass(.weak).r < theme_dvui.onGlass(.muted).r);
    try std.testing.expect(theme_dvui.onGlass(.muted).r < theme_dvui.onGlass(.secondary).r);
}

// ─── The glass hairline, on the GPU ─────────────────────────────────────────

/// Two glass surfaces over the harness's black clear: one floating at a rect
/// that is not whole at any scale, one laid out inline under a hand-rolled
/// inset. Their tags' rects are kept for the probe, read in the frame that drew
/// them.
const GlassEdges = struct {
    const floating: dvui.Rect = .{ .x = 20.3, .y = 16.7, .w = 150.4, .h = 40.9 };
    floating_rect: dvui.Rect.Physical = .{},
    inline_rect: dvui.Rect.Physical = .{},

    pub fn draw(self: *GlassEdges) void {
        var page = dvui.box(@src(), .{}, .{
            .expand = .both,
            // 20.3 x 80.6 logical: 35.5 x 141.05 physical at 175 %.
            .padding = .{ .x = 20.3, .y = 80.6 },
        });
        defer page.deinit();
        var strip = ds.glass(@src()).rect(floating).solid(true).radius(8).tag("glass-floating").draw();
        strip.deinit();
        if (dvui.tagGet("glass-floating")) |found| self.floating_rect = found.rect;
        var surface = ds.glass(@src()).solid(true).radius(8).tag("glass-inline").draw();
        _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = 150, .h = 20 } });
        surface.deinit();
        if (dvui.tagGet("glass-inline")) |found| self.inline_rect = found.rect;
    }
};

test "the glass hairline is one whole physical pixel on the GPU, at 1.0, 1.75 and 2.0" {
    // Phase 9's live drive at 175 % found the glass edge drawn as two
    // half-bright lines, and no CPU render could show it: a solid stroke round
    // rounded corners goes to the wgpu SDF pipeline, whose rect is the band's
    // OUTER edge, and dvui handed it the stroke's CENTRE line — every rounded
    // border half a stroke inside where the tessellated path puts it, on the
    // GPU only. This is the editor's own renderer (the pane harness, wgpu),
    // so it is the picture a person gets. Crossing the left, right and bottom
    // edges (the top carries the highlight) the profile has to be: page, then
    // ONE pixel of FULL-strength border, then surface.
    //
    // Measured before the dvui fix: the edge pixel read 10,10,10 where the
    // border is 20 — half its ink, the other half landing under the surface's
    // fill (hidden by an opaque one, a faint second line under a blurred one).
    // Over the harness's black clear a white border at `glass_border_alpha`
    // is exactly that level on this UNORM target.
    const border_level: i32 = ds.tokens.current.glass_border_alpha;
    for ([_]f32{ 1.0, 1.75, 2.0 }) |scale| {
        const width: u32 = @intFromFloat(@round(260 * scale));
        const height: u32 = @intFromFloat(@round(170 * scale));
        var harness = try harness_mod.openShared(allocator, width, height);
        defer harness.deinit();
        harness.drawn = true;
        harness.scale = scale;
        harness.fixed_clock = true;
        var body: GlassEdges = .{};
        try harness.settle(&body, 6);
        const full = try harness.readback(allocator);
        defer allocator.free(full);
        const shot: ui_dump.Shot = .{ .pixels = full, .width = width, .height = height };

        for ([_]dvui.Rect.Physical{ body.floating_rect, body.inline_rect }, [_][]const u8{ "floating", "inline" }) |rect, name| {
            try std.testing.expect(rect.w > 0 and rect.h > 0);
            for ([_]f32{ rect.x, rect.y, rect.x + rect.w, rect.y + rect.h }) |edge| {
                if (@abs(edge - @round(edge)) > 0.01) {
                    std.debug.print("{s} glass at {d}: edge {d:.3} is not on a pixel\n", .{ name, scale, edge });
                    return error.TestUnexpectedResult;
                }
            }
            const left: u32 = @intFromFloat(@round(rect.x));
            const right: u32 = @intFromFloat(@round(rect.x + rect.w) - 1);
            const bottom: u32 = @intFromFloat(@round(rect.y + rect.h) - 1);
            const mid_x: u32 = @intFromFloat(@floor(rect.x + rect.w / 2));
            const mid_y: u32 = @intFromFloat(@floor(rect.y + rect.h / 2));
            const page = pixelAt(shot, left - 2, mid_y);
            const interior = pixelAt(shot, mid_x, mid_y);
            const border: Pixel = .{ .r = @intCast(border_level), .g = @intCast(border_level), .b = @intCast(border_level), .a = 255 };

            // Across each edge: [page, page, EDGE, surface, surface].
            const Cross = struct { side: []const u8, run: [5]Pixel };
            const crossings = [_]Cross{
                .{ .side = "left", .run = .{ pixelAt(shot, left - 2, mid_y), pixelAt(shot, left - 1, mid_y), pixelAt(shot, left, mid_y), pixelAt(shot, left + 1, mid_y), pixelAt(shot, left + 2, mid_y) } },
                .{ .side = "right", .run = .{ pixelAt(shot, right + 2, mid_y), pixelAt(shot, right + 1, mid_y), pixelAt(shot, right, mid_y), pixelAt(shot, right - 1, mid_y), pixelAt(shot, right - 2, mid_y) } },
                .{ .side = "bottom", .run = .{ pixelAt(shot, mid_x, bottom + 2), pixelAt(shot, mid_x, bottom + 1), pixelAt(shot, mid_x, bottom), pixelAt(shot, mid_x, bottom - 1), pixelAt(shot, mid_x, bottom - 2) } },
            };
            for (crossings) |cross| {
                const run = cross.run;
                const outside_is_page = channelGap(run[0], page) <= 3 and channelGap(run[1], page) <= 3;
                const edge_is_the_border = channelGap(run[2], border) <= 3;
                const inside_is_surface = channelGap(run[3], interior) <= 3 and channelGap(run[4], interior) <= 3;
                if (!(outside_is_page and edge_is_the_border and inside_is_surface)) {
                    std.debug.print("{s} glass at {d}, {s} edge: ", .{ name, scale, cross.side });
                    for (run) |pixel| std.debug.print("{d},{d},{d} | ", .{ pixel.r, pixel.g, pixel.b });
                    std.debug.print("(page {d},{d},{d}, border {d}, surface {d},{d},{d})\n", .{ page.r, page.g, page.b, border_level, interior.r, interior.g, interior.b });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

/// The largest per-channel difference between two pixels.
fn channelGap(left: Pixel, right: Pixel) u32 {
    const red = @abs(@as(i32, left.r) - @as(i32, right.r));
    const green = @abs(@as(i32, left.g) - @as(i32, right.g));
    const blue = @abs(@as(i32, left.b) - @as(i32, right.b));
    return @intCast(@max(red, @max(green, blue)));
}

test "the chat and the preview meet edge to edge: no strip of window between them at 1.0 and 1.75" {
    // The split used to keep a 4-logical-pixel handle gap between the panes,
    // and the window's own black showed through it beside the tool bar and
    // the status strip. The divider is the chat's right edge now; the paned
    // widget still takes a drag on it.
    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);
    for ([_]f32{ 1, 1.75 }) |scale| {
        const session = try Session.open(allocator, blocking_io.io(), root);
        defer session.deinit();
        try session.loadDefaultScene();
        var run = try ui_dump.Run.open(allocator, session, .shell, scale, .rest);
        defer run.deinit();
        try run.settle(4);
        var dump = try run.capture(allocator);
        defer dump.deinit();
        var chat: ?ui_lint.Rect = null;
        var chat_depth: usize = std.math.maxInt(usize);
        for (dump.frame.widgets) |widget| {
            if (!std.mem.eql(u8, widget.src_file, "chat_pane.zig")) continue;
            if (widget.depth < chat_depth) {
                chat_depth = widget.depth;
                chat = widget.physical;
            }
        }
        const chat_rect = chat orelse return error.NoChat;
        const bar = taggedRect(&dump, preview_pane.toolbar_tag) orelse return error.NoToolbar;
        const gap = bar.x - chat_rect.right();
        if (@abs(gap) > 0.5) {
            std.debug.print("@{d}: {d:.2} physical px between the chat's right edge and the preview's tool bar\n", .{ scale, gap });
            return error.GapBetweenPanes;
        }
    }
}

test "the chrome's icon buttons say what they do and their key on hover: the scene switcher, record, snapshot, logs and the Inspect drawer's buttons" {
    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);
    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();
    var run = try ui_dump.Run.open(allocator, session, .shell, 1.75, .rest);
    defer run.deinit();
    // The drawer open on an entity, so its header and a component card's
    // remove button are drawn.
    run.scene.openDrawer();
    try run.settle(4);

    const Case = struct { tag: []const u8, words: []const u8, action: ?shortcuts.Action };
    const cases = [_]Case{
        .{ .tag = preview_pane.scene_title_tag, .words = "Scene: main · click to switch", .action = null },
        .{ .tag = preview_pane.Tool.record.tagName().?, .words = "Record a video of play", .action = .toggle_record },
        .{ .tag = preview_pane.Tool.snapshot.tagName().?, .words = "Snapshot the live world", .action = .snapshot },
        .{ .tag = preview_pane.logs_toggle_tag, .words = "Logs", .action = .toggle_logs },
        .{ .tag = inspect_drawer.header_add_tag, .words = "Add an entity", .action = .add_entity },
        .{ .tag = inspect_drawer.header_close_tag, .words = "Close Inspect", .action = .toggle_drawer },
        .{ .tag = inspect_drawer.remove_component_tags[0], .words = "Remove Transform", .action = null },
    };
    var missing: usize = 0;
    for (cases) |case| {
        var key_buffer: [16]u8 = undefined;
        var want_buffer: [96]u8 = undefined;
        const want = if (case.action) |action|
            try std.fmt.bufPrint(&want_buffer, "{s} ({s})", .{ case.words, shortcuts.chordText(&key_buffer, action) })
        else
            case.words;

        var before = try run.capture(allocator);
        const rect = taggedRect(&before, case.tag) orelse {
            before.deinit();
            std.debug.print("no control tagged {s}\n", .{case.tag});
            return error.NoControl;
        };
        before.deinit();
        // Rest on it past the tooltip's delay (300 ms at 60 frames a second).
        try run.harness.open();
        try run.harness.moveTo(rect.x + rect.w / 2, rect.y + rect.h / 2);
        run.drawBody();
        try run.harness.close();
        try run.settle(30);

        var hovered = try run.capture(allocator);
        defer hovered.deinit();
        const shown = for (hovered.frame.widgets) |widget| {
            if (std.mem.eql(u8, widget.text, want)) break true;
        } else false;
        if (!shown) {
            std.debug.print("hovering {s}: no tooltip \"{s}\"\n", .{ case.tag, want });
            missing += 1;
        }
    }
    if (missing > 0) return error.NoTooltip;
}
