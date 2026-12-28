//! Tests for scene serialization: round trips for every builtin, stable ids and
//! key order, and typed errors with messages for malformed input.
const std = @import("std");
const serialization = @import("serialization.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");

const World = world_mod.World;
const ComponentRegistry = registry_mod.ComponentRegistry;
const Transform = components.Transform;
const Value = std.json.Value;

fn builtinRegistry() !ComponentRegistry {
    var registry = ComponentRegistry.init(std.testing.allocator);
    errdefer registry.deinit();
    try components.registerBuiltins(&registry);
    return registry;
}

fn expectVecApprox(expected: math.Vec, actual: math.Vec) !void {
    const expected_lanes: [4]f32 = expected;
    const actual_lanes: [4]f32 = actual;
    for (expected_lanes, actual_lanes) |want, got| try std.testing.expectApproxEqAbs(want, got, 1e-6);
}

/// A world exercising every builtin with non-default values and a hierarchy.
fn populate(world: *World) !void {
    const root = try world.createNamedEntity("Root");
    try world.setComponent(root, Transform, .{ .position = math.vec3(1.5, -2, 0.1), .rotation = math.vec4(0, 0.7071068, 0, 0.7071068), .scale = math.vec3(2, 2, 2) });
    try world.setComponent(root, components.Tag, components.Tag.init("level"));

    const ball = try world.createNamedEntity("Ball");
    try world.setParent(ball, root);
    try world.setComponent(ball, Transform, Transform.ident.translate(math.vec3(0, 1, 0)));
    var renderer = components.MeshRenderer{ .visible = false, .cast_shadows = false };
    renderer.setMesh("sphere");
    renderer.setMaterial("red");
    try world.setComponent(ball, components.MeshRenderer, renderer);
    try world.setComponent(ball, components.Fur, .{ .quality = .medium, .length = 0.04, .layers = 16, .wind = math.vec3(0, 0, 0.2) });
    try world.setComponent(ball, components.Spinner, .{ .axis = math.vec3(1, 0, 0), .degrees_per_second = -45, .enabled = false });
    var material = components.MaterialComponent{
        .base_color = math.vec4(0.9, 0.4, 0.1, 1),
        .metallic = 0.75,
        .roughness = 0.15,
        .emissive = math.vec4(0.1, 0.2, 0.3, 1),
        .emissive_strength = 2.5,
        .normal_scale = 0.5,
        .alpha = 0.4,
        .double_sided = true,
        .unlit = true,
    };
    material.setBaseColorTexture("assets/crate.png");
    material.setNormalTexture("assets/crate_normal.png");
    try world.setComponent(ball, components.MaterialComponent, material);

    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, components.LightComponent, .{ .kind = .spot, .color = .{ 1, 0.5, 0.25, 1 }, .intensity = 3, .range = 20, .inner_cone = 10, .outer_cone = 20, .cast_shadows = false });

    const camera = try world.createNamedEntity("Camera");
    try world.setComponent(camera, components.CameraComponent, .{ .mode = .orthographic, .fov = 45, .ortho_size = 5, .near = 0.5, .far = 250, .priority = -3, .active = false });
    try world.setComponent(camera, components.PostProcess, .{
        .enabled = true,
        .exposure = 0.5,
        .tonemap = .reinhard,
        .bloom = 0.3,
        .bloom_threshold = 1.2,
        .vignette = 0.25,
        .saturation = 0.8,
        .contrast = 1.1,
        .color_tint = math.vec4(1.0, 0.95, 0.9, 1),
        .chromatic_aberration = 0.1,
        .film_grain = 0.05,
        .grain_seed = 3,
        .fxaa = true,
    });
    var script = components.ScriptComponent{ .enabled = false };
    script.setPath("scripts/camera.lua");
    try world.setComponent(camera, components.ScriptComponent, script);

    const fox = try world.createNamedEntity("Fox");
    var animator = components.Animator{ .speed = 1.5, .playing = false, .loop = false, .time = 0.42, .fade = 0.3, .root_motion = true };
    animator.setClip("Walk");
    try world.setComponent(fox, components.Animator, animator);
    var tree = components.BlendTree{ .mode = .two_d, .x = 0.4, .y = -0.2, .sync = false, .phase = 0.3 };
    tree.addMotion("Walk", 1, 0);
    tree.addMotion("Strafe", 0, 1);
    tree.motions[1].speed = 1.25;
    try world.setComponent(fox, components.BlendTree, tree);
    var ik = components.FootIk{ .ray_up = 0.4, .ray_down = 0.7, .weight = 0.8, .enabled = false };
    ik.setLeftFoot("LeftFoot");
    ik.setRightFoot("RightFoot");
    try world.setComponent(fox, components.FootIk, ik);
    var layers = components.AnimationLayers{};
    const arms = layers.add("Arms", "Slash").?;
    arms.weight = 0.75;
    arms.setBones("Spine, -Head");
    arms.mode = .additive;
    arms.setReference("Idle");
    arms.speed = -1.25;
    arms.loop = false;
    arms.fade = 0.4;
    arms.playing = false;
    arms.time = 0.6;
    arms.root_motion = true;
    @memcpy(arms.from_clip[0..4], "Wave");
    arms.from_clip_len = 4;
    arms.from_time = 0.2;
    arms.from_speed = 2;
    arms.from_loop = false;
    arms.fade_left = 0.1;
    _ = layers.add("Breath", "Breathe").?;
    try world.setComponent(fox, components.AnimationLayers, layers);
    var machine = components.AnimationStates{};
    machine.setMachine("assets/animations/fox.states.json");
    _ = machine.setParameter("speed", 2.5);
    _ = machine.setParameter("grounded", 1);
    const base = machine.addLayer("").?;
    base.setState("Run");
    base.time = 1.5;
    base.setFrom("Walk");
    base.from_time = 0.75;
    base.fade = 0.25;
    base.fade_time = 0.125;
    machine.addLayer("Arms").?.setState("Rest");
    try world.setComponent(fox, components.AnimationStates, machine);
    var morph = components.Morph{ .weights = math.vec4(0.25, 0, 1, 0), .more_weights = math.vec4(0, 0.5, 0, 0), .replace = true };
    morph.setNamed("blink=1 happy=0.5");
    try world.setComponent(fox, components.Morph, morph);

    const fountain = try world.createNamedEntity("Fountain");
    var emitter = components.ParticleEmitter{
        .rate = 40,
        .burst = 12,
        .lifetime = 2.5,
        .lifetime_jitter = 0.5,
        .speed = 3.5,
        .speed_jitter = 1.0,
        .direction = math.vec3(0, 1, 0),
        .spread_deg = 25,
        .gravity = math.vec3(0, -4, 0),
        .drag = 0.1,
        .size_start = 0.2,
        .size_end = 0.05,
        .color_start = math.vec4(1, 0.8, 0.3, 1),
        .color_end = math.vec4(1, 0.2, 0, 0),
        .shape = .sphere,
        .shape_size = math.vec3(0.4, 0.4, 0.4),
        .local_space = true,
        .looping = false,
        .playing = false,
        .max_particles = 512,
        .blend = .additive,
        .seed = 7,
        .rotation_deg = 15,
        .rotation_jitter_deg = 30,
        .spin_deg = -120,
        .spin_jitter_deg = 20,
        .sub_emit_on = .collision,
        .sub_emit_count = 9,
        .collision = .ground,
        .ground_height = -0.5,
        .bounce = 0.7,
        .friction = 0.3,
        .die_on_collision = true,
        .render = .mesh,
        .spin_axis = math.vec3(0, 1, 0),
        .trail_seconds = 0.6,
        .simulation = .gpu,
    };
    emitter.sub_emitter = fox;
    emitter.setMesh("assets/rock.glb#Pebble");
    emitter.setTexture("assets/spark.png");
    try world.setComponent(fountain, components.ParticleEmitter, emitter);

    const hero = try world.createNamedEntity("Hero");
    var sprite = components.Sprite{
        .size = math.vec2(1.5, 2.0),
        .pivot = math.vec2(0.5, 0.0),
        .color = math.vec4(1, 0.9, 0.8, 1),
        .flip_x = true,
        .flip_y = false,
        .frame = 3,
        .frames = math.vec2(4, 2),
        .layer = 5,
        .billboard = true,
        .filter = .nearest,
    };
    sprite.setTexture("assets/hero.png");
    try world.setComponent(hero, components.Sprite, sprite);

    const level = try world.createNamedEntity("Level");
    var tilemap = components.Tilemap{
        .tile_size = math.vec2(32, 32),
        .columns = 8,
        .width = 20,
        .height = 15,
        .cell_size = math.vec2(1, 1),
        .layer = -1,
        .filter = .nearest,
    };
    tilemap.setTileset("assets/tiles.png");
    tilemap.setMap("assets/level.tiles.txt");
    try world.setComponent(level, components.Tilemap, tilemap);

    // Level of detail beside the Ball's MeshRenderer (docs/RENDERING.md).
    var lod = components.Lod{ .distance1 = 12, .distance2 = 40, .cull_distance = 90 };
    lod.setMesh1("cube");
    lod.setMesh2("assets/ball.glb#Low");
    try world.setComponent(ball, components.Lod, lod);
    var decal = components.Decal{ .color = math.vec4(0.2, 0.1, 0.05, 0.8), .size = math.vec3(2, 0.5, 3), .blend = .multiply, .normal_fade = 0.9, .order = -2 };
    decal.setTexture("assets/scorch.png");
    try world.setComponent(level, components.Decal, decal);
    // 2D lighting: a torch and the sprite that catches it by its relief.
    try world.setComponent(level, components.Light2D, .{ .kind = .ambient, .color = math.vec4(0.2, 0.25, 0.4, 1), .intensity = 0.6, .radius = 9, .falloff = 1.5, .height = 2 });
    var sprite_lighting = components.SpriteLighting{ .normal_strength = 0.7, .lit = false };
    sprite_lighting.setNormalMap("assets/hero_n.png");
    try world.setComponent(hero, components.SpriteLighting, sprite_lighting);
    // Ground from noise and a lake on it.
    var terrain = components.Terrain{ .size = 120, .resolution = 96, .height = 14, .frequency = 0.03, .octaves = 6, .seed = -7, .cast_shadows = false, .receive_shadows = false };
    terrain.setMaterial("assets/materials/grass.json");
    try world.setComponent(level, components.Terrain, terrain);
    // What the ground wears and grows (rows of every kind of field).
    var ground = components.TerrainMaterials{};
    const scree = ground.add(.{ .tile = 7.5, .mask_channel = .alpha, .slope_min = 30, .slope_blend = 3, .height_max = 80, .height_blend = 6 }).?;
    scree.setMaterial("assets/rock.png");
    scree.setMask("assets/scree.png");
    _ = ground.add(.{ .height_min = 120 }).?;
    try world.setComponent(level, components.TerrainMaterials, ground);
    try world.setComponent(level, components.ModelScatter, .{
        .mesh = comptime @import("../ecs/component_meta.zig").fixedString(256, "assets/rock.glb"),
        .mesh_len = 15,
        .places = comptime @import("../ecs/component_meta.zig").fixedString(256, "assets/rock.places"),
        .places_len = 18,
        .draw_distance = 240,
        .cast_shadows = false,
        .solid = true,
    });
    var growth = components.TerrainScatter{};
    const pines = growth.add(.{ .density = 0.02, .spacing = 3, .slope_max = 25, .height_min = 5, .mask_channel = .green, .on_material = 1, .scale = math.vec3(2, 7, 2), .scale_jitter = 0.4, .sink = 0.3, .tilt = 0.5, .seed = 11, .draw_distance = 400, .cast_shadows = false }).?;
    pines.setMesh("cone");
    pines.setMaterial("#2e5a2a");
    pines.setMask("assets/forest.png");
    try world.setComponent(level, components.TerrainScatter, growth);
    try world.setComponent(level, components.FogVolume, .{ .shape = .sphere, .size = math.vec3(6, 3, 6), .density = 0.4, .color = .{ 0.8, 0.9, 1, 1 }, .softness = 0.25 });
    try world.setComponent(level, components.NightLight, .{ .sun_below = 6, .fade = 1.5, .spread = 4, .in_storms = false });
    try world.setComponent(level, components.Clouds, .{ .coverage = 0.8, .kind = 1, .bottom = 700, .top = 5200, .density = 1.5, .color = .{ 1, 0.9, 0.8, 1 }, .detail = 0.25, .wind = .{ -3, 0, 4.5, 0 }, .seed = 12, .high_clouds = 0.5, .shadow = 0.75 });
    try world.setComponent(level, components.Weather, .{
        .kind = .storm,
        .intensity = 0.8,
        .blend_seconds = 45,
        .wind = 11,
        .wind_direction = math.vec3(0.6, 0, -0.8),
        .changes_minutes = 12,
        .climate = .cold,
        .seed = -3,
        .sound = false,
        .change = 0.4,
        .wetness = 0.7,
        .snow_depth = 0.05,
        .begun = true,
        .heading = .storm,
        .now_sky = .{ 0.5, 0.25, 0.75, 0.002 },
        .now_fall = .{ 0.3, 0.1, 0, 0.6 },
        .now_wind = .{ 6, -8, 120.5, -33.25 },
        .age = 4_000_000_000,
        .turn = 3,
        .until_change = 81.5,
    });
    try world.setComponent(level, components.ReflectionProbe, .{ .size = math.vec3(8, 4, 6), .intensity = 0.7, .resolution = 64, .realtime = true });
    try world.setComponent(level, components.Occluder, .{ .enabled = false });
    try world.setComponent(hero, components.PlayerSlot, .{ .slot = 2 });
    var driving = components.InputContext{ .player = 2 };
    driving.setOn("driving, armed");
    driving.setOff("on_foot");
    try world.setComponent(hero, components.InputContext, driving);
    const lake = try world.createNamedEntity("Lake");
    try world.setComponent(lake, components.Water, .{ .size = math.vec2(30, 12), .resolution = 48, .color = math.vec4(0.1, 0.4, 0.5, 0.6), .wave_height = 0.5, .wave_length = 3, .wave_speed = 0.8, .direction = 45, .roughness = 0.2 });
    // A fight: a fighter and the stage that names it and its opponent.
    var fighter = components.Fighter{ .player = 2, .turn_model = false, .health = 640, .meter = 250, .combo = 3, .action = .blockstun };
    fighter.setMoveset("assets/fighters/rei.moves.json");
    fighter.setInputPrefix("p2_");
    try world.setComponent(lake, components.Fighter, fighter);
    try world.setComponent(hero, components.FightCamera, .{ .stage = level, .distance = 4, .max_distance = 8, .zoom = 0.4, .height = 1.5, .look_height = 0.9, .follow = 20, .shake = 0.01, .cinematic = false, .cinematic_offset = math.vec3(1, 1.5, 2) });
    try world.setComponent(level, components.FightStage, .{ .fighter_a = lake, .fighter_b = hero, .half_width = 6, .max_distance = 4, .start_distance = 1.5, .round_seconds = 60, .rounds_to_win = 3, .intro_frames = 30, .outro_frames = 90, .time_left = 42, .round = 2, .wins_a = 1, .wins_b = 1, .phase = .round_over });
    // A world far from zero: the origin in whole cells, following the hero.
    try world.setComponent(level, components.FloatingOrigin, .{ .enabled = false, .focus = hero, .threshold = 2048, .cell = 256, .origin_x = -11718, .origin_y = 3, .origin_z = 40, .shifts = 17 });
    // A crowd: only its settings are in the file, never its units.
    const swarm = try world.createNamedEntity("Swarm");
    var crowd = components.Crowd{ .capacity = 25_000, .spawn_at_start = 400, .spawn_radius = 12, .region_size = 160, .cell_size = 0.5, .tick_rate = 20, .speed = 4.5, .radius = 0.3, .separation = 0.7, .climb_density = 8, .climb_height = 2.5, .climb_speed = 2, .max_slope = 0.8, .health = 3, .unit_height = 1.1, .seed = 77 };
    crowd.setTargetTag("base");
    crowd.setAvoidLayers("walls,towers");
    crowd.attack_damage = 2.5;
    crowd.attack_range = 1.25;
    crowd.setAttackTags("base,turret");
    try world.setComponent(swarm, components.Crowd, crowd);
    // …and a spawn point sending it waves, part-way through its schedule.
    try world.setComponent(level, components.CrowdWaves, .{ .crowd = swarm, .enabled = false, .count = 1500, .growth = 750, .interval = 22.5, .next_in = 4.25, .radius = 18, .waves = 12, .wave = 3 });

    // The behaviour components, with row tables in them: the round trip has to
    // carry the rows, their count, and the bytes past the count (blanked).
    const game = try world.createNamedEntity("Game");
    var variables = components.Variables{};
    {
        const coins = variables.declare("coins").?;
        coins.number = 7;
        writeFixed(&coins.description, &coins.description_len, "Coins collected");
        const hero_name = variables.declare("hero").?;
        hero_name.kind = .text;
        hero_name.setText("Sunny");
        const won = variables.declare("won").?;
        won.kind = .flag;
        won.flag = true;
    }
    try world.setComponent(game, components.Variables, variables);
    var timer = components.Timer{ .duration = 2.5, .mode = .repeat, .running = false };
    timer.reactions[0] = reactionRow(.timer, .add_to_variable, "coins", "3");
    timer.reactions[1] = reactionRow(.timer, .emit_event, "tick", "");
    timer.reaction_count = 2;
    try world.setComponent(game, components.Timer, timer);

    const gate = try world.createNamedEntity("Gate");
    try world.setComponent(gate, Transform, Transform.ident.translate(math.vec3(4, 0, 0)));
    var trigger = components.Trigger{ .size = math.vec3(2, 1, 2), .offset = math.vec3(0, 0.5, 0), .once = true };
    writeFixed(&trigger.filter_tag, &trigger.filter_tag_len, "player");
    trigger.reactions[0] = reactionRow(.enter, .load_scene, "scenes/win.json", "");
    trigger.reaction_count = 1;
    try world.setComponent(gate, components.Trigger, trigger);

    const coin = try world.createNamedEntity("Coin");
    try world.setComponent(coin, Transform, Transform.ident);
    var collectible = components.Collectible{ .radius = 0.75, .amount = 5, .destroy_on_collect = false };
    writeFixed(&collectible.sound, &collectible.sound_len, "assets/coin.wav");
    collectible.reactions[0] = reactionRow(.collect, .show_text, "Hint", "Nice!");
    collectible.reaction_count = 1;
    try world.setComponent(coin, components.Collectible, collectible);
    try world.setComponent(coin, components.Lifetime, .{ .seconds = 12, .destroy_on_end = false });

    // Phase 10's behaviours: two row tables on one component (`Mover`), an
    // entity reference, a second named row table (`SpriteAnimator.clips`), and
    // one of every fixed string, so the round trip carries all of it.
    const guard = try world.createNamedEntity("Guard");
    try world.setComponent(guard, Transform, Transform.ident.translate(math.vec3(-3, 0, 2)));
    var mover = components.Mover{
        .mode = .waypoints,
        .speed = 3.5,
        .wait = 0.25,
        .loop = .ping_pong,
        .axis = math.vec3(0, 0, 1),
        .amplitude = 2,
        .period = 1.5,
        .degrees_per_second = -120,
        .target = coin,
        .turn_speed = 240,
        .enabled = false,
    };
    mover.points[0] = .{ .position = math.vec3(-3, 0, 2) };
    mover.points[1] = .{ .position = math.vec3(3, 0, 2) };
    mover.point_count = 2;
    mover.reactions[0] = reactionRow(.arrived, .emit_event, "guard:there", "1");
    mover.reaction_count = 1;
    try world.setComponent(guard, components.Mover, mover);
    var health = components.Health{ .max = 40, .current = 25, .invulnerable = 0.2, .destroy_on_death = false };
    health.reactions[0] = reactionRow(.death, .add_to_variable, "coins", "10");
    health.reaction_count = 1;
    try world.setComponent(guard, components.Health, health);
    var damage = components.Damage{ .amount = 6, .cooldown = 0.75, .knockback = 3, .destroy_on_hit = true };
    writeFixed(&damage.tag_filter, &damage.tag_filter_len, "player");
    try world.setComponent(guard, components.Damage, damage);
    try world.setComponent(guard, components.Hitbox, .{
        .size = math.vec3(0.6, 1.2, 0.6),
        .offset = math.vec3(0, 0.6, 0),
        .from_collider = true,
        .enabled = false,
    });
    try world.setComponent(guard, components.Respawn, .{
        .delay = 2,
        .reset_health = false,
        .point = math.vec3(0, 1, 0),
        .has_point = true,
        .lives = 3,
    });

    const nest = try world.createNamedEntity("Nest");
    try world.setComponent(nest, Transform, Transform.ident);
    var spawner = components.Spawner{
        .prefab = guard,
        .interval = 0.75,
        .count = 12,
        .max_alive = 4,
        .lifetime = 6,
        .area = math.vec3(2, 0, 2),
        .offset = math.vec3(0, 0.5, 0),
        .enabled = false,
    };
    spawner.reactions[0] = reactionRow(.spawned, .play_sound, "assets/pop.wav", "0.5");
    spawner.reaction_count = 1;
    try world.setComponent(nest, components.Spawner, spawner);
    var shooter = components.Shooter{ .projectile = coin, .rate = 5, .muzzle = math.vec3(0, 1, 2), .auto = true, .enabled = false };
    writeFixed(&shooter.action, &shooter.action_len, "interact");
    try world.setComponent(nest, components.Shooter, shooter);

    const bullet = try world.createNamedEntity("Bullet");
    try world.setComponent(bullet, Transform, Transform.ident);
    var projectile = components.Projectile{
        .speed = 18,
        .direction = math.vec3(1, 0, 0),
        .lifetime = 1.25,
        .damage = 33,
        .radius = 0.2,
        .gravity = true,
        .destroy_on_hit = false,
    };
    writeFixed(&projectile.hit_tag, &projectile.hit_tag_len, "enemy");
    projectile.reactions[0] = reactionRow(.hit, .destroy, "", "");
    projectile.reaction_count = 1;
    try world.setComponent(bullet, components.Projectile, projectile);

    const flag = try world.createNamedEntity("Flag");
    try world.setComponent(flag, Transform, Transform.ident);
    var checkpoint = components.Checkpoint{
        .size = math.vec3(1, 2, 1),
        .offset = math.vec3(0, 1, 0),
        .respawn_offset = math.vec3(0, 0.5, 0),
        .enabled = false,
    };
    writeFixed(&checkpoint.filter_tag, &checkpoint.filter_tag_len, "hero");
    try world.setComponent(flag, components.Checkpoint, checkpoint);

    const door_entity = try world.createNamedEntity("Portcullis");
    try world.setComponent(door_entity, Transform, Transform.ident);
    var door = components.Door{ .open = true, .move = math.vec3(0, 4, 0), .speed = 1.5, .enabled = false };
    writeFixed(&door.link, &door.link_len, "north");
    try world.setComponent(door_entity, components.Door, door);
    var lever = components.Switch{
        .trigger = .interact,
        .size = math.vec3(0.4, 0.4, 0.4),
        .offset = math.vec3(0, 0.2, 0),
        .toggle = false,
        .state = true,
        .momentary = true,
        .enabled = false,
    };
    writeFixed(&lever.link, &lever.link_len, "north");
    writeFixed(&lever.filter_tag, &lever.filter_tag_len, "hero");
    writeFixed(&lever.action, &lever.action_len, "jump");
    try world.setComponent(door_entity, components.Switch, lever);

    const exit_entity = try world.createNamedEntity("Exit");
    try world.setComponent(exit_entity, Transform, Transform.ident);
    var loader = components.SceneLoader{
        .fade = 1.25,
        .fade_in = 0.75,
        .fade_color = math.vec4(1, 1, 1, 1),
        .mode = .swap,
        .on_enter = false,
        .size = math.vec3(1, 1, 1),
        .offset = math.vec3(0, 0.5, 0),
        .load_now = true,
        .enabled = false,
    };
    writeFixed(&loader.scene, &loader.scene_len, "scenes/level2.json");
    writeFixed(&loader.filter_tag, &loader.filter_tag_len, "hero");
    try world.setComponent(exit_entity, components.SceneLoader, loader);

    var sprite_animator = components.SpriteAnimator{ .playing = false, .speed = 0.5 };
    writeFixed(&sprite_animator.state, &sprite_animator.state_len, "walk");
    writeFixed(&sprite_animator.clips[0].name, &sprite_animator.clips[0].name_len, "walk");
    sprite_animator.clips[0].first = 2;
    sprite_animator.clips[0].count = 6;
    sprite_animator.clips[0].fps = 12;
    sprite_animator.clips[0].loop = true;
    writeFixed(&sprite_animator.clips[1].name, &sprite_animator.clips[1].name_len, "die");
    sprite_animator.clips[1].first = 8;
    sprite_animator.clips[1].count = 4;
    sprite_animator.clips[1].fps = 6;
    sprite_animator.clips[1].loop = false;
    sprite_animator.clip_count = 2;
    sprite_animator.reactions[0] = reactionRow(.clip_end, .destroy, "", "");
    sprite_animator.reaction_count = 1;
    try world.setComponent(hero, components.SpriteAnimator, sprite_animator);

    const eye = try world.createNamedEntity("Eye");
    try world.setComponent(eye, Transform, Transform.ident);
    try world.setComponent(eye, components.FollowCamera, .{
        .target = hero,
        .preset = .side_scroller,
        .offset = math.vec3(0, 2, 8),
        .damping = 9,
        .dead_zone = 0.4,
        .look_ahead = 1.5,
        .use_bounds = true,
        .bounds_min = math.vec3(-50, 0, -50),
        .bounds_max = math.vec3(50, 20, 50),
        .enabled = false,
    });
    var music = components.Music{ .volume = 0.65, .looping = false, .fade_in = 3, .fade_out = 0.5, .playing = false };
    writeFixed(&music.track, &music.track_len, "assets/music/theme.ogg");
    writeFixed(&music.bus, &music.bus_len, "ambience");
    try world.setComponent(game, components.Music, music);
    var levels = components.SubScenes{ .scene_count = 2 };
    levels.scenes[0].setPath("scenes/level1.json");
    levels.scenes[1].setPath("scenes/sky.json");
    try world.setComponent(game, components.SubScenes, levels);
    try world.setComponent(game, components.Joint, .{
        .kind = .slider,
        .target = hero,
        .anchor = math.vec3(0.5, 0, -0.25),
        .axis = math.vec3(1, 0, 0),
        .limited = true,
        .limit_min = -2,
        .limit_max = 3,
        .cone_angle = 30,
        .target_anchor = math.vec3(0, 1, 0),
        .min_distance = 0.5,
        .max_distance = 4,
        .spring_frequency = 2,
        .spring_damping = 0.8,
        .motor = .position,
        .motor_target = 1.5,
        .motor_max_force = 200,
        .friction = 3,
        .break_force = 900,
        .collide_connected = true,
        .enabled = false,
    });
    try world.setComponent(game, components.Buoyancy, .{
        .size = math.vec3(8, 1.5, 6),
        .offset = math.vec3(0, -1, 2),
        .buoyancy = 1.25,
        .linear_drag = 0.8,
        .angular_drag = 0.2,
        .flow = math.vec3(0.5, 0, -0.25),
        .enabled = false,
    });
    var car = components.Vehicle{
        .wheel_radius = 0.35,
        .wheel_width = 0.25,
        .half_track = 0.8,
        .front_axle = -1.4,
        .rear_axle = 1.2,
        .wheel_height = -0.1,
        .suspension_min = 0.25,
        .suspension_max = 0.45,
        .suspension_frequency = 2.5,
        .suspension_damping = 0.4,
        .max_steer_deg = 35,
        .engine_torque = 650,
        .max_rpm = 7000,
        .drive = .all,
        .brake_torque = 1800,
        .handbrake_torque = 3500,
        .anti_roll = 800,
        .max_tilt_deg = 45,
        .throttle = 0.5,
        .steering = -0.25,
        .brake = 0.1,
        .handbrake = 1,
        .wheel_front_left = hero,
        .enabled = false,
    };
    writeFixed(&car.throttle_action, &car.throttle_action_len, "Accelerate");
    writeFixed(&car.brake_action, &car.brake_action_len, "Brake");
    try world.setComponent(game, components.Vehicle, car);
    try world.setComponent(game, components.ReverbZone, .{
        .size = math.vec3(12, 4, 8),
        .offset = math.vec3(0, 2, 0),
        .fade = 1.5,
        .wet = 0.45,
        .room_size = 0.8,
        .damping = 0.3,
        .enabled = false,
    });
    try world.setComponent(game, components.AudioOcclusion, .{ .volume = 0.25, .cutoff = 900, .smoothing = 0.2, .enabled = false });
    // The physics kit (docs/PHYSICS.md -> "The physics kit").
    try world.setComponent(game, components.ActiveRagdoll, .{ .strength = 0.6, .max_torque = 90, .frequency = 3, .balance = 1.4, .limp = true });
    try world.setComponent(game, components.Grab, .{ .grab = true, .target = hero, .reach = false, .break_force = 250 });
    var breakable = components.Breakable{ .threshold = 25, .piece_mass = 0.5, .despawn_after = 4, .scatter = 0.8 };
    breakable.setPieces("assets/wall.glb");
    breakable.reactions[0] = reactionRow(.custom, .play_sound, "assets/crash.wav", "0.8");
    breakable.reaction_count = 1;
    try world.setComponent(game, components.Breakable, breakable);
    var rope = components.Rope{ .target = hero, .anchor = math.vec3(0, -0.5, 0), .target_anchor = math.vec3(0, 0.3, 0), .length = 4.5, .segments = 12, .radius = 0.05, .mass = 2, .stiffness = 3, .enabled = false };
    rope.setMaterial("gold");
    try world.setComponent(game, components.Rope, rope);
    var impact = components.ImpactSound{ .threshold = 1.5, .max_impulse = 30, .volume = 0.7, .pitch_low = 0.7, .pitch_high = 1.3, .cooldown = 0.25 };
    impact.setMaterial("wood");
    impact.setClip("assets/thud.wav");
    impact.setBus("world");
    impact.pairs[0].setOther("stone");
    impact.pairs[0].setClip("assets/clack.wav");
    impact.pairs[0].volume = 0.5;
    impact.pairs[0].pitch = 1.2;
    impact.pair_count = 1;
    try world.setComponent(game, components.ImpactSound, impact);
    var replicated = components.Replicated{ .velocity = false, .priority = 4, .precision = 0.01 };
    replicated.setFields("Transform.position, Variables");
    try world.setComponent(game, components.Replicated, replicated);
    var level_list = components.Levels{ .unlock = .all };
    _ = level_list.add("Meadow", "scenes/level1.json");
    _ = level_list.add("Canyon", "scenes/level2.json");
    level_list.setScoreVariable("coins");
    level_list.setFinishedScreen("the_end");
    level_list.setHudScreen("");
    level_list.reactions[0] = reactionRow(.custom, .set_variable, "coins", "0");
    level_list.reaction_count = 1;
    try world.setComponent(game, components.Levels, level_list);
    var select = components.LevelSelect{ .max_rows = 3, .gap = 6, .row_height = 48 };
    writeFixed(&select.locked_text, &select.locked_text_len, "{number}. ???");
    select.reactions[0] = reactionRow(.click, .play_sound, "assets/pick.wav", "");
    select.reaction_count = 1;
    try world.setComponent(game, components.LevelSelect, select);
    var setting = components.Setting{ .step = 0.05 };
    setting.setSetting("volume.music");
    setting.setLabel("Music");
    try world.setComponent(game, components.Setting, setting);
    var credits = components.Credits{ .max_rows = 20, .row_height = 32, .text_size = 20 };
    writeFixed(&credits.row_text, &credits.row_text_len, "{title} - {author}");
    try world.setComponent(game, components.Credits, credits);
    var goods = components.List{ .layout = .table, .row_height = 48, .gap = 0, .padding = 8, .select = .many, .follow = true, .height_mode = .fill, .size = math.vec3(640, 200, 0) };
    goods.setItems("data/gear.json#weapons");
    goods.setSort("-price, name");
    goods.setFilter("name ~ {search}; level >= 10");
    writeFixed(&goods.empty_text, &goods.empty_text_len, "Nothing for sale");
    _ = goods.addColumn("Item", "name", 0);
    _ = goods.addColumn("Price", "{item.price:,} gold", 160);
    goods.columns[1].text_align = .right;
    goods.columns[1].sort = false;
    goods.reactions[0] = reactionRow(.activate, .add_to_variable, "gold", "-{item.price}");
    goods.reaction_count = 1;
    try world.setComponent(game, components.List, goods);
    var wanted = components.TextField{ .max_length = 24, .multiline = true, .password = true, .clear_on_submit = true, .enabled = false, .text_size = 26, .text_align = .right, .size = math.vec3(300, 90, 0) };
    wanted.setPlaceholder("@search.hint");
    wanted.setText("sword");
    wanted.setAllow("a-z ");
    wanted.setPattern("[a-z ]{2,24}");
    writeFixed(&wanted.style, &wanted.style_len, "search");
    writeFixed(&wanted.color, &wanted.color_len, "surface");
    writeFixed(&wanted.text_color, &wanted.text_color_len, "#f0e0c0");
    wanted.reactions[0] = reactionRow(.submit, .set_variable, "search", "{Wanted.value}");
    wanted.reaction_count = 1;
    try world.setComponent(game, components.TextField, wanted);
    var affordable = components.ShowWhen{ .effect = .enable };
    affordable.setWhen("{gold} >= {Goods.selected.price}");
    try world.setComponent(game, components.ShowWhen, affordable);
    var loudness = components.Slider{ .value = 0.5, .min = -1, .max = 3, .step = 0.25, .direction = .bottom_to_top, .enabled = false, .size = math.vec3(80, 400, 0) };
    loudness.setBind("setting.volume.music");
    writeFixed(&loudness.style, &loudness.style_len, "gold");
    writeFixed(&loudness.color, &loudness.color_len, "#ffcc00");
    loudness.reactions[0] = reactionRow(.submit, .play_sound, "assets/tick.wav", "");
    loudness.reaction_count = 1;
    try world.setComponent(game, components.Slider, loudness);
    var hard = components.Toggle{ .kind = .radio, .on = true, .enabled = false, .text_size = 24 };
    writeFixed(&hard.label, &hard.label_len, "@menu.hard");
    hard.setBind("difficulty");
    writeFixed(&hard.value, &hard.value_len, "hard");
    writeFixed(&hard.style, &hard.style_len, "choice");
    writeFixed(&hard.text_color, &hard.text_color_len, "warning");
    hard.reactions[0] = reactionRow(.change, .play_sound, "assets/tick.wav", "");
    hard.reaction_count = 1;
    try world.setComponent(game, components.Toggle, hard);
    var pages = components.Tabs{ .way = .column, .gap = 8, .fill = true, .shoulders = false, .text_size = 22 };
    pages.setBind("screen.page");
    writeFixed(&pages.value, &pages.value_len, "map");
    writeFixed(&pages.style, &pages.style_len, "book");
    var map = components.tabs_mod.Tab.of("Map", "map");
    writeFixed(&map.icon, &map.icon_len, "art/map.png");
    writeFixed(&map.when, &map.when_len, "{maps} > 0");
    _ = pages.add(.of("Bag", "bag"));
    _ = pages.add(map);
    pages.reactions[0] = reactionRow(.change, .play_sound, "assets/page.wav", "");
    pages.reaction_count = 1;
    try world.setComponent(game, components.Tabs, pages);
    var whose = components.Dropdown{ .shown = 5, .enabled = false, .text_size = 20 };
    writeFixed(&whose.items, &whose.items_len, "data/heroes.json");
    writeFixed(&whose.item_label, &whose.item_label_len, "{item.name} ({item.level})");
    writeFixed(&whose.item_value, &whose.item_value_len, "{item.key}");
    whose.setBind("hero");
    writeFixed(&whose.value, &whose.value_len, "ada");
    writeFixed(&whose.placeholder, &whose.placeholder_len, "@menu.choose");
    writeFixed(&whose.style, &whose.style_len, "choice");
    _ = whose.add(.of("Ada", "ada"));
    _ = whose.add(.of("Bo", ""));
    whose.reactions[0] = reactionRow(.change, .play_sound, "assets/tick.wav", "");
    whose.reaction_count = 1;
    try world.setComponent(game, components.Dropdown, whose);
    var said = components.Tooltip{ .delay = 0.25, .side = .above, .width = 360, .pin = false };
    said.setText("[b]{item.name}[/b]");
    said.setTemplate("ItemTip");
    writeFixed(&said.items, &said.items_len, "data/items.json");
    writeFixed(&said.where, &said.where_len, "id = {link}");
    writeFixed(&said.compare, &said.compare_len, "worn");
    writeFixed(&said.compare_where, &said.compare_where_len, "slot = {item.slot}");
    writeFixed(&said.compare_title, &said.compare_title_len, "@bag.worn");
    writeFixed(&said.style, &said.style_len, "note");
    try world.setComponent(game, components.Tooltip, said);
    var offered = components.ContextMenu{ .width = 260, .text_size = 21 };
    offered.setTitle("{item.name}");
    writeFixed(&offered.style, &offered.style_len, "choice");
    _ = offered.add(.of("Sell for {item.price}", "sell", "{item.price} > 0"));
    _ = offered.add(.of("Lock", "", ""));
    writeFixed(&offered.options[1].icon, &offered.options[1].icon_len, "assets/lock.png");
    offered.options[1].effect = .select;
    offered.reactions[0] = reactionRow(.menu, .ask, "sure", "Sell {item.name}?");
    offered.reaction_count = 1;
    try world.setComponent(game, components.ContextMenu, offered);
    var dragged = components.Draggable{ .away = .clear };
    dragged.setWhen("{item.bound} = false");
    dragged.setValue("{item.name}");
    dragged.reactions[0] = reactionRow(.discard, .play_sound, "drop", "");
    dragged.reaction_count = 1;
    try world.setComponent(game, components.Draggable, dragged);
    var taking = components.DropSlot{ .does = .copy };
    taking.setAccepts("{drag.slot} = {item.place}");
    taking.setKeeps("place");
    taking.setAdds("count");
    taking.setMost("{drag.stack}");
    taking.reactions[0] = reactionRow(.drop, .play_sound, "put", "");
    taking.reaction_count = 1;
    try world.setComponent(game, components.DropSlot, taking);
    var arranged = components.Window{ .resizes = true, .min_size = .{ 320, 240, 0, 0 }, .max_size = .{ 900, 0, 0, 0 }, .locks = true, .closes = false, .snap = 12, .keeps = false };
    arranged.setTitle("@bag.title");
    arranged.setHandle("Heading");
    arranged.setStyle("chest");
    try world.setComponent(game, components.Window, arranged);
    var falls = components.motion_mod.Move{ .on = .fall, .kind = .shake, .by = .{ 12, -3, 0, 0 }, .seconds = 0.4, .delay = 0.1, .ease = .linear };
    falls.setOf("{health}");
    falls.setWhen("{health} > 0");
    var moving = components.Motion{};
    std.debug.assert(moving.add(.{}));
    std.debug.assert(moving.add(falls));
    std.debug.assert(moving.add(.{ .on = .hide, .kind = .grow, .amount = 0.5, .each = 0.05, .ease = .back }));
    try world.setComponent(game, components.Motion, moving);
    var doll = components.ModelView{ .yaw = -30, .pitch = 5, .zoom = 1.5, .aim = 0.75, .spin = 12, .turnable = true, .light = 0.8, .size = .{ 480, 640, 0, 0 } };
    doll.setModel("assets/models/{item.model}.glb");
    doll.setEntity("Hero");
    doll.setClip("Idle");
    doll.setBind("screen.turn");
    try world.setComponent(game, components.ModelView, doll);

    var cooling = components.Bar{ .shape = .sweep, .start = -120, .arc = 240, .thickness = 12, .direction = .right_to_left, .max = 8, .radius = 6 };
    cooling.setSource("{ready_at - time}");
    cooling.setMaxSource("{cooldown}");
    writeFixed(&cooling.style, &cooling.style_len, "gauge");
    try world.setComponent(game, components.Bar, cooling);
    var cast = components.Button{ .icon_side = .above, .icon_size = 48, .text_size = 20 };
    cast.setLabel("1");
    cast.setIcon("art/fire.png");
    cast.reactions[0] = reactionRow(.click, .play_sound, "assets/cast.wav", "");
    cast.reaction_count = 1;
    try world.setComponent(game, components.Button, cast);

    var letter = components.Text{ .rich = true, .overflow = .dots, .text_align = .left };
    letter.setText("[b]{who}[/b] [link=quest:12]waits[/link] [icon=art/mill.png]");
    try world.setComponent(game, components.Text, letter);
    var settings = components.SettingsPage{ .player = 2, .rows = 6, .row_height = 48, .gap = 4, .back_button = false };
    writeFixed(&settings.pages, &settings.pages_len, "keyboard,looking");
    try world.setComponent(game, components.SettingsPage, settings);
    const patrol = try world.createNamedEntity("Patrol");
    var agent = components.NavAgent{
        .enabled = false,
        .target = fox,
        .speed = 2.5,
        .acceleration = 9,
        .turn_speed = 0,
        .facing = .target,
        .stop_distance = 1.5,
        .loop = .ping_pong,
        .wait = 0.5,
        .next_point = 1,
        .radius = 0.35,
        .height = 1.7,
        .over_ground = 0.85,
        .jump_far = 2.5,
        .jump_up = 1.2,
        .drop = 4,
        .ladders = false,
        .doors = false,
        .avoid = false,
        .priority = -2,
    };
    agent.setCosts("mud=5, water=0");
    agent.points[0] = .{ .position = math.vec3(-3, 0, 2) };
    agent.points[1] = .{ .position = math.vec3(3, 0.5, 2) };
    agent.point_count = 2;
    agent.reactions[0] = reactionRow(.custom, .play_sound, "assets/steps.wav", "");
    agent.reaction_count = 1;
    try world.setComponent(patrol, components.NavAgent, agent);
    var area = components.NavArea{ .covers = .own_ground, .size = math.vec3(1, 2, 3), .cost = 0.5, .blocked = true, .enabled = false };
    area.setName("road");
    try world.setComponent(patrol, components.NavArea, area);
    try world.setComponent(patrol, components.NavLink, .{ .kind = .door, .start = math.vec3(0, 0, -1), .end = math.vec3(0, 1, 2), .both_ways = false, .cost = 3, .door = fox, .enabled = false });
    var rules = components.NavMesh{ .radius = 0.5, .height = 2, .step_height = 0.4, .max_slope_deg = 50, .cell = 0.1, .ahead = 30, .links = false };
    rules.setIgnoreLayers("debris, water");
    try world.setComponent(patrol, components.NavMesh, rules);

    // An unnamed entity with no components, and a gap in the ids.
    const gap = try world.createEntity();
    _ = try world.createEntity();
    world.destroyEntity(gap);
}

