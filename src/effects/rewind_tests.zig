//! What a rollback does to effects, on one machine of a match that takes
//! frames back and runs them again as `net/driver.zig` does: a script is told
//! what it was told the first time, nothing is left of a wrong guess, and what
//! goes on is seen and heard going on.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const components = @import("../components/mod.zig");
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const placed = @import("placed.zig");
const rewind = @import("rewind.zig");
const system_mod = @import("system.zig");
const instance_mod = @import("instance.zig");
const format = @import("format.zig");
const sim = @import("sim.zig");
const steady_memory = @import("../util/steady_memory.zig");
const testing = std.testing;
const allocator = testing.allocator;

const World = world_mod.World;
const Entity = world_mod.Entity;
const Effect = components.Effect;
const Transform = components.Transform;
const System = system_mod.System;
const Instance = instance_mod.Instance;
const Handle = system_mod.Handle;
const tick_seconds: f32 = 1.0 / 60.0;

const files = [_][2][]const u8{
    // Goes on, and hums.
    .{
        "smoke",
        \\{"length": 1, "loop": true, "settings": [{"name": "density", "number": 1, "drives": ["smoke.rate"]}],
        \\ "emitters": [{"name": "smoke", "rate": 60, "life": 0.5}], "sounds": [{"name": "hum", "clip": "hum.wav", "loop": true}]}
    },
    // Over after half a second, with a bang.
    .{
        "blast",
        \\{"length": 0.25, "emitters": [{"name": "bits", "burst": 10, "life": 0.25}], "sounds": [{"name": "boom", "clip": "boom.wav"}]}
    },
    .{
        "dust",
        \\{"length": 5, "importance": "low", "lights": [{"name": "light"}]}
    },
    // Run by the processor, with a trail.
    .{
        "chips",
        \\{"length": 1, "emitters": [{"name": "chips", "draw": "trail", "burst": 8, "life": 2, "speed": 3}]}
    },
    // Falls and plays another where it lands.
    .{
        "stone",
        \\{"length": 0.1, "emitters": [{"name": "stone", "burst": 1, "life": 1.2, "offset": [0, 1, 0], "gravity": 1, "collide": "ground", "bounce": 0.5, "plays": {"effect": "blast"}}]}
    },
};

