//! A character two machines see (`jolt_told.zig`): one of them decides what it
//! does, the other hears of it some ticks later and fills in the rest. Measured
//! on the drawn skeleton of both (`ragdoll_fixture.zig`). Over a real match:
//! `net/ragdoll_sync_tests.zig`.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const body_pose = @import("../animation/body_pose.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const body_plan = @import("body_plan.zig");
const fixture = @import("ragdoll_fixture.zig");
const jolt_skeletons = @import("jolt_skeletons.zig");
const ragdoll_control = @import("ragdoll_control.zig");

const Stage = fixture.Stage;
const Who = fixture.Who;
const Ragdoll = components.Ragdoll;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Two machines: what the first does is told to the second `late` ticks after.
const Pair = struct {
    const late = 8;
    const Word = struct { ragdoll: Ragdoll, hero: components.Transform, clip_time: f32 };

    host: *Stage,
    client: *Stage,
    words: [late + 1]Word = undefined,
    /// Where the first machine drew its joints as it said each.
    drawn: [late + 1][body_plan.max_parts]math.Vec = undefined,
    said: usize = 0,
    /// The second plays this character itself, and is ahead of what it hears.
    own: bool = false,
    /// Nothing arrives.
    silent: bool = false,
    /// A script of the first asks every tick that it gets up.
    asks: bool = false,

    fn init(who: Who) !Pair {
        const host = try Stage.init(who);
        errdefer host.deinit();
        return .{ .host = host, .client = try Stage.init(who) };
    }

    fn deinit(self: *Pair) void {
        self.host.deinit();
        self.client.deinit();
    }

    fn tick(self: *Pair) !void {
        self.host.tick();
        if (self.asks) self.host.ragdoll().rise();
        const joints = try self.jointsOf(self.host);
        self.drawn[self.said % self.drawn.len] = joints;
        const hero = self.host.world.getComponent(self.host.hero, components.Transform).?.*;
        self.words[self.said % self.words.len] = .{ .ragdoll = self.host.ragdoll().*, .hero = hero, .clip_time = self.host.clips().time };
        self.said += 1;
        if (self.said > late and !self.silent) try self.tell(&self.words[(self.said - 1 - late) % self.words.len]);
        self.client.tick();
    }

    fn tell(self: *Pair, word: *const Word) !void {
        const client = self.client;
        const ahead: f32 = if (self.own) @as(f32, late) * fixture.step_seconds else 0;
        components.ragdoll_mod.listen(&client.world, client.model);
        const told = client.ragdoll();
        const before = .{ told.told, told.told_pushes };
        told.* = word.ragdoll;
        told.told, told.told_pushes = before;
        client.clips().time = word.clip_time;
        try client.world.setComponent(client.hero, components.Transform, word.hero);
        try components.ragdoll_mod.heard(&client.world, client.model, ahead);
    }

    /// Where a machine draws each part's joint.
    fn jointsOf(self: *Pair, stage: *Stage) ![body_plan.max_parts]math.Vec {
        const plan = &self.host.library.body(self.host.who.file(), "").?.plan;
        const matrices = try stage.drawn();
        var out: [body_plan.max_parts]math.Vec = @splat(math.vec3_zero);
        for (plan.list(), 0..) |*part, index| out[index] = limb_ik.positionOf(matrices[part.bone]);
        return out;
    }

    /// Step `at` is over on both: how each one's joints went.
    fn look(self: *Pair, goings: *[2]fixture.Going, at: u64) !void {
        for (goings, [_]*Stage{ self.host, self.client }) |*going, stage| {
            const joints = try self.jointsOf(stage);
            going.step(at, joints[0..self.host.library.body(self.host.who.file(), "").?.plan.count]);
        }
    }

    /// How far the joint that is farthest off is drawn from where the first
    /// machine drew it when it told what the second knows by now, metres.
    fn apart(self: *Pair) !f32 {
        const there = &self.drawn[(self.said - 1 - @min(late, self.said - 1)) % self.drawn.len];
        const here = try self.jointsOf(self.client);
        var most: f32 = 0;
        for (here, there) |own, other| most = @max(most, math.length3(own - other)[0]);
        return most;
    }
};

