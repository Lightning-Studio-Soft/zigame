//! Comprehensive verification suite for the real-time cloth engine:
//! - Winding & manifold topology on all procedural garments (`sheet`, `tube`, `skirt`, `pants`)
//! - Arbitrary glTF mesh UV-seam welding & `COLOR_0` pin/tether weights
//! - Exact $C^1$ tapered-capsule SDF and angle-weighted triangle-mesh BVH pseudonormals
//! - Zero body interpenetration on animated bending legs wearing tights (`pants`)
//! - Zero interpenetration against a moving deformed triangle-mesh BVH (`MeshCollider`)
//! - Multi-garment layered collision (outer `skirt` layer 1 over inner `pants` layer 0)
//! - Bit-exact determinism across runs
//! - Interactive controls (`applyImpulse`, `grab`, `setPin`, `unpin`, `resetEntity`)
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const sphere_mesh = @import("../scene/mesh/sphere.zig");
const gltf = @import("../assets/gltf.zig");
const cloth = @import("cloth.zig");

const math3 = cloth.math3;
const garment = cloth.garment;
const colliders = cloth.colliders;
const solver = cloth.solver;
const system = cloth.system;
const World = world_mod.World;
const Vec3 = math3.Vec3;

test "all procedural garment presets have zero inward or degenerate winding" {
    const alloc = std.testing.allocator;
    const presets = [_]garment.Preset{ .sheet, .tube, .skirt, .pants };
    for (presets) |preset| {
        var topo = try garment.buildPreset(alloc, .{
            .preset = preset,
            .cols = 16,
            .rows = 16,
            .width = 0.8,
            .height = 0.9,
            .top_radius = 0.16,
            .bottom_radius = 0.055,
            .pin_mode = .top,
        });
        defer topo.deinit();

        const view = mesh_mod.Mesh{
            .vertices = topo.render_vertices,
            .indices = topo.indices,
            .allocator = alloc,
        };
        const census = mesh_mod.windingCensus(&view);
        try std.testing.expect(census.triangles > 32);
        try std.testing.expectEqual(@as(usize, 0), census.out_of_range);
        try std.testing.expectEqual(@as(usize, 0), census.degenerate);
        try std.testing.expectEqual(@as(usize, 0), census.inward);
        try std.testing.expect(topo.bend_quads.len > 0);
        try std.testing.expect(topo.stretch_edges.len > topo.structural_edge_count);
    }
}

