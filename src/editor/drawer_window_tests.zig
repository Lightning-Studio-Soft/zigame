//! **The property panel lays out the cards a person can see** (`panel_cards.zig`), through
//! the whole editor shell.
//!
//! Run 2's fox game (docs/GAME_QUALITY.md) put ~300 Kenney models in a scene.
//! With the drawer open on one of them — an imported `.glb` with a Transform,
//! a MeshRenderer, a RigidBody and a Collider — a 1280 x 720 editor showed the
//! name row and the import card's heading, laid out all four component cards
//! on both passes of every frame (4.2 ms a frame in a Debug build) and fell
//! from 60 fps to 50. These tests build that entity in a 300-entity scene,
//! hold the frame's work to the cards near the panel's viewport, and hold the
//! layout to exactly what drawing every card gives: the same rects, the same
//! scroll extent, the same last card.
const std = @import("std");
const dvui = @import("dvui");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const harness_mod = @import("pane_test_harness.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const fixtures = @import("../assets/fixtures.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const Project = project_mod.Project;
const Harness = harness_mod.Harness;
const Entity = @import("context.zig").Entity;
const InspectDrawer = inspect_drawer.InspectDrawer;
const PanelMeasure = inspect_drawer.PanelMeasure;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// A display.
const scale: f32 = 1.75;
/// The window, LOGICAL pixels: the width every pane is measured at, and a
/// height whose panel shows two or three cards of the subject's seven.
const window_height: f32 = 860;
/// How many props the scene holds besides the template's own entities (run 2
/// had 310 entities).
const props = 300;
/// The component card the subject draws last, and its heading.
const last_card = "Mover";

/// A sandbox project with 300 props, one imported model carrying seven cards,
/// the whole editor shell over it and the drawer open on the model.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    harness: Harness,
    scene: *ui_dump.Scene,
    subject: Entity,

    fn open() !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        const outside = try std.fs.path.join(allocator, &.{ buffer[0..length], "desktop" });
        defer allocator.free(outside);
        try std.Io.Dir.cwd().createDirPath(blocking_io.io(), outside);
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "DrawerWindow", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();

        // Run 2's scale: a few hundred props in the tree.
        for (0..props) |index| {
            var name_buffer: [24]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buffer, "Prop {d:0>3}", .{index});
            const entity = try session.world.createNamedEntity(name);
            var transform: Transform = .{};
            transform.position = .{ @floatFromInt(index % 20), 0, @floatFromInt(index / 20), 0 };
            try session.world.setComponent(entity, Transform, transform);
        }

        // The subject: a model brought in the way a person does, then the
        // components a run-2 prop carries and two more, so the panel is long.
        const model = try fixtures.cubeGlb(allocator);
        defer allocator.free(model);
        const source = try std.fs.path.join(allocator, &.{ outside, "crate.glb" });
        defer allocator.free(source);
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = source, .data = model });
        const imported = try session.ops().importAsset(allocator, .{
            .source_path = source,
            .place = .{ 1.5, 0, -2.25 },
            .checkpoint = false,
        });
        defer Session.freeImportResult(allocator, imported);
        const subject = imported.entity orelse return error.NoEntity;
        for ([_][]const u8{ "RigidBody", "Collider", "Spinner", last_card }) |component| {
            try session.ops().setComponent(.{ .entity = subject, .component = component, .fields_json = "{}" });
        }

        const width: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_width)) * scale));
        const height: u32 = @intFromFloat(@round(window_height * scale));
        var harness = try harness_mod.openShared(allocator, width, height);
        errdefer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        self.* = .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .harness = harness,
            .scene = undefined,
            .subject = subject,
        };
        self.scene = try ui_dump.Scene.create(allocator, &self.harness, session);
        errdefer self.scene.destroy();
        self.drawer().state.open = true;
        try self.settle(ui_dump.Run.settle_frames);
        self.drawer().state.selectAndOpen(subject);
        self.drawer().reveal = 1;
        try self.settle(ui_dump.Run.settle_frames);
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.scene.destroy();
        self.harness.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn drawer(self: *Fixture) *InspectDrawer {
        return &self.scene.preview.drawer;
    }

    pub fn draw(self: *Fixture) void {
        self.scene.draw();
    }

    fn settle(self: *Fixture, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness.open();
            self.scene.draw();
            try self.harness.close();
        }
    }

    fn measure(self: *Fixture) PanelMeasure {
        return self.drawer().panelMeasure();
    }

    fn capture(self: *Fixture) !ui_dump.Dump {
        return ui_dump.captureUi(allocator, &self.harness, self, .{ .pane = .drawer });
    }

    /// A point over the property panel, in the label column, so no text
    /// entry's own scroll area takes the wheel.
    fn panelPoint(self: *Fixture) dvui.Point.Physical {
        const panel = self.measure().viewport;
        return .{ .x = panel.x + panel.w * 0.1, .y = panel.y + panel.h * 0.5 };
    }

    fn wheelDown(self: *Fixture, logical_px: f32) !void {
        const point = self.panelPoint();
        try self.harness.open();
        try self.harness.moveTo(point.x, point.y);
        try self.harness.wheel(-logical_px);
        self.scene.draw();
        try self.harness.close();
        try self.settle(3);
    }

    fn wheelToEnd(self: *Fixture) !void {
        var last = self.measure().offset;
        var ticks: usize = 0;
        while (ticks < 120) : (ticks += 1) {
            try self.wheelDown(80);
            const now = self.measure().offset;
            if (@abs(now - last) < 0.01) return;
            last = now;
        }
        return error.ScrollNeverSettled;
    }
};