test "one that falls on another machine falls here, lies as it lies there and gets up with it" {
    for (Who.all) |who| {
        var pair = try Pair.init(who);
        defer pair.deinit();
        pair.host.ragdoll().get_up_after = 1.5;
        for (0..30) |_| try pair.tick();
        pair.host.ragdoll().fall();
        _ = try pair.host.moved();
        _ = try pair.client.moved();
        var fastest = [2]f32{ 0, 0 };
        var lies: f32 = -1;
        var falls: f32 = 0;
        var bodies: usize = 0;
        var still: usize = 0;
        var up = [2]?usize{ null, null };
        var which: Stage.Moved = .{};
        for (0..700) |index| {
            try pair.tick();
            fastest[0] = @max(fastest[0], (try pair.host.moved()).distance);
            const moved = try pair.client.moved();
            errdefer std.debug.print("\n{s}: {s} goes {d:.3} m in step {d}, {s} there and {s} here\n", .{ @tagName(who), moved.joint, moved.distance, index, @tagName(pair.host.ragdoll().state), @tagName(pair.client.record().mode) });
            fastest[1] = @max(fastest[1], moved.distance);
            try expect(moved.distance < 0.15);
            if (moved.distance == fastest[1]) which = .{ .distance = @floatFromInt(index), .joint = moved.joint };
            if (pair.client.ragdoll().state == .limp) {
                bodies = @max(bodies, pair.client.jolt().skeletons.body_count);
                const apart = try pair.apart();
                falls = @max(falls, apart);
                if (pair.client.ragdoll().settled) {
                    still += 1;
                    lies = apart;
                }
            }
            for (&up, [_]*Stage{ pair.host, pair.client }) |*at, stage| {
                const stands = stage.ragdoll().state == .animated and stage.record().mode == .animated;
                if (at.* == null and still > 0 and stands) at.* = index;
            }
            if (up[1] != null) break;
        }
        std.debug.print("\n[told] {s}: at most {d:.3} m off as it falls, lies {d:.4} m off, fastest joint {s} {d:.3} m a step (step {d}; {d:.3} there), up {d} steps later", .{ @tagName(who), falls, lies, which.joint, fastest[1], which.distance, fastest[0], up[1].? - up[0].? });
        try expectEqual(@as(usize, pair.host.library.body(who.file(), "").?.plan.count), bodies);
        try expect(lies >= 0 and lies < 0.004);
        try expect(fastest[1] < fastest[0] * 1.5 + 0.01);
        try expect(up[1].? - up[0].? <= Pair.late + 2);
        try expectEqual(@as(usize, 0), pair.client.jolt().skeletons.body_count);
        try expect(pair.client.world.getComponent(pair.client.model, body_pose.BodyPose) == null);
    }
    std.debug.print("\n", .{});
}

test "one with no room to get up lies still on the other machine too" {
    for ([_]bool{ false, true }) |asks| {
        var pair = try Pair.init(.climber);
        defer pair.deinit();
        for (0..30) |_| try pair.tick();
        pair.host.ragdoll().fall();
        for (0..300) |_| {
            try pair.tick();
            if (pair.client.ragdoll().settled) break;
        } else return error.NeverSettled;
        const lay = pair.host.ragdoll().position;
        for ([_]*Stage{ pair.host, pair.client }) |stage| _ = try stage.addBlock(math.vec3(lay[0], 1.15, lay[2]), math.vec3(4, 0.1, 4));
        for (0..30) |_| try pair.tick();
        if (asks) pair.asks = true else pair.host.ragdoll().get_up_after = 0.2;
        _ = try pair.client.moved();
        var fastest: Stage.Moved = .{};
        for (0..120) |index| {
            try pair.tick();
            const moved = try pair.client.moved();
            if (moved.distance > fastest.distance) fastest = moved;
            errdefer std.debug.print("\n[no room] asked {}, step {d}: {t} there and {t} here, {s} goes {d:.4} m\n", .{ asks, index, pair.host.record().mode, pair.client.record().mode, moved.joint, moved.distance });
            try expectEqual(jolt_skeletons.Mode.limp, pair.client.record().mode);
            try expect(moved.distance < 0.001);
        }
        // And with the lid gone it gets up on both.
        std.debug.print("\n[no room] asked {}: at most {d:.4} m a step on the other machine", .{ asks, fastest.distance });
    }
    std.debug.print("\n", .{});
}

