//! **The Phase 25 part 2 draw gate** (docs/SCALE.md → "Drawing"): a quarter of a million
//! simulated units and their visual-only followers — a million drawn — at
//! 1920×1080, headless, before any live drive.
//!
//! 1. 250,000 units tick at their 30 Hz on 8 threads while every frame at 60
//!    renders them with three followers each, GPU-driven, at 1920×1080: sixty
//!    frames back to back (the step each owes + its render, the GPU drawing
//!    one frame while the CPU steps and records the next, as a game runs; one
//!    readback at the end waits for the GPU to finish all of them) within
//!    16.6 ms a frame — 60 fps is a frame RATE. Asserted in ReleaseFast where
//!    `bench.clockVerdict` trusts the clock, printed everywhere, like every
//!    wall-clock gate in the tree. The round trip of one frame (step, render,
//!    and a readback that waits for its pixels before the next begins — what
//!    the gate asserted until 2026-10-02, a latency no game pays every frame)
//!    is printed beside it.
//! 2. The picture is the swarm, not an empty frame: the crowd's orange fills
//!    a good part of it, and a million instances were looked at.
//! 3. Through a `Session`: followers on and off keep one state digest, Play
//!    for Play — they are drawn, never simulated.
//! 4. The same million as Swarmfall's swarmling (the art pipeline's creature,
//!    vertex-animated, in its own look): the cost of its meshes at the gate's
//!    180 m printed, and with Swarmfall's own cards past 140 m the frame rate
//!    held to the same 16.6 ms.
const std = @import("std");
const builtin = @import("builtin");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const crowd = @import("../crowd/crowd.zig");
const bench = @import("../harness/bench.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const frame_budget_ms: f64 = 16.6;
const width: u32 = 1920;
const height: u32 = 1080;

/// Whether a wall-clock budget may fail this run (gate 25a's rule).
fn budgetAsserted() bool {
    return builtin.mode == .fast and bench.clockVerdict().trusted;
}

/// How many frames a run of `count` draws. A software adapter (a machine with no graphics
/// card, as CI's) draws a million instances at 1920x1080 in seconds a frame, so it times
/// nothing: it draws two, all any check here needs (the occlusion pyramid is the frame
/// before's), and the milliseconds it prints are a CPU's.
fn frameCount(software: bool, count: u32) u32 {
    return if (software) @min(count, 2) else count;
}

/// Whether the swarmling's million is drawn here. Its 734-triangle mesh out to 120-180 m is
/// 28-64 M triangles a frame, which a software adapter draws in 4 to 58 s with 16 threads (and
/// a CI runner's share of one far slower): there these gates say so and skip; a GPU runs them.
fn drawsSwarmlings(software: bool) bool {
    if (software) std.debug.print("gate 25b: a software adapter draws the swarmling's million (up to 64 M triangles a frame) in seconds a frame; skipping\n", .{});
    return !software;
}

/// The gate's valley: ground, a sun that casts over all of it, a base far to the east and
/// one crowd of `units` in the west with `followers` each.
const Valley = struct {
    world: World,
    crowds: crowd.Crowds,
    swarm: u32,

    fn init(units: u32, followers: u32, impostor_distance: f32) !Valley {
        var world = World.init(allocator);
        errdefer world.deinit();
        const ground = try world.createNamedEntity("Valley");
        try world.setComponent(ground, Transform, .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(56, 1, 56) });
        var floor = components.MeshRenderer{};
        floor.setMesh("plane");
        floor.setMaterial("ground");
        try world.setComponent(ground, components.MeshRenderer, floor);
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, Transform, .{ .position = math.vec3(0, 50, 0), .rotation = .{ -0.5, 0.2, 0.1, 0.84 } });
        // The sun's shadow reaches across the whole swarm in three cascades:
        // every unit casts, which is the expensive case.
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2, .shadow_cascades = 3, .shadow_distance = 500 });
        const base = try world.createNamedEntity("Base");
        try world.setComponent(base, Transform, .{ .position = math.vec3(240, 0, 0) });
        try world.setComponent(base, components.Tag, components.Tag.init("base"));
        const swarm = try world.createNamedEntity("Swarm");
        try world.setComponent(swarm, Transform, .{ .position = math.vec3(-40, 0, 0) });
        var settings = components.Crowd{
            .capacity = units,
            .spawn_at_start = units,
            .spawn_radius = 150,
            .region_size = 512,
            .cell_size = 2,
            .radius = 0.35,
            .speed = 3,
            .unit_height = 0.8,
            .seed = 7,
            .followers = followers,
        };
        if (@hasField(components.Crowd, "impostor_distance")) settings.impostor_distance = impostor_distance;
        settings.setTargetTag("base");
        const orange = "#e0300a";
        @memcpy(settings.material[0..orange.len], orange);
        settings.material_len = orange.len;
        try world.setComponent(swarm, components.Crowd, settings);
        var crowds = crowd.Crowds.init(allocator, std.testing.io);
        errdefer crowds.deinit();
        crowds.threads = 8;
        try crowds.sync(&world);
        return .{ .world = world, .crowds = crowds, .swarm = swarm };
    }

    fn deinit(self: *Valley) void {
        self.crowds.deinit();
        self.world.deinit();
    }
};

