//! Tile-map streaming's arithmetic (`assets/tilemap_chunks.zig`) in the fast
//! tier: which chunks a camera sees — the quadtree walk agrees with testing
//! every chunk one by one, and no cell whose centre is on screen is ever left
//! out — which ones a crowded view keeps, and which built ones are evicted.
const std = @import("std");
const chunks = @import("tilemap_chunks.zig");
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const Placement = chunks.Placement;

/// The map as the renderer places it at the origin with identity rotation,
/// one-metre cells.
fn flatMap(width: u32, height: u32) Placement {
    return .{ .origin = .{ 0, 0, 0 }, .axis_x = .{ 1, 0, 0 }, .axis_y = .{ 0, 1, 0 }, .grid_width = width, .grid_height = height };
}

/// The view-projection `world_renderer.EntityCamera` builds (row vectors).
fn orthoView(at: [2]f32, half_height: f32, aspect: f32) math.Mat {
    const eye = math.vec3(at[0], at[1], 10);
    const view = math.lookAtRh(eye, eye + math.vec3(0, 0, -1), math.vec3_up);
    const proj = math.orthographicOffCenterRh(-half_height * aspect, half_height * aspect, half_height, -half_height, 0.1, 100);
    return math.mul(view, proj);
}

fn perspectiveView(eye: math.Vec, target: math.Vec, aspect: f32) math.Mat {
    const view = math.lookAtRh(eye, target, math.vec3_up);
    const proj = math.perspectiveFovRh(math.toRadians(55), aspect, 0.1, 400);
    return math.mul(view, proj);
}

/// Every chunk tested on its own: what the quadtree must agree with.
fn bruteForce(frustum: chunks.Frustum, placement: Placement, out: *std.ArrayList(u32)) !void {
    const total = placement.chunksX() * placement.chunksY();
    for (0..total) |index| {
        const id: u32 = @intCast(index);
        const range = chunks.chunkRange(placement, id);
        if (frustum.intersects(placement.boxOf(range.col0, range.col1, range.row0, range.row1))) try out.append(allocator, id);
    }
}

fn expectSameChunks(view_proj: math.Mat, placement: Placement) !usize {
    const frustum = chunks.Frustum.fromViewProj(view_proj);
    var walked: std.ArrayList(u32) = .empty;
    defer walked.deinit(allocator);
    var every: std.ArrayList(u32) = .empty;
    defer every.deinit(allocator);
    try chunks.visibleChunks(allocator, frustum, placement, &walked);
    try bruteForce(frustum, placement, &every);
    try std.testing.expectEqualSlices(u32, every.items, walked.items);
    return walked.items.len;
}

test "a map streams only past the threshold" {
    const options = chunks.Options{};
    try std.testing.expect(!chunks.streams(256, 256, options));
    try std.testing.expect(chunks.streams(257, 256, options));
    try std.testing.expect(chunks.streams(4096, 4096, options));
    try std.testing.expect(chunks.streams(4, 4, .{ .stream_above_cells = 0 }));
}

test "chunks cover the map exactly, the last row and column cut short" {
    const placement = flatMap(70, 40);
    try std.testing.expectEqual(@as(u32, 3), placement.chunksX());
    try std.testing.expectEqual(@as(u32, 2), placement.chunksY());
    var covered: usize = 0;
    for (0..6) |id| covered += chunks.chunkRange(placement, @intCast(id)).cellCount();
    try std.testing.expectEqual(@as(usize, 70 * 40), covered);
    const corner = chunks.chunkRange(placement, 5);
    try std.testing.expectEqual(chunks.Range{ .col0 = 64, .col1 = 70, .row0 = 32, .row1 = 40 }, corner);
}

test "an orthographic view of a 4096 map sees the few chunks under it, the quadtree agrees with every chunk tested" {
    const placement = flatMap(4096, 4096);
    // 36 x 20 metres around (100, 100): x 82..118 is chunks 2..3; y 90..110 is
    // rows 3986..4006, chunks 124..125 — four chunks of sixteen thousand.
    const seen = try expectSameChunks(orthoView(.{ 100, 100 }, 10, 16.0 / 9.0), placement);
    try std.testing.expectEqual(@as(usize, 4), seen);
    // The far corner and the middle, same story.
    try std.testing.expect(try expectSameChunks(orthoView(.{ 4090, 5 }, 10, 16.0 / 9.0), placement) <= 4);
    try std.testing.expect(try expectSameChunks(orthoView(.{ 2048, 2048 }, 40, 1), placement) <= 16);
    // Off the map entirely: nothing.
    try std.testing.expectEqual(@as(usize, 0), try expectSameChunks(orthoView(.{ -500, -500 }, 10, 1), placement));
}

