//! Whom a player's blow meets: the others where they were on that player's
//! screen, the rest where it is, and nobody who had been behind cover for long.
//! Asked every way a game asks (a ray, a moving sphere, a sphere, a box, the
//! box of a behaviour), in a world with depth and in one without.
const std = @import("std");
const components = @import("../components/mod.zig");
const lag_comp = @import("lag_comp.zig");
const math = @import("../math/vec.zig");
const physics = @import("../physics/physics.zig");
const shot_log = @import("shot_log.zig");
const sync = @import("state_sync.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Judge = @import("judge.zig").Judge;
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

/// The player whose blows are judged, and one they are aimed at.
const shooter: u8 = 1;
const runner: u8 = 2;
/// How far back the shooter sees the others, ticks.
const back: usize = 30;
/// Ticks behind cover that save somebody.
const cover: u32 = 12;

/// The five ways a game asks.
const Way = enum { ray, sweep, sphere, box, behaviour };
const Met = std.EnumArray(Way, bool);
const all = Met.initFill(true);
const none = Met.initFill(false);

/// A world written down tick by tick, as a host does.
const Field = struct {
    world: World,
    simulation: *physics.PhysicsWorld,
    history: lag_comp.History,
    log: shot_log.Log = .{},
    tick: u64 = 0,

    fn begin(engine: physics.Engine) !Field {
        var field = Field{
            .world = World.init(allocator),
            .simulation = try physics.PhysicsWorld.createWith(allocator, engine),
            .history = lag_comp.History.init(allocator),
        };
        field.history.fair = .{ .cover_ticks = cover, .snapshot_interval = 2 };
        field.history.setLags(&.{@intCast(back * 4)});
        return field;
    }

    fn end(self: *Field) void {
        self.history.deinit();
        self.simulation.destroy();
        self.world.deinit();
    }

    const What = struct {
        /// Whose it is, 0 for nobody's.
        slot: u8 = 0,
        sent: bool = true,
        motion: components.MotionType = .kinematic,
        half: [3]f32 = .{ 0.4, 0.9, 0.4 },
        rate: f32 = 0,
        trigger: bool = false,
        /// A `CharacterBody` instead of a body and a box.
        walks: bool = false,
    };

    fn put(self: *Field, place: math.Vec, what: What) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, components.Transform, .{ .position = place });
        if (what.slot != 0) {
            try self.world.setComponent(entity, components.PlayerSlot, .{ .slot = what.slot });
            try self.world.setComponent(entity, components.Health, .{});
        }
        if (what.sent) try self.world.setComponent(entity, components.Replicated, .{ .rate = what.rate });
        if (what.walks) {
            try self.world.setComponent(entity, components.CharacterBody, .{});
            return entity;
        }
        try self.world.setComponent(entity, components.RigidBody, .{ .motion = what.motion, .gravity_scale = 0, .is_trigger = what.trigger });
        try self.world.setComponent(entity, components.Collider, .{ .shape = .box, .size = math.vec3(what.half[0], what.half[1], what.half[2]) });
        return entity;
    }

    /// Put `entity` elsewhere at once: a loose body by the engine, the others
    /// by what the scene says.
    fn move(self: *Field, entity: Entity, place: math.Vec) void {
        const transform = self.world.getComponentMut(entity, components.Transform).?;
        if (self.world.getComponent(entity, components.RigidBody)) |body| {
            if (body.motion == .dynamic) _ = self.simulation.shiftBody(entity, place - transform.position);
        }
        transform.position = place;
    }

    fn run(self: *Field, count: usize) !void {
        for (0..count) |_| {
            self.simulation.sync(&self.world);
            self.simulation.step(physics.fixed_dt);
            self.simulation.writeBack(&self.world);
            try self.history.record(&self.world, null, self.tick);
            self.tick += 1;
        }
    }

    fn judge(self: *Field) !Judge {
        self.simulation.sync(&self.world);
        self.history.log = &self.log;
        return (try Judge.open(&self.history, &self.world, self.simulation, shooter)).?;
    }

    /// Whether a narrow blow from `from` at `place` meets `target`, each way.
    fn met(self: *Field, from: math.Vec, place: math.Vec, target: Entity) !Met {
        var asked = try self.judge();
        var out: [16]Entity = undefined;
        const way = place - from;
        const far = @sqrt(@reduce(.Add, way * way)) + 1;
        const first = asked.cast(from, way, far, 0, .{});
        const swept = asked.cast(from, way, far, 0.1, .{});
        var answer = none;
        answer.set(.ray, first != null and first.?.entity == target);
        answer.set(.sweep, swept != null and swept.?.entity == target);
        answer.set(.sphere, contains(out[0..asked.sphere(place, 0.2, .{}, &out)], target));
        answer.set(.box, contains(out[0..asked.box(place, math.vec3(0.2, 0.2, 0.2), math.qidentity, .{}, &out)], target));
        answer.set(.behaviour, contains(out[0..asked.standing(.hitbox, .{ .centre = place, .half = math.vec3(0.3, 0.3, 0.3) }, "", from, 9999, &out)], target));
        return answer;
    }
};