/// High over the valley's south edge, looking north-west across the swarm,
/// with a far plane that takes in all of it.
fn gateCamera() world_renderer.EntityCamera {
    var camera = world_renderer.EntityCamera.lookingAt(math.vec3(-20, 120, 230), math.vec3(-40, 0, 0));
    camera.far = 2000;
    return camera;
}

/// Pixels the crowd's orange holds (red well above blue).
fn orangeShare(pixels: []const u8) f64 {
    var orange: usize = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        const red: i32 = pixels[index];
        const blue: i32 = pixels[index + 2];
        if (red > blue + 50) orange += 1;
    }
    return @as(f64, @floatFromInt(orange)) / @as(f64, @floatFromInt(pixels.len / 4));
}

test "gate 25b: 250,000 simulated and 1,000,000 drawn at 1920x1080 within 16.6 ms a frame" {
    const device = try headless.sharedDevice();
    var valley = try Valley.init(250_000, 3, 180);
    defer valley.deinit();
    try expectEqual(@as(u32, 250_000), valley.crowds.instanceOf(valley.swarm).?.sim.aliveCount());

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    const camera = gateCamera();
    const frame_dt: f32 = 1.0 / 60.0;

    // Warm up: pipelines compiled, buffers sized, the field built.
    for (0..frameCount(device.software, 10)) |_| {
        try valley.crowds.tick(&valley.world, frame_dt);
        try renderer.render(&valley.world, camera.camera(), &target, 0);
        const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        allocator.free(pixels);
    }

    const frames = frameCount(device.software, 60);
    var total_ns: u64 = 0;
    var worst_ns: u64 = 0;
    var tick_ns: u64 = 0;
    var last: ?[]u8 = null;
    defer if (last) |pixels| allocator.free(pixels);
    for (0..frames) |frame| {
        var clock = bench.Stopwatch.start(std.testing.io);
        try valley.crowds.tick(&valley.world, frame_dt);
        const ticked = clock.lap();
        try renderer.render(&valley.world, camera.camera(), &target, @as(f32, @floatFromInt(frame)) * frame_dt);
        const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        const rendered = clock.lap();
        if (last) |previous| allocator.free(previous);
        last = pixels;
        tick_ns += ticked;
        total_ns += ticked + rendered;
        worst_ns = @max(worst_ns, ticked + rendered);
    }
    // The rate: sixty frames back to back, the GPU done with all of them at
    // the one readback that ends the run.
    var sustained = bench.Stopwatch.start(std.testing.io);
    for (0..frames) |frame| {
        try valley.crowds.tick(&valley.world, frame_dt);
        try renderer.render(&valley.world, camera.camera(), &target, @as(f32, @floatFromInt(frames + frame)) * frame_dt);
    }
    const settled = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
    allocator.free(settled);
    const rate_ms = @as(f64, @floatFromInt(sustained.lap())) / @as(f64, @floatFromInt(frames)) / 1e6;

    const counts = try renderer.crowd_draw.readCountsNow(device.instance, valley.swarm);
    const mean_ms = @as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(frames)) / 1e6;
    const tick_ms = @as(f64, @floatFromInt(tick_ns)) / @as(f64, @floatFromInt(frames)) / 1e6;
    const share = orangeShare(last.?);
    // Every unit in the sun's reach casts, each into the cascades whose
    // receivers its shadow can land on (docs/SCALE.md -> "Drawing").
    var casters: u64 = 0;
    for (counts.shadow[0..3]) |value| casters += value;
    for (counts.card_shadow[0..3]) |value| casters += value;
    std.debug.print(
        "\ngate 25b: {d} simulated, {d} instances ({d} meshes + {d} cards drawn, {d} culled, {d} of them occluded; cascade lists {d}/{d}/{d} meshes, {d}/{d}/{d} cards = {d} casters) at {d}x{d}: {d:.2} ms a frame back to back ({d:.1} fps); one frame's round trip with its readback {d:.2} ms mean ({d:.2} of it the step), {d:.2} ms worst; orange {d:.1}% of the frame [{s}]\n",
        .{ valley.crowds.instanceOf(valley.swarm).?.sim.aliveCount(), counts.considered, counts.mesh, counts.impostor, counts.culled(), counts.occluded, counts.shadow[0], counts.shadow[1], counts.shadow[2], counts.card_shadow[0], counts.card_shadow[1], counts.card_shadow[2], casters, width, height, rate_ms, 1000.0 / rate_ms, mean_ms, tick_ms, @as(f64, @floatFromInt(worst_ns)) / 1e6, share * 100, @tagName(builtin.mode) },
    );
    try expect(counts.considered >= 1_000_000);
    try expect(counts.drawn() >= 500_000);
    try expect(share > 0.05);
    // About one cascade a caster: the three volumes overlap, but a unit is
    // listed only where its shadow can reach a receiver of that cascade
    // (2 x 1,000,000 casters before 2026-10-02).
    try expect(casters * 10 <= @as(u64, counts.considered) * 12);
    if (budgetAsserted()) {
        try expect(rate_ms <= frame_budget_ms);
    } else {
        std.debug.print("gate 25b: budget not asserted ({s}{s})\n", .{
            if (builtin.mode != .fast) "not a ReleaseFast build" else "",
            bench.clockVerdict().reason,
        });
    }
}