test "a tilted perspective view agrees with every chunk tested, rotation and scale included" {
    var placement = flatMap(1024, 512);
    // Scaled x2, turned 30 degrees about Z, lifted.
    const angle = math.toRadians(30);
    placement.axis_x = .{ 2 * @cos(angle), 2 * @sin(angle), 0 };
    placement.axis_y = .{ -2 * @sin(angle), 2 * @cos(angle), 0 };
    placement.origin = .{ 40, -20, 3 };
    const seen = try expectSameChunks(perspectiveView(math.vec3(300, 200, 60), math.vec3(420, 380, 0), 16.0 / 9.0), placement);
    try std.testing.expect(seen > 0);
    try std.testing.expect(seen < placement.chunksX() * placement.chunksY());
}

test "no cell whose centre is on screen is left out of the visible chunks" {
    const placement = flatMap(512, 512);
    const views = [_]math.Mat{
        orthoView(.{ 200, 300 }, 12, 16.0 / 9.0),
        perspectiveView(math.vec3(256, 100, 40), math.vec3(256, 260, 0), 16.0 / 9.0),
        perspectiveView(math.vec3(10, 10, 5), math.vec3(200, 150, 0), 1),
    };
    for (views) |view_proj| {
        var visible: std.ArrayList(u32) = .empty;
        defer visible.deinit(allocator);
        try chunks.visibleChunks(allocator, chunks.Frustum.fromViewProj(view_proj), placement, &visible);
        var on_screen: usize = 0;
        var row: u32 = 0;
        while (row < placement.grid_height) : (row += 3) {
            var col: u32 = 0;
            while (col < placement.grid_width) : (col += 3) {
                const x: f32 = @as(f32, @floatFromInt(col)) + 0.5;
                const y: f32 = @as(f32, @floatFromInt(placement.grid_height - 1 - row)) + 0.5;
                const clip = math.mul(math.vec4(x, y, 0, 1), view_proj);
                if (clip[3] <= 0) continue;
                const ndc = [3]f32{ clip[0] / clip[3], clip[1] / clip[3], clip[2] / clip[3] };
                if (@abs(ndc[0]) > 1 or @abs(ndc[1]) > 1 or ndc[2] < 0 or ndc[2] > 1) continue;
                on_screen += 1;
                const id = (row / chunks.chunk_cells) * placement.chunksX() + col / chunks.chunk_cells;
                try std.testing.expect(std.mem.indexOfScalar(u32, visible.items, id) != null);
            }
        }
        try std.testing.expect(on_screen > 0);
    }
}

test "a crowded view keeps the chunks nearest the eye, still in ascending order" {
    const placement = flatMap(256, 256);
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(allocator);
    for (0..64) |id| try ids.append(allocator, @intCast(id));
    // The eye over the top-left corner (row 0 is the top: y near 256).
    const dropped = try chunks.keepNearest(allocator, placement, &ids, .{ 0, 256, 10 }, 3);
    try std.testing.expectEqual(@as(usize, 61), dropped);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 8 }, ids.items);
}

test "resident chunks: the least recently drawn go first, and never one drawn this frame" {
    const Resident = chunks.Resident(u64);
    var resident = Resident{};
    defer resident.deinit(allocator);
    for (0..4) |id| {
        const entries = try allocator.alloc(u64, 10);
        @memset(entries, id);
        try resident.put(allocator, @intCast(id), entries, id);
    }
    try std.testing.expectEqual(@as(usize, 40), resident.entryCount());
    try std.testing.expectEqual(@as(u64, 4), resident.builds);
    // Chunk 0 drawn again on frame 9: now 1 is the oldest.
    try std.testing.expect(resident.get(0, 9) != null);
    resident.evict(allocator, 2, 9);
    try std.testing.expectEqual(@as(u32, 2), resident.chunks.count());
    try std.testing.expect(resident.get(1, 9) == null);
    try std.testing.expect(resident.get(2, 9) == null);
    try std.testing.expect(resident.chunks.contains(0));
    try std.testing.expect(resident.chunks.contains(3));
    // Everything drawn this frame stays, even over budget.
    try std.testing.expect(resident.get(3, 9) != null);
    resident.evict(allocator, 0, 9);
    try std.testing.expectEqual(@as(u32, 2), resident.chunks.count());
    resident.evict(allocator, 0, 10);
    try std.testing.expectEqual(@as(u32, 0), resident.chunks.count());
}
