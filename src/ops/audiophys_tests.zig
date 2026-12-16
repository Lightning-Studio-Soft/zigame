//! **Phase 17's audio and physics, through the Session** — the doors a person,
//! the agent and a test share (`spawn`, `set_physics_settings`, `inject_input`,
//! `step`, `events`, `get_buses`) and the real engines behind them. Each test is
//! a scenario with a number at the end: how blocked a sound is behind a real
//! wall, how far a car drove on a held key, which event a snapped joint left in
//! the trace, and a whole scene of the new systems stepping to the same state
//! digest twice.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const wav = @import("../audio/wav.zig");
const ragdoll = @import("../physics/ragdoll.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// A throwaway project (the `empty` template) with `assets/tone.wav`, opened.
const Scene = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(two_d: bool) !Scene {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Feel", .{ .git = false });
        project.deinit();
        const assets = try std.fs.path.join(allocator, &.{ root, "assets" });
        defer allocator.free(assets);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, assets);
        const clip = try std.fs.path.join(allocator, &.{ root, "assets", "tone.wav" });
        defer allocator.free(clip);
        try wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 2.0, 200);
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        if (two_d) try session.ops().setPhysicsSettings("{\"mode\":\"2d\"}");
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Scene) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn spawn(self: *Scene, name: []const u8, json: []const u8) !Entity {
        return self.session.ops().spawn(.{ .name = name, .components_json = json });
    }

    /// RMS of the next 800 frames of the (no-device) mix.
    fn listen(self: *Scene) !f64 {
        var block: [800 * 2]f32 = undefined;
        if (self.session.audio.?.readFrames(&block) != 800) return error.ShortRead;
        var sum: f64 = 0;
        for (block) |sample| sum += @as(f64, sample) * @as(f64, sample);
        return @sqrt(sum / block.len);
    }
};

/// Ears at the origin, a looping tone 8 m away with `AudioOcclusion`, and —
/// when `wall` names a JSON body — something 4 m away between them.
fn occlusionScene(scene: *Scene, wall: ?[]const u8) !Entity {
    _ = try scene.spawn("Ears", "{\"Transform\":{\"position\":[0,0,0]},\"AudioListener\":{}}");
    const speaker = try scene.spawn("Speaker", "{\"Transform\":{\"position\":[8,0,0]},\"AudioSource\":{\"clip\":\"assets/tone.wav\",\"looping\":true},\"AudioOcclusion\":{\"smoothing\":0}}");
    if (wall) |body| _ = try scene.spawn("Wall", body);
    return speaker;
}

const solid_wall = "{\"Transform\":{\"position\":[4,0,0]},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[0.2,3,3]}}";
const trigger_wall = "{\"Transform\":{\"position\":[4,0,0]},\"RigidBody\":{\"motion\":\"static\",\"is_trigger\":true},\"Collider\":{\"shape\":\"box\",\"size\":[0.2,3,3]}}";

/// Play `frames`, then answer the speaker's occlusion and the mix's RMS.
fn playAndListen(scene: *Scene, speaker: Entity, frames: u32) !struct { occlusion: f32, rms: f64 } {
    try scene.session.ops().step(frames);
    const rms = try scene.listen();
    return .{ .occlusion = scene.session.audio.?.occlusionOf(speaker).?, .rms = rms };
}

test "a real wall between the listener and a sound blocks it — occlusion 1, the mix at 0.39 — in both engines" {
    for ([_]bool{ false, true }) |two_d| {
        var open_scene = try Scene.init(two_d);
        defer open_scene.deinit();
        const open_speaker = try occlusionScene(&open_scene, null);
        const open = try playAndListen(&open_scene, open_speaker, 5);

        var walled_scene = try Scene.init(two_d);
        defer walled_scene.deinit();
        const walled_speaker = try occlusionScene(&walled_scene, solid_wall);
        const walled = try playAndListen(&walled_scene, walled_speaker, 5);

        try std.testing.expectEqual(@as(f32, 0), open.occlusion);
        try std.testing.expectEqual(@as(f32, 1), walled.occlusion);
        try expect(open.rms > 0.05);
        // 200 Hz under a 1.2 kHz cutoff: the default blocked gain, 0.4, times
        // the low-pass's 0.97.
        const ratio = walled.rms / open.rms;
        try expect(ratio > 0.36 and ratio < 0.41);
    }
}

