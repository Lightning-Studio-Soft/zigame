//! **Characters that fall go back with a tick that is taken back** (docs/NETWORKING.md
//! → "Rollback"): their bodies, what rocks or hangs, how long they have lain and
//! the way up. A wrong guess that shot one is as if it never was, and a match on a
//! bad wire ends where one that never guessed does.
const std = @import("std");
const audio = @import("../audio/audio.zig");
const climb = @import("../animation/climb_fixture.zig");
const components = @import("../components/mod.zig");
const effect_ops = @import("../ops/effect_ops.zig");
const effects = @import("../effects/effects.zig");
const input_frame = @import("input_frame.zig");
const math = @import("../math/vec.zig");
const ops_mod = @import("../ops/ops.zig");
const ragdoll_control = @import("../physics/ragdoll_control.zig");
const sim_harness = @import("sim_harness.zig");
const state_snapshot = @import("state_snapshot.zig");
const test_project = @import("state_sync_test_project.zig");

const Entity = @import("../ecs/sparse_set.zig").Entity;
const InputFrame = input_frame.InputFrame;
const Session = ops_mod.Session;
const State = components.ragdoll_mod.State;
const StateSnapshot = state_snapshot.StateSnapshot;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Rocks, shoots and moves the three by the clock, and counts what its rays met.
const by_the_clock =
    \\function on_start(self) self.state.tick, self.state.met = 0, 0 end
    \\function on_update(self, dt)
    \\  local tick = self.state.tick + 1
    \\  self.state.tick = tick
    \\  for index, name in ipairs({ "Victim", "Loose", "Strong" }) do
    \\    local one = zigame.world.find(name)
    \\    zigame.world.find(name .. "Model"):set("Animator", { time = tick * 0.37 % 1 })
    \\    local at = one:get("Transform").position
    \\    local hit = zigame.physics.raycast({ x = at.x + 0.05, y = 1.2, z = 4 }, { x = 0, y = 0, z = -1 }, 12)
    \\    if hit and hit.part then self.state.met = (self.state.met * 31 + hit.part + hit.distance) % 65521 end
    \\    local now = (tick + index * 40) % 400
    \\    if now == 20 then zigame.ragdoll.push(one, { x = 10, y = 0, z = -20 }, "Head") end
    \\    if now == 45 then zigame.ragdoll.fall(one, { x = 25 - index * 20, y = 20, z = -70 }, "LeftUpperArm") end
    \\    if now == 70 then zigame.ragdoll.push(one, { x = 0, y = 60, z = 40 }, "Hips") end
    \\  end
    \\end
;

/// Whoever presses fire shoots their own target in the chest.
const by_the_players =
    \\function on_update(self, dt)
    \\  for slot, name in ipairs({ "Victim", "Loose" }) do
    \\    if zigame.input.player(slot).pressed("fire") then
    \\      local at = zigame.world.find(name):get("Transform").position
    \\      local hit = zigame.physics.raycast({ x = at.x, y = 1.25, z = 4 }, { x = 0, y = 0, z = -1 }, 12)
    \\      if hit and hit.ragdoll then
    \\        zigame.ragdoll.fall(hit.entity, { x = 30 - slot * 20, y = 10, z = -70 }, hit.part, hit.point)
    \\        self.state.shots = (self.state.shots or 0) + 1
    \\      end
    \\    end
    \\  end
    \\end
;

fn body(comptime x: []const u8) []const u8 {
    return "{\"Transform\":{\"position\":[" ++ x ++ ",0.9,-4]},\"CharacterBody\":{\"height\":1.8,\"radius\":0.3}}";
}

fn model(comptime fields: []const u8, comptime beside: []const u8) []const u8 {
    return "{\"Transform\":{\"position\":[0,-0.9,0]},\"MeshRenderer\":{\"mesh\":\"assets/climber.glb\"},\"Animator\":{\"clip\":\"Idle\"}," ++
        "\"Ragdoll\":{\"from_back\":\"Idle\",\"from_front\":\"Idle\",\"get_up_after\":0.8" ++ fields ++ "}" ++ beside ++ "}";
}

