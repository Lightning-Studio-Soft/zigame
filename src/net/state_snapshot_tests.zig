//! The Session seams the netcode stands on: network input frames drive every
//! slot the same way and shut the local input out; a state captured mid-play
//! restores and re-simulates to the digest the first run reached; a scene
//! with physics is refused in a sentence.
const std = @import("std");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const state_snapshot = @import("state_snapshot.zig");
const input_frame = @import("input_frame.zig");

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

test "a scene with physics is refused with a sentence naming the components" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "top_down_2d", "proj", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    var sentence: [160]u8 = undefined;
    const refusal = state_snapshot.physicsRefusal(session, &sentence) orelse return error.ExpectedARefusal;
    try expect(std.mem.indexOf(u8, refusal, "RigidBody") != null);
    try expect(std.mem.indexOf(u8, refusal, "physics-free") != null);
    try expectError(error.PhysicsInTheScene, StateSnapshot.capture(allocator, session));
}
