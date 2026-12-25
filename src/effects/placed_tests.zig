//! `Effect` components and what plays because of them.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const components = @import("../components/mod.zig");
const placed = @import("placed.zig");
const system_mod = @import("system.zig");
const format = @import("format.zig");
const testing = std.testing;

const World = world_mod.World;
const Effect = components.Effect;
const System = system_mod.System;
const tick_seconds: f32 = 1.0 / 60.0;

/// A world and what plays in it, ticked as the session ticks them.
const Rig = struct {
    world: World,
    system: System,
    /// Sounds that were asked for, and starts told in the event trace.
    heard: u32 = 0,
    told: u32 = 0,

    fn init() !*Rig {
        const self = try testing.allocator.create(Rig);
        self.* = .{ .world = .init(testing.allocator), .system = .init(testing.allocator, "") };
        errdefer self.deinit();
        var why: format.Diag = .{};
        _ = try self.system.library.put("torch",
            \\{"length": 1, "loop": true,
            \\ "settings": [{"name": "strength", "number": 2, "drives": ["flames.rate"]}, {"name": "color", "color": "#ff8000", "drives": ["flames.color"]}, {"name": "tall", "number": 1, "drives": ["flames.life"]}],
            \\ "emitters": [{"name": "flames", "rate": 20, "life": 1, "color": "#ff8000"}]}
        , &why);
        _ = try self.system.library.put("bang",
            \\{"length": 0.5, "emitters": [{"name": "bits", "burst": 10, "life": 0.5}], "sounds": [{"name": "boom", "clip": "boom.wav"}]}
        , &why);
        return self;
    }

    fn deinit(self: *Rig) void {
        self.system.deinit();
        self.world.deinit();
        testing.allocator.destroy(self);
    }

    fn add(self: *Rig, name: []const u8) !world_mod.Entity {
        const entity = try self.world.createNamedEntity(name);
        try self.world.setComponent(entity, components.Transform, .{});
        var effect: Effect = .{};
        effect.setEffect(name);
        try self.world.setComponent(entity, Effect, effect);
        return entity;
    }

    fn hooks(self: *Rig) system_mod.Hooks {
        return .{ .ctx = self, .place = placeOf, .sound = hear, .started = tell };
    }

    fn hear(ctx: *anyopaque, _: *const system_mod.SoundCall) ?u32 {
        const self: *Rig = @ptrCast(@alignCast(ctx));
        self.heard += 1;
        return self.heard;
    }

    fn tell(ctx: *anyopaque, _: *const system_mod.Instance) void {
        const self: *Rig = @ptrCast(@alignCast(ctx));
        self.told += 1;
    }

    fn placeOf(ctx: *anyopaque, entity: u32, _: []const u8, since: u64) ?system_mod.Place {
        const self: *Rig = @ptrCast(@alignCast(ctx));
        if (!self.world.isAlive(entity) or self.world.bornAfter(entity, since)) return null;
        const position = world_matrices.positionOf(&self.world, entity);
        return .{ .position = .{ position[0], position[1], position[2] } };
    }

    fn tick(self: *Rig, times: u32) void {
        const own_hooks = self.hooks();
        for (0..times) |_| {
            placed.begin(&self.world);
            placed.sync(&self.system, &self.world, false);
            self.system.tick(&own_hooks, tick_seconds);
            placed.advance(&self.system, &self.world, tick_seconds);
        }
    }

    fn effectOf(self: *Rig, entity: world_mod.Entity) *Effect {
        return self.world.getComponentMut(entity, Effect).?;
    }

    /// What the host of an online game says of `entity`'s effect, written as
    /// `net/replication.zig` writes it; no `age` is one it does not send.
    fn hostSays(self: *Rig, entity: world_mod.Entity, playing: bool, starts: u8, age: ?f32) void {
        const effect = self.effectOf(entity);
        effect.playing = playing;
        effect.starts = starts;
        if (age) |seconds| effect.age = seconds;
        placed.tell(&self.world, entity, age != null);
    }
};

