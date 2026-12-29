//! Taking back an action the host refused after this machine had shown it
//! (`action_undo.zig`): what it did goes, and what happened since stays.
const std = @import("std");
const ops_mod = @import("ops.zig");
const action_ops = @import("action_ops.zig");
const action_undo = @import("action_undo.zig");
const subtitle_ops = @import("subtitle_ops.zig");
const actions = @import("../net/actions.zig");
const audio = @import("../audio/audio.zig");
const components = @import("../components/mod.zig");
const test_project = @import("../net/state_sync_test_project.zig");
const worldDigest = @import("../harness/digest.zig").worldDigest;

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const script =
    \\function on_start(self)
    \\  zigame.net.on_action("shove", function(action)
    \\    zigame.vars.add("coins", 5)
    \\    zigame.physics.set_velocity(zigame.world.find("CrateA"), { x = 0, y = 6, z = 0 })
    \\    zigame.physics.set_velocity(zigame.world.find("CrateB"), { x = 0, y = 0, z = -1.5 })
    \\    zigame.audio.play("blip.wav")
    \\    zigame.after(0.5, function() zigame.vars.add("coins", 1000) end)
    \\  end)
    \\end
;

test "a refusal that comes later takes back what the action did, and nothing that happened since" {
    var made = try test_project.createWith(.{
        .players = 1,
        .dropper = false,
        .extra = &.{.{ .name = "Score", .json = "{\"Variables\":{\"vars\":[{\"name\":\"coins\",\"number\":3}]}}" }},
        .files = &.{.{ "scripts/player.lua", script }},
    });
    defer made.deinit();
    const clip = try std.fs.path.join(allocator, &.{ made.root, "blip.wav" });
    defer allocator.free(clip);
    try audio.wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 5, 440);
    const session = try Session.open(allocator, std.testing.io, made.root);
    defer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    try session.ops().step(5);
    try session.ops().playSound(.{ .clip = "blip.wav" });
    const sound = session.audio.?;
    try expectEqual(@as(usize, 1), sound.oneShotCount());
    const up = session.findEntityByName("CrateA").?;
    const slid = session.findEntityByName("CrateB").?;

    var undo = action_undo.Undo.init(allocator);
    defer undo.deinit(session);
    const action = actions.Action{ .name = actions.Name.of("shove"), .slot = 1, .number = 1, .tick = 5 };
    try expect(action_ops.attempt(session, &action, .{ .predicted = true }, &undo).? == .done);
    undo.keep(session);
    try expect(!undo.isEmpty());
    try expectEqual(@as(usize, 2), sound.oneShotCount());

    // A quarter of a second later: two coins found, one crate still flying,
    // the other slowed down by the floor to a halt.
    try session.ops().step(15);
    _ = components.variables_mod.setNumber(&session.world, "coins", components.variables_mod.getNumber(&session.world, "coins").? + 2);
    const rising = session.physics.?.getVelocity(up).?[1];
    try expect(rising > 2 and rising < 6);
    const place = session.world.getComponent(slid, components.Transform).?.position;

    undo.takeBackLater(session, null);
    try expectEqual(@as(f64, 5), components.variables_mod.getNumber(&session.world, "coins").?);
    try expectEqual(@as(usize, 1), sound.oneShotCount());
    // The push is gone from the one still flying; the resting one has none
    // left to give back.
    try expect(session.physics.?.getVelocity(up).?[1] < 0.5);
    try session.ops().step(1);
    const after = session.world.getComponent(slid, components.Transform).?.position;
    try expect(after[2] - place[2] < 0.01);
    // The timer it had started never rings.
    try session.ops().step(40);
    try expectEqual(@as(f64, 5), components.variables_mod.getNumber(&session.world, "coins").?);
}

