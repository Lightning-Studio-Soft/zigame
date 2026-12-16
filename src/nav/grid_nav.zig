//! Deterministic 2D/XZ grid A* pathfinder built from static `Collider`s and
//! solid `Tilemap` cells. Pure Zig (core tier, wasm32/WASI clean) with bounded
//! grid dimensions and expansion count, exposed to Lua via `zigame.nav.find_path`.
const std = @import("std");
const zm = @import("zmath");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const tilemap_asset = @import("../assets/tilemap.zig");
const math = @import("../math/vec.zig");

pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const Allocator = std.mem.Allocator;

/// Navigation plane: `.xz` for 3D ground levels, `.xy` for 2D grid/top-down levels.
pub const Plane = enum { xz, xy };

/// Optional lookup hook so `findPath` can also rasterize solid `Tilemap` grids
/// without duplicating disk I/O in the core nav module.
pub const TileLookup = struct {
    ctx: *anyopaque,
    get: *const fn (ctx: *anyopaque, path: []const u8) ?*const tilemap_asset.TileGrid,
};

/// Pathfinding configuration.
pub const Options = struct {
    cell_size: f32 = 1.0,
    agent_radius: f32 = 0.35,
    agent_height: f32 = 1.8,
    margin: f32 = 12.0,
    bounds: ?[4]f32 = null,
    max_nodes: u32 = 4096,
    diagonal: bool = true,
    simplify: bool = true,
    plane: Plane = .xz,
    ignore: []const Entity = &.{},
    tiles: ?TileLookup = null,
};

/// Maximum cells per axis (`128 x 128 = 16,384` cells).
pub const max_dim: u32 = 128;

/// The farthest an end, a bound, a margin or a radius may be, in metres
/// (10,000 km). Anything past it, infinite or NaN is no path: `find_path` is
/// in the read-only Lua whitelist, so a stranger's script picks these numbers
/// (pre-release review, 2026-12).
pub const max_coordinate: f32 = 1e7;

/// False for NaN, ±inf and anything past `max_coordinate`.
fn usable(value: f32) bool {
    return @abs(value) <= max_coordinate;
}

/// `floor((value - origin) / step)`, the same f32 arithmetic as always, held
/// to `lo..hi` BEFORE it becomes an integer: a static collider at 1e19 m or an
/// infinite edge panicked `@intFromFloat` on every `find_path`. Null for NaN.
fn cellOf(value: f32, origin: f32, step: f32, lo: i64, hi: i64) ?i64 {
    const raw = @floor((value - origin) / step);
    if (std.math.isNan(raw)) return null;
    if (raw <= @as(f32, @floatFromInt(lo))) return lo;
    if (raw >= @as(f32, @floatFromInt(hi))) return hi;
    return @intFromFloat(raw);
}

/// Cells along one axis, `ceil(span / cell)` in `1..max_dim`, checked before
/// it becomes an integer.
fn cellCount(span: f32, cell: f32) u32 {
    const cells = @ceil(span / cell);
    if (!(cells > 1)) return 1;
    if (cells >= @as(f32, @floatFromInt(max_dim))) return max_dim;
    return @intFromFloat(cells);
}

/// The tiles `[lo, hi)` of one axis a value range touches: `value` floored and
/// held to `0..limit` (NaN is 0, so a map at a NaN position draws nothing).
fn tileSpan(value: f32, limit: u32) u32 {
    if (!(value > 0)) return 0;
    if (value >= @as(f32, @floatFromInt(limit))) return limit;
    return @intFromFloat(@floor(value));
}

const Node = struct {
    index: u32,
    f: f32,
    h: f32,
};

fn nodeLess(_: void, a: Node, b: Node) std.math.Order {
    if (a.f < b.f) return .lt;
    if (a.f > b.f) return .gt;
    if (a.h < b.h) return .lt;
    if (a.h > b.h) return .gt;
    return std.math.order(a.index, b.index);
}

fn planeCoords(v: math.Vec, plane: Plane) [2]f32 {
    return switch (plane) {
        .xz => .{ v[0], v[2] },
        .xy => .{ v[0], v[1] },
    };
}