test "effects: an Effect plays while it says so and fades when it no longer does" {
    const rig = try Rig.init();
    defer rig.deinit();
    const entity = try rig.add("torch");
    rig.world.getComponentMut(entity, components.Transform).?.position = .{ 4, 0, 0, 1 };
    rig.tick(30);
    const instance = rig.system.findOwned(entity).?;
    try testing.expectEqual(@as(u32, 30), instance.steps);
    try testing.expectEqual(@as(f32, 4), instance.place.position[0]);
    rig.world.getComponentMut(entity, Effect).?.playing = false;
    rig.tick(1);
    try testing.expect(rig.system.findOwned(entity) == null);
    try testing.expectEqual(@as(u32, 1), rig.system.count());
    rig.tick(80);
    try testing.expectEqual(@as(u32, 0), rig.system.count());
    rig.world.getComponentMut(entity, Effect).?.playing = true;
    rig.tick(1);
    try testing.expectEqual(@as(u32, 1), rig.system.count());
    // Without its entity, and then without anything.
    _ = rig.world.destroyEntity(entity);
    rig.tick(1);
    try testing.expect(rig.system.findOwned(entity) == null);
    // The id is handed straight back: another entity, another effect.
    const other = try rig.add("bang");
    try testing.expectEqual(entity, other);
    rig.tick(1);
    try testing.expectEqualStrings("bang", rig.system.findOwned(other).?.variant.name());
}

test "effects: one that ends by itself turns its component off, and on again plays it again" {
    const rig = try Rig.init();
    defer rig.deinit();
    const entity = try rig.add("bang");
    rig.tick(31);
    const effect = rig.world.getComponentMut(entity, Effect).?;
    try testing.expect(effect.playing);
    try testing.expectApproxEqAbs(@as(f32, 31.0 / 60.0), effect.age, 1e-4);
    rig.tick(40);
    try testing.expect(!rig.world.getComponent(entity, Effect).?.playing);
    try testing.expectEqual(@as(f32, 0), rig.world.getComponent(entity, Effect).?.age);
    rig.world.getComponentMut(entity, Effect).?.restart();
    rig.tick(2);
    try testing.expectEqual(@as(u32, 2), rig.system.findOwned(entity).?.steps);
    // A looping one has no age: nothing about it changes from tick to tick.
    const torch = try rig.add("torch");
    rig.tick(10);
    try testing.expectEqual(@as(f32, 0), rig.world.getComponent(torch, Effect).?.age);
}

test "effects: one that is found half over starts half over" {
    const rig = try Rig.init();
    defer rig.deinit();
    const entity = try rig.add("bang");
    rig.world.getComponentMut(entity, Effect).?.age = 0.4;
    rig.tick(1);
    // Under way for 0.4 s and one tick, whether a save or a late player found it.
    try testing.expectApproxEqAbs(@as(f32, 0.42), rig.system.findOwned(entity).?.time(), 0.02);
    try testing.expectEqual(@as(u32, 0), rig.heard);
    // Written by a script: a jump, forwards and back.
    for ([_]f32{ 0.8, 0.3 }) |age| {
        rig.effectOf(entity).age = age;
        rig.tick(1);
        try testing.expectApproxEqAbs(age + 0.02, rig.system.findOwned(entity).?.time(), 0.02);
    }
    try testing.expectEqual(@as(u32, 1), rig.system.count());
    // To where it has only just begun: that is another bang.
    rig.effectOf(entity).age = 0.1;
    rig.tick(1);
    try testing.expectApproxEqAbs(@as(f32, 0.12), rig.system.findOwned(entity).?.time(), 0.02);
    try testing.expectEqual(@as(u32, 1), rig.heard);
}

