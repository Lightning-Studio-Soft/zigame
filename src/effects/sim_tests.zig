//! One emitter on the processor: births, forces, hits and children, held to
//! what a pencil says.
const std = @import("std");
const sim = @import("sim.zig");
const compile_mod = @import("compile.zig");
const format = @import("format.zig");
const params = @import("params.zig");
const testing = std.testing;

/// A definition running on its own, as the system runs it, one step at a time.
const Rig = struct {
    arena: std.heap.ArenaAllocator,
    compiled: *compile_mod.Compiled = undefined,
    places: [4][]params.Particle = undefined,
    births: [4]compile_mod.Birth.State = @splat(.{}),
    step: u32 = 0,
    from: [3]f32 = .{ 0, 0, 0 },
    to: [3]f32 = .{ 0, 0, 0 },
    target: [3]f32 = .{ 0, 0, 0 },
    ground: f32 = -1000,
    /// How long a step is: several are taken as one when nobody looked.
    seconds: f32 = params.step_seconds,
    scale: f32 = 1,
    turned: [4]f32 = .{ 0, 0, 0, 1 },
    wind: [3]f32 = .{ 0, 0, 0 },
    points: []const params.SurfacePoint = &.{},

    fn init(text: []const u8) !Rig {
        var self: Rig = .{ .arena = .init(testing.allocator) };
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        var diag: format.Diag = .{};
        const definition = format.parse(arena, text, &diag) catch |err| {
            std.debug.print("refused: {s}\n", .{diag.message()});
            return err;
        };
        self.compiled = try compile_mod.compile(arena, definition);
        for (self.compiled.emitters, 0..) |*emitter, index| {
            self.places[index] = try arena.alloc(params.Particle, emitter.places);
            @memset(self.places[index], .{});
            emitter.params.places[1] = emitter.places;
            emitter.params.places[2] = @intCast(index * 77 + 3);
        }
        return self;
    }

    fn deinit(self: *Rig) void {
        self.arena.deinit();
    }

    fn run(self: *Rig, steps: u32) void {
        for (0..steps) |_| {
            const velocity: [3]f32 = .{
                (self.to[0] - self.from[0]) * params.steps_per_second,
                (self.to[1] - self.from[1]) * params.steps_per_second,
                (self.to[2] - self.from[2]) * params.steps_per_second,
            };
            for (self.compiled.order) |index| {
                const emitter = &self.compiled.emitters[index];
                const first = self.births[index].serial;
                const count = if (emitter.parent == null) emitter.birth.take(&self.births[index], self.step, 9, 0) else 0;
                self.births[index].serial +%= count;
                const step: params.Step = .{
                    .place = .{ self.to[0], self.to[1], self.to[2], self.scale },
                    .before = .{ self.from[0], self.from[1], self.from[2], @as(f32, @floatFromInt(self.step + 1)) * params.step_seconds },
                    .turned = self.turned,
                    .velocity = .{ velocity[0], velocity[1], velocity[2], self.seconds },
                    .target = .{ self.target[0], self.target[1], self.target[2], self.ground },
                    .birth = .{ first, count, 0, 0 },
                    .wind = .{ self.wind[0], self.wind[1], self.wind[2], 0 },
                };
                const context: sim.Context = .{
                    .emitter = &emitter.params,
                    .table = &emitter.table,
                    .step = &step,
                    .parent = if (emitter.parent) |above| self.places[above] else &.{},
                    .points = self.points,
                };
                sim.run(&context, self.places[index]);
            }
            self.step += 1;
            self.from = self.to;
        }
    }

    fn alive(self: *const Rig, index: usize) u32 {
        return sim.countAlive(self.places[index]);
    }
};

test "effects: a burst is born at once, lives its life and is gone" {
    var rig = try Rig.init(
        \\{"emitters": [{"name": "a", "burst": 40, "life": [0.5, 1]}]}
    );
    defer rig.deinit();
    rig.run(1);
    try testing.expectEqual(@as(u32, 40), rig.alive(0));
    rig.run(28);
    try testing.expectEqual(@as(u32, 40), rig.alive(0));
    rig.run(16);
    const half = rig.alive(0);
    try testing.expect(half > 8 and half < 32);
    rig.run(20);
    try testing.expectEqual(@as(u32, 0), rig.alive(0));
}

