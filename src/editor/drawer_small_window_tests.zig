//! **The inspector has to survive a short window.**
//!
//! At the editor's own default window — 1280 x 720 physical pixels, which on
//! a person's 175 % display is 731 x 411 LOGICAL — the drawer is 411 logical
//! px tall. The scene tree used to be a FIXED block of eight rows: 282 px with
//! its filter field, its gaps and its frame. The header takes 45, so 84 were
//! left for a 52 px name row, a property panel and an 81 px footer — and the
//! drawer showed a tree, a name, and then nothing. No property panel at all, no
//! "Add component", no "Delete entity" (captured live 2026-09-05).
//!
//! The ruling: **the tree's block is capped at two fifths of the drawer's
//! height, asks for three rows, scrolls inside itself, and the property panel
//! is guaranteed the rest** — its name row, at least `panel_floor` of viewport
//! and the whole footer are on screen at any height. Since 2026-09-24 the
//! guarantee also beats the three rows: the tool bar's row (eaee594) left the
//! drawer 320 px tall at this window, and a third row crushed Delete entity to
//! 0.57 px, so the tree gives rows back — down to one — before the footer
//! gives anything.
//!
//! Everything here is measured through `InspectDrawer.drawerMeasure` and
//! `panelMeasure`, which the drawer fills in while it draws. A rect a test
//! computes for itself is a rect that can agree with a broken layout.
const std = @import("std");
const dvui = @import("dvui");
const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = project_mod.Project;
const Harness = harness_mod.Harness;
const Entity = @import("context.zig").Entity;
const InspectDrawer = inspect_drawer.InspectDrawer;
const DrawerMeasure = inspect_drawer.DrawerMeasure;
const PanelMeasure = inspect_drawer.PanelMeasure;
const allocator = std.testing.allocator;

/// A display, and the scale the defect was reported at.
const scale: f32 = 1.75;

/// **The editor's default window, in PHYSICAL pixels.** `Harness` takes
/// physical and divides by the scale, so this is 731 x 411 logical — exactly
/// the window the drawer lost its property panel in.
const small_width: u32 = 1280;
const small_height: u32 = 720;

/// The window every other pane measurement uses, in LOGICAL pixels
/// (`ui_dump.window_width` x this). Nothing about the drawer may change here:
/// the fixtures and the lint baseline are measured at it.
const tall_height: f32 = 860;

/// The entity with the most cards on it in the sandbox scene.
const subject = "Cube";

/// A sandbox3d project, the whole editor shell over it at one window size, and
/// the drawer open on one entity.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    harness: Harness,
    scene: *ui_dump.Scene,

    fn open(width: u32, height: u32) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        // No git: nothing here reads the history, and a checkpoint strip costs
        // a `git init` per run.
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "DrawerSmall", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();

        var harness = try harness_mod.openShared(allocator, width, height);
        errdefer harness.deinit();
        harness.scale = scale;
        // dvui's own fades run on the wall clock, and a settle that lands on a
        // different point of one on a busy machine is a different layout.
        harness.fixed_clock = true;
        const scene = try ui_dump.Scene.create(allocator, &harness, session);
        errdefer scene.destroy();
        var fixture: Fixture = .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .harness = harness,
            .scene = scene,
        };
        fixture.scene.preview.drawer.state.open = true;
        try fixture.settle(ui_dump.Run.settle_frames);
        try fixture.select(subject);
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.scene.destroy();
        self.harness.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn drawer(self: *Fixture) *InspectDrawer {
        return &self.scene.preview.drawer;
    }

    fn settle(self: *Fixture, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness.open();
            self.scene.draw();
            try self.harness.close();
        }
    }

    fn entityNamed(self: *Fixture, name: []const u8) !Entity {
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        std.debug.print("no entity named \"{s}\" in the sandbox scene\n", .{name});
        return error.NoSuchEntity;
    }

    fn select(self: *Fixture, name: []const u8) !void {
        const entity = try self.entityNamed(name);
        self.drawer().state.selectAndOpen(entity);
        self.drawer().reveal = 1;
        try self.settle(ui_dump.Run.settle_frames);
    }
};

/// Every number the ruling names, in one line — the message a failure is worth.
fn report(what: []const u8, chrome: DrawerMeasure, panel: PanelMeasure) void {
    std.debug.print(
        "{s}: the drawer is {d:.2}..{d:.2} physical px tall ({d:.2} logical); " ++
            "the tree list is {d:.2} px = {d:.2} rows (wanted {d:.2} or more); " ++
            "the name row {d:.2}..{d:.2}; the panel viewport {d:.2}..{d:.2} " ++
            "({d:.2} logical px high, wanted {d:.2} or more); the footer " ++
            "{d:.2}..{d:.2}\n",
        .{
            what,
            chrome.drawer.y,
            chrome.drawer.y + chrome.drawer.h,
            chrome.drawer.h / scale,
            chrome.tree_list.h,
            chrome.treeRows(scale),
            inspect_drawer.tree_rows_least,
            chrome.name_row.y,
            chrome.name_row.y + chrome.name_row.h,
            panel.viewport.y,
            panel.viewport.y + panel.viewport.h,
            panel.viewport_height,
            inspect_drawer.panel_floor,
            panel.footer.y,
            panel.footer.y + panel.footer.h,
        },
    );
}

