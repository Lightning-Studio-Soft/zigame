//! **Light that bounces** (docs/RENDERING.md → "Bounced light"), as the renderer
//! holds it: one field, and one line at each point of a frame where it has
//! something to do. Everything behind those lines is here and in the files this
//! one joins (`gpu/trace_*.zig`, `gpu/light_probes.zig`, `gpu/path_tracer.zig`).
//!
//! A frame with `Environment.bounced_light` on:
//!
//! - **`begin`** says that this frame's surfaces take their light from the light
//!   probes.
//! - **`learn`**, when all of the frame's meshes are known and before they are
//!   drawn, tells the rays what is in the world, puts the probes around the
//!   camera, finds out what changed since the last frame, and spends this
//!   frame's rays.
//!
//! A still picture (a screenshot, a test's) has probes of its own, which learn
//! all there is from nothing: it never depends on what was on the screen before.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const light_mod = @import("../scene/light/light.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const world_renderer = @import("world_renderer.zig");
const light_probes = @import("light_probes.zig");
const path_tracer = @import("path_tracer.zig");
const post_pipeline = @import("post_pipeline.zig");
const reflection_probes = @import("reflection_probes.zig");
const trace_bvh = @import("trace_bvh.zig");
const trace_collect = @import("trace_collect.zig");
const trace_scene = @import("trace_scene.zig");

const Allocator = std.mem.Allocator;
const Box = trace_bvh.Box;
const EnvUniforms = env_uniforms.EnvUniforms;
const GpuLight = light_mod.GpuLight;
const LightProbes = light_probes.LightProbes;
const Mat = zm.Mat;
const Wanted = components.EnvironmentBouncedLight;
const World = world_mod.World;
const WorldRenderer = world_renderer.WorldRenderer;

pub const BouncedLight = struct {
    /// Made by the first picture that asks for it.
    paths: ?path_tracer.PathTracer = null,
    /// What a window or a benched frame shows.
    live: ?*Field = null,
    /// What still pictures show.
    still: ?*Field = null,
    /// The one this frame's surfaces read.
    used: ?*Field = null,
    /// Counts the probes' textures there have been (`tableOf`).
    generation: u32 = 0,
    /// Counts the pictures drawn, a reflection probe's own not among them.
    picture: u32 = 0,
    /// Where this picture is seen from, and which way. A reflection probe's own
    /// pictures are taken with the light around the camera, not around the probe.
    eye: [3]f32 = .{ 0, 0, 0 },
    ahead: [3]f32 = .{ 0, 0, -1 },
    /// Counts how often the light came to rest after it changed: what was
    /// pictured before that is out of date.
    settled: u32 = 0,
    /// A reflection probe was captured again in this picture, for its light.
    relit: bool = false,

    pub fn deinit(self: *BouncedLight) void {
        if (self.paths) |*paths| paths.deinit();
        for ([_]?*Field{ self.live, self.still }) |held| if (held) |field| field.destroy();
        self.* = .{};
    }

    /// A new picture, seen from `eye` in the direction `ahead`.
    pub fn open(self: *BouncedLight, eye: zm.Vec, ahead: zm.Vec) void {
        self.picture +%= 1;
        self.relit = false;
        self.eye = .{ eye[0], eye[1], eye[2] };
        self.ahead = .{ ahead[0], ahead[1], ahead[2] };
        // Nobody has asked for it in a while: its memory goes back.
        for ([_]*?*Field{ &self.live, &self.still }) |slot| if (slot.*) |field| {
            if (self.picture -% field.asked < idle_pictures) continue;
            field.destroy();
            slot.* = null;
        };
    }

    /// What is known now of the light at `place`.
    pub fn lightAt(self: *const BouncedLight, place: [4]f32) reflection_probes.Light {
        const field = self.live orelse return .{ .settled = self.settled };
        return .{
            .settled = self.settled,
            .near = field.probes.holds(1, place[0..3].*) and field.probes.hasLearned(settled_rounds),
        };
    }

    /// Whether a reflection probe at `place`, captured in the light `known`, is
    /// captured again: every one for a still picture, because its light depends
    /// on where the camera is, and one a picture in a game, where a door opens
    /// at any time.
    pub fn relights(self: *BouncedLight, known: reflection_probes.Light, place: [4]f32, still: bool) bool {
        if (still) return true;
        if (self.relit) return false;
        const now = self.lightAt(place);
        if (known.settled == now.settled and (known.near or !now.near)) return false;
        self.relit = true;
        return true;
    }

    /// What stands where the ambient's table does: the probes' texture, which has
    /// the table in its corner, or `table` itself.
    pub fn tableOf(self: *const BouncedLight, table: ?wgpu.WGPUTextureView) ?wgpu.WGPUTextureView {
        return if (self.used) |field| field.probes.view else table;
    }

    /// Bytes of GPU memory the probes hold, and their scenes for rays.
    pub fn byteCount(self: *const BouncedLight) u64 {
        var total: u64 = 0;
        for ([_]?*Field{ self.live, self.still }) |held| if (held) |field| {
            total += field.probes.byteCount() + field.collector.scene.byteCount();
        };
        return total;
    }
};

