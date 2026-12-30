//! What lights the surfaces: reflection probes captured and bound, 2D lights and
//! `SpriteLighting`, and the scene's lights (docs/RENDERING.md -> "Reflection
//! probes"). Methods of `WorldRenderer`, re-declared there.

const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const DirectionalLight = @import("../scene/light/directional.zig").DirectionalLight;
const PointLight = @import("../scene/light/point.zig").PointLight;
const SpotLight = @import("../scene/light/spot.zig").SpotLight;
const asset_cache = @import("../assets/cache.zig");
const sprite_pipeline_mod = @import("sprite_pipeline.zig");
const bounced_light = @import("bounced_light.zig");
const light_behind = @import("light_behind.zig");
const reflection_probes = @import("reflection_probes.zig");
const environment_maps_mod = @import("environment_maps.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const passes = @import("passes.zig");
const gpu_errors = @import("gpu_errors.zig");
const sky_model = @import("../environment/sky_model.zig");
const culling = @import("culling.zig");
const shadow = @import("shadow_system.zig");
const constants = @import("constants.zig");
const Vec = math.Vec;
const Mat = math.Mat;
const Texture = asset_cache.Texture;
const log = @import("../util/log.zig").scoped(.render);

const world_renderer = @import("world_renderer.zig");
const world_camera = @import("world_camera.zig");
const ColorTarget = world_renderer.ColorTarget;
const WorldRenderer = world_renderer.WorldRenderer;
const EntityCamera = world_camera.EntityCamera;
const finite = world_camera.finite;

/// Take every probe capture this frame needs (docs/RENDERING.md →
/// "Reflection probes"): a probe seen for the first time, one that moved,
/// changed resolution or intensity, and a `realtime` one every frame.
/// Each is six renders of `world` into the probe's cube, then the
/// prefilter into its panorama. Probes whose entity is gone are dropped.
///
/// The error set is spelled out: this calls `renderWithSettings`, which
/// calls this, and two inferred error sets cannot depend on each other.
pub fn captureProbes(self: *WorldRenderer, world: *const World, time: f32, settings: rendering_settings.Settings) error{OutOfMemory}!void {
    const environment = components.environment_mod.active(world);
    const bounces = if (environment) |component| light_behind.shownOf(self, component.bounced_light) != .off else false;
    self.still_probes_shown = self.readback and bounces and self.bounced.use != .photo;
    // They go with the light they were taken in.
    if (self.bounced.still == null and self.bounced.film == null and self.still_probes.count() > 0) reflection_probes.dropCaptures(&self.still_probes, self.allocator);
    const captures = if (self.still_probes_shown) &self.still_probes else &self.probes;
    const entities = world.entitiesWith(components.ReflectionProbe);
    if (entities.len == 0 and captures.count() == 0) return;
    const probing = self.work.beginWhole(entities.len != 0);
    defer self.work.endWhole(.probes, probing);
    self.frame_index +%= 1;
    const seen_mark = self.frame_index;
    _ = try self.world_matrices.updateWith(world, self.presentation);
    // The panorama is laid out in the sky's frame: the scene HDRI's yaw.
    var yaw_cos: f32 = 1;
    var yaw_sin: f32 = 0;
    // Under the full sky a probe is taken again each degree the sun moves.
    var sky_step: u32 = 0;
    var from_photo = false;
    if (environment) |component| {
        from_photo = component.sky == .hdri;
        if (component.sky == .atmosphere and component.atmosphere_model == .full) sky_step = sky_model.probeStep(component);
        const sh: [9][3]f32 = @splat(.{ 0, 0, 0 });
        const packed_env = env_uniforms.pack(component, &sh, environment_maps_mod.max_lod, self.environment_maps.hdri_ready);
        yaw_cos = packed_env.rotation[0];
        yaw_sin = packed_env.rotation[1];
    }
    for (entities) |entity| {
        const probe = world.getComponent(entity, components.ReflectionProbe) orelse continue;
        const resolution = std.math.clamp(probe.resolution, 16, 512);
        var slot = try captures.getOrPut(self.allocator, entity);
        if (slot.found_existing and slot.value_ptr.resolution != resolution) {
            slot.value_ptr.deinit();
            slot.found_existing = false;
        }
        if (!slot.found_existing) slot.value_ptr.* = reflection_probes.Capture.init(self.device, &self.probe_prefilter, resolution);
        const capture = slot.value_ptr;
        capture.seen = seen_mark;
        const model = self.world_matrices.worldOf(entity);
        const box = math.mul(math.scaling(probe.size[0], probe.size[1], probe.size[2]), model);
        capture.inverse_box = zm.inverse(box);
        capture.volume = @abs(zm.determinant(box)[0]);
        capture.intensity = std.math.clamp(finite(probe.intensity, 1), 0, 100);
        if (capture.shows < 1) {
            capture.goOn(&self.probe_prefilter, yaw_cos, yaw_sin, time, bounced_light.comesIn(bounced_light.passedSince(capture.shown_at, time)));
        }
        var key: [18]u32 = undefined;
        for (0..4) |row| {
            const lanes: [4]f32 = model[row];
            for (0..4) |column| key[row * 4 + column] = @bitCast(lanes[column]);
        }
        key[16] = @bitCast(yaw_cos);
        key[17] = sky_step;
        // Something it was taken without is there now. A picture that is read
        // back waits for it.
        const richer = (capture.without != .nothing and (self.readback or @backingInt(comingTo(self, from_photo)) < @backingInt(capture.without))) or
            (capture.hard_edges and (self.readback or !self.pipeline.hardStandsIn()));
        const stale = richer or if (capture.captured_key) |last| !std.mem.eql(u32, &last, &key) else true;
        const relit = !stale and self.bounced.relights(capture.light, model[3], bounces);
        if (!stale and !relit and !probe.realtime) {
            // The sun came back while a capture was on its way: its faces are
            // of another moment, and the next capture begins with its first.
            capture.next_face = 0;
            continue;
        }
        // Its first waits for what is being made: until then it is the sky.
        const builder = &self.pipeline.builder;
        if (capture.captured_key == null and builder.busy()) continue;
        const eye = math.vec3(model[3][0], model[3][1], model[3][2]);
        const lost = gpu_errors.droppedSubmits();
        // A sky that moved on is no reason to wait for, nor is a texture that
        // came, nor light that came to rest: a window takes one face a frame, and
        // shows the old capture until the last is there. Not when the sun jumped:
        // that light is of another time of day.
        const only_light = if (capture.captured_key) |last| std.mem.eql(u32, last[0..17], key[0..17]) else false;
        const one_face = only_light and !self.sun_jumped and !probe.realtime and !self.readback and self.assets.loading == .background;
        const first = if (one_face) capture.next_face else 0;
        const last_face = if (one_face) first else reflection_probes.faces.len - 1;
        if (first == 0) {
            capture.coming_key = key;
            capture.coming_light = self.bounced.lightAt(model[3], bounces);
            capture.coming_lacked = builder.lacked;
            capture.coming_without = comingTo(self, from_photo);
            capture.coming_hard_edges = false;
        }
        for (first..last_face + 1) |index| {
            const face = reflection_probes.faces[index];
            const face_camera = EntityCamera{
                .pos = eye,
                .forward = math.vec3(face.forward[0], face.forward[1], face.forward[2]),
                .up = math.vec3(face.up[0], face.up[1], face.up[2]),
                .fov_y = std.math.pi / 2.0,
                .near = 0.05,
                .far = 1000,
            };
            const face_target = ColorTarget{ .texture = capture.cube, .view = capture.face_views[index], .width = resolution, .height = resolution };
            self.capturing = true;
            self.capturing_again = !stale;
            defer self.capturing = false;
            self.renderWithSettings(world, face_camera.camera(), &face_target, time, settings) catch |err| {
                log.warn("reflection probe {d}: a face did not render ({s}); it keeps its last capture", .{ entity, @errorName(err) });
                break;
            };
            // What a face finds missing is ordered as it is drawn. One that is read back has made it.
            if (!self.readback and self.pipeline.hardStandsIn()) capture.coming_hard_edges = true;
        } else {
            // A face on its own that an error dropped: the six begin again.
            if (last_face == first and gpu_errors.droppedSubmits() != lost) {
                capture.next_face = 0;
                continue;
            }
            capture.next_face = (last_face + 1) % reflection_probes.faces.len;
            if (capture.next_face != 0) continue;
            capture.sees = if (probe.realtime) self.texture_view else null;
            const live = only_light and self.bounced.use == .live;
            if (live and capture.coming_light.bounced and !capture.light.bounced) {
                // Light bounces from now on: more of it in each picture.
                capture.goOver(&self.probe_prefilter, time);
            } else if (!live or capture.shows >= 1) {
                capture.whole();
                self.probe_prefilter.run(capture, yaw_cos, yaw_sin);
            }
            // One that something is missing from is taken again, and one of whose
            // pictures a GPU error dropped.
            if (builder.lacked == capture.coming_lacked and gpu_errors.droppedSubmits() == lost) {
                capture.captured_key = capture.coming_key;
                capture.light = capture.coming_light;
                capture.hard_edges = capture.coming_hard_edges;
                // Its first face may have been drawn without what came for the
                // last, and what they draw is asked for as it is drawn.
                const now = comingTo(self, from_photo);
                capture.without = if (self.readback) .nothing else if (@backingInt(now) > @backingInt(capture.coming_without)) now else capture.coming_without;
            }
            capture.captures +|= 1;
            self.probe_captures_total +|= 1;
        }
    }
    // Drop the probes whose entity lost its component.
    var stale_entities: [16]Entity = undefined;
    while (true) {
        var count: usize = 0;
        var iterator = captures.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.seen == seen_mark) continue;
            stale_entities[count] = entry.key_ptr.*;
            count += 1;
            if (count == stale_entities.len) break;
        }
        if (count == 0) break;
        for (stale_entities[0..count]) |entity| {
            if (captures.fetchRemove(entity)) |removed| {
                var capture = removed.value;
                capture.deinit();
            }
        }
    }
}

