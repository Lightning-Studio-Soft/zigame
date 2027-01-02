//! A card whose driver takes seconds for one lit pipeline (`lit_ahead.zig`):
//! before the first frame only what the scene shows is made, everything else
//! behind the frames, and nothing is ever drawn late or without. Driven on
//! whatever card the tests have, by saying that it is such a one
//! (`ForwardPipeline.sparing`).
//!
//! Counted and not timed. All but the first need a GPU; without an adapter they
//! skip.
const std = @import("std");
const wgpu = @import("wgpu");
const adapter_class = @import("adapter_class.zig");
const decal_pipeline = @import("decal_pipeline.zig");
const first_use = @import("first_use_render_tests.zig");
const forward = @import("forward_pipeline.zig");
const frame_costs = @import("frame_costs.zig");
const gpu_errors = @import("gpu_errors.zig");
const headless = @import("headless.zig");
const lit_ahead = @import("lit_ahead.zig");
const meanwhile = @import("meanwhile.zig");
const measured_frame = @import("measured_frame.zig");
const pipeline_builder = @import("pipeline_builder.zig");
const pipeline_share = @import("pipeline_share.zig");
const screen_pass = @import("screen_pass.zig");
const sun_asks = @import("sun_asks.zig");
const sun_asks_tests = @import("sun_asks_tests.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const surface_render = @import("surface_render_tests.zig");
const water_pipeline = @import("water_pipeline.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const log = @import("../util/log.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const Patience = @import("../harness/patience.zig").Patience;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const LitVariant = forward.LitVariant;
const Entity = @import("../ecs/world.zig").Entity;
const Material = components.MaterialComponent;
const Window = first_use.Window;

const gray = Material{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 0.9 };
/// The floor of every window here: solid, seen from one side, no post-processing.
const floor = LitVariant{ .toon = false, .holes = false };

fn toon() Material {
    return .{ .base_color = .{ 0.8, 0.3, 0.2, 1 }, .model = .toon };
}

test "what is made behind the frames: what the scene may show next, then what the project names, then the rest, each once" {
    var lit = forward.LitPipelines{};
    const made: wgpu.WGPURenderPipeline = @ptrFromInt(0x1000);
    var plan = lit_ahead.Plan{};
    // A renderer that never warmed up makes nothing nobody asked for.
    try expectEqual(null, plan.next(&lit, .none, false, false, false));

    // Noted by a frame, and one from before the weather changed.
    const twin = LitVariant{ .toon = true, .holes = true, .hdr = true };
    plan.expected.set(lit_ahead.placeOf(twin));
    plan.expected.set(lit_ahead.placeOf(.{ .toon = false, .weather = .full }));
    try expectEqual(twin, plan.next(&lit, .none, false, false, false).?);
    // In a worker's hands it is not given out again.
    plan.making.set(lit_ahead.placeOf(twin));
    try expectEqual(null, plan.next(&lit, .none, false, false, false));

    // What the models on a screen need outlasts the scene.
    plan.expected = .empty;
    plan.models.set(lit_ahead.placeOf(.{ .toon = true, .skinned = true }));
    try expectEqual(LitVariant{ .toon = true, .skinned = true }, plan.next(&lit, .none, false, false, false).?);
    // And has no weather, whatever the scene has.
    try expectEqual(LitVariant{ .toon = true, .skinned = true }, plan.next(&lit, .full, false, false, false).?);

    // Everything after a warm-up: 48, none twice, the plainest of the kind of
    // picture that is shown before any of the other.
    plan = .{ .all = true };
    var order: [forward.most_warmed]LitVariant = undefined;
    var count: usize = 0;
    while (plan.next(&lit, .none, false, false, true)) |variant| : (count += 1) {
        try expect(lit.get(variant) == null);
        order[count] = variant;
        lit.put(variant, made);
    }
    try expectEqual(48, count);
    try expectEqual(LitVariant{ .toon = false, .holes = false, .hdr = true }, order[0]);
    for (order[0..24]) |variant| try expect(variant.hdr);
    for (order[24..48]) |variant| try expect(!variant.hdr);
    // A scene with a `Weather` has 32 solid ones of its own; the 16 that blend are there.
    count = 0;
    while (plan.next(&lit, .full, false, false, true)) |variant| : (count += 1) {
        try expect(variant.weather == .full);
        lit.put(variant, made);
    }
    try expectEqual(32, count);
    // One whose sun has a size has all 48 of its own, and what was noted for the other kind is not made.
    plan.expected.set(lit_ahead.placeOf(.{ .toon = false, .uv1 = true }));
    count = 0;
    while (plan.next(&lit, .none, false, true, true)) |variant| : (count += 1) {
        try expect(variant.soft_sun);
        lit.put(variant, made);
    }
    try expectEqual(48, count);
}

test "a lit shader holds a soft sun's rays and a hard edge's reads once, which is most of what Direct3D 12's old compiler takes its time for" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    for ([_][]const u8{ forward.main_shader_src, forward.skin_main_shader_src }) |text| {
        for ([_][]const u8{ "fs_main", "fs_main_hdr" }) |entry| try expectEqual(sun_asks_tests.Copies{ .rays = 1, .hard = 1 }, try sun_asks_tests.copiesIn(arena_state.allocator(), text, entry));
    }
    for (surface_pipeline.module_src) |text| {
        for ([_][]const u8{ "fs_surface", "fs_surface_hdr" }) |entry| try expectEqual(sun_asks_tests.Copies{ .rays = 1, .hard = 1 }, try sun_asks_tests.copiesIn(arena_state.allocator(), text, entry));
    }
}

test "a pipeline for one kind of sun stands in for the other, and for nothing else" {
    var lit = forward.LitPipelines{};
    const made: wgpu.WGPURenderPipeline = @ptrFromInt(0x1000);
    const hard = LitVariant{ .toon = false, .hdr = true };
    lit.put(hard, made);
    try expectEqual(made, lit.standing(hard).?);
    try expectEqual(made, lit.standing(hard.underOtherSun()).?);
    try expectEqual(null, lit.get(hard.underOtherSun()));
    try expectEqual(null, lit.standing(.{ .toon = true, .hdr = true, .soft_sun = true }));
}

test "a plain surface under a hard sun comes to a shader without a soft one's rays, whatever the card" {
    for ([_]bool{ false, true }) |sparing| {
        var window: Window = undefined;
        try window.initOn(sparing);
        defer window.deinit();
        try window.frame();
        const pipeline = &window.slab.renderer.pipeline;
        try expect(pipeline.lit.get(floor) != null and pipeline.lit.get(floor.leaned()) == null);
        // Where one takes seconds the first picture has it, and elsewhere a later one, which waits for nothing.
        try expectEqual(@as(sun_asks.Suns, if (sparing) .hard else .both), pipeline.base().suns(floor));
        if (sparing) continue;
        try expectEqual(.hard, pipeline.base().suns(floor.leaned()));
        const asked = window.asked;
        for (0..20_000) |_| {
            if (pipeline.lit.get(floor.leaned()) != null) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            try window.frame();
        } else return error.NeverMade;
        try expectEqual(asked, window.asked);
        try expectEqual(pipeline.lit.get(floor.leaned()), pipeline.lit.drawn(floor));
        // A soft one is never drawn with it, nor has it one.
        const soft = floor.underOtherSun();
        try expectEqual(soft, soft.leaned());
        try expect(pipeline.lit.drawn(soft) != pipeline.lit.get(floor.leaned()));
    }
}

test "on a card that gains nothing by them no lean pipeline is made, for a window or for what is measured" {
    for ([_]bool{ false, true }) |measured| {
        var window: Window = undefined;
        try window.initOn(false);
        defer window.deinit();
        const pipeline = &window.slab.renderer.pipeline;
        pipeline.leans = false;
        window.slab.renderer.measured = measured;
        try window.frame();
        for (0..2) |_| {
            try window.rest();
            pipeline.builder.finish();
            lit_ahead.catchUp(pipeline);
        }
        try expectEqual(0, pipeline.ahead.expected.count());
        try expectEqual(0, pipeline.builder.ahead);
        for (0..lit_ahead.Set.bit_length) |place| try expect(!lit_ahead.variantAt(place).lean or pipeline.lit.get(lit_ahead.variantAt(place)) == null);
        // All is drawn with what draws both suns, and a sun that gets a size keeps no frame waiting.
        try expect(pipeline.lit.get(floor) != null and pipeline.lit.drawn(floor) == pipeline.lit.get(floor));
        try expectEqual(.both, pipeline.base().suns(floor));
    }
    // Which cards these are the adapter says.
    var slab: surface_render.Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try expectEqual(adapter_class.current().gainsByLean(), slab.renderer.pipeline.leans);
}

test "what the project's files name is made before what nobody has" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "scenes");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "scenes/cellar.json", .data = "{ \"PostProcess\": {}, \"Material\": { \"model\": \"toon\" } }" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);

    const look = try lit_ahead.Look.create(allocator, root);
    var plan = lit_ahead.Plan{ .all = true, .look = look };
    defer plan.deinit();
    lit_ahead.Look.run(&look.job, std.testing.io);
    var lit = forward.LitPipelines{};
    // Another scene has toon and post-processing; this picture has neither.
    var named: usize = 0;
    while (plan.next(&lit, .none, false, false, false)) |variant| : (named += 1) {
        if (!variant.hdr or variant.skinned or variant.translucent or variant.double_sided) break;
        lit.put(variant, @ptrFromInt(0x1000));
    }
    // Toon and not, with holes and without.
    try expectEqual(4, named);
}