const cast = [_]test_project.Extra{
    .{ .name = "Victim", .json = body("-3") },
    .{ .name = "VictimModel", .parent = "Victim", .json = model("", "") },
    .{ .name = "Loose", .json = body("0") },
    .{ .name = "LooseModel", .parent = "Loose", .json = model(",\"loose\":\"LeftUpperArm\"", "") },
    .{ .name = "Strong", .json = body("3") },
    .{ .name = "StrongModel", .parent = "Strong", .json = model("", ",\"ActiveRagdoll\":{}") },
    .{ .name = "Judge", .json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/judge.lua\"}}" },
};

fn createWith(judge: []const u8) !test_project.Created {
    const glb = try climb.climberGlb(allocator);
    defer allocator.free(glb);
    return test_project.createWith(.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .extra = &cast,
        .files = &.{ .{ "assets/climber.glb", glb }, .{ "scripts/judge.lua", judge } },
    });
}

/// The world and the whole of the simulation, in one number.
fn digestOf(session: *Session) !u64 {
    const bytes = try session.physics.?.saveState(allocator);
    defer allocator.free(bytes);
    return std.hash.Wyhash.hash(session.stateDigest(), bytes);
}

fn stateOf(session: *Session, name: []const u8) !components.Ragdoll {
    const entity = session.findEntityByName(name) orelse return error.NoSuchCharacter;
    return session.world.getComponent(entity, components.Ragdoll).?.*;
}

/// A ray nobody in the game asked for, as the editor casts them.
fn lookAt(session: *Session) void {
    _ = session.physics.?.raycastFiltered(math.vec3(-2.95, 1.2, 4), math.vec3(0, 0, -1), 12, .{});
}

test "a guess that rocked, shot and lifted characters is as if it never was, whatever they were doing" {
    var project = try createWith(by_the_clock);
    defer project.deinit();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    try state_snapshot.begin(session);
    var sentence: [state_snapshot.refusal_len]u8 = undefined;
    // For how many steps they stood, lay and got up, and lay still.
    var spent: std.EnumArray(State, u32) = .initFill(0);
    var still: u32 = 0;
    for (0..18) |round| {
        try session.ops().step(23);
        lookAt(session);
        const snapshot = try StateSnapshot.capture(allocator, session);
        defer snapshot.destroy(session);
        try expect(state_snapshot.physicsRefusal(session, &sentence) == null);
        const before = try digestOf(session);
        var first: [45]u64 = undefined;
        for (&first) |*digest| {
            try session.ops().step(1);
            digest.* = try digestOf(session);
            for ([_][]const u8{ "VictimModel", "LooseModel", "StrongModel" }) |name| {
                const ragdoll = try stateOf(session, name);
                spent.getPtr(ragdoll.state).* += 1;
                still += @intFromBool(ragdoll.state == .limp and ragdoll.settled);
            }
        }
        try snapshot.restore(session);
        try expectEqual(before, try digestOf(session));
        for (first, 0..) |digest, tick| {
            try session.ops().step(1);
            errdefer std.debug.print("round {d}, {d} ticks after going back\n", .{ round, tick + 1 });
            try expectEqual(digest, try digestOf(session));
        }
    }
    try std.testing.expectEqual(@as(usize, 0), session.script_errors.items.len);
    // All of it was taken back and done again.
    std.debug.print("\n[taken back] {d} steps on their feet, {d} down, {d} of them still, {d} on the way up\n", .{
        spent.get(.animated), spent.get(.limp), still, spent.get(.getting_up),
    });
    for (std.enums.values(State)) |state| try expect(spent.get(state) > 0);
    try expect(still > 0);
}

