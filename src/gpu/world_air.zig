//! What a `WorldRenderer` does about the air (docs/RENDERING.md → "Air that
//! light shines through"): asks `gpu/air.zig` for this view's grid, puts its
//! atlas where the scene's shaders look it up, hands the pipeline the passes to
//! run after the shadows and the sky to draw behind it.
const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Camera = @import("../scene/camera/camera.zig").Camera;
const GpuLight = @import("../scene/light/light.zig").GpuLight;
const rendering_settings = @import("../project/rendering_settings.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const numbers = @import("../environment/air.zig");
const atmosphere = @import("../environment/atmosphere.zig");
const sky_model = @import("../environment/sky_model.zig");
const environment_maps = @import("environment_maps.zig");
const forward = @import("forward_pipeline.zig");
const pipeline_share = @import("pipeline_share.zig");
const cluster = @import("cluster.zig");
const shadow = @import("shadow_system.zig");
const adapter_class = @import("adapter_class.zig");
const air_mod = @import("air.zig");
const air_blocks = @import("air_blocks.zig");
const world_downfall = @import("world_downfall.zig");
const world_lighting = @import("world_lighting.zig");
const world_renderer = @import("world_renderer.zig");
const WorldRenderer = world_renderer.WorldRenderer;

/// The pictures drawn to be measured (`WorldRenderer.measured`): each goes on
/// from the one before it, so it costs what a window's frame does, and a
/// window's own air is left as it was.
const measured_view = std.math.maxInt(u32);

/// The view drawn frame after frame that this frame is of.
pub fn liveView(self: *const WorldRenderer) u32 {
    return if (self.measured) measured_view else self.air_view;
}

/// The band-0 basis constant: the first SH coefficient times it is the mean.
pub const mean_of_sh: f32 = 0.282095;

/// Everything the air keeps for a renderer; null in one that draws none.
pub const State = struct {
    air: air_mod.Air,
    /// The sky's own group 1, which holds the panorama the atlas displaced.
    sky_layout: wgpu.WGPUBindGroupLayout = null,
    sky_pipelines: [2]wgpu.WGPURenderPipeline = .{ null, null },
    sky_group: wgpu.WGPUBindGroup = null,
    sky_view: wgpu.WGPUTextureView = null,
    sky_generation: u32 = 0,

    pub fn deinit(self: *State) void {
        self.air.deinit();
        if (self.sky_group != null) wgpu.wgpuBindGroupRelease(self.sky_group);
        for (self.sky_pipelines) |pipeline| if (pipeline != null) pipeline_share.releaseRenderPipeline(pipeline);
        if (self.sky_layout != null) pipeline_share.releaseBindGroupLayout(self.sky_layout);
        self.* = undefined;
    }

    /// The sky for a frame drawn into `format`, over `panorama`.
    fn sky(self: *State, pipeline: *const forward.ForwardPipeline, hdr: bool, panorama: wgpu.WGPUTextureView, generation: u32) forward.SkyInstead {
        const device = self.air.device;
        if (self.sky_layout == null) {
            var entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
            entry.visibility = wgpu.WGPUShaderStage_Fragment;
            entry.texture.sampleType = wgpu.WGPUTextureSampleType_Float;
            entry.texture.viewDimension = wgpu.WGPUTextureViewDimension_2D;
            self.sky_layout = pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label("sky_air_bgl"), .entryCount = 1, .entries = &entry });
        }
        const slot = &self.sky_pipelines[@intFromBool(hdr)];
        if (slot.* == null) {
            const format = if (hdr) pipeline.hdr_format else pipeline.surface_format;
            slot.* = forward.createSkyPipeline(device, pipeline.scene_bind_group_layout, self.sky_layout, forward.sky_air_shader_src, format, if (hdr) "fs_sky_air_hdr" else "fs_sky_air");
        }
        // By generation too: a new view can stand at an old one's address.
        if (self.sky_group == null or self.sky_view != panorama or self.sky_generation != generation) {
            if (self.sky_group != null) wgpu.wgpuBindGroupRelease(self.sky_group);
            const entry = wgpu.WGPUBindGroupEntry{ .nextInChain = null, .binding = 0, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = panorama };
            self.sky_group = wgpu.wgpuDeviceCreateBindGroup(device, &.{ .nextInChain = null, .label = label("sky_air_bg"), .layout = self.sky_layout, .entryCount = 1, .entries = &entry });
            self.sky_view = panorama;
            self.sky_generation = generation;
        }
        return .{ .pipeline = slot.*, .group = self.sky_group };
    }
};