/// **The whole ruling, once.** Everything the drawer promises is on screen and
/// the tree still shows at least `tree_rows_least` rows.
fn expectDrawerUsable(what: []const u8, chrome: DrawerMeasure, panel: PanelMeasure) !void {
    var failed = false;
    if (!chrome.drawn) {
        std.debug.print("{s}: the drawer did not draw\n", .{what});
        return error.DrawerNotDrawn;
    }
    if (!panel.drawn) failed = true;
    // The tree keeps at least its floor of rows, and scrolls inside itself for
    // the rest of the scene.
    if (chrome.treeRows(scale) < inspect_drawer.tree_rows_least) failed = true;
    // The name row, the panel's viewport and the footer are all inside the
    // drawer — not under it, not off the bottom of the window.
    if (!chrome.contains(chrome.name_row)) failed = true;
    if (!chrome.contains(panel.viewport)) failed = true;
    if (!chrome.contains(panel.footer)) failed = true;
    // …and the panel shows at least the floor it claims to need.
    if (panel.viewport_height < inspect_drawer.panel_floor - 0.5) failed = true;
    // The footer is BELOW the panel, never over it: the two meet, they do not
    // share pixels.
    if (panel.footer.y < panel.viewport.y + panel.viewport.h - 0.5) failed = true;
    if (!failed) return;
    report(what, chrome, panel);
    return error.DrawerNotUsable;
}

test "at the editor's default 1280x720 window the drawer still has a property panel" {
    var fixture = Fixture.open(small_width, small_height) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();

    const chrome = fixture.drawer().drawerMeasure();
    // The subject really is a short drawer: without that the test proves
    // nothing. 411 logical px is the window the defect was reported at.
    try std.testing.expect(chrome.drawer.h / scale < 500);
    try expectDrawerUsable("1280x720 at 175 %", chrome, fixture.drawer().panelMeasure());
}

test "the drawer keeps its property panel and its footer beside the frame-time table" {
    var fixture = Fixture.open(1920, 1080) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();
    const preview = &fixture.scene.preview;
    preview.show_logs = true;
    for ([_]bool{ false, true }) |table| {
        preview.show_perf_table = table;
        try fixture.settle(ui_dump.Run.settle_frames);
        const what = if (table) "1920x1080 at 175 %, over the frame-time table" else "1920x1080 at 175 %, over the log";
        try expectDrawerUsable(what, fixture.drawer().drawerMeasure(), fixture.drawer().panelMeasure());
    }
}

test "the tall window is untouched: eight tree rows and the same panel" {
    const width: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_width)) * scale));
    const height: u32 = @intFromFloat(@round(tall_height * scale));
    var fixture = Fixture.open(width, height) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();

    const chrome = fixture.drawer().drawerMeasure();
    const panel = fixture.drawer().panelMeasure();
    try expectDrawerUsable("1400x860 at 175 %", chrome, panel);
    // The cap only binds on a short drawer: at 860 the tree keeps every one of
    // its eight rows, which is what "nothing changes for the existing fixtures"
    // means in a number.
    if (chrome.treeRows(scale) != inspect_drawer.tree_rows_max) {
        report("1400x860 at 175 %", chrome, panel);
        std.debug.print(
            "the tall window's tree shows {d:.2} rows, not the {d:.2} it always did\n",
            .{ chrome.treeRows(scale), inspect_drawer.tree_rows_max },
        );
        return error.TallWindowChanged;
    }
}

test "treeListHeight: the fraction, the panel's guarantee and the three rows it asks for" {
    const overhead: f32 = 58.29;
    const reserve: f32 = 204.43;
    const row = inspect_drawer.row_height;

    // The editor's default window at 175 %: two fifths of 411 leaves room for
    // three whole rows, and the panel keeps the rest.
    try std.testing.expectEqual(
        3 * row,
        inspect_drawer.treeListHeight(411.43, overhead, reserve),
    );
    // The window every fixture is measured at: the fraction is no longer the
    // binding constraint, so the tree keeps its full eight rows.
    try std.testing.expectEqual(
        8 * row,
        inspect_drawer.treeListHeight(800, overhead, reserve),
    );
    // A drawer far too short for either rule gives the footer its room first
    // and keeps ONE row: the list scrolls, the footer cannot (ruled
    // 2026-09-24; it kept three, crushing the footer, before). A list that
    // cannot show a row, its parent and its sibling is a poor tree — and a
    // footer that cannot be clicked is no footer at all.
    try std.testing.expectEqual(
        inspect_drawer.tree_rows_least * row,
        inspect_drawer.treeListHeight(200, overhead, reserve),
    );
    // …and a drawer of no height at all does not answer with a negative.
    try std.testing.expectEqual(
        inspect_drawer.tree_rows_least * row,
        inspect_drawer.treeListHeight(0, overhead, reserve),
    );
    // **The window the ruling came from**: 1280 x 720 at 175 %, where the tool
    // bar's row leaves the drawer 320.57 px tall. Two fifths would take three
    // rows (the floor it asks for); the guarantee has room for two, and the
    // guarantee wins.
    try std.testing.expectEqual(
        2 * row,
        inspect_drawer.treeListHeight(320.57, overhead, reserve),
    );
}

test "treeListHeight: the panel's guarantee wins over the fraction" {
    const row = inspect_drawer.row_height;
    // A block overhead of nothing and a huge reserve: two fifths of 900 would
    // buy twelve rows (clamped to eight), but the guarantee leaves 250 — eight
    // whole rows would need 224 and fit, nine would not.
    try std.testing.expectEqual(
        @as(f32, 8) * row,
        inspect_drawer.treeListHeight(900, 0, 650),
    );
    // Tighten the guarantee to 100 px of room and it is the binding rule: three
    // rows, the floor, not the 360 the fraction would have allowed.
    try std.testing.expectEqual(
        3 * row,
        inspect_drawer.treeListHeight(900, 0, 800),
    );
}
