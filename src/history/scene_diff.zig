//! Entity-level diff of two versions of one scene file.
//!
//! "`scenes/main.json` changed, 4 KB → 4.1 KB" is useless to a person deciding
//! whether to keep a fork. What they need is "the Player moved, the Lamp is
//! gone, an Enemy appeared", so `compare` parses both sides with the real scene
//! serializer (`src/scene/serialization.zig`) and diffs the two worlds.
//!
//! Pure: no git, no files. `history.zig` fetches the two texts with
//! `git show <rev>:<path>` and hands them here.
const std = @import("std");

const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const component_meta = @import("../ecs/component_meta.zig");
const serialization = @import("../scene/serialization.zig");
const prefab = @import("../scene/prefab.zig");

const World = world_mod.World;
const Entity = sparse_set.Entity;
const ComponentRegistry = registry_mod.ComponentRegistry;
const ComponentMeta = component_meta.ComponentMeta;
const FieldDescriptor = component_meta.FieldDescriptor;

/// An entity that appeared or disappeared.
pub const EntityRef = struct {
    id: Entity,
    name: []const u8,
};

/// One difference inside an entity.
pub const FieldChange = struct {
    /// Component name, or "" for the entity's own `name` / `parent` / `order`.
    /// `order` is its position among its siblings — its parent's children, or
    /// the scene roots — 1 for the first, reported for an entity that MOVED
    /// among them (`siblingMoves`).
    component: []const u8,
    /// Field name, or "" when the whole component was added or removed.
    field: []const u8,
    /// The value at `a`, JSON-encoded; null when it was not there.
    old: ?[]const u8,
    /// The value at `b`; null when it is not there any more.
    new: ?[]const u8,
};

/// An entity both sides have, with what differs.
pub const EntityChange = struct {
    id: Entity,
    /// The name at `b` (the newer side), falling back to the name at `a`.
    name: []const u8,
    fields: []const FieldChange,
};

/// What changed in one scene file between two revisions.
pub const SceneDiff = struct {
    /// Project-relative path of the scene.
    path: []const u8,
    added: []const EntityRef,
    removed: []const EntityRef,
    changed: []const EntityChange,
    /// Set when a side could not be parsed; the file-level diff still stands.
    note: ?[]const u8,
};

/// Diff two scene documents. Either side may be null (the file was added or
/// removed). Everything is allocated from `allocator`, which is expected to be
/// an arena the caller owns.
pub fn diffScenes(
    allocator: std.mem.Allocator,
    registry: *const ComponentRegistry,
    path: []const u8,
    text_a: ?[]const u8,
    text_b: ?[]const u8,
) error{OutOfMemory}!SceneDiff {
    var world_a = World.init(allocator);
    defer world_a.deinit();
    var world_b = World.init(allocator);
    defer world_b.deinit();

    var note: ?[]const u8 = null;
    const have_a = try loadInto(allocator, &world_a, registry, text_a, &note, "a");
    const have_b = try loadInto(allocator, &world_b, registry, text_b, &note, "b");

    var added: std.ArrayList(EntityRef) = .empty;
    var removed: std.ArrayList(EntityRef) = .empty;
    var changed: std.ArrayList(EntityChange) = .empty;
    var moves: Moves = .empty;
    defer moves.deinit(allocator);
    if (have_a and have_b) try siblingMoves(allocator, &world_a, &world_b, &moves);

    if (have_b) {
        var iterator = world_b.entityIterator();
        while (iterator.next()) |entity| {
            const name = world_b.getName(entity) orelse "";
            if (!have_a or !world_a.isAlive(entity)) {
                try added.append(allocator, .{ .id = entity, .name = try allocator.dupe(u8, name) });
                continue;
            }
            const fields = try diffEntity(allocator, registry, &world_a, &world_b, entity, moves.get(entity));
            if (fields.len > 0) {
                try changed.append(allocator, .{ .id = entity, .name = try allocator.dupe(u8, name), .fields = fields });
            }
        }
    }
    if (have_a) {
        var iterator = world_a.entityIterator();
        while (iterator.next()) |entity| {
            if (have_b and world_b.isAlive(entity)) continue;
            const name = world_a.getName(entity) orelse "";
            try removed.append(allocator, .{ .id = entity, .name = try allocator.dupe(u8, name) });
        }
    }

    return .{
        .path = try allocator.dupe(u8, path),
        .added = try added.toOwnedSlice(allocator),
        .removed = try removed.toOwnedSlice(allocator),
        .changed = try changed.toOwnedSlice(allocator),
        .note = note,
    };
}