/// One machine of the match: its world, what plays in it, and a save from
/// before each of the last frames.
const Machine = struct {
    world: World,
    system: System,
    frame: u64 = 0,
    memory: Memory = .{},
    saves: [kept_saves]?Save = @splat(null),
    /// The dice of `meddles`.
    seed: u64 = 0,
    /// What each frame's scripts were told, the last time it ran.
    answers: [512]u64 = @splat(0),
    // What was heard and told: nobody can take that back.
    bangs: u32 = 0,
    hums: u32 = 0,
    humming: i32 = 0,
    told: u32 = 0,

    const kept_saves = 40;

    /// What the game's scripts remember, put back with the world.
    const Memory = struct {
        entity: Entity = 0,
        handle: Handle = 0,
        handles: [6]Handle = @splat(0),
        entities: [4]?Entity = @splat(null),
    };

    const Save = struct {
        frame: u64,
        world: WorldSnapshot,
        effects: rewind.Saved,
        memory: Memory,

        fn deinit(self: *Save) void {
            self.world.deinit(allocator);
            self.effects.deinit(allocator);
        }
    };

    /// What the game does in a frame (`Machine.frame`).
    const Script = *const fn (machine: *Machine) anyerror!void;

    fn init() !*Machine {
        return initWith(allocator);
    }

    /// `own` gives the effects their memory.
    fn initWith(own: std.mem.Allocator) !*Machine {
        const self = try allocator.create(Machine);
        self.* = .{ .world = .init(allocator), .system = .init(own, "") };
        errdefer self.deinit();
        for (files) |file| {
            var why: format.Diag = .{};
            _ = try self.system.library.put(file[0], file[1], &why);
        }
        return self;
    }

    fn deinit(self: *Machine) void {
        for (&self.saves) |*slot| if (slot.*) |*save| save.deinit();
        self.system.deinit();
        self.world.deinit();
        allocator.destroy(self);
    }

    fn hooks(self: *Machine) system_mod.Hooks {
        return .{ .ctx = self, .place = placeOf, .sound = hear, .sound_stop = hush, .started = tell };
    }

    fn placeOf(ctx: *anyopaque, entity: u32, _: []const u8, since: u64) ?system_mod.Place {
        const self: *Machine = @ptrCast(@alignCast(ctx));
        if (!self.world.isAlive(entity) or self.world.bornAfter(entity, since)) return null;
        const position = world_matrices.positionOf(&self.world, entity);
        return .{ .position = .{ position[0], position[1], position[2] } };
    }

    fn hear(ctx: *anyopaque, call: *const system_mod.SoundCall) ?u32 {
        const self: *Machine = @ptrCast(@alignCast(ctx));
        if (call.loop) {
            self.hums += 1;
            self.humming += 1;
        } else self.bangs += 1;
        return self.hums + self.bangs;
    }

    fn hush(ctx: *anyopaque, _: u32) void {
        const self: *Machine = @ptrCast(@alignCast(ctx));
        self.humming -= 1;
    }

    fn tell(ctx: *anyopaque, _: *const Instance) void {
        const self: *Machine = @ptrCast(@alignCast(ctx));
        self.told += 1;
    }

    fn play(self: *Machine, name: []const u8, entity: ?Entity) ?Handle {
        return self.system.play(&.{ .name = name, .entity = entity, .since = self.world.write_revision });
    }

    /// An entity with the effect `name` on it.
    fn make(self: *Machine, name: []const u8) !Entity {
        const entity = try self.world.createNamedEntity(name);
        try self.world.setComponent(entity, Transform, .{});
        if (name.len == 0) return entity;
        var effect: Effect = .{};
        effect.setEffect(name);
        try self.world.setComponent(entity, Effect, effect);
        return entity;
    }

    fn placeOfOwn(self: *Machine) f32 {
        return self.world.getComponent(self.memory.entity, Transform).?.position[0];
    }

    /// Remember what there is before the next frame.
    fn keep(self: *Machine) !void {
        const slot = &self.saves[@intCast(self.frame % kept_saves)];
        if (slot.*) |*old| old.deinit();
        slot.* = null;
        var world = try WorldSnapshot.capture(allocator, &self.world);
        errdefer world.deinit(allocator);
        const playing = try rewind.save(&self.system, &self.world, allocator);
        slot.* = .{ .frame = self.frame, .world = world, .effects = playing, .memory = self.memory };
    }

    /// One frame; `runs_again` is one that a rollback takes anew.
    fn runOne(self: *Machine, runs_again: bool, script: Script) !void {
        try self.keep();
        self.system.enter(self.frame, runs_again);
        try script(self);
        placed.begin(&self.world);
        placed.sync(&self.system, &self.world, false);
        self.system.tick(&self.hooks(), tick_seconds);
        placed.advance(&self.system, &self.world, tick_seconds);
        self.frame += 1;
    }

    /// The next `count` frames, as `script` plays them.
    fn run(self: *Machine, count: usize, script: Script) !void {
        for (0..count) |_| try self.runOne(false, script);
    }

    /// An input came late: the last `count` frames once more, as `script`
    /// plays them now.
    fn again(self: *Machine, count: usize, script: Script) !void {
        const now = self.frame;
        const save = &self.saves[@intCast((now - count) % kept_saves)].?;
        try testing.expectEqual(now - count, save.frame);
        try save.world.restore(&self.world);
        try rewind.restore(&self.system, &save.effects, &self.world);
        self.memory = save.memory;
        self.frame = save.frame;
        while (self.frame < now) try self.runOne(true, script);
    }

    /// How many are seen: not over, and none that a particle plays.
    fn seen(self: *const Machine) u32 {
        return self.system.count();
    }
};

fn idles(_: *Machine) anyerror!void {}