/// `asked` frames back to back (`frameCount` of them), each the step it owes and
/// its render, the GPU done with all of them at the one readback that ends the
/// run: the mean milliseconds a frame.
fn backToBack(renderer: *world_renderer.WorldRenderer, valley: *Valley, target: *world_renderer.ColorTarget, camera: world_renderer.EntityCamera, asked: u32) !f64 {
    const device = try headless.sharedDevice();
    const frames = frameCount(device.software, asked);
    var clock = bench.Stopwatch.start(std.testing.io);
    for (0..frames) |frame| {
        try valley.crowds.tick(&valley.world, 1.0 / 60.0);
        try renderer.render(&valley.world, camera.camera(), target, @as(f32, @floatFromInt(frame)) / 60.0);
    }
    const settled = try headless.readback(allocator, device.instance, device.device, device.queue, target);
    allocator.free(settled);
    return @as(f64, @floatFromInt(clock.lap())) / @as(f64, @floatFromInt(frames)) / 1e6;
}

test "gate 25b: a wall before the million: the units it hides are not drawn, and the frame says what that saves" {
    const device = try headless.sharedDevice();
    var valley = try Valley.init(250_000, 3, 180);
    defer valley.deinit();
    // A 300 m wall, 6 m tall, across the valley 20 m before the swarm's
    // south edge, seen from 4 m up 60 m behind it: wider than the view, so
    // every unit in the frustum is behind it (docs/SCALE.md -> "Occlusion").
    const wall = try valley.world.createNamedEntity("Wall");
    try valley.world.setComponent(wall, Transform, .{ .position = math.vec3(-40, 3, 170), .scale = math.vec3(300, 6, 2) });
    var block = components.MeshRenderer{};
    block.setMesh("cube");
    block.setMaterial("white");
    try valley.world.setComponent(wall, components.MeshRenderer, block);
    var camera = world_renderer.EntityCamera.lookingAt(math.vec3(-40, 4, 230), math.vec3(-40, 2, 0));
    camera.far = 2000;

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    // Warm up both ways: pipelines, buffers, the field.
    for ([_]bool{ true, false, true }) |hiz| {
        renderer.crowd_hiz = hiz;
        _ = try backToBack(&renderer, &valley, &target, camera, 5);
    }
    renderer.crowd_hiz = true;
    const hidden_ms = try backToBack(&renderer, &valley, &target, camera, 60);
    const hidden = try renderer.crowd_draw.readCountsNow(device.instance, valley.swarm);
    renderer.crowd_hiz = false;
    const plain_ms = try backToBack(&renderer, &valley, &target, camera, 60);
    const plain = try renderer.crowd_draw.readCountsNow(device.instance, valley.swarm);
    std.debug.print("\ngate 25b (a wall): {d} instances; with the pyramid {d} meshes + {d} cards drawn, {d} occluded: {d:.2} ms a frame back to back; without {d} meshes + {d} cards: {d:.2} ms [{s}]\n", .{
        hidden.considered,
        hidden.mesh,
        hidden.impostor,
        hidden.occluded,
        hidden_ms,
        plain.mesh,
        plain.impostor,
        plain_ms,
        @tagName(builtin.mode),
    });
    // What the frustum keeps is behind the wall, and what is drawn
    // with the pyramid is what is drawn without it less what it hid.
    try expect(hidden.occluded * 2 > plain.drawn());
    try expectEqual(plain.drawn(), hidden.drawn() + hidden.occluded);
    try expectEqual(@as(u32, 0), plain.occluded);
}

