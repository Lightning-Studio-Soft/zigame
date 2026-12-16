//! **Prefabs in the editor**:
//! the drawer's prefab card with its override marks, Revert and Apply;
//! the tree's glyph for an instance root; and `/prefabs` — Place, a row
//! dragged out onto the picture, and Make prefab from the selection — all
//! through both panes with a real synthetic mouse at 1.0 and 1.75, each with
//! no layout-lint finding in its own file.
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const window_keys_tests = @import("window_keys_tests.zig");
const prefab_card = @import("prefab_card.zig");
const prefabs_sheet = @import("prefabs_sheet.zig");
const scene_tree = @import("scene_tree.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const components = @import("../components/mod.zig");
const prefab = @import("../scene/prefab.zig");
const footprint = @import("../scene/footprint.zig");
const ops_mod = @import("../ops/ops.zig");
const math = @import("../math/vec.zig");
const fixtures = @import("input_sheet_tests.zig");
const world_mod = @import("../ecs/world.zig");
const World = world_mod.World;

const Fixture = window_keys_tests.Fixture;
const Harness = harness_mod.Harness;
const Session = ops_mod.Session;
const Entity = world_mod.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn openAt(scale: f32) !Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(1400 * scale), @intFromFloat(860 * scale));
    harness.scale = scale;
    harness.fixed_clock = true;
    return harness;
}

/// Click a tagged widget: press in one frame, release in the next.
fn click(fixture: *Fixture, tag: []const u8) !void {
    const harness = fixture.harness;
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.moveToTag(tag);
    try harness.press();
    fixture.draw();
    try harness.close();
    try harness.open();
    try harness.release();
    fixture.draw();
    try harness.close();
    try fixture.settle(3);
}

fn named(session: *Session, name: []const u8) !Entity {
    var iter = session.world.entityIterator();
    while (iter.next()) |entity| {
        if (std.mem.eql(u8, session.world.getName(entity) orelse "", name)) return entity;
    }
    return error.EntityMissing;
}

fn material(session: *Session, entity: Entity) []const u8 {
    return session.world.getComponent(entity, components.MeshRenderer).?.getMaterial();
}

fn instanceCount(session: *Session) !usize {
    const roots = try prefab.instanceRoots(allocator, &session.world);
    defer allocator.free(roots);
    return roots.len;
}