test "effects: one learned of a moment late is heard, and is as old as it is" {
    // Two frames, and as many as a rollback reaches back.
    for ([_]u32{ 2, 8 }) |late| {
        const rig = try Rig.init();
        defer rig.deinit();
        const entity = try rig.add("bang");
        rig.effectOf(entity).age = @as(f32, @floatFromInt(late)) * tick_seconds;
        rig.tick(1);
        try testing.expectEqual(late + 1, rig.system.findOwned(entity).?.steps);
        rig.tick(100);
        try testing.expectEqual(@as(u32, 1), rig.heard);
        try testing.expectEqual(@as(u32, 1), rig.told);
    }
}

test "effects: one that is turned off halfway and on again plays from its beginning" {
    const rig = try Rig.init();
    defer rig.deinit();
    const entity = try rig.add("bang");
    rig.tick(20);
    rig.effectOf(entity).playing = false;
    rig.tick(5);
    try testing.expectEqual(@as(f32, 0), rig.effectOf(entity).age);
    rig.effectOf(entity).playing = true;
    rig.tick(1);
    try testing.expectEqual(@as(u32, 1), rig.system.findOwned(entity).?.steps);
    try testing.expectEqual(@as(u32, 2), rig.heard);
}

test "effects: what plays once on an entity begins once, however long it is and whatever it plays itself" {
    const rig = try Rig.init();
    defer rig.deinit();
    var why: format.Diag = .{};
    for (1..31) |tenths| {
        var name_buffer: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "long{d}", .{tenths});
        var text_buffer: [160]u8 = undefined;
        const text = try std.fmt.bufPrint(&text_buffer, "{{\"length\": {d:.1}, \"warm\": {d:.2}, \"emitters\": [{{\"name\": \"bits\", \"burst\": 1, \"life\": 0.05}}]}}", .{ @as(f64, @floatFromInt(tenths)) / 10, @as(f64, @floatFromInt(tenths % 3)) / 20 });
        _ = try rig.system.library.put(name, text, &why);
        const before = rig.told;
        const entity = try rig.add(name);
        // On for as many ticks as its file is long, and not one more: that
        // many sixtieths added up in an f32 are a hair more or less.
        var ticks: u32 = 0;
        while (rig.effectOf(entity).playing and ticks < 300) : (ticks += 1) rig.tick(1);
        rig.tick(20);
        const entry = rig.system.library.get(name).?;
        errdefer std.debug.print("\n{s} is on for {d} ticks and begins {d} times\n", .{ text, ticks, rig.told - before });
        try testing.expectEqual(@as(u32, @intFromFloat(@round((entry.lasts.? - entry.definition.warm) * 60))), ticks);
        try testing.expect(!rig.effectOf(entity).playing);
        try testing.expectEqual(before + 1, rig.told);
        rig.world.destroyEntity(entity);
    }
    // The ready one that falls out of the sky and explodes.
    _ = try rig.add("meteor");
    var most: u32 = 0;
    for (0..300) |_| {
        rig.tick(1);
        var now: u32 = 0;
        for (rig.system.instances.items) |instance| now += @intFromBool(!instance.over and std.mem.eql(u8, instance.variant.name(), "explosion"));
        most = @max(most, now);
    }
    try testing.expectEqual(@as(u32, 1), most);
}

