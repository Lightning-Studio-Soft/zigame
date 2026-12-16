/// Tests for clustered forward light culling.
const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const cluster = @import("cluster.zig");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const light_mod = @import("../scene/light/light.zig");

const GpuLight = light_mod.GpuLight;
const ClusterOffset = cluster.ClusterOffset;
const CLUSTER_X = cluster.CLUSTER_X;
const CLUSTER_Y = cluster.CLUSTER_Y;
const CLUSTER_Z = cluster.CLUSTER_Z;
const TOTAL_CLUSTERS = cluster.TOTAL_CLUSTERS;

test "cluster grid dimensions" {
    try expect(CLUSTER_X == 16);
    try expect(CLUSTER_Y == 9);
    try expect(CLUSTER_Z == 24);
    try expect(TOTAL_CLUSTERS == 16 * 9 * 24);
}

test "ClusterOffset is 8 bytes" {
    try expect(@sizeOf(ClusterOffset) == 8);
}

test "depthToSlice returns 0 for near plane" {
    const params = cluster.clusterParams(0.1, 100.0, 1920.0, 1080.0);
    try expect(cluster.depthToSlice(0.1, params) == 0);
    try expect(cluster.depthToSlice(0.05, params) == 0);
}

test "depthToSlice returns max for far plane" {
    const params = cluster.clusterParams(0.1, 100.0, 1920.0, 1080.0);
    try expect(cluster.depthToSlice(100.0, params) == CLUSTER_Z - 1);
    try expect(cluster.depthToSlice(200.0, params) == CLUSTER_Z - 1);
}

test "depthToSlice is monotonic" {
    const params = cluster.clusterParams(0.1, 100.0, 1920.0, 1080.0);
    var prev: u32 = 0;
    var d: f32 = 0.2;
    while (d < 99.0) : (d *= 1.5) {
        const slice = cluster.depthToSlice(d, params);
        try expect(slice >= prev);
        prev = slice;
    }
}

test "assignLights with no lights produces empty indices" {
    const params = cluster.clusterParams(0.1, 100.0, 1920.0, 1080.0);
    const view = zm.identity();
    const proj = math.perspectiveFovRh(math.toRadians(60.0), 16.0 / 9.0, 0.1, 100.0);
    const inv_proj = zm.inverse(proj);

    var data = try cluster.assignLights(std.testing.allocator, &.{}, view, inv_proj, params);
    defer data.deinit();

    // All clusters should have count=0
    for (data.offsets) |off| {
        try expect(off.count == 0);
    }
}

test "assignLights directional light affects all clusters" {
    const params = cluster.clusterParams(0.1, 100.0, 1920.0, 1080.0);
    const view = zm.identity();
    const proj = math.perspectiveFovRh(math.toRadians(60.0), 16.0 / 9.0, 0.1, 100.0);
    const inv_proj = zm.inverse(proj);

    const dir_light = GpuLight{
        .dir_x = 0.0,
        .dir_y = -1.0,
        .dir_z = 0.0,
        .dir_w = 0.0, // kind = directional
        .col_r = 1.0,
        .col_g = 1.0,
        .col_b = 1.0,
        .col_w = 1.0,
    };

    var data = try cluster.assignLights(std.testing.allocator, &.{dir_light}, view, inv_proj, params);
    defer data.deinit();

    // Every cluster should have exactly 1 light
    for (data.offsets) |off| {
        try expect(off.count == 1);
    }
    try expect(data.light_indices.len == TOTAL_CLUSTERS);
}

test "assignLights point light affects subset of clusters" {
    const params = cluster.clusterParams(0.1, 100.0, 1920.0, 1080.0);
    const view = zm.identity();
    const proj = math.perspectiveFovRh(math.toRadians(60.0), 16.0 / 9.0, 0.1, 100.0);
    const inv_proj = zm.inverse(proj);

    // Point light at origin with range 5 — should NOT affect all clusters
    const point_light = GpuLight{
        .dir_w = 1.0, // kind = point
        .col_r = 1.0,
        .col_g = 1.0,
        .col_b = 1.0,
        .col_w = 1.0,
        .pos_x = 0.0,
        .pos_y = 0.0,
        .pos_z = -5.0, // in front of camera (view space z is negative)
        .pos_w = 5.0, // range
    };

    var data = try cluster.assignLights(std.testing.allocator, &.{point_light}, view, inv_proj, params);
    defer data.deinit();

    // Should affect some but not all clusters
    var total_affected: u32 = 0;
    for (data.offsets) |off| {
        total_affected += off.count;
    }
    try expect(total_affected > 0);
    try expect(total_affected < TOTAL_CLUSTERS);
}