// ─── The million as swarmlings ──────────────────────────────────────────────

/// Pixels that glow orange after the tone mapper: the swarmling's accents.
fn glowShare(pixels: []const u8) f64 {
    var glowing: usize = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        const red: i32 = pixels[index];
        const green: i32 = pixels[index + 1];
        const blue: i32 = pixels[index + 2];
        if (red > 200 and green > 120 and red > blue + 50) glowing += 1;
    }
    return @as(f64, @floatFromInt(glowing)) / @as(f64, @floatFromInt(pixels.len / 4));
}

test "gate 25b, the swarmling: the million as Swarmfall draws its creature — vertex-animated, in its own look, cards past 140 m — within 16.6 ms a frame" {
    const device = try headless.sharedDevice();
    if (!drawsSwarmlings(device.software)) return error.SkipZigTest;
    var valley = try Valley.init(250_000, 3, 180);
    defer valley.deinit();
    const settings = valley.world.getComponentMut(valley.swarm, components.Crowd).?;
    settings.setModel("assets/swarmling.glb");
    settings.setWalkClip("walk");
    settings.setIdleClip("idle");
    settings.look = .model;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "assets");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/swarmling.glb", .data = @embedFile("../templates/swarmfall/assets/creatures/swarmling.glb") });
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root_buffer);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root_buffer[0..root_length]);
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    const camera = gateCamera();
    // Warm up: pipelines, the bake, the atlas, the field.
    for (0..frameCount(device.software, 10)) |_| {
        try valley.crowds.tick(&valley.world, 1.0 / 60.0);
        try renderer.render(&valley.world, camera.camera(), &target, 0);
        const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        allocator.free(pixels);
    }

    // At the gate's own 180 m, the creatures within reach of this camera are
    // meshes — 734 triangles each where a cube has 12: what that costs.
    const meshes_ms = try backToBack(&renderer, &valley, &target, camera, 60);
    const near = try renderer.crowd_draw.readCountsNow(device.instance, valley.swarm);

    // As Swarmfall draws it: cards past 140 m.
    valley.world.getComponentMut(valley.swarm, components.Crowd).?.impostor_distance = 140;
    _ = try backToBack(&renderer, &valley, &target, camera, 5);
    const rate_ms = try backToBack(&renderer, &valley, &target, camera, 60);
    var round_trip_ns: u64 = 0;
    var last: ?[]u8 = null;
    defer if (last) |pixels| allocator.free(pixels);
    const round_trips = frameCount(device.software, 20);
    for (0..round_trips) |frame| {
        var clock = bench.Stopwatch.start(std.testing.io);
        try valley.crowds.tick(&valley.world, 1.0 / 60.0);
        try renderer.render(&valley.world, camera.camera(), &target, @as(f32, @floatFromInt(frame)) / 60.0);
        const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        round_trip_ns += clock.lap();
        if (last) |previous| allocator.free(previous);
        last = pixels;
    }
    const counts = try renderer.crowd_draw.readCountsNow(device.instance, valley.swarm);
    const share = orangeShare(last.?);
    const glow = glowShare(last.?);
    const round_trip_ms = @as(f64, @floatFromInt(round_trip_ns)) / @as(f64, @floatFromInt(round_trips)) / 1e6;
    std.debug.print("\ngate 25b (the swarmling): {d} instances; cards past 180 m: {d} meshes + {d} cards, {d:.2} ms a frame back to back; past 140 m (Swarmfall's): {d} meshes + {d} cards, {d:.2} ms back to back ({d:.1} fps), round trip {d:.2} ms; {d} vertex-animation bake, {d} atlas bake; orange {d:.1}%, glowing {d:.2}% of the frame [{s}]\n", .{
        counts.considered, near.mesh, near.impostor, meshes_ms, counts.mesh, counts.impostor, rate_ms, 1000.0 / rate_ms, round_trip_ms, renderer.crowd_draw.vat_bakes, renderer.crowd_draw.atlas_bakes, share * 100, glow * 100, @tagName(builtin.mode),
    });
    try expect(counts.considered >= 1_000_000);
    try expect(counts.drawn() >= 500_000);
    try expect(near.mesh > 50_000);
    // One bake of the model and one atlas, not one a frame.
    try expectEqual(@as(u32, 1), renderer.crowd_draw.vat_bakes);
    try expectEqual(@as(u32, 1), renderer.crowd_draw.atlas_bakes);
    // The swarm is the creature's: its shell and its glow fill the picture.
    try expect(share > 0.02);
    try expect(glow > 0.001);
    if (budgetAsserted()) {
        try expect(rate_ms <= frame_budget_ms);
    } else {
        std.debug.print("gate 25b (the swarmling): budget not asserted ({s}{s})\n", .{
            if (builtin.mode != .fast) "not a ReleaseFast build" else "",
            bench.clockVerdict().reason,
        });
    }
}

