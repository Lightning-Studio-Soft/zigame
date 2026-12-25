//! What a particle plays: where, when and how large it begins, that a jump in
//! time finds it as if it had been lived through, that it ends with what it
//! came from when that is cut, and that nothing a script can ask knows of it.
const std = @import("std");
const system_mod = @import("system.zig");
const instance_mod = @import("instance.zig");
const played = @import("played.zig");
const sim = @import("sim.zig");
const format = @import("format.zig");
const testing = std.testing;

const System = system_mod.System;
const Instance = instance_mod.Instance;
const Handle = system_mod.Handle;
const tick_seconds: f32 = 1.0 / 60.0;

fn put(system: *System, name: []const u8, text: []const u8) !void {
    var why: format.Diag = .{};
    _ = system.library.put(name, text, &why) catch |err| {
        std.debug.print("{s} refused: {s}\n", .{ name, why.message() });
        return err;
    };
}

/// A stone that is let go one metre up lands after 0.45 s, and again after
/// another 0.45 when it bounces with half its speed.
const stone =
    \\{"length": 0.1, "emitters": [{"name": "stone", "burst": 1, "life": 1.2, "offset": [0, 1, 0], "gravity": 1,
    \\  "collide": "ground", "bounce": 0.5, "plays": {"effect": "thud"}}]}
;
const thud =
    \\{"length": 0.3, "emitters": [{"name": "dust", "burst": 5, "life": 0.5}], "sounds": [{"name": "thump", "clip": "made:hit"}]}
;

/// The one a particle of `parent` plays that began last; null when none does,
/// or when `parent` has been over for a while.
fn playedBy(system: *const System, parent: Handle) ?*Instance {
    const name = (system.find(parent) orelse return null).seen_as;
    var last: ?*Instance = null;
    for (system.instances.items) |instance| {
        const cause = instance.cause orelse continue;
        if (!instance.over and cause.effect == name) last = instance;
    }
    return last;
}

fn countPlayed(system: *const System) u32 {
    var count: u32 = 0;
    for (system.instances.items) |instance| count += @intFromBool(instance.cause != null and !instance.over);
    return count;
}

/// Every sound that was asked for, and the tick it was.
const Ears = struct {
    now: u32 = 0,
    count: usize = 0,
    heard: [32]struct { tick: u32, position: [3]f32 } = undefined,

    fn hooks(self: *Ears) system_mod.Hooks {
        return .{ .ctx = self, .sound = hear };
    }

    fn hear(ctx: *anyopaque, call: *const system_mod.SoundCall) ?u32 {
        const self: *Ears = @ptrCast(@alignCast(ctx));
        self.heard[self.count] = .{ .tick = self.now, .position = call.position };
        self.count += 1;
        return @intCast(self.count);
    }

    fn run(self: *Ears, system: *System, ticks: u32) void {
        for (0..ticks) |_| {
            self.now += 1;
            system.enter(self.now, false);
            system.tick(&self.hooks(), tick_seconds);
        }
    }
};

test "effects: where a stone lands another effect plays, at that moment, heard there, once for each time it lands" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "thud", thud);
    try put(&system, "stone", stone);
    var ears: Ears = .{};
    const parent = system.play(&.{ .name = "stone", .place = .{ .position = .{ 3, 2, 1 } } }).?;
    ears.run(&system, 26);
    try testing.expectEqual(@as(?*Instance, null), playedBy(&system, parent));
    ears.run(&system, 3);
    // It fell for sqrt(2 / 9.81) s: 27 ticks.
    const first = playedBy(&system, parent) orelse return error.TestNothingPlayed;
    try testing.expectEqualStrings("thud", first.variant.name());
    try testing.expectEqual(@as(usize, 1), ears.count);
    try testing.expect(ears.heard[0].tick >= 27 and ears.heard[0].tick <= 29);
    for (ears.heard[0].position, first.place.position, [3]f32{ 3, 2, 1 }) |heard, stands, landed| {
        try testing.expectApproxEqAbs(landed, heard, 0.01);
        try testing.expectApproxEqAbs(landed, stands, 0.01);
    }
    // Nobody asked for it by name.
    try testing.expectEqual(@as(u32, 1), system.count());
    ears.run(&system, 30);
    try testing.expectEqual(@as(usize, 2), ears.count);
    try testing.expect(ears.heard[1].tick >= 54 and ears.heard[1].tick <= 58);
    // Lying there is not landing.
    ears.run(&system, 200);
    try testing.expect(ears.count <= 4);
    try testing.expectEqual(@as(usize, 0), system.instances.items.len);
}

