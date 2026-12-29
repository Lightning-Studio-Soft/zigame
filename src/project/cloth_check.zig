//! `zigame check` for clothes over each other (docs/CLOTH.md → "Layers"). Two
//! cloths are kept apart by the mean of their `thickness`, and a push that is
//! wide beside the mesh folds triangles over instead of moving them: the layers
//! tear and never come to rest. Nothing in the scene says so until it plays, and
//! each cloth alone is fine, so each one whose mesh is too fine is named here,
//! with the numbers that would do.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const project_mod = @import("project.zig");
const asset_path = @import("../assets/asset_path.zig");
const garment = @import("../cloth/garment.zig");
const math3 = @import("../cloth/math3.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const behaviour = @import("behaviour.zig");
const layer_check = @import("layer_check.zig");

const Allocator = std.mem.Allocator;
const Project = project_mod.Project;
const World = world_mod.World;
const Cloth = components.Cloth;

/// How far apart a mesh lets two layers be kept: `share` of its mean edge, less
/// `spare` metres. Measured with skirts over petticoats of 500 to 4,000 points on
/// a figure that walks and turns once around in 0.8 s, 4 to 24 mm thick.
pub const Holds = struct {
    share: f32,
    spare: f32 = 0,

    /// A game whose clothes settle (`World.cloth_settles`): what a turn winds up is
    /// a mesh too fine for its small steps, whatever lies between the two.
    pub const settled: Holds = .{ .share = 2, .spare = 0.05 };
    /// A game that keeps to 1.0.
    pub const as_in_1_0: Holds = .{ .share = 0.2 };

    fn most(self: Holds, edge: f32) f32 {
        return self.share * edge - self.spare;
    }

    /// The shortest mean edge that lets two layers be `gap` apart.
    fn edgeFor(self: Holds, gap: f32) f32 {
        return (gap + self.spare) / self.share;
    }
};

/// One cloth as it is made: what it takes to hold beside another.
const Worn = struct {
    entity: world_mod.Entity,
    cloth: *const Cloth,
    edge: f32,
    box: math3.Aabb,
};

/// Check the clothes that lie over each other in `world`. `collector` has
/// `add(severity, path, line, comptime fmt, args)`.
pub fn check(allocator: Allocator, collector: anytype, project: *const Project, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    const entities = world.entitiesWith(Cloth);
    if (entities.len < 2) return;
    var loaded: layer_check.Loaded = .{};
    defer loaded.deinit();
    var worn: std.ArrayList(Worn) = .empty;
    defer worn.deinit(allocator);
    for (entities) |entity| {
        const cloth = world.getComponent(entity, Cloth) orelse continue;
        if (!cloth.enabled) continue;
        var topology = (try made(allocator, project, &loaded, cloth)) orelse continue;
        defer topology.deinit();
        const placed = world_matrices.worldOf(world, entity);
        var box: math3.Aabb = .empty;
        for (topology.rest_positions) |point| box.include(math3.transformPoint(placed, point));
        try worn.append(allocator, .{ .entity = entity, .cloth = cloth, .edge = topology.mean_edge_len, .box = box });
    }
    const holds: Holds = if (behaviour.of(project.manifest()).cloth_settles) .settled else .as_in_1_0;
    for (worn.items) |*one| {
        // The neighbour it is kept farthest from asks the most of it.
        var widest: ?*const Worn = null;
        for (worn.items) |*other| {
            if (other == one or !one.box.expanded(apart(one, other)).overlaps(other.box)) continue;
            if (widest == null or apart(one, other) > apart(one, widest.?)) widest = other;
        }
        const other = widest orelse continue;
        if (apart(one, other) <= holds.most(one.edge)) continue;
        try say(collector, world, rel, one, other, holds);
    }
}

fn say(collector: anytype, world: *const World, rel: []const u8, one: *const Worn, other: *const Worn, holds: Holds) error{OutOfMemory}!void {
    var buffers: [2][96]u8 = undefined;
    const label = layer_check.labelOf(world, one.entity, &buffers[0]);
    const beside = layer_check.labelOf(world, other.entity, &buffers[1]);
    const gap = apart(one, other);
    const why = "{s} lies against {s}, and its mesh is too fine for their thickness ({d:.1} mm between them, edges of about {d:.0} mm), so the two can tear and never come to rest: ";
    // Rounded to the safe side: whole half millimetres, whole columns.
    const thickness = @floor(holds.most(one.edge) * 2000) / 2000;
    var thinner_buffer: [64]u8 = undefined;
    // A mesh can be too fine for any thickness.
    const thinner = if (thickness < least_thickness) "" else std.fmt.bufPrint(&thinner_buffer, "set thickness to {d} on both, or ", .{thickness}) catch "";
    const edge = holds.edgeFor(gap);
    if (one.cloth.preset == .mesh) {
        return collector.add(.warn, rel, null, why ++ "{s}give this one a mesh with edges of about {d:.0} mm", .{ label, beside, gap * 1000, one.edge * 1000, thinner, @ceil(edge * 1000 - 0.01) });
    }
    const coarser = one.edge / edge;
    return collector.add(.warn, rel, null, why ++ "{s}set this one's cols to {d} and rows to {d}", .{ label, beside, gap * 1000, one.edge * 1000, thinner, fewer(one.cloth.cols, coarser), fewer(one.cloth.rows, coarser) });
}

/// The thinnest that is worth naming: thinner, and the two show through each other.
const least_thickness: f32 = 0.003;

fn fewer(count: u32, share: f32) u32 {
    const kept: f32 = @floor(@as(f32, @floatFromInt(@min(count, 128))) * share);
    return @max(2, @as(u32, @intFromFloat(@max(kept, 0))));
}

/// How far the solver keeps two cloths apart (`solver.gatherLayerPair`).
fn apart(one: *const Worn, other: *const Worn) f32 {
    return 0.5 * (envelope(one.cloth) + envelope(other.cloth));
}

fn envelope(cloth: *const Cloth) f32 {
    return if (std.math.isFinite(cloth.thickness)) @max(cloth.thickness, 0.001) else (Cloth{}).thickness;
}

/// The garment itself, or null where the game would put a plain sheet in its
/// place: a model that is not there or is no garment, which other checks name.
fn made(allocator: Allocator, project: *const Project, loaded: *layer_check.Loaded, cloth: *const Cloth) error{OutOfMemory}!?garment.GarmentTopology {
    if (cloth.preset != .mesh) return garment.buildPreset(allocator, cloth.garmentSpec()) catch |err| return orNull(err);
    const ref = asset_path.parseRef(cloth.getMesh());
    if (asset_path.kindOf(ref.path) != .gltf) return null;
    const model = (try loaded.get(allocator, project, ref.path)) orelse return null;
    const primitive = garment.primitiveOf(model, ref.fragment) orelse return null;
    return garment.fromGltfPrimitive(allocator, primitive, cloth.garmentSpec()) catch |err| return orNull(err);
}

fn orNull(err: anyerror) error{OutOfMemory}!?garment.GarmentTopology {
    return if (err == error.OutOfMemory) error.OutOfMemory else null;
}

test {
    _ = @import("cloth_check_tests.zig");
}