/// The captures this picture shows. Where light bounces, a still has its own:
/// they show the light around its camera, and a window's camera is elsewhere.
pub fn shownCaptures(self: *const WorldRenderer) *const reflection_probes.Captures {
    return if (self.still_probes_shown) &self.still_probes else &self.probes;
}

/// What a capture taken now is without: the sky's photo is built beside the
/// frames too.
fn comingTo(self: *const WorldRenderer, from_photo: bool) asset_cache.Coming {
    return if (from_photo and self.environment_maps.isPending()) .files else self.assets.coming();
}

/// Write every captured probe's `EnvUniforms` for this frame and make
/// sure its group 0 names the scene's current buffers and maps.
pub fn prepareProbeGroups(self: *WorldRenderer, scene: ?*const env_uniforms.EnvUniforms) !void {
    const captures = self.shownCaptures();
    if (captures.count() == 0) return;
    // Without an Environment the scene binds no BRDF table; a probe needs one.
    const brdf = if (scene != null) self.pipeline.env_views[2] else try self.environment_maps.brdfLutView();
    var iterator = captures.valueIterator();
    while (iterator.next()) |capture| {
        if (capture.captured_key == null) continue;
        const uniforms = reflection_probes.probeUniforms(scene, capture.intensity, environment_maps_mod.max_lod);
        wgpu.wgpuQueueWriteBuffer(self.queue, capture.env_buffer, 0, &uniforms, @sizeOf(env_uniforms.EnvUniforms));
        if (capture.scene_group == null or capture.scene_generation != self.pipeline.scene_group_generation or capture.brdf_view != brdf) {
            if (capture.scene_group) |group| wgpu.wgpuBindGroupRelease(group);
            capture.scene_group = self.pipeline.sceneBindGroupWith(capture.env_buffer, capture.panorama_view, brdf);
            capture.scene_generation = self.pipeline.scene_group_generation;
            capture.brdf_view = brdf;
        }
    }
}