/// Pictures without bounced light after which its memory is given back.
const idle_pictures = 300;
/// Boxes around what changed that the probes are told of one by one; more are
/// told of together.
const most_clusters = 48;
/// The sky counts as another one when its light is off by more than this much.
const sky_step = 0.02;
/// How far a sun turns before the light it gives is learned again, as a cosine:
/// a quarter of a degree.
const sun_step = 0.99999;
/// What is left of what the probes know when the light changed everywhere.
const everywhere_rounds = 20;
/// Rounds after which reflections are worth picturing.
const settled_rounds = 32;
/// Rounds the picture after a cut learns at once.
const cut_rounds = 8;
/// Milliseconds the first picture of a level waits for its meshes, at most.
const first_patience_ms = 100;
/// Pictures a cut waits for the meshes and the ground around it, at most.
const cut_patience = 120;
/// Pictures between two cuts. A camera that leaps every frame is flying.
const cut_pause = 30;

/// Light probes, with the scene their rays go through.
const Field = struct {
    allocator: Allocator,
    collector: trace_collect.Collector,
    probes: LightProbes,
    quality: Wanted,
    /// The picture it was last asked for, and the last one it learned for.
    asked: u32 = 0,
    learned: u32 = 0,
    /// What the light came from when the probes last heard of it.
    lights: std.ArrayList(GpuLight) = .empty,
    sky: ?SkyLight = null,
    /// What the probes are told of next, and the cell of a grid each lies in.
    clusters: std.ArrayList(light_probes.Disturbance) = .empty,
    cells: std.ArrayList([3]i32) = .empty,
    /// The light has changed since it last came to rest.
    stirred: bool = true,
    /// Which world it learned from (`World.write_revision`'s epoch), and where
    /// from it was seen last.
    epoch: u64 = 0,
    eye: [3]f32 = @splat(0),
    /// How far its origin had come by then, in metres.
    origin: [3]f64 = @splat(0),
    /// Pictures a cut may still wait for what is around it; 0 when there is none.
    cut: u32 = 0,
    /// Pictures since the last one.
    since_cut: u32 = cut_pause,

    fn create(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, quality: light_probes.Quality, wanted: Wanted, still: bool) !*Field {
        const self = try allocator.create(Field);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .collector = .init(allocator, device, queue, .{}),
            .probes = undefined,
            .quality = wanted,
        };
        errdefer self.collector.deinit();
        self.probes = try .init(allocator, device, queue, quality.shape(), still);
        return self;
    }

    fn destroy(self: *Field) void {
        self.probes.deinit();
        self.collector.deinit();
        self.lights.deinit(self.allocator);
        self.clusters.deinit(self.allocator);
        self.cells.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// When the world's origin moved (docs/PROCGEN.md -> "The floating origin"), all
    /// there is stands somewhere else and is lit as it was. Before the picture's
    /// things are told.
    fn followOrigin(self: *Field, world: *const World) !void {
        const state = floating_origin.stateOf(world);
        const origin: [3]f64 = if (state) |known| floating_origin.worldOf(known.origin, known.cell, @splat(0)) else @splat(0);
        var by: [3]f64 = undefined;
        for (&by, self.origin, origin) |*metres, before, now| metres.* = before - now;
        self.origin = origin;
        if (epochOf(world) != self.epoch or (by[0] == 0 and by[1] == 0 and by[2] == 0)) return;
        try self.collector.scene.shiftOrigin(by);
        self.probes.shiftOrigin(by);
        for (&self.eye, by) |*at, metres| at.* = @floatCast(at.* + metres);
        for (self.lights.items) |*light| {
            if (light.dir_w < 0.5) continue;
            light.pos_x = @floatCast(light.pos_x + by[0]);
            light.pos_y = @floatCast(light.pos_y + by[1]);
            light.pos_z = @floatCast(light.pos_z + by[2]);
        }
    }

    fn epochOf(world: *const World) u64 {
        return world.write_revision >> world_mod.world_epoch_shift;
    }

    /// Tell the probes of another sky, other lights and another world. Before the
    /// scene's `commit`.
    fn notice(self: *Field, world: *const World, eye: [3]f32, lights: []const GpuLight, uniforms: *const EnvUniforms) !void {
        const scene = &self.collector.scene;
        const sky = SkyLight.of(uniforms);
        var everywhere = false;
        if (self.sky == null or self.sky.?.differs(&sky)) {
            self.sky = sky;
            everywhere = true;
        }
        if (try self.lightsChanged(lights)) everywhere = true;
        if (everywhere) self.probes.unsettle(everywhere_rounds);
        self.stirred = self.stirred or everywhere;

        // The same scene read again, with a chair moved, is no other place.
        const epoch = epochOf(world);
        if (epoch != self.epoch and (everywhere or scene.turnover * 2 > scene.instanceCount())) {
            self.probes.forget();
            self.since_cut = cut_pause;
            // A moment's wait is less than a wrong picture.
            try scene.finishBuilding(first_patience_ms);
        }
        self.epoch = epoch;

        // What moved with a camera that leapt stands where it stood.
        var leap: f32 = 0;
        for (eye, self.eye) |now, before| leap = @max(leap, @abs(now - before));
        if (leap > self.probes.spacingOf(0) * @as(f32, @floatFromInt(self.probes.shape.size[0]))) try scene.standStill();
        self.eye = eye;
    }

    /// Tell the probes what else changed, after the `commit`.
    fn react(self: *Field) !void {
        const scene = &self.collector.scene;
        defer scene.changes.clearRetainingCapacity();
        if (scene.changed_all) {
            scene.changed_all = false;
            self.probes.reshape();
            self.probes.unsettle(everywhere_rounds);
            self.stirred = true;
        }
        if (scene.changes.items.len == 0) return;
        try self.gather(scene.changes.items);
        self.probes.disturb(self.clusters.items);
    }

    /// Spend this picture's rays. Where nothing is known because the camera is
    /// somewhere else altogether, that is enough of them for a picture, once
    /// what they can meet is there.
    fn teach(self: *Field, inputs: light_probes.Inputs) !void {
        self.since_cut +|= 1;
        if (self.probes.elsewhere) {
            self.probes.elsewhere = false;
            if (self.since_cut > cut_pause) self.cut = cut_patience;
        }
        if (self.cut == 0) return self.probes.update(inputs);
        self.cut -= 1;
        if (self.cut > 0 and (self.collector.behind or !inputs.scene.whole())) return self.probes.update(inputs);
        self.cut = 0;
        self.since_cut = 0;
        self.stirred = true;
        return self.probes.catchUp(inputs, cut_rounds);
    }

    /// Whether a sun is another one than before. Of lamps that are, the probes
    /// around them hear.
    fn lightsChanged(self: *Field, lights: []const GpuLight) !bool {
        if (std.mem.eql(u8, std.mem.sliceAsBytes(self.lights.items), std.mem.sliceAsBytes(lights))) return false;
        var sun = false;
        const before = self.lights.items;
        self.clusters.clearRetainingCapacity();
        for ([_][2][]const GpuLight{ .{ before, lights }, .{ lights, before } }) |sides| for (sides[0], 0..) |*light, index| {
            // Most are what they were, where they were in the list.
            if (index < sides[1].len and std.mem.eql(u8, std.mem.asBytes(light), std.mem.asBytes(&sides[1][index]))) continue;
            if (std.math.isFinite(light.dir_x + light.pos_x + light.col_r) and hasLike(sides[1], light, self.collector.scene.slack)) continue;
            if (light.dir_w < 0.5) {
                sun = true;
                continue;
            }
            const reach = @min(light.pos_w, 1.0e4);
            if (!(reach > 0)) continue;
            // As a thing whose first wave ends where its light does.
            const at = [3]f32{ light.pos_x, light.pos_y, light.pos_z };
            try self.clusters.append(self.allocator, .{ .box = .{ .min = at, .max = at }, .size = reach / light_probes.first_wave, .shape = false });
            self.stirred = true;
        };
        self.probes.disturb(self.clusters.items);
        // A sun that crept less than a step is measured against where it was.
        const crept = !sun and lights.len == before.len;
        if (!crept or self.lampsOther(lights)) {
            self.lights.clearRetainingCapacity();
            try self.lights.appendSlice(self.allocator, lights);
        }
        return sun;
    }

    /// Whether any lamp differs from its old self at all.
    fn lampsOther(self: *const Field, lights: []const GpuLight) bool {
        for (self.lights.items, lights) |*before, *now| {
            if (now.dir_w >= 0.5 and !std.mem.eql(u8, std.mem.asBytes(before), std.mem.asBytes(now))) return true;
        }
        return false;
    }

    fn hasLike(lights: []const GpuLight, wanted: *const GpuLight, slack: f32) bool {
        for (lights) |*light| if (alike(light, wanted, slack)) return true;
        return false;
    }

    /// The same light, or a sun that turned or faded by less than anyone sees. A
    /// lamp may be `slack` metres from where it was.
    fn alike(left: *const GpuLight, right: *const GpuLight, slack: f32) bool {
        if (left.dir_w >= 0.5 or right.dir_w >= 0.5) {
            if (!(@max(@abs(left.pos_x - right.pos_x), @abs(left.pos_y - right.pos_y), @abs(left.pos_z - right.pos_z)) <= slack)) return false;
            var here = left.*;
            here.pos_x = right.pos_x;
            here.pos_y = right.pos_y;
            here.pos_z = right.pos_z;
            return std.mem.eql(u8, std.mem.asBytes(&here), std.mem.asBytes(right));
        }
        const turned = left.dir_x * right.dir_x + left.dir_y * right.dir_y + left.dir_z * right.dir_z;
        if (turned < sun_step) return false;
        for ([_]f32{ left.col_r, left.col_g, left.col_b }, [_]f32{ right.col_r, right.col_g, right.col_b }) |one, other| {
            if (@abs(one - other) > sky_step * @max(@abs(one), @abs(other))) return false;
        }
        return true;
    }

    /// Put what changed into few enough boxes: what lies in the same cell of a
    /// grid goes together, in a grid as coarse as it takes.
    fn gather(self: *Field, changes: []const trace_scene.Change) !void {
        var cell: f32 = 2 * self.probes.shape.spacing;
        while (true) : (cell *= 2) {
            self.clusters.clearRetainingCapacity();
            self.cells.clearRetainingCapacity();
            const enough = for (changes) |change| {
                var size: f32 = 0;
                var at: [3]i32 = undefined;
                for (&at, change.box.min, change.box.max) |*lane, least, most| {
                    size = @max(size, most - least);
                    lane.* = @intFromFloat(@floor(std.math.clamp((least + most) / 2 / cell, -1.0e9, 1.0e9)));
                }
                const cluster = for (self.cells.items, self.clusters.items) |*held, *cluster| {
                    if (std.mem.eql(i32, held, &at)) break cluster;
                } else made: {
                    if (self.clusters.items.len == most_clusters) break false;
                    try self.cells.append(self.allocator, at);
                    const made = try self.clusters.addOne(self.allocator);
                    made.* = .{ .box = change.box, .size = size, .shape = change.shape };
                    break :made made;
                };
                cluster.box = trace_bvh.joined(cluster.box, change.box);
                cluster.size = @max(cluster.size, size);
                cluster.shape = cluster.shape or change.shape;
            } else true;
            if (enough) return;
        }
    }
};