fn fromPlane(u: f32, v: f32, fixed: f32, plane: Plane) math.Vec {
    return switch (plane) {
        .xz => math.vec3(u, fixed, v),
        .xy => math.vec3(u, v, fixed),
    };
}

fn isIgnored(ignore: []const Entity, entity: Entity) bool {
    for (ignore) |candidate| {
        if (candidate == entity) return true;
    }
    return false;
}

fn colliderIsSolidObstacle(world: *const World, entity: Entity, col: components.Collider) bool {
    if (!col.enabled or col.one_way) return false;
    if (world.getComponent(entity, components.Trigger) != null) return false;
    if (world.getComponent(entity, components.CharacterBody) != null) return false;
    if (world.getComponent(entity, components.RigidBody)) |rb| {
        if (rb.motion == .dynamic or rb.is_trigger) return false;
    }
    return true;
}

fn tileIsSolid(settings: components.Tilemap, tile: i32) bool {
    return switch (settings.solid) {
        .none => false,
        .filled => tile >= 0,
        .range => tile >= settings.solid_first and tile <= settings.solid_last,
    };
}

/// Find a deterministic collision-free path from `from` to `to` across static
/// world geometry. Returns owned slice of waypoints (including start and goal)
/// or `null` when unreachable. Caller frees returned slice with `allocator`.
pub fn findPath(
    allocator: Allocator,
    world: *const World,
    from: math.Vec,
    to: math.Vec,
    options: Options,
) error{OutOfMemory}!?[]math.Vec {
    const cell = std.math.clamp(options.cell_size, 0.1, 64.0);
    const start_uv = planeCoords(from, options.plane);
    const goal_uv = planeCoords(to, options.plane);
    const fixed_axis: f32 = switch (options.plane) {
        .xz => from[1],
        .xy => from[2],
    };
    // A stranger's numbers: an end, a bound, a margin or a radius that is not
    // finite or is past `max_coordinate` is no path, never a panic.
    if (!usable(start_uv[0]) or !usable(start_uv[1]) or !usable(goal_uv[0]) or !usable(goal_uv[1]) or !usable(fixed_axis)) return null;
    if (!(options.agent_radius <= max_coordinate) or !(options.margin <= max_coordinate)) return null;
    if (options.bounds) |b| {
        for (b) |edge| if (!usable(edge)) return null;
    }

    var min_u: f32 = undefined;
    var min_v: f32 = undefined;
    var max_u: f32 = undefined;
    var max_v: f32 = undefined;
    if (options.bounds) |b| {
        min_u = @min(b[0], b[2]);
        min_v = @min(b[1], b[3]);
        max_u = @max(b[0], b[2]);
        max_v = @max(b[1], b[3]);
    } else {
        const margin = @max(options.margin, cell * 4.0);
        min_u = @min(start_uv[0], goal_uv[0]) - margin;
        min_v = @min(start_uv[1], goal_uv[1]) - margin;
        max_u = @max(start_uv[0], goal_uv[0]) + margin;
        max_v = @max(start_uv[1], goal_uv[1]) + margin;
    }

    const span_u = @max(max_u - min_u, cell);
    const span_v = @max(max_v - min_v, cell);
    const cols = cellCount(span_u, cell);
    const rows = cellCount(span_v, cell);
    // Re-scale effective cell size slightly if the requested bounds exceed `max_dim * cell`.
    const step_u = @max(cell, span_u / @as(f32, @floatFromInt(cols)));
    const step_v = @max(cell, span_v / @as(f32, @floatFromInt(rows)));
    const total: usize = @as(usize, cols) * rows;

    const blocked = try allocator.alloc(bool, total);
    defer allocator.free(blocked);
    @memset(blocked, false);

    // 1. Rasterize static Colliders.
    const pad = @max(options.agent_radius, 0);
    for (world.entitiesWith(components.Collider)) |entity| {
        if (isIgnored(options.ignore, entity)) continue;
        const col = (world.getComponent(entity, components.Collider) orelse continue).*;
        if (!colliderIsSolidObstacle(world, entity, col)) continue;
        const tr = world_matrices.transformOf(world, entity);
        const sx: f32 = if (col.scaled) @abs(tr.scale[0]) else 1.0;
        const sy: f32 = if (col.scaled) @abs(tr.scale[1]) else 1.0;
        const sz: f32 = if (col.scaled) @abs(tr.scale[2]) else 1.0;
        var hx: f32 = 0.5;
        var hy: f32 = 0.5;
        var hz: f32 = 0.5;
        switch (col.shape) {
            .box, .mesh, .convex => {
                // `Collider.size` is half-extents in metres.
                hx = col.size[0] * sx;
                hy = col.size[1] * sy;
                hz = col.size[2] * sz;
            },
            .sphere => {
                const r = col.radius * @max(sx, @max(sy, sz));
                hx = r;
                hy = r;
                hz = r;
            },
            .capsule => {
                const r = col.radius * @max(sx, sz);
                hx = r;
                hz = r;
                hy = col.height * 0.5 * sy;
            },
            .plane => continue,
        }
        // Account for rotated boxes by expanding to a world AABB of the rotated local extents.
        const rot = zm.matFromQuat(tr.rotation);
        const wx = @abs(rot[0][0]) * hx + @abs(rot[1][0]) * hy + @abs(rot[2][0]) * hz;
        const wy = @abs(rot[0][1]) * hx + @abs(rot[1][1]) * hy + @abs(rot[2][1]) * hz;
        const wz = @abs(rot[0][2]) * hx + @abs(rot[1][2]) * hy + @abs(rot[2][2]) * hz;
        const center = tr.position + math.rotate(tr.rotation, col.offset);

        switch (options.plane) {
            .xz => {
                const y_min = center[1] - wy;
                const y_max = center[1] + wy;
                // Ignore ground slabs below feet and ceilings above head.
                if (y_max <= fixed_axis + 0.15 or y_min >= fixed_axis + options.agent_height) continue;
                markRect(blocked, cols, rows, min_u, min_v, step_u, step_v, center[0] - wx - pad, center[2] - wz - pad, center[0] + wx + pad, center[2] + wz + pad);
            },
            .xy => {
                markRect(blocked, cols, rows, min_u, min_v, step_u, step_v, center[0] - wx - pad, center[1] - wy - pad, center[0] + wx + pad, center[1] + wy + pad);
            },
        }
    }

    // 2. Rasterize solid Tilemap cells (with runtime TilePatch overrides) when on XY plane.
    if (options.plane == .xy) {
        if (options.tiles) |lookup| {
            for (world.entitiesWith(components.Tilemap)) |entity| {
                if (isIgnored(options.ignore, entity)) continue;
                const tm = (world.getComponent(entity, components.Tilemap) orelse continue).*;
                if (tm.solid == .none) continue;
                const grid = lookup.get(lookup.ctx, tm.getMap()) orelse continue;
                const patch = world.getComponent(entity, tilemap_asset.TilePatch);
                const tr = world_matrices.transformOf(world, entity);
                const cw = @max(tm.cell_size[0], 0.001) * @abs(tr.scale[0]);
                const ch = @max(tm.cell_size[1], 0.001) * @abs(tr.scale[1]);
                // Only the tiles whose padded box can reach the search grid,
                // a cell of slack each side (`markRect` does the exact test),
                // and the runtime edits sorted once: walking all 4096² cells
                // of a map, scanning the patch at each, took ~10 s in Debug
                // for a path in a 10 m box (pre-release review, 2026-12).
                const grid_right = min_u + @as(f32, @floatFromInt(cols)) * step_u;
                const grid_top = min_v + @as(f32, @floatFromInt(rows)) * step_v;
                const col_lo = tileSpan((min_u - pad - tr.position[0]) / cw - 1, grid.width);
                const col_hi = tileSpan((grid_right + pad - tr.position[0]) / cw + 1, grid.width);
                const row_lo = tileSpan((tr.position[1] - pad - grid_top) / ch - 1, grid.height);
                const row_hi = tileSpan((tr.position[1] + pad - min_v) / ch + 1, grid.height);
                const patched = tilemap_asset.PatchLookup.init(patch);
                for (row_lo..@max(row_lo, row_hi)) |tr_row| {
                    for (col_lo..@max(col_lo, col_hi)) |tr_col| {
                        const tile = patched.tileAt(grid, @intCast(tr_col), @intCast(tr_row));
                        if (!tileIsSolid(tm, tile)) continue;
                        const x0 = tr.position[0] + @as(f32, @floatFromInt(tr_col)) * cw;
                        const y1 = tr.position[1] - @as(f32, @floatFromInt(tr_row)) * ch;
                        markRect(blocked, cols, rows, min_u, min_v, step_u, step_v, x0 - pad, y1 - ch - pad, x0 + cw + pad, y1 + pad);
                    }
                }
            }
        }
    }

    const start_col = toCell(start_uv[0], min_u, step_u, cols);
    const start_row = toCell(start_uv[1], min_v, step_v, rows);
    var goal_col = toCell(goal_uv[0], min_u, step_u, cols);
    var goal_row = toCell(goal_uv[1], min_v, step_v, rows);

    const start_idx: u32 = start_row * cols + start_col;
    blocked[start_idx] = false;

    // If goal falls inside an obstacle margin, snap to the closest unblocked cell within 2 cells.
    if (blocked[goal_row * cols + goal_col]) {
        if (nearestFree(blocked, cols, rows, goal_col, goal_row, 2)) |free| {
            goal_col = free[0];
            goal_row = free[1];
        } else {
            return null;
        }
    }
    const goal_idx: u32 = goal_row * cols + goal_col;

    if (start_idx == goal_idx) {
        const trivial = try allocator.alloc(math.Vec, 2);
        trivial[0] = from;
        trivial[1] = to;
        return trivial;
    }

    // 3. Deterministic A* with binary min-heap.
    const g_score = try allocator.alloc(f32, total);
    defer allocator.free(g_score);
    @memset(g_score, std.math.inf(f32));

    const came_from = try allocator.alloc(u32, total);
    defer allocator.free(came_from);
    @memset(came_from, std.math.maxInt(u32));

    const closed = try allocator.alloc(bool, total);
    defer allocator.free(closed);
    @memset(closed, false);

    var open: std.PriorityQueue(Node, void, nodeLess) = .empty;
    defer open.deinit(allocator);

    g_score[start_idx] = 0;
    const h0 = heuristic(start_col, start_row, goal_col, goal_row, options.diagonal);
    try open.push(allocator, .{ .index = start_idx, .f = h0, .h = h0 });

    const dirs = [_][2]i32{
        .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 },  .{ 0, -1 },
        .{ 1, 1 }, .{ 1, -1 }, .{ -1, 1 }, .{ -1, -1 },
    };
    const dir_count: usize = if (options.diagonal) 8 else 4;
    const sqrt2: f32 = @sqrt(2.0);

    var expanded: u32 = 0;
    var reached = false;
    while (open.pop()) |curr| {
        if (closed[curr.index]) continue;
        closed[curr.index] = true;
        if (curr.index == goal_idx) {
            reached = true;
            break;
        }
        expanded += 1;
        if (expanded >= options.max_nodes) break;

        const c_col: i32 = @intCast(curr.index % cols);
        const c_row: i32 = @intCast(curr.index / cols);
        const base_g = g_score[curr.index];

        for (dirs[0..dir_count]) |d| {
            const nc = c_col + d[0];
            const nr = c_row + d[1];
            if (nc < 0 or nr < 0 or nc >= @as(i32, @intCast(cols)) or nr >= @as(i32, @intCast(rows))) continue;
            const n_idx: u32 = @as(u32, @intCast(nr)) * cols + @as(u32, @intCast(nc));
            if (blocked[n_idx] or closed[n_idx]) continue;
            // Prevent diagonal corner cutting through blocked cardinal neighbours.
            if (d[0] != 0 and d[1] != 0) {
                const a_idx: u32 = @as(u32, @intCast(c_row)) * cols + @as(u32, @intCast(nc));
                const b_idx: u32 = @as(u32, @intCast(nr)) * cols + @as(u32, @intCast(c_col));
                if (blocked[a_idx] or blocked[b_idx]) continue;
            }
            const cost: f32 = if (d[0] != 0 and d[1] != 0) sqrt2 else 1.0;
            const cand_g = base_g + cost;
            if (cand_g < g_score[n_idx]) {
                g_score[n_idx] = cand_g;
                came_from[n_idx] = curr.index;
                const h = heuristic(@intCast(nc), @intCast(nr), goal_col, goal_row, options.diagonal);
                try open.push(allocator, .{ .index = n_idx, .f = cand_g + h, .h = h });
            }
        }
    }

    if (!reached) return null;

    // 4. Reconstruct cell path.
    var raw_cells: std.ArrayList(u32) = .empty;
    defer raw_cells.deinit(allocator);
    var cur: u32 = goal_idx;
    while (cur != std.math.maxInt(u32)) {
        try raw_cells.append(allocator, cur);
        if (cur == start_idx) break;
        cur = came_from[cur];
    }
    std.mem.reverse(u32, raw_cells.items);

    // Optional collinear simplification on cell coordinates.
    var kept: std.ArrayList(u32) = .empty;
    defer kept.deinit(allocator);
    for (raw_cells.items, 0..) |cell_idx, idx| {
        if (!options.simplify or idx == 0 or idx + 1 == raw_cells.items.len) {
            try kept.append(allocator, cell_idx);
            continue;
        }
        const prev = raw_cells.items[idx - 1];
        const next = raw_cells.items[idx + 1];
        const dx1: i32 = @as(i32, @intCast(cell_idx % cols)) - @as(i32, @intCast(prev % cols));
        const dy1: i32 = @as(i32, @intCast(cell_idx / cols)) - @as(i32, @intCast(prev / cols));
        const dx2: i32 = @as(i32, @intCast(next % cols)) - @as(i32, @intCast(cell_idx % cols));
        const dy2: i32 = @as(i32, @intCast(next / cols)) - @as(i32, @intCast(cell_idx / cols));
        if (dx1 == dx2 and dy1 == dy2) continue;
        try kept.append(allocator, cell_idx);
    }

    var waypoints = try allocator.alloc(math.Vec, kept.items.len);
    for (kept.items, 0..) |cell_idx, idx| {
        if (idx == 0) {
            waypoints[idx] = from;
        } else if (idx + 1 == kept.items.len and goal_col == toCell(goal_uv[0], min_u, step_u, cols) and goal_row == toCell(goal_uv[1], min_v, step_v, rows)) {
            waypoints[idx] = to;
        } else {
            const cc: f32 = @floatFromInt(cell_idx % cols);
            const cr: f32 = @floatFromInt(cell_idx / cols);
            const wu = min_u + (cc + 0.5) * step_u;
            const wv = min_v + (cr + 0.5) * step_v;
            waypoints[idx] = fromPlane(wu, wv, fixed_axis, options.plane);
        }
    }
    return waypoints;
}

