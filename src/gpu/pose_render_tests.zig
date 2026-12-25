//! Characters posed by hand, drawn (docs/RENDERING.md → "Animation"): the
//! figures built in code play their clips, one turns its head and lifts an arm
//! over the clip it walks by, takes a pose kept in a file, hands its arm from
//! the limb solver to its bones and back, and a tail of twelve bones points at
//! what goes past it. `ZIGAME_RAGDOLL_PNG_DIR=<folder>` writes the strips there
//! to look at. Needs a GPU (a headless adapter).
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const animation_system = @import("../animation/system.zig");
const figures = @import("../animation/figure_fixture.zig");
const library_mod = @import("../animation/library.zig");
const limb_match = @import("../animation/limb_match.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const math = @import("../math/vec.zig");
const Film = @import("../physics/ragdoll_fixture.zig").Film;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const size: u32 = 300;

/// A floor, a sun and one character of the figures', played and drawn.
const Scene = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    world: World,
    library: library_mod.Library,
    renderer: world_renderer.WorldRenderer,
    film: Film,
    model: Entity = 0,
    view: world_renderer.EntityCamera,

    fn init(glb: []const u8, clip: []const u8) !*Scene {
        const device = try headless.sharedDevice();
        const self = try allocator.create(Scene);
        errdefer allocator.destroy(self);
        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .world = World.init(allocator),
            .library = library_mod.Library.init(allocator),
            .renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue),
            .film = Film.init(),
            .view = world_renderer.EntityCamera.lookingAt(math.vec3(1.9, 1.5, 2.6), math.vec3(0, 0.85, 0)),
        };
        const root = self.buffer[0..try self.tmp.dir.realPath(std.testing.io, &self.buffer)];
        try self.tmp.dir.createDirPath(std.testing.io, "assets");
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/figure.glb", .data = glb });
        self.library.setRoot(root);
        self.renderer.setAssetRoot(root);
        const floor = try self.world.createNamedEntity("Floor");
        try self.world.setComponent(floor, components.Transform, .{ .position = math.vec3(0, -0.05, 0), .scale = math.vec3(30, 0.1, 30) });
        var slab = components.MeshRenderer{};
        slab.setMesh("cube");
        slab.setMaterial("#59616b");
        try self.world.setComponent(floor, components.MeshRenderer, slab);
        const sun = try self.world.createNamedEntity("Sun");
        try self.world.setComponent(sun, components.Transform, components.Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
        try self.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
        self.model = try self.world.createNamedEntity("Figure");
        try self.world.setComponent(self.model, components.Transform, .{});
        var renderer = components.MeshRenderer{};
        renderer.setMesh("assets/figure.glb");
        try self.world.setComponent(self.model, components.MeshRenderer, renderer);
        var animator = components.Animator{};
        animator.setClip(clip);
        try self.world.setComponent(self.model, components.Animator, animator);
        return self;
    }

    fn deinit(self: *Scene) void {
        self.film.deinit();
        self.renderer.deinit();
        self.world.deinit();
        self.library.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn run(self: *Scene, steps: usize) void {
        for (0..steps) |_| animation_system.tickWith(&self.world, .{ .library = &self.library }, 1.0 / 60.0);
    }

    /// The picture now. Caller frees.
    fn draw(self: *Scene) ![]u8 {
        const device = try headless.sharedDevice();
        return headless.renderToPixels(allocator, &self.renderer, device.instance, &self.world, self.view.camera(), size, size, 0, null);
    }

    /// Draw one for the strip and count the pixels that are the figure's.
    fn take(self: *Scene) !u32 {
        const with = try self.draw();
        errdefer allocator.free(with);
        self.world.getComponentMut(self.model, components.MeshRenderer).?.visible = false;
        const without = try self.draw();
        // Asked for again: the renderer keeps what nobody has asked to write.
        self.world.getComponentMut(self.model, components.MeshRenderer).?.visible = true;
        defer allocator.free(without);
        const own = differing(with, without);
        try self.film.add(with, size, size);
        return own;
    }
};

/// Pixels that are not the same in two pictures.
fn differing(first: []const u8, second: []const u8) u32 {
    var count: u32 = 0;
    for (0..size * size) |pixel| {
        var difference: u32 = 0;
        for (first[pixel * 4 ..][0..3], second[pixel * 4 ..][0..3]) |one, other| difference += @abs(@as(i32, one) - @as(i32, other));
        count += @intFromBool(difference > 24);
    }
    return count;
}

