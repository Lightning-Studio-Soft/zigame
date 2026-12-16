//! The pre-release review's "play" findings: navigation,
//! fighting, a screen's layout, spawners, tile maps, the first-person camera,
//! bone attachments and copied subtrees. Each test is a scene, a moves file, a
//! screen or a script a stranger could ship, and each failed before its fix.
const std = @import("std");
const grid_nav = @import("grid_nav.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const tilemap_asset = @import("../assets/tilemap.zig");
const tile_colliders = @import("../physics/tile_colliders.zig");
const frame_data = @import("../fighting/frame_data.zig");
const match_mod = @import("../fighting/match.zig");
const fight_system = @import("../fighting/system.zig");
const layout = @import("../ui/layout.zig");
const theme_mod = @import("../ui/theme.zig");
const spawner_mod = @import("../components/spawner.zig");
const clone_mod = @import("../components/clone.zig");
const support = @import("../components/behaviour_test_support.zig");
const anim_system = @import("../animation/system.zig");
const anim_library = @import("../animation/library.zig");
const WalkerProject = @import("../animation/test_project.zig").WalkerProject;
const bench = @import("../harness/bench.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;

const World = world_mod.World;
const Entity = sparse_set.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

// ─── G1: find_path's float-to-cell conversions ─────────────────────────────

fn expectNoPath(world: *const World, from: math.Vec, to: math.Vec, options: grid_nav.Options) !void {
    const result = try grid_nav.findPath(allocator, world, from, to, options);
    if (result) |path| {
        defer allocator.free(path);
        std.debug.print("expected no path, got {d} waypoints\n", .{path.len});
        return error.TestUnexpectedResult;
    }
}

test "review_play_nav_nan: a NaN start is no path, not a panic" {
    var world = World.init(allocator);
    defer world.deinit();
    const nan = std.math.nan(f32);
    try expectNoPath(&world, math.vec3(nan, 0, 0), math.vec3(1, 0, 1), .{});
    try expectNoPath(&world, math.vec3(0, 0, 0), math.vec3(std.math.inf(f32), 0, 1), .{});
}

test "review_play_nav_far: ends 1e20 apart are no path, not a panic" {
    var world = World.init(allocator);
    defer world.deinit();
    try expectNoPath(&world, math.vec3(-1e20, 0, 0), math.vec3(1e20, 0, 0), .{});
}

test "review_play_nav_options: a huge radius, bounds or margin is no path, not a panic" {
    var world = World.init(allocator);
    defer world.deinit();
    const wall = try world.createNamedEntity("Wall");
    try world.setComponent(wall, Transform, .{ .position = math.vec3(2, 1, 0) });
    try world.setComponent(wall, components.Collider, .{ .shape = .box, .size = math.vec3(0.5, 1, 0.5) });
    try expectNoPath(&world, math.vec3(0, 0, 0), math.vec3(4, 0, 0), .{ .agent_radius = 1e30 });
    try expectNoPath(&world, math.vec3(0, 0, 0), math.vec3(4, 0, 0), .{ .bounds = .{ -1e30, -1e30, 1e30, 1e30 } });
    try expectNoPath(&world, math.vec3(0, 0, 0), math.vec3(4, 0, 0), .{ .margin = 1e30 });
    try expectNoPath(&world, math.vec3(0, 0, 0), math.vec3(4, 0, 0), .{ .agent_radius = std.math.nan(f32) });
}

test "review_play_nav_far_collider: a static collider at 1e19 m does not stop a path near the origin" {
    var world = World.init(allocator);
    defer world.deinit();
    const far = try world.createNamedEntity("Far");
    try world.setComponent(far, Transform, .{ .position = math.vec3(1e19, 0.5, 0) });
    try world.setComponent(far, components.Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5) });
    const lost = try world.createNamedEntity("Lost");
    try world.setComponent(lost, Transform, .{ .position = math.vec3(std.math.nan(f32), 0.5, 0) });
    try world.setComponent(lost, components.Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5) });
    const path = (try grid_nav.findPath(allocator, &world, math.vec3(0, 0, 0), math.vec3(3, 0, 0), .{})) orelse
        return error.TestExpectedPath;
    defer allocator.free(path);
    try expect(path.len >= 2);
}