test "effects: a particle plays another effect where it dies, or where it appears" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "thud", thud);
    try put(&system, "rocket",
        \\{"length": 0.1, "emitters": [{"name": "rocket", "burst": 1, "life": 0.5, "speed": 10, "plays": {"effect": "thud", "on": "death"}}]}
    );
    try put(&system, "launch",
        \\{"length": 0.1, "emitters": [{"name": "rocket", "at": 0.05, "burst": 1, "life": 0.5, "speed": 10, "space": "effect", "offset": [0, 0, 1], "plays": {"effect": "thud", "on": "birth"}}]}
    );
    // On its side: what goes up in the file goes to the right.
    const quarter = @sqrt(0.5);
    const turned: instance_mod.Place = .{ .position = .{ 1, 0, 0 }, .turned = .{ 0, 0, -quarter, quarter } };
    var ears: Ears = .{};
    const burst = system.play(&.{ .name = "rocket", .place = turned }).?;
    const appeared = system.play(&.{ .name = "launch", .place = turned }).?;
    ears.run(&system, 4);
    const begun = playedBy(&system, appeared) orelse return error.TestNothingPlayed;
    try testing.expectApproxEqAbs(@as(f32, 1), begun.place.position[0], 0.2);
    try testing.expectApproxEqAbs(@as(f32, 1), begun.place.position[2], 0.01);
    try testing.expectEqual(@as(?*Instance, null), playedBy(&system, burst));
    ears.run(&system, 28);
    const end = playedBy(&system, burst) orelse return error.TestNothingPlayed;
    try testing.expectApproxEqAbs(@as(f32, 6), end.place.position[0], 0.2);
    // Turned as the effect it came from.
    try testing.expectApproxEqAbs(-quarter, end.place.turned[2], 0.001);
}

test "effects: what a particle plays stands on what it ran into" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "thud", thud);
    try put(&system, "shot",
        \\{"length": 0.1, "emitters": [{"name": "shot", "burst": 1, "life": 2, "direction": [1, 0, 0], "speed": 20, "collide": "physics", "on_hit": "die", "plays": {"effect": "thud"}}]}
    );
    // A wall five metres to the right that faces back.
    const Wall = struct {
        fn cast(_: *anyopaque, from: [3]f32, to: [3]f32) ?sim.Hit {
            if (from[0] > 5 or to[0] <= 5) return null;
            return .{ .share = (5 - from[0]) / (to[0] - from[0]), .normal = .{ -1, 0, 0 } };
        }
    };
    var none: u8 = 0;
    system.sim_hooks.raycast = .{ .ctx = &none, .call = Wall.cast };
    var ears: Ears = .{};
    const parent = system.play(&.{ .name = "shot", .place = .{ .position = .{ 0, 1, 0 } } }).?;
    ears.run(&system, 17);
    const mark = playedBy(&system, parent) orelse return error.TestNothingPlayed;
    try testing.expectApproxEqAbs(@as(f32, 5), mark.place.position[0], 0.01);
    try testing.expectApproxEqAbs(@as(f32, 1), mark.place.position[1], 0.01);
    const up = sim.rotate(mark.place.turned, .{ 0, 1, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, -1), up[0], 0.001);
    ears.run(&system, 60);
    try testing.expectEqual(@as(usize, 1), ears.count);
}

test "effects: a jump to a moment finds what the particles play as if it had been lived through" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "scorch",
        \\{"length": 6, "speed": 0.5, "emitters": [{"name": "smoke", "rate": 5, "life": 1}], "sounds": [{"name": "thump", "clip": "made:hit"}]}
    );
    try put(&system, "volley",
        \\{"length": 4, "loop": true, "emitters": [{"name": "stone", "burst": 1, "burst_every": 0.5, "life": 3, "shape": {"kind": "disc", "radius": 4}, "offset": [0, 1, 0], "gravity": 1,
        \\  "collide": "ground", "on_hit": "die", "plays": {"effect": "scorch", "most": 40}}]}
    );
    var ears: Ears = .{};
    const lived = system.play(&.{ .name = "volley", .seed = 5 }).?;
    ears.run(&system, 400);
    const told = ears.count;
    try testing.expect(told >= 12);
    // Another one, put there at once, while the game stands still.
    const jumped = system.play(&.{ .name = "volley", .seed = 5 }).?;
    system.settle(&ears.hooks());
    _ = system.seek(jumped, system.find(lived).?.time());
    system.settle(&ears.hooks());
    system.settle(&ears.hooks());
    var pairs: u32 = 0;
    const names = [2]u64{ system.find(lived).?.seen_as, system.find(jumped).?.seen_as };
    for (system.instances.items) |instance| {
        const cause = instance.cause orelse continue;
        if (cause.effect != names[0] or instance.over) continue;
        var twins: u32 = 0;
        for (system.instances.items) |other| {
            if (other.over or other.cause == null or other.cause.?.effect != names[1] or other.seed != instance.seed) continue;
            twins += 1;
            try testing.expectApproxEqAbs(@as(f32, @floatFromInt(instance.steps)), @as(f32, @floatFromInt(other.steps)), 1);
            for (instance.place.position, other.place.position) |left, right| try testing.expectApproxEqAbs(left, right, 0.001);
        }
        try testing.expectEqual(@as(u32, 1), twins);
        pairs += 1;
    }
    try testing.expect(pairs >= 12);
    // What had begun by then is not heard.
    try testing.expectEqual(told, ears.count);
    // Back to its start, nothing of it has happened yet.
    _ = system.seek(jumped, 0);
    system.settle(&ears.hooks());
    try testing.expectEqual(@as(?*Instance, null), playedBy(&system, jumped));
}

