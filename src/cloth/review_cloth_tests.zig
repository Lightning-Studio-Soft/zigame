//! Fail-first tests for the 2026-12 pre-release review of the cloth engine.
//! Every name starts `review_cloth_` and carries the
//! finding's id, so `-Dtest-filter=review_cloth_c3` runs one of them.
//!
//! The threat model is a stranger's project: a scene's numbers, a glTF
//! garment's floats and a script's arguments are hostile, so a cloth must
//! never panic, read out of bounds, allocate without bound or spin.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const gltf = @import("../assets/gltf.zig");
const animation = @import("../animation/animation.zig");
const cloth = @import("cloth.zig");
const ops = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const state_snapshot = @import("../net/state_snapshot.zig");
const steady_memory = @import("../util/steady_memory.zig");

const garment = cloth.garment;
const solver = cloth.solver;
const system = cloth.system;
const World = world_mod.World;
const Vec3 = cloth.math3.Vec3;

const dt: f32 = 1.0 / 60.0;

fn allFinite(points: []const Vec3) bool {
    for (points) |point| {
        if (!std.math.isFinite(point[0]) or !std.math.isFinite(point[1]) or !std.math.isFinite(point[2])) return false;
    }
    return true;
}

fn addSheet(world: *World, name: []const u8, position: math.Vec, cloth_comp: components.Cloth) !world_mod.Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, components.Transform, .{ .position = position });
    try world.setComponent(entity, components.Cloth, cloth_comp);
    return entity;
}

fn addMeshBody(world: *World, name: []const u8, position: math.Vec, mesh_name: []const u8) !world_mod.Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, components.Transform, .{ .position = position });
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh_name);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

// C1: a body mesh 500 km out panicked in the weld key cast; one whose parents'
// scales multiply to infinity panicked the same way.
test "review_cloth_c1_far_and_infinite_body_mesh_do_not_panic" {
    const alloc = std.testing.allocator;
    var world = World.init(alloc);
    defer world.deinit();
    var cloths = system.Cloths.init(alloc, std.testing.io);
    defer cloths.deinit();

    const far_body = try addMeshBody(&world, "FarBody", .{ 500000, 0, 0, 0 }, "cube");
    _ = try addSheet(&world, "FarCape", .{ 500000, 1, 0, 0 }, .{ .cols = 4, .rows = 4, .body = far_body });

    // Two parents whose scales multiply past f32: the child's world vertices are infinite.
    const giant = try world.createNamedEntity("Giant");
    try world.setComponent(giant, components.Transform, .{ .scale = .{ 1e30, 1e30, 1e30, 0 } });
    const inf_body = try addMeshBody(&world, "InfBody", .{ 0, 0, 0, 0 }, "cube");
    try world.setComponent(inf_body, components.Transform, .{ .scale = .{ 1e30, 1e30, 1e30, 0 } });
    try world.setParent(inf_body, giant);
    _ = try addSheet(&world, "NearCape", .{ 0, 1, 0, 0 }, .{ .cols = 4, .rows = 4, .body = inf_body });

    for (0..3) |_| try cloths.tick(&world, null, dt);
    for (cloths.instances.values()) |instance| {
        try std.testing.expectEqual(@as(u64, 3), instance.ticks);
    }
}

fn gridVertices(alloc: std.mem.Allocator, side: u32, spacing: f32, origin: Vec3) ![]mesh_mod.Vertex {
    const verts = try alloc.alloc(mesh_mod.Vertex, @as(usize, side) * side);
    for (0..side) |row| {
        for (0..side) |col| {
            verts[row * side + col] = .{
                .px = origin[0] + @as(f32, @floatFromInt(col)) * spacing,
                .py = origin[1] - @as(f32, @floatFromInt(row)) * spacing,
                .pz = origin[2],
                .nx = 0,
                .ny = 0,
                .nz = 1,
                .u = 0,
                .v = 0,
            };
        }
    }
    return verts;
}

