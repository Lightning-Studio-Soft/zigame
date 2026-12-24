//! **Levels in a match that goes back** (docs/NETWORKING.md → "The save"): a
//! scene that joined, left or replaced the others in a tick that is taken back
//! did not, and does so again when the tick runs again; the level being played
//! and its clock go with it. So does a floating origin, and with it what no
//! save has: each machine's garments.
const std = @import("std");
const components = @import("../components/mod.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const ops_mod = @import("../ops/ops.zig");
const sim_harness = @import("sim_harness.zig");
const state_snapshot = @import("state_snapshot.zig");
const test_project = @import("test_project.zig");
const Driver = @import("driver.zig").Driver;
const InputFrame = @import("input_frame.zig").InputFrame;

const Session = ops_mod.Session;
const StateSnapshot = state_snapshot.StateSnapshot;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const more_scene =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Bridge", "parent": null, "components": { "Transform": { "position": [0, 5, 8] } } },
    \\  { "id": 1, "name": "Rope", "parent": 0, "components": { "Transform": { "position": [1, 0, 0] } } } ] }
;
const next_scene =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Game", "parent": null, "components": { "Transform": {}, "Script": { "path": "scripts/next.lua" } } } ] }
;
/// What a script can ask about the scenes is its place, so it is in the digest.
const looks =
    \\local function look(self, tick)
    \\  local level = zigame.levels.current()
    \\  self:set("Transform", { position = { x = #zigame.scene.loaded() + #zigame.scene.loaded()[1], y = tick, z = level and level.time or -1 } })
    \\end
    \\
;

fn write(root: []const u8, relative: []const u8, contents: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ root, relative });
    defer allocator.free(path);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(path).?);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = contents });
}

test "a scene that joined, left or replaced the others in a tick taken back did not, and does so again with the tick" {
    var project = try test_project.create();
    defer project.deinit();
    try write(project.root, "scenes/more.json", more_scene);
    try write(project.root, "scenes/next.json", next_scene);
    try write(project.root, "scripts/next.lua", looks ++
        \\local tick = 100
        \\function on_update(self)
        \\  tick = tick + 1
        \\  look(self, tick)
        \\end
    );
    try write(project.root, "scripts/game.lua", looks ++
        \\local tick = 0
        \\function on_update(self)
        \\  tick = tick + 1
        \\  look(self, tick)
        \\  if tick == 12 then zigame.scene.load("scenes/more.json", "additive") end
        \\  if tick == 24 then zigame.scene.unload("scenes/more.json") end
        \\  if tick == 36 then zigame.levels.start(1) end
        \\  if tick == 48 then zigame.scene.load("scenes/next.json") end
        \\end
    );
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    const ops = session.ops();
    _ = try ops.spawn(.{ .name = "Game", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/game.lua\"},\"Levels\":{\"levels\":[{\"name\":\"One\",\"scene\":\"scenes/more.json\"}]}}" });
    try ops.setPlayState(.playing);

    // Each change of scenes is two ticks after a save and four before it is taken back.
    const changes = [_][]const u8{ "joined", "left", "a level started", "all replaced" };
    var kept: [changes.len]bool = @splat(true);
    for (changes, 0..) |_, index| {
        try ops.step(@intCast(10 + 12 * index - session.frame));
        const save = try StateSnapshot.capture(allocator, session);
        defer save.destroy(session);
        const scenes = session.scene_set.count;
        const base = try allocator.dupe(u8, session.scene_path.?);
        defer allocator.free(base);
        const time = session.gameflow.time;
        try ops.step(6);
        const first = session.stateDigest();
        const after = session.scene_set.count;

        try save.restore(session);
        if (session.scene_set.count != scenes or !std.mem.eql(u8, session.scene_path.?, base) or session.gameflow.time != time) kept[index] = false;
        try expectEqual(save.digest, session.stateDigest());
        try ops.step(6);
        if (session.stateDigest() != first or session.scene_set.count != after) kept[index] = false;
        if (index + 1 == changes.len) break;
        // Where the next one is reckoned from.
        try save.restore(session);
    }
    for (changes, kept) |what, right| if (!right) std.debug.print("not taken back and done again: {s}\n", .{what});
    try std.testing.expectEqualSlices(bool, &.{ true, true, true, true }, &kept);
    try expectEqualStrings("scenes/next.json", session.scene_path.?);
}