test "figures, drawn: each plays its clips" {
    for ([_]struct { *const fn (std.mem.Allocator) anyerror![]u8, []const u8, []const []const u8 }{
        .{ figures.heroGlb, "hero", &.{ "Idle", "Walk", "Get up back", "Get up front", "Crawl", "Clap" } },
        .{ figures.stockyGlb, "stocky", &.{"Rest"} },
        .{ figures.striderGlb, "strider", &.{ "Idle", "Walk" } },
    }) |case| {
        const glb = try case[0](allocator);
        defer allocator.free(glb);
        for (case[2]) |clip| {
            const scene = try Scene.init(glb, clip);
            defer scene.deinit();
            for (0..8) |_| {
                try expect(try scene.take() > 2000);
                scene.run(if (std.mem.startsWith(u8, clip, "Get")) 18 else 9);
            }
            var name: [64]u8 = undefined;
            const written = try std.fmt.bufPrint(&name, "figure_{s}_{s}", .{ case[1], clip });
            std.mem.replaceScalar(u8, written, ' ', '_');
            try scene.film.keep(written);
        }
    }
}

/// The figure's left hand's palm from its wrist, at rest.
const palm = math.vec3(0.09, -0.02, 0);

test "bones turned by hand, drawn: a walker that looks round and points" {
    const glb = try figures.heroGlb(allocator);
    defer allocator.free(glb);
    const scene = try Scene.init(glb, "Walk");
    defer scene.deinit();
    try scene.world.setComponent(scene.model, components.PosedBones, .{});
    const posed = scene.world.getComponentMut(scene.model, components.PosedBones).?;
    scene.run(6);
    const plain = try scene.draw();
    defer allocator.free(plain);
    for (0..8) |picture| {
        if (picture == 1) {
            // Added to the walk's own nod; the arm is over what the walk does.
            try posed.set("Neck", .{ .mode = .add, .turn = .{ 0, 35, 0 } }, 0.35);
            try posed.set("Head", .{ .mode = .add, .turn = .{ -6, 40, 0 } }, 0.35);
            try posed.set("LeftArm", .{ .turn = .{ -70, 0, 8 } }, 0.35);
            try posed.set("LeftForeArm", .{ .turn = .{ 0, 0, 0 } }, 0.35);
        }
        if (picture == 5) posed.releaseAll(0.35);
        try expect(try scene.take() > 2000);
        scene.run(12);
    }
    try expect(posed.list().len == 0);
    try scene.film.keep("pose_look_and_point");
}

test "a pose kept in a file, drawn: faded in and out like any clip" {
    const glb = try figures.heroGlb(allocator);
    defer allocator.free(glb);
    const scene = try Scene.init(glb, "Idle");
    defer scene.deinit();
    try scene.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/figure.glb.poses.json", .data =
        \\{"poses": {"Sit": {
        \\  "Hips": {"turn": [-6, 0, 0], "move": [0, -0.45, -0.1]},
        \\  "LeftUpLeg": [-84, 0, 0], "RightUpLeg": [-84, 0, 0],
        \\  "LeftLeg": [88, 0, 0], "RightLeg": [88, 0, 0],
        \\  "LeftFoot": [0, 0, 0], "RightFoot": [0, 0, 0],
        \\  "LeftArm": [-20, 0, -74], "RightArm": [-20, 0, 74],
        \\  "LeftForeArm": [0, -54, -12], "RightForeArm": [0, 54, 12],
        \\  "LeftHand": [0, 0, 0], "RightHand": [0, 0, 0],
        \\  "Head": [8, 0, 0]
        \\}}}
    });
    const seat = try scene.world.createNamedEntity("Seat");
    try scene.world.setComponent(seat, components.Transform, .{ .position = math.vec3(0, 0.22, -0.16), .scale = math.vec3(0.5, 0.44, 0.42) });
    var box = components.MeshRenderer{};
    box.setMesh("cube");
    box.setMaterial("#8a6b4a");
    try scene.world.setComponent(seat, components.MeshRenderer, box);
    scene.world.getComponentMut(scene.model, components.Animator).?.fade = 0.5;
    for (0..8) |picture| {
        const animator = scene.world.getComponentMut(scene.model, components.Animator).?;
        if (picture == 1) animator.setClip("Sit");
        if (picture == 5) animator.setClip("Idle");
        try expect(try scene.take() > 1500);
        scene.run(9);
    }
    try scene.film.keep("pose_sit_from_a_file");
}

