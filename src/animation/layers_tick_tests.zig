//! Animation layers in the tick (docs/RENDERING.md → "Animation" → "Layers"):
//! their clocks and cross-fades, the end of a one-shot, the trees they play,
//! root motion, what else reads the layered pose, and the state a save and a
//! rollback carry. The rig is `puppet_fixture.zig`.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const components = @import("../components/mod.zig");
const digest = @import("../harness/digest.zig");
const save = @import("../save/save.zig");
const system = @import("system.zig");
const layers = @import("layers.zig");
const foot_ik = @import("foot_ik.zig");
const library_mod = @import("library.zig");
const puppet = @import("puppet_fixture.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Layer = components.AnimationLayer;
const testing = std.testing;
const step: f32 = 1.0 / 60.0;

/// The puppet in a world, with the library that reads its file.
const Stage = struct {
    project: puppet.PuppetProject,
    library: library_mod.Library,
    world: World,
    entity: Entity,
    ended: Ended = .{},

    /// What the finished hook was told.
    const Ended = struct {
        count: u32 = 0,
        clip: [32]u8 = @splat(0),
        layer: [32]u8 = @splat(0),
        of_layer: bool = false,

        fn note(ctx: *anyopaque, _: Entity, clip: []const u8, of: ?[]const u8) void {
            const self: *Ended = @ptrCast(@alignCast(ctx));
            self.count += 1;
            @memcpy(self.clip[0..clip.len], clip);
            self.of_layer = of != null;
            if (of) |name| @memcpy(self.layer[0..name.len], name);
        }
    };

    fn init(clip: []const u8) !*Stage {
        const self = try testing.allocator.create(Stage);
        errdefer testing.allocator.destroy(self);
        self.* = .{
            .project = try puppet.PuppetProject.init(),
            .library = library_mod.Library.init(testing.allocator),
            .world = World.init(testing.allocator),
            .entity = undefined,
        };
        self.library.setRoot(self.project.root());
        self.entity = try spawn(&self.world, clip);
        return self;
    }

    fn deinit(self: *Stage) void {
        self.world.deinit();
        self.library.deinit();
        self.project.deinit();
        testing.allocator.destroy(self);
    }

    fn hooks(self: *Stage) system.Hooks {
        return .{ .library = &self.library, .on_finished = .{ .ctx = &self.ended, .call = Ended.note } };
    }

    fn tick(self: *Stage, dt: f32) void {
        system.tickWith(&self.world, self.hooks(), dt);
    }

    fn layer(self: *Stage, name: []const u8) *Layer {
        return self.world.getComponentMut(self.entity, components.AnimationLayers).?.find(name).?;
    }

    fn animator(self: *Stage) *components.Animator {
        return self.world.getComponentMut(self.entity, components.Animator).?;
    }
};

fn spawn(world: *World, clip: []const u8) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, components.Transform, .{});
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/puppet.glb");
    try world.setComponent(entity, components.MeshRenderer, renderer);
    var animator = components.Animator{};
    animator.setClip(clip);
    try world.setComponent(entity, components.Animator, animator);
    return entity;
}

/// One more layer on `entity`, to change before the next `addLayer`.
fn addLayer(world: *World, entity: Entity, name: []const u8, clip: []const u8, bones: []const u8) !*Layer {
    if (world.getComponent(entity, components.AnimationLayers) == null) try world.setComponent(entity, components.AnimationLayers, .{});
    const layer = world.getComponentMut(entity, components.AnimationLayers).?.add(name, clip).?;
    layer.setBones(bones);
    return layer;
}