test "a load that is taken back leaves nothing behind: the run goes on, and the next scene stands where its file says" {
    var project = try test_project.create();
    defer project.deinit();
    try write(project.root, "scenes/more.json", more_scene);
    try write(project.root, "scenes/far.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "Origin", "parent": null, "components": { "FloatingOrigin": { "origin_x": 3, "cell": 16 } } } ] }
    );
    // What is asked of the door is its height. It knocks every tick, and the row hears that in the next.
    try write(project.root, "scripts/door.lua",
        \\function on_update(self)
        \\  zigame.emit("knock")
        \\  local at = self:get("Transform").position
        \\  if at.y == 0 then return end
        \\  self:set("Transform", { position = { x = at.x, y = 0, z = 0 } })
        \\  if at.y == 1 then zigame.scene.load("scenes/far.json") else zigame.scene.load("scenes/more.json", "additive") end
        \\end
    );
    // A program starts its game again when a load has stopped it; in a simulated match the next tick does.
    for ([_]bool{ true, false }) |started| {
        const session = try Session.open(allocator, std.testing.io, project.root);
        defer session.deinit();
        try session.loadDefaultScene();
        const ops = session.ops();
        const world = &session.world;
        _ = try ops.spawn(.{ .name = "Knocks", .components_json =
            \\{"Variables":{"vars":[{"name":"knocks","number":0}]},
            \\ "Timer":{"duration":3600,"reactions":[{"on":"custom","event":"knock","do":"add_to_variable","target":"knocks","value":"1"}]}}
        });
        const door = try ops.spawn(.{ .name = "Door", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/door.lua\"}}" });
        const walker = try ops.spawn(.{ .name = "Walker", .components_json = "{\"Transform\":{\"position\":[33,0,0]}}" });
        const origin = try world.createNamedEntity("Origin");
        try world.setComponent(origin, components.FloatingOrigin, .{ .focus = walker, .threshold = 16, .cell = 16 });
        try ops.setPlayState(.playing);
        try ops.step(2);
        // Its origin is two cells out: where a scene stands that joins now says what its file is counted from.
        try expectEqual(@as(i32, 2), floating_origin.stateOf(world).?.origin[0]);
        const save = try StateSnapshot.capture(allocator, session);
        defer save.destroy(session);

        var digests: [2]u64 = undefined;
        for (&digests, [_]bool{ false, true }) |*digest, guessed_wrong| {
            if (guessed_wrong) {
                world.getComponentMut(door, components.Transform).?.position[1] = 1;
                try ops.step(1);
                try expectEqual(@as(i32, 3), floating_origin.stateOf(world).?.origin[0]);
                if (started) session.resumeGameAfterLoad();
                try save.restore(session);
            }
            world.getComponentMut(door, components.Transform).?.position[1] = 2;
            try ops.step(3);
            const bridge = session.findEntityByName("Bridge") orelse return error.TheSceneDidNotJoin;
            try expectEqual(@as(f32, -32), world.getComponent(bridge, components.Transform).?.position[0]);
            digest.* = session.stateDigest();
            try save.restore(session);
        }
        try expectEqual(digests[0], digests[1]);

        // What Play had kept of the scene went with that load. No save takes the running game for the scene, and
        // Stop finds it in its file.
        try std.testing.expectError(error.PlayInProgress, ops.saveScene(session.project.defaultScenePath()));
        try ops.setPlayState(.stopped);
        const opened = try Session.open(allocator, std.testing.io, project.root);
        defer opened.deinit();
        try opened.loadDefaultScene();
        try expectEqualStrings(opened.scene_path.?, session.scene_path.?);
        try expectEqual(opened.stateDigest(), session.stateDigest());
    }
}

/// How often each machine's scenes were seen to change.
const Changes = struct {
    last: [2]u64 = @splat(0),
    seen: [2]usize = @splat(0),

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Changes = @ptrCast(@alignCast(ctx));
        var hash = std.hash.Wyhash.init(session.scene_set.count);
        for (session.scene_set.slice()) |*loaded| hash.update(loaded.getPath());
        const now = hash.final();
        self.seen[slot - 1] += @intFromBool(now != self.last[slot - 1]);
        self.last[slot - 1] = now;
    }
};

