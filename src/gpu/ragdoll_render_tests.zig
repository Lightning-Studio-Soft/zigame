//! A character that falls, drawn (docs/PHYSICS.md → "A character that falls"):
//! a person, an animal on four legs with a tail, a fighter in wide clothes and
//! a creature on six legs each fall, lie still and get up. In every picture of
//! the strip the mesh is drawn where the parts of its body are, and a second
//! one of the same model, whose clips play on, stands beside it as it stood.
//! `ZIGAME_RAGDOLL_PNG_DIR=<folder>` writes the strips there to look at.
//! Needs a GPU (a headless adapter).
const std = @import("std");
const headless = @import("headless.zig");
const shadow_changes = @import("shadow_changes_render_tests.zig");
const world_renderer = @import("world_renderer.zig");
const body_sample = @import("../animation/body_sample.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const component_registry = @import("../ecs/component_registry.zig");
const event_bus = @import("../components/event_bus.zig");
const body_plan = @import("../physics/body_plan.zig");
const fixture = @import("../physics/ragdoll_fixture.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const timeline_file = @import("../story/timeline_file.zig");
const timeline_runner = @import("../story/timeline_runner.zig");
const Entity = @import("../ecs/world.zig").Entity;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const Stage = fixture.Stage;
const size: u32 = 300;

fn addBlock(stage: *Stage, at: math.Vec, scale: math.Vec, material: []const u8) !void {
    const block = try stage.world.createNamedEntity("Slab");
    try stage.world.setComponent(block, components.Transform, .{ .position = at, .scale = scale });
    var renderer = components.MeshRenderer{};
    renderer.setMesh("cube");
    renderer.setMaterial(material);
    try stage.world.setComponent(block, components.MeshRenderer, renderer);
}

/// The ground everyone lies on, and the light.
fn addGroundAndSun(stage: *Stage) !void {
    try addBlock(stage, math.vec3(0, -0.05, 0), math.vec3(30, 0.1, 30), "#59616b");
    const sun = try stage.world.createNamedEntity("Sun");
    try stage.world.setComponent(sun, components.Transform, components.Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
    try stage.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
}

/// From the side and a little above: the one that falls, and the one beside it.
fn viewOfBoth() world_renderer.EntityCamera {
    const target = math.vec3(0.35, 0.55, -0.2);
    return world_renderer.EntityCamera.lookingAt(target + math.vec3(1.9, 1.5, 2.6), target);
}

/// Where a point of the world is in the picture, or null outside it.
fn pixelOf(view: *const world_renderer.EntityCamera, point: math.Vec) ?usize {
    const clip = math.mul(math.vec4(point[0], point[1], point[2], 1), math.mul(view.viewMatrix(), view.projectionMatrix(1)));
    if (!(clip[3] > 0)) return null;
    const x = (clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, size);
    const y = (0.5 - clip[1] / clip[3] * 0.5) * @as(f32, size);
    if (!(x >= 0 and y >= 0 and x < @as(f32, size) and y < @as(f32, size))) return null;
    return @as(usize, @intFromFloat(y)) * size + @as(usize, @intFromFloat(x));
}

/// The scene as it is now, and the same with each of two models hidden: the
/// pixels that change are that one's own.
const Shot = struct {
    models: [2]Entity,
    with: []u8,
    without: [2][]u8,

    fn take(stage: *Stage, renderer: *world_renderer.WorldRenderer, view: *const world_renderer.EntityCamera, models: [2]Entity) !Shot {
        var shot = Shot{ .models = models, .with = try drawAll(stage, renderer, view), .without = .{ &.{}, &.{} } };
        errdefer shot.deinit();
        for (models, &shot.without) |model, *without| {
            stage.world.getComponentMut(model, components.MeshRenderer).?.visible = false;
            defer stage.world.getComponentMut(model, components.MeshRenderer).?.visible = true;
            without.* = try drawAll(stage, renderer, view);
        }
        return shot;
    }

    fn drawAll(stage: *Stage, renderer: *world_renderer.WorldRenderer, view: *const world_renderer.EntityCamera) ![]u8 {
        const device = try headless.sharedDevice();
        return headless.renderToPixels(allocator, renderer, device.instance, &stage.world, view.camera(), size, size, 0, null);
    }

    fn deinit(self: *const Shot) void {
        for ([_][]u8{ self.with, self.without[0], self.without[1] }) |pixels| allocator.free(pixels);
    }

    /// How much of the body of `models[which]`, as it is now, is drawn on it
    /// here: 1 for all of its parts.
    fn share(self: *const Shot, stage: *Stage, view: *const world_renderer.EntityCamera, which: usize) !f32 {
        const on = try drawnOn(stage, self.models[which], view, self.with, self.without[which]);
        return @as(f32, @floatFromInt(on[0])) / @as(f32, @floatFromInt(@max(on[1], 1)));
    }
};

/// How many of the parts of `model`'s body have their middle drawn on it, of
/// how many: the pixels that change when it is hidden are its own.
fn drawnOn(stage: *Stage, model: Entity, view: *const world_renderer.EntityCamera, with: []const u8, without: []const u8) ![2]u32 {
    const loaded = stage.library.get(stage.who.file()) orelse return error.TestUnexpectedResult;
    const body = stage.library.body(stage.who.file(), "") orelse return error.TestUnexpectedResult;
    const places = body_sample.placesOf(stage.arena.allocator(), &stage.world, model, loaded, body, .shown) orelse return error.TestUnexpectedResult;
    const frame = body_plan.Frame.of(world_matrices.worldOf(&stage.world, model));
    var counted: [2]u32 = .{ 0, 0 };
    for (body.plan.list(), places[0..body.plan.count]) |*part, place| {
        const pixel = pixelOf(view, frame.point(place.point(part.middle))) orelse continue;
        counted[1] += 1;
        const before = with[pixel * 4 ..][0..3];
        const after = without[pixel * 4 ..][0..3];
        var difference: u32 = 0;
        for (before, after) |one, other| difference += @abs(@as(i32, one) - @as(i32, other));
        counted[0] += @intFromBool(difference > 12);
    }
    return counted;
}

test "ragdoll, drawn: four characters fall, lie and get up with their mesh on their body, and the one beside each stands" {
    const device = try headless.sharedDevice();
    for (fixture.Who.all) |who| {
        const stage = try Stage.init(who);
        defer stage.deinit();
        try addGroundAndSun(stage);
        const bystander = try stage.world.createNamedEntity("Bystander");
        const beside = try stage.addCharacter(bystander, math.vec3(1.3, 0, -0.9));
        stage.ragdoll().get_up_after = 0.4;
        switch (who) {
            .climber, .swarmling => stage.ragdoll().setClip(.back, "Idle"),
            .fox => stage.ragdoll().setClip(.front, "Survey"),
            .fighter => stage.ragdoll().setClip(.back, "knockdown"),
        }

        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.setAssetRoot(stage.root());
        var film = fixture.Film.init();
        defer film.deinit();
        const view = viewOfBoth();
        var bystander_on: u32 = 0;
        var pictures: u32 = 0;
        var told = false;
        var least: f32 = 1;
        for (0..400) |step| {
            stage.tick();
            if (step == 5) stage.ragdoll().fall();
            const at = step -| 5;
            const due = step == 4 or (at > 0 and at <= 60 and at % 10 == 0) or (stage.ragdoll().state == .getting_up and at % 12 == 0) or (at > 60 and !told and stage.ragdoll().state == .animated);
            if (!due) continue;
            if (at > 60 and stage.ragdoll().state == .animated) told = true;
            const shot = try Shot.take(stage, &renderer, &view, .{ stage.model, beside });
            defer shot.deinit();
            least = @min(least, try shot.share(stage, &view, 0));
            bystander_on += @intFromBool(try shot.share(stage, &view, 1) > 0.6);
            pictures += 1;
            try film.add(try allocator.dupe(u8, shot.with), size, size);
        }
        try film.keep(try std.fmt.allocPrint(stage.arena.allocator(), "{s}_drawn", .{@tagName(who)}));
        std.debug.print("\n[drawn] {s}: {d} pictures, at least {d:.2} of its parts drawn on it, the one beside it in {d}", .{ @tagName(who), pictures, least, bystander_on });
        try expect(pictures >= 9 and told);
        try expect(least >= 0.85);
        try expect(bystander_on == pictures);
    }
}

// Whoever keeps what it drew for the next picture asks whether anything poses
// it, and an `Animator` isn't all that does.
test "ragdoll, drawn: of two with no clips at all one falls and one is bent by hand, and the next picture shows both" {
    const device = try headless.sharedDevice();
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    try addGroundAndSun(stage);
    const statue = try stage.world.createNamedEntity("Statue");
    const bent = try stage.addCharacter(statue, math.vec3(1.3, 0, -0.9));
    for ([_]Entity{ stage.model, bent }) |model| stage.world.removeComponent(model, components.Animator);
    stage.world.removeComponent(bent, components.Ragdoll);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(stage.root());
    var film = fixture.Film.init();
    defer film.deinit();
    const view = viewOfBoth();
    const models = [2]Entity{ stage.model, bent };
    stage.run(10);
    const before = try Shot.take(stage, &renderer, &view, models);
    defer before.deinit();
    try film.add(try allocator.dupe(u8, before.with), size, size);
    for (0..2) |which| try expect(try before.share(stage, &view, which) >= 0.85);

    var posed = components.PosedBones{};
    try posed.set("Spine", .{ .turn = .{ 70, 0, 0 } }, 0);
    try stage.world.setComponent(bent, components.PosedBones, posed);
    stage.ragdoll().fall();
    for (0..3) |_| {
        stage.run(30);
        const now = try Shot.take(stage, &renderer, &view, models);
        defer now.deinit();
        try film.add(try allocator.dupe(u8, now.with), size, size);
        for ([_][]const u8{ "falls", "bent" }, 0..) |who, which| {
            const drawn = try now.share(stage, &view, which);
            const as_it_stood = try before.share(stage, &view, which);
            std.debug.print("\n[drawn] the one that {s}, with no clips: {d:.2} of its parts drawn on it, {d:.2} on it as it stood", .{ who, drawn, as_it_stood });
            try expect(drawn >= 0.85);
            // One drawn as it was before would be found out.
            try expect(as_it_stood < 0.7);
        }
    }
    try expect(stage.ragdoll().state == .limp);
    try film.keep("no_clips_drawn");
}

test "ragdoll, drawn: nothing that was kept is left of one that falls or is bent, their shadows neither" {
    const device = try headless.sharedDevice();
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    try addGroundAndSun(stage);
    const statue = try stage.world.createNamedEntity("Statue");
    const bent = try stage.addCharacter(statue, math.vec3(1.3, 0, -0.9));
    // With no clips both stand still, among all that is drawn once and kept.
    for ([_]Entity{ stage.model, bent }) |model| stage.world.removeComponent(model, components.Animator);
    stage.world.removeComponent(bent, components.Ragdoll);

    var kept = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer kept.deinit();
    var anew = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer anew.deinit();
    anew.keep_draws = false;
    anew.keep_shadow_maps = false;
    const renderers = [2]*world_renderer.WorldRenderer{ &kept, &anew };
    for (renderers) |renderer| renderer.setAssetRoot(stage.root());
    var film = fixture.Film.init();
    defer film.deinit();
    const view = viewOfBoth();
    for (0..shadow_changes.at_rest) |_| {
        stage.tick();
        allocator.free(try Shot.drawAll(stage, &kept, &view));
    }

    var worst: usize = 0;
    for (0..24) |moment| {
        if (moment == 1) {
            var posed = components.PosedBones{};
            try posed.set("Spine", .{ .turn = .{ 70, 0, 0 } }, 0);
            try stage.world.setComponent(bent, components.PosedBones, posed);
            stage.ragdoll().fall();
        }
        stage.run(5);
        var pictures: [2][]u8 = undefined;
        for (renderers, &pictures) |renderer, *pixels| pixels.* = try Shot.drawAll(stage, renderer, &view);
        defer for (pictures) |pixels| allocator.free(pixels);
        const off = try shadow_changes.farOff(pictures[0], pictures[1], size, 24);
        worst = @max(worst, off.blots);
        if (moment % 6 != 0 and off.blots == 0) continue;
        for (pictures) |pixels| try film.add(try allocator.dupe(u8, pixels), size, size);
    }
    try film.keep("kept_and_anew");
    std.debug.print("\n[drawn] what was kept beside what is drawn anew: {d} pixels are something else", .{worst});
    try std.testing.expectEqual(0, worst);
    try expect(stage.ragdoll().state == .limp);
}

/// A time line played beside a stage, as the session plays one.
const Played = struct {
    registry: component_registry.ComponentRegistry,
    bus: event_bus.Bus,
    runner: timeline_runner.Runner,

    fn init(text: []const u8) !Played {
        var played = Played{ .registry = .init(allocator), .bus = .init(allocator), .runner = .init(allocator, "") };
        errdefer played.deinit();
        try components.registerBuiltins(&played.registry);
        var diag: timeline_file.Diag = .{};
        try played.runner.cache.put("timelines/film.timeline.json", text, &diag);
        return played;
    }

    fn deinit(self: *Played) void {
        self.runner.deinit();
        self.bus.deinit();
        self.registry.deinit();
    }

    fn tick(self: *Played, stage: *Stage) void {
        const frame: timeline_runner.Frame = .{
            .runner = &self.runner,
            .world = &stage.world,
            .registry = &self.registry,
            .bus = &self.bus,
            .hooks = .{ .ctx = self, .cue = nothing },
            .dt = fixture.step_seconds,
        };
        timeline_runner.advance(&frame);
        stage.tick();
        timeline_runner.film(&frame);
    }

    fn nothing(_: *anyopaque, _: Entity, _: timeline_runner.Cue) void {}
};

test "ragdoll, drawn: whom a film moves, bends and has fall is drawn where they are, and so is their shadow" {
    const device = try headless.sharedDevice();
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    try addGroundAndSun(stage);
    stage.world.removeComponent(stage.model, components.Animator);
    var posed = components.PosedBones{};
    try posed.set("Spine", .{ .turn = .{ 0, 0, 0 } }, 0);
    try stage.world.setComponent(stage.model, components.PosedBones, posed);
    const at: [4]f32 = stage.heroAt();
    const text = try std.fmt.allocPrint(allocator,
        \\{{ "length": 9, "keys": [
        \\  {{ "at": 0, "entity": "Hero", "field": "Transform.position", "value": [{d}, {d}, {d}] }},
        \\  {{ "at": 0.8, "entity": "Hero", "field": "Transform.position", "value": [{d}, {d}, {d}] }},
        \\  {{ "at": 0, "entity": "Model", "field": "PosedBones.bones.Spine.turn", "value": [0, 0, 0] }},
        \\  {{ "at": 0.8, "entity": "Model", "field": "PosedBones.bones.Spine.turn", "value": [70, 0, 0] }},
        \\  {{ "at": 0, "entity": "Model", "field": "Ragdoll.state", "value": "animated" }},
        \\  {{ "at": 1, "entity": "Model", "field": "Ragdoll.state", "value": "limp" }} ] }}
    , .{ at[0], at[1], at[2], at[0] + 0.7, at[1], at[2] - 0.4 });
    defer allocator.free(text);
    var played = try Played.init(text);
    defer played.deinit();

    var kept = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer kept.deinit();
    var anew = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer anew.deinit();
    anew.keep_draws = false;
    anew.keep_shadow_maps = false;
    const renderers = [2]*world_renderer.WorldRenderer{ &kept, &anew };
    for (renderers) |renderer| renderer.setAssetRoot(stage.root());
    var film = fixture.Film.init();
    defer film.deinit();
    const view = viewOfBoth();
    for (0..shadow_changes.at_rest) |_| {
        stage.tick();
        allocator.free(try Shot.drawAll(stage, &kept, &view));
    }
    const line = try stage.world.createNamedEntity("Film");
    var plays: components.Timeline = .{ .state = .playing };
    plays.setFile("timelines/film.timeline.json");
    try stage.world.setComponent(line, components.Timeline, plays);

    for (0..24) |moment| {
        for (0..5) |_| played.tick(stage);
        var pictures: [2][]u8 = undefined;
        for (renderers, &pictures) |renderer, *pixels| pixels.* = try Shot.drawAll(stage, renderer, &view);
        defer for (pictures) |pixels| allocator.free(pixels);
        const off = try shadow_changes.farOff(pictures[0], pictures[1], size, 24);
        if (moment % 6 == 0 or off.blots > 0) for (pictures) |pixels| try film.add(try allocator.dupe(u8, pixels), size, size);
        errdefer film.keep("a_film_kept_and_anew") catch {};
        try std.testing.expectEqual(0, off.blots);
    }
    try film.keep("a_film_kept_and_anew");
    try std.testing.expectApproxEqAbs(@as(f32, 70), stage.world.getComponent(stage.model, components.PosedBones).?.list()[0].turn[0], 1e-3);
    try expect(stage.ragdoll().state == .limp);
    try expect(stage.ragdoll().position[1] < 0.6);
}
