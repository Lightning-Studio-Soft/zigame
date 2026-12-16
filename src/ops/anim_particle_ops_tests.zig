//! Phase 17's animation and particle features through a real `Session`
//! (docs/RENDERING.md → "Animation", "Particles"): what only a session can
//! show — a particle bouncing off a Jolt collider through the raycast hook the
//! session hands the particle system, and the animation features that move
//! entities while the game plays.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const particles = @import("../particles/particles.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const animation = @import("../animation/animation.zig");
const math = @import("../math/vec.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A project from a template in a temporary directory, opened as a session
/// with its default scene loaded.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(template: []const u8) !Fixture {
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buf);
        const root = try std.fs.path.join(allocator, &.{ buf[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }
};

/// The one live particle of `entity`'s pool (the test emitters make one).
fn onlyParticle(session: *Session, entity: api.Entity) !particles.Particle {
    const pool = session.world.getComponent(entity, particles.Pool) orelse return error.NoPool;
    for (pool.slots) |particle| {
        if (particle.isAlive()) return particle;
    }
    return error.NoLiveParticle;
}

test "collision: physics bounces a particle off a Jolt box collider and it comes to rest on top" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    // A static slab (half-extents 2 × 0.5 × 2) whose top is at y = 0.5, and
    // one particle dropped above it.
    _ = try fixture.ops().spawn(.{
        .name = "Slab",
        .components_json =
        \\{"Transform":{"position":[0,0,0]},"RigidBody":{"motion":"static"},"Collider":{"shape":"box","size":[2,0.5,2]}}
        ,
    });
    const drop = try fixture.ops().spawn(.{
        .name = "Drop",
        .components_json =
        \\{"Transform":{"position":[0,2,0]},"ParticleEmitter":{"rate":0,"burst":1,"lifetime":100,"lifetime_jitter":0,
        \\ "speed":0,"speed_jitter":0,"gravity":[0,-10,0],"max_particles":4,"collision":"physics","bounce":0.5,"friction":0.2}}
        ,
    });

    try fixture.ops().setPlayState(.playing);
    try expect(fixture.session.physics != null);
    var lowest: f32 = 2;
    var bounced = false;
    for (0..180) |_| {
        fixture.session.tick(1.0 / 60.0);
        const particle = try onlyParticle(fixture.session, drop);
        lowest = @min(lowest, particle.position[1]);
        if (particle.velocity[1] > 0.1) bounced = true;
    }
    try expect(bounced);
    // Never through the slab's top, and lying on it after three seconds.
    try expect(lowest >= 0.5 - 1e-3);
    const resting = try onlyParticle(fixture.session, drop);
    try expect(resting.position[1] < 0.55);
}

test "collision: physics with the same emitter but no collider falls through where the slab would be" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const drop = try fixture.ops().spawn(.{
        .name = "Drop",
        .components_json =
        \\{"Transform":{"position":[0,2,0]},"ParticleEmitter":{"rate":0,"burst":1,"lifetime":100,"lifetime_jitter":0,
        \\ "speed":0,"speed_jitter":0,"gravity":[0,-10,0],"max_particles":4,"collision":"physics","bounce":0.5}}
        ,
    });
    try fixture.ops().setPlayState(.playing);
    for (0..60) |_| fixture.session.tick(1.0 / 60.0);
    const particle = try onlyParticle(fixture.session, drop);
    try expect(particle.position[1] < 0);
}