test "a scene's first frame waits for what the scene shows and nothing else, and a frame drawn from it asks for nothing" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    const world = &window.slab.world;
    // What `init` makes on another card was there already.
    const at_start = renderer.pipeline.lit.built;
    try expect(renderer.pipeline.lit.plain_ready);
    _ = try window.cube("Painted", math.vec3(-0.5, 0.2, 0), toon());
    _ = try window.cube("Glass", math.vec3(0.5, 0.2, 0), .{ .base_color = .{ 0.2, 0.5, 0.9, 1 }, .alpha = 0.5, .alpha_mode = .blend });
    const hidden = try window.cube("Hidden", math.vec3(0.4, 0.2, 0.5), .{ .double_sided = true });
    world.getComponentMut(hidden, components.MeshRenderer).?.visible = false;
    // Its file is not there yet; the scene says that it moves.
    const hero = try window.cube("Hero", math.vec3(0, 0.2, -0.5), gray);
    world.getComponentMut(hero, components.MeshRenderer).?.setMesh("assets/hero.glb");
    try world.setComponent(hero, components.Animator, .{});

    try first_use.hold(&renderer.pipeline.builder);
    renderer.warmScene(world, &window.prefabs, .{}, true);
    const lit = &renderer.pipeline.lit;
    const shown = [_]LitVariant{
        floor,
        .{ .toon = true, .holes = false },
        .{ .toon = false, .translucent = true },
        .{ .toon = false, .holes = false, .skinned = true },
    };
    for (shown) |variant| if (lit.get(variant) == null) {
        std.debug.print("lit ahead: not there before the first frame: {any}\n", .{variant});
        return error.NotThere;
    };
    try expectEqual(at_start + shown.len, lit.built);
    // What it hides is made next, and so is what each turns into as it fades.
    for ([_]LitVariant{
        .{ .toon = false, .holes = false, .double_sided = true },
        .{ .toon = false },
        .{ .toon = true, .skinned = false, .hdr = false },
    }) |variant| try expect(lit.get(variant) != null or renderer.pipeline.ahead.expected.isSet(lit_ahead.placeOf(variant)));

    const asked = pipeline_share.asked;
    const made = lit.built;
    try renderer.renderWithSettings(world, first_use.camera.camera(), &window.target, 0, .{});
    std.debug.print("lit ahead: {d} before the first frame, {d} asked for in it\n", .{ made - at_start, pipeline_share.asked - asked });
    try expectEqual(made, lit.built);
}

test "what comes in the first second is in its first picture, whole, while nothing has been made for it" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    const lit = &renderer.pipeline.lit;
    try first_use.hold(&renderer.pipeline.builder);
    try window.frame();
    // Nobody works behind the frames, so each of them finds nothing.
    for (std.enums.values(enum { painted, glass, two_sided, cut_out, deep, graded, wet })) |comes| {
        const before = lit.built;
        const place = math.vec3(0.3 * @as(f32, @floatFromInt(@backingInt(comes))) - 0.9, 0.2, 0.3);
        switch (comes) {
            .painted => _ = try window.cube("Painted", place, toon()),
            .glass => _ = try window.cube("Glass", place, .{ .base_color = .{ 0.2, 0.5, 0.9, 1 }, .alpha = 0.5, .alpha_mode = .blend }),
            .two_sided => _ = try window.cube("Two sided", place, .{ .double_sided = true }),
            .cut_out => _ = try window.cube("Cut out", place, .{ .alpha_mode = .cutout, .alpha_cutoff = 0.5 }),
            // Its own pipeline is made beside the frames, and nothing is there
            // that could be drawn in its place.
            .deep => {
                const worn = try window.cube("Worn", place, .{ .double_sided = true, .mapping = .object, .alpha_mode = .cutout, .alpha_cutoff = 0.5 });
                try window.slab.world.setComponent(worn, components.SurfaceWear, .{ .snow = 0.6 });
            },
            .graded => {
                const eye = try window.slab.world.createNamedEntity("Camera");
                try window.slab.world.setComponent(eye, components.CameraComponent, .{ .active = true });
                try window.slab.world.setComponent(eye, components.PostProcess, .{ .exposure = 0.5 });
            },
            .wet => {
                const sky = try window.slab.world.createNamedEntity("Sky");
                try window.slab.world.setComponent(sky, components.Environment, .{});
                try window.slab.world.setComponent(sky, components.Weather, .{ .wetness = 1 });
            },
        }
        try window.frame();
        const shown = try window.shown();
        defer shown.deinit();
        const still = try window.still();
        defer still.deinit();
        std.debug.print("lit ahead: {t} comes: {d} made in its frame, off by {d}\n", .{ comes, lit.built - before, shown.furthest(still) });
        // Two compiles of one arithmetic may round a step of 255 apart.
        try expect(shown.furthest(still) <= 1);
        if (comes != .deep) try expect(lit.built > before);
    }
}

/// A surface that is told apart from a plain one, seen from both sides if `turned`.
fn wearable(turned: bool) Material {
    return .{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 0.9, .double_sided = turned, .mapping = .object };
}

