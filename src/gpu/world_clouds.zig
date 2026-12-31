//! What a `WorldRenderer` does about the clouds (docs/RENDERING.md →
//! "Clouds"): asks which stand there this frame, tells every surface and every
//! cell of air their shade, dims the light from all around under them, has
//! `gpu/clouds.zig` walk them and lays that over the sky and the solid things.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const sky_clouds = @import("../environment/clouds.zig");
const cloud_cover = @import("../environment/cloud_cover.zig");
const atmosphere = @import("../environment/atmosphere.zig");
const forward = @import("forward_pipeline.zig");
const pipeline_share = @import("pipeline_share.zig");
const shadow = @import("shadow_system.zig");
const air_numbers = @import("../environment/air.zig");
const world_air = @import("world_air.zig");
const clouds_mod = @import("clouds.zig");
const world_renderer = @import("world_renderer.zig");
const WorldRenderer = world_renderer.WorldRenderer;

/// Metres to the farthest clouds: there the air has long taken them.
const farthest: f32 = 90_000;

/// Everything the clouds keep for a renderer; null in one that draws none.
pub const State = struct {
    clouds: clouds_mod.Clouds,
    /// The layer over the scene: straight into the picture, and before its
    /// screen effects.
    over: [2]wgpu.WGPURenderPipeline = .{ null, null },

    pub fn deinit(self: *State) void {
        self.dropOver();
        self.clouds.deinit();
        self.* = undefined;
    }

    fn dropOver(self: *State) void {
        for (&self.over) |*pipeline| {
            if (pipeline.* != null) pipeline_share.releaseRenderPipeline(pipeline.*);
            pipeline.* = null;
        }
    }

    fn overFor(self: *State, pipeline: *const forward.ForwardPipeline, hdr: bool) wgpu.WGPURenderPipeline {
        const slot = &self.over[@intFromBool(hdr)];
        if (slot.* == null) {
            const format = if (hdr) pipeline.hdr_format else pipeline.surface_format;
            slot.* = forward.createSkyPipelineWith(self.clouds.device, pipeline.scene_bind_group_layout, self.clouds.overLayout(), layer_source, format, if (hdr) "fs_clouds_hdr" else "fs_clouds", .over);
        }
        return slot.*;
    }
};

const layer_source = forward.sky_shader_src ++ @embedFile("../shaders/cloud_layer.wgsl");

/// This frame's clouds, readied and told to `uniforms`, which hold everything
/// else of the environment by now. A scene with none is left as it is.
pub fn begin(self: *WorldRenderer, input: world_air.Input, uniforms: *env_uniforms.EnvUniforms) void {
    self.pipeline.before_main = null;
    self.pipeline.over_sky = null;
    self.sun_through = 1;
    // A picture of a sky has its own, and they would not be where these are.
    const drawn = input.environment.sky != .hdri and input.target.width != 0 and input.target.height != 0;
    const sky = (if (drawn) sky_clouds.of(input.world, input.time) else null) orelse return off(self);
    if (self.clouds == null) self.clouds = .{ .clouds = .init(self.device, self.queue) };
    const state = &self.clouds.?;
    if (state.clouds.broken) return;

    const planet = world_renderer.planetOf(input.world, &self.world_matrices);
    const ground: cloud_cover.Ground = if (planet) |found| .{ .centre = found.center, .radius = @max(env_uniforms.finite(found.radius, 1), 1) } else .flat(input.world);
    const closed = cloud_cover.closed(&sky);
    const around = lightAround(input.maps.sh[0], env_uniforms.skyIntensity(input.environment), closed);
    const eye: [4]f32 = input.camera.position();
    const stands = standing(eye[0..3].*, ground);
    const sun = sunFor(self, &input);
    const veil = cloud_cover.veil(&sky, stands.height);
    const aspect = @as(f32, @floatFromInt(input.target.width)) / @as(f32, @floatFromInt(input.target.height));
    const ahead: [4]f32 = shadow.viewForward(input.camera.viewMatrix());
    const far = farthest + 6 * @max(stands.height - sky.top, 0);
    const frame = clouds_mod.Frame{
        .view = if (self.capturing) .capture else if (self.readback) .picture else .{ .live = world_air.liveView(self) },
        .size = .{ input.target.width, input.target.height },
        .world_identity = input.world.write_revision >> 40,
        .quality = input.settings.cloud_quality orelse .auto,
        .time = input.time,
        .forward = ahead[0..3].*,
        .view_proj = math.matToColMajor(input.view_proj),
        .params = .{
            // Where the camera is stays out of its rays (`clouds.wgsl`).
            .inv_view_proj = math.matToColMajor(zm.inverse(env_uniforms.skyProjection(input.camera.viewMatrix(), input.camera.projectionMatrix(aspect)))),
            .eye = .{ eye[0], eye[1], eye[2], stands.height },
            .up = .{ stands.up[0], stands.up[1], stands.up[2], if (ground.radius > 0) ground.radius else atmosphere.earth_ground_radius },
            .sun = .{ sun.toward[0], sun.toward[1], sun.toward[2], far },
            .sun_light = .{ sun.light[0], sun.light[1], sun.light[2], 0 },
            .sky_light = .{ around[0], around[1], around[2], 0 },
            .ground_light = .{ around[0] * 0.25, around[1] * 0.25, around[2] * 0.25, 0 },
            .color = .{ sky.color[0], sky.color[1], sky.color[2], veil },
        },
    };
    const begun = state.clouds.begin(&frame) orelse {
        state.dropOver();
        return;
    };
    self.pipeline.before_main = .{ .context = &state.clouds, .record = recordClouds };
    self.pipeline.over_sky = .{ .pipeline = state.overFor(&self.pipeline, input.hdr), .group = begun.group };

    uniforms.clouds = cloud_cover.lookup(&sky, ground);
    // What lights the shade and what water mirrors: the clouds that are seen,
    // not the sky over them.
    const high = sun.toward[0] * stands.up[0] + sun.toward[1] * stands.up[1] + sun.toward[2] * stands.up[2];
    const under = cloud_cover.under(&sky, &uniforms.clouds, sun.light, high, around, .{ around[0] * 0.25, around[1] * 0.25, around[2] * 0.25 });
    const shut = cloud_cover.shut(&sky, stands.height);
    cloud_cover.overcast(&uniforms.sh, &under, stands.up, shut);
    uniforms.clouds_under = .{ under.light[0], under.light[1], under.light[2], shut };
    uniforms.fog_params2[3] = under.gain;
    uniforms.fog_params2[1] = 0.8 * veil;
    const lit = cloud_cover.meanShade(&sky);
    self.sun_through = lit;
    for (uniforms.air.ambient[0..3], uniforms.air.sun_color[0..3]) |*ambient, *direct| {
        ambient.* *= 1 - 0.55 * closed;
        // Past the air's grid nothing asks which of its places are in shadow.
        direct.* *= lit;
    }
}

