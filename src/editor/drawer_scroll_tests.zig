//! **The property panel has to reach its last card, and stop clear of the
//! footer.**
//!
//! The Phase 9 stream wrote this up as the one thing the drawer still got
//! wrong: the panel scrolls and the last card stays behind the footer (the
//! "Camera ▾ / Delete entity" row), and `End` does not reach it either. Driven
//! headless and then live at 175 % (2026-09-05), it was two defects wearing one
//! description:
//!
//! 1. **The scrolled content had no bottom padding.** The content ends exactly
//!    where the footer begins, so at the end of the scroll the last card's
//!    border rect finished 0.00 px above the footer's top edge — its rounded
//!    bottom corners drawn onto the footer's hairline. The extent itself was
//!    right; what was missing was the panel's own inset under the last card.
//! 2. **`End` never reached the panel at all.** The preview claims `Home` and
//!    `End` before any widget draws (`shortcuts.early`) whenever the pointer is
//!    over the picture — and the drawer floats over the picture's right edge,
//!    so `End` in the inspector ran `drop_to_surface` on the selection instead.
//!    The live drive read the answer in the status strip: "Already resting on
//!    the surface below". dvui's own scroll container binds neither key, and
//!    binds `PageUp`/`PageDown` only once something inside it has taken the
//!    keyboard, so a bare pointer over the panel got nothing from any of them.
//!
//! Everything here is measured through `InspectDrawer.panelMeasure`, which the
//! panel fills in while it draws: the container's content rect, the footer's
//! rect, the last card's rect and the scroll extent. A rect a test computes for
//! itself is a rect that can agree with a broken layout.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const Project = project_mod.Project;
const Harness = harness_mod.Harness;
const Entity = @import("context.zig").Entity;
const InspectDrawer = inspect_drawer.InspectDrawer;
const PanelMeasure = inspect_drawer.PanelMeasure;
const allocator = std.testing.allocator;

/// A display. Every number in this file is measured at it, because
/// the defect was reported at it and because a fractional pixel only exists
/// here.
const scale: f32 = 1.75;

/// The window the panel is driven in, in LOGICAL pixels. As wide as every other
/// pane measurement (`ui_dump.window_width`), short enough that the Cube's three
/// cards do not fit — which is the whole subject — and tall enough that the
/// Camera's last card DOES, which is what keeps the other half of the claim
/// from being vacuous.
///
/// ⚠ It was 860, the height every other pane measurement uses, and 860 stopped
/// working the day the preview's tool bar became a row above the picture
/// (2026-09-06): the drawer is the picture's height, so it lost the bar's 40 px
/// less the gutter it no longer needs — 33 logical px — and the Camera's card
/// went from fitting by 23 to missing by 10. The panel always leaves
/// `panelInset()` under its last card, so "fits" means the card plus that inset,
/// and at 860 nothing in the sandbox scene fitted any more. Raising the window
/// rather than dropping the assertion: the claim is about the SCROLL, and a
/// scroll needs a card that fits to have two branches at all.
const window_height: f32 = 900;

/// The entity the defect was reported on: three cards (Transform, MeshRenderer,
/// Spinner) in a viewport that holds about two.
const subject = "Cube";

