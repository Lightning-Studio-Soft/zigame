//! **A character rides what it stands on** (docs/PHYSICS.md -> "Moving
//! platforms"), through the Session the way a game runs it: a `Mover` (or a
//! script, or the solver) moves a body, a `CharacterBody` stands on it, and the
//! TRANSFORMS — what the renderer draws — are measured every frame.
//!
//! The report that started it (2026-10-14, playing a game made through
//! zigame): "on the moving platform while standing still the fox moves instead
//! of following the platform and staying on same spot in the platform". Each
//! test runs in both engines (Jolt 3D, Box2D 2D) unless the motion has no
//! meaning in a plane (a turntable).
const std = @import("std");
const ops_mod = @import("ops.zig");
const math = @import("../math/vec.zig");
const physics = @import("../physics/physics.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const Entity = @import("../ecs/sparse_set.zig").Entity;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// Both engines, in the order the failures read best.
const engines = [_]physics.Engine{ .three_d, .two_d };

/// How far a rider standing still may wander from the spot it stood on, in
/// metres: "within millimetres".
const still_tolerance: f32 = 0.005;

/// One entity of a scene, as `spawn` takes it.
const Spawn = struct { name: []const u8, json: []const u8 };

/// A throwaway project (the `empty` template) with `entities` spawned into its
/// scene, opened in a Session on `engine` and playing.
const Rig = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(engine: physics.Engine, entities: []const Spawn) !Rig {
        return initWithFiles(engine, entities, &.{});
    }

    /// `files`: project-relative paths and their text, written before the
    /// Session opens (a script a platform runs).
    fn initWithFiles(engine: physics.Engine, entities: []const Spawn, files: []const Spawn) !Rig {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Ride", .{ .git = false });
        for (files) |file| try project.writeFile(file.name, file.json);
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const ops = session.ops();
        if (engine == .two_d) try ops.setPhysicsSettings("{\"mode\":\"2d\"}");
        for (entities) |spawned| _ = try ops.spawn(.{ .name = spawned.name, .components_json = spawned.json });
        try ops.setPlayState(.playing);
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Rig) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn entity(self: *Rig, name: []const u8) !Entity {
        return self.session.findEntityByName(name) orelse error.EntityMissing;
    }

    /// The entity's Transform as the frame left it: what is drawn.
    fn transform(self: *Rig, name: []const u8) !Transform {
        return self.session.world.getComponent(try self.entity(name), Transform).?.*;
    }

    fn position(self: *Rig, name: []const u8) !math.Vec {
        return (try self.transform(name)).position;
    }

    fn rotationOf(self: *Rig, name: []const u8) !math.Quat {
        return (try self.transform(name)).rotation;
    }

    /// Where `rider` is relative to `platform`, in the platform's own frame.
    fn offset(self: *Rig, rider: []const u8, floor_name: []const u8) !math.Vec {
        const floor = try self.transform(floor_name);
        return math.rotate(conjugate(floor.rotation), try self.position(rider) - floor.position);
    }

    fn grounded(self: *Rig, name: []const u8) !bool {
        return self.session.world.getComponent(try self.entity(name), components.CharacterBody).?.grounded;
    }

    fn step(self: *Rig, frames: u32) !void {
        try self.session.ops().step(frames);
    }

    fn simulation(self: *Rig) *physics.PhysicsWorld {
        return self.session.physics.?;
    }
};

/// A unit quaternion's inverse.
fn conjugate(quat: math.Quat) math.Quat {
    return .{ -quat[0], -quat[1], -quat[2], quat[3] };
}

/// The distance between two offsets, all three axes.
fn apart(first: math.Vec, second: math.Vec) f32 {
    const difference = first - second;
    return @sqrt(difference[0] * difference[0] + difference[1] * difference[1] + difference[2] * difference[2]);
}

