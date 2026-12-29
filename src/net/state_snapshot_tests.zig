//! The Session seams the netcode stands on: network input frames drive every
//! slot the same way and shut the local input out; a state captured mid-play
//! restores and re-simulates to the digest the first run reached, its bodies
//! included; a simulation that has outgrown the memory it goes back in is refused in a
//! sentence.
const std = @import("std");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const cue_ops = @import("../ops/cue_ops.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const state_snapshot = @import("state_snapshot.zig");
const input_frame = @import("input_frame.zig");
const math = @import("../math/vec.zig");
const crowd = @import("../crowd/crowd.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Transform = components.Transform;
const StateSnapshot = state_snapshot.StateSnapshot;
const InputFrame = input_frame.InputFrame;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

/// Two players' entities, each moved by its own slot's `right`, plus state
/// a rollback must carry: a counter, a timer, a listener and random draws.
const player_script =
    \\function on_start(self)
    \\  self.state.count = 0
    \\  self.state.fired = 0
    \\  self.state.slot = self:get("PlayerSlot").slot
    \\  zigame.every(0.05, function() self.state.fired = self.state.fired + 1 end)
    \\  zigame.on("bump", function(event) self.state.count = self.state.count + 10 end)
    \\end
    \\function on_update(self, dt)
    \\  local position = self:get("Transform").position
    \\  if zigame.input.player(self.state.slot).action("right") then position.x = position.x + 1 end
    \\  position.y = position.y + math.random() * 0.001
    \\  self.state.count = self.state.count + 1
    \\  if self.state.count % 7 == 0 then zigame.emit("bump") end
    \\  position.z = self.state.slot * 5 + self.state.count * 0.01 + self.state.fired * 0.001
    \\  self:set("Transform", { position = position })
    \\end
;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    one: api.Entity,
    two: api.Entity,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        try writeFile(root, "scripts/player.lua", player_script);
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const one = try session.ops().spawn(.{ .name = "One", .components_json = "{\"Transform\":{},\"PlayerSlot\":{\"slot\":1},\"Script\":{\"path\":\"scripts/player.lua\"}}" });
        const two = try session.ops().spawn(.{ .name = "Two", .components_json = "{\"Transform\":{\"position\":[0,0,5]},\"PlayerSlot\":{\"slot\":2},\"Script\":{\"path\":\"scripts/player.lua\"}}" });
        return .{ .tmp = tmp, .root = root, .session = session, .one = one, .two = two };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn x(self: *Fixture, entity: api.Entity) f32 {
        return self.session.world.getComponent(entity, Transform).?.position[0];
    }
};

fn writeFile(root: []const u8, relative: []const u8, contents: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ root, relative });
    defer allocator.free(path);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(std.testing.io, dir);
    try cwd.writeFile(std.testing.io, .{ .sub_path = path, .data = contents });
}

test "network frames drive every slot the same way, and shut the local input out" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    try ops.setPlayState(.playing);
    try ops.step(1);
    const map = &session.input_map;

    var right = InputFrame{};
    right.setButton(map, "right", true);
    // Slot 2 right, slot 1 nothing.
    session.setNetworkInputs(&.{ InputFrame.empty, right });
    try ops.step(3);
    try expectEqual(@as(f32, 0), fixture.x(fixture.one));
    try expectEqual(@as(f32, 3), fixture.x(fixture.two));
    // The frames stay until replaced; an injection for slot 1 is not applied
    // while the ticks take frames — but it IS what a capture reads.
    try ops.injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    const captured = session.captureInputFrame(1);
    try expect(captured.buttons & (@as(u64, 1) << InputFrame.buttonIndex(map, "right").?) != 0);
    try ops.step(2);
    try expectEqual(@as(f32, 0), fixture.x(fixture.one));
    try expectEqual(@as(f32, 5), fixture.x(fixture.two));
    // Back to local input: the held injection moves slot 1.
    session.useLocalInput();
    try ops.step(2);
    try expectEqual(@as(f32, 2), fixture.x(fixture.one));
    try expectEqual(@as(f32, 5), fixture.x(fixture.two));
}

