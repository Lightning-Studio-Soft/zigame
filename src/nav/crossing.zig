//! Taking a link: the jump, the drop, the climb, the ladder, the door
//! (docs/NAVIGATION.md → "Links").
//!
//! A body with physics is told how fast to go and how hard to push off, and
//! its own weight does the rest; one that is only moved is put where such a
//! body would be.
const std = @import("std");
const link_mod = @import("link.zig");
const search = @import("search.zig");
const avoid = @import("avoid.zig");

const Pair = avoid.Pair;
pub const Kind = link_mod.Kind;

/// How far over the higher end of a jump the feet go.
pub const clearance: f32 = 0.2;
/// Metres a second up a ladder at most.
const climbing: f32 = 2.5;
/// Metres a second at which a body walks off an edge: a slow one is held by the
/// edge under it and scrapes down the wall.
const walking_off: f32 = 2.5;
/// Seconds without being taken any farther after which the agent gives up on a
/// link of the game's own.
const longest_custom: f32 = 20;
/// Metres from the end of one, at the same height, at which it goes on by
/// itself where a lift has stopped: the end is on the ground, the lift is not.
const steps_off: f32 = 2;
/// Metres after which it has been taken farther, and the slowest lift or ferry,
/// in metres a second, that is told from one that stands.
const farther: f32 = 0.01;
const slowest_ride: f32 = 0.05;

/// The upward speed that lands a body `rise` metres higher and `far` metres on
/// at its walking speed, and no weaker than what gets its feet over the edge.
pub fn launchFor(kind: Kind, rise: f32, far: f32, speed: f32, gravity: f32) f32 {
    const least = @sqrt(2 * gravity * (@max(rise, 0) + (if (kind == .drop) 0.05 else clearance)));
    const quick = far / @max(speed, 1);
    return @max(least, if (quick > 0) rise / quick + gravity * quick * 0.5 else 0);
}

/// What the body does this tick.
pub const Motion = struct {
    /// Where the feet are afterwards, for a body that is only moved.
    place: [3]f32,
    /// Metres a second over the ground, for one with physics.
    velocity: Pair = .{ 0, 0 },
    /// The upward speed to set, or null to leave it to its weight.
    lift: ?f32 = null,
    outcome: enum { going, over, failed } = .going,
};