test "UV seam duplicates weld into single simulation particles and never rip" {
    const alloc = std.testing.allocator;
    // Two quads meeting at x = 0 with duplicated seam vertices (different UVs) + COLOR_0 pin/tether.
    const verts = [_]mesh_mod.Vertex{
        // Left quad (u: 0..0.5)
        .{ .px = -0.2, .py = 0.0, .pz = 0.0, .nx = 0, .ny = 0, .nz = 1, .u = 0.0, .v = 0.0 },
        .{ .px = 0.0, .py = 0.0, .pz = 0.0, .nx = 0, .ny = 0, .nz = 1, .u = 0.5, .v = 0.0 },
        .{ .px = -0.2, .py = -0.3, .pz = 0.0, .nx = 0, .ny = 0, .nz = 1, .u = 0.0, .v = 1.0 },
        .{ .px = 0.0, .py = -0.3, .pz = 0.0, .nx = 0, .ny = 0, .nz = 1, .u = 0.5, .v = 1.0 },
        // Right quad sharing the exact x = 0 seam with distinct UVs (u: 0.5..1.0)
        .{ .px = 0.0, .py = 0.0, .pz = 0.0, .nx = 0, .ny = 0, .nz = 1, .u = 0.5, .v = 0.0 },
        .{ .px = 0.2, .py = 0.0, .pz = 0.0, .nx = 0, .ny = 0, .nz = 1, .u = 1.0, .v = 0.0 },
        .{ .px = 0.0, .py = -0.3, .pz = 0.0, .nx = 0, .ny = 0, .nz = 1, .u = 0.5, .v = 1.0 },
        .{ .px = 0.2, .py = -0.3, .pz = 0.0, .nx = 0, .ny = 0, .nz = 1, .u = 1.0, .v = 1.0 },
    };
    const indices = [_]u32{
        0, 2, 1, 1, 2, 3,
        4, 6, 5, 5, 6, 7,
    };
    // Top row R=0 (pinned), bottom-left R=128 (tethered to 0.05 m), bottom-right R=255 (free).
    const colors = [_][4]u8{
        .{ 0, 0, 0, 255 },   .{ 0, 0, 0, 255 },
        .{ 128, 0, 0, 255 }, .{ 255, 0, 0, 255 },
        .{ 0, 0, 0, 255 },   .{ 0, 0, 0, 255 },
        .{ 255, 0, 0, 255 }, .{ 255, 0, 0, 255 },
    };

    const prim = gltf.Primitive{
        .name = "SeamCloth",
        .mesh = .{ .vertices = &verts, .indices = &indices, .allocator = alloc },
        .transform = math.identity(),
        .material = null,
        .colors = &colors,
    };

    const topo = try garment.fromGltfPrimitive(alloc, &prim, .{
        .preset = .mesh,
        .max_tether = 0.10,
    });
    // 8 render vertices weld down to 6 unique simulation particles!
    try std.testing.expectEqual(@as(u32, 6), topo.particleCount());
    try std.testing.expectEqual(topo.render_to_sim[1], topo.render_to_sim[4]);
    try std.testing.expectEqual(topo.render_to_sim[3], topo.render_to_sim[6]);

    var sim = try solver.Simulation.init(alloc, topo, .{
        .wind = .{ 0, 0, 12.0 },
        .drag = 0.15,
        .substeps = 8,
    });
    defer sim.deinit();
    sim.resetToTransform(math.identity());

    for (0..45) |_| {
        try sim.step(1.0 / 60.0, &.{}, &.{});
    }

    // Seam render vertices stay 0.0 m apart (zero ripping!).
    const seam_a = sim.render_vertices[3];
    const seam_b = sim.render_vertices[6];
    try std.testing.expectEqual(seam_a.px, seam_b.px);
    try std.testing.expectEqual(seam_a.py, seam_b.py);
    try std.testing.expectEqual(seam_a.pz, seam_b.pz);

    // Tethered vertex 2 (`R=128`, max_tether=0.10 -> ~0.0502 m) stayed strictly inside its tether sphere!
    const tethered_sim = sim.topology.render_to_sim[2];
    const disp = math3.dist(sim.positions[tethered_sim], sim.pin_curr[tethered_sim]);
    try std.testing.expect(disp <= 0.051);
}

test "tapered capsule SDF is exact on caps, conical flank, and interior" {
    const pt_a: Vec3 = .{ 0, 1.0, 0 };
    const pt_b: Vec3 = .{ 0, 0.0, 0 };
    const rad_a: f32 = 0.15;
    const rad_b: f32 = 0.05;

    // Directly above top sphere cap A.
    const top = colliders.taperedCapsuleSdf(.{ 0, 1.25, 0 }, pt_a, pt_b, rad_a, rad_b);
    try std.testing.expectApproxEqAbs(@as(f32, 0.10), top.signed_dist, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), top.normal[1], 1e-4);

    // Directly below bottom sphere cap B.
    const bot = colliders.taperedCapsuleSdf(.{ 0, -0.15, 0 }, pt_a, pt_b, rad_a, rad_b);
    try std.testing.expectApproxEqAbs(@as(f32, 0.10), bot.signed_dist, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), bot.normal[1], 1e-4);

    // Deep inside midpoint -> negative signed distance.
    const inside = colliders.taperedCapsuleSdf(.{ 0.02, 0.5, 0 }, pt_a, pt_b, rad_a, rad_b);
    try std.testing.expect(inside.signed_dist < -0.05);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), math3.len(inside.normal), 1e-4);

    // Verify zero-crossing along the conical flank normal matches exact distance.
    const outside_pt: Vec3 = .{ 0.30, 0.5, 0 };
    const flank = colliders.taperedCapsuleSdf(outside_pt, pt_a, pt_b, rad_a, rad_b);
    try std.testing.expect(flank.signed_dist > 0.15);
    const on_surface = math3.addScaled(outside_pt, flank.normal, -flank.signed_dist);
    const check_zero = colliders.taperedCapsuleSdf(on_surface, pt_a, pt_b, rad_a, rad_b);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), check_zero.signed_dist, 1e-4);
}