/// The light the sky gives, as far as rays read it.
const SkyLight = struct {
    sh: [9][4]f32,
    rotation: [4]f32,
    strength: f32,

    fn of(uniforms: *const EnvUniforms) SkyLight {
        return .{ .sh = uniforms.sh, .rotation = uniforms.rotation, .strength = uniforms.lighting[1] * uniforms.rotation[2] };
    }

    fn differs(self: *const SkyLight, other: *const SkyLight) bool {
        if (self.rotation[0] != other.rotation[0] or self.rotation[1] != other.rotation[1]) return true;
        if (@abs(self.strength - other.strength) > sky_step * @max(@abs(self.strength), @abs(other.strength))) return true;
        var most: f32 = 0;
        for (self.sh, other.sh) |left, right| for (left[0..3], right[0..3]) |one, two| {
            most = @max(most, @max(@abs(one), @abs(two)));
        };
        for (self.sh, other.sh) |left, right| for (left[0..3], right[0..3]) |one, two| {
            if (@abs(one - two) > sky_step * most) return true;
        };
        return false;
    }
};

/// The part of a frame every use of it needs.
pub const View = struct {
    world: *const World,
    eye: [3]f32,
    /// The camera's view-projection.
    view_proj: Mat,
    /// This frame's lights, as the lit surfaces get them.
    lights: []const GpuLight,
    width: u32,
    height: u32,
};