fn gridIndices(alloc: std.mem.Allocator, side: u32) ![]u32 {
    const quads = @as(usize, side - 1) * (side - 1);
    const indices = try alloc.alloc(u32, quads * 6);
    var cursor: usize = 0;
    for (0..side - 1) |row| {
        for (0..side - 1) |col| {
            const top_left: u32 = @intCast(row * side + col);
            const bot_left: u32 = @intCast((row + 1) * side + col);
            for ([_]u32{ top_left, bot_left, top_left + 1, top_left + 1, bot_left, bot_left + 1 }) |index| {
                indices[cursor] = index;
                cursor += 1;
            }
        }
    }
    return indices;
}

fn gridPrimitive(alloc: std.mem.Allocator, verts: []const mesh_mod.Vertex, indices: []const u32) gltf.Primitive {
    return .{
        .name = "Grid",
        .mesh = .{ .vertices = verts, .indices = indices, .allocator = alloc },
        .transform = math.identity(),
        .material = null,
    };
}

// C2: a glTF garment whose POSITION holds NaN panicked in the weld key cast;
// now it is refused with an error the caller can log.
test "review_cloth_c2_nan_garment_vertex_is_refused" {
    const alloc = std.testing.allocator;
    const verts = try gridVertices(alloc, 3, 0.1, .{ 0, 0, 0 });
    defer alloc.free(verts);
    const indices = try gridIndices(alloc, 3);
    defer alloc.free(indices);
    verts[4].px = std.math.nan(f32);
    const prim = gridPrimitive(alloc, verts, indices);
    if (garment.fromGltfPrimitive(alloc, &prim, .{ .preset = .mesh })) |built| {
        var topology = built;
        topology.deinit();
        return error.TestExpectedRefusal;
    } else |err| try std.testing.expectEqual(@as(anyerror, error.InvalidMesh), err);
}

// C2: a garment 500 km from its origin (or under a huge node scale) panicked
// the same way; finite numbers build.
test "review_cloth_c2_far_garment_builds" {
    const alloc = std.testing.allocator;
    const verts = try gridVertices(alloc, 3, 0.1, .{ 5e5, 5e5, -5e5 });
    defer alloc.free(verts);
    const indices = try gridIndices(alloc, 3);
    defer alloc.free(indices);
    const prim = gridPrimitive(alloc, verts, indices);
    var topology = try garment.fromGltfPrimitive(alloc, &prim, .{ .preset = .mesh });
    defer topology.deinit();
    try std.testing.expectEqual(@as(u32, 9), topology.particleCount());
}

// C3: turning `collide_world` off after a played frame walked the previous
// frame's collider bitmask over an empty collider list (out of bounds).
test "review_cloth_c3_collide_world_off_after_a_frame" {
    const alloc = std.testing.allocator;
    var world = World.init(alloc);
    defer world.deinit();
    var cloths = system.Cloths.init(alloc, std.testing.io);
    defer cloths.deinit();

    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, components.Transform, .{ .position = .{ 0, -2, 0, 0 } });
    try world.setComponent(floor, components.Collider, .{ .shape = .plane });
    const cape = try addSheet(&world, "Cape", .{ 0, 1, 0, 0 }, .{ .cols = 4, .rows = 4 });

    try cloths.tick(&world, null, dt);
    world.getComponentMut(cape, components.Cloth).?.collide_world = false;
    try cloths.tick(&world, null, dt);
    try cloths.tick(&world, null, dt);
    try std.testing.expectEqual(@as(u64, 3), cloths.instanceOf(cape).?.ticks);
}