test "MeshCollider angle-weighted pseudonormals resolve inside vs outside cleanly" {
    const alloc = std.testing.allocator;
    var mesh = try sphere_mesh.sphere(alloc, 0.25, 20, 14);
    defer mesh.deinit();

    const verts = try alloc.alloc(Vec3, mesh.vertices.len);
    defer alloc.free(verts);
    for (mesh.vertices, 0..) |vert, idx| {
        verts[idx] = .{ vert.px, vert.py, vert.pz };
    }

    var mc = try colliders.MeshCollider.init(alloc, verts, mesh.indices, 0.0, 0.45);
    defer mc.deinit();

    // Points inside sphere (including near vertex/edge) must be strictly negative.
    try std.testing.expect(mc.signedDistancePrepared(.{ 0.0, 0.0, 0.0 }, 0.5) < -0.20);
    try std.testing.expect(mc.signedDistancePrepared(.{ 0.20, 0.0, 0.0 }, 0.5) < -0.03);
    try std.testing.expect(mc.signedDistancePrepared(.{ 0.0, 0.22, 0.0 }, 0.5) < -0.01);

    // Points outside sphere must be strictly positive.
    try std.testing.expect(mc.signedDistancePrepared(.{ 0.32, 0.0, 0.0 }, 0.5) > 0.05);
    try std.testing.expect(mc.signedDistancePrepared(.{ 0.0, -0.35, 0.0 }, 0.5) > 0.08);
}

test "pants/tights over bending legs keep zero body penetration and form real folds" {
    const alloc = std.testing.allocator;
    const topo = try garment.buildPreset(alloc, .{
        .preset = .pants,
        .cols = 20,
        .rows = 28,
        .height = 0.92,
        .top_radius = 0.165,
        .bottom_radius = 0.054,
        .pin_mode = .top,
        .density = 0.22,
    });
    var sim = try solver.Simulation.init(alloc, topo, .{
        .stretch_compliance = 2e-5,
        .shear_compliance = 6e-5,
        .bend_compliance = 5e-4,
        .shrink = 0.97,
        .thickness = 0.008,
        .damping = 1.2,
        .friction = 0.55,
        .substeps = 8,
        .self_collision = true,
    });
    defer sim.deinit();
    sim.resetToTransform(math.identity());

    // Articulated leg colliders: pelvis + left/right thighs + left/right calves.
    var limb_cols: [5]colliders.AnalyticalCollider = undefined;
    const hip_x: f32 = 0.098;
    const hip_y: f32 = -0.18;
    const thigh_len: f32 = 0.39;
    const calf_len: f32 = 0.37;

    // Initialize previous poses at standing pose (0° bend).
    limb_cols = buildLegPoseColliders(hip_x, hip_y, thigh_len, calf_len, 0.0, 0.0, null);

    // Animate right leg: hip flexes forward 0° -> 55° while knee bends 0° -> 100° over 75 frames!
    const interp_verts = try alloc.alloc(@import("../scene/mesh/mesh.zig").Vertex, sim.render_vertices.len);
    defer alloc.free(interp_verts);
    const total_frames: usize = 75;
    for (0..total_frames) |frame| {
        const frac = @as(f32, @floatFromInt(frame + 1)) / @as(f32, @floatFromInt(total_frames));
        const smooth = frac * frac * (3.0 - 2.0 * frac);
        const hip_angle = smooth * (55.0 * std.math.pi / 180.0);
        const knee_angle = smooth * (100.0 * std.math.pi / 180.0);

        limb_cols = buildLegPoseColliders(hip_x, hip_y, thigh_len, calf_len, hip_angle, knee_angle, &limb_cols);
        try sim.step(1.0 / 60.0, &limb_cols, &.{});

        // STRICT ZERO BODY PENETRATION AT EVERY SINGLE FRAME OF THE BEND!
        try std.testing.expectEqual(@as(f32, 0.0), sim.stats.max_body_penetration);
        try std.testing.expect(sim.stats.max_chord_penetration <= 0.001);

        // Verify `smooth_motion` sub-frame interpolation stays strictly outside the
        // mid-step interpolated limbs at every presentation `alpha` (fixes live-window leg lag).
        if (frame == 38) {
            for ([_]f32{ 0.0, 0.25, 0.5, 0.75, 1.0 }) |alpha| {
                sim.interpolateRenderVertices(alpha, interp_verts);
                var worst_subframe_pen: f32 = 0.0;
                for (interp_verts) |vert| {
                    const pt: Vec3 = .{ vert.px, vert.py, vert.pz };
                    for (&limb_cols) |*col| {
                        if (col.query(pt, alpha, 60.0, 0.0)) |hit| {
                            worst_subframe_pen = @max(worst_subframe_pen, hit.penetration);
                        }
                    }
                }
                try std.testing.expect(worst_subframe_pen < 0.0005);
            }
        }
    }

    // Confirm real body contact and physical fabric folding/creasing occurred around the bent knee & hip.
    try std.testing.expect(sim.stats.body_contacts > 50);
    try std.testing.expect(sim.stats.mean_fold_angle > 0.04);
    for (sim.positions) |pos| {
        try std.testing.expect(math3.isFinite(pos));
        try std.testing.expect(pos[1] > -1.5 and pos[1] < 0.5);
    }
}