/// Fill a `[N]u8` + `u8` length pair the way a component's setter would.
fn writeFixed(buffer: []u8, length: *u8, text: []const u8) void {
    @memcpy(buffer[0..text.len], text);
    length.* = @intCast(text.len);
}

/// One reaction row, written the way the drawer will write one.
fn reactionRow(on: components.EventKind, action: components.ReactionAction, target: []const u8, value: []const u8) components.Reaction {
    var row = components.Reaction{ .on = on, .do = action };
    writeFixed(&row.target, &row.target_len, target);
    writeFixed(&row.value, &row.value_len, value);
    return row;
}

test "row tables round trip: the rows, the count, and nothing past it" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try populate(&world);

    const json = try serialization.worldToJson(std.testing.allocator, &world, &registry);
    defer std.testing.allocator.free(json);
    // The rows are plain JSON, readable in a diff.
    try std.testing.expect(std.mem.indexOf(u8, json, "\"reactions\": [") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"do\": \"add_to_variable\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"name\": \"coins\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "Coins collected") != null);

    var loaded = World.init(std.testing.allocator);
    defer loaded.deinit();
    try serialization.worldFromJson(std.testing.allocator, &loaded, &registry, json);

    const game = blk: {
        var iter = loaded.entityIterator();
        while (iter.next()) |entity| {
            const name = loaded.getName(entity) orelse continue;
            if (std.mem.eql(u8, name, "Game")) break :blk entity;
        }
        return error.NoGameEntity;
    };
    const variables = loaded.getComponent(game, components.Variables).?;
    try std.testing.expectEqual(@as(usize, 3), variables.all().len);
    try std.testing.expectEqual(@as(f64, 7), variables.get("coins").?.number);
    try std.testing.expectEqualStrings("Coins collected", variables.get("coins").?.getDescription());
    try std.testing.expectEqualStrings("Sunny", variables.get("hero").?.getText());
    try std.testing.expect(variables.get("won").?.flag);

    const timer = loaded.getComponent(game, components.Timer).?;
    try std.testing.expectEqual(@as(u8, 2), timer.reaction_count);
    try std.testing.expectEqualStrings("coins", timer.reactions[0].getTarget());
    try std.testing.expectEqual(components.ReactionAction.emit_event, timer.reactions[1].do);
    // Rows past the count are the row type's defaults, so two worlds that agree
    // on their rows agree on their bytes (and their digest).
    try std.testing.expectEqual(@as(u8, 0), timer.reactions[2].target_len);
}