test "effects: in a match, nothing is left of what only a wrong guess started or stopped" {
    const game = struct {
        fn holds(machine: *Machine) anyerror!void {
            if (machine.frame == 2) machine.memory.handle = machine.play("smoke", null).?;
        }
        fn guessesOneMore(machine: *Machine) anyerror!void {
            try holds(machine);
            if (machine.frame == 8) _ = machine.play("smoke", null).?;
        }
        fn guessesAnEnd(machine: *Machine) anyerror!void {
            try holds(machine);
            if (machine.frame == 8) _ = machine.system.stop(machine.memory.handle, .now);
        }
    };
    for ([_]Machine.Script{ game.guessesOneMore, game.guessesAnEnd }) |guess| {
        const machine = try Machine.init();
        defer machine.deinit();
        try machine.run(6, game.holds);
        try machine.run(4, guess);
        try machine.again(3, game.holds);
        // Two inputs that come late, one after the other: a picture between
        // two ticks, a match that waits. No new frame in between.
        try machine.again(4, guess);
        try machine.again(3, game.holds);
        try machine.run(1, game.holds);
        try testing.expect(machine.system.playing(machine.memory.handle));
        try testing.expectEqual(@as(u32, 1), machine.seen());
        // And one that reaches back to after it: the end stays taken back.
        try machine.again(1, game.holds);
        try machine.run(80, game.holds);
        try testing.expect(machine.system.playing(machine.memory.handle));
        try testing.expectEqual(@as(u32, 1), machine.seen());
        try testing.expectEqual(@as(i32, 1), machine.humming);
    }
}

test "effects: the last frame run again and again starts its effect once" {
    const casts = struct {
        fn cast(machine: *Machine) anyerror!void {
            if (machine.frame == 9) machine.memory.handle = machine.play("blast", null).?;
        }
    }.cast;
    const machine = try Machine.init();
    defer machine.deinit();
    try machine.run(10, casts);
    const handle = machine.memory.handle;
    const seed = machine.system.find(handle).?.seed;
    for (0..20) |_| try machine.again(1, casts);
    try machine.run(5, casts);
    try testing.expectEqual(@as(u32, 1), machine.seen());
    try testing.expectEqual(@as(u32, 1), machine.told);
    try testing.expectEqual(@as(u32, 1), machine.bangs);
    try testing.expectEqual(handle, machine.memory.handle);
    try testing.expectEqual(seed, machine.system.find(handle).?.seed);
    try testing.expectEqual(@as(u32, 6), machine.system.find(handle).?.steps);
}

test "effects: another one in a frame that runs again is as old as if it had been there all along" {
    const game = struct {
        fn hits(machine: *Machine) anyerror!void {
            if (machine.frame == 7) machine.memory.handle = machine.play("blast", null).?;
        }
        fn misses(machine: *Machine) anyerror!void {
            if (machine.frame == 8) machine.memory.handle = machine.play("dust", null).?;
        }
    };
    const machine = try Machine.init();
    defer machine.deinit();
    try machine.run(11, game.hits);
    const guessed = machine.memory.handle;
    try machine.again(5, game.misses);
    try machine.run(1, game.misses);
    try testing.expect(!machine.system.playing(guessed));
    try testing.expect(machine.system.playing(machine.memory.handle));
    try testing.expectEqual(@as(u32, 1), machine.seen());
    try testing.expectEqual(@as(u32, 4), machine.system.find(machine.memory.handle).?.steps);
}

test "effects: a script is told in a frame that runs again what it was told the first time, also of one that has ended since" {
    const game = struct {
        fn asks(machine: *Machine) anyerror!void {
            if (machine.frame == 2) machine.memory.handle = machine.play("blast", null).?;
            machine.answers[@intCast(machine.frame)] = @as(u64, machine.system.count()) * 2 + @intFromBool(machine.system.playing(machine.memory.handle));
        }
    };
    const machine = try Machine.init();
    defer machine.deinit();
    while (machine.frame < 4 or machine.system.playing(machine.memory.handle)) try machine.run(1, game.asks);
    // It is over: another player's input reaches back to while it played.
    try machine.run(3, game.asks);
    const first = machine.answers;
    try testing.expectEqual(@as(u64, 3), first[@intCast(machine.frame - 7)]);
    try testing.expectEqual(@as(u64, 0), first[@intCast(machine.frame - 1)]);
    machine.answers = @splat(99);
    try machine.again(8, game.asks);
    const from: usize = @intCast(machine.frame - 8);
    try testing.expectEqualSlices(u64, first[from..@intCast(machine.frame)], machine.answers[from..@intCast(machine.frame)]);
}