// C4: a scaled-down cloth collapses into one hash cell and every pair passed
// the rest-space filter: n^2 self-collision pairs on the first frame.
test "review_cloth_c4_scale_zero_cloth_pairs_stay_bounded" {
    const alloc = std.testing.allocator;
    var world = World.init(alloc);
    defer world.deinit();
    var cloths = system.Cloths.init(alloc, std.testing.io);
    defer cloths.deinit();

    const cape = try world.createNamedEntity("Cape");
    try world.setComponent(cape, components.Transform, .{ .scale = .{ 0, 0, 0, 0 } });
    try world.setComponent(cape, components.Cloth, .{ .cols = 32, .rows = 32, .collide_world = false });
    try cloths.tick(&world, null, dt);

    const sim = &cloths.instanceOf(cape).?.sim;
    const particles = sim.positions.len;
    try std.testing.expect(sim.pp_pairs.items.len <= particles * solver.max_self_pairs_per_particle);
    try std.testing.expect(sim.pt_pairs.items.len <= particles * solver.max_self_pairs_per_particle);
    try std.testing.expect(sim.stats.broadphase_checks <= particles * solver.max_broadphase_checks_per_particle * 3);
}

// C5: a cloth 30 km out on every axis landed in one clamped hash cell, so
// the broadphase compared every particle with every other one each frame.
test "review_cloth_c5_far_cloth_broadphase_stays_local" {
    const alloc = std.testing.allocator;
    var world = World.init(alloc);
    defer world.deinit();
    var cloths = system.Cloths.init(alloc, std.testing.io);
    defer cloths.deinit();

    const cape = try addSheet(&world, "Cape", .{ 3e4, 3e4, 3e4, 0 }, .{ .cols = 48, .rows = 48, .collide_world = false });
    try cloths.tick(&world, null, dt);
    const sim = &cloths.instanceOf(cape).?.sim;
    // A flat sheet checks a handful of neighbours per particle, not thousands.
    try std.testing.expect(sim.stats.broadphase_checks <= sim.positions.len * 64);
}

// C5: huge wind and a huge impulse filled the positions with NaN, and nothing
// ever cleaned them out.
test "review_cloth_c5_huge_wind_and_impulse_keep_positions_finite" {
    const alloc = std.testing.allocator;
    var world = World.init(alloc);
    defer world.deinit();
    var cloths = system.Cloths.init(alloc, std.testing.io);
    defer cloths.deinit();

    const windy = try addSheet(&world, "Windy", .{ 0, 1, 0, 0 }, .{ .cols = 8, .rows = 8, .wind = .{ 1e20, 1e20, 1e20, 0 }, .turbulence = 1e20 });
    const kicked = try addSheet(&world, "Kicked", .{ 5, 1, 0, 0 }, .{ .cols = 8, .rows = 8 });
    try cloths.tick(&world, null, dt);
    const kicked_sim = &cloths.instanceOf(kicked).?.sim;
    _ = kicked_sim.applyImpulse(.{ 5, 0.5, 0 }, 10, .{ 1e38, 1e38, 1e38 });
    _ = kicked_sim.grab(.{ 5, 0.5, 0 }, 10, .{ 3e38, 3e38, 3e38 }, 1.0);
    _ = kicked_sim.setPin(0, .{ 3e38, -3e38, 3e38 });
    for (0..4) |_| try cloths.tick(&world, null, dt);

    try std.testing.expect(allFinite(cloths.instanceOf(windy).?.sim.positions));
    try std.testing.expect(allFinite(kicked_sim.positions));
    try std.testing.expect(allFinite(kicked_sim.velocities));
}

// C8: a glTF garment had no particle cap (the procedural presets stop at
// 129 x 129): a big mesh meant millions of particles and gigabytes.
test "review_cloth_c8_huge_mesh_garment_is_refused" {
    const alloc = std.testing.allocator;
    const side: u32 = 260; // 67,600 particles, past the cap
    const verts = try gridVertices(alloc, side, 0.01, .{ 0, 0, 0 });
    defer alloc.free(verts);
    const indices = try gridIndices(alloc, side);
    defer alloc.free(indices);
    const prim = gridPrimitive(alloc, verts, indices);
    if (garment.fromGltfPrimitive(alloc, &prim, .{ .preset = .mesh })) |built| {
        var topology = built;
        topology.deinit();
        return error.TestExpectedRefusal;
    } else |err| try std.testing.expectEqual(@as(anyerror, error.TooManyParticles), err);
}