/// A sandbox3d project, the whole editor shell over it, and the drawer open on
/// one entity — the layout the panel really has, not a panel in a window of its
/// own.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    harness: Harness,
    scene: *ui_dump.Scene,

    fn open() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        // No git: nothing here reads the history, and a checkpoint strip costs
        // a `git init` per run.
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "DrawerScroll", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();

        const width: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_width)) * scale));
        const height: u32 = @intFromFloat(@round(window_height * scale));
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

    /// The entity called `name`, or an error naming what the scene does hold.
    fn entityNamed(self: *Fixture, name: []const u8) !Entity {
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        std.debug.print("no entity named \"{s}\" in the sandbox scene\n", .{name});
        return error.NoSuchEntity;
    }

    /// Select `name` and let the panel settle on it.
    fn select(self: *Fixture, name: []const u8) !void {
        const entity = try self.entityNamed(name);
        self.drawer().state.selectAndOpen(entity);
        self.drawer().reveal = 1;
        try self.settle(ui_dump.Run.settle_frames);
    }

    fn measure(self: *Fixture) PanelMeasure {
        return self.drawer().panelMeasure();
    }

    /// A point over the property panel, left of the value widgets so no text
    /// entry's own scroll area takes the wheel.
    fn panelPoint(self: *Fixture) dvui.Point.Physical {
        const panel = self.measure().viewport;
        return .{ .x = panel.x + panel.w * 0.15, .y = panel.y + panel.h * 0.5 };
    }

    /// One wheel notch down, then let dvui settle: a wheel is delivered to the
    /// frame after it is injected and the layout it moves is two-pass, so a
    /// coordinate taken from the same frame is a coordinate from before the
    /// scroll.
    fn wheelDown(self: *Fixture, logical_px: f32) !void {
        const point = self.panelPoint();
        try self.harness.open();
        try self.harness.moveTo(point.x, point.y);
        // dvui scrolls by `-wheel_y`, so down the page is a negative tick.
        try self.harness.wheel(-logical_px);
        self.scene.draw();
        try self.harness.close();
        try self.settle(3);
    }

    /// Wheel until the panel stops moving — what a person does with the wheel,
    /// and the only honest way to ask "how far does this go".
    fn wheelToEnd(self: *Fixture) !void {
        var last = self.measure().offset;
        var ticks: usize = 0;
        while (ticks < 80) : (ticks += 1) {
            try self.wheelDown(60);
            const now = self.measure().offset;
            if (@abs(now - last) < 0.01) return;
            last = now;
        }
        return error.ScrollNeverSettled;
    }

    /// Press one key with the pointer over the panel — which is what decides
    /// whether the panel or the 3-D view answers for it. The pointer is parked
    /// on its own frame first: the panel reads where it is, and a press taken
    /// from the frame the pointer arrived on is a press at the old point.
    fn pressOverPanel(self: *Fixture, code: dvui.enums.Key) !void {
        const point = self.panelPoint();
        try self.harness.open();
        try self.harness.moveTo(point.x, point.y);
        self.scene.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.pressKey(code);
        self.scene.draw();
        try self.harness.close();
        try self.settle(3);
    }

    /// Drag the overlay scroll bar's thumb past the bottom of the panel.
    fn dragThumbToBottom(self: *Fixture) !void {
        const measured = self.measure();
        const thumb = measured.thumb orelse return error.NoScrollBar;
        try self.harness.dragTo(
            self.scene,
            thumb.x + thumb.w / 2,
            thumb.y + thumb.h / 2,
            thumb.x + thumb.w / 2,
            measured.viewport.y + measured.viewport.h + measured.viewport.h,
            6,
        );
        try self.settle(3);
    }
};

/// The panel's own inset, in PHYSICAL pixels: what has to be left under the
/// last card so it does not end on the footer's hairline. The same number the
/// cards are inset by on the left and the right (`drawEntity`).
fn panelInset() f32 {
    return ds.tokens.current.space_md * scale;
}

/// Every number that makes the case, in one line — the message a failure is
/// worth.
fn report(what: []const u8, measured: PanelMeasure) void {
    std.debug.print(
        "{s}: content {d:.2} in a {d:.2} viewport, offset {d:.2} of a {d:.2} max " ++
            "({d:.2} logical px of content the scroll cannot reach); last card " ++
            "{d:.2}..{d:.2}, viewport {d:.2}..{d:.2}, footer top {d:.2}; the last " ++
            "card ends {d:.2} physical px below the viewport (wanted {d:.2} or less, " ++
            "i.e. the panel's own {d:.2} px inset under it)\n",
        .{
            what,
            measured.content_height,
            measured.viewport_height,
            measured.offset,
            measured.max_offset,
            measured.unreachableHeight(),
            measured.last_card.y,
            measured.last_card.y + measured.last_card.h,
            measured.viewport.y,
            measured.viewport.y + measured.viewport.h,
            measured.footer.y,
            measured.overshoot(),
            -panelInset(),
            panelInset(),
        },
    );
}

