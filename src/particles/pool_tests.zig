//! Tests for `pool.zig`: the `Rng` stream and `Pool`'s defaults.
const std = @import("std");
const pool_mod = @import("pool.zig");

const Rng = pool_mod.Rng;
const Pool = pool_mod.Pool;
const Particle = pool_mod.Particle;

test "Rng.next01 stays in [0, 1) and is deterministic per seed" {
    var a = Rng.init(1234);
    var b = Rng.init(1234);
    for (0..64) |_| {
        const va = a.next01();
        const vb = b.next01();
        try std.testing.expectEqual(va, vb);
        try std.testing.expect(va >= 0.0 and va < 1.0);
    }
}

test "Rng streams from different seeds diverge" {
    var a = Rng.init(1);
    var b = Rng.init(2);
    var same = true;
    for (0..16) |_| {
        if (a.next01() != b.next01()) same = false;
    }
    try std.testing.expect(!same);
}

test "Rng.range respects bounds and a degenerate range returns low" {
    var rng = Rng.init(7);
    for (0..64) |_| {
        const v = rng.range(2.0, 5.0);
        try std.testing.expect(v >= 2.0 and v <= 5.0);
    }
    try std.testing.expectEqual(@as(f32, 3.0), rng.range(3.0, 3.0));
    try std.testing.expectEqual(@as(f32, 3.0), rng.range(3.0, 1.0));
}

test "Particle.isAlive requires a positive lifetime and age within it" {
    try std.testing.expect(!(Particle{}).isAlive());
    try std.testing.expect((Particle{ .lifetime = 1.0, .age = 0.5 }).isAlive());
    try std.testing.expect(!(Particle{ .lifetime = 1.0, .age = 1.0 }).isAlive());
    try std.testing.expect(!(Particle{ .lifetime = 0, .age = 0 }).isAlive());
}

test "a fresh Pool has no live particles" {
    const pool = Pool{};
    for (pool.slots) |particle| try std.testing.expect(!particle.isAlive());
    try std.testing.expectEqual(@as(u32, 0), pool.next_slot);
    try std.testing.expect(!pool.started);
}
