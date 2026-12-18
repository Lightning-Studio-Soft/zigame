//! Tests for `scene_tree.zig`: the row list (order, depth, flags, icons), the
//! filter grammar and its ancestor rule, expand/collapse and lock as state that
//! outlives a frame, the keyboard rules, and the timing budget the roadmap sets
//! ("5,000 rows stay under a millisecond").
//!
//! No dvui and no `Session`: everything runs against a bare `World`.
const std = @import("std");
const builtin = @import("builtin");
const scene_tree = @import("scene_tree.zig");
const context_mod = @import("context.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const blocking_io = @import("../util/blocking_io.zig");
const bench = @import("../harness/bench.zig");
const Transform = @import("../math/transform.zig").Transform;

const World = world_mod.World;
const Entity = world_mod.Entity;
const SceneTree = scene_tree.SceneTree;
const Selection = context_mod.Selection;

/// The built-in metas, which is what the drawer passes (`registry.allMetas()`).
const metas = &components.builtin_metas;

/// The leak-checked testing allocator; the tree is unmanaged, so it is threaded
/// through by hand exactly as the drawer does with the session allocator.
const alloc = std.testing.allocator;

fn named(world: *World, name: []const u8) !Entity {
    return world.createNamedEntity(name);
}

fn withMesh(world: *World, name: []const u8, mesh: []const u8, visible: bool) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, .{});
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    renderer.visible = visible;
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

fn entitiesOf(tree: *const SceneTree, out: []Entity) []const Entity {
    const rows = tree.rowSlice();
    for (rows, 0..) |row, index| out[index] = row.entity;
    return out[0..rows.len];
}

// ─── Rows and order ─────────────────────────────────────────────────────────

test "build lists roots by id and each subtree depth-first in child order" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    const first_root = try named(&world, "A");
    const second_root = try named(&world, "B");
    const child_one = try named(&world, "A1");
    const child_two = try named(&world, "A2");
    const grandchild = try named(&world, "A1a");
    try world.setParent(child_one, first_root);
    try world.setParent(child_two, first_root);
    try world.setParent(grandchild, child_one);

    try tree.build(alloc, &world, metas, "");
    var buffer: [8]Entity = undefined;
    try std.testing.expectEqualSlices(
        Entity,
        &.{ first_root, child_one, grandchild, child_two, second_root },
        entitiesOf(&tree, &buffer),
    );
    const rows = tree.rowSlice();
    try std.testing.expectEqual(@as(u16, 0), rows[0].depth);
    try std.testing.expectEqual(@as(u16, 1), rows[1].depth);
    try std.testing.expectEqual(@as(u16, 2), rows[2].depth);
    try std.testing.expectEqual(@as(u16, 1), rows[3].depth);
    try std.testing.expectEqual(@as(u16, 0), rows[4].depth);
    try std.testing.expect(rows[0].has_children);
    try std.testing.expect(rows[1].has_children);
    try std.testing.expect(!rows[2].has_children);
    try std.testing.expect(!rows[4].has_children);
}

test "build follows the world's root order once somebody has set one" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    const first = try named(&world, "A");
    const second = try named(&world, "B");
    const third = try named(&world, "C");
    const child = try named(&world, "C1");
    try world.setParent(child, third);
    // C (with its child) to the top, as a drag above A would.
    try world.setParentAt(third, null, 0);

    try tree.build(alloc, &world, metas, "");
    var buffer: [8]Entity = undefined;
    try std.testing.expectEqualSlices(Entity, &.{ third, child, first, second }, entitiesOf(&tree, &buffer));
    // A new entity joins at the end, not at its id's place.
    const late = try named(&world, "D");
    try tree.build(alloc, &world, metas, "");
    try std.testing.expectEqualSlices(Entity, &.{ third, child, first, second, late }, entitiesOf(&tree, &buffer));
}

test "a row reports MeshRenderer.visible, and is hideable only with one" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    _ = try withMesh(&world, "Shown", "cube", true);
    _ = try withMesh(&world, "Hidden", "cube", false);
    _ = try named(&world, "Group");

    try tree.build(alloc, &world, metas, "");
    const rows = tree.rowSlice();
    try std.testing.expect(rows[0].visible and rows[0].hideable);
    try std.testing.expect(!rows[1].visible and rows[1].hideable);
    // No MeshRenderer: nothing to hide, so the eye is inert and reads "visible".
    try std.testing.expect(rows[2].visible and !rows[2].hideable);
}