/// Walks about, and fires now and then.
const Players = struct {
    falls: [2]u32 = @splat(0),
    was: [2]State = @splat(.animated),

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        var frame = InputFrame{};
        const beat = tick + @as(u64, slot) * 31;
        frame.setButton(&session.input_map, "right", beat / 11 % 3 == 0);
        frame.setButton(&session.input_map, "left", beat / 11 % 3 == 1);
        frame.setButton(&session.input_map, "fire", beat % 230 >= 60 and beat % 230 < 64);
        return frame;
    }
};

test "a rollback match in which players shoot characters down ends, on a bad wire, where one that never guessed does" {
    var project = try createWith(by_the_players);
    defer project.deinit();
    var ends: [2]u64 = undefined;
    for (&ends, [_]bool{ false, true }) |*end, bad| {
        var players = Players{};
        const ticks = 500;
        var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
            .model = .rollback,
            .ticks = ticks,
            .digest_interval = 20,
            .input_delay = 2,
            .conditions = if (bad) .{ .latency_ms = 60, .jitter_ms = 20, .loss_percent = 5 } else .{},
            .seed = 9,
            .drive = .{ .ctx = &players, .call = Players.drive },
            .watch = .{ .ctx = &players, .call = watch },
        });
        defer report.deinit(allocator);
        if (report.refusal) |why| std.debug.print("refused: {s}\n", .{why});
        try expect(report.refusal == null);
        const one = report.peers[0];
        const two = report.peers[1];
        std.debug.print("\n[falls] rollback, {s} wire: {d} + {d} falls seen, {d} + {d} rollbacks, {d} KB a save", .{
            if (bad) "bad" else "perfect", players.falls[0], players.falls[1], one.rollbacks, two.rollbacks, one.snapshot_bytes / 1024,
        });
        try expect(report.desync == null and report.in_sync);
        try expectEqual(one.final_digest, two.final_digest);
        try expect(players.falls[0] >= 2 and players.falls[1] >= 2);
        if (bad) try expect(one.rollbacks > 20 and two.rollbacks > 20);
        end.* = one.final_digest;
    }
    try expectEqual(ends[0], ends[1]);
}

fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *@import("driver.zig").Driver) void {
    const players: *Players = @ptrCast(@alignCast(ctx));
    const now = (stateOf(session, if (slot == 1) "VictimModel" else "LooseModel") catch return).state;
    if (now == .limp and players.was[slot - 1] != .limp) players.falls[slot - 1] += 1;
    players.was[slot - 1] = now;
}

/// Each of the two hums until they fall, cries out as they do and thuds on the step
/// behind them. (The ground they stood on they touch as before, which is no hit.) How
/// often they cried is in the world.
const and_is_heard = by_the_players ++
    \\
    \\function on_start(self)
    \\  self.state.cries = 0
    \\  local step = zigame.world.spawn("Step")
    \\  step:add("Transform", { position = { x = 0, y = 0.05, z = -5.6 } })
    \\  step:add("RigidBody", { motion = "static" })
    \\  step:add("Collider", { shape = "box", size = { x = 8, y = 0.05, z = 1 } })
    \\  local function hums(who) who:add("AudioSource", { clip = "hum.wav", play_on_start = true, looping = true }) end
    \\  for _, name in ipairs({ "Victim", "Loose" }) do
    \\    local one = zigame.world.find(name)
    \\    one:add("ImpactSound", { clip = "thud.wav", threshold = 1, cooldown = 0.5 })
    \\    hums(one)
    \\  end
    \\  zigame.on("ragdoll_fell", function(event)
    \\    self.state.cries = self.state.cries + 1
    \\    zigame.audio.play("cry.wav")
    \\    event.source:remove("AudioSource")
    \\    self:set("Transform", { position = { x = self.state.cries, y = 0, z = 0 } })
    \\  end)
    \\  zigame.on("ragdoll_up", function(event) hums(event.source) end)
    \\end
;