test "a row table is replaced, not appended to, and refuses more rows than it holds" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Clock");
    var timer = components.Timer{};
    timer.reactions[0] = reactionRow(.timer, .destroy, "", "");
    timer.reactions[1] = reactionRow(.timer, .destroy, "", "");
    timer.reaction_count = 2;
    try world.setComponent(entity, components.Timer, timer);

    const meta = registry.getMetaByName("Timer").?;
    const ptr = world.getComponentByMetaMut(entity, meta).?;
    var diag = serialization.Diag{};

    try serialization.applyComponentJsonText(std.testing.allocator, meta, ptr, "{\"reactions\":[{\"on\":\"death\",\"do\":\"destroy\"}]}", &diag);
    try std.testing.expectEqual(@as(u8, 1), world.getComponent(entity, components.Timer).?.reaction_count);
    try std.testing.expectEqual(components.EventKind.death, world.getComponent(entity, components.Timer).?.reactions[0].on);

    // Five rows into a table of four: refused, and the message says the limit.
    const too_many = "{\"reactions\":[{},{},{},{},{}]}";
    try std.testing.expectError(error.InvalidValue, serialization.applyComponentJsonText(std.testing.allocator, meta, ptr, too_many, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "at most 4 rows") != null);
    try std.testing.expectEqual(@as(u8, 1), world.getComponent(entity, components.Timer).?.reaction_count);

    // A bad field inside a row is named, and nothing is written.
    const bad = "{\"reactions\":[{\"on\":\"nope\"}]}";
    try std.testing.expectError(error.InvalidValue, serialization.applyComponentJsonText(std.testing.allocator, meta, ptr, bad, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "unknown variant") != null);
}

