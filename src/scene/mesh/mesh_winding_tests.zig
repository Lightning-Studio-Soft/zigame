//! **Every primitive is wound counter-clockwise seen from outside**, measured.
//!
//! This is the guard for a defect that four separate probes hit before anyone
//! looked at an index buffer, because an inside-out closed surface does not
//! look broken. `sphere`, `torus` and both `cylinder` caps emitted their
//! triangles the other way round for the whole life of the engine: the forward
//! pipeline culls back faces (`gpu/forward_pipeline.zig` -> `frontFace = CCW`,
//! `cullMode = Back`), so the camera was shown the INSIDE of the far hemisphere
//! -- a flat, ambient-lit disc with no specular highlight, and, where the shape
//! met the ground plane, a ring with the floor visible through the middle.
//!
//! The rule and the picture it protects: docs/RENDERING.md -> "The winding
//! contract"; the rendered half of the same claim is
//! `gpu/winding_render_tests.zig`.
//!
//! **The test does not know what a sphere is.** For every triangle it compares
//! the geometric normal with the authored vertex normals
//! (`mesh.windingCensus`), so it applies unchanged to any generator added
//! later -- and it is checked against `components/mesh_renderer.primitive_meshes`
//! so that a seventh primitive cannot arrive without a case here.
const std = @import("std");
const mesh_mod = @import("mesh.zig");
const primitive_meshes = @import("../../components/mesh_renderer.zig").primitive_meshes;

const Mesh = mesh_mod.Mesh;
const allocator = std.testing.allocator;

const cube_gen = @import("cube.zig").cube;
const plane_gen = @import("plane.zig").plane;
const sphere_gen = @import("sphere.zig").sphere;
const cylinder_gen = @import("cylinder.zig").cylinder;
const cone_gen = @import("cone.zig").cone;
const torus_gen = @import("torus.zig").torus;

/// One generator, at the two tessellations worth asking about.
const Case = struct {
    /// The `MeshRenderer.mesh` word this generator answers to.
    name: []const u8,
    /// Exactly what `gpu/world_renderer.zig` -> `Primitive.build` asks for, so
    /// the census is of the geometry that actually ships.
    shipped: *const fn (std.mem.Allocator) anyerror!Mesh,
    /// The same generator at its minimum tessellation. A winding bug that only
    /// shows up in the first or last ring is invisible at 32 segments and
    /// obvious at 3.
    coarse: *const fn (std.mem.Allocator) anyerror!Mesh,
};

fn shippedCube(gpa: std.mem.Allocator) anyerror!Mesh {
    return cube_gen(gpa);
}
fn shippedPlane(gpa: std.mem.Allocator) anyerror!Mesh {
    return plane_gen(gpa, 10.0);
}
fn coarsePlane(gpa: std.mem.Allocator) anyerror!Mesh {
    return plane_gen(gpa, 0.25);
}
fn shippedSphere(gpa: std.mem.Allocator) anyerror!Mesh {
    return sphere_gen(gpa, 0.5, 32, 20);
}
fn coarseSphere(gpa: std.mem.Allocator) anyerror!Mesh {
    return sphere_gen(gpa, 1.0, 3, 2);
}
fn shippedCylinder(gpa: std.mem.Allocator) anyerror!Mesh {
    return cylinder_gen(gpa, 0.5, 1.0, 32);
}
fn coarseCylinder(gpa: std.mem.Allocator) anyerror!Mesh {
    return cylinder_gen(gpa, 1.0, 3.0, 3);
}
fn shippedCone(gpa: std.mem.Allocator) anyerror!Mesh {
    return cone_gen(gpa, 0.5, 1.0, 32);
}
fn coarseCone(gpa: std.mem.Allocator) anyerror!Mesh {
    return cone_gen(gpa, 1.0, 3.0, 3);
}
fn shippedTorus(gpa: std.mem.Allocator) anyerror!Mesh {
    return torus_gen(gpa, 0.5, 0.15, 32, 16);
}
fn coarseTorus(gpa: std.mem.Allocator) anyerror!Mesh {
    return torus_gen(gpa, 1.0, 0.4, 3, 3);
}

/// Every generator in `src/scene/mesh/`.
const cases = [_]Case{
    .{ .name = "cube", .shipped = shippedCube, .coarse = shippedCube },
    .{ .name = "plane", .shipped = shippedPlane, .coarse = coarsePlane },
    .{ .name = "sphere", .shipped = shippedSphere, .coarse = coarseSphere },
    .{ .name = "cylinder", .shipped = shippedCylinder, .coarse = coarseCylinder },
    .{ .name = "cone", .shipped = shippedCone, .coarse = coarseCone },
    .{ .name = "torus", .shipped = shippedTorus, .coarse = coarseTorus },
};

test "every primitive is wound counter-clockwise seen from outside" {
    // The whole census is printed BEFORE anything is asserted: what this test
    // owes a reader is the table, per primitive by name, not the first
    // primitive that happens to trip an assertion.
    var inward_total: usize = 0;
    var out_of_range_total: usize = 0;
    var empty_total: usize = 0;
    for (cases) |case| {
        const builders = [_]struct { label: []const u8, make: *const fn (std.mem.Allocator) anyerror!Mesh }{
            .{ .label = "shipped", .make = case.shipped },
            .{ .label = "coarse", .make = case.coarse },
        };
        for (builders) |builder| {
            var mesh = try builder.make(allocator);
            defer mesh.deinit();
            const census = mesh_mod.windingCensus(&mesh);
            std.debug.print(
                "{s} ({s}): {d} of {d} triangles outward, {d} INWARD, {d} degenerate, {d} out of range\n",
                .{
                    case.name,
                    builder.label,
                    census.outward(),
                    census.triangles,
                    census.inward,
                    census.degenerate,
                    census.out_of_range,
                },
            );
            // A generator that emitted nothing would pass every count below
            // without meaning anything.
            if (census.outward() == 0) empty_total += 1;
            inward_total += census.inward;
            out_of_range_total += census.out_of_range;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), out_of_range_total);
    try std.testing.expectEqual(@as(usize, 0), inward_total);
    try std.testing.expectEqual(@as(usize, 0), empty_total);
}

