//! The scene tree model:
//! the flat row list the inspect drawer draws, plus the state that must survive
//! between frames — which rows are expanded, and which entities are locked.
//!
//! **Pure: no dvui.** The drawer owns pixels; this file owns *what* is in the
//! list, in what order, at what depth, with which flags — so every rule below
//! is unit-tested headless against a `World`, exactly like `inspect_drawer`'s
//! picking math.
//!
//! It is rebuilt from the world **every frame the drawer is visible**. That is
//! deliberate: an entity spawned by the agent, a scene reloaded from disk and a
//! `Ctrl+Z` all show up with no invalidation protocol at all. The cost is one
//! pass over the alive entities plus one row emit each (`build` is measured at
//! 5,000 rows in `scene_tree_tests.zig`), and no allocation once the row list
//! has grown once.
//!
//! Two flags do not live in the world:
//!
//! - **expanded** is view state, not scene data — it must not dirty the scene
//!   file or land in a checkpoint. Stored as the *collapsed* set, so a freshly
//!   loaded scene is fully open.
//! - **locked** means "not pickable". It is the tree's, and the preview's picker
//!   asks `SceneTree.isLocked(entity)` before offering a hit. Nothing else reads
//!   it, and it is deliberately not serialized (v1 of the feature; a project
//!   that wants sticky locks gets a component later).
//!
//! Both sets forget entities that stop existing, on the next `build`.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const components = @import("../components/mod.zig");
const context_mod = @import("context.zig");
const entity_filter = @import("../scene/entity_filter.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const ComponentMeta = component_meta.ComponentMeta;
const Selection = context_mod.Selection;

/// How the drawer picks a row's glyph. Chosen from the components present, in
/// the order of `iconFor` below — the first match wins, so an entity that is
/// both a camera and a mesh reads as a camera (what it *is*, not what it draws).
pub const IconKind = enum {
    camera,
    light,
    particles,
    sprite,
    mesh,
    label,
    audio,
    /// No component the tree has a glyph for: a group, a script holder, a marker.
    empty,
    /// A prefab instance's root: what it IS — one of
    /// a prefab's — beats what it draws.
    prefab,
    /// The scene's `Environment`: the sky, drawn as a cloud and a sun,
    /// rather than the dashed square of an entity with nothing the tree knows.
    environment,
};

/// One visible line of the tree.
///
/// `name` points into the `World`'s own name store and is valid until the world
/// changes — i.e. for the frame the row was built in, which is the only frame it
/// is drawn in.
pub const Row = struct {
    entity: Entity,
    /// 0 for a scene root, +1 per ancestor.
    depth: u16,
    /// At least one child of this entity is in the tree, so it gets a
    /// disclosure triangle. While a filter is active this counts only the
    /// children the filter kept, so the triangle never opens onto nothing.
    has_children: bool,
    /// The children are shown. Always true while a filter is active (a filter
    /// reveals its matches rather than hiding them behind a closed parent).
    expanded: bool,
    /// `MeshRenderer.visible`, or true for an entity with no `MeshRenderer` —
    /// the eye is drawn greyed for those, since there is nothing to hide.
    visible: bool,
    /// The entity has a `MeshRenderer`, so the eye toggle does something.
    hideable: bool,
    /// Not pickable in the preview (`isLocked`).
    locked: bool,
    /// The row matched the filter itself. False for a row kept only because a
    /// descendant matched — the drawer dims those.
    matched: bool,
    name: []const u8,
    icon: IconKind,
    /// `Tag.value`, or "" when the entity has no tag — the chip the drawer
    /// draws in the tag's colour. Points into the world, like `name`.
    tag: []const u8 = "",
    /// **A Spawner's copies, as one row**: how many it stands for ("Balls
    /// ×500"), its burst while stopped and its live copies while the game
    /// plays (`spawner.shownCopies`). The copies themselves have no row;
    /// clicking one in the preview selects this one. 0 for anything else.
    copies: u32 = 0,
    /// The collision layer (`entity_filter.layerOf`), or null when nothing on
    /// the entity collides. Points into the world or at "default".
    layer: ?[]const u8 = null,
    /// **A scene's header row**: with several scenes loaded the roots
    /// are grouped under one of these per scene. `entity` is `null_entity`,
    /// `name` the scene's path, and the row is never selected, dragged or
    /// dropped on — only clicked, to make that scene the edit target.
    scene_header: bool = false,
    /// Which scene (the index into `Grouping.names`) the row is in.
    scene: u8 = 0,
    /// A header whose scene is the edit target (new root entities go there).
    active_scene: bool = false,
};

/// **Several scenes loaded at once**:
/// the roots are grouped by the scene they belong to, the base first,
/// each group under a header row. Null (or a single name) is the plain tree
/// every one-scene project has always had.
pub const Grouping = struct {
    /// Each loaded scene's name, the base first. Borrowed for the build: the
    /// rows point into these slices.
    names: []const []const u8,
    /// Which of `names` is the edit target.
    active: usize,
    ctx: *const anyopaque,
    /// The index into `names` of the scene a root belongs to.
    groupOf: *const fn (ctx: *const anyopaque, entity: Entity) usize,
};

/// The filter grammar — `#id`, `@tag`, `%layer`, `:Component` and a name —
/// lives in the core tier (`scene/entity_filter.zig`), because the `select`
/// op's `filter` reads the same text the drawer's field does.
pub const Filter = entity_filter.Filter;

/// Does `entity` match `filter` on its own (ancestors are handled by `build`)?
/// `metas` is the registry's list, used only by `:Component`.
pub const matches = entity_filter.matches;

/// What one arrow key did, so the drawer knows whether to consume the event and
/// what to do next.
pub const KeyOutcome = union(enum) {
    /// Nothing applied (empty tree, already at the end).
    none,
    /// The primary moved to this entity.
    moved: Entity,
    /// The row's children were shown or hidden.
    toggled: Entity,
    /// Open the rename editor on this entity.
    rename: Entity,
};

/// Keys the tree itself handles while it owns the keyboard.
pub const KeyAction = enum {
    /// Previous visible row.
    up,
    /// Next visible row.
    down,
    /// Collapse, or step to the parent when already collapsed / a leaf.
    left,
    /// Expand, or step to the first child when already expanded.
    right,
    /// Rename the primary (Enter and F2 both).
    rename,
};

/// The tree model: the rows of the current frame plus the state that outlives it.
/// Unmanaged by design: the inspect drawer is a zero-initialised field of the
/// preview pane (`drawer: InspectDrawer = .{}`), so the tree cannot own an
/// allocator. Every call that may grow takes one, `deinit` included — the same
/// convention `std.ArrayList` follows here.
pub const SceneTree = struct {
    rows: std.ArrayList(Row) = .empty,
    /// Entities whose children are hidden. Absent = expanded, so a new scene
    /// opens fully unfolded and an entity nobody has touched costs nothing.
    collapsed: std.AutoHashMapUnmanaged(Entity, void) = .empty,
    /// Entities the preview must not pick.
    locked: std.AutoHashMapUnmanaged(Entity, void) = .empty,
    /// Per-entity flags for the frame being built, indexed by entity id. A dense
    /// array rather than a hash lookup per row: at 5,000 rows the difference is
    /// the whole millisecond budget in a debug build.
    flags: std.ArrayList(Flags) = .empty,
    /// Explicit stack for the depth-first walk, so a deep scene cannot overflow
    /// the real one.
    stack: std.ArrayList(Frame) = .empty,
    /// The scene roots of the current build, in the world's root order
    /// (`World.rootOrder`, ascending id until somebody reorders them).
    /// Collected in the same pass that sizes `flags`, so `build` reads the
    /// entity list twice rather than three times.
    roots: std.ArrayList(Entity) = .empty,
    /// The last `build` ran with a filter, so every row is force-expanded.
    filtering: bool = false,
    /// The component stores the rows read, looked up once per `build`. Doing it
    /// per row instead costs eight `AutoHashMap` probes each, which at 5,000
    /// rows in a debug build is ten times the whole millisecond budget
    /// (measured: 10.7 ms → 0.4 ms when hoisted).
    stores: Stores = .{},

    const Flags = packed struct(u8) {
        /// In the tree at all: matched, or an ancestor of a match.
        shown: bool = false,
        /// Matched the filter itself.
        matched: bool = false,
        collapsed: bool = false,
        locked: bool = false,
        _reserved: u4 = 0,
    };

    const Frame = struct {
        entity: Entity,
        depth: u16,
        /// Where this entity's own row sits in `rows`, so a child can flip its
        /// parent's `has_children` without searching the list (which would make
        /// `build` quadratic and blow the millisecond budget at 5,000 rows).
        row: u32,
        /// The entity's children, read once. `World.getChildren` is a sparse-set
        /// probe and the walk would otherwise repeat it for every child.
        children: []const Entity,
        /// Index of the next child of `entity` to visit.
        next_child: u8 = 0,
    };

    pub fn deinit(self: *SceneTree, allocator: std.mem.Allocator) void {
        self.rows.deinit(allocator);
        self.collapsed.deinit(allocator);
        self.locked.deinit(allocator);
        self.flags.deinit(allocator);
        self.stack.deinit(allocator);
        self.roots.deinit(allocator);
        self.* = undefined;
    }

    // ─── The rows ───────────────────────────────────────────────────────

    /// Rebuild the row list from `world`. `filter_text` is the drawer's filter
    /// field, `metas` the registry's list (only `:Component` reads it).
    ///
    /// Order: the scene roots in the world's root order — ascending entity id,
    /// the order `zigame scene ls` uses, until a drag between rows puts them in
    /// another (`World.setParentAt`, saved as the scene file's `"roots"`) —
    /// then each root's subtree depth-first in the ECS's own child order, so a
    /// row's position only changes when the scene does.
    pub fn build(
        self: *SceneTree,
        allocator: std.mem.Allocator,
        world: *const World,
        metas: []const ComponentMeta,
        filter_text: []const u8,
    ) !void {
        return self.buildGrouped(allocator, world, metas, filter_text, null);
    }

    /// `build` with the roots grouped by scene under header rows, when
    /// `grouping` names more than one scene.
    pub fn buildGrouped(
        self: *SceneTree,
        allocator: std.mem.Allocator,
        world: *const World,
        metas: []const ComponentMeta,
        filter_text: []const u8,
        grouping: ?Grouping,
    ) !void {
        const filter = Filter.parse(filter_text);
        self.filtering = !filter.isAll();
        // Refilled every build: a component type first used since the last one
        // (an "Add component", a palette spawn) must not read as "empty".
        self.stores = Stores.of(world);
        self.rows.clearRetainingCapacity();
        try self.resetFlags(allocator, world);

        if (filter.isAll()) {
            var iterator = world.entityIterator();
            while (iterator.next()) |entity| {
                const slot = &self.flags.items[entity];
                slot.shown = true;
                slot.matched = true;
            }
        } else {
            var iterator = world.entityIterator();
            while (iterator.next()) |entity| {
                if (!matches(world, metas, entity, filter)) continue;
                self.flags.items[entity].matched = true;
                // Reveal the match by opening the chain above it.
                var node: ?Entity = entity;
                var depth: usize = 0;
                while (node) |current| : (depth += 1) {
                    if (depth > max_depth) break;
                    if (self.flags.items[current].shown) break;
                    self.flags.items[current].shown = true;
                    node = world.getParent(current);
                }
            }
        }

        // A Spawner's copies are its one row (`Row.copies`), not hundreds.
        for (world.entitiesWith(components.spawner_mod.SpawnCopy)) |copy| {
            if (copy < self.flags.items.len) self.flags.items[copy].shown = false;
        }

        self.stack.clearRetainingCapacity();
        const groups = if (grouping) |value| (if (value.names.len > 1) value else null) else null;
        const by_scene = groups orelse {
            for (self.roots.items) |entity| {
                if (!self.flags.items[entity].shown) continue;
                try self.walk(allocator, world, entity);
            }
            return;
        };
        // One pass per scene, in the scene list's order, each root in the
        // world's own order: stable, and nothing to sort.
        for (by_scene.names, 0..) |name, group| {
            var header_row: ?u32 = null;
            if (!self.filtering) header_row = try self.emitHeader(allocator, by_scene, name, group);
            for (self.roots.items) |entity| {
                if (!self.flags.items[entity].shown) continue;
                if (by_scene.groupOf(by_scene.ctx, entity) != group) continue;
                if (header_row == null) header_row = try self.emitHeader(allocator, by_scene, name, group);
                const first = self.rows.items.len;
                try self.walk(allocator, world, entity);
                for (self.rows.items[first..]) |*row| row.scene = @intCast(group);
            }
        }
    }

    fn emitHeader(self: *SceneTree, allocator: std.mem.Allocator, grouping: Grouping, name: []const u8, group: usize) !u32 {
        const at: u32 = @intCast(self.rows.items.len);
        try self.rows.append(allocator, .{
            .entity = world_mod.null_entity,
            .depth = 0,
            .has_children = false,
            .expanded = true,
            .visible = true,
            .hideable = false,
            .locked = false,
            .matched = true,
            .name = name,
            .icon = .empty,
            .scene_header = true,
            .scene = @intCast(group),
            .active_scene = group == grouping.active,
        });
        return at;
    }

    /// The first row that is an entity (not a scene header), from `start`
    /// going `step` rows at a time, or null.
    fn entityRowFrom(self: *const SceneTree, start: usize, comptime step: enum { up, down }) ?usize {
        var index = start;
        while (index < self.rows.items.len) {
            if (!self.rows.items[index].scene_header) return index;
            switch (step) {
                .up => {
                    if (index == 0) return null;
                    index -= 1;
                },
                .down => index += 1,
            }
        }
        return null;
    }

    /// Depth-first from one root, emitting a row per shown entity. An explicit
    /// stack rather than recursion: a 5,000-deep chain must not decide how big
    /// the editor's real stack has to be.
    fn walk(self: *SceneTree, allocator: std.mem.Allocator, world: *const World, root: Entity) !void {
        const root_row: u32 = @intCast(self.rows.items.len);
        try self.emit(allocator, world, root, 0);
        try self.stack.append(allocator, frameFor(world, root, 0, root_row));
        while (self.stack.items.len > 0) {
            const top = &self.stack.items[self.stack.items.len - 1];
            if (top.next_child >= top.children.len) {
                _ = self.stack.pop();
                continue;
            }
            const child = top.children[top.next_child];
            top.next_child += 1;
            if (child >= self.flags.items.len or !self.flags.items[child].shown) continue;
            self.rows.items[top.row].has_children = true;
            // A collapsed parent still learns it has children (so its triangle
            // is drawn) but contributes no rows below it.
            if (!self.rows.items[top.row].expanded) continue;
            const depth = top.depth + 1;
            const child_row: u32 = @intCast(self.rows.items.len);
            try self.emit(allocator, world, child, depth);
            try self.stack.append(allocator, frameFor(world, child, depth, child_row));
        }
    }

    fn frameFor(world: *const World, entity: Entity, depth: u16, row: u32) Frame {
        const children: []const Entity = world.getChildren(entity) orelse &[_]Entity{};
        return .{ .entity = entity, .depth = depth, .row = row, .children = children };
    }

    fn emit(self: *SceneTree, allocator: std.mem.Allocator, world: *const World, entity: Entity, depth: u16) !void {
        const slot = self.flags.items[entity];
        const renderer = self.stores.meshRenderer(entity);
        try self.rows.append(allocator, .{
            .entity = entity,
            .depth = depth,
            .has_children = false,
            .expanded = self.filtering or !slot.collapsed,
            .visible = if (renderer) |live| live.visible else true,
            .hideable = renderer != null,
            .locked = slot.locked,
            .matched = slot.matched,
            .name = world.getName(entity) orelse "",
            .icon = self.stores.icon(entity),
            .tag = self.stores.tag(entity),
            .layer = self.stores.layer(entity),
            .copies = components.spawner_mod.shownCopies(world, entity),
        });
    }

    /// One pass over the entity list that does three things at once: collect the
    /// scene roots, size `flags` to the id range, and fold the collapsed and
    /// locked sets into it — dropping entries whose entity is gone, which is
    /// where "forgotten for destroyed entities" happens.
    fn resetFlags(self: *SceneTree, allocator: std.mem.Allocator, world: *const World) !void {
        var highest: Entity = 0;
        self.roots.clearRetainingCapacity();
        // An explicit root order holds every root already; without one the
        // roots are collected by id in the same pass that finds the highest.
        const ordered = world.rootOrder();
        if (ordered.len > 0) try self.roots.appendSlice(allocator, ordered);
        var iterator = world.entityIterator();
        while (iterator.next()) |entity| {
            highest = @max(highest, entity);
            if (ordered.len == 0 and world.getParent(entity) == null) try self.roots.append(allocator, entity);
        }
        const needed: usize = @as(usize, highest) + 1;
        if (self.flags.items.len < needed) {
            try self.flags.resize(allocator, needed);
        }
        @memset(self.flags.items, .{});
        pruneInto(&self.collapsed, world, self.flags.items, .collapsed);
        pruneInto(&self.locked, world, self.flags.items, .locked);
    }

    const FlagField = enum { collapsed, locked };

    fn pruneInto(
        set: *std.AutoHashMapUnmanaged(Entity, void),
        world: *const World,
        flags: []Flags,
        comptime field: FlagField,
    ) void {
        var dead: [32]Entity = undefined;
        var dead_count: usize = 0;
        var iterator = set.keyIterator();
        while (iterator.next()) |key| {
            const entity = key.*;
            if (!world.isAlive(entity) or entity >= flags.len) {
                if (dead_count < dead.len) {
                    dead[dead_count] = entity;
                    dead_count += 1;
                }
                continue;
            }
            switch (field) {
                .collapsed => flags[entity].collapsed = true,
                .locked => flags[entity].locked = true,
            }
        }
        // Removing while iterating is not allowed, so it happens here. A set
        // with more than 32 dead entries loses the rest on the next build,
        // which is a frame later and invisible.
        for (dead[0..dead_count]) |entity| _ = set.remove(entity);
    }

    /// The rows of the last `build`, top to bottom.
    pub fn rowSlice(self: *const SceneTree) []const Row {
        return self.rows.items;
    }

    /// Where `entity` sits in the visible rows, or null when it is filtered out
    /// or hidden inside a collapsed parent.
    pub fn rowIndexOf(self: *const SceneTree, entity: Entity) ?usize {
        for (self.rows.items, 0..) |row, index| {
            if (row.entity == entity) return index;
        }
        return null;
    }

    // ─── Expand / collapse ──────────────────────────────────────────────

    /// True when this entity's children are shown. A filter forces every row
    /// open, so this reports the *stored* preference, not what is on screen.
    pub fn isExpanded(self: *const SceneTree, entity: Entity) bool {
        return !self.collapsed.contains(entity);
    }

    pub fn setExpanded(self: *SceneTree, allocator: std.mem.Allocator, entity: Entity, expanded: bool) !void {
        if (expanded) {
            _ = self.collapsed.remove(entity);
        } else {
            try self.collapsed.put(allocator, entity, {});
        }
    }

    pub fn toggleExpanded(self: *SceneTree, allocator: std.mem.Allocator, entity: Entity) !void {
        try self.setExpanded(allocator, entity, !self.isExpanded(entity));
    }

    /// Open every ancestor of `entity` so the next `build` shows it — what a
    /// pick in the preview, a spawn and a duplicate all need before they select
    /// something that may be inside a folded branch.
    pub fn reveal(self: *SceneTree, allocator: std.mem.Allocator, world: *const World, entity: Entity) !void {
        var ancestor = world.getParent(entity);
        var depth: usize = 0;
        while (ancestor) |current| : (depth += 1) {
            if (depth > max_depth) break;
            try self.setExpanded(allocator, current, true);
            ancestor = world.getParent(current);
        }
    }

    // ─── Lock ───────────────────────────────────────────────────────────

    /// **The accessor the preview's picker calls**: a locked entity is skipped
    /// by click-to-pick and by box select, so a big backdrop can be left in the
    /// scene without swallowing every click. Cheap enough to call per candidate.
    pub fn isLocked(self: *const SceneTree, entity: Entity) bool {
        return self.locked.contains(entity);
    }

    pub fn setLocked(self: *SceneTree, allocator: std.mem.Allocator, entity: Entity, locked: bool) !void {
        if (locked) {
            try self.locked.put(allocator, entity, {});
        } else {
            _ = self.locked.remove(entity);
        }
    }

    pub fn toggleLocked(self: *SceneTree, allocator: std.mem.Allocator, entity: Entity) !void {
        try self.setLocked(allocator, entity, !self.isLocked(entity));
    }

    /// How many entities are locked (the drawer's header count).
    pub fn lockedCount(self: *const SceneTree) usize {
        return self.locked.count();
    }

    // ─── Selection helpers ──────────────────────────────────────────────

    /// The entities from `anchor` to `entity` inclusive, in row order — a
    /// Shift-click range. Written into `out`; returns how many. Either endpoint
    /// missing (filtered away) gives just `entity`.
    pub fn rangeBetween(self: *const SceneTree, anchor: Entity, entity: Entity, out: []Entity) usize {
        const from = self.rowIndexOf(anchor) orelse return self.single(entity, out);
        const to = self.rowIndexOf(entity) orelse return self.single(entity, out);
        const low = @min(from, to);
        const high = @max(from, to);
        var count: usize = 0;
        for (self.rows.items[low .. high + 1]) |row| {
            if (count == out.len) break;
            // A scene header in the range is not something to select.
            if (row.scene_header) continue;
            out[count] = row.entity;
            count += 1;
        }
        return count;
    }

    fn single(self: *const SceneTree, entity: Entity, out: []Entity) usize {
        _ = self;
        if (out.len == 0) return 0;
        out[0] = entity;
        return 1;
    }

    // ─── Dropping between rows ──────────────────────────────────────────

    /// **Where a drop in `zone` of row `row_index` puts things**, or null for
    /// `.on` (that is a reparent onto the row, not a placement) and for a row
    /// that does not exist.
    ///
    /// - `.above` a row: its sibling, just before it.
    /// - `.below` a row whose children are showing: its FIRST child — the gap
    ///   under an open parent is the gap above its first child, and the line is
    ///   drawn there, so that is where the drop goes.
    /// - `.below` any other row: its sibling, just after it.
    pub fn placementAt(self: *const SceneTree, world: *const World, row_index: usize, zone: DropZone) ?Placement {
        if (row_index >= self.rows.items.len) return null;
        const row = self.rows.items[row_index];
        // A scene header is not a place to drop anything.
        if (row.scene_header) return null;
        return switch (zone) {
            .on => null,
            .above => .{ .parent = world.getParent(row.entity), .anchor = .{ .before = row.entity }, .depth = row.depth },
            .below => blk: {
                const opens = row.has_children and row.expanded and row_index + 1 < self.rows.items.len and
                    self.rows.items[row_index + 1].depth > row.depth;
                if (opens) break :blk .{ .parent = row.entity, .anchor = .first, .depth = row.depth + 1 };
                break :blk .{ .parent = world.getParent(row.entity), .anchor = .{ .after = row.entity }, .depth = row.depth };
            },
        };
    }

    /// The placement for a drop in the empty space under the last row: the
    /// end of the scene roots.
    pub fn placementAtEnd(self: *const SceneTree) ?Placement {
        if (self.roots.items.len == 0) return null;
        return .{ .parent = null, .anchor = .{ .after = self.roots.items[self.roots.items.len - 1] }, .depth = 0 };
    }

    /// Apply an arrow/rename key to the selection. The tree only ever sets the
    /// primary (a keyboard multi-select is Shift-click's job), so the caller can
    /// wire the outcome straight to `Selection.set`.
    pub fn handleKey(
        self: *SceneTree,
        allocator: std.mem.Allocator,
        world: *const World,
        selection: *Selection,
        action: KeyAction,
    ) !KeyOutcome {
        if (self.rows.items.len == 0) return .none;
        // The first ENTITY row: a scene header is never selected.
        const first_row = self.entityRowFrom(0, .down) orelse return .none;
        const current = selection.primary() orelse {
            // Nothing selected: any of these lands on the first row.
            const first = self.rows.items[first_row].entity;
            selection.set(first);
            return .{ .moved = first };
        };
        const index = self.rowIndexOf(current) orelse {
            const first = self.rows.items[first_row].entity;
            selection.set(first);
            return .{ .moved = first };
        };
        switch (action) {
            .up => {
                if (index == 0) return .none;
                const above = self.entityRowFrom(index - 1, .up) orelse return .none;
                const target = self.rows.items[above].entity;
                selection.set(target);
                return .{ .moved = target };
            },
            .down => {
                if (index + 1 >= self.rows.items.len) return .none;
                const below = self.entityRowFrom(index + 1, .down) orelse return .none;
                const target = self.rows.items[below].entity;
                selection.set(target);
                return .{ .moved = target };
            },
            .left => {
                const row = self.rows.items[index];
                if (row.has_children and row.expanded and !self.filtering) {
                    try self.setExpanded(allocator, current, false);
                    return .{ .toggled = current };
                }
                const parent = world.getParent(current) orelse return .none;
                selection.set(parent);
                return .{ .moved = parent };
            },
            .right => {
                const row = self.rows.items[index];
                if (!row.has_children) return .none;
                if (!row.expanded) {
                    try self.setExpanded(allocator, current, true);
                    return .{ .toggled = current };
                }
                if (index + 1 >= self.rows.items.len) return .none;
                const next = self.rows.items[index + 1];
                if (next.depth <= row.depth) return .none;
                selection.set(next.entity);
                return .{ .moved = next.entity };
            },
            .rename => return .{ .rename = current },
        }
    }
};

/// Which part of a row the pointer is over during a row drag: its top or
/// bottom `reorder_band` means "between this row and its neighbour" (a
/// reorder), the middle means "onto this row" (a reparent).
pub const DropZone = enum { above, on, below };

/// How much of a row, from each edge, counts as the gap beside it. A quarter
/// of a 28 px row is 7 px at 100 % and 12.25 physical px at 175 %: enough to
/// aim at, while the middle half — the bigger target — stays the reparent it
/// always was.
pub const reorder_band: f32 = 0.25;

/// **Where the insertion line is painted** for a drop between rows: along the
/// top or bottom edge of `entity`'s row, indented to `depth` — the depth the
/// moved rows will have, so the line says "sibling" or "first child" before
/// the drop does.
pub const DropLine = struct {
    entity: Entity,
    edge: Edge,
    depth: u16,

    pub const Edge = enum { top, bottom };
};

/// The line a drag paints this frame, or null: nothing is being dragged, or
/// the pointer is over the middle of a row (that is the reparent, painted as
/// the row's own highlight). `past_end` is the empty space under the last row.
pub fn dropLine(tree: *const SceneTree, world: *const World, hovered: ?Entity, zone: DropZone, past_end: bool) ?DropLine {
    if (past_end) {
        const rows = tree.rows.items;
        if (rows.len == 0) return null;
        // The last loaded scene may have no rows yet: its header is not a row
        // to draw a line under.
        if (rows[rows.len - 1].scene_header) return null;
        return .{ .entity = rows[rows.len - 1].entity, .edge = .bottom, .depth = 0 };
    }
    const entity = hovered orelse return null;
    const index = tree.rowIndexOf(entity) orelse return null;
    const placement = tree.placementAt(world, index, zone) orelse return null;
    return .{ .entity = entity, .edge = if (zone == .above) .top else .bottom, .depth = placement.depth };
}

/// The zone of a row spanning `row_top` .. `row_top + row_height` that
/// `pointer_y` is in. Any unit, as long as all three share it (the drawer
/// passes physical pixels).
pub fn dropZone(row_top: f32, row_height: f32, pointer_y: f32) DropZone {
    if (!(row_height > 0)) return .on;
    const fraction = (pointer_y - row_top) / row_height;
    if (fraction < reorder_band) return .above;
    if (fraction > 1 - reorder_band) return .below;
    return .on;
}

/// A drop between rows, decided: the parent the moved entities end up under
/// (null = the scene roots) and which sibling they go next to.
pub const Placement = struct {
    parent: ?Entity,
    anchor: Anchor,
    /// The depth the moved rows will be drawn at — where the insertion line is
    /// indented to, so the line says "as a sibling" or "as a child" before the
    /// drop rather than after it.
    depth: u16,

    pub const Anchor = union(enum) {
        /// Just before this sibling.
        before: Entity,
        /// Just after this sibling.
        after: Entity,
        /// First among `parent`'s children.
        first,
    };

    /// The entity the placement is relative to, or null for `.first`.
    pub fn anchorEntity(self: Placement) ?Entity {
        return switch (self.anchor) {
            .before => |entity| entity,
            .after => |entity| entity,
            .first => null,
        };
    }

    /// **The sibling index `entity` must be given** (`ops.reparent`'s
    /// `index`) to land at this placement right now. The index is a position
    /// in the list with `entity` taken out of it — `World.setParentAt`'s
    /// meaning — so an entity moving down past its own old slot does not land
    /// one too far.
    pub fn indexFor(self: Placement, world: *const World, entity: Entity) usize {
        const sibling = switch (self.anchor) {
            .first => return 0,
            .before => |before| before,
            .after => |after| after,
        };
        var index = world.siblingIndex(sibling) orelse return std.math.maxInt(usize);
        // Taking `entity` out first shifts the anchor up by one when it sat
        // above the anchor in the same list.
        if (world.getParent(entity) == world.getParent(sibling)) {
            if (world.siblingIndex(entity)) |own| {
                if (own < index) index -= 1;
            }
        }
        return switch (self.anchor) {
            .after => index + 1,
            else => index,
        };
    }
};

/// **Which of `moving` a placement may move, in order**, into `out` (sized
/// `moving.len`); returns the count.
///
/// Dropped: a dead entity; the anchor itself (placing something next to
/// itself means nothing, and the rest of a selection goes around it); anything
/// whose ancestor is also moving (it comes along inside that ancestor, which is
/// what dragging a parent means); and anything the new parent is inside of —
/// the cycle `World.setParentAt` would refuse anyway.
pub fn placementTargets(world: *const World, placement: Placement, moving: []const Entity, out: []Entity) usize {
    var count: usize = 0;
    for (moving) |entity| {
        if (count == out.len) break;
        if (!world.isAlive(entity)) continue;
        if (placement.anchorEntity() == entity) continue;
        if (std.mem.indexOfScalar(Entity, out[0..count], entity) != null) continue;
        if (hasMovingAncestor(world, entity, moving)) continue;
        if (placement.parent) |parent| {
            if (isInSubtree(world, entity, parent)) continue;
        }
        out[count] = entity;
        count += 1;
    }
    return count;
}

fn hasMovingAncestor(world: *const World, entity: Entity, moving: []const Entity) bool {
    var ancestor = world.getParent(entity);
    var depth: usize = 0;
    while (ancestor) |current| : (depth += 1) {
        if (depth > max_depth) return false;
        if (std.mem.indexOfScalar(Entity, moving, current) != null) return true;
        ancestor = world.getParent(current);
    }
    return false;
}

/// True when `candidate` is `root` itself or sits under it.
fn isInSubtree(world: *const World, root: Entity, candidate: Entity) bool {
    var node: ?Entity = candidate;
    var depth: usize = 0;
    while (node) |current| : (depth += 1) {
        if (current == root) return true;
        if (depth > max_depth) return false;
        node = world.getParent(current);
    }
    return false;
}

/// **The caption a drop between rows records** — the status note, the
/// agent's "the human just did this" line and the checkpoint subject:
/// "Moved Crate_3 above Crate_1", "Moved 3 entities below Crate_1", "Moved
/// Crate_3 to the top of Pile", "Moved Crate_3 to the end of the scene".
/// `subject` is the entity's name or the count (`inspect_drawer.subjectText`),
/// `anchor_name` the anchor's (or, for `.first`, the parent's) name.
pub fn placementCaption(buffer: []u8, subject: []const u8, placement: Placement, anchor_name: []const u8, at_end: bool) []const u8 {
    const shown = if (anchor_name.len > 0) anchor_name else "(unnamed)";
    const text = if (at_end)
        std.fmt.bufPrint(buffer, "Moved {s} to the end of the scene", .{subject})
    else switch (placement.anchor) {
        .before => std.fmt.bufPrint(buffer, "Moved {s} above {s}", .{ subject, shown }),
        .after => std.fmt.bufPrint(buffer, "Moved {s} below {s}", .{ subject, shown }),
        .first => std.fmt.bufPrint(buffer, "Moved {s} to the top of {s}", .{ subject, shown }),
    };
    return text catch "Moved entities";
}

/// Deepest ancestor chain walked when revealing a match. Mirrors
/// `scene/hierarchy.max_depth`; a `World` cannot hold a cycle, so this only
/// bounds a pathological scene.
pub const max_depth: usize = 64;

/// The eleven component stores a row reads, resolved once and then indexed by
/// entity id. `World.getComponent`/`hasComponent` each hash the type id and
/// probe `World.stores`; a row needs eleven of those, so the tree resolves the
/// pointers up front and asks the sparse sets directly.
pub const Stores = struct {
    const ErasedStore = @import("../ecs/erased_store.zig").ErasedStore;

    camera: ?*ErasedStore = null,
    light: ?*ErasedStore = null,
    particles: ?*ErasedStore = null,
    effect: ?*ErasedStore = null,
    sprite: ?*ErasedStore = null,
    mesh: ?*ErasedStore = null,
    label: ?*ErasedStore = null,
    audio_source: ?*ErasedStore = null,
    audio_listener: ?*ErasedStore = null,
    /// The chip's two sources: the tag, and the collision layer.
    tag_store: ?*ErasedStore = null,
    collider: ?*ErasedStore = null,
    character: ?*ErasedStore = null,
    /// The prefab links: an instance root's row says so.
    prefab: ?*ErasedStore = null,
    /// The scene's `Environment`: its row wears the sky glyph.
    environment: ?*ErasedStore = null,
    /// How many stores the world held when this cache was filled.
    ///
    /// ⚠ A store is created the first time a component TYPE is used anywhere,
    /// which happens in the middle of a session — the add palette spawning the
    /// project's first `Label`, an "Add component" in the drawer, a script.
    /// The pointers themselves are heap-stable (`World.ensureStore` allocates
    /// each one and never moves it), so a cache never dangles; it goes stale
    /// the other way, holding `null` for a store that now exists, and every
    /// row of that kind then draws as "empty". `build` refills the cache every
    /// time, and `refresh` is the cheap guard for anything that holds one
    /// across frames.
    store_count: usize = 0,

    pub fn of(world: *const World) Stores {
        return .{
            .store_count = world.stores.count(),
            .camera = world.getStore(component_meta.typeId(components.CameraComponent)),
            .light = world.getStore(component_meta.typeId(components.LightComponent)),
            .particles = world.getStore(component_meta.typeId(components.ParticleEmitter)),
            .effect = world.getStore(component_meta.typeId(components.Effect)),
            .sprite = world.getStore(component_meta.typeId(components.Sprite)),
            .mesh = world.getStore(component_meta.typeId(components.MeshRenderer)),
            .label = world.getStore(component_meta.typeId(components.Label)),
            .audio_source = world.getStore(component_meta.typeId(components.AudioSource)),
            .audio_listener = world.getStore(component_meta.typeId(components.AudioListener)),
            .tag_store = world.getStore(component_meta.typeId(components.Tag)),
            .collider = world.getStore(component_meta.typeId(components.Collider)),
            .character = world.getStore(component_meta.typeId(components.CharacterBody)),
            .prefab = world.getStore(component_meta.typeId(components.Prefab)),
            .environment = world.getStore(component_meta.typeId(components.Environment)),
        };
    }

    /// `Tag.value`, or "" — `entity_filter.tagOf` without the per-row hash
    /// probe.
    pub fn tag(self: Stores, entity: Entity) []const u8 {
        const store = self.tag_store orelse return "";
        const bytes = store.getPtr(entity) orelse return "";
        const value: *const components.Tag = @ptrCast(@alignCast(bytes));
        return value.slice();
    }

    /// The collision layer — `entity_filter.layerOf` over the cached stores:
    /// the `Collider`'s, else the `CharacterBody`'s, empty meaning `default`,
    /// null when nothing on the entity collides.
    pub fn layer(self: Stores, entity: Entity) ?[]const u8 {
        if (self.collider) |store| {
            if (store.getPtr(entity)) |bytes| {
                const collider: *const components.Collider = @ptrCast(@alignCast(bytes));
                const name = collider.getLayer();
                return if (name.len == 0) entity_filter.default_layer else name;
            }
        }
        if (self.character) |store| {
            if (store.getPtr(entity)) |bytes| {
                const body: *const components.CharacterBody = @ptrCast(@alignCast(bytes));
                const name = body.getLayer();
                return if (name.len == 0) entity_filter.default_layer else name;
            }
        }
        return null;
    }

    /// The row glyph, first match wins: what the entity **is** beats what it
    /// draws, which is why a camera with a debug mesh still reads as a camera.
    pub fn icon(self: Stores, entity: Entity) IconKind {
        // One of a prefab's instances — the file it came from is what it IS.
        if (self.prefab) |store| {
            if (store.getPtr(entity)) |bytes| {
                const link: *const components.Prefab = @ptrCast(@alignCast(bytes));
                if (link.isRootOf(entity)) return .prefab;
            }
        }
        if (has(self.camera, entity)) return .camera;
        if (has(self.light, entity)) return .light;
        // After the camera and the light, so a sun that holds the scene's
        // Environment still reads as the sun it is.
        if (has(self.environment, entity)) return .environment;
        if (has(self.particles, entity) or has(self.effect, entity)) return .particles;
        if (has(self.sprite, entity)) return .sprite;
        if (has(self.mesh, entity)) return .mesh;
        if (has(self.label, entity)) return .label;
        if (has(self.audio_source, entity)) return .audio;
        if (has(self.audio_listener, entity)) return .audio;
        return .empty;
    }

    /// The entity's `MeshRenderer`, for the eye column.
    pub fn meshRenderer(self: Stores, entity: Entity) ?*const components.MeshRenderer {
        const store = self.mesh orelse return null;
        const bytes = store.getPtr(entity) orelse return null;
        return @ptrCast(@alignCast(bytes));
    }

    /// True when the world has gained (or lost) a component type since this
    /// cache was filled.
    pub fn isStale(self: Stores, world: *const World) bool {
        return self.store_count != world.stores.count();
    }

    /// Refill the cache if — and only if — the world's set of component types
    /// changed. One integer compare on the common path.
    pub fn refresh(self: *Stores, world: *const World) void {
        if (self.isStale(world)) self.* = Stores.of(world);
    }

    fn has(store: ?*ErasedStore, entity: Entity) bool {
        const live = store orelse return false;
        return live.has(entity);
    }
};

/// One entity's glyph without a cached `Stores` — the convenience the drawer's
/// row menu and the tests use; `build` goes through `Stores` instead.
pub fn iconFor(world: *const World, entity: Entity) IconKind {
    return Stores.of(world).icon(entity);
}

/// ASCII case-insensitive substring test (`entity_filter`'s).
pub const containsIgnoreCase = entity_filter.containsIgnoreCase;

comptime {
    // `SceneTree.Frame.next_child` is a u8 because a `Children` list is capped
    // at 16; a bigger cap upstream must widen it.
    std.debug.assert(world_mod.Children.max_children <= std.math.maxInt(u8));
}

test {
    _ = @import("scene_tree_tests.zig");
    // The same rules with a real mouse in a real dvui frame, at 100 % and
    // 175 % (drop zones, the insertion line, Shift/Ctrl-click). It needs the
    // pane harness, so it is its own file — and named here, or it never runs.
    _ = @import("tree_order_tests.zig");
    // A Spawner's one row, and a click on its copies (docs/EDITOR.md → "Spawners").
    _ = @import("spawner_rows_tests.zig");
}