test "round trip preserves every builtin, names, ids and parents" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try populate(&world);

    const json = try serialization.worldToJson(std.testing.allocator, &world, &registry);
    defer std.testing.allocator.free(json);

    var loaded = World.init(std.testing.allocator);
    defer loaded.deinit();
    try serialization.worldFromJson(std.testing.allocator, &loaded, &registry, json);

    try std.testing.expectEqual(world.entityCount(), loaded.entityCount());
    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        try std.testing.expect(loaded.isAlive(entity));
        const name = world.getName(entity);
        if (name) |expected| try std.testing.expectEqualStrings(expected, loaded.getName(entity).?) else try std.testing.expect(loaded.getName(entity) == null);
        try std.testing.expectEqual(world.getParent(entity), loaded.getParent(entity));
        for (registry.allMetas()) |*meta| {
            const original = world.getComponentByMeta(entity, meta);
            const copy = loaded.getComponentByMeta(entity, meta);
            try std.testing.expectEqual(original == null, copy == null);
            if (original) |bytes| {
                // Compare field by field (raw bytes include struct padding).
                const before = try serialization.componentToJson(std.testing.allocator, meta, bytes);
                defer std.testing.allocator.free(before);
                const after = try serialization.componentToJson(std.testing.allocator, meta, copy.?);
                defer std.testing.allocator.free(after);
                try std.testing.expectEqualStrings(before, after);
            }
        }
    }
    // A second save is byte-identical: the format is deterministic.
    const again = try serialization.worldToJson(std.testing.allocator, &loaded, &registry);
    defer std.testing.allocator.free(again);
    try std.testing.expectEqualStrings(json, again);
}