fn contains(list: []const Entity, entity: Entity) bool {
    return std.mem.indexOfScalar(Entity, list, entity) != null;
}

/// From high above a place, where nothing stands between.
fn above(place: math.Vec) math.Vec {
    return place + math.vec3(0, 6, 0);
}

const engines = [_]physics.Engine{ .three_d, .two_d };

test "a blow meets the others where its player saw them, a loose crate in both places, and the rest where it is" {
    for (engines) |engine| {
        var field = try Field.begin(engine);
        defer field.end();
        const there = math.vec3(0, 0, 0);
        const here = math.vec3(3, 0, 0);
        // Each moved three metres since, in a row of its own up the page.
        const Case = struct { what: Field.What, then: Met, now: Met };
        const cases = [_]Case{
            .{ .what = .{ .slot = runner }, .then = all, .now = none },
            .{ .what = .{}, .then = all, .now = none },
            .{ .what = .{ .motion = .dynamic }, .then = all, .now = all },
            .{ .what = .{ .sent = false }, .then = none, .now = all },
            .{ .what = .{ .slot = shooter }, .then = none, .now = all },
        };
        var made: [cases.len]Entity = undefined;
        for (cases, &made, 0..) |case, *entity, row| entity.* = try field.put(there + up(row), case.what);
        try field.run(40);
        for (made, 0..) |entity, row| field.move(entity, here + up(row));
        try field.run(back / 2);
        for (cases, made, 0..) |case, entity, row| {
            try expectEqual(case.then, try field.met(above(there + up(row)) - math.vec3(0, 3, 0), there + up(row), entity));
            try expectEqual(case.now, try field.met(above(here + up(row)) - math.vec3(0, 3, 0), here + up(row), entity));
        }
    }
}

/// Rows far enough apart that a blow in one meets nobody of another.
fn up(row: usize) math.Vec {
    return math.vec3(0, @floatFromInt(row * 8), 0);
}

test "whoever ran behind a wall a moment ago is still hit, whoever has been there longer is spared" {
    for (engines) |engine| {
        var hidden_for: [6]bool = undefined;
        for ([_]usize{ 1, 6, cover, cover + 1, cover + 4, back - 2 }, &hidden_for) |ticks, *hit| {
            var field = try Field.begin(engine);
            defer field.end();
            const open = math.vec3(0, 0, 0);
            const from = math.vec3(-6, 0, 0);
            const target = try field.put(open, .{ .slot = runner });
            _ = try field.put(from, .{ .slot = shooter });
            _ = try field.put(math.vec3(2, 0, 0), .{ .sent = false, .motion = .static, .half = .{ 0.2, 4, 4 } });
            try field.run(50);
            field.move(target, math.vec3(4, 0, 0));
            try field.run(ticks);
            const answer = try field.met(from + math.vec3(1, 0, 0), open, target);
            // Every way of asking says the same.
            try expect(std.meta.eql(answer, all) or std.meta.eql(answer, none));
            hit.* = std.meta.eql(answer, all);
            const tally = field.log.tally;
            try expectEqual(@as(u64, if (hit.*) 5 else 0), tally.looked_back);
            try expectEqual(@as(u64, if (hit.*) 0 else 5), tally.covered);
        }
        try expectEqual([_]bool{ true, true, true, false, false, false }, hidden_for);
    }
}

