//! **The high-contrast theme, measured** (Phase 16, "a high-contrast theme").
//!
//! Two halves, because each can miss what the other catches:
//!
//!  1. **The token table** — every pairing the design system's widgets and the
//!     panes draw from the palette: each rung of the text ladder on each
//!     surface, the inks, the derived accent and status surfaces with the ink
//!     meant for them, the focus ring, a control's edge and the icon inks. Text
//!     at 4.5:1 (WCAG 1.4.3), a glyph, an edge and the focus ring at 3:1
//!     (1.4.11). It says what the palette can do — and runs over the STANDARD
//!     palette too, to show it can say no.
//!  2. **The frames** — the panes drawn in the high-contrast theme through the
//!     pane harness, the shell with every sheet over the picture opened in turn,
//!     the drawer and the welcome sheet, every text dvui drew measured against
//!     the surface actually under it (`contrast_audit.zig`). It says which pairs
//!     the call sites pick: the first run found the tree's entity id in
//!     `text_muted` on the selected row's tonal fill at 4.27:1, a pairing no
//!     table listed.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const theme_dvui = @import("theme_dvui.zig");
const appearance = @import("appearance.zig");
const audit = @import("contrast_audit.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Color = dvui.Color;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// One pairing the table holds a theme to.
const Pairing = struct {
    what: []const u8,
    foreground: Color,
    background: Color,
    minimum: f32,
};

/// Room for every pairing `pairingsOf` lists.
const max_pairings = 128;

/// **Every pairing the palette is drawn with**, for one theme.
fn pairingsOf(theme: ds.Theme, out: *[max_pairings]Pairing) []const Pairing {
    var count: usize = 0;
    const add = struct {
        fn call(list: *[max_pairings]Pairing, at: *usize, what: []const u8, foreground: Color, background: Color, minimum: f32) void {
            list[at.*] = .{ .what = what, .foreground = foreground, .background = background, .minimum = minimum };
            at.* += 1;
        }
    }.call;
    const surfaces = [_]Color{ theme.surface_0, theme.surface_1, theme.surface_2, theme.surface_3, theme.surface_4 };
    // The text ladder, every rung on every surface: `onGlass` moves a style
    // one rung up, so the four tokens are every colour a label is drawn in.
    for (surfaces) |surface| {
        add(out, &count, "text_primary on a surface", theme.text_primary, surface, audit.text_minimum);
        add(out, &count, "text_secondary on a surface", theme.text_secondary, surface, audit.text_minimum);
        add(out, &count, "text_muted on a surface", theme.text_muted, surface, audit.text_minimum);
        add(out, &count, "text_ghost (a placeholder) on a surface", theme.text_ghost, surface, audit.text_minimum);
        // The inks drawn as text: a section heading, a link, an error line,
        // a warning, a passing run.
        add(out, &count, "accent text on a surface", theme.accent, surface, audit.text_minimum);
        add(out, &count, "destructive text on a surface", theme.destructive, surface, audit.text_minimum);
        add(out, &count, "warning text on a surface", theme.warning, surface, audit.text_minimum);
        add(out, &count, "success text on a surface", theme.success, surface, audit.text_minimum);
        // Non-text: the focus ring is dvui's `theme.focus`, which
        // `ds.tokens.dvuiTheme()` sets to the accent (`appearance_tests.zig`
        // asserts the window's copy); a rest chip's glyph is `text_secondary`.
        add(out, &count, "the focus ring on a surface", theme.accent, surface, audit.glyph_minimum);
        add(out, &count, "a glyph (text_secondary) on a surface", theme.text_secondary, surface, audit.glyph_minimum);
    }
    // A control's edge (WCAG 1.4.11) against the surfaces controls sit on.
    for (surfaces[0..3]) |surface| {
        add(out, &count, "a text field's border on its surface", theme.border_input, surface, audit.glyph_minimum);
    }
    // The accent surfaces and the ink meant for them.
    add(out, &count, "accentOnSoft on a selected row", theme.accentOnSoft(), theme.accentSoft(), audit.text_minimum);
    add(out, &count, "accentOnSoft on the primary selected row", theme.accentOnSoft(), theme.accentSoftHover(), audit.text_minimum);
    add(out, &count, "text_primary on a selected row", theme.text_primary, theme.accentSoft(), audit.text_minimum);
    add(out, &count, "the focus ring on the primary selected row", theme.accent, theme.accentSoftHover(), audit.glyph_minimum);
    add(out, &count, "dark ink on the solid accent", theme.surface_0, theme.accent, audit.text_minimum);
    add(out, &count, "dark ink on the accent under the pointer", theme.surface_0, theme.accentHover(), audit.text_minimum);
    add(out, &count, "dark ink on the pressed accent", theme.surface_0, theme.accentPressed(), audit.text_minimum);
    // The status surfaces: a chip, a panel, and the ink on either.
    for ([_]Color{ theme.destructive, theme.warning, theme.success }) |base| {
        add(out, &count, "status ink on its chip", theme.onStatusSoft(base), theme.statusSoft(base), audit.text_minimum);
        add(out, &count, "status ink on its chip under the pointer", theme.onStatusSoft(base), theme.statusSoftHover(base), audit.text_minimum);
        add(out, &count, "text_primary on a status panel", theme.text_primary, theme.statusWash(base), audit.text_minimum);
        add(out, &count, "text_muted on a status panel", theme.text_muted, theme.statusWash(base), audit.text_minimum);
        add(out, &count, "the status colour as a panel's hairline", base, theme.statusWash(base), audit.glyph_minimum);
    }
    return out[0..count];
}

/// The pairings of `theme` under their threshold, printed when `report`.
fn failingPairings(theme: ds.Theme, report: bool) usize {
    var buffer: [max_pairings]Pairing = undefined;
    var failing: usize = 0;
    for (pairingsOf(theme, &buffer)) |pairing| {
        const ratio = ds.contrastRatio(pairing.foreground, pairing.background);
        if (ratio + 0.005 >= pairing.minimum) continue;
        failing += 1;
        if (report) std.debug.print("  {s}: {d:.2}:1, under {d:.1}:1\n", .{ pairing.what, ratio, pairing.minimum });
    }
    return failing;
}

test "every pairing the high-contrast palette is drawn with clears WCAG AA" {
    try std.testing.expectEqual(@as(usize, 0), failingPairings(theme_dvui.high_contrast_tokens, true));
}

test "the table can say no: the standard palette fails it" {
    // The standard palette is tuned to sit quietly next to a rendered picture,
    // not to this table — which is why the high-contrast one exists. Its
    // placeholder ink, `#5E5E5E`, is 3.0:1 on the page and 1.95:1 on the hover
    // surface; `text_muted` on the hover surface is 3.96:1.
    const standard = theme_dvui.tokens;
    try expect(failingPairings(standard, false) >= 3);
    try expect(ds.contrastRatio(standard.text_ghost, standard.surface_0) < audit.text_minimum);
    try expect(ds.contrastRatio(standard.text_muted, standard.surface_4) < audit.text_minimum);
    try expect(ds.contrastRatio(standard.border_input, standard.surface_0) < audit.glyph_minimum);
}

test "the high-contrast palette keeps the design system's inks and has no translucent glass" {
    const high = theme_dvui.high_contrast_tokens;
    // The accent, the danger and the status inks stay the design system's —
    // every accent surface derives from them (theme_accent_tests.zig).
    try std.testing.expectEqual(ds.tokens.default_theme.accent, high.accent);
    try std.testing.expectEqual(ds.tokens.default_theme.destructive, high.destructive);
    try std.testing.expectEqual(ds.tokens.default_theme.warning, high.warning);
    try std.testing.expectEqual(ds.tokens.default_theme.success, high.success);
    // A frosted panel's background is whatever is behind it; no table can
    // promise anything about that, so the theme has none.
    try std.testing.expectEqual(@as(u8, 255), high.glass_alpha);
    try std.testing.expectEqual(@as(u8, 255), high.glass_alpha_opaque);
    // The text ladder keeps four distinct rungs, brightest first.
    const ladder = [_]Color{ high.text_primary, high.text_secondary, high.text_muted, high.text_ghost };
    for (ladder[0 .. ladder.len - 1], ladder[1..]) |brighter, dimmer| {
        try expect(ds.relativeLuminance(brighter) > ds.relativeLuminance(dimmer));
    }
}

// ─── The frames ─────────────────────────────────────────────────────────────

/// What a pane test measured.
const Measured = struct { pairs: usize, failing: usize, lowest: f32 };

/// Measure the frame `run` draws now, printing every failing text.
fn measureFrame(run: *ui_dump.Run, label: []const u8) !Measured {
    var dump = try run.capture(allocator);
    defer dump.deinit();
    const pairs = try audit.measure(allocator, dump.frame, .{ .page = ds.tokens.current.surface_0 });
    defer allocator.free(pairs);
    for (pairs) |pair| {
        if (pair.passes()) continue;
        const widget = dump.frame.widgets[pair.widget];
        std.debug.print("  {s}: \"{s}\" at {s}:{d} is {d:.2}:1 (#{x:0>2}{x:0>2}{x:0>2} on #{x:0>2}{x:0>2}{x:0>2})\n", .{
            label,             widget.text,       widget.src_file,   widget.src_line,   pair.ratio,
            pair.foreground.r, pair.foreground.g, pair.foreground.b, pair.background.r, pair.background.g,
            pair.background.b,
        });
    }
    const low = audit.lowest(pairs);
    return .{ .pairs = pairs.len, .failing = audit.failures(pairs), .lowest = if (low) |found| found.ratio else 0 };
}

/// Measure the texts `run` draws on a **highlighted fill** (`contrast_audit.
/// highlightSurfaces` of the theme it is drawn in), printing every failing one.
fn measureHighlights(run: *ui_dump.Run, label: []const u8) !Measured {
    var dump = try run.capture(allocator);
    defer dump.deinit();
    const highlights = audit.highlightSurfaces(ds.tokens.current);
    const pairs = try audit.measure(allocator, dump.frame, .{ .page = ds.tokens.current.surface_0, .only_on = &highlights });
    defer allocator.free(pairs);
    for (pairs) |pair| {
        if (pair.passes()) continue;
        const widget = dump.frame.widgets[pair.widget];
        std.debug.print("  {s}: \"{s}\" at {s}:{d} is {d:.2}:1 on a highlight (#{x:0>2}{x:0>2}{x:0>2} on #{x:0>2}{x:0>2}{x:0>2})\n", .{
            label,             widget.text,       widget.src_file,   widget.src_line,   pair.ratio,
            pair.foreground.r, pair.foreground.g, pair.foreground.b, pair.background.r, pair.background.g,
            pair.background.b,
        });
    }
    const low = audit.lowest(pairs);
    return .{ .pairs = pairs.len, .failing = audit.failures(pairs), .lowest = if (low) |found| found.ratio else 0 };
}

/// **A kept-aside set in the project** — a script, a checkpoint, and a
/// rollback past it that keeps the script aside: what the history sheet lists
/// at its top, as a highlighted row (the clean-account live gate's
/// `49-history-crate.png`, whose meta line no frame the audit read had ever
/// drawn).
fn keepSomethingAside(session: *ops_mod.Session) !void {
    const ops = session.ops();
    try session.project.writeFile("scripts/bounce.lua", "function on_update(self, dt) end\n");
    const added = try ops.checkpoint(allocator, .{ .summary = "a bounce script", .kind = .agent_turn });
    ops_mod.Session.freeCheckpointResult(allocator, added);
    const log = try ops.history(allocator, .{});
    defer log.deinit();
    const rolled = try ops.rollback(allocator, .{ .id = log.checkpoints[1].id, .choices = .{ .deleted = .keep_aside } });
    rolled.deinit();
}

/// A sandbox project for the pane runs, created once per test.
const ProjectDir = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !ProjectDir {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "sandbox3d", "Contrast", .{ .git = true });
        project.deinit();
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *ProjectDir) void {
        self.tmp.cleanup();
        allocator.free(self.root);
    }
};