/// Load one side; a parse failure is a note on the diff, not a failure of it —
/// a hand-edited scene must not stop the user seeing the rest of the compare.
fn loadInto(
    allocator: std.mem.Allocator,
    world: *World,
    registry: *const ComponentRegistry,
    text: ?[]const u8,
    note: *?[]const u8,
    side: []const u8,
) error{OutOfMemory}!bool {
    const json = text orelse return false;
    const document = std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        note.* = try std.fmt.allocPrint(allocator, "side {s} did not parse as a scene ({s})", .{ side, @errorName(err) });
        return false;
    };
    // A prefab instance needs its prefab file, which
    // is not at hand for an old revision: it is compared as the one entity its
    // entry describes — its name, parent and overrides.
    var diag = serialization.Diag{};
    const today = serialization.sceneOfToday(allocator, document, &diag) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        note.* = try std.fmt.allocPrint(allocator, "side {s} did not parse as a scene ({s})", .{ side, diag.message() });
        return false;
    };
    serialization.worldFromValueDiag(world, registry, try prefab.shallowDocument(allocator, today), &diag) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        note.* = try std.fmt.allocPrint(allocator, "side {s} did not parse as a scene ({s})", .{ side, @errorName(err) });
        return false;
    };
    return true;
}

/// Every difference between one entity's two versions: its name, its parent and
/// each registered component, field by field.
fn diffEntity(
    allocator: std.mem.Allocator,
    registry: *const ComponentRegistry,
    world_a: *const World,
    world_b: *const World,
    entity: Entity,
    moved: ?[2]usize,
) error{OutOfMemory}![]const FieldChange {
    var changes: std.ArrayList(FieldChange) = .empty;

    const name_a = world_a.getName(entity) orelse "";
    const name_b = world_b.getName(entity) orelse "";
    if (!std.mem.eql(u8, name_a, name_b)) {
        try changes.append(allocator, .{
            .component = "",
            .field = "name",
            .old = try allocator.dupe(u8, name_a),
            .new = try allocator.dupe(u8, name_b),
        });
    }
    const parent_a = world_a.getParent(entity);
    const parent_b = world_b.getParent(entity);
    if (parent_a != parent_b) {
        try changes.append(allocator, .{
            .component = "",
            .field = "parent",
            .old = try entityText(allocator, parent_a),
            .new = try entityText(allocator, parent_b),
        });
    }
    if (moved) |positions| {
        try changes.append(allocator, .{
            .component = "",
            .field = "order",
            .old = try std.fmt.allocPrint(allocator, "{d}", .{positions[0]}),
            .new = try std.fmt.allocPrint(allocator, "{d}", .{positions[1]}),
        });
    }

    for (registry.allMetas()) |*meta| {
        const ptr_a = world_a.getComponentByMeta(entity, meta);
        const ptr_b = world_b.getComponentByMeta(entity, meta);
        if (ptr_a == null and ptr_b == null) continue;
        if (ptr_a == null) {
            try changes.append(allocator, .{
                .component = meta.name,
                .field = "",
                .old = null,
                .new = try componentText(allocator, meta, ptr_b.?),
            });
            continue;
        }
        if (ptr_b == null) {
            try changes.append(allocator, .{
                .component = meta.name,
                .field = "",
                .old = try componentText(allocator, meta, ptr_a.?),
                .new = null,
            });
            continue;
        }
        for (meta.fields) |*descriptor| {
            const old = try fieldText(allocator, descriptor, ptr_a.?);
            const new = try fieldText(allocator, descriptor, ptr_b.?);
            if (std.mem.eql(u8, old, new)) {
                allocator.free(old);
                allocator.free(new);
                continue;
            }
            try changes.append(allocator, .{ .component = meta.name, .field = descriptor.name, .old = old, .new = new });
        }
    }
    return changes.toOwnedSlice(allocator);
}

/// One field as the scene file spells it (so the card shows what the file says,
/// not a second opinion about formatting). Caller frees.
fn fieldText(allocator: std.mem.Allocator, descriptor: *const FieldDescriptor, ptr: [*]const u8) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: serialization.Stringify = .{ .writer = &out.writer };
    serialization.writeField(&json, descriptor, ptr) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// A whole component as compact JSON. Caller frees.
fn componentText(allocator: std.mem.Allocator, meta: *const ComponentMeta, ptr: [*]const u8) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: serialization.Stringify = .{ .writer = &out.writer };
    serialization.writeComponent(&json, meta, ptr) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

// ─── Sibling order ──────────────────────────────────────────────────────────