/// The group 0 of the probe `model` stands in (`probeAt`), or null (the scene's).
pub fn probeGroupFor(self: *const WorldRenderer, model: Mat) ?wgpu.WGPUBindGroup {
    return if (probeAt(self, model)) |probe| probe.group else null;
}

/// A captured probe and its group 0.
pub const Probe = struct { entity: Entity, group: wgpu.WGPUBindGroup };

/// The smallest captured probe whose box holds `model`'s origin — and none
/// while capturing, so a probe never sees its own reflection.
pub fn probeAt(self: *const WorldRenderer, model: Mat) ?Probe {
    if (self.capturing) return null;
    const entity = self.probeFor(model) orelse return null;
    const capture = self.shownCaptures().getPtr(entity) orelse return null;
    return if (capture.scene_group) |group| .{ .entity = entity, .group = group } else null;
}

/// The smallest captured probe whose box holds `model`'s origin.
pub fn probeFor(self: *const WorldRenderer, model: Mat) ?Entity {
    const captures = self.shownCaptures();
    if (captures.count() == 0) return null;
    const origin = math.vec3(model[3][0], model[3][1], model[3][2]);
    var best: ?Entity = null;
    var volume: f32 = undefined;
    var iterator = captures.iterator();
    while (iterator.next()) |entry| {
        const capture = entry.value_ptr;
        if (capture.captured_key == null or !capture.contains(origin)) continue;
        if (best != null and !(capture.volume < volume)) continue;
        best = entry.key_ptr.*;
        volume = capture.volume;
    }
    return best;
}