pub const Crossing = struct {
    kind: Kind,
    /// Where the link begins; `from` is where the body was as it took it, and on
    /// a link of the game's own where it was last taken to.
    start: [3]f32,
    from: [3]f32,
    to: [3]f32,
    /// The first corner of its way past the link.
    onward: [3]f32 = .{ 0, 0, 0 },
    /// The entity the link belongs to; 0 for one found by rule.
    owner: u64 = 0,
    /// Seconds since it began, or since the game last took it any farther.
    time: f32 = 0,
    /// How long a jump lasts; on a ladder and through a door the metres it could
    /// have made by now, for its speed may change on the way.
    whole: f32 = 0,
    /// Seconds spent before a door that was shut, and since it is open. On a link
    /// of the game's own the seconds it has stood in one place.
    waited: f32 = 0,
    opened: f32 = 0,
    /// Upward speed at the start of a jump.
    launch: f32 = 0,
    gravity: f32 = 9.81,

    pub fn begin(link: *const link_mod.Link, backwards: bool, place: [3]f32, speed: f32, gravity: f32) Crossing {
        var self: Crossing = .{
            .kind = link.kindOf(backwards),
            .start = link.start(backwards),
            .from = place,
            .to = link.end(backwards),
            .owner = link.owner,
            .gravity = @max(gravity, 0.1),
        };
        self.goOnFrom(place, speed);
        return self;
    }

    /// Something else has had the body, and it is at `place` now. A jump begins
    /// anew from there; a ladder and a door are gone on with.
    pub fn goOnFrom(self: *Crossing, place: [3]f32, speed: f32) void {
        switch (self.kind) {
            .jump, .drop, .climb => {
                self.from = place;
                self.time = 0;
                const rise = self.to[1] - self.from[1];
                self.launch = launchFor(self.kind, rise, search.flatDistance(self.from, self.to), speed, self.gravity);
                self.whole = (self.launch + @sqrt(@max(self.launch * self.launch - 2 * self.gravity * rise, 0))) / self.gravity;
            },
            .ladder, .door, .custom => {},
        }
    }

    /// One tick on. `place` is where the feet are; `stands` says whether they
    /// stand on something, for a body with physics, and is null for one that is
    /// only moved: that one is over when it is at the end.
    pub fn step(self: *Crossing, place: [3]f32, stands: ?bool, speed: f32, dt: f32) Motion {
        const first = self.time == 0;
        const flies = switch (self.kind) {
            .jump, .drop, .climb => true,
            .ladder, .door, .custom => false,
        };
        // Told to stand on a ladder it may stay there for as long as that takes.
        if (speed > 0 or flies) self.time += dt;
        return switch (self.kind) {
            .jump, .drop, .climb => self.fly(place, stands, speed, first, dt),
            .ladder => self.climb(place, stands, speed, dt),
            .door => self.walk(place, speed, dt),
            .custom => self.wait(place, dt),
        };
    }

    fn fly(self: *const Crossing, place: [3]f32, stands: ?bool, speed: f32, first: bool, dt: f32) Motion {
        const share = @min(self.time / self.whole, 1);
        var motion: Motion = .{ .place = .{
            self.from[0] + (self.to[0] - self.from[0]) * share,
            if (share >= 1) self.to[1] else self.from[1] + self.launch * self.time - self.gravity * self.time * self.time * 0.5,
            self.from[2] + (self.to[2] - self.from[2]) * share,
        } };
        const pace = search.flatDistance(self.from, self.to) / self.whole;
        motion.velocity = if (self.kind == .drop)
            towards(place, self.to, dt, @max(pace, @min(speed, walking_off)))
        else
            towards(place, self.to, @max(self.whole - self.time + dt, dt), pace * 1.5);
        if (first) motion.lift = self.launch;
        const landed = if (stands) |down|
            down and self.time > 0.15 and search.flatDistance(place, self.to) < 0.4 and @abs(place[1] - self.to[1]) < 0.5
        else
            share >= 1;
        if (landed) motion.outcome = .over else if (self.time > self.whole + 1.5) motion.outcome = .failed;
        return motion;
    }

    fn climb(self: *Crossing, place: [3]f32, stands: ?bool, speed: f32, dt: f32) Motion {
        const pace = @min(speed, climbing);
        self.whole += pace * dt;
        const up = self.to[1] >= self.from[1];
        // Up it climbs and then steps off at the top; down it steps out first.
        const high = @max(self.to[1], self.from[1]);
        const across: [3]f32 = if (up) self.to else .{ self.to[0], high, self.to[2] };
        const upright: [3]f32 = if (up) .{ self.from[0], self.to[1], self.from[2] } else self.to;
        const out_done = search.flatDistance(place, self.to) < 0.05;
        const up_done = @abs(place[1] - self.to[1]) < 0.05 or (up and place[1] > self.to[1]);
        const upright_first = up;
        const goal = if (upright_first) (if (up_done) across else upright) else (if (out_done) upright else across);
        const vertical = @min(@max(goal[1] - place[1], -pace * dt), pace * dt);
        var motion: Motion = .{ .place = stepTo(place, goal, pace * dt) };
        motion.velocity = towards(place, goal, dt, pace);
        // Its weight is held for as long as it is on the ladder.
        motion.lift = vertical / dt;
        const over = if (stands) |down| out_done and (up_done or (!up and down and self.time > 0.3)) else search.distance(motion.place, self.to) < 1e-3;
        if (over) motion.outcome = .over;
        if (!over and self.whole > (@abs(self.to[1] - self.from[1]) + 2) * 3 + pace * 3) motion.outcome = .failed;
        return motion;
    }

    fn walk(self: *Crossing, place: [3]f32, speed: f32, dt: f32) Motion {
        self.whole += speed * dt;
        var motion: Motion = .{ .place = stepTo(place, self.to, speed * dt) };
        motion.velocity = towards(place, self.to, dt, speed);
        if (search.flatDistance(place, self.to) < 0.1) motion.outcome = .over;
        if (self.whole > (search.flatDistance(self.from, self.to) + 1) * 4 + speed * 3) motion.outcome = .failed;
        return motion;
    }

    /// The game takes it to the end, at once or bit by bit. What a slow lift
    /// moves in one tick is too little to tell, so it goes by where it was last
    /// taken to and by how long ago that is.
    fn wait(self: *Crossing, place: [3]f32, dt: f32) Motion {
        self.waited += dt;
        if (search.distance(place, self.from) >= farther) {
            self.from = place;
            self.time = 0;
            self.waited = 0;
        }
        // Far from where the level began a place only changes in bigger steps.
        const rounding = std.math.floatEps(f32) * @max(@abs(place[0]), @abs(place[2]));
        const stands = self.waited > (farther + rounding) / slowest_ride;
        const left = search.distance(place, self.to);
        const stopped = stands and left < steps_off and left < search.distance(place, self.start) and @abs(place[1] - self.to[1]) < 0.3;
        const over = left < 0.75 or stopped;
        return .{ .place = place, .outcome = if (over) .over else if (self.time > longest_custom) .failed else .going };
    }
};