test "cloth draping over moving triangle-mesh BVH maintains zero interpenetration" {
    const alloc = std.testing.allocator;
    const topo = try garment.buildPreset(alloc, .{
        .preset = .sheet,
        .cols = 14,
        .rows = 14,
        .width = 0.7,
        .height = 0.7,
        .pin_mode = .none,
    });
    var sim = try solver.Simulation.init(alloc, topo, .{
        .thickness = 0.008,
        .substeps = 8,
        .self_collision = true,
    });
    defer sim.deinit();

    // Lay sheet horizontally centered over the rising sphere at (0, 0.42, 0).
    const rot_flat = math.quatFromAxisAngle(math.vec3(1, 0, 0), std.math.pi * 0.5);
    const probe = math3.transformPoint(math.quatToMat(rot_flat), .{ 0, -0.35, 0 });
    const start_mat = math.mul(math.quatToMat(rot_flat), math.translation(0, 0.42, -probe[2]));
    sim.resetToTransform(start_mat);

    var sphere = try sphere_mesh.sphere(alloc, 0.22, 18, 12);
    defer sphere.deinit();
    const verts = try alloc.alloc(Vec3, sphere.vertices.len);
    defer alloc.free(verts);
    for (sphere.vertices, 0..) |vert, idx| {
        verts[idx] = .{ vert.px, vert.py + 0.10, vert.pz };
    }
    var mc_arr = [_]colliders.MeshCollider{
        try colliders.MeshCollider.init(alloc, verts, sphere.indices, 0.0, 0.5),
    };
    defer mc_arr[0].deinit();

    for (0..50) |frame| {
        const lift = @as(f32, @floatFromInt(frame)) * 0.004;
        for (sphere.vertices, 0..) |vert, idx| {
            verts[idx] = .{ vert.px, vert.py + 0.10 + lift, vert.pz };
        }
        mc_arr[0].updateVertices(verts, false);
        try sim.step(1.0 / 60.0, &.{}, &mc_arr);
        try std.testing.expectEqual(@as(f32, 0.0), sim.stats.max_body_penetration);
    }
    try std.testing.expect(sim.stats.body_contacts > 10);
}

test "Cloths side table simulates layered skirt over tights deterministically with zero clipping" {
    const alloc = std.testing.allocator;
    const digest_a = try runLayeredTryOnDigest(alloc);
    const digest_b = try runLayeredTryOnDigest(alloc);
    try std.testing.expect(digest_a != 0);
    try std.testing.expectEqual(digest_a, digest_b);
}