/// What a sprite's or tile map's `SpriteLighting` asks of the 2D lights:
/// lit (the default, with none), and a normal map when one loaded —
/// the strength is 0, "flat", until it has.
const SpriteLightingChoice = struct {
    lit: bool = true,
    normal_map: ?*const Texture = null,
    strength: f32 = 0,
};

pub fn spriteLighting(self: *WorldRenderer, world: *const World, entity: Entity) SpriteLightingChoice {
    const lighting = world.getComponent(entity, components.SpriteLighting) orelse return .{};
    const path = lighting.getNormalMap();
    // A normal map holds numbers, not colours: the linear upload.
    const normal_map = if (path.len > 0) self.assets.linearTexture(path) else null;
    return .{
        .lit = lighting.lit,
        .normal_map = normal_map,
        .strength = if (normal_map != null) std.math.clamp(finite(lighting.normal_strength, 1), 0.0, 2.0) else 0,
    };
}

/// The scene's 2D lights for the sprite pass (docs/RENDERING.md → "2D
/// lighting"): every ambient `Light2D` summed, and the point lights
/// nearest to `eye` — `sprite_pipeline.max_lights_2d` of them. All zero
/// (the unlit picture) for a scene with none.
pub fn collectLights2D(self: *WorldRenderer, world: *const World, eye: Vec) sprite_pipeline_mod.Lights2D {
    var out = sprite_pipeline_mod.Lights2D{};
    const entities = world.entitiesWith(components.Light2D);
    if (entities.len == 0) return out;
    out.header[0] = 1;
    var nearest: [sprite_pipeline_mod.max_lights_2d]struct { light: sprite_pipeline_mod.Light2DGpu, distance: f32 } = undefined;
    var count: usize = 0;
    for (entities) |entity| {
        const light = world.getComponent(entity, components.Light2D) orelse continue;
        const strength = finite(light.intensity, 0);
        if (light.kind == .ambient) {
            const color: [4]f32 = light.color;
            for (0..3) |channel| out.ambient[channel] += finite(color[channel], 0) * strength;
            continue;
        }
        const position = self.world_matrices.transformOf(entity).position;
        const gpu = sprite_pipeline_mod.Light2DGpu{
            .position_radius = .{ position[0], position[1], position[2], @max(finite(light.radius, 0), 0.0001) },
            .color_intensity = .{ finite(light.color[0], 0), finite(light.color[1], 0), finite(light.color[2], 0), strength },
            .params = .{ @max(finite(light.falloff, 1), 0.1), @max(finite(light.height, 0), 0), 0, 0 },
        };
        const distance = math.length3(position - eye)[0];
        if (count < nearest.len) {
            nearest[count] = .{ .light = gpu, .distance = distance };
            count += 1;
            continue;
        }
        // Full: replace the farthest kept, when this one is nearer.
        var farthest: usize = 0;
        for (nearest[1..], 1..) |kept, index| {
            if (kept.distance > nearest[farthest].distance) farthest = index;
        }
        if (distance < nearest[farthest].distance) nearest[farthest] = .{ .light = gpu, .distance = distance };
    }
    for (nearest[0..count], out.lights[0..count]) |kept, *slot| slot.* = kept.light;
    out.header[1] = @floatFromInt(count);
    return out;
}