test "a looping clip's clock runs on past the field's range, and what is kept of it is the same moment of the clip" {
    const stage = try Stage.init("Slash");
    defer stage.deinit();
    const animator = stage.animator();
    // Slash is half a second long.
    for ([_][3]f32{ .{ 3599.9, 1, 0.15 }, .{ 7200.1, 1, 0.35 }, .{ 0.1, -1, 0.35 }, .{ -100.2, -1, 0.05 } }) |case| {
        const from, const speed, const moment = case;
        animator.time = from;
        animator.speed = speed;
        stage.tick(0.25);
        try testing.expectApproxEqAbs(from + speed * 0.25, animator.time, 1e-3);
        const kept = animator.keptTime();
        try testing.expect(kept >= 0 and kept <= components.animator_mod.max_time);
        try testing.expectApproxEqAbs(moment, @mod(kept, 0.5), 2e-3);
    }
    // Inside the range it is the clock itself, and nothing looks for the clip.
    animator.* = .{};
    animator.setClip("Slash");
    stage.tick(0.25);
    try testing.expectEqual(@as(f32, 0.25), animator.keptTime());
    try testing.expectEqual(@as(f32, 0), animator.cycle);
}

test "each layer runs on its own clock, beside the Animator's" {
    const stage = try Stage.init("Walk");
    defer stage.deinit();
    const fast = try addLayer(&stage.world, stage.entity, "Fast", "Point", "Arm");
    fast.speed = 2;
    const held = try addLayer(&stage.world, stage.entity, "Held", "Stand", "Head");
    held.playing = false;
    held.time = 0.25;
    stage.tick(0.25);
    try testing.expectEqual(@as(f32, 0.25), stage.animator().time);
    try testing.expectEqual(@as(f32, 0.5), stage.layer("Fast").time);
    try testing.expectEqual(@as(f32, 0.25), stage.layer("Held").time);

    // A stopped Animator stops the base clip alone.
    stage.animator().playing = false;
    stage.tick(0.25);
    try testing.expectEqual(@as(f32, 0.25), stage.animator().time);
    try testing.expectEqual(@as(f32, 1.0), stage.layer("Fast").time);
}

test "a new clip starts at 0 and fades in as the old one runs on; the fade's fields go back to rest" {
    const stage = try Stage.init("Stand");
    defer stage.deinit();
    const arms = try addLayer(&stage.world, stage.entity, "Arms", "Point", "Arm");
    arms.fade = 0.4;
    stage.tick(0.3);
    try testing.expectEqual(@as(f32, 1), stage.layer("Arms").fadeWeight());

    stage.layer("Arms").setClip("Slash");
    stage.tick(0.1);
    const layer = stage.layer("Arms");
    try testing.expectApproxEqAbs(@as(f32, 0.1), layer.time, 1e-6);
    try testing.expectEqualStrings("Point", layer.getFromClip());
    try testing.expectApproxEqAbs(@as(f32, 0.4), layer.from_time, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.25), layer.fadeWeight(), 1e-6);

    stage.tick(0.31);
    const rest = Layer{};
    try testing.expectEqualStrings("", layer.getFromClip());
    try testing.expectEqual(rest.from_time, layer.from_time);
    try testing.expectEqual(rest.fade_left, layer.fade_left);
    try testing.expectEqual(@as(f32, 1), layer.fadeWeight());

    // Time set in the same write is kept.
    layer.setClip("Point");
    layer.time = 0.7;
    stage.tick(0.1);
    try testing.expectApproxEqAbs(@as(f32, 0.8), layer.time, 1e-6);
    // With no fade it cuts.
    layer.setClip("Slash");
    layer.fade = 0;
    stage.tick(0.1);
    try testing.expectEqualStrings("", layer.getFromClip());
    try testing.expectEqual(@as(f32, 1), layer.fadeWeight());
}

test "an empty clip fades the layer out to what is under it, and a clip after it fades in" {
    const stage = try Stage.init("Stand");
    defer stage.deinit();
    const arms = try addLayer(&stage.world, stage.entity, "Arms", "Point", "Arm");
    arms.fade = 0.4;
    // As written, with no fade: the layer was there from the start.
    stage.tick(0.1);
    try testing.expectApproxEqAbs(@as(f32, 90), armDegrees(stage), 0.01);
    stage.layer("Arms").setClip("");
    stage.tick(0.1);
    try testing.expectApproxEqAbs(@as(f32, 67.5), armDegrees(stage), 0.01);
    stage.tick(0.4);
    try testing.expectApproxEqAbs(@as(f32, 0), armDegrees(stage), 0.01);
    stage.layer("Arms").setClip("Point");
    stage.tick(0.1);
    try testing.expectApproxEqAbs(@as(f32, 22.5), armDegrees(stage), 0.01);
}

