const std = @import("std");
const flow_field = @import("flow_field.zig");

const FlowField = flow_field.FlowField;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

test "cells, centres and the clamp" {
    var field = try FlowField.init(allocator, 4, 3, 2, -4, -3);
    defer field.deinit();
    try expectEqual(@as(usize, 12), field.cellCount());
    try expectEqual(@as(?u32, 0), field.cellOf(-3.9, -2.9));
    try expectEqual(@as(?u32, 11), field.cellOf(3.9, 2.9));
    try expectEqual(@as(?u32, null), field.cellOf(4.1, 0));
    try expectEqual(@as(?u32, null), field.cellOf(0, -3.1));
    try expectEqual(@as(u32, 3), field.clampedCellOf(100, -100));
    try expectEqual(@as(u32, 0), field.clampedCellOf(std.math.nan(f32), -100));
    const centre = field.cellCentre(5);
    try expectEqual(@as(f32, -1), centre[0]);
    try expectEqual(@as(f32, 0), centre[1]);
}

/// The neighbour of `cell` one step along `axis` (0: x, 1: z) toward `sign`.
fn stepped(field: *const FlowField, cell: u32, axis: usize, sign: f32) ?u32 {
    const cx: i32 = @intCast(field.cellX(cell));
    const cz: i32 = @intCast(field.cellZ(cell));
    const delta: i32 = if (sign > 0) 1 else -1;
    const nx = if (axis == 0) cx + delta else cx;
    const nz = if (axis == 1) cz + delta else cz;
    if (nx < 0 or nz < 0 or nx >= field.width or nz >= field.height) return null;
    return @as(u32, @intCast(nz)) * field.width + @as(u32, @intCast(nx));
}

test "the distance grows from the target and every direction points downhill" {
    var field = try FlowField.init(allocator, 10, 10, 1, 0, 0);
    defer field.deinit();
    try field.setTargets(&.{field.cellOf(9.5, 4.5).?});
    try expect(try field.rebuildIfDirty());
    try expect(!try field.rebuildIfDirty());
    try expectEqual(@as(u32, 1), field.rebuilds);
    try expectEqual(@as(f32, 0), field.distance[field.cellOf(9.5, 4.5).?]);
    // One cell west is one cell's cost.
    try expectEqual(@as(f32, 1), field.distance[field.cellOf(8.5, 4.5).?]);
    // A diagonal neighbour is √2 away: the diagonal stencil.
    try std.testing.expectApproxEqAbs(@as(f32, 1.4142135), field.distance[field.cellOf(8.5, 5.5).?], 1e-5);
    for (0..field.cellCount()) |index| {
        const cell: u32 = @intCast(index);
        const direction = field.directionAt(cell);
        if (field.isTarget(cell)) {
            try expectEqual(@as(f32, 0), direction[0]);
            try expectEqual(@as(f32, 0), direction[1]);
            continue;
        }
        // A unit vector…
        try std.testing.expectApproxEqAbs(@as(f32, 1), direction[0] * direction[0] + direction[1] * direction[1], 1e-5);
        // …whose every non-zero component steps to a nearer cell.
        for (0..2) |axis| {
            if (direction[axis] == 0) continue;
            const next = stepped(&field, cell, axis, direction[axis]).?;
            try expect(field.distance[next] < field.distance[cell]);
        }
    }
    // From the far west the direction is east.
    const dir = field.directionAt(field.cellOf(0.5, 4.5).?);
    try expect(dir[0] > 0.99);
}

test "a wall is routed around, a direction never steps into it, and an enclosed cell is unreachable" {
    var field = try FlowField.init(allocator, 9, 9, 1, 0, 0);
    defer field.deinit();
    try field.setTargets(&.{field.cellOf(8.5, 4.5).?});
    // A wall at x = 4 from z = 0 to z = 6 (open at the north end).
    field.blockBox(4, 0, 5, 7, 2);
    try expect(try field.rebuildIfDirty());
    const west = field.distance[field.cellOf(3.5, 4.5).?];
    const east = field.distance[field.cellOf(5.5, 4.5).?];
    // Straight across would be 2 cells; around the wall is many more.
    try expect(west > east + 4);
    // A cell right against the wall sends north (toward the gap), not east.
    const against = field.directionAt(field.cellOf(3.5, 4.5).?);
    try expect(against[1] > 0);
    try expect(against[0] <= 0.71);
    try expect(field.isBlocked(field.cellOf(4.5, 3.5).?));
    try expectEqual(@as(f32, 2), field.top[field.cellOf(4.5, 3.5).?]);
    // No direction's component along an axis steps into a blocked cell.
    for (0..field.cellCount()) |index| {
        const cell: u32 = @intCast(index);
        const direction = field.directionAt(cell);
        for (0..2) |axis| {
            if (direction[axis] == 0) continue;
            try expect(!field.isBlocked(stepped(&field, cell, axis, direction[axis]).?));
        }
    }

    // Box the target in: everything outside is unreachable and sends nowhere.
    field.blockBox(7, 3, 8, 6, 2);
    field.blockBox(7, 3, 9, 4, 2);
    field.blockBox(7, 5, 9, 6, 2);
    try expect(try field.rebuildIfDirty());
    try expect(!field.isReachable(field.cellOf(0.5, 0.5).?));
    try expectEqual(flow_field.unreachable_distance, field.distance[field.cellOf(0.5, 0.5).?]);
    try expectEqual(@as(f32, 0), field.directionAt(field.cellOf(0.5, 0.5).?)[0]);
    try expectEqual(@as(f32, 0), field.distance[field.cellOf(8.5, 4.5).?]);
}

