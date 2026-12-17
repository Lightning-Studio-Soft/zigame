//! **Every built-in card, whole, at the drawer's floor.**
//!
//! The property grid has one label column per panel, capped by each card's
//! widest vector row so its lanes keep their room (`columnWidthIn`). A narrow
//! drawer — or a card with a four-lane colour row — squeezes that column, and
//! the grid used to answer by ELIDING names: at the 320 px floor a Light's
//! "Cast Shadows" was cut to 56 px in a multi-select (`drawer_multi_tests.zig`,
//! found at integration 2026-09-24), and a sweep of every built-in card found
//! Material and PostProcess cut even at the full 360 px ("Metallic Roughness
//! Texture" wants 147 px, the column had 84).
//!
//! The fix is `rowLayout`: a name that does not fit the column goes on its own
//! line above its value (the value keeps the value column's edge), and lanes
//! that do not fit beside a column another card widened take the whole line
//! under their label. This file sweeps EVERY registered component's card, alone,
//! at `min_width` and at `width`, at 1.0 and 1.75, through the lint — so a new
//! component with a long name or a wide row fails here the day it is added —
//! and then the one pairing that sends a colour row's lanes below their label.
const std = @import("std");
const dvui = @import("dvui");
const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const component_meta = @import("../ecs/component_meta.zig");

const Session = ops_mod.Session;
const Entity = context_mod.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The two scales every pane is measured at.
const scales = [_]f32{ 1.0, 1.75 };
/// The logical window: wide enough that the drawer's width is whatever the
/// test chooses, tall enough that the tallest built-in card (ParticleEmitter,
/// 40 rows since Phase 17's spin, collision, sub-emitter, mesh, trail and GPU
/// fields: 2555 px of panel since the body text went to 13 px) is on screen
/// WHOLE, so the lint sees every row (`expectWhole`).
const window_width: f32 = 900;
const window_height: f32 = 3200;

// ─── The rule, pure ─────────────────────────────────────────────────────────

test "a row is inline when it fits, its label goes up when the name does not, its lanes go down when they do not" {
    const row_width: f32 = 265; // `fieldRowWidthAt(min_width)`, give or take the theme
    // A short name beside a scalar: the grid, as it always was.
    try expectEqual(inspect_drawer.RowLayout.inline_row, inspect_drawer.rowLayout(50, 56, 0, row_width));
    // A name wider than the column: up it goes, the value stays put.
    try expectEqual(inspect_drawer.RowLayout.label_above, inspect_drawer.rowLayout(80, 56, 0, row_width));
    try expectEqual(inspect_drawer.RowLayout.label_above, inspect_drawer.rowLayout(147, 132, 3, 400));
    // A vec3 whose lanes fit beside the column stays inline…
    const vec3_room = row_width - inspect_drawer.laneCellsWidth(3);
    try expectEqual(inspect_drawer.RowLayout.inline_row, inspect_drawer.rowLayout(40, vec3_room, 3, row_width));
    // …and one a wider column leaves no room for puts its lanes below, even
    // with a short name.
    try expectEqual(inspect_drawer.RowLayout.lanes_below, inspect_drawer.rowLayout(40, vec3_room + 4, 3, row_width));
    // A colour's four lanes need more than a vec3's three.
    try expectEqual(inspect_drawer.RowLayout.lanes_below, inspect_drawer.rowLayout(40, vec3_room, 4, row_width));
    // A scalar is never sent below: its value always shares the row.
    try expectEqual(inspect_drawer.RowLayout.label_above, inspect_drawer.rowLayout(400, 56, 0, row_width));
}

// ─── Every card, drawn ──────────────────────────────────────────────────────

/// An empty project (no git: nothing here reads the history) and a session.
const Project = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    ctx: context_mod.Context = .{
        // The drawer reads `now` and `dt`; the window is never dereferenced.
        .window = undefined,
        .now = 1,
        .dt = 1.0 / 60.0,
        .settle_pass = true,
        .text_input_active = false,
        .fps = 60,
        .frame_ms = 16,
    },

    fn init() !Project {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "empty", "GridSweep", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Project) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// The drawer alone in the window, over the whole of it.
const Body = struct {
    session: *Session,
    drawer: *inspect_drawer.InspectDrawer,
    ctx: *context_mod.Context,

    pub fn draw(self: *Body) void {
        var area = dvui.overlay(@src(), .{ .expand = .both });
        const viewport = dvui.windowRectScale().rectFromPhysical(area.data().contentRectScale().r);
        self.drawer.draw(self.ctx, self.session, viewport, .{ .backdrop = null });
        area.deinit();
        // Nothing here edits; a stray edit would only be dropped.
        _ = self.drawer.takeEdit();
    }
};

