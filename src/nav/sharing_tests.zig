//! Several on one ladder, and over one gap: they take turns, nobody waits for
//! ever, and no two bodies are in one place.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const test_stage = @import("test_stage.zig");
const avoid = @import("avoid.zig");
const Crossing = @import("crossing.zig").Crossing;
const doorways = @import("doorways.zig");
const link_mod = @import("link.zig");
const manners = @import("manners.zig");
const others_mod = @import("others.zig");
const search = @import("search.zig");
const sharing = @import("sharing.zig");
const walker_mod = @import("walker.zig");

const Entity = test_stage.Entity;
const Stage = test_stage.Stage;
const Walker = walker_mod.Walker;
const sentTo = test_stage.sentTo;
const dt = test_stage.dt;

/// Where the ladder of `tower` begins and ends.
const foot = [3]f32{ 1.3, 0, 0 };
const top = [3]f32{ 2.7, 4, 0 };

/// A floor, a block 4 m high on it and a ladder up its side.
fn tower(stage: *Stage) !void {
    _ = try stage.box(.{ -12, -1, -8 }, .{ 10, 0, 8 });
    _ = try stage.box(.{ 2, 0, -5 }, .{ 10, 4, 5 });
    try leanLadder(stage);
}

fn leanLadder(stage: *Stage) !void {
    const ladder = try stage.box(.{ 1.8, 0, -0.3 }, .{ 2, 4, 0.3 });
    try stage.fixture.world.setComponent(ladder, components.NavLink, .{
        .kind = .ladder,
        .start = math.vec3(foot[0] - 1.9, foot[1] - 2, 0),
        .end = math.vec3(top[0] - 1.9, top[1] - 2, 0),
    });
}

/// Metres two bodies are in each other, less than nothing when they are apart.
fn depth(stage: *const Stage, one: Entity, other: Entity) f32 {
    const mine = stage.walker(one);
    const theirs = stage.walker(other);
    const beside = mine.radius + theirs.radius - search.flatDistance(stage.at(one), stage.at(other));
    return @min(beside, @min(mine.height, theirs.height) - @abs(stage.at(one)[1] - stage.at(other)[1]));
}

const Group = struct {
    stage: *Stage,
    people: []const Entity,
    /// The deepest two of them were in each other, and may be.
    deepest: f32 = -100,
    most: f32 = 0.08,
    /// From where to where along x there is room for one, who got off a link
    /// already, and the seconds each of those stood about there.
    narrow: [2]f32 = .{ 0, 0 },
    crossed: [13]bool = @splat(false),
    stood: [13]f32 = @splat(0),
    /// The longest anybody walked with its back first, and for how long each does now.
    blind: f32 = 0,
    backs: [13]f32 = @splat(0),

    fn step(self: *Group) !void {
        try self.stage.tick();
        for (self.people, 0..) |one, number| {
            for (self.people[number + 1 ..]) |other| self.deepest = @max(self.deepest, depth(self.stage, one, other));
            const own = self.stage.walker(one);
            if (own.crossing != null) self.crossed[number] = true;
            const x = self.stage.at(one)[0];
            const stands = own.crossing == null and avoid.lengthOf(own.velocity) < 0.5;
            if (self.crossed[number] and stands and x > self.narrow[0] and x < self.narrow[1]) self.stood[number] += dt;
            self.backs[number] = if (own.crossing == null and avoid.dot(own.velocity, own.facing) < -2) self.backs[number] + dt else 0;
            self.blind = @max(self.blind, self.backs[number]);
        }
    }

    fn tell(self: *const Group) void {
        std.debug.print("{d:.3} m in each other after {d:.2} s\n", .{ self.deepest, @as(f32, @floatFromInt(self.stage.navigation.now)) * dt });
        for (self.people) |person| {
            const own = self.stage.walker(person);
            std.debug.print("{d} is {t} ({t}) at {any}\n", .{ person, own.state, own.holdup, self.stage.at(person) });
        }
    }

    /// Until all of them arrived, with nobody in anybody else's place or stuck.
    fn arrive(self: *Group, seconds: f32) !void {
        errdefer self.tell();
        while (self.stage.arrivals(self.people) < self.people.len) {
            if (@as(f32, @floatFromInt(self.stage.navigation.now)) * dt > seconds) return error.NeverArrived;
            try self.step();
        }
        try testing.expect(self.deepest < self.most);
        for (self.people) |person| try testing.expect(!self.stage.saidStuck(person));
    }

    /// Until all of them arrived or the time is up: what came of it.
    fn watch(self: *Group, seconds: f32) !Outcome {
        const ticks: u64 = @intFromFloat(seconds / dt);
        while (self.stage.arrivals(self.people) < self.people.len and self.stage.navigation.now < ticks) try self.step();
        var outcome: Outcome = .{
            .seconds = @as(f32, @floatFromInt(self.stage.navigation.now)) * dt,
            .deepest = self.deepest,
            .blind = self.blind,
            .missing = self.people.len - self.stage.arrivals(self.people),
        };
        for (self.people, self.stood[0..self.people.len]) |person, stood| {
            outcome.stood = @max(outcome.stood, stood);
            outcome.stuck += @intFromBool(self.stage.saidStuck(person));
        }
        return outcome;
    }
};

const Outcome = struct {
    seconds: f32,
    deepest: f32,
    blind: f32,
    /// How many did not arrive, and how many said that they were stuck.
    missing: usize,
    stuck: usize = 0,
    /// The longest anybody who got off stood about where there is room for one.
    stood: f32 = 0,

    /// They all got there, with nobody in anybody else's place, or in the way
    /// for longer than that.
    fn expectGood(self: *const Outcome, stood: f32) !void {
        errdefer std.debug.print("{any}\n", .{self.*});
        try testing.expect(self.missing == 0 and self.stuck == 0);
        try testing.expect(self.deepest < 0.08);
        try testing.expect(self.stood < stood);
        try testing.expect(self.blind < 0.4);
    }
};

test "navmesh sharing: two who want one ladder from its two ends take turns, whoever comes first" {
    for ([_]f32{ 0, 0.3, 0.9, 1.8, 3.2, 4.5 }) |farther| {
        for ([_]bool{ false, true }) |lower_first| {
            var stage = try Stage.init(1);
            defer stage.deinit();
            try tower(&stage);
            // Both 2.3 m from their end of it, and one of them so much farther.
            const low: f32 = if (lower_first) 0 else farther;
            const high: f32 = if (lower_first) farther else 0;
            const people = [2]Entity{
                try stage.agent(.{ foot[0] - 2.3 - low, 0, 0 }, sentTo(.{ 7, 4, 2 })),
                try stage.agent(.{ top[0] + 2.3 + high, 4, 0 }, sentTo(.{ -5, 0, -2 })),
            };
            var group: Group = .{ .stage = &stage, .people = &people };
            errdefer std.debug.print("the one from {s} had {d:.1} m farther to it\n", .{ if (lower_first) "above" else "below", farther });
            try group.arrive(12);
        }
    }
}

test "navmesh sharing: who lets another off a ladder stands a step back from it, and watches it" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try tower(&stage);
    const climber = try stage.agent(.{ foot[0] - 0.1, 0, 0 }, sentTo(.{ 7, 4, 3 }));
    // All but there when the other one gets on.
    const waiter = try stage.agent(.{ top[0] + 0.5, 4, 0 }, sentTo(.{ -5, 0, -2 }));
    try stage.run(1);
    const own = stage.walker(waiter);
    errdefer std.debug.print("{t} ({t}) at {any}, looks along {any}\n", .{ own.state, own.holdup, stage.at(waiter), own.facing });
    try testing.expect(stage.walker(climber).crossing != null);
    try testing.expectEqual(walker_mod.Holdup.doorway, own.holdup);
    // Two bodies have 0.8 m from one middle to the other, and some room.
    const off = search.flatDistance(stage.at(waiter), top);
    try testing.expect(off > 0.82 and off < 1.1);
    // The ladder leads down that way.
    try testing.expect(avoid.dot(own.facing, .{ -1, 0 }) > 0.99);
    const people = [2]Entity{ climber, waiter };
    var group: Group = .{ .stage = &stage, .people = &people };
    try group.arrive(9);
}