test "effects: a stone falls as far as a pencil says" {
    var rig = try Rig.init(
        \\{"emitters": [{"name": "a", "burst": 1, "life": 3, "gravity": 1, "speed": 5}]}
    );
    defer rig.deinit();
    rig.run(60);
    const stone = &rig.places[0][0];
    const seconds = stone.age;
    // Up at 5 m/s, down by gravity; the step's own error is under 1 step.
    try testing.expectApproxEqAbs(5 * seconds - 0.5 * 9.81 * seconds * seconds, stone.position[1], 0.12);
    try testing.expectApproxEqAbs(5 - 9.81 * seconds, stone.velocity[1], 0.1);
}

test "effects: wind carries a particle to its own speed, and drag stops one" {
    var rig = try Rig.init(
        \\{"emitters": [
        \\  {"name": "leaf", "burst": 1, "life": 9, "forces": [{"kind": "wind", "to": [3, 0, 0], "grip": 5}]},
        \\  {"name": "ball", "burst": 1, "life": 9, "speed": 10, "drag": 2}
        \\]}
    );
    defer rig.deinit();
    rig.run(180);
    try testing.expectApproxEqAbs(@as(f32, 3), rig.places[0][0].velocity[0], 0.01);
    // It has gone 10 / 2 metres and stands.
    try testing.expectApproxEqAbs(@as(f32, 5), rig.places[1][0].position[1], 0.12);
}

test "effects: the weather's wind takes along what drifts, as firmly as its file says, and lets it rise as it did" {
    const text =
        \\{"emitters": [
        \\  {"name": "smoke", "burst": 1, "life": 9, "speed": 1, "drift": 1},
        \\  {"name": "flame", "burst": 1, "life": 9, "speed": 1, "drift": 4, "space": "effect"},
        \\  {"name": "stone", "burst": 1, "life": 9, "speed": 1}
        \\]}
    ;
    var calm = try Rig.init(text);
    defer calm.deinit();
    var windy = try Rig.init(text);
    defer windy.deinit();
    windy.wind = .{ 0, 0, -6 };
    // The effect is turned, its smoke is not blown another way for that.
    for ([_]*Rig{ &calm, &windy }) |rig| rig.turned = .{ 0, @sin(0.6), 0, @cos(0.6) };
    calm.run(60);
    windy.run(60);
    const smoke = &windy.places[0][0];
    const age = smoke.age;
    // It has as much of the wind's speed as a second of a grip of one gives.
    try testing.expectApproxEqAbs(-6 * (1 - @exp(-age)), smoke.velocity[2], 0.1);
    try testing.expectApproxEqAbs(-6 * compile_mod.carriedFor(1, age), smoke.position[2] - calm.places[0][0].position[2], 0.1);
    try testing.expectApproxEqAbs(calm.places[0][0].position[1], smoke.position[1], 1e-3);
    // What keeps to the effect is not blown off it, nor is what has no drift.
    for (calm.places[1..3], windy.places[1..3]) |still, blown| try testing.expectEqualDeep(still[0], blown[0]);
    // Wind along the way it goes already does not slow it down.
    windy.wind = .{ 0, 0.5, 0 };
    const rises = windy.places[0][0].velocity[1];
    windy.run(1);
    try testing.expectApproxEqAbs(rises, windy.places[0][0].velocity[1], 1e-4);
}

test "effects: a vortex turns what it holds about its axis and keeps it on its circle" {
    var rig = try Rig.init(
        \\{"emitters": [{"name": "a", "burst": 60, "life": 9, "shape": {"kind": "ring", "radius": 2},
        \\  "forces": [{"kind": "vortex", "strength": 3, "grip": 8}]}]}
    );
    defer rig.deinit();
    rig.run(240);
    for (rig.places[0][0..60]) |*particle| {
        const away = @sqrt(particle.position[0] * particle.position[0] + particle.position[2] * particle.position[2]);
        try testing.expect(away > 1.7 and away < 2.4);
        const speed = @sqrt(particle.velocity[0] * particle.velocity[0] + particle.velocity[2] * particle.velocity[2]);
        try testing.expectApproxEqAbs(@as(f32, 3), speed, 0.35);
        // All the same way round.
        try testing.expect(particle.position[2] * particle.velocity[0] - particle.position[0] * particle.velocity[2] > 0);
    }
}