/// The entities that moved among their siblings, with their 1-based position
/// on each side.
const Moves = std.AutoHashMapUnmanaged(Entity, [2]usize);

/// **A reorder is a change** (docs/HISTORY.md → "Compare"). The scene tree's
/// order is in the file (`"children"`, `"roots"`), so dragging Crate_3 to the
/// top of the pile changes the file — and a compare that said "no changes"
/// about it would be wrong.
///
/// Compared per sibling group (the roots, and each parent both sides have),
/// over the siblings both sides share under that same parent: an addition or
/// a removal shifts positions without anybody moving, and a reparent is
/// already a `parent` change. The ones that keep their relative order are the
/// longest run that did (`keptInOrder`); every other one MOVED and gets an
/// `order` change — so one row dragged past five is one change, not six.
fn siblingMoves(allocator: std.mem.Allocator, world_a: *const World, world_b: *const World, moves: *Moves) error{OutOfMemory}!void {
    var roots_a: std.ArrayList(Entity) = .empty;
    defer roots_a.deinit(allocator);
    var roots_b: std.ArrayList(Entity) = .empty;
    defer roots_b.deinit(allocator);
    try world_a.appendRoots(allocator, &roots_a);
    try world_b.appendRoots(allocator, &roots_b);
    try compareSiblings(allocator, world_a, null, roots_a.items, roots_b.items, moves);

    var parents = world_b.entityIterator();
    while (parents.next()) |parent| {
        if (!world_a.isAlive(parent)) continue;
        const children_b = world_b.getChildren(parent) orelse continue;
        const children_a = world_a.getChildren(parent) orelse continue;
        try compareSiblings(allocator, world_a, parent, children_a, children_b, moves);
    }
}

fn compareSiblings(
    allocator: std.mem.Allocator,
    world_a: *const World,
    parent: ?Entity,
    list_a: []const Entity,
    list_b: []const Entity,
    moves: *Moves,
) error{OutOfMemory}!void {
    // The shared siblings, in b's order, with where each sat in a.
    var shared: std.ArrayList(Entity) = .empty;
    defer shared.deinit(allocator);
    var was_at: std.ArrayList(usize) = .empty;
    defer was_at.deinit(allocator);
    for (list_b) |entity| {
        if (!world_a.isAlive(entity) or world_a.getParent(entity) != parent) continue;
        const position = std.mem.indexOfScalar(Entity, list_a, entity) orelse continue;
        try shared.append(allocator, entity);
        try was_at.append(allocator, position);
    }
    if (shared.items.len < 2) return;
    const kept = try keptInOrder(allocator, was_at.items);
    defer allocator.free(kept);
    for (shared.items, was_at.items, kept) |entity, position_a, stayed| {
        if (stayed) continue;
        const position_b = std.mem.indexOfScalar(Entity, list_b, entity).?;
        try moves.put(allocator, entity, .{ position_a + 1, position_b + 1 });
    }
}

/// Which of `positions` belong to one longest strictly increasing run — the
/// siblings that kept their order; the rest are the ones that moved. Patience
/// sorting, O(n log n): a scene can have thousands of roots.
fn keptInOrder(allocator: std.mem.Allocator, positions: []const usize) error{OutOfMemory}![]bool {
    const count = positions.len;
    const kept = try allocator.alloc(bool, count);
    errdefer allocator.free(kept);
    @memset(kept, false);
    // `tails[k]`: index of the smallest tail of an increasing run of length k+1.
    const tails = try allocator.alloc(usize, count);
    defer allocator.free(tails);
    const previous = try allocator.alloc(?usize, count);
    defer allocator.free(previous);
    var length: usize = 0;
    for (positions, 0..) |value, index| {
        var low: usize = 0;
        var high: usize = length;
        while (low < high) {
            const middle = (low + high) / 2;
            if (positions[tails[middle]] < value) low = middle + 1 else high = middle;
        }
        previous[index] = if (low > 0) tails[low - 1] else null;
        tails[low] = index;
        if (low == length) length += 1;
    }
    var walker: ?usize = if (length > 0) tails[length - 1] else null;
    while (walker) |index| {
        kept[index] = true;
        walker = previous[index];
    }
    return kept;
}

fn entityText(allocator: std.mem.Allocator, entity: ?Entity) error{OutOfMemory}![]u8 {
    const value = entity orelse return allocator.dupe(u8, "null");
    return std.fmt.allocPrint(allocator, "{d}", .{value});
}

test {
    _ = @import("scene_diff_tests.zig");
}