test "navmesh sharing: who waits lets by who comes off the ladder, however much it matters" {
    for ([_][2]i32{ .{ 0, 0 }, .{ 10, 0 }, .{ 0, 10 } }) |ranks| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -12, -1, -8 }, .{ 10, 0, 8 });
        // The top of a wall: two get past each other only if neither keeps to its middle.
        _ = try stage.box(.{ 2, 0, -1 }, .{ 14, 4, 1 });
        try leanLadder(&stage);
        var told = [2]components.NavAgent{ sentTo(.{ -5, 0, -2 }), sentTo(.{ 11, 4, 0 }) };
        for (&told, ranks) |*one, rank| one.priority = rank;
        const people = [2]Entity{ try stage.agent(.{ 7, 4, 0 }, told[0]), try stage.agent(.{ 0, 0, 0 }, told[1]) };
        var group: Group = .{ .stage = &stage, .people = &people, .narrow = .{ 2.5, 8 } };
        errdefer std.debug.print("who comes from above matters {d}, who comes from below {d} and stood about for {d:.2} s\n", .{ ranks[0], ranks[1], group.stood[1] });
        // The way down takes 5.6 s alone, and the way up of the other one 2.8 s.
        try group.arrive(9);
        // It gets off the ladder and goes on.
        try testing.expect(group.stood[1] < 0.5);
    }
}

/// So many from below and from above who want the ladder of `tower` at the end
/// of a corridor for one, or in a closet with such a door. The first of those
/// from below have `farther` metres more to it than they could have, and all of
/// them matter as much as `priority` says.
fn closet(in_corridor: bool, below: usize, above: usize, farther: f32, priority: i32) !Outcome {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try tower(&stage);
    // Half as wide, and where its open end is.
    const half: f32 = if (in_corridor) 0.6 else 1;
    const open: f32 = if (in_corridor) -0.5 else -0.2;
    for ([_]f32{ -1, 1 }) |side| {
        const inner = side * half;
        const outer = side * (half + 0.3);
        _ = try stage.box(.{ open, 0, @min(inner, outer) }, .{ 2, 3, @max(inner, outer) });
        if (!in_corridor) _ = try stage.box(.{ open - 0.3, 0, @min(side * 0.6, outer) }, .{ open, 3, @max(side * 0.6, outer) });
    }
    var people: [13]Entity = undefined;
    for (people[0 .. below + above], 0..) |*person, number| {
        const place = if (number < below) number else number - below;
        const column = @as(f32, @floatFromInt(place / 3)) * 1.2;
        const row = (@as(f32, @floatFromInt(place % 3)) - 1) * 1.2;
        var told = sentTo(.{ 5.5 + column, 4, row + 2.5 });
        told.priority = priority;
        person.* = if (number < below)
            try stage.agent(.{ -3.5 - farther - column, 0, row }, told)
        else
            try stage.agent(.{ 7 + column, 4, row }, sentTo(.{ -8, 0, row - 5 }));
    }
    var group: Group = .{ .stage = &stage, .people = people[0 .. below + above], .narrow = .{ open - 0.8, foot[0] + 0.05 } };
    return group.watch(40);
}

test "navmesh sharing: at a ladder at the end of a corridor, or in a closet with a door for one, they wait outside" {
    for ([_]bool{ true, false }) |in_corridor| {
        errdefer std.debug.print("{s}\n", .{if (in_corridor) "in the corridor" else "in the closet"});
        // One of either, wherever the one from below is when the other gets on.
        for ([_]f32{ 0, 0.4, 0.8, 1.2, 2.4 }) |farther| {
            errdefer std.debug.print("{d:.1} m farther\n", .{farther});
            const outcome = try closet(in_corridor, 1, 1, farther, 0);
            try outcome.expectGood(0.5);
            // Alone the one from above takes 6.5 s, and the other one 5.5 s.
            try testing.expect(outcome.seconds < 12);
        }
        for ([_]i32{ 0, 10 }) |priority| {
            errdefer std.debug.print("those from below matter {d}\n", .{priority});
            try (try closet(in_corridor, 3, 3, 0, priority)).expectGood(0.5);
            // Of nine some are inside when who is above has waited long enough:
            // in the closet they have to make room for it.
            for ([_]f32{ 0, 1, 2 }) |farther| {
                errdefer std.debug.print("{d:.1} m farther\n", .{farther});
                const outcome = try closet(in_corridor, 9, 1, farther, priority);
                try outcome.expectGood(if (in_corridor) 0.6 else 0.5);
                try testing.expect(outcome.seconds < 32);
            }
        }
    }
}

test "navmesh sharing: who waits outside a corridor to a ladder looks into it, whichever way the ladder leads" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try tower(&stage);
    // Along the side of the block, for one, and shut behind the ladder.
    _ = try stage.box(.{ 0.4, 0, -4.5 }, .{ 0.7, 3, 0.9 });
    _ = try stage.box(.{ 0.7, 0, 0.6 }, .{ 2, 3, 0.9 });
    const mouth = [3]f32{ 1.35, 0, -4.5 };
    // It comes round the block, the other way than the ladder leads.
    const waiter = try stage.agent(.{ 9.5, 0, -6.5 }, sentTo(.{ 7, 4, 2 }));
    const climber = try stage.agent(.{ 7, 4, 0 }, sentTo(.{ -8, 0, -6.5 }));
    const people = [2]Entity{ waiter, climber };
    var group: Group = .{ .stage = &stage, .people = &people };
    errdefer group.tell();
    var waited: f32 = 0;
    // How much of where it looks is towards the corridor, at the least.
    var looks: f32 = 1;
    errdefer std.debug.print("it waited for {d:.2} s, and looked {d:.2} that way\n", .{ waited, looks });
    while (stage.fixture.recorder.count(.arrived) < 2) {
        if (stage.navigation.now > 60 * 20) return error.NeverArrived;
        try group.step();
        const own = stage.walker(waiter);
        if (!own.line.staysOut() or avoid.lengthOf(own.velocity) > 0.1) continue;
        const place = stage.at(waiter);
        const there = avoid.dot(own.facing, .{ mouth[0] - place[0], mouth[2] - place[2] });
        looks = @min(looks, there / search.flatDistance(place, mouth));
        waited += dt;
    }
    try testing.expect(waited > 0.5 and looks > 0.7);
    try testing.expect(group.deepest < 0.08 and group.blind < 0.4);
}