/// What each machine has in its mixer, looked at after its every frame.
const Ears = struct {
    players: Players = .{},
    shots: [2]usize = @splat(0),
    hums: [2]usize = @splat(0),
    cries: [2]usize = @splat(0),
    /// Frames in which somebody was heard humming who does not, or the other way round.
    wrong: [2]usize = @splat(0),

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        var players = Players{};
        return Players.drive(&players, slot, tick, session);
    }

    fn hear(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, driver: *@import("driver.zig").Driver) void {
        const self: *Ears = @ptrCast(@alignCast(ctx));
        watch(&self.players, slot, tick, session, driver);
        const sound = session.audio.?;
        self.shots[slot - 1] = sound.oneShotCount();
        self.hums[slot - 1] = sound.soundCount();
        self.wrong[slot - 1] += @intFromBool(sound.soundCount() != session.world.entitiesWith(components.AudioSource).len);
        const judge = session.findEntityByName("Judge") orelse return;
        self.cries[slot - 1] = @round(session.world.getComponent(judge, components.Transform).?.position[0]);
    }
};

test "what a character's fall plays, stops and hits is heard once in a rollback match, as where nobody guessed" {
    var project = try createWith(and_is_heard);
    defer project.deinit();
    for ([_][]const u8{ "hum.wav", "cry.wav", "thud.wav" }, [_]f32{ 220, 660, 110 }) |name, tone| {
        const path = try std.fs.path.join(allocator, &.{ project.root, name });
        defer allocator.free(path);
        try audio.wav.writeBlip(allocator, path, .{ .sample_rate = 48_000, .channels = 1 }, 1, tone);
    }
    var ends: [2]Ears = @splat(.{});
    for (&ends, [_]bool{ false, true }) |*ears, bad| {
        var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
            .model = .rollback,
            .ticks = 500,
            .digest_interval = 20,
            .input_delay = 2,
            .conditions = if (bad) .{ .latency_ms = 60, .jitter_ms = 20, .loss_percent = 5 } else .{},
            .seed = 9,
            .drive = .{ .ctx = ears, .call = Ears.drive },
            .watch = .{ .ctx = ears, .call = Ears.hear },
        });
        defer report.deinit(allocator);
        std.debug.print("\n[falls heard] rollback, {s} wire: {any} cries, {any} sounds in all, {any} humming, {any} frames wrong, {d} + {d} rollbacks", .{
            if (bad) "bad" else "perfect", ears.cries, ears.shots, ears.hums, ears.wrong, report.peers[0].rollbacks, report.peers[1].rollbacks,
        });
        try expect(report.refusal == null and report.in_sync);
        if (bad) try expect(report.peers[0].rollbacks > 20 and report.peers[1].rollbacks > 20);
        try expect(ears.cries[0] >= 4 and ears.shots[0] > ears.cries[0] and ears.shots[0] < 64);
        try expectEqual([2]usize{ 0, 0 }, ears.wrong);
        try expectEqual(ears.shots[0], ears.shots[1]);
    }
    std.debug.print("\n", .{});
    try expectEqual(ends[0].cries, ends[1].cries);
    try expectEqual(ends[0].shots, ends[1].shots);
    try expectEqual(ends[0].hums, ends[1].hums);
}

/// Where `flame` is, and the highest and the lowest of the last `steps` places it
/// remembers: its trail is drawn through those.
const Trail = struct { at: [3]f32, top: f32, low: f32 };

fn trailOf(session: *Session, flame: effects.Handle, steps: u32) !Trail {
    const instance = session.effects.find(flame) orelse return error.NoEffect;
    var trail = Trail{ .at = instance.place.position, .top = instance.place.position[1], .low = instance.place.position[1] };
    for (instance.steps -| steps..instance.steps) |step| {
        const height = instance.trackAt(@intCast(step)).place[1];
        trail.top = @max(trail.top, height);
        trail.low = @min(trail.low, height);
    }
    return trail;
}

