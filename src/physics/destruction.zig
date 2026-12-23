//! **Destruction** (docs/PHYSICS.md → "Destruction"): a `Breakable` whose
//! contact impulse reaches its threshold is swapped for the pieces of its
//! pre-fractured glTF, each a dynamic convex body drawing one node of the
//! file, carrying the intact body's velocity and a share of the hit.
//!
//! Engine-free: the pieces are ordinary entities (`Transform`, `MeshRenderer`,
//! `RigidBody`, `Collider`, a `Lifetime` when they despawn), so the next
//! `sync` builds their bodies in either engine — and the kit has them made
//! right away (`PhysicsWorld.exchange`), so they have bodies and velocities
//! before the next step. The
//! piece layouts (a node's name and bounds) are read once per file through
//! `gltf.loadFile`, with the file's import settings applied, and kept until
//! the file or its sidecar changes (`State.invalidate`), like the mesh cache.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const physics_world = @import("world.zig");
const types = @import("types.zig");
const gltf = @import("../assets/gltf.zig");
const asset_path = @import("../assets/asset_path.zig");
const import_settings = @import("../assets/import_settings.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const Transform = @import("../math/transform.zig").Transform;

const World = world_mod.World;
const PhysicsWorld = physics_world.PhysicsWorld;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Breakable = components.Breakable;
const log = @import("../util/log.zig").scoped(.physics);

/// Most pieces one file may hold.
pub const max_pieces: usize = 64;

/// One piece of a fractured file: the node it draws and its bounds.
pub const Piece = struct {
    name: [64]u8 = @splat(0),
    name_len: u8 = 0,
    /// The centre of its bounds in the file's space.
    centre: [3]f32 = .{ 0, 0, 0 },
    /// Half-extents of its bounds.
    half: [3]f32 = .{ 0.1, 0.1, 0.1 },

    /// The glTF node's name (what `#` names in a mesh path).
    pub fn getName(self: *const Piece) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// A file's pieces; `pieces` is empty when the file could not be read.
pub const Layout = struct {
    pieces: []Piece,
};

/// A piece waiting for its body (made at the end of the break) to be given the
/// velocity it inherits.
const Pending = struct {
    entity: Entity,
    velocity: math.Vec,
};

/// Destruction's state for one host: the layouts read so far and the
/// pieces whose velocity is still to be handed over.
pub const State = struct {
    allocator: std.mem.Allocator,
    /// By `pieces` spec (the key is owned).
    layouts: std.StringHashMapUnmanaged(Layout) = .empty,
    pending: std.ArrayList(Pending) = .empty,

    /// Nothing read, nothing pending.
    pub fn init(allocator: std.mem.Allocator) State {
        return .{ .allocator = allocator };
    }

    /// Free every layout read.
    pub fn deinit(self: *State) void {
        var entries = self.layouts.iterator();
        while (entries.next()) |entry| {
            self.allocator.free(entry.value_ptr.pieces);
            self.allocator.free(entry.key_ptr.*);
        }
        self.layouts.deinit(self.allocator);
        self.pending.deinit(self.allocator);
    }

    /// Forget what was read from the file `path` names, a failure to read it
    /// included, so the next break reads it again. A sidecar path
    /// (`wall.glb.import.json`) drops the file it describes.
    pub fn invalidate(self: *State, path: []const u8) void {
        const described = import_settings.assetOfSidecar(path) orelse path;
        var target_buffer: [asset_path.max_path_len]u8 = undefined;
        const target = asset_path.normalize(&target_buffer, described) orelse return;
        // Two spellings of one path are two keys: look again after each drop,
        // a removal moves the table under its iterator.
        while (self.layoutKeyOf(target)) |key| {
            const dropped = self.layouts.fetchRemove(key).?;
            self.allocator.free(dropped.value.pieces);
            self.allocator.free(dropped.key);
        }
    }

    fn layoutKeyOf(self: *const State, target: []const u8) ?[]const u8 {
        var keys = self.layouts.keyIterator();
        while (keys.next()) |key| {
            var buffer: [asset_path.max_path_len]u8 = undefined;
            const file = asset_path.normalize(&buffer, key.*) orelse continue;
            if (std.mem.eql(u8, file, target)) return key.*;
        }
        return null;
    }

    /// Stop and a scene load: nothing waits; the layouts (content) stay.
    pub fn reset(self: *State) void {
        self.pending.clearRetainingCapacity();
    }
};

/// Every hit of this step that shatters something. `root` is the project
/// folder the pieces file lives under.
pub fn tick(state: *State, simulation: *PhysicsWorld, world: *World, root: []const u8) void {
    // Copy the hits first: shattering makes and drops bodies, and a backend's
    // event list is its own to keep or clear.
    var hits: [32]types.CollisionEvent = undefined;
    var count: usize = 0;
    for (simulation.events()) |event| {
        if (!event.began or event.impulse <= 0) continue;
        if (!wouldBreak(world, event.a, event.impulse) and !wouldBreak(world, event.b, event.impulse)) continue;
        if (count == hits.len) break;
        hits[count] = event;
        count += 1;
    }
    for (hits[0..count]) |event| {
        if (wouldBreak(world, event.a, event.impulse)) {
            // The hit came from b: the pieces fly the way b was going.
            _ = shatter(state, simulation, world, root, event.a, event.impulse, -event.normal) catch {};
        }
        if (wouldBreak(world, event.b, event.impulse)) {
            _ = shatter(state, simulation, world, root, event.b, event.impulse, event.normal) catch {};
        }
    }
}

fn wouldBreak(world: *const World, entity: Entity, impulse: f32) bool {
    const breakable = world.getComponent(entity, Breakable) orelse return false;
    return !breakable.broken and impulse >= breakable.threshold;
}

/// Why `shatter` made nothing: no `Breakable`, broken already, or no memory.
pub const BreakError = error{ NotBreakable, AlreadyBroken, OutOfMemory };

/// **Shatter `entity` now**, whatever hit it (the `break_now` op passes a
/// zero impulse and no direction). Answers how many pieces it made; 0 when
/// the file has none to make (the body and mesh still go). With no
/// `simulation` it is an edit to a stopped scene: the pieces are rubble for
/// good (no `Lifetime`) and the entity stops being a `Breakable`.
pub fn shatter(
    state: *State,
    simulation: ?*PhysicsWorld,
    world: *World,
    root: []const u8,
    entity: Entity,
    impulse: f32,
    direction: math.Vec,
) BreakError!u32 {
    const breakable = world.getComponentMut(entity, Breakable) orelse return error.NotBreakable;
    if (breakable.broken) return error.AlreadyBroken;
    const settings = breakable.*;
    breakable.broken = true;
    breakable.impulse = impulse;
    // Nothing waits after a break that ran out of memory half way.
    defer state.pending.clearRetainingCapacity();

    const transform = world_matrices.transformOf(world, entity);
    // No simulation (a stopped scene edited by `break_now`): the pieces are
    // laid down at rest and the next Play builds their bodies.
    const velocity = if (simulation) |live| live.getVelocity(entity) orelse math.vec3_zero else math.vec3_zero;
    var material: [128]u8 = @splat(0);
    var material_len: usize = 0;
    if (world.getComponent(entity, components.MeshRenderer)) |renderer| {
        const name = renderer.getMaterial();
        material_len = @min(name.len, material.len - 1);
        @memcpy(material[0..material_len], name[0..material_len]);
    }
    const scaled = @abs(transform.scale[0] - 1) > 1.0e-4 or @abs(transform.scale[1] - 1) > 1.0e-4 or @abs(transform.scale[2] - 1) > 1.0e-4;

    // The intact thing goes: no body, no mesh, the entity stays for its
    // reactions and its scripts.
    world.removeComponent(entity, components.RigidBody);
    world.removeComponent(entity, components.Collider);
    world.removeComponent(entity, components.MeshRenderer);

    const layout = layoutFor(state, root, settings.getPieces());
    const pieces = layout.pieces;
    if (pieces.len == 0) {
        log.warn("entity {d}: broke, but \"{s}\" has no pieces to make", .{ entity, settings.getPieces() });
        if (simulation) |live| try live.exchange(world, entity, &.{}) else world.removeComponent(entity, Breakable);
        return 0;
    }

    // Where the pieces fly: the hit's direction, scattered, shared out.
    const scatter_speed = if (impulse > 0) impulse * settings.scatter / (@as(f32, @floatFromInt(pieces.len)) * @max(settings.piece_mass, 0.001)) else 0;
    const two_d = if (simulation) |live| live.engine() == .two_d else false;
    var made: u32 = 0;
    for (pieces) |piece| {
        var name_buffer: [96]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buffer, "{s} {s}", .{ world.getName(entity) orelse "Piece", piece.getName() }) catch piece.getName();
        const fragment = world.createNamedEntity(name) catch return error.OutOfMemory;
        world.setComponent(fragment, Transform, .{ .position = transform.position, .rotation = transform.rotation, .scale = transform.scale }) catch return error.OutOfMemory;
        var spec_buffer: [128]u8 = undefined;
        const spec = std.fmt.bufPrint(&spec_buffer, "{s}#{s}", .{ settings.getPieces(), piece.getName() }) catch settings.getPieces();
        var renderer = components.MeshRenderer{};
        renderer.setMesh(spec);
        renderer.setMaterial(material[0..material_len]);
        world.setComponent(fragment, components.MeshRenderer, renderer) catch return error.OutOfMemory;
        world.setComponent(fragment, components.RigidBody, .{ .mass = settings.piece_mass, .friction = 0.6, .restitution = 0.1 }) catch return error.OutOfMemory;
        var collider = components.Collider{
            .shape = .convex,
            .size = math.vec3(piece.half[0], piece.half[1], piece.half[2]),
            .scaled = scaled,
        };
        // A 2D world builds a box from `size`: put it where the piece is.
        // In 3D the hull is read from the file, already in its place.
        if (two_d) collider.offset = math.vec3(piece.centre[0], piece.centre[1], piece.centre[2]);
        const spec_len = @min(spec.len, collider.mesh.len - 1);
        @memcpy(collider.mesh[0..spec_len], spec[0..spec_len]);
        collider.mesh[spec_len] = 0;
        collider.mesh_len = @intCast(spec_len);
        world.setComponent(fragment, components.Collider, collider) catch return error.OutOfMemory;
        // Pieces laid down in an edit (no simulation) are the scene's rubble
        // for good; only a game's pieces go after `despawn_after`.
        if (settings.despawn_after > 0 and simulation != null) {
            world.setComponent(fragment, components.Lifetime, .{ .seconds = settings.despawn_after }) catch return error.OutOfMemory;
        }
        // Outward from the middle, a little, on top of the hit's push.
        const outward = math.rotate(transform.rotation, math.vec3(piece.centre[0], piece.centre[1], piece.centre[2]));
        const spread = normalizeOr(outward, math.vec3_zero) * math.splat(scatter_speed * 0.25);
        const push = normalizeOr(direction, math.vec3_zero) * math.splat(scatter_speed);
        try state.pending.append(state.allocator, .{ .entity = fragment, .velocity = velocity + push + spread });
        made += 1;
    }
    log.info("entity {d}: broke into {d} piece(s) at {d:.1} N s", .{ entity, made, impulse });

    // Bodies now, so the pieces move from the next step.
    if (simulation) |live| {
        var fragments: [max_pieces]Entity = undefined;
        for (fragments[0..made], state.pending.items) |*fragment, pending| fragment.* = pending.entity;
        try live.exchange(world, entity, fragments[0..made]);
        for (state.pending.items) |pending| _ = live.setVelocity(pending.entity, pending.velocity);
    } else {
        // An edit made rubble of it for good: it is no longer a Breakable.
        // `broken` is not saved, so one left here would shatter into a
        // second set of pieces once the scene was saved and opened again.
        world.removeComponent(entity, Breakable);
    }
    return made;
}

/// The pieces of `spec`, read on first use and kept.
fn layoutFor(state: *State, root: []const u8, spec: []const u8) Layout {
    if (state.layouts.get(spec)) |layout| return layout;
    const layout: Layout = if (readLayout(state.allocator, root, spec)) |pieces| .{ .pieces = pieces } else |err| blk: {
        log.warn("\"{s}\": no pieces ({s})", .{ spec, @errorName(err) });
        break :blk .{ .pieces = &.{} };
    };
    const key = state.allocator.dupe(u8, spec) catch return layout;
    state.layouts.put(state.allocator, key, layout) catch {
        state.allocator.free(key);
    };
    return layout;
}

fn readLayout(allocator: std.mem.Allocator, root: []const u8, spec: []const u8) ![]Piece {
    if (spec.len == 0) return error.NoFile;
    const path = (try asset_path.joinUnder(allocator, root, spec)) orelse return error.PathEscapesProject;
    defer allocator.free(path);
    var diag = gltf.Diag{};
    var model = try gltf.loadFile(allocator, path, &diag);
    defer model.deinit();
    // The file's own import sidecar, as the renderer and the mesh cache apply
    // it: a piece is measured the size, and on the axes, it is drawn.
    const settings = import_settings.readAbsolute(allocator, path);
    const nodes = model.primitives.len;
    try model.applyImport(settings.modelImport());
    if (model.primitives.len < nodes) {
        log.warn("\"{s}\": its import settings merge its meshes into one, so it breaks as one piece; set \"merge\" to false to break it into its nodes", .{spec});
    }

    var pieces: std.ArrayList(Piece) = .empty;
    errdefer pieces.deinit(allocator);
    for (model.primitives) |*primitive| {
        if (primitive.skin != null) continue;
        var known = false;
        for (pieces.items) |piece| {
            if (std.mem.eql(u8, piece.getName(), primitive.name)) known = true;
        }
        if (known) continue;
        if (pieces.items.len == max_pieces) break;
        const bounds = model.boundsNamed(primitive.name) orelse continue;
        var piece = Piece{};
        const length = @min(primitive.name.len, piece.name.len - 1);
        @memcpy(piece.name[0..length], primitive.name[0..length]);
        piece.name_len = @intCast(length);
        const extent = bounds.extent();
        piece.centre = .{ bounds.min[0] + extent[0] * 0.5, bounds.min[1] + extent[1] * 0.5, bounds.min[2] + extent[2] * 0.5 };
        piece.half = .{ @max(extent[0] * 0.5, 0.005), @max(extent[1] * 0.5, 0.005), @max(extent[2] * 0.5, 0.005) };
        try pieces.append(allocator, piece);
    }
    return pieces.toOwnedSlice(allocator);
}

fn normalizeOr(value: math.Vec, fallback: math.Vec) math.Vec {
    const size = @sqrt(value[0] * value[0] + value[1] * value[1] + value[2] * value[2]);
    if (!(size > 1.0e-6)) return fallback;
    return value * math.splat(1 / size);
}

test {
    _ = @import("destruction_tests.zig");
}