test "words that are lost are caught up with, and a player's own rises with the host's" {
    for ([_]bool{ false, true }) |own| {
        var pair = try Pair.init(.climber);
        defer pair.deinit();
        pair.own = own;
        pair.host.ragdoll().get_up_after = 1.5;
        for (0..30) |_| try pair.tick();
        pair.host.ragdoll().fall();
        _ = try pair.host.moved();
        _ = try pair.client.moved();
        var fastest = [2]f32{ 0, 0 };
        var lies: f32 = -1;
        var up = [2]?usize{ null, null };
        for (0..700) |index| {
            // Half a second of the fall, and the start of the rise, never arrive.
            pair.silent = (index >= 20 and index < 50) or (pair.host.ragdoll().state == .getting_up and pair.host.ragdoll().time < 0.3);
            try pair.tick();
            fastest[0] = @max(fastest[0], (try pair.host.moved()).distance);
            fastest[1] = @max(fastest[1], (try pair.client.moved()).distance);
            if (pair.host.ragdoll().state == .limp and pair.host.ragdoll().settled) lies = try pair.apart();
            for (&up, [_]*Stage{ pair.host, pair.client }) |*at, stage| {
                const stands = stage.ragdoll().state == .animated and stage.record().mode == .animated;
                if (at.* == null and index > 100 and stands) at.* = index;
            }
            if (up[0] != null and up[1] != null) break;
        }
        const later = @as(i64, @intCast(up[1].?)) - @as(i64, @intCast(up[0].?));
        std.debug.print("\n[told] with words lost{s}: lies {d:.4} m off, fastest joint {d:.3} m a step ({d:.3} there), up {d} steps later", .{ if (own) ", its own" else "", lies, fastest[1], fastest[0], later });
        try expect(lies >= 0 and lies < 0.004);
        try expect(fastest[1] < fastest[0] * 2 + 0.01);
        const latest: i64 = if (own) 2 else Pair.late + 2;
        try expect(later >= -2 and later <= latest);
    }
    std.debug.print("\n", .{});
}

// A script of the host fells it after the step: what is sent of that tick says
// that it is limp, and not where. A lost packet makes that the last word for a
// while.
test "one told to fall before its body is anywhere waits for word of that" {
    var pair = try Pair.init(.climber);
    defer pair.deinit();
    for ([_]*Stage{ pair.host, pair.client }) |stage| {
        const hero = stage.world.getComponentMut(stage.hero, components.Transform).?;
        hero.position += math.vec3(30, 0, 12);
    }
    for (0..30) |_| try pair.tick();
    pair.host.ragdoll().fall();
    const nowhere = Ragdoll{ .state = .limp };
    for (0..Pair.late - 4) |_| try pair.tick();
    _ = try pair.client.moved();
    var fastest: f32 = 0;
    for (0..40) |index| {
        pair.silent = index < 4;
        const hero = pair.host.world.getComponent(pair.host.hero, components.Transform).?.*;
        if (pair.silent) try pair.tell(&.{ .ragdoll = nowhere, .hero = hero, .clip_time = pair.client.clips().time });
        try pair.tick();
        fastest = @max(fastest, (try pair.client.moved()).distance);
    }
    std.debug.print("\n[told] told to fall and not where: {d:.3} m a step at most\n", .{fastest});
    try expectEqual(components.ragdoll_mod.State.limp, pair.client.ragdoll().state);
    try expect(try pair.apart() < 0.35);
    try expect(fastest < 0.12);
}