/// So many from either side of a footbridge for one with a gap in the middle,
/// those on the right `farther` metres more from it.
fn footbridge(each: usize, farther: f32) !Outcome {
    var stage = try Stage.init(1);
    defer stage.deinit();
    for ([_]f32{ -1, 1 }) |side| {
        // 5 m of bridge on either side of 2 m of nothing, and the bank it leads to.
        const ends = [3]f32{ 1 + side, 1 + side * 6, 1 + side * 16 };
        _ = try stage.box(.{ @min(ends[0], ends[1]), -1, -0.6 }, .{ @max(ends[0], ends[1]), 0, 0.6 });
        _ = try stage.box(.{ @min(ends[1], ends[2]), -1, -5 }, .{ @max(ends[1], ends[2]), 0, 5 });
    }
    var people: [12]Entity = undefined;
    for (people[0 .. each * 2], 0..) |*person, number| {
        const side: f32 = if (number % 2 == 0) -1 else 1;
        const column = @as(f32, @floatFromInt(number / 6)) * 1.3;
        const row = (@as(f32, @floatFromInt(number / 2 % 3)) - 1) * 1.3;
        var told = sentTo(.{ 1 - side * (12 + column), 0, -side * 2 + row });
        told.jump_far = 2.5;
        const off = 8 + column + (if (side > 0) farther else 0);
        person.* = try stage.agent(.{ 1 + side * off, 0, row }, told);
    }
    var group: Group = .{ .stage = &stage, .people = people[0 .. each * 2], .narrow = .{ -4.6, 6.6 } };
    return group.watch(40);
}

test "navmesh sharing: over a gap in a footbridge for one they go one way and then the other" {
    for ([_]f32{ 0, 1, 3 }) |farther| {
        errdefer std.debug.print("{d:.1} m farther\n", .{farther});
        const outcome = try footbridge(1, farther);
        try outcome.expectGood(0.5);
        // Alone it takes either of them 6 s.
        try testing.expect(outcome.seconds < 12);
    }
    try (try footbridge(3, 0)).expectGood(0.5);
}

test "navmesh sharing: before a ledge with a ladder on it only who would be in the way of who comes down waits" {
    for ([_]bool{ false, true }) |comes_by| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        // 1.3 m of ledge along the wall, with the ladder half way, and a floor at either end.
        _ = try stage.box(.{ 0.7, -1, -6 }, .{ 2, 0, 6 });
        _ = try stage.box(.{ -8, -1, -14 }, .{ 2, 0, -6 });
        _ = try stage.box(.{ -8, -1, 6 }, .{ 2, 0, 14 });
        _ = try stage.box(.{ 2, 0, -5 }, .{ 10, 4, 5 });
        try leanLadder(&stage);
        const waiter = try stage.agent(.{ 0.5, 0, -11.5 }, sentTo(.{ 7, 4, 2 }));
        const climber = try stage.agent(.{ 7, 4, 0 }, sentTo(.{ -3, 0, if (comes_by) -11 else 11 }));
        const people = [2]Entity{ waiter, climber };
        var group: Group = .{ .stage = &stage, .people = &people };
        // The nearest it came to the ladder before it was its turn.
        var nearest: f32 = 100;
        // When the one was off the ladder and the other one on it.
        var off_at: f32 = 0;
        var on_at: f32 = 0;
        errdefer std.debug.print("who comes down goes {s}; the other one waited {d:.2} m before the ladder and got on {d:.2} s later\n", .{ if (comes_by) "its way" else "the other way", nearest, on_at - off_at });
        errdefer group.tell();
        while (stage.fixture.recorder.count(.arrived) < 2) {
            if (stage.navigation.now > 60 * 16) return error.NeverArrived;
            try group.step();
            const own = stage.walker(waiter);
            const now = @as(f32, @floatFromInt(stage.navigation.now)) * dt;
            if (stage.walker(climber).crossing != null) off_at = now;
            if (on_at == 0 and own.crossing != null) on_at = now;
            if (stage.at(waiter)[1] < 0.1 and own.line.waits()) nearest = @min(nearest, search.flatDistance(stage.at(waiter), foot));
        }
        try testing.expect(group.deepest < 0.08);
        try testing.expect(if (comes_by) nearest > 6 else nearest < 1.1);
        // It does not wait for who goes the other way to be off the ledge as well.
        if (!comes_by) try testing.expect(on_at > off_at and on_at - off_at < 1.5);
    }
}

test "navmesh sharing: who is on a ladder can't step aside, so whoever matters more does" {
    const climber: Walker = .{ .entity = 1, .state = .crossing };
    for ([_]i32{ -1, 0, 10 }) |priority| {
        const other: Walker = .{ .entity = 2, .state = .walking, .orders = .{ .priority = priority } };
        try testing.expectEqual(avoid.Share.all, other.shareWith(&climber, false));
    }
}

test "navmesh sharing: who come to a ladder from all sides get on one by one, the nearest first, whoever matters more" {
    for ([_]usize{ 2, 3, 6 }) |count| for ([_]bool{ false, true }) |ranks| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try tower(&stage);
        // In a half circle before it, from wall to wall, each a little nearer than the last.
        var people: [6]Entity = undefined;
        for (people[0..count], 0..) |*person, number| {
            const part = @as(f32, @floatFromInt(number)) / @as(f32, @floatFromInt(count - 1));
            const angle = (part - 0.5) * std.math.pi;
            const away = 2.1 - 0.1 * part;
            var told = sentTo(.{ 7, 4, @as(f32, @floatFromInt(number)) - 2.5 });
            if (ranks and number % 2 == 0) told.priority = 10;
            person.* = try stage.agent(.{ foot[0] - away * @cos(angle), 0, away * @sin(angle) }, told);
        }
        var group: Group = .{ .stage = &stage, .people = people[0..count] };
        errdefer group.tell();
        var on: [6]f32 = @splat(0);
        var blind: f32 = 0;
        errdefer std.debug.print("{d} of them, ranks {}: on at {any}, looked elsewhere for {d:.2} s\n", .{ count, ranks, on[0..count], blind });
        while (stage.fixture.recorder.count(.arrived) < count) {
            const now = @as(f32, @floatFromInt(stage.navigation.now)) * dt;
            if (now > 25) return error.NeverArrived;
            try group.step();
            for (people[0..count], on[0..count]) |person, *at| {
                const own = stage.walker(person);
                if (at.* == 0 and own.crossing != null) at.* = now;
                const place = stage.at(person);
                const ahead = own.facing[0] * (foot[0] - place[0]) + own.facing[1] * (foot[2] - place[2]);
                if (now > 0.5 and own.lines_up and ahead < 0.5 * search.flatDistance(place, foot)) blind += dt;
            }
        }
        if (count == 2) try testing.expect(on[1] < on[0]);
        std.mem.sort(f32, on[0..count], {}, std.sort.asc(f32));
        try testing.expect(on[0] < 1);
        for (on[0 .. count - 1], on[1..count]) |before, after| try testing.expect(after - before < 1.5);
        // As long as it takes one or two of them to turn there.
        try testing.expect(blind < 0.3);
        try testing.expect(group.deepest < 0.08);
    };
}

test "navmesh sharing: who stands too near to a ladder steps back at once for the one who gets on first" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try tower(&stage);
    // One on either side of the foot, so near to it that a body does not fit between them.
    const first = try stage.agent(.{ foot[0] - 0.52, 0, 0 }, sentTo(.{ 6, 4, -1 }));
    for ([_]f32{ -0.65, 0.65 }) |side| _ = try stage.agent(.{ foot[0], 0, side }, sentTo(.{ 6, 4, side }));
    try stage.tick();
    while (stage.walker(first).crossing == null and stage.navigation.now < 60 * 5) try stage.tick();
    // Pressing its way in between them takes it five times as long.
    const seconds = @as(f32, @floatFromInt(stage.navigation.now)) * dt;
    errdefer std.debug.print("it got on after {d:.2} s\n", .{seconds});
    try testing.expect(seconds < 0.5);
}