// ─── G5: find_path over a big tile map ─────────────────────────────────────

const OneGrid = struct {
    grid: *const tilemap_asset.TileGrid,
    fn get(ctx: *anyopaque, _: []const u8) ?*const tilemap_asset.TileGrid {
        const self: *OneGrid = @ptrCast(@alignCast(ctx));
        return self.grid;
    }
};

/// A full patch: `max_tile_patches` edits, every one far from the origin.
fn farPatch(side: u32) tilemap_asset.TilePatch {
    var patch = tilemap_asset.TilePatch{};
    for (0..tilemap_asset.max_tile_patches) |index| {
        const col: u32 = side - 1 - @as(u32, @intCast(index % 64));
        const row: u32 = side - 1 - @as(u32, @intCast(index / 64));
        _ = patch.set(col, row, 0);
    }
    return patch;
}

fn reportOrAssert(label: []const u8, nanoseconds: u64, limit_ms: u64) !void {
    const verdict = bench.clockVerdict();
    const ms = nanoseconds / std.time.ns_per_ms;
    if (!verdict.trusted) {
        std.debug.print("{s}: {d} ms (not asserted: {s})\n", .{ label, ms, verdict.reason });
        return;
    }
    if (ms >= limit_ms) {
        std.debug.print("{s}: {d} ms, over the {d} ms budget\n", .{ label, ms, limit_ms });
        return error.TestTooSlow;
    }
}

test "review_play_tiles_nav: find_path in a 10 m box ignores the far cells of a 2048 x 2048 map with a full patch" {
    const side: u32 = 2048;
    const tiles = try allocator.alloc(i32, @as(usize, side) * side);
    defer allocator.free(tiles);
    @memset(tiles, -1);
    var grid = tilemap_asset.TileGrid{ .width = side, .height = side, .tiles = tiles };
    var holder = OneGrid{ .grid = &grid };

    var world = World.init(allocator);
    defer world.deinit();
    const map = try world.createNamedEntity("Map");
    // Row 0 is the top: the map hangs down from y = 0, so cell (c, r) is at
    // x in [c, c + 1], y in [-(r + 1), -r].
    try world.setComponent(map, Transform, .{});
    var tilemap = components.Tilemap{ .solid = .filled };
    tilemap.setMap("maps/big.csv");
    try world.setComponent(map, components.Tilemap, tilemap);
    try world.setComponent(map, tilemap_asset.TilePatch, farPatch(side));

    var watch = bench.Stopwatch.start(std.testing.io);
    const path = (try grid_nav.findPath(allocator, &world, math.vec3(1, -1, 0), math.vec3(8, -8, 0), .{
        .plane = .xy,
        .bounds = .{ 0, -10, 10, 0 },
        .tiles = .{ .ctx = &holder, .get = OneGrid.get },
    })) orelse return error.TestExpectedPath;
    const took = watch.lap();
    defer allocator.free(path);
    try reportOrAssert("find_path on a 2048 x 2048 map", took, 100);
}

// ─── G5: the collider merge with a full patch ──────────────────────────────

test "review_play_tiles_lookup: the sorted patch answers every cell as TilePatch.get does, a doubled cell included" {
    var patch = tilemap_asset.TilePatch{};
    var state: u32 = 12345;
    for (0..400) |_| {
        state = state *% 1103515245 +% 12345;
        _ = patch.set((state >> 8) % 40, (state >> 20) % 40, @as(i32, @intCast(state % 7)) - 1);
    }
    // A stranger's bytes may name one cell twice: the first entry wins.
    patch.entries[patch.count] = .{ .col = patch.entries[0].col, .row = patch.entries[0].row, .tile = 99 };
    patch.count += 1;
    const lookup = tilemap_asset.PatchLookup.init(&patch);
    for (0..41) |row| {
        for (0..41) |col| {
            try expectEqual(patch.get(@intCast(col), @intCast(row)), lookup.get(@intCast(col), @intCast(row)));
        }
    }
    try expectEqual(@as(?i32, null), lookup.get(70_000, 0));
    try expectEqual(@as(?i32, null), tilemap_asset.PatchLookup.init(null).get(0, 0));
}

