//! Water one sees into, in the world's frame (docs/RENDERING.md → "Water one
//! sees into"): which of the frame's waters it is, and what they are looked
//! into with, right before each is drawn in its place among the blended meshes.
//! `world_terrain.zig` finds every `Water` and queues that place;
//! `water_pipeline.zig` has the card's side.
const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const forward = @import("forward_pipeline.zig");
const water_pipeline = @import("water_pipeline.zig");
const water_rays = @import("water_rays.zig");
const water_shader = @import("water_shader.zig");
const world_camera = @import("world_camera.zig");
const gpu_types = @import("gpu_types.zig");
const culling = @import("culling.zig");
const wading = @import("../water/water.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const GpuLight = @import("../scene/light/light.zig").GpuLight;
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;

const Surface = water_pipeline.Surface;
const finite = world_camera.finite;

/// The least a water one sees into lets through, whatever its opacity: it is a
/// blended surface, drawn after what stands in it.
pub const most_opaque: f32 = 0.98;

/// One of them in this frame.
const Look = struct {
    surface: *Surface,
    /// Its component, for as long as the frame is drawn.
    water: *const components.Water,
    color: [4]f32,
    look: [4]f32,
    wind: [4]f32,
    plane: wading.Plane,
    /// Whoever wades in it, or null.
    waded: ?*const wading.system.Instance,
    waves: [3]components.water_mod.Wave,
    /// How far under and over its rest its surface may be, metres.
    reach: [2]f32,
    roughness: f32,
    /// How far over the surface the ground is wet, metres, and how dark that is.
    strip: f32,
    /// Metres down to its floor, under which it is dry.
    deep: f32,
    wetness: f32,
    /// The camera is over it.
    from_above: bool,
    /// Farther than any of it is.
    past: f32,

    /// Whether a file of the project's draws it.
    fn isOwn(self: *const Look) bool {
        return self.water.shader_len > 0;
    }
};

/// This frame's, in the order they were collected.
pub const Looks = struct {
    list: std.ArrayList(Look) = .empty,
    /// Room to make a square of ripples ready in, from the first there is.
    staging: ?*[wading.ripples.count]wading.ripples.Texel = null,
    /// The one the camera is in, drawn or not.
    under: ?Look = null,
    /// The light of the sky on something small and white, `skyLight`.
    sky: [3]f32 = no_sky,

    pub fn deinit(self: *Looks, allocator: std.mem.Allocator) void {
        self.list.deinit(allocator);
        if (self.staging) |staging| allocator.destroy(staging);
    }

    pub fn any(self: *const Looks) bool {
        return self.list.items.len > 0 or self.under != null;
    }

    /// How far off something blended at `place` is for the order it is drawn in,
    /// being `depth` metres away: what is on the other side of a water than the
    /// camera is drawn before it, and seen through it.
    pub fn depthOf(self: *const Looks, place: math.Vec, depth: f32) f32 {
        var out = depth;
        for (self.list.items) |*look| {
            const at = look.plane.within(.{ place[0], place[1], place[2] });
            if (look.plane.holds(at[0], at[2], 0) and (at[1] > 0) != look.from_above) out = @max(out, look.past + depth);
        }
        return out;
    }
};

/// The picture they are drawn over, and how it was taken.
pub const Scene = struct {
    picture: wgpu.WGPUTextureView,
    width: u32,
    height: u32,
    hdr: bool,
    /// The matrix the scene was drawn with, the frame's shift in it.
    view_proj: math.Mat,
    /// The camera's own half of that, and what undoes it with the camera's turn: from
    /// clip space to metres from the eye. With where the camera stands in it, 32 bits
    /// would lose twice as much of a depth kilometres from the world's middle.
    lens: math.Mat,
    from_clip: math.Mat,
    eye: math.Vec,
    forward: math.Vec,
    lights: []const GpuLight,
};

/// The `Water` on `entity` is water one sees into: it is `drawn`, and then its draw
/// was queued last, or it is out of the picture, and the camera may be in it all the
/// same. `surface` is its grid's, made here when it has none.
pub fn note(self: *WorldRenderer, surface: *?*Surface, world: *const World, entity: Entity, model: math.Mat, albedo: math.Vec, camera_pos: math.Vec, drawn: bool) !void {
    const water = world.getComponent(entity, components.Water) orelse return;
    const plane = wading.Plane.of(model, water, self.frame_time) orelse return;
    const eye = plane.within(.{ camera_pos[0], camera_pos[1], camera_pos[2] });
    const waves = components.water_mod.waves(.steady, water);
    // The lens is not a point: half in and half out of it is in it. A project's own
    // file draws what one sees from down there too.
    const under = water.shader_len == 0 and plane.holds(eye[0], eye[2], 0) and eye[1] > -deepOf(water) and eye[1] < plane.lift(&waves, eye[0], eye[2], self.frame_time) + 0.4;
    const pending = if (drawn) &self.translucent.items[self.translucent.items.len - 1] else null;
    // A project's own shader draws it as it likes.
    if (pending) |queued| if (queued.draw.custom != null) return;
    if (pending == null and !under) return;
    if (surface.* == null) {
        const made = try self.allocator.create(Surface);
        made.* = .{};
        surface.* = made;
    }
    const angle = finite(water.direction, 0) * (std.math.pi / 180.0);
    const middle = math.vec3(plane.middle[0], plane.middle[1], plane.middle[2]);
    const past = math.length3(middle - camera_pos)[0] + @sqrt(plane.half[0] * plane.half[0] + plane.half[1] * plane.half[1]) + 1;
    const look: Look = .{
        .surface = surface.*.?,
        .water = water,
        .color = .{ albedo[0], albedo[1], albedo[2], std.math.clamp(water.clarity, 0.01, 1000) },
        .look = .{ share(water.foam, 0.6) * breaks(water), std.math.clamp(finite(water.foam_width, 0.35), 0.01, 100), share(water.chop, 0.35), share(water.caustics, 0.6) },
        .wind = .{ @cos(angle), @sin(angle), 0, 0 },
        .plane = plane,
        .waded = if (world.getComponent(entity, wading.Handle)) |handle| handle.instance else null,
        .waves = waves,
        .reach = .{ reachOf(water)[0] * plane.scale[1], reachOf(water)[1] * plane.scale[1] },
        .roughness = share(water.roughness, 0.08),
        .strip = 0.05 + 0.6 * @max(finite(water.wave_height, 0), 0) * plane.scale[1],
        .deep = deepOf(water),
        .wetness = share(water.wetness, 0.6),
        .from_above = eye[1] > 0,
        .past = past,
    };
    if (under) self.looks.under = look;
    const queued = pending orelse return;
    try self.looks.list.append(self.allocator, look);
    // What flies over it is before it, wherever its middle is.
    queued.depth = past;
    queued.draw.water = surface.*;
    queued.draw.layers = .empty;
    queued.draw.surface = .empty;
}

/// How much of its foam a water has by its waves, 0 to 1: none where it is still, for
/// foam is what waves leave that break.
fn breaks(water: *const components.Water) f32 {
    const reach = reachOf(water);
    const part = std.math.clamp((reach[0] + reach[1] - 0.045) / 0.025, 0, 1);
    return part * part * (3 - 2 * part);
}

/// Metres of water under its surface.
fn deepOf(water: *const components.Water) f32 {
    return @max(finite(water.depth, 50), 0);
}

/// How far under and over its rest the surface of `water` may be, in its entity's
/// own metres.
pub fn reachOf(water: *const components.Water) [2]f32 {
    const waves = @max(finite(water.wave_height, 0), 0) * 0.5 + 0.01;
    if (water.shader_len == 0) return @splat(waves);
    return .{ @max(finite(water.shader_reach[0], 0), waves), @max(finite(water.shader_reach[1], 0), waves) };
}

fn share(value: f32, otherwise: f32) f32 {
    return std.math.clamp(finite(value, otherwise), 0, 1);
}

/// Before the first of the frame's blended draws: the ground each water has wetted.
/// And a camera that is under one with its surface out of the picture, straight down,
/// has nothing to wait for.
pub fn begin(self: *WorldRenderer, scene: Scene) void {
    if (!self.looks.any()) return;
    for (self.looks.list.items) |*look| wetGround(self, look, scene);
    const under = &(self.looks.under orelse return);
    for (self.looks.list.items) |look| if (look.surface == under.surface) return;
    wetGround(self, under, scene);
    lookFromBelow(self, under, scene);
}

fn wetGround(self: *WorldRenderer, look: *const Look, scene: Scene) void {
    if (look.wetness <= 0) return;
    const eye: [4]f32 = scene.eye;
    self.pipeline.water.passes.drawWet(&self.pipeline, scene.picture, &.of(&look.plane, math.matToColMajor(scene.from_clip), eye[0..3].*, look.strip, look.deep, look.wetness), scene.hdr);
}

/// `draws`, a run of the frame's blended meshes, with each water among them in its
/// place: over a copy of the picture as it is by then, so what is behind it is seen
/// through it. How many passes that took.
pub fn drawAmong(self: *WorldRenderer, draws: []const forward.DrawCommand, scene: Scene) u32 {
    var count: u32 = 0;
    var first: usize = 0;
    // What was drawn since the copy that the last water of this run looked through.
    var drawn: ?water_pipeline.Region = .all(scene.width, scene.height);
    if (self.looks.list.items.len > 0) for (draws, 0..) |draw, index| {
        const surface = draw.water orelse continue;
        if (index > first) {
            self.pipeline.renderTranslucent(scene.picture, draws[first..index], scene.hdr);
            drawn = .all(scene.width, scene.height);
            count += 1;
        }
        first = index + 1;
        const look = for (self.looks.list.items) |*each| {
            if (each.surface == surface) break each;
        } else continue;
        const region = regionOf(look, scene) orelse continue;
        // Two ponds beside each other see nothing of each other.
        if (drawn) |changed| if (changed.meets(region)) {
            takeBehind(self, scene);
            drawn = null;
        };
        if (!drawSurface(self, look, scene, region)) continue;
        drawn = if (drawn) |changed| changed.with(region) else region;
        count += 1;
    };
    if (first < draws.len) {
        self.pipeline.renderTranslucent(scene.picture, draws[first..], scene.hdr);
        count += 1;
    }
    // With the surface among them that the camera is under, all that one sees from
    // there is seen through its water.
    if (self.looks.under) |*under| for (draws) |draw| {
        if (draw.water != under.surface) continue;
        lookFromBelow(self, under, scene);
        count += 1;
        break;
    };
    return count;
}

/// False where it is not drawn: its file is being made still.
fn drawSurface(self: *WorldRenderer, look: *const Look, scene: Scene, region: water_pipeline.Region) bool {
    const pipelines = &self.pipeline.water;
    const numbers = numbersOf(self, look, scene);
    const own = self.water_shaders.pipelineFor(self, look.water, scene.hdr);
    if (own == null and look.isOwn() and !self.water_shaders.gaveUp(look.water)) return false;
    const group = pipelines.groupOf(self.device, self.queue, look.surface, &numbers, water_shader.Files.picturesOf(self, look.water));
    defer wgpu.wgpuBindGroupRelease(group);
    pipelines.draw(&self.pipeline, scene.picture, own orelse pipelines.own(&self.pipeline, .over, scene.hdr), group, region);
    return true;
}

fn lookFromBelow(self: *WorldRenderer, under: *const Look, scene: Scene) void {
    const pipelines = &self.pipeline.water;
    takeBehind(self, scene);
    const numbers = numbersOf(self, under, scene);
    const group = pipelines.groupOf(self.device, self.queue, under.surface, &numbers, water_shader.Files.picturesOf(self, under.water));
    defer wgpu.wgpuBindGroupRelease(group);
    pipelines.passes.drawBelow(&self.pipeline, scene.picture, group, scene.hdr);
}

fn takeBehind(self: *WorldRenderer, scene: Scene) void {
    self.pipeline.water.takeBehind(&self.pipeline, scene.picture, scene.width, scene.height, !scene.hdr);
}

/// The rectangle of the picture that holds all of the surface; null for none. All of
/// it for a file of the project's, which may paint the dry land as well.
fn regionOf(look: *const Look, scene: Scene) ?water_pipeline.Region {
    const all: water_pipeline.Region = .all(scene.width, scene.height);
    if (look.isOwn()) return all;
    var low = [2]f32{ std.math.inf(f32), std.math.inf(f32) };
    var high = [2]f32{ -std.math.inf(f32), -std.math.inf(f32) };
    for (0..8) |corner| {
        const place = look.plane.outside(.{
            if (corner & 1 != 0) look.plane.half[0] else -look.plane.half[0],
            if (corner & 2 != 0) look.reach[1] else -look.reach[0],
            if (corner & 4 != 0) look.plane.half[1] else -look.plane.half[1],
        });
        const clip = math.mul(math.vec4(place[0], place[1], place[2], 1), scene.view_proj);
        // It goes past the camera.
        if (!(clip[3] > 1e-3) or !(clip[2] >= 0)) return all;
        const at = [2]f32{ (clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(scene.width)), (0.5 - clip[1] / clip[3] * 0.5) * @as(f32, @floatFromInt(scene.height)) };
        for (&low, &high, at) |*least, *most, lane| {
            least.* = @min(least.*, lane);
            most.* = @max(most.*, lane);
        }
    }
    const left = pixelIn(low[0] - 1, scene.width);
    const top = pixelIn(low[1] - 1, scene.height);
    const right = pixelIn(high[0] + 2, scene.width);
    const bottom = pixelIn(high[1] + 2, scene.height);
    if (right <= left or bottom <= top) return null;
    return .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
}

fn pixelIn(place: f32, most: u32) u32 {
    return @trunc(std.math.clamp(finite(place, 0), 0, @as(f32, @floatFromInt(most))));
}

/// How steep a file's own surface is taken to be where the eye looks for it. What is
/// steeper is found all the same, but for a crest thinner than a step.
const own_steepness: f32 = 1.4;

/// The steps of `water_meets`. The engine's waves are known to be no steeper than
/// they are, so each step may be as long as that leaves free. A file's surface may
/// have no water at one place and a wall of it at the next: over it, steps grow from
/// short ones.
fn marchOf(look: *const Look) [4]f32 {
    if (!look.isOwn()) return .{ 0.02 * look.reach[1], 0.004, 0.016 * look.reach[1], 1e6 };
    const high = std.math.clamp(look.reach[1], 0.05, 5);
    return .{ 0.05 * high, 0.012, 0.016 * high, 1.5 };
}

fn numbersOf(self: *WorldRenderer, look: *const Look, scene: Scene) water_pipeline.Numbers {
    const wide: f32 = @floatFromInt(scene.width);
    const high: f32 = @floatFromInt(scene.height);
    const rays = water_rays.of(scene.view_proj, scene.eye, scene.forward, scene.height);
    const place = water_pipeline.Place.of(&look.plane, &look.waves, self.frame_time);
    const current = look.plane.turnedBack(.{ finite(look.water.current[0], 0), 0, finite(look.water.current[1], 0) });
    const drift = look.surface.drift.at(.{ current[0], current[2] }, self.frame_time);
    var numbers = water_pipeline.Numbers{
        .from_clip = math.matToColMajor(scene.from_clip),
        .size = .{ wide, high, 1 / wide, 1 / high },
        .color = look.color,
        .look = look.look,
        .wind = .{ look.wind[0], look.wind[1], drift[0], drift[1] },
        .sun = sunOf(scene.lights),
        .forward = .{ scene.forward[0], scene.forward[1], scene.forward[2], 0 },
        .deep = water_rays.depthOf(scene.lens),
        .near = rays.near,
        .far = rays.far,
        .over = place.over,
        .along = place.along,
        .across = place.across,
        .waves = place.waves,
        .reach = .{ look.plane.half[0], look.plane.half[1], look.reach[0], look.reach[1] },
        .march = marchOf(look),
        .lens = .{ rays.pixel[0], rays.pixel[1], look.roughness, if (look.isOwn()) own_steepness else place.steepest + 0.001 },
    };
    for (look.water.shader_values[0..@min(look.water.shader_value_count, components.water_mod.most_values)], 0..) |number, lane| {
        numbers.values[lane] = finite(number.value, 0);
    }
    if (look.waded) |waded| if (!waded.field.still) putRipples(self, look, &waded.field, &numbers);
    return numbers;
}

/// The ripples of `look` onto the card, and where they lie into `numbers`.
fn putRipples(self: *WorldRenderer, look: *const Look, field: *const wading.ripples.Field, numbers: *water_pipeline.Numbers) void {
    if (self.looks.staging == null) self.looks.staging = self.allocator.create([wading.ripples.count]wading.ripples.Texel) catch return;
    look.surface.putRipples(self.device, self.queue, field, self.looks.staging.?);
    const wide = field.width();
    const from = field.start();
    numbers.ripples_x = along(look.plane.right, look.plane.middle, from[0], wide);
    numbers.ripples_z = along(look.plane.ahead, look.plane.middle, from[1], wide);
    numbers.ripples = .{ wide, field.cell, 1.0 / @as(f32, @floatFromInt(wading.ripples.side)), 1 };
}

/// What turns a point of the world into how far along `way` it is, as a share of
/// `wide` metres that begin `from` metres from `middle`.
fn along(way: [3]f32, middle: [3]f32, from: f32, wide: f32) [4]f32 {
    const there = way[0] * middle[0] + way[1] * middle[1] + way[2] * middle[2];
    return .{ way[0] / wide, way[1] / wide, way[2] / wide, (-there - from) / wide };
}

/// Where a scene with no `Environment` gets its light from: `scene.ambient`.
const no_sky: [3]f32 = @splat(0.18);

/// The light `environment` throws on something from everywhere, about.
pub fn skyLight(environment: ?*const components.Environment) [3]f32 {
    const sky = environment orelse return no_sky;
    const strength = @max(finite(sky.sky_intensity, 1) * finite(sky.ambient_intensity, 1), 0);
    const one: [4]f32 = sky.sky_color;
    const zenith: [4]f32 = sky.zenith_color;
    const horizon: [4]f32 = sky.horizon_color;
    var out: [3]f32 = undefined;
    for (&out, 0..) |*lane, channel| {
        const over = if (sky.sky == .color) one[channel] else 0.4 * zenith[channel] + 0.6 * horizon[channel];
        lane.* = @max(finite(over, 0.2), 0) * strength;
    }
    return out;
}

/// The drops in the air over each water one sees into, as the instances of one run
/// of billboards: how many.
pub fn addDrops(self: *WorldRenderer, lights: []const GpuLight) !u32 {
    if (!self.looks.any()) return 0;
    const sun = sunOf(lights);
    var white = self.looks.sky;
    if (sun[3] >= 0) {
        const light = &lights[@intFromFloat(sun[3])];
        const strength = light.col_w / std.math.pi * (0.35 + 0.65 * @max(sun[1], 0));
        for (&white, [3]f32{ light.col_r, light.col_g, light.col_b }) |*lane, color| lane.* += color * strength;
    }
    for (&white) |*lane| lane.* = @min(lane.* * 0.9, 8);
    const began = self.particle_instances.items.len;
    for (self.looks.list.items) |*look| {
        const waded = look.waded orelse continue;
        for (waded.drops.shown()) |*drop| {
            const at = look.plane.outside(drop.at);
            const place = math.vec3(at[0], at[1], at[2]);
            const wide = drop.width();
            if (self.cull_view) |view| if (!view.intersects(culling.billboardBox(place, wide * 0.5, wide * 0.5))) continue;
            try self.particle_instances.append(self.allocator, gpu_types.ParticleInstance.init(place, wide, math.vec4(white[0], white[1], white[2], drop.opacity()), 0));
        }
    }
    return @intCast(self.particle_instances.items.len - began);
}

/// Towards the first sun among `lights` and which it is; less than 0 with none.
fn sunOf(lights: []const GpuLight) [4]f32 {
    for (lights, 0..) |light, index| {
        if (light.dir_w != 0 or light.col_w <= 0) continue;
        const towards = math.normalize3(math.vec3(-light.dir_x, -light.dir_y, -light.dir_z));
        return .{ towards[0], towards[1], towards[2], @floatFromInt(index) };
    }
    return .{ 0, 1, 0, -1 };
}

test "the first sun that shines is the one whose light plays on the floor" {
    const lamp = GpuLight{ .dir_w = 1, .col_w = 5 };
    const dark = GpuLight{ .dir_y = -1, .col_w = 0 };
    const sun = GpuLight{ .dir_x = 3, .dir_y = -4, .col_w = 2 };
    try std.testing.expect(sunOf(&.{ lamp, dark })[3] < 0);
    const found = sunOf(&.{ lamp, dark, sun });
    try std.testing.expectEqual(@as(f32, 2), found[3]);
    try std.testing.expectApproxEqAbs(@as(f32, -0.6), found[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), found[1], 1e-6);
}

test {
    _ = @import("water_look_render_tests.zig");
    _ = @import("water_bent_render_tests.zig");
    _ = @import("water_wade_render_tests.zig");
    _ = @import("water_below_render_tests.zig");
    _ = @import("water_below.zig");
    _ = @import("water_rays.zig");
    _ = @import("water_shader.zig");
}