test "a scene's first frame waits for no surface that it does not show, and the workers take what it shows first" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    const world = &window.slab.world;
    const builder = &renderer.pipeline.builder;
    try first_use.hold(builder);
    const hidden = try window.cube("Hidden", math.vec3(-0.4, 0.2, 0), wearable(true));
    try world.setComponent(hidden, components.SurfaceWear, .{ .snow = 0.6 });
    world.getComponentMut(hidden, components.MeshRenderer).?.visible = false;
    const shown = try window.cube("Shown", math.vec3(0.4, 0.2, 0), wearable(false));
    try world.setComponent(shown, components.SurfaceWear, .{ .snow = 0.6 });
    renderer.warmScene(world, &window.prefabs, .{}, true);
    // The shown one's is made. The hidden one's and both their twins are kept
    // back.
    const Counted = struct {
        fn of(orders: anytype) [2]usize {
            var made: usize = 0;
            var kept_back: usize = 0;
            for (orders) |order| {
                made += @intFromBool(order.done and !order.later);
                kept_back += @intFromBool(order.later and !order.done and !order.handed);
            }
            return .{ made, kept_back };
        }
    };
    try expectEqual([2]usize{ 1, 3 }, Counted.of(builder.orders.items));
    const queue = &builder.workers.?.queue;
    try expectEqual(0, queue.len);

    // The workers get them one by one.
    builder.handOut(1);
    builder.handOut(1);
    try expectEqual(1, builder.inHand());
    try expectEqual([2]usize{ 1, 2 }, Counted.of(builder.orders.items));
    // What a frame asks for they get at once: another one, and two of those that
    // were kept back, of which they have one.
    const surfaced = &renderer.pipeline.surfaced;
    const parts = surfaced.keys[0].parts;
    surface_pipeline.SurfacePipelines.ask(&renderer.pipeline, .{ .toon = false, .holes = false, .skinned = true }, parts);
    try expectEqual(2, queue.len);
    try expect(builder.busy());
    builder.gathers = true;
    for (builder.orders.items[0..2]) |order| {
        surface_pipeline.SurfacePipelines.ask(&renderer.pipeline, order.recipe.surface.variant, parts);
        try expect(order.handed and !order.later);
    }
    builder.gathers = false;
    try expectEqual(3, queue.len);
    try expectEqual(0, builder.inHand());

    // It comes into sight, and is there.
    world.getComponentMut(hidden, components.MeshRenderer).?.visible = true;
    try window.frame();
    const drawn = try window.shown();
    defer drawn.deinit();
    const still = try window.still();
    defer still.deinit();
    try expect(drawn.furthest(still) <= 1);
}

test "what a scene hid has its own look in the frame that shows it, though a plain one could stand in" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    const world = &window.slab.world;
    const builder = &renderer.pipeline.builder;
    try first_use.hold(builder);
    var hidden: [2]Entity = undefined;
    for (&hidden, [_]bool{ false, true }, [_]f32{ -0.4, 0.4 }) |*one, turned, x| {
        // The same without the snow, which is drawn through the plain shader.
        _ = try window.cube("Plain", math.vec3(x, 0.7, 0), .{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 0.9, .double_sided = turned });
        one.* = try window.cube("Hidden", math.vec3(x, 0.2, 0), .{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 0.9, .double_sided = turned, .tiling = .scattered, .mapping = .object });
        try world.setComponent(one.*, components.SurfaceWear, .{ .snow = 0.6 });
        world.getComponentMut(one.*, components.MeshRenderer).?.visible = false;
    }
    // The second goes over the scene once more; from then on only frames ask.
    for (0..2) |_| try window.frame();
    try expect(renderer.warmed.whole);
    for (builder.orders.items) |order| try expect(order.later and !order.done);

    const First = struct {
        var of: *pipeline_builder.Builder = undefined;
        /// How many the frame waits for as the first of them is compiled.
        var owed: ?usize = null;

        fn note(_: []const u8) void {
            if (!pipeline_share.ordered or owed != null) return;
            var count: usize = 0;
            for (of.orders.items) |order| count += @intFromBool(order.put_off and order.handed and !order.done);
            owed = count;
        }
    };
    First.of = builder;
    First.owed = null;
    pipeline_share.before_compile = &First.note;
    defer pipeline_share.before_compile = null;
    const lacked = builder.lacked;
    for (hidden) |one| world.getComponentMut(one, components.MeshRenderer).?.visible = true;
    try window.frame();
    try expectEqual(lacked, builder.lacked);
    // Both are ordered before one is waited for. (None is compiled when the
    // device had them from a test before.)
    if (First.owed) |owed| try expectEqual(2, owed);
    const drawn = try window.shown();
    defer drawn.deinit();
    const still = try window.still();
    defer still.deinit();
    try expect(drawn.furthest(still) <= 1);
}

test "a frame is whole without what nothing on the screen needs yet" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    const builder = &renderer.pipeline.builder;
    try first_use.hold(builder);
    const shown = try window.cube("Shown", math.vec3(0.4, 0.2, 0), wearable(false));
    try window.slab.world.setComponent(shown, components.SurfaceWear, .{ .snow = 0.6 });
    renderer.warmScene(&window.slab.world, &window.prefabs, .{}, true);

    // What it would fade through is not there, and stays away. A model on a
    // screen is drawn again, and a probe waits, as long as a frame lacks one.
    const lacked = builder.lacked;
    for (0..3) |_| try window.frame();
    var not_there: usize = 0;
    for (builder.orders.items) |order| not_there += @intFromBool(order.recipe == .surface and !order.done);
    try expectEqual(1, not_there);
    try expectEqual(lacked, builder.lacked);
}

test "nothing else is begun while a frame makes what it needs, and one worker is free for what a frame asks for" {
    for (1..65) |cores| {
        const crew = pipeline_builder.crewOf(cores, lit_ahead.least_crew);
        try expect(lit_ahead.mostAhead(crew) < crew);
    }
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const pipeline = &window.slab.renderer.pipeline;
    try first_use.hold(&pipeline.builder);
    pipeline.builder.begin(allocator, true);
    lit_ahead.begin(pipeline);
    try expectEqual(0, pipeline.builder.ahead);
    lit_ahead.end(pipeline, true, "");
    try expectEqual(1, pipeline.builder.ahead);
    // When that one is made the next is given out, though a worker still looks at the project's files.
    var places = pipeline.ahead.making.iterator(.{});
    pipeline.builder.waitAhead(lit_ahead.variantAt(places.next().?));
    lit_ahead.begin(pipeline);
    try expectEqual(0, pipeline.builder.ahead);
    try expect(!pipeline.ahead.look.?.job.isIdle());
    lit_ahead.end(pipeline, true, "");
    try expectEqual(1, pipeline.builder.ahead);
}

test "what another pipeline stands in for is handed out where the driver is fast too, though no surface waits: a decal's, when the sun turns soft" {
    var window: Window = undefined;
    try window.initOn(false);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    const pipeline = &renderer.pipeline;
    const builder = &pipeline.builder;
    try first_use.hold(builder);
    builder.begin(allocator, true);
    lit_ahead.begin(pipeline);
    const decals = &renderer.decal_pipeline;
    const variant = decal_pipeline.Variant{ .hdr = false, .blend = .alpha, .lit = true };
    builder.behind(&decals.pipelines[@as(u6, @bitCast(variant))], .{ .decal = .{ .device = decals.device, .layout = decals.layout, .format = decals.formats[0], .variant = variant } });
    try expectEqual(0, pipeline.ahead.expected.count());
    try expect(builder.keepsBack());
    lit_ahead.end(pipeline, true, "");
    try expect(!builder.keepsBack());
}

test "a run that is measured has what its frames expect made between two pictures, and charges none of them with it" {
    var scene: @import("measured_scene_fixture.zig").Scene = try .init();
    defer scene.deinit();
    const device = try headless.sharedDevice();
    var renderer: world_renderer.WorldRenderer = .init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(scene.root);
    renderer.pipeline.sparing = true;
    renderer.warmUp();
    var target: ?world_renderer.ColorTarget = null;
    defer if (target) |*made| made.deinit();
    const host = measured_frame.Host{ .world = &renderer, .overlay = null, .target = &target };
    _ = try measured_frame.draw(host, scene.session, first_use.camera.camera(), 64, 48);
    const twin = LitVariant{ .toon = true, .double_sided = true, .skinned = true };
    try expect(renderer.pipeline.lit.get(twin) == null);
    lit_ahead.expect(&renderer.pipeline, twin);
    const waited = renderer.pipeline.builder.waited_for;
    _ = try measured_frame.draw(host, scene.session, first_use.camera.camera(), 64, 48);
    try expect(renderer.pipeline.lit.get(twin) != null);
    try expectEqual(waited, renderer.pipeline.builder.waited_for);
}