test "a state captured mid-play restores, and the frames after it re-simulate to the same digest" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    try ops.setPlayState(.playing);
    const map = &session.input_map;
    var right = InputFrame{};
    right.setButton(map, "right", true);
    session.setNetworkInputs(&.{ right, InputFrame.empty });
    try ops.step(30);
    try expectEqual(@as(u64, 30), session.frame);

    const io = std.testing.io;
    const before_capture = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const snapshot = try StateSnapshot.capture(allocator, session);
    const capture_ns = std.Io.Timestamp.now(io, .awake).nanoseconds - before_capture;
    defer snapshot.destroy(session);
    try expectEqual(@as(usize, 0), snapshot.warnings().len);
    try expectEqual(session.stateDigest(), snapshot.digest);

    // The first timeline: slot 2 starts moving too; a bump lands; timers fire.
    session.setNetworkInputs(&.{ right, right });
    try ops.step(30);
    const first_digest = session.stateDigest();
    const first_one = fixture.x(fixture.one);
    const first_two = fixture.x(fixture.two);
    try expectEqual(@as(f32, 60), first_one);
    try expectEqual(@as(f32, 30), first_two);

    const before_restore = std.Io.Timestamp.now(io, .awake).nanoseconds;
    try snapshot.restore(session);
    const restore_ns = std.Io.Timestamp.now(io, .awake).nanoseconds - before_restore;
    try expectEqual(@as(u64, 30), session.frame);
    try expectEqual(snapshot.digest, session.stateDigest());
    try expectEqual(@as(f32, 30), fixture.x(fixture.one));
    try expectEqual(@as(f32, 0), fixture.x(fixture.two));

    // The same thirty frames again: the same world, bit for bit.
    try ops.step(30);
    try expectEqual(first_digest, session.stateDigest());
    try expectEqual(first_one, fixture.x(fixture.one));
    try expectEqual(first_two, fixture.x(fixture.two));
    // And a second restore is as good as the first.
    try snapshot.restore(session);
    try ops.step(30);
    try expectEqual(first_digest, session.stateDigest());
    std.debug.print("state snapshot: {d} bytes, capture {d} us, restore {d} us (debug build)\n", .{ snapshot.bytes(), @divTrunc(capture_ns, 1000), @divTrunc(restore_ns, 1000) });
    // Under a millisecond in a debug build on an idle machine (the print above
    // is this run's; docs/NETWORKING.md quotes the release number). A busy
    // machine has taken tens of milliseconds, so the bound is a second: only a
    // capture or restore that waits on something (a lock, a file) fails a run
    // (docs/TESTING.md -> "Counts gate; the clock informs").
    try expect(capture_ns < std.time.ns_per_s);
    try expect(restore_ns < std.time.ns_per_s);
}