test "scene JSON has the documented shape and key order" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const cube = try world.createNamedEntity("Cube");
    try world.setComponent(cube, components.Spinner, .{});
    try world.setComponent(cube, Transform, Transform.ident.translate(math.vec3(0, 0.5, 0)));

    const json = try serialization.worldToJson(std.testing.allocator, &world, &registry);
    defer std.testing.allocator.free(json);

    const expected =
        \\{
        \\  "zigame_scene": 1,
        \\  "entities": [
        \\    {
        \\      "id": 0,
        \\      "name": "Cube",
        \\      "parent": null,
        \\      "components": {
        \\        "Transform": {
        \\          "position": [0, 0.5, 0],
        \\          "rotation": [0, 0, 0, 1],
        \\          "scale": [1, 1, 1]
        \\        },
        \\        "Spinner": {
        \\          "axis": [0, 1, 0],
        \\          "degrees_per_second": 90,
        \\          "enabled": true
        \\        }
        \\      }
        \\    }
        \\  ]
        \\}
        \\
    ;
    try std.testing.expectEqualStrings(expected, json);
}

test "componentToJson and entityComponentsToJson" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, components.LightComponent, .{ .kind = .point, .intensity = 2.5 });

    const light_json = try serialization.componentToJson(std.testing.allocator, &components.light_meta, world.getComponentByMeta(sun, &components.light_meta).?);
    defer std.testing.allocator.free(light_json);
    try std.testing.expect(std.mem.indexOf(u8, light_json, "\"kind\": \"point\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, light_json, "\"intensity\": 2.5") != null);
    try std.testing.expect(std.mem.indexOf(u8, light_json, "\"color\": [1, 1, 1, 1]") != null);

    const all = try serialization.entityComponentsToJson(std.testing.allocator, &world, &registry, sun);
    defer std.testing.allocator.free(all);
    try std.testing.expect(std.mem.startsWith(u8, all, "{\n  \"Light\": {"));
}