test "a trigger in the way does not block, and nothing blocks while stopped" {
    var scene = try Scene.init(false);
    defer scene.deinit();
    const speaker = try occlusionScene(&scene, trigger_wall);
    try expect((try playAndListen(&scene, speaker, 5)).occlusion == 0);

    var stopped = try Scene.init(false);
    defer stopped.deinit();
    const stopped_speaker = try occlusionScene(&stopped, solid_wall);
    // Stopped, audio still syncs, but there are no bodies to be in the way.
    for (0..3) |_| stopped.session.tick(Session.fixed_dt);
    try std.testing.expectEqual(@as(f32, 0), stopped.session.audio.?.occlusionOf(stopped_speaker).?);
}

test "no character blocks a sound — not the listener's own, not another — in either engine" {
    for ([_]bool{ false, true }) |two_d| {
        var scene = try Scene.init(two_d);
        defer scene.deinit();
        // The ears are a character standing at the origin: a capsule around
        // them; another character stands between them and the sound.
        _ = try scene.spawn("Player", "{\"Transform\":{\"position\":[0,0,0]},\"AudioListener\":{},\"CharacterBody\":{\"gravity_scale\":0}}");
        _ = try scene.spawn("Passer-by", "{\"Transform\":{\"position\":[4,0,0]},\"CharacterBody\":{\"gravity_scale\":0}}");
        const speaker = try scene.spawn("Speaker", "{\"Transform\":{\"position\":[8,0,0]},\"AudioSource\":{\"clip\":\"assets/tone.wav\",\"looping\":true},\"AudioOcclusion\":{\"smoothing\":0}}");
        try expect((try playAndListen(&scene, speaker, 5)).occlusion == 0);
    }
}

test "get_buses reads the live meters of a playing session" {
    var scene = try Scene.init(false);
    defer scene.deinit();
    _ = try occlusionScene(&scene, null);
    try scene.session.ops().step(3);
    _ = try scene.listen();
    _ = try scene.listen();
    _ = try scene.listen();
    const buses = try scene.session.ops().getBuses(allocator);
    defer Session.freeBuses(allocator, buses);
    var sfx: ?api.BusVolume = null;
    for (buses) |bus| {
        if (std.mem.eql(u8, bus.name, "sfx")) sfx = bus;
    }
    try expect(sfx.?.rms > 0.05);
    try expect(sfx.?.peak >= sfx.?.rms);
    try expect(buses[0].rms > 0.05);
}

test "a car drives on a held Vertical: the input map's action, the behaviour phase, the vehicle" {
    var scene = try Scene.init(false);
    defer scene.deinit();
    _ = try scene.spawn("Ground", "{\"Transform\":{},\"RigidBody\":{\"motion\":\"static\",\"friction\":1},\"Collider\":{\"shape\":\"plane\"}}");
    const car = try scene.spawn("Car", "{\"Transform\":{\"position\":[0,1,0]},\"RigidBody\":{\"mass\":1200},\"Collider\":{\"shape\":\"box\",\"size\":[0.9,0.3,2.0]},\"Vehicle\":{}}");
    try scene.session.ops().step(60);
    const parked = scene.session.world.getComponent(car, Transform).?.position;
    try scene.session.ops().injectInput(.{ .kind = .action, .name = "Vertical", .phase = .hold, .value = 1 });
    try scene.session.ops().step(180);
    const moved = scene.session.world.getComponent(car, Transform).?.position;
    try expect(parked[2] - moved[2] > 5);
    const vehicle = scene.session.world.getComponent(car, components.Vehicle).?;
    try expect(vehicle.throttle == 1);
    try expect(vehicle.speed > 3);
}

test "a joint that snaps leaves `broke` in the event trace" {
    var scene = try Scene.init(false);
    defer scene.deinit();
    const weight = try scene.spawn("Weight", "{\"Transform\":{\"position\":[0,5,0]},\"RigidBody\":{\"mass\":10},\"Collider\":{\"shape\":\"box\",\"size\":[0.25,0.25,0.25]},\"Joint\":{\"kind\":\"point\",\"anchor\":[0,1,0],\"break_force\":50}}");
    try scene.session.ops().step(30);
    try expect(scene.session.world.getComponent(weight, components.Joint).?.broken);
    const events = try scene.session.ops().events(allocator, .{ .kind = "script_event", .entity = weight });
    defer Session.freeEventRecords(allocator, events);
    var broke: usize = 0;
    for (events) |event| {
        if (std.mem.indexOf(u8, event.detail_json, "\"broke\"") != null) broke += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), broke);
}