test "a door that shut a moment ago is no cover yet, and one that was shut on the player's screen stops the shot" {
    for (engines) |engine| {
        const from = math.vec3(-5, 0, 0);
        const way = math.vec3(1, 0, 0);
        const shut = math.vec3(2, 0, 0);
        const open = math.vec3(2, 20, 0);
        // Shut for a moment, shut for long, and shut until just now.
        for ([_]usize{ 4, back - 4, 4 }, 0..) |ticks, round| {
            var field = try Field.begin(engine);
            defer field.end();
            const target = try field.put(math.vec3(4, 0, 0), .{ .slot = runner });
            const door = try field.put(if (round == 2) shut else open, .{ .half = .{ 0.2, 4, 4 } });
            try field.run(50);
            field.move(door, if (round == 2) open else shut);
            try field.run(ticks);
            var asked = try field.judge();
            const hit = asked.cast(from, way, 50, 0, .{});
            const log = &field.log;
            switch (round) {
                0 => {
                    try expectEqual(target, hit.?.entity);
                    try expectEqual(@as(u64, 1), log.tally.looked_back);
                },
                1 => {
                    try expect(hit == null);
                    try expectEqual(@as(u64, 1), log.tally.covered);
                    try expectEqual(cover, log.recent(0).?.hidden_for);
                },
                else => {
                    try expectEqual(door, hit.?.entity);
                    try expectApproxEqAbs(@as(f32, 6.8), hit.?.distance, 1e-3);
                },
            }
        }
    }
}

test "cover spares nobody who stands where the blow lands, and nobody but players" {
    for (engines) |engine| {
        var field = try Field.begin(engine);
        defer field.end();
        const from = math.vec3(-6, 0, 0);
        const behind = math.vec3(4, 0, 0);
        const target = try field.put(behind, .{ .slot = runner });
        const enemy = try field.put(math.vec3(0, 0, 0), .{});
        _ = try field.put(math.vec3(2, 0, 0), .{ .sent = false, .motion = .static, .half = .{ 0.2, 4, 4 } });
        try field.run(50);
        field.move(enemy, math.vec3(6, 0, 0));
        try field.run(back - 4);
        // A blast that reaches through the wall is the game's own rule.
        var asked = try field.judge();
        var out: [8]Entity = undefined;
        try expect(contains(out[0..asked.sphere(math.vec3(1, 0, 0), 3, .{}, &out)], target));
        try expect(contains(out[0..asked.standing(.hitbox, .{ .centre = behind, .half = math.vec3(1, 1, 1) }, "", from, 9999, &out)], target));
        // The game's own enemies hide behind nothing.
        try expectEqual(all, try field.met(from, math.vec3(0, 0, 0), enemy));
        try expectEqual(@as(u64, 0), field.log.tally.covered);
    }
}