test "the winding census covers every primitive the engine can build" {
    // `primitive_meshes` is what a scene file may name and what
    // `Primitive.fromName` resolves; a seventh entry there with no case above
    // would leave a shipping mesh unchecked.
    try std.testing.expectEqual(primitive_meshes.len, cases.len);
    for (primitive_meshes) |name| {
        var found = false;
        for (cases) |case| {
            if (std.mem.eql(u8, case.name, name)) found = true;
        }
        if (!found) std.debug.print("no winding case for the primitive '{s}'\n", .{name});
        try std.testing.expect(found);
    }
}

test "the bounds the picker and the drop use still match the geometry" {
    // **The consumer check.** Nothing outside the renderer reads
    // `Mesh.indices`: `editor/inspect_drawer.zig` picks with a bounding SPHERE
    // per primitive name (`meshRadius`) and drops with a half-extent BOX
    // (`meshExtent`), and `physics/mesh_shapes.zig` only ever builds collision
    // geometry out of a glTF file. So reordering an index cannot move a pick
    // or a drop -- but the numbers those two tables hold are hand-derived from
    // these generators, and NOTHING else compares them. This does, from the
    // vertices, so a generator that changes size is caught on the spot.
    const Bounds = struct { radius: f32, half: [3]f32 };
    const expected = [_]struct { name: []const u8, bounds: Bounds }{
        // `cube_radius` = sqrt(3)/2, extent 0.5 each way.
        .{ .name = "cube", .bounds = .{ .radius = 0.8660254, .half = .{ 0.5, 0.5, 0.5 } } },
        // `plane_size` (10 m) * sqrt(2)/2, and 0 m thick.
        .{ .name = "plane", .bounds = .{ .radius = 7.0710678, .half = .{ 5, 0, 5 } } },
        .{ .name = "sphere", .bounds = .{ .radius = 0.5, .half = .{ 0.5, 0.5, 0.5 } } },
        // Radius 0.5, height 1, centred: half the diagonal of the section.
        .{ .name = "cylinder", .bounds = .{ .radius = 0.7071068, .half = .{ 0.5, 0.5, 0.5 } } },
        .{ .name = "cone", .bounds = .{ .radius = 0.7071068, .half = .{ 0.5, 0.5, 0.5 } } },
        // Major radius plus the tube across, the tube alone vertically.
        .{ .name = "torus", .bounds = .{ .radius = 0.65, .half = .{ 0.65, 0.15, 0.65 } } },
    };
    for (cases, expected) |case, want| {
        try std.testing.expectEqualStrings(want.name, case.name);
        var mesh = try case.shipped(allocator);
        defer mesh.deinit();
        var radius: f32 = 0;
        var half = [3]f32{ 0, 0, 0 };
        for (mesh.vertices) |vertex| {
            const position = [3]f32{ vertex.px, vertex.py, vertex.pz };
            radius = @max(radius, @sqrt(position[0] * position[0] + position[1] * position[1] + position[2] * position[2]));
            for (position, 0..) |value, axis| half[axis] = @max(half[axis], @abs(value));
        }
        std.debug.print("{s}: radius {d:.5}, half extents ({d:.4}, {d:.4}, {d:.4})\n", .{ case.name, radius, half[0], half[1], half[2] });
        try std.testing.expectApproxEqAbs(want.bounds.radius, radius, 1e-4);
        for (want.bounds.half, half) |wanted, measured| {
            try std.testing.expectApproxEqAbs(wanted, measured, 1e-4);
        }
    }
}

test "the census can say no: a mesh with one triangle reversed reports it" {
    // The control. Every assertion above is of the form "the count is zero",
    // which a census that always answered zero would also satisfy. Reversing
    // exactly one triangle of a known-good mesh must move the count by exactly
    // one -- and an arealess triangle must stay degenerate rather than being
    // read as a defect.
    var mesh = try shippedCube(allocator);
    defer mesh.deinit();
    const clean = mesh_mod.windingCensus(&mesh);
    try std.testing.expectEqual(@as(usize, 12), clean.triangles);
    try std.testing.expectEqual(@as(usize, 0), clean.inward);

    const indices = @constCast(mesh.indices);
    std.mem.swap(u32, &indices[1], &indices[2]);
    const flipped = mesh_mod.windingCensus(&mesh);
    try std.testing.expectEqual(@as(usize, 1), flipped.inward);
    try std.testing.expectEqual(@as(usize, 11), flipped.outward());
    std.mem.swap(u32, &indices[1], &indices[2]);

    // The UV sphere's two pole rings are 64 of its 1280 triangles and always
    // will be: both corners of the fan sit on the pole, so the triangle has no
    // area and no winding to be wrong about.
    var ball = try shippedSphere(allocator);
    defer ball.deinit();
    const census = mesh_mod.windingCensus(&ball);
    try std.testing.expectEqual(@as(usize, 1280), census.triangles);
    try std.testing.expectEqual(@as(usize, 64), census.degenerate);
}
