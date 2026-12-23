//! **Locals in the file, worlds in the frame.** One pass that turns every
//! entity's *local* `Transform` — the only thing a scene file stores
//! (docs/PROJECT_FORMAT.md: `parent` is an entity id, the transform beside it
//! is relative to that parent) — into its *world* matrix, once per frame, for
//! every consumer that draws, simulates or listens.
//!
//! Before this file the renderer, the picker, physics and audio each read the
//! raw `Transform` as if it were world space: parenting a crate under an empty
//! teleported it to its local coordinates and moving the parent moved nothing
//! on screen. `scene/hierarchy.zig` had the composition rule and exactly one
//! caller (`ops.transform`'s world space).
//!
//! Two doors, and they compute the same thing:
//!
//! 1. **`WorldMatrices`** — the cached pass. `update(world)` composes the
//!    entities that moved, **parent-first**, into a flat array indexed by
//!    entity id, so `worldOf(entity)` is an array read. Use it where one frame
//!    asks many times (the renderer: instances, lights, sprites, tilemaps,
//!    particles, shadow casters, the camera).
//! 2. **`worldOf(world, entity)` / `transformOf(world, entity)`** — the
//!    stateless single-entity answer, `hierarchy.worldMatrix` under a name
//!    consumers can share. Use it where a frame asks about a handful of
//!    entities (the audio listener, an emitter's spawn frame, the editor's
//!    picker and gizmo), because walking one entity's ancestors costs nothing
//!    when it has none — an unparented entity is exactly one `toMat4`, the
//!    same work the code did before this file existed.
//!
//! **The two disagree in one place, on purpose.** The stateless walk stops at
//! `hierarchy.max_depth` (64) ancestors; the pass has no depth limit at all
//! (its cost is one matrix multiply per entity however deep the tree). A chain
//! deeper than 64 is answered correctly only by the pass. Below that depth the
//! two agree to floating-point association error (~1e-7): the pass composes
//! `local * world(parent)` while the walk composes
//! `((local * p1) * p2) * p3 …`, and matrix multiplication is not associative
//! in `f32`.
//!
//! **The generation rule, in two steps.**
//!
//! 1. **One integer.** `World.write_revision` moves on every call that writes
//!    to the world and on no read (`ecs/world_revision_tests.zig` holds the
//!    whole API to that). `update` remembers the revision it last looked at;
//!    while the world's is the same, nothing can have moved and it returns at
//!    once — no snapshot, no comparison, no matrix. That is every frame of an
//!    idle editor and every frame nothing wrote to. Revisions are unique
//!    across worlds, so handing the pass another `World` (a renderer taking a
//!    screenshot of another Session) is always looked at.
//! 2. **The rows that were written, when something wrote.** The world names
//!    them (`World.changesSince`, `World.entityChangesSince`). A write is not
//!    necessarily a move — a name, a mutable pointer asked for and not used —
//!    so `update` puts each one's local transform and parent id into a
//!    padding-free `extern struct` row and compares it with the row its matrix
//!    was composed from. All equal means nothing moved, and `revision` does
//!    not change; consumers keyed on `revision` (a tilemap's built cell list,
//!    say) keep their work. A row that differs is composed again with
//!    everything that hangs from it, and nothing else is: a matrix comes out
//!    of its row and its parent's matrix alone, so the ones that stand are to
//!    the bit what composing everything would give. Byte equality is also the
//!    *right* comparison for a NaN transform: identical bits read as
//!    unchanged, where `std.meta.eql` would report "changed" every frame
//!    forever. When the world cannot say who was written (it was cleared or
//!    restored, or it is another world) every row is compared.
//!
//! `movedSince` passes the answer on: which matrices changed since a
//! `revision`. That is what lets the renderer keep the draws of everything
//! else.
//!
//! **Presented** (`updateWith`, docs/RENDERING.md -> "Smooth motion"): a window
//! host's live frame hands the pass a `smooth_motion.Presentation`, and every
//! entity that moved in the last fixed step is composed from its local
//! transform blended between that step's start and end. The cache then keys
//! on the presentation as well as the world's revision, so a frame between
//! two steps recomputes (the entities in motion, not the world) and a
//! screenshot after it (no presentation) does too.
//!
//! Pure: reads a `World`, writes only its own arrays. No GPU, no session, no
//! frame loop — so it unit-tests against `hierarchy.worldTransform` directly.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const change_stamps = @import("../ecs/change_stamps.zig");
const hierarchy = @import("hierarchy.zig");
const smooth_motion = @import("smooth_motion.zig");
const Transform = @import("../math/transform.zig").Transform;