// C9: running out of memory in the middle of a tick left freed pointers in
// the side table (a double free at deinit) or leaked the new topology.
test "review_cloth_c9_out_of_memory_mid_tick_leaves_nothing_dangling" {
    var fail_at: usize = 0;
    while (fail_at < 20_000) : (fail_at += 1) {
        var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{});
        const alloc = failing.allocator();
        var world = World.init(alloc);
        defer world.deinit();
        var cloths = system.Cloths.init(alloc, std.testing.io);
        defer cloths.deinit();

        const cached_body = try addMeshBody(&world, "CachedBody", .{ 0, 0, 0, 0 }, "cube");
        const new_body = try addMeshBody(&world, "NewBody", .{ 3, 0, 0, 0 }, "cube");
        const rebuilt = try addSheet(&world, "Rebuilt", .{ 0, 1, 0, 0 }, .{ .cols = 3, .rows = 3, .body = cached_body });
        try cloths.tick(&world, null, dt);

        // A structural edit, a body whose mesh changes, and a brand-new cloth.
        world.getComponentMut(rebuilt, components.Cloth).?.cols = 4;
        world.getComponentMut(cached_body, components.MeshRenderer).?.setMesh("sphere");
        _ = try addSheet(&world, "Fresh", .{ 3, 1, 0, 0 }, .{ .cols = 3, .rows = 3, .body = new_body });

        failing.fail_index = failing.alloc_index + fail_at;
        if (cloths.tick(&world, null, dt)) |_| {
            if (!failing.has_induced_failure) break;
        } else |err| try std.testing.expectEqual(@as(anyerror, error.OutOfMemory), err);
    } else return error.TestTooManyAllocations;
}

// C10: one garment that cannot be built aborted the cloth tick for every
// garment, and again every frame.
test "review_cloth_c10_one_bad_garment_does_not_stop_the_others" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "assets");
    // Three vertices, the second one's x is NaN (bytes 00 00 C0 7F).
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/bad.gltf", .data =
        \\{"asset":{"version":"2.0"},
        \\"buffers":[{"byteLength":36,"uri":"data:application/octet-stream;base64,AAAAAAAAAAAAAAAAAADAfwAAAAAAAAAAAAAAAAAAgD8AAAAA"}],
        \\"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":36,"target":34962}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]}],
        \\"meshes":[{"name":"Bad","primitives":[{"attributes":{"POSITION":0}}]}],
        \\"nodes":[{"name":"Bad","mesh":0}],
        \\"scenes":[{"nodes":[0]}],"scene":0}
    });
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);

    var library = animation.Library.init(alloc);
    defer library.deinit();
    library.setRoot(root_buffer[0..root_len]);

    var world = World.init(alloc);
    defer world.deinit();
    var cloths = system.Cloths.init(alloc, std.testing.io);
    defer cloths.deinit();

    const good = try addSheet(&world, "Good", .{ 0, 1, 0, 0 }, .{ .cols = 4, .rows = 4 });
    var bad_comp = components.Cloth{ .preset = .mesh };
    bad_comp.setMesh("assets/bad.gltf");
    const bad = try addSheet(&world, "Bad", .{ 2, 1, 0, 0 }, bad_comp);

    try cloths.syncStopped(&world, &library);
    for (0..2) |_| try cloths.tick(&world, &library, dt);
    try std.testing.expectEqual(@as(u64, 2), cloths.instanceOf(good).?.ticks);
    // The bad garment shows the default sheet instead, and runs.
    try std.testing.expectEqual(@as(u64, 2), cloths.instanceOf(bad).?.ticks);
}