fn openHarness(scale: f32) !harness_mod.Harness {
    var harness = try harness_mod.openShared(
        allocator,
        @intFromFloat(@round(window_width * scale)),
        @intFromFloat(@round(window_height * scale)),
    );
    harness.scale = scale;
    harness.fixed_clock = true;
    return harness;
}

/// Draw `entity`'s cards with the drawer `drawer_width` wide and answer how
/// many lint findings the frame has — ANY file's — printing each under `what`.
/// Fails when the panel does not show every card whole: a row scrolled out of
/// sight is a row the lint cannot see.
fn findingsFor(
    harness: *harness_mod.Harness,
    project: *Project,
    entities: []const Entity,
    drawer_width: f32,
    what: []const u8,
) !usize {
    var drawer: inspect_drawer.InspectDrawer = .{};
    defer drawer.deinit(allocator);
    drawer.state.selection.addMany(entities);
    drawer.state.open = true;
    drawer.reveal = 1;
    drawer.chosen_width = drawer_width;
    var body = Body{ .session = project.session, .drawer = &drawer, .ctx = &project.ctx };
    try harness.settle(&body, 6);

    var result = try harness.lintUi(&body, allocator);
    defer result.dump.deinit();
    defer result.findings.deinit();
    try expectEqual(drawer_width, drawer.drawn_width);
    const panel = drawer.panelMeasure();
    if (panel.content_height > panel.viewport_height + 0.5) {
        std.debug.print("{s}: the panel scrolls ({d:.1} of {d:.1} px shown); make the window taller\n", .{ what, panel.viewport_height, panel.content_height });
        return error.CardNotWhole;
    }
    for (result.findings.items) |finding| {
        std.debug.print("{s} at {d:.0} px, scale {d:.2}: {s}:{d} {t} {s}\n", .{ what, drawer_width, harness.scale, finding.src_file, finding.src_line, finding.rule, finding.message });
    }
    // Every sentence on a card is whole (`ui_lint.wordsCut`): an empty
    // Reactions block's "Nothing yet…" was a label, cut with "…" at the
    // drawer's floor once the body was 13 px.
    var cut_words: usize = 0;
    for (result.dump.frame.widgets) |*widget| {
        if (!widget.visible) continue;
        const cut = @import("ui_lint.zig").wordsCut(result.dump.frame.widgets, widget);
        if (cut == 0) continue;
        std.debug.print("{s} at {d:.0} px, scale {d:.2}: \"{s}\" at {s}:{d} is cut by {d:.2} px\n", .{ what, drawer_width, harness.scale, widget.text[0..@min(widget.text.len, 60)], widget.src_file, widget.src_line, cut });
        cut_words += 1;
    }
    return result.findings.items.len + cut_words;
}

test "every built-in component's card is lint-clean alone, at the drawer's floor and at its full width" {
    var project = try Project.init();
    defer project.deinit();
    var dirty: usize = 0;
    var cards: usize = 0;
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        for (project.session.registry.allMetas()) |*meta| {
            const entity = try project.session.world.createNamedEntity("Probe");
            defer project.session.world.destroyEntity(entity);
            _ = try project.session.world.ensureComponentByMeta(entity, meta);
            for ([_]f32{ inspect_drawer.min_width, inspect_drawer.width }) |drawer_width| {
                dirty += try findingsFor(&harness, &project, &.{entity}, drawer_width, meta.name);
                cards += 1;
            }
        }
    }
    // Every registered component, both widths, both scales — and not one
    // finding anywhere in the frame.
    try expectEqual(project.session.registry.allMetas().len * 4, cards);
    try expectEqual(@as(usize, 0), dirty);
}

/// Whether a widget of one settled frame of `entity`'s cards shows exactly
/// `text`, with the drawer `drawer_width` wide.
fn showsText(harness: *harness_mod.Harness, project: *Project, entity: Entity, drawer_width: f32, text: []const u8) !bool {
    var drawer: inspect_drawer.InspectDrawer = .{};
    defer drawer.deinit(allocator);
    drawer.state.selection.addMany(&.{entity});
    drawer.state.open = true;
    drawer.reveal = 1;
    drawer.chosen_width = drawer_width;
    var body = Body{ .session = project.session, .drawer = &drawer, .ctx = &project.ctx };
    try harness.settle(&body, 6);
    var result = try harness.lintUi(&body, allocator);
    defer result.dump.deinit();
    defer result.findings.deinit();
    for (result.dump.frame.widgets) |widget| {
        if (widget.visible and std.mem.eql(u8, widget.text, text)) return true;
    }
    return false;
}