// ─── The million as swarmlings, up close: the mid-distance mesh ─────────────

/// A temporary project folder holding the swarmling and its mid level under
/// `assets/`, its path in `buffer`.
const SwarmlingFolder = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn init() !SwarmlingFolder {
        var folder = SwarmlingFolder{ .tmp = std.testing.tmpDir(.{}) };
        errdefer folder.tmp.cleanup();
        try folder.tmp.dir.createDirPath(std.testing.io, "assets");
        try folder.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/swarmling.glb", .data = @embedFile("../templates/swarmfall/assets/creatures/swarmling.glb") });
        try folder.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/swarmling_lod.glb", .data = @embedFile("../templates/swarmfall/assets/creatures/swarmling_lod.glb") });
        folder.len = try folder.tmp.dir.realPath(std.testing.io, &folder.buffer);
        return folder;
    }

    fn root(self: *const SwarmlingFolder) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *SwarmlingFolder) void {
        self.tmp.cleanup();
    }
};

/// Dress the valley's swarm as Swarmfall's creature, every clip it plays.
fn dressValley(valley: *Valley) void {
    const settings = valley.world.getComponentMut(valley.swarm, components.Crowd).?;
    settings.setModel("assets/swarmling.glb");
    settings.setWalkClip("walk");
    settings.setIdleClip("idle");
    settings.setAttackClip("attack");
    settings.setClimbClip("climb");
    settings.look = .model;
}

/// Inside the swarm, as the editor's camera stood in the million demo when
/// the swarmling stream measured it (8.4 fps live, 189,982 meshes): 2.5 m up
/// in the spawn disc, looking across it.
fn insideCamera() world_renderer.EntityCamera {
    var camera = world_renderer.EntityCamera.lookingAt(math.vec3(-40, 2.5, 60), math.vec3(-70, 0, -60));
    camera.far = 2000;
    return camera;
}

/// Per-level counts of one crowd frame, printed.
fn printLevels(label: []const u8, counts: anytype, ms: f64, triangles: u64) void {
    var mesh_casters: u64 = 0;
    var lod_casters: u64 = 0;
    for (counts.shadow) |value| mesh_casters += value;
    for (counts.lod_shadow) |value| lod_casters += value;
    std.debug.print("gate 25b ({s}): {d} meshes + {d} mid meshes + {d} cards (casting {d} + {d}), {d:.1} M triangles: {d:.2} ms a frame back to back ({d:.1} fps)\n", .{ label, counts.mesh, counts.lod, counts.impostor, mesh_casters, lod_casters, @as(f64, @floatFromInt(triangles)) / 1e6, ms, 1000.0 / ms });
}