/// Have this frame's surfaces read light probes, as many as `wanted` says.
/// Before any group of the frame is bound.
pub fn begin(renderer: *WorldRenderer, wanted: Wanted) !void {
    const self = &renderer.bounced;
    self.used = null;
    defer renderer.pipeline.useProbes(self.used != null);
    const quality: light_probes.Quality = switch (wanted) {
        .off => return,
        .low => .low,
        .medium => .medium,
        .high => .high,
    };
    const slot = if (renderer.readback) &self.still else &self.live;
    if (slot.*) |field| if (field.quality != wanted) {
        field.destroy();
        slot.* = null;
    };
    if (slot.* == null) {
        slot.* = try .create(renderer.allocator, renderer.device, renderer.queue, quality, wanted, renderer.readback);
        self.generation += 1;
    }
    const field = slot.*.?;
    field.asked = self.picture;
    // A still knows nothing of the pictures before it.
    if (renderer.readback and field.learned != self.picture) field.probes.forget();
    self.used = field;
}

/// Tell the shaders where the probes are, in this frame's uniforms.
pub fn describe(renderer: *const WorldRenderer, uniforms: *EnvUniforms) void {
    if (renderer.bounced.used) |field| field.probes.describe(uniforms);
}

/// Spend this picture's rays, once, whichever of its passes comes first: a
/// reflection probe's own picture needs the light as much as the camera's.
pub fn learn(renderer: *WorldRenderer, arena: Allocator, world: *const World, lights: []const GpuLight, uniforms: *const EnvUniforms) !void {
    const self = &renderer.bounced;
    const field = self.used orelse return;
    if (field.learned == self.picture) return;
    field.learned = self.picture;
    const still = renderer.readback;
    const scene = &field.collector.scene;
    const traced = try tracedLights(renderer, arena, lights);
    if (!still) try field.followOrigin(world);
    try field.collector.collect(renderer, arena, world, self.eye, still);
    try scene.setLights(traced);
    if (!still) try field.notice(world, self.eye, traced, uniforms);
    try scene.commit();
    if (!still) try field.react();
    try field.probes.place(scene, self.eye, self.ahead);
    // Where they were a frame ago is what the shaders have been told so far.
    var told = uniforms.*;
    field.probes.describe(&told);
    if (!std.mem.eql(u8, std.mem.asBytes(&told), std.mem.asBytes(uniforms))) {
        renderer.pipeline.uploadEnvironment(&told);
        if (!renderer.capturing) try renderer.prepareProbeGroups(&told);
    }
    const inputs = light_probes.Inputs{ .scene = scene, .sky = skyOf(renderer) };
    if (still) {
        scene.changed_all = true;
        scene.changes.clearRetainingCapacity();
        return field.probes.settle(inputs);
    }
    try field.teach(inputs);
    if (field.stirred and field.probes.hasLearned(settled_rounds)) {
        field.stirred = false;
        self.settled += 1;
    }
}