/// No clouds this frame: what they held is given back.
pub fn off(self: *WorldRenderer) void {
    self.pipeline.before_main = null;
    self.pipeline.over_sky = null;
    self.sun_through = 1;
    const state = if (self.clouds) |*held| held else return;
    if (!state.clouds.holdsMemory()) return;
    state.dropOver();
    state.clouds.release();
}

fn recordClouds(context: *anyopaque, encoder: wgpu.WGPUCommandEncoder, pipeline: *const forward.ForwardPipeline) void {
    const clouds: *clouds_mod.Clouds = @ptrCast(@alignCast(context));
    clouds.record(encoder, pipeline);
}

/// The frame did not reach the card, nor did what it made for the clouds.
pub fn lost(self: *WorldRenderer) void {
    if (self.clouds) |*state| state.clouds.lost();
}

/// The mean light of the sky over the clouds, from the maps' first coefficient.
/// Half of its colour is lost among so much water, more of it in a closed sky.
fn lightAround(mean: [3]f32, intensity: f32, closed: f32) [3]f32 {
    var light: [3]f32 = undefined;
    for (&light, mean) |*channel, coefficient| channel.* = @max(env_uniforms.finite(coefficient, 0) * world_air.mean_of_sh * intensity, 0);
    const grey = (light[0] + light[1] + light[2]) / 3;
    for (&light) |*channel| channel.* += (grey - channel.*) * (0.5 + 0.4 * closed);
    return light;
}

const Standing = struct {
    height: f32,
    up: [3]f32,
};

/// How high the camera is over the ground, and which way is up there.
fn standing(eye: [3]f32, ground: cloud_cover.Ground) Standing {
    if (ground.radius <= 0) return .{ .height = ground.heightOf(eye), .up = .{ 0, 1, 0 } };
    const from = [3]f32{ eye[0] - ground.centre[0], eye[1] - ground.centre[1], eye[2] - ground.centre[2] };
    const radius = @sqrt(from[0] * from[0] + from[1] * from[1] + from[2] * from[2]);
    if (!(radius > 1e-3)) return .{ .height = -ground.radius, .up = .{ 0, 1, 0 } };
    return .{ .height = radius - ground.radius, .up = .{ from[0] / radius, from[1] / radius, from[2] / radius } };
}

/// The sun that lights the clouds: the scene's, else the sky's own.
fn sunFor(self: *const WorldRenderer, input: *const world_air.Input) air_numbers.Sun {
    const sun = world_air.sunOf(input.lights);
    if (sun.light[0] + sun.light[1] + sun.light[2] > 0) return sun;
    const frame = if (self.atmosphere_frame) |*frame| frame else return sun;
    const through = frame.sunlight();
    return .{ .toward = frame.sun, .light = .{ through[0] * 3, through[1] * 3, through[2] * 3 } };
}

test {
    _ = @import("clouds.zig");
}

test "a camera's height is over the flat ground or over the planet it stands on" {
    const flat = standing(.{ 5, 12, 7 }, .{});
    try std.testing.expectEqual(@as(f32, 12), flat.height);
    const far = standing(.{ 0, 100, 330 }, .{ .centre = .{ 0, 100, 0 }, .radius = 300 });
    try std.testing.expectApproxEqAbs(@as(f32, 30), far.height, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 1), far.up[2], 1e-6);
    try std.testing.expect(standing(.{ 0, 0, 0 }, .{ .radius = 10 }).height == -10);
}