test "the speed a script turned, the mouse it took and the end it asked for go back with their tick, and come again with it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    // Every fourth tick it goes at the other of two speeds, which it asks for;
    // what it walks a tick is the speed.
    try writeFile(fixture.root, "scripts/turner.lua",
        \\local tick = 0
        \\function on_update(self)
        \\  tick = tick + 1
        \\  if tick % 4 == 0 then zigame.time.set_scale(zigame.time.scale() == 1 and 0.5 or 1) end
        \\  if tick == 14 then
        \\    zigame.input.set_cursor_locked(true)
        \\    zigame.input.set_cursor_visible(false)
        \\    zigame.app.quit()
        \\  end
        \\  local x, y, z = self:position()
        \\  self:set_position(x + zigame.time.scale(), y, z)
        \\end
    );
    const turner = try ops.spawn(.{ .name = "Turner", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/turner.lua\"}}" });
    try ops.setPlayState(.playing);
    session.setNetworkInputs(&.{ InputFrame.empty, InputFrame.empty });
    try ops.step(10);
    const snapshot = try StateSnapshot.capture(allocator, session);
    defer snapshot.destroy(session);
    // Three ticks at 1, four at 0.5, three at 1.
    try expectEqual(@as(f32, 8), fixture.x(turner));

    try ops.step(5);
    const first_digest = session.stateDigest();
    for (0..2) |_| {
        // Tick 11 at 1, the four from 12 on at 0.5.
        try expectEqual(@as(f32, 11), fixture.x(turner));
        try expectEqual(first_digest, session.stateDigest());
        try expectEqual(@as(f32, 0.5), session.time_scale);
        try expect(session.cursor_locked and !session.cursor_visible and session.quit_requested);

        try snapshot.restore(session);
        try expectEqual(@as(f32, 1), session.time_scale);
        try expect(!session.cursor_locked and session.cursor_visible and !session.quit_requested);
        try ops.step(5);
    }
}

test "a cue played again after going back is the same cue, however many were played since: its number and its dice" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    try writeFile(fixture.root, "cues/spark.cue.json", "{ \"life\": 0.5 }");
    try ops.setPlayState(.playing);
    try ops.step(1);
    const dice = struct {
        /// The seeds of three cues a tick, over a hundred ticks.
        fn play(of: *Session, out: *[300]u32) !void {
            for (out, 1..) |*seed, index| {
                try expect(cue_ops.play(of, .{ .name = "spark", .at = @splat(0) }) == .number);
                seed.* = of.cues.last(0).?.seed;
                if (index % 3 == 0) try of.ops().step(1);
            }
        }
    };
    for (0..5) |_| _ = cue_ops.play(session, .{ .name = "spark", .at = @splat(0) });
    // A match goes back to between two ticks.
    try ops.step(1);
    const snapshot = try StateSnapshot.capture(allocator, session);
    defer snapshot.destroy(session);
    var once: [300]u32 = undefined;
    try dice.play(session, &once);
    const played = session.cues.played;
    try expect(played > 2 * cue_ops.recent_len);
    try snapshot.restore(session);
    // What was taken back is not remembered any more.
    try expectEqual(@as(u64, 5), session.cues.played);
    try expect(session.cues.last(5) == null);
    var again: [300]u32 = undefined;
    try dice.play(session, &again);
    try std.testing.expectEqualSlices(u32, &once, &again);
    try expectEqual(played, session.cues.played);
}

test "a crowd rolls back with the rest: its rows are in the capture, so a taken-back frame re-simulates to the same digest" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    _ = try ops.spawn(.{ .name = "Goal", .components_json = "{\"Transform\":{\"position\":[15,0,0]},\"Tag\":{\"value\":\"goal\"}}" });
    _ = try ops.spawn(.{ .name = "Swarm", .components_json = "{\"Transform\":{\"position\":[-10,0,0]},\"Crowd\":{\"capacity\":400,\"spawn_at_start\":200,\"spawn_radius\":3,\"region_size\":40,\"cell_size\":1,\"speed\":3,\"radius\":0.3,\"target_tag\":\"goal\"}}" });
    try ops.setPlayState(.playing);
    session.setNetworkInputs(&.{ InputFrame.empty, InputFrame.empty });
    try ops.step(30);
    const snapshot = try StateSnapshot.capture(allocator, session);
    defer snapshot.destroy(session);

    // The first timeline: the swarm walks on toward the goal.
    try ops.step(30);
    const first_digest = session.stateDigest();
    try expect(first_digest != snapshot.digest);

    // Taken back: the crowd's rows go back with the world and the scripts.
    try snapshot.restore(session);
    try expectEqual(snapshot.digest, session.stateDigest());
    try ops.step(30);
    try expectEqual(first_digest, session.stateDigest());
}

/// A project of its own, from `template`, played from its default scene.
const Played = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(template: []const u8) !Played {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Played) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