test "a way up that is longer here than there is over soon after it, without a jump" {
    var pair = try Pair.init(.fox);
    defer pair.deinit();
    pair.host.ragdoll().get_up_after = 0.5;
    for (0..30) |_| try pair.tick();
    pair.host.ragdoll().fall();
    _ = try pair.host.moved();
    _ = try pair.client.moved();
    var fastest = [2]f32{ 0, 0 };
    var rises = false;
    var told: ?usize = null;
    var over: ?usize = null;
    for (0..700) |index| {
        try pair.tick();
        const there = (try pair.host.moved()).distance;
        const here = (try pair.client.moved()).distance;
        const record = pair.client.record();
        // As if a leg went the other way round here.
        if (!rises and record.mode == .rising) {
            rises = true;
            record.clip_seconds += 0.6;
        }
        if (pair.host.ragdoll().state == .getting_up) fastest[0] = @max(fastest[0], there);
        if (rises) fastest[1] = @max(fastest[1], here);
        if (rises and told == null and pair.client.ragdoll().state == .animated) told = index;
        if (told != null and record.mode == .animated) {
            over = index;
            break;
        }
    }
    std.debug.print("\n[told] a way up longer by 0.6 s: over {d} steps after the word, fastest joint {d:.3} m a step ({d:.3} there)\n", .{ over.? - told.?, fastest[1], fastest[0] });
    try expect(over.? - told.? > 5 and over.? - told.? <= 17);
    try expect(fastest[1] < fastest[0] * 1.5 + 0.01);
}

test "one first heard of when it lies, or gets up, is there at once and tells no fall" {
    for ([_]components.ragdoll_mod.State{ .limp, .getting_up }) |state| {
        var pair = try Pair.init(.climber);
        defer pair.deinit();
        pair.silent = true;
        pair.host.ragdoll().get_up_after = 1.5;
        pair.host.ragdoll().fall();
        for (0..600) |_| {
            try pair.tick();
            const ragdoll = pair.host.ragdoll();
            if (state == .limp and ragdoll.settled) break;
            if (state == .getting_up and ragdoll.state == state and ragdoll.time > 0.4) break;
        }
        for (0..Pair.late) |_| try pair.tick();
        pair.silent = false;
        try pair.tick();
        // The word is some ticks old; a body at rest is where it was.
        try expectEqual(state, pair.client.ragdoll().state);
        const first = try pair.apart();
        _ = try pair.client.moved();
        var fastest: f32 = 0;
        for (0..30) |_| {
            try pair.tick();
            fastest = @max(fastest, (try pair.client.moved()).distance);
        }
        std.debug.print("\n[told] first heard of as {s}: {d:.4} m from where it is there, then {d:.3} m a step at most", .{ @tagName(state), first, fastest });
        if (state == .limp) try expect(first < 0.004);
        const bound: f32 = if (state == .limp) 0.002 else 0.08;
        try expect(fastest < bound);
        try expect(pair.client.ragdoll().told == .stands or pair.client.ragdoll().told == .lies or state == .getting_up);
    }
    std.debug.print("\n", .{});
}

test "nothing this machine does moves one another machine decides for" {
    var pair = try Pair.init(.climber);
    defer pair.deinit();
    for (0..30) |_| try pair.tick();
    const client = pair.client;
    const character = ragdoll_control.of(&client.world, &client.library, client.hero).?;
    const push = ragdoll_control.Push{ .impulse = math.vec3(0, 0, character.body.mass * 6), .part = 1 };
    try expect(!ragdoll_control.fall(&client.world, client.simulation, &character, push));
    try expect(!ragdoll_control.push(&client.world, client.simulation, &character, push));
    for (0..10) |_| try pair.tick();
    try expectEqual(components.ragdoll_mod.State.animated, client.ragdoll().state);
    try expect(try pair.apart() < 0.004);
    // It lies: no push made here moves it, and it doesn't get up when told here.
    pair.host.ragdoll().fall();
    for (0..400) |_| try pair.tick();
    try expect(client.ragdoll().settled);
    try expect(!ragdoll_control.push(&client.world, client.simulation, &character, push));
    try expect(!ragdoll_control.getUp(&client.world, &character));
    try expect(client.simulation.pushPart(client.hero, 1, push.impulse, null));
    for (0..20) |_| try pair.tick();
    try expectEqual(components.ragdoll_mod.State.limp, client.ragdoll().state);
    try expect(try pair.apart() < 0.004);
}