test "navmesh sharing: twelve who go one way follow each other closely over a gap, and leave room before a ladder" {
    for ([_]bool{ false, true }) |is_gap| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        if (is_gap) {
            _ = try stage.box(.{ -12, -1, -3 }, .{ 0, 0, 3 });
            _ = try stage.box(.{ 2, -1, -3 }, .{ 14, 0, 3 });
            // Room to jump from is only in the middle.
            for ([_]f32{ -3, 0.8 }) |side| _ = try stage.box(.{ -0.3, 0, side }, .{ 0, 1.5, side + 2.2 });
        } else try tower(&stage);
        var people: [12]Entity = undefined;
        for (&people, 0..) |*person, number| {
            const column: f32 = @floatFromInt(number / 3);
            const row = @as(f32, @floatFromInt(number % 3)) - 1;
            var told = if (is_gap) sentTo(.{ 6 + column, 0, row * 1.4 }) else sentTo(.{ 5.5 + column * 0.9, 4, row * 1.4 + 2 });
            told.jump_far = 2.5;
            person.* = try stage.agent(.{ -@as(f32, if (is_gap) 2 else 0.5) - column, 0, row }, told);
        }
        var group: Group = .{ .stage = &stage, .people = &people };
        // The tick the last one got on, and the longest that took after the one before.
        var last: u64 = 0;
        var longest: u64 = 0;
        errdefer std.debug.print("{s}: the next one was on it {d} ticks after the last\n", .{ if (is_gap) "over the gap" else "up the ladder", longest });
        while (!std.mem.allEqual(bool, group.crossed[0..people.len], true)) {
            if (stage.navigation.now > 60 * 20) return error.NeverOver;
            const before = group.crossed;
            try group.step();
            if (std.mem.eql(bool, &before, &group.crossed)) continue;
            longest = @max(longest, stage.navigation.now - last);
            last = stage.navigation.now;
        }
        try testing.expect(longest < 90);
        try group.arrive(25);
    }
}

test "navmesh sharing: who waited long enough for a ladder is next, however many come the other way" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try tower(&stage);
    var people: [13]Entity = undefined;
    for (people[0..12], 0..) |*person, number| {
        const column: f32 = @floatFromInt(number / 3);
        const row = @as(f32, @floatFromInt(number % 3)) - 1;
        person.* = try stage.agent(.{ -0.5 - column, 0, row }, sentTo(.{ 5.5 + column, 4, row * 1.5 + 2 }));
    }
    const lonely = try stage.agent(.{ 6, 4, -2 }, sentTo(.{ -8, 0, -5 }));
    people[12] = lonely;
    var group: Group = .{ .stage = &stage, .people = &people };
    errdefer group.tell();
    // Metres those in line below walk about once it is half way down: by then
    // they have all stepped back.
    var restless: [12]f32 = @splat(0);
    while (stage.at(lonely)[1] > 0.1) {
        if (stage.navigation.now > 60 * 20) return error.NeverDown;
        var places: [12][3]f32 = undefined;
        for (&places, people[0..12]) |*place, person| place.* = stage.at(person);
        try group.step();
        if (stage.walker(lonely).crossing == null or stage.at(lonely)[1] > 2) continue;
        for (&restless, &places, people[0..12]) |*metres, *place, person| {
            if (stage.walker(person).line.waits()) metres.* += search.flatDistance(place.*, stage.at(person));
        }
    }
    var before: usize = 0;
    for (people[0..12]) |person| before += @intFromBool(stage.at(person)[1] > 3.9);
    errdefer std.debug.print("{d} of 12 went up before it came down, the others walked about for {any} m\n", .{ before, restless });
    try testing.expect(before >= 3 and before <= 9);
    for (restless) |metres| try testing.expect(metres < 0.25);
    try group.arrive(30);
}

test "navmesh sharing: who waits for somebody slow on a ladder is not stuck, however long that takes" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try tower(&stage);
    var told = sentTo(.{ 5, 4, 2 });
    told.speed = 0.6;
    const people = [2]Entity{ try stage.agent(.{ foot[0] - 0.3, 0, 0 }, told), try stage.agent(.{ 4.5, 4, 0 }, sentTo(.{ -5, 0, 0 })) };
    var group: Group = .{ .stage = &stage, .people = &people };
    errdefer group.tell();
    var waited: f32 = 0;
    while (stage.at(people[1])[1] > 3.5) {
        if (stage.navigation.now > 60 * 20) return error.NeverDown;
        try group.step();
        waited += if (stage.walker(people[1]).line.waits()) dt else 0;
    }
    errdefer std.debug.print("it waited for {d:.2} s\n", .{waited});
    try testing.expect(waited > 6);
    try group.arrive(30);
}

test "navmesh sharing: two crowds that meet at one ladder all get where they go" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try tower(&stage);
    var people: [12]Entity = undefined;
    for (&people, 0..) |*person, number| {
        const column: f32 = @floatFromInt(number / 3 % 2);
        const row = @as(f32, @floatFromInt(number % 3)) - 1;
        const low = [3]f32{ -1 - column, 0, row };
        const high = [3]f32{ 5 + column, 4, row };
        person.* = if (number < 6)
            try stage.agent(low, sentTo(.{ high[0] + 2, 4, row * 1.5 + 2.5 }))
        else
            try stage.agent(high, sentTo(.{ low[0] - 6, 0, row * 1.5 - 4 }));
    }
    var group: Group = .{ .stage = &stage, .people = &people, .most = 0.25 };
    try group.arrive(40);
}

/// Ten on patrol between the two sides of the ladder of `tower`, each as fast,
/// as wide and as important as chance has it: the longest time, in seconds, in
/// which somebody was in line for the ladder and nobody was on it. A corridor
/// for one leads to the ladder below, or below and above.
fn patrols(corridors: usize, seed: u64, seconds: usize) !f32 {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try tower(&stage);
    for ([_][4]f32{ .{ -0.5, 2, 0, 3 }, .{ 2, 4.5, 4, 7 } }, 0..) |along, number| {
        if (number < corridors) for ([_]f32{ -0.9, 0.6 }) |side| {
            _ = try stage.box(.{ along[0], along[2], side }, .{ along[1], along[3], side + 0.3 });
        };
    }
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var people: [10]Entity = undefined;
    for (&people, 0..) |*person, number| {
        const column = @as(f32, @floatFromInt(number / 5)) * 1.6;
        const row = (@as(f32, @floatFromInt(number % 5)) - 2) * 1.6;
        var told: components.NavAgent = .{ .speed = 1.5 + random.float(f32) * 4, .loop = .ping_pong, .wait = random.float(f32) * 2, .point_count = 2 };
        told.radius = if (random.boolean()) 0.3 else 0.4;
        told.priority = random.intRangeAtMost(i32, -1, 2);
        const ends = [2][3]f32{ .{ -5 - column, 0, row }, .{ 6 + column, 4, row } };
        const first = @intFromBool(random.boolean());
        for ([2]usize{ first, first ^ 1 }, told.points[0..2]) |end, *point| point.position = math.vec3(ends[end][0], ends[end][1], ends[end][2]);
        person.* = try stage.agent(ends[first ^ 1], told);
    }
    var longest: f32 = 0;
    var idle: f32 = 0;
    for (0..60 * seconds) |_| {
        try stage.tick();
        var on = false;
        var waits = false;
        for (people) |person| {
            const walker = stage.walker(person);
            if (walker.crossing != null) on = true;
            if (walker.boards != null or walker.line.waits() or walker.line.inside != walker_mod.never) waits = true;
        }
        idle = if (waits and !on) idle + dt else 0;
        longest = @max(longest, idle);
    }
    return longest;
}