const World = world_mod.World;
const Entity = world_mod.Entity;
const null_entity = world_mod.null_entity;
const Changes = change_stamps.Changes;
const Mat = math.Mat;
const Vec = math.Vec;
const log = @import("../util/log.zig").scoped(.scene);

// ─── The stateless door ─────────────────────────────────────────────────────

/// The entity's local→world matrix, composed with every ancestor's.
///
/// This is `hierarchy.worldMatrix` under the name every consumer shares, so a
/// call site that later grows into a hot loop can swap to `WorldMatrices`
/// without changing what it means. Costs one `toMat4` for an unparented
/// entity; walks at most `hierarchy.max_depth` ancestors otherwise.
pub fn worldOf(world: *const World, entity: Entity) Mat {
    return hierarchy.worldMatrix(world, entity);
}

/// The entity's world-space `Transform` (its `worldOf`, decomposed).
///
/// The decomposition's one limit is `hierarchy.decompose`'s: a non-uniform
/// parent scale under a rotated child implies shear, which no `Transform` can
/// hold, so the position and the axis directions survive and the shear does
/// not. The engine's own scene format has the same limit.
pub fn transformOf(world: *const World, entity: Entity) Transform {
    return hierarchy.worldTransform(world, entity);
}

/// The entity's world-space position — the cheap question, answered without a
/// decomposition (row 3 of the matrix is the translation).
pub fn positionOf(world: *const World, entity: Entity) Vec {
    return translationOf(worldOf(world, entity));
}

/// Row 3 of an affine row-vector matrix: its translation.
pub fn translationOf(matrix: Mat) Vec {
    return math.vec3(matrix[3][0], matrix[3][1], matrix[3][2]);
}

/// The **local** `Transform` `entity` must hold to sit at `wanted` in world
/// space, given the parent it has right now — the inverse of `transformOf`,
/// and the same round trip `hierarchy.reparentPlan` and `ops.transform`'s
/// world space make.
///
/// This is what a system that works in world space (a physics solver) writes
/// back onto an entity, so the scene file keeps storing locals. An entity with
/// no parent gets `wanted` back untouched — zero cost, byte-identical to not
/// calling this at all, which is why every write-back can route through it.
pub fn localOf(world: *const World, entity: Entity, wanted: Transform) Transform {
    const parent = world.getParent(entity) orelse return wanted;
    return hierarchy.decompose(math.mul(wanted.toMat4(), zm.inverse(hierarchy.worldMatrix(world, parent))));
}

// ─── The cached pass ────────────────────────────────────────────────────────

/// One entity's inputs to the pass, in a layout with **no padding** so a row
/// compares with one `std.mem.eql`.
///
/// `extern` is load-bearing: a plain struct of `math.Vec` fields mixes 4-byte
/// scalars with 16-byte-aligned vectors and therefore has padding, and padding
/// in a struct literal is `undefined` — a byte compare over it would report
/// "changed" on stack garbage and rebuild every frame (the same trap
/// `gpu/world_renderer.zig`'s `TilemapSignature` documents from the other
/// side). Only the lanes `Transform.toMat4` reads are stored, so a snapshot
/// round-trips to a matrix bit-identically.
pub const Input = extern struct {
    position: [3]f32 = .{ 0, 0, 0 },
    rotation: [4]f32 = .{ 0, 0, 0, 1 },
    scale: [3]f32 = .{ 1, 1, 1 },
    /// The parent entity id, or `null_entity`.
    parent: u32 = null_entity,
    /// 1 when the entity was alive at snapshot time, 0 otherwise.
    alive: u32 = 0,
};

comptime {
    // 12 + 16 + 12 + 4 + 4, no padding — the byte-compare rule above.
    std.debug.assert(@sizeOf(Input) == 48);
    std.debug.assert(@alignOf(Input) == 4);
    // `snapshotRows` casts the `Transform` store's raw element bytes to a
    // `*const Transform`; that is only aligned for every element when the
    // element stride is a multiple of the component's alignment, which
    // `ErasedStore`'s `elem_size = @sizeOf(T)` guarantees for this type.
    std.debug.assert(@sizeOf(Transform) % @alignOf(Transform) == 0);
}

