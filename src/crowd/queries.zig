//! **What a game asks a crowd** (docs/SCALE.md → "Gameplay queries"): the units
//! in a radius, in a cone, along a ray or in a box; damage and kills. What a
//! turret, an explosion and a wave counter need, as free functions over a
//! `Simulation`, shared by the ops and the Lua bindings.
//!
//! Every query scans the rows in index order: exact, allocation-free and a
//! fraction of a millisecond at a quarter of a million rows, and the answers
//! come back in a stable order. A kill only MARKS the row; the host reaps
//! right after (`Simulation.reap`), so the death is one trace row and the row
//! is gone before the next query.
const std = @import("std");
const simulation = @import("simulation.zig");

const Simulation = simulation.Simulation;
const Units = simulation.Units;
const State = @import("units.zig").State;

/// A point on the ground plane with a height.
pub const Point = [3]f32;

/// Which units a query means.
pub const Shape = union(enum) {
    /// Within `radius` of `centre`, on the ground plane.
    sphere: struct { centre: Point, radius: f32 },
    /// Within `radius` of `apex` and within `half_angle_cos` of `direction`
    /// (the cosine of half the cone's opening, so 0.5 is a 120° cone).
    cone: struct { apex: Point, direction: [2]f32, radius: f32, half_angle_cos: f32 },
    /// Inside the box on the ground plane.
    box: struct { min: [2]f32, max: [2]f32 },

    /// Whether the unit at `index` is in the shape.
    pub fn contains(self: Shape, units: *const Units, index: u32) bool {
        const ux = units.x[index];
        const uz = units.z[index];
        switch (self) {
            .sphere => |sphere| {
                const dx = ux - sphere.centre[0];
                const dy = units.y[index] - sphere.centre[1];
                const dz = uz - sphere.centre[2];
                return dx * dx + dy * dy + dz * dz <= sphere.radius * sphere.radius;
            },
            .cone => |cone| {
                const dx = ux - cone.apex[0];
                const dz = uz - cone.apex[2];
                const dist_sq = dx * dx + dz * dz;
                if (dist_sq > cone.radius * cone.radius) return false;
                if (dist_sq < 1e-8) return true;
                const dist = @sqrt(dist_sq);
                const along = (dx * cone.direction[0] + dz * cone.direction[1]) / dist;
                return along >= cone.half_angle_cos;
            },
            .box => |box| return ux >= box.min[0] and ux <= box.max[0] and uz >= box.min[1] and uz <= box.max[1],
        }
    }
};

/// How many live units are in `shape`.
pub fn count(sim: *const Simulation, shape: Shape) u32 {
    var found: u32 = 0;
    for (0..sim.units.count) |index| {
        const row: u32 = @intCast(index);
        if (sim.units.isAlive(row) and shape.contains(&sim.units, row)) found += 1;
    }
    return found;
}

/// The live units in `shape`, as row indices in index order, at most
/// `out.len` of them. Answers how many were written (and `total`, when given,
/// how many there were).
pub fn collect(sim: *const Simulation, shape: Shape, out: []u32, total: ?*u32) usize {
    var written: usize = 0;
    var seen: u32 = 0;
    for (0..sim.units.count) |index| {
        const row: u32 = @intCast(index);
        if (!sim.units.isAlive(row) or !shape.contains(&sim.units, row)) continue;
        seen += 1;
        if (written < out.len) {
            out[written] = row;
            written += 1;
        }
    }
    if (total) |slot| slot.* = seen;
    return written;
}

/// Hurt every live unit in `shape` by `amount`; `0` kills outright. A unit
/// whose health reaches 0 is marked dead. Answers how many were hit.
pub fn damage(sim: *Simulation, shape: Shape, amount: f32) u32 {
    var hit: u32 = 0;
    for (0..sim.units.count) |index| {
        const row: u32 = @intCast(index);
        if (!sim.units.isAlive(row) or !shape.contains(&sim.units, row)) continue;
        hit += 1;
        if (amount <= 0) {
            sim.units.health[row] = 0;
        } else {
            sim.units.health[row] -= amount;
        }
        if (sim.units.health[row] <= 0) sim.units.state[row] = @backingInt(State.dead);
    }
    return hit;
}

/// Kill one unit by id. False when there is no such live unit.
pub fn kill(sim: *Simulation, id: u32) bool {
    const row = sim.units.indexOfId(id) orelse return false;
    if (!sim.units.isAlive(row)) return false;
    sim.units.health[row] = 0;
    sim.units.state[row] = @backingInt(State.dead);
    return true;
}

/// Hurt one unit by id (`amount <= 0` kills outright). Returns true if the unit existed and was alive.
pub fn damageUnit(sim: *Simulation, id: u32, amount: f32) bool {
    const row = sim.units.indexOfId(id) orelse return false;
    if (!sim.units.isAlive(row)) return false;
    if (amount <= 0) {
        sim.units.health[row] = 0;
    } else {
        sim.units.health[row] -= amount;
    }
    if (sim.units.health[row] <= 0) sim.units.state[row] = @backingInt(State.dead);
    return true;
}

/// Remove all live units from `sim` immediately (without emitting death records),
/// returning their slots to the free stack with bumped generations.
pub fn clear(sim: *Simulation) u32 {
    const removed = sim.aliveCount();
    for (0..sim.units.count) |index| {
        sim.units.state[index] = @backingInt(State.dead);
    }
    _ = sim.units.compact({}, null);
    return removed;
}

/// The nearest live unit to `point` on the ground plane within `radius`, as a
/// row index; the lower row on a tie, null when none is in reach. What a
/// turret aims at.
pub fn nearest(sim: *const Simulation, point: [2]f32, radius: f32) ?u32 {
    var best: ?u32 = null;
    var best_sq = radius * radius;
    for (0..sim.units.count) |index| {
        const row: u32 = @intCast(index);
        if (!sim.units.isAlive(row)) continue;
        const dx = sim.units.x[row] - point[0];
        const dz = sim.units.z[row] - point[1];
        const dist_sq = dx * dx + dz * dz;
        if (dist_sq > best_sq or (best != null and dist_sq == best_sq)) continue;
        best = row;
        best_sq = dist_sq;
    }
    return best;
}

/// The first live unit a ray from `origin` along `direction` (on the ground
/// plane, normalised here) passes within `radius` of, out to `max_distance`:
/// the nearest along the ray, or null.
pub fn raycast(sim: *const Simulation, origin: [2]f32, direction: [2]f32, max_distance: f32, radius: f32) ?u32 {
    const length_sq = direction[0] * direction[0] + direction[1] * direction[1];
    if (!(length_sq > 1e-12)) return null;
    const length = @sqrt(length_sq);
    const dir_x = direction[0] / length;
    const dir_z = direction[1] / length;
    var best: ?u32 = null;
    var best_along: f32 = max_distance;
    for (0..sim.units.count) |index| {
        const row: u32 = @intCast(index);
        if (!sim.units.isAlive(row)) continue;
        const dx = sim.units.x[row] - origin[0];
        const dz = sim.units.z[row] - origin[1];
        const along = dx * dir_x + dz * dir_z;
        if (along < 0 or along > best_along) continue;
        const across = dx * dir_z - dz * dir_x;
        if (across * across > radius * radius) continue;
        best = row;
        best_along = along;
    }
    return best;
}

test {
    _ = @import("queries_tests.zig");
}