/// One frame, as the renderer knows it where the environment is bound.
pub const Input = struct {
    world: *const World,
    environment: *const components.Environment,
    maps: *const environment_maps.Prepared,
    camera: Camera,
    view_proj: math.Mat,
    target: *const world_renderer.ColorTarget,
    time: f32,
    settings: rendering_settings.Settings,
    lights: []const GpuLight,
    hdr: bool,
    /// Lines the scene is drawn with, fewer or more than `target` has under a
    /// render scale.
    drawn_height: u32,
    /// Onto which picture this frame's rain and snow are laid.
    drops: world_downfall.Onto = .{},
};

/// What the frame's `EnvUniforms` gets of it.
pub const Begun = struct {
    air: numbers.Lookup,
    sky: sky_model.Lookup,
};

/// **The full sky over this render's camera**, or null when the scene asks for
/// none; `self.atmosphere_frame` is known by now. Its tables are kept until the
/// air itself is another.
pub fn skyOf(self: *WorldRenderer, world: *const World) ?sky_model.Sky {
    const frame = if (self.atmosphere_frame) |*frame| frame else return null;
    const environment = components.environment_mod.active(world) orelse return null;
    if (environment.atmosphere_model != .full) return null;
    const tables = self.sky_tables orelse blk: {
        const made = self.allocator.create(sky_model.Tables) catch return null;
        made.air.ground = -1;
        self.sky_tables = made;
        break :blk made;
    };
    const air = sky_model.Air.of(frame);
    if (!std.meta.eql(tables.air, air)) tables.build(air);
    return .of(environment, frame, tables);
}

/// Whether the full sky's sun jumped since the frame before, which shows no
/// light of where it was: its maps and probes are waited for.
pub fn noteSun(self: *WorldRenderer, world: *const World) void {
    const environment = components.environment_mod.active(world);
    const now: ?[3]f32 = if (environment) |it|
        (if (it.sky == .atmosphere and it.atmosphere_model == .full) atmosphere.sunDirection(it.time_of_day, it.sun_tilt) else null)
    else
        null;
    self.sun_jumped = if (now != null and self.sun_before != null) sky_model.sunJumped(self.sun_before.?, now.?) else false;
    self.sun_before = now;
}

/// The maps' light brought from the moment they were made for to this one: a
/// sun that moves by less than a new build is worth still dims smoothly.
/// Answers how much brighter the sky is by now.
pub fn follow(sky: *const sky_model.Sky, maps: *environment_maps.Prepared) f32 {
    const then = maps.level orelse return 1;
    const now = sky.level();
    var brighter: f32 = 0;
    for (0..3) |channel| {
        const floor = 0.0015;
        const ratio = std.math.clamp((now[channel] + floor) / (then[channel] + floor), 0.1, 10);
        for (&maps.sh) |*coefficient| coefficient[channel] *= ratio;
        brighter += ratio / 3;
    }
    return brighter;
}