/// How far the first sixty of `rig` are from the axis that stands: the
/// nearest and the furthest.
fn circlesOf(rig: *const Rig) [2]f32 {
    var out: [2]f32 = .{ std.math.inf(f32), 0 };
    for (rig.places[0][0..60]) |*particle| {
        const away = @sqrt(particle.position[0] * particle.position[0] + particle.position[2] * particle.position[2]);
        out = .{ @min(out[0], away), @max(out[1], away) };
    }
    return out;
}

test "effects: a vortex holds a small circle for as long as it turns, however long its steps are" {
    for ([_]u32{ 1, 6, 12 }) |each| {
        // Drag slows what turns, and it still goes round where it was born.
        for ([_][]const u8{
            \\{"emitters": [{"name": "a", "burst": 60, "life": 9, "shape": {"kind": "ring", "radius": 0.4},
            \\  "forces": [{"kind": "vortex", "strength": 5, "grip": 8}]}]}
            ,
            \\{"emitters": [{"name": "a", "burst": 60, "life": 9, "shape": {"kind": "ring", "radius": 0.4}, "drag": 3,
            \\  "forces": [{"kind": "vortex", "strength": 5, "grip": 8}]}]}
        }) |text| {
            var rig = try Rig.init(text);
            defer rig.deinit();
            rig.seconds *= @floatFromInt(each);
            rig.run(360 / each);
            const circles = circlesOf(&rig);
            errdefer std.debug.print("{d} steps as one: from {d:.3} to {d:.3} m, born at 0.4\n", .{ each, circles[0], circles[1] });
            try testing.expectApproxEqAbs(@as(f32, 0.4), circles[0], 0.01);
            try testing.expectApproxEqAbs(@as(f32, 0.4), circles[1], 0.01);
        }
    }
}

test "effects: a vortex draws in what it holds as fast as its file says, however long its steps are" {
    for ([_]u32{ 1, 6, 12 }) |each| {
        var rig = try Rig.init(
            \\{"emitters": [{"name": "a", "burst": 60, "life": 9, "shape": {"kind": "ring", "radius": 2},
            \\  "forces": [{"kind": "vortex", "strength": 3, "grip": 8, "inward": 0.5}]}]}
        );
        defer rig.deinit();
        rig.seconds *= @floatFromInt(each);
        rig.run(120 / each);
        const circles = circlesOf(&rig);
        errdefer std.debug.print("{d} steps as one: from {d:.3} to {d:.3} m\n", .{ each, circles[0], circles[1] });
        // Half a metre a second from the step after its birth on, less the
        // eighth of a second in which the air takes hold.
        const carried = @as(f32, @floatFromInt(rig.step - 1)) * rig.seconds;
        const expected = 2 - 0.5 * (carried - 0.125);
        try testing.expectApproxEqAbs(expected, circles[0], 0.02);
        try testing.expectApproxEqAbs(expected, circles[1], 0.02);
    }
}

test "effects: a pull brings particles to the target and is done with them there" {
    var rig = try Rig.init(
        \\{"emitters": [{"name": "a", "burst": 50, "life": 9, "shape": {"kind": "shell", "radius": 1}, "drag": 1,
        \\  "forces": [{"kind": "pull", "toward": "target", "strength": 12, "arrive": 0.4}]}]}
    );
    defer rig.deinit();
    rig.target = .{ 6, 1, 0 };
    rig.run(30);
    try testing.expectEqual(@as(u32, 50), rig.alive(0));
    rig.run(300);
    try testing.expectEqual(@as(u32, 0), rig.alive(0));
}