/// How far the arm is turned from rest, as the hand's own place says.
fn armDegrees(stage: *Stage) f32 {
    const hand = system.boneWorldTransform(&stage.world, &stage.library, stage.entity, "Hand").?.position;
    const arm = system.boneWorldTransform(&stage.world, &stage.library, stage.entity, "Arm").?.position;
    const reach = hand - arm;
    return std.math.radiansToDegrees(std.math.acos(std.math.clamp(reach[0] / 0.3, -1, 1)));
}

test "a one-shot layer stops at its end and says so once, by its name" {
    const stage = try Stage.init("Walk");
    defer stage.deinit();
    const arms = try addLayer(&stage.world, stage.entity, "Arms", "Slash", "Spine");
    arms.loop = false;
    stage.tick(0.4);
    try testing.expectEqual(@as(u32, 0), stage.ended.count);
    stage.tick(0.4);
    stage.tick(0.4);
    try testing.expectEqual(@as(u32, 1), stage.ended.count);
    try testing.expectEqualStrings("Slash", std.mem.sliceTo(&stage.ended.clip, 0));
    try testing.expect(stage.ended.of_layer);
    try testing.expectEqualStrings("Arms", std.mem.sliceTo(&stage.ended.layer, 0));
    try testing.expectEqual(@as(f32, 0.5), stage.layer("Arms").time);
    // Played again from the start, it ends again.
    stage.layer("Arms").time = 0;
    stage.tick(0.6);
    try testing.expectEqual(@as(u32, 2), stage.ended.count);

    // A row that starts at its end (a loaded game) has already said so.
    const late = try addLayer(&stage.world, stage.entity, "Late", "Slash", "Arm");
    late.loop = false;
    late.time = 0.5;
    stage.tick(0.1);
    try testing.expectEqual(@as(u32, 2), stage.ended.count);
}

fn tree(name: []const u8, low: []const u8, high: []const u8) components.BlendTree {
    var out = components.BlendTree{ .x = 1, .name = @splat(0), .name_len = @intCast(name.len) };
    @memcpy(out.name[0..name.len], name);
    out.addMotion(low, 0, 0);
    out.addMotion(high, 1, 0);
    return out;
}

test "a clip played once goes back to what the layer played, and another write takes the layer" {
    const stage = try Stage.init("Walk");
    defer stage.deinit();
    const arms = try addLayer(&stage.world, stage.entity, "Arms", "Point", "Arm");
    arms.fade = 0.1;
    stage.tick(0.3);
    stage.layer("Arms").playOnce("Slash");
    stage.tick(0.05);
    try testing.expectEqualStrings("Slash", stage.layer("Arms").getClip());
    try testing.expectEqualStrings("Point", stage.layer("Arms").getFromClip());
    // Played again in the middle: from its start.
    stage.layer("Arms").playOnce("Slash");
    stage.tick(0.05);
    try testing.expectApproxEqAbs(@as(f32, 0.05), stage.layer("Arms").time, 1e-6);
    // Past its end it fades back, looping as it did.
    var left: u32 = 0;
    while (std.mem.eql(u8, stage.layer("Arms").getClip(), "Slash") and left < 200) : (left += 1) stage.tick(0.05);
    try testing.expect(left > 2 and left < 200);
    try testing.expectEqualStrings("Point", stage.layer("Arms").getClip());
    try testing.expect(stage.layer("Arms").loop);
    try testing.expectEqual(@as(u32, 1), stage.ended.count);
    stage.tick(0.05);
    try testing.expectEqualStrings("Slash", stage.layer("Arms").getFromClip());

    // Somebody else's clip in the middle of one: the layer is theirs.
    stage.layer("Arms").playOnce("Slash");
    stage.tick(0.05);
    stage.layer("Arms").setClip("Stand");
    stage.tick(0.05);
    try testing.expectEqualStrings("Stand", stage.layer("Arms").getClip());
    try testing.expect(stage.layer("Arms").loop);
    for (0..40) |_| stage.tick(0.05);
    try testing.expectEqualStrings("Stand", stage.layer("Arms").getClip());
}