test "a look that comes into view in the middle of a run that is measured costs none of its pictures a pipeline" {
    var scene: @import("measured_scene_fixture.zig").Scene = try .init();
    defer scene.deinit();
    const device = try headless.sharedDevice();
    var renderer: world_renderer.WorldRenderer = .init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(scene.root);
    renderer.pipeline.sparing = false;
    renderer.pipeline.leans = true;
    renderer.warmUp();
    var target: ?world_renderer.ColorTarget = null;
    defer if (target) |*made| made.deinit();
    const host = measured_frame.Host{ .world = &renderer, .overlay = null, .target = &target };
    const things = [_][]const u8{
        "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"}}",
        "{\"Transform\":{\"position\":[0.3,0.5,0]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Material\":{\"double_sided\":true}}",
    };
    for (things) |thing| {
        _ = try scene.spawn("Thing", thing);
        const lean = first_use.leanOnes(&renderer.pipeline);
        // What is drawn through is there already, and the lean one comes after.
        const built = renderer.pipeline.lit.built;
        const first = try measured_frame.draw(host, scene.session, first_use.camera.camera(), 64, 48);
        try expectEqual(built, renderer.pipeline.lit.built);
        try expectEqual(lean, first_use.leanOnes(&renderer.pipeline));
        const second = try measured_frame.draw(host, scene.session, first_use.camera.camera(), 64, 48);
        try expectEqual(lean + 1, first_use.leanOnes(&renderer.pipeline));
        try expectEqual(first.made.pipelines, second.made.pipelines);
    }
}

test "no time that a bench tells holds what is made between two of its pictures" {
    var scene: @import("measured_scene_fixture.zig").Scene = try .init();
    defer scene.deinit();
    _ = try scene.spawn("Crate", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"}}");
    // Nothing is there that an earlier test has made.
    const device = try headless.sharedDevice();
    pipeline_share.disable(device.device);
    defer pipeline_share.enable(device.device, device.instance) catch {};
    // A clock on which a pipeline takes a second, and nothing else any time.
    const Slow = struct {
        var ns: std.atomic.Value(i64) = .init(0);

        fn read(_: *anyopaque) i96 {
            return ns.load(.monotonic);
        }

        fn note(_: []const u8) void {
            _ = ns.fetchAdd(std.time.ns_per_s, .monotonic);
        }
    };
    scene.session.setPerfClock(.{ .virtual = .{ .ctx = scene.session, .read = Slow.read } });
    defer scene.session.setPerfClock(null);
    pipeline_share.before_compile = &Slow.note;
    defer pipeline_share.before_compile = null;
    const pipeline = &scene.renderer.world.pipeline;
    pipeline.leans = true;
    const result = try scene.session.ops().bench(allocator, .{ .frames = 4, .render_width = 160, .render_height = 90 });
    defer @import("../ops/ops.zig").Session.freeBenchResult(allocator, result);
    try expect(pipeline.sparing or first_use.leanOnes(pipeline) > 0);
    try expectEqual(0, result.worst_frame_ms);
    try expectEqual(0, result.render_ms_per_frame);
}

test "a window closes while pipelines are made behind its frames" {
    // A worker that has one of them in hand until the window tells it to stop, and then for longer than the rest of closing takes.
    const Worker = struct {
        const io = std.testing.io;
        var builder: *pipeline_builder.Builder = undefined;
        var holds: std.atomic.Value(bool) = .init(false);
        var at_work: std.atomic.Value(u32) = .init(0);
        var ended: std.atomic.Value(u32) = .init(0);

        fn hold(label: []const u8) void {
            if (!holds.load(.acquire) or !pipeline_share.ordered or !std.mem.eql(u8, label, "main")) return;
            _ = at_work.fetchAdd(1, .acq_rel);
            var patience: Patience = .start(io, "the window to close");
            while (!isTold()) {
                _ = patience.due();
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }
            std.Io.sleep(io, .fromMilliseconds(300), .awake) catch {};
            _ = ended.fetchAdd(1, .acq_rel);
        }

        fn isTold() bool {
            const workers = builder.workers.?;
            workers.mutex.lockUncancelable(workers.io);
            defer workers.mutex.unlock(workers.io);
            return workers.stopping;
        }
    };
    const shared = try headless.sharedDevice();
    pipeline_share.before_compile = &Worker.hold;
    defer pipeline_share.before_compile = null;
    for ([_]bool{ true, false }) |sparing| {
        // Pipelines are kept here as in a game, but none from another window: that one is there at once, and no worker has it in hand.
        pipeline_share.disable(shared.device);
        try pipeline_share.enable(shared.device, shared.instance);
        Worker.at_work.store(0, .release);
        Worker.ended.store(0, .release);
        {
            var window: Window = undefined;
            try window.initOn(sparing);
            defer window.deinit();
            defer Worker.holds.store(false, .release);
            // What the scene's first frame waits for is none of them.
            try window.frame();
            const builder = &window.slab.renderer.pipeline.builder;
            Worker.builder = builder;
            Worker.holds.store(true, .release);
            // How many frames it takes depends on how long the workers have something else in hand.
            var patience: Patience = .start(std.testing.io, "a worker to begin with one of them");
            while (Worker.at_work.load(.acquire) == 0) {
                _ = patience.due();
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
                try window.frame();
            }
            try expect(builder.ahead > 0);
            try expectEqual(0, Worker.ended.load(.acquire));
        }
        // The window was gone only once they had put it down.
        try expect(Worker.ended.load(.acquire) > 0);
        try expectEqual(Worker.at_work.load(.acquire), Worker.ended.load(.acquire));
    }
}

test "what a worker has in hand a frame waits for, and nothing is made twice" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    const pipeline = &renderer.pipeline;
    try first_use.hold(&pipeline.builder);
    const painted = try window.cube("Painted", math.vec3(0.3, 0.2, 0.3), toon());
    window.slab.world.getComponentMut(painted, components.MeshRenderer).?.visible = false;
    try window.frame();
    try window.frame();
    // One is ordered and nobody makes it.
    try expectEqual(1, pipeline.builder.ahead);
    var places = pipeline.ahead.making.iterator(.{});
    const ordered = lit_ahead.variantAt(places.next().?);
    try expect(pipeline.lit.get(ordered) == null and !pipeline.builder.busy());
    pipeline.builder.finish();
    try expect(pipeline.lit.get(ordered) == null);

    const built = pipeline.lit.built;
    const costs = frame_costs.madeBy(renderer);
    var asked: lit_ahead.Set = .empty;
    asked.set(lit_ahead.placeOf(ordered));
    asked.set(lit_ahead.placeOf(.{ .toon = true, .double_sided = true, .skinned = true }));
    lit_ahead.make(pipeline, &asked);
    try expect(pipeline.lit.get(ordered) != null);
    try expectEqual(built + 2, pipeline.lit.built);
    try expectEqual(0, pipeline.builder.ahead);
    try expect(!pipeline.ahead.making.isSet(lit_ahead.placeOf(ordered)));
    // The frame that waited for them says so, whichever thread made them.
    try expectEqual(costs.pipelines + 2, frame_costs.madeBy(renderer).pipelines);
}