/// Where an entity is in the pass: `absent` holds no matrix (never alive, or
/// destroyed), `marked` is to be composed in this update, `on_chain` while its
/// ancestor chain is being walked (which is how a cycle is caught in O(1)
/// rather than by a depth cap), `done` once its matrix is written.
const State = enum(u8) { absent, marked, on_chain, done };

/// Every entity's world matrix for one frame, indexed by entity id.
///
/// Own one per long-lived consumer that needs many answers per frame (today:
/// `gpu/world_renderer.zig`). `update` is idempotent within a frame, so a
/// consumer that is unsure whether someone already ran it can just call it —
/// an unchanged world costs one comparison.
pub const WorldMatrices = struct {
    allocator: std.mem.Allocator,
    /// `matrices.items[id]` is entity `id`'s local→world matrix; only
    /// meaningful where `state[id] == .done`. Every array here covers the
    /// highest id the pass has met, and never shrinks.
    matrices: std.ArrayList(Mat) = .empty,
    /// The row each matrix was composed from.
    inputs: std.ArrayList(Input) = .empty,
    state: std.ArrayList(State) = .empty,
    /// A full look's rows, compared with `inputs` one by one.
    scratch: std.ArrayList(Input) = .empty,
    /// The entities this update composes: whoever's row changed, and
    /// everything that hangs from them.
    work: std.ArrayList(Entity) = .empty,
    /// Ancestor stack for the parent-first walk, so a 5,000-deep chain needs
    /// no recursion and no depth cap.
    chain: std.ArrayList(Entity) = .empty,
    /// Whose rows the last update blended (`smooth_motion`): this one looks at
    /// them again, written or not.
    presented: std.ArrayList(Entity) = .empty,
    /// The `revision` each entity's matrix last changed at (`movedSince`).
    moves: change_stamps.ChangeStamps = .{},
    /// Bumped every time some matrix is recomputed. A consumer that caches
    /// derived work can compare this instead of re-deriving, and ask
    /// `movedSince` whose it was.
    revision: u64 = 0,
    /// How many updates recomputed something, ever — what a test asserts does
    /// **not** move on an unchanged second frame.
    recomputes: u64 = 0,
    /// How many matrices were composed, ever: what a test asserts moves by
    /// one when one leaf does.
    composed: u64 = 0,
    /// How many times `update` looked at what was written, ever: what a test
    /// asserts does not move on a frame nothing wrote to (step 1 of the
    /// generation rule).
    snapshots: u64 = 0,
    /// How many entities those looks asked about one by one, ever: a test
    /// asserts that one that keeps moving is asked about once a frame.
    looked: u64 = 0,
    /// The `World.write_revision` at the last look, or null before the first
    /// (and after `invalidate`).
    seen_revision: ?u64 = null,
    /// The presentation the last look was blended with (null: none).
    seen_presentation: ?smooth_motion.Presentation.Key = null,
    /// One warning per instance for a hierarchy cycle (impossible through
    /// `World.setParent`, which rejects them; guarded anyway because a cycle
    /// would otherwise be an infinite loop rather than a wrong picture).
    warned_cycle: bool = false,

    pub fn init(allocator: std.mem.Allocator) WorldMatrices {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *WorldMatrices) void {
        self.matrices.deinit(self.allocator);
        self.inputs.deinit(self.allocator);
        self.state.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
        self.work.deinit(self.allocator);
        self.chain.deinit(self.allocator);
        self.presented.deinit(self.allocator);
        self.moves.deinit(self.allocator);
        self.* = undefined;
    }

    /// Recompute the world matrices of whatever moved since the last call,
    /// and of whatever hangs from it. Returns whether any was.
    ///
    /// "Moved" is exactly: the entity came alive or was destroyed, its local
    /// `Transform` changed, or its parent did. Adding or removing a
    /// `Transform` counts (the entity's local becomes, or stops being, the
    /// identity), and so does destroying an entity whose id is then recycled.
    pub fn update(self: *WorldMatrices, world: *const World) error{OutOfMemory}!bool {
        return self.updateWith(world, null);
    }

    /// `update`, drawing the frame `presentation` describes: every entity
    /// that moved in the last fixed step composed from its blended local
    /// transform (`smooth_motion.zig`). A different presentation than the
    /// last call's — another alpha, a new step, none at all — is a change
    /// even when the world's revision is not.
    pub fn updateWith(self: *WorldMatrices, world: *const World, presentation: ?smooth_motion.Presentation) error{OutOfMemory}!bool {
        const key: ?smooth_motion.Presentation.Key = if (presentation) |view| view.key() else null;
        // Step 1: nothing wrote to this world since the last look, and the
        // frame is drawn from the same moment of the same step.
        if (self.seen_revision) |seen| {
            if (seen == world.write_revision and std.meta.eql(key, self.seen_presentation)) return false;
        }
        // A look that runs out of memory half way starts over next time.
        errdefer self.invalidate();
        try self.cover(world.idLimit());
        self.work.clearRetainingCapacity();
        const next = self.revision +% 1;
        var changed = false;
        // Step 2: the rows that were written, or every row when the world
        // cannot say which.
        const since = self.seen_revision;
        const selves: Changes = if (since) |seen| world.entityChangesSince(seen) else .all;
        const locals: Changes = if (since) |seen| world.changesSince(Transform, seen) else .all;
        if (selves == .all or locals == .all) {
            const rows = self.scratch.items;
            snapshotRows(world, rows);
            if (presentation) |view| view.apply(rows);
            for (rows, 0..) |row, index| {
                if (try self.take(@intCast(index), row, next)) changed = true;
            }
        } else {
            // Whoever moves in this step is looked at below, once.
            const smooth: []const u8 = if (presentation) |view| view.motion.smooth else &.{};
            for ([_]Changes{ selves, locals }) |changes| {
                if (changes == .none) continue;
                var written = changes.some;
                while (written.next()) |entity| {
                    if (entity < smooth.len and smooth[entity] != 0) continue;
                    if (try self.look(world, presentation, entity, next)) changed = true;
                }
            }
            for (self.presented.items) |entity| {
                if (entity < smooth.len and smooth[entity] != 0) continue;
                if (try self.look(world, presentation, entity, next)) changed = true;
            }
            if (presentation) |view| for (view.motion.moving.items) |entity| {
                if (try self.look(world, presentation, entity, next)) changed = true;
            };
        }
        self.presented.clearRetainingCapacity();
        if (presentation) |view| try self.presented.appendSlice(self.allocator, view.motion.moving.items);
        if (changed) {
            try self.markDescendants(world);
            self.compose(next);
            self.revision = next;
            self.recomputes +%= 1;
        }
        self.snapshots +%= 1;
        self.seen_revision = world.write_revision;
        self.seen_presentation = key;
        return changed;
    }

    /// Drop every cached matrix so the next `update` recomputes from scratch —
    /// what a host calls when it hands the same instance a different `World`
    /// (Stop, a scene load) and does not want to rely on the two worlds' rows
    /// happening to differ.
    pub fn invalidate(self: *WorldMatrices) void {
        @memset(self.inputs.items, .{});
        @memset(self.state.items, .absent);
        self.presented.clearRetainingCapacity();
        self.revision +%= 1;
        self.moves.noteAll(self.revision);
        self.seen_revision = null;
        self.seen_presentation = null;
    }

    /// **The entities whose matrix changed after the pass stood at
    /// `revision`**: moved, by themselves or by something they hang from,
    /// made or destroyed (`covers` tells). `.all` after an `invalidate`. A
    /// consumer keeps the `revision` it last looked at and asks with that; a
    /// presented frame counts, every frame, for whatever is drawn between two
    /// steps.
    pub fn movedSince(self: *const WorldMatrices, revision: u64) Changes {
        return self.moves.since(revision);
    }

    /// Entity `entity`'s local→world matrix, or the identity when it is not
    /// covered (never alive, destroyed, or `update` has not run) — the same
    /// answer the stateless `worldOf` gives for an entity with no transform
    /// and no parent.
    pub fn worldOf(self: *const WorldMatrices, entity: Entity) Mat {
        if (!self.covers(entity)) return math.identity();
        return self.matrices.items[entity];
    }

    /// Entity `entity`'s world-space `Transform` (its `worldOf`, decomposed).
    /// See the module comment for the shear caveat.
    pub fn transformOf(self: *const WorldMatrices, entity: Entity) Transform {
        return hierarchy.decompose(self.worldOf(entity));
    }

    /// Entity `entity`'s world-space position, without a decomposition.
    pub fn positionOf(self: *const WorldMatrices, entity: Entity) Vec {
        return translationOf(self.worldOf(entity));
    }

    /// Whether this pass holds a matrix for `entity`.
    pub fn covers(self: *const WorldMatrices, entity: Entity) bool {
        const index: usize = entity;
        return index < self.state.items.len and self.state.items[index] == .done;
    }

    /// How many entities the pass covers.
    pub fn count(self: *const WorldMatrices) usize {
        var total: usize = 0;
        for (self.state.items) |value| {
            if (value == .done) total += 1;
        }
        return total;
    }

    /// Make every array cover the ids below `limit`, the new ones absent.
    fn cover(self: *WorldMatrices, limit: usize) error{OutOfMemory}!void {
        const covered = self.state.items.len;
        if (limit <= covered) return;
        const more = limit - covered;
        try self.matrices.ensureUnusedCapacity(self.allocator, more);
        try self.inputs.ensureUnusedCapacity(self.allocator, more);
        try self.scratch.ensureUnusedCapacity(self.allocator, more);
        try self.state.ensureUnusedCapacity(self.allocator, more);
        self.matrices.items.len = limit;
        self.scratch.items.len = limit;
        self.inputs.appendNTimesAssumeCapacity(.{}, more);
        self.state.appendNTimesAssumeCapacity(.absent, more);
    }

    /// Take `entity`'s row as the frame draws it. Returns whether it changed.
    fn look(self: *WorldMatrices, world: *const World, presentation: ?smooth_motion.Presentation, entity: Entity, stamp: u64) error{OutOfMemory}!bool {
        self.looked +%= 1;
        const row = rowOf(world, entity);
        return self.take(entity, if (presentation) |view| view.pose(entity, row) else row, stamp);
    }

    /// Keep `row` as `entity`'s when it is not the one its matrix was composed
    /// from, and mark the entity for composing (or let its matrix go). Returns
    /// whether it was another.
    fn take(self: *WorldMatrices, entity: Entity, row: Input, stamp: u64) error{OutOfMemory}!bool {
        // Destroyed at an id past every one the pass has met: nothing here.
        if (entity >= self.inputs.items.len) return false;
        const kept = &self.inputs.items[entity];
        if (std.mem.eql(u8, std.mem.asBytes(kept), std.mem.asBytes(&row))) return false;
        kept.* = row;
        if (row.alive == 0) {
            self.state.items[entity] = .absent;
            self.moves.note(self.allocator, entity, stamp);
            return true;
        }
        try self.work.append(self.allocator, entity);
        self.state.items[entity] = .marked;
        return true;
    }

    /// Everything that hangs from a marked entity is composed with it, once
    /// however many of its ancestors moved. `work` is its own queue.
    fn markDescendants(self: *WorldMatrices, world: *const World) error{OutOfMemory}!void {
        var index: usize = 0;
        while (index < self.work.items.len) : (index += 1) {
            for (world.getChildren(self.work.items[index]) orelse continue) |child| {
                if (self.state.items[child] == .marked) continue;
                self.state.items[child] = .marked;
                try self.work.append(self.allocator, child);
            }
        }
        // A chain is made of marked entities: room for the longest there can be.
        try self.chain.ensureTotalCapacity(self.allocator, self.work.items.len);
    }

    /// Compose every marked entity's matrix, parent-first.
    ///
    /// Each entity walks up to its nearest ancestor whose matrix stands
    /// (pushing the chain), then unwinds writing `local * world(parent)`. An
    /// entity is pushed exactly once across the whole sweep, so the pass is
    /// O(n) in what is marked however the tree is shaped — including one
    /// 5,000-long chain, which is the case a recursive or depth-capped
    /// implementation gets wrong.
    fn compose(self: *WorldMatrices, stamp: u64) void {
        const inputs = self.inputs.items;
        const matrices = self.matrices.items;
        const state = self.state.items;
        for (self.work.items) |entity| {
            if (state[entity] != .marked) continue;
            self.chain.clearRetainingCapacity();
            var cursor = entity;
            while (true) {
                const visited = state[cursor];
                if (visited == .on_chain) {
                    // Unreachable through `World.setParent` (it rejects
                    // cycles); breaking here turns a would-be infinite loop
                    // into one identity-rooted subtree plus a warning.
                    if (!self.warned_cycle) {
                        self.warned_cycle = true;
                        log.warn("entity {d} sits in a parent cycle; its subtree is composed from the scene root", .{cursor});
                    }
                    break;
                }
                if (visited != .marked) break;
                state[cursor] = .on_chain;
                self.chain.appendAssumeCapacity(cursor);
                const parent = inputs[cursor].parent;
                if (!self.isLive(parent)) break;
                cursor = parent;
            }
            while (self.chain.pop()) |node| {
                const parent = inputs[node].parent;
                const base = if (self.isLive(parent) and state[parent] == .done)
                    matrices[parent]
                else
                    math.identity();
                // zmath is row-major over row vectors, so a child's world
                // matrix is `local * parent_world` — left to right
                // (`scene/hierarchy.zig`'s convention note).
                matrices[node] = math.mul(transformOfInput(inputs[node]).toMat4(), base);
                state[node] = .done;
                self.moves.note(self.allocator, node, stamp);
            }
        }
        self.composed +%= self.work.items.len;
    }

    fn isLive(self: *const WorldMatrices, entity: Entity) bool {
        if (entity == null_entity) return false;
        const index: usize = entity;
        if (index >= self.inputs.items.len) return false;
        return self.inputs.items[index].alive != 0;
    }
};