test "two trees, two cycles: the layer moves its own, and a tree two layers share moves once" {
    const stage = try Stage.init("Legs");
    defer stage.deinit();
    try stage.world.setComponent(stage.entity, components.BlendTree, tree("Legs", "Stand", "Walk")); // 1 s
    const holder = try stage.world.createEntity();
    try stage.world.setParent(holder, stage.entity);
    try stage.world.setComponent(holder, components.BlendTree, tree("Swing", "Stand", "Slash")); // 0.5 s
    _ = try addLayer(&stage.world, stage.entity, "Arms", "Swing", "Arm");
    _ = try addLayer(&stage.world, stage.entity, "Head", "Swing", "Head");
    _ = try addLayer(&stage.world, stage.entity, "Legs again", "Legs", "Leg");
    stage.tick(0.1);
    try testing.expectApproxEqAbs(@as(f32, 0.1), stage.world.getComponent(stage.entity, components.BlendTree).?.phase, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.2), stage.world.getComponent(holder, components.BlendTree).?.phase, 1e-6);
}

fn placeZ(stage: *Stage) f32 {
    return stage.world.getComponent(stage.entity, components.Transform).?.position[2];
}

test "root motion is the base clip's, until a layer says its own moves the entity too" {
    const stage = try Stage.init("Walk"); // 2 m/s
    defer stage.deinit();
    stage.animator().root_motion = true;
    const lunge = try addLayer(&stage.world, stage.entity, "Lunge", "Lunge", ""); // 4 m/s
    stage.tick(0.25);
    try testing.expectApproxEqAbs(@as(f32, 0.5), placeZ(stage), 1e-5);
    _ = lunge;

    // All of the layer's, then half of each.
    stage.layer("Lunge").root_motion = true;
    stage.tick(0.25);
    try testing.expectApproxEqAbs(@as(f32, 1.5), placeZ(stage), 1e-5);
    stage.layer("Lunge").weight = 0.5;
    stage.tick(0.25);
    try testing.expectApproxEqAbs(@as(f32, 2.25), placeZ(stage), 1e-5);
    // An additive layer's travel is on top.
    stage.layer("Lunge").mode = .additive;
    stage.tick(0.25);
    try testing.expectApproxEqAbs(@as(f32, 3.25), placeZ(stage), 1e-5);
}

test "a layer moves a character whose base clip does not, and lets it stand when it is over" {
    const Controller = struct {
        calls: u32 = 0,
        last: f32 = -1,
        fn move(ctx: *anyopaque, _: Entity, velocity: [4]f32) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.last = velocity[2];
            return true;
        }
    };
    const stage = try Stage.init("Walk");
    defer stage.deinit();
    try stage.world.setComponent(stage.entity, components.CharacterBody, .{});
    const lunge = try addLayer(&stage.world, stage.entity, "Lunge", "", "");
    lunge.root_motion = true;
    lunge.fade = 0;
    var controller = Controller{};
    var hooks = stage.hooks();
    hooks.move_character = .{ .ctx = &controller, .move = Controller.move };
    // Nothing plays: the controller is whoever else moves it.
    system.tickWith(&stage.world, hooks, step);
    try testing.expectEqual(@as(u32, 0), controller.calls);
    stage.layer("Lunge").setClip("Lunge");
    system.tickWith(&stage.world, hooks, step);
    try testing.expectApproxEqAbs(@as(f32, 4), controller.last, 1e-3);
    // Over: one last call with no velocity, or it would slide on.
    stage.layer("Lunge").setClip("");
    system.tickWith(&stage.world, hooks, step);
    system.tickWith(&stage.world, hooks, step);
    try testing.expectEqual(@as(f32, 0), controller.last);
    try testing.expectEqual(@as(u32, 2), controller.calls);
}

