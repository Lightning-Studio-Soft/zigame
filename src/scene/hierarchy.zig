//! Hierarchy math and edit **plans** — pure, allocation-explicit, no UI and no
//! ops (the plan "The entity list becomes a tree" / "Add, duplicate,
//! delete, focus").
//!
//! Three jobs, in the order this file defines them:
//!
//! 1. **World ⇄ local transforms.** `worldMatrix` composes an entity's own TRS
//!    with every ancestor's; `decompose` takes an affine matrix back to a
//!    `Transform`. This is what a gizmo drag in world space and a reparent that
//!    keeps the object where it is both need.
//! 2. **`reparentPlan`** — the new *local* `Transform` an entity must be given
//!    so that moving it under `new_parent` does not move it on screen. It only
//!    computes; writing it is the caller's `ops.setComponent` (and, once that
//!    lands, the `reparent` op).
//! 3. **`duplicatePlan`** — an ordered, parent-first list of copies for a
//!    selection, with the copy names already chosen. The caller executes each
//!    step with `ops.getEntity` + `ops.spawn`, so duplication needs no new
//!    engine primitive and goes through the same door the agent uses.
//!
//! Everything here reads a `World` and writes nothing, so it unit-tests without
//! a `Session`, a project, a renderer or a frame.
//!
//! **Overlap to resolve.** `ops/ops.zig` grew its own `reparent` and `duplicate`
//! ops the same day this landed, with private copies of the same four rules
//! (`worldTransform`/`localUnder`, `isDescendant`, the subtree walk, and the
//! `_2`/`_3` naming). The behaviour agrees today; two copies of a rule is how it
//! stops agreeing. The ops should call `reparentPlan`, `isDescendant`,
//! `duplicatePlan` and `uniqueName` from here — this file is the one with the
//! tests.
//!
//! **Convention.** zmath matrices are row-major and transform row vectors
//! (`p * M`), so a child's world matrix is `local * parent_world` — read left to
//! right, not right to left.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const Transform = @import("../math/transform.zig").Transform;

const World = world_mod.World;
const Entity = world_mod.Entity;
const Vec = math.Vec;
const Mat = math.Mat;

/// Deepest ancestor chain this module will walk. A `World` cannot hold a cycle
/// (`World.setParent` rejects them), so the cap only bounds the cost of a
/// pathological scene rather than guarding correctness.
pub const max_depth: usize = 64;

/// Most entities one `duplicatePlan` copies. A selection is capped at
/// `context.Selection.capacity` (512) roots; this bounds the *expanded* set so
/// duplicating the root of a huge scene fails loudly instead of allocating for
/// minutes.
pub const max_duplicate_steps: usize = 4096;

pub const Error = error{
    /// The entity (or the new parent) is not alive.
    NotAlive,
    /// The new parent is the entity itself or one of its descendants.
    HierarchyCycle,
    /// More than `max_duplicate_steps` entities in one duplicate.
    TooManyEntities,
    OutOfMemory,
};

// ─── 1. World ⇄ local ───────────────────────────────────────────────────────

/// The entity's own `Transform`, or the identity when it has none. An entity
/// with no `Transform` still takes part in the hierarchy — it just does not
/// move its children.
pub fn localTransform(world: *const World, entity: Entity) Transform {
    const stored = world.getComponent(entity, Transform) orelse return .{};
    return stored.*;
}

/// The entity's local→world matrix: its own TRS composed with every ancestor's,
/// nearest first. The identity for an entity with no `Transform` and no parent.
pub fn worldMatrix(world: *const World, entity: Entity) Mat {
    var matrix = localTransform(world, entity).toMat4();
    var ancestor = world.getParent(entity);
    var depth: usize = 0;
    while (ancestor) |current| : (depth += 1) {
        if (depth >= max_depth) break;
        matrix = math.mul(matrix, localTransform(world, current).toMat4());
        ancestor = world.getParent(current);
    }
    return matrix;
}

/// The local→world matrix of `parent`, or the identity when there is no parent.
pub fn parentMatrix(world: *const World, parent: ?Entity) Mat {
    const live = parent orelse return math.identity();
    return worldMatrix(world, live);
}

/// The entity's transform in world space (its `worldMatrix`, decomposed).
pub fn worldTransform(world: *const World, entity: Entity) Transform {
    return decompose(worldMatrix(world, entity));
}