test "the icon says what the entity is, not what it draws" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const camera = try named(&world, "Camera");
    try world.setComponent(camera, components.CameraComponent, .{});
    var renderer = components.MeshRenderer{};
    renderer.setMesh("cube");
    // A camera carrying a debug mesh still reads as a camera.
    try world.setComponent(camera, components.MeshRenderer, renderer);
    const light = try named(&world, "Sun");
    try world.setComponent(light, components.LightComponent, .{});
    const mesh = try withMesh(&world, "Crate", "cube", true);
    const sprite = try named(&world, "Coin");
    try world.setComponent(sprite, components.Sprite, .{});
    const label = try named(&world, "HUD");
    try world.setComponent(label, components.Label, .{});
    const sound = try named(&world, "Music");
    try world.setComponent(sound, components.AudioSource, .{});
    const smoke = try named(&world, "Smoke");
    try world.setComponent(smoke, components.ParticleEmitter, .{});
    const empty = try named(&world, "Pile");

    try std.testing.expectEqual(scene_tree.IconKind.camera, scene_tree.iconFor(&world, camera));
    try std.testing.expectEqual(scene_tree.IconKind.light, scene_tree.iconFor(&world, light));
    try std.testing.expectEqual(scene_tree.IconKind.mesh, scene_tree.iconFor(&world, mesh));
    try std.testing.expectEqual(scene_tree.IconKind.sprite, scene_tree.iconFor(&world, sprite));
    try std.testing.expectEqual(scene_tree.IconKind.label, scene_tree.iconFor(&world, label));
    try std.testing.expectEqual(scene_tree.IconKind.audio, scene_tree.iconFor(&world, sound));
    try std.testing.expectEqual(scene_tree.IconKind.particles, scene_tree.iconFor(&world, smoke));
    try std.testing.expectEqual(scene_tree.IconKind.empty, scene_tree.iconFor(&world, empty));
}

// ─── Expand and collapse ────────────────────────────────────────────────────

test "collapsing a row hides its subtree but keeps its triangle" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    const parent = try named(&world, "Parent");
    const child = try named(&world, "Child");
    const grandchild = try named(&world, "Grandchild");
    try world.setParent(child, parent);
    try world.setParent(grandchild, child);

    try tree.build(alloc, &world, metas, "");
    try std.testing.expectEqual(@as(usize, 3), tree.rowSlice().len);

    try tree.setExpanded(alloc, parent, false);
    try tree.build(alloc, &world, metas, "");
    try std.testing.expectEqual(@as(usize, 1), tree.rowSlice().len);
    try std.testing.expect(tree.rowSlice()[0].has_children);
    try std.testing.expect(!tree.rowSlice()[0].expanded);

    // The state survives rebuilds until it is changed back.
    try tree.build(alloc, &world, metas, "");
    try std.testing.expectEqual(@as(usize, 1), tree.rowSlice().len);
    try tree.toggleExpanded(alloc, parent);
    try tree.build(alloc, &world, metas, "");
    try std.testing.expectEqual(@as(usize, 3), tree.rowSlice().len);
}

test "expand state is forgotten for a destroyed entity" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    const parent = try named(&world, "Parent");
    const child = try named(&world, "Child");
    try world.setParent(child, parent);
    try tree.setExpanded(alloc, parent, false);
    try tree.setLocked(alloc, parent, true);
    try tree.build(alloc, &world, metas, "");
    try std.testing.expect(!tree.isExpanded(parent));
    try std.testing.expect(tree.isLocked(parent));

    world.destroyEntity(parent);
    try tree.build(alloc, &world, metas, "");
    // Both sets dropped it, so a recycled id does not inherit its flags.
    try std.testing.expect(tree.isExpanded(parent));
    try std.testing.expect(!tree.isLocked(parent));
    try std.testing.expectEqual(@as(usize, 0), tree.lockedCount());
}

test "reveal opens every ancestor of an entity" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    const root = try named(&world, "Root");
    const middle = try named(&world, "Middle");
    const leaf = try named(&world, "Leaf");
    try world.setParent(middle, root);
    try world.setParent(leaf, middle);
    try tree.setExpanded(alloc, root, false);
    try tree.setExpanded(alloc, middle, false);

    try tree.reveal(alloc, &world, leaf);
    try tree.build(alloc, &world, metas, "");
    try std.testing.expectEqual(@as(usize, 3), tree.rowSlice().len);
}

// ─── Lock ───────────────────────────────────────────────────────────────────

test "lock is per entity, survives rebuilds and shows on the row" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    const ground = try withMesh(&world, "Ground", "plane", true);
    const crate = try withMesh(&world, "Crate", "cube", true);

    try std.testing.expect(!tree.isLocked(ground));
    try tree.toggleLocked(alloc, ground);
    try std.testing.expect(tree.isLocked(ground));
    try std.testing.expect(!tree.isLocked(crate));

    try tree.build(alloc, &world, metas, "");
    try std.testing.expect(tree.rowSlice()[0].locked);
    try std.testing.expect(!tree.rowSlice()[1].locked);
    try std.testing.expectEqual(@as(usize, 1), tree.lockedCount());
}

// ─── Filter ─────────────────────────────────────────────────────────────────

test "the filter grammar parses its four sigils" {
    try std.testing.expectEqual(scene_tree.Filter.Kind.all, scene_tree.Filter.parse("").kind);
    try std.testing.expectEqual(scene_tree.Filter.Kind.all, scene_tree.Filter.parse("   ").kind);
    try std.testing.expectEqual(scene_tree.Filter.Kind.name, scene_tree.Filter.parse("crate").kind);

    const by_id = scene_tree.Filter.parse("#12");
    try std.testing.expectEqual(scene_tree.Filter.Kind.id, by_id.kind);
    try std.testing.expectEqual(@as(?Entity, 12), by_id.id);

    try std.testing.expectEqual(scene_tree.Filter.Kind.tag, scene_tree.Filter.parse("@enemy").kind);
    try std.testing.expectEqual(scene_tree.Filter.Kind.component, scene_tree.Filter.parse(":Rigid").kind);
    // A lone sigil is still being typed: it must not blank the list.
    try std.testing.expectEqual(scene_tree.Filter.Kind.all, scene_tree.Filter.parse("@").kind);
    try std.testing.expectEqual(scene_tree.Filter.Kind.all, scene_tree.Filter.parse("#").kind);
    try std.testing.expectEqual(scene_tree.Filter.Kind.all, scene_tree.Filter.parse(":").kind);
}