/// Whether `light` is switched off: no strength, black, or a lamp that reaches
/// nothing. Such a light adds nothing to a surface, yet cost every pixel of its
/// clusters what a lit one costs, and a shadow pass.
pub fn isDark(light: *const components.LightComponent) bool {
    if (light.intensity == 0) return true;
    if (light.color[0] == 0 and light.color[1] == 0 and light.color[2] == 0) return true;
    return light.kind != .directional and light.range <= 0;
}

/// How far up `entity`'s lamp is by where the sun stands, 0 to 1: all of it
/// when it is no `NightLight`. `collectLights` found this frame's daylight.
pub fn nightLevel(self: *const WorldRenderer, world: *const World, entity: Entity) f32 {
    const day = if (self.day) |*found| found else return 1;
    const lamp = world.getComponent(entity, components.NightLight) orelse return 1;
    const matrix = self.world_matrices.worldOf(entity);
    return day.levelOf(lamp, entity, .{ matrix[3][0], matrix[3][1], matrix[3][2] });
}

/// Whether a lit sun that casts shadows comes after `entities[0]`.
fn castingSunFollows(world: *const World, entities: []const Entity) bool {
    for (entities[1..]) |entity| {
        const light = world.getComponent(entity, components.LightComponent) orelse continue;
        if (light.kind == .directional and light.cast_shadows and !isDark(light)) return true;
    }
    return false;
}

/// What the sun that `collectLights` takes the shadow of asks for, before there is a frame.
pub fn castingSun(world: *const World) shadow.SunSettings {
    return if (firstCastingSun(world)) |light| sunSettings(world, light) else .{ .meets = world.shadows_meet_casters };
}

/// Whether a sun has a map, before there is a frame. A scene without a light gets one that does.
pub fn sunCasts(world: *const World) bool {
    return world.entitiesWith(components.LightComponent).len == 0 or firstCastingSun(world) != null;
}

fn firstCastingSun(world: *const World) ?*const components.LightComponent {
    for (world.entitiesWith(components.LightComponent)) |entity| {
        const light = world.getComponent(entity, components.LightComponent) orelse continue;
        if (light.kind == .directional and light.cast_shadows) return light;
    }
    return null;
}

/// How many texels a side the sun's maps have. Without an `Environment` they are as large as at `high`.
pub fn sunMapSize(world: *const World) u32 {
    const environment = components.environment_mod.active(world) orelse return constants.CSM_CASCADE_SIZE;
    return environment.shadow_quality.mapSize();
}

fn sunSettings(world: *const World, light: *const components.LightComponent) shadow.SunSettings {
    return .{ .cascades = light.shadow_cascades, .distance = light.shadow_distance, .blend = light.cascade_blend, .softness = light.shadow_softness, .meets = world.shadows_meet_casters };
}