test "interactive cloth API: impulse, grab, pin/unpin, and reset" {
    const alloc = std.testing.allocator;
    const topo = try garment.buildPreset(alloc, .{
        .preset = .sheet,
        .cols = 8,
        .rows = 8,
        .width = 0.6,
        .height = 0.6,
        .pin_mode = .top,
    });
    var sim = try solver.Simulation.init(alloc, topo, .{ .substeps = 4 });
    defer sim.deinit();
    sim.resetToTransform(math.identity());

    const bottom_center_idx: u32 = 8 * 9 + 4;
    const before_z = sim.positions[bottom_center_idx][2];
    const hit = sim.applyImpulse(sim.positions[bottom_center_idx], 0.25, .{ 0, 0, 5.0 });
    try std.testing.expect(hit > 0);
    try sim.step(1.0 / 60.0, &.{}, &.{});
    try std.testing.expect(sim.positions[bottom_center_idx][2] > before_z + 0.01);

    // Pin the particle and verify it stays locked during gravity steps.
    const pin_pos: Vec3 = .{ 0.1, -0.4, 0.2 };
    try std.testing.expect(sim.setPin(bottom_center_idx, pin_pos));
    try sim.step(1.0 / 60.0, &.{}, &.{});
    try std.testing.expectApproxEqAbs(pin_pos[0], sim.positions[bottom_center_idx][0], 1e-5);
    try std.testing.expectApproxEqAbs(pin_pos[1], sim.positions[bottom_center_idx][1], 1e-5);
    try std.testing.expectApproxEqAbs(pin_pos[2], sim.positions[bottom_center_idx][2], 1e-5);

    // Unpin and grab.
    try std.testing.expect(sim.unpin(bottom_center_idx));
    const grabbed = sim.grab(sim.positions[bottom_center_idx], 0.15, .{ 0.1, -0.4, 0.35 }, 1.0);
    try std.testing.expect(grabbed > 0);
    try std.testing.expect(sim.positions[bottom_center_idx][2] > 0.30);
}

// ─── Test Helpers ───────────────────────────────────────────────────────────

fn buildLegPoseColliders(
    hip_x: f32,
    hip_y: f32,
    thigh_len: f32,
    calf_len: f32,
    right_hip_rad: f32,
    right_knee_rad: f32,
    prev_opt: ?*const [5]colliders.AnalyticalCollider,
) [5]colliders.AnalyticalCollider {
    // Pelvis tapered capsule (waist down to crotch line at y ≈ -0.225).
    const pelv_a: Vec3 = .{ 0, -0.04, 0 };
    const pelv_b: Vec3 = .{ 0, -0.115, 0 };

    // Left leg standing straight.
    const l_hip: Vec3 = .{ -hip_x, hip_y, 0 };
    const l_knee: Vec3 = .{ -hip_x, hip_y - thigh_len, 0 };
    const l_ankle: Vec3 = .{ -hip_x, hip_y - thigh_len - calf_len, 0 };

    // Right leg bending forward at hip (`+Z`) and backward at knee (`-Z`).
    const r_hip: Vec3 = .{ hip_x, hip_y, 0 };
    const r_knee: Vec3 = .{
        hip_x,
        hip_y - thigh_len * @cos(right_hip_rad),
        thigh_len * @sin(right_hip_rad),
    };
    const shin_angle = right_hip_rad - right_knee_rad;
    const r_ankle: Vec3 = .{
        hip_x,
        r_knee[1] - calf_len * @cos(shin_angle),
        r_knee[2] + calf_len * @sin(shin_angle),
    };

    const specs = [5]struct { a: Vec3, b: Vec3, ra: f32, rb: f32 }{
        .{ .a = pelv_a, .b = pelv_b, .ra = 0.115, .rb = 0.105 },
        .{ .a = l_hip, .b = l_knee, .ra = 0.080, .rb = 0.056 },
        .{ .a = l_knee, .b = l_ankle, .ra = 0.055, .rb = 0.040 },
        .{ .a = r_hip, .b = r_knee, .ra = 0.080, .rb = 0.056 },
        .{ .a = r_knee, .b = r_ankle, .ra = 0.055, .rb = 0.040 },
    };

    var out: [5]colliders.AnalyticalCollider = undefined;
    for (specs, 0..) |sp, idx| {
        const prev_a = if (prev_opt) |prev| prev[idx].curr_a else sp.a;
        const prev_b = if (prev_opt) |prev| prev[idx].curr_b else sp.b;
        out[idx] = .{
            .kind = .tapered_capsule,
            .prev_a = prev_a,
            .prev_b = prev_b,
            .curr_a = sp.a,
            .curr_b = sp.b,
            .radius_a = sp.ra,
            .radius_b = sp.rb,
            .friction = 0.5,
        };
        out[idx].finalize();
    }
    return out;
}

