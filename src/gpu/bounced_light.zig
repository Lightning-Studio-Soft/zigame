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
const math = @import("../math/vec.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const world_renderer = @import("world_renderer.zig");
const world_materials = @import("world_materials.zig");
const forward = @import("forward_pipeline.zig");
const light_behind = @import("light_behind.zig");
const light_depth = @import("light_depth.zig");
const light_leaps = @import("light_leaps.zig");
const light_picture = @import("light_picture.zig");
const light_probes = @import("light_probes.zig");
const path_job = @import("path_job.zig");
const path_tracer = @import("path_tracer.zig");
const post_pipeline = @import("post_pipeline.zig");
const reflection_probes = @import("reflection_probes.zig");
const shadow_contact = @import("shadow_contact.zig");
const together = @import("together.zig");
const trace_bvh = @import("trace_bvh.zig");
const trace_collect = @import("trace_collect.zig");
const trace_scene = @import("trace_scene.zig");
const world_air = @import("world_air.zig");

const Allocator = std.mem.Allocator;
const Box = trace_bvh.Box;
const Collector = trace_collect.Collector;
const EnvUniforms = env_uniforms.EnvUniforms;
const GpuLight = light_mod.GpuLight;
const LampNumbers = @import("lamp_numbers.zig").LampNumbers;
const LightProbes = light_probes.LightProbes;
const Wanted = components.EnvironmentBouncedLight;
const World = world_mod.World;
const WorldRenderer = world_renderer.WorldRenderer;

pub const BouncedLight = struct {
    /// Made by the first picture that asks for it.
    paths: ?path_tracer.PathTracer = null,
    /// The path-traced picture that is made a little at a time, if one is.
    job: ?*path_job.PathJob = null,
    /// What a window shows.
    live: ?*Field = null,
    /// What still pictures show.
    still: ?*Field = null,
    /// What the pictures of a film show, and which film's they are
    /// (`WorldRenderer.film_number`).
    film: ?*Field = null,
    film_of: u64 = 0,
    /// What the pictures show that are drawn to be measured (`WorldRenderer.measured`).
    measured: ?*Field = null,
    /// The photo that a game is taking of itself, and how many it has taken.
    photo: ?Photo = null,
    photos: u32 = 0,
    /// The one this frame's surfaces read.
    used: ?*Field = null,
    /// Counts the probes' textures there have been (`tableOf`).
    generation: u32 = 0,
    /// Counts the pictures drawn, a reflection probe's own not among them, and what
    /// this one is.
    picture: u32 = 0,
    use: Use = .live,
    /// Where this picture is seen from, and which way. A reflection probe's own
    /// pictures are taken with the light around the camera, not around the probe.
    eye: [3]f32 = .{ 0, 0, 0 },
    ahead: [3]f32 = .{ 0, 0, -1 },
    /// Counts how often the light came to rest after it changed: what was
    /// pictured before that is out of date. A window's, and that of the pictures
    /// that are measured.
    settled: u32 = 0,
    settled_measured: u32 = 0,
    /// A reflection probe was captured again in this picture, for its light.
    relit: bool = false,
    /// Rounds the probes learn for. Fewer are a test's, which wants the same light
    /// twice and not the right one.
    rounds: u16 = light_probes.all_rounds,
    /// Which of them their rays begin with (`LightProbes.turned`): a test's.
    turned: u16 = 0,
    /// The light that a window is to show and doesn't yet.
    behind: light_behind.Behind = .{},
    /// The picture that is read back next has the light that the window shows, and waits for no more (`light_behind.reaches`).
    as_window: bool = false,
    /// After how many pictures a texel of the picture of the light asks the probes again (`light_keep.zig`). With 1
    /// every texel asks in every picture, which is what a test holds the others against.
    kept_pictures: u32 = 4,
    /// Something toon is in the world that is drawn, or was in a picture of it: there is room for what such surfaces ask the probes. It stays while
    /// none is in view, or what comes back into view would have its tone everywhere for a picture.
    toon: bool = false,
    /// Which world that is (`Field.epochOf`).
    toon_of: u64 = 0,
    /// How many pixels wide a texel of what they ask is, in the place of `Room.toon`: with 1 each pixel has its own. Test-only.
    toon_texel: ?u32 = null,
    /// In the place of the level's own `Shape.toon_follows`. Test-only.
    toon_follows: ?bool = null,

    /// After `light_behind.Behind.deinit`, which needs the workers.
    pub fn deinit(self: *BouncedLight) void {
        self.dropJob();
        if (self.paths) |*paths| paths.deinit();
        for (self.fields()) |held| if (held) |field| field.destroy();
        self.* = .{};
    }

    /// Every field there is, for `held_memory.zig` and what goes over all of them.
    pub fn fields(self: *const BouncedLight) [5]?*Field {
        return .{ self.live, self.still, self.film, self.measured, if (self.behind.coming) |coming| coming.field else null };
    }

    /// Have a window show `field` from now on.
    pub fn replaceLive(self: *BouncedLight, pipeline: *forward.ForwardPipeline, field: *Field) void {
        if (self.live) |before| {
            if (self.used == before) self.used = null;
            unbind(pipeline, before.probes.view);
            before.destroy();
        }
        self.live = field;
    }

    /// Forget the picture that is made a little at a time, if one is.
    pub fn dropJob(self: *BouncedLight) void {
        if (self.job) |job| job.destroy();
        self.job = null;
    }

    /// A new picture for `use`, seen from `eye` in the direction `ahead`. `pipeline` draws it.
    pub fn open(self: *BouncedLight, pipeline: *forward.ForwardPipeline, use: Use, eye: zm.Vec, ahead: zm.Vec) void {
        self.use = use;
        self.picture +%= 1;
        if (self.photo) |*photo| photo.drawings += 1;
        self.relit = false;
        self.eye = .{ eye[0], eye[1], eye[2] };
        self.ahead = .{ ahead[0], ahead[1], ahead[2] };
        // Nobody has asked for it in a while: its memory goes back. But a window that
        // waits for a film to be made goes on after it, however long that takes.
        for ([_]*?*Field{ &self.live, &self.still, &self.film, &self.measured }) |slot| if (slot.*) |field| {
            if (use != .live and use != field.use) continue;
            field.idle += 1;
            if (field.idle < idle_pictures) continue;
            unbind(pipeline, field.probes.view);
            field.destroy();
            slot.* = null;
        };
    }

    /// The pictures that are measured are done: nothing goes on from them.
    pub fn endMeasuring(self: *BouncedLight, pipeline: *forward.ForwardPipeline) void {
        const field = self.measured orelse return;
        if (self.used == field) self.used = null;
        unbind(pipeline, field.probes.view);
        field.destroy();
        self.measured = null;
    }

    /// Whether this picture shows light that is there already, and that stays as it is.
    fn isKept(self: *const BouncedLight) bool {
        const photo = &(self.photo orelse return false);
        return photo.use == .photo or photo.drawings > 1;
    }

    /// What is known now of the light at `place`, in a scene where light `bounces` or doesn't.
    pub fn lightAt(self: *const BouncedLight, place: [4]f32, bounces: bool) reflection_probes.Light {
        const measured = self.use == .measured;
        var light: reflection_probes.Light = .{ .measured = measured };
        if (!bounces) return light;
        light.bounced = true;
        light.settled = if (measured) self.settled_measured else self.settled;
        const field = (if (measured) self.measured else self.live) orelse return light;
        light.near = field.probes.holds(1, place[0..3].*) and field.probes.hasSeen(settled_rounds);
        return light;
    }

    /// Whether a reflection probe at `place`, captured in the light `known`, is
    /// captured again. Where light `bounces`, every one is for a still picture,
    /// because its light depends on where the camera is, and one a picture in a
    /// game, where a door opens at any time. A picture that is measured beside a
    /// window takes the window's as they are; those it took itself are no window's.
    pub fn relights(self: *BouncedLight, known: reflection_probes.Light, place: [4]f32, bounces: bool) bool {
        if (self.isKept()) return false;
        const now = self.lightAt(place, bounces);
        const another = known.bounced != now.bounced or known.settled != now.settled or (now.near and !known.near);
        switch (self.use) {
            .still, .film => return bounces or another,
            .live => if (!another and !(bounces and known.measured)) return false,
            .measured => if (!another or !known.measured) return false,
            .photo => return false,
        }
        if (self.relit) return false;
        self.relit = true;
        return true;
    }

    /// What stands where the ambient's table does: the probes' texture, which has
    /// the table in its corner, or `table` itself.
    pub fn tableOf(self: *const BouncedLight, table: wgpu.WGPUTextureView) wgpu.WGPUTextureView {
        return if (self.used) |field| field.probes.view else table;
    }

    /// Bytes of GPU memory the probes hold, and their scenes for rays.
    pub fn byteCount(self: *const BouncedLight) u64 {
        var total: u64 = 0;
        for (self.fields()) |held| if (held) |field| {
            total += field.probes.byteCount() + field.collector.scene.byteCount();
        };
        return total;
    }
};

/// In 32 bits: a browser counts no farther at once.
fn nextAnew() u32 {
    const Count = struct {
        var last: std.atomic.Value(u32) = .init(0);
    };
    return Count.last.fetchAdd(1, .monotonic) +% 1;
}

/// Pictures without bounced light after which its memory is given back: a window's, or
/// of the kind it is for.
const idle_pictures = 300;
/// Boxes around what changed that the probes are told of one by one; more are
/// told of together.
const most_clusters = 48;
/// The sky counts as another one when its light is off by more than this much, which is
/// one step, and so does a sun; one weaker than `faint_sun` as if it were as strong as that.
const sky_step = 0.02;
const faint_sun: f32 = 0.05;
/// The least light on a wall, per square metre, that is worth telling the probes of.
const least_light = 0.003;
/// How far a sun or a sky turns before the light it gives is learned again, as a cosine:
/// a quarter of a degree. That is one step as well.
const sun_step = 0.99999;
/// So many steps at once are a leap, and so many times as many as there were a picture.
const news_steps = 8;
/// A lamp that changes by less of its light than the first is no news, nor is one that does
/// by less than the second part of all it changed by lately, which is forgotten by and by:
/// a flash is, and that it is over, but not a torch.
const least_swing = 0.1;
const swing_news = 0.5;
const swing_kept = 0.97;
/// Steps from any light to another that has nothing to do with it.
const most_steps = 1000;
/// What is left of what the probes know when the light changed everywhere.
const everywhere_rounds = 20;
/// Steps a picture from which on a sun or a sky that goes on changing is a changing light. A day of twenty minutes is slower: in
/// all the seconds that the light far away is kept it goes two degrees.
const slow_pace = 1.0 / 40.0;
/// Rounds after which reflections are worth picturing.
const settled_rounds = 32;
/// Rounds the picture after a cut learns at once, more near the camera.
const cut_rounds = 8;
/// Milliseconds the first picture of a level waits for its meshes, at most.
const first_patience_ms = 100;
/// Pictures a cut waits for the meshes and the ground around it, at most.
const cut_patience = 120;
/// Pictures between two cuts. A camera that leaps every frame is flying.
const cut_pause = 30;
/// Pictures a second a window is taken to have, for a film whose light is as quick as
/// a window's, and the most of them between two of the film's.
const window_rate = 60;
const most_between = 8;

/// What a picture is, and what a field is for.
pub const Use = enum {
    /// A window: one picture after another as fast as they come, so none waits for
    /// anything.
    live,
    /// A picture that is measured, drawn as a window's is. A lamp it leaves out, to find
    /// out what the lamp costs, goes off in its own light and not in the window's.
    measured,
    /// A still picture. It has all the light of its moment, and knows of no other picture.
    still,
    /// The pictures of a film, one after another as in a window, but each waits for what
    /// it shows. The first one knows of nothing before it, so the film is the same every time.
    film,
    /// A photo that a game takes of itself, with the light its window shows (`Photo`).
    photo,

    /// What the picture is that `renderer` draws next.
    pub fn of(renderer: *const WorldRenderer) Use {
        if (renderer.bounced.photo) |*photo| return photo.use;
        if (renderer.measured) return .measured;
        if (!renderer.readback) return .live;
        return if (renderer.film) .film else .still;
    }

    /// Whether everything a picture shows is there before it is drawn.
    fn waits(self: Use) bool {
        return switch (self) {
            .live, .measured => false,
            .still, .film, .photo => true,
        };
    }
};

/// A photo that a game takes of itself: one moment, drawn up to 32 times for one picture
/// (`headless.renderSessionToPixels`). It has the light that the window shows, as far as that has
/// come, and the window goes on as if there had been none: no light learns from it.
pub const Photo = struct {
    /// `photo`, or `still` where the window's light is of another place, or there is no window. A
    /// still's light is all there in the first of the drawings, and the others keep it.
    use: Use,
    /// Those of them there have been, this one among them.
    drawings: u32 = 0,
    /// How large the texture of the window's probes is without it.
    sides: [2]u32 = @splat(0),
};

/// The next pictures are all one photo of `world`, seen from `eye`.
pub fn beginPhoto(renderer: *WorldRenderer, world: *const World, eye: zm.Vec) void {
    const self = &renderer.bounced;
    self.photos +%= 1;
    // A window whose light is still being made shows none, and its photo doesn't wait for it either.
    self.photo = .{ .use = if (self.behind.coming != null and self.behind.shown == .off) .photo else .still };
    const field = self.live orelse return;
    self.photo.?.sides = field.probes.sides;
    if (field.isOf(world, .{ eye[0], eye[1], eye[2] })) self.photo.?.use = .photo;
}

/// It is taken: what it was made in goes, and the window has all that it had.
pub fn endPhoto(renderer: *WorldRenderer) void {
    const self = &renderer.bounced;
    const photo = self.photo orelse return;
    self.photo = null;
    if (renderer.light_picture) |*picture| picture.endPhoto();
    const field = self.live orelse return;
    if (photo.use != .photo or std.mem.eql(u32, &field.probes.sides, &photo.sides)) return;
    const before = field.probes.view;
    // With no memory for that it stays as it is: larger than it has to be.
    field.probes.resize(photo.sides) catch return;
    self.generation += 1;
    if (self.used == field) self.used = null;
    unbind(&renderer.pipeline, before);
}

/// Seconds in which the light comes in that a window has gone without (`light_behind.zig`), and how much of it one picture
/// brings at most, however long it took: on a slow machine that is a few pictures. In half a second a hall that gets dark went
/// by up to 12 of 255 from picture to picture, for nothing says how much else lights a surface.
const comes_in = 2.0 / 3.0;
const most_at_once = 0.1;

/// How much more of it a picture brings than the one before, `passed` seconds ago.
pub fn comesIn(passed: f32) f32 {
    return @min(passed / comes_in, most_at_once);
}

/// The seconds from the picture `before` to the one at `now`. While the scene's time stands, as in a game that is paused,
/// a picture is a sixtieth of one.
pub fn passedSince(before: f32, now: f32) f32 {
    const between = @abs(now - before);
    return if (between == 0) 1.0 / @as(f32, window_rate) else between;
}

/// Light probes, with the scene their rays go through.
pub const Field = struct {
    allocator: Allocator,
    collector: trace_collect.Collector,
    probes: LightProbes,
    quality: Wanted,
    use: Use,
    /// Which shot its last picture was one of (`WorldRenderer.shotOf`).
    shot: u64 = 0,
    /// Pictures since the last one that asked for it.
    idle: u32 = 0,
    /// The last picture it learned for.
    learned: u32 = 0,
    /// What the light came from when the probes last heard of it. A sun or a sky that
    /// creeps is measured against that, whatever else changes meanwhile.
    suns: std.ArrayList(GpuLight) = .empty,
    lamps: std.ArrayList(GpuLight) = .empty,
    /// How much each of them changed of late, as `lampSwing` has it.
    lamp_swings: std.ArrayList(f32) = .empty,
    sky: ?SkyLight = null,
    sun_pace: Pace = .{},
    sky_pace: Pace = .{},
    /// What the probes are told of next: room for `most_clusters` from the start.
    clusters: std.ArrayList(light_probes.Disturbance) = .empty,
    /// The light around a probe that is needed has changed since it last came to rest.
    stirred: bool = true,
    /// Which world it learned from (`World.write_revision`'s epoch), and where
    /// from it was seen last.
    epoch: u64 = 0,
    eye: [3]f32 = @splat(0),
    /// The camera is so far from there that this picture is one after a cut.
    leapt: bool = false,
    /// How far its origin had come by then, in metres.
    origin: [3]f64 = @splat(0),
    /// Pictures a cut may still wait for what is around it; 0 when there is none.
    cut: u32 = 0,
    /// Pictures since the last one.
    since_cut: u32 = cut_pause,
    /// The scene's seconds in a film's last picture.
    time: f32 = 0,
    /// Which lights have just become others, and the scene's seconds in the last picture of the light.
    leaps: light_leaps.Leaps = .{},
    /// And where light changes bit by bit.
    stirs: light_leaps.Leaps = .{ .lasts = light_leaps.stirs_last },
    pictured: f32 = 0,
    /// Room for the light of the largest picture a reflection probe has taken.
    captured: [2]u32 = @splat(0),
    /// How much of its light the camera's picture has, from 0 to 1.
    shows: f32 = 1,
    /// What a picture takes over from the one before it is of the same light as long as this is the same number: no
    /// other field has it, and this one gets another when it is somewhere else at once (`light_keep.Memory`).
    anew: u32 = 0,

    /// The picture at `time` has none of it yet, and the ones after it more and more.
    pub fn beginAt(self: *Field, time: f32) void {
        self.shows = 0;
        self.pictured = time;
    }

    fn create(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, quality: light_probes.Quality, wanted: Wanted, use: Use) !*Field {
        const self = try allocator.create(Field);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .collector = .init(allocator, device, queue, .{ .alone = use == .still }),
            .probes = undefined,
            .quality = wanted,
            .use = use,
        };
        self.anew = nextAnew();
        errdefer self.collector.deinit();
        try self.clusters.ensureTotalCapacity(allocator, most_clusters);
        errdefer self.clusters.deinit(allocator);
        self.probes = try .init(allocator, device, queue, quality.shape(), use == .still);
        return self;
    }

    pub fn destroy(self: *Field) void {
        self.probes.deinit();
        self.collector.deinit();
        self.suns.deinit(self.allocator);
        self.lamps.deinit(self.allocator);
        self.lamp_swings.deinit(self.allocator);
        self.clusters.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// When the world's origin moved (docs/PROCGEN.md -> "The floating origin"), all
    /// there is stands somewhere else and is lit as it was. Before the picture's
    /// things are told.
    fn followOrigin(self: *Field, world: *const World) void {
        const origin = originOf(world);
        var by: [3]f64 = undefined;
        for (&by, self.origin, origin) |*metres, before, now| metres.* = before - now;
        self.origin = origin;
        if (epochOf(world) != self.epoch or (by[0] == 0 and by[1] == 0 and by[2] == 0)) return;
        self.collector.scene.shiftOrigin(by);
        self.probes.shiftOrigin(by);
        self.leaps.shift(by);
        self.stirs.shift(by);
        for (&self.eye, by) |*at, metres| at.* = @floatCast(at.* + metres);
        for (self.lamps.items) |*lamp| {
            lamp.pos_x = @floatCast(lamp.pos_x + by[0]);
            lamp.pos_y = @floatCast(lamp.pos_y + by[1]);
            lamp.pos_z = @floatCast(lamp.pos_z + by[2]);
        }
    }

    fn originOf(world: *const World) [3]f64 {
        const state = floating_origin.stateOf(world) orelse return @splat(0);
        return floating_origin.worldOf(state.origin, state.cell, @splat(0));
    }

    /// Whether this is the light of `world` around `eye`.
    fn isOf(self: *const Field, world: *const World, eye: [3]f32) bool {
        return self.learned > 0 and self.epoch == epochOf(world) and std.mem.eql(f64, &self.origin, &originOf(world)) and self.probes.holds(0, eye);
    }

    fn epochOf(world: *const World) u64 {
        return world.write_revision >> world_mod.world_epoch_shift;
    }

    /// Tell the probes of another sky, other lights and another world. After the
    /// scene's `setLights` and before its `commit`.
    fn notice(self: *Field, world: *const World, eye: [3]f32, uniforms: *const EnvUniforms) Allocator.Error!void {
        const scene = &self.collector.scene;
        const suns = scene.lights.items[0..scene.sun_count];
        const lamps = scene.lights.items[scene.sun_count..];
        // All the memory it takes, first: nothing is noted by halves.
        try self.suns.ensureTotalCapacity(self.allocator, suns.len);
        try self.lamps.ensureTotalCapacity(self.allocator, lamps.len);
        try self.lamp_swings.ensureTotalCapacity(self.allocator, lamps.len);
        try self.clusters.ensureTotalCapacity(self.allocator, self.lamps.items.len + lamps.len);
        const sky = SkyLight.of(uniforms, self.sky);
        const sky_off = if (self.sky) |*before| before.stepsTo(&sky) else most_steps;
        const suns_off = self.stepsTo(suns);
        const news = isNews(sky_off, &self.sky_pace) or isNews(suns_off, &self.sun_pace);
        const another_sky = self.sky_pace.hear(sky_off);
        if (another_sky) self.sky = sky;
        const other_suns = self.sun_pace.hear(suns_off);
        if (other_suns) {
            self.suns.clearRetainingCapacity();
            self.suns.appendSliceAssumeCapacity(suns);
        }
        const everywhere = another_sky or other_suns;
        if (news) self.leaps.add(@splat(0), light_leaps.everywhere);
        if (everywhere and @max(self.sky_pace.now(), self.sun_pace.now()) > slow_pace) self.stirs.add(@splat(0), light_leaps.everywhere);
        if (everywhere) self.probes.unsettle(everywhere_rounds, news);
        self.stirred = self.stirred or everywhere;
        self.followLamps(lamps);

        // The same scene read again, with a chair moved, is no other place. Another
        // level is, even one built from the same shapes.
        const epoch = epochOf(world);
        if (epoch != self.epoch and (everywhere or scene.isAnother())) {
            self.probes.forget();
            scene.standAnew();
            self.since_cut = cut_pause;
            // A moment's wait is less than a wrong picture.
            scene.finishBuilding(first_patience_ms);
        }
        self.epoch = epoch;

        // Past the finest grid's edge: most of what is around it now is new to the probes.
        self.leapt = for (eye, self.eye, self.probes.shape.size) |now, before, count| {
            if (@abs(now - before) * 2 > self.probes.spacingOf(0) * @as(f32, @floatFromInt(count))) break true;
        } else false;
        self.eye = eye;
        // What moved along stands where it stood.
        if (self.leapt) scene.standStill();
    }

    /// Tell the probes what else changed, after the `commit`.
    fn react(self: *Field) void {
        const scene = &self.collector.scene;
        defer scene.changes.clearRetainingCapacity();
        if (scene.changed_all) {
            scene.changed_all = false;
            self.probes.reshape();
            self.probes.unsettle(everywhere_rounds, false);
            self.stirred = true;
            self.leaps.add(@splat(0), light_leaps.everywhere);
        }
        // What glows and is on its way leaves its light behind on what it passes: there it is news as a lamp's is. No farther than
        // the places that ask it (`probe_far_beside`), or a hall would shimmer for as long as somebody carries a torch.
        const close = 2 * self.probes.spacingOf(0);
        for (scene.changes.items) |*change| if (change.glow > 0 and (change.sudden or change.goes)) {
            var middle: [3]f32 = undefined;
            var across: f32 = 0;
            for (&middle, change.box.min, change.box.max) |*at, least, most| {
                at.* = (least + most) / 2;
                across = @max(across, most - least);
            }
            self.leaps.add(middle, (if (change.sudden) carries(change) else @min(carries(change), close)) + across);
        };
        self.gather(scene.changes.items);
        for (self.clusters.items) |*cluster| {
            var middle: [3]f32 = undefined;
            for (&middle, cluster.box.min, cluster.box.max) |*at, least, most| at.* = (least + most) / 2;
            const reach = light_probes.first_wave * cluster.size;
            self.stirs.add(middle, reach);
            // A door that begins to open or shut, or has done so, lets as much light in or out as a lamp.
            if (light_probes.LightProbes.swingsOpen(cluster)) self.leaps.add(middle, reach);
        }
        if (self.probes.disturb(self.clusters.items)) self.stirred = true;
        self.probes.followSwing(self.clusters.items);
    }

    /// Spend this picture's rays, `time` being the scene's seconds. Where nothing is
    /// known because the camera is somewhere else altogether, that is enough of them
    /// for a picture, once what they can meet is there: for one of a film, all there are.
    fn teach(self: *Field, inputs: light_probes.Inputs, time: f32) !void {
        const film = self.use == .film;
        const passed = (time - self.time) * window_rate;
        self.time = time;
        self.since_cut +|= 1;
        if (self.probes.elsewhere or self.leapt) {
            self.anew = nextAnew();
            self.probes.elsewhere = false;
            if (film or self.since_cut > cut_pause) self.cut = cut_patience;
        }
        if (self.cut > 0) {
            self.cut -= 1;
            // What a film's picture shows is there, or there is no room for it.
            if (film or self.cut == 0 or !(self.collector.behind or !inputs.scene.whole())) {
                self.cut = 0;
                self.since_cut = 0;
                self.stirred = true;
                return self.probes.catchUp(inputs, if (film) light_probes.all_rounds else cut_rounds, film);
            }
        }
        const rounds: u32 = if (film and passed > 1) @intFromFloat(@round(@min(passed, most_between))) else 1;
        // Where the scene's time stands still, as in a game that is paused, the light goes on all the same.
        self.probes.passes = if (passed > 0) @intFromFloat(@max(@round(@min(passed / @as(f32, @floatFromInt(rounds)), most_between) * 1000 / window_rate), 1)) else light_probes.usual_passes;
        self.probes.a_picture = rounds;
        self.collector.scene.passes = self.probes.passes * rounds;
        self.probes.pace = @max(self.sky_pace.now(), self.sun_pace.now()) / @as(f32, @floatFromInt(rounds));
        self.probes.movers.follow(&self.collector.scene, self.eye);
        for (0..rounds) |_| try self.probes.update(inputs);
    }

    /// How many steps `suns` are from those the probes last heard of.
    fn stepsTo(self: *const Field, suns: []const GpuLight) f32 {
        if (self.suns.items.len != suns.len) return most_steps;
        var most: f32 = 0;
        for (self.suns.items, suns) |*before, *now| most = @max(most, sunSteps(before, now));
        return most;
    }

    /// Of lamps that are others than before, the probes around them hear. (`notice` has
    /// seen to the memory.)
    fn followLamps(self: *Field, lamps: []const GpuLight) void {
        const before = self.lamps.items;
        for (self.lamp_swings.items) |*swing| swing.* *= swing_kept;
        if (std.mem.eql(u8, std.mem.sliceAsBytes(before), std.mem.sliceAsBytes(lamps))) return;
        const slack = self.collector.scene.slack;
        self.clusters.clearRetainingCapacity();
        for ([_][2][]const GpuLight{ .{ before, lamps }, .{ lamps, before } }, 0..) |sides, side| for (sides[0], 0..) |*lamp, index| {
            // Most are what they were, where they were in the list.
            if (index < sides[1].len and std.mem.eql(u8, std.mem.asBytes(lamp), std.mem.asBytes(&sides[1][index]))) continue;
            if (isAmong(sides[1], lamp, slack)) continue;
            // As a thing whose first wave ends where its light does.
            const at = [3]f32{ lamp.pos_x, lamp.pos_y, lamp.pos_z };
            // It is news where it does more than it did all the time.
            const same = before.len == lamps.len;
            const swing = if (same) lampSwing(&before[index], &lamps[index]) else 1;
            const news = swing > least_swing and (index >= self.lamp_swings.items.len or swing > swing_news * self.lamp_swings.items[index]);
            const dims = if (same) isDimmed(&before[index], &lamps[index]) else side == 0;
            const leaps = news or (same and lampMoves(&before[index], &lamps[index]) > slack);
            (if (leaps) &self.leaps else &self.stirs).add(at, @min(lamp.pos_w, 1.0e4));
            self.clusters.appendAssumeCapacity(.{ .box = .{ .min = at, .max = at }, .size = @min(lamp.pos_w, 1.0e4) / light_probes.first_wave, .shape = false, .news = news, .dims = dims });
        };
        if (before.len == lamps.len and self.lamp_swings.items.len == lamps.len) {
            for (self.lamp_swings.items, before, lamps) |*swing, *was, *is| swing.* += lampSwing(was, is);
        } else {
            self.lamp_swings.clearRetainingCapacity();
            self.lamp_swings.appendNTimesAssumeCapacity(0, lamps.len);
        }
        if (self.probes.disturb(self.clusters.items)) self.stirred = true;
        self.lamps.clearRetainingCapacity();
        self.lamps.appendSliceAssumeCapacity(lamps);
    }

    /// Whether one of `lamps` is `wanted`, no farther than `slack` metres from there.
    fn isAmong(lamps: []const GpuLight, wanted: *const GpuLight, slack: f32) bool {
        for (lamps) |*lamp| {
            if (!(@max(@abs(lamp.pos_x - wanted.pos_x), @abs(lamp.pos_y - wanted.pos_y), @abs(lamp.pos_z - wanted.pos_z)) <= slack)) continue;
            var here = lamp.*;
            here.pos_x = wanted.pos_x;
            here.pos_y = wanted.pos_y;
            here.pos_z = wanted.pos_z;
            if (std.mem.eql(u8, std.mem.asBytes(&here), std.mem.asBytes(wanted))) return true;
        }
        return false;
    }

    /// Put what changed into few enough boxes: what lies in the same cell of a
    /// grid goes together, in a grid as coarse as it takes.
    fn gather(self: *Field, changes: []const trace_scene.Change) void {
        // The cell each cluster lies in.
        var cells: [most_clusters][3]i32 = undefined;
        var cell: f32 = 2 * self.probes.shape.spacing;
        while (true) : (cell *= 2) {
            self.clusters.clearRetainingCapacity();
            const enough = for (changes) |change| {
                // As a lamp is told of: its first wave ends where its light does.
                var size = carries(&change) / light_probes.first_wave;
                var at: [3]i32 = undefined;
                for (&at, change.box.min, change.box.max) |*lane, least, most| {
                    size = @max(size, most - least);
                    lane.* = @intFromFloat(@floor(std.math.clamp((least + most) / 2 / cell, -1.0e9, 1.0e9)));
                }
                const count = self.clusters.items.len;
                const cluster = for (cells[0..count], self.clusters.items) |*held, *cluster| {
                    if (std.mem.eql(i32, held, &at)) break cluster;
                } else made: {
                    if (count == most_clusters) break false;
                    cells[count] = at;
                    self.clusters.appendAssumeCapacity(.{ .box = change.box, .size = size, .shape = change.shape, .news = change.sudden, .usual = true, .body = true, .stops = true });
                    break :made &self.clusters.items[count];
                };
                cluster.box = trace_bvh.joined(cluster.box, change.box);
                cluster.size = @max(cluster.size, size);
                cluster.shape = cluster.shape or change.shape;
                cluster.usual = cluster.usual and (change.usual or !change.shape);
                // Two people side by side are as broad as a door, and none.
                cluster.body = cluster.body and (change.body or !change.shape);
                cluster.stops = cluster.stops and (change.stops or !change.shape);
                cluster.news = cluster.news or change.sudden;
            } else true;
            if (enough) return;
        }
    }
};

/// How fast the suns or the sky go on changing. What changed once, as by a switch or with
/// another level, doesn't go on.
pub const Pace = struct {
    /// Steps a picture, the last time they were others and the time before.
    steps: [2]f32 = .{ 0, 0 },
    /// Pictures since the last time.
    pictures: u32 = 0,

    /// In the next picture they are `off` steps from what the probes last heard of. Whether
    /// that is another light: less than a step nobody sees.
    pub fn hear(self: *Pace, off: f32) bool {
        self.pictures +|= 1;
        if (!(off > 1)) return false;
        self.steps[1] = self.steps[0];
        self.steps[0] = off / @as(f32, @floatFromInt(self.pictures));
        self.pictures = 0;
        return true;
    }

    /// Steps a picture by now: fewer when there wasn't a whole one in all the pictures since.
    pub fn now(self: *const Pace) f32 {
        const steps = @min(self.steps[0], self.steps[1]);
        return if (self.pictures == 0) steps else @min(steps, 1 / @as(f32, @floatFromInt(self.pictures)));
    }
};

/// How many steps the sun `now` is from `before`, by where it is and by what it gives.
fn sunSteps(before: *const GpuLight, now: *const GpuLight) f32 {
    if ((before.param_z > 0.5) != (now.param_z > 0.5)) return most_steps;
    var most = turnSteps(3, .{ before.dir_x, before.dir_y, before.dir_z }, .{ now.dir_x, now.dir_y, now.dir_z });
    const gave = lightOf(before);
    const gives = lightOf(now);
    const step = sky_step * @max(faint_sun, gave[0], gave[1], gave[2], gives[0], gives[1], gives[2]);
    for (gave, gives) |one, other| most = @max(most, @abs(one - other) / step);
    return @min(most, most_steps);
}

/// How many steps it is from one direction to another. For small turns that is their angle.
fn turnSteps(comptime axes: usize, before: [axes]f32, now: [axes]f32) f32 {
    var apart: f32 = 0;
    for (before, now) |one, other| apart += (one - other) * (one - other);
    return @sqrt(apart / (2 * (1 - sun_step)));
}

/// What a light gives of each colour.
fn lightOf(light: *const GpuLight) [3]f32 {
    return .{ light.col_r * light.col_w, light.col_g * light.col_w, light.col_b * light.col_w };
}

/// Whether a sun or a sky that is `off` steps from what the probes last heard of leaps
/// there: one that goes on changing at `pace` does not.
fn isNews(off: f32, pace: *const Pace) bool {
    return off > news_steps and off > news_steps * pace.now();
}

/// How much a lamp changes between two pictures, over how bright it is, from 0 to 1. One
/// that goes far off is another one.
fn lampSwing(before: *const GpuLight, now: *const GpuLight) f32 {
    const old = lightOf(before);
    const new = lightOf(now);
    var off: f32 = 0;
    var bright: f32 = 1.0e-6;
    for (old, new) |one, other| {
        off = @max(off, @abs(one - other));
        bright = @max(bright, @max(one, other));
    }
    return @min(@max(off / bright, lampMoves(before, now) / @max(0.25 * now.pos_w, 0.1)), 1);
}

/// How many metres a lamp is from where it was.
fn lampMoves(before: *const GpuLight, now: *const GpuLight) f32 {
    return @max(@abs(now.pos_x - before.pos_x), @abs(now.pos_y - before.pos_y), @abs(now.pos_z - before.pos_z));
}

/// Whether a lamp gives less than before and stands where it stood.
fn isDimmed(before: *const GpuLight, now: *const GpuLight) bool {
    if (before.pos_x != now.pos_x or before.pos_y != now.pos_y or before.pos_z != now.pos_z) return false;
    return for (lightOf(before), lightOf(now)) |one, other| {
        if (other > one) break false;
    } else true;
}

/// Whether a light can be counted at all. What a script gets wrong for one picture
/// may not be a number, and what the probes learned of that would stay.
fn isLight(light: *const GpuLight) bool {
    const numbers: *const [@sizeOf(GpuLight) / @sizeOf(f32)]f32 = @ptrCast(light);
    for (numbers) |number| if (std.math.isNan(number)) return false;
    // Only a lamp's range may be without an end.
    const gives = lightOf(light);
    const lanes = [_]f32{ light.dir_x, light.dir_y, light.dir_z, light.pos_x, light.pos_y, light.pos_z, gives[0], gives[1], gives[2] };
    for (lanes) |lane| if (!std.math.isFinite(lane)) return false;
    return true;
}

/// How far the light of a thing that glows can be seen on a wall, in metres.
fn carries(change: *const trace_scene.Change) f32 {
    if (!(change.glow > 0)) return 0;
    var sides: [3]f32 = undefined;
    for (&sides, change.box.min, change.box.max) |*side, least, most| side.* = most - least;
    // From nowhere more of it is seen than its largest side.
    const largest = @max(sides[0] * sides[1], sides[1] * sides[2], sides[2] * sides[0]);
    return @min(@sqrt(change.glow * largest / least_light), 1.0e4);
}

/// The light the sky gives, as far as rays read it.
pub const SkyLight = struct {
    sh: [9][4]f32,
    rotation: [4]f32,
    strength: f32,

    /// The sky of a frame. A flash of lightning is no other sky than the one `before`
    /// it: no ray learns it (`probe_matte`).
    pub fn of(uniforms: *const EnvUniforms, before: ?SkyLight) SkyLight {
        if (uniforms.probe_flags[3] > 0) if (before) |sky| return sky;
        return .{ .sh = uniforms.sh, .rotation = uniforms.rotation, .strength = uniforms.lighting[1] * uniforms.rotation[2] };
    }

    /// How many steps another sky is from this one.
    pub fn stepsTo(self: *const SkyLight, other: *const SkyLight) f32 {
        var brightest: f32 = 1.0e-20;
        var off: f32 = 0;
        for (self.sh, other.sh) |left, right| for (left[0..3], right[0..3]) |one, two| {
            brightest = @max(brightest, @abs(one), @abs(two));
            off = @max(off, @abs(one - two));
        };
        const strongest = @max(1.0e-20, @abs(self.strength), @abs(other.strength));
        const turned = turnSteps(2, self.rotation[0..2].*, other.rotation[0..2].*);
        return @min(@max(turned, off / (sky_step * brightest), @abs(self.strength - other.strength) / (sky_step * strongest)), most_steps);
    }
};

/// Have this frame's surfaces read light probes, as many as `wanted` says, or as a window
/// has ready of them (`light_behind.zig`). Before any group of the frame is bound.
pub fn begin(renderer: *WorldRenderer, world: *const World, wanted: Wanted) !void {
    const self = &renderer.bounced;
    const world_is = Field.epochOf(world);
    if (self.toon_of != world_is) {
        self.toon_of = world_is;
        self.toon = holdsToon(world);
    } else if (renderer.pipeline.drew_toon) {
        // What came later is found by its first picture.
        self.toon = true;
    }
    if (!renderer.capturing) renderer.pipeline.drew_toon = false;
    // One that is drawn once and kept has nobody before it.
    if (!self.toon and (renderer.capturing or self.use.waits())) self.toon = holdsToon(world);
    // A picture that failed before it was drawn may have left its own.
    renderer.pipeline.light_step = null;
    self.used = null;
    defer renderer.pipeline.useProbes(self.used != null);
    const shown = if (renderer.capturing or self.use == .photo or self.as_window) light_behind.shownOf(renderer, wanted) else try light_behind.begin(renderer, wanted);
    const field = try fieldFor(renderer, shown, self.use) orelse return;
    field.idle = 0;
    self.used = field;
    if (self.use != .still or field.learned == self.picture or self.isKept()) return;
    // A still knows nothing of the pictures before it, and its texture is as large as if there had
    // been none: that shows in the last bits of what the rays read there, and so in what they find.
    field.probes.forget();
    field.captured = .{ 0, 0 };
    try makeRoom(renderer, null);
}

/// Have all there that the next pictures with such light go through, before the first of them:
/// a driver may take seconds for each pipeline (docs/RENDERING.md → "Spikes"), and here they are
/// made all at once.
pub fn warmUp(renderer: *WorldRenderer, wanted: Wanted) !void {
    const field = try fieldFor(renderer, wanted, .of(renderer)) orelse return;
    if (renderer.light_picture == null) renderer.light_picture = .init(&renderer.pipeline, field.collector.scene.layout);
    const Work = struct {
        renderer: *WorldRenderer,
        field: *Field,

        const pictures = light_picture.LightPicture.pipeline_count;

        pub fn has(work: @This(), place: usize) bool {
            return if (place < pictures) work.renderer.light_picture.?.hasPipeline(true, true, work.field.probes.shape.asks.apart, place) else work.field.probes.hasPipeline(place - pictures);
        }

        pub fn make(work: @This(), place: usize) void {
            if (place < pictures) return work.renderer.light_picture.?.makePipeline(work.renderer.pipeline.base(), place);
            work.field.probes.makePipeline(work.field.collector.scene.layout, place - pictures);
        }
    };
    together.ensure(Work.pictures + LightProbes.pipeline_count, Work{ .renderer = renderer, .field = field });
}

/// Probes for pictures with such light.
pub fn newField(renderer: *WorldRenderer, wanted: Wanted, use: Use) !*Field {
    const self = &renderer.bounced;
    const quality: light_probes.Quality = switch (wanted) {
        .off => unreachable,
        .low => .low,
        .medium => .medium,
        .high => .high,
    };
    const field: *Field = try .create(renderer.allocator, renderer.device, renderer.queue, quality, wanted, use);
    field.probes.rounds = self.rounds;
    field.probes.turned = self.turned;
    // A film begins with a still's light, and a test that wants fewer rounds wants no others.
    if ((use == .live or use == .measured) and self.rounds >= light_probes.all_rounds) field.probes.late = light_probes.late_groups;
    self.generation += 1;
    return field;
}

/// The probes of such pictures, made if there are none that fit; null with no such light.
fn fieldFor(renderer: *WorldRenderer, wanted: Wanted, use: Use) !?*Field {
    const self = &renderer.bounced;
    if (wanted == .off) return null;
    const slot = switch (use) {
        .live => &self.live,
        .still => &self.still,
        .film => &self.film,
        .measured => &self.measured,
        .photo => return self.live,
    };
    if (slot.*) |field| if (field.quality != wanted or (use == .film and self.film_of != renderer.film_number)) {
        if (self.used == field) self.used = null;
        unbind(&renderer.pipeline, field.probes.view);
        field.destroy();
        slot.* = null;
    };
    if (slot.* == null) slot.* = try newField(renderer, wanted, use);
    if (use == .film) self.film_of = renderer.film_number;
    return slot.*.?;
}

/// The probes' texture is about to go, and the lit shaders' slot may still name it: a picture without an
/// `Environment` binds no maps, so it would go on with what is no longer there. The next one with an
/// `Environment` binds its own.
fn unbind(pipeline: *forward.ForwardPipeline, view: wgpu.WGPUTextureView) void {
    if (pipeline.env_views[2] == view) pipeline.bindEnvironmentMaps(null, null, null, pipeline.env_generation +% 1);
}

/// Tell the shaders where the probes are, in this frame's uniforms.
pub fn describe(renderer: *const WorldRenderer, uniforms: *EnvUniforms) void {
    const field = renderer.bounced.used orelse return;
    field.probes.describe(uniforms);
    // A reflection probe's own picture has all of it: that one is kept.
    uniforms.probe_origin[3] = if (renderer.capturing) 0 else 1 - field.shows;
}

/// Room for this picture's light below what the probes know, for a picture that has `sides`, or
/// none of it. Before `tableOf`.
pub fn makeRoom(renderer: *WorldRenderer, sides: ?[2]u32) !void {
    const self = &renderer.bounced;
    const field = self.used orelse return;
    var wanted = field.captured;
    if (sides) |picture| {
        const of = roomFor(renderer, field, picture);
        const room = if (hasToon(renderer)) of.sidesWithToon() else of.sides();
        for (&wanted, room) |*most, own| most.* = @max(most.*, own);
        if (renderer.capturing) {
            // A reflection probe's are drawn before the camera's: whoever comes next finds room.
            field.captured = wanted;
            if (field.probes.hasRoom(wanted)) return;
        }
    }
    const before = field.probes.view;
    if (!try field.probes.makeRoom(if (wanted[0] > 0) wanted else null)) return;
    self.generation += 1;
    unbind(&renderer.pipeline, before);
}

fn roomFor(renderer: *const WorldRenderer, field: *const Field, sides: [2]u32) light_picture.Room {
    var room: light_picture.Room = .of(field.probes.shape.texels()[1], sides[0], sides[1], field.probes.shape.coarse, field.probes.shape.coarsest, light_probes.largest_side);
    if (renderer.bounced.toon_texel) |pixels| room.toon = pixels;
    return room;
}

/// How far around it a surface is closed in by what is near, in metres: somewhat less than the
/// finest probes' step, for what is a step away they know, and it would darken a floor twice.
/// Farther away a thing is no longer what the surface touches, however far apart they stand
/// (`PROBE_TOUCHES` in pbr.wgsl).
fn reachOf(field: *const Field) f32 {
    return @min(field.probes.spacingOf(0) * 0.85, 0.75);
}

/// Where the light of a picture with these `sides` is (`EnvUniforms.probe_picture`).
pub fn pictureTold(renderer: *const WorldRenderer, sides: [2]u32) [4]f32 {
    const field = renderer.bounced.used orelse return @splat(0);
    return roomFor(renderer, field, sides).told();
}

/// Where the light in the air before that picture is, which `view` shows (`EnvUniforms.probe_air`):
/// as far away as the widest probes stand, or around the middle ones where all rays go one way.
pub fn airTold(renderer: *const WorldRenderer, view: *const shadow_contact.ContactPass.View, sides: [2]u32) [4]f32 {
    const field = renderer.bounced.used orelse return @splat(0);
    const probes = &field.probes;
    const room = roomFor(renderer, field, sides);
    if (view.projection[2][3] != 0) return room.airTold(probes.spacingOf(probes.shape.levels - 1) * @as(f32, @floatFromInt(probes.shape.size[0])) * 0.5, null);
    const level = @min(1, probes.shape.levels - 1);
    const eye: [4]f32 = view.eye;
    const forward_axis: [4]f32 = view.forward;
    var middle: f32 = 0;
    var half: f32 = 0;
    for (probes.middleOf(level), probes.shape.size, eye[0..3], forward_axis[0..3]) |at, count, from, looks| {
        middle += (at - from) * looks;
        half += 0.5 * @as(f32, @floatFromInt(count)) * probes.spacingOf(level) * @abs(looks);
    }
    return room.airTold(0, .{ middle - half, middle + half });
}

/// Whether a toon surface's shadow side follows the light at this level.
fn toonFollows(renderer: *const WorldRenderer) bool {
    const field = renderer.bounced.used orelse return false;
    return renderer.bounced.toon_follows orelse field.probes.shape.toon_follows;
}

fn holdsToon(world: *const World) bool {
    for (world.entitiesWith(components.MaterialComponent)) |entity| if (world_materials.isStyled(world.getComponent(entity, components.MaterialComponent), null)) return true;
    for (world.entitiesWith(components.FaceShading)) |entity| if (world_materials.isStyled(null, world.getComponent(entity, components.FaceShading))) return true;
    return false;
}

/// Whether there is room for what toon surfaces ask, worked out before the scene in a picture that shows any.
fn hasToon(renderer: *const WorldRenderer) bool {
    return renderer.bounced.toon and toonFollows(renderer);
}

/// No probe counts for more light around a toon surface than this share of what the suns bring, or beside a sunlit patch the
/// whole change of its tone lies close to the brighter one of two.
const toon_most = 0.12;

/// What the shaders are told for toon surfaces in the light of `lights` (`EnvUniforms.probe_toon`), in a picture with
/// these `sides` or in one without room for what they ask.
pub fn toonTold(renderer: *const WorldRenderer, lights: []const GpuLight, sides: ?[2]u32) [4]f32 {
    const field = renderer.bounced.used orelse return @splat(0);
    if (!toonFollows(renderer)) return @splat(0);
    var suns: f32 = 0;
    var last: f32 = 0;
    for (lights) |*light| {
        if (light.dir_w == 0) suns += (0.2126 * light.col_r + 0.7152 * light.col_g + 0.0722 * light.col_b) * light.col_w;
        // As `lamp_number` in environment.wgsl has it.
        last = @max(last, if (light.param_z > 0.5) light.param_z - 1 else -light.param_z);
    }
    var told = [4]f32{ 0, 0, suns * toon_most / std.math.pi, @floor(@min(last, LampNumbers.count - 1) / 4) + 1 };
    if (sides) |picture| if (hasToon(renderer)) {
        const room = roomFor(renderer, field, picture);
        if (field.probes.hasRoom(room.sidesWithToon())) told[0..2].* = room.toonTold();
    };
    return told;
}

/// Have the picture of the light drawn right before the scene, whose `draws` are its surfaces.
/// `all` are what it shows, with what blends and glass.
pub fn preparePicture(renderer: *WorldRenderer, view: *const shadow_contact.ContactPass.View, view_proj: math.Mat, draws: []const forward.DrawCommand, all: []const forward.DrawCommand, sides: [2]u32) !void {
    const field = renderer.bounced.used orelse return;
    if (renderer.light_picture == null) renderer.light_picture = .init(&renderer.pipeline, field.collector.scene.layout);
    const picture = &renderer.light_picture.?;
    const room = roomFor(renderer, field, sides);
    for (all) |*draw| if (draw.toon and !draw.shadow_only) {
        renderer.pipeline.drew_toon = true;
    };
    // A reflection probe's faces take no time.
    const photo = !renderer.capturing and renderer.bounced.photo != null;
    // A picture that takes no time knows of nobody on their way.
    const alone = photo or renderer.capturing or field.use == .still;
    const passed = if (renderer.capturing or photo) 0 else passedSince(field.pictured, renderer.frame_time);
    if (!renderer.capturing and !photo) {
        field.pictured = renderer.frame_time;
        field.shows = @min(field.shows + comesIn(passed), 1);
    }
    try picture.prepare(&renderer.pipeline, .{
        .view = view.*,
        .view_proj = view_proj,
        .draws = draws,
        .probes = .{ .texture = field.probes.texture, .view = field.probes.view },
        .air = for (all) |*draw| {
            if (!draw.shadow_only and !light_depth.holds(draw)) break true;
        } else false,
        .toon = renderer.pipeline.drew_toon and room.toon > 0 and hasToon(renderer) and field.probes.hasRoom(room.sidesWithToon()),
        .reach = reachOf(field),
        .room = room,
        .asks = field.probes.shape.asks,
        .rays = try field.collector.scene.bindGroup(),
        .sky = skyOf(renderer),
        .far_rays = light_picture.farRays(field.probes.shape),
        .window = field.use == .live and !renderer.capturing and !photo,
        .still = field.use == .still and !photo,
        .waits = field.use.waits() or photo,
        .photo = photo,
        .of = std.hash.int(field.epoch ^ @intFromPtr(field) ^ if (photo) std.hash.int(@as(u64, renderer.bounced.photos)) else if (field.use == .film) std.hash.int(renderer.bounced.film_of) else 0),
        .origin = field.origin,
        .seconds = renderer.frame_time,
        .leaps = if (photo) @splat(@splat(0)) else field.leaps.next(passed),
        .stirs = if (photo) @splat(@splat(0)) else field.stirs.next(passed),
        .memory = .{ .of = field.anew, .origin = field.origin, .pictures = if (field.use.waits() or renderer.capturing or photo) 1 else renderer.bounced.kept_pictures, .anew = field.probes.placedAnew(), .movers = if (alone) &.{} else field.probes.movers.all(), .limbs = if (alone) &.{} else field.probes.movers.limbs() },
        .captured = renderer.capturing,
    });
    renderer.pipeline.light_step = .{ .context = picture, .record = light_picture.LightPicture.record };
}

/// Spend this picture's rays, once, whichever of its passes comes first: a
/// reflection probe's own picture needs the light as much as the camera's.
pub fn learn(renderer: *WorldRenderer, arena: Allocator, world: *const World, lights: []const GpuLight, uniforms: *const EnvUniforms) !void {
    const self = &renderer.bounced;
    const field = self.used orelse return;
    if (field.learned == self.picture or self.isKept() or renderer.startsPaths()) return;
    try learnFor(renderer, field, arena, world, lights, uniforms);
    // What a window pictures is out of date by its own light alone.
    const settled = switch (field.use) {
        .live => &self.settled,
        .measured => &self.settled_measured,
        .still, .film, .photo => return,
    };
    if (field.stirred and field.probes.hasLearned(settled_rounds)) {
        field.stirred = false;
        settled.* += 1;
    }
}

/// The probes that a window doesn't show yet learn for this picture, after `learn`. It is the same
/// picture with them and without.
pub fn learnAhead(renderer: *WorldRenderer, arena: Allocator, world: *const World, lights: []const GpuLight, uniforms: *const EnvUniforms) !void {
    const coming = renderer.bounced.behind.coming orelse return;
    if (renderer.capturing or renderer.bounced.use != .live or !coming.hasPasses()) return;
    coming.learned +|= 1;
    // Its rays are on their way by then.
    defer renderer.pipeline.uploadEnvironment(uniforms);
    try learnFor(renderer, coming.field, arena, world, lights, uniforms);
}

fn learnFor(renderer: *WorldRenderer, field: *Field, arena: Allocator, world: *const World, lights: []const GpuLight, uniforms: *const EnvUniforms) !void {
    const self = &renderer.bounced;
    field.learned = self.picture;
    const still = field.use == .still;
    const whole = field.use.waits();
    const scene = &field.collector.scene;
    const traced = try tracedLights(renderer, arena, world, self.eye, lights, renderer.sun_through);
    if (!still) field.followOrigin(world);
    try field.collector.collect(renderer, arena, world, self.eye, whole);
    try scene.setLights(traced);
    if (!still) try field.notice(world, self.eye, uniforms);
    if (whole) try scene.commitWhole() else try scene.commit();
    if (!still) field.react();
    const shot = WorldRenderer.shotOf(world);
    if (shot != field.shot) field.probes.cut = true;
    field.shot = shot;
    field.probes.place(scene, self.eye, self.ahead);
    // Where they were a frame ago is what the shaders have been told so far.
    var told = uniforms.*;
    field.probes.describe(&told);
    if (!std.mem.eql(u8, std.mem.asBytes(&told), std.mem.asBytes(uniforms))) {
        renderer.pipeline.uploadEnvironment(&told);
        if (!renderer.capturing and field == self.used) try renderer.prepareProbeGroups(&told);
    }
    const inputs = light_probes.Inputs{ .scene = scene, .sky = skyOf(renderer) };
    if (still) {
        scene.changed_all = true;
        scene.changes.clearRetainingCapacity();
        return field.probes.settle(inputs);
    }
    try field.teach(inputs, renderer.frame_time);
}

/// Put the path tracer's picture in place of what the opaque pass drew into
/// `color`. Everything after it (glass, sprites, particles, the post passes)
/// draws over it as over the other. Or do the part of that `options` names.
pub fn paintPaths(renderer: *WorldRenderer, arena: Allocator, view: path_job.View, color: wgpu.WGPUTextureView, hdr: bool, options: path_tracer.Options) !void {
    const self = &renderer.bounced;
    const target = path_tracer.Target{
        .color = color,
        .depth = renderer.pipeline.depth_view,
        .format = if (hdr) post_pipeline.hdr_format else renderer.pipeline.surface_format,
        .hdr = hdr,
        .around = .{
            .scene = renderer.pipeline.uniform_buffer,
            .environment = renderer.pipeline.env_uniform_buffer,
            .background = renderer.pipeline.env_views[1],
            .panorama = world_air.panoramaOf(renderer),
            .sampler = renderer.pipeline.env_sampler,
        },
    };
    switch (options.part) {
        .whole => {
            var collector: Collector = .init(renderer.allocator, renderer.device, renderer.queue, exactly);
            defer collector.deinit();
            try collectExactly(renderer, arena, view, &collector);
            if (self.paths == null) self.paths = .init(renderer.allocator, renderer.device, renderer.queue);
            return self.paths.?.paint(.{
                .scene = &collector.scene,
                .sky = skyOf(renderer),
                .eye = view.eye,
                .to_world = path_tracer.undone(view.view_proj, view.eye),
                .width = view.width,
                .height = view.height,
                .options = options,
            }, target);
        },
        .start => {
            self.dropJob();
            const job = try path_job.PathJob.create(renderer.allocator, renderer.device, renderer.queue, exactly);
            errdefer job.destroy();
            try collectExactly(renderer, arena, view, &job.collector);
            try job.begin(view, skyOf(renderer), options);
            self.job = job;
        },
        .end => {
            const job = self.job orelse return error.NoPictureStarted;
            return job.show(target);
        },
    }
}

/// How the scene of a path-traced picture is collected: all of it as it is, with
/// pictures as sharp as this if there is room for all of them (`Tiles.settle`).
const exactly: trace_collect.Options = .{ .exact = true, .tile = 1024, .background = false };

/// Collect into `collector`, which is as new, what the rays of `view` meet and what
/// lights it.
fn collectExactly(renderer: *WorldRenderer, arena: Allocator, view: path_job.View, collector: *Collector) !void {
    // Each path asks for the clouds over its own place (`straight_light`).
    const lights = try tracedLights(renderer, arena, view.world, view.eye, view.lights, 1);
    try collector.collect(renderer, arena, view.world, view.eye, true);
    try collector.scene.setLights(lights);
    try collector.scene.commit();
}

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
/// `frame_sun`, so the light itself doesn't carry it. Without those that are none.
/// `through` is the share of a sun's light that comes through the clouds. The frame
/// has those lights of effects that reach into its picture, last in its list, and the
/// rays all of them around `eye`: a fire's light stays in a room when somebody turns
/// away from it.
fn tracedLights(renderer: *WorldRenderer, arena: Allocator, world: *const World, eye: [3]f32, lights: []const GpuLight, through: f32) ![]const GpuLight {
    const thrown = try renderer.effect_draw.lightsAround(renderer, arena, world, eye);
    const scene_lights = lights[0 .. lights.len - @min(lights.len, renderer.effect_draw.lights)];
    const own = try arena.alloc(GpuLight, scene_lights.len + thrown.len);
    var count: usize = 0;
    for ([_][]const GpuLight{ scene_lights, thrown }) |list| for (list) |*light| {
        if (!isLight(light)) continue;
        own[count] = light.*;
        const sun = light.dir_w < 0.5;
        if (sun) own[count].col_w *= through;
        const size = if (sun) renderer.frame_sun.sanitized().softness else light.param_w;
        // As the shadow maps take it.
        own[count].param_w = if (std.math.isFinite(size)) std.math.clamp(size, 0, 10) else 0;
        count += 1;
    };
    return own[0..count];
}

fn skyOf(renderer: *const WorldRenderer) path_tracer.Sky {
    return .{
        .scene = renderer.pipeline.uniform_buffer,
        .environment = renderer.pipeline.env_uniform_buffer,
        .specular = renderer.pipeline.env_views[0],
        .sampler = renderer.pipeline.env_sampler,
    };
}

test {
    _ = light_leaps;
    _ = @import("bounced_light_tests.zig");
    _ = @import("bounced_light_glow_tests.zig");
    _ = @import("bounced_light_surfaces_tests.zig");
    _ = @import("light_follow_tests.zig");
    _ = @import("light_night_tests.zig");
    _ = @import("light_shelf_tests.zig");
    _ = @import("light_toon_tests.zig");
    _ = @import("light_table_tests.zig");
    _ = @import("light_gate_tests.zig");
    _ = @import("light_even_tests.zig");
    _ = @import("light_far_tests.zig");
    _ = @import("light_figure_tests.zig");
    _ = @import("light_fur_tests.zig");
    _ = @import("light_behind_tests.zig");
}