/// The sheets drawn over the picture, each opened the way its `/` command
/// opens it, plus the two the tool bar opens (`F1`, Load snapshot).
const Sheet = enum { settings, input, assets, theme, camera, prefabs, sounds, graph, screens, scenes, publish, upgrade, features, shortcuts, snapshots, history };

fn openSheet(run: *ui_dump.Run, sheet: Sheet) void {
    const preview = &run.scene.preview;
    switch (sheet) {
        .settings => preview.openSettings(),
        .input => preview.openInput(""),
        .assets => preview.openAssets(""),
        .theme => preview.openTheme(),
        .camera => preview.openCamera(),
        .prefabs => preview.openPrefabs(),
        .sounds => preview.openSounds(),
        // Out of memory leaves it shut, and a sheet that did not open fails the sweep.
        .graph => run.openGraphDemo() catch {},
        .screens => preview.openScreens(),
        .scenes => preview.openScenes(),
        .publish => preview.openPublish(),
        .upgrade => preview.openUpgrade(),
        .features => preview.openFeatures(""),
        .shortcuts => preview.show_shortcuts = true,
        .snapshots => preview.show_snapshots = true,
        .history => run.scene.chat.sheet = .{ .tab = .checkpoints },
    }
}

fn closeSheets(run: *ui_dump.Run) void {
    const preview = &run.scene.preview;
    preview.settings_sheet.open = false;
    preview.input.open = false;
    preview.assets.open = false;
    preview.theme_sheet.open = false;
    preview.camera_sheet.open = false;
    preview.prefabs_sheet.open = false;
    preview.sound_sheet.open = false;
    preview.state_graph_sheet.open = false;
    preview.screens_sheet.open = false;
    preview.scenes_sheet.open = false;
    preview.publish_sheet.open = false;
    preview.upgrade_card.open = false;
    preview.features_sheet.open = false;
    preview.show_shortcuts = false;
    preview.show_snapshots = false;
    run.scene.chat.sheet = null;
}