test "a name filter keeps the ancestors of every match" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    const pile = try named(&world, "Pile");
    const crate = try named(&world, "Crate");
    const sticker = try named(&world, "Sticker");
    _ = try named(&world, "Sun");
    try world.setParent(crate, pile);
    try world.setParent(sticker, crate);

    try tree.build(alloc, &world, metas, "crate");
    var buffer: [8]Entity = undefined;
    // Pile is kept as the path to the match; Sticker and Sun are not.
    try std.testing.expectEqualSlices(Entity, &.{ pile, crate }, entitiesOf(&tree, &buffer));
    try std.testing.expect(!tree.rowSlice()[0].matched);
    try std.testing.expect(tree.rowSlice()[1].matched);
}

test "a filter opens collapsed branches so a match is never hidden" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    const pile = try named(&world, "Pile");
    const crate = try named(&world, "Crate");
    try world.setParent(crate, pile);
    try tree.setExpanded(alloc, pile, false);

    try tree.build(alloc, &world, metas, "crate");
    try std.testing.expectEqual(@as(usize, 2), tree.rowSlice().len);
    try std.testing.expect(tree.rowSlice()[0].expanded);
    // The stored preference is untouched: clearing the filter folds it again.
    try std.testing.expect(!tree.isExpanded(pile));
    try tree.build(alloc, &world, metas, "");
    try std.testing.expectEqual(@as(usize, 1), tree.rowSlice().len);
}

test "#id matches exactly one entity, and a bare number matches loosely" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    var last: Entity = 0;
    for (0..14) |index| {
        var name_buffer: [8]u8 = undefined;
        last = try named(&world, try std.fmt.bufPrint(&name_buffer, "E{d}", .{index}));
    }

    try tree.build(alloc, &world, metas, "#3");
    try std.testing.expectEqual(@as(usize, 1), tree.rowSlice().len);
    try std.testing.expectEqual(@as(Entity, 3), tree.rowSlice()[0].entity);

    // The flat list's old behaviour: a bare number matches the id as a substring.
    try tree.build(alloc, &world, metas, "13");
    try std.testing.expectEqual(@as(usize, 1), tree.rowSlice().len);
    try std.testing.expectEqual(last, tree.rowSlice()[0].entity);

    try tree.build(alloc, &world, metas, "#999");
    try std.testing.expectEqual(@as(usize, 0), tree.rowSlice().len);
}

test "@Tag and :Component filter by what the entity carries" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    const ground = try withMesh(&world, "Ground", "plane", true);
    try world.setComponent(ground, components.Tag, components.Tag.init("static"));
    try world.setComponent(ground, components.RigidBody, .{});
    const sun = try named(&world, "Sun");
    try world.setComponent(sun, components.LightComponent, .{});

    try tree.build(alloc, &world, metas, "@static");
    try std.testing.expectEqual(@as(usize, 1), tree.rowSlice().len);
    try std.testing.expectEqual(ground, tree.rowSlice()[0].entity);

    // Case-insensitive, and a prefix of the registered name is enough.
    try tree.build(alloc, &world, metas, ":rigid");
    try std.testing.expectEqual(@as(usize, 1), tree.rowSlice().len);
    try std.testing.expectEqual(ground, tree.rowSlice()[0].entity);

    try tree.build(alloc, &world, metas, ":Light");
    try std.testing.expectEqual(@as(usize, 1), tree.rowSlice().len);
    try std.testing.expectEqual(sun, tree.rowSlice()[0].entity);

    try tree.build(alloc, &world, metas, "@nothing");
    try std.testing.expectEqual(@as(usize, 0), tree.rowSlice().len);
}

// ─── Dropping between rows ──────────────────────────────────────────────────

test "the top and bottom quarter of a row are the gaps, the middle is the row" {
    // A 28 px row (the drawer's `row_height`) at y = 100.
    try std.testing.expectEqual(scene_tree.DropZone.above, scene_tree.dropZone(100, 28, 100));
    try std.testing.expectEqual(scene_tree.DropZone.above, scene_tree.dropZone(100, 28, 106.9));
    try std.testing.expectEqual(scene_tree.DropZone.on, scene_tree.dropZone(100, 28, 107.1));
    try std.testing.expectEqual(scene_tree.DropZone.on, scene_tree.dropZone(100, 28, 114));
    try std.testing.expectEqual(scene_tree.DropZone.on, scene_tree.dropZone(100, 28, 120.9));
    try std.testing.expectEqual(scene_tree.DropZone.below, scene_tree.dropZone(100, 28, 121.1));
    try std.testing.expectEqual(scene_tree.DropZone.below, scene_tree.dropZone(100, 28, 127.9));
    // The same row at 175 %: 49 physical px, and the bands scale with it.
    try std.testing.expectEqual(scene_tree.DropZone.above, scene_tree.dropZone(175, 49, 187));
    try std.testing.expectEqual(scene_tree.DropZone.on, scene_tree.dropZone(175, 49, 199.5));
    try std.testing.expectEqual(scene_tree.DropZone.below, scene_tree.dropZone(175, 49, 212));
    // A row with no height yet (the first frame) is only ever a row.
    try std.testing.expectEqual(scene_tree.DropZone.on, scene_tree.dropZone(0, 0, 0));
}