test "review_play_tiles_merge: merging a 1024 x 1024 map with a full patch costs about what it costs without one" {
    const side: u32 = 1024;
    const tiles = try allocator.alloc(i32, @as(usize, side) * side);
    defer allocator.free(tiles);
    @memset(tiles, -1);
    var grid = tilemap_asset.TileGrid{ .width = side, .height = side, .tiles = tiles };
    const used = try allocator.alloc(bool, tiles.len);
    defer allocator.free(used);
    var runs: [tile_colliders.max_boxes]tile_colliders.Run = undefined;
    const settings = components.Tilemap{ .solid = .filled };
    const patch = farPatch(side);

    var watch = bench.Stopwatch.start(std.testing.io);
    const counted = tile_colliders.mergeCountingPatched(settings, &grid, &patch, used, &runs);
    const took = watch.lap();
    // The patch is a 64 x 8 block of solid cells in the bottom-right corner:
    // eight rows of one 64-wide run, merged into one box.
    try expectEqual(@as(usize, 1), counted.found);
    try expectEqual(@as(u32, 64), runs[0].w);
    try expectEqual(@as(u32, 8), runs[0].h);
    try reportOrAssert("merge of a 1024 x 1024 map", took, 150);
}

// ─── G2: a projectile or a fighter that rises forever ──────────────────────

fn movesetJson(comptime extra: []const u8, comptime moves: []const u8) []const u8 {
    return
    \\{
    \\  "name": "Riser", "health": 1000, "meter_max": 1000,
    \\  "walk_forward": 0.05, "walk_back": 0.04,
    \\  "jump_forward": 0.06, "friction": 0.01,
    \\  "knockdown_frames": 15, "landing_frames": 2,
    \\  "buttons": "LMHS", "actions": ["light", "medium", "heavy", "special"],
    \\  "standing": { "hurt": [[-0.25, 0, 0.5, 1.5]], "push": [-0.2, 0, 0.4, 1.2] },
    \\  "crouching": { "hurt": [[-0.25, 0, 0.5, 1.0]], "push": [-0.2, 0, 0.4, 0.9] },
    \\  "airborne": { "hurt": [[-0.25, 0.2, 0.5, 1.1]], "push": [-0.2, 0.2, 0.4, 0.9] },
    ++ extra ++
        \\
        \\  "moves": [
    ++ moves ++
        \\
        \\  ]
        \\}
    ;
}

const rising_fireball = movesetJson(
    \\  "jump_velocity": 0.25, "gravity": 0.015,
,
    \\    {
    \\      "name": "Skyball", "command": "5S", "level": "special", "from": ["standing"], "frames": 24,
    \\      "hit": { "damage": 120, "hitstun": 16, "blockstun": 12, "hitstop": 5 },
    \\      "projectile": { "frame": 1, "speed": 0, "vy": 1000, "lifetime": 65535 }
    \\    }
);

test "review_play_fight_projectile: a projectile rising 1000 m a frame despawns instead of overflowing" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var diag: frame_data.Diagnostic = .{};
    const set = try frame_data.parse(arena.allocator(), rising_fireball, &diag);
    const sets = [2]*const frame_data.Moveset{ &set, &set };
    var fight = match_mod.Match.start(sets, .{});
    fight.step(sets, .{ .{ .buttons = 0b1000 }, .{} });
    // It spawns on the press's own frame, already 1,000 m up.
    var seen = fight.projectiles[0].active;
    for (0..400) |_| {
        fight.step(sets, .{ .{}, .{} });
        if (fight.projectiles[0].active) seen = true;
    }
    try expect(seen);
    for (fight.projectiles) |projectile| try expect(!projectile.active);
}

const weightless = movesetJson(
    \\  "jump_velocity": 1000, "gravity": 0,
,
    \\    {
    \\      "name": "5L", "command": "5L", "level": "normal", "from": ["standing"], "frames": 14,
    \\      "boxes": [{ "frames": [4, 6], "kind": "hit", "box": [0.2, 0.7, 0.8, 0.4] }],
    \\      "hit": { "damage": 100, "hitstun": 12, "blockstun": 8, "hitstop": 4 }
    \\    }
);