test "navmesh sharing: ten on patrol over one ladder never all wait for each other, from wherever they start" {
    // From one of these, 537, they once stood still for good after eight seconds:
    // the two ends waited for each other.
    for (530..562) |start| {
        const corridors = 1 + start % 2;
        const longest = try patrols(corridors, start, 25);
        errdefer std.debug.print("start {d}, {d} corridors: nobody got on for {d:.1} s\n", .{ start, corridors, longest });
        try testing.expect(longest < 12);
    }
}

test "navmesh sharing: on a ladder the faster one stays behind the slower, and behind one who holds on" {
    for ([_]bool{ true, false }) |goes_up| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try tower(&stage);
        const from: [2][3]f32 = if (goes_up) .{ .{ 0.6, 0, 0 }, .{ -2, 0, 0 } } else .{ .{ 3.4, 4, 0 }, .{ 6, 4, 0 } };
        const to: [2][3]f32 = if (goes_up) .{ .{ 7, 4, 2 }, .{ 7, 4, -2 } } else .{ .{ -5, 0, 2 }, .{ -5, 0, -2 } };
        var told = sentTo(to[0]);
        told.speed = 1;
        const slow = try stage.agent(from[0], told);
        const fast = try stage.agent(from[1], sentTo(to[1]));
        const people = [2]Entity{ slow, fast };
        var group: Group = .{ .stage = &stage, .people = &people };
        errdefer std.debug.print("they go {s}\n", .{if (goes_up) "up" else "down"});
        errdefer group.tell();
        while (@abs(stage.at(slow)[1] - from[0][1]) < 3 or stage.walker(fast).crossing == null) {
            if (stage.navigation.now > 60 * 10) return error.NeverClimbed;
            try group.step();
        }
        // Told to hold on, both do, for longer than a ladder may take.
        stage.fixture.world.getComponentMut(slow, components.NavAgent).?.speed = 0;
        for (0..60 * 15) |_| try group.step();
        try testing.expectEqual(walker_mod.State.crossing, stage.walker(fast).state);
        try testing.expectEqual(walker_mod.Holdup.doorway, stage.walker(fast).holdup);
        // A body's height and a little more.
        try testing.expectApproxEqAbs(@as(f32, 1.9), @abs(stage.at(slow)[1] - stage.at(fast)[1]), 0.06);
        stage.fixture.world.getComponentMut(slow, components.NavAgent).?.speed = 1;
        try group.arrive(45);
    }
}

test "navmesh sharing: two who jump towards each other over one gap do it one after the other" {
    for ([_]f32{ 0, 0.4, 1.5, 3 }) |farther| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -12, -1, -3 }, .{ 0, 0, 3 });
        _ = try stage.box(.{ 2, -1, -3 }, .{ 12, 0, 3 });
        var told = [2]components.NavAgent{ sentTo(.{ 9, 0, 0 }), sentTo(.{ -8, 0, 0 }) };
        for (&told) |*one| one.jump_far = 2.5;
        const people = [2]Entity{
            try stage.agent(.{ -5, 0, 0 }, told[0]),
            try stage.agent(.{ 7 + farther, 0, 0 }, told[1]),
        };
        var group: Group = .{ .stage = &stage, .people = &people };
        errdefer std.debug.print("one of them had {d:.1} m farther to the gap\n", .{farther});
        try group.arrive(10);
        // Each of them jumped once.
        var leaps: usize = 0;
        for (stage.fixture.recorder.seen.items) |*event| leaps += @intFromBool(std.mem.eql(u8, event.topic(), components.nav_agent_mod.link_event));
        try testing.expectEqual(2, leaps);
    }
}

test "navmesh sharing: where somebody holds on, who waits at the other end is stuck, until it goes on" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try tower(&stage);
    const climber = try stage.agent(.{ 0, 0, 0 }, sentTo(.{ 7, 4, 2 }));
    const waiter = try stage.agent(.{ 8, 4, 0 }, sentTo(.{ -5, 0, -2 }));
    while (stage.at(climber)[1] < 2) {
        if (stage.navigation.now > 60 * 5) return error.NeverClimbed;
        try stage.tick();
    }
    stage.fixture.world.getComponentMut(climber, components.NavAgent).?.speed = 0;
    try stage.run(4);
    try testing.expect(!stage.saidStuck(waiter));
    try stage.run(5);
    try testing.expect(stage.saidStuck(waiter) and !stage.saidStuck(climber));
    stage.fixture.world.getComponentMut(climber, components.NavAgent).?.speed = 3.5;
    try stage.run(9);
    try testing.expectEqual(2, stage.fixture.recorder.count(.arrived));
}

test "navmesh sharing: somebody halted before a ladder has no turn that others wait for" {
    var seconds: [2]f32 = undefined;
    for (&seconds, [_]bool{ false, true }) |*took, halted| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        try tower(&stage);
        var people: [11]Entity = undefined;
        for (people[0..10], 0..) |*person, number| {
            const column: f32 = @floatFromInt(number / 3);
            const row = @as(f32, @floatFromInt(number % 3)) - 1;
            person.* = try stage.agent(.{ -0.5 - column, 0, row }, sentTo(.{ 5.5 + column, 4, row * 1.5 - 1.5 }));
        }
        if (halted) {
            var told = sentTo(.{ -8, 0, -5 });
            told.speed = 0;
            people[10] = try stage.agent(.{ top[0] + 0.5, 4, 1.1 }, told);
        }
        const count: usize = if (halted) 11 else 10;
        var group: Group = .{ .stage = &stage, .people = people[0..count] };
        errdefer group.tell();
        while (stage.fixture.recorder.count(.arrived) < 10) {
            if (stage.navigation.now > 60 * 30) return error.NeverArrived;
            try group.step();
        }
        took.* = @as(f32, @floatFromInt(stage.navigation.now)) * dt;
        try testing.expect(group.deepest < 0.08);
    }
    errdefer std.debug.print("{d:.2} s without it, {d:.2} s with it\n", .{ seconds[0], seconds[1] });
    try testing.expect(seconds[1] < seconds[0] + 1.5);
}

test "navmesh sharing: who is alone never waits, not even where it turns round at the end of a ladder" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try tower(&stage);
    var told: components.NavAgent = .{ .point_count = 2, .loop = .loop };
    told.points[0] = .{ .position = math.vec3(top[0], top[1], 0) };
    told.points[1] = .{ .position = math.vec3(foot[0], foot[1], 0) };
    const guard = try stage.agent(.{ 0, 0, 0 }, told);
    for (0..60 * 16) |_| {
        try stage.tick();
        errdefer std.debug.print("in line after {d:.2} s, at {any}\n", .{ @as(f32, @floatFromInt(stage.navigation.now)) * dt, stage.at(guard) });
        try testing.expectEqual(walker_mod.never, stage.walker(guard).line.since);
    }
    // 2.2 s from one end to the other.
    try testing.expect(stage.fixture.recorder.countAbout(.arrived, guard) >= 6);
}

const ladder_link: link_mod.Link = .{ .from = foot, .to = top, .kind = .ladder, .both = true };

/// What somebody a metre before the ladder is told, with these others about.
fn roomFor(walker: *Walker, backwards: bool, now: u64, users: []const sharing.User) ?f32 {
    const was = walker.line;
    walker.line = .{};
    const view: walker_mod.View = .{ .mesh = undefined, .filter = undefined, .users = users, .now = now, .dt = dt };
    return sharing.roomBefore(walker, &was, &view, &.{ .link = &ladder_link, .backwards = backwards, .way = walker.away, .before = walker.place });
}