test "the rest is made behind the frames of a live window, which ask for none of it; a measured run has only what it expects" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    const pipeline = &renderer.pipeline;
    try window.frame();
    const at_first = pipeline.lit.built;
    const lacked = pipeline.builder.lacked;
    const waited = pipeline.builder.waited_for;
    // A few of them: where this is no pretence each takes seconds.
    const enough = 5;
    for (0..60_000) |_| {
        const asked = pipeline_share.asked;
        try renderer.renderWithSettings(&window.slab.world, first_use.camera.camera(), &window.target, 0, .{});
        try expectEqual(asked, pipeline_share.asked);
        if (pipeline.lit.built >= at_first + enough) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    } else return error.NeverMade;
    try expectEqual(lacked, pipeline.builder.lacked);
    try expectEqual(waited, pipeline.builder.waited_for);

    // One that is measured takes over what is done and gives out no more.
    renderer.measured = true;
    pipeline.ahead.expected.set(lit_ahead.placeOf(.{ .toon = true, .double_sided = true, .skinned = true, .hdr = true }));
    const most = pipeline.lit.built + pipeline.builder.ahead;
    for (0..60_000) |_| {
        try renderer.renderWithSettings(&window.slab.world, first_use.camera.camera(), &window.target, 0, .{});
        if (pipeline.builder.ahead == 0) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try expect(pipeline.builder.ahead == 0 and pipeline.lit.built <= most);
    // Between two measured pictures there is time for what is expected, and
    // none of the pictures is charged with it.
    lit_ahead.catchUp(pipeline);
    try expectEqual(0, pipeline.ahead.expected.count());
    try expect(pipeline.lit.get(.{ .toon = true, .double_sided = true, .skinned = true, .hdr = true }) != null);
    try expectEqual(waited, pipeline.builder.waited_for);
}

test "a hard sun's lean pipelines are begun once the workers have had nothing else to do for a while, and after a new scene again" {
    var window: Window = undefined;
    try window.initOn(false);
    defer window.deinit();
    const pipeline = &window.slab.renderer.pipeline;
    _ = try window.cube("Plain", math.vec3(0.3, 0.2, 0), gray);
    try first_use.hold(&pipeline.builder);
    for (1..lit_ahead.quiet_frames) |_| try window.frame();
    try expectEqual(0, pipeline.builder.ahead);
    // Something that a frame goes without comes first, and the while begins anew once it is there.
    try window.slab.wear(first_use.deep(gray));
    try window.settle();
    try window.rest();
    try expect(pipeline.builder.busy());
    try expectEqual(0, pipeline.builder.ahead);
    pipeline.builder.finish();
    for (1..lit_ahead.quiet_frames) |_| try window.frame();
    try expectEqual(0, pipeline.builder.ahead);
    window.slab.renderer.warmed = .{};
    for (1..lit_ahead.quiet_frames) |_| try window.frame();
    try expectEqual(0, pipeline.builder.ahead);
    try window.frame();
    try expectEqual(1, pipeline.builder.ahead);
}

test "a screenshot by such a card is the same picture to the byte, from fewer pipelines" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    _ = try window.cube("Painted", math.vec3(-0.5, 0.2, 0), toon());
    _ = try window.cube("Glass", math.vec3(0.5, 0.2, 0), .{ .base_color = .{ 0.2, 0.5, 0.9, 1 }, .alpha = 0.5, .alpha_mode = .blend });
    const shared = try headless.sharedDevice();
    const before = adapter_class.current();
    defer adapter_class.note(before);
    var pictures: [2]first_use.Shot = undefined;
    var built: [2]u32 = undefined;
    for ([_]wgpu.WGPUBackendType{ wgpu.WGPUBackendType_Vulkan, wgpu.WGPUBackendType_D3D12 }, &pictures, &built) |backend, *picture, *count| {
        // Which card it is only says what is made: nothing else asks here.
        adapter_class.note(.{ .type = wgpu.WGPUAdapterType_DiscreteGPU, .backend = backend });
        var renderer = world_renderer.WorldRenderer.init(allocator, shared.device, shared.queue);
        defer renderer.deinit();
        try expectEqual(backend == wgpu.WGPUBackendType_D3D12, renderer.pipeline.sparing);
        renderer.setAssetRoot(window.slab.root);
        picture.* = try window.readBack(&renderer);
        count.* = renderer.pipeline.lit.built;
    }
    defer for (pictures) |picture| picture.deinit();
    try std.testing.expectEqualSlices(u8, pictures[0].pixels, pictures[1].pixels);
    // Of the four it begins with it needs two, those that are seen from one side.
    try expectEqual([2]u32{ 4, 2 }, built);
}

test "a game's own shader is made for the picture that is drawn, and for the other when one is" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    const world = &window.slab.world;
    try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/stripes.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(select(vec3<f32>(0.1, 0.1, 0.4), vec3<f32>(0.9, 0.8, 0.1), fract(in.world_position.x * 4.0) < 0.5), 1.0); }\n" });
    var look = gray;
    look.setShader("assets/stripes.wgsl");
    try window.slab.wear(look);
    try window.frame();
    const entry = renderer.custom_pipelines.get("assets/stripes.wgsl").?;
    const pipelines = &entry.unskinned.?.pipelines;
    try expect(pipelines.kinds[0] != null and pipelines.kinds[1] == null and pipelines.rest != null);
    try sameAsStill(&window);

    const eye = try world.createNamedEntity("Camera");
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try world.setComponent(eye, components.PostProcess, .{ .exposure = 0.5 });
    try window.frame();
    // The same entry, with both now and nothing left to make.
    try expectEqual(pipelines, &entry.unskinned.?.pipelines);
    try expect(pipelines.kinds[0] != null and pipelines.kinds[1] != null and pipelines.rest == null);
    try sameAsStill(&window);

    // One that comes in the middle of the game is in its first picture too.
    try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/late.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(in) + vec3<f32>(0.2, 0.0, 0.0), 1.0); }\n" });
    look.setShader("assets/late.wgsl");
    try window.slab.wear(look);
    try window.frame();
    const late = &renderer.custom_pipelines.get("assets/late.wgsl").?.unskinned.?.pipelines;
    try expect(late.kinds[0] == null and late.kinds[1] != null and late.rest != null);
    try expectEqual(0, renderer.custom_failures);
    try sameAsStill(&window);
}

test "custom_mirror: a slow card makes the mirror ahead for a camera that mirrors, and for no other before one does" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    const world = &window.slab.world;
    const path = "assets/floor.wgsl";
    try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data =
        \\fn surface(s: Surface) -> vec4f { return vec4f(s.base_color, 1); }
        \\fn mirror(s: Surface) -> Mirror { return Mirror(s.normal, 0.1, vec3f(0.2), vec3f(0)); }
    });
    var look = gray;
    look.setShader(path);
    try window.slab.wear(look);
    renderer.warmScene(world, &window.prefabs, .{}, true);
    const entry = renderer.custom_pipelines.get(path) orelse return error.ShaderNotWarmed;
    if (entry.unskinned == null) return error.ShaderNotWarmed;
    const made = &entry.unskinned.?.pipelines;
    try expect(made.kinds[0] != null and made.kinds[1] == null and made.mirror == null and made.rest != null);
    const eye = try world.createNamedEntity("Camera");
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try world.setComponent(eye, components.PostProcess, .{ .exposure = 0.5 });
    try window.frame();
    try expect(made.kinds[1] != null and made.mirror == null and made.rest != null);
    try world.setComponent(eye, components.PostProcess, .{ .ssr = 1 });
    try window.frame();
    try expect(made.mirror != null and made.rest == null);
    // In that very picture: a screenshot has no second one.
    try expect(renderer.reflections != null and renderer.reflections.?.runs > 0);

    // The same scene, begun with that camera.
    var next = world_renderer.WorldRenderer.init(std.testing.allocator, renderer.device, renderer.queue);
    defer next.deinit();
    next.setAssetRoot(window.slab.root);
    next.pipeline.sparing = true;
    next.warmScene(world, &window.prefabs, .{}, true);
    const ahead = next.custom_pipelines.get(path) orelse return error.ShaderNotWarmed;
    if (ahead.unskinned == null) return error.ShaderNotWarmed;
    try expect(ahead.unskinned.?.pipelines.mirror != null);
    try expectEqual(0, renderer.custom_failures);
    try expectEqual(0, next.custom_failures);
}