test "what its player had not seen yet is not there, and a number given again is met where it is" {
    for (engines) |engine| {
        var field = try Field.begin(engine);
        defer field.end();
        const place = math.vec3(0, 0, 0);
        _ = try field.put(math.vec3(20, 0, 0), .{ .slot = shooter });
        const first = try field.put(math.vec3(10, 0, 0), .{});
        try field.run(40);
        const late = try field.put(place, .{});
        try field.run(5);
        try expectEqual(none, try field.met(above(place), place, late));
        try expect(field.log.tally.elsewhere > 0);
        // Another thing under the same number, made in this very step.
        field.world.destroyEntity(first);
        const again = try field.put(math.vec3(10, 0, 0) + up(1), .{});
        try expectEqual(first, again);
        try expectEqual(none, try field.met(above(math.vec3(10, 0, 0)), math.vec3(10, 0, 0), again));
        try expectEqual(all, try field.met(above(math.vec3(10, 0, 0) + up(1)), math.vec3(10, 0, 0) + up(1), again));
    }
}

test "a thing that is sent less often is judged where it was drawn, that much later" {
    var field = try Field.begin(.three_d);
    defer field.end();
    const often = try field.put(math.vec3(0, 0, 0), .{});
    const seldom = try field.put(math.vec3(0, 0, 10), .{ .rate = 5 });
    const later = sync.drawnLater(field.world.getComponent(seldom, components.Replicated).?, 2);
    try expectEqual(@as(u32, 10), later);
    // A tenth of a metre a tick.
    for (0..70) |tick| {
        const along: f32 = @floatFromInt(tick);
        field.move(often, math.vec3(along * 0.1, 0, 0));
        field.move(seldom, math.vec3(along * 0.1, 0, 10));
        try field.run(1);
    }
    var asked = try field.judge();
    const seen_often = asked.cast(math.vec3(-5, 0, 0), math.vec3(1, 0, 0), 50, 0, .{}).?;
    const seen_seldom = asked.cast(math.vec3(-5, 0, 10), math.vec3(1, 0, 0), 50, 0, .{}).?;
    try expectApproxEqAbs(@as(f32, 5 + 3.9 - 0.4), seen_often.distance, 1e-3);
    try expectApproxEqAbs(@as(f32, 5 + 2.9 - 0.4), seen_seldom.distance, 1e-3);
}

test "what a question leaves out it leaves out of the past too" {
    for (engines) |engine| {
        var field = try Field.begin(engine);
        defer field.end();
        field.simulation.configure("", physics.layers.fromManifest(allocator, "{\"collision\":{\"layers\":[\"default\",\"ghosts\"]}}"));
        const from = math.vec3(-6, 0, 0);
        const sensor = try field.put(math.vec3(0, 0, 0), .{ .trigger = true });
        const ghost = try field.put(math.vec3(2, 0, 0), .{});
        const layer = field.world.getComponentMut(ghost, components.Collider).?;
        @memcpy(layer.layer[0.."ghosts".len], "ghosts");
        layer.layer_len = "ghosts".len;
        const crate = try field.put(math.vec3(4, 0, 0), .{ .motion = .dynamic });
        const last = try field.put(math.vec3(6, 0, 0), .{});
        try field.run(40);
        for ([_]Entity{ sensor, ghost, crate, last }, 0..) |entity, index| field.move(entity, math.vec3(@as(f32, @floatFromInt(index)) * 2, 12, 0));
        try field.run(back / 2);
        const way = math.vec3(1, 0, 0);
        var asked = try field.judge();
        try expectEqual(ghost, asked.cast(from, way, 50, 0, .{}).?.entity);
        try expectEqual(sensor, asked.cast(from, way, 50, 0, .{ .include_triggers = true }).?.entity);
        try expectEqual(crate, asked.cast(from, way, 50, 0, .{ .layer_mask = 1 }).?.entity);
        try expectEqual(crate, asked.cast(from, way, 50, 0, .{ .ignore = &.{ghost} }).?.entity);
        try expectEqual(last, asked.cast(from, way, 50, 0, .{ .ignore = &.{ghost}, .walls_only = true }).?.entity);
        try expect(asked.cast(from, way, 5, 0, .{}) == null);
        // All of them, the nearest first, each once.
        var hits: [8]physics.RaycastHit = undefined;
        const count = asked.castAll(from, way, 50, .{ .include_triggers = true }, &hits);
        try expectEqual(@as(usize, 4), count);
        for ([_]Entity{ sensor, ghost, crate, last }, hits[0..count], 0..) |entity, hit, index| {
            try expectEqual(entity, hit.entity);
            try expectApproxEqAbs(5.6 + @as(f32, @floatFromInt(index)) * 2, hit.distance, 1e-3);
        }
        // With room for two, the two nearest.
        try expectEqual(@as(usize, 2), asked.castAll(from, way, 50, .{ .include_triggers = true }, hits[0..2]));
        try expectEqual(ghost, hits[1].entity);
    }
}