/// The default 1.8 m character, standing 1 cm above a platform whose top is at
/// y = 0.25 (a box of half-height 0.25 centred at y = 0), at `x`, `z`.
fn walkerAt(comptime x: []const u8, comptime z: []const u8) Spawn {
    return .{ .name = "Walker", .json = "{\"Transform\":{\"position\":[" ++ x ++ ",1.16," ++ z ++ "]},\"CharacterBody\":{}}" };
}

/// A kinematic platform with `extra` components, its box `half` wide.
fn platform(comptime half: []const u8, comptime extra: []const u8) Spawn {
    return .{ .name = "Platform", .json = "{\"Transform\":{\"position\":[0,0,0]},\"RigidBody\":{\"motion\":\"kinematic\"},\"Collider\":{\"shape\":\"box\",\"size\":[" ++ half ++ ",0.25," ++ half ++ "]}" ++ extra ++ "}" };
}

/// Stand still on the platform for `frames` and answer the farthest the rider
/// got from the spot it stood on, after `settle` frames to land.
fn worstDrift(rig: *Rig, settle: u32, frames: u32) !f32 {
    try rig.step(settle);
    const start = try rig.offset("Walker", "Platform");
    var worst: f32 = 0;
    for (0..frames) |_| {
        try rig.step(1);
        worst = @max(worst, apart(try rig.offset("Walker", "Platform"), start));
        try expect(try rig.grounded("Walker"));
    }
    return worst;
}

fn report(comptime what: []const u8, engine: physics.Engine, measured: f32) void {
    std.debug.print("{s} ({s}): {d:.5} m\n", .{ what, @tagName(engine), measured });
}

test "standing still on a platform that slides sideways, the rider stays on its spot, within millimetres" {
    for (engines) |engine| {
        // The Drift of the game that found it: 3 m either way every 7 s, 2.7 m/s at the middle.
        var rig = try Rig.init(engine, &.{
            platform("1.5", ",\"Mover\":{\"mode\":\"oscillate\",\"axis\":[1,0,0],\"amplitude\":3,\"period\":7}"),
            walkerAt("0.4", "0.3"),
        });
        defer rig.deinit();
        const worst = try worstDrift(&rig, 20, 420);
        if (worst >= still_tolerance) report("sideways drift", engine, worst);
        try expect(worst < still_tolerance);
    }
}

test "standing still on a platform that travels a long way in one direction, the rider stays on its spot" {
    for (engines) |engine| {
        // 3 m/s for eight seconds: 24 m, where an error proportional to the
        // distance (a platform damped short of its Transform while its rider
        // is carried at the velocity it was given) shows as centimetres.
        var rig = try Rig.init(engine, &.{
            platform("1.5", ",\"Mover\":{\"mode\":\"waypoints\",\"speed\":3,\"loop\":\"once\",\"points\":[{\"position\":[0,0,0]},{\"position\":[60,0,0]}]}"),
            walkerAt("0.4", "0.3"),
        });
        defer rig.deinit();
        const worst = try worstDrift(&rig, 20, 480);
        try expect((try rig.position("Platform"))[0] > 20);
        if (worst >= still_tolerance) report("long ride drift", engine, worst);
        try expect(worst < still_tolerance);
    }
}

test "on a lift going up and down, the rider neither floats above it nor sinks into it" {
    for (engines) |engine| {
        // 2 m either way every 4 s: 3.1 m/s at the middle, both directions.
        var rig = try Rig.init(engine, &.{
            platform("1.5", ",\"Mover\":{\"mode\":\"oscillate\",\"axis\":[0,1,0],\"amplitude\":2,\"period\":4}"),
            walkerAt("0.4", "0.3"),
        });
        defer rig.deinit();
        const worst = try worstDrift(&rig, 20, 480);
        if (worst >= still_tolerance) report("lift drift", engine, worst);
        try expect(worst < still_tolerance);
    }
}