test "effects: one on an entity that a wrong guess destroyed goes on with it" {
    const game = struct {
        fn walks(machine: *Machine) anyerror!void {
            if (machine.frame == 0) {
                machine.memory.entity = try machine.make("smoke");
                machine.memory.handle = machine.play("dust", machine.memory.entity).?;
            }
            const at = machine.world.getComponentMut(machine.memory.entity, Transform) orelse return;
            at.position[0] += 0.1;
        }
        fn dies(machine: *Machine) anyerror!void {
            if (machine.frame != 8) return walks(machine);
            machine.world.destroyEntity(machine.memory.entity);
            // Somebody else has its id now.
            _ = try machine.make("");
        }
    };
    const machine = try Machine.init();
    defer machine.deinit();
    try machine.run(7, game.walks);
    try machine.run(4, game.dies);
    try testing.expect(machine.system.findOwned(machine.memory.entity) == null);
    try machine.again(4, game.walks);
    try machine.run(30, game.walks);
    const stands = machine.placeOfOwn();
    const own = machine.system.findOwned(machine.memory.entity) orelse return error.TestNothingBurns;
    const scripted = machine.system.find(machine.memory.handle) orelse return error.TestNothingPlays;
    try testing.expect(machine.system.playing(machine.memory.handle));
    try testing.expectEqual(stands, own.place.position[0]);
    try testing.expectEqual(stands, scripted.place.position[0]);
    try testing.expectEqual(@as(u32, 2), machine.seen());
    // It never went out: it was told, and it hums, once.
    try testing.expectEqual(@as(u32, 2), machine.told);
    try testing.expectEqual(@as(i32, 1), machine.humming);
}

test "effects: two that start in one frame are each on the entity they were started on, whoever's input comes late" {
    const game = struct {
        fn castsOf(machine: *Machine, first: usize) anyerror!void {
            if (machine.frame == 0) for (machine.memory.entities[0..2], [2]f32{ 1, 50 }) |*player, stands| {
                player.* = try machine.make("");
                machine.world.getComponentMut(player.*.?, Transform).?.position[0] = stands;
            };
            if (machine.frame == 3) for (first..2) |player| {
                machine.memory.handles[player] = machine.play("smoke", machine.memory.entities[player]).?;
            };
        }
        fn guess(machine: *Machine) anyerror!void {
            try castsOf(machine, 1);
        }
        fn truth(machine: *Machine) anyerror!void {
            try castsOf(machine, 0);
        }
    };
    const machine = try Machine.init();
    defer machine.deinit();
    try machine.run(6, game.guess);
    const seen_as = machine.system.find(machine.memory.handles[1]).?.seen_as;
    try machine.again(3, game.truth);
    try machine.run(6, game.truth);
    const first = machine.system.find(machine.memory.handles[0]).?;
    const second = machine.system.find(machine.memory.handles[1]).?;
    try testing.expectEqual(@as(f32, 1), first.place.position[0]);
    try testing.expectEqual(@as(f32, 50), second.place.position[0]);
    // The one that burned already goes on where it burned, under another name.
    try testing.expectEqual(seen_as, second.seen_as);
    try testing.expect(first.seen_as != seen_as);
    try testing.expectEqual(@as(u32, 2), machine.told);
    try testing.expectEqual(@as(i32, 2), machine.humming);
}

test "effects: the blast on an entity that is made in a frame that runs again is one blast, heard once" {
    const throws = struct {
        fn throw(machine: *Machine) anyerror!void {
            if (machine.frame == 3) machine.memory.entity = try machine.make("blast");
        }
    }.throw;
    const machine = try Machine.init();
    defer machine.deinit();
    try machine.run(5, throws);
    // Inputs that come late, each for frame 3.
    for (2..7) |back| {
        try machine.again(back, throws);
        try machine.run(1, throws);
    }
    try testing.expectEqual(@as(u32, 1), machine.seen());
    try testing.expectEqual(@as(u32, 1), machine.told);
    try testing.expectEqual(@as(u32, 1), machine.bangs);
    try testing.expectEqual(@as(u32, 7), machine.system.findOwned(machine.memory.entity).?.steps);
}