test "a scene's bodies go back with it and step on to the digests of the first time" {
    var played = try Played.init("top_down_2d");
    defer played.deinit();
    const session = played.session;
    var sentence: [state_snapshot.refusal_len]u8 = undefined;
    try expect(state_snapshot.physicsRefusal(session, &sentence) == null);
    try session.ops().setPlayState(.playing);
    try state_snapshot.begin(session);
    try session.ops().step(40);
    try expect(session.physics.?.bodyCount() > 0);
    const snapshot = try StateSnapshot.capture(allocator, session);
    defer snapshot.destroy(session);
    try expect(snapshot.physicsBytes() > 0);

    var first: [60]u64 = undefined;
    for (&first, 0..) |*digest, tick| {
        const bodies = session.world.entitiesWith(components.RigidBody);
        _ = session.physics.?.applyImpulse(bodies[tick % bodies.len], .{ 3, 1, 0, 0 });
        try session.ops().step(1);
        digest.* = session.stateDigest();
    }
    try expect(first[0] != first[59]);
    try snapshot.restore(session);
    try expectEqual(snapshot.digest, session.stateDigest());
    for (first, 0..) |digest, tick| {
        const bodies = session.world.entitiesWith(components.RigidBody);
        _ = session.physics.?.applyImpulse(bodies[tick % bodies.len], .{ 3, 1, 0, 0 });
        try session.ops().step(1);
        try expectEqual(digest, session.stateDigest());
    }
}

test "no script changes fur in a rollback match, and each may again after it" {
    var played = try Played.init("empty");
    defer played.deinit();
    const session = played.session;
    _ = try session.ops().spawn(.{ .name = "Mat", .components_json = "{\"Transform\":{\"position\":[0,5,0]},\"MeshRenderer\":{\"mesh\":\"sphere\"},\"Fur\":{}}" });
    try session.ops().setPlayState(.playing);
    try session.ops().step(2);
    const cut =
        \\local mat = zigame.world.find("Mat")
        \\local x, y, z = mat:position()
        \\local hit = zigame.fur.raycast(mat, {x, y, z + 3}, {0, 0, -1})
        \\local before = zigame.fur.snapshot(mat)
        \\local changed = zigame.fur.cut(mat, hit, {radius = 0.2, guard = 0.01}).changed + zigame.fur.wet(mat, hit)
        \\return (changed > 0) == MAY and (zigame.fur.snapshot(mat) ~= before) == MAY and zigame.fur.restore(mat, before) == MAY
    ;
    for ([_]bool{ true, false, true }) |may| {
        if (!may) try state_snapshot.begin(session);
        defer if (!may) state_snapshot.end(session);
        const before = session.stateDigest();
        const source = try std.mem.replaceOwned(u8, allocator, cut, "MAY", if (may) "true" else "false");
        defer allocator.free(source);
        var result = try session.ops().runLua(allocator, .{ .source = source });
        defer result.deinit();
        errdefer std.debug.print("may {}: {s}\n", .{ may, result.err });
        try std.testing.expectEqualStrings("true", result.value_json);
        try expectEqual(before, session.stateDigest());
    }
}

test "a scene without a body copies none of the simulation, and one that comes late is right after going back" {
    var played = try Played.init("empty");
    defer played.deinit();
    const session = played.session;
    try session.ops().setPlayState(.playing);
    try state_snapshot.begin(session);
    try session.ops().step(5);
    const before = try StateSnapshot.capture(allocator, session);
    defer before.destroy(session);
    try expectEqual(@as(usize, 0), before.physicsBytes());

    var ends: [2]u64 = undefined;
    for (&ends) |*end| {
        const ball = try session.world.createNamedEntity("Ball");
        try session.world.setComponent(ball, Transform, .{ .position = .{ 0, 4, 0, 0 } });
        try session.world.setComponent(ball, components.RigidBody, .{});
        try session.world.setComponent(ball, components.Collider, .{ .shape = .sphere });
        session.physics.?.setGravity(.{ 0, -3, 0, 0 });
        try session.ops().step(30);
        try expect(session.physics.?.hasBody(ball));
        end.* = session.stateDigest();
        try before.restore(session);
        try expectEqual(before.digest, session.stateDigest());
        try expectEqual(@as(usize, 0), session.physics.?.bodyCount());
        try expect(session.physics.?.getGravity()[1] < -9);
    }
    try expectEqual(ends[0], ends[1]);
}