test "effects: a component counts its starts, and the last one finishes while the next begins, with other dice" {
    const rig = try Rig.init();
    defer rig.deinit();
    const other = try Rig.init();
    defer other.deinit();
    const entity = try rig.add("bang");
    try testing.expectEqual(entity, try other.add("bang"));
    for ([_]*Rig{ rig, other }) |one| one.tick(10);
    const first = rig.system.findOwned(entity).?.seed;
    try testing.expectEqual(first, other.system.findOwned(entity).?.seed);
    try testing.expectEqual(@as(u8, 1), rig.effectOf(entity).starts);
    // Hit again, what `restart` and a script do.
    for ([_]*Rig{ rig, other }) |one| {
        one.effectOf(entity).restart();
        one.tick(10);
    }
    const second = rig.system.findOwned(entity).?;
    try testing.expectEqual(@as(u32, 10), second.steps);
    try testing.expect(second.seed != first);
    try testing.expectEqual(second.seed, other.system.findOwned(entity).?.seed);
    try testing.expectEqual(@as(u8, 2), rig.effectOf(entity).starts);
    try testing.expectEqual(@as(u32, 2), rig.system.count());
    try testing.expectEqual(@as(u32, 2), rig.heard);
    // Another effect and other dice are starts as well; a change of its looks
    // is none.
    rig.effectOf(entity).setEffect("torch");
    rig.tick(1);
    rig.effectOf(entity).seed = 7;
    rig.tick(1);
    rig.effectOf(entity).size = 2;
    rig.effectOf(entity).color = .{ 0, 0, 1, 1 };
    rig.tick(1);
    try testing.expectEqual(@as(u8, 4), rig.effectOf(entity).starts);
    // Round after 255.
    rig.effectOf(entity).starts = 255;
    rig.effectOf(entity).setEffect("bang");
    rig.tick(1);
    try testing.expectEqual(@as(u8, 0), rig.effectOf(entity).starts);
    try testing.expectEqual(@as(u32, 1), rig.system.findOwned(entity).?.steps);
}

test "effects: online, each start the host tells of is shown once and to its end" {
    const rig = try Rig.init();
    defer rig.deinit();
    const door = try rig.add("bang");
    // It was hit four times before this player came.
    rig.hostSays(door, false, 4, null);
    rig.tick(5);
    try testing.expectEqual(@as(u32, 0), rig.heard);
    rig.hostSays(door, true, 5, null);
    rig.tick(10);
    try testing.expectEqual(@as(u32, 10), rig.system.findOwned(door).?.steps);
    // The host's mark lies there for longer than this one plays: it is not
    // begun again, and nobody here turns the component off.
    rig.tick(150);
    try testing.expectEqual(@as(u32, 0), rig.system.count());
    try testing.expectEqual(@as(u32, 1), rig.heard);
    try testing.expect(rig.effectOf(door).playing);
    // Hit again while it never went off, and once more before that is over.
    rig.hostSays(door, true, 6, null);
    rig.tick(10);
    rig.hostSays(door, true, 7, null);
    rig.tick(10);
    try testing.expectEqual(@as(u32, 3), rig.heard);
    try testing.expectEqual(@as(u32, 2), rig.system.count());
    rig.tick(100);
    // One that came and went between two messages.
    rig.hostSays(door, false, 8, null);
    rig.tick(50);
    try testing.expectEqual(@as(u32, 4), rig.heard);
    try testing.expectEqual(@as(u32, 1), rig.system.count());
    rig.tick(20);
    try testing.expectEqual(@as(u32, 0), rig.system.count());
    try testing.expectEqual(@as(u32, 4), rig.told);
}

test "effects: online, a blast an action began here at once is not seen again when the host tells of it" {
    // While it plays, and when it is over by then.
    for ([_]u32{ 10, 80 }) |before| {
        const rig = try Rig.init();
        defer rig.deinit();
        const blast = try rig.add("bang");
        rig.tick(before);
        try testing.expectEqual(@as(u32, 1), rig.heard);
        rig.hostSays(blast, true, rig.effectOf(blast).starts, null);
        rig.tick(5);
        errdefer std.debug.print("told after {d} ticks: heard {d} times\n", .{ before, rig.heard });
        try testing.expectEqual(@as(u32, 1), rig.heard);
        try testing.expectEqual(@as(u32, if (before == 10) 1 else 0), rig.system.count());
    }
}

test "effects: online, one the host stops halfway stops here, and one that is nearly over ends by itself" {
    const rig = try Rig.init();
    defer rig.deinit();
    const door = try rig.add("bang");
    for ([_]u32{ 10, 50 }) |lived| {
        rig.hostSays(door, true, @intCast(lived), null);
        rig.tick(lived);
        const instance = rig.system.findOwned(door).?;
        rig.hostSays(door, false, @intCast(lived), null);
        rig.tick(1);
        try testing.expectEqual(lived == 10, instance.stopped != null);
        try testing.expect(!instance.over);
        rig.tick(70);
        try testing.expectEqual(@as(u32, 0), rig.system.count());
    }
    try testing.expectEqual(@as(u32, 2), rig.heard);
}