test "navmesh sharing: who stands too near steps straight back from the link, and round a corner from it the way it came" {
    var walker: Walker = .{ .entity = 1, .place = .{ foot[0] - 0.5, 0, 0.3 }, .corner = foot, .line = .{ .from = foot, .to = top } };
    try testing.expectEqual(avoid.Pair{ 0, 0 }, sharing.stepBack(&walker, 0.1));
    try testing.expectEqual(avoid.Pair{ -1.5, 0 }, sharing.stepBack(&walker, 0.5));
    // The corner is to the side of it.
    walker.corner = .{ walker.place[0], 0, 0.3 - 0.4 };
    const aside = sharing.stepBack(&walker, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 0), aside[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.5), aside[1], 1e-5);
    // Straight up there is no way it leads over the ground.
    walker.corner = foot;
    walker.line.to = .{ foot[0], 4, foot[2] };
    const from_foot = sharing.stepBack(&walker, 0.5);
    try testing.expect(from_foot[0] < -1.2 and from_foot[1] > 0.7);
}

test "navmesh sharing: a ladder is kept for who waited longest, for as long as the way up to it takes" {
    var climber: Walker = .{ .entity = 1, .place = foot, .crossing = .begin(&ladder_link, false, foot, 3.5, 9.81) };
    var above: Walker = .{ .entity = 2, .place = .{ top[0] + 1, 4, 0 }, .away = 1 };
    var below: Walker = .{ .entity = 3, .place = .{ foot[0] - 1, 0, 0 }, .away = 1 };
    const on = sharing.User.of(&climber, 0).?;
    // Whoever goes the same way does not wait, and who comes the other way does.
    try testing.expectEqual(null, roomFor(&below, false, 10, &.{on}));
    try testing.expectApproxEqAbs(@as(f32, 1), roomFor(&above, true, 10, &.{on}).?, 1e-4);
    try testing.expect(above.line.waits() and !below.line.waits());
    // For four seconds more of them get on.
    try testing.expectEqual(null, roomFor(&below, false, 249, &.{ on, sharing.User.of(&above, 0).? }));
    try testing.expect(roomFor(&above, true, 249, &.{on}) != null);
    try testing.expect(roomFor(&below, false, 250, &.{ on, sharing.User.of(&above, 0).? }) != null);
    // Once they are off it is the turn of the one who waited longer. One that
    // does not come, though it had the time, is one like all the others again.
    climber.crossing = null;
    try testing.expectEqual(null, sharing.User.of(&climber, 0));
    const waited = above.line;
    for ([_]f32{ 3.5, 0.4 }) |speed| {
        above.line = waited;
        above.orders.speed = speed;
        below.line = .{ .from = foot, .to = top, .since = 20 };
        var now: u64 = 300;
        while (true) : (now += 1) {
            if (now > 2000) return error.KeptForGood;
            try testing.expectEqual(null, roomFor(&above, true, now, &.{sharing.User.of(&below, 0).?}));
            try testing.expect(!above.line.waits());
            const others = [_]sharing.User{sharing.User.of(&above, 0) orelse break};
            try testing.expect(roomFor(&below, false, now, &others) != null);
        }
        const seconds = @as(f32, @floatFromInt(now - 300)) * dt;
        errdefer std.debug.print("at {d:.1} m/s it was kept for {d:.2} s\n", .{ speed, seconds });
        try testing.expect(seconds > 1 / speed + 0.5 and seconds < 2 / speed + 1.1);
        try testing.expect(roomFor(&above, true, now + 1, &.{sharing.User.of(&below, 0).?}) != null);
        try testing.expectEqual(null, roomFor(&below, false, now + 1, &.{}));
    }
}

test "navmesh sharing: who is in the corridor to a ladder goes before whoever waits to come out there, for as long as it gets on" {
    const corridor: doorways.Stretch = .{ .first = .{ foot[0] - 3, 0, 0 }, .last = .{ foot[0] - 1, 0, 0 }, .begins = 0, .ends = 2, .tight = false };
    var below: Walker = .{ .entity = 1, .place = .{ foot[0] - 3, 0, 0 }, .away = 2.5, .onward = .{ 7, 4, 0 }, .stretch = corridor, .anchor_at = 900 };
    var above: Walker = .{ .entity = 2, .place = .{ top[0] + 1, 4, 0 }, .away = 1, .onward = .{ foot[0] - 5, 0, 0 } };
    above.line = .{ .from = top, .to = foot, .since = 10 };
    try testing.expectEqual(null, roomFor(&below, false, 900, &.{sharing.User.of(&above, 900).?}));
    try testing.expect(roomFor(&above, true, 900, &.{sharing.User.of(&below, 900).?}) != null);
    // Behind the corridor there is no other place to wait at.
    below.stretch = null;
    try testing.expectEqual(null, roomFor(&below, false, 960, &.{sharing.User.of(&above, 960).?}));
    // Who goes another way from the ladder does not come out there.
    above.onward = .{ foot[0] + 5, 0, 0 };
    try testing.expectEqual(null, roomFor(&above, true, 960, &.{sharing.User.of(&below, 960).?}));
    // And for who does not get on in there nobody waits.
    try testing.expectEqual(null, sharing.User.of(&below, 900 + 240));
    // Of two in the corridors to both ends who was there first goes, and the
    // other one is on its way out.
    above.onward = .{ foot[0] - 5, 0, 0 };
    above.line = .{ .from = top, .to = foot, .inside = 899, .first_until = 1200, .before = .{ top[0] + 1, 4, 0 } };
    const users = [_]sharing.User{ sharing.User.of(&below, 960).?, sharing.User.of(&above, 200).? };
    try testing.expectEqual(null, roomFor(&above, true, 960, &users));
    try testing.expect(roomFor(&below, false, 960, &users) != null);
    try testing.expect(below.line.waits() and sharing.User.of(&below, 960).?.inside == walker_mod.never);
    // Before the corridor it has no such right.
    below.line = .{ .from = foot, .to = top, .inside = 899, .first_until = 1200 };
    below.stretch = corridor;
    below.stretch.?.begins = 1;
    try testing.expectEqual(null, roomFor(&below, false, 960, &.{}));
    try testing.expectEqual(null, sharing.User.of(&below, 960));
}

test "navmesh sharing: who is in the corridor to a ladder goes first for as long as the way there takes and five seconds more" {
    // The same on every machine and in a tick that is run again: it counts from the tick it went in.
    for ([_]u64{ 1, 900, 1_000_000 }) |began| {
        for ([_]f32{ 1, 5 }) |speed| {
            var below: Walker = .{ .entity = 1, .place = .{ foot[0] - 3, 0, 0 }, .away = 3, .onward = .{ 7, 4, 0 } };
            below.orders.speed = speed;
            below.stretch = .{ .first = .{ foot[0] - 3, 0, 0 }, .last = .{ foot[0] - 1, 0, 0 }, .begins = 0, .ends = 2, .tight = false };
            var now = began;
            while (true) : (now += 1) {
                if (now > began + 2000) return error.GoesFirstForGood;
                // To wait before a doorway is no standstill (`judge`), so it never says that it can't get on.
                below.anchor_at = now;
                try testing.expectEqual(null, roomFor(&below, false, now, &.{}));
                if (sharing.User.of(&below, now) == null) break;
            }
            const seconds = @as(f32, @floatFromInt(now - began)) * dt;
            errdefer std.debug.print("at {d:.0} m/s from tick {d} it went first for {d:.2} s\n", .{ speed, began, seconds });
            try testing.expectApproxEqAbs(5 + 2 * 3 / speed, seconds, 0.05);
            // Out of the corridor and in again it is somebody new.
            below.stretch.?.begins = 1;
            try testing.expectEqual(null, roomFor(&below, false, now, &.{}));
            below.stretch.?.begins = 0;
            try testing.expectEqual(null, roomFor(&below, false, now + 1, &.{}));
            try testing.expectEqual(now + 1, sharing.User.of(&below, now + 1).?.inside);
        }
    }
}