// C11: the digest stopped after 64 cloths, so a difference in the 65th was
// invisible to replays and to the peers' comparison.
test "review_cloth_c11_digest_covers_every_cloth" {
    const alloc = std.testing.allocator;
    var world = World.init(alloc);
    defer world.deinit();
    var cloths = system.Cloths.init(alloc, std.testing.io);
    defer cloths.deinit();

    var last: world_mod.Entity = undefined;
    for (0..65) |index| {
        last = try addSheet(&world, "Flag", .{ @floatFromInt(index), 1, 0, 0 }, .{ .cols = 2, .rows = 2 });
    }
    try cloths.tick(&world, null, dt);
    const before = cloths.digest();
    cloths.instanceOf(last).?.sim.positions[3][0] += 0.25;
    try std.testing.expect(cloths.digest() != before);
}

// C12: a reset left manually pinned particles pinned (inverse mass 0) while
// clearing their pin flag, so they could never be released again.
test "review_cloth_c12_reset_releases_manual_pins_and_keeps_authored_ones" {
    const alloc = std.testing.allocator;
    const topo = try garment.buildPreset(alloc, .{ .preset = .sheet, .cols = 4, .rows = 4, .pin_mode = .top });
    var sim = try solver.Simulation.init(alloc, topo, .{ .substeps = 2 });
    defer sim.deinit();
    sim.resetToTransform(math.identity());

    const authored: u32 = 0; // top row: pinned by `pin_mode`
    const loose: u32 = 4 * 5 + 2; // bottom row
    try std.testing.expectEqual(@as(f32, 0.0), sim.topology.inv_masses[authored]);
    try std.testing.expect(sim.setPin(loose, .{ 0, 0, 0 }));
    try std.testing.expect(sim.setPin(authored, .{ 0, 0, 0 }));
    sim.resetToTransform(math.identity());

    try std.testing.expectEqual(sim.topology.base_inv_masses[loose], sim.topology.inv_masses[loose]);
    try std.testing.expect(sim.topology.inv_masses[loose] > 0.0);
    try std.testing.expectEqual(@as(f32, 0.0), sim.topology.inv_masses[authored]);
}

// C13: a floating-origin shift moved the cloth but not the cached body mesh
// colliders, so the next frame swept the body across the whole shift.
test "review_cloth_c13_origin_shift_moves_cached_body_meshes" {
    const alloc = std.testing.allocator;
    var world = World.init(alloc);
    defer world.deinit();
    var cloths = system.Cloths.init(alloc, std.testing.io);
    defer cloths.deinit();

    const body = try addMeshBody(&world, "Body", .{ 0, 0, 0, 0 }, "cube");
    _ = try addSheet(&world, "Cape", .{ 0, 1, 0, 0 }, .{ .cols = 3, .rows = 3, .body = body });
    try cloths.tick(&world, null, dt);

    const collider = &cloths.mesh_colliders.values()[0].collider;
    const before_curr = collider.curr_verts[0];
    const before_prev = collider.prev_verts[0];
    cloths.shiftOrigin(.{ 100, 0, -50 });
    try std.testing.expectEqual(before_curr[0] + 100, collider.curr_verts[0][0]);
    try std.testing.expectEqual(before_curr[2] - 50, collider.curr_verts[0][2]);
    try std.testing.expectEqual(before_prev[0] + 100, collider.prev_verts[0][0]);
}

fn openSession(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator) !*ops.Session {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const dir_path = try std.fs.path.join(alloc, &.{ buffer[0..length], "proj" });
    defer alloc.free(dir_path);
    var created = try project_mod.Project.createWithOptions(alloc, dir_path, "empty", "review_cloth", .{ .git = false });
    created.deinit();
    const session = try ops.Session.open(alloc, std.testing.io, dir_path);
    errdefer session.deinit();
    try session.loadDefaultScene();
    return session;
}