/// An affine row-vector matrix back to position + rotation + scale.
///
/// Rows 0..2 are the (scaled) basis vectors and row 3 the translation, which is
/// exactly what `Transform.toMat4` builds. A mirrored basis (negative
/// determinant) is reported as a negative **X** scale, by convention — the
/// factorisation is not unique and this is the lane other engines pick.
///
/// **Caveat, and it is why `reparentPlan` documents one too:** a matrix that
/// contains *shear* — which is what a non-uniform parent scale plus a rotated
/// child produces — has no exact TRS factorisation. What comes back is the
/// closest one: the position and the basis directions survive, the shear does
/// not. Uniform parent scales are exact.
pub fn decompose(matrix: Mat) Transform {
    var basis = [3]Vec{
        math.vec3(matrix[0][0], matrix[0][1], matrix[0][2]),
        math.vec3(matrix[1][0], matrix[1][1], matrix[1][2]),
        math.vec3(matrix[2][0], matrix[2][1], matrix[2][2]),
    };
    var scale = [3]f32{
        math.length3(basis[0])[0],
        math.length3(basis[1])[0],
        math.length3(basis[2])[0],
    };
    // A mirrored basis: fold the flip into X so the rotation stays a rotation.
    if (math.dot3(math.cross3(basis[0], basis[1]), basis[2])[0] < 0) {
        scale[0] = -scale[0];
        basis[0] = -basis[0];
    }
    var rotation_basis: Mat = math.identity();
    inline for (0..3) |lane| {
        const length = @abs(scale[lane]);
        const unit = if (length > 1e-8) basis[lane] / math.splat3(length) else axisUnit(lane);
        rotation_basis[lane] = math.vec4(unit[0], unit[1], unit[2], 0);
    }
    return .{
        .position = math.vec3(matrix[3][0], matrix[3][1], matrix[3][2]),
        .rotation = zm.normalize4(zm.quatFromMat(rotation_basis)),
        .scale = math.vec3(scale[0], scale[1], scale[2]),
    };
}

fn axisUnit(lane: usize) Vec {
    return switch (lane) {
        0 => math.vec3(1, 0, 0),
        1 => math.vec3(0, 1, 0),
        else => math.vec3(0, 0, 1),
    };
}

// ─── 2. Reparent ────────────────────────────────────────────────────────────

/// True when `candidate` is `root` itself or sits under it.
pub fn isDescendant(world: *const World, root: Entity, candidate: Entity) bool {
    var ancestor: ?Entity = candidate;
    var depth: usize = 0;
    while (ancestor) |current| : (depth += 1) {
        if (current == root) return true;
        if (depth >= max_depth) return false;
        ancestor = world.getParent(current);
    }
    return false;
}

/// The **local** `Transform` `entity` needs under `new_parent` (null = the
/// scene root).
///
/// With `keep_world` the object does not move: the plan is
/// `world(entity) * inverse(world(new_parent))`, decomposed. Without it the
/// entity keeps its current local transform and therefore jumps to wherever
/// that means under the new parent — the right answer for "put this at the same
/// offset inside the new parent", the wrong one for a drag.
///
/// Non-uniform parent scale: see `decompose`'s caveat. The position and the
/// axis directions are kept exactly; the shear that a rotated child inside a
/// squashed parent implies cannot be expressed as TRS and is dropped. The
/// engine's own `Transform` has the same limit, so this loses nothing the scene
/// format could have stored.
///
/// Rejects a cycle (`new_parent` is `entity` or under it) and a dead entity, so
/// a drop target can be wired straight to it.
pub fn reparentPlan(world: *const World, entity: Entity, new_parent: ?Entity, keep_world: bool) Error!Transform {
    if (!world.isAlive(entity)) return error.NotAlive;
    if (new_parent) |parent| {
        if (!world.isAlive(parent)) return error.NotAlive;
        if (isDescendant(world, entity, parent)) return error.HierarchyCycle;
    }
    if (!keep_world) return localTransform(world, entity);
    const target = math.mul(worldMatrix(world, entity), zm.inverse(parentMatrix(world, new_parent)));
    return decompose(target);
}

// ─── 3. Duplicate ───────────────────────────────────────────────────────────

/// One entity to copy, in the order the caller must execute it.
pub const DuplicateStep = struct {
    /// The entity whose components (`ops.getEntity`) the copy is built from.
    source: Entity,
    /// Index in `DuplicatePlan.steps` of this copy's parent copy, or null when
    /// the copy hangs off `parent` instead. Always **less** than this step's own
    /// index: the list is parent-first, so that id is already known.
    parent_step: ?usize = null,
    /// The existing entity the copy is parented to when `parent_step` is null —
    /// the source's own parent, so a duplicated root lands as its sibling.
    parent: ?Entity = null,
    /// Offset into `DuplicatePlan.name_bytes`.
    name_offset: u32 = 0,
    name_len: u32 = 0,
    /// True for the entities the caller selected: the ones that get a new name,
    /// and the ones to select once the copies exist.
    is_root: bool = false,
};