test "navmesh sharing: who stands at the foot of a ladder goes by what anybody behind it may do" {
    const corridor: doorways.Stretch = .{ .first = .{ foot[0] - 3, 0, 0 }, .last = .{ foot[0] - 1, 0, 0 }, .begins = 0, .ends = 2, .tight = false };
    var above: Walker = .{ .entity = 1, .place = .{ top[0] + 1, 4, 0 }, .away = 1, .onward = .{ foot[0] - 5, 0, 0 } };
    above.line = .{ .from = top, .to = foot, .since = 100 };
    // It got off the ladder and turned round, with one coming up the corridor behind it.
    var first: Walker = .{ .entity = 2, .place = .{ foot[0] - 0.5, 0, 0 }, .away = 0.5, .onward = .{ 7, 4, 0 }, .anchor_at = 900 };
    first.line = .{ .from = foot, .to = top, .since = 850 };
    var behind: Walker = .{ .entity = 3, .place = .{ foot[0] - 2, 0, 0 }, .away = 2, .onward = .{ 7, 4, 0 }, .stretch = corridor, .anchor_at = 900 };
    try testing.expectEqual(null, roomFor(&behind, false, 900, &.{sharing.User.of(&above, 900).?}));
    // The one at the top waits for who is in the corridor, so somebody has to go up.
    try testing.expect(roomFor(&above, true, 900, &.{ sharing.User.of(&first, 900).?, sharing.User.of(&behind, 900).? }) != null);
    try testing.expectEqual(null, roomFor(&first, false, 900, &.{ sharing.User.of(&above, 900).?, sharing.User.of(&behind, 900).? }));
    // From the back of the corridor it is not in anybody's way.
    first.place[0] = foot[0] - 2.5;
    first.line = .{ .from = foot, .to = top, .since = 850 };
    try testing.expect(roomFor(&first, false, 900, &.{ sharing.User.of(&above, 900).?, sharing.User.of(&behind, 900).? }) != null);
}

test "navmesh sharing: who stands past the foot of a ladder goes by the way of whoever is in the corridor behind it" {
    // It stands in the closed end, where nobody comes out, and the one behind it holds the corridor.
    var past: Walker = .{ .entity = 1, .place = .{ foot[0] + 0.15, 0, 0.3 }, .away = 0.33, .onward = .{ 7, 4, 0 }, .anchor_at = 900 };
    past.line = .{ .from = foot, .to = top, .since = 850 };
    var behind: Walker = .{ .entity = 2, .place = .{ foot[0] - 0.5, 0, 0 }, .away = 0.5, .onward = .{ 7, 4, 0 }, .anchor_at = 900 };
    behind.line = .{ .from = foot, .to = top, .inside = 890, .first_until = 1240, .before = behind.place };
    var above: Walker = .{ .entity = 3, .place = .{ top[0] + 1, 4, 0 }, .away = 1, .onward = .{ foot[0] - 5, 0, 0 }, .anchor_at = 900 };
    above.line = .{ .from = top, .to = foot, .since = 100, .before = above.place };
    const users = [_]sharing.User{ sharing.User.of(&past, 900).?, sharing.User.of(&behind, 900).?, sharing.User.of(&above, 900).? };
    // The top waits for the corridor, so the one at the foot has to go up.
    try testing.expect(roomFor(&above, true, 900, &users) != null);
    try testing.expectEqual(null, roomFor(&past, false, 900, &users));
}

test "navmesh sharing: who comes back out of a corridor goes on ahead of somebody who comes out behind it" {
    // It waits for the ladder outside, and who got off that wants out by the same way.
    var walker: Walker = .{ .entity = 1, .place = .{ -0.5, 0, 0.1 }, .turnstile = .{ .state = .waits } };
    const behind: Walker = .{ .entity = 2, .place = .{ 0.3, 0, 0 }, .aim = .{ -3, 0 }, .away = 5, .turnstile = .{ .state = .goes } };
    const mark: others_mod.Mark = .{ .place = behind.place, .velocity = .{ 0, 0 }, .radius = 0.4, .height = 1.8, .walker = 0, .entity = 2 };
    const near = [_]others_mod.Near{.{ .mark = &mark, .distance = 0.8 }};
    // Before any other doorway it steps aside and stands until the other is by.
    const stands = manners.asideFor(&walker, .{ -1.5, 0 }, &near, &.{behind}).?;
    try testing.expectApproxEqAbs(@as(f32, 0), stands[0], 1e-5);
    try testing.expect(stands[1] > 0.5);
    // In a corridor for one there is no aside: both would stand there.
    walker.line = .{ .from = foot, .to = top, .since = 10, .outside = true };
    const goes = manners.asideFor(&walker, .{ -1.5, 0 }, &near, &.{behind}).?;
    try testing.expectApproxEqAbs(@as(f32, -1.5), goes[0], 1e-5);
}

test "navmesh sharing: who got off a ladder into a corridor for one comes out first, however long that is" {
    const corridor: doorways.Stretch = .{ .first = .{ foot[0] - 1, 0, 0 }, .last = .{ foot[0] - 9, 0, 0 }, .begins = 0, .ends = 5, .tight = false };
    var over: Crossing = .begin(&ladder_link, true, top, 3.5, 9.81);
    over.onward = .{ foot[0] - 12, 0, 0 };
    var leaver: Walker = .{ .entity = 1, .place = .{ foot[0] - 4, 0, 0 }, .state = .walking, .velocity = .{ -2, 0 }, .stretch = corridor, .over = sharing.gotOff(&over) };
    try testing.expect(sharing.stillLeaves(&leaver, &leaver.over.?, dt));
    const user = sharing.User.of(&leaver, 0).?;
    // Before the corridor, in it and behind it, where the ladder begins: they wait.
    var walker: Walker = .{ .entity = 2, .place = .{ foot[0] - 10, 0, 0 }, .away = 10, .onward = .{ 7, 4, 0 } };
    walker.stretch = .{ .first = corridor.last, .last = corridor.first, .begins = 1, .ends = 9, .tight = false };
    try testing.expect(roomFor(&walker, false, 0, &.{user}) != null and walker.line.staysOut());
    walker.line = .{ .from = foot, .to = top, .inside = 0, .first_until = 900 };
    walker.stretch = null;
    walker.place[0] = foot[0] - 0.8;
    walker.away = 0.8;
    try testing.expect(roomFor(&walker, false, 0, &.{user}) != null);
    // Whoever goes the same way follows it, and who comes to the ladder from elsewhere does not meet it.
    var above: Walker = .{ .entity = 3, .place = .{ top[0] + 1, 4, 0 }, .away = 1, .onward = .{ foot[0] - 5, 0, 0 } };
    try testing.expectEqual(null, roomFor(&above, true, 0, &.{user}));
    walker.line = .{};
    try testing.expectEqual(null, roomFor(&walker, false, 0, &.{user}));
    // Out of there it is somebody like all the others.
    leaver.stretch = null;
    try testing.expectEqual(null, sharing.User.of(&leaver, 0));
    try testing.expect(!sharing.stillLeaves(&leaver, &leaver.over.?, dt));
}