/// Pile (Crate_1, Crate_2, Crate_3) and two loose roots, Ground and Sun.
const PileScene = struct {
    world: World,
    pile: Entity,
    crates: [3]Entity,
    ground: Entity,
    sun: Entity,

    fn init() !PileScene {
        var world = World.init(std.testing.allocator);
        errdefer world.deinit();
        const pile = try named(&world, "Pile");
        var crates: [3]Entity = undefined;
        for (&crates, 0..) |*crate, index| {
            var name_buffer: [16]u8 = undefined;
            crate.* = try named(&world, try std.fmt.bufPrint(&name_buffer, "Crate_{d}", .{index + 1}));
            try world.setParent(crate.*, pile);
        }
        const ground = try named(&world, "Ground");
        const sun = try named(&world, "Sun");
        return .{ .world = world, .pile = pile, .crates = crates, .ground = ground, .sun = sun };
    }

    fn deinit(self: *PileScene) void {
        self.world.deinit();
    }

    /// Run a placement the way the drawer does: one `setParentAt` per legal
    /// entity, each landing right after the one before it.
    fn place(self: *PileScene, placement: scene_tree.Placement, moving: []const Entity) !void {
        var legal: [8]Entity = undefined;
        const count = scene_tree.placementTargets(&self.world, placement, moving, legal[0..moving.len]);
        var current = placement;
        for (legal[0..count]) |entity| {
            try self.world.setParentAt(entity, current.parent, current.indexFor(&self.world, entity));
            current.anchor = .{ .after = entity };
        }
    }
};

fn rowIndex(tree: *const SceneTree, entity: Entity) usize {
    return tree.rowIndexOf(entity).?;
}

test "a gap above or below a row is a placement beside it; below an open parent is its first child" {
    var scene = try PileScene.init();
    defer scene.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);
    try tree.build(alloc, &scene.world, metas, "");
    // Rows: Pile, Crate_1, Crate_2, Crate_3, Ground, Sun.

    const above_two = tree.placementAt(&scene.world, rowIndex(&tree, scene.crates[1]), .above).?;
    try std.testing.expectEqual(@as(?Entity, scene.pile), above_two.parent);
    try std.testing.expectEqual(scene.crates[1], above_two.anchor.before);
    try std.testing.expectEqual(@as(u16, 1), above_two.depth);

    const below_three = tree.placementAt(&scene.world, rowIndex(&tree, scene.crates[2]), .below).?;
    try std.testing.expectEqual(scene.crates[2], below_three.anchor.after);

    // Pile is open: the gap under it is the gap above Crate_1, so a drop there
    // is the first child — indented one level, like the line says.
    const below_pile = tree.placementAt(&scene.world, rowIndex(&tree, scene.pile), .below).?;
    try std.testing.expectEqual(@as(?Entity, scene.pile), below_pile.parent);
    try std.testing.expect(below_pile.anchor == .first);
    try std.testing.expectEqual(@as(u16, 1), below_pile.depth);

    // …and once it is folded, the gap under it is its sibling's.
    try tree.setExpanded(alloc, scene.pile, false);
    try tree.build(alloc, &scene.world, metas, "");
    const below_shut = tree.placementAt(&scene.world, rowIndex(&tree, scene.pile), .below).?;
    try std.testing.expectEqual(@as(?Entity, null), below_shut.parent);
    try std.testing.expectEqual(scene.pile, below_shut.anchor.after);
    try std.testing.expectEqual(@as(u16, 0), below_shut.depth);

    // The middle of a row is not a placement: it is the reparent.
    try std.testing.expect(tree.placementAt(&scene.world, 0, .on) == null);
    try std.testing.expect(tree.placementAt(&scene.world, 99, .above) == null);
    // Under the last row: the end of the scene roots.
    const at_end = tree.placementAtEnd().?;
    try std.testing.expectEqual(@as(?Entity, null), at_end.parent);
    try std.testing.expectEqual(scene.sun, at_end.anchor.after);
}

test "the insertion line sits on the edge the drop goes to, indented to where it lands" {
    var scene = try PileScene.init();
    defer scene.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);
    try tree.build(alloc, &scene.world, metas, "");

    const above = scene_tree.dropLine(&tree, &scene.world, scene.crates[1], .above, false).?;
    try std.testing.expectEqual(scene.crates[1], above.entity);
    try std.testing.expectEqual(scene_tree.DropLine.Edge.top, above.edge);
    try std.testing.expectEqual(@as(u16, 1), above.depth);
    // Under the open Pile: its bottom edge, one level in.
    const first_child = scene_tree.dropLine(&tree, &scene.world, scene.pile, .below, false).?;
    try std.testing.expectEqual(scene_tree.DropLine.Edge.bottom, first_child.edge);
    try std.testing.expectEqual(@as(u16, 1), first_child.depth);
    // Past the last row: the bottom of the last row, at the root.
    const at_end = scene_tree.dropLine(&tree, &scene.world, null, .on, true).?;
    try std.testing.expectEqual(scene.sun, at_end.entity);
    try std.testing.expectEqual(@as(u16, 0), at_end.depth);
    // The middle of a row, or no row at all, is no line.
    try std.testing.expect(scene_tree.dropLine(&tree, &scene.world, scene.crates[1], .on, false) == null);
    try std.testing.expect(scene_tree.dropLine(&tree, &scene.world, null, .above, false) == null);
}