test "a rollback match stays in sync when its players' keys change the scenes" {
    var project = try test_project.create();
    defer project.deinit();
    // Jump: this scene again. Fire held for eight ticks: the other one. Left: a bridge comes or goes.
    const rules = looks ++
        \\local held, tick = { 0, 0 }, 0
        \\function on_update(self)
        \\  tick = tick + 1
        \\  look(self, tick)
        \\  for slot = 1, 2 do
        \\    local keys = zigame.input.player(slot)
        \\    held[slot] = keys.action("fire") and held[slot] + 1 or 0
        \\    if held[slot] == 8 then zigame.scene.load(OTHER) end
        \\    if keys.pressed("jump") then zigame.scene.load(zigame.scene.loaded()[1]) end
        \\    if keys.pressed("left") then
        \\      if #zigame.scene.loaded() == 1 then zigame.scene.load("scenes/more.json", "additive") else zigame.scene.unload("scenes/more.json") end
        \\    end
        \\  end
        \\end
    ;
    try write(project.root, "scripts/first.lua", "local OTHER = \"scenes/next.json\"\n" ++ rules);
    try write(project.root, "scripts/next.lua", "local OTHER = \"scenes/first.json\"\n" ++ rules);
    try write(project.root, "scenes/more.json", more_scene);
    try write(project.root, "scenes/next.json", next_scene);
    try write(project.root, "scenes/first.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "Game", "parent": null, "components": { "Transform": {}, "Script": { "path": "scripts/first.lua" } } },
        \\  { "id": 1, "name": "Tower", "parent": null, "components": { "Transform": { "position": [3, 0, 0] } } } ] }
    );
    var changes = Changes{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .rollback,
        .scene = "scenes/first.json",
        .ticks = 300,
        .digest_interval = 5,
        .conditions = .{ .latency_ms = 90, .jitter_ms = 40, .loss_percent = 10 },
        .input_rate = 0.3,
        .seed = 3,
        .watch = .{ .ctx = &changes, .call = Changes.watch },
    });
    defer report.deinit(allocator);
    std.debug.print("a match whose scenes come and go: {d} and {d} changes, {d} and {d} ticks run again, in sync {}\n", .{ changes.seen[0], changes.seen[1], report.peers[0].resimulated, report.peers[1].resimulated, report.in_sync });
    try expect(changes.seen[0] > 5 and report.peers[0].resimulated > 50);
    try expect(report.in_sync);
}

/// How often a load was the last a frame did, and how often the scene that came
/// did not go at full speed.
const Loads = struct {
    seen: usize = 0,
    slow: usize = 0,

    fn watch(ctx: *anyopaque, _: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Loads = @ptrCast(@alignCast(ctx));
        if (session.play_state != .stopped) return;
        self.seen += 1;
        self.slow += @intFromBool(session.time_scale != 1);
    }
};

test "a rollback match stays in sync when its players' keys change how fast the game goes, and the next scene goes at full speed" {
    var project = try test_project.create();
    defer project.deinit();
    try write(project.root, "scripts/speed.lua",
        \\function on_update(self)
        \\  for slot = 1, 2 do
        \\    local keys = zigame.input.player(slot)
        \\    if keys.pressed("jump") or keys.pressed("fire") then
        \\      zigame.time.set_scale(zigame.time.scale() == 1 and 0.5 or 1)
        \\    end
        \\    if keys.pressed("left") then zigame.scene.load("scenes/speed.json") end
        \\  end
        \\  local x, y, z = self:position()
        \\  self:set_position(x + zigame.time.scale(), y, z)
        \\end
    );
    try write(project.root, "scenes/speed.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "Game", "parent": null, "components": { "Transform": {}, "Script": { "path": "scripts/speed.lua" } } } ] }
    );
    var loads = Loads{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .rollback,
        .scene = "scenes/speed.json",
        .ticks = 300,
        .digest_interval = 5,
        .conditions = .{ .latency_ms = 90, .jitter_ms = 40, .loss_percent = 10 },
        .input_rate = 0.3,
        .seed = 3,
        .watch = .{ .ctx = &loads, .call = Loads.watch },
    });
    defer report.deinit(allocator);
    std.debug.print("a match whose speed changes: {d} loads, {d} ticks run again, in sync {}\n", .{ loads.seen, report.peers[0].resimulated, report.in_sync });
    try expect(report.peers[0].resimulated > 50 and loads.seen > 3);
    try expect(report.in_sync);
    try expectEqual(@as(usize, 0), loads.slow);
}

/// A floor to run along, two runners, a ball in their way, an origin that keeps to the first of them,
/// and a sheet that falls beside them: left behind it stays behind, where a cape's pins pull it along.
const long_scene =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Floor", "parent": null, "components": { "Transform": { "position": [0, -0.5, 0] }, "RigidBody": { "motion": "static" }, "Collider": { "shape": "box", "size": [300, 0.5, 8] } } },
    \\  { "id": 1, "name": "One", "parent": null, "components": { "Transform": { "position": [0, 1, 0] }, "CharacterBody": {}, "PlayerSlot": { "slot": 1 }, "Script": { "path": "scripts/run.lua" } } },
    \\  { "id": 2, "name": "Sheet", "parent": null, "components": { "Transform": { "position": [0, 40, 6] }, "Cloth": { "cols": 4, "rows": 4, "pin_mode": "none", "collide_world": false } } },
    \\  { "id": 3, "name": "Two", "parent": null, "components": { "Transform": { "position": [0, 1, 4] }, "CharacterBody": {}, "PlayerSlot": { "slot": 2 }, "Script": { "path": "scripts/run.lua" } } },
    \\  { "id": 4, "name": "Ball", "parent": null, "components": { "Transform": { "position": [6, 0.5, 0] }, "RigidBody": {}, "Collider": { "shape": "sphere", "radius": 0.5 } } },
    \\  { "id": 5, "name": "Origin", "parent": null, "components": { "FloatingOrigin": { "focus": 1, "threshold": 16, "cell": 16 } } } ] }