/// The result of `duplicatePlan`: steps plus the bytes their names point into.
pub const DuplicatePlan = struct {
    steps: []DuplicateStep,
    name_bytes: []u8,
    allocator: std.mem.Allocator,

    /// The name step `index` must spawn with.
    pub fn name(self: *const DuplicatePlan, index: usize) []const u8 {
        const step = self.steps[index];
        return self.name_bytes[step.name_offset..][0..step.name_len];
    }

    pub fn deinit(self: *DuplicatePlan) void {
        self.allocator.free(self.steps);
        self.allocator.free(self.name_bytes);
        self.* = undefined;
    }
};

/// Drop every entity of `entities` that already has an ancestor in the set, and
/// every repeat, keeping the given order. Writes into `out` (which must hold
/// `entities.len`) and returns how many survived.
///
/// This is what makes `Ctrl+D` on "a parent and one of its children" produce one
/// copied subtree rather than a copy of the child inside a copy of the parent
/// plus a stray second copy.
pub fn rootsOnly(world: *const World, entities: []const Entity, out: []Entity) usize {
    var count: usize = 0;
    outer: for (entities) |entity| {
        if (!world.isAlive(entity)) continue;
        for (out[0..count]) |kept| {
            if (kept == entity) continue :outer;
        }
        var ancestor = world.getParent(entity);
        var depth: usize = 0;
        while (ancestor) |current| : (depth += 1) {
            if (depth >= max_depth) break;
            for (entities) |candidate| {
                if (candidate == current) continue :outer;
            }
            ancestor = world.getParent(current);
        }
        if (count == out.len) break;
        out[count] = entity;
        count += 1;
    }
    return count;
}