test "custom_mirror: a slow card that refuses a mirror alone draws the surface as before, for either kind of picture" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    const world = &window.slab.world;
    const path = "assets/floor.wgsl";
    // Only the mirror reads the number, which nobody gives.
    try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data =
        \\override gloss: f32;
        \\fn surface(s: Surface) -> vec4f { return vec4f(0.02, 0.6, 0.02, 1); }
        \\fn mirror(s: Surface) -> Mirror { return Mirror(s.normal, gloss, vec3f(0.9), vec3f(0)); }
    });
    var look = gray;
    look.setShader(path);
    try window.slab.wear(look);
    const eye = try world.createNamedEntity("Camera");
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try world.setComponent(eye, components.PostProcess, .{ .exposure = 0.5 });
    renderer.warmScene(world, &window.prefabs, .{}, true);
    try window.frame();
    const entry = renderer.custom_pipelines.get(path) orelse return error.ShaderNotWarmed;
    if (entry.unskinned == null) return error.ShaderNotWarmed;
    const made = &entry.unskinned.?.pipelines;
    try expect(made.kinds[1] != null and made.mayMirror());
    try world.setComponent(eye, components.PostProcess, .{ .ssr = 1 });
    try window.frame();
    try expect(made.mirror == null and !made.mayMirror());
    // A camera without post-processing comes later.
    try expect(made.kinds[0] == null and made.rest != null);
    world.removeComponent(eye, components.PostProcess);
    try window.frame();
    try expect(made.kinds[0] != null and made.kinds[1] != null and made.rest == null);
    try expectEqual(0, renderer.custom_failures);
}

test "the shaders of its own that a scene shows are made with the rest before its first frame, a model's too that is still loading" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/plain.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(in), in.alpha); }\n" });
    var look = gray;
    look.setShader("assets/plain.wgsl");
    try window.slab.wear(look);
    const hero = try window.cube("Hero", math.vec3(0, 0.2, -0.5), look);
    window.slab.world.getComponentMut(hero, components.MeshRenderer).?.setMesh("assets/hero.glb");
    try window.slab.world.setComponent(hero, components.Animator, .{});
    renderer.warmScene(&window.slab.world, &window.prefabs, .{}, true);
    const entry = renderer.custom_pipelines.get("assets/plain.wgsl").?;
    for ([_]bool{ false, true }) |skinned| {
        const made = &entry.variant(skinned, false).*.?;
        try expect(made.asked == null);
        try expect(made.pipelines.kinds[0] != null and made.pipelines.kinds[1] == null and made.pipelines.rest != null);
    }
    // Until it is known that the model's file is not there.
    try window.settle();
    try expectEqual(0, renderer.custom_failures);
    try sameAsStill(&window);
}

test "of several shaders that are made together the one that is refused is magenta, and the others are drawn" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    // The compiler takes this one's module, and no pipeline of it: nobody says
    // how strong.
    try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/refused.wgsl", .data = "override strength: f32;\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(in.base_color * strength, 1.0); }\n" });
    try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/broken.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> { return nothing; }\n" });
    try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/plain.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(in), in.alpha); }\n" });
    var look = gray;
    look.setShader("assets/plain.wgsl");
    try window.slab.wear(look);
    for ([_][]const u8{ "assets/refused.wgsl", "assets/broken.wgsl" }, 0..) |path, index| {
        look.setShader(path);
        _ = try window.cube(path, math.vec3(@as(f32, @floatFromInt(index)) - 0.5, 0.2, 0), look);
    }
    try window.frame();
    try expectEqual(2, renderer.custom_failures);
    const entry = renderer.custom_pipelines.get("assets/plain.wgsl").?;
    try expect(!entry.failed and entry.unskinned.?.pipelines.kinds[0] != null);
    try sameAsStill(&window);
}

fn pond(window: *Window, name: []const u8, x: f32, shader: []const u8) !void {
    const entity = try window.slab.world.createNamedEntity(name);
    try window.slab.world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(x, 0.05, 0)));
    var water = components.Water{ .size = .{ 0.6, 0.6, 0, 0 }, .resolution = 2, .clarity = 1, .wave_height = 0.02, .wave_length = 0.2 };
    if (shader.len > 0) water.setShader(shader);
    try window.slab.world.setComponent(entity, components.Water, water);
}

test "the water of a scene is made with the rest before the first frame of a run that is measured, the engine's from over it and from in it, and a project's own" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    renderer.measured = true;
    const own = "assets/lava.wgsl";
    try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = own, .data = "fn water(in: Water) -> vec4<f32> { return vec4<f32>(water_shaded(in).rgb + vec3<f32>(0.3, 0.05, 0.0), select(0.0, 1.0, in.met)); }\n" });
    try pond(&window, "Pond", -0.5, "");
    try pond(&window, "Lava", 0.5, own);
    renderer.warmScene(&window.slab.world, &window.prefabs, .{}, true);
    const sides = &renderer.pipeline.water.sides;
    // For the picture that is drawn, and not for the other.
    const level = @backingInt(water_pipeline.Look.of(&renderer.pipeline).detail);
    for (sides.values) |levels| try expect(levels[level][0][0][0].pipeline != null and levels[level][0][1][0].pipeline == null);
    const file = &renderer.water_shaders.files;
    // Its first bit is the light's kind, its last two the detail.
    const slot = @as(usize, level) * 8;
    try expect(file.madeOf(own, slot) != null and file.madeOf(own, slot + 1) == null);
    // Its first frame has them, and makes neither again.
    const made = [_]wgpu.WGPURenderPipeline{ sides.get(.over)[level][0][0][0].pipeline, file.madeOf(own, slot) };
    try window.frame();
    try std.testing.expectEqualSlices(wgpu.WGPURenderPipeline, &made, &.{ sides.get(.over)[level][0][0][0].pipeline, file.madeOf(own, slot) });
    try expectEqual(0, renderer.custom_failures);
    try sameAsStill(&window);
}

test "water that is refused takes nothing with it that was made beside it" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    renderer.measured = true;
    try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/refused.wgsl", .data = "override strength: f32;\nfn water(in: Water) -> vec4<f32> { return vec4<f32>(in.color * strength, 1.0); }\n" });
    try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/plain.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(in), in.alpha); }\n" });
    var look = gray;
    look.setShader("assets/plain.wgsl");
    try window.slab.wear(look);
    try pond(&window, "Pond", -0.5, "");
    try pond(&window, "Refused", 0.5, "assets/refused.wgsl");
    try window.frame();
    try expectEqual(1, renderer.custom_failures);
    const entry = renderer.custom_pipelines.get("assets/plain.wgsl").?;
    try expect(!entry.failed and entry.unskinned.?.pipelines.kinds[0] != null);
    try expect(renderer.pipeline.water.sides.get(.over)[@backingInt(water_pipeline.Look.of(&renderer.pipeline).detail)][0][0][0].pipeline != null);
    // The engine's stands in for the one that is refused.
    try window.frame();
    try sameAsStill(&window);
}