;

/// Both run on, and let go so often that the other machine guesses wrong around every move of the origin.
const Run = struct {
    /// How often each machine's origin has moved, and the farthest any of the sheet was from its place
    /// along the floor.
    shifts: [2]u32 = @splat(0),
    farthest: f32 = 0,

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        const button = InputFrame.buttonIndex(&session.input_map, "right") orelse return null;
        return .{ .buttons = @as(u64, @intFromBool((tick + 5 * slot) % 13 < 9)) << button };
    }

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Run = @ptrCast(@alignCast(ctx));
        self.shifts[slot - 1] = if (floating_origin.stateOf(&session.world)) |state| state.shifts else 0;
        const floor = session.findEntityByName("Floor") orelse return;
        const sheet = session.cloths.instanceOf(session.findEntityByName("Sheet") orelse return) orelse return;
        const at = session.world.getComponent(floor, components.Transform).?.position[0];
        for (sheet.sim.positions) |place| self.farthest = @max(self.farthest, @abs(place[0] - at));
    }
};

test "a rollback match runs out of the middle of the world: its origin moves on both machines alike, and what each machine drapes stays in its place" {
    var project = try test_project.create();
    defer project.deinit();
    try write(project.root, "scenes/long.json", long_scene);
    try write(project.root, "scripts/run.lua",
        \\function on_update(self)
        \\  local runs = zigame.input.player(self:get("PlayerSlot").slot).action("right")
        \\  zigame.physics.move(self.id, { x = runs and 12 or 0, y = 0, z = 0 })
        \\end
    );
    var both = Run{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .rollback,
        .scene = "scenes/long.json",
        .ticks = 600,
        .digest_interval = 5,
        .input_delay = 1,
        .conditions = .{ .latency_ms = 90, .jitter_ms = 20, .loss_percent = 5 },
        .seed = 9,
        .drive = .{ .ctx = &both, .call = Run.drive },
        .watch = .{ .ctx = &both, .call = Run.watch },
    });
    defer report.deinit(allocator);
    std.debug.print("a match in a long world: the origin moved {d} and {d} times, {d} and {d} ticks run again, the sheet {d:.2} m off at most, in sync {}\n", .{ both.shifts[0], both.shifts[1], report.peers[0].resimulated, report.peers[1].resimulated, both.farthest, report.in_sync });
    try expect(report.refusal == null and report.in_sync);
    try expectEqual(report.peers[0].final_digest, report.peers[1].final_digest);
    try expectEqual(both.shifts[0], both.shifts[1]);
    try expect(both.shifts[0] > 3 and report.peers[1].resimulated > 200);
    // It is a metre wide.
    try expect(both.farthest > 0.4 and both.farthest < 4);
}

/// A load that hangs on a rope, and a script that begins the level again.
const hoist_scene =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Load", "parent": null, "components": { "Transform": { "position": [0, 2, 0] }, "RigidBody": { "mass": 5 }, "Collider": { "shape": "sphere", "radius": 0.4 } } },
    \\  { "id": 1, "name": "Crane", "parent": null, "components": { "Transform": { "position": [0, 5, 0] }, "Rope": { "target": 0, "length": 2.8, "segments": 5 } } },
    \\  { "id": 2, "name": "Game", "parent": null, "components": { "Transform": {}, "Script": { "path": "scripts/again.lua" } } } ] }
;

test "a rope hangs as it did when the first ticks of a level that began again are taken back" {
    var project = try test_project.create();
    defer project.deinit();
    try write(project.root, "scenes/hoist.json", hoist_scene);
    try write(project.root, "scripts/again.lua",
        \\local tick = 0
        \\function on_update(self)
        \\  tick = tick + 1
        \\  if tick == 6 then zigame.scene.load("scenes/hoist.json") end
        \\end
    );
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    const ops = session.ops();
    try ops.loadScene("scenes/hoist.json");
    try ops.setPlayState(.playing);
    try state_snapshot.begin(session);
    defer state_snapshot.end(session);
    // Every tick is taken back once. A level that has just begun has no body in it yet, so its save copied no
    // memory: what the ropes' table has held since is not to come out of it.
    for (0..20) |_| {
        const save = try StateSnapshot.capture(allocator, session);
        defer save.destroy(session);
        try ops.step(2);
        const first = session.stateDigest();
        try save.restore(session);
        try ops.step(2);
        try expectEqual(first, session.stateDigest());
        try save.restore(session);
        try ops.step(1);
    }
}