/// An ordered, parent-first plan to copy `roots` and everything under them.
///
/// Ordering: each surviving root (see `rootsOnly`), then its subtree in
/// depth-first pre-order following the ECS's own child order, so a step's
/// parent has always been spawned by the time the step runs.
///
/// Naming: only the roots are renamed, with the first free `_2`, `_3` … suffix
/// (`Crate` → `Crate_2`; `Crate_2` → `Crate_3`, because a trailing `_<digits>`
/// is stripped to find the base). Descendants keep their own names — a `Wheel`
/// inside `Car_2` is still a `Wheel`, which is what makes the copy readable.
/// "Free" means free in the world *and* in the plan, so duplicating five
/// selected crates at once gives five distinct names.
pub fn duplicatePlan(
    allocator: std.mem.Allocator,
    world: *const World,
    roots: []const Entity,
) Error!DuplicatePlan {
    const filtered = try allocator.alloc(Entity, roots.len);
    defer allocator.free(filtered);
    const root_count = rootsOnly(world, roots, filtered);

    var steps: std.ArrayList(DuplicateStep) = .empty;
    errdefer steps.deinit(allocator);
    var names: std.ArrayList(u8) = .empty;
    errdefer names.deinit(allocator);

    for (filtered[0..root_count]) |root| {
        const first = steps.items.len;
        try appendSubtree(allocator, world, root, null, world.getParent(root), &steps);
        if (steps.items.len == first) continue;
        steps.items[first].is_root = true;
        // Every copy keeps its source's name except the root, which takes the
        // first free suffix — checked against the plan's own names too.
        var index = first;
        while (index < steps.items.len) : (index += 1) {
            const source_name = world.getName(steps.items[index].source) orelse "";
            const chosen = if (steps.items[index].is_root)
                try appendFreeName(allocator, world, &steps, &names, source_name)
            else
                try appendName(allocator, &names, source_name);
            steps.items[index].name_offset = chosen.offset;
            steps.items[index].name_len = chosen.len;
        }
    }

    return .{
        .steps = try steps.toOwnedSlice(allocator),
        .name_bytes = try names.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// Every entity of `roots` and everything under them, **parent-first**, with
/// the roots deduped by `rootsOnly` so a selected parent and its selected child
/// appear once.
///
/// This is what "delete this" means: `World.destroyEntity` orphans children
/// rather than cascading, and a child left behind at the scene root is never
/// what the person clicking Delete had in mind. Walk the result **backwards** to
/// take the children before their parents. Caller frees.
pub fn subtree(allocator: std.mem.Allocator, world: *const World, roots: []const Entity) Error![]Entity {
    const filtered = try allocator.alloc(Entity, roots.len);
    defer allocator.free(filtered);
    const root_count = rootsOnly(world, roots, filtered);

    var steps: std.ArrayList(DuplicateStep) = .empty;
    defer steps.deinit(allocator);
    for (filtered[0..root_count]) |root| {
        try appendSubtree(allocator, world, root, null, world.getParent(root), &steps);
    }

    const out = try allocator.alloc(Entity, steps.items.len);
    for (steps.items, 0..) |step, index| out[index] = step.source;
    return out;
}

fn appendSubtree(
    allocator: std.mem.Allocator,
    world: *const World,
    entity: Entity,
    parent_step: ?usize,
    parent: ?Entity,
    steps: *std.ArrayList(DuplicateStep),
) Error!void {
    if (!world.isAlive(entity)) return;
    if (steps.items.len >= max_duplicate_steps) return error.TooManyEntities;
    const index = steps.items.len;
    try steps.append(allocator, .{ .source = entity, .parent_step = parent_step, .parent = parent });
    const children = world.getChildren(entity) orelse return;
    // The child list is the World's own storage; copy it before recursing so
    // this stays correct if `Children` ever grows a heap tail.
    var buffer: [world_mod.Children.max_children]Entity = undefined;
    const count = @min(children.len, buffer.len);
    @memcpy(buffer[0..count], children[0..count]);
    for (buffer[0..count]) |child| {
        try appendSubtree(allocator, world, child, index, null, steps);
    }
}

const NameSlot = struct { offset: u32, len: u32 };

fn appendName(allocator: std.mem.Allocator, names: *std.ArrayList(u8), text: []const u8) Error!NameSlot {
    const offset: u32 = @intCast(names.items.len);
    const clipped = text[0..@min(text.len, world_mod.Name.max_len)];
    try names.appendSlice(allocator, clipped);
    return .{ .offset = offset, .len = @intCast(clipped.len) };
}

/// `base_2`, `base_3`, … — the first that no live entity and no earlier step in
/// this plan already carries.
fn appendFreeName(
    allocator: std.mem.Allocator,
    world: *const World,
    steps: *const std.ArrayList(DuplicateStep),
    names: *std.ArrayList(u8),
    source_name: []const u8,
) Error!NameSlot {
    const base = stripSuffix(if (source_name.len > 0) source_name else "Entity");
    var candidate: [world_mod.Name.max_len + 1]u8 = undefined;
    var suffix: u32 = 2;
    while (suffix < 10_000) : (suffix += 1) {
        const text = formatSuffixed(&candidate, base, suffix);
        if (nameTaken(world, steps, names, text)) continue;
        return appendName(allocator, names, text);
    }
    return appendName(allocator, names, base);
}

/// `Crate_2` → `Crate`; `Crate` → `Crate`; `_2` → `_2` (an all-suffix name has
/// no base to strip).
pub fn stripSuffix(name: []const u8) []const u8 {
    const underscore = std.mem.lastIndexOfScalar(u8, name, '_') orelse return name;
    if (underscore == 0 or underscore + 1 == name.len) return name;
    for (name[underscore + 1 ..]) |byte| {
        if (!std.ascii.isDigit(byte)) return name;
    }
    return name[0..underscore];
}

/// `base_suffix`, clipped to what a `Name` can hold (the base loses bytes, not
/// the number — a truncated suffix would collide).
fn formatSuffixed(buffer: []u8, base: []const u8, suffix: u32) []const u8 {
    var digits: [12]u8 = undefined;
    const tail = std.fmt.bufPrint(&digits, "_{d}", .{suffix}) catch "_2";
    const room = world_mod.Name.max_len - @min(world_mod.Name.max_len, tail.len);
    const head = base[0..@min(base.len, room)];
    @memcpy(buffer[0..head.len], head);
    @memcpy(buffer[head.len..][0..tail.len], tail);
    return buffer[0 .. head.len + tail.len];
}

fn nameTaken(
    world: *const World,
    steps: *const std.ArrayList(DuplicateStep),
    names: *const std.ArrayList(u8),
    text: []const u8,
) bool {
    if (worldHasName(world, text)) return true;
    for (steps.items) |step| {
        if (step.name_len == 0) continue;
        const planned = names.items[step.name_offset..][0..step.name_len];
        if (std.mem.eql(u8, planned, text)) return true;
    }
    return false;
}

/// `base` when nothing carries it, else the first free `base_2`, `base_3`, …
/// The add palette uses it so a second "Cube" is not a second entity called
/// "Cube". The slice points into `buffer`, which must hold `Name.max_len + 1`
/// bytes.
pub fn uniqueName(world: *const World, base: []const u8, buffer: []u8) []const u8 {
    if (!worldHasName(world, base)) {
        const clipped = base[0..@min(base.len, world_mod.Name.max_len)];
        @memcpy(buffer[0..clipped.len], clipped);
        return buffer[0..clipped.len];
    }
    var suffix: u32 = 2;
    while (suffix < 10_000) : (suffix += 1) {
        const text = formatSuffixed(buffer, base, suffix);
        if (!worldHasName(world, text)) return text;
    }
    return buffer[0..0];
}

fn worldHasName(world: *const World, text: []const u8) bool {
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        const existing = world.getName(entity) orelse continue;
        if (std.mem.eql(u8, existing, text)) return true;
    }
    return false;
}

test {
    _ = @import("hierarchy_tests.zig");
}