test "in the high-contrast theme every text the shell draws clears 4.5:1 — with each sheet open in turn" {
    var dir = try ProjectDir.init();
    defer dir.deinit();
    const session = try ops_mod.Session.open(allocator, blocking_io.io(), dir.root);
    defer session.deinit();
    try session.loadDefaultScene();
    // The history sheet with a kept-aside row at its top, like a person's.
    try keepSomethingAside(session);
    var run = try ui_dump.Run.openWith(allocator, session, .shell, .{ .theme = .high_contrast });
    defer run.deinit();

    var total_pairs: usize = 0;
    var total_failing: usize = 0;
    const bare = try measureFrame(&run, "shell");
    total_pairs += bare.pairs;
    total_failing += bare.failing;
    for (std.meta.tags(Sheet)) |sheet| {
        closeSheets(&run);
        openSheet(&run, sheet);
        try run.settle(ui_dump.Run.settle_frames);
        const measured = try measureFrame(&run, @tagName(sheet));
        // A sheet that did not open measured nothing new: guard against a
        // green run over the bare shell eleven times.
        try expect(measured.pairs > bare.pairs or sheet == .history);
        total_pairs += measured.pairs;
        total_failing += measured.failing;
    }
    try expect(total_pairs > 500);
    try std.testing.expectEqual(@as(usize, 0), total_failing);
}