test "effects: a ball bounces on the ground, loses what the file says and rests" {
    var rig = try Rig.init(
        \\{"emitters": [{"name": "a", "burst": 1, "life": 9, "offset": [0, 2, 0], "gravity": 1, "collide": "ground", "bounce": 0.5}]}
    );
    defer rig.deinit();
    rig.ground = 0;
    var highest: f32 = 0;
    for (0..80) |_| {
        rig.run(1);
        const ball = &rig.places[0][0];
        try testing.expect(ball.position[1] > -0.001);
        if (ball.velocity[1] <= 0 and rig.step > 45) highest = @max(highest, ball.position[1]);
    }
    // Half the speed back is a quarter of the height.
    try testing.expectApproxEqAbs(@as(f32, 0.5), highest, 0.08);
    rig.run(300);
    try testing.expect(rig.places[0][0].position[1] < 0.02);
    try testing.expectApproxEqAbs(@as(f32, 0), rig.places[0][0].velocity[1], 0.2);
}

test "effects: when a shell dies its sparks start where it was" {
    var rig = try Rig.init(
        \\{"emitters": [
        \\  {"name": "shell", "burst": 3, "life": 0.5, "speed": [4, 8], "spread": 30},
        \\  {"name": "sparks", "parent": {"emitter": "shell", "on": "death", "count": 20}, "life": 1, "speed": 1, "spread": 180}
        \\]}
    );
    defer rig.deinit();
    rig.run(29);
    try testing.expectEqual(@as(u32, 0), rig.alive(1));
    rig.run(2);
    try testing.expectEqual(@as(u32, 0), rig.alive(0));
    try testing.expectEqual(@as(u32, 60), rig.alive(1));
    for (rig.places[1], 0..) |*spark, index| {
        const shell = &rig.places[0][index / 20];
        var away: f32 = 0;
        for (spark.position, shell.position) |left, right| away += (left - right) * (left - right);
        try testing.expect(@sqrt(away) < 0.05);
    }
    rig.run(70);
    try testing.expectEqual(@as(u32, 0), rig.alive(1));
}

test "effects: a moving spark leaves smoke behind it, evenly, for as long as it lives" {
    var rig = try Rig.init(
        \\{"emitters": [
        \\  {"name": "spark", "burst": 1, "life": 1, "speed": 6, "direction": [1, 0, 0]},
        \\  {"name": "smoke", "parent": {"emitter": "spark", "on": "alive", "rate": 30}, "life": 5}
        \\]}
    );
    defer rig.deinit();
    rig.run(90);
    const left = rig.alive(1);
    try testing.expect(left >= 30 and left <= 31);
    var places: [64]f32 = undefined;
    var count: usize = 0;
    for (rig.places[1]) |*puff| {
        if (!puff.isAlive()) continue;
        places[count] = puff.position[0];
        count += 1;
    }
    std.mem.sort(f32, places[0..count], {}, std.sort.asc(f32));
    for (places[1..count], places[0 .. count - 1]) |after, before| {
        const apart = after - before;
        try testing.expect(apart > 0.05 and apart < 0.35);
    }
}

test "effects: a stone that hits three times throws dust three times, each with places of its own" {
    var rig = try Rig.init(
        \\{"emitters": [
        \\  {"name": "stone", "burst": 1, "life": 6, "offset": [0, 1, 0], "gravity": 1, "collide": "ground", "bounce": 0.8},
        \\  {"name": "dust", "parent": {"emitter": "stone", "on": "hit", "count": 5}, "life": 6}
        \\]}
    );
    defer rig.deinit();
    rig.ground = 0;
    rig.run(35);
    try testing.expectEqual(@as(u32, 5), rig.alive(1));
    rig.run(55);
    try testing.expectEqual(@as(u32, 10), rig.alive(1));
    rig.run(45);
    try testing.expectEqual(@as(u32, 15), rig.alive(1));
}