test "one arm by its limb, by hand and by its limb again, drawn" {
    const glb = try figures.heroGlb(allocator);
    defer allocator.free(glb);
    const scene = try Scene.init(glb, "Idle");
    defer scene.deinit();
    const ball = try scene.world.createNamedEntity("Ball");
    const held = math.vec3(0.34, 1.32, 0.42);
    try scene.world.setComponent(ball, components.Transform, .{ .position = held, .scale = math.splat3(0.09) });
    var round = components.MeshRenderer{};
    round.setMesh("sphere");
    round.setMaterial("#ffd23f");
    try scene.world.setComponent(ball, components.MeshRenderer, round);
    var ik = components.LimbIk{};
    const limb = ik.add("LeftHand", "LeftHand").?;
    limb.pad = palm;
    limb.pole = math.vec3(0.4, -1, 0);
    limb.fade = 0.3;
    limb.reachFor(held, math.vec3_zero);
    try scene.world.setComponent(scene.model, components.LimbIk, ik);
    scene.run(40);
    const loaded = scene.library.get("assets/figure.glb").?;
    for (0..8) |picture| {
        if (picture == 1) {
            // It stays where it is, now by its bones; from there it waves.
            try limb_match.match(scene.library.frameAllocator(), &scene.world, scene.model, loaded, 0, .fk, 0);
            const posed = scene.world.getComponentMut(scene.model, components.PosedBones).?;
            try posed.set("LeftArm", .{ .turn = .{ 0, 0, 35 } }, 0.3);
            try posed.set("LeftForeArm", .{ .turn = .{ 0, 0, 65 } }, 0.3);
            try posed.set("LeftHand", .{ .turn = .{ 0, 0, 10 } }, 0.3);
        }
        // Back to the limb, which holds the hand where it is, then takes it to
        // the ball again.
        if (picture == 4) try limb_match.match(scene.library.frameAllocator(), &scene.world, scene.model, loaded, 0, .ik, 0.1);
        if (picture == 5) scene.world.getComponentMut(scene.model, components.LimbIk).?.limbs[0].reachFor(held, math.vec3_zero);
        try expect(try scene.take() > 2000);
        scene.run(9);
    }
    try scene.film.keep("pose_arm_by_limb_and_by_hand");
}

test "a tail of twelve bones, drawn: it points at what goes past and no joint bends farther than it can" {
    const glb = try figures.striderGlb(allocator);
    defer allocator.free(glb);
    const scene = try Scene.init(glb, "Idle");
    defer scene.deinit();
    scene.view = world_renderer.EntityCamera.lookingAt(math.vec3(2.6, 2.2, -3.4), math.vec3(0, 0.95, -0.7));
    const ball = try scene.world.createNamedEntity("Ball");
    try scene.world.setComponent(ball, components.Transform, .{ .scale = math.splat3(0.12) });
    var round = components.MeshRenderer{};
    round.setMesh("sphere");
    round.setMaterial("#ffd23f");
    try scene.world.setComponent(ball, components.MeshRenderer, round);
    var ik = components.LimbIk{};
    const limb = ik.add("Tail", "Tail12").?;
    limb.bends = 11;
    limb.limits = true;
    limb.plant = false;
    limb.fade = 0.3;
    // It follows what moves fast instead of stepping after it.
    limb.step_time = 0;
    try scene.world.setComponent(scene.model, components.LimbIk, ik);
    var most_off: f32 = 0;
    for (0..8 * 14) |step| {
        // From one side, over its back, to the other.
        const along = @as(f32, @floatFromInt(step)) / (8 * 14);
        const angle = (along - 0.5) * std.math.pi * 0.9;
        const goal = math.vec3(0.85 * @sin(angle), 1 + 0.55 * @cos(angle), -0.9 - 0.1 * @cos(angle));
        scene.world.getComponentMut(ball, components.Transform).?.position = goal;
        scene.world.getComponentMut(scene.model, components.LimbIk).?.limbs[0].reachFor(goal, math.vec3_zero);
        if (step % 14 == 0) try expect(try scene.take() > 1500);
        scene.run(1);
        const now = &scene.world.getComponent(scene.model, components.LimbIk).?.limbs[0];
        if (step > 40) most_off = @max(most_off, math.length3(now.contact - goal)[0]);
    }
    std.debug.print("\n[drawn] a tail of twelve bones is {d:.4} m from what it points at at most\n", .{most_off});
    try expect(most_off < 0.005);
    try scene.film.keep("pose_tail_points");
}

test "a clip of one figure on another, drawn: the hero's on the stocky one" {
    const hero = try figures.heroGlb(allocator);
    defer allocator.free(hero);
    const stocky = try figures.stockyGlb(allocator);
    defer allocator.free(stocky);
    for ([_][]const u8{ "Walk", "Get up front", "Crawl", "Clap" }) |clip| {
        for ([_]bool{ false, true }) |corrected| {
            const scene = try Scene.init(stocky, clip);
            defer scene.deinit();
            try scene.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/hero.glb", .data = hero });
            var text: [128]u8 = undefined;
            try scene.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/figure.glb.clips.json", .data = try std.fmt.bufPrint(&text, "{{\"assets/hero.glb\": {{\"feet\": {}, \"hands\": {}}}}}", .{ corrected, corrected }) });
            for (0..8) |_| {
                try expect(try scene.take() > 1500);
                scene.run(if (std.mem.startsWith(u8, clip, "Get")) 21 else 9);
            }
            var name: [64]u8 = undefined;
            const written = try std.fmt.bufPrint(&name, "borrowed_{s}{s}", .{ clip, if (corrected) "" else "_uncorrected" });
            std.mem.replaceScalar(u8, written, ' ', '_');
            try scene.film.keep(written);
        }
    }
}