test "effects: what a script puts on an entity it has just made stays on it when that frame runs again" {
    const throws = struct {
        fn throw(machine: *Machine) anyerror!void {
            if (machine.frame < 3) return;
            if (machine.frame == 3) {
                machine.memory.entity = try machine.make("");
                machine.memory.handle = machine.play("smoke", machine.memory.entity).?;
            }
            machine.world.getComponentMut(machine.memory.entity, Transform).?.position[0] += 1;
        }
    }.throw;
    const machine = try Machine.init();
    defer machine.deinit();
    try machine.run(6, throws);
    for (0..3) |_| {
        try machine.again(3, throws);
        try machine.run(1, throws);
        try machine.again(4, throws);
        try machine.run(10, throws);
        try testing.expect(machine.system.playing(machine.memory.handle));
        try testing.expectEqual(machine.placeOfOwn(), machine.system.find(machine.memory.handle).?.place.position[0]);
        try testing.expectEqual(@as(u32, 1), machine.seen());
    }
}

test "effects: a blast that only a wrong guess set off is gone, and one that only a late input sets off is heard" {
    const game = struct {
        fn waits(machine: *Machine) anyerror!void {
            if (machine.frame > 0) return;
            machine.memory.entity = try machine.make("blast");
            machine.world.getComponentMut(machine.memory.entity, Effect).?.playing = false;
        }
        fn goesOff(machine: *Machine) anyerror!void {
            try waits(machine);
            if (machine.frame == 3) machine.world.getComponentMut(machine.memory.entity, Effect).?.restart();
        }
    };
    const guessed = try Machine.init();
    defer guessed.deinit();
    try guessed.run(6, game.goesOff);
    try testing.expectEqual(@as(u32, 1), guessed.seen());
    try guessed.again(3, game.waits);
    try guessed.run(1, game.waits);
    try testing.expectEqual(@as(u32, 0), guessed.seen());

    const late = try Machine.init();
    defer late.deinit();
    try late.run(11, game.waits);
    try late.again(8, game.goesOff);
    try late.run(1, game.goesOff);
    try testing.expectEqual(@as(u32, 1), late.seen());
    try testing.expectEqual(@as(u32, 1), late.bangs);
    // As old as on the machine whose player set it off.
    try testing.expectEqual(@as(u32, 9), late.system.findOwned(late.memory.entity).?.steps);
    try late.run(30, game.goesOff);
    try testing.expectEqual(@as(u32, 1), late.bangs);
    try testing.expectEqual(@as(u32, 1), late.told);
}

test "effects: a sound that goes on goes on through a rollback, and ends with what never was" {
    const hums = struct {
        fn hum(machine: *Machine) anyerror!void {
            if (machine.frame == 4) _ = machine.play("smoke", null).?;
        }
    }.hum;
    const machine = try Machine.init();
    defer machine.deinit();
    try machine.run(6, hums);
    for (0..4) |_| {
        try machine.again(3, hums);
        try machine.again(2, hums);
        try machine.run(1, hums);
        try machine.again(machine.frame - 3, hums);
    }
    try testing.expectEqual(@as(u32, 1), machine.hums);
    try testing.expectEqual(@as(i32, 1), machine.humming);
    try machine.again(machine.frame - 3, idles);
    try machine.run(1, idles);
    try testing.expectEqual(@as(i32, 0), machine.humming);
    try testing.expectEqual(@as(u32, 0), machine.seen());
}