test "effects: a particle plays no more of them at once than its file says, and an effect that plays itself comes to an end" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "thud", thud);
    try put(&system, "hail",
        \\{"length": 2, "emitters": [{"name": "hail", "rate": 200, "life": 0.1, "plays": {"effect": "thud", "on": "death", "most": 6}}]}
    );
    try put(&system, "echo",
        \\{"length": 0.2, "emitters": [{"name": "drops", "burst": 3, "life": 0.1, "plays": {"effect": "echo", "on": "death", "most": 64}}]}
    );
    var ears: Ears = .{};
    _ = system.play(&.{ .name = "hail" });
    var most: u32 = 0;
    for (0..100) |_| {
        system.tick(&.{}, tick_seconds);
        most = @max(most, countPlayed(&system));
    }
    try testing.expectEqual(@as(u32, 6), most);
    system.clear();
    const parent = system.play(&.{ .name = "echo" }).?;
    var all: u32 = 0;
    var before: u64 = 0;
    for (0..200) |_| {
        ears.run(&system, 1);
        for (system.instances.items) |instance| {
            const cause = instance.cause orelse continue;
            if (instance.handle <= before) continue;
            before = instance.handle;
            all += 1;
            try testing.expect(cause.depth <= played.most_deep);
        }
    }
    // Three, nine and twenty-seven, and no more.
    try testing.expectEqual(@as(u32, 39), all);
    try testing.expect(!system.playing(parent));
    try testing.expectEqual(@as(usize, 0), system.instances.items.len);
}

test "effects: however much the particles of a scene play, it stays below a limit and takes nobody's room" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    system.limit = 20;
    try put(&system, "thud", thud);
    try put(&system, "hail",
        \\{"length": 2, "loop": true, "importance": "low", "emitters": [{"name": "hail", "rate": 300, "life": 0.1, "plays": {"effect": "thud", "on": "death", "most": 64}}]}
    );
    var handles: [20]Handle = undefined;
    for (&handles) |*handle| handle.* = system.play(&.{ .name = "hail" }).?;
    for (0..90) |_| {
        system.tick(&.{}, tick_seconds);
        try testing.expect(system.instances.items.len <= 20 + played.most_played);
    }
    try testing.expect(countPlayed(&system) > 100);
    try testing.expectEqual(@as(u32, 20), system.count());
    for (handles) |handle| try testing.expect(system.playing(handle));
}

test "effects: a mark that still lies there is not in the way of the next blast, and the oldest one makes room" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "blast",
        \\{"length": 0.1, "emitters": [{"name": "flash", "burst": 1, "life": 0.1}], "decals": [{"name": "scorch", "stays": 60}]}
    );
    try put(&system, "hail",
        \\{"length": 60, "emitters": [{"name": "hail", "rate": 10, "life": 0.1, "plays": {"effect": "blast", "on": "death", "most": 3}}]}
    );
    const slow = system.play(&.{ .name = "hail" }).?;
    for (0..240) |_| system.tick(&.{}, tick_seconds);
    try testing.expect(countPlayed(&system) >= 37);
    _ = system.stop(slow, .now);
    // Four hundred in ten seconds: more than there is room for.
    for (0..4) |_| _ = system.play(&.{ .name = "hail" }).?;
    for (0..600) |_| {
        system.tick(&.{}, tick_seconds);
        try testing.expect(countPlayed(&system) <= played.most_played);
    }
    try testing.expectEqual(@as(u32, played.most_played), countPlayed(&system));
    // The last of them began a moment ago.
    var youngest: u32 = std.math.maxInt(u32);
    for (system.instances.items) |instance| if (instance.cause != null) {
        youngest = @min(youngest, instance.steps);
    };
    try testing.expect(youngest < 12);
}