test "one falls on without a jump when another machine starts to say how, and when none does any more" {
    for (Who.all) |who| {
        var pair = try Pair.init(who);
        defer pair.deinit();
        for (0..30) |_| try pair.tick();
        // It falls here by itself, a little after the other did.
        pair.silent = true;
        pair.client.world.removeComponent(pair.client.model, components.ragdoll_mod.Led);
        pair.host.ragdoll().fall();
        for (0..Pair.late) |_| try pair.tick();
        pair.client.ragdoll().fall();
        _ = try pair.client.moved();
        var jumps = [3]f32{ 0, 0, 0 };
        for (0..260) |step| {
            const now: usize = if (step < 20) 0 else if (step < 40) 1 else 2;
            if (step == 20) pair.silent = false;
            if (step == 40) {
                pair.silent = true;
                pair.client.world.removeComponent(pair.client.model, components.ragdoll_mod.Led);
            }
            try pair.tick();
            jumps[now] = @max(jumps[now], (try pair.client.moved()).distance);
        }
        const ragdoll = pair.client.ragdoll();
        errdefer std.debug.print("\n{s}: {any} at {any}\n", .{ @tagName(who), ragdoll.settled, ragdoll.position });
        std.debug.print("\n[told] {s} falls {d:.3} m a step at most by itself, {d:.3} once it is told, {d:.3} once it no longer is", .{ @tagName(who), jumps[0], jumps[1], jumps[2] });
        try expect(jumps[1] < 0.09);
        try expect(jumps[2] < 0.09);
        // It lies on the floor by itself, and gets up when it is told to here.
        try expect(ragdoll.settled);
        try expect(ragdoll.position[1] < 0.5);
        ragdoll.rise();
        for (0..240) |_| pair.client.tick();
        try expectEqual(components.RagdollState.animated, pair.client.ragdoll().state);
    }
    std.debug.print("\n", .{});
}

// It never fell by itself here, so nothing had asked how it stands: it lay for
// good. And the way up went back to where the host's last word had it, or was
// cut off where that word was that it stands. It is told of once all the same.
test "one that fell as it was told gets up by itself when nobody tells it any more" {
    const When = enum { in_the_air, as_it_lies, as_it_gets_up, as_the_other_stands };
    for (Who.all) |who| for (std.enums.values(When)) |when| {
        errdefer std.debug.print("\n{t}, left {t}\n", .{ who, when });
        var pair = try Pair.init(who);
        defer pair.deinit();
        const client = pair.client;
        // A player's own is ahead of what it is told.
        pair.own = when == .as_it_gets_up;
        for ([_]*Stage{ pair.host, client }) |stage| stage.ragdoll().get_up_after = 0.5;
        for (0..30) |_| try pair.tick();
        const character = ragdoll_control.of(&pair.host.world, &pair.host.library, pair.host.hero).?;
        try expect(ragdoll_control.fall(&pair.host.world, pair.host.simulation, &character, .{ .impulse = math.vec3(0.6, 0.4, 2) * math.splat3(character.body.mass), .part = 1 }));
        var bus = event_bus.Bus.init(std.testing.allocator);
        defer bus.deinit();
        var registry = ComponentRegistry.init(std.testing.allocator);
        defer registry.deinit();
        var context = components.reactions.Context{ .world = &client.world, .registry = &registry, .bus = &bus };
        var ups: usize = 0;
        var stood: usize = 0;
        var goings: [2]fixture.Going = @splat(.{});
        var rises: usize = 0;
        for (0..1500) |step| {
            const record = client.record();
            rises += @intFromBool(record.mode == .rising);
            // Its way up is a longer one here.
            if (when == .as_the_other_stands and rises == 1) record.clip_seconds += 0.6;
            const leaves = switch (when) {
                .in_the_air => step == 20,
                // It gets up when it has lain still for half a second.
                .as_it_lies => pair.host.record().still > 0.3,
                .as_it_gets_up => rises == 12,
                .as_the_other_stands => record.mode == .rising and client.ragdoll().state == .animated,
            };
            if (leaves and !pair.silent) {
                pair.silent = true;
                components.ragdoll_mod.leaveAll(&client.world);
                // How smoothly it went while it was told is for the tests above.
                goings[1].jump = 0;
            }
            try pair.tick();
            try pair.look(&goings, step);
            bus.beginFrame();
            components.ragdoll_mod.tick(&context, fixture.step_seconds);
            for (bus.events()) |event| ups += @intFromBool(std.mem.eql(u8, event.topic(), components.ragdoll_mod.up_event));
            // A jump into its clips shows two steps later (`Going`).
            stood += @intFromBool(pair.silent and rises > 0 and client.record().mode == .animated);
            if (stood == 4) break;
        } else return error.NeverStood;
        try expect(pair.silent);
        try expectEqual(1, ups);
        try expectEqual(components.ragdoll_mod.State.animated, client.ragdoll().state);
        std.debug.print("[told] {t}, left {t}: a joint jumps {d:.3} m at most from there on (step {d})\n", .{ who, when, goings[1].jump, goings[1].jump_at });
        try expect(goings[1].jump < 0.04);
    };
}