fn toCell(val: f32, origin: f32, step: f32, limit: u32) u32 {
    return @intCast(cellOf(val, origin, step, 0, @as(i64, limit) - 1) orelse 0);
}

fn markRect(
    blocked: []bool,
    cols: u32,
    rows: u32,
    min_u: f32,
    min_v: f32,
    step_u: f32,
    step_v: f32,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
) void {
    // Held to one cell past each side, so the tests below read as before; a
    // NaN edge (a collider at a NaN position) marks nothing.
    const c0_i = cellOf(x0, min_u, step_u, -1, cols) orelse return;
    const c1_i = cellOf(x1, min_u, step_u, -1, cols) orelse return;
    const r0_i = cellOf(y0, min_v, step_v, -1, rows) orelse return;
    const r1_i = cellOf(y1, min_v, step_v, -1, rows) orelse return;
    if (c1_i < 0 or r1_i < 0 or c0_i >= cols or r0_i >= rows) return;
    const c0: u32 = @intCast(@max(0, c0_i));
    const c1: u32 = @intCast(@min(@as(i64, cols - 1), c1_i));
    const r0: u32 = @intCast(@max(0, r0_i));
    const r1: u32 = @intCast(@min(@as(i64, rows - 1), r1_i));
    var r: u32 = r0;
    while (r <= r1) : (r += 1) {
        var c: u32 = c0;
        while (c <= c1) : (c += 1) {
            blocked[r * cols + c] = true;
        }
    }
}

