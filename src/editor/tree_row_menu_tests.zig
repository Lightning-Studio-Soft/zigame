//! The tree row's right-click menu, in a real dvui frame — and the dvui rule
//! that made it dead for a whole gate run.
//!
//! ⚠ **`dvui.context` cannot live inside a scrolled area.** It converts the
//! physical rect it is handed into parent coordinates with the parent's
//! `contentRectScale`, and `WidgetData` then places the widget with the
//! parent's `screenRectScale`. Those are inverses for every ordinary widget —
//! but `ScrollContainerWidget.screenRectScale` subtracts `frame_viewport`
//! first, so a context widget built from a row's rect *inside* the list ends up
//! with its hit rect `viewport.y` pixels ABOVE the row it belongs to.
//!
//! The symptom is the nastiest kind: an unscrolled tree answers every row, and
//! the same tree scrolled by one notch answers none, while the `⋯` button on
//! the very same row (a real child, laid out by the scroll container) keeps
//! working. The gate run read that as "right-click is not wired up".
//!
//! The fix is one context widget for the whole list, outside the scroll area,
//! targeting the row the pointer is over (`inspect_drawer.rowMenuTarget`).
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const headless = @import("../gpu/headless.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = context_mod.Entity;
const allocator = std.testing.allocator;

/// A sandbox project opened as a session — the same fixture the other editor
/// tests use.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buf);
        const root = try std.fs.path.join(allocator, &.{ buf[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Enough entities that the tree has to scroll.
    fn fill(self: *Fixture, count: usize) !void {
        for (0..count) |index| {
            var name_buffer: [16]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buffer, "Extra_{d}", .{index});
            const entity = try self.session.world.createNamedEntity(name);
            try self.session.world.setComponent(entity, Transform, .{});
            var mesh = components.MeshRenderer{};
            mesh.setMesh("cube");
            try self.session.world.setComponent(entity, components.MeshRenderer, mesh);
        }
    }
};

/// The drawer alone in a window, at scale 1 so a test can name pixels.
const Body = struct {
    drawer: *inspect_drawer.InspectDrawer,
    session: *Session,
    ctx: *context_mod.Context,

    pub fn draw(self: *Body) void {
        var area = dvui.overlay(@src(), .{ .expand = .both });
        const viewport = dvui.windowRectScale().rectFromPhysical(area.data().contentRectScale().r);
        // See `field_edit_tests`: no capture, so the glass falls back to its
        // opaque surface and the settle stays fast.
        self.drawer.draw(self.ctx, self.session, viewport, .{ .backdrop = null });
        area.deinit();
    }
};

fn editorContext() context_mod.Context {
    return .{
        .window = undefined,
        .now = 1,
        .dt = 1.0 / 60.0,
        .settle_pass = true,
        .text_input_active = false,
        .fps = 60,
        .frame_ms = 16,
    };
}

/// Right-press at (`x`, `y`), then settle; answers which row's menu is up.
fn rightClickAt(harness: *harness_mod.Harness, body: *Body, x: f32, y: f32) !?Entity {
    try harness.open();
    try harness.moveTo(x, y);
    try harness.pressButton(.right);
    try harness.releaseButton(.right);
    body.draw();
    try harness.close();
    try harness.settle(body, 2);
    return body.drawer.row_menu_shown;
}

/// Close whatever is open, so the next probe starts clean.
fn closeMenu(harness: *harness_mod.Harness, body: *Body) !void {
    try harness.open();
    try harness.moveTo(20, 400);
    try harness.press();
    try harness.release();
    body.draw();
    try harness.close();
    try harness.settle(body, 2);
}

test "right-clicking a tree row opens the row menu, scrolled or not" {
    var harness = try harness_mod.openShared(allocator, 700, 500);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.fill(24);

    var drawer: inspect_drawer.InspectDrawer = .{};
    defer drawer.deinit(allocator);
    drawer.state.open = true;
    drawer.reveal = 1;
    var ctx = editorContext();
    var body: Body = .{ .drawer = &drawer, .session = fixture.session, .ctx = &ctx };
    try harness.settle(&body, 5);

    // A row near the top of an unscrolled tree. The drawer is 360 wide and
    // right-aligned in a 700 px window, so x = 420 is over a row's name.
    const top = try rightClickAt(&harness, &body, 420, 150);
    try std.testing.expect(top != null);
    try closeMenu(&harness, &body);

    // Now scroll the list and try again. ⚠ THIS is the case that was dead: the
    // per-row `dvui.context` had its hit rect `viewport.y` pixels above the row.
    try harness.open();
    try harness.moveTo(420, 180);
    _ = harness.window().addEventMouseWheel(-240, .vertical, .mouse) catch {};
    body.draw();
    try harness.close();
    try harness.settle(&body, 3);
    try std.testing.expect(drawer.treeScrollY() > 1);

    const scrolled = try rightClickAt(&harness, &body, 420, 180);
    try std.testing.expect(scrolled != null);
    // …and it is the row that is actually under the pointer now, not the one
    // that was there before the scroll.
    try std.testing.expectEqual(drawer.hoveredRow(), scrolled);
}

test "the row menu keeps its row while it is open, and takes the hovered one when it opens" {
    // Pure: the rule the drawer applies once `dvui.context` says a menu is up.
    try std.testing.expectEqual(@as(?Entity, 7), inspect_drawer.rowMenuTarget(null, 7));
    // Already open over row 7: the pointer wandering onto row 3 must not move it.
    try std.testing.expectEqual(@as(?Entity, 7), inspect_drawer.rowMenuTarget(7, 3));
    // Opened over empty space below the last row: nothing to act on.
    try std.testing.expectEqual(@as(?Entity, null), inspect_drawer.rowMenuTarget(null, null));
    // …and once it has a row, losing the hover does not lose the row.
    try std.testing.expectEqual(@as(?Entity, 7), inspect_drawer.rowMenuTarget(7, null));
}

/// ⚠ **`dvui.context` cannot be built inside a scrolled area.** It turns the
/// physical rect it is given into parent coordinates with the parent's
/// `contentRectScale`, and `WidgetData` then places the widget with the
/// parent's `screenRectScale`. Those are inverses for a plain box — but
/// `ScrollContainerWidget.screenRectScale` subtracts `frame_viewport` first, so
/// the widget lands `viewport.y` pixels above the rect it was built from and
/// never sees the press.
///
/// The editor's tree had one context widget per row: every row's menu was dead
/// the moment the tree scrolled, while the `⋯` button on the same row — a real
/// child, laid out by the scroll container — kept working, which is exactly the
/// shape the gate run reported (2026-09-04). Measured here as the DISPLACEMENT,
/// which needs no event timing to be certain about.
const ScrollDisplacement = struct {
    /// How far the container is scrolled this frame.
    scrolled: f32 = 0,
    /// `context.data().borderRectScale().r.y` minus the y of the rect the
    /// context widget was BUILT from, inside the scroll area…
    inside_offset: f32 = 0,
    /// …and outside it, on a plain box.
    outside_offset: f32 = 0,

    pub fn draw(self: *ScrollDisplacement) void {
        var list = dvui.box(@src(), .{ .dir = .vertical }, .{
            .rect = .{ .x = 0, .y = 40, .w = 300, .h = 120 },
            .background = true,
        });
        defer list.deinit();
        const list_rect = list.data().borderRectScale().r;

        var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both });
        var row_rect: dvui.Rect.Physical = .{};
        for (0..40) |index| {
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .id_extra = index,
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = 22 },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = 22 },
            });
            if (index == 4) row_rect = row.data().borderRectScale().r;
            dvui.labelNoFmt(@src(), "row", .{}, .{ .id_extra = index });
            row.deinit();
        }
        {
            const menu = dvui.context(@src(), .{ .rect = row_rect }, .{});
            defer menu.deinit();
            self.inside_offset = menu.data().borderRectScale().r.y - row_rect.y;
        }
        self.scrolled = scroll.si.viewport.y;
        scroll.deinit();

        {
            const menu = dvui.context(@src(), .{ .rect = list_rect }, .{});
            defer menu.deinit();
            self.outside_offset = menu.data().borderRectScale().r.y - list_rect.y;
        }
    }
};