// C6: pausing snapped every cloth whose entity had moved since it was built
// back to its rest pose with zero velocity: a pause changed the digest, and
// so did a read-only `cloth_stats` while paused.
test "review_cloth_c6_pause_keeps_the_cloth_where_it_is" {
    if (@import("builtin").target.cpu.arch.isWasm()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session = try openSession(&tmp, alloc);
    defer session.deinit();

    const cape = try addSheet(&session.world, "Cape", .{ 0, 1, 0, 0 }, .{ .cols = 6, .rows = 6 });
    try session.ops().setPlayState(.playing);
    for (0..10) |frame| {
        session.world.getComponentMut(cape, components.Transform).?.position[0] = @as(f32, @floatFromInt(frame)) * 0.05;
        session.tick(dt);
    }
    try session.ops().setPlayState(.paused);
    const paused = session.stateDigest();
    session.tick(dt);
    try std.testing.expectEqual(paused, session.stateDigest());
    const stats = try session.ops().clothStats(alloc);
    ops.Session.freeClothStats(alloc, stats);
    try std.testing.expectEqual(paused, session.stateDigest());
}

// C7: rollback neither refused nor carried a cloth: a taken-back frame kept
// the discarded timeline's cloth, and the restored hidden `cloth.Handle`
// brought back raw pointers to freed instances. A garment is each machine's
// own now: nothing of it is saved, and no handle outlives what it names.
test "review_cloth_c7_rollback_leaves_every_garment_on_its_own_machine" {
    if (@import("builtin").target.cpu.arch.isWasm()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session = try openSession(&tmp, alloc);
    defer session.deinit();

    const cape = try addSheet(&session.world, "Cape", .{ 0, 1, 0, 0 }, .{ .cols = 4, .rows = 4 });
    const flag = try addSheet(&session.world, "Flag", .{ 3, 1, 0, 0 }, .{ .cols = 4, .rows = 4 });
    try session.ops().setPlayState(.playing);
    session.tick(dt);
    var sentence: [state_snapshot.refusal_len]u8 = undefined;
    try std.testing.expect(state_snapshot.physicsRefusal(session, &sentence) == null);
    try state_snapshot.begin(session);
    const save = try state_snapshot.StateSnapshot.capture(alloc, session);
    defer save.destroy(session);

    // A guess in which the flag is lost and the garments move on.
    session.world.destroyEntity(flag);
    for (0..4) |_| session.tick(dt);
    try std.testing.expect(session.cloths.instanceOf(flag) == null);
    const where = session.cloths.instanceOf(cape).?.sim.positions[5];
    try save.restore(session);
    try std.testing.expectEqual(save.digest, session.stateDigest());
    for (session.world.entitiesWith(cloth.Handle)) |entity| {
        const handle = session.world.getComponent(entity, cloth.Handle).?;
        try std.testing.expectEqual(session.cloths.instanceOf(entity), @as(?*cloth.Instance, handle.instance));
    }

    // Ticks that are run again leave the cape where it hangs.
    session.resimulating = true;
    for (0..4) |_| session.tick(dt);
    session.resimulating = false;
    try std.testing.expectEqual(where, session.cloths.instanceOf(cape).?.sim.positions[5]);
    session.tick(dt);
    try std.testing.expect(session.cloths.instanceOf(flag) != null);
    try std.testing.expect(!std.meta.eql(where, session.cloths.instanceOf(cape).?.sim.positions[5]));
    state_snapshot.end(session);
    try std.testing.expect(!session.cloths.for_show);
}

test "a body's collider follows the character's animation layers" {
    const alloc = std.testing.allocator;
    const puppet = @import("../animation/puppet_fixture.zig");
    var project = try puppet.PuppetProject.init();
    defer project.deinit();
    var library = animation.Library.init(alloc);
    defer library.deinit();
    library.setRoot(project.root());

    // How far the body's triangle (on the spine, 0.2 m across) reaches to the
    // side, with the spine held a quarter turn about Y by a layer, and without.
    var reach: [2]f32 = undefined;
    for (&reach, [_]f32{ 0, 1 }) |*out, weight| {
        var world = World.init(alloc);
        defer world.deinit();
        var cloths = system.Cloths.init(alloc, std.testing.io);
        defer cloths.deinit();
        const body = try addMeshBody(&world, "Body", .{ 0, 0, 0, 0 }, "assets/puppet.glb");
        var animator = components.Animator{};
        animator.setClip("Stand");
        try world.setComponent(body, components.Animator, animator);
        var stack = components.AnimationLayers{};
        stack.add("Turn", "Twist").?.weight = weight;
        try world.setComponent(body, components.AnimationLayers, stack);
        _ = try addSheet(&world, "Cape", .{ 0, 3, 0, 0 }, .{ .cols = 3, .rows = 3, .body = body });
        try cloths.tick(&world, &library, dt);
        out.* = -std.math.inf(f32);
        for (cloths.mesh_colliders.values()[0].collider.curr_verts) |vertex| out.* = @max(out.*, vertex[0]);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), reach[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0), reach[1], 1e-3);
}

test "a garment that hangs on a character's skeleton follows its animation layers" {
    const alloc = std.testing.allocator;
    const puppet = @import("../animation/puppet_fixture.zig");
    var project = try puppet.PuppetProject.init();
    defer project.deinit();
    var library = animation.Library.init(alloc);
    defer library.deinit();
    library.setRoot(project.root());

    // The garment is the puppet's own triangle on the spine, 0.2 m across; its
    // reference pose is turned edge-on by a layer, and not without one.
    var reach: [2]f32 = undefined;
    for (&reach, [_]f32{ 0, 1 }) |*out, weight| {
        var world = World.init(alloc);
        defer world.deinit();
        var cloths = system.Cloths.init(alloc, std.testing.io);
        defer cloths.deinit();
        const wearer = try addMeshBody(&world, "Wearer", .{ 0, 0, 0, 0 }, "assets/puppet.glb");
        var animator = components.Animator{};
        animator.setClip("Stand");
        try world.setComponent(wearer, components.Animator, animator);
        var stack = components.AnimationLayers{};
        stack.add("Turn", "Twist").?.weight = weight;
        try world.setComponent(wearer, components.AnimationLayers, stack);
        var vest = components.Cloth{ .preset = .mesh, .skeleton = wearer };
        vest.setMesh("assets/puppet.glb");
        _ = try addSheet(&world, "Vest", .{ 0, 0, 0, 0 }, vest);
        try cloths.tick(&world, &library, dt);
        out.* = -std.math.inf(f32);
        for (cloths.instances.values()[0].sim.pin_curr) |target| out.* = @max(out.*, target[0]);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), reach[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0), reach[1], 1e-3);
}

