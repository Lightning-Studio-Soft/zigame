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
//! 1. **`WorldMatrices`** — the cached pass. `update(world)` walks every alive
//!    entity **parent-first** and fills a flat array indexed by entity id, so
//!    `worldOf(entity)` is an array read. Use it where one frame asks many
//!    times (the renderer: instances, lights, sprites, tilemaps, particles,
//!    shadow casters, the camera).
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
//! 2. **The snapshot, when something wrote.** A write is not necessarily a
//!    move — a name, a script's health, a mutable pointer asked for and not
//!    used — so `update` then snapshots each entity's local transform plus its
//!    parent id into a padding-free `extern struct` array and compares the
//!    whole array against the previous one with a single `std.mem.eql`. Equal
//!    means nothing that could move anything moved, so no matrix is
//!    recomputed and `revision` does not change; consumers keyed on `revision`
//!    (a tilemap's built cell list, say) keep their work. Unequal recomputes
//!    everything and bumps `revision`. Byte equality is also the *right*
//!    comparison for a NaN transform: identical bits read as unchanged, where
//!    `std.meta.eql` would report "changed" every frame forever.
//!
//! Measured at 5,000 entities (500 parents of 9), Debug, on the owner's
//! machine: an unwritten frame cost 1.5 ms (the snapshot + `memcmp` step 1
//! now skips) and costs one compare; a written-but-unmoved frame still costs
//! the snapshot; a moved one the snapshot plus the recompute (2.8 ms). The
//! arrays are sized by `World.idLimit()`, O(1), not a scan of the liveness
//! array.
//!
//! **Presented** (`updateWith`, docs/RENDERING.md -> "Smooth motion"): a window
//! host's live frame hands the pass a `smooth_motion.Presentation`, and every
//! entity that moved in the last fixed step is composed from its local
//! transform blended between that step's start and end. The cache then keys
//! on the presentation as well as the world's revision, so a frame between
//! two steps recomputes and a screenshot after it (no presentation) does too.
//!
//! Pure: reads a `World`, writes only its own arrays. No GPU, no session, no
//! frame loop — so it unit-tests against `hierarchy.worldTransform` directly.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const hierarchy = @import("hierarchy.zig");
const smooth_motion = @import("smooth_motion.zig");
const Transform = @import("../math/transform.zig").Transform;

const World = world_mod.World;
const Entity = world_mod.Entity;
const null_entity = world_mod.null_entity;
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

/// One entity's inputs to the pass, in a layout with **no padding** so the
/// whole array compares with one `std.mem.eql`.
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
    // 12 + 16 + 12 + 4 + 4, no padding — the single-`memcmp` rule above.
    std.debug.assert(@sizeOf(Input) == 48);
    std.debug.assert(@alignOf(Input) == 4);
    // `snapshot` casts the `Transform` store's raw element bytes to a
    // `*const Transform`; that is only aligned for every element when the
    // element stride is a multiple of the component's alignment, which
    // `ErasedStore`'s `elem_size = @sizeOf(T)` guarantees for this type.
    std.debug.assert(@sizeOf(Transform) % @alignOf(Transform) == 0);
}

/// Where an entity is in this recompute: `todo` before it is reached, `on_chain`
/// while its ancestor chain is being walked (which is how a cycle is caught in
/// O(1) rather than by a depth cap), `done` once its matrix is written.
const State = enum(u8) { todo, on_chain, done };