test "what hangs on a bone goes where the layers put it" {
    const stage = try Stage.init("Walk");
    defer stage.deinit();
    _ = try addLayer(&stage.world, stage.entity, "Arms", "Point", "Arm");
    const sword = try stage.world.createEntity();
    try stage.world.setComponent(sword, components.Transform, .{});
    var attachment = components.BoneAttachment{ .target = stage.entity };
    attachment.setBone("Hand");
    try stage.world.setComponent(sword, components.BoneAttachment, attachment);
    stage.animator().playing = false; // Walk at its start: the hips at the origin
    stage.tick(step);
    // The arm at (0.2, 1.5, 0) turned 90° about Y points its 0.3 m along −Z.
    const place = stage.world.getComponent(sword, components.Transform).?.position;
    try testing.expectApproxEqAbs(@as(f32, 0.2), place[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.5), place[1], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, -0.3), place[2], 1e-5);
}

test "feet are planted where the layers put them" {
    const Ground = struct {
        z: f32 = -1,
        fn cast(ctx: *anyopaque, origin: math.Vec, _: math.Vec, _: f32) ?system.RayHit {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.z = origin[2];
            return .{ .point = math.vec3(origin[0], 0, origin[2]), .normal = math.vec3(0, 1, 0) };
        }
    };
    const stage = try Stage.init("Stand");
    defer stage.deinit();
    var ik = components.FootIk{};
    ik.setLeftFoot("Foot");
    try stage.world.setComponent(stage.entity, components.FootIk, ik);
    const legs = try addLayer(&stage.world, stage.entity, "Legs", "Walk", "Leg");
    legs.time = 0.5; // the leg 45° back
    legs.playing = false;
    var ground = Ground{};
    var hooks = stage.hooks();
    hooks.raycast = .{ .ctx = &ground, .cast = Ground.cast };
    system.tickWith(&stage.world, hooks, step);
    try testing.expectApproxEqAbs(-0.9 * @sin(std.math.degreesToRadians(@as(f32, 45))), ground.z, 1e-5);
    try testing.expect(stage.world.getComponent(stage.entity, foot_ik.Targets).?.active[0]);
}

/// Play `stage` a second in, so that a fade of the arms and a tree are both
/// in the middle of something.
fn midFade(stage: *Stage) !void {
    const holder = try stage.world.createNamedEntity("Swing tree");
    try stage.world.setParent(holder, stage.entity);
    try stage.world.setComponent(holder, components.BlendTree, tree("Swing", "Stand", "Slash"));
    try stage.world.setComponent(holder, components.Persist, .{});
    try stage.world.setComponent(stage.entity, components.Persist, .{});
    try stage.world.setName(stage.entity, "Hero");
    const arms = try addLayer(&stage.world, stage.entity, "Arms", "Swing", "Spine");
    arms.fade = 0.3;
    arms.speed = 1.3;
    const breath = try addLayer(&stage.world, stage.entity, "Breath", "Recoil", "");
    breath.mode = .additive;
    breath.weight = 0.6;
    for (0..37) |_| stage.tick(step);
    stage.layer("Arms").setClip("Point");
    stage.layer("Arms").loop = false;
    for (0..6) |_| stage.tick(step);
    try testing.expect(stage.layer("Arms").fade_left > 0);
}

/// Everything a later tick can show: the state digest, and the pose itself.
fn fingerprint(stage: *Stage, registry: *const ComponentRegistry) !u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.asBytes(&digest.worldDigest(&stage.world, registry)));
    const entry = stage.library.get("assets/puppet.glb").?;
    const plan = layers.planOf(stage.library.frameAllocator(), &stage.world, stage.entity, &entry.model).?;
    var pose = try layers.evaluate(testing.allocator, &entry.model, &plan);
    defer pose.deinit(testing.allocator);
    hasher.update(std.mem.sliceAsBytes(pose.rotations));
    hasher.update(std.mem.sliceAsBytes(pose.translations));
    return hasher.final();
}