test "effects: what loops goes once through when a particle plays it" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "flame",
        \\{"length": 0.5, "loop": true, "emitters": [{"name": "flame", "rate": 60, "life": 0.4}], "sounds": [{"name": "crackle", "clip": "made:hit", "loop": true}]}
    );
    try put(&system, "drop",
        \\{"length": 0.1, "emitters": [{"name": "drop", "burst": 1, "life": 0.1, "plays": {"effect": "flame", "on": "death"}}]}
    );
    var ears: Ears = .{};
    const parent = system.play(&.{ .name = "drop" }).?;
    ears.run(&system, 20);
    const flame = playedBy(&system, parent) orelse return error.TestNothingPlayed;
    try testing.expectEqual(@as(?u32, null), flame.stopped);
    ears.run(&system, 25);
    try testing.expectEqual(@as(?u32, 30), flame.stopped);
    try testing.expect(!flame.over);
    ears.run(&system, 60);
    try testing.expectEqual(@as(usize, 0), system.instances.items.len);
}

test "effects: how far and how long an effect goes counts what its particles play, each as large and as fast as its file says" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "ring",
        \\{"length": 0.1, "speed": 2, "emitters": [{"name": "ring", "burst": 1, "life": 0.5, "offset": [2, 0, 0], "shape": {"kind": "point"}, "speed": 0, "size": 0}]}
    );
    try put(&system, "lamp",
        \\{"length": 0.1, "size": 2, "emitters": [{"name": "lamp", "burst": 1, "life": 1, "offset": [0, 3, 0], "shape": {"kind": "point"}, "speed": 0, "size": 0,
        \\  "plays": {"effect": "ring", "on": "birth", "size": [1, 3]}}]}
    );
    const ring = system.library.get("ring").?;
    const lamp = system.library.get("lamp").?;
    try testing.expectApproxEqAbs(@as(f32, 2), ring.reach, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 6), lamp.reach, 0.01);
    const whole = played.wholeOf(&system.library, lamp);
    // Three times as large in one that is itself twice as large.
    try testing.expectApproxEqAbs(@as(f32, 6 + 2 * 3 * 2), whole.reach, 0.01);
    try testing.expectApproxEqAbs(lamp.once + ring.once / 2, whole.gone, 1e-4);
    try testing.expectApproxEqAbs(lamp.moves + ring.moves / 2, whole.moves, 1e-4);
}

test "effects: one that is cut takes what its particles played with it, one that is let go does not" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "thud", thud);
    try put(&system, "hail",
        \\{"length": 1, "loop": true, "emitters": [{"name": "hail", "rate": 10, "life": 0.1, "plays": {"effect": "thud", "on": "death"}}]}
    );
    const hail = system.play(&.{ .name = "hail" }).?;
    for (0..30) |_| system.tick(&.{}, tick_seconds);
    const going = countPlayed(&system);
    try testing.expect(going >= 3);
    _ = system.stop(hail, .let_go);
    system.tick(&.{}, tick_seconds);
    try testing.expect(countPlayed(&system) >= going);
    _ = system.stop(hail, .now);
    try testing.expectEqual(@as(u32, 0), countPlayed(&system));
}