/// The findings the lint reports in `file` for the frame `fixture` draws.
fn ownFindings(harness: *Harness, fixture: *Fixture, file: []const u8, label: []const u8) !usize {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.dump.deinit();
    defer lint.findings.deinit();
    var ours: usize = 0;
    for (lint.findings.items) |finding| {
        if (!std.mem.endsWith(u8, finding.src_file, file)) continue;
        std.debug.print("{s} lint @{d}: {s}:{d}: {s}: {s}\n", .{ label, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        ours += 1;
    }
    return ours;
}

/// Where `dropWorldPoint` lands a drop at `point`: the first surface under it.
fn surfaceUnder(fixture: *Fixture, point: dvui.Point.Physical) math.Vec {
    const rect = fixture.preview.content_rect.?;
    const matrices = fixture.preview.scene.cameraMatrices(rect.w / rect.h);
    const ray = inspect_drawer.rayThroughPixel(matrices.view, matrices.proj, rect.w, rect.h, point.x - rect.x, point.y - rect.y);
    if (inspect_drawer.rayHit(&fixture.session.world, ray)) |distance| return ray.origin + ray.direction * math.splat(distance);
    return fixture.preview.scene.editor_camera.lookPoint();
}

test "the drawer's prefab card marks an override, reverts it and applies it, with a real mouse at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openAt(scale);
        defer harness.deinit();
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        const session = fixture.session;
        try fixture.settle(6);

        const cube = try named(session, "Cube");
        const made = try session.ops().makePrefab(allocator, .{ .entity = cube });
        defer Session.freeMadePrefab(allocator, made);
        const second = try session.ops().instantiate(.{ .path = made.path, .position = .{ 2.5, 0.5, 0 }, .name = "Cube B" });
        try session.ops().setComponent(.{ .entity = second, .component = "MeshRenderer", .fields_json = "{\"material\":\"gold\"}" });
        fixture.preview.drawer.state.selectAndOpen(second);
        // The drawer slides in over a few dozen frames; its right-hand
        // buttons are off the window until it is all the way out.
        try fixture.settle(60);

        // The card is there, with the one override listed and the field's
        // label marked in the grid — and the link component is not a card.
        try expect(harness.window().tags.get(prefab_card.card_tag) != null);
        try expect(harness.window().tags.get(prefab_card.revertTag(0)) != null);
        try expect(harness.window().tags.get(prefab_card.revertTag(1)) == null);
        try expectEqual(@as(usize, 1), fixture.preview.drawer.prefab_marks_drawn);

        // Revert that field with the mouse: back to the prefab's blue, one edit.
        const edits = fixture.preview.direct_edits.count();
        try click(&fixture, prefab_card.revertTag(0));
        try expectEqualStrings("blue", material(session, second));
        try expect(fixture.preview.direct_edits.count() > edits);
        try expectEqual(@as(usize, 0), fixture.preview.drawer.prefab_marks_drawn);

        // Override again and Apply to prefab: the file and the other instance follow.
        try session.ops().setComponent(.{ .entity = second, .component = "MeshRenderer", .fields_json = "{\"material\":\"gold\"}" });
        try fixture.settle(2);
        try click(&fixture, prefab_card.apply_tag);
        const text = try session.project.readFile(allocator, made.path, 1 << 20);
        defer allocator.free(text);
        try expect(std.mem.indexOf(u8, text, "\"gold\"") != null);
        try expectEqualStrings("gold", material(session, cube));
        try expectEqual(@as(usize, 0), fixture.preview.drawer.prefab_marks_drawn);

        // Revert instance: a component someone added comes off, the
        // placement stays.
        try session.ops().setComponent(.{ .entity = second, .component = "Tag", .fields_json = "{\"value\":\"extra\"}" });
        try fixture.settle(2);
        try click(&fixture, prefab_card.revert_all_tag);
        try expect(session.world.getComponent(second, components.Tag) == null);
        try std.testing.expectApproxEqAbs(@as(f32, 2.5), session.world.getComponent(second, components.Transform).?.position[0], 1e-5);

        // The card's own layout, at this scale.
        try session.ops().setComponent(.{ .entity = second, .component = "MeshRenderer", .fields_json = "{\"material\":\"red\"}" });
        try fixture.settle(4);
        try expectEqual(@as(usize, 0), try ownFindings(&harness, &fixture, "prefab_card.zig", "prefab card"));
        if (scale == 1.75) {
            try fixture.settle(24);
            try fixtures.blessTagged(&harness, &fixture, "drawer_prefab@1.75", prefab_card.card_tag, 8, &.{"prefab_card.zig"}, 0);
        }
    }
}

test "the tree gives an instance root the prefab glyph and its entities their own" {
    var world = World.init(allocator);
    defer world.deinit();
    const root = try world.createEntity();
    try world.setComponent(root, components.MeshRenderer, .{});
    const member = try world.createEntity();
    try world.setParent(member, root);
    try world.setComponent(member, components.MeshRenderer, .{});
    try expectEqual(scene_tree.IconKind.mesh, scene_tree.iconFor(&world, root));
    try world.setComponent(root, prefab.Link, try prefab.Link.link("prefabs/crate.json", root, 0));
    try world.setComponent(member, prefab.Link, try prefab.Link.link("", root, 1));
    try expectEqual(scene_tree.IconKind.prefab, scene_tree.iconFor(&world, root));
    try expectEqual(scene_tree.IconKind.mesh, scene_tree.iconFor(&world, member));
}