/// The velocity that covers the ground to a place in `time` seconds, no faster than `most`.
fn towards(from: [3]f32, to: [3]f32, time: f32, most: f32) Pair {
    return avoid.capped(.{ (to[0] - from[0]) / time, (to[2] - from[2]) / time }, most);
}

fn stepTo(from: [3]f32, to: [3]f32, length: f32) [3]f32 {
    const away = search.distance(from, to);
    if (away <= length) return to;
    const share = length / away;
    return .{ from[0] + (to[0] - from[0]) * share, from[1] + (to[1] - from[1]) * share, from[2] + (to[2] - from[2]) * share };
}

const testing = std.testing;

fn cross(link: link_mod.Link, backwards: bool, speed: f32) !struct { time: f32, highest: f32 } {
    var place = link.start(backwards);
    var crossing = Crossing.begin(&link, backwards, place, speed, 9.81);
    const end = link.end(backwards);
    var highest = place[1];
    for (0..1200) |_| {
        const motion = crossing.step(place, null, speed, 1.0 / 60.0);
        // Never faster than a body can be thrown.
        try testing.expect(search.distance(place, motion.place) < 0.35);
        place = motion.place;
        highest = @max(highest, place[1]);
        if (motion.outcome == .failed) return error.Failed;
        if (motion.outcome == .over) {
            try testing.expect(search.distance(place, end) < 1e-3 or link.kind == .door);
            return .{ .time = crossing.time, .highest = highest };
        }
    }
    return error.NeverOver;
}

test "navmesh crossing: on a link of the game's own it goes on where it was taken to, and gives up where nobody takes it farther" {
    const shaft: link_mod.Link = .{ .from = .{ 0, 0, 0 }, .to = .{ 1.6, 40, 0 }, .kind = .custom };
    var place = shaft.from;
    var crossing = Crossing.begin(&shaft, false, place, 3.5, 9.81);
    // Forty seconds up at a metre a second, past every other floor on the way.
    for (0..2400) |_| {
        try testing.expectEqual(.going, crossing.step(place, null, 3.5, 1.0 / 60.0).outcome);
        place[1] = @min(place[1] + 1.0 / 60.0, 40);
    }
    place[1] = 40;
    var stood: u32 = 0;
    while (crossing.step(place, null, 3.5, 1.0 / 60.0).outcome == .going) stood += 1;
    try testing.expect(stood > 0 and stood < 15);
    // Two metres from one end to the other: standing at the first is not being there.
    const portal: link_mod.Link = .{ .from = .{ 0, 0, 0 }, .to = .{ 1.8, 0, 0 }, .kind = .custom };
    crossing = .begin(&portal, false, .{ 0.1, 0, 0 }, 3.5, 9.81);
    var seconds: f32 = 0;
    while (crossing.step(.{ 0.1, 0, 0 }, null, 3.5, 1.0 / 60.0).outcome == .going) seconds += 1.0 / 60.0;
    try testing.expectApproxEqAbs(@as(f32, 20), seconds, 0.1);
}