/// This frame's air, readied and bound in place of the environment's own maps,
/// and the numbers to pack for it; null when the scene has none, and then
/// nothing was bound.
pub fn begin(self: *WorldRenderer, input: Input) ?Begun {
    self.pipeline.after_shadows = null;
    self.pipeline.sky_instead = null;
    // A probe's capture is lit without it: its picture stands behind the air
    // of whatever view shows it.
    const fog = input.environment.air and !self.capturing;
    if (self.capturing and self.full_sky == null) return null;
    if ((!fog and self.full_sky == null) or input.target.width == 0 or input.target.height == 0) {
        off(self);
        return null;
    }
    if (self.air == null) self.air = .{ .air = .init(self.device, self.queue) };
    const state = &self.air.?;
    const projection = input.camera.projectionMatrix(@as(f32, @floatFromInt(input.target.width)) / @as(f32, @floatFromInt(input.target.height)));
    const planes = cluster.clipPlanes(projection);
    const eye: [4]f32 = input.camera.position();
    const ahead: [4]f32 = shadow.viewForward(input.camera.viewMatrix());
    const sky_scale = mean_of_sh * env_uniforms.skyIntensity(input.environment) * std.math.clamp(env_uniforms.finite(input.environment.ambient_intensity, 1), 0, 10);
    const mean = input.maps.sh[0];
    const begun = state.air.begin(.{
        .view = if (self.capturing) .capture else if (self.readback) .picture else .{ .live = liveView(self) },
        .size = .{ input.target.width, input.target.height },
        .world = input.world,
        .world_identity = input.world.write_revision >> 40,
        .matrices = &self.world_matrices,
        .environment = input.environment,
        .fog = fog,
        .sky = if (self.full_sky) |*sky| sky.tables else null,
        .quality = input.settings.air_quality orelse .auto,
        .time = input.time,
        .eye = eye[0..3].*,
        .forward = ahead[0..3].*,
        .view_proj = input.view_proj,
        .near = planes.near,
        .depth = depthOf(projection),
        .sun = sunOf(input.lights),
        .sky_light = .{ mean[0] * sky_scale, mean[1] * sky_scale, mean[2] * sky_scale },
        .probes = self.bounced.used != null,
        .bounces = if (self.bounced.used) |field| @backingInt(field.quality) else 0,
        .coming_in = if (self.bounced.used) |field| field.shows < 1 else false,
        .sun_map = if (sunCasts(input.lights)) .{ self.pipeline.sun_shadow_size, self.pipeline.sun_shadow_layers } else .{ 0, 0 },
        .behind = if (self.pipeline.watched and !self.pipeline.builder.alone) &self.pipeline.builder else null,
    }) orelse {
        off(self);
        return null;
    };
    // One number for both: the maps' and the atlas's.
    const generation = input.maps.generation *% 0x9E3779B1 +% begun.generation;
    self.pipeline.bindEnvironmentMaps(input.maps.specular, begun.atlas, input.maps.brdf_lut, generation);
    self.pipeline.after_shadows = .{ .context = &state.air, .record = recordAir };
    self.pipeline.sky_instead = state.sky(&self.pipeline, input.hdr, input.maps.background orelse self.pipeline.env_placeholder.view, input.maps.generation);
    return .{
        .air = begun.lookup,
        .sky = if (self.full_sky != null) sky_model.lookup(input.environment, &self.atmosphere_frame.?, begun.sky_row, planes.far) else .{},
    };
}

/// The picture an HDRI sky shows in this frame, where the sky pass has it from:
/// with air, the air's atlas stands where it was.
pub fn panoramaOf(self: *const WorldRenderer) wgpu.WGPUTextureView {
    if (self.pipeline.sky_instead != null) if (self.air) |*state| return state.sky_view;
    return self.pipeline.env_views[1];
}

/// What `projection` makes of a view depth: the first of these and the second divided by it, or times it where a
/// thing is drawn as large far away as near by.
fn depthOf(projection: math.Mat) [2]f32 {
    const by_depth = projection[2][3];
    if (by_depth == 0) return .{ projection[3][2], @abs(projection[2][2]) };
    return .{ projection[2][2] / by_depth, projection[3][2] };
}

/// Have the workers make what the fog of `world` asks the sun's blocks through, before its first frame and beside
/// all else that it is drawn through. Whether they do.
pub fn warm(self: *WorldRenderer, world: *const World, settings: rendering_settings.Settings) bool {
    const environment = components.environment_mod.active(world) orelse return false;
    const builder = &self.pipeline.builder;
    if (!environment.air or builder.alone or !world_lighting.sunCasts(world)) return false;
    const quality: numbers.Quality = settings.air_quality orelse .auto;
    const rows = quality.grid(!adapter_class.isOwnCard()).height;
    if (air_blocks.acrossOf(world_lighting.sunMapSize(world), rows) == 0) return false;
    if (self.air == null) self.air = .{ .air = .init(self.device, self.queue) };
    self.air.?.air.probes = self.pipeline.probes;
    self.air.?.air.orderBlocks(builder);
    return true;
}