/// The physical rect of the widget showing exactly `text`, or null.
fn rectOf(dump: *const ui_dump.Dump, text: []const u8) ?ui_lint.Rect {
    for (dump.frame.widgets) |widget| {
        if (std.mem.eql(u8, widget.text, text)) return widget.physical;
    }
    return null;
}

/// How many widgets the drawer's own file laid out.
fn drawerWidgets(dump: *const ui_dump.Dump) usize {
    var count: usize = 0;
    for (dump.frame.widgets) |widget| {
        if (inspect_drawer.isOwnSource(widget.src_file)) count += 1;
    }
    return count;
}

/// Every widget of the windowed frame that the full frame also drew — the same
/// dvui id, which is the same call site under the same card row — is in the
/// same place to a tenth of a physical pixel. Answers how many were compared.
fn expectSameLayout(windowed: *const ui_dump.Dump, full: *const ui_dump.Dump) !usize {
    var compared: usize = 0;
    var failed = false;
    for (windowed.frame.widgets) |widget| {
        if (!inspect_drawer.isOwnSource(widget.src_file)) continue;
        const twin: ?ui_lint.Widget = for (full.frame.widgets) |candidate| {
            if (candidate.id == widget.id) break candidate;
        } else null;
        // A spacer exists only in the windowed frame.
        const found = twin orelse continue;
        compared += 1;
        const a = widget.physical;
        const b = found.physical;
        if (@abs(a.x - b.x) > 0.1 or @abs(a.y - b.y) > 0.1 or @abs(a.w - b.w) > 0.1 or @abs(a.h - b.h) > 0.1) {
            if (!failed) std.debug.print("windowed vs full draw, first differences:\n", .{});
            failed = true;
            std.debug.print("  line {d} \"{s}\": {d:.1},{d:.1} {d:.1}x{d:.1} vs {d:.1},{d:.1} {d:.1}x{d:.1}\n", .{
                widget.src_line, widget.text, a.x, a.y, a.w, a.h, b.x, b.y, b.w, b.h,
            });
        }
    }
    if (failed) return error.LayoutDiffers;
    return compared;
}

fn expectSameMeasure(windowed: PanelMeasure, full: PanelMeasure, windowed_tops: []const f32, full_tops: []const f32) !void {
    const close = struct {
        fn f(a: f32, b: f32) bool {
            return @abs(a - b) <= 0.1;
        }
    }.f;
    var ok = close(windowed.content_height, full.content_height) and
        close(windowed.max_offset, full.max_offset) and
        close(windowed.offset, full.offset) and
        close(windowed.last_card.y, full.last_card.y) and
        close(windowed.last_card.h, full.last_card.h) and
        close(windowed.last_card.x, full.last_card.x) and
        close(windowed.last_card.w, full.last_card.w) and
        windowed_tops.len == full_tops.len;
    if (ok) {
        for (windowed_tops, full_tops) |a, b| ok = ok and close(a, b);
    }
    if (ok) return;
    std.debug.print(
        "panel measure differs: content {d:.2} vs {d:.2}, max offset {d:.2} vs {d:.2}, offset {d:.2} vs {d:.2}, " ++
            "last card {d:.1},{d:.1} {d:.1}x{d:.1} vs {d:.1},{d:.1} {d:.1}x{d:.1}, {d} card tops vs {d}\n",
        .{
            windowed.content_height, full.content_height,  windowed.max_offset,  full.max_offset,
            windowed.offset,         full.offset,          windowed.last_card.x, windowed.last_card.y,
            windowed.last_card.w,    windowed.last_card.h, full.last_card.x,     full.last_card.y,
            full.last_card.w,        full.last_card.h,     windowed_tops.len,    full_tops.len,
        },
    );
    return error.MeasureDiffers;
}