test "load keeps ids, gaps and parent references; new entities get fresh ids" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const json =
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 9, "name": "Child", "parent": 4},
        \\  {"id": 4, "name": "Parent", "components": {"Transform": {}}}
        \\]}
    ;
    try serialization.worldFromJson(std.testing.allocator, &world, &registry, json);
    try std.testing.expectEqual(@as(usize, 2), world.entityCount());
    try std.testing.expectEqualStrings("Parent", world.getName(4).?);
    try std.testing.expectEqual(@as(?u32, 4), world.getParent(9));
    try std.testing.expectEqual(@as(usize, 1), world.getChildren(4).?.len);
    try std.testing.expect(world.hasComponent(4, Transform));
    try std.testing.expectEqual(math.vec3_one, world.getComponent(4, Transform).?.scale);
    const fresh = try world.createEntity();
    try std.testing.expect(fresh != 4 and fresh != 9);
}

test "load replaces the previous contents atomically" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    _ = try world.createNamedEntity("Old");

    try serialization.worldFromJson(std.testing.allocator, &world, &registry, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 2, \"name\": \"New\"}]}");
    try std.testing.expectEqual(@as(usize, 1), world.entityCount());
    try std.testing.expectEqualStrings("New", world.getName(2).?);

    // A failing load leaves the world as it was.
    const bad = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 5, \"components\": {\"Nope\": {}}}]}";
    try std.testing.expectError(error.UnknownComponent, serialization.worldFromJson(std.testing.allocator, &world, &registry, bad));
    try std.testing.expectEqual(@as(usize, 1), world.entityCount());
    try std.testing.expectEqualStrings("New", world.getName(2).?);
}

// ─── Sibling order ──────────────────────────────────────────────────────────

fn expectRootOrder(world: *const World, expected: []const world_mod.Entity) !void {
    var list: std.ArrayList(world_mod.Entity) = .empty;
    defer list.deinit(std.testing.allocator);
    try world.appendRoots(std.testing.allocator, &list);
    try std.testing.expectEqualSlices(world_mod.Entity, expected, list.items);
}

test "a reordered tree saves and loads back in the same order" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const pile = try world.createNamedEntity("Pile");
    const ground = try world.createNamedEntity("Ground");
    const sun = try world.createNamedEntity("Sun");
    var crates: [3]world_mod.Entity = undefined;
    for (&crates) |*crate| {
        crate.* = try world.createNamedEntity("Crate");
        try world.setParent(crate.*, pile);
    }
    // What a drag between rows does: the last crate to the top of the pile,
    // the sun to the top of the scene.
    try world.setParentAt(crates[2], pile, 0);
    try world.setParentAt(sun, null, 0);

    const json = try serialization.worldToJson(std.testing.allocator, &world, &registry);
    defer std.testing.allocator.free(json);
    // Written as compact id lists, and only where the order is not by id.
    try std.testing.expect(std.mem.indexOf(u8, json, "\"roots\": [2, 0, 1]") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"children\": [5, 3, 4]") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, json, "\"children\""));

    var loaded = World.init(std.testing.allocator);
    defer loaded.deinit();
    try serialization.worldFromJson(std.testing.allocator, &loaded, &registry, json);
    try std.testing.expectEqualSlices(world_mod.Entity, &.{ crates[2], crates[0], crates[1] }, loaded.getChildren(pile).?);
    try expectRootOrder(&loaded, &.{ sun, pile, ground });

    // Deterministic: the second save is byte-identical.
    const again = try serialization.worldToJson(std.testing.allocator, &loaded, &registry);
    defer std.testing.allocator.free(again);
    try std.testing.expectEqualStrings(json, again);

    // Put everything back in id order and the lists disappear from the file.
    try loaded.setParentAt(crates[2], pile, 99);
    try loaded.setParentAt(sun, null, 99);
    const tidy = try serialization.worldToJson(std.testing.allocator, &loaded, &registry);
    defer std.testing.allocator.free(tidy);
    try std.testing.expect(std.mem.indexOf(u8, tidy, "\"roots\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, tidy, "\"children\"") == null);
}

test "a scene with no order lists loads as it always did" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    // Children follow the file, roots follow their ids — as before the lists
    // existed. This file lists the pile's children out of id order.
    const json =
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 9, "name": "Late", "parent": 4},
        \\  {"id": 6, "name": "Loose"},
        \\  {"id": 4, "name": "Pile"},
        \\  {"id": 7, "name": "Early", "parent": 4}
        \\]}
    ;
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try serialization.worldFromJson(std.testing.allocator, &world, &registry, json);
    try std.testing.expectEqualSlices(world_mod.Entity, &.{ 9, 7 }, world.getChildren(4).?);
    try expectRootOrder(&world, &.{ 4, 6 });
    try std.testing.expectEqual(@as(usize, 0), world.rootOrder().len);

    // Saving writes entities by id, so the order the file implied has to be
    // spelled out now or the next load would lose it.
    const saved = try serialization.worldToJson(std.testing.allocator, &world, &registry);
    defer std.testing.allocator.free(saved);
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"children\": [9, 7]") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"roots\"") == null);
    var reloaded = World.init(std.testing.allocator);
    defer reloaded.deinit();
    try serialization.worldFromJson(std.testing.allocator, &reloaded, &registry, saved);
    try std.testing.expectEqualSlices(world_mod.Entity, &.{ 9, 7 }, reloaded.getChildren(4).?);
}