test "water made beside a surface that is refused is in the first picture of a run that is measured" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    renderer.measured = true;
    try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/refused.wgsl", .data = "override strength: f32;\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(in.base_color * strength, 1.0); }\n" });
    var look = gray;
    look.setShader("assets/refused.wgsl");
    try window.slab.wear(look);
    try pond(&window, "Pond", 0, "");
    renderer.warmScene(&window.slab.world, &window.prefabs, .{}, true);
    const level = @backingInt(water_pipeline.Look.of(&renderer.pipeline).detail);
    for (renderer.pipeline.water.sides.values) |levels| try expect(levels[level][0][0][0].pipeline != null);
    try window.frame();
    try expectEqual(1, renderer.custom_failures);
    try sameAsStill(&window);
}

/// Another thread has a pipeline refused each time something named `beside` is made, and with
/// `questions` each second time that the share asks of a pipeline whether wgpu made it. It hears
/// of that itself, and nobody else is to.
const Neighbour = struct {
    var beside: []const u8 = "";
    var refused: usize = 0;
    var asked: usize = 0;
    var device: wgpu.WGPUDevice = null;
    var module: wgpu.WGPUShaderModule = null;

    fn begin(name: []const u8, questions: bool) !void {
        device = (try headless.sharedDevice()).device;
        // Made before: what parses a text holds the share's lock.
        module = forward.createShaderModule(device, "neighbour", "override unsaid: f32;\n@vertex fn vs() -> @builtin(position) vec4<f32> { return vec4<f32>(unsaid); }\n");
        beside = name;
        refused = 0;
        asked = 0;
        pipeline_share.before_compile = &made;
        pipeline_share.before_parse = &made;
        if (questions) pipeline_share.in_question = &question;
    }

    fn end() void {
        pipeline_share.before_compile = null;
        pipeline_share.before_parse = null;
        pipeline_share.in_question = null;
        if (module != null) pipeline_share.releaseShaderModule(module);
        module = null;
    }

    fn made(name: []const u8) void {
        if (std.mem.eql(u8, name, beside)) refuse();
    }

    fn question() void {
        if (@atomicRmw(usize, &asked, .Add, 1, .acq_rel) % 2 == 0) refuse();
    }

    fn refuse() void {
        const thread = std.Thread.spawn(.{}, ask, .{}) catch return;
        thread.join();
    }

    fn ask() void {
        var aside: gpu_errors.Aside = .{};
        aside.begin();
        defer aside.end();
        var descriptor = std.mem.zeroes(wgpu.WGPURenderPipelineDescriptor);
        descriptor.label = screen_pass.label("neighbour");
        descriptor.vertex = .{ .module = module, .entryPoint = screen_pass.label("vs") };
        descriptor.primitive = .{ .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None };
        descriptor.multisample = .{ .count = 1, .mask = 0xFFFF_FFFF };
        if (wgpu.wgpuDeviceCreateRenderPipeline(device, &descriptor)) |pipeline| wgpu.wgpuRenderPipelineRelease(pipeline);
        _ = @atomicRmw(usize, &refused, .Add, 1, .acq_rel);
    }
};

/// A material that the compiler takes, each `number` of it another text: the share has what an
/// earlier test made of the same one, and then nothing is made here.
fn writeWhole(window: *Window, number: usize) !void {
    var buffer: [256]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "// A neighbour's {d}.\nfn surface(in: Surface) -> vec4<f32> {{ return vec4<f32>(pbr_lighting(in), in.alpha); }}\n", .{number});
    try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/plain.wgsl", .data = text });
}

test "a material is drawn with its shader though another thread's is refused while it is made" {
    for ([_]bool{ false, true }) |sparing| {
        var window: Window = undefined;
        try window.initOn(sparing);
        defer window.deinit();
        const renderer = &window.slab.renderer;
        try writeWhole(&window, if (sparing) 1 else 0);
        var look = gray;
        look.setShader("assets/plain.wgsl");
        try window.slab.wear(look);
        try Neighbour.begin("custom_material", false);
        defer Neighbour.end();
        // The material is a file too, and a quick driver's first frame does not wait for it.
        try window.settle();
        const entry = renderer.custom_pipelines.get("assets/plain.wgsl").?;
        try expect(!entry.failed);
        try expect(Neighbour.refused > 0);
        // The other kind of picture, which a slow driver is asked for later.
        const before = Neighbour.refused;
        const made = &entry.variant(false, false).*.?.pipelines;
        renderer.pipeline.ensureCustom(made, true);
        try expect(made.kinds[0] != null and made.kinds[1] != null);
        try expectEqual(sparing, Neighbour.refused > before);
        try expectEqual(0, renderer.custom_failures);
        Neighbour.end();
        try sameAsStill(&window);
    }
}

test "water of a file is drawn by it though another thread's is refused while it is made" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    renderer.measured = true;
    const own = "assets/lava.wgsl";
    try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = own, .data = "fn water(in: Water) -> vec4<f32> { return vec4<f32>(water_shaded(in).rgb + vec3<f32>(0.3, 0.06, 0.0), select(0.0, 1.0, in.met)); }\n" });
    try pond(&window, "Lava", 0, own);
    try Neighbour.begin("water_own", true);
    defer Neighbour.end();
    try window.frame();
    try expect(!renderer.water_shaders.files.gaveUp(own));
    try expectEqual(0, renderer.custom_failures);
    try expect(Neighbour.refused > 2 and Neighbour.asked > 1);
    Neighbour.end();
    try sameAsStill(&window);
}

test "a material that is refused is magenta and told with its own reason, whatever is made or refused beside it" {
    const Case = struct { file: []const u8, text: []const u8, begins: []const u8, says: []const u8 };
    const cases = [_]Case{
        // The compiler takes the one's module and no pipeline of it, and not the other's module.
        .{ .file = "assets/refused.wgsl", .text = "override strength: f32;\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(in.base_color * strength, 1.0); }\n", .begins = "assets/refused.wgsl: ", .says = "strength" },
        .{ .file = "assets/broken.wgsl", .text = "// Two lines.\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(nothing, 1.0); }\n", .begins = "assets/broken.wgsl:2: ", .says = "nothing" },
    };
    const Way = struct { sparing: bool = false, measured: bool = false, neighbour: bool = false, answers: bool = false };
    for (cases, 0..) |case, number| for ([_]Way{ .{}, .{ .sparing = true }, .{ .neighbour = true }, .{ .sparing = true, .neighbour = true, .answers = true }, .{ .sparing = true, .neighbour = true, .measured = true } }, 0..) |way, turn| {
        var window: Window = undefined;
        try window.initOn(way.sparing);
        defer window.deinit();
        const renderer = &window.slab.renderer;
        renderer.measured = way.measured;
        // A thread with a window has a helper make what it waits for.
        const Answer = struct {
            fn nothing() void {}
        };
        const hook = meanwhile.hook;
        defer meanwhile.hook = hook;
        if (way.answers) meanwhile.hook = &Answer.nothing;
        try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = case.file, .data = case.text });
        try writeWhole(&window, 10 * (number + 1) + turn);
        for ([_][]const u8{ case.file, "assets/plain.wgsl" }, [_]f32{ -0.5, 0.5 }) |path, x| {
            var look = gray;
            look.setShader(path);
            _ = try window.cube(path, math.vec3(x, 0.2, 0), look);
        }
        var buffer: [1024]u8 = undefined;
        _ = log.last.take(&buffer);
        Neighbour.refused = 0;
        if (way.neighbour) try Neighbour.begin("custom_material", true);
        defer Neighbour.end();
        try window.frame();
        const line = log.last.take(&buffer);
        errdefer std.debug.print("{}: logged: {s}\n", .{ way, line });
        try expect(std.mem.startsWith(u8, line, case.begins) and std.mem.endsWith(u8, line, "drawing magenta"));
        try expect(std.mem.indexOf(u8, line, case.says) != null and std.mem.indexOf(u8, line, "neighbour") == null);
        try expect(renderer.custom_pipelines.get(case.file).?.failed);
        try expect(!renderer.custom_pipelines.get("assets/plain.wgsl").?.failed);
        try expectEqual(1, renderer.custom_failures);
        try expectEqual(way.neighbour, Neighbour.refused > 0);
        Neighbour.end();
        const shown = try window.shown();
        defer shown.deinit();
        var magenta: usize = 0;
        for (0..shown.pixels.len / 4) |index| {
            const pixel = shown.pixels[index * 4 ..][0..3];
            magenta += @intFromBool(pixel[0] > 240 and pixel[1] < 15 and pixel[2] > 240);
        }
        try expect(magenta > 20);
        try sameAsStill(&window);
    };
}

