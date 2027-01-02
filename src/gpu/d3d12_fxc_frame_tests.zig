//! What a frame builds on first use, built on Direct3D 12 through FXC
//! (`d3d12_fxc_fixture.zig`): the passes over the picture, the effects, a frame of
//! everything a world can ask for, bounced light, what falls and the lit air.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const passes = @import("passes.zig");
const world_renderer = @import("world_renderer.zig");
const post_effects = @import("post_effects.zig");
const post_reflections = @import("post_reflections.zig");
const light_picture = @import("light_picture.zig");
const shadow_contact = @import("shadow_contact.zig");
const velocity_pass = @import("velocity_pass.zig");
const effects_ahead = @import("effects_ahead.zig");
const post_pipeline = @import("post_pipeline.zig");
const mesh_velocity = @import("mesh_velocity.zig");
const small_particles = @import("small_particles.zig");
const layer_change = @import("layer_change.zig");
const upscaler = @import("upscaler.zig");
const temporal_upscaler = @import("temporal_upscaler.zig");
const window_corners = @import("window_corners.zig");
const overlay_surface = @import("overlay_surface.zig");
const surface_present = @import("surface_present.zig");
const screen_shader = @import("screen_shader.zig");
const pipeline_share = @import("pipeline_share.zig");
const surface_format = @import("surface_format.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const sdf_compute = @import("../procgen/gpu/sdf_compute.zig");
const mesh_compute = @import("../procgen/gpu/mesh_compute.zig");
const texture_mod = @import("../assets/texture.zig");
const trace_scene = @import("trace_scene.zig");
const trace_tiles = @import("trace_tiles.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const crowd = @import("../crowd/crowd.zig");
const kept_tests = @import("kept_draws_render_tests.zig");
const view_tests = @import("frame_views_tests.zig");
const fxc = @import("d3d12_fxc_fixture.zig");

const allocator = std.testing.allocator;

/// A frame with what is built only once a world asks for it: an outlined
/// ball, a crowd and a GPU-simulated emitter over a lit ground.
fn frameWorld(world: *World) !void {
    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, .{ .position = math.vec3(0, 0, 0) });
    var floor = components.MeshRenderer{};
    floor.setMesh("plane");
    floor.setMaterial("white");
    try world.setComponent(ground, components.MeshRenderer, floor);
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{ .position = math.vec3(0, 10, 0), .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -1.2) });
    // With a size: the blocks of its map have pipelines of their own.
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3, .shadow_softness = 0.5 });
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, Transform.ident.translate(math.vec3(2, 1, 0)));
    var ball_mesh = components.MeshRenderer{};
    ball_mesh.setMesh("sphere");
    ball_mesh.setMaterial("white");
    try world.setComponent(ball, components.MeshRenderer, ball_mesh);
    try world.setComponent(ball, components.Outline, .{});
    const pond = try world.createNamedEntity("Pond");
    try world.setComponent(pond, Transform, Transform.ident.translate(math.vec3(3, 0.2, 2)));
    try world.setComponent(pond, components.Water, .{ .size = .{ 2, 2, 0, 0 }, .resolution = 2, .clarity = 2 });
    const swarm = try world.createNamedEntity("Swarm");
    try world.setComponent(swarm, Transform, .{ .position = math.vec3(-3, 0, 0) });
    var settings = components.Crowd{ .capacity = 256, .spawn_at_start = 32, .spawn_radius = 2, .region_size = 40, .radius = 0.4, .unit_height = 1 };
    const material = "red";
    @memcpy(settings.material[0..material.len], material);
    settings.material[material.len] = 0;
    settings.material_len = material.len;
    try world.setComponent(swarm, components.Crowd, settings);
    const sparks = try world.createNamedEntity("Sparks");
    try world.setComponent(sparks, Transform, Transform.ident.translate(math.vec3(0, 1, 2)));
    try world.setComponent(sparks, components.ParticleEmitter, .{ .simulation = .gpu, .rate = 60, .lifetime = 0.5, .max_particles = 64 });
}