/// **The whole assertion, once**: scrolled to the end, the panel has reached
/// the end of its content and the END of the last card sits exactly the panel's
/// own inset above the footer.
///
/// **Two shapes, and both are real.** A card shorter than the viewport lies
/// inside it entirely, which is what a `Tag` or a `MeshRenderer` card does. A
/// card TALLER than the viewport cannot: its top is above the viewport's while
/// its end is in view, which is precisely what "scroll to the last card" is for
/// — and since Phase 10 the sandbox cube's last card is one of those (a 13-field
/// `Mover` where a 3-field `Spinner` used to be), so the fixture covers the
/// tall case and `expectSmallLastCardInView` covers the short one.
fn expectLastCardInView(what: []const u8, measured: PanelMeasure) !void {
    // Half a physical pixel: these are rects the layout rounded to the grid.
    const slop: f32 = 0.5;
    var failed = false;
    if (!measured.drawn) {
        std.debug.print("{s}: the property panel did not draw\n", .{what});
        return error.PanelNotDrawn;
    }
    // The end of the content is reachable, and the panel is at it.
    if (measured.unreachableHeight() > slop) failed = true;
    if (measured.offset < measured.max_offset - slop) failed = true;
    // The end of the last card clears the footer by the panel's own inset —
    // the claim that holds whatever the card's height is.
    if (measured.overshoot() > -panelInset() + slop) failed = true;
    if (measured.last_card.y + measured.last_card.h > measured.footer.y + slop) failed = true;
    // A card that FITS is inside the viewport; one that does not has its top
    // above it, and nothing else would be possible.
    const fits = measured.last_card.h <= measured.viewport.h + slop;
    if (fits and measured.last_card.y < measured.viewport.y - slop) failed = true;
    if (!fits and measured.last_card.y > measured.viewport.y + slop) failed = true;
    if (!failed) return;
    report(what, measured);
    return error.LastCardNotInView;
}

test "an entity whose last card FITS ends the scroll inside the viewport" {
    // The other shape of the same claim. `Cube` carries a `Mover` taller than
    // the panel; the `Camera`'s last card fits, so the end of the scroll puts
    // the whole of it in view — which is the case the assertion above would be
    // vacuous without.
    //
    // ⚠ It used to be the `HUD`'s `Label`, and Phase 11 made that card two rows
    // taller (`world` and `world_offset`, docs/UI.md → "World labels") — enough
    // to stop fitting. The claim is about the SCROLL, not about which entity
    // makes it, so the subject moved rather than the assertion.
    var fixture = Fixture.open() catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();
    try fixture.select("Camera");
    try fixture.pressOverPanel(.end);

    const measured = fixture.measure();
    try std.testing.expect(measured.last_card.h <= measured.viewport.h + 0.5);
    try expectLastCardInView("the Camera's last card", measured);
    // …and it really is inside, top edge included.
    try std.testing.expect(measured.last_card.y >= measured.viewport.y - 0.5);
}

test "the wheel reaches the panel's last card, and stops clear of the footer" {
    var fixture = Fixture.open() catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();

    // The subject really does overflow: without that the test proves nothing.
    const at_rest = fixture.measure();
    try std.testing.expect(at_rest.content_height > at_rest.viewport_height);
    try std.testing.expectApproxEqAbs(@as(f32, 0), at_rest.offset, 0.01);

    try fixture.wheelToEnd();
    try expectLastCardInView("wheeled to the end", fixture.measure());
}

test "End reaches the last card, Home comes back, and neither moves the entity" {
    var fixture = Fixture.open() catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();
    const entity = try fixture.entityNamed(subject);
    const placed = fixture.session.world.getComponent(entity, Transform).?;

    try fixture.pressOverPanel(.end);
    try expectLastCardInView("End", fixture.measure());

    try fixture.pressOverPanel(.home);
    const home = fixture.measure();
    if (home.offset > 0.5) {
        report("Home", home);
        return error.HomeDidNotReachTheTop;
    }

    // ⚠ **The other half of the defect.** `End` over the drawer used to run the
    // preview's `drop_to_surface` on the selection — the live drive's status
    // strip said "Already resting on the surface below" while the panel had not
    // moved. A key aimed at the inspector must not move anything in the scene.
    const now = fixture.session.world.getComponent(entity, Transform).?;
    try std.testing.expectApproxEqAbs(placed.position[0], now.position[0], 1e-6);
    try std.testing.expectApproxEqAbs(placed.position[1], now.position[1], 1e-6);
    try std.testing.expectApproxEqAbs(placed.position[2], now.position[2], 1e-6);
}