test "assignLights handles 1000 lights" {
    const params = cluster.clusterParams(0.1, 200.0, 1920.0, 1080.0);
    const view = zm.identity();
    const proj = math.perspectiveFovRh(math.toRadians(60.0), 16.0 / 9.0, 0.1, 200.0);
    const inv_proj = zm.inverse(proj);

    // Create 1000 point lights spread across the scene
    var lights: [1000]GpuLight = undefined;
    for (0..1000) |i| {
        const fi: f32 = @floatFromInt(i);
        lights[i] = GpuLight{
            .dir_w = 1.0, // point
            .col_r = 1.0,
            .col_g = 1.0,
            .col_b = 1.0,
            .col_w = 1.0,
            .pos_x = @sin(fi * 0.1) * 20.0,
            .pos_y = @cos(fi * 0.2) * 10.0,
            .pos_z = -(fi * 0.15 + 1.0), // spread along Z
            .pos_w = 3.0, // range
        };
    }

    var data = try cluster.assignLights(std.testing.allocator, &lights, view, inv_proj, params);
    defer data.deinit();

    // Verify structure is valid: offsets are monotonically increasing
    var prev_end: u32 = 0;
    for (data.offsets) |off| {
        try expect(off.offset == prev_end);
        prev_end = off.offset + off.count;
    }
    try expect(prev_end == data.light_indices.len);
}

// ─── The near catch-all ─────────────────────────────────────────────────────
//
// `depthToSlice` and the shader both put every fragment closer than
// `effective_near` (z_near + 9.5 m — most of a scene) into slice 0, so slice 0
// is a CATCH-ALL. `sliceDepthRange` decides the box a light is culled against,
// and it used to start slice 0 at `effective_near` as well: the near region
// belonged to no cluster volume, and a light in it was assigned to nothing.

test "slice 0 covers everything nearer than the first log boundary" {
    const params = cluster.clusterParams(0.1, 100.0, 1920.0, 1080.0);

    // The depths `depthToSlice` calls slice 0…
    try expectEqual(@as(u32, 0), cluster.depthToSlice(0.2, params));
    try expectEqual(@as(u32, 0), cluster.depthToSlice(2.0, params));
    try expectEqual(@as(u32, 0), cluster.depthToSlice(9.0, params));

    // …are inside the volume slice 0 is culled against. (Red before the fix:
    // that volume began at 9.6, so a fragment 2 m from the camera sat in a
    // cluster whose light list was built for a box it is not in.)
    const range = cluster.sliceDepthRange(0, params);
    try expectEqual(@as(f32, 0.1), range[0]);
    try expect(range[1] > 9.6);
    try expect(range[0] <= 0.2);
}

test "a point light close to the camera reaches the clusters it lights" {
    const params = cluster.clusterParams(0.1, 100.0, 64.0, 64.0);
    const view = zm.identity();
    const proj = math.perspectiveFovRh(math.toRadians(60.0), 1.0, 0.1, 100.0);
    const inv_proj = zm.inverse(proj);

    // One metre in front of the camera, reaching 8 — a lamp in a room, and the
    // exact light a render test found black on a real device: it was assigned
    // to ZERO clusters, because its sphere (depth 0 to 9) never reached the
    // 9.6 m where slice 0's box used to start.
    const lamp = GpuLight{
        .dir_w = 1.0, // kind = point
        .col_r = 1.0,
        .col_g = 1.0,
        .col_b = 1.0,
        .col_w = 1.0,
        .pos_x = 0.0,
        .pos_y = 0.0,
        .pos_z = -1.0, // view space Z is negative in front of the camera
        .pos_w = 8.0, // range
    };

    var data = try cluster.assignLights(std.testing.allocator, &.{lamp}, view, inv_proj, params);
    defer data.deinit();

    var affected: u32 = 0;
    for (data.offsets) |off| affected += off.count;
    try expect(affected > 0);
    // …and it is a subset: a point light is not a directional one.
    try expect(affected < TOTAL_CLUSTERS);

    // The cluster the fragments in front of the camera land in is one of them:
    // a light list that misses the middle of the screen is the black cube.
    const middle = 8 + 4 * cluster.CLUSTER_X + cluster.depthToSlice(2.0, params) * cluster.CLUSTER_X * cluster.CLUSTER_Y;
    try expect(data.offsets[middle].count > 0);
}

test "a light behind the far plane still reaches nothing" {
    // The fix widened slice 0; it must not have made the culling useless.
    const params = cluster.clusterParams(0.1, 100.0, 64.0, 64.0);
    const view = zm.identity();
    const proj = math.perspectiveFovRh(math.toRadians(60.0), 1.0, 0.1, 100.0);
    const inv_proj = zm.inverse(proj);

    const behind = GpuLight{
        .dir_w = 1.0,
        .col_w = 1.0,
        .pos_z = 300.0, // behind the camera, out of the frustum
        .pos_w = 2.0,
    };
    var data = try cluster.assignLights(std.testing.allocator, &.{behind}, view, inv_proj, params);
    defer data.deinit();
    var affected: u32 = 0;
    for (data.offsets) |off| affected += off.count;
    try expectEqual(@as(u32, 0), affected);
}