test "/prefabs: Place, a row dragged onto the picture and Make prefab, with a real mouse at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openAt(scale);
        defer harness.deinit();
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        const session = fixture.session;
        try fixture.settle(6);
        const cube = try named(session, "Cube");
        const made = try session.ops().makePrefab(allocator, .{ .entity = cube });
        defer Session.freeMadePrefab(allocator, made);

        // The chat's `/prefabs` asks for the sheet; the shell hands it over.
        try fixture.typeInComposer("/prefabs");
        try fixture.chord(.enter, .none);
        const request = fixture.chat.takeSheetRequest() orelse return error.NoSheetRequest;
        try expectEqual(.prefabs, request.which);
        fixture.preview.openPrefabs();
        try fixture.settle(4);
        try expect(harness.window().tags.get(prefabs_sheet.sheet_tag) != null);
        try expect(harness.window().tags.get(prefabs_sheet.rowTag(0)) != null);
        try expectEqualStrings("prefabs/cube.json", fixture.preview.prefabs_sheet.rows[0].path());

        // Place: a new instance STANDING where the editor camera looks — its
        // lowest point on the look point, not its middle — and named the way
        // a second cube is.
        const before = try instanceCount(session);
        try click(&fixture, prefabs_sheet.placeTag(0));
        try expectEqual(before + 1, try instanceCount(session));
        const placed = fixture.preview.drawer.state.selected() orelse return error.NothingSelected;
        try expectEqualStrings("Cube_2", session.world.getName(placed).?);
        const look: [4]f32 = fixture.preview.scene.editor_camera.lookPoint();
        const at: [4]f32 = session.world.getComponent(placed, components.Transform).?.position;
        try std.testing.expectApproxEqAbs(look[0], at[0], 1e-3);
        try std.testing.expectApproxEqAbs(look[2], at[2], 1e-3);
        try std.testing.expectApproxEqAbs(look[1], footprint.lowestPoint(&session.world, placed, null).?, 1e-3);

        // Drag the row out onto the picture: it lands on the surface under
        // the pointer, outside the sheet.
        const row = harness.window().tags.get(prefabs_sheet.rowTag(0)) orelse return error.TagNotFound;
        const sheet = harness.window().tags.get(prefabs_sheet.sheet_tag) orelse return error.TagNotFound;
        const picture = fixture.preview.content_rect.?;
        const target: dvui.Point.Physical = .{ .x = picture.x + 80 * scale, .y = picture.y + picture.h - 90 * scale };
        try expect(!sheet.rect.contains(target));
        const wanted: [4]f32 = surfaceUnder(&fixture, target);
        const from = row.rect.topLeft().plus(.{ .x = 24 * scale, .y = row.rect.h / 2 });
        try harness.dragTo(&fixture, from.x, from.y, target.x, target.y, 8);
        try expectEqual(before + 2, try instanceCount(session));
        const dropped = fixture.preview.drawer.state.selected() orelse return error.NothingSelected;
        try expect(dropped != placed);
        try expectEqualStrings("Cube_3", session.world.getName(dropped).?);
        // It STANDS on that surface: the point under the pointer is where its
        // lowest point is, not its middle (a 1 m cube is not half in the floor).
        const landed: [4]f32 = session.world.getComponent(dropped, components.Transform).?.position;
        try std.testing.expectApproxEqAbs(wanted[0], landed[0], 1e-3);
        try std.testing.expectApproxEqAbs(wanted[2], landed[2], 1e-3);
        try std.testing.expectApproxEqAbs(wanted[1], footprint.lowestPoint(&session.world, dropped, null).?, 1e-3);
        try std.testing.expect(landed[1] > wanted[1] + 0.4);
        // Dropped back on the sheet, nothing happens.
        try harness.dragTo(&fixture, from.x, from.y, from.x + 40 * scale, from.y, 6);
        try expectEqual(before + 2, try instanceCount(session));

        // Make prefab: the selection becomes prefabs/sphere.json, listed.
        const sphere = try named(session, "Sphere");
        fixture.preview.drawer.state.select(sphere);
        try fixture.settle(2);
        try click(&fixture, prefabs_sheet.make_tag);
        try expect(session.project.exists("prefabs/sphere.json"));
        try expectEqual(@as(?Entity, sphere), prefab.instanceRoot(&session.world, sphere));
        try fixture.settle(2);
        try expect(harness.window().tags.get(prefabs_sheet.rowTag(1)) != null);

        try expectEqual(@as(usize, 0), try ownFindings(&harness, &fixture, "prefabs_sheet.zig", "prefabs sheet"));
        if (scale == 1.75) {
            try fixture.settle(24);
            try fixtures.blessTagged(&harness, &fixture, "prefabs_sheet@1.75", prefabs_sheet.sheet_tag, 8, &.{"prefabs_sheet.zig"}, 0);
        }

        // Esc closes it.
        try fixture.chord(.escape, .none);
        try expect(!fixture.preview.prefabs_sheet.open);
    }
}

test "the footprint's primitive table is the one the editor's picking uses" {
    for ([_][]const u8{ "cube", "sphere", "plane", "cylinder", "cone", "torus" }) |name| {
        const core: [4]f32 = footprint.primitiveHalfExtent(name).?;
        const editor: [4]f32 = inspect_drawer.meshExtent(name);
        for (0..3) |axis| try std.testing.expectApproxEqAbs(editor[axis], core[axis], 1e-6);
    }
}
