//! `state_digest` — one number that says whether two runs of the same game
//! ended in the same place (docs/TESTING.md → "Determinism").
//!
//! The digest hashes **every entity and every registered component field** of a
//! `World` — but a draw-only one (`FieldDescriptor.presentation`: a crowd's
//! followers, its impostor distance; in a row as in the component itself, and a
//! table of nothing else is left out whole), which changes the picture and no state —
//! and it is **order-independent**: the per-entity hashes are combined
//! with wrapping addition, so a world whose entities were created in a different
//! order (a replay that spawned the same things through a different code path,
//! a scene reloaded from disk) still digests to the same value. Two headless
//! runs that agree frame by frame agree on this number frame by frame.
//!
//! Four rules make it trustworthy:
//!
//! 1. **Fields, never bytes.** Values are read through the component's
//!    `FieldDescriptor`s, so the padding between a `f32` and a 16-byte
//!    `math.Vec` — which is `undefined` in a struct literal, i.e. stack
//!    garbage — never reaches the hash. A byte-wise digest reports "changed" on
//!    two identical worlds; this one does not.
//! 2. **Floats are canonicalised.** `-0.0` hashes as `0.0` and every NaN hashes
//!    as one fixed pattern, so a digest difference always means a real state
//!    difference. (A NaN that appears where a number should be is reported by
//!    the NaN guard, `harness/guards.zig`, not by a silent digest mismatch.)
//! 3. **Names are part of the state.** Renaming an entity changes the digest,
//!    because a test that asserts "the coin is gone" must not pass because the
//!    coin was renamed.
//! 4. **A field newer than a release is state only once it is used**
//!    (`FieldDescriptor.since`): at its default, and a new table with no rows,
//!    it is left out, so a replay recorded before it existed still verifies.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const component_registry = @import("../ecs/component_registry.zig");
const field_access = @import("../ecs/field_access.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

const World = world_mod.World;
const ComponentMeta = component_meta.ComponentMeta;
const ComponentRegistry = component_registry.ComponentRegistry;
const FieldDescriptor = component_meta.FieldDescriptor;
const Entity = sparse_set.Entity;

/// Seed of every per-entity hash (an arbitrary constant; changing it changes
/// every digest, so it is part of the replay header's compatibility surface).
pub const seed: u64 = 0x21_9A_3E_00;

/// The bit pattern every NaN is folded to before hashing.
const nan_pattern: u64 = 0x7ff8_0000_0000_0001;

/// Hash of the whole world: order-independent over entities, exact over every
/// registered component field.
pub fn worldDigest(world: *const World, registry: *const ComponentRegistry) u64 {
    var total: u64 = 0;
    var entities = world.entityIterator();
    while (entities.next()) |entity| {
        total +%= entityDigest(world, registry, entity);
    }
    // Fold the entity count in so an empty world and a world of two entities
    // whose hashes happen to cancel cannot collide.
    var final: std.hash.Wyhash = .init(seed);
    final.update(std.mem.asBytes(&total));
    const count: u64 = world.entityCount();
    final.update(std.mem.asBytes(&count));
    return final.final();
}

/// Hash of one entity: its id, name, parent and every component it carries.
/// Components are folded in commutatively too, because the store order is an
/// implementation detail of the ECS, not part of the game's state.
pub fn entityDigest(world: *const World, registry: *const ComponentRegistry, entity: Entity) u64 {
    return entityHash(world, registry, entity, .state);
}

/// `entityDigest` with the draw-only fields in it and the entity numbers left
/// out, so a scene read again from its file hashes as it did. For what asks
/// "which entities changed" (`ops/checkpoint_pictures.zig`), never for state.
pub fn entityLook(world: *const World, registry: *const ComponentRegistry, entity: Entity) u64 {
    return entityHash(world, registry, entity, .look);
}

/// Which fields a hash reads: the state alone, or everything that is drawn.
const Reading = enum { state, look };

fn entityHash(world: *const World, registry: *const ComponentRegistry, entity: Entity, reading: Reading) u64 {
    var head: std.hash.Wyhash = .init(seed);
    if (reading == .state) head.update(std.mem.asBytes(&entity));
    head.update(world.getName(entity) orelse "");
    switch (reading) {
        .state => {
            const parent: u64 = if (world.getParent(entity)) |value| value else std.math.maxInt(u64);
            head.update(std.mem.asBytes(&parent));
        },
        // A reload numbers the entities anew: by name, one that did not change still reads as itself.
        .look => if (world.getParent(entity)) |value| head.update(world.getName(value) orelse ""),
    }

    var components: u64 = 0;
    if (world.fur_edits.by_entity.getPtr(entity)) |patch| components +%= patch.digest();
    for (registry.allMetas()) |*meta| {
        const ptr = world.getComponentByMeta(entity, meta) orelse continue;
        components +%= componentHash(meta, ptr, reading);
    }
    var final: std.hash.Wyhash = .init(head.final());
    final.update(std.mem.asBytes(&components));
    return final.final();
}

/// Hash of one component instance: its name, every descriptor's value, and
/// every row of its row tables (`Reactions`, `Variables`) in order — the rows
/// ARE state, so two runs that disagree on a variable disagree on the digest.
pub fn componentDigest(meta: *const ComponentMeta, ptr: [*]const u8) u64 {
    return componentHash(meta, ptr, .state);
}

fn componentHash(meta: *const ComponentMeta, ptr: [*]const u8, reading: Reading) u64 {
    var hasher: std.hash.Wyhash = .init(seed);
    hasher.update(meta.name);
    for (meta.fields) |*descriptor| {
        // A draw-only field (`FieldDescriptor.presentation`) is not state:
        // two machines that draw a crowd differently still agree.
        if (descriptor.presentation and reading == .state) continue;
        // A field a later release added says nothing until it is used, so a
        // replay an older zigame recorded still verifies.
        if (descriptor.since.len != 0) if (meta.default_bytes) |defaults| {
            if (field_access.atDefault(descriptor, ptr, defaults.ptr)) continue;
        };
        hashField(&hasher, descriptor, ptr);
    }
    for (meta.rows) |*table| {
        if (table.since.len != 0 and field_access.rowCount(ptr, table) == 0) continue;
        const has_state = for (table.fields) |*descriptor| {
            if (!descriptor.presentation) break true;
        } else false;
        if (!has_state and reading == .state) continue;
        hasher.update(table.name);
        // Eight bytes on every target: a `usize` is four on wasm32, and the
        // browser build hashed an identical world to another number.
        const count: u64 = field_access.rowCount(ptr, table);
        hasher.update(std.mem.asBytes(&count));
        for (0..@as(usize, @intCast(count))) |index| {
            const row = field_access.rowPtr(ptr, table, index);
            for (table.fields) |*descriptor| {
                if (descriptor.presentation and reading == .state) continue;
                if (descriptor.since.len != 0 and table.default_row.len == table.stride and
                    field_access.atDefault(descriptor, row, table.default_row.ptr)) continue;
                hashField(&hasher, descriptor, row);
            }
        }
    }
    return hasher.final();
}

fn hashField(hasher: *std.hash.Wyhash, descriptor: *const FieldDescriptor, ptr: [*]const u8) void {
    hasher.update(descriptor.name);
    switch (descriptor.field_type) {
        .float => hashFloat(hasher, field_access.readFloat(ptr, descriptor)),
        .int => {
            const value = field_access.readInt(ptr, descriptor);
            hasher.update(std.mem.asBytes(&value));
        },
        .bool => {
            const value: u8 = @intFromBool(field_access.readBool(ptr, descriptor));
            hasher.update(std.mem.asBytes(&value));
        },
        .vec2, .vec3, .vec4, .color => {
            const lanes = field_access.readLanes(ptr, descriptor);
            for (lanes[0..descriptor.field_type.lanes()]) |lane| hashFloat(hasher, lane);
        },
        .string => hasher.update(field_access.readString(ptr, descriptor)),
        .enum_field => {
            const index: u64 = field_access.readEnumIndex(ptr, descriptor) orelse std.math.maxInt(u64);
            hasher.update(std.mem.asBytes(&index));
        },
        .entity => {
            const value = field_access.readEntity(ptr, descriptor);
            hasher.update(std.mem.asBytes(&value));
        },
    }
}

/// Fold a float into the hash after canonicalising `-0.0` and every NaN, so the
/// digest only ever differs when the state really does.
fn hashFloat(hasher: *std.hash.Wyhash, value: anytype) void {
    const wide: f64 = value;
    const bits: u64 = if (std.math.isNan(wide))
        nan_pattern
    else if (wide == 0)
        0
    else
        @bitCast(wide);
    hasher.update(std.mem.asBytes(&bits));
}

/// The digest as the 16-character lower-case hex the CLI, the replay header and
/// the MCP tools print. Writes into `buffer` and returns the used slice.
pub fn format(buffer: *[16]u8, value: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "{x:0>16}", .{value}) catch unreachable;
}

test {
    _ = @import("digest_tests.zig");
}