test "a turning platform carries its rider round and turns it with it" {
    // A turntable only means something in 3D; the 2D half of rotation (a
    // platform that tilts) is in physics/moving_platform_tests.zig.
    var rig = try Rig.init(.three_d, &.{
        platform("2", ",\"Mover\":{\"mode\":\"rotate\",\"axis\":[0,1,0],\"degrees_per_second\":60}"),
        walkerAt("1.2", "0"),
    });
    defer rig.deinit();
    try rig.step(20);
    const start = try rig.offset("Walker", "Platform");
    const facing = math.qmul(try rig.rotationOf("Walker"), conjugate(try rig.rotationOf("Platform")));
    var worst: f32 = 0;
    var worst_turn: f32 = 0;
    for (0..360) |_| {
        try rig.step(1);
        worst = @max(worst, apart(try rig.offset("Walker", "Platform"), start));
        const now = math.qmul(try rig.rotationOf("Walker"), conjugate(try rig.rotationOf("Platform")));
        const dot = @abs(now[0] * facing[0] + now[1] * facing[1] + now[2] * facing[2] + now[3] * facing[3]);
        worst_turn = @max(worst_turn, std.math.radiansToDegrees(2 * std.math.acos(@min(dot, 1))));
    }
    if (worst >= still_tolerance) report("turntable drift", .three_d, worst);
    if (worst_turn >= 0.5) std.debug.print("turntable facing: {d:.3} degrees\n", .{worst_turn});
    try expect(worst < still_tolerance);
    // It faces the same way ON the platform: a full turn of the platform in
    // six seconds turned the character a full turn too.
    try expect(worst_turn < 0.5);
}

test "a PlayerController that keeps its own facing turns with the turntable too" {
    // `third_person` writes the body's rotation from the yaw it keeps, every
    // frame; without `ground_turn` it would undo the platform's turn.
    var rig = try Rig.init(.three_d, &.{
        platform("2", ",\"Mover\":{\"mode\":\"rotate\",\"axis\":[0,1,0],\"degrees_per_second\":60}"),
        .{ .name = "Walker", .json = "{\"Transform\":{\"position\":[1.2,1.16,0]},\"CharacterBody\":{},\"PlayerController\":{\"preset\":\"third_person\"}}" },
    });
    defer rig.deinit();
    try rig.step(20);
    const facing = math.qmul(try rig.rotationOf("Walker"), conjugate(try rig.rotationOf("Platform")));
    var worst_turn: f32 = 0;
    for (0..360) |_| {
        try rig.step(1);
        const now = math.qmul(try rig.rotationOf("Walker"), conjugate(try rig.rotationOf("Platform")));
        const dot = @abs(now[0] * facing[0] + now[1] * facing[1] + now[2] * facing[2] + now[3] * facing[3]);
        worst_turn = @max(worst_turn, std.math.radiansToDegrees(2 * std.math.acos(@min(dot, 1))));
    }
    if (worst_turn >= 0.5) std.debug.print("controller on a turntable: facing {d:.3} degrees off\n", .{worst_turn});
    try expect(worst_turn < 0.5);
}

/// A platform walking a long straight path at a constant 2 m/s.
const conveyor = platform("1.5", ",\"Mover\":{\"mode\":\"waypoints\",\"speed\":2,\"loop\":\"once\",\"points\":[{\"position\":[0,0,0]},{\"position\":[60,0,0]}]}");

test "a jump off a moving platform keeps the platform's speed and lands back on the same spot" {
    for (engines) |engine| {
        var rig = try Rig.init(engine, &.{ conveyor, walkerAt("0.3", "0.2") });
        defer rig.deinit();
        try rig.step(30);
        const start = try rig.offset("Walker", "Platform");
        const walker = try rig.entity("Walker");
        try expect(rig.simulation().jump(walker, 5));
        // Up, over, down: a second in the air at 5 m/s.
        var left_ground = false;
        var frames: u32 = 0;
        while (frames < 150) : (frames += 1) {
            try rig.step(1);
            if (!try rig.grounded("Walker")) left_ground = true;
            if (left_ground and try rig.grounded("Walker")) break;
        }
        try expect(left_ground);
        try rig.step(3);
        try expect(try rig.grounded("Walker"));
        // The platform went 2 m while the rider was up; so did the rider.
        const landed = apart(try rig.offset("Walker", "Platform"), start);
        if (landed >= 0.01) report("jump landed off its spot by", engine, landed);
        try expect(landed < 0.01);
    }
}