/// This frame's shadow maps are planned, and with them it is known which
/// casters moved.
pub fn plannedShadows(self: *WorldRenderer, lights: []const GpuLight) void {
    const moves = &self.kept.table.throwers.moves;
    // Time goes on in a frame that kept nothing and so told of no caster, but not with each face of a probe.
    if (!self.capturing and !self.shadow_maps.choosing) moves.next();
    if (self.air) |*state| state.air.heard(moves, lights);
}

/// The sun's map is drawn in this frame, air or none, as `frame` has it. Not a probe's: its pictures have no
/// fog, and the window draws all of its own map again after them.
pub fn drewSun(self: *WorldRenderer, frame: *const shadow.ShadowFrameData) void {
    if (self.capturing) return;
    const state = if (self.air) |*held| held else return;
    if (!frame.has_directional) return;
    const kept = &self.shadow_maps;
    const side: i32 = @intCast(self.pipeline.sun_shadow_size);
    var maps: [air_blocks.most_layers]air_blocks.Map = undefined;
    const count = @min(frame.cascade_count, self.pipeline.sun_shadow_layers, maps.len);
    for (maps[0..count], frame.cascades[0..count], 0..) |*map, *cascade, index| {
        const own = if (kept.work != null) &kept.suns[index].?.anchor else cascade;
        map.* = .{
            .view_proj = own.view_proj,
            .window = if (kept.work != null) kept.windows[index] else .square(@intCast(side)),
            .center = own.center,
            .texel = own.texel_world,
            .depth = own.depth_range,
        };
    }
    if (kept.work) |*work| state.air.blocks.drew(maps[0..count], &frame.cascade_splits, &work.sun_other, &work.sun_moving) else state.air.blocks.drew(maps[0..count], &frame.cascade_splits, &@splat(null), &@splat(&.{}));
}

/// No air this frame: what it held is given back, and the scene's bind group
/// no longer names it.
pub fn off(self: *WorldRenderer) void {
    self.pipeline.after_shadows = null;
    self.pipeline.sky_instead = null;
    const state = if (self.air) |*held| held else return;
    if (!state.air.holdsMemory()) return;
    self.pipeline.bindEnvironmentMaps(self.pipeline.env_views[0], null, self.pipeline.env_views[2], self.pipeline.env_generation +% 1);
    state.air.release();
}

fn recordAir(context: *anyopaque, encoder: wgpu.WGPUCommandEncoder, pipeline: *const forward.ForwardPipeline) void {
    const air: *air_mod.Air = @ptrCast(@alignCast(context));
    air.record(encoder, pipeline);
}

/// The first directional light: the one with the shadows.
pub fn sunOf(lights: []const GpuLight) numbers.Sun {
    for (lights) |light| {
        if (light.dir_w != 0) continue;
        const along = [3]f32{ light.dir_x, light.dir_y, light.dir_z };
        const length = @sqrt(along[0] * along[0] + along[1] * along[1] + along[2] * along[2]);
        if (!(length > 1e-6)) continue;
        const strength = light.col_w;
        return .{
            .toward = .{ -along[0] / length, -along[1] / length, -along[2] / length },
            .light = .{ light.col_r * strength, light.col_g * strength, light.col_b * strength },
        };
    }
    return .{};
}

/// Whether a sun has a map this frame.
fn sunCasts(lights: []const GpuLight) bool {
    for (lights) |light| if (light.dir_w == 0 and shadow.castsShadows(light)) return true;
    return false;
}

fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

test {
    _ = @import("air.zig");
    _ = @import("sky_render_tests.zig");
    _ = @import("joined_parts_render_tests.zig");
}