test "a skirt in a fast turn keeps its small steps through ticks taken back, and starts calm in a game begun anew" {
    var played = try Played.init("empty");
    defer played.deinit();
    const session = played.session;
    const ops = session.ops();
    _ = try ops.spawn(.{ .name = "Skirt", .components_json = "{\"Transform\":{},\"Cloth\":{\"preset\":\"skirt\",\"cols\":30,\"rows\":8,\"bottom_radius\":0.36,\"height\":0.46}}" });
    try ops.setPlayState(.playing);
    try state_snapshot.begin(session);

    const Skirt = struct {
        fn turn(of: *Session, tick: usize) !void {
            const who = of.findEntityByName("Skirt").?;
            of.world.getComponentMut(who, Transform).?.rotation = math.quatFromAxisAngle(math.vec3(0, 1, 0), 0.6 * @as(f32, @floatFromInt(tick)));
            try of.ops().step(1);
        }

        /// The small steps of its last tick, how long it needs more of them yet, how many times as many, and where it is.
        fn state(of: *Session) struct { u32, f32, u32, u64 } {
            const sim = &of.cloths.instanceOf(of.findEntityByName("Skirt").?).?.sim;
            return .{ sim.stats.substeps, sim.rushed_for, sim.rushed_times, sim.digest() };
        }
    };
    for (1..6) |tick| try Skirt.turn(session, tick);
    const before = try StateSnapshot.capture(allocator, session);
    defer before.destroy(session);
    const turning = Skirt.state(session);
    try expect(turning[0] > 8 and turning[1] > 0 and turning[2] > 1);
    for (6..9) |tick| try Skirt.turn(session, tick);
    const ahead = Skirt.state(session);
    // The match goes back three ticks and plays them again: the garment moved in them already.
    try before.restore(session);
    try expectEqual(ahead, Skirt.state(session));
    session.resimulating = true;
    for (6..9) |tick| try Skirt.turn(session, tick);
    session.resimulating = false;
    try expectEqual(ahead, Skirt.state(session));
    try Skirt.turn(session, 9);
    try expectEqual(ahead[0], Skirt.state(session)[0]);

    state_snapshot.end(session);
    try ops.setPlayState(.stopped);
    try ops.setPlayState(.playing);
    try ops.step(1);
    const anew = Skirt.state(session);
    try expect(anew[0] == 8 and anew[1] == 0 and anew[2] == 1);
}