test "water of a file that is refused is told with its own reason, though another scope heard it first" {
    // As while the share asks something in its lock, on another thread.
    const Lying = struct {
        var device: wgpu.WGPUDevice = null;
        var tried: usize = 0;

        fn hold(name: []const u8) void {
            if (!pipeline_share.alone or !std.mem.eql(u8, name, "water")) return;
            tried += 1;
            if (tried == 1) pipeline_share.pushScope(device, wgpu.WGPUErrorFilter_Validation);
            if (tried == 2) pipeline_share.popScope(device, .{ .nextInChain = null, .mode = wgpu.WGPUCallbackMode_AllowProcessEvents, .callback = &heard, .userdata1 = null, .userdata2 = null });
        }

        fn heard(_: wgpu.WGPUPopErrorScopeStatus, _: wgpu.WGPUErrorType, _: wgpu.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {}
    };
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    renderer.measured = true;
    try window.slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/refused.wgsl", .data = "override strength: f32;\nfn water(in: Water) -> vec4<f32> { return vec4<f32>(in.color * strength, 1.0); }\n" });
    try pond(&window, "Refused", 0, "assets/refused.wgsl");
    Lying.device = (try headless.sharedDevice()).device;
    Lying.tried = 0;
    pipeline_share.before_compile = &Lying.hold;
    defer pipeline_share.before_compile = null;
    var buffer: [1024]u8 = undefined;
    _ = log.last.take(&buffer);
    try window.frame();
    const line = log.last.take(&buffer);
    errdefer std.debug.print("tried {d} times, logged: {s}\n", .{ Lying.tried, line });
    try expect(std.mem.startsWith(u8, line, "assets/refused.wgsl:1: ") and std.mem.indexOf(u8, line, "strength") != null);
    try expectEqual(1, renderer.custom_failures);
    try expectEqual(2, Lying.tried);
}

/// The window's last frame against the same world drawn by a renderer that has
/// every kind made as it goes.
fn sameAsStill(window: *Window) !void {
    const shared = try headless.sharedDevice();
    const shown = try window.shown();
    defer shown.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, shared.device, shared.queue);
    defer renderer.deinit();
    renderer.pipeline.sparing = false;
    renderer.setAssetRoot(window.slab.root);
    const still = try window.readBack(&renderer);
    defer still.deinit();
    try expect(shown.furthest(still) <= 1);
}

test "a window answers its system while a frame waits for what takes seconds" {
    const shared = try headless.sharedDevice();
    // Nothing is there that an earlier test has made.
    pipeline_share.disable(shared.device);
    defer pipeline_share.enable(shared.device, shared.instance) catch {};
    const Slow = struct {
        const io = std.testing.io;
        var window: std.Thread.Id = 0;
        var answers: std.atomic.Value(u32) = .init(0);
        var elsewhere: std.atomic.Value(bool) = .init(false);
        var compiled: std.atomic.Value(u32) = .init(0);
        var on_the_window: std.atomic.Value(u32) = .init(0);
        var was_left_alone: std.atomic.Value(bool) = .init(false);

        fn answer() void {
            if (std.Thread.getCurrentId() != window) elsewhere.store(true, .monotonic);
            _ = answers.fetchAdd(1, .monotonic);
        }

        /// A lit pipeline is not done until the window has answered twice more, the
        /// first of all long after those that are made with it.
        fn hold(label: []const u8) void {
            if (!std.mem.eql(u8, label, "main")) return;
            const more: u32 = if (compiled.fetchAdd(1, .monotonic) == 0) 20 else 2;
            if (std.Thread.getCurrentId() == window) _ = on_the_window.fetchAdd(1, .monotonic);
            const before = answers.load(.monotonic);
            for (0..2000) |_| {
                if (answers.load(.monotonic) >= before + more) return;
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }
            was_left_alone.store(true, .monotonic);
        }
    };
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const builder = &window.slab.renderer.pipeline.builder;
    // The workers do nothing, so a frame makes all it needs.
    try first_use.hold(builder);
    Slow.window = std.Thread.getCurrentId();
    meanwhile.hook = &Slow.answer;
    defer meanwhile.hook = null;
    pipeline_share.before_compile = &Slow.hold;
    defer pipeline_share.before_compile = null;
    // The scene's first frame, then one with two more looks: a surface that has
    // an order of its own and nothing to stand in for it, and one of layers,
    // which a frame makes itself.
    _ = try window.cube("Drawn", math.vec3(0, 0.6, 0), toon());
    try window.frame();
    try expect(Slow.compiled.load(.monotonic) >= 2);
    const before = Slow.compiled.load(.monotonic);
    _ = try window.cube("Painted", math.vec3(-0.4, 0.2, 0), .{ .base_color = .{ 0.7, 0.1, 0.1, 1 }, .roughness = 0.4, .clearcoat = 1 });
    var look = wearable(true);
    look.alpha_mode = .cutout;
    look.alpha_cutoff = 0.5;
    const worn = try window.cube("Worn", math.vec3(0.4, 0.2, 0), look);
    try window.slab.world.setComponent(worn, components.SurfaceWear, .{ .snow = 0.6 });
    try window.frame();
    std.debug.print("a window answers: {d} compiled, {d} on its own thread, {d} answers\n", .{ Slow.compiled.load(.monotonic), Slow.on_the_window.load(.monotonic), Slow.answers.load(.monotonic) });
    try expect(Slow.compiled.load(.monotonic) >= before + 2);
    try expectEqual(@as(u32, 0), Slow.on_the_window.load(.monotonic));
    try expect(!Slow.was_left_alone.load(.monotonic));
    try expect(!Slow.elsewhere.load(.monotonic));
    pipeline_share.before_compile = null;
    const shown = try window.shown();
    defer shown.deinit();
    const still = try window.still();
    defer still.deinit();
    try expect(shown.furthest(still) <= 1);
}

test "a surface that nobody foresaw has its own look in its first frame, though a plain one could stand in" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const builder = &window.slab.renderer.pipeline.builder;
    try first_use.hold(builder);
    const plain = try window.cube("Plain", math.vec3(-0.4, 0.2, 0), wearable(true));
    for (0..2) |_| try window.frame();
    const lacked = builder.lacked;
    // One comes, and one that was plain is given wear, as a script does it.
    const new = try window.cube("New", math.vec3(0.4, 0.2, 0), wearable(false));
    for ([_]Entity{ new, plain }) |worn| {
        try window.slab.world.setComponent(worn, components.SurfaceWear, .{ .snow = 0.6 });
        try window.frame();
        const shown = try window.shown();
        defer shown.deinit();
        const still = try window.still();
        defer still.deinit();
        std.debug.print("lit ahead: a surface nobody foresaw is off by {d}\n", .{shown.furthest(still)});
        try expect(shown.furthest(still) <= 1);
    }
    try expectEqual(lacked, builder.lacked);
}
