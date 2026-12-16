//! **The Phase 25 part 1 gate** (docs/SCALE.md): the crowd simulation and the deterministic
//! job system, measured headless before any live drive.
//!
//! 1. 250,000 simulated units tick at 30 Hz within 8 ms on 8 threads, in
//!    ReleaseFast on a quiet machine (the number is printed everywhere; the
//!    budget is asserted only where `bench.clockVerdict` trusts the clock and
//!    the build is `.fast`, like every other wall-clock gate in the tree).
//! 2. The same digest after 600 ticks with 1, 4 and 8 threads — the job
//!    system's contract (docs/SCALE.md → "Determinism").
//! 3. The flow field steers units around an obstacle to a target: nearly every
//!    unit arrives, and no unit is ever inside the obstacle.
//! 4. A swarm climbs a 3 m wall where density is high, measured as the highest
//!    unit; a sparse group at the same wall stays on the ground.
//! 5. Through a `Session`: a scene's `Crowd` component spawns its units, the
//!    state digest carries them, `crowd_stats` counts them and Stop forgets them.
const std = @import("std");
const builtin = @import("builtin");
const crowd = @import("crowd.zig");
const jobs = @import("../util/jobs.zig");
const bench = @import("../harness/bench.zig");
const ops_mod = @import("../ops/ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

const tick_dt: f32 = 1.0 / 30.0;

/// Whether a wall-clock budget may fail this run: a release build on a machine
/// whose clock is trusted (`ZIGAME_BUSY`, `CI` and `ZIGAME_NO_PERF_ASSERTS`
/// all say no).
fn budgetAsserted() bool {
    return builtin.mode == .fast and bench.clockVerdict().trusted;
}

/// A swarm on a square region with one target on the far side.
fn swarm(region: crowd.Region, settings: crowd.Settings, target: [2]f32, count: u32, centre: [3]f32, spread: f32) !crowd.Simulation {
    var sim = try crowd.Simulation.init(allocator, region, settings);
    errdefer sim.deinit();
    try sim.setTargets(&.{target});
    _ = sim.spawn(count, centre, spread);
    return sim;
}

test "gate 25a: 250,000 units tick at 30 Hz within 8 ms on 8 threads" {
    var pool = try jobs.Pool.init(allocator, std.testing.io, 8);
    defer pool.deinit();
    var sim = try swarm(
        .{ .min_x = -256, .min_z = -256, .size_x = 512, .size_z = 512, .cell_size = 2 },
        .{ .capacity = 250_000, .speed = 3, .radius = 0.35, .separation = 1, .seed = 7 },
        .{ 240, 0 },
        250_000,
        .{ -120, 0, 0 },
        120,
    );
    defer sim.deinit();
    try expectEqual(@as(u32, 250_000), sim.aliveCount());

    // Warm up: the field is built on the first tick, the buffers settle.
    for (0..10) |_| try sim.tick(&pool, tick_dt);
    sim.stats.reset();

    const ticks: u32 = 60;
    var clock = bench.Stopwatch.start(std.testing.io);
    var worst_ns: u64 = 0;
    for (0..ticks) |_| {
        try sim.tick(&pool, tick_dt);
        const ns = clock.lap();
        worst_ns = @max(worst_ns, ns);
    }
    const mean_ms = sim.stats.meanMs(.total);
    std.debug.print(
        "\ncrowd: {d} units, {d} threads, {d} ticks: {d:.2} ms/tick mean, {d:.2} ms worst (hash {d:.2}, steer {d:.2}, reap {d:.2}, field {d:.2}) [{s}]\n",
        .{
            sim.aliveCount(),
            pool.threadCount(),
            ticks,
            mean_ms,
            @as(f64, @floatFromInt(worst_ns)) / std.time.ns_per_ms,
            sim.stats.meanMs(.hash),
            sim.stats.meanMs(.steer),
            sim.stats.meanMs(.reap),
            sim.stats.meanMs(.field),
            @tagName(builtin.mode),
        },
    );
    // The units moved: a swarm that did not is a bench of nothing.
    try expect(sim.units.x[0] != -120 or sim.units.z[0] != 0);
    if (budgetAsserted()) {
        try expect(mean_ms <= 8.0);
    } else {
        std.debug.print("crowd: budget not asserted ({s}{s})\n", .{
            if (builtin.mode != .fast) "not a ReleaseFast build" else "",
            bench.clockVerdict().reason,
        });
    }
}

test "gate 25a: 100,000 units piled on their target cost no more than 4 ms a step on 8 threads" {
    // What the live demo ends in: a swarm arrived at one point, 60 units a
    // square metre and more. Every unit reads the rows of the nine hash
    // cells around it, so the pile's cost is the rows per cell, not the units.
    var pool = try jobs.Pool.init(allocator, std.testing.io, 8);
    defer pool.deinit();
    var sim = try swarm(
        .{ .min_x = -64, .min_z = -64, .size_x = 128, .size_z = 128, .cell_size = 2 },
        .{ .capacity = 100_000, .speed = 3, .radius = 0.35, .separation = 1, .climb_height = 3, .seed = 9 },
        .{ 0, 0 },
        100_000,
        .{ 0, 0, 0 },
        20,
    );
    defer sim.deinit();
    for (0..30) |_| try sim.tick(&pool, tick_dt);
    sim.stats.reset();
    for (0..30) |_| try sim.tick(&pool, tick_dt);
    const mean_ms = sim.stats.meanMs(.total);
    std.debug.print("\ncrowd pile: 100000 units on one target, 8 threads: {d:.2} ms/tick mean (hash {d:.2}, steer {d:.2}) [{s}]\n", .{
        mean_ms,
        sim.stats.meanMs(.hash),
        sim.stats.meanMs(.steer),
        @tagName(builtin.mode),
    });
    if (budgetAsserted()) try expect(mean_ms <= 4.0);
}

test "gate 25a: the same digest after 600 ticks with 1, 4 and 8 threads" {
    const thread_counts = [_]u32{ 1, 4, 8 };
    var finals: [thread_counts.len]u64 = undefined;
    var samples: [thread_counts.len][6]u64 = undefined;
    for (thread_counts, 0..) |threads, run| {
        var pool = try jobs.Pool.init(allocator, std.testing.io, threads);
        defer pool.deinit();
        try expectEqual(if (builtin.single_threaded) @as(u32, 1) else threads, pool.threadCount());
        var sim = try swarm(
            .{ .min_x = -40, .min_z = -40, .size_x = 80, .size_z = 80, .cell_size = 1 },
            .{ .capacity = 20_000, .speed = 3, .radius = 0.3, .separation = 1, .climb_height = 2, .seed = 3 },
            .{ 36, 0 },
            20_000,
            .{ -20, 0, 0 },
            15,
        );
        defer sim.deinit();
        // Something to steer around, so the field and the collision rules run.
        sim.blockBox(-2, -10, 2, 10, 1.5);
        for (0..600) |tick| {
            try sim.tick(&pool, tick_dt);
            if (tick % 100 == 99) samples[run][tick / 100] = sim.digest();
        }
        finals[run] = sim.digest();
    }
    for (thread_counts[1..], 1..) |threads, run| {
        if (finals[run] != finals[0]) {
            std.debug.print("crowd digest differs: {x:0>16} with 1 thread, {x:0>16} with {d}\n", .{ finals[0], finals[run], threads });
            return error.TestExpectedEqual;
        }
        try std.testing.expectEqualSlices(u64, &samples[0], &samples[run]);
    }
    // …and the digest is of moving units, not of a constant.
    try expect(samples[0][0] != samples[0][5]);
}

/// Whether any live unit stands inside the axis-aligned box on the ground plane.
fn anyInside(sim: *const crowd.Simulation, min_x: f32, min_z: f32, max_x: f32, max_z: f32) bool {
    const count = sim.aliveCount();
    for (sim.units.x[0..count], sim.units.z[0..count]) |ux, uz| {
        if (ux > min_x and ux < max_x and uz > min_z and uz < max_z) return true;
    }
    return false;
}

/// How many live units are within `radius` of a point on the ground plane.
fn countNear(sim: *const crowd.Simulation, point: [2]f32, radius: f32) u32 {
    var found: u32 = 0;
    const count = sim.aliveCount();
    for (sim.units.x[0..count], sim.units.z[0..count]) |ux, uz| {
        const dx = ux - point[0];
        const dz = uz - point[1];
        if (dx * dx + dz * dz <= radius * radius) found += 1;
    }
    return found;
}

test "gate 25a: the flow field steers units around an obstacle to a target" {
    var pool = try jobs.Pool.init(allocator, std.testing.io, 4);
    defer pool.deinit();
    const target = [2]f32{ 14, 0 };
    var sim = try swarm(
        .{ .min_x = -20, .min_z = -20, .size_x = 40, .size_z = 40, .cell_size = 1 },
        .{ .capacity = 600, .speed = 4, .radius = 0.3, .separation = 0.6, .seed = 11 },
        target,
        500,
        .{ -14, 0, 0 },
        3,
    );
    defer sim.deinit();
    // A wall between the swarm and the target, open at both ends.
    sim.blockBox(-1, -12, 1, 12, 2);
    try expect(!anyInside(&sim, -1, -12, 1, 12));

    var ticks: u32 = 0;
    while (ticks < 900) : (ticks += 1) {
        try sim.tick(&pool, tick_dt);
        if (anyInside(&sim, -1, -12, 1, 12)) {
            std.debug.print("a unit is inside the wall on tick {d}\n", .{ticks});
            return error.UnitInsideObstacle;
        }
    }
    const reached = countNear(&sim, target, 8);
    std.debug.print("crowd: {d} of {d} units within 8 m of the target after {d} ticks\n", .{ reached, sim.aliveCount(), ticks });
    try expect(reached * 10 >= sim.aliveCount() * 9);
    // They went AROUND: the field's rebuild count says the wall was in it.
    try expect(sim.field.rebuilds >= 1);
}

test "gate 25a: a swarm climbs a 3 m wall where density is high" {
    var pool = try jobs.Pool.init(allocator, std.testing.io, 4);
    defer pool.deinit();
    const region = crowd.Region{ .min_x = -20, .min_z = -20, .size_x = 40, .size_z = 40, .cell_size = 1 };
    const wall_top: f32 = 3;

    // Dense: 3,000 units pressed against a wall that spans the whole region.
    var dense = try swarm(region, .{
        .capacity = 3000,
        .speed = 3,
        .radius = 0.3,
        .separation = 0.8,
        .climb_density = 5,
        .climb_height = 4,
        .climb_speed = 2,
        .seed = 5,
    }, .{ 14, 0 }, 3000, .{ -6, 0, 0 }, 4);
    defer dense.deinit();
    dense.blockBox(0, -20, 2, 20, wall_top);
    var highest: f32 = 0;
    for (0..900) |_| {
        try dense.tick(&pool, tick_dt);
        highest = @max(highest, dense.maxHeight());
    }
    const crossed = countNear(&dense, .{ 14, 0 }, 12);
    std.debug.print("crowd: dense swarm climbed to {d:.2} m; {d} of {d} crossed the wall\n", .{ highest, crossed, dense.aliveCount() });
    try expect(highest >= wall_top);
    try expect(crossed >= dense.aliveCount() / 10);

    // Sparse: thirty units at the same wall never climb it.
    var sparse = try swarm(region, .{
        .capacity = 30,
        .speed = 3,
        .radius = 0.3,
        .separation = 0.8,
        .climb_density = 5,
        .climb_height = 4,
        .climb_speed = 2,
        .seed = 5,
    }, .{ 14, 0 }, 30, .{ -6, 0, 0 }, 4);
    defer sparse.deinit();
    sparse.blockBox(0, -20, 2, 20, wall_top);
    var sparse_highest: f32 = 0;
    for (0..900) |_| {
        try sparse.tick(&pool, tick_dt);
        sparse_highest = @max(sparse_highest, sparse.maxHeight());
    }
    std.debug.print("crowd: sparse group climbed to {d:.2} m\n", .{sparse_highest});
    try expect(sparse_highest < 0.5);
    try expectEqual(@as(u32, 0), countNear(&sparse, .{ 14, 0 }, 12));
}

// ─── Through a Session ──────────────────────────────────────────────────────

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(scene_json: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "proj/scenes/main.json", .data = scene_json });
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// A camera, a target and one crowd of `count` units around the origin.
fn crowdScene(comptime count: u32) []const u8 {
    return std.fmt.comptimePrint(
        \\{{"zigame_scene":1,"entities":[
        \\{{"id":0,"name":"Camera","parent":null,"components":{{"Transform":{{"position":[0,30,40]}},"Camera":{{"active":true}}}}}},
        \\{{"id":1,"name":"Base","parent":null,"components":{{"Transform":{{"position":[20,0,0]}},"Tag":{{"value":"base"}}}}}},
        \\{{"id":2,"name":"Swarm","parent":null,"components":{{"Transform":{{"position":[0,0,0]}},"Crowd":{{"capacity":{d},"spawn_at_start":{d},"spawn_radius":10,"region_size":80,"target_tag":"base","speed":3}}}}}}
        \\]}}
    , .{ count, count });
}