test "review_play_fight_ceiling: a fighter jumping 1000 m a frame with no gravity stops at the ceiling" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var diag: frame_data.Diagnostic = .{};
    const set = try frame_data.parse(arena.allocator(), weightless, &diag);
    const sets = [2]*const frame_data.Moveset{ &set, &set };
    var fight = match_mod.Match.start(sets, .{});
    for (0..400) |_| fight.step(sets, .{ .{ .stick = .{ .up = true } }, .{} });
    try expect(fight.fighters[0].state.y > 0);
    try expect(@as(f64, @floatFromInt(fight.fighters[0].state.y)) <= frame_data.max_units);
}

// ─── G3: a screen pushed to infinity ───────────────────────────────────────

test "review_play_layout_far: panels offset 3e38 px inside each other lay out finite, never a clamp assert" {
    var world = World.init(allocator);
    defer world.deinit();
    const root = try world.createEntity();
    try world.setName(root, "Screen");
    var screen = components.Screen{};
    screen.setName("far");
    try world.setComponent(root, components.Screen, screen);
    var parent = root;
    for ([_][]const u8{ "A", "B", "C" }) |name| {
        const panel = try world.createEntity();
        try world.setName(panel, name);
        try world.setParent(panel, parent);
        try world.setComponent(panel, components.Panel, .{ .offset = .{ 3e38, 0, 0, 0 }, .padding = 8 });
        parent = panel;
    }
    const theme = theme_mod.default();
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    for ([_][2]u32{ .{ 800, 600 }, .{ 1920, 1080 } }) |window| {
        nodes.clearRetainingCapacity();
        try layout.layout(allocator, &world, .{ .width = window[0], .height = window[1], .theme = &theme }, &nodes);
        try expectEqual(@as(usize, 4), nodes.items.len);
        for (nodes.items) |node| {
            for ([_]layout.Rect{ node.rect, node.content }) |rect| {
                try expect(std.math.isFinite(rect.x) and std.math.isFinite(rect.y));
                try expect(std.math.isFinite(rect.w) and std.math.isFinite(rect.h));
                try expect(rect.w >= 0 and rect.h >= 0);
            }
        }
    }
}

// ─── G4: spawners that copy spawners ───────────────────────────────────────

fn spawnerMade(world: *const World, entity: Entity) u32 {
    return (world.getComponent(entity, spawner_mod.Spawner) orelse return 0).made;
}

test "review_play_spawner_grow: every spawner ticks even when the copies grow the Spawner store mid-loop" {
    // Somewhere in 1..48 spawners the store's list is full when the first copy
    // (which carries a Spawner of its own) is added, and it moves.
    for (1..48) |count| {
        var fixture = try support.Fixture.init();
        defer fixture.deinit();
        const seed = try fixture.spawnAt("Seed", math.vec3(0, 0, -10));
        try fixture.world.setComponent(seed, spawner_mod.Spawner, .{ .enabled = false });
        var nests: [48]Entity = undefined;
        for (0..count) |index| {
            nests[index] = try fixture.spawnAt("Nest", math.vec3(@floatFromInt(index), 0, 0));
            try fixture.world.setComponent(nests[index], spawner_mod.Spawner, .{ .prefab = seed, .interval = 0.01, .max_alive = 4 });
        }
        fixture.run(1);
        for (nests[0..count]) |nest| {
            if (spawnerMade(&fixture.world, nest) != 1) {
                std.debug.print("{d} spawners: nest {d} made {d}\n", .{ count, nest, spawnerMade(&fixture.world, nest) });
                return error.TestUnexpectedResult;
            }
        }
    }
}

fn countAlive(world: *const World) usize {
    var total: usize = 0;
    var iter = world.entityIterator();
    while (iter.next()) |_| total += 1;
    return total;
}