test "navmesh sharing: who got off a ladder and is driven back to its foot has room made for it again" {
    var over: Crossing = .begin(&ladder_link, true, top, 3.5, 9.81);
    over = sharing.gotOff(&over).?;
    var walker: Walker = .{ .entity = 1, .place = foot, .state = .walking, .velocity = .{ -2, 0 }, .over = over };
    // A body's width and a little from the foot others get on; it comes back there, and they wait.
    for ([_]f32{ 0, 0.9, 1.1, 1.9, 0.2 }, [_]bool{ true, true, false, false, true }) |away, in_the_way| {
        errdefer std.debug.print("{d:.1} m from the foot\n", .{away});
        walker.place[0] = foot[0] - away;
        try testing.expect(sharing.stillLeaves(&walker, &walker.over.?, dt));
        const user = sharing.User.of(&walker, 0);
        try testing.expectEqual(in_the_way, user != null and user.?.on);
    }
    // Farther off it is somebody like all the others.
    walker.place[0] = foot[0] - 2.1;
    try testing.expect(!sharing.stillLeaves(&walker, &walker.over.?, dt));
}

test "navmesh sharing: for who stands about at the foot of a ladder those from below wait two seconds, and who climbs down holds on" {
    const over: Crossing = .begin(&ladder_link, true, top, 3.5, 9.81);
    var stander: Walker = .{ .entity = 1, .place = foot, .state = .walking, .over = sharing.gotOff(&over) };
    var climber: Walker = .{ .entity = 2, .place = .{ foot[0], 1.8, 0 }, .state = .crossing, .crossing = over };
    var below: Walker = .{ .entity = 3, .place = .{ foot[0] - 1.2, 0, 0 }, .away = 1.2, .onward = .{ 7, 4, 0 } };
    var waited: usize = 0;
    for (0..60 * 5) |tick| {
        errdefer std.debug.print("after {d} ticks\n", .{tick});
        try testing.expect(sharing.stillLeaves(&stander, &stander.over.?, dt));
        const user = sharing.User.of(&stander, tick).?;
        if (roomFor(&below, false, tick, &.{user}) != null) waited += 1;
        // Its head is there however long it stands.
        try testing.expect(sharing.holdsOn(&climber, &.{user}));
    }
    try testing.expectApproxEqAbs(@as(f32, 2), @as(f32, @floatFromInt(waited)) * dt, 0.05);
    // A body's height above it there is room, and so there is once it is gone.
    climber.place[1] = 2.1;
    try testing.expect(!sharing.holdsOn(&climber, &.{sharing.User.of(&stander, 0).?}));
    climber.place[1] = 1.8;
    stander.place[0] -= 1.1;
    try testing.expectEqual(null, sharing.User.of(&stander, 0));
    // Who wants up again itself is in line like all the others.
    stander.place = foot;
    stander.line = .{ .from = foot, .to = top, .since = 7 };
    const again = sharing.User.of(&stander, 10).?;
    try testing.expect(!again.on and again.since == 7);
}

test "navmesh sharing: whoever wants a ladder from its two ends, the nearest at one of them may take it" {
    var prng = std.Random.DefaultPrng.init(0x7ead);
    const random = prng.random();
    for (0..3000) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        const now = 2000;
        var walkers: [8]Walker = undefined;
        var users: [8]sharing.User = undefined;
        const each = random.intRangeAtMost(usize, 1, 4);
        // In a corridor before one end, before both or before none.
        const corridors = [2]bool{ random.boolean(), random.boolean() };
        for (walkers[0 .. each * 2], users[0 .. each * 2], 0..) |*walker, *user, number| {
            const upper = number >= each;
            const from = if (upper) top else foot;
            const off = @as(f32, @floatFromInt(random.intRangeAtMost(u8, 1, 12))) * 0.25;
            const out: f32 = if (upper) 1 else -1;
            walker.* = .{ .entity = @as(Entity, random.int(u16)) * 8 + @as(Entity, @intCast(number)), .place = .{ from[0] + out * off, from[1], 0 }, .away = off, .anchor_at = now };
            walker.onward = if (upper) .{ foot[0] - 5, 0, 0 } else .{ top[0] + 5, 4, 0 };
            walker.line = .{ .from = from, .to = if (upper) foot else top, .before = walker.place };
            // Some came into line, some have the link kept for them and some went into the corridor.
            if (random.boolean()) walker.line.since = random.intRangeAtMost(u64, 1500, now);
            if (walker.line.since != walker_mod.never and random.boolean()) walker.line.until = now + 20;
            if (corridors[@intFromBool(upper)] and random.boolean()) {
                walker.line.inside = random.intRangeAtMost(u64, 1600, now - 1);
                walker.line.first_until = walker.line.inside + 300;
            }
            user.* = sharing.User.of(walker, now) orelse .{
                .entity = walker.entity,
                .radius = walker.radius,
                .height = walker.height,
                .from = from,
                .to = walker.line.to,
                .before = walker.place,
                .onward = walker.onward,
                .on = false,
                .since = walker_mod.never,
                .inside = walker_mod.never,
                .place = walker.place,
                .moves = true,
            };
        }
        var goes = false;
        for ([_][]Walker{ walkers[0..each], walkers[each .. each * 2] }, [_]bool{ false, true }) |side, backwards| {
            var nearest = &side[0];
            for (side[1..]) |*walker| if (manners.isBefore(walker, nearest)) {
                nearest = walker;
            };
            if (roomFor(nearest, backwards, now, users[0 .. each * 2]) == null) goes = true;
        }
        if (!goes) return error.TheyWaitForEachOther;
    }
}

test "navmesh sharing: of two who came to the two ends in one tick only one goes" {
    var low: Walker = .{ .entity = 7, .away = 1 };
    var high: Walker = .{ .entity = 4, .away = 1 };
    const others: Walker = .{ .entity = 9, .crossing = .begin(&ladder_link, false, foot, 3.5, 9.81) };
    try testing.expect(roomFor(&high, true, 5, &.{sharing.User.of(&others, 0).?}) != null);
    // Both have waited for as long.
    low.line = .{ .from = foot, .to = top, .since = 5 };
    const users = [_]sharing.User{ sharing.User.of(&low, 0).?, sharing.User.of(&high, 0).? };
    try testing.expect(roomFor(&low, false, 500, &users) != null);
    try testing.expectEqual(null, roomFor(&high, true, 500, &users));
    // And who got on in this very tick is met as well.
    const walkers = [_]Walker{ low, others };
    try testing.expect(sharing.isMet(&high, &ladder_link, true, &walkers, &.{ 0, 1 }, 0));
    try testing.expect(!sharing.isMet(&low, &ladder_link, false, &walkers, &.{ 0, 1 }, 0));
    // A door is no such link: the ground goes on through it.
    var door = ladder_link;
    door.kind = .door;
    try testing.expect(!sharing.isMet(&high, &door, true, &walkers, &.{ 0, 1 }, 0));
    // Whoever avoids nobody waits for nobody, and nobody for it.
    high.orders.avoid = false;
    try testing.expect(!sharing.isMet(&high, &ladder_link, true, &walkers, &.{ 0, 1 }, 0));
    try testing.expectEqual(null, roomFor(&high, true, 6, &.{sharing.User.of(&others, 0).?}));
    high.line = .{ .from = top, .to = foot, .since = 5 };
    try testing.expectEqual(null, sharing.User.of(&high, 0));
}

test "navmesh sharing: over a kerb, where both ends are near both, it still counts which way they go" {
    const kerb: link_mod.Link = .{ .from = .{ 0, 0.4, 0 }, .to = .{ 0.6, 0, 0 }, .kind = .drop, .both = true };
    const walkers = [_]Walker{.{ .entity = 1, .crossing = .begin(&kerb, false, kerb.from, 3.5, 9.81) }};
    const other: Walker = .{ .entity = 2 };
    try testing.expect(!sharing.isMet(&other, &kerb, false, &walkers, &.{0}, 0));
    try testing.expect(sharing.isMet(&other, &kerb, true, &walkers, &.{0}, 0));
}