test "a model's property panel lays out only the cards near what it shows" {
    const fixture = Fixture.open() catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();

    var windowed = try fixture.capture();
    defer windowed.deinit();
    const windowed_measure = fixture.measure();
    var windowed_tops: [64]f32 = undefined;
    const tops_len = fixture.drawer().panelCardTops().len;
    @memcpy(windowed_tops[0..tops_len], fixture.drawer().panelCardTops());
    std.debug.print("panel: {d} drawer widgets, {d} cards laid out of {d}; \"{s}\" laid out: {}\n", .{
        drawerWidgets(&windowed),
        fixture.drawer().panel_cards_drawn,
        fixture.drawer().panel_cards_total,
        last_card,
        rectOf(&windowed, last_card) != null,
    });
    // The panel shows the top of a seven-card stack: the last card is far
    // below it and is not laid out at all.
    try expect(windowed_measure.content_height > windowed_measure.viewport_height * 2);
    try expect(rectOf(&windowed, last_card) == null);
    try expect(fixture.drawer().panel_cards_drawn < fixture.drawer().panel_cards_total);

    // The reference: every card drawn, as the panel did before.
    fixture.drawer().draw_all_cards = true;
    try fixture.settle(3);
    var full = try fixture.capture();
    defer full.deinit();
    try expect(rectOf(&full, last_card) != null);
    try expectEqual(fixture.drawer().panel_cards_total, fixture.drawer().panel_cards_drawn);
    try expect(drawerWidgets(&windowed) * 2 < drawerWidgets(&full));

    // …and the window is that layout, card for card.
    const compared = try expectSameLayout(&windowed, &full);
    try expect(compared > 20);
    try expectSameMeasure(windowed_measure, fixture.measure(), windowed_tops[0..tops_len], fixture.drawer().panelCardTops());
}

test "scrolled to its end the panel draws the last card where the full draw does" {
    const fixture = Fixture.open() catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();

    try fixture.wheelToEnd();
    var windowed = try fixture.capture();
    defer windowed.deinit();
    const windowed_measure = fixture.measure();
    var windowed_tops: [64]f32 = undefined;
    const tops_len = fixture.drawer().panelCardTops().len;
    @memcpy(windowed_tops[0..tops_len], fixture.drawer().panelCardTops());
    try expect(rectOf(&windowed, last_card) != null);
    // The top of the stack is out of view now and is a spacer in its turn.
    try expect(rectOf(&windowed, "Import settings") == null);
    try expect(windowed_measure.offset > 0);
    try expect(windowed_measure.offset >= windowed_measure.max_offset - 0.5);

    fixture.drawer().draw_all_cards = true;
    try fixture.settle(3);
    var full = try fixture.capture();
    defer full.deinit();
    const compared = try expectSameLayout(&windowed, &full);
    try expect(compared > 20);
    try expectSameMeasure(windowed_measure, fixture.measure(), windowed_tops[0..tops_len], fixture.drawer().panelCardTops());

    // Back up the panel with the windowed walk: the first card comes back
    // where it was.
    fixture.drawer().draw_all_cards = false;
    try fixture.settle(3);
    for (0..120) |_| {
        if (fixture.measure().offset <= 0.01) break;
        const point = fixture.panelPoint();
        try fixture.harness.open();
        try fixture.harness.moveTo(point.x, point.y);
        try fixture.harness.wheel(80);
        fixture.scene.draw();
        try fixture.harness.close();
        try fixture.settle(3);
    }
    try expect(fixture.measure().offset <= 0.01);
    var back = try fixture.capture();
    defer back.deinit();
    try expect(rectOf(&back, "Import settings") != null);
    try expect(rectOf(&back, last_card) == null);
}

test "a number being typed keeps its card drawn while the panel scrolls away from it" {
    const fixture = Fixture.open() catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();

    // Into the Transform's Z lane, which holds the -2.25 the model was placed
    // at. At rest a lane too narrow for every digit re-spells its number to
    // fit (`FieldOpts.fit_value`): this fixture's 335 px drawer leaves the
    // lane too little room for "-2.25" in the body's 13 px, so it shows
    // "-2.3".
    var before = try fixture.capture();
    const lane = rectOf(&before, "-2.25") orelse rectOf(&before, "-2.3") orelse {
        before.deinit();
        std.debug.print("no lane showing -2.25 (or -2.3) in the panel\n", .{});
        return error.NoLane;
    };
    before.deinit();
    try fixture.harness.clickAt(fixture, lane.x + lane.w / 2, lane.y + lane.h / 2);
    try fixture.settle(2);
    try fixture.harness.open();
    try fixture.harness.selectAll();
    fixture.scene.draw();
    try fixture.harness.close();
    try fixture.harness.open();
    try fixture.harness.typeText("7");
    fixture.scene.draw();
    try fixture.harness.close();

    // Scroll the Transform card far out of the band while the lane holds the
    // keyboard: the card is kept, so the edit survives and commits.
    try fixture.wheelToEnd();
    try fixture.harness.open();
    try fixture.harness.pressKey(.enter);
    fixture.scene.draw();
    try fixture.harness.close();
    try fixture.settle(2);

    const transform = fixture.session.world.getComponent(fixture.subject, Transform) orelse return error.NoTransform;
    if (transform.position[2] != 7) {
        std.debug.print("the typed 7 did not commit: position z is {d}\n", .{transform.position[2]});
        return error.EditLost;
    }
}

const expectEqual = std.testing.expectEqual;
