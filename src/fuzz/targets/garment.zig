//! Fuzz target: a glTF garment (`cloth/garment.zig`) — a `Cloth` with
//! `preset: mesh` welds a stranger's glTF into simulation particles on scene
//! open and on the read-only `cloth_stats` tool (docs/CLOTH.md -> "Limits").
//! Every primitive of an accepted model is built the ways the engine builds
//! one (pinned by `COLOR_0` or by `pin_mode`, tethered or not), its topology
//! is held to the invariants the solver indexes by, and the garment is
//! stepped a few frames: no panic, no index past its array, nothing left
//! non-finite.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const gltf = @import("../../assets/gltf.zig");
const math = @import("../../math/vec.zig");
const cloth = @import("../../cloth/cloth.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const garment = cloth.garment;

/// A glTF / GLB garment (`cloth/garment.zig`): a `Cloth` with `preset: mesh`.
pub const target = Target{
    .name = "garment",
    .format = .json,
    .run = runGarment,
    .dictionary = &.{
        "asset",    "buffers",       "bufferViews", "accessors",  "meshes",      "primitives", "attributes",
        "POSITION", "NORMAL",        "TEXCOORD_0",  "COLOR_0",    "JOINTS_0",    "WEIGHTS_0",  "indices",
        "nodes",    "mesh",          "matrix",      "scale",      "translation", "rotation",   "skins",
        "joints",   "componentType", "count",       "byteOffset", "byteLength",  "byteStride", "type",
        "VEC3",     "VEC4",          "SCALAR",      "normalized", "sparse",      "min",        "max",
    },
};

const specs = [_]garment.PresetSpec{
    .{ .preset = .mesh, .pin_mode = .top },
    .{ .preset = .mesh, .pin_mode = .none, .max_tether = 0.1 },
};

fn runGarment(allocator: Allocator, input: []const u8) anyerror!void {
    var diag = gltf.Diag{};
    var model = try gltf.parse(allocator, input, noExternalFiles(), &diag);
    defer model.deinit();
    var built: usize = 0;
    for (model.primitives) |*primitive| {
        for (specs) |spec| {
            const topology = garment.fromGltfPrimitive(allocator, primitive, spec) catch |err| switch (err) {
                error.OutOfMemory => return err,
                // A refusal is a verdict (`EmptyMesh`, `InvalidMesh`, `TooManyParticles`).
                else => continue,
            };
            checkTopology(&topology) catch |err| {
                var owned = topology;
                owned.deinit();
                return err;
            };
            // `init` owns the topology from here, failing or not.
            var sim = try cloth.Simulation.init(allocator, topology, .{ .substeps = 2 });
            defer sim.deinit();
            sim.resetToTransform(math.identity());
            for (0..3) |_| try sim.step(1.0 / 60.0, &.{}, &.{});
            if (!allFinite(sim.positions) or !allFinite(sim.velocities)) {
                return broken("a garment of {d} particles stepped into non-finite positions", .{sim.positions.len});
            }
            built += 1;
        }
    }
    // A model with no garment in it explores nothing past the parser.
    if (built == 0) return error.NoGarment;
}

/// What the solver indexes by: every mapping, triangle, edge, bend quad and
/// tether names a particle that exists; rest positions and masses are finite.
fn checkTopology(topology: *const garment.GarmentTopology) error{FuzzOracle}!void {
    const count = topology.rest_positions.len;
    if (count > garment.max_particles) return broken("{d} particles past the cap of {d}", .{ count, garment.max_particles });
    if (topology.inv_masses.len != count or topology.base_inv_masses.len != count or topology.tether_radii.len != count) {
        return broken("per-particle arrays disagree with {d} particles", .{count});
    }
    for (topology.render_to_sim) |sim_index| {
        if (sim_index >= count) return broken("render vertex maps to particle {d} of {d}", .{ sim_index, count });
    }
    for (topology.indices) |index| {
        if (index >= topology.render_vertices.len) return broken("index {d} past {d} render vertices", .{ index, topology.render_vertices.len });
    }
    for (topology.sim_triangles) |tri| {
        for (tri) |corner| if (corner >= count) return broken("triangle corner {d} of {d}", .{ corner, count });
    }
    if (topology.structural_edge_count > topology.stretch_edges.len) return broken("structural edge count past the edges", .{});
    for (topology.stretch_edges) |edge| {
        if (edge.p0 >= count or edge.p1 >= count) return broken("edge {d}-{d} of {d}", .{ edge.p0, edge.p1, count });
    }
    for (topology.bend_quads) |quad| {
        if (quad.p0 >= count or quad.p1 >= count or quad.p2 >= count or quad.p3 >= count) return broken("bend quad past {d} particles", .{count});
    }
    for (topology.lra_tethers) |tether| {
        if (tether.particle >= count or tether.anchor >= count) return broken("tether past {d} particles", .{count});
    }
    if (topology.skin_joints) |joints| if (joints.len != count) return broken("{d} skin joints for {d} particles", .{ joints.len, count });
    if (topology.skin_weights) |weights| if (weights.len != count) return broken("{d} skin weights for {d} particles", .{ weights.len, count });
    if (!allFinite(topology.rest_positions)) return broken("a rest position is not finite", .{});
    for (topology.base_inv_masses) |inv_mass| {
        if (!std.math.isFinite(inv_mass) or inv_mass < 0) return broken("inverse mass {d}", .{inv_mass});
    }
}

fn allFinite(points: []const cloth.Vec3) bool {
    for (points) |point| {
        if (!cloth.math3.isFinite(point)) return false;
    }
    return true;
}

fn broken(comptime fmt: []const u8, args: anytype) error{FuzzOracle} {
    std.debug.print("\nfuzz oracle: garment: " ++ fmt ++ "\n", args);
    return error.FuzzOracle;
}

/// A garment carries its bytes (a `.glb`, a `data:` buffer); an external
/// file is missing, so the target never reads the disk.
fn noExternalFiles() gltf.Resolver {
    return .{ .ctx = undefined, .loadFn = missing };
}

fn missing(_: *anyopaque, _: Allocator, _: []const u8) anyerror![]u8 {
    return error.FileNotFound;
}