/// All that a screen shader can read, a loop of few steps with a derivative in it, which this compiler unrolls, and one
/// that counts its steps (`shader_steps.zig`).
const screen_look =
    \\fn screen(in: Screen) -> vec3<f32> {
    \\    var sum = in.color + screen_color(in.uv + in.pixel_size) + screen_normal(in.uv) * in.normal;
    \\    for (var i = 0; i < 4; i++) { sum += dpdx(sum) * f32(i) + textureSample(shader_texture1, shader_sampler, in.uv * f32(i + 1)).rgb; }
    \\    var along = in.distance;
    \\    while (along < screen_distance(in.uv * 0.5)) { along += max(in.values[3], 0.1); }
    \\    if (in.sky) { sum += in.ray * in.sun_direction + in.sun_light; }
    \\    sum += textureSampleLevel(shader_texture2, shader_sampler, in.world_position.xz, 0.0).rgb * sin(in.time);
    \\    return mix(sum, in.fog_color.rgb, saturate(along * in.fog_params.z)) + in.camera_position * in.fog_params2.x;
    \\}
;

/// What bounced light and the path tracer draw: the pictures rays read, a
/// frame of `world` in which the probes learn, and one made by following
/// light's paths.
fn checkBouncedLight(rig: *fxc.Rig, renderer: *world_renderer.WorldRenderer, world: *World, camera: world_renderer.EntityCamera) !void {
    const checker = &rig.checker;
    checker.open("the pictures rays read", .{});
    var picture = texture_mod.Texture.init(rig.gpu.device, rig.gpu.queue, 2, 2, &@as([16]u8, @splat(255)), .srgb);
    defer picture.deinit();
    var tiles = trace_tiles.Tiles.init(allocator, rig.gpu.device, rig.gpu.queue, 16);
    defer tiles.deinit();
    _ = try tiles.tileOf(&picture);
    tiles.bake();
    checker.close();

    // As a window draws it: for a picture that is read back the probes learn
    // until they rest, minutes of rays on WARP. The reflections' surfaces and
    // the fog ask the probes too.
    const surroundings = try world.createNamedEntity("Surroundings");
    try world.setComponent(surroundings, components.Environment, .{ .bounced_light = .low, .air = true, .sky = .atmosphere, .atmosphere_model = .full });
    try world.setComponent(surroundings, components.PostProcess, .{ .ssr = 1, .ssr_max_roughness = 1 });
    var target = try world_renderer.ColorTarget.create(rig.gpu.device, 96, 64);
    defer target.deinit();
    checker.open("a frame with bounced light, reflections and fog", .{});
    // The probes learn once the trees of what is around them are there.
    var frames: usize = 0;
    while (frames < 2000) : (frames += 1) {
        try renderer.renderWithSettings(world, camera.camera(), &target, 0.25, .{});
        if (renderer.bounced.live.?.probes.groups_traced > 0) break;
    }
    checker.close();
    try std.testing.expect(renderer.bounced.live.?.probes.groups_traced > 0);

    world.getComponentMut(surroundings, components.Environment).?.bounced_light = .off;
    checker.open("a path-traced picture", .{});
    renderer.path_traced = .{ .samples = 1 };
    allocator.free(try headless.renderToPixels(allocator, renderer, rig.gpu.instance, world, camera.camera(), 96, 64, 0.25, null));
    checker.close();
}

const sphere_sdf = "fn sdf_distance(p: vec3f) -> f32 { return length(p) - 1.0; }\n";