/// How far along Z the middle of a hung sheet is after a second of `weather`.
fn hungInWind(weather: ?components.Weather, share: f32) !f32 {
    const alloc = std.testing.allocator;
    var world = World.init(alloc);
    defer world.deinit();
    var cloths = system.Cloths.init(alloc, std.testing.io);
    defer cloths.deinit();
    const sheet = try addSheet(&world, "Flag", .{ 0, 2, 0, 0 }, .{ .cols = 8, .rows = 8, .drag = 0.1, .weather_wind = share });
    if (weather) |one| try world.setComponent(try world.createNamedEntity("Weather"), components.Weather, one);
    for (0..60) |_| try cloths.tick(&world, null, dt);
    var sum: f32 = 0;
    const positions = cloths.instanceOf(sheet).?.sim.positions;
    for (positions) |position| sum += position[2];
    return sum / @as(f32, @floatFromInt(positions.len));
}

test "the weather's wind blows a sheet, and one with no share of it hangs as before" {
    // Along Z, at right angles to the sheet.
    const windy = components.Weather{ .kind = .overcast, .wind = 12, .wind_direction = .{ 0, 0, 1, 0 } };
    const still = try hungInWind(null, 1);
    try std.testing.expect(try hungInWind(windy, 1) > still + 0.05);
    try std.testing.expectEqual(still, try hungInWind(windy, 0));
}
