//! **The last blows a host judged by looking back** (docs/NETWORKING.md →
//! "Fair hits"): for each, where its player saw the target and where the host
//! had it, and what came of it. It is what `judged_shots` tells and what the
//! `shots` debug layer draws. Nothing in the game reads it. The Session holds it
//! (`action_ops.State.shots`), so it is there when the match is over.
const std = @import("std");
const lag_comp = @import("lag_comp.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const World = @import("../ecs/world.zig").World;

const Entity = sparse_set.Entity;

/// How many are kept.
pub const capacity: usize = 32;
/// A blow that goes on (a blade that is out for ten ticks) is one entry while
/// it meets the same target the same way at least this often, ticks.
const same_blow_ticks: u64 = 20;

/// What asked.
pub const Kind = enum {
    ray,
    sweep,
    sphere,
    box,
    projectile,
    hitbox,

    pub fn word(self: Kind) []const u8 {
        return switch (self) {
            .ray => "a ray",
            .sweep => "a sphere cast",
            .sphere => "a sphere",
            .box => "a box",
            .projectile => "a projectile",
            .hitbox => "a hitbox",
        };
    }
};

/// What came of it.
pub const Verdict = enum {
    /// It met the target where its player saw it and where it stood.
    both,
    /// It met the target only where its player saw it: a hit.
    looked_back,
    /// It met the target only where its player saw it, and the target had been
    /// behind cover too long: no hit.
    covered,
    /// It met the target only where the host had it, which its player did not
    /// see: no hit.
    elsewhere,
    /// It met nobody who is judged this way.
    missed,

    pub fn counts(self: Verdict) bool {
        return self == .both or self == .looked_back;
    }
};

/// How many blows came out which way, since the host began.
pub const Tally = struct {
    both: u64 = 0,
    looked_back: u64 = 0,
    covered: u64 = 0,
    elsewhere: u64 = 0,

    pub fn add(self: *Tally, verdict: Verdict) void {
        switch (verdict) {
            .both => self.both += 1,
            .looked_back => self.looked_back += 1,
            .covered => self.covered += 1,
            .elsewhere => self.elsewhere += 1,
            .missed => {},
        }
    }
};

/// One judged blow.
pub const Shot = struct {
    /// The host's tick.
    tick: u64 = 0,
    /// Whose blow.
    slot: u8 = 0,
    kind: Kind = .ray,
    verdict: Verdict = .missed,
    /// How far back its player saw the others, quarter ticks.
    lag: u8 = 0,
    /// The line of it: for a ray and a sweep where it began and ended, for the
    /// others where it came from and the middle of its volume.
    from: [3]f32 = .{ 0, 0, 0 },
    to: [3]f32 = .{ 0, 0, 0 },
    /// Whom it met (or did not), and which life of that number.
    target: Entity = sparse_set.null_entity,
    birth: u64 = 0,
    /// The target where the player saw it, and where the host had it.
    then: ?lag_comp.Pose = null,
    now: ?lag_comp.Pose = null,
    /// For `covered`: ticks it had been out of reach, at least.
    hidden_for: u32 = 0,

    /// Metres between the two.
    pub fn apart(self: *const Shot) f32 {
        const then = self.then orelse return 0;
        const now = self.now orelse return 0;
        const way = lag_comp.sub(then.centre, now.centre);
        return @sqrt(lag_comp.dot(way, way));
    }

    /// How far back it was, milliseconds.
    pub fn backMs(self: *const Shot) f32 {
        return @as(f32, @floatFromInt(self.lag)) / @as(f32, lag_comp.lag_steps_per_tick) * 1000.0 / 60.0;
    }
};

/// The last `capacity` of them, and the count of all.
pub const Log = struct {
    ring: [capacity]Shot = @splat(.{}),
    total: u64 = 0,
    tally: Tally = .{},
    /// The host's tick now.
    now: u64 = 0,

    pub fn note(self: *Log, shot: Shot) void {
        if (self.goesOn(shot)) |last| {
            last.* = shot;
            return;
        }
        self.tally.add(shot.verdict);
        self.ring[@intCast(self.total % capacity)] = shot;
        self.total += 1;
    }

    /// The entry this one only goes on with: the same blow on the same target.
    fn goesOn(self: *Log, shot: Shot) ?*Shot {
        const apart: u64 = switch (shot.kind) {
            .ray, .sweep => return null,
            // A bullet goes through whom it does not hit in two or three
            // ticks; the next bullet is another blow.
            .projectile => if (shot.verdict.counts()) return null else 1,
            .sphere, .box, .hitbox => same_blow_ticks,
        };
        for (0..self.count()) |back| {
            const last = &self.ring[@intCast((self.total - 1 - back) % capacity)];
            if (last.tick + apart < shot.tick) return null;
            if (last.slot != shot.slot or last.kind != shot.kind) continue;
            if (last.target != shot.target or last.birth != shot.birth) continue;
            return if (last.verdict == shot.verdict) last else null;
        }
        return null;
    }

    pub fn count(self: *const Log) usize {
        return @intCast(@min(self.total, capacity));
    }

    /// The `back`-th newest, 0 the newest.
    pub fn recent(self: *const Log, back: usize) ?*const Shot {
        if (back >= self.count()) return null;
        return &self.ring[@intCast((self.total - 1 - back) % capacity)];
    }
};

/// What is asked of a log.
pub const Question = struct {
    /// One player's blows; 0: everyone's.
    slot: u8 = 0,
    /// Blows listed at most, the newest first.
    limit: usize = 10,
};

/// The log in words, into `writer`: how the blows came out, then a line for each
/// of the last. `world` names whom they were at.
pub fn write(log: *const Log, world: *const World, question: Question, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const tally = log.tally;
    try writer.print("Players' blows, judged where each of them saw the others: {d} hit where the target was seen and stood, {d} hit only where it was seen, {d} did not count for its cover, {d} did not count because it stood there unseen.\n", .{ tally.both, tally.looked_back, tally.covered, tally.elsewhere });
    var listed: usize = 0;
    for (0..log.count()) |back| {
        if (listed == question.limit) break;
        const shot = log.recent(back).?;
        if (question.slot != 0 and question.slot != shot.slot) continue;
        listed += 1;
        try writeShot(shot, world, writer);
    }
    if (listed == 0) try writer.writeAll(if (question.slot == 0) "None yet.\n" else "None of theirs among the last.\n");
}

fn writeShot(shot: *const Shot, world: *const World, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("tick {d}, player {d}, {s}", .{ shot.tick, shot.slot, shot.kind.word() });
    if (shot.verdict == .missed) return writer.writeAll(": met nobody of the others\n");
    const lives = world.isAlive(shot.target) and world.entity_table.birth(shot.target) == shot.birth;
    try writer.print(" at {s} ({d}): {s}", .{
        if (lives) world.getName(shot.target) orelse "a thing" else "a thing that is gone",
        shot.target,
        if (shot.verdict.counts()) "hit" else "no hit",
    });
    switch (shot.verdict) {
        .both => try writer.writeAll(", where they saw it and where it stood"),
        .looked_back => try writer.writeAll(", where they saw it"),
        .covered => try writer.print(", it had been behind cover for {d:.0} ms or longer", .{ticksToMs(shot.hidden_for)}),
        .elsewhere => try writer.writeAll(if (shot.then == null) ", they had not seen it yet" else ", it stood there and they saw it elsewhere"),
        .missed => unreachable,
    }
    if (shot.then == null) return writer.writeByte('\n');
    try writer.print(" ({d:.0} ms back, {d:.2} m away)\n", .{ shot.backMs(), shot.apart() });
}

fn ticksToMs(ticks: u32) f32 {
    return @as(f32, @floatFromInt(ticks)) * 1000.0 / 60.0;
}

test "the log says in words what came of each blow, the newest first" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const target = try world.createNamedEntity("Runner");
    const birth = world.entity_table.birth(target);
    const seen = lag_comp.Pose{ .entity = target, .slot = 3, .centre = .{ 0, 1, 0 }, .rotation = .{ 0, 0, 0, 1 }, .shape = .{ .sphere = 0.5 }, .trigger = false };
    var stood = seen;
    stood.centre[0] = 1.92;
    var log: Log = .{};
    log.note(.{ .tick = 900, .slot = 2, .kind = .ray, .verdict = .missed, .lag = 115 });
    log.note(.{ .tick = 960, .slot = 2, .kind = .projectile, .verdict = .looked_back, .lag = 115, .target = target, .birth = birth, .then = seen, .now = stood });
    log.note(.{ .tick = 999, .slot = 4, .kind = .hitbox, .verdict = .covered, .lag = 115, .target = target, .birth = birth, .then = seen, .now = stood, .hidden_for = 12 });
    log.note(.{ .tick = 1000, .slot = 2, .kind = .sphere, .verdict = .elsewhere, .lag = 115, .target = target, .birth = birth + 1, .now = stood });
    var buffer: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write(&log, &world, .{}, &writer);
    try std.testing.expectEqualStrings(
        \\Players' blows, judged where each of them saw the others: 0 hit where the target was seen and stood, 1 hit only where it was seen, 1 did not count for its cover, 1 did not count because it stood there unseen.
        \\tick 1000, player 2, a sphere at a thing that is gone (0): no hit, they had not seen it yet
        \\tick 999, player 4, a hitbox at Runner (0): no hit, it had been behind cover for 200 ms or longer (479 ms back, 1.92 m away)
        \\tick 960, player 2, a projectile at Runner (0): hit, where they saw it (479 ms back, 1.92 m away)
        \\tick 900, player 2, a ray: met nobody of the others
        \\
    , writer.buffered());
    writer = .fixed(&buffer);
    try write(&log, &world, .{ .slot = 4, .limit = 3 }, &writer);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, writer.buffered(), "\n"));
    writer = .fixed(&buffer);
    try write(&log, &world, .{ .slot = 5 }, &writer);
    try std.testing.expect(std.mem.endsWith(u8, writer.buffered(), "None of theirs among the last.\n"));
}