test "a handler that says no leaves what was written before it to be heard as it was" {
    const payer =
        \\function on_start(self)
        \\  for name, answer in pairs({ pay = true, pay_no = false }) do
        \\    zigame.net.on_action(name, function() zigame.vars.add("coins", 5) return answer, "no" end)
        \\  end
        \\end
    ;
    var made = try test_project.createWith(.{
        .players = 1,
        .dropper = false,
        .extra = &.{.{ .name = "Score", .json = "{\"Variables\":{\"vars\":[{\"name\":\"coins\",\"number\":3}]}}" }},
        .files = &.{.{ "scripts/player.lua", payer }},
    });
    defer made.deinit();
    const session = try Session.open(allocator, std.testing.io, made.root);
    defer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    try session.ops().step(2);
    // The game hears of a script's number in the next tick.
    const change = components.variables_mod.setNumber(&session.world, "coins", 10).?;
    session.bus.noteWritten("coins", change.entity, change.number);

    for ([_][]const u8{ "pay_no", "pay" }, [_][]const f64{ &.{10}, &.{ 10, 15 } }) |name, numbers| {
        var undo = action_undo.Undo.init(allocator);
        defer undo.deinit(session);
        const action = actions.Action{ .name = actions.Name.of(name), .slot = 1, .number = 1, .tick = 5 };
        _ = action_ops.attempt(session, &action, .{}, &undo).?;
        var heard: [4]f64 = undefined;
        const waiting = session.bus.waiting();
        for (waiting, heard[0..waiting.len]) |*event, *number| number.* = event.number;
        try std.testing.expectEqualSlices(f64, numbers, heard[0..waiting.len]);
    }
}

test "fur an action cut is back when it is refused, at once or later" {
    const cutter =
        \\function on_start(self)
        \\  for name, answer in pairs({ cut = true, cut_no = false }) do
        \\    zigame.net.on_action(name, function()
        \\      local mat = zigame.world.find("Mat")
        \\      local x, y, z = mat:position()
        \\      local hit = assert(zigame.fur.raycast(mat, {x, y, z + 3}, {0, 0, -1}))
        \\      assert(zigame.fur.cut(mat, hit, {radius = 0.2, guard = 0.01}).changed > 0)
        \\      return answer, "no"
        \\    end)
        \\  end
        \\end
    ;
    var made = try test_project.createWith(.{
        .players = 1,
        .dropper = false,
        .extra = &.{.{ .name = "Mat", .json = "{\"Transform\":{\"position\":[0,5,0]},\"MeshRenderer\":{\"mesh\":\"sphere\"},\"Fur\":{}}" }},
        .files = &.{.{ "scripts/player.lua", cutter }},
    });
    defer made.deinit();
    const session = try Session.open(allocator, std.testing.io, made.root);
    defer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    try session.ops().step(5);
    const before = worldDigest(&session.world, &session.registry);
    for ([_][]const u8{ "cut_no", "cut" }) |name| {
        var undo = action_undo.Undo.init(allocator);
        defer undo.deinit(session);
        const action = actions.Action{ .name = actions.Name.of(name), .slot = 1, .number = 1, .tick = 5 };
        const verdict = action_ops.attempt(session, &action, .{ .predicted = true }, &undo).?;
        try expectEqual(std.mem.eql(u8, name, "cut"), verdict == .done);
        if (verdict == .done) {
            try expect(worldDigest(&session.world, &session.registry) != before);
            undo.keep(session);
            try expect(!undo.isEmpty());
            undo.takeBackLater(session, null);
        }
        try expectEqual(before, worldDigest(&session.world, &session.registry));
    }
}

// ─── What no component holds ────────────────────────────────────────────────

/// Turns what a script can turn beside the world, and pushes a crate every way
/// there is; one action says yes in the end, the other no.
const meddler =
    \\function on_start(self)
    \\  for name, answer in pairs({ meddle = true, meddle_no = false }) do
    \\    zigame.net.on_action(name, function()
    \\      local crate = zigame.world.find("CrateA")
    \\      local x, y, z = crate:position()
    \\      zigame.physics.set_gravity({ x = 0, y = 3, z = 0 })
    \\      zigame.physics.apply_force(crate, { x = 0, y = 4000, z = 0 })
    \\      zigame.physics.apply_force_at_point(crate, { x = 0, y = 0, z = -300 }, { x = x + 0.2, y = y, z = z })
    \\      zigame.physics.apply_torque(crate, { x = 0, y = 40, z = 0 })
    \\      zigame.time.set_scale(0.25)
    \\      zigame.audio.set_bus_volume("music", 0.1)
    \\      zigame.audio.set_bus_volume("master", 0.2)
    \\      zigame.audio.set_bus_paused("sfx", true)
    \\      return answer, "no"
    \\    end)
    \\  end
    \\end