test "placing one crate above another reorders the pile, up and down" {
    var scene = try PileScene.init();
    defer scene.deinit();
    const crates = scene.crates;

    // Crate_3 above Crate_1: to the top.
    try scene.place(.{ .parent = scene.pile, .anchor = .{ .before = crates[0] }, .depth = 1 }, &.{crates[2]});
    try std.testing.expectEqualSlices(Entity, &.{ crates[2], crates[0], crates[1] }, scene.world.getChildren(scene.pile).?);
    // Crate_3 below Crate_2: back down past its own old slot, landing exactly
    // after Crate_2 rather than one too far.
    try scene.place(.{ .parent = scene.pile, .anchor = .{ .after = crates[1] }, .depth = 1 }, &.{crates[2]});
    try std.testing.expectEqualSlices(Entity, &.{ crates[0], crates[1], crates[2] }, scene.world.getChildren(scene.pile).?);
    // Crate_1 above Crate_3: down one, past its own slot.
    try scene.place(.{ .parent = scene.pile, .anchor = .{ .before = crates[2] }, .depth = 1 }, &.{crates[0]});
    try std.testing.expectEqualSlices(Entity, &.{ crates[1], crates[0], crates[2] }, scene.world.getChildren(scene.pile).?);
}

test "a placement moves a selection together, in row order, and across parents" {
    var scene = try PileScene.init();
    defer scene.deinit();
    const crates = scene.crates;

    // Crate_1 and Crate_3 below Sun: out of the pile, to the end of the roots,
    // in the order they were in.
    try scene.place(.{ .parent = null, .anchor = .{ .after = scene.sun }, .depth = 0 }, &.{ crates[0], crates[2] });
    try std.testing.expectEqualSlices(Entity, &.{crates[1]}, scene.world.getChildren(scene.pile).?);
    var roots: std.ArrayList(Entity) = .empty;
    defer roots.deinit(alloc);
    try scene.world.appendRoots(alloc, &roots);
    try std.testing.expectEqualSlices(Entity, &.{ scene.pile, scene.ground, scene.sun, crates[0], crates[2] }, roots.items);

    // Sun and Crate_1 into the top of the pile.
    try scene.place(.{ .parent = scene.pile, .anchor = .first, .depth = 1 }, &.{ scene.sun, crates[0] });
    try std.testing.expectEqualSlices(Entity, &.{ scene.sun, crates[0], crates[1] }, scene.world.getChildren(scene.pile).?);
}

test "placementTargets drops the anchor, dead entities, carried children and cycles" {
    var scene = try PileScene.init();
    defer scene.deinit();
    const crates = scene.crates;
    var out: [8]Entity = undefined;

    // The anchor itself stays put; the rest go around it.
    const around = scene_tree.Placement{ .parent = scene.pile, .anchor = .{ .before = crates[1] }, .depth = 1 };
    var count = scene_tree.placementTargets(&scene.world, around, &.{ crates[0], crates[1], crates[2] }, &out);
    try std.testing.expectEqualSlices(Entity, &.{ crates[0], crates[2] }, out[0..count]);

    // A crate travelling with its pile is not placed on its own.
    const beside_sun = scene_tree.Placement{ .parent = null, .anchor = .{ .after = scene.sun }, .depth = 0 };
    count = scene_tree.placementTargets(&scene.world, beside_sun, &.{ scene.pile, crates[1] }, &out);
    try std.testing.expectEqualSlices(Entity, &.{scene.pile}, out[0..count]);

    // The pile cannot go in among its own crates.
    count = scene_tree.placementTargets(&scene.world, around, &.{ scene.pile, scene.ground }, &out);
    try std.testing.expectEqualSlices(Entity, &.{scene.ground}, out[0..count]);

    // Dead and repeated entries are dropped.
    scene.world.destroyEntity(scene.sun);
    count = scene_tree.placementTargets(&scene.world, around, &.{ scene.sun, scene.ground, scene.ground }, &out);
    try std.testing.expectEqualSlices(Entity, &.{scene.ground}, out[0..count]);
}