test "an origin that moved in a tick taken back moves again with it: the bodies step on to the same digest, and a garment stays on its wearer" {
    var played = try Played.init("empty");
    defer played.deinit();
    const session = played.session;
    const world = &session.world;
    const ops = session.ops();
    const wearer = try ops.spawn(.{ .name = "Wearer", .components_json = "{\"Transform\":{\"position\":[15.5,1,0]},\"Cloth\":{\"cols\":4,\"rows\":4}}" });
    _ = try ops.spawn(.{ .name = "Ball", .components_json = "{\"Transform\":{\"position\":[0,90,9]},\"RigidBody\":{},\"Collider\":{\"shape\":\"sphere\"}}" });
    const origin = try world.createNamedEntity("Origin");
    try world.setComponent(origin, components.FloatingOrigin, .{ .focus = wearer, .threshold = 16, .cell = 16 });
    try ops.setPlayState(.playing);
    try state_snapshot.begin(session);
    try ops.step(10);
    session.procgen.focus = .{ 12, 3, 0 };

    const expectAt = struct {
        fn call(of: *Session, who: api.Entity, cells: i32) !void {
            try expectEqual(cells, floating_origin.stateOf(&of.world).?.origin[0]);
            const at = of.world.getComponent(who, Transform).?.position[0];
            for (of.cloths.instanceOf(who).?.sim.positions) |place| try expect(@abs(place[0] - at) < 4);
            try expectEqual(12 - 16 * @as(f32, @floatFromInt(cells)), of.procgen.focus.?[0]);
        }
    }.call;
    try expectAt(session, wearer, 0);
    const before = try StateSnapshot.capture(allocator, session);
    defer before.destroy(session);
    var digests: [2]u64 = undefined;
    for (&digests, [_]bool{ false, true }) |*digest, again| {
        session.resimulating = again;
        defer session.resimulating = false;
        world.getComponentMut(wearer, Transform).?.position[0] += 1;
        try ops.step(3);
        try expectAt(session, wearer, 1);
        digest.* = session.stateDigest();
        try before.restore(session);
        try expectAt(session, wearer, 0);
    }
    try expectEqual(digests[0], digests[1]);
    // The step they took was guessed wrong: the origin stays.
    try ops.step(3);
    try expectAt(session, wearer, 0);
}

test "a simulation that has outgrown the memory it goes back in is refused in a sentence" {
    var played = try Played.init("empty");
    defer played.deinit();
    const session = played.session;
    try state_snapshot.begin(session);
    var sentence: [state_snapshot.refusal_len]u8 = undefined;
    try expect(state_snapshot.physicsRefusal(session, &sentence) == null);

    const simulation = session.physics.?;
    // As a body it had no room for leaves it.
    simulation.rewind.?.block.spilled = true;
    const refusal = state_snapshot.physicsRefusal(session, &sentence) orelse return error.ExpectedARefusal;
    try expect(std.mem.indexOf(u8, refusal, "outgrew the") != null);
    try expect(std.mem.indexOf(u8, refusal, "state_sync") != null);
    try expectError(error.PhysicsInTheScene, StateSnapshot.capture(allocator, session));
    // Until it is a new one.
    simulation.reset();
    try expect(state_snapshot.physicsRefusal(session, &sentence) == null);
}

test "an event a script raised on the captured frame is still delivered after the restore, so a taken-back frame ends on the same digest" {
    // `zigame.emit` and `zigame.vars` reach the reaction rows on the NEXT frame. A capture between the
    // two that forgot the waiting event gave the player who was taken back one wave fewer than the other.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    _ = try ops.spawn(.{ .name = "Game", .components_json =
        \\{"Variables":{"vars":[{"name":"bumps","number":0},{"name":"score","number":0},{"name":"heard","number":0}]},
        \\ "Timer":{"duration":3600,"reactions":[{"on":"variable","event":"score","do":"add_to_variable","target":"heard","value":"1"}]}}
    });
    // On every seventh frame it writes the score and says so.
    try writeFile(fixture.root, "scripts/score.lua",
        \\function on_start(self) self.state.frame = 0 end
        \\function on_update(self, dt)
        \\  self.state.frame = self.state.frame + 1
        \\  if self.state.frame % 7 == 0 then zigame.vars.add("score", 1) zigame.emit("scored") end
        \\end
    );
    _ = try ops.spawn(.{ .name = "Score", .components_json =
        \\{"Script":{"path":"scripts/score.lua"},
        \\ "Timer":{"duration":3600,"reactions":[{"on":"custom","event":"scored","do":"add_to_variable","target":"bumps","value":"1"}]}}
    });
    try ops.setPlayState(.playing);
    session.setNetworkInputs(&.{ InputFrame.empty, InputFrame.empty });
    // The frame both were raised on has just ended.
    try ops.step(14);
    const number = components.variables_mod.getNumber;
    try expectEqual(@as(?f64, 2), number(&session.world, "score"));
    try expectEqual(@as(?f64, 1), number(&session.world, "heard"));
    const snapshot = try StateSnapshot.capture(allocator, session);
    defer snapshot.destroy(session);

    try ops.step(3);
    const first_digest = session.stateDigest();
    try expectEqual(@as(?f64, 2), number(&session.world, "heard"));
    try expectEqual(@as(?f64, 2), number(&session.world, "bumps"));

    // Twice: a restore must not use the waiting events up.
    for (0..2) |_| {
        try snapshot.restore(session);
        try ops.step(3);
        try expectEqual(@as(?f64, 2), number(&session.world, "bumps"));
        try expectEqual(@as(?f64, 2), number(&session.world, "heard"));
        try expectEqual(first_digest, session.stateDigest());
    }
}