;

const Stage = struct {
    made: test_project.Created,
    session: *Session,
    undo: action_undo.Undo,

    fn begin() !Stage {
        var made = try test_project.createWith(.{ .players = 1, .dropper = false, .files = &.{.{ "scripts/player.lua", meddler }} });
        errdefer made.deinit();
        const session = try Session.open(allocator, std.testing.io, made.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.ops().setPlayState(.playing);
        try session.ops().step(5);
        return .{ .made = made, .session = session, .undo = action_undo.Undo.init(allocator) };
    }

    fn deinit(self: *Stage) void {
        self.undo.deinit(self.session);
        self.session.deinit();
        self.made.deinit();
    }

    fn attempt(self: *Stage, name: []const u8) actions.Verdict {
        const action = actions.Action{ .name = actions.Name.of(name), .slot = 1, .number = 1, .tick = 5 };
        return action_ops.attempt(self.session, &action, .{ .predicted = true }, &self.undo).?;
    }

    fn expectDials(self: *Stage, gravity: f32, time_scale: f32, music: f32, master: f32, sfx_paused: bool) !void {
        const sound = self.session.audio.?;
        try std.testing.expectApproxEqAbs(gravity, self.session.physics.?.getGravity()[1], 1e-4);
        try expectEqual(time_scale, self.session.time_scale);
        try expectEqual(music, sound.busVolume("music").?);
        try expectEqual(master, sound.busVolume("master").?);
        try expectEqual(sfx_paused, sound.isBusPaused("sfx"));
    }

    fn digest(self: *Stage) u64 {
        return worldDigest(&self.session.world, &self.session.registry);
    }

    fn crate(self: *Stage) u32 {
        return self.session.findEntityByName("CrateA").?;
    }
};

test "a handler that says no leaves gravity, the forces of the next step, the time scale and the mixer as nobody had asked" {
    var asked = try Stage.begin();
    defer asked.deinit();
    var quiet = try Stage.begin();
    defer quiet.deinit();
    try expect(asked.attempt("meddle_no") == .refused);
    try asked.expectDials(-9.81, 1, 1, 1, false);
    for (0..20) |_| {
        for ([_]*Stage{ &asked, &quiet }) |stage| try stage.session.ops().step(1);
        try expectEqual(quiet.digest(), asked.digest());
    }
}

test "the forces of an action that is allowed push in the step that comes, as any script's do" {
    var stage = try Stage.begin();
    defer stage.deinit();
    const simulation = stage.session.physics.?;
    try expect(stage.attempt("meddle") == .done);
    try stage.expectDials(3, 0.25, 0.1, 0.2, true);
    // Nothing yet: it is for the step.
    try expect(@abs(simulation.getVelocity(stage.crate()).?[1]) < 0.5);
    try stage.session.ops().step(1);
    const velocity: [4]f32 = simulation.getVelocity(stage.crate()).?;
    const spin: [4]f32 = simulation.getAngularVelocity(stage.crate()).?;
    try expect(velocity[1] > 10 and velocity[2] < -0.5 and spin[1] > 0.5);
}

test "a refusal that comes later turns back what the action turned and what its forces did, and nothing somebody turned since" {
    var stage = try Stage.begin();
    defer stage.deinit();
    const simulation = stage.session.physics.?;
    try expect(stage.attempt("meddle") == .done);
    stage.undo.keep(stage.session);
    try expect(!stage.undo.isEmpty());
    try stage.session.ops().step(2);
    try expect(simulation.getVelocity(stage.crate()).?[1] > 10);
    try expect(stage.session.audio.?.setBusVolume("music", 0.7));

    stage.undo.takeBackLater(stage.session, null);
    try stage.expectDials(-9.81, 1, 0.7, 1, false);
    try expect(@abs(simulation.getVelocity(stage.crate()).?[1]) < 1);
}

test "what an action says is taken back with its sounds when the refusal comes" {
    var made = try test_project.createWith(.{ .players = 1, .dropper = false, .files = &.{
        .{
            "scripts/player.lua",
            \\function on_start(self)
            \\  zigame.net.on_action("shout", function(action)
            \\    zigame.audio.play("shout.wav")
            \\    zigame.subtitles.say("Heave!")
            \\  end)
            \\end
        },
        .{ "subtitles.json", "{ \"sounds\": { \"shout.wav\": \"[a shout]\", \"rain.wav\": \"[rain]\" } }" },
    } });
    defer made.deinit();
    const session = try Session.open(allocator, std.testing.io, made.root);
    defer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    try session.ops().step(5);
    subtitle_ops.heard(session, "rain.wav", .nowhere, null);

    var undo = action_undo.Undo.init(allocator);
    defer undo.deinit(session);
    const action = actions.Action{ .name = actions.Name.of("shout"), .slot = 1, .number = 1, .tick = 5 };
    try expect(action_ops.attempt(session, &action, .{ .predicted = true }, &undo).? == .done);
    undo.keep(session);
    try session.ops().step(10);
    const lines = &session.subtitles.now;
    try expectEqual(@as(usize, 3), lines.slice().len);
    try std.testing.expectEqualStrings("Heave!", lines.slice()[2].text());

    try expect(!undo.isEmpty());
    undo.takeBackLater(session, null);
    try expectEqual(@as(usize, 1), lines.slice().len);
    try std.testing.expectEqualStrings("[rain]", lines.slice()[0].text());
}

test "the effects an action's script starts go with it, at once or when the refusal comes, and no other does" {
    const caster =
        \\function on_start(self)
        \\  for name, answer in pairs({ cast = true, cast_no = false }) do
        \\    zigame.net.on_action(name, function()
        \\      zigame.effects.play("fire", { 0, 1, 0 })
        \\      zigame.effects.play("smoke", { 1, 1, 0 })
        \\      return answer, "no"
        \\    end)
        \\  end
        \\end
    ;
    var made = try test_project.createWith(.{ .players = 1, .dropper = false, .files = &.{.{ "scripts/player.lua", caster }} });
    defer made.deinit();
    const session = try Session.open(allocator, std.testing.io, made.root);
    defer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    try session.ops().step(5);
    const effects = &session.effects;
    const before = effects.play(&.{ .name = "torch" }).?;
    const starts = effects.starts;

    // It says no itself: nobody can tell that it ran.
    {
        var undo = action_undo.Undo.init(allocator);
        defer undo.deinit(session);
        const action = actions.Action{ .name = actions.Name.of("cast_no"), .slot = 1, .number = 1, .tick = 5 };
        try expect(action_ops.attempt(session, &action, .{ .predicted = true }, &undo).? == .refused);
        try expectEqual(@as(u32, 1), effects.count());
        try expectEqual(@as(usize, 1), effects.instances.items.len);
        try expectEqual(starts, effects.starts);
    }
    // The host says no half a second later.
    var undo = action_undo.Undo.init(allocator);
    defer undo.deinit(session);
    const action = actions.Action{ .name = actions.Name.of("cast"), .slot = 1, .number = 2, .tick = 5 };
    try expect(action_ops.attempt(session, &action, .{ .predicted = true }, &undo).? == .done);
    undo.keep(session);
    try expect(!undo.isEmpty());
    try expectEqual(@as(u32, 3), effects.count());
    try session.ops().step(20);
    const since = effects.play(&.{ .name = "torch" }).?;
    try session.ops().step(10);
    undo.takeBackLater(session, null);
    try expectEqual(@as(u32, 2), effects.count());
    try expect(effects.playing(before) and effects.playing(since));
}