test "a jump from a rising lift rises as high above the lift as a jump from the ground does" {
    for (engines) |engine| {
        var peaks: [2]f32 = undefined;
        for ([_]bool{ false, true }, 0..) |rising, index| {
            // 1.5 m/s up, steadily, for twenty seconds; or a platform that stays put.
            var rig = try Rig.init(engine, &.{
                if (rising)
                    platform("1.5", ",\"Mover\":{\"mode\":\"waypoints\",\"speed\":1.5,\"loop\":\"once\",\"points\":[{\"position\":[0,0,0]},{\"position\":[0,30,0]}]}")
                else
                    platform("1.5", ""),
                walkerAt("0.3", "0.2"),
            });
            defer rig.deinit();
            try rig.step(30);
            const start = (try rig.offset("Walker", "Platform"))[1];
            try expect(rig.simulation().jump(try rig.entity("Walker"), 4));
            var peak: f32 = 0;
            for (0..90) |_| {
                try rig.step(1);
                peak = @max(peak, (try rig.offset("Walker", "Platform"))[1] - start);
            }
            peaks[index] = peak;
        }
        // 4 m/s against gravity is 0.82 m; the lift's 1.5 m/s is the rider's too.
        if (@abs(peaks[1] - peaks[0]) >= 0.02) std.debug.print("jump peaks ({s}): still {d:.4} m, rising lift {d:.4} m\n", .{ @tagName(engine), peaks[0], peaks[1] });
        try expect(peaks[0] > 0.7);
        try expect(@abs(peaks[1] - peaks[0]) < 0.02);
    }
}

test "walking on a moving platform walks relative to it" {
    for (engines) |engine| {
        var rig = try Rig.init(engine, &.{
            platform("3", ",\"Mover\":{\"mode\":\"waypoints\",\"speed\":2,\"loop\":\"once\",\"points\":[{\"position\":[0,0,0]},{\"position\":[60,0,0]}]}"),
            walkerAt("-1", "0.2"),
        });
        defer rig.deinit();
        try rig.step(30);
        const start = try rig.offset("Walker", "Platform");
        const walker = try rig.entity("Walker");
        // 1.5 m/s forward along the platform's travel, for a second.
        try expect(rig.simulation().move(walker, math.vec3(1.5, 0, 0)));
        try rig.step(60);
        try expect(rig.simulation().move(walker, math.vec3_zero));
        try rig.step(10);
        const walked = try rig.offset("Walker", "Platform") - start;
        if (@abs(walked[0] - 1.5) >= 0.03 or @abs(walked[2]) >= still_tolerance) std.debug.print("walked ({s}): {d:.4} {d:.4} {d:.4}\n", .{ @tagName(engine), walked[0], walked[1], walked[2] });
        try expect(@abs(walked[0] - 1.5) < 0.03);
        try expect(@abs(walked[2]) < still_tolerance);
        try expect(try rig.grounded("Walker"));
    }
}

test "a platform that waits at its stops stands still there, and so does its rider" {
    for (engines) |engine| {
        var rig = try Rig.init(engine, &.{
            platform("1.5", ",\"Mover\":{\"mode\":\"waypoints\",\"speed\":2,\"wait\":0.75,\"loop\":\"ping_pong\",\"points\":[{\"position\":[0,0,0]},{\"position\":[2,0,0]}]}"),
            walkerAt("0.4", "0.3"),
        });
        defer rig.deinit();
        try rig.step(20);
        const start = try rig.offset("Walker", "Platform");
        var worst: f32 = 0;
        var worst_jitter: f32 = 0;
        var last_platform = try rig.position("Platform");
        var last_walker = try rig.position("Walker");
        for (0..300) |_| {
            try rig.step(1);
            worst = @max(worst, apart(try rig.offset("Walker", "Platform"), start));
            const platform_now = try rig.position("Platform");
            const walker_now = try rig.position("Walker");
            // A frame where the platform did not move: neither may its rider.
            if (apart(platform_now, last_platform) == 0) worst_jitter = @max(worst_jitter, apart(walker_now, last_walker));
            last_platform = platform_now;
            last_walker = walker_now;
        }
        if (worst >= still_tolerance or worst_jitter >= 1e-4) std.debug.print("waiting platform ({s}): drift {d:.5} m, jitter at rest {d:.5} m\n", .{ @tagName(engine), worst, worst_jitter });
        try expect(worst < still_tolerance);
        try expect(worst_jitter < 1e-4);
    }
}