/// **Every entity's row, by entity id**, into `rows` (`rows.len` is at least
/// the id limit): liveness, local transform and parent. The pass's own full
/// look, and the one `smooth_motion.Motion` takes when it has to.
///
/// Three linear sweeps — liveness, then the `Transform` store, then the
/// parent store — instead of the obvious `for (alive) |e| { getComponent;
/// getParent }`, which looks every entity up twice. Both stores hand out their
/// dense arrays through public accessors (`ErasedStore.entities`/`dataAt`,
/// `SparseSet.iter`), so this reads no ECS internals.
pub fn snapshotRows(world: *const World, rows: []Input) void {
    @memset(rows, .{});
    const limit = rows.len;

    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        const slot: usize = entity;
        if (slot < limit) rows[slot].alive = 1;
    }

    if (world.getStore(component_meta.typeId(Transform))) |store| {
        for (store.entities(), 0..) |entity, index| {
            const slot: usize = entity;
            if (slot >= limit) continue;
            // The same cast `World.getComponent` makes: the store's data
            // is 16-byte aligned and every element is `elem_size` apart,
            // which the assert above pins to a multiple of the alignment.
            const local: *const Transform = @ptrCast(@alignCast(store.dataAt(index)));
            setLocal(&rows[slot], local);
        }
    }

    var parents = world.parents.iter();
    while (parents.next()) |entry| {
        const slot: usize = entry.entity;
        if (slot >= limit) continue;
        rows[slot].parent = entry.component.entity;
    }
}

/// One entity's row, as `snapshotRows` has it.
pub fn rowOf(world: *const World, entity: Entity) Input {
    var row = Input{};
    if (!world.isAlive(entity)) return row;
    row.alive = 1;
    if (world.getComponent(entity, Transform)) |local| setLocal(&row, local);
    row.parent = world.getParent(entity) orelse null_entity;
    return row;
}

fn setLocal(row: *Input, local: *const Transform) void {
    row.position = .{ local.position[0], local.position[1], local.position[2] };
    row.rotation = .{ local.rotation[0], local.rotation[1], local.rotation[2], local.rotation[3] };
    row.scale = .{ local.scale[0], local.scale[1], local.scale[2] };
}

/// The snapshot back as a `Transform`. Only the lanes `toMat4` reads were
/// stored, so this rebuilds the exact matrix the local transform would have.
fn transformOfInput(input: Input) Transform {
    return .{
        .position = math.vec3(input.position[0], input.position[1], input.position[2]),
        .rotation = math.vec4(input.rotation[0], input.rotation[1], input.rotation[2], input.rotation[3]),
        .scale = math.vec3(input.scale[0], input.scale[1], input.scale[2]),
    };
}

test {
    _ = @import("world_matrices_tests.zig");
}