test "effects: online, who comes in late finds a blast half over, and what burns here already burns on" {
    const rig = try Rig.init();
    defer rig.deinit();
    const barrel = try rig.add("bang");
    const torch = try rig.add("torch");
    rig.effectOf(barrel).playing = false;
    rig.tick(30);
    const burning = rig.system.findOwned(torch).?;
    rig.hostSays(barrel, true, 3, 0.5);
    rig.hostSays(torch, true, 9, 0);
    rig.tick(1);
    try testing.expectEqual(@as(u32, 31), rig.system.findOwned(barrel).?.steps);
    try testing.expectEqual(@as(u32, 0), rig.heard);
    try testing.expectEqual(burning, rig.system.findOwned(torch).?);
    try testing.expectEqual(@as(u32, 31), burning.steps);
    // Lit again by the host.
    rig.hostSays(torch, true, 10, 0);
    rig.tick(1);
    try testing.expectEqual(@as(u32, 1), rig.system.findOwned(torch).?.steps);
    try testing.expect(burning.stopped != null);
}

test "effects: online, when the match is over the game on this machine has its effects back" {
    const rig = try Rig.init();
    defer rig.deinit();
    const barrel = try rig.add("bang");
    const torch = try rig.add("torch");
    rig.hostSays(barrel, true, 3, null);
    rig.hostSays(torch, true, 3, null);
    rig.tick(20);
    // Nobody but the host decides.
    rig.effectOf(torch).playing = false;
    rig.tick(1);
    try testing.expect(rig.system.findOwned(torch) != null);
    rig.effectOf(torch).playing = true;
    const playing = [2]*system_mod.Instance{ rig.system.findOwned(barrel).?, rig.system.findOwned(torch).? };
    placed.forgetHost(&rig.system, &rig.world);
    rig.tick(1);
    try testing.expectEqual(playing[0], rig.system.findOwned(barrel).?);
    try testing.expectEqual(playing[1], rig.system.findOwned(torch).?);
    try testing.expectEqual(@as(u32, 22), playing[0].steps);
    try testing.expectApproxEqAbs(@as(f32, 22.0 / 60.0), rig.effectOf(barrel).age, 1e-3);
    rig.effectOf(torch).playing = false;
    rig.tick(1);
    try testing.expect(rig.system.findOwned(torch) == null);
    rig.tick(50);
    try testing.expect(!rig.effectOf(barrel).playing);
    try testing.expectEqual(@as(u32, 1), rig.heard);
}

test "effects: a component whose numbers are none plays like one that has the usual ones" {
    const bad = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), -1, std.math.floatMax(f32) };
    for (bad) |number| for ([_][]const u8{ "bang", "torch" }) |name| {
        const rig = try Rig.init();
        defer rig.deinit();
        const entity = try rig.add(name);
        const effect = rig.effectOf(entity);
        effect.age = number;
        effect.size = number;
        effect.speed = number;
        effect.strength = number;
        effect.color = @splat(number);
        effect.offset = @splat(number);
        effect.settingRow("tall").?.value = number;
        rig.tick(30);
        for (rig.system.instances.items) |instance| {
            rig.system.catchUp(instance, &.{});
            try testing.expect(std.math.isFinite(instance.size) and std.math.isFinite(instance.speed) and std.math.isFinite(instance.place.position[0]));
        }
        try testing.expect(std.math.isFinite(rig.effectOf(entity).age));
        try testing.expect(rig.system.count() <= 1);
    };
}

