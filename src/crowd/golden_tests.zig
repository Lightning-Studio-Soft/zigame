//! **The crowd as one pinned number** (docs/SCALE.md → "Determinism"):
//! a Swarmfall-shaped simulation — a valley with a wall and a gap, a base
//! that blocks its own cells and is the target AREA, two waves from a gate,
//! the units attacking the base — stepped 600 times, folded into one digest
//! together with the marched field's distances and every attack. The native
//! `zig build test` and `zig build web-test` (wasm32-wasi under Node, one
//! thread) must both land on it: the fast march's `@sqrt`, the steering and
//! the attack counts are IEEE basic operations, the same bits everywhere.
//!
//! ⚠ A change to the field, the steering, the spawn stream or the attacks
//! moves the number: re-pin it from the failure's printout in the same commit,
//! and run `zig build web-test`.
const std = @import("std");
const builtin = @import("builtin");
const crowd = @import("crowd.zig");
const jobs = @import("../util/jobs.zig");
const footprint = @import("footprint.zig");
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;

/// The pinned digest (native and wasm32 alike).
const pinned: u64 = 0x82038c396afc93e5;

fn foldFloat(hasher: *std.hash.Wyhash, value: f32) void {
    const bits: u32 = @bitCast(value);
    hasher.update(std.mem.asBytes(&bits));
}

test "a Swarmfall-shaped crowd — wall, gap, a base area, two waves, attacks — is one pinned digest" {
    var pool = try jobs.Pool.init(allocator, std.testing.io, 1);
    defer pool.deinit();
    var sim = try crowd.Simulation.init(allocator, .{ .min_x = -60, .min_z = -60, .size_x = 120, .size_z = 120, .cell_size = 2 }, .{
        .capacity = 4000,
        .speed = 5,
        .radius = 0.35,
        .separation = 1,
        .climb_density = 6,
        .climb_height = 3.5,
        .seed = 25,
        .attack_damage = 0.4,
        .attack_range = 0.8,
    });
    defer sim.deinit();
    // Two walls with a 20 m gap, and a 10 m base on the east that blocks its cells.
    sim.blockBox(-1.5, -60, 1.5, -10, 3);
    sim.blockBox(-1.5, 10, 1.5, 60, 3);
    sim.blockBox(40, -5, 50, 5, 6);
    var cells: std.ArrayList(u32) = .empty;
    defer cells.deinit(allocator);
    for (0..sim.field.cellCount()) |index| {
        const centre = sim.field.cellCentre(@intCast(index));
        if (centre[0] >= 40 and centre[0] < 50 and centre[1] >= -5 and centre[1] < 5) try cells.append(allocator, @intCast(index));
    }
    try sim.setTargetArea(cells.items, &.{.{ 45, 0 }});
    try sim.setAttackables(&.{.{
        .entity = 7,
        .shape = footprint.Footprint.disc(math.vec3(45, 3, 0), 5),
    }});

    var attacks: u32 = 0;
    var damage: f32 = 0;
    for (0..600) |tick| {
        // The gate's two waves: 1,200 at once, then 800 four seconds on.
        if (tick == 0) _ = sim.spawn(1200, .{ -50, 0, 20 }, 8);
        if (tick == 120) _ = sim.spawn(800, .{ -50, 0, -20 }, 8);
        try sim.tick(&pool, 1.0 / 30.0);
        for (sim.attacks.items) |attack| {
            attacks += attack.units;
            damage += attack.damage;
        }
        sim.attacks.clearRetainingCapacity();
        sim.deaths.clearRetainingCapacity();
    }

    var hasher: std.hash.Wyhash = .init(0x25_C0_6D);
    const rows = sim.digest();
    hasher.update(std.mem.asBytes(&rows));
    for (sim.field.distance) |value| foldFloat(&hasher, value);
    for (sim.field.flow_x, sim.field.flow_z) |x, z| {
        foldFloat(&hasher, x);
        foldFloat(&hasher, z);
    }
    hasher.update(std.mem.asBytes(&attacks));
    foldFloat(&hasher, damage);
    const digest = hasher.final();
    std.debug.print("\ncrowd golden: {d} alive, {d} attack-steps, {d:.3} damage, digest 0x{x:0>16} [{s} {s}]\n", .{
        sim.aliveCount(),
        attacks,
        damage,
        digest,
        @tagName(builtin.cpu.arch),
        @tagName(builtin.mode),
    });
    // The swarm reached the base through the gap and attacked it.
    try std.testing.expect(attacks > 0);
    try std.testing.expectEqual(@as(u32, 2000), sim.aliveCount());
    try std.testing.expectEqual(pinned, digest);
}