test "effects: what a particle plays has the size, the speed and the settings of what it came from" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "boom",
        \\{"length": 5, "size": 2, "settings": [{"name": "color", "color": "#ff8000", "drives": ["flash.color"]}, {"name": "strength", "number": 10, "most": 100, "drives": ["flash.glow"]}, {"name": "own", "number": 1, "drives": ["flash.size"]}],
        \\ "emitters": [{"name": "flash", "burst": 1, "life": 1, "color": "#ff8000"}]}
    );
    try put(&system, "drop",
        \\{"length": 3, "size": 0.5, "speed": 2, "settings": [{"name": "color", "color": "#00ff00", "drives": ["drop.color"]}, {"name": "strength", "number": 1, "drives": ["drop.glow"]}, {"name": "wind", "number": 1, "drives": ["drop.speed"]}],
        \\ "emitters": [{"name": "drop", "burst": 1, "life": 0.1, "color": "#00ff00", "plays": {"effect": "boom", "on": "death", "size": 3}}]}
    );
    const plain = system.play(&.{ .name = "drop" }).?;
    const strong = system.play(&.{ .name = "drop", .size = 4, .speed = 0.5, .set = &.{ .{ .name = "strength", .value = .{ .number = 3 } }, .{ .name = "color", .value = .{ .color = .{ 0, 0, 1, 1 } } } } }).?;
    for (0..30) |_| system.tick(&.{}, tick_seconds);
    const first = playedBy(&system, plain) orelse return error.TestNothingPlayed;
    const second = playedBy(&system, strong) orelse return error.TestNothingPlayed;
    // Half (its file) times three (what it plays) times two (that file).
    try testing.expectApproxEqAbs(@as(f32, 3), first.scale(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 12), second.scale(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 2), first.rate(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), second.rate(), 1e-5);
    // Its colour is the one of the file it came from, set or not; a number is
    // turned up by as much.
    const green = &first.definition().emitters[0];
    for (green.color.sample(0), [4]f32{ 0, 1, 0, 1 }) |lane, wanted| try testing.expectApproxEqAbs(wanted, lane, 1e-4);
    try testing.expectEqual(@as(f32, 1), green.glow);
    const blue = &second.definition().emitters[0];
    for (blue.color.sample(0), [4]f32{ 0, 0, 1, 1 }) |lane, wanted| try testing.expectApproxEqAbs(wanted, lane, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 3), blue.glow, 1e-5);
    // Slowed down later, all of it is.
    try system.set(strong, "speed", .{ .number = 0.25 });
    system.tick(&.{}, tick_seconds);
    system.tick(&.{}, tick_seconds);
    try testing.expectApproxEqAbs(@as(f32, 0.5), second.rate(), 1e-5);
}

test "effects: what a script is told is the same whether particles play something or not" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    var plain = System.init(testing.allocator, "");
    defer plain.deinit();
    try put(&system, "thud", thud);
    try put(&system, "stone", stone);
    try put(&plain, "stone",
        \\{"length": 0.1, "emitters": [{"name": "stone", "burst": 1, "life": 1.2, "offset": [0, 1, 0], "gravity": 1, "collide": "ground", "bounce": 0.5}]}
    );
    const Told = struct {
        fn started(ctx: *anyopaque, _: *const Instance) void {
            const count: *u32 = @ptrCast(@alignCast(ctx));
            count.* += 1;
        }
    };
    var told: [2]u32 = @splat(0);
    var last: [2]?Handle = @splat(null);
    var most: u32 = 0;
    for (0..240) |frame| {
        for ([_]*System{ &system, &plain }, &told, &last) |one, *count, *handle| {
            one.enter(frame, false);
            if (frame % 20 == 0) handle.* = one.play(&.{ .name = "stone" });
            one.tick(&.{ .ctx = count, .started = Told.started }, tick_seconds);
        }
        try testing.expectEqual(last[1], last[0]);
        try testing.expectEqual(plain.playing(last[1].?), system.playing(last[0].?));
        try testing.expectEqual(plain.count(), system.count());
        most = @max(most, countPlayed(&system));
    }
    try testing.expect(most > 0);
    try testing.expectEqual(told[1], told[0]);
}

test "effects: moved by hand while the level is built, what its particles played moves along" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "thud",
        \\{"length": 5, "emitters": [{"name": "dust", "rate": 5, "life": 0.5}]}
    );
    try put(&system, "hail",
        \\{"length": 1, "loop": true, "emitters": [{"name": "hail", "burst": 1, "life": 0.1, "plays": {"effect": "thud", "on": "death"}}]}
    );
    const Hand = struct {
        fn place(ctx: *anyopaque, _: u32, _: []const u8, _: u64) ?instance_mod.Place {
            const at: *const f32 = @ptrCast(@alignCast(ctx));
            return .{ .position = .{ at.*, 0, 0 } };
        }
    };
    var at: f32 = 0;
    const hooks: system_mod.Hooks = .{ .ctx = &at, .place = Hand.place };
    const hail = system.play(&.{ .name = "hail", .entity = 1, .from = 2.5 }).?;
    system.settle(&hooks);
    try testing.expectEqual(@as(u32, 3), countPlayed(&system));
    for (1..60) |step| {
        at = @floatFromInt(step);
        system.settle(&hooks);
        try testing.expectEqual(@as(u32, 3), countPlayed(&system));
        try testing.expect(system.instances.items.len <= 8);
    }
    for (system.instances.items) |instance| if (!instance.over) try testing.expectApproxEqAbs(@as(f32, 59), instance.place.position[0], 0.001);
    try testing.expect(system.playing(hail));
}