test "make_ragdoll writes eleven jointed bodies under one root, and refuses what it cannot build" {
    var scene = try Scene.init(false);
    defer scene.deinit();
    const ops = scene.session.ops();
    // Its feet a metre above the floor: Play drops it.
    const root = try ops.makeRagdoll(.{ .position = .{ 2, 1, -3 }, .name = "Dummy" });
    try std.testing.expectEqualStrings("Dummy", scene.session.world.getName(root).?);
    try std.testing.expectEqual(math.vec3(2, 1, -3), scene.session.world.getComponent(root, Transform).?.position);
    var bodies: usize = 0;
    var joints: usize = 0;
    var iter = scene.session.world.entityIterator();
    while (iter.next()) |entity| {
        if (scene.session.world.getParent(entity) != root) continue;
        if (scene.session.world.getComponent(entity, components.RigidBody) != null) bodies += 1;
        if (scene.session.world.getComponent(entity, components.Joint) != null) joints += 1;
    }
    try std.testing.expectEqual(@as(usize, 11), bodies);
    try std.testing.expectEqual(@as(usize, 10), joints);
    try std.testing.expectError(error.InvalidField, ops.makeRagdoll(.{ .height = 0.1 }));
    try std.testing.expectError(error.InvalidField, ops.makeRagdoll(.{ .mass = -1 }));
    try std.testing.expectError(error.NotFound, ops.makeRagdoll(.{ .parent = 9999 }));
    // Press Play and it falls: the pelvis ends at least the metre lower.
    _ = try scene.spawn("Ground", "{\"Transform\":{},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"plane\"}}");
    var pelvis: Entity = 0;
    var children = scene.session.world.entityIterator();
    while (children.next()) |entity| {
        const name = scene.session.world.getName(entity) orelse continue;
        if (std.mem.eql(u8, name, "Pelvis") and scene.session.world.getParent(entity) == root) pelvis = entity;
    }
    const standing = scene.session.world.getComponent(pelvis, Transform).?.position[1];
    try ops.step(240);
    try expect(scene.session.world.getComponent(pelvis, Transform).?.position[1] < standing - 0.9);
}

/// A scene with every new system at once: a pendulum, a pool with a float, a
/// car and a ragdoll. Answers the digest after every one of `frames` steps.
fn feelDigests(frames: usize, out: []u64) !void {
    var scene = try Scene.init(false);
    defer scene.deinit();
    _ = try scene.spawn("Ground", "{\"Transform\":{},\"RigidBody\":{\"motion\":\"static\",\"friction\":1},\"Collider\":{\"shape\":\"plane\"}}");
    _ = try scene.spawn("Bob", "{\"Transform\":{\"position\":[-6,4,0]},\"RigidBody\":{},\"Collider\":{\"shape\":\"sphere\",\"radius\":0.25},\"Joint\":{\"kind\":\"point\",\"anchor\":[-1.5,0,0]}}");
    _ = try scene.spawn("Pool", "{\"Transform\":{\"position\":[8,1,0]},\"Buoyancy\":{\"size\":[3,1,3],\"buoyancy\":2}}");
    _ = try scene.spawn("Float", "{\"Transform\":{\"position\":[8,4,0]},\"RigidBody\":{\"mass\":2},\"Collider\":{\"shape\":\"sphere\",\"radius\":0.4}}");
    _ = try scene.spawn("Car", "{\"Transform\":{\"position\":[0,1,8]},\"RigidBody\":{\"mass\":1200},\"Collider\":{\"shape\":\"box\",\"size\":[0.9,0.3,2.0]},\"Vehicle\":{}}");
    _ = try ragdoll.spawnHumanoid(&scene.session.world, .{ .at = math.vec3(0, 1, -6) });
    try scene.session.ops().injectInput(.{ .kind = .action, .name = "Vertical", .phase = .hold, .value = 1 });
    for (out[0..frames]) |*digest| {
        try scene.session.ops().step(1);
        digest.* = scene.session.stateDigest();
    }
}

test "a scene of joints, a pool, a car and a ragdoll steps to the same state digest twice" {
    const frames = 240;
    var first: [frames]u64 = undefined;
    var second: [frames]u64 = undefined;
    try feelDigests(frames, &first);
    try feelDigests(frames, &second);
    try std.testing.expectEqualSlices(u64, &first, &second);
    // …and the world really moved (the digest is not stuck on a still frame).
    try expect(first[0] != first[frames - 1]);
}