test "a blade that stays on one target is one blow, and a new verdict is another" {
    var log: Log = .{};
    for (0..10) |tick| log.note(.{ .tick = tick, .slot = 2, .kind = .hitbox, .target = 7, .verdict = .both });
    try std.testing.expectEqual(@as(u64, 1), log.total);
    try std.testing.expectEqual(@as(u64, 9), log.recent(0).?.tick);
    log.note(.{ .tick = 10, .slot = 2, .kind = .hitbox, .target = 7, .verdict = .looked_back });
    // Another player's blade on the same target at the same time.
    log.note(.{ .tick = 10, .slot = 3, .kind = .hitbox, .target = 7, .verdict = .both });
    // The same blade again, a while later.
    log.note(.{ .tick = 60, .slot = 2, .kind = .hitbox, .target = 7, .verdict = .looked_back });
    try std.testing.expectEqual(@as(u64, 4), log.total);
    try std.testing.expectEqual(Tally{ .both = 2, .looked_back = 2 }, log.tally);
    try std.testing.expect(log.recent(4) == null);
}

test "a bullet on its way through somebody it does not hit is one blow, and two that hit are two" {
    var log: Log = .{};
    for (10..13) |tick| log.note(.{ .tick = tick, .slot = 2, .kind = .projectile, .target = 7, .verdict = .elsewhere });
    for (20..22) |tick| log.note(.{ .tick = tick, .slot = 2, .kind = .projectile, .target = 7, .verdict = .both });
    try std.testing.expectEqual(Tally{ .both = 2, .elsewhere = 1 }, log.tally);
}

test "two shots at the same target are two, and the oldest go first" {
    var log: Log = .{};
    for (0..capacity + 3) |tick| log.note(.{ .tick = tick, .slot = 2, .kind = .ray, .target = 7, .verdict = .covered });
    try std.testing.expectEqual(capacity, log.count());
    try std.testing.expectEqual(@as(u64, capacity + 3), log.tally.covered);
    try std.testing.expectEqual(@as(u64, 3), log.recent(capacity - 1).?.tick);
}