fn nearestFree(blocked: []const bool, cols: u32, rows: u32, col: u32, row: u32, max_r: u32) ?[2]u32 {
    var best: ?[2]u32 = null;
    var best_d2: i64 = std.math.maxInt(i64);
    const ri: i64 = @intCast(max_r);
    var dy: i64 = -ri;
    while (dy <= ri) : (dy += 1) {
        var dx: i64 = -ri;
        while (dx <= ri) : (dx += 1) {
            const nc = @as(i64, col) + dx;
            const nr = @as(i64, row) + dy;
            if (nc < 0 or nr < 0 or nc >= cols or nr >= rows) continue;
            const u_c: u32 = @intCast(nc);
            const u_r: u32 = @intCast(nr);
            if (blocked[u_r * cols + u_c]) continue;
            const d2 = dx * dx + dy * dy;
            if (d2 < best_d2) {
                best_d2 = d2;
                best = .{ u_c, u_r };
            }
        }
    }
    return best;
}

fn heuristic(c1: u32, r1: u32, c2: u32, r2: u32, diagonal: bool) f32 {
    const dx: f32 = @floatFromInt(if (c1 > c2) c1 - c2 else c2 - c1);
    const dy: f32 = @floatFromInt(if (r1 > r2) r1 - r2 else r2 - r1);
    if (!diagonal) return dx + dy;
    const dmin = @min(dx, dy);
    const dmax = @max(dx, dy);
    return dmin * @sqrt(2.0) + (dmax - dmin);
}