/// Put the path tracer's picture in place of what the opaque pass drew into
/// `color`. Everything after it (glass, sprites, particles, the post passes)
/// draws over it as over the other.
pub fn paintPaths(renderer: *WorldRenderer, arena: Allocator, view: View, color: wgpu.WGPUTextureView, hdr: bool, options: path_tracer.Options) !void {
    const lights = try tracedLights(renderer, arena, view.lights);
    // Pictures as sharp as the memory for them allows: not many worlds have more than a few dozen.
    var tile: u32 = 1024;
    while (true) : (tile /= 2) {
        var collector = trace_collect.Collector.init(renderer.allocator, renderer.device, renderer.queue, .{ .exact = true, .tile = tile, .background = false });
        defer collector.deinit();
        try collector.collect(renderer, arena, view.world, view.eye, true);
        if (tile > 128 and collector.scene.tiles.byteCount() > most_tile_bytes) continue;
        try collector.scene.setLights(lights);
        try collector.scene.commit();
        if (renderer.bounced.paths == null) renderer.bounced.paths = .init(renderer.device, renderer.queue);
        return renderer.bounced.paths.?.paint(.{
            .scene = &collector.scene,
            .sky = skyOf(renderer),
            .eye = view.eye,
            .to_world = path_tracer.undone(view.view_proj, view.eye),
            .width = view.width,
            .height = view.height,
            .options = options,
        }, .{
            .color = color,
            .depth = renderer.pipeline.depth_view,
            .format = if (hdr) post_pipeline.hdr_format else renderer.pipeline.surface_format,
            .hdr = hdr,
        });
    }
}