fn writeProjectFile(fixture: *Fixture, rel: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(std.testing.allocator, &.{ fixture.root, rel });
    defer std.testing.allocator.free(path);
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(std.testing.io, parent);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

/// The empty template with `assets/walker.glb` (`assets/anim_fixtures.zig`).
fn walkerFixture() !Fixture {
    var fixture = try Fixture.init("empty");
    errdefer fixture.deinit();
    const bytes = try anim_fixtures.walkerGlb(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    try writeProjectFile(&fixture, "assets/walker.glb", bytes);
    return fixture;
}

const gait_tree_json =
    \\{"MeshRenderer":{"mesh":"assets/walker.glb"},"Animator":{"clip":"Blend"},
    \\ "BlendTree":{"x":1.5,"motions":[{"clip":"Idle","x":0},{"clip":"Walk","x":1},{"clip":"Run","x":2}]}}
;

test "blend tree: a playing session advances the shared cycle from the walker's own clip lengths" {
    var fixture = try walkerFixture();
    defer fixture.deinit();
    const walker = try fixture.ops().spawn(.{ .name = "Walker", .components_json = gait_tree_json });
    try fixture.ops().setPlayState(.playing);
    // Walk (1 s) and Run (0.5 s) half each: a 0.75 s cycle. 0.375 s is half.
    for (0..45) |_| fixture.session.tick(1.0 / 120.0);
    const tree = fixture.session.world.getComponent(walker, components.BlendTree).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), tree.phase, 1e-4);
    // Stop puts the scene back as it was.
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(@as(f32, 0), fixture.session.world.getComponent(walker, components.BlendTree).?.phase);
}

test "blend tree: a script setting x each frame drives which clips blend" {
    var fixture = try walkerFixture();
    defer fixture.deinit();
    try writeProjectFile(&fixture, "scripts/idle.lua",
        \\function on_update(self, dt)
        \\  self:set("BlendTree", { x = 0 })
        \\end
    );
    const walker = try fixture.ops().spawn(.{ .name = "Walker", .components_json = gait_tree_json });
    var script = components.ScriptComponent{};
    script.setPath("scripts/idle.lua");
    try fixture.session.world.setComponent(walker, components.ScriptComponent, script);
    try fixture.ops().setPlayState(.playing);
    // x = 0 is Idle alone: a 1 s cycle, so half a second is half of it (at
    // x = 1.5 it would be two thirds).
    for (0..60) |_| fixture.session.tick(1.0 / 120.0);
    const tree = fixture.session.world.getComponent(walker, components.BlendTree).?;
    try std.testing.expectEqual(@as(f32, 0), tree.x);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), tree.phase, 1e-4);
}

test "root motion: a playing session walks the walker 2 m per second of Walk, and Stop puts it back" {
    var fixture = try walkerFixture();
    defer fixture.deinit();
    const walker = try fixture.ops().spawn(.{
        .name = "Walker",
        .components_json =
        \\{"Transform":{"position":[0,0,0]},"MeshRenderer":{"mesh":"assets/walker.glb"},
        \\ "Animator":{"clip":"Walk","root_motion":true}}
        ,
    });
    try fixture.ops().setPlayState(.playing);
    for (0..60) |_| fixture.session.tick(1.0 / 60.0);
    const moved = fixture.session.world.getComponent(walker, components.Transform).?.position;
    try std.testing.expectApproxEqAbs(@as(f32, 2), moved[2], 1e-3);
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(@as(f32, 0), fixture.session.world.getComponent(walker, components.Transform).?.position[2]);
}

test "root motion: a CharacterBody walker is walked by the Jolt controller across a floor" {
    var fixture = try walkerFixture();
    defer fixture.deinit();
    _ = try fixture.ops().spawn(.{
        .name = "Floor",
        .components_json =
        \\{"Transform":{"position":[0,-0.5,0]},"RigidBody":{"motion":"static"},"Collider":{"shape":"box","size":[20,0.5,20]}}
        ,
    });
    const walker = try fixture.ops().spawn(.{
        .name = "Walker",
        .components_json =
        \\{"Transform":{"position":[0,0.05,0]},"MeshRenderer":{"mesh":"assets/walker.glb"},
        \\ "Animator":{"clip":"Walk","root_motion":true},"CharacterBody":{"radius":0.3,"height":1.2}}
        ,
    });
    try fixture.ops().setPlayState(.playing);
    for (0..60) |_| fixture.session.tick(1.0 / 60.0);
    const moved = fixture.session.world.getComponent(walker, components.Transform).?.position;
    // 2 m/s asked of the controller every tick; it moves on the next physics
    // step, so a second of play covers a frame less than 2 m.
    try std.testing.expect(moved[2] > 1.8);
    try std.testing.expect(moved[2] < 2.05);
    try std.testing.expectApproxEqAbs(@as(f32, 0), moved[0], 0.05);
}