/// Every entity's world matrix for one frame, indexed by entity id.
///
/// Own one per long-lived consumer that needs many answers per frame (today:
/// `gpu/world_renderer.zig`). `update` is idempotent within a frame, so a
/// consumer that is unsure whether someone already ran it can just call it —
/// an unchanged world costs one comparison.
pub const WorldMatrices = struct {
    allocator: std.mem.Allocator,
    /// `matrices[id]` is entity `id`'s local→world matrix; only meaningful
    /// where `state[id] == .done`.
    matrices: []Mat = &.{},
    /// Last computed snapshot (`update` swaps this with `scratch`).
    inputs: []Input = &.{},
    /// This frame's snapshot, filled before the comparison.
    scratch: []Input = &.{},
    state: []State = &.{},
    /// Ancestor stack for the parent-first walk; sized to the id space, so a
    /// 5,000-deep chain needs no recursion and no depth cap.
    chain: []Entity = &.{},
    /// Bumped every time the matrices are recomputed. A consumer that caches
    /// derived work can compare this instead of re-deriving.
    revision: u64 = 0,
    /// How many full recomputes have happened, ever — what a test asserts does
    /// **not** move on an unchanged second frame.
    recomputes: u64 = 0,
    /// How many snapshots `update` has taken, ever: what a test asserts does
    /// not move on a frame nothing wrote to (step 1 of the generation rule).
    snapshots: u64 = 0,
    /// The `World.write_revision` the last snapshot was taken at, or null
    /// before the first (and after `invalidate`).
    seen_revision: ?u64 = null,
    /// The presentation the last snapshot was blended with (null: none).
    seen_presentation: ?smooth_motion.Presentation.Key = null,
    /// One warning per instance for a hierarchy cycle (impossible through
    /// `World.setParent`, which rejects them; guarded anyway because a cycle
    /// would otherwise be an infinite loop rather than a wrong picture).
    warned_cycle: bool = false,

    pub fn init(allocator: std.mem.Allocator) WorldMatrices {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *WorldMatrices) void {
        self.allocator.free(self.matrices);
        self.allocator.free(self.inputs);
        self.allocator.free(self.scratch);
        self.allocator.free(self.state);
        self.allocator.free(self.chain);
        self.* = undefined;
    }

    /// Recompute every world matrix if anything that feeds one changed since
    /// the last call. Returns whether it recomputed.
    ///
    /// "Anything that feeds one" is exactly: which entities are alive, each
    /// one's local `Transform`, and each one's parent. Adding or removing a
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
        // Step 1: nothing wrote to this world since the last snapshot, and
        // the frame is drawn from the same moment of the same step.
        if (self.seen_revision) |seen| {
            if (seen == world.write_revision and std.meta.eql(key, self.seen_presentation)) return false;
        }
        const limit = world.idLimit();
        var changed = self.inputs.len != limit;
        if (changed) try self.resize(limit);

        self.snapshot(world, limit);
        if (presentation) |view| view.apply(self.scratch[0..limit]);
        self.snapshots +%= 1;
        self.seen_revision = world.write_revision;
        self.seen_presentation = key;
        if (!changed) {
            changed = !std.mem.eql(u8, std.mem.sliceAsBytes(self.inputs), std.mem.sliceAsBytes(self.scratch));
        }
        if (!changed) return false;

        const previous = self.inputs;
        self.inputs = self.scratch;
        self.scratch = previous;
        self.compose(limit);
        self.revision +%= 1;
        self.recomputes +%= 1;
        return true;
    }

    /// Drop every cached matrix so the next `update` recomputes from scratch —
    /// what a host calls when it hands the same instance a different `World`
    /// (Stop, a scene load) and does not want to rely on the two snapshots
    /// happening to differ.
    pub fn invalidate(self: *WorldMatrices) void {
        @memset(self.inputs, .{ .alive = 0, .parent = null_entity });
        @memset(self.state, .todo);
        self.seen_revision = null;
        self.seen_presentation = null;
    }

    /// Entity `entity`'s local→world matrix, or the identity when it is not
    /// covered (never alive, destroyed, or `update` has not run) — the same
    /// answer the stateless `worldOf` gives for an entity with no transform
    /// and no parent.
    pub fn worldOf(self: *const WorldMatrices, entity: Entity) Mat {
        if (!self.covers(entity)) return math.identity();
        return self.matrices[entity];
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
        return index < self.matrices.len and self.state[index] == .done;
    }

    /// How many entities the last recompute covered.
    pub fn count(self: *const WorldMatrices) usize {
        var total: usize = 0;
        for (self.state) |value| {
            if (value == .done) total += 1;
        }
        return total;
    }

    /// Fill `scratch` with this frame's inputs.
    ///
    /// Three linear sweeps — liveness, then the `Transform` store, then the
    /// parent store — instead of the obvious `for (alive) |e| { getComponent;
    /// getParent }`, because those two calls are a hash lookup each and this
    /// pass runs on every entity every frame: at 5,000 entities the
    /// per-entity-lookup version cost 4.5 ms of an unchanged Debug frame and
    /// 6.0 ms of a changed one, against 1.5 / 2.8 ms for the sweeps below.
    /// Both stores hand out their dense
    /// arrays through public accessors (`ErasedStore.entities`/`dataAt`,
    /// `SparseSet.iter`), so this reads no ECS internals.
    fn snapshot(self: *WorldMatrices, world: *const World, limit: usize) void {
        snapshotRows(world, self.scratch[0..limit]);
    }

    fn resize(self: *WorldMatrices, limit: usize) error{OutOfMemory}!void {
        self.matrices = try self.allocator.realloc(self.matrices, limit);
        self.inputs = try self.allocator.realloc(self.inputs, limit);
        self.scratch = try self.allocator.realloc(self.scratch, limit);
        self.state = try self.allocator.realloc(self.state, limit);
        self.chain = try self.allocator.realloc(self.chain, limit);
    }

    /// Fill `matrices` parent-first.
    ///
    /// Each entity walks up to its nearest already-composed ancestor (pushing
    /// the chain), then unwinds writing `local * world(parent)`. Every entity
    /// is pushed exactly once across the whole sweep, so the pass is O(n) in
    /// the id space however the tree is shaped — including one 5,000-long
    /// chain, which is the case a recursive or depth-capped implementation
    /// gets wrong.
    fn compose(self: *WorldMatrices, limit: usize) void {
        @memset(self.state, .todo);
        for (0..limit) |raw| {
            if (self.inputs[raw].alive == 0 or self.state[raw] != .todo) continue;
            var depth: usize = 0;
            var cursor: Entity = @intCast(raw);
            while (true) {
                const visited = self.state[cursor];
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
                if (visited == .done) break;
                self.state[cursor] = .on_chain;
                self.chain[depth] = cursor;
                depth += 1;
                const parent = self.inputs[cursor].parent;
                if (!self.isLiveIndex(parent, limit)) break;
                cursor = parent;
            }
            while (depth > 0) {
                depth -= 1;
                const node = self.chain[depth];
                const parent = self.inputs[node].parent;
                const base = if (self.isLiveIndex(parent, limit) and self.state[parent] == .done)
                    self.matrices[parent]
                else
                    math.identity();
                // zmath is row-major over row vectors, so a child's world
                // matrix is `local * parent_world` — left to right
                // (`scene/hierarchy.zig`'s convention note).
                self.matrices[node] = math.mul(transformOfInput(self.inputs[node]).toMat4(), base);
                self.state[node] = .done;
            }
        }
    }

    fn isLiveIndex(self: *const WorldMatrices, entity: Entity, limit: usize) bool {
        if (entity == null_entity) return false;
        const index: usize = entity;
        if (index >= limit) return false;
        return self.inputs[index].alive != 0;
    }
};

/// **Every entity's row, by entity id**, into `rows` (`rows.len` is the id
/// limit): liveness, local transform and parent. The pass's own snapshot, and
/// the one `smooth_motion.Motion` takes at each step's start and end.
///
/// Three linear sweeps — liveness, then the `Transform` store, then the
/// parent store — rather than a lookup per entity (see `snapshot`).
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
            const row = &rows[slot];
            row.position = .{ local.position[0], local.position[1], local.position[2] };
            row.rotation = .{ local.rotation[0], local.rotation[1], local.rotation[2], local.rotation[3] };
            row.scale = .{ local.scale[0], local.scale[1], local.scale[2] };
        }
    }

    var parents = world.parents.iter();
    while (parents.next()) |entry| {
        const slot: usize = entry.entity;
        if (slot >= limit) continue;
        rows[slot].parent = entry.component.entity;
    }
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