test "the same targets again are not a rebuild; a changed cost is" {
    var field = try FlowField.init(allocator, 6, 6, 1, 0, 0);
    defer field.deinit();
    try field.setTargets(&.{ 3, 3, 9 });
    try expectEqual(@as(usize, 2), field.targets.items.len);
    _ = try field.rebuildIfDirty();
    try field.setTargets(&.{ 9, 3 });
    try expect(!try field.rebuildIfDirty());
    try field.setTargets(&.{9});
    try expect(try field.rebuildIfDirty());
    field.block(20, 1);
    try expect(try field.rebuildIfDirty());
    field.clearObstacles();
    try expect(try field.rebuildIfDirty());
    try expect(!field.isBlocked(20));
}

/// The largest angle, in degrees, between a cell's direction and the straight
/// line from its centre to `goal`, over every cell further than `min_cells`
/// cells from it that the field sends anywhere.
fn worstAngleToward(field: *const FlowField, goal: [2]f32, min_cells: f32) f32 {
    var worst_cos: f32 = 1;
    for (0..field.cellCount()) |index| {
        const cell: u32 = @intCast(index);
        const direction = field.directionAt(cell);
        if (direction[0] == 0 and direction[1] == 0) continue;
        const centre = field.cellCentre(cell);
        const dx = goal[0] - centre[0];
        const dz = goal[1] - centre[1];
        const length = @sqrt(dx * dx + dz * dz);
        if (length < min_cells * field.cell_size) continue;
        const cosine = (direction[0] * dx + direction[1] * dz) / length;
        worst_cos = @min(worst_cos, cosine);
    }
    return std.math.radiansToDegrees(std.math.acos(@min(@max(worst_cos, -1), 1)));
}

test "an open field sends every cell straight at the target, not along eight lanes" {
    // The funnel the live demo showed (docs/SCALE.md → "What is left"): eight
    // directions make the way to one point run diagonally to its row, then
    // along it. Distances by fast marching send a unit where the target IS.
    var field = try FlowField.init(allocator, 64, 64, 1, 0, 0);
    defer field.deinit();
    try field.setTargets(&.{field.cellOf(60.5, 32.5).?});
    _ = try field.rebuildIfDirty();
    const worst = worstAngleToward(&field, .{ 60.5, 32.5 }, 3);
    const far = worstAngleToward(&field, .{ 60.5, 32.5 }, 10);
    std.debug.print("\nflow field: worst angle to the target over an open 64 x 64 field: {d:.2} degrees (3+ cells away), {d:.2} (10+)\n", .{ worst, far });
    // Eight directions were 44° off three cells out and 22.5° anywhere.
    try expect(worst < 6);
    try expect(far < 4);
}

test "a blocked target is an area: the cells around it lead into it from every side" {
    // A base with a collider blocks its own cells. Every cell it covers is a
    // target, and the open cells around its whole footprint lead into it.
    var field = try FlowField.init(allocator, 40, 40, 1, 0, 0);
    defer field.deinit();
    field.blockBox(26, 16, 34, 24, 4);
    var targets: std.ArrayList(u32) = .empty;
    defer targets.deinit(allocator);
    for (0..field.cellCount()) |index| {
        const cell: u32 = @intCast(index);
        if (field.isBlocked(cell)) try targets.append(allocator, cell);
    }
    try field.setTargets(targets.items);
    _ = try field.rebuildIfDirty();
    // Every open cell is sent somewhere.
    var open: u32 = 0;
    var sent: u32 = 0;
    for (0..field.cellCount()) |index| {
        const cell: u32 = @intCast(index);
        if (field.isBlocked(cell)) continue;
        open += 1;
        const direction = field.directionAt(cell);
        if (direction[0] != 0 or direction[1] != 0) sent += 1;
    }
    try expectEqual(open, sent);
    // Along the whole west face the cell beside it points east, into it —
    // not toward one corner or the middle.
    var z: f32 = 16.5;
    while (z < 24) : (z += 1) {
        const direction = field.directionAt(field.cellOf(25.5, z).?);
        try expect(direction[0] > 0.9);
    }
    // And from the north the cells above it point south.
    const north = field.directionAt(field.cellOf(30.5, 25.5).?);
    try expect(north[1] < -0.9);
}