test "a number box its row squeezes re-spells to fit, and keeps its spelling where it fits: Cloth's Stretch Compliance" {
    // The sweep above failed on Linux and the Mac (2026-12-05): a ranged
    // field's box comes after its slider, and at the drawer's floor what is
    // left for it was 80 px — `0.000005` needs 83, so the box clipped it.
    // Squeezed, the box takes the widest spelling that fits; with room, the
    // ordinary one stays.
    var project = try Project.init();
    defer project.deinit();
    const meta = project.session.registry.getMetaByName("Cloth") orelse return error.NoSuchComponent;
    const sheet = try project.session.world.createNamedEntity("Sheet");
    _ = try project.session.world.ensureComponentByMeta(sheet, meta);
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        try expectEqual(@as(usize, 0), try findingsFor(&harness, &project, &.{sheet}, inspect_drawer.min_width, "Cloth"));
        try std.testing.expect(try showsText(&harness, &project, sheet, inspect_drawer.min_width, "5e-6"));
        try std.testing.expect(try showsText(&harness, &project, sheet, inspect_drawer.width, "0.000005"));
    }
}

test "a card that widens the column sends another card's colour lanes below their label, and both stay clean" {
    var project = try Project.init();
    defer project.deinit();
    const world = &project.session.world;
    // "Linear Damping" makes the RigidBody card's column wide; the Light's
    // four colour lanes cannot then sit beside it at either width.
    const lamp = try world.createNamedEntity("Heavy lamp");
    for ([_][]const u8{ "Transform", "RigidBody", "Light" }) |name| {
        const meta = project.session.registry.getMetaByName(name) orelse return error.NoSuchComponent;
        _ = try world.ensureComponentByMeta(lamp, meta);
    }
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        for ([_]f32{ inspect_drawer.min_width, inspect_drawer.width }) |drawer_width| {
            try expectEqual(@as(usize, 0), try findingsFor(&harness, &project, &.{lamp}, drawer_width, "Transform + RigidBody + Light"));
            // …and it is the `lanes_below` path that kept it clean: the panel's
            // column, measured the way the drawer measures it, leaves the
            // colour row no room beside it.
            try harness.open();
            const color = try colorLayout(project.session, lamp, drawer_width);
            try harness.close();
            try expectEqual(inspect_drawer.RowLayout.lanes_below, color);
        }
    }
}

test "a vector whose number cannot fit the lane beside a widened column goes below its label, at every drawer width" {
    var project = try Project.init();
    defer project.deinit();
    const world = &project.session.world;
    // A FollowCamera's bounds are -100 out of the box, and "-100" has no
    // shorter spelling to re-spell to (`FieldOpts.fit_value`). Alone its card
    // leaves its lanes room for it; MeshRenderer's "Receive Shadows" and
    // RigidBody's "Linear Damping" widen the panel's column until a lane
    // beside it is too narrow, and the row must then take the whole line.
    const rig = try world.createNamedEntity("Chase camera");
    for ([_][]const u8{ "Transform", "FollowCamera", "MeshRenderer", "RigidBody" }) |name| {
        const meta = project.session.registry.getMetaByName(name) orelse return error.NoSuchComponent;
        _ = try world.ensureComponentByMeta(rig, meta);
    }
    var dirty: usize = 0;
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var drawer_width = inspect_drawer.min_width;
        while (drawer_width <= inspect_drawer.width) : (drawer_width += 4) {
            dirty += try findingsFor(&harness, &project, &.{rig}, drawer_width, "Transform + FollowCamera + MeshRenderer + RigidBody");
        }
    }
    try expectEqual(@as(usize, 0), dirty);
}