test "a dvui.context inside a scrolled area is displaced by the scroll offset" {
    var harness = try harness_mod.openShared(std.testing.allocator, 400, 300);
    defer harness.deinit();

    var body: ScrollDisplacement = .{};
    try harness.settle(&body, 4);
    // Unscrolled, both are where they were asked to be.
    try std.testing.expectApproxEqAbs(@as(f32, 0), body.inside_offset, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), body.outside_offset, 0.01);

    try harness.open();
    try harness.moveTo(100, 70);
    _ = harness.window().addEventMouseWheel(-4, .vertical, .mouse) catch {};
    body.draw();
    try harness.close();
    try harness.settle(&body, 3);

    try std.testing.expect(body.scrolled > 1);
    // The one inside the scroll area has moved UP by the whole scroll offset:
    // its hit rect is nowhere near the row it was built from.
    try std.testing.expectApproxEqAbs(-body.scrolled, body.inside_offset, 0.01);
    // The one on the plain box is still exactly where it was asked to be.
    try std.testing.expectApproxEqAbs(@as(f32, 0), body.outside_offset, 0.01);
}

/// Open a harness on the SHARED device, draw the drawer, close it — one whole
/// cycle of what every test in this file does.
fn drawerCycle(body: *Body) !void {
    var harness = try harness_mod.openShared(allocator, 700, 500);
    defer harness.deinit();
    harness.drawn = true;
    try harness.settle(body, 3);
    try std.testing.expect(harness.picture == .whole);
}

test "the tree's frames give the shared device back" {
    // Since this file draws on the one device the whole binary shares
    // (`headless.sharedDevice`), anything it leaves behind is paid for by
    // whichever LATER test asks for the biggest texture — a different, innocent
    // one every run (docs/TESTING.md). So the claim
    // is that a whole cycle of this file's fixture is FLAT: window, target,
    // tree, scroll container and menu, all handed back.
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.fill(24);

    var drawer: inspect_drawer.InspectDrawer = .{};
    defer drawer.deinit(allocator);
    drawer.state.open = true;
    drawer.reveal = 1;
    var ctx = editorContext();
    var body: Body = .{ .drawer = &drawer, .session = fixture.session, .ctx = &ctx };

    // One whole cycle first: fonts, pipelines and dvui's own caches are built
    // once per process, and that growth is not a leak.
    try drawerCycle(&body);
    const guard = headless.CensusGuard.take(device.instance);
    for (0..3) |_| try drawerCycle(&body);
    try guard.expectFlat("three tree/row-menu harness cycles");
}