test "a page key lands on a card's top edge, and pages down to the last one" {
    var fixture = Fixture.open() catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();
    const tops = try allocator.dupe(f32, fixture.drawer().panelCardTops());
    defer allocator.free(tops);
    try std.testing.expect(tops.len >= 3);

    // One page down from the top: it moves, it does not overshoot a whole page,
    // and it lands on a card's top edge so nothing is cut off up there.
    try fixture.pressOverPanel(.page_down);
    const paged = fixture.measure();
    if (paged.offset <= 0.5 or paged.offset > paged.viewport_height + 0.5) {
        report("PageDown from the top", paged);
        std.debug.print("PageDown moved the panel to {d:.2}; a page is {d:.2}\n", .{ paged.offset, paged.viewport_height });
        return error.PageDidNotPage;
    }
    var landed = false;
    for (tops) |top| {
        if (@abs(top - paged.offset) < 0.5) landed = true;
    }
    // At the end of the content the clamp wins over the card boundary, which is
    // right: the last card in view beats a tidy top edge.
    if (paged.offset >= paged.max_offset - 0.5) landed = true;
    if (!landed) {
        std.debug.print("PageDown landed at {d:.2}; card tops are {any}\n", .{ paged.offset, tops });
        return error.PageDidNotLandOnACard;
    }

    // Keep paging: it reaches the end, and the last card is whole there.
    var pages: usize = 0;
    while (pages < 8 and fixture.measure().offset < fixture.measure().max_offset - 0.5) : (pages += 1) {
        try fixture.pressOverPanel(.page_down);
    }
    try expectLastCardInView("paged to the end", fixture.measure());

    // And back up, one page at a time, to the top.
    pages = 0;
    while (pages < 8 and fixture.measure().offset > 0.5) : (pages += 1) {
        try fixture.pressOverPanel(.page_up);
    }
    try std.testing.expect(fixture.measure().offset <= 0.5);
}

// ─── The picture (docs/TESTING.md → "The fixtures") ─────────────────────────
//
// The four tests above are geometry; this is the one thing geometry cannot show
// — that the gap under the last card reads as a gap, in the surface's own
// colours, at the scale the defect was reported at.

const reference_picture = @import("../gpu/reference_picture.zig");

test "the drawer scrolled to its end still looks like the drawer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    // No git, like every other fixture: a checkpoint row carries a sha and a
    // relative time, and neither is the same twice.
    var project = try Project.createWithOptions(allocator, root, "sandbox3d", "DrawerScroll", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();

    var run = ui_dump.Run.open(allocator, session, .drawer, scale, .rest) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer run.deinit();
    // `Run.open` selects the scene's first named entity (the Camera); the
    // subject of this fixture is the one with three cards.
    {
        var iterator = session.world.entityIterator();
        while (iterator.next()) |entity| {
            const name = session.world.getName(entity) orelse continue;
            if (!std.mem.eql(u8, name, subject)) continue;
            run.scene.preview.drawer.state.selectAndOpen(entity);
            run.scene.preview.drawer.reveal = 1;
            break;
        }
    }
    try run.settle(ui_dump.Run.settle_frames);
    // Straight to the end, the way `End` does — the fixture is of the END of
    // the scroll, and a wheel that has to settle would put the picture at a
    // point of dvui's animation instead.
    var pages: usize = 0;
    while (pages < 8) : (pages += 1) {
        try run.harness.open();
        const panel = run.scene.preview.drawer.panelMeasure().viewport;
        try run.harness.moveTo(panel.x + panel.w * 0.15, panel.y + panel.h * 0.5);
        try run.harness.pressKey(.end);
        run.scene.draw();
        try run.harness.close();
        try run.settle(3);
        const measured = run.scene.preview.drawer.panelMeasure();
        if (measured.offset >= measured.max_offset - 0.5) break;
    }
    try expectLastCardInView("the fixture's frame", run.scene.preview.drawer.panelMeasure());

    var image = try run.shot(allocator);
    defer image.deinit(allocator);
    try reference_picture.expect(.ui, "drawer_end@1.75", image.picture());
}

test "dragging the scroll bar's thumb to the bottom shows the last card" {
    var fixture = Fixture.open() catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();
    // The bar only exists while there is something to scroll, which is itself
    // part of the claim.
    try std.testing.expect(fixture.measure().thumb != null);
    try fixture.dragThumbToBottom();
    try expectLastCardInView("thumb dragged to the bottom", fixture.measure());
}