test "on Direct3D 12 through FXC the passes and the frames of a world with everything in it compile" {
    var rig: fxc.Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const checker = &rig.checker;
    var renderer: world_renderer.WorldRenderer = undefined;
    rig.start(&renderer);
    defer renderer.deinit();

    // A camera's screen shader, for the display and for linear light.
    checker.open("screen shader", .{});
    const screens = try screen_shader.makeBoth(&renderer, screen_look);
    defer for (screens) |made| if (made != null) pipeline_share.releaseRenderPipeline(made);
    checker.close();

    // The passes a frame builds on first use.
    checker.open("the passes a frame builds on first use", .{});
    var effects = post_effects.PostEffects.init(rig.gpu.device, rig.gpu.queue);
    defer effects.deinit();
    for ([_]bool{ false, true }) |follows_all| _ = effects.movingPasses(follows_all);
    var reflections = post_reflections.Reflections.init(rig.gpu.device, rig.gpu.queue);
    defer reflections.deinit();
    for ([_]bool{ false, true }) |small_things| _ = reflections.tracePipeline(small_things);
    _ = reflections.settlingPipeline();
    var velocity = velocity_pass.VelocityPass.init(std.testing.allocator, rig.gpu.device, rig.gpu.queue);
    defer velocity.deinit();
    var corners = window_corners.Corners.init(rig.gpu.device, rig.gpu.queue, surface_format.offscreen_format);
    defer corners.deinit();
    var overlay = overlay_surface.OverlaySurface.init(rig.gpu.device, surface_format.offscreen_format);
    defer overlay.deinit();
    var copy = surface_present.Presenter.init(rig.gpu.device, rig.gpu.queue, .{ .surface_format = surface_format.bgra8_unorm, .route = .present_pass });
    defer copy.deinit();
    var decode = surface_present.Presenter.init(rig.gpu.device, rig.gpu.queue, .{ .surface_format = surface_format.bgra8_unorm_srgb, .route = .present_pass, .decode_srgb = true });
    defer decode.deinit();
    var contact = shadow_contact.ContactPass.init(rig.gpu.device, rig.gpu.queue, surface_format.offscreen_format);
    defer contact.deinit();
    for ([_]bool{ false, true }) |probes| for ([_]bool{ true, false }) |soft_sun| {
        renderer.pipeline.probes = probes;
        renderer.pipeline.soft_sun = soft_sun;
        for ([_]bool{ false, true }) |hdr| _ = contact.ensure(&renderer.pipeline, hdr);
    };
    var met = trace_scene.TraceScene.init(std.testing.allocator, rig.gpu.device, rig.gpu.queue, .{});
    defer met.deinit();
    var light = light_picture.LightPicture.init(&renderer.pipeline, met.layout);
    defer light.deinit();
    // Windows' software driver draws without some of them, and they have to compile there as well.
    light.finds_far = true;
    for ([_]bool{ false, true }) |apart| light.ensurePipelines(&renderer.pipeline, true, true, apart);
    renderer.particle_pipeline.ensureStrips();
    _ = renderer.particle_pipeline.ensureGpu();
    checker.close();

    // What the effects have, kind by kind, onto a picture and onto light.
    inline for (comptime std.meta.fieldNames(effects_ahead.Needs)) |kind| {
        for ([_]wgpu.WGPUTextureFormat{ surface_format.offscreen_format, post_pipeline.hdr_format }) |format| {
            var needs: effects_ahead.Needs = .{};
            @field(needs, kind) = true;
            checker.open("effects, {s}, onto format {d}", .{ kind, format });
            needs.make(&renderer.effect_draw, format);
            needs.bounces = true;
            needs.make(&renderer.effect_draw, format);
            checker.close();
        }
    }

    // The procedural-terrain compute pipelines.
    checker.open("the terrain's compute pipelines", .{});
    if (sdf_compute.SdfEvaluator.init(rig.gpu.device, rig.gpu.queue, rig.gpu.instance, allocator, sphere_sdf)) |built| {
        var evaluator = built;
        evaluator.deinit();
    } else |err| {
        checker.failures += 1;
        std.debug.print("FXC: the SDF evaluator: {s}\n", .{@errorName(err)});
    }
    var extractor = mesh_compute.MeshExtractor.init(rig.gpu.device, rig.gpu.queue, rig.gpu.instance);
    extractor.deinit();
    checker.close();

    var painter: world_renderer.WorldRenderer = undefined;
    try rig.draw(&painter);
    defer painter.deinit();
    // One frame: the outline, the crowd's passes and the GPU particles.
    var world = World.init(allocator);
    defer world.deinit();
    try frameWorld(&world);
    var crowds = crowd.Crowds.init(allocator, std.testing.io);
    defer crowds.deinit();
    crowds.threads = 1;
    try crowds.sync(&world);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 8, 8), math.vec3(0, 0, 0));
    checker.open("a frame with an outline, a crowd and GPU particles", .{});
    const pixels = try headless.renderToPixels(allocator, &painter, rig.gpu.instance, &world, camera.camera(), 96, 64, 0.25, null);
    allocator.free(pixels);
    checker.close();

    // The views of what a picture costs, over one of everything there is to draw.
    checker.open("the views of what a picture costs", .{});
    const drawn = view_tests.drawThroughEveryPipeline(&painter);
    checker.close();
    try drawn;

    // The motion vectors, whose pipelines a frame makes one by one as things
    // move in new ways (the crowd's layout is the frame's above), and where
    // what has no surface changed.
    checker.open("the motion vectors and the layers' change", .{});
    velocity.warmUp(painter.pipeline.joint_bind_group_layout, painter.crowd_draw.render_layout.?, painter.pipeline.material_bind_group_layout);
    var meshes = mesh_velocity.MeshVelocity.init(rig.gpu.device, rig.gpu.queue);
    defer meshes.deinit();
    var layers = layer_change.LayerChange.init(rig.gpu.device, rig.gpu.queue);
    defer layers.deinit();
    checker.close();

    checker.open("a scene of another size than the screen", .{});
    var scaler = upscaler.Upscaler.init(rig.gpu.device, rig.gpu.queue, surface_format.offscreen_format);
    defer scaler.deinit();
    scaler.warmUp();
    var temporal = temporal_upscaler.TemporalUpscaler.init(rig.gpu.device, rig.gpu.queue, surface_format.offscreen_format);
    defer temporal.deinit();
    var small = small_particles.SmallParticles.init(rig.gpu.device, rig.gpu.queue);
    defer small.deinit();
    small.warmUp(&painter.particle_pipeline);
    checker.close();

    // What lays out the draws that are kept, and leaves out the hidden ones.
    checker.open("frames of kept draws, some of them hidden", .{});
    try kept_tests.drawThroughEveryPipeline(&painter);
    checker.close();

    try checkBouncedLight(&rig, &painter, &world, camera);
    // What falls, each way it is shown: with the scene, over a picture smoothed
    // over time, over one that was enlarged and over one that was rebuilt; as
    // light and as what the screen shows. And the ground it lies on.
    const sky = try world.createNamedEntity("Weather");
    try world.setComponent(sky, components.Environment, .{ .sky = .atmosphere });
    try world.setComponent(sky, components.Clouds, .{});
    const roof = try world.createNamedEntity("Roof");
    try world.setComponent(roof, Transform, Transform.ident.translate(math.vec3(0, 3, 0)));
    var tiles = components.MeshRenderer{};
    tiles.setMesh("cube");
    tiles.setMaterial("white");
    try world.setComponent(roof, components.MeshRenderer, tiles);
    var window = try world_renderer.ColorTarget.create(rig.gpu.device, 96, 64);
    defer window.deinit();
    for ([_]struct { []const u8, rendering_settings.Settings }{
        .{ "with the scene", .{} },
        .{ "with the scene, as light", .{ .post_process = .{ .bloom = 0.4 } } },
        .{ "over a smoothed picture", .{ .post_process = .{ .taa = true } } },
        .{ "over a smoothed picture, as light", .{ .post_process = .{ .taa = true, .bloom = 0.4 } } },
        .{ "over an enlarged picture", .{ .resolution = .{ .scale = 0.5, .upscaler = .spatial } } },
        .{ "over an enlarged picture, as light", .{ .resolution = .{ .scale = 0.5, .upscaler = .spatial }, .post_process = .{ .bloom = 0.4 } } },
        .{ "over a rebuilt picture", .{ .resolution = .{ .scale = 0.5, .upscaler = .temporal } } },
        .{ "over a rebuilt picture, as light", .{ .resolution = .{ .scale = 0.5, .upscaler = .temporal }, .post_process = .{ .bloom = 0.4 } } },
    }) |way| for ([_]struct { []const u8, [4]f32 }{
        .{ "rain and lightning", .{ 1, 0, 0, 1 } },
        .{ "snow", .{ 0, 1, 0, 0 } },
        .{ "sand", .{ 0, 0, 1, 0 } },
    }) |what| {
        try world.setComponent(sky, components.Weather, .{ .kind = .storm, .begun = true, .heading = .storm, .change = 1, .wetness = 1, .now_sky = .{ 1, 0.3, 0.6, 0 }, .now_fall = what[1], .now_wind = .{ 4, 0, 0, 0 } });
        var settings = way[1];
        settings.weather_quality = .high;
        checker.open("{s} {s}", .{ what[0], way[0] });
        for (0..3) |frame| try painter.renderWithSettings(&world, camera.camera(), &window, 0.3 + @as(f32, @floatFromInt(frame)) / 60.0, settings);
        checker.close();
    };

    // Air that light shines through, with blocks of the maps of a sun and a lamp.
    const lamp = try world.createNamedEntity("Lamp");
    try world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(0, 4, 0)));
    try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 5, .cast_shadows = true });
    world.getComponentMut(sky, components.Environment).?.air = true;
    checker.open("the lit air", .{});
    try painter.renderWithSettings(&world, camera.camera(), &window, 0.4, .{});
    checker.close();

    try rig.finish("the frames");
}