test "in the high-contrast theme every text the drawer and the welcome sheet draw clears 4.5:1" {
    var dir = try ProjectDir.init();
    defer dir.deinit();
    for ([_]ui_dump.Pane{ .drawer, .welcome }) |pane| {
        const session = try ops_mod.Session.open(allocator, blocking_io.io(), dir.root);
        defer session.deinit();
        try session.loadDefaultScene();
        var run = try ui_dump.Run.openWith(allocator, session, pane, .{ .theme = .high_contrast });
        defer run.deinit();
        const measured = try measureFrame(&run, @tagName(pane));
        try expect(measured.pairs > 20);
        try std.testing.expectEqual(@as(usize, 0), measured.failing);
    }
}

test "in the standard theme too, every text on a highlighted fill clears 4.5:1: the history sheet's kept-aside row, every sheet, the drawer, the welcome sheet" {
    // The clean-account live gate (2026-09-27, 49-history-crate.png, and a
    // screenshot of the editor): the kept-aside row's meta line was dark grey on
    // the row's blue fill. The audit ran the high-contrast palette only — the
    // standard one is quiet on purpose beside a picture — and no frame it read
    // held a kept-aside row. A highlight is held to AA in every palette.
    var dir = try ProjectDir.init();
    defer dir.deinit();
    var measured_pairs: usize = 0;
    var failing: usize = 0;
    {
        const session = try ops_mod.Session.open(allocator, blocking_io.io(), dir.root);
        defer session.deinit();
        try session.loadDefaultScene();
        try keepSomethingAside(session);
        var run = try ui_dump.Run.openWith(allocator, session, .shell, .{});
        defer run.deinit();
        for (std.meta.tags(Sheet)) |sheet| {
            closeSheets(&run);
            openSheet(&run, sheet);
            try run.settle(ui_dump.Run.settle_frames);
            if (sheet == .history) {
                try std.testing.expectEqual(@as(usize, 1), run.scene.chat.aside.len);
                // For a person to look at (`.zig-cache/ui-review/`).
                var shot = try run.shot(allocator);
                defer shot.deinit(allocator);
                try ui_dump.writeShot(allocator, shot, ".zig-cache/ui-review/history-aside-standard.png");
            }
            const measured = try measureHighlights(&run, @tagName(sheet));
            measured_pairs += measured.pairs;
            failing += measured.failing;
        }
    }
    for ([_]ui_dump.Pane{ .drawer, .welcome }) |pane| {
        const session = try ops_mod.Session.open(allocator, blocking_io.io(), dir.root);
        defer session.deinit();
        try session.loadDefaultScene();
        var run = try ui_dump.Run.openWith(allocator, session, pane, .{});
        defer run.deinit();
        const measured = try measureHighlights(&run, @tagName(pane));
        measured_pairs += measured.pairs;
        failing += measured.failing;
    }
    // It measured something: the kept-aside row, a selected template card,
    // the tabs' and chips' own highlights.
    try expect(measured_pairs > 4);
    try std.testing.expectEqual(@as(usize, 0), failing);
}

test "the frame audit can say no: the standard theme's shell has text under 4.5:1" {
    var dir = try ProjectDir.init();
    defer dir.deinit();
    const session = try ops_mod.Session.open(allocator, blocking_io.io(), dir.root);
    defer session.deinit();
    try session.loadDefaultScene();
    var run = try ui_dump.Run.openWith(allocator, session, .shell, .{});
    defer run.deinit();
    var dump = try run.capture(allocator);
    defer dump.deinit();
    const pairs = try audit.measure(allocator, dump.frame, .{ .page = ds.tokens.current.surface_0 });
    defer allocator.free(pairs);
    // The chat's quiet captions are `text_ghost`, 3.0:1 on the page — fine for
    // a tool that sits beside a picture, and the reason the other theme exists.
    try expect(audit.failures(pairs) > 0);
    try expect(audit.lowest(pairs).?.ratio < 3.5);
}