test "effects: a hum that only a wrong guess had stopped is there again with the next frame" {
    const scripts = struct {
        fn hum(machine: *Machine) anyerror!void {
            if (machine.frame == 4) machine.memory.handle = machine.play("smoke", null).?;
        }
        fn stops(machine: *Machine) anyerror!void {
            try hum(machine);
            if (machine.frame == 10) _ = machine.system.stop(machine.memory.handle, .let_go);
        }
    };
    const machine = try Machine.init();
    defer machine.deinit();
    try machine.run(13, scripts.stops);
    try testing.expectEqual(@as(i32, 0), machine.humming);
    try machine.again(5, scripts.hum);
    try machine.run(1, scripts.hum);
    try testing.expectEqual(@as(i32, 1), machine.humming);
    // Once, and not at every frame.
    try machine.run(8, scripts.hum);
    try testing.expectEqual(@as(u32, 2), machine.hums);
}

test "effects: the particles of one that a rollback starts again go on, and those of one it brings back are there again" {
    const game = struct {
        fn throwsAt(machine: *Machine, frame: u64, stands: f32) anyerror!void {
            if (machine.frame != frame) return;
            machine.memory.handle = machine.system.play(&.{ .name = "chips", .place = .{ .position = .{ stands, 0, 0 } } }).?;
        }
        fn throws(machine: *Machine) anyerror!void {
            try throwsAt(machine, 5, 0);
        }
        fn throwsElsewhere(machine: *Machine) anyerror!void {
            try throwsAt(machine, 5, 0.5);
        }
        fn ends(machine: *Machine) anyerror!void {
            try throws(machine);
            if (machine.frame == 45) _ = machine.system.stop(machine.memory.handle, .now);
        }
    };
    const machine = try Machine.init();
    defer machine.deinit();
    try machine.run(12, game.throws);
    var instance = machine.system.find(machine.memory.handle).?;
    machine.system.catchUp(instance, &.{});
    const held = instance.emitters[0].particles.ptr;
    try machine.again(8, game.throws);
    try machine.run(1, game.throws);
    instance = machine.system.find(machine.memory.handle).?;
    try testing.expectEqual(held, instance.emitters[0].particles.ptr);
    // Seven steps were made when somebody last looked, and one is new.
    try testing.expectEqual(@as(u32, 7), instance.simulated);
    // Half a metre further is not where they are: made from the record.
    try machine.again(8, game.throwsElsewhere);
    try machine.run(1, game.throwsElsewhere);
    instance = machine.system.find(machine.memory.handle).?;
    try testing.expectEqual(@as(u32, 0), instance.simulated);
    machine.system.catchUp(instance, &.{});
    var middle: f32 = 0;
    for (instance.emitters[0].particles) |*particle| middle += particle.position[0] / 8;
    try testing.expectApproxEqAbs(@as(f32, 0.5), middle, 0.3);
    // Gone for a while, so its memory was given back; it was never stopped
    // after all.
    try machine.run(38, game.ends);
    instance = machine.system.find(machine.memory.handle).?;
    try testing.expect(instance.over);
    try testing.expectEqual(@as(usize, 0), instance.emitters[0].particles.len);
    try machine.again(8, game.throws);
    try machine.run(1, game.throws);
    instance = machine.system.find(machine.memory.handle).?;
    try testing.expect(!instance.over);
    machine.system.catchUp(instance, &.{});
    try testing.expectEqual(@as(usize, 8), sim.countAlive(instance.emitters[0].particles));
}

/// The one a particle of `parent` plays; null when none does.
fn playedBy(system: *const System, parent: Handle) ?*Instance {
    const name = (system.find(parent) orelse return null).seen_as;
    for (system.instances.items) |instance| {
        const cause = instance.cause orelse continue;
        if (!instance.over and cause.effect == name) return instance;
    }
    return null;
}