test "navmesh crossing: who is told to stand while it waits for a lift is not late" {
    const lift: link_mod.Link = .{ .from = .{ 0, 0, 0 }, .to = .{ 0, 6, 0 }, .kind = .custom };
    var crossing = Crossing.begin(&lift, false, lift.from, 3.5, 9.81);
    for (0..60 * 60) |_| try testing.expectEqual(.going, crossing.step(lift.from, null, 0, 1.0 / 60.0).outcome);
    // Once it may go on it has all of its time to wait.
    var seconds: f32 = 0;
    while (crossing.step(lift.from, null, 3.5, 1.0 / 60.0).outcome == .going) seconds += 1.0 / 60.0;
    try testing.expectApproxEqAbs(longest_custom, seconds, 0.1);
}

test "navmesh crossing: a lift or a ferry takes it all the way, however slow it is" {
    const dt = 1.0 / 60.0;
    // At home, and as far out as agents walk.
    for ([_]f32{ 0, 400_000 }) |out| for ([_]f32{ 0.1, 0.25, 0.29, 0.35, 1 }) |speed| {
        // Up, down and across: from where to where it goes, and where the link ends.
        for ([_][3][3]f32{
            .{ .{ 0, 0, 0 }, .{ 0, 8, 0 }, .{ 1.6, 8, 0 } },
            .{ .{ 0, 8, 0 }, .{ 0, 0, 0 }, .{ -1.6, 0, 0 } },
            .{ .{ 0, 0, 0 }, .{ 8.4, 0, 0 }, .{ 10, 0, 0 } },
            .{ .{ 0, 0, 0 }, .{ 0, 0, -8.4 }, .{ 0, 0, -10 } },
        }) |ride| {
            var ends = ride;
            for (&ends) |*end| end[0] += out;
            const link: link_mod.Link = .{ .from = ends[0], .to = ends[2], .kind = .custom };
            var crossing = Crossing.begin(&link, false, link.from, 3.5, 9.81);
            const metres = search.distance(ride[0], ride[1]);
            const rounding = std.math.floatEps(f32) * out;
            var gone: f32 = 0;
            var ticks: u32 = 0;
            const outcome = while (ticks < 60 * 110) : (ticks += 1) {
                var place: [3]f32 = undefined;
                for (&place, ride[0], ride[1]) |*lane, first, last| lane.* = first + (last - first) * gone / metres;
                place[0] += out;
                const now = crossing.step(place, null, 3.5, dt).outcome;
                if (now != .going) break now;
                gone = @min(gone + speed * dt, metres);
            } else .going;
            errdefer std.debug.print("{d} km out, from {any} to {any} at {d:.2} m/s: {t} after {d:.1} s, {d:.2} of {d:.1} m\n", .{ out / 1000, ride[0], ride[1], speed, outcome, @as(f32, @floatFromInt(ticks)) * dt, gone, metres });
            try testing.expectEqual(.over, outcome);
            // It is there, and steps off soon.
            try testing.expect(gone > metres - 0.02 - rounding);
            try testing.expect(@as(f32, @floatFromInt(ticks)) * dt < metres / speed + 0.3 + rounding / slowest_ride);
        }
    };
}

test "navmesh crossing: who is slowed down on a ladder or in a door and then goes on is not late" {
    const ladder: link_mod.Link = .{ .from = .{ 0, 0, 0 }, .to = .{ 1.4, 4, 0 }, .kind = .ladder, .both = true };
    const door: link_mod.Link = .{ .from = .{ 0, 0, 0 }, .to = .{ 1.6, 0, 0 }, .kind = .door };
    for ([_]*const link_mod.Link{ &ladder, &door }) |link| {
        var place = link.from;
        var crossing = Crossing.begin(link, false, place, 3.5, 9.81);
        var seconds: f32 = 0;
        const slow: f32 = if (link.kind == .ladder) 0.2 else 0.05;
        const outcome = while (seconds < 60) : (seconds += 1.0 / 60.0) {
            const motion = crossing.step(place, null, if (seconds < 12) slow else 3.5, 1.0 / 60.0);
            place = motion.place;
            if (motion.outcome != .going) break motion.outcome;
        } else .going;
        errdefer std.debug.print("{t}: {t} after {d:.1} s at {any}\n", .{ link.kind, outcome, seconds, place });
        try testing.expectEqual(.over, outcome);
        try testing.expect(seconds > 12 and seconds < 15);
        // And who gets nowhere gives up some time.
        crossing = .begin(link, false, link.from, 3.5, 9.81);
        seconds = 0;
        while (crossing.step(link.from, null, 3.5, 1.0 / 60.0).outcome == .going) seconds += 1.0 / 60.0;
        try testing.expect(seconds > 4 and seconds < 12);
    }
}