test "a 512 m region's field (256 x 256 cells, a wall and a base's area) marches in one go, and again after a turret lands" {
    // What a turret placed mid-game costs: one march of the whole field.
    // Printed, not asserted (wall-clock; docs/SCALE.md records the number).
    var field = try FlowField.init(allocator, 256, 256, 2, -256, -256);
    defer field.deinit();
    field.blockBox(-2, -240, 2, -20, 3);
    field.blockBox(-2, 20, 2, 240, 3);
    field.blockBox(170, -6, 182, 6, 6);
    var targets: std.ArrayList(u32) = .empty;
    defer targets.deinit(allocator);
    for (0..field.cellCount()) |index| {
        const centre = field.cellCentre(@intCast(index));
        if (centre[0] >= 170 and centre[0] < 182 and centre[1] >= -6 and centre[1] < 6) try targets.append(allocator, @intCast(index));
    }
    try field.setTargets(targets.items);
    var clock = std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds;
    try expect(try field.rebuildIfDirty());
    const first_ns = std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds - clock;
    field.blockBox(40, -2, 43, 2, 2.5);
    clock = std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds;
    try expect(try field.rebuildIfDirty());
    const again_ns = std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds - clock;
    std.debug.print("\nflow field: 65,536 cells marched in {d:.2} ms, again after a turret in {d:.2} ms [{s}]\n", .{
        @as(f64, @floatFromInt(first_ns)) / std.time.ns_per_ms,
        @as(f64, @floatFromInt(again_ns)) / std.time.ns_per_ms,
        @tagName(@import("builtin").mode),
    });
    // Every open cell west of the wall still finds the base, through the gap.
    try expect(field.isReachable(field.cellOf(-200, 100).?));
    try expectEqual(@as(u32, 2), field.rebuilds);
}

test "ground slopes cost more and a cliff blocks" {
    try expectEqual(@as(u8, 1), flow_field.slopeCost(0, 1));
    try expectEqual(@as(u8, 1), flow_field.slopeCost(0.05, 1));
    try expectEqual(@as(u8, 3), flow_field.slopeCost(0.25, 1));
    try expectEqual(flow_field.blocked_cost, flow_field.slopeCost(1, 1));
    try expectEqual(flow_field.blocked_cost, flow_field.slopeCost(5, 1));
    try expectEqual(@as(u8, 1), flow_field.slopeCost(std.math.nan(f32), 1));

    var field = try FlowField.init(allocator, 4, 1, 1, 0, 0);
    defer field.deinit();
    // Heights 0, 0, 0.5, 3: the third cell is a slope, the last a cliff.
    field.setGround(&.{ 0, 0, 0.5, 3 }, 1);
    try expectEqual(@as(u8, 1), field.cost[0]);
    try expectEqual(@as(u8, 6), field.cost[1]);
    try expectEqual(flow_field.blocked_cost, field.cost[2]);
    try expectEqual(flow_field.blocked_cost, field.cost[3]);
    try expectEqual(@as(f32, 3), field.top[3]);
    // A slope's cost is the base an obstacle is laid over and cleared back to.
    field.block(0, 4);
    field.clearObstacles();
    try expectEqual(@as(u8, 1), field.cost[0]);
    try expectEqual(@as(f32, 0), field.top[0]);
}

test "adversarial: FlowField refuses a multi-million-cell grid before allocating gigabytes" {
    if (FlowField.init(allocator, 2048, 2048, 0.25, 0, 0)) |built| {
        var owned = built;
        owned.deinit();
        return error.AcceptedOversizedGrid;
    } else |_| {}

    var small = try FlowField.init(allocator, 8, 8, 1, 0, 0);
    defer small.deinit();
    try expectEqual(@as(?u32, null), small.cellOf(1e12, 0));
    try expectEqual(@as(?u32, null), small.cellOf(0, std.math.inf(f32)));
    try expectEqual(@as(?u32, null), small.cellOf(std.math.nan(f32), 0));
}