test "effects: a start that a rollback takes back takes with it what its particles played" {
    const game = struct {
        fn one(machine: *Machine) anyerror!void {
            if (machine.frame == 1) machine.memory.handles[0] = machine.play("stone", null).?;
        }
        fn two(machine: *Machine) anyerror!void {
            try one(machine);
            if (machine.frame == 2) machine.memory.handles[1] = machine.play("stone", null).?;
        }
    };
    const machine = try Machine.init();
    defer machine.deinit();
    try machine.run(32, game.two);
    const guessed = machine.memory.handles[1];
    const before = (playedBy(&machine.system, machine.memory.handles[0]) orelse return error.TestNothingPlayed).steps;
    try testing.expect(playedBy(&machine.system, guessed) != null);
    try testing.expectEqual(@as(u32, 2), machine.bangs);
    try machine.again(30, game.one);
    try machine.run(1, game.one);
    // The other is the one it was, a tick further, heard once, and alone.
    try testing.expectEqual(before + 1, playedBy(&machine.system, machine.memory.handles[0]).?.steps);
    var played: u32 = 0;
    for (machine.system.instances.items) |instance| played += @intFromBool(instance.cause != null and !instance.over);
    try testing.expectEqual(@as(u32, 1), played);
    try testing.expectEqual(@as(u32, 2), machine.bangs);
}

/// Everything a script can do to effects and ask of them, by the dice of the
/// frame and `Machine.seed`.
fn meddles(machine: *Machine) anyerror!void {
    const system = &machine.system;
    const memory = &machine.memory;
    var dice = std.Random.DefaultPrng.init(machine.seed *% 1_000_003 +% machine.frame);
    const random = dice.random();
    var told = std.hash.Wyhash.init(0);
    for (0..random.uintLessThan(usize, 4)) |_| {
        const handle = &memory.handles[random.uintLessThan(usize, memory.handles.len)];
        const body = &memory.entities[random.uintLessThan(usize, memory.entities.len)];
        const amount = random.float(f32);
        const answer: u64 = switch (random.uintLessThan(u32, 11)) {
            0, 1, 2 => started: {
                const name = files[random.uintLessThan(usize, files.len)][0];
                handle.* = machine.play(name, if (amount < 0.5) body.* else null) orelse 0;
                break :started handle.*;
            },
            3 => @intFromBool(system.stop(handle.*, if (amount < 0.5) .now else .let_go)),
            4 => if (system.set(handle.*, if (amount < 0.5) "size" else "density", .{ .number = 0.5 + 2 * amount })) 1 else |err| @intFromError(err),
            5 => if (system.set(handle.*, if (amount < 0.5) "speed" else "seed", .{ .number = 1 + @floor(3 * amount) })) 1 else |err| @intFromError(err),
            6 => @intFromBool(system.move(handle.*, .{ .position = .{ amount, 1, 0 } })),
            7 => @intFromBool(system.seek(handle.*, amount)),
            8 => @intFromBool(system.aimAt(handle.*, if (body.*) |entity| .{ .entity = entity } else .none, machine.world.write_revision)),
            9 => born: {
                if (body.*) |entity| {
                    machine.world.destroyEntity(entity);
                    body.* = null;
                } else body.* = try machine.make(files[random.uintLessThan(usize, files.len)][0]);
                break :born 0;
            },
            else => turned: {
                const effect = machine.world.getComponentMut(body.* orelse continue, Effect) orelse continue;
                effect.playing = !effect.playing;
                if (amount < 0.3) effect.restart();
                break :turned @intFromBool(effect.playing);
            },
        };
        told.update(std.mem.asBytes(&answer));
    }
    for (memory.entities, 0..) |body, number| {
        const at = machine.world.getComponentMut(body orelse continue, Transform) orelse continue;
        at.position[0] += 0.02 * @as(f32, @floatFromInt(number + 1));
    }
    for (memory.handles) |handle| told.update(&.{@intFromBool(system.playing(handle))});
    told.update(std.mem.asBytes(&system.count()));
    machine.answers[@intCast(machine.frame)] = told.final();
}

/// What a game could ask about or see of `instance`, one number.
fn stateOf(instance: *const Instance) u64 {
    var out = std.hash.Wyhash.init(if (instance.owner == null) instance.handle else 0);
    inline for (.{ "seed", "size", "speed", "steps", "owed", "lingered", "place", "aim", "start", "frame", "marked" }) |name| {
        out.update(std.mem.asBytes(&@field(instance, name)));
    }
    inline for (.{ "stopped", "owner" }) |name| {
        const value: u64 = @field(instance, name) orelse std.math.maxInt(u64);
        out.update(std.mem.asBytes(&value));
    }
    out.update(&.{ @intFromBool(instance.cut), @intFromBool(instance.over) });
    out.update(instance.variant.name());
    for (instance.emitters[0..instance.variant.compiled.emitters.len]) |*state| out.update(std.mem.asBytes(&state.birth.serial));
    return out.final();
}

