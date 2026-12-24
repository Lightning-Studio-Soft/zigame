//! What a 3D model on a screen stands on, and from where it is seen: `model_stage.zig`. No
//! graphics card is asked for any of it.
const std = @import("std");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const animation = @import("../animation/animation.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const math = @import("../math/vec.zig");
const model_layout = @import("../ui/model_layout.zig");
const model_stage = @import("model_stage.zig");
const puppet_fixture = @import("../animation/puppet_fixture.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const world_camera = @import("world_camera.zig");
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const Entity = sparse_set.Entity;
const Look = model_layout.Look;
const Put = model_stage.Put;
const Transform = components.Transform;

/// A stage, and the two models there are: the walker (0.4 m wide, 1.2 m tall, flat) and the
/// puppet.
const Bench = struct {
    stage: model_stage.Stage,
    scratch: std.heap.ArenaAllocator,
    walker: gltf.Model,
    puppet: gltf.Model,
    is_loading: bool = false,
    /// How often a model was asked for.
    asked: usize = 0,

    fn init() !Bench {
        const bytes = try anim_fixtures.walkerGlb(allocator);
        defer allocator.free(bytes);
        var walker = try gltf.parse(allocator, bytes, null, null);
        errdefer walker.deinit();
        return .{ .stage = .init(allocator), .scratch = .init(allocator), .walker = walker, .puppet = try puppet_fixture.puppetModel(allocator) };
    }

    fn deinit(self: *Bench) void {
        self.stage.deinit();
        self.scratch.deinit();
        self.walker.deinit();
        self.puppet.deinit();
    }

    fn models(self: *Bench) model_stage.Models {
        return .{ .ctx = self, .findFn = find };
    }

    fn find(ctx: *anyopaque, path: []const u8) model_stage.Models.Found {
        const self: *Bench = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        const model = if (std.mem.eql(u8, path, "assets/walker.glb")) &self.walker else if (std.mem.eql(u8, path, "assets/puppet.glb")) &self.puppet else return .none;
        return if (self.is_loading) .loading else .{ .ready = model };
    }

    fn putModel(self: *Bench, look: Look) !Put {
        return self.stage.putModel(self.scratch.allocator(), self.models(), &look);
    }

    fn putEntity(self: *Bench, game: *const World, who: Entity, look: Look) !Put {
        return self.stage.putEntity(self.scratch.allocator(), self.models(), game, who, &look, false);
    }

    fn placeOf(self: *Bench, entity: Entity) *const Transform {
        return self.stage.world.getComponent(entity, Transform).?;
    }

    /// Where a point of what stands on the table is.
    fn at(self: *Bench, point: [3]f32) [3]f32 {
        return gltf.placePoint(hierarchy.worldMatrix(&self.stage.world, self.stage.stood), point);
    }
};

fn meshOf(name: []const u8) components.MeshRenderer {
    var mesh = components.MeshRenderer{};
    mesh.setMesh(name);
    return mesh;
}

/// How far out of the middle of a picture a point is, as a share of the way to its side and to
/// its top.
fn seenAt(camera: world_camera.EntityCamera, aspect: f32, point: [3]f32) [2]f32 {
    const from = math.vec3(point[0], point[1], point[2]) - camera.pos;
    const depth = math.dot3(from, camera.forward)[0];
    const tall = @tan(camera.fov_y / 2);
    const right = math.cross3(camera.forward, camera.up);
    return .{ math.dot3(from, right)[0] / (depth * tall * aspect), math.dot3(from, camera.up)[0] / (depth * tall) };
}

test "gpu.model_stage: all of it is in its picture whichever way it is turned, and fills it" {
    var bench = try Bench.init();
    defer bench.deinit();
    const Case = struct { name: []const u8, least: [3]f32, most: [3]f32 };
    const cases = [_]Case{
        .{ .name = "assets/walker.glb", .least = .{ -0.2, 0, 0 }, .most = .{ 0.2, 1.2, 0 } },
        .{ .name = "cube", .least = .{ -0.5, -0.5, -0.5 }, .most = .{ 0.5, 0.5, 0.5 } },
        .{ .name = "plane", .least = .{ -5, 0, -5 }, .most = .{ 5, 0, 5 } },
        .{ .name = "torus", .least = .{ -0.65, -0.15, -0.65 }, .most = .{ 0.65, 0.15, 0.65 } },
    };
    for (cases) |case| for ([_]f32{ 0.4, 1, 2.5 }) |aspect| for ([_]f32{ 0, 20, -60, 85 }) |pitch| {
        const look = Look{ .model = case.name, .pitch = pitch };
        try expectEqual(Put.ready, try bench.putModel(look));
        const camera = bench.stage.camera(&look, aspect);
        var furthest: f32 = 0;
        for (0..24) |step| {
            bench.stage.turn(@floatFromInt(step * 15), 0, null);
            for (0..8) |corner| {
                const seen = seenAt(camera, aspect, bench.at(.{
                    if (corner & 1 != 0) case.most[0] else case.least[0],
                    if (corner & 2 != 0) case.most[1] else case.least[1],
                    if (corner & 4 != 0) case.most[2] else case.least[2],
                }));
                furthest = @max(furthest, @abs(seen[0]), @abs(seen[1]));
            }
        }
        errdefer std.debug.print("{s} from {d} degrees, {d} wide: {d}\n", .{ case.name, pitch, aspect, furthest });
        try expect(furthest <= 1);
        try expect(furthest > 0.55);
    };
}

test "gpu.model_stage: a file is as big as any other, with its feet as far down as its head is up" {
    var bench = try Bench.init();
    defer bench.deinit();
    try expectEqual(Put.ready, try bench.putModel(.{ .model = "assets/walker.glb" }));
    try expectApproxEqAbs(@as(f32, 1), bench.stage.size.half, 1e-4);
    try expectApproxEqAbs(@as(f32, 0.3333), bench.stage.size.reach, 1e-3);
    try expectApproxEqAbs(@as(f32, 1), bench.at(.{ 0, 1.2, 0 })[1], 1e-4);
    try expectApproxEqAbs(@as(f32, -1), bench.at(.{ 0, 0, 0 })[1], 1e-4);
    // A field ten metres wide is not further off than a ring.
    try expectEqual(Put.ready, try bench.putModel(.{ .model = "plane" }));
    try expectApproxEqAbs(@as(f32, 1), bench.stage.size.reach, 1e-4);
}

test "gpu.model_stage: a zoom comes nearer, and to the height that is asked for" {
    var bench = try Bench.init();
    defer bench.deinit();
    var look = Look{ .model = "assets/walker.glb" };
    try expectEqual(Put.ready, try bench.putModel(look));
    bench.stage.turn(0, 0, null);
    const whole = seenAt(bench.stage.camera(&look, 1), 1, bench.at(.{ 0, 1.2, 0 }))[1];
    look.zoom = 3;
    const near = seenAt(bench.stage.camera(&look, 1), 1, bench.at(.{ 0, 1.2, 0 }))[1];
    try expect(near > whole * 2 and near < whole * 3.2);
    look.aim = 1;
    try expectApproxEqAbs(@as(f32, 0), seenAt(bench.stage.camera(&look, 1), 1, bench.at(.{ 0, 1.2, 0 }))[1], 1e-3);
    look.aim = 0;
    try expectApproxEqAbs(@as(f32, 0), seenAt(bench.stage.camera(&look, 1), 1, bench.at(.{ 0, 0, 0 }))[1], 1e-3);
}

test "gpu.model_stage: turned by nothing a file shows its front and somebody of the game theirs, and a turn goes to the right" {
    var bench = try Bench.init();
    defer bench.deinit();
    var game = World.init(allocator);
    defer game.deinit();
    const hero = try game.createEntity();
    try game.setComponent(hero, Transform, .{ .rotation = math.quatFromNormAxisAngle(math.vec3_up, 2) });
    try game.setComponent(hero, components.MeshRenderer, meshOf("cube"));

    const looks = [_]Look{ .{ .model = "cube" }, .{ .entity = "Hero" } };
    const fronts = [_]f32{ 1, -1 };
    for (looks, fronts) |look, front| {
        try expectEqual(Put.ready, if (look.model.len != 0) try bench.putModel(look) else try bench.putEntity(&game, hero, look));
        try expect(bench.stage.camera(&look, 1).pos[2] > 0);
        bench.stage.turn(0, 0, null);
        try expect(bench.at(.{ 0, 0, front })[2] > 0.5);
        try expectApproxEqAbs(@as(f32, 0), bench.at(.{ 0, 0, front })[0], 1e-3);
        bench.stage.turn(90, 0, null);
        try expect(bench.at(.{ 0, 0, front })[0] > 0.5);
    }
}

test "gpu.model_stage: a model stands about in its idle, plays the clip that is named over and over, and one without either keeps still" {
    var bench = try Bench.init();
    defer bench.deinit();
    try expectEqual(Put.ready, try bench.putModel(.{ .model = "assets/walker.glb" }));
    try expect(!bench.stage.isStill());
    var animator = bench.stage.world.getComponent(bench.stage.stood, components.Animator).?;
    try std.testing.expectEqualStrings("Idle", animator.getClip());
    try expect(!animator.playing);

    try expectEqual(Put.ready, try bench.putModel(.{ .model = "assets/walker.glb", .clip = "Run" }));
    animator = bench.stage.world.getComponent(bench.stage.stood, components.Animator).?;
    try std.testing.expectEqualStrings("Run", animator.getClip());
    // Half a second long: 1.75 seconds in it is half way through the fourth time.
    bench.stage.turn(0, 1.75, null);
    try expectApproxEqAbs(@as(f32, 0.25), animator.time, 1e-4);

    for ([_]Look{ .{ .model = "cube" }, .{ .model = "assets/walker.glb", .clip = "Dance" }, .{ .model = "assets/puppet.glb" } }) |look| {
        try expectEqual(Put.ready, try bench.putModel(look));
        try expect(bench.stage.isStill());
    }
}

test "gpu.model_stage: what is on its way or is not there puts nothing on the table, and what stood there stays" {
    var bench = try Bench.init();
    defer bench.deinit();
    try expectEqual(Put.ready, try bench.putModel(.{ .model = "assets/walker.glb" }));
    const stood = bench.stage.stood;
    for ([_][]const u8{ "", "assets/none.glb", "assets/walker.glb#Sword", "hexagon" }) |name| {
        errdefer std.debug.print("\"{s}\"\n", .{name});
        try expectEqual(Put.nothing, try bench.putModel(.{ .model = name }));
    }
    bench.is_loading = true;
    try expectEqual(Put.loading, try bench.putModel(.{ .model = "assets/walker.glb" }));
    try expect(bench.stage.world.isAlive(stood));
    try expect(bench.stage.world.hasComponent(stood, components.MeshRenderer));
}

/// A hero twice as big as the file, far from the middle of their world, a hat under them and a
/// sword on their foot's bone, and a stranger beside them.
const Game = struct {
    world: World,
    hero: Entity = 0,
    hat: Entity = 0,
    sword: Entity = 0,

    fn init(mesh: []const u8, bone: []const u8) !Game {
        var made = Game{ .world = World.init(allocator) };
        const world = &made.world;
        errdefer world.deinit();
        const stranger = try world.createEntity();
        try world.setComponent(stranger, components.MeshRenderer, meshOf("sphere"));
        made.hero = try world.createEntity();
        try world.setComponent(made.hero, Transform, .{ .position = math.vec3(30, 5, -12), .rotation = math.quatFromNormAxisAngle(math.vec3_up, 1), .scale = math.vec3(2, 2, 2) });
        try world.setComponent(made.hero, components.MeshRenderer, meshOf(mesh));
        made.hat = try world.createEntity();
        try world.setParent(made.hat, made.hero);
        try world.setComponent(made.hat, Transform, .{ .position = math.vec3(0, 1.3, 0), .scale = math.vec3(0.2, 0.2, 0.2) });
        try world.setComponent(made.hat, components.MeshRenderer, meshOf("cube"));
        made.sword = try world.createEntity();
        try world.setComponent(made.sword, Transform, .{ .position = math.vec3(500, 0, 0) });
        try world.setComponent(made.sword, components.MeshRenderer, meshOf("cube"));
        var held = components.BoneAttachment{ .target = made.hero };
        held.setBone(bone);
        try world.setComponent(made.sword, components.BoneAttachment, held);
        return made;
    }
};

test "gpu.model_stage: somebody of the game is there with all that hangs on them, in the middle, as big as they are" {
    var bench = try Bench.init();
    defer bench.deinit();
    var game = try Game.init("assets/walker.glb", "LeftFoot");
    defer game.world.deinit();
    const before = game.world.write_revision;
    try expectEqual(Put.ready, try bench.putEntity(&game.world, game.hero, .{ .entity = "Hero" }));
    // The game is only read.
    try expectEqual(before, game.world.write_revision);
    const stage = &bench.stage;
    try expectEqual(@as(usize, 3), stage.copied);
    try std.testing.expectEqualSlices(Entity, &.{ game.hero, game.hat, game.sword }, stage.whose[0..3]);
    // 2.4 m of body and 0.4 m of hat over it. The sword is not measured, so nobody shrinks
    // when they draw one.
    try expectApproxEqAbs(@as(f32, 1.4), stage.size.half, 1e-3);
    try expectApproxEqAbs(@as(f32, 0.4472), stage.size.reach, 1e-3);
    const place = bench.placeOf(stage.stood);
    try expectApproxEqAbs(@as(f32, -1.4), place.position[1], 1e-3);
    try expectApproxEqAbs(@as(f32, 0), place.position[0], 1e-3);
    try expectApproxEqAbs(@as(f32, 2), place.scale[1], 1e-4);
    // Whom the sword goes by is the one on the table.
    try expectEqual(stage.stood, stage.world.getComponent(stage.copies[2], components.BoneAttachment).?.target);
    try expectEqual(@as(?Entity, stage.stood), stage.world.getParent(stage.copies[1]));
}

test "gpu.model_stage: a change in the game is a change on the table, and only other parts put them up anew" {
    var bench = try Bench.init();
    defer bench.deinit();
    var game = try Game.init("assets/walker.glb", "LeftFoot");
    defer game.world.deinit();
    const look = Look{ .entity = "Hero" };
    try expectEqual(Put.ready, try bench.putEntity(&game.world, game.hero, look));
    const stage = &bench.stage;
    const hat = stage.copies[1];
    // Nothing happened: nothing is asked.
    const asked = bench.asked;
    try expectEqual(Put.ready, try bench.putEntity(&game.world, game.hero, look));
    try expectEqual(asked, bench.asked);

    // They walk off, and the hat is painted: the same copies, in the same place.
    game.world.getComponentMut(game.hero, Transform).?.position = math.vec3(-70, 0, 0);
    try game.world.setComponent(game.hat, components.MaterialComponent, .{ .base_color = .{ 1, 0, 0, 1 } });
    try expectEqual(Put.ready, try bench.putEntity(&game.world, game.hero, look));
    try expectEqual(hat, stage.copies[1]);
    try expectEqual([4]f32{ 1, 0, 0, 1 }, @as([4]f32, stage.world.getComponent(hat, components.MaterialComponent).?.base_color));
    try expectApproxEqAbs(@as(f32, 0), bench.placeOf(stage.stood).position[0], 1e-3);
    // It snows on it. That stays where it lies while the table turns.
    try game.world.setComponent(game.hat, components.SurfaceWear, .{ .snow = 0.7 });
    try expectEqual(Put.ready, try bench.putEntity(&game.world, game.hero, look));
    const worn = stage.world.getComponent(hat, components.SurfaceWear).?;
    try expectEqual(@as(f32, 0.7), worn.snow);
    try expect(worn.moves);
    game.world.removeComponent(game.hat, components.SurfaceWear);
    // Without the paint again.
    game.world.removeComponent(game.hat, components.MaterialComponent);
    try expectEqual(Put.ready, try bench.putEntity(&game.world, game.hero, look));
    try expect(!stage.world.hasComponent(hat, components.MaterialComponent));
    try expect(!stage.world.hasComponent(hat, components.SurfaceWear));

    // The hat comes off: they are less tall now.
    game.world.destroyEntity(game.hat);
    try expectEqual(Put.ready, try bench.putEntity(&game.world, game.hero, look));
    try expectEqual(@as(usize, 2), stage.copied);
    try expectApproxEqAbs(@as(f32, 1.2), stage.size.half, 1e-3);
    // And they are somebody else: a cube of 2 m.
    try game.world.setComponent(game.hero, components.MeshRenderer, meshOf("cube"));
    try expectEqual(Put.ready, try bench.putEntity(&game.world, game.hero, look));
    try expectApproxEqAbs(@as(f32, 1), stage.size.half, 1e-3);
}

test "gpu.model_stage: somebody goes on as they do in the game, or plays the clip that is asked for" {
    var bench = try Bench.init();
    defer bench.deinit();
    var game = try Game.init("assets/walker.glb", "LeftFoot");
    defer game.world.deinit();
    var animator = components.Animator{ .time = 0.4 };
    animator.setClip("Walk");
    try game.world.setComponent(game.hero, components.Animator, animator);
    try game.world.setComponent(game.hero, components.AnimationLayers, .{});
    try expectEqual(Put.ready, try bench.putEntity(&game.world, game.hero, .{ .entity = "Hero" }));
    const stage = &bench.stage;
    stage.turn(0, 9.9, null);
    var shown = stage.world.getComponent(stage.stood, components.Animator).?;
    try std.testing.expectEqualStrings("Walk", shown.getClip());
    try expectApproxEqAbs(@as(f32, 0.4), shown.time, 1e-5);
    try expect(stage.isStill());

    try expectEqual(Put.ready, try stage.putEntity(bench.scratch.allocator(), bench.models(), &game.world, game.hero, &.{ .entity = "Hero", .clip = "Run" }, true));
    stage.turn(0, 0.7, null);
    shown = stage.world.getComponent(stage.stood, components.Animator).?;
    try std.testing.expectEqualStrings("Run", shown.getClip());
    try expectApproxEqAbs(@as(f32, 0.2), shown.time, 1e-4);
    try expect(!stage.world.hasComponent(stage.stood, components.AnimationLayers));
    try expect(!stage.isStill());
    // The one in the game still walks.
    try std.testing.expectEqualStrings("Walk", game.world.getComponent(game.hero, components.Animator).?.getClip());
}

test "gpu.model_stage: somebody whose model is on its way is waited for, and one with nothing to see shows nothing" {
    var bench = try Bench.init();
    defer bench.deinit();
    var game = try Game.init("assets/walker.glb", "LeftFoot");
    defer game.world.deinit();
    bench.is_loading = true;
    try expectEqual(Put.loading, try bench.putEntity(&game.world, game.hero, .{ .entity = "Hero" }));
    bench.is_loading = false;
    try expectEqual(Put.ready, try bench.putEntity(&game.world, game.hero, .{ .entity = "Hero" }));
    const ghost = try game.world.createEntity();
    try expectEqual(Put.nothing, try bench.putEntity(&game.world, ghost, .{ .entity = "Ghost" }));
    try expectEqual(@as(usize, 0), bench.stage.copied);
}

test "gpu.model_stage: of somebody made of more than there is room for the first ones are shown" {
    var bench = try Bench.init();
    defer bench.deinit();
    var game = World.init(allocator);
    defer game.deinit();
    const army = try game.createEntity();
    for (0..10) |_| {
        const troop = try game.createEntity();
        try game.setParent(troop, army);
        for (0..9) |_| {
            const soldier = try game.createEntity();
            try game.setParent(soldier, troop);
            try game.setComponent(soldier, components.MeshRenderer, meshOf("cube"));
        }
    }
    try expectEqual(Put.ready, try bench.putEntity(&game, army, .{ .entity = "Army" }));
    try expectEqual(@as(usize, model_stage.max_copied), bench.stage.copied);
}

test "gpu.model_stage: what is held is in the hand, whichever way the table is turned" {
    var bench = try Bench.init();
    defer bench.deinit();
    var project = try puppet_fixture.PuppetProject.init();
    defer project.deinit();
    var library = animation.Library.init(allocator);
    defer library.deinit();
    library.setRoot(project.root());
    var game = try Game.init("assets/puppet.glb", "Hand");
    defer game.world.deinit();
    try expectEqual(Put.ready, try bench.putEntity(&game.world, game.hero, .{ .entity = "Hero", .clip = "Stand" }));
    const stage = &bench.stage;
    for ([_]f32{ 0, 90, -130 }) |degrees| {
        stage.turn(degrees, 0, &library);
        // The hand is at (0.5, 1.5, 0) of a puppet that stands.
        const hand = bench.at(.{ 0.5, 1.5, 0 });
        const sword = bench.placeOf(stage.copies[2]).position;
        for (0..3) |axis| try expectApproxEqAbs(hand[axis], @as([4]f32, sword)[axis], 1e-3);
    }
}

test "gpu.model_stage: the light on it is as bright as is asked, in the sky and from the sun" {
    var bench = try Bench.init();
    defer bench.deinit();
    try expectEqual(Put.ready, try bench.putModel(.{ .model = "cube", .light = 1 }));
    const sun = bench.stage.world.getComponent(bench.stage.sun, components.LightComponent).?.intensity;
    try expectEqual(Put.ready, try bench.putModel(.{ .model = "cube", .light = 0.5 }));
    try expectApproxEqAbs(sun / 2, bench.stage.world.getComponent(bench.stage.sun, components.LightComponent).?.intensity, 1e-4);
    const skies = bench.stage.world.entitiesWith(components.Environment);
    try expectEqual(@as(usize, 1), skies.len);
    try expectApproxEqAbs(@as(f32, 0.5), bench.stage.world.getComponent(skies[0], components.Environment).?.sky_intensity, 1e-5);
}