test "the weather and the hour go back with the rest: its changes and a dusk are the same the second time" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    _ = try ops.spawn(.{ .name = "Sky", .components_json =
        \\{"Environment":{"sky":"atmosphere","time_of_day":17.95,"day_length":120},
        \\ "Weather":{"kind":"overcast","changes_minutes":0.03,"blend_seconds":1.5,"seed":5},
        \\ "Variables":{"vars":[{"name":"dusks","number":0}]},
        \\ "Timer":{"duration":3600,"reactions":[{"on":"custom","event":"dusk","do":"add_to_variable","target":"dusks","value":"1"}]}}
    });
    try ops.setPlayState(.playing);
    session.setNetworkInputs(&.{ InputFrame.empty, InputFrame.empty });
    // Each of these ticks, the one of the dusk too, is one a match may go back to.
    for (0..20) |_| {
        try ops.step(1);
        const snapshot = try StateSnapshot.capture(allocator, session);
        defer snapshot.destroy(session);
        try ops.step(200);
        const digest = session.stateDigest();
        const weather = components.weather_mod.active(&session.world).?.*;
        try expect(weather.turn > 0);
        try expectEqual(@as(f64, 1), components.variables_mod.getNumber(&session.world, "dusks").?);
        try snapshot.restore(session);
        try ops.step(200);
        try expectEqual(digest, session.stateDigest());
        try std.testing.expectEqualDeep(weather, components.weather_mod.active(&session.world).?.*);
        try expectEqual(@as(f64, 1), components.variables_mod.getNumber(&session.world, "dusks").?);
        try snapshot.restore(session);
    }
}

test "a frame taken back past a crowd that was made anew since is drawn by the crowd that is there" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    const fields = "{\"capacity\":400,\"spawn_at_start\":50,\"region_size\":40}";
    const swarm = try ops.spawn(.{ .name = "Swarm", .components_json = "{\"Transform\":{\"position\":[-10,0,0]},\"Crowd\":" ++ fields ++ "}" });
    try ops.setPlayState(.playing);
    session.setNetworkInputs(&.{ InputFrame.empty, InputFrame.empty });
    try ops.step(5);
    const snapshot = try StateSnapshot.capture(allocator, session);
    defer snapshot.destroy(session);

    // The other timeline takes the crowd away, makes another where it was in memory, and
    // then makes it again.
    try ops.removeComponent(swarm, "Crowd");
    try ops.step(1);
    _ = try ops.spawn(.{ .name = "Others", .components_json = "{\"Transform\":{},\"Crowd\":" ++ fields ++ "}" });
    try ops.step(1);
    try ops.setComponent(.{ .entity = swarm, .component = "Crowd", .fields_json = fields });
    try ops.step(1);

    try snapshot.restore(session);
    const handle = session.world.getComponent(swarm, crowd.Handle) orelse return error.NotDrawn;
    try expect(handle.instance == session.crowds.instanceOf(swarm).?);
    try expectEqual(snapshot.digest, session.stateDigest());
}