/// How the Light's colour row is laid out in a drawer `drawer_width` wide over
/// `entity`'s cards: the panel column as `panelColumnWidth` builds it (the
/// widest card's measured column), then `rowLayout`. Needs a dvui frame: the
/// label widths are measured in the drawer's font.
fn colorLayout(session: *Session, entity: Entity, drawer_width: f32) !inspect_drawer.RowLayout {
    const row_width = inspect_drawer.fieldRowWidthAt(drawer_width);
    const scale = dvui.windowNaturalScale();
    var column: f32 = 0;
    var color: ?*const component_meta.FieldDescriptor = null;
    for (session.registry.allMetas()) |*meta| {
        if (!session.world.hasComponentByMeta(entity, meta)) continue;
        const measured = inspect_drawer.measureColumn(&.{meta});
        column = @max(column, inspect_drawer.columnWidthIn(row_width, measured.widest, measured.lanes, scale));
        for (meta.fields) |*descriptor| {
            if (descriptor.field_type == .color) color = descriptor;
        }
    }
    const descriptor = color orelse return error.NoColorRow;
    return inspect_drawer.rowLayout(inspect_drawer.labelWanted(descriptor), column, inspect_drawer.laneCount(descriptor), row_width);
}

// ─── A Spawner's Variations rows ────────────────────────────────────────────

const drawer_variations = @import("drawer_variations.zig");
const components = @import("../components/mod.zig");

/// A template ball and a spawner of 20 with two variation rows.
fn spawnerWithRows(project: *Project) !Entity {
    const ops = project.session.ops();
    const ball = try ops.spawn(.{
        .name = "Ball",
        .components_json = "{\"Transform\":{\"position\":[0,-40,0],\"scale\":[0.4,0.4,0.4]},\"MeshRenderer\":{\"mesh\":\"sphere\"}}",
    });
    var json_buffer: [512]u8 = undefined;
    const json = try std.fmt.bufPrint(&json_buffer, "{{\"Transform\":{{}},\"Spawner\":{{\"prefab\":{d},\"burst\":20,\"layout\":\"grid\"," ++
        "\"variations\":[{{\"field\":\"velocity\",\"min\":[-1,0,-1,0],\"max\":[1,3,1,0]}}," ++
        "{{\"field\":\"Material.base_color\",\"min\":[0.2,0.2,0.2,1],\"max\":[1,1,1,1]}}]}}}}", .{ball});
    return ops.spawn(.{ .name = "Balls", .components_json = json });
}

test "a spawner's card with variation rows is lint-clean at the drawer's floor and at its full width" {
    var project = try Project.init();
    defer project.deinit();
    const balls = try spawnerWithRows(&project);
    var dirty: usize = 0;
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        for ([_]f32{ inspect_drawer.min_width, inspect_drawer.width }) |drawer_width| {
            dirty += try findingsFor(&harness, &project, &.{balls}, drawer_width, "Spawner with variations");
            // Both rows are drawn, each with its field and its lanes.
            try expect(try showsText(&harness, &project, balls, drawer_width, "Material.base_color"));
            try expect(try showsText(&harness, &project, balls, drawer_width, "velocity"));
        }
    }
    try expectEqual(@as(usize, 0), dirty);
}

test "a spawner's card: + adds a variation that changes nothing yet, and its x takes the first row off" {
    var project = try Project.init();
    defer project.deinit();
    const balls = try spawnerWithRows(&project);
    var harness = try openHarness(1.0);
    defer harness.deinit();
    var drawer: inspect_drawer.InspectDrawer = .{};
    defer drawer.deinit(allocator);
    drawer.state.selection.addMany(&.{balls});
    drawer.state.open = true;
    drawer.reveal = 1;
    drawer.chosen_width = inspect_drawer.width;
    var body = Body{ .session = project.session, .drawer = &drawer, .ctx = &project.ctx };
    try harness.settle(&body, 6);

    const add = harness.window().tags.get(drawer_variations.add_tag) orelse return error.TagNotFound;
    try harness.clickAt(&body, add.rect.center().x, add.rect.center().y);
    const spawner = project.session.world.getComponent(balls, components.Spawner).?;
    try expectEqual(@as(u8, 3), spawner.variation_count);
    const added = spawner.variations[2];
    try std.testing.expectEqualStrings("Transform.scale", added.getField());
    // The template's own scale, between itself and itself.
    try expectEqual(@as(f32, 0.4), added.min[0]);
    try expectEqual(@as(f32, 0.4), added.max[1]);

    try harness.settle(&body, 3);
    const remove = harness.window().tags.get(drawer_variations.remove_tag) orelse return error.TagNotFound;
    try harness.clickAt(&body, remove.rect.center().x, remove.rect.center().y);
    const after = project.session.world.getComponent(balls, components.Spawner).?;
    try expectEqual(@as(u8, 2), after.variation_count);
    try std.testing.expectEqualStrings("Material.base_color", after.variations[0].getField());
    try std.testing.expectEqualStrings("Transform.scale", after.variations[1].getField());
}