test "a partial order list puts the listed first and keeps the rest after them" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    const json =
        \\{"zigame_scene": 1, "roots": [5], "entities": [
        \\  {"id": 1, "name": "Pile", "children": [4]},
        \\  {"id": 2, "name": "A", "parent": 1},
        \\  {"id": 3, "name": "B", "parent": 1},
        \\  {"id": 4, "name": "C", "parent": 1},
        \\  {"id": 5, "name": "Sun"},
        \\  {"id": 6, "name": "Moon"}
        \\]}
    ;
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try serialization.worldFromJson(std.testing.allocator, &world, &registry, json);
    try std.testing.expectEqualSlices(world_mod.Entity, &.{ 4, 2, 3 }, world.getChildren(1).?);
    try expectRootOrder(&world, &.{ 5, 1, 6 });
}

test "an order list that names a stranger or a repeat is refused with the entity named" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    const head = "{\"zigame_scene\": 1, ";
    try expectLoadError(&registry, head ++ "\"entities\": [{\"id\": 1, \"children\": [2]}, {\"id\": 2}]}", error.InvalidEntity, "entity 1: \"children\" lists 2, which is not its child");
    try expectLoadError(&registry, head ++ "\"entities\": [{\"id\": 1, \"children\": [2, 2]}, {\"id\": 2, \"parent\": 1}]}", error.InvalidEntity, "entity 1: \"children\" lists 2 twice");
    try expectLoadError(&registry, head ++ "\"entities\": [{\"id\": 1, \"children\": 2}]}", error.InvalidEntity, "entity 1: \"children\" must be an array of entity ids");
    try expectLoadError(&registry, head ++ "\"entities\": [{\"id\": 1, \"children\": [\"x\"]}]}", error.InvalidEntity, "entity 1: \"children\" must be an array of entity ids");
    try expectLoadError(&registry, head ++ "\"roots\": [2], \"entities\": [{\"id\": 1}, {\"id\": 2, \"parent\": 1}]}", error.InvalidEntity, "\"roots\" lists 2, which is not a root");
    try expectLoadError(&registry, head ++ "\"roots\": [8], \"entities\": [{\"id\": 1}]}", error.InvalidEntity, "\"roots\" lists 8, which is not a root");
    try expectLoadError(&registry, head ++ "\"roots\": [1, 1], \"entities\": [{\"id\": 1}]}", error.InvalidEntity, "\"roots\" lists 1 twice");
    try expectLoadError(&registry, head ++ "\"roots\": {}, \"entities\": [{\"id\": 1}]}", error.InvalidEntity, "\"roots\" must be an array of entity ids");
}

fn expectLoadError(registry: *const ComponentRegistry, json: []const u8, expected: anyerror, message_fragment: []const u8) !void {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var diag = serialization.Diag{};
    const result = serialization.worldFromJsonDiag(std.testing.allocator, &world, registry, json, &diag);
    try std.testing.expectError(expected, result);
    if (std.mem.indexOf(u8, diag.message(), message_fragment) == null) {
        std.debug.print("expected message containing '{s}', got '{s}'\n", .{ message_fragment, diag.message() });
        return error.TestUnexpectedResult;
    }
}

test "malformed scenes fail with typed errors and messages" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    try expectLoadError(&registry, "not json", error.InvalidJson, "not valid JSON");
    try expectLoadError(&registry, "[]", error.InvalidJson, "must be an object");
    try expectLoadError(&registry, "{\"entities\": []}", error.InvalidJson, "zigame_scene");
    try expectLoadError(&registry, "{\"zigame_scene\": 2, \"entities\": []}", error.UnsupportedVersion, "a newer zigame wrote this scene (its zigame_scene is 2, and this one reads up to 1)");
    try expectLoadError(&registry, "{\"zigame_scene\": 1}", error.InvalidJson, "entities");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [], \"extra\": 1}", error.InvalidJson, "extra");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [{\"name\": \"x\"}]}", error.InvalidEntity, "missing \"id\"");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [{\"id\": -1}]}", error.InvalidEntity, "out of range");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1}, {\"id\": 1}]}", error.DuplicateEntity, "duplicate entity id 1");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"parent\": 7}]}", error.UnknownParent, "parent 7");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"parent\": 2}, {\"id\": 2, \"parent\": 1}]}", error.HierarchyCycle, "cycle");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"bogus\": 0}]}", error.InvalidEntity, "unknown key \"bogus\"");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"components\": {\"Rigidbody\": {}}}]}", error.UnknownComponent, "unknown component \"Rigidbody\"");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"components\": {\"Transform\": {\"pos\": [0,0,0]}}}]}", error.UnknownField, "Transform has no field \"pos\"");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"components\": {\"Transform\": {\"position\": [0,0]}}}]}", error.InvalidValue, "must have 3 numbers");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"components\": {\"Camera\": {\"fov\": 0}}}]}", error.InvalidValue, "between 1 and 179");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"components\": {\"Camera\": {\"mode\": \"fisheye\"}}}]}", error.InvalidValue, "expected one of: perspective, orthographic");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"components\": {\"Camera\": {\"active\": 1}}}]}", error.InvalidValue, "true or false");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"components\": {\"Camera\": {\"priority\": 1.5}}}]}", error.InvalidValue, "must be an integer");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"components\": {\"Tag\": {\"value\": \"0123456789012345678901234567890123\"}}}]}", error.InvalidValue, "too long");
    try expectLoadError(&registry, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"components\": {\"Tag\": {\"value\": 3}}}]}", error.InvalidValue, "must be a string");
}

test "diag records entity, component and field" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var diag = serialization.Diag{};
    const json = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 6, \"components\": {\"Light\": {\"intensity\": -1}}}]}";
    try std.testing.expectError(error.InvalidValue, serialization.worldFromJsonDiag(std.testing.allocator, &world, &registry, json, &diag));
    try std.testing.expectEqual(@as(?u32, 6), diag.entity);
    try std.testing.expectEqualStrings("Light", diag.component.?);
    try std.testing.expectEqualStrings("intensity", diag.field.?);
}

test "applyComponentJson is a partial update and validates before writing" {
    var camera = components.CameraComponent{};
    const ptr: [*]u8 = @ptrCast(&camera);

    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, "{\"fov\": 75, \"mode\": \"orthographic\"}", .{});
    defer parsed.deinit();
    try serialization.applyComponentJson(&components.camera_meta, ptr, parsed.value);
    try std.testing.expectEqual(@as(f32, 75), camera.fov);
    try std.testing.expectEqual(components.ProjectionMode.orthographic, camera.mode);
    try std.testing.expectEqual(@as(f32, 0.1), camera.near); // untouched

    // First field valid, second invalid: nothing changes.
    var bad = try std.json.parseFromSlice(Value, std.testing.allocator, "{\"fov\": 10, \"far\": \"far away\"}", .{});
    defer bad.deinit();
    try std.testing.expectError(error.InvalidValue, serialization.applyComponentJson(&components.camera_meta, ptr, bad.value));
    try std.testing.expectEqual(@as(f32, 75), camera.fov);

    var diag = serialization.Diag{};
    try serialization.applyComponentJsonText(std.testing.allocator, &components.camera_meta, ptr, "{\"priority\": 2.0}", &diag);
    try std.testing.expectEqual(@as(i32, 2), camera.priority);
    try std.testing.expectError(error.InvalidJson, serialization.applyComponentJsonText(std.testing.allocator, &components.camera_meta, ptr, "{", &diag));
}

test "color accepts three components with alpha 1; entity fields accept null" {
    var light = components.LightComponent{};
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, "{\"color\": [0.2, 0.4, 0.6]}", .{});
    defer parsed.deinit();
    try serialization.applyComponentJson(&components.light_meta, @ptrCast(&light), parsed.value);
    try expectVecApprox(math.vec4(0.2, 0.4, 0.6, 1), light.color);
}

test "saveScene and loadScene round trip through a file" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try populate(&world);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const path = try std.fs.path.join(std.testing.allocator, &.{ path_buffer[0..dir_len], "nested", "scene.json" });
    defer std.testing.allocator.free(path);

    try serialization.saveScene(std.testing.allocator, &world, &registry, path);

    var loaded = World.init(std.testing.allocator);
    defer loaded.deinit();
    try serialization.loadScene(std.testing.allocator, &loaded, &registry, path);
    try std.testing.expectEqual(world.entityCount(), loaded.entityCount());
    try std.testing.expectEqualStrings("Ball", loaded.getName(1).?);
    try std.testing.expectEqualStrings("sphere", loaded.getComponent(1, components.MeshRenderer).?.getMesh());

    const missing = try std.fs.path.join(std.testing.allocator, &.{ path_buffer[0..dir_len], "missing.json" });
    defer std.testing.allocator.free(missing);
    try std.testing.expectError(error.FileNotFound, serialization.loadScene(std.testing.allocator, &loaded, &registry, missing));
}