test "gate 25a: a scene's Crowd spawns its units, the digest carries them and Stop forgets them" {
    var fixture = try Fixture.init(crowdScene(2000));
    defer fixture.deinit();
    const session = fixture.session;
    session.crowds.threads = 4;
    const ops = session.ops();

    // Stopped, the crowd exists and its units stand where they were spawned:
    // the preview draws them before Play.
    const stats = try ops.crowdStats(allocator);
    defer Session.freeCrowdStats(allocator, stats);
    try expectEqual(@as(usize, 1), stats.crowds.len);
    try expectEqual(@as(u32, 2000), stats.crowds[0].alive);
    try std.testing.expectEqualStrings("Swarm", stats.crowds[0].name);
    const before = session.stateDigest();

    // Play: the units move, and the digest says so even though no component
    // field changed.
    try ops.setPlayState(.playing);
    try ops.step(30);
    const during = session.stateDigest();
    try expect(during != before);
    const moved = try ops.crowdStats(allocator);
    defer Session.freeCrowdStats(allocator, moved);
    try expectEqual(@as(u32, 2000), moved.crowds[0].alive);
    try expectEqual(@as(u32, 4), moved.threads);
    try expect(moved.crowds[0].ticks > 0);

    // A kill is a trace row.
    const killed = try ops.crowdDamage(.{ .entity = 2, .position = .{ 0, 0, 0 }, .radius = 3, .amount = 0 });
    try expect(killed.affected > 0);
    const rows = try ops.events(allocator, .{ .kind = "crowd_death", .max = 500 });
    defer Session.freeEventRecords(allocator, rows);
    try expectEqual(@as(usize, @min(killed.affected, crowd.max_death_rows)), rows.len);

    // Stop restores the scene, and with it the crowd as it was at Play.
    try ops.setPlayState(.stopped);
    const after = try ops.crowdStats(allocator);
    defer Session.freeCrowdStats(allocator, after);
    try expectEqual(@as(u32, 2000), after.crowds[0].alive);
    try expectEqual(before, session.stateDigest());
}