test "review_play_spawner_self: a spawner whose template is itself or its ancestor copies nothing" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const nest = try fixture.spawnAt("Nest", math.vec3(0, 0, 0));
    try fixture.world.setComponent(nest, spawner_mod.Spawner, .{ .prefab = nest, .interval = 0.01, .max_alive = 16 });
    // A template with a spawner inside that copies the template.
    const hive = try fixture.spawnAt("Hive", math.vec3(5, 0, 0));
    const queen = try fixture.spawnAt("Queen", math.vec3(5, 0, 0));
    try fixture.world.setParent(queen, hive);
    try fixture.world.setComponent(queen, spawner_mod.Spawner, .{ .prefab = hive, .interval = 0.01, .max_alive = 16 });
    fixture.run(8);
    try expectEqual(@as(usize, 3), countAlive(&fixture.world));
}

test "review_play_spawner_budget: one tick makes at most the world's spawn budget, the rest wait a frame" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const coin = try fixture.spawnAt("Coin", math.vec3(0, 0, -10));
    const nest_count = 100;
    for (0..nest_count) |index| {
        const nest = try fixture.spawnAt("Nest", math.vec3(@floatFromInt(index), 0, 0));
        try fixture.world.setComponent(nest, spawner_mod.Spawner, .{ .prefab = coin, .interval = 0.01, .max_alive = 1, .count = 1 });
    }
    fixture.run(1);
    const after_one = countAlive(&fixture.world) - 1 - nest_count;
    try expect(after_one <= 64);
    fixture.run(1);
    try expectEqual(@as(usize, nest_count), countAlive(&fixture.world) - 1 - nest_count);
}

// ─── G9: a copied subtree's references ─────────────────────────────────────

test "review_play_clone_remap: a copied child's BoneAttachment follows the copy, not the parked template" {
    var world = World.init(allocator);
    defer world.deinit();
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const knight = try world.createNamedEntity("Knight");
    try world.setComponent(knight, Transform, .{});
    const sword = try world.createNamedEntity("Sword");
    try world.setComponent(sword, Transform, .{});
    try world.setParent(sword, knight);
    var attach = components.BoneAttachment{ .target = knight };
    attach.setBone("Hand.R");
    try world.setComponent(sword, components.BoneAttachment, attach);
    const outside = try world.createNamedEntity("Outside");
    try world.setComponent(knight, components.BoneAttachment, .{ .target = outside });

    const copy = clone_mod.cloneTree(&world, &registry, knight) orelse return error.TestExpectedCopy;
    const copy_sword = (world.getChildren(copy) orelse return error.TestExpectedChild)[0];
    try expectEqual(copy, world.getComponent(copy_sword, components.BoneAttachment).?.target);
    // A reference out of the subtree is kept as it was.
    try expectEqual(outside, world.getComponent(copy, components.BoneAttachment).?.target);
    // The template is untouched.
    try expectEqual(knight, world.getComponent(sword, components.BoneAttachment).?.target);
}

// ─── G6: the first-person camera's pitch ───────────────────────────────────

test "review_play_fps_pitch: a first-person PlayerController pitches a child with a real CameraComponent" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try fixture.spawnAt("Player", math.vec3(0, 1, 0));
    try fixture.world.setComponent(player, components.CharacterBody, .{ .grounded = true });
    try fixture.world.setComponent(player, components.PlayerController, .{ .preset = .first_person, .look_sensitivity = 90.0 });
    const eye = try fixture.spawnAt("Eye", math.vec3(0, 0.7, 0));
    try fixture.world.setComponent(eye, components.CameraComponent, .{});
    try fixture.world.setParent(eye, player);
    fixture.actions.hold("LookY", 1.0);
    var ctx = fixture.context();
    @import("../components/player_controller.zig").tick(&ctx, 0.1);
    const rotation = fixture.world.getComponent(eye, Transform).?.rotation;
    try expect(@abs(rotation[0]) > 0.05);
}

// ─── G7: training mode and zigame.fight.set_input ──────────────────────────

const sparring_json = movesetJson(
    \\  "jump_velocity": 0.25, "gravity": 0.015,
,
    \\    {
    \\      "name": "5L", "command": "5L", "level": "normal", "from": ["standing"], "frames": 14,
    \\      "boxes": [{ "frames": [4, 6], "kind": "hit", "box": [0.2, 0.7, 0.8, 0.4] }],
    \\      "hit": { "damage": 100, "hitstun": 12, "blockstun": 8, "hitstop": 4 }
    \\    }
);