test "saved in the middle of a fade and loaded, a character plays on as it would have" {
    const stage = try Stage.init("Stand");
    defer stage.deinit();
    stage.animator().fade = 0;
    var registry = ComponentRegistry.init(testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    try midFade(stage);
    const text = try save.write(testing.allocator, &stage.world, &registry, .{});
    defer testing.allocator.free(text);
    var lived: [40]u64 = undefined;
    for (&lived) |*one| {
        stage.tick(step);
        one.* = try fingerprint(stage, &registry);
    }
    // Onto a world that has played on to somewhere else, as a load does.
    stage.layer("Arms").setClip("Slash");
    for (0..9) |_| stage.tick(step);
    _ = try save.read(testing.allocator, &stage.world, &registry, text);
    for (lived, 0..) |one, index| {
        stage.tick(step);
        if (one != try fingerprint(stage, &registry)) {
            std.debug.print("tick {d} after the load differs\n", .{index});
            return error.TestUnexpectedResult;
        }
    }
}

test "rolled back to the middle of a fade, a character replays to the bit" {
    const stage = try Stage.init("Walk");
    defer stage.deinit();
    var registry = ComponentRegistry.init(testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    try midFade(stage);
    var snapshot = try WorldSnapshot.capture(testing.allocator, &stage.world);
    defer snapshot.deinit(testing.allocator);
    var first: [30]u64 = undefined;
    for (&first, 0..) |*one, index| {
        if (index == 3) stage.layer("Arms").setClip("Slash");
        stage.tick(step);
        one.* = try fingerprint(stage, &registry);
    }
    try snapshot.restore(&stage.world);
    for (first, 0..) |one, index| {
        if (index == 3) stage.layer("Arms").setClip("Slash");
        stage.tick(step);
        try testing.expectEqual(one, try fingerprint(stage, &registry));
    }
}

test "saved in the middle of a clip played once, the layer still goes back, to where it was" {
    const stage = try Stage.init("Stand");
    defer stage.deinit();
    var registry = ComponentRegistry.init(testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    try stage.world.setComponent(stage.entity, components.Persist, .{});
    const arms = try addLayer(&stage.world, stage.entity, "Arms", "Point", "Arm");
    arms.fade = 0.1;
    for (0..9) |_| stage.tick(step);
    const was = stage.layer("Arms").time;
    stage.layer("Arms").playOnce("Slash");
    for (0..3) |_| stage.tick(step);
    const text = try save.write(testing.allocator, &stage.world, &registry, .{});
    defer testing.allocator.free(text);
    stage.layer("Arms").setClip("Stand");
    for (0..9) |_| stage.tick(step);
    try testing.expect(!stage.layer("Arms").once);
    _ = try save.read(testing.allocator, &stage.world, &registry, text);
    try testing.expectEqualStrings("Slash", stage.layer("Arms").getClip());
    var ticks: u32 = 0;
    while (stage.layer("Arms").once and ticks < 600) : (ticks += 1) stage.tick(step);
    try testing.expectEqualStrings("Point", stage.layer("Arms").getClip());
    try testing.expectEqual(was, stage.layer("Arms").time);
    // Nothing of it is left: a file of the layer at rest is the one it was.
    try testing.expect(stage.layer("Arms").back_to_len == 0 and stage.layer("Arms").back_time == 0);
}

test "a character with no layers ticks as it did beside one that has them" {
    const stage = try Stage.init("Walk");
    defer stage.deinit();
    const plain = try spawn(&stage.world, "Walk");
    _ = try addLayer(&stage.world, stage.entity, "Arms", "Point", "Arm");
    stage.tick(0.25);
    const with = stage.world.getComponent(stage.entity, components.Animator).?.*;
    const without = stage.world.getComponent(plain, components.Animator).?.*;
    try testing.expectEqualSlices(u8, std.mem.asBytes(&without), std.mem.asBytes(&with));
    // And with no model to read (no library), the clocks still run.
    system.tick(&stage.world, 0.25);
    try testing.expectEqual(@as(f32, 0.5), stage.layer("Arms").time);
}