test "a placement's caption says where the rows went" {
    var buffer: [96]u8 = undefined;
    const before = scene_tree.Placement{ .parent = 0, .anchor = .{ .before = 1 }, .depth = 1 };
    try std.testing.expectEqualStrings("Moved Crate_3 above Crate_1", scene_tree.placementCaption(&buffer, "Crate_3", before, "Crate_1", false));
    const after = scene_tree.Placement{ .parent = 0, .anchor = .{ .after = 1 }, .depth = 1 };
    try std.testing.expectEqualStrings("Moved 3 entities below Crate_1", scene_tree.placementCaption(&buffer, "3 entities", after, "Crate_1", false));
    const first = scene_tree.Placement{ .parent = 0, .anchor = .first, .depth = 1 };
    try std.testing.expectEqualStrings("Moved Crate_3 to the top of Pile", scene_tree.placementCaption(&buffer, "Crate_3", first, "Pile", false));
    try std.testing.expectEqualStrings("Moved Crate_3 to the end of the scene", scene_tree.placementCaption(&buffer, "Crate_3", after, "Sun", true));
    try std.testing.expectEqualStrings("Moved Crate_3 above (unnamed)", scene_tree.placementCaption(&buffer, "Crate_3", before, "", false));
}

// ─── Selection helpers and keys ─────────────────────────────────────────────

test "rangeBetween returns the visible rows between two entities, either way round" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    const first = try named(&world, "A");
    const second = try named(&world, "B");
    const third = try named(&world, "C");
    const fourth = try named(&world, "D");
    try tree.build(alloc, &world, metas, "");

    var buffer: [8]Entity = undefined;
    var count = tree.rangeBetween(second, fourth, &buffer);
    try std.testing.expectEqualSlices(Entity, &.{ second, third, fourth }, buffer[0..count]);
    count = tree.rangeBetween(fourth, second, &buffer);
    try std.testing.expectEqualSlices(Entity, &.{ second, third, fourth }, buffer[0..count]);
    count = tree.rangeBetween(first, first, &buffer);
    try std.testing.expectEqualSlices(Entity, &.{first}, buffer[0..count]);
}

test "Up and Down walk the visible rows and stop at the ends" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    const parent = try named(&world, "Parent");
    const child = try named(&world, "Child");
    const other = try named(&world, "Other");
    try world.setParent(child, parent);
    try tree.build(alloc, &world, metas, "");

    var selection: Selection = .{};
    // Nothing selected: any key lands on the first row.
    try std.testing.expectEqual(parent, (try tree.handleKey(alloc, &world, &selection, .down)).moved);
    try std.testing.expectEqual(child, (try tree.handleKey(alloc, &world, &selection, .down)).moved);
    try std.testing.expectEqual(other, (try tree.handleKey(alloc, &world, &selection, .down)).moved);
    try std.testing.expectEqual(scene_tree.KeyOutcome.none, try tree.handleKey(alloc, &world, &selection, .down));
    try std.testing.expectEqual(child, (try tree.handleKey(alloc, &world, &selection, .up)).moved);
    try std.testing.expectEqual(parent, (try tree.handleKey(alloc, &world, &selection, .up)).moved);
    try std.testing.expectEqual(scene_tree.KeyOutcome.none, try tree.handleKey(alloc, &world, &selection, .up));
    // A plain move replaces the set rather than growing it.
    try std.testing.expectEqual(@as(usize, 1), selection.count());
}

test "Left collapses then walks out; Right expands then walks in" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    const parent = try named(&world, "Parent");
    const child = try named(&world, "Child");
    try world.setParent(child, parent);
    try tree.build(alloc, &world, metas, "");

    var selection: Selection = .{};
    selection.set(parent);
    // Expanded with children: Left folds it.
    try std.testing.expectEqual(parent, (try tree.handleKey(alloc, &world, &selection, .left)).toggled);
    try tree.build(alloc, &world, metas, "");
    // Already folded: Left steps to the parent — there is none, so nothing.
    try std.testing.expectEqual(scene_tree.KeyOutcome.none, try tree.handleKey(alloc, &world, &selection, .left));
    // Right unfolds, then steps into the first child.
    try std.testing.expectEqual(parent, (try tree.handleKey(alloc, &world, &selection, .right)).toggled);
    try tree.build(alloc, &world, metas, "");
    try std.testing.expectEqual(child, (try tree.handleKey(alloc, &world, &selection, .right)).moved);
    // On a leaf, Right does nothing and Left walks back out.
    try std.testing.expectEqual(scene_tree.KeyOutcome.none, try tree.handleKey(alloc, &world, &selection, .right));
    try std.testing.expectEqual(parent, (try tree.handleKey(alloc, &world, &selection, .left)).moved);
}

test "Enter and F2 ask for a rename of the primary" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    const crate = try named(&world, "Crate");
    try tree.build(alloc, &world, metas, "");
    var selection: Selection = .{};
    selection.set(crate);
    try std.testing.expectEqual(crate, (try tree.handleKey(alloc, &world, &selection, .rename)).rename);
}

test "a key with a selection the filter hid lands back on the first row" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    const crate = try named(&world, "Crate");
    const sun = try named(&world, "Sun");
    try tree.build(alloc, &world, metas, "sun");

    var selection: Selection = .{};
    selection.set(crate);
    try std.testing.expectEqual(sun, (try tree.handleKey(alloc, &world, &selection, .down)).moved);
}

// ─── Budget ─────────────────────────────────────────────────────────────────