test "review_play_training_override: training's dummy does not replace input a script set for fighter B" {
    var world = World.init(allocator);
    defer world.deinit();
    var library = fight_system.Library.init(allocator);
    defer library.deinit();
    var diag: frame_data.Diagnostic = .{};
    try library.put("spar.moves.json", sparring_json, &diag);
    const stage = try world.createNamedEntity("Stage");
    const fighter_a = try world.createNamedEntity("A");
    const fighter_b = try world.createNamedEntity("B");
    for ([_]Entity{ stage, fighter_a, fighter_b }) |entity| try world.setComponent(entity, Transform, .{});
    var a = components.Fighter{ .player = 1 };
    a.setMoveset("spar.moves.json");
    var b = components.Fighter{ .player = 2 };
    b.setMoveset("spar.moves.json");
    try world.setComponent(fighter_a, components.Fighter, a);
    try world.setComponent(fighter_b, components.Fighter, b);
    try world.setComponent(stage, components.FightStage, .{
        .fighter_a = fighter_a,
        .fighter_b = fighter_b,
        .start_distance = 2.0,
        .intro_frames = 1,
        .training = true,
        .dummy = .stand,
    });
    for (0..2) |_| fight_system.tick(&world, &library, fight_system.InputSource.none, null, 1.0 / 60.0);
    try expectEqual(components.fight_stage_mod.Phase.fight, world.getComponent(stage, components.FightStage).?.phase);
    var attacked = false;
    for (0..3) |_| {
        const live = world.getComponentMut(fighter_b, components.Fighter).?;
        live.override_active = true;
        live.override_input = .{ .buttons = 0b0001 };
        fight_system.tick(&world, &library, fight_system.InputSource.none, null, 1.0 / 60.0);
        if (world.getComponent(fighter_b, components.Fighter).?.state.action == .attack) attacked = true;
    }
    try expect(attacked);
}

// ─── G8: a bone attachment that follows itself ─────────────────────────────

fn walkerAt(world: *World, name: []const u8, position: math.Vec) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, .{ .position = position });
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/walker.glb");
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

test "review_play_bone_self: a BoneAttachment naming itself or a descendant stays put instead of drifting" {
    var project = try WalkerProject.init();
    defer project.deinit();
    var library = anim_library.Library.init(allocator);
    defer library.deinit();
    library.setRoot(project.root());
    var world = World.init(allocator);
    defer world.deinit();

    // Itself: the walker follows its own hips.
    const walker = try walkerAt(&world, "Walker", math.vec3(0, 0, 0));
    var on_self = components.BoneAttachment{ .target = walker, .offset = math.vec3(0, 0.5, 0) };
    on_self.setBone("Hips");
    try world.setComponent(walker, components.BoneAttachment, on_self);

    // A descendant: a holder follows the hips of the walker it carries.
    const holder = try world.createNamedEntity("Holder");
    try world.setComponent(holder, Transform, .{ .position = math.vec3(5, 0, 0) });
    const carried = try walkerAt(&world, "Carried", math.vec3(0, 0, 0));
    try world.setParent(carried, holder);
    var on_child = components.BoneAttachment{ .target = carried, .offset = math.vec3(0, 0.5, 0) };
    on_child.setBone("Hips");
    try world.setComponent(holder, components.BoneAttachment, on_child);

    anim_system.tickWith(&world, .{ .library = &library }, 1.0 / 60.0);
    const walker_first = world.getComponent(walker, Transform).?.position;
    const holder_first = world.getComponent(holder, Transform).?.position;
    for (0..5) |_| anim_system.tickWith(&world, .{ .library = &library }, 1.0 / 60.0);
    const walker_last = world.getComponent(walker, Transform).?.position;
    const holder_last = world.getComponent(holder, Transform).?.position;
    inline for (0..3) |axis| {
        try std.testing.expectApproxEqAbs(walker_first[axis], walker_last[axis], 1e-4);
        try std.testing.expectApproxEqAbs(holder_first[axis], holder_last[axis], 1e-4);
    }
}