test "effects: size, colour, strength and settings reach what plays without starting it again" {
    const rig = try Rig.init();
    defer rig.deinit();
    const entity = try rig.add("torch");
    rig.tick(60);
    const instance = rig.system.findOwned(entity).?;
    try testing.expectEqual(@as(u32, 20), instance.expected(0));
    const effect = rig.world.getComponentMut(entity, Effect).?;
    effect.size = 3;
    effect.strength = 2;
    effect.color = .{ 0, 0, 1, 1 };
    effect.settingRow("tall").?.value = 2;
    effect.settingRow("no such setting").?.value = 2;
    rig.tick(120);
    try testing.expectEqual(instance, rig.system.findOwned(entity).?);
    try testing.expectEqual(@as(u32, 180), instance.steps);
    try testing.expectEqual(@as(f32, 3), instance.size);
    const flames = &instance.definition().emitters[0];
    try testing.expectEqual(@as(f32, 40), flames.rate);
    try testing.expectEqual(@as(f32, 2), flames.life.high);
    try testing.expectApproxEqAbs(@as(f32, 1), flames.color.sample(0)[2], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0), flames.color.sample(0)[0], 1e-3);
    // Another effect is another start.
    rig.world.getComponentMut(entity, Effect).?.setEffect("bang");
    rig.tick(1);
    try testing.expectEqualStrings("bang", rig.system.findOwned(entity).?.variant.name());
}

test "effects: a level that stands still shows what loops and not what plays once" {
    const rig = try Rig.init();
    defer rig.deinit();
    const torch = try rig.add("torch");
    _ = try rig.add("bang");
    const own_hooks = rig.hooks();
    for (0..3) |_| {
        placed.sync(&rig.system, &rig.world, true);
        rig.system.settle(&own_hooks);
    }
    try testing.expectEqual(@as(u32, 1), rig.system.count());
    const instance = rig.system.findOwned(torch).?;
    try testing.expectEqual(@as(u32, 90), instance.steps);
    // Dragged about, it is seen as if it had always stood there.
    rig.world.getComponentMut(torch, components.Transform).?.position = .{ 7, 0, 0, 1 };
    placed.sync(&rig.system, &rig.world, true);
    rig.system.settle(&own_hooks);
    try testing.expectEqual(@as(u32, 90), instance.steps);
    try testing.expectEqual(@as(f32, 7), instance.trackAt(60).place[0]);
}

test "effects: more torches than may play do not take turns" {
    const rig = try Rig.init();
    defer rig.deinit();
    rig.system.limit = 3;
    var torches: [5]world_mod.Entity = undefined;
    for (&torches) |*torch| torch.* = try rig.add("torch");
    rig.tick(5);
    for (torches[0..3]) |torch| try testing.expectEqual(@as(u32, 5), rig.system.findOwned(torch).?.steps);
    for (torches[3..]) |torch| try testing.expect(rig.system.findOwned(torch) == null);
    // When one goes, the next has its room.
    rig.world.getComponentMut(torches[0], Effect).?.playing = false;
    rig.tick(70);
    try testing.expect(rig.system.findOwned(torches[3]) != null);
}

test "effects: what stood still in a level that was built plays anew when the game begins" {
    var rig = try Rig.init();
    defer rig.deinit();
    const torch = try rig.add("torch");
    const bang = try rig.add("bang");
    const hooks = rig.hooks();
    for (0..3) |_| {
        placed.sync(&rig.system, &rig.world, true);
        rig.system.settle(&hooks);
    }
    // The torch burns, one moment of it, without a sound; the bang waits.
    const shown = rig.system.findOwned(torch).?;
    try testing.expectEqual(@as(u32, 90), shown.steps);
    try testing.expect(shown.quiet);
    try testing.expect(rig.system.findOwned(bang) == null);
    rig.tick(1);
    const playing = rig.system.findOwned(torch).?;
    try testing.expectEqual(@as(u32, 1), playing.steps);
    try testing.expect(!playing.quiet);
    try testing.expect(rig.system.findOwned(bang) != null);
    // And back.
    placed.sync(&rig.system, &rig.world, true);
    rig.system.settle(&hooks);
    try testing.expectEqual(@as(u32, 90), rig.system.findOwned(torch).?.steps);
    try testing.expect(rig.system.findOwned(bang) == null);
}
