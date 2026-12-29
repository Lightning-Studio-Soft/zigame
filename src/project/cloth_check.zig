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

/// How far apart a mesh lets two layers be kept: `share` of its shorter edges (`Mesh.shorter`), less
/// `spare` metres. A push folds a triangle over its shortest side, and a garment finer down than
/// around has those down. Measured with skirts over petticoats of 270 to 6,000 points, 2 to 24 mm
/// thick, on a figure that walks and turns once around in 0.8 s.
pub const Holds = struct {
    share: f32,
    spare: f32 = 0,

    /// A game whose clothes settle (`World.cloth_settles`).
    pub const settled: Holds = .{ .share = 0.8, .spare = 0.006 };
    /// A game that keeps to 1.0.
    pub const as_in_1_0: Holds = .{ .share = 0.8, .spare = 0.011 };

    fn most(self: Holds, shorter: f32) f32 {
        return self.share * shorter - self.spare;
    }

    /// How long the shorter edges have to be for layers `gap` apart.
    fn edgeFor(self: Holds, gap: f32) f32 {
        return (gap + self.spare) / self.share;
    }
};

/// How long the edges of a garment are, in metres.
const Mesh = struct {
    /// The mean of the shortest side of each triangle.
    shorter: f32,
    /// The mean of those that run around it and of those that run down it.
    around: f32,
    down: f32,

    fn of(topology: *const garment.GarmentTopology) Mesh {
        var shorter: f32 = 0;
        var sums: [2]f32 = .{ 0, 0 };
        var counts: [2]f32 = .{ 0, 0 };
        for (topology.sim_triangles) |corners| {
            var sides: [3]f32 = undefined;
            var runs_down: [3]bool = undefined;
            for (&sides, &runs_down, corners, [3]u32{ corners[1], corners[2], corners[0] }) |*side, *down, from, to| {
                const way = math3.sub(topology.rest_positions[to], topology.rest_positions[from]);
                side.* = math3.len(way);
                down.* = @abs(way[1]) > 0.5 * side.*;
            }
            const longest = @max(sides[0], sides[1], sides[2]);
            shorter += @min(sides[0], sides[1], sides[2]);
            // The longest is the diagonal of a square of the mesh.
            for (sides, runs_down) |side, down| if (side < longest) {
                sums[@intFromBool(down)] += side;
                counts[@intFromBool(down)] += 1;
            };
        }
        return .{
            .shorter = shorter / @max(1, @as(f32, @floatFromInt(topology.sim_triangles.len))),
            .around = sums[0] / @max(1, counts[0]),
            .down = sums[1] / @max(1, counts[1]),
        };
    }
};

/// One cloth as it is made: what it takes to hold beside another.
const Worn = struct {
    entity: world_mod.Entity,
    cloth: *const Cloth,
    mesh: Mesh,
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
        try worn.append(allocator, .{ .entity = entity, .cloth = cloth, .mesh = .of(&topology), .box = box });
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
        if (apart(one, other) <= holds.most(one.mesh.shorter)) continue;
        try say(allocator, collector, world, rel, one, other, holds);
    }
}

fn say(allocator: Allocator, collector: anytype, world: *const World, rel: []const u8, one: *const Worn, other: *const Worn, holds: Holds) error{OutOfMemory}!void {
    var buffers: [2][96]u8 = undefined;
    const label = layer_check.labelOf(world, one.entity, &buffers[0]);
    const beside = layer_check.labelOf(world, other.entity, &buffers[1]);
    const gap = apart(one, other);
    const why = "{s} lies against {s}, and its mesh is too fine for their thickness ({d:.1} mm between them, and its shorter edges are about {d:.0} mm), so the two can tear and never come to rest: ";
    // Rounded to the safe side: whole half millimetres.
    const thickness = @floor(holds.most(one.mesh.shorter) * 2000) / 2000;
    var thinner_buffer: [64]u8 = undefined;
    // A mesh can be too fine for any thickness.
    const thinner = if (thickness < least_thickness) "" else std.fmt.bufPrint(&thinner_buffer, "set thickness to {d} on both, or ", .{thickness}) catch "";
    const edge = holds.edgeFor(gap);
    if (one.cloth.preset == .mesh) {
        return collector.add(.warn, rel, null, why ++ "{s}give this one a mesh whose shorter edges are about {d:.0} mm", .{ label, beside, gap * 1000, one.mesh.shorter * 1000, thinner, @ceil(edge * 1000 - 0.01) });
    }
    const coarser = try coarserFor(allocator, one, edge);
    var counts_buffer: [64]u8 = undefined;
    const counts = (if (coarser.cols == one.cloth.cols)
        std.fmt.bufPrint(&counts_buffer, "rows to {d}", .{coarser.rows})
    else if (coarser.rows == one.cloth.rows)
        std.fmt.bufPrint(&counts_buffer, "cols to {d}", .{coarser.cols})
    else
        std.fmt.bufPrint(&counts_buffer, "cols to {d} and rows to {d}", .{ coarser.cols, coarser.rows })) catch return;
    return collector.add(.warn, rel, null, why ++ "{s}set this one's {s}", .{ label, beside, gap * 1000, one.mesh.shorter * 1000, thinner, counts });
}

/// The finest mesh of this garment, fewer only the way it is too fine, whose shorter edges are `edge` long.
fn coarserFor(allocator: Allocator, one: *const Worn, edge: f32) error{OutOfMemory}!garment.PresetSpec {
    var spec = one.cloth.garmentSpec();
    spec.cols = @min(spec.cols, most_count);
    spec.rows = @min(spec.rows, most_count);
    var mesh = one.mesh;
    while (mesh.shorter < edge and spec.cols + spec.rows > 4) {
        const count = if (mesh.around < mesh.down) &spec.cols else &spec.rows;
        const share = @min(mesh.around, mesh.down) / edge;
        const kept: u32 = @intFromFloat(@as(f32, @floatFromInt(count.*)) * std.math.clamp(share, 0, 1));
        count.* = @max(2, @min(kept, count.* -| 1));
        var topology = garment.buildPreset(allocator, spec) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else spec;
        defer topology.deinit();
        mesh = .of(&topology);
    }
    return spec;
}

/// No garment is made with more `cols` or `rows` (`garment.buildPreset`).
const most_count = 128;

/// The thinnest that is worth naming: thinner, and the two show through each other.
const least_thickness: f32 = 0.003;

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