test "gate 25b, the swarmling up close: inside the million, the mid-distance mesh past its distance — what the editor's camera in the swarm costs, with and without it" {
    const device = try headless.sharedDevice();
    if (!drawsSwarmlings(device.software)) return error.SkipZigTest;
    var valley = try Valley.init(250_000, 3, 120);
    defer valley.deinit();
    dressValley(&valley);
    var folder = try SwarmlingFolder.init();
    defer folder.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(folder.root());
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    const camera = insideCamera();
    for (0..frameCount(device.software, 10)) |_| {
        try valley.crowds.tick(&valley.world, 1.0 / 60.0);
        try renderer.render(&valley.world, camera.camera(), &target, 0);
        const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        allocator.free(pixels);
    }
    // The model to the demo's cards at 120 m.
    const full_ms = try backToBack(&renderer, &valley, &target, camera, 30);
    const full = try renderer.crowd_draw.readCountsNow(device.instance, valley.swarm);
    const full_triangles = renderer.frameStats().triangles;
    printLevels("inside the million, the model to 120 m", full, full_ms, full_triangles);

    const settings = valley.world.getComponentMut(valley.swarm, components.Crowd).?;
    settings.setLodModel("assets/swarmling_lod.glb");
    const distances = [_]f32{ 32, 24, 18 };
    var best_ms: f64 = full_ms;
    var mid_24_ms: f64 = full_ms;
    var mid_counts = full;
    for (distances) |distance| {
        valley.world.getComponentMut(valley.swarm, components.Crowd).?.lod_distance = distance;
        _ = try backToBack(&renderer, &valley, &target, camera, 5);
        const ms = try backToBack(&renderer, &valley, &target, camera, 30);
        const counts = try renderer.crowd_draw.readCountsNow(device.instance, valley.swarm);
        var label_buffer: [64]u8 = undefined;
        printLevels(try std.fmt.bufPrint(&label_buffer, "inside, the mid level past {d} m", .{distance}), counts, ms, renderer.frameStats().triangles);
        best_ms = @min(best_ms, ms);
        if (distance == 24) mid_24_ms = ms;
        mid_counts = counts;
    }
    std.debug.print("gate 25b (up close): the model to 120 m {d:.2} ms, with the mid level {d:.2} ms at best [{s}]\n", .{ full_ms, best_ms, @tagName(builtin.mode) });
    // What the rest of the frame is: the sun's shadows off, then cards at 80 m.
    {
        valley.world.getComponentMut(valley.swarm, components.Crowd).?.lod_distance = 24;
        const sun = valley.world.entitiesWith(components.LightComponent)[0];
        valley.world.getComponentMut(sun, components.LightComponent).?.cast_shadows = false;
        _ = try backToBack(&renderer, &valley, &target, camera, 5);
        const ms = try backToBack(&renderer, &valley, &target, camera, 30);
        printLevels("inside, mid past 24 m, no sun shadows", try renderer.crowd_draw.readCountsNow(device.instance, valley.swarm), ms, renderer.frameStats().triangles);
        valley.world.getComponentMut(sun, components.LightComponent).?.cast_shadows = true;
        valley.world.getComponentMut(valley.swarm, components.Crowd).?.impostor_distance = 80;
        _ = try backToBack(&renderer, &valley, &target, camera, 5);
        const carded_ms = try backToBack(&renderer, &valley, &target, camera, 30);
        printLevels("inside, mid past 24 m, cards past 80 m", try renderer.crowd_draw.readCountsNow(device.instance, valley.swarm), carded_ms, renderer.frameStats().triangles);
    }
    try expect(full.considered >= 1_000_000);
    try expectEqual(@as(u32, 0), full.lod);
    try expect(full.mesh > 100_000);
    // Past its distance nearly every mesh is the mid level.
    try expect(mid_counts.lod > mid_counts.mesh * 4);
    // The target the stream was given: 30 fps inside the swarm, at the
    // switch Swarmfall and the demo use (24 m).
    if (budgetAsserted()) {
        try expect(mid_24_ms <= 1000.0 / 30.0);
    } else {
        std.debug.print("gate 25b (up close): budget not asserted ({s}{s})\n", .{
            if (builtin.mode != .fast) "not a ReleaseFast build" else "",
            bench.clockVerdict().reason,
        });
    }
}