/// Fill `world` with `groups` groups of ten meshes, so a build pays for real
/// parent/child work rather than walking a flat list.
fn fillGroups(world: *World, groups: usize) !void {
    var group_index: usize = 0;
    while (group_index < groups) : (group_index += 1) {
        var name_buffer: [24]u8 = undefined;
        const group = try named(world, try std.fmt.bufPrint(&name_buffer, "Group{d}", .{group_index}));
        var child_index: usize = 0;
        while (child_index < 10) : (child_index += 1) {
            const child = try withMesh(world, "Crate", "cube", true);
            try world.setParent(child, group);
        }
    }
}

/// Nanoseconds per steady-state `build` of `world`. One warm build first, so
/// the row list and the flag array are already grown and what is measured is
/// the per-frame cost, not the first allocation.
fn timeBuilds(world: *const World, tree: *SceneTree) !u64 {
    try tree.build(alloc, world, metas, "");
    // `std.time.Timer` is gone on this Zig master: monotonic time is
    // `std.Io.Timestamp.now(io, .awake)` plus `Timestamp.durationTo`.
    const io = blocking_io.io();
    // The fastest of the passes: a pass the machine stalled is never the one
    // compared.
    var fastest: i96 = std.math.maxInt(i96);
    for (0..20) |_| {
        const started: std.Io.Timestamp = .now(io, .awake);
        try tree.build(alloc, world, metas, "");
        fastest = @min(fastest, started.durationTo(.now(io, .awake)).toNanoseconds());
    }
    return @intCast(@max(fastest, 0));
}

test "5000 rows build in under a millisecond, and the cost stays linear" {
    var big = World.init(std.testing.allocator);
    defer big.deinit();
    var big_tree: SceneTree = .{};
    defer big_tree.deinit(alloc);
    try fillGroups(&big, 500);
    const big_ns = try timeBuilds(&big, &big_tree);
    try std.testing.expectEqual(@as(usize, 5500), big_tree.rowSlice().len);

    var small = World.init(std.testing.allocator);
    defer small.deinit();
    var small_tree: SceneTree = .{};
    defer small_tree.deinit(alloc);
    try fillGroups(&small, 50);
    const small_ns = try timeBuilds(&small, &small_tree);

    std.debug.print("scene tree: {d} rows {d} ns, {d} rows {d} ns ({s})\n", .{
        small_tree.rowSlice().len, small_ns,
        big_tree.rowSlice().len,   big_ns,
        @tagName(builtin.mode),
    });

    // The roadmap's gate — "5,000 rows stay under a millisecond" — is about the
    // editor as shipped, so it is asserted on optimised builds, where it holds
    // with room to spare (measured on this machine: 5,500 rows in 153 us,
    // ReleaseFast). `zig build test` is a Debug build of the same code and runs
    // ~27x slower (4.1 ms): nothing is inlined and every one of the four
    // sparse-set probes a row costs is bounds-checked. Asserting a wall-clock
    // there would be asserting the speed of the CI runner, and so would one on
    // an optimised build in CI or beside another build: held only on a clock
    // `bench.clockVerdict` trusts.
    if (builtin.mode != .debug and bench.clockVerdict().trusted) try std.testing.expect(big_ns < std.time.ns_per_ms);

    // What actually protects the budget, on every build mode and every machine:
    // ten times the rows must not cost much more than ten times the time. The
    // regression this guards is someone reaching for a name or a component
    // through a search of the row list, which turns `build` quadratic — that
    // was 10.7 ms in Debug when the component-store lookups still happened per
    // row, and it grows with the square.
    // A ratio of two clocks still fails when only one of them is stalled, so it
    // is judged on a clock that can be trusted (`bench.clockVerdict`: not in
    // CI, not beside another build).
    if (bench.clockVerdict().trusted) try std.testing.expect(big_ns < small_ns * 20 + std.time.ns_per_ms);
}

test "a name filter ignores case, both ways round" {
    // The gate run read "pile matches nothing" as a case-sensitive filter. It
    // was not: nothing had been renamed to Pile yet, because the inline rename
    // could not be typed into. The rule is still worth pinning.
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    const pile = try named(&world, "Pile");
    _ = try named(&world, "sun");

    for ([_][]const u8{ "pile", "Pile", "PILE", "iLe" }) |needle| {
        try tree.build(alloc, &world, metas, needle);
        try std.testing.expectEqual(@as(usize, 1), tree.rows.items.len);
        try std.testing.expectEqual(pile, tree.rows.items[0].entity);
        try std.testing.expect(tree.rows.items[0].matched);
    }
    // …and the other row is reachable by the same rule.
    try tree.build(alloc, &world, metas, "SUN");
    try std.testing.expectEqual(@as(usize, 1), tree.rows.items.len);
}