test "effects: an effect that moves leaves a line, not clumps, and passes its movement on" {
    var rig = try Rig.init(
        \\{"length": 9, "emitters": [
        \\  {"name": "trail", "rate": 300, "life": 9},
        \\  {"name": "thrown", "rate": 60, "life": 9, "inherit": 1},
        \\  {"name": "held", "rate": 60, "life": 9, "space": "effect"}
        \\]}
    );
    defer rig.deinit();
    for (0..60) |_| {
        rig.to[0] += 0.2;
        rig.run(1);
    }
    var gaps: f32 = 0;
    var places: std.ArrayList(f32) = .empty;
    defer places.deinit(testing.allocator);
    for (rig.places[0]) |*particle| if (particle.isAlive()) try places.append(testing.allocator, particle.position[0]);
    std.mem.sort(f32, places.items, {}, std.sort.asc(f32));
    for (places.items[1..], places.items[0 .. places.items.len - 1]) |after, before| gaps = @max(gaps, after - before);
    try testing.expect(gaps < 0.08);
    for (rig.places[1]) |*particle| if (particle.isAlive()) try testing.expectApproxEqAbs(@as(f32, 12), particle.velocity[0], 0.1);
    for (rig.places[2]) |*particle| if (particle.isAlive()) try testing.expectApproxEqAbs(@as(f32, 0), particle.position[0], 1e-4);
}

test "effects: twice the size is the same movement, twice as large" {
    const text =
        \\{"length": 9, "emitters": [{"name": "a", "rate": 60, "life": [0.5, 2], "speed": [1, 3], "spread": 40, "gravity": 0.5, "size": [0.1, 0.3],
        \\  "shape": {"kind": "sphere", "radius": 0.5}, "forces": [{"kind": "noise", "strength": 3, "scale": 0.8}, {"kind": "pull", "at": [0, 3, 0], "strength": 2, "radius": 9}]}]}
    ;
    var small = try Rig.init(text);
    defer small.deinit();
    var large = try Rig.init(text);
    defer large.deinit();
    large.scale = 2;
    small.run(90);
    large.run(90);
    for (small.places[0], large.places[0]) |*one, *two| {
        try testing.expectEqual(one.life, two.life);
        for (one.position, two.position) |left, right| try testing.expectApproxEqAbs(left * 2, right, 0.01 + @abs(right) * 0.01);
        try testing.expectApproxEqAbs(one.size * 2, two.size, 1e-4);
    }
}

test "effects: a mesh's surface is where its particles start, along its normals" {
    var rig = try Rig.init(
        \\{"emitters": [{"name": "a", "burst": 200, "life": 9, "speed": 2, "outward": 1, "shape": {"kind": "mesh", "mesh": "cube"}}]}
    );
    defer rig.deinit();
    rig.points = &.{
        .{ .position = .{ 1, 0, 0 }, .normal = .{ 1, 0, 0 } },
        .{ .position = .{ 0, 0, -1 }, .normal = .{ 0, 0, -1 } },
    };
    rig.run(1);
    var first: u32 = 0;
    for (rig.places[0]) |*particle| {
        if (particle.velocity[0] > 1) {
            first += 1;
            try testing.expectApproxEqAbs(@as(f32, 2), particle.velocity[0], 1e-4);
        } else try testing.expectApproxEqAbs(@as(f32, -2), particle.velocity[2], 1e-4);
    }
    try testing.expect(first > 70 and first < 130);
}

test "effects: the same seed is the same particles, stepped in any order" {
    const text =
        \\{"length": 3, "emitters": [{"name": "a", "rate": 200, "life": [0.2, 1], "speed": [1, 2], "spread": 180, "spin": [-90, 90],
        \\  "forces": [{"kind": "noise", "strength": 5, "octaves": 3}]}]}
    ;
    var one = try Rig.init(text);
    defer one.deinit();
    var two = try Rig.init(text);
    defer two.deinit();
    one.run(100);
    for (0..100) |_| two.run(1);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(one.places[0]), std.mem.sliceAsBytes(two.places[0]));
}

test "effects: every shape starts its particles inside itself" {
    inline for (.{ "disc", "ring", "sphere", "shell", "cone" }) |kind| {
        var rig = try Rig.init("{\"emitters\": [{\"name\": \"a\", \"burst\": 300, \"life\": 9, \"shape\": {\"kind\": \"" ++ kind ++ "\", \"radius\": 2, \"inner\": 0.25}}]}");
        defer rig.deinit();
        rig.run(1);
        var most: f32 = 0;
        for (rig.places[0]) |*particle| {
            const place = particle.position;
            const away = @sqrt(place[0] * place[0] + place[1] * place[1] + place[2] * place[2]);
            most = @max(most, away);
            try testing.expect(away <= 2.001 and away >= 0.4);
        }
        try testing.expect(most > 1.9);
    }
}