fn runLayeredTryOnDigest(alloc: std.mem.Allocator) !u64 {
    var world = World.init(alloc);
    defer world.deinit();

    var cloths = system.Cloths.init(alloc, std.testing.io);
    defer cloths.deinit();

    // Right thigh & calf collider entities (animated via Transform!).
    const r_thigh = try world.createNamedEntity("RightThigh");
    try world.setComponent(r_thigh, components.Transform, .{ .position = .{ 0.095, -0.18, 0.0, 0.0 } });
    try world.setComponent(r_thigh, components.ClothCollider, .{
        .kind = .tapered_capsule,
        .offset_a = .{ 0, 0, 0, 0 },
        .offset_b = .{ 0, -0.39, 0, 0 },
        .radius_a = 0.080,
        .radius_b = 0.056,
    });

    const l_thigh = try world.createNamedEntity("LeftThigh");
    try world.setComponent(l_thigh, components.Transform, .{ .position = .{ -0.095, -0.18, 0.0, 0.0 } });
    try world.setComponent(l_thigh, components.ClothCollider, .{
        .kind = .tapered_capsule,
        .offset_a = .{ 0, 0, 0, 0 },
        .offset_b = .{ 0, -0.39, 0, 0 },
        .radius_a = 0.080,
        .radius_b = 0.056,
    });

    // Layer 0: snug tights (`pants`).
    const tights_ent = try world.createNamedEntity("Tights");
    try world.setComponent(tights_ent, components.Transform, .{});
    try world.setComponent(tights_ent, components.Cloth, .{
        .preset = .pants,
        .cols = 14,
        .rows = 16,
        .height = 0.88,
        .top_radius = 0.165,
        .bottom_radius = 0.054,
        .shrink = 0.97,
        .layer = 0,
        .substeps = 6,
    });

    // Layer 1: pleated skirt draped over the tights.
    const skirt_ent = try world.createNamedEntity("Skirt");
    try world.setComponent(skirt_ent, components.Transform, .{ .position = .{ 0, 0.01, 0, 0 } });
    try world.setComponent(skirt_ent, components.Cloth, .{
        .preset = .skirt,
        .cols = 18,
        .rows = 12,
        .height = 0.45,
        .top_radius = 0.205,
        .bottom_radius = 0.30,
        .layer = 1,
        .wind = .{ 1.5, 0, 0.8, 0 },
        .turbulence = 0.4,
        .substeps = 6,
    });

    for (0..30) |frame| {
        const angle = @sin(@as(f32, @floatFromInt(frame)) * 0.08) * 0.65;
        if (world.getComponentMut(r_thigh, components.Transform)) |tf| {
            tf.rotation = math.quatFromAxisAngle(math.vec3(1, 0, 0), -angle);
        }
        try cloths.tick(&world, null, 1.0 / 60.0);
    }

    const tights_inst = cloths.instanceOf(tights_ent).?;
    const skirt_inst = cloths.instanceOf(skirt_ent).?;
    try std.testing.expectEqual(@as(f32, 0.0), tights_inst.sim.stats.max_body_penetration);
    try std.testing.expectEqual(@as(f32, 0.0), skirt_inst.sim.stats.max_body_penetration);

    // Verify symmetric zero layer poke-through: no dynamic tights vertex pokes past
    // the outside face of any nearby dynamic skirt triangle!
    var worst_layer_poke: f32 = 0.0;
    for (tights_inst.sim.positions, 0..) |p_in, pid| {
        if (tights_inst.sim.topology.inv_masses[pid] == 0.0) continue;
        if (!skirt_inst.sim.bounds.containsPadded(p_in, 0.02)) continue;
        for (skirt_inst.sim.topology.sim_triangles) |tri| {
            if (skirt_inst.sim.topology.inv_masses[tri[0]] == 0.0 or
                skirt_inst.sim.topology.inv_masses[tri[1]] == 0.0 or
                skirt_inst.sim.topology.inv_masses[tri[2]] == 0.0) continue;
            const o0 = skirt_inst.sim.positions[tri[0]];
            const o1 = skirt_inst.sim.positions[tri[1]];
            const o2 = skirt_inst.sim.positions[tri[2]];
            const closest = math3.closestPointOnTriangle(p_in, o0, o1, o2);
            if (closest.dist_sq > 0.015 * 0.015) continue;
            const face_norm = math3.normalizeOr(math3.cross(math3.sub(o1, o0), math3.sub(o2, o0)), .{ 0, 0, 1 });
            const signed_out = math3.dot(math3.sub(closest.point, p_in), face_norm);
            if (signed_out < 0.0) worst_layer_poke = @max(worst_layer_poke, -signed_out);
        }
    }
    try std.testing.expect(worst_layer_poke < 0.0005);
    return cloths.digest();
}