// Here the limbs may still be on their way to where the host has them when it
// gets up, and then its way up is a longer one: it was cut off when the host's
// was over.
test "however it falls and gets up, no joint of it jumps on the other machine" {
    const parts = [_][]const u8{ "left arm", "chest", "right leg", "head", "right arm" };
    for (Who.all) |who| {
        var pair = try Pair.init(who);
        defer pair.deinit();
        pair.host.ragdoll().get_up_after = 0.5;
        var goings: [2]fixture.Going = @splat(.{});
        for (0..8) |round| {
            for (0..30) |index| {
                try pair.tick();
                try pair.look(&goings, 1000 * round + index);
            }
            const character = ragdoll_control.of(&pair.host.world, &pair.host.library, pair.host.hero).?;
            const angle = 2.4 * @as(f32, @floatFromInt(round));
            const speed = 2.2 + 0.6 * @as(f32, @floatFromInt(round % 3));
            const way = math.vec3(@sin(angle), 0.2, @cos(angle));
            const part = character.partNamed(parts[round % parts.len]) orelse 0;
            try expect(ragdoll_control.fall(&pair.host.world, pair.host.simulation, &character, .{ .impulse = way * math.splat3(speed * character.body.mass), .part = part }));
            var lay = false;
            for (0..700) |index| {
                try pair.tick();
                try pair.look(&goings, 1000 * round + 30 + index);
                if (pair.client.record().mode == .limp) lay = true;
                if (lay and pair.host.record().mode == .animated and pair.client.record().mode == .animated and pair.client.ragdoll().state == .animated) break;
            } else return error.NeverStood;
        }
        std.debug.print("\n[told] {s} falls eight times", .{@tagName(who)});
        for (goings, [_][]const u8{ "there", "here" }) |going, where| {
            std.debug.print(", {s} jumps {d:.3} m {s} (step {d})", .{ fixture.jointNamed(&pair.host.library, who.file(), going.jumper), going.jump, where, going.jump_at });
        }
        try expect(goings[1].jump < 0.04);
    }
    std.debug.print("\n", .{});
}

/// How far a joint the second machine draws is pulled out of the body: from its
/// own pelvis, beside how far it is there, metres.
fn stretch(pair: *Pair) !f32 {
    const there = &pair.drawn[(pair.said - 1 - @min(Pair.late, pair.said - 1)) % pair.drawn.len];
    const here = try pair.jointsOf(pair.client);
    const count = pair.host.library.body(pair.host.who.file(), "").?.plan.count;
    var most: f32 = 0;
    for (here[1..count], there[1..count]) |own, other| most = @max(most, @abs(math.length3(own - here[0])[0] - math.length3(other - there[0])[0]));
    return most;
}