test "an effect on the hand of somebody who falls goes down with it, its trail too, and is up again when the fall is taken back" {
    var project = try createWith("function on_update() end\n");
    defer project.deinit();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    try state_snapshot.begin(session);
    try session.ops().step(20);
    const who = session.findEntityByName("VictimModel") orelse return error.NoSuchCharacter;
    effect_ops.playEvent(&session.world, who, "effect:fire@RightHand");
    const flame = session.effects.instances.items[0].handle;
    try session.ops().step(20);
    const stood = try trailOf(session, flame, 15);
    const snapshot = try StateSnapshot.capture(allocator, session);
    defer snapshot.destroy(session);

    const character = ragdoll_control.of(&session.world, &session.animation_library, who) orelse return error.NoBody;
    try expect(ragdoll_control.fall(&session.world, session.physics.?, &character, .{ .impulse = math.vec3(10, 0, -90) }));
    for (0..45) |_| {
        try session.ops().step(1);
        try expectEqual(State.limp, (try stateOf(session, "VictimModel")).state);
        // The body the simulation has is there, not only the clip's hand.
        const at = (try trailOf(session, flame, 1)).at;
        var there: [8]Entity = undefined;
        const met = session.physics.?.overlapSphere(math.vec3(at[0], at[1], at[2]), 0.1, .{}, &there);
        errdefer std.debug.print("\nnobody's body is at the flame, {any}\n", .{at});
        try expect(std.mem.indexOfScalar(Entity, there[0..met], session.world.getParent(who).?) != null);
    }
    const fell = try trailOf(session, flame, 60);
    std.debug.print("\n[flame in hand] {d:.2} m up on its feet, {d:.2} lying; its trail from {d:.2} to {d:.2}\n", .{ stood.at[1], fell.at[1], fell.top, fell.low });
    try expect(fell.at[1] < stood.low - 0.4 and fell.low <= fell.at[1] and fell.top >= stood.low);

    try snapshot.restore(session);
    try expectEqual(stood, try trailOf(session, flame, 15));
    try session.ops().step(10);
    try expect((try trailOf(session, flame, 25)).low > stood.low - 0.1);
}

test "an effect that stands on a body is, when a rollback takes that body back, where it is again, and so is all it remembers" {
    var project = try test_project.createWith(.{ .players = 2, .crates = 0, .dropper = false, .extra = &.{
        .{ .name = "Barrel", .json = "{\"Transform\":{\"position\":[0,3,-4]},\"RigidBody\":{\"motion\":\"dynamic\",\"mass\":1},\"Collider\":{\"shape\":\"box\",\"size\":[0.25,0.25,0.25]},\"Effect\":{\"effect\":\"fire\"}}" },
    } });
    defer project.deinit();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    try state_snapshot.begin(session);
    try session.ops().step(10);
    const barrel = session.findEntityByName("Barrel") orelse return error.NoSuchBody;
    const snapshot = try StateSnapshot.capture(allocator, session);
    defer snapshot.destroy(session);
    // What it remembers of the 30 steps that follow: as nothing touches the barrel,
    // as it is shot away, and as nothing does once more.
    var remembered: [3][30][4]f32 = undefined;
    for (&remembered, [_]bool{ false, true, false }, 0..) |*places, shot, turn| {
        if (turn > 0) try snapshot.restore(session);
        try expectEqual([_]f32{ 0, 0 }, [_]f32{ session.effects.findOwned(barrel).?.place.position[0], session.world.getComponent(barrel, components.Transform).?.position[0] });
        if (shot) try expect(session.physics.?.applyImpulse(barrel, math.vec3(5, 0, 0)));
        try session.ops().step(30);
        const flame = session.effects.findOwned(barrel) orelse return error.NoEffect;
        const body_at = session.world.getComponent(barrel, components.Transform).?.position;
        try expectEqual([3]f32{ body_at[0], body_at[1], body_at[2] }, flame.place.position);
        for (places, flame.steps - 30..) |*place, step| place.* = flame.trackAt(@intCast(step)).place;
    }
    try expect(remembered[1][29][0] > 0.5);
    try expectEqual(remembered[0], remembered[2]);
}