test "effects: a machine that rolls back all the time is told the same as one that never does" {
    const frames = 480;
    var rollbacks: u32 = 0;
    for (1..5) |round| {
        const straight = try Machine.init();
        defer straight.deinit();
        const guessing = try Machine.init();
        defer guessing.deinit();
        // So few that they are always in each other's way.
        for ([_]*Machine{ straight, guessing }) |machine| {
            machine.seed = round;
            machine.system.limit = 5;
        }
        try straight.run(frames, meddles);
        var dice = std.Random.DefaultPrng.init(round);
        const random = dice.random();
        while (guessing.frame < frames) {
            // The others' inputs are late: some frames are guesses.
            const count = @min(1 + random.uintLessThan(usize, 7), frames - guessing.frame);
            guessing.seed = 100 + random.uintLessThan(u64, 1000);
            try guessing.run(count, meddles);
            // A part of them comes, and it is another guess; then the rest.
            if (random.boolean()) {
                guessing.seed += 1;
                try guessing.again(1 + random.uintLessThan(usize, count), meddles);
                rollbacks += 1;
            }
            guessing.seed = round;
            try guessing.again(count, meddles);
            rollbacks += 1;
        }
        for (straight.answers[0..frames], guessing.answers[0..frames], 0..) |right, given, frame| {
            errdefer std.debug.print("\nround {d}: in frame {d} the script is told something else\n", .{ round, frame });
            try testing.expectEqual(right, given);
        }
        // A new frame, so that what is seen has caught up as well.
        for ([_]*Machine{ straight, guessing }) |machine| try machine.run(1, idles);
        var states: [2]std.ArrayList(u64) = @splat(.empty);
        defer for (&states) |*list| list.deinit(allocator);
        for ([_]*Machine{ straight, guessing }, &states) |machine, *list| {
            for (machine.system.instances.items) |instance| if (instance.cause == null) try list.append(allocator, stateOf(instance));
        }
        try testing.expectEqualSlices(u64, states[0].items, states[1].items);
        // When all of it is over, nothing hums on.
        for ([_]*Machine{ straight, guessing }) |machine| {
            for (machine.memory.handles) |handle| _ = machine.system.stop(handle, .let_go);
            for (machine.memory.entities) |body| if (body) |entity| machine.world.destroyEntity(entity);
            for (machine.system.instances.items) |instance| machine.system.stopInstance(instance, .let_go);
            try machine.run(400, idles);
            try testing.expectEqual(@as(u32, 0), machine.seen());
            try testing.expectEqual(@as(i32, 0), machine.humming);
            try testing.expectEqual(@as(usize, 0), machine.system.aside.items.len);
        }
    }
    try testing.expect(rollbacks > 300);
}

test "effects: a rollback that finds no memory leaves the rest of the game alone" {
    const plays = struct {
        fn play(machine: *Machine) anyerror!void {
            if (machine.frame % 4 == 0) machine.memory.handle = machine.play(files[@intCast(machine.frame / 4 % files.len)][0], null) orelse 0;
            if (machine.frame % 9 == 0) _ = machine.system.stop(machine.memory.handle, .now);
        }
    }.play;
    // However many allocations go well before the first that does not.
    var fails: usize = 0;
    var refused: usize = 0;
    var index: usize = 0;
    while (true) : (index += 1 + index / 16) {
        var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = index });
        const machine = Machine.initWith(failing.allocator()) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer machine.deinit();
        for (0..12) |_| {
            try machine.run(4, plays);
            machine.again(3, plays) catch |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                refused += 1;
                break;
            };
        }
        if (!failing.has_induced_failure) break;
        fails += 1;
    }
    // In a frame as well as in a rollback.
    try testing.expect(fails > 10);
    try testing.expect(refused > 0);
}