test "navmesh crossing: a jump clears its edge and lands, a drop falls, a climb gets up" {
    const gap = try cross(.{ .from = .{ 0, 0, 0 }, .to = .{ 3, 0, 0 }, .kind = .jump, .gap = 3 }, false, 4);
    try testing.expect(gap.time > 0.6 and gap.time < 1.2);
    try testing.expect(gap.highest >= 0.2);
    const down = try cross(.{ .from = .{ 0, 4, 0 }, .to = .{ 1, 0, 0 }, .kind = .drop }, false, 4);
    try testing.expect(down.time > 0.85 and down.time < 1.3);
    const up = try cross(.{ .from = .{ 0, 1.2, 0 }, .to = .{ 1, 0, 0 }, .kind = .drop, .both = true }, true, 4);
    try testing.expect(up.highest >= 1.4 and up.time < 1.2);
}

test "navmesh crossing: a body with its own weight is over the gap at one pace, and lands where it ends" {
    const gravity = 9.81;
    const dt = 1.0 / 60.0;
    for ([_]f32{ -1.5, 0, 0.8 }) |rise| {
        const link: link_mod.Link = .{ .from = .{ 0, 0, 0 }, .to = .{ 3, rise, 0 }, .kind = .jump, .gap = 2.4 };
        var place = link.from;
        var upward: f32 = 0;
        var crossing = Crossing.begin(&link, false, place, 4, gravity);
        var slowest: f32 = std.math.inf(f32);
        var fastest: f32 = 0;
        var stands = true;
        const ticks = for (0..600) |tick| {
            const motion = crossing.step(place, stands, 4, dt);
            if (motion.lift) |speed| upward = speed;
            if (motion.outcome == .over) break tick;
            try testing.expect(motion.outcome == .going);
            if (!stands) {
                slowest = @min(slowest, motion.velocity[0]);
                fastest = @max(fastest, motion.velocity[0]);
            }
            upward -= gravity * dt;
            place[0] += motion.velocity[0] * dt;
            place[1] += upward * dt;
            // The two edges, with nothing between them.
            const floor: f32 = if (place[0] < 0.3) 0 else if (place[0] > 2.7) rise else -100;
            stands = place[1] <= floor and upward <= 0;
            if (stands) {
                place[1] = floor;
                upward = 0;
            }
        } else return error.NeverOver;
        errdefer std.debug.print("up {d:.1}: {d} ticks, at {d:.2} {d:.2}, {d:.2} to {d:.2} m/s\n", .{ rise, ticks, place[0], place[1], slowest, fastest });
        try testing.expect(search.distance(place, link.to) < 0.25);
        try testing.expect(fastest < slowest * 1.15);
    }
}

test "navmesh crossing: a ladder is climbed up and down, a door is walked through" {
    const ladder: link_mod.Link = .{ .from = .{ 0, 0, 0 }, .to = .{ 0.8, 3, 0 }, .kind = .ladder, .both = true };
    const up = try cross(ladder, false, 3.5);
    try testing.expect(up.time > 3.0 / climbing and up.time < 2.2);
    const down = try cross(ladder, true, 3.5);
    try testing.expect(down.time > 3.0 / climbing and down.time < 2.2);
    const door = try cross(.{ .from = .{ 0, 0, 0 }, .to = .{ 1.6, 0, 0 }, .kind = .door }, false, 2);
    try testing.expectApproxEqAbs(@as(f32, 0.8), door.time, 0.1);
}