test "gate 25b, the swarmling at the gate's 180 m with its mid level past 24 m: within 16.6 ms a frame" {
    const device = try headless.sharedDevice();
    if (!drawsSwarmlings(device.software)) return error.SkipZigTest;
    var valley = try Valley.init(250_000, 3, 180);
    defer valley.deinit();
    dressValley(&valley);
    var folder = try SwarmlingFolder.init();
    defer folder.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(folder.root());
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    const camera = gateCamera();
    for (0..frameCount(device.software, 10)) |_| {
        try valley.crowds.tick(&valley.world, 1.0 / 60.0);
        try renderer.render(&valley.world, camera.camera(), &target, 0);
        const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        allocator.free(pixels);
    }
    // The model to the gate's cards (what the swarmling stream printed:
    // 36.8 ms), then the mid level past Swarmfall's 24 m.
    const model_ms = try backToBack(&renderer, &valley, &target, camera, 60);
    const model = try renderer.crowd_draw.readCountsNow(device.instance, valley.swarm);
    printLevels("the gate's camera, the model to 180 m", model, model_ms, renderer.frameStats().triangles);
    const settings = valley.world.getComponentMut(valley.swarm, components.Crowd).?;
    settings.setLodModel("assets/swarmling_lod.glb");
    settings.lod_distance = 24;
    _ = try backToBack(&renderer, &valley, &target, camera, 5);
    const rate_ms = try backToBack(&renderer, &valley, &target, camera, 60);
    const counts = try renderer.crowd_draw.readCountsNow(device.instance, valley.swarm);
    printLevels("the gate's camera, the mid level past 24 m", counts, rate_ms, renderer.frameStats().triangles);
    const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
    defer allocator.free(pixels);
    const share = orangeShare(pixels);
    const glow = glowShare(pixels);
    std.debug.print("gate 25b (the swarmling, mid level): orange {d:.1}%, glowing {d:.2}% of the frame; {d} bakes [{s}]\n", .{ share * 100, glow * 100, renderer.crowd_draw.vat_bakes, @tagName(builtin.mode) });
    try expect(counts.considered >= 1_000_000);
    try expect(counts.drawn() >= 500_000);
    // From this camera every mesh is past 24 m: the mid level.
    try expect(counts.lod > 50_000);
    try expect(counts.mesh * 100 < counts.lod);
    // The model and its mid level baked once each.
    try expectEqual(@as(u32, 2), renderer.crowd_draw.vat_bakes);
    try expect(share > 0.02);
    try expect(glow > 0.001);
    if (budgetAsserted()) {
        try expect(rate_ms <= frame_budget_ms);
    } else {
        std.debug.print("gate 25b (the swarmling, mid level): budget not asserted ({s}{s})\n", .{
            if (builtin.mode != .fast) "not a ReleaseFast build" else "",
            bench.clockVerdict().reason,
        });
    }
}

// ─── Through a Session ──────────────────────────────────────────────────────

const Project = ops_mod.Project;
const Session = ops_mod.Session;

fn sessionScene(comptime followers: u32) []const u8 {
    return std.fmt.comptimePrint(
        \\{{"zigame_scene":1,"entities":[
        \\{{"id":0,"name":"Camera","parent":null,"components":{{"Transform":{{"position":[0,30,40]}},"Camera":{{"active":true}}}}}},
        \\{{"id":1,"name":"Base","parent":null,"components":{{"Transform":{{"position":[20,0,0]}},"Tag":{{"value":"base"}}}}}},
        \\{{"id":2,"name":"Swarm","parent":null,"components":{{"Transform":{{"position":[0,0,0]}},"Crowd":{{"capacity":3000,"spawn_at_start":3000,"spawn_radius":10,"region_size":80,"target_tag":"base","speed":3,"followers":{d}}}}}}}
        \\]}}
    , .{followers});
}

/// The digest after 60 playing frames of a scene.
fn digestAfterPlay(scene_json: []const u8) !u64 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "proj/scenes/main.json", .data = scene_json });
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    session.crowds.threads = 4;
    const ops = session.ops();
    try ops.setPlayState(.playing);
    try ops.step(60);
    return session.stateDigest();
}

test "gate 25b: followers on and off keep one state digest" {
    const alone = try digestAfterPlay(sessionScene(0));
    const followed = try digestAfterPlay(sessionScene(3));
    std.debug.print("gate 25b: digest after 60 frames, no followers {x:0>16}, three each {x:0>16}\n", .{ alone, followed });
    try expectEqual(alone, followed);
}

test "gate 25b frameCount: a software adapter draws two frames where a GPU draws its run, never more than asked" {
    try expectEqual(@as(u32, 60), frameCount(false, 60));
    try expectEqual(@as(u32, 2), frameCount(true, 60));
    try expectEqual(@as(u32, 2), frameCount(true, 5));
    try expectEqual(@as(u32, 1), frameCount(true, 1));
}