test "one a car or a rocket hits is seen to fly and to lie as it does there" {
    var bent: f32 = 0;
    var behind: f32 = 0;
    var ends: f32 = 0;
    for ([_]Who{ .climber, .fighter }) |who| for ([_]f32{ 400, 1500, 4000 }) |impulse| for ([_][]const u8{ "chest", "Head" }) |part| {
        var pair = try Pair.init(who);
        defer pair.deinit();
        for (0..30) |_| try pair.tick();
        const character = ragdoll_control.of(&pair.host.world, &pair.host.library, pair.host.hero).?;
        const way = math.vec3(0, 0.25, -1) * math.splat3(impulse);
        try expect(ragdoll_control.fall(&pair.host.world, pair.host.simulation, &character, .{ .impulse = way, .part = character.partNamed(part) orelse 0 }));
        var off = [2]f32{ 0, 0 };
        var pelvis: f32 = 0;
        var out: f32 = 0;
        var fastest: f32 = 0;
        var past: u32 = 0;
        var told: u32 = 0;
        for (0..420) |index| {
            try pair.tick();
            fastest = @max(fastest, math.length3(pair.host.record().pelvis_speed)[0]);
            if (pair.client.record().mode != .limp) continue;
            const apart = try pair.apart();
            const here = try pair.jointsOf(pair.client);
            const there = &pair.drawn[(pair.said - 1 - Pair.late) % pair.drawn.len];
            pelvis = @max(pelvis, math.length3(here[0] - there[0])[0]);
            off[@intFromBool(index > 360)] = @max(off[@intFromBool(index > 360)], apart);
            out = @max(out, try stretch(&pair));
            past += @intFromBool(apart > 0.15);
            told += pair.client.ragdoll().joint_count;
        }
        std.debug.print("\n[hit] {t} by {d} kg m/s on the {s}: {d:.0} m/s, settled {}; off by {d:.2} m, its pelvis by {d:.2}, out of shape by {d:.2}, past 15 cm for {d} steps, {d:.2} m at the end; {d} joints told", .{ who, impulse, part, fastest, pair.host.ragdoll().settled, off[0], pelvis, out, past, off[1], told });
        bent = @max(bent, out);
        // It is brought up from where it stood as it was hit.
        behind = @max(behind, pelvis - fastest * fixture.step_seconds);
        ends = @max(ends, off[1]);
    };
    std.debug.print("\n", .{});
    try expect(bent < 0.35);
    try expect(behind < 0.1);
    try expect(ends < 0.25);
}

test "one that was not heard of as it flew is where it is told to be once it is heard of again" {
    var pair = try Pair.init(.climber);
    defer pair.deinit();
    for (0..30) |_| try pair.tick();
    const character = ragdoll_control.of(&pair.host.world, &pair.host.library, pair.host.hero).?;
    try expect(ragdoll_control.fall(&pair.host.world, pair.host.simulation, &character, .{ .impulse = math.vec3(0, 375, -1500), .part = character.partNamed("chest") orelse 0 }));
    for (0..12) |_| try pair.tick();
    // It goes on for 30 m there, and falls where it is here.
    pair.silent = true;
    for (0..60) |_| try pair.tick();
    const lost = try pair.apart();
    pair.silent = false;
    try pair.tick();
    const found = try pair.apart();
    std.debug.print("\n[not heard of] {d:.2} m off after a second, {d:.2} m in the step it is heard of\n", .{ lost, found });
    try expect(lost > 10);
    try expect(found < 1);
}

test "one that falls or lies and is put elsewhere there is put there whole here, in the step it is heard" {
    var stretched: f32 = 0;
    var off: f32 = 0;
    for ([_]Who{ .climber, .fox }) |who| for ([_]usize{ 12, 200 }) |when| for ([_]f32{ 0.5, 5, 400 }) |far| for ([_]bool{ false, true }) |own| {
        errdefer std.debug.print("\n[{t}, own {}, {d} steps into its fall, put {d} m away]\n", .{ who, own, when, far });
        var pair = try Pair.init(who);
        defer pair.deinit();
        pair.own = own;
        for (0..30) |_| try pair.tick();
        pair.host.ragdoll().fall();
        for (0..when) |_| try pair.tick();
        try expectEqual(when == 200, pair.host.ragdoll().settled);
        // As the script call does: the simulation, then the entity.
        const at = pair.host.heroAt();
        const to = math.vec3(at[0] + far, at[1] + 1, at[2]);
        try expect(pair.host.simulation.teleport(pair.host.hero, to, null));
        pair.host.world.getComponentMut(pair.host.hero, components.Transform).?.position = to;
        for (0..Pair.late) |_| try pair.tick();
        var worst = [2]f32{ 0, 0 };
        for (0..100) |_| {
            try pair.tick();
            worst = .{ @max(worst[0], try stretch(&pair)), @max(worst[1], try pair.apart()) };
        }
        try expect(math.length3(pair.host.heroAt() - at)[0] >= far * 0.9);
        std.debug.print("\n[put elsewhere] {t}, own {}, {d} steps in, {d} m: out of shape by {d:.3} m, {d:.3} m off", .{ who, own, when, far, worst[0], worst[1] });
        stretched = @max(stretched, worst[0]);
        off = @max(off, worst[1]);
    };
    std.debug.print("\n", .{});
    try expect(stretched < 0.3);
    try expect(off < 0.5);
}