test "a platform a script moves carries its rider too" {
    const script =
        \\function on_update(self, dt)
        \\  local p = self:get("Transform").position
        \\  self:set("Transform", { position = { x = p.x + 1.8 * dt, y = p.y, z = p.z } })
        \\end
    ;
    for (engines) |engine| {
        var rig = try Rig.initWithFiles(engine, &.{
            platform("1.5", ",\"Script\":{\"path\":\"scripts/slide.lua\"}"),
            walkerAt("0.4", "0.3"),
        }, &.{.{ .name = "scripts/slide.lua", .json = script }});
        defer rig.deinit();
        const worst = try worstDrift(&rig, 30, 240);
        if (worst >= still_tolerance) report("script-moved platform drift", engine, worst);
        try expect(worst < still_tolerance);
    }
}

test "a dynamic body sliding across the floor carries its rider" {
    for (engines) |engine| {
        var rig = try Rig.init(engine, &.{
            .{ .name = "Floor", .json = "{\"Transform\":{\"position\":[0,-0.5,0]},\"RigidBody\":{\"motion\":\"static\",\"friction\":0},\"Collider\":{\"shape\":\"plane\"}}" },
            .{ .name = "Platform", .json = "{\"Transform\":{\"position\":[0,-0.25,0]},\"RigidBody\":{\"mass\":400,\"friction\":0,\"restitution\":0,\"linear_damping\":0,\"lock_rotation\":true},\"Collider\":{\"shape\":\"box\",\"size\":[1.5,0.25,1.5]}}" },
            .{ .name = "Walker", .json = "{\"Transform\":{\"position\":[0.4,0.91,0.3]},\"CharacterBody\":{}}" },
        });
        defer rig.deinit();
        try rig.step(30);
        try expect(rig.simulation().setVelocity(try rig.entity("Platform"), math.vec3(2, 0, 0)));
        try rig.step(2);
        const start = try rig.offset("Walker", "Platform");
        var worst: f32 = 0;
        for (0..120) |_| {
            try rig.step(1);
            worst = @max(worst, apart(try rig.offset("Walker", "Platform"), start));
        }
        // It really slid: two seconds at about 2 m/s.
        try expect((try rig.position("Platform"))[0] > 3);
        if (worst >= still_tolerance) report("dynamic platform drift", engine, worst);
        try expect(worst < still_tolerance);
    }
}

test "riding is deterministic: the same ride and jump twice is the same digest on every frame" {
    for (engines) |engine| {
        var digests: [2][200]u64 = undefined;
        for (&digests) |*run| {
            var rig = try Rig.init(engine, &.{
                platform("1.5", ",\"Mover\":{\"mode\":\"oscillate\",\"axis\":[1,1,0],\"amplitude\":2,\"period\":5}"),
                walkerAt("0.4", "0.3"),
            });
            defer rig.deinit();
            for (run, 0..) |*digest, frame| {
                if (frame == 60) _ = rig.simulation().jump(try rig.entity("Walker"), 4);
                if (frame == 120) _ = rig.simulation().move(try rig.entity("Walker"), math.vec3(1, 0, 0.5));
                try rig.step(1);
                digest.* = rig.session.stateDigest();
            }
        }
        try std.testing.expectEqualSlices(u64, &digests[0], &digests[1]);
    }
}