test "root motion: a wall stops a CharacterBody walker (it is walked, not teleported)" {
    var fixture = try walkerFixture();
    defer fixture.deinit();
    _ = try fixture.ops().spawn(.{
        .name = "Floor",
        .components_json =
        \\{"Transform":{"position":[0,-0.5,0]},"RigidBody":{"motion":"static"},"Collider":{"shape":"box","size":[20,0.5,20]}}
        ,
    });
    // A wall across the path, its near face at z = 1.4.
    _ = try fixture.ops().spawn(.{
        .name = "Wall",
        .components_json =
        \\{"Transform":{"position":[0,1,1.5]},"RigidBody":{"motion":"static"},"Collider":{"shape":"box","size":[5,1,0.1]}}
        ,
    });
    const walker = try fixture.ops().spawn(.{
        .name = "Walker",
        .components_json =
        \\{"Transform":{"position":[0,0.05,0]},"MeshRenderer":{"mesh":"assets/walker.glb"},
        \\ "Animator":{"clip":"Walk","root_motion":true},"CharacterBody":{"radius":0.3,"height":1.2}}
        ,
    });
    try fixture.ops().setPlayState(.playing);
    for (0..90) |_| fixture.session.tick(1.0 / 60.0);
    const stopped = fixture.session.world.getComponent(walker, components.Transform).?.position;
    // Three metres of Walk, and the capsule (radius 0.3) rests against the wall.
    try std.testing.expect(stopped[2] < 1.2);
    try std.testing.expect(stopped[2] > 0.9);
}

test "foot IK: through Jolt, the left foot's target lands on a step under it and not on the floor" {
    var fixture = try walkerFixture();
    defer fixture.deinit();
    _ = try fixture.ops().spawn(.{
        .name = "Floor",
        .components_json =
        \\{"Transform":{"position":[0,-0.5,0]},"RigidBody":{"motion":"static"},"Collider":{"shape":"box","size":[5,0.5,5]}}
        ,
    });
    // A step 0.25 high under the left foot (x 0.1) only.
    _ = try fixture.ops().spawn(.{
        .name = "Step",
        .components_json =
        \\{"Transform":{"position":[0.3,0.125,0]},"RigidBody":{"motion":"static"},"Collider":{"shape":"box","size":[0.25,0.125,0.5]}}
        ,
    });
    const walker = try fixture.ops().spawn(.{
        .name = "Walker",
        .components_json =
        \\{"Transform":{"position":[0,0,0]},"MeshRenderer":{"mesh":"assets/walker.glb"},
        \\ "Animator":{"clip":"Idle"},"FootIk":{"left_foot":"LeftFoot"}}
        ,
    });
    try fixture.ops().setPlayState(.playing);
    fixture.session.tick(1.0 / 60.0);
    const targets = fixture.session.world.getComponent(walker, animation.foot_ik.Targets).?;
    try expect(targets.active[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), targets.positions[0][1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), targets.positions[0][0], 1e-3);
}

test "foot IK's ray skips characters: from inside a capsule it finds the floor, a plain ray the capsule" {
    var fixture = try walkerFixture();
    defer fixture.deinit();
    _ = try fixture.ops().spawn(.{
        .name = "Floor",
        .components_json =
        \\{"Transform":{"position":[0,-0.5,0]},"RigidBody":{"motion":"static"},"Collider":{"shape":"box","size":[5,0.5,5]}}
        ,
    });
    _ = try fixture.ops().spawn(.{
        .name = "Hero",
        .components_json =
        \\{"Transform":{"position":[0,0.05,0]},"CharacterBody":{"radius":0.3,"height":1.2}}
        ,
    });
    try fixture.ops().setPlayState(.playing);
    for (0..10) |_| fixture.session.tick(1.0 / 60.0);
    const simulation = fixture.session.physics.?;
    const from_inside = math.vec3(0, 0.5, 0);
    const down = math.vec3(0, -1, 0);
    const ground = simulation.raycastWorld(from_inside, down, 2).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0), ground.point[1], 1e-3);
    const plain = simulation.raycast(from_inside, down, 2).?;
    try expect(plain.point[1] > 0.01);
}