test "grid A* routes deterministically around a static wall and respects floors" {
    const alloc = std.testing.allocator;
    var world = World.init(alloc);
    defer world.deinit();

    // Floor slab at y = -1.0..0.0 (half-extent 0.5) should NOT block navigation at y = 0.
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, components.Transform, .{ .position = math.vec3(0, -0.5, 0) });
    try world.setComponent(floor, components.Collider, .{ .shape = .box, .size = math.vec3(20, 0.5, 20) });

    // Solid vertical wall blocking x = 0 from z = -4..4 (half-extent 0.5, 1, 4).
    const wall = try world.createNamedEntity("Wall");
    try world.setComponent(wall, components.Transform, .{ .position = math.vec3(0, 1, 0) });
    try world.setComponent(wall, components.Collider, .{ .shape = .box, .size = math.vec3(0.5, 1, 4) });

    const path = (try findPath(alloc, &world, math.vec3(-5, 0, 0), math.vec3(5, 0, 0), .{
        .cell_size = 1.0,
        .agent_radius = 0.3,
    })).?;
    defer alloc.free(path);

    try std.testing.expect(path.len >= 3);
    // Waypoints must detour past |z| > 4 to clear the wall.
    var max_abs_z: f32 = 0;
    for (path) |wp| max_abs_z = @max(max_abs_z, @abs(wp[2]));
    try std.testing.expect(max_abs_z > 4.0);

    // Determinism: identical call yields identical waypoints.
    const path2 = (try findPath(alloc, &world, math.vec3(-5, 0, 0), math.vec3(5, 0, 0), .{
        .cell_size = 1.0,
        .agent_radius = 0.3,
    })).?;
    defer alloc.free(path2);
    try std.testing.expectEqual(path.len, path2.len);
    for (path, path2) |a, b| {
        try std.testing.expectEqual(a[0], b[0]);
        try std.testing.expectEqual(a[2], b[2]);
    }
}

test "grid A* returns null when goal is completely walled off" {
    const alloc = std.testing.allocator;
    var world = World.init(alloc);
    defer world.deinit();

    // Box enclosing the goal at (0, 0, 0).
    const walls = [_][6]f32{
        .{ 0, 1, 3, 7, 2, 1 },
        .{ 0, 1, -3, 7, 2, 1 },
        .{ 3, 1, 0, 1, 2, 7 },
        .{ -3, 1, 0, 1, 2, 7 },
    };
    for (walls) |w| {
        const e = try world.createEntity();
        try world.setComponent(e, components.Transform, .{ .position = math.vec3(w[0], w[1], w[2]) });
        try world.setComponent(e, components.Collider, .{ .shape = .box, .size = math.vec3(w[3], w[4], w[5]) });
    }

    const result = try findPath(alloc, &world, math.vec3(-8, 0, 0), math.vec3(0, 0, 0), .{
        .cell_size = 0.5,
        .agent_radius = 0.2,
    });
    try std.testing.expect(result == null);
}

test {
    _ = @import("review_play_tests.zig");
}