test "somebody who walks is a character in the past as well" {
    var field = try Field.begin(.three_d);
    defer field.end();
    _ = try field.put(math.vec3(0, -1, 0), .{ .sent = false, .motion = .static, .half = .{ 30, 0.1, 30 } });
    const walker = try field.put(math.vec3(0, 0, 0), .{ .slot = runner, .walks = true });
    try field.run(40);
    field.move(walker, math.vec3(5, 0, 0));
    try field.run(back / 2);
    var asked = try field.judge();
    const from = math.vec3(0, 0, 6);
    try expectEqual(walker, asked.cast(from, math.vec3(0, 0, -1), 50, 0, .{}).?.entity);
    try expect(asked.cast(from, math.vec3(0, 0, -1), 50, 0, .{ .include_characters = false }) == null);
}

test "nothing is looked back to without the project's word, without a lag, or by a client" {
    var field = try Field.begin(.three_d);
    defer field.end();
    _ = try field.put(math.vec3(0, 0, 0), .{});
    try field.run(40);
    const Asked = struct {
        fn of(self: *Field, slot: u8) !bool {
            return try Judge.open(&self.history, &self.world, self.simulation, slot) != null;
        }
    };
    try expect(try Asked.of(&field, shooter));
    // A slot that plays on the host itself sees the present.
    try expect(!try Asked.of(&field, runner));
    try expect(!try Asked.of(&field, 0));
    field.history.view_only = true;
    try expect(!try Asked.of(&field, shooter));
    field.history.view_only = false;
    field.history.fair = null;
    try expect(!try Asked.of(&field, shooter));
    try expect(try Judge.open(null, &field.world, field.simulation, shooter) == null);
    try expectEqual(@as(u64, 1), field.history.rewinds);
}

test "the log says where its player saw the target, where the host had it, and why it did not count" {
    var field = try Field.begin(.three_d);
    defer field.end();
    const target = try field.put(math.vec3(0, 0, 0), .{ .slot = runner });
    try field.run(40);
    field.move(target, math.vec3(3, 0, 0));
    try field.run(back / 2);
    var asked = try field.judge();
    _ = asked.cast(math.vec3(0, 0, 6), math.vec3(0, 0, -1), 50, 0, .{});
    _ = asked.cast(math.vec3(3, 0, 6), math.vec3(0, 0, -1), 50, 0, .{});
    _ = asked.cast(math.vec3(9, 0, 6), math.vec3(0, 0, -1), 50, 0, .{});
    const log = &field.log;
    const hit = log.recent(2).?;
    try expectEqual(shot_log.Verdict.looked_back, hit.verdict);
    try expectEqual(target, hit.target);
    try expectApproxEqAbs(@as(f32, 3), hit.apart(), 1e-4);
    try expectApproxEqAbs(@as(f32, 500), hit.backMs(), 1e-2);
    try expectApproxEqAbs(@as(f32, 0), hit.then.?.centre[0], 1e-4);
    try expectApproxEqAbs(@as(f32, 3), hit.now.?.centre[0], 1e-4);
    try expectEqual(shot_log.Verdict.elsewhere, log.recent(1).?.verdict);
    try expectEqual(target, log.recent(1).?.target);
    try expectEqual(shot_log.Verdict.missed, log.recent(0).?.verdict);
}