test "the store cache notices a component type that did not exist yet" {
    // `Stores` resolves eight `*ErasedStore` pointers once per build. The
    // pointers are heap-stable (`World.ensureStore` allocates each one and
    // never moves it), so a cache never dangles — it goes stale the other way:
    // a store created after it was filled reads as `null`, and every row of
    // that kind draws as "empty".
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const marker = try named(&world, "Marker");
    var stores = scene_tree.Stores.of(&world);
    try std.testing.expectEqual(scene_tree.IconKind.empty, stores.icon(marker));
    try std.testing.expect(!stores.isStale(&world));

    // The project's first light: a store that did not exist a moment ago.
    try world.setComponent(marker, components.LightComponent, .{});
    try std.testing.expect(stores.isStale(&world));
    // The old cache still says "empty" — this is the bug, held in place.
    try std.testing.expectEqual(scene_tree.IconKind.empty, stores.icon(marker));
    stores.refresh(&world);
    try std.testing.expectEqual(scene_tree.IconKind.light, stores.icon(marker));
    try std.testing.expect(!stores.isStale(&world));

    // And a `build` — which is what the drawer actually calls, every frame the
    // tree is on screen — refills it whether or not anyone asked.
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);
    const speaker = try named(&world, "Speaker");
    try world.setComponent(speaker, components.AudioSource, .{});
    try tree.build(alloc, &world, metas, "");
    for (tree.rows.items) |row| {
        if (row.entity == speaker) try std.testing.expectEqual(scene_tree.IconKind.audio, row.icon);
        if (row.entity == marker) try std.testing.expectEqual(scene_tree.IconKind.light, row.icon);
    }
}

// ─── Several scenes: the roots grouped under a header per scene ──────

/// Entities 0 and 1 are the base's, 2 and 3 a level's; 3 is a child of 2.
const TwoScenes = struct {
    fn groupOf(_: *const anyopaque, entity: Entity) usize {
        return if (entity >= 2) 1 else 0;
    }

    fn grouping(active: usize) scene_tree.Grouping {
        return .{ .names = &.{ "scenes/game.json", "scenes/level1.json" }, .active = active, .ctx = @ptrFromInt(1), .groupOf = groupOf };
    }
};

fn twoScenes(world: *World) ![4]Entity {
    const camera = try named(world, "Camera");
    const player = try named(world, "Player");
    const ground = try named(world, "Ground");
    const crate = try named(world, "Crate");
    try world.setParent(crate, ground);
    return .{ camera, player, ground, crate };
}

test "several scenes: the roots are grouped under one header each, base first, and one scene is the plain tree" {
    var world = World.init(alloc);
    defer world.deinit();
    const made = try twoScenes(&world);
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);

    try tree.buildGrouped(alloc, &world, metas, "", TwoScenes.grouping(1));
    const rows = tree.rowSlice();
    try std.testing.expectEqual(@as(usize, 6), rows.len);
    try std.testing.expect(rows[0].scene_header and !rows[0].active_scene);
    try std.testing.expectEqualStrings("scenes/game.json", rows[0].name);
    try std.testing.expectEqual(made[0], rows[1].entity);
    try std.testing.expect(rows[3].scene_header and rows[3].active_scene);
    try std.testing.expectEqual(made[2], rows[4].entity);
    try std.testing.expectEqual(@as(u8, 1), rows[5].scene);
    try std.testing.expectEqual(@as(u16, 1), rows[5].depth);
    // A header is never the answer to "where is this entity".
    try std.testing.expectEqual(@as(?usize, 4), tree.rowIndexOf(made[2]));

    // With one name (one scene loaded) the tree is exactly what it always was.
    try tree.buildGrouped(alloc, &world, metas, "", .{ .names = &.{"scenes/game.json"}, .active = 0, .ctx = @ptrFromInt(1), .groupOf = TwoScenes.groupOf });
    try std.testing.expectEqual(@as(usize, 4), tree.rowSlice().len);
    for (tree.rowSlice()) |row| try std.testing.expect(!row.scene_header);
}

test "several scenes: a filter keeps only the headers of scenes with a match" {
    var world = World.init(alloc);
    defer world.deinit();
    _ = try twoScenes(&world);
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);
    try tree.buildGrouped(alloc, &world, metas, "crate", TwoScenes.grouping(0));
    const rows = tree.rowSlice();
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expect(rows[0].scene_header);
    try std.testing.expectEqualStrings("scenes/level1.json", rows[0].name);
    try std.testing.expectEqualStrings("Crate", rows[2].name);
}

test "several scenes: the arrow keys step over headers, a range skips them, and a header takes no drop" {
    var world = World.init(alloc);
    defer world.deinit();
    const made = try twoScenes(&world);
    var tree: SceneTree = .{};
    defer tree.deinit(alloc);
    try tree.buildGrouped(alloc, &world, metas, "", TwoScenes.grouping(0));
    var selection: Selection = .{};

    // Nothing selected: the first ENTITY row, not the header above it.
    try std.testing.expectEqual(scene_tree.KeyOutcome{ .moved = made[0] }, try tree.handleKey(alloc, &world, &selection, .down));
    selection.set(made[1]);
    // Down from the base's last root jumps the level's header.
    try std.testing.expectEqual(scene_tree.KeyOutcome{ .moved = made[2] }, try tree.handleKey(alloc, &world, &selection, .down));
    // …and up comes back over it.
    try std.testing.expectEqual(scene_tree.KeyOutcome{ .moved = made[1] }, try tree.handleKey(alloc, &world, &selection, .up));

    var out: [8]Entity = undefined;
    const count = tree.rangeBetween(made[0], made[3], &out);
    try std.testing.expectEqual(@as(usize, 4), count);
    for (out[0..count]) |entity| try std.testing.expect(entity != world_mod.null_entity);

    try std.testing.expect(tree.placementAt(&world, 3, .below) == null);
    try std.testing.expect(tree.placementAt(&world, 0, .above) == null);
}