/// The scene's lights for this frame, the dark ones (`isDark`) left out. A
/// scene with no `Light` at all gets a default sun; one whose lights are all
/// switched off is dark.
pub fn collectLights(self: *WorldRenderer, arena: std.mem.Allocator, world: *const World) !void {
    var count: usize = 0;
    // The first casting sun is the one `buildShadowFrame` shadows (the
    // builder keeps this loop's order), so its settings are the frame's.
    self.frame_sun = .{ .meets = world.shadows_meet_casters };
    var sun_found = false;
    var first_sun = true;
    self.first_sun_dark = false;
    self.day = if (world.entitiesWith(components.NightLight).len != 0) .of(world) else null;
    self.light_entities = &.{};
    const entities = world.entitiesWith(components.LightComponent);
    // Who each light is, in the builder's order: the pass timers add a
    // light's shadow up under its entity.
    var owners: std.ArrayList(Entity) = try .initCapacity(arena, entities.len);
    var sun_owner: ?Entity = null;
    defer {
        passes.setLights(.{ .sun = sun_owner, .entities = owners.items });
        self.light_entities = owners.items;
    }
    const numbers = try self.lamp_numbers.of(self.allocator, entities);
    for (entities, numbers, 0..) |entity, number, index| {
        var shining = (world.getComponent(entity, components.LightComponent) orelse continue).*;
        shining.intensity *= nightLevel(self, world, entity);
        const light = &shining;
        count += 1;
        const dark = isDark(light);
        if (dark and light.kind != .directional) continue;
        const transform = self.world_matrices.transformOf(entity);
        const color = math.vec3(light.color[0], light.color[1], light.color[2]);
        switch (light.kind) {
            .directional => {
                if (first_sun) self.first_sun_dark = dark;
                first_sun = false;
                const sun = try arena.create(DirectionalLight);
                sun.* = .{ .direction = transform.forward(), .color = color, .intensity = light.intensity, .cast_shadows = light.cast_shadows };
                // An atmosphere sky's sun: the first directional light
                // shines from where `time_of_day` puts the sun, in the
                // colour the air lets through to the camera.
                if (!sun_found) {
                    if (self.full_sky) |*sky| {
                        // Once the sun has set it is the moon.
                        const lamp = sky.directLight();
                        sun.direction = math.vec3(-lamp.toward[0], -lamp.toward[1], -lamp.toward[2]);
                        sun.color = math.vec3(color[0] * lamp.light[0], color[1] * lamp.light[1], color[2] * lamp.light[2]);
                    } else if (self.atmosphere_frame) |*frame| {
                        const through = frame.sunlight();
                        sun.direction = math.vec3(-frame.sun[0], -frame.sun[1], -frame.sun[2]);
                        sun.color = math.vec3(color[0] * through[0], color[1] * through[1], color[2] * through[2]);
                    }
                }
                // Every later sun is shadowed through the first casting one's
                // map (`sample_sun_shadow`), so a dark one stays for them.
                const first_casting = light.cast_shadows and !sun_found;
                if (!dark or (first_casting and castingSunFollows(world, entities[index..]))) {
                    try self.builder.addLight(sun.light());
                    owners.appendAssumeCapacity(entity);
                }
                if (first_casting) {
                    sun_found = true;
                    sun_owner = entity;
                    self.frame_sun = sunSettings(world, light);
                }
            },
            .point => {
                const point = try arena.create(PointLight);
                point.* = .{ .position = transform.position, .color = color, .intensity = light.intensity, .range = light.range, .cast_shadows = light.cast_shadows, .number = number };
                try self.builder.addLight(point.light());
                owners.appendAssumeCapacity(entity);
            },
            .spot => {
                const spot = try arena.create(SpotLight);
                spot.* = .{
                    .position = transform.position,
                    .direction = transform.forward(),
                    .color = color,
                    .intensity = light.intensity,
                    .range = light.range,
                    .inner_cone = @cos(math.toRadians(light.inner_cone)),
                    .outer_cone = @cos(math.toRadians(light.outer_cone)),
                    .cast_shadows = light.cast_shadows,
                    .number = number,
                    .shadow_softness = light.shadow_softness,
                };
                try self.builder.addLight(spot.light());
                owners.appendAssumeCapacity(entity);
            },
        }
    }
    if (count == 0) {
        // An unlit scene would render black; give it the editor's default sun.
        const sun = try arena.create(DirectionalLight);
        sun.* = .{ .direction = math.vec3(-0.45, -1.0, -0.35), .color = math.vec3(1.0, 0.96, 0.9), .intensity = 1.5, .cast_shadows = true };
        try self.builder.addLight(sun.light());
    }
}

test {
    _ = @import("world_lighting_tests.zig");
    _ = @import("night_light_render_tests.zig");
}