const most_tile_bytes: u64 = 384 << 20;

/// The post settings of a path-traced picture: the passes that guess at light
/// from what is on the screen have nothing to add to it.
pub fn withoutGuesses(params: ?post_pipeline.Params) ?post_pipeline.Params {
    var kept = params orelse return null;
    kept.ssao = 0;
    kept.ssr = 0;
    kept.taa = false;
    return kept;
}

/// The frame's lights with the sun's size in them: its shadow maps have it from
/// `frame_sun`, so the light itself doesn't carry it.
fn tracedLights(renderer: *const WorldRenderer, arena: Allocator, lights: []const GpuLight) ![]const GpuLight {
    const own = try arena.dupe(GpuLight, lights);
    for (own) |*light| if (light.dir_w < 0.5) {
        light.param_w = renderer.frame_sun.sanitized().softness;
    };
    return own;
}

fn skyOf(renderer: *const WorldRenderer) path_tracer.Sky {
    return .{
        .scene = renderer.pipeline.uniform_buffer,
        .environment = renderer.pipeline.env_uniform_buffer,
        .specular = renderer.pipeline.env_views[0],
        .background = renderer.pipeline.env_views[1],
        .sampler = renderer.pipeline.env_sampler,
    };
}

test {
    _ = @import("bounced_light_tests.zig");
    _ = @import("bounced_light_surfaces_tests.zig");
    _ = @import("light_gate_tests.zig");
}