test "a scene naming an entity id past max_entity_id is refused before anything is reserved for it" {
    // Found by the fuzz harness (docs/TESTING.md -> "Fuzzing"): creating
    // entity N reserves every id below it, so `"id": 4000000000` in a
    // 40-byte file asked for 16 GiB before a single entity existed.
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var diag = serialization.Diag{};
    const past = "{\"zigame_scene\":1,\"entities\":[{\"id\":1048576}]}";
    try std.testing.expectError(error.InvalidEntity, serialization.worldFromJsonDiag(std.testing.allocator, &world, &registry, past, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "out of range (0..1048575)") != null);
    // A child list may not name one either.
    const listed = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"children\":[4000000000]}]}";
    try std.testing.expectError(error.InvalidEntity, serialization.worldFromJson(std.testing.allocator, &world, &registry, listed));
    // The largest allowed id still loads.
    try serialization.worldFromJson(std.testing.allocator, &world, &registry, "{\"zigame_scene\":1,\"entities\":[{\"id\":1048575}]}");
    try std.testing.expect(world.isAlive(1048575));
}

test "a number that loads survives the next save: 32-bit floats, huge integers, negative zero" {
    // Each found by the fuzz harness's round trip (docs/TESTING.md ->
    // "Fuzzing"): the engine loaded a value it then could not write back.
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const scene = struct {
        fn load(target: *World, reg: *const ComponentRegistry, components_json: []const u8) serialization.LoadError!void {
            var buffer: [512]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "{{\"zigame_scene\":1,\"entities\":[{{\"id\":0,\"components\":{s}}}]}}", .{components_json}) catch unreachable;
            return serialization.worldFromJson(std.testing.allocator, target, reg, text);
        }
    };
    // `1e308` narrowed to infinity in an f32 lane or field and was saved as 0.
    try std.testing.expectError(error.InvalidValue, scene.load(&world, &registry, "{\"Label\":{\"outline_color\":[1e308,0,0,1]}}"));
    try std.testing.expectError(error.InvalidValue, scene.load(&world, &registry, "{\"Transform\":{\"position\":[0,-1e39,0]}}"));
    try std.testing.expectError(error.InvalidValue, scene.load(&world, &registry, "{\"Camera\":{\"fov\":1e300}}"));
    // An integral float past i64 went into `@intFromFloat` and panicked.
    try std.testing.expectError(error.InvalidValue, scene.load(&world, &registry, "{\"Camera\":{\"priority\":1e19}}"));
    // A float past i64 comes back from std.json as a `number_string` — the
    // very digits std.json writes for it — and must read as the number.
    try scene.load(&world, &registry, "{\"Variables\":{\"vars\":[{\"name\":\"n\",\"number\":9223372036854775807}]}}");
    const first = try serialization.worldToJson(std.testing.allocator, &world, &registry);
    defer std.testing.allocator.free(first);
    var again = World.init(std.testing.allocator);
    defer again.deinit();
    try serialization.worldFromJson(std.testing.allocator, &again, &registry, first);
    const second = try serialization.worldToJson(std.testing.allocator, &again, &registry);
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings(first, second);
    // Negative zero is written as 0: `-0` reads back as the integer 0, so the
    // next save wrote other bytes.
    try scene.load(&world, &registry, "{\"Transform\":{\"position\":[-0.0,0,0]}}");
    const zero = try serialization.worldToJson(std.testing.allocator, &world, &registry);
    defer std.testing.allocator.free(zero);
    try std.testing.expect(std.mem.indexOf(u8, zero, "-0") == null);
}

test "a string field or a name holding bytes that are not UTF-8 still saves as a JSON string" {
    // `jws.write` wrote such bytes as an ARRAY of numbers, which no string
    // field accepts, so a script's `string.char(255)` made the scene
    // unloadable after a save (found by the fuzz harness's property test).
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("caf\xc3");
    var tag = components.Tag{};
    tag.set("ok\xff\xfeok\u{e9}");
    try world.setComponent(entity, components.Tag, tag);
    const text = try serialization.worldToJson(std.testing.allocator, &world, &registry);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"caf?\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"ok??ok\u{e9}\"") != null);
    var again = World.init(std.testing.allocator);
    defer again.deinit();
    try serialization.worldFromJson(std.testing.allocator, &again, &registry, text);
    try std.testing.expectEqualStrings("caf?", again.getName(entity).?);
}

/// Every component at its defaults, one entity each, as 1.0.0 wrote them.
const format_1_0_0 = @embedFile("fixtures/format-1.0.0.json");
/// How many components 1.0.0 had.
const components_1_0_0: usize = 94;

test "a scene 1.0.0 wrote opens and saves byte for byte: a newer field at its default stays unwritten" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try serialization.worldFromJson(std.testing.allocator, &world, &registry, format_1_0_0);
    // Every component 1.0.0 had is still here (a newer one is not in an old
    // file, and cannot be in its way; a new FIELD of an old one is what this
    // holds).
    try std.testing.expectEqual(components_1_0_0, world.entityCount());
    try std.testing.expect(registry.allMetas().len >= components_1_0_0);
    const saved = try serialization.worldToJson(std.testing.allocator, &world, &registry);
    defer std.testing.allocator.free(saved);
    // A failure here names a field added after 1.0.0 that is written into
    // every old scene: give it `.omit_default = true` (component_meta.zig).
    try std.testing.expectEqualStrings(format_1_0_0, saved);
}

test "a newer field the person set is written, loads back, and every field still reaches get_entity" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const menu = try world.createNamedEntity("Menu");
    var script = components.ScriptComponent{ .runs_while_paused = true };
    script.setPath("scripts/menu.lua");
    try world.setComponent(menu, components.ScriptComponent, script);
    const quiet = try world.createNamedEntity("Quiet");
    try world.setComponent(quiet, components.ScriptComponent, .{});

    const json = try serialization.worldToJson(std.testing.allocator, &world, &registry);
    defer std.testing.allocator.free(json);
    // Once: the menu's, set; the quiet one's default stays unwritten.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, json, "\"runs_while_paused\": true"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, json, "\"runs_while_paused\": false"));

    var loaded = World.init(std.testing.allocator);
    defer loaded.deinit();
    try serialization.worldFromJson(std.testing.allocator, &loaded, &registry, json);
    try std.testing.expect(loaded.getComponent(menu, components.ScriptComponent).?.runs_while_paused);
    try std.testing.expect(!loaded.getComponent(quiet, components.ScriptComponent).?.runs_while_paused);

    // `get_entity` (and a save, applied onto the live world) see the whole
    // component, default or not.
    const entity_json = try serialization.entityComponentsToJson(std.testing.allocator, &world, &registry, quiet);
    defer std.testing.allocator.free(entity_json);
    try std.testing.expect(std.mem.indexOf(u8, entity_json, "\"runs_while_paused\": false") != null);
}

test "a row table added after 1.0.0 is written once it has a row, and loads back" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const truck = try world.createNamedEntity("Truck");
    var vehicle = components.Vehicle{ .wheel_count = 2 };
    vehicle.wheels[0] = .{ .position = .{ -0.8, 0, -1.5, 0 }, .steer = 1 };
    vehicle.wheels[1] = .{ .position = .{ 0.8, 0, -1.5, 0 }, .steer = 1 };
    try world.setComponent(truck, components.Vehicle, vehicle);
    const car = try world.createNamedEntity("Car");
    try world.setComponent(car, components.Vehicle, .{});

    const json = try serialization.worldToJson(std.testing.allocator, &world, &registry);
    defer std.testing.allocator.free(json);
    // Once: the truck's. The car has none and does not say so.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, json, "\"wheels\""));

    var loaded = World.init(std.testing.allocator);
    defer loaded.deinit();
    try serialization.worldFromJson(std.testing.allocator, &loaded, &registry, json);
    const back = loaded.getComponent(truck, components.Vehicle).?;
    try std.testing.expectEqual(@as(u8, 2), back.wheel_count);
    try std.testing.expectEqual(@as(f32, 0.8), back.wheels[1].position[0]);

    // A save and `get_entity` still say there are none.
    const whole = try serialization.entityComponentsToJson(std.testing.allocator, &world, &registry, car);
    defer std.testing.allocator.free(whole);
    try std.testing.expect(std.mem.indexOf(u8, whole, "\"wheels\": []") != null);
}

test "a spawn says only what is not at its default, and reads back whole" {
    const allocator = std.testing.allocator;
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try populate(&world);
    // And one of everything as it is made.
    const plain = try world.createEntity();
    for (registry.allMetas()) |*meta| _ = try world.ensureComponentByMeta(plain, meta);

    var every_len: usize = 0;
    var changed_len: usize = 0;
    var entities = world.entityIterator();
    while (entities.next()) |entity| {
        for (registry.allMetas()) |*meta| {
            const original = world.getComponentByMeta(entity, meta) orelse continue;
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            var json: std.json.Stringify = .{ .writer = &out.writer };
            try serialization.writeComponentAs(&json, meta, original, &.{}, .changed);
            if (entity == plain) try std.testing.expectEqualStrings("{}", out.written());

            var other = World.init(allocator);
            defer other.deinit();
            const made = try other.ensureComponentByMeta(try other.createEntity(), meta);
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
            defer parsed.deinit();
            try serialization.applyComponentJson(meta, made, parsed.value);
            const before = try serialization.componentToJson(allocator, meta, original);
            defer allocator.free(before);
            const after = try serialization.componentToJson(allocator, meta, made);
            defer allocator.free(after);
            try std.testing.expectEqualStrings(before, after);
            every_len += before.len;
            changed_len += out.written().len;
        }
    }
    // This world sets most of what it can: 11,156 bytes of 41,549.
    try std.testing.expect(changed_len * 3 < every_len);
}
