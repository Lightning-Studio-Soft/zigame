//! **Effects in a world's picture** (docs/EFFECTS.md -> "How it runs"): which
//! of the effects that play this camera sees, their particles brought up to
//! the moment that is drawn, and their lights, marks, debris, beams and
//! ribbons handed to whoever draws such things.
//!
//! `world_renderer.zig` calls in at a few places of its frame. A world without
//! effects costs it one look at a pointer.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const Camera = @import("../scene/camera/camera.zig").Camera;
const PointLight = @import("../scene/light/point.zig").PointLight;
const GpuLight = @import("../scene/light/light.zig").GpuLight;

const effects = @import("../effects/effects.zig");
const parts = @import("../effects/parts.zig");
const flashing = @import("../effects/flashing.zig");
const params = @import("../effects/params.zig");
const definition_mod = @import("../effects/definition.zig");
const system_mod = @import("../effects/system.zig");
const buffers = @import("effects_buffers.zig");
const effects_sim = @import("effects_sim.zig");
const effects_draw = @import("effects_draw.zig");
const effects_strips = @import("effects_strips.zig");
const effects_pictures = @import("effects_pictures.zig");
const effects_surfaces = @import("effects_surfaces.zig");
const effects_screen = @import("effects_screen.zig");
const effects_air = @import("effects_air.zig");
const effects_half = @import("effects_half.zig");
const effects_small = @import("effects_small.zig");
const FrameSize = @import("render_scale.zig").FrameSize;
const effects_facing = @import("effects_facing.zig");
const effects_ahead = @import("effects_ahead.zig");
const effects_meter = @import("effects_meter.zig");
const effects_behind = @import("effects_behind.zig");
const budget = @import("../effects/budget.zig");
const forward = @import("forward_pipeline.zig");
const gpu_types = @import("gpu_types.zig");
const constants = @import("constants.zig");
const culling = @import("culling.zig");
const gpu_errors = @import("gpu_errors.zig");
const passes = @import("passes.zig");
const submit = @import("submit.zig");
const post_pipeline = @import("post_pipeline.zig");
const world_renderer = @import("world_renderer.zig");
const world_materials = @import("world_materials.zig");
const world_decals = @import("world_decals.zig");
const crowd_draw = @import("crowd_draw.zig");
const velocity_pass = @import("velocity_pass.zig");
const components = @import("../components/mod.zig");
const smooth_motion = @import("../scene/smooth_motion.zig");
const asset_path = @import("../assets/asset_path.zig");
const log = @import("../util/log.zig").scoped(.effects);

const Allocator = std.mem.Allocator;
const WorldRenderer = world_renderer.WorldRenderer;
const System = system_mod.System;
const Instance = system_mod.Instance;
const Moment = parts.Moment;
const Look = effects_draw.Look;
const EntityCamera = world_renderer.EntityCamera;
const InstanceData = gpu_types.InstanceData;
const ResolvedMaterial = world_materials.ResolvedMaterial;

/// The most lights effects throw on one picture: the strongest where the
/// camera is.
const most_lights = 64;
/// The same where effects are drawn the simple way.
const most_simple_lights = 16;

/// An effect this camera has something to draw of.
const Seen = struct {
    instance: *Instance,
    moment: Moment,
    /// Metres from the camera.
    away: f32,
    /// Where its particles and lines are, those it left behind on its way with
    /// them; and those at its target, when it points at one.
    here: effects.instance.Ball,
    there: ?effects.instance.Ball,
    /// They can be in the picture; a light of one that cannot may still fall
    /// into it.
    in_view: bool,
    /// How much of its particles this picture draws.
    share: f32 = 1,
    /// In which of this picture's layers it is drawn (`placeAmong`).
    layer: u32 = 0,
};

/// One emitter that is about to be drawn, and what that takes.
const Draft = struct {
    seen: *const Seen,
    index: u8,
    picture: u32,
    stretch: effects.instance.Stretch,
    /// About how many of its places have a particle.
    count: f32,
    pixels: f32,
    /// Its picture is so much larger on the screen than it is that half the
    /// pixels across and down show all there is in it.
    coarse: bool,
};

/// The picture of soft things at half the resolution is worth its own price
/// from this many layers of them on, and stays until they are fewer than that.
const layers_from = 4.0;
const layers_until = 2.5;
/// And only what is this many pixels wide, or more: half of a spark is nothing.
const least_halved: f32 = 6;
/// Layers of sprites a look through a box of air costs as much as.
const layers_of_air = 28.0;
/// And for each pixel it covers, what the pass over the surfaces costs, the
/// small picture with its depth and its way back, bending, and a screen effect.
const surfaces_pixels = 0.28;
const half_pixels = 0.6;
const bend_pixels = 0.4;
const veil_pixels = 0.5;
/// Emitters the passes over the particles take as long as with none to go
/// through.
pub const no_emitters = 115;
/// Pictures between one time the graphics card is asked for room and the next,
/// once it refused twice.
pub const pictures_between_tries = 30;

pub const WorldEffects = struct {
    allocator: Allocator,
    simulation: effects_sim.Simulation,
    drawing: effects_draw.EffectsDraw,
    strips: effects_strips.Strips,
    pictures: effects_pictures.Pictures,
    surfaces: effects_surfaces.Surfaces,
    screen: effects_screen.Screen,
    airs: effects_air.Airs,
    half: effects_half.Half,
    facing: effects_facing.Facing,
    ahead: effects_ahead.Ahead = .{},
    meter: effects_meter.Meter = .{},
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// The project's files as last read (`AssetCache.generation`).
    files: u32 = 0,

    // This picture's.
    system: ?*System = null,
    /// The effects this picture's world may play, whether one does or not.
    expecting: ?*const System = null,
    world: *const World = undefined,
    renderer: *WorldRenderer = undefined,
    look: Look = undefined,
    view: effects_sim.View = .none,
    seen: std.ArrayList(Seen) = .empty,
    guests: std.ArrayList(effects_sim.Guest) = .empty,
    items: std.ArrayList(effects_draw.Item) = .empty,
    drafts: std.ArrayList(Draft) = .empty,
    wishes: std.ArrayList(budget.Wish) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    /// Soft things are drawn at half the resolution now, and when they are.
    halves: bool = false,
    /// The small particles go onto the whole picture (`effects_small.zig`).
    small_apart: bool = false,
    small: effects_small.Small = .{},
    /// The scene was drawn without the small particles: `drawSmall` has them.
    left_small: bool = false,
    /// Pixels of the picture the last one's soft things lay in, and what it
    /// took however few there were.
    soft_pixels: f32 = 0,
    base: budget.Load = .{},
    halving: enum { when_it_pays, never, always } = .when_it_pays,
    /// They are drawn the simple way (`System.simple`): no box of air, nothing
    /// that bends, fewer lights.
    simple: bool = false,
    /// How often in a row the card did not get what they recorded, and pictures
    /// they are still left out of (`startAgain`).
    failures: u32 = 0,
    rest: u32 = 0,
    /// Work of theirs the card refused (`gpu_errors.unmadeSubmits`) for pictures that
    /// went without them already: those lack nothing the one before had.
    left_out: u32 = 0,
    /// `buffers.refused` as it was when all they keep was last whole.
    refused: u64,
    pieces: std.ArrayList(parts.Piece) = .empty,
    bends: std.ArrayList(effects_screen.Bends) = .empty,
    /// The part of the picture that is bent, as shares of it; empty when
    /// nothing bends it.
    bent: [4]f32 = nothing_bent,
    veils: [effects_screen.most_veils]parts.Veil = undefined,
    veil_count: usize = 0,
    /// How many lights they threw on this picture, and how many of those cast shadows.
    lights: usize = 0,
    casting: usize = 0,
    /// What they are drawn over, once the first of them are: until the next
    /// picture they can be drawn again as they are (`countPixels`).
    laid_on: ?effects_draw.Behind = null,
    /// In how many layers they are drawn, one after the other, and the glass
    /// or water that comes after each but the last (`placeAmong`).
    layers: u32 = 1,
    ahead_of: [effects_behind.most_layers - 1]u32 = undefined,
    /// What they threw into it (`draw: mesh`), for whoever tells what is in a
    /// picture (`frame_others.zig`).
    thrown: Thrown = .{},

    /// The solid pieces are `first` up to `end` of the frame's own instances.
    /// The clear ones are sorted among the world's own, `clear_first` up to
    /// `clear_end` of those before they are.
    pub const Thrown = struct { first: u32 = 0, end: u32 = 0, clear_first: usize = 0, clear_end: usize = 0, clear_triangles: u64 = 0 };

    const nothing_bent: [4]f32 = .{ 1, 1, 0, 0 };

    /// Nothing is made on the device before the first effect is seen.
    pub fn init(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) WorldEffects {
        return .{
            .allocator = allocator,
            .simulation = .init(allocator, device, queue),
            .drawing = .init(allocator, device, queue),
            .strips = .init(allocator, device, queue),
            .pictures = .init(allocator, device, queue),
            .surfaces = .init(allocator),
            .screen = .init(device, queue),
            .airs = .init(allocator, device, queue),
            .half = .init(device),
            .facing = .init(device),
            .device = device,
            .queue = queue,
            .refused = buffers.refused,
        };
    }

    pub fn deinit(self: *WorldEffects) void {
        self.simulation.deinit();
        self.drawing.deinit();
        self.strips.deinit();
        self.pictures.deinit();
        self.surfaces.deinit();
        self.screen.deinit();
        self.airs.deinit();
        self.half.deinit();
        self.small.deinit();
        self.facing.deinit();
        self.meter.deinit();
        self.drafts.deinit(self.allocator);
        self.wishes.deinit(self.allocator);
        self.names.deinit(self.allocator);
        self.bends.deinit(self.allocator);
        self.seen.deinit(self.allocator);
        self.guests.deinit(self.allocator);
        self.items.deinit(self.allocator);
        self.pieces.deinit(self.allocator);
        self.* = undefined;
    }

    /// Whether this picture has an effect in it.
    pub fn any(self: *const WorldEffects) bool {
        for (self.seen.items) |*seen| if (seen.in_view) return true;
        return false;
    }

    /// Whether anything plays in `world`, seen or not.
    pub fn anyIn(world: *const World) bool {
        const system = effects.of(world) orelse return false;
        return system.instances.items.len != 0;
    }

    /// A picture of `world` begins: what of it plays where `camera` can see
    /// it, and the lights that throws on the world. Before the renderer closes
    /// its list of lights. The scene is drawn through `scene_camera`, which TAA
    /// shifts by a part of a pixel, and so is all of this: or what lies on a
    /// floor would be under it in some pictures, seen from far enough.
    pub fn begin(self: *WorldEffects, renderer: *WorldRenderer, arena: Allocator, world: *const World, camera: Camera, scene_camera: Camera) !void {
        self.system = null;
        self.expecting = null;
        self.laid_on = null;
        self.layers = 1;
        self.thrown = .{};
        // (A picture that broke off had not come to it.)
        self.meter.stop();
        self.bent = nothing_bent;
        self.veil_count = 0;
        self.lights = 0;
        self.casting = 0;
        self.seen.clearRetainingCapacity();
        // What a probe keeps is the place, not what happened there once.
        if (renderer.capturing) return;
        // Something they keep was refused in a picture that did not come to drawing them.
        if (self.refused != buffers.refused) self.giveBack();
        buffers.refused_before = buffers.refused;
        self.rest -|= 1;
        const resting = self.rest > 0;
        const system = effects.of(world) orelse return;
        self.expecting = system;
        system.costs = .{ .budget_ms = system.budget_ms };
        if (system.instances.items.len == 0) return;
        self.system = system;
        self.world = world;
        self.renderer = renderer;
        if (self.files != renderer.assets.generation) {
            self.files = renderer.assets.generation;
            self.surfaces.forget();
            self.pictures.ofProject(renderer.assets.root);
        }

        const place = camera.position();
        const eye: [3]f32 = .{ place[0], place[1], place[2] };
        const width = renderer.pipeline.width;
        const height = renderer.pipeline.height;
        // The screen's, not that of a picture rounded to whole pixels.
        const aspect = renderer.frame_size.aspect();
        const proj = camera.projectionMatrix(aspect);
        self.look = .of(proj, zm.mul(camera.viewMatrix(), proj), eye, width, height, false);
        const view_proj = zm.mul(scene_camera.viewMatrix(), scene_camera.projectionMatrix(aspect));
        self.look.view_proj = math.matToColMajor(view_proj);
        self.view = .{
            .view_proj = self.look.view_proj,
            .inverse = math.matToColMajor(zm.inverse(view_proj)),
            .eye = .{ eye[0], eye[1], eye[2], 1 },
            .forward = self.look.forward,
            .size = .{ @floatFromInt(width), @floatFromInt(height), 0, 0 },
        };
        const lag = if (renderer.presentation) |presentation| presentation.lag() else 0;
        for (system.instances.items) |instance| {
            if (instance.over or instance.steps == 0) continue;
            const moment = Moment.of(instance, lag);
            const away = distance(moment.place.position, eye);
            if (away > instance.definition().far) continue;
            const here = instance.ballAt(moment.place.position, moment.size);
            const there: ?effects.instance.Ball = if (instance.variant.compiled.aims) .{ .middle = moment.aim, .radius = instance.reachAt(moment.size) } else null;
            const all = if (there) |ball| here.with(ball) else here;
            try self.seen.append(self.allocator, .{ .instance = instance, .moment = moment, .away = away, .here = here, .there = there, .in_view = self.look.sees(all.middle, all.radius) });
        }
        // The nearest first: when there is no room for all, they have it.
        std.mem.sort(Seen, self.seen.items, {}, nearer);
        // Someone looks at this picture alone: it waits until its smoke is
        // where it should be.
        self.airs.patient = renderer.readback;
        self.airs.halves = self.halves;
        self.simple = system.isSimple();
        self.meter.suppose(self.simple);
        self.airs.begin(self.meter.airRoom(self.budgetOf(system), self.airs.stretch), &self.meter.retry);
        if (!self.simple and !resting) {
            for (self.seen.items) |*seen| if (seen.in_view) self.airs.ask(system.id, &seen.moment, &self.look);
            if (!self.airs.patient) self.meter.choose(self.airs.chosen);
        }
        try self.addLights(renderer, arena, system);
        if (!resting) for (self.seen.items) |*seen| self.askForScreen(seen);
    }

    /// What all effects of a picture may take, in milliseconds; 0 is no limit:
    /// a picture somebody looks at by itself has everything in it.
    fn budgetOf(self: *const WorldEffects, system: *const System) f32 {
        return if (self.airs.patient) 0 else system.budget_ms;
    }

    /// Whether what plays bends the picture or lies over the whole of it:
    /// then the renderer draws this frame where it can be read.
    pub fn needsCopy(self: *const WorldEffects) bool {
        return self.system != null and (self.bent[0] < self.bent[2] or self.veil_count > 0);
    }

    fn askForScreen(self: *WorldEffects, seen: *const Seen) void {
        const definition = seen.instance.definition();
        for (definition.screens, 0..) |*part, index| {
            var turns = seen.moment.turns(part.at, part.lasts);
            while (turns.next()) |turn| {
                var one = parts.veil(&seen.moment, index, turn, self.look.eye[0..3].*) orelse continue;
                // As much of a flash as the game and whoever looks let through.
                const share = self.flashShare(self.system.?);
                if (one.flash > 0 and share > 0) one.share = share else one.flash = 0;
                if (!(sumOf(&one) > 0)) continue;
                // The strongest have it.
                var slot = self.veil_count;
                if (slot == self.veils.len) {
                    slot = 0;
                    for (self.veils[1..], 1..) |*kept, number| if (sumOf(kept) < sumOf(&self.veils[slot])) {
                        slot = number;
                    };
                    if (sumOf(&one) <= sumOf(&self.veils[slot])) continue;
                } else self.veil_count += 1;
                self.veils[slot] = one;
            }
        }
        if (!seen.in_view or self.simple) return;
        var bends = false;
        for (definition.emitters) |*from| bends = bends or (from.distort > 0 and from.draw == .sprite);
        for (definition.ribbons) |*part| bends = bends or part.distort > 0;
        if (!bends) return;
        const share = self.shareWithin(seen);
        self.bent = .{ @min(self.bent[0], share[0]), @min(self.bent[1], share[1]), @max(self.bent[2], share[2]), @max(self.bent[3], share[3]) };
    }

    fn sumOf(one: *const parts.Veil) f32 {
        return one.flash * one.share + one.edge + one.tint + one.grey + one.blur + one.split;
    }

    fn nearer(_: void, left: Seen, right: Seen) bool {
        return left.away < right.away;
    }

    // ─── Lights ──────────────────────────────────────────────────────────────

    /// How much of what flashes the game and whoever looks let through.
    fn flashShare(self: *const WorldEffects, system: *const System) f32 {
        return flashing.shareOf(system.flash * self.world.viewer.flash);
    }

    fn addLights(self: *WorldEffects, renderer: *WorldRenderer, arena: Allocator, system: *System) !void {
        const flash = self.flashShare(system);
        var chosen: Chosen = .{ .most = mostLights(system), .eye = self.look.eye[0..3].*, .look = &self.look };
        for (self.seen.items) |*seen| self.throwLights(system, seen.instance, &seen.moment, flash, &chosen);
        self.lights = chosen.count;
        for (chosen.places[0..chosen.count]) |*one| {
            const light = try arena.create(PointLight);
            light.* = lightOf(one);
            try renderer.builder.addLight(light.light());
            self.casting += @intFromBool(one.shadows);
        }
        // They come after the scene's own lights, and each has a name as those have.
        renderer.light_entities = try std.mem.concat(arena, Entity, &.{ renderer.light_entities, chosen.names[0..chosen.count] });
    }

    /// Who a light that casts shadows is from one picture to the next, among the scene's
    /// entities: its map stays its own when an effect comes, goes or is nearer than another.
    /// `order` is that of its turns, the newest first: they all stand in one place, so a fire
    /// that loops has its map drawn once, not in every round. No entity has such a high number.
    fn nameOf(instance: *const Instance, index: usize, order: u32) Entity {
        const which = [3]u64{ instance.seen_as, index, order };
        return @as(Entity, 1) << 31 | @as(u31, @truncate(std.hash.Wyhash.hash(0, std.mem.asBytes(&which))));
    }

    /// The lights of all that plays around `eye`, for the light that bounces
    /// (`bounced_light.zig`): those that reach nothing in this picture as well,
    /// since what they light sends some of it on into the picture. The same
    /// whichever way the camera looks, and whoever's picture is drawn.
    pub fn lightsAround(self: *WorldEffects, renderer: *const WorldRenderer, arena: Allocator, world: *const World, eye: [3]f32) ![]const GpuLight {
        const system = effects.of(world) orelse return &.{};
        if (system.instances.items.len == 0) return &.{};
        self.world = world;
        const flash = self.flashShare(system);
        const lag = if (renderer.presentation) |presentation| presentation.lag() else 0;
        var chosen: Chosen = .{ .most = mostLights(system), .eye = eye };
        for (system.instances.items) |instance| {
            if (instance.over or instance.steps == 0) continue;
            const moment = Moment.of(instance, lag);
            if (distance(moment.place.position, eye) > instance.definition().far) continue;
            self.throwLights(system, instance, &moment, flash, &chosen);
        }
        const lights = try arena.alloc(GpuLight, chosen.count);
        for (lights, chosen.places[0..chosen.count]) |*light, *one| light.* = lightOf(one).toGpu();
        return lights;
    }

    /// Hand `chosen` each light `instance` throws at `moment`.
    fn throwLights(self: *WorldEffects, system: *System, instance: *Instance, moment: *const Moment, flash: f32, chosen: *Chosen) void {
        const definition = instance.definition();
        for (definition.lights, 0..) |*part, index| {
            var turns = moment.turns(part.at, part.lasts);
            var order: u32 = 0;
            while (turns.next()) |turn| : (order += 1) {
                if (parts.light(moment, index, turn, flash)) |one| chosen.add(one, nameOf(instance, index, order));
            }
        }
        for (definition.emitters, 0..) |*from, index| {
            if (from.light.strength <= 0) continue;
            self.bringUp(system, instance);
            var carried: [parts.most_particle_lights]parts.LitPlace = undefined;
            // None of them casts a shadow, so nobody asks who it is.
            for (carried[0..parts.particleLights(moment, index, &carried, flash)]) |one| chosen.add(one, std.math.maxInt(Entity));
        }
    }

    fn mostLights(system: *const System) usize {
        return if (system.isSimple()) most_simple_lights else most_lights;
    }

    fn lightOf(one: *const parts.LitPlace) PointLight {
        return .{
            .position = math.vec3(one.position[0], one.position[1], one.position[2]),
            .color = math.vec3(one.color[0], one.color[1], one.color[2]),
            .intensity = one.intensity,
            .range = one.range,
            .cast_shadows = one.shadows,
        };
    }

    /// The strongest lights where the camera is, as many as there is room for.
    const Chosen = struct {
        places: [most_lights]parts.LitPlace = undefined,
        names: [most_lights]Entity = undefined,
        count: usize = 0,
        most: usize,
        eye: [3]f32,
        /// Only those that can light anything it sees.
        look: ?*const Look = null,

        /// Keep `one`, in place of a weaker one when there are too many.
        fn add(self: *Chosen, one: parts.LitPlace, name: Entity) void {
            if (self.look) |look| if (!look.sees(one.position, one.range)) return;
            if (self.count < self.most) {
                self.places[self.count] = one;
                self.names[self.count] = name;
                self.count += 1;
                return;
            }
            var weakest: usize = 0;
            for (self.places[0..self.most], 0..) |*kept, index| {
                if (self.weight(kept) < self.weight(&self.places[weakest])) weakest = index;
            }
            if (self.weight(&one) <= self.weight(&self.places[weakest])) return;
            self.places[weakest] = one;
            self.names[weakest] = name;
        }

        fn weight(self: *const Chosen, one: *const parts.LitPlace) f32 {
            const away = distance(one.position, self.eye);
            return one.intensity * one.range * one.range / (away * away + 1);
        }
    };

    // ─── What the processor runs ─────────────────────────────────────────────

    /// The particles the processor runs, brought up to where `instance` is.
    /// Nothing the second time in a picture.
    fn bringUp(self: *WorldEffects, system: *System, instance: *Instance) void {
        var hooks = system.sim_hooks;
        hooks.surface = surfaceOf;
        hooks.surface_ctx = self;
        system.catchUp(instance, &hooks);
    }

    /// The skin emitter `index` of `instance` starts from: the model its file
    /// names, or the one of the entity it is on.
    fn surfaceOf(ctx: *anyopaque, instance: *const Instance, index: usize) system_mod.Surface {
        const self: *WorldEffects = @ptrCast(@alignCast(ctx));
        const from = &instance.definition().emitters[index];
        var name = from.shape.mesh.slice();
        var scale: [3]f32 = .{ 1, 1, 1 };
        if (name.len == 0) {
            const entity = instance.entity orelse return .{ .points = .{ .list = &.{} } };
            const worn = self.world.getComponent(entity, components.MeshRenderer) orelse return .{ .points = .{ .list = &.{} } };
            name = worn.getMesh();
            // As large as that entity stands there, not as the effect plays.
            const model = self.renderer.world_matrices.worldOf(entity);
            for (&scale, 0..) |*lane, axis| lane.* = zm.length3(model[axis])[0] / @max(instance.scale(), 1e-6);
        }
        const answer = self.surfaces.of(&self.renderer.assets, name) catch return .pending;
        return switch (answer) {
            .pending => .pending,
            .span => |span| .{ .points = .{ .list = self.surfaces.list(span), .first = span.first, .scale = scale } },
        };
    }

    fn allSurfaces(ctx: *anyopaque) []const params.SurfacePoint {
        const self: *WorldEffects = @ptrCast(@alignCast(ctx));
        return self.surfaces.points.items;
    }

    // ─── Marks and debris ────────────────────────────────────────────────────

    /// The particles that are things of their own (`draw: mesh`): drawn with
    /// the world, lit and shadowed like it (`world_instances.collectInstances`).
    pub fn addDebris(self: *WorldEffects, renderer: *WorldRenderer, camera_pos: math.Vec) !void {
        const system = self.system orelse return;
        self.thrown.first = @intCast(renderer.instances.items.len);
        self.thrown.clear_first = renderer.translucent.items.len;
        defer {
            self.thrown.end = @intCast(renderer.instances.items.len);
            self.thrown.clear_end = renderer.translucent.items.len;
        }
        for (self.seen.items) |*seen| {
            if (!seen.in_view) continue;
            for (seen.instance.definition().emitters, 0..) |*from, index| {
                if (from.draw != .mesh) continue;
                self.bringUp(system, seen.instance);
                self.pieces.clearRetainingCapacity();
                for (0..seen.instance.emitters[index].particles.len) |number| {
                    if (parts.piece(&seen.moment, index, number)) |piece| try self.pieces.append(self.allocator, piece);
                }
                if (self.pieces.items.len > 0) try self.addPieces(renderer, if (from.mesh.len == 0) "cube" else from.mesh.slice(), camera_pos);
            }
        }
    }

    /// `pieces`, each of them the model `mesh`.
    fn addPieces(self: *WorldEffects, renderer: *WorldRenderer, mesh: []const u8, camera_pos: math.Vec) !void {
        if (world_renderer.Primitive.fromName(mesh)) |primitive| {
            const plain: ResolvedMaterial = .{ .params = .{ .albedo = math.vec4(1, 1, 1, 1), .roughness = world_materials.default_roughness } };
            return self.addPart(renderer, try renderer.meshBuffer(primitive), math.identity(), &plain, camera_pos);
        }
        if (!asset_path.isAssetRef(mesh)) return;
        const ref = asset_path.parseRef(mesh);
        const asset = renderer.assets.mesh(ref.path) orelse return;
        for (asset.model.primitives, asset.buffers) |*primitive, *buffer| {
            if (ref.fragment) |fragment| if (!std.mem.eql(u8, primitive.name, fragment)) continue;
            const wear = primitive.wear(null);
            const base = if (asset.materialOf(wear)) |file| world_materials.materialFromGltf(file) else null;
            const material = renderer.resolveMaterialMaps(base, asset.mapsOf(wear), null, .linear, .{});
            try self.addPart(renderer, buffer, primitive.transform, &material, camera_pos);
        }
    }

    /// One piece of a model at every one of `pieces`: the solid ones are one
    /// draw, the clear ones a draw each, sorted among the world's own.
    fn addPart(self: *WorldEffects, renderer: *WorldRenderer, buffer: *const forward.MeshBuffer, placed: math.Mat, material: *const ResolvedMaterial, camera_pos: math.Vec) !void {
        const first: u32 = @intCast(renderer.instances.items.len);
        var count: u32 = 0;
        for (self.pieces.items) |*piece| {
            const turned = piece.place.turned;
            const position = piece.place.position;
            const matrix = zm.mul(placed, zm.mul(
                zm.mul(zm.scaling(piece.size, piece.size, piece.size), zm.matFromQuat(.{ turned[0], turned[1], turned[2], turned[3] })),
                zm.translation(position[0], position[1], position[2]),
            ));
            var own = material.*;
            own.params.albedo = own.params.albedo * math.vec4(piece.color[0], piece.color[1], piece.color[2], 1);
            own.params.alpha *= piece.color[3];
            own.params.emissive = own.params.emissive + math.vec4(piece.light[0], piece.light[1], piece.light[2], 0);
            if (own.isTranslucent()) {
                _ = try renderer.pushDraw(buffer, matrix, matrix, own, .{}, false, camera_pos, null, 0, null);
                self.thrown.clear_triangles += (if (buffer.index_buffer != null) buffer.index_count else buffer.vertex_count) / 3;
                continue;
            }
            try renderer.instances.append(renderer.allocator, InstanceData.fromMatrixWithFlags(matrix, own.params, .{}));
            // Like a mesh particle, it keeps no history: in the motion vectors
            // it moves with the camera only.
            if (renderer.velocity_frame) try renderer.instance_previous.append(renderer.allocator, velocity_pass.PreviousModel.of(matrix));
            count += 1;
        }
        if (count == 0) return;
        renderer.receiver_floor = -crowd_draw.unbounded;
        try renderer.draws.append(renderer.allocator, .{
            .vertex_buffer = buffer.vertex_buffer,
            .vertex_count = buffer.vertex_count,
            .index_buffer = buffer.index_buffer,
            .index_count = buffer.index_count,
            .instance_buffer = renderer.instance_buffer,
            .instance_offset = first,
            .instance_count = count,
            .material_bind_group = renderer.assets.materialGroup(material.maps, material.filter),
            .roughness_map = material.maps.metallic_roughness != null,
            .occlusion_map = material.occlusion_map,
            .color_buffer = buffer.color_buffer,
            .cast_shadows = true,
            .alpha_cutoff = material.params.alpha_cutoff,
            .translucent = false,
            .double_sided = material.double_sided,
            .toon = false,
            .skin_vertex_buffer = null,
            .joint_offset = 0,
        });
    }

    /// Whether anything that is seen leaves marks.
    pub fn hasMarks(self: *const WorldEffects) bool {
        if (self.system == null) return false;
        return for (self.seen.items) |*seen| {
            if (seen.instance.definition().decals.len != 0) break true;
        } else false;
    }

    /// The marks what plays has left, for the pass that lays marks on the
    /// world (`world_decals.planDecals`).
    pub fn addMarks(self: *WorldEffects, marked: *world_decals.Marked) !void {
        if (self.system == null) return;
        for (self.seen.items) |*seen| {
            if (seen.instance.definition().decals.len == 0) continue;
            for (0..seen.instance.marks.len) |number| {
                const mark = parts.mark(&seen.moment, number) orelse continue;
                if (!self.look.sees(mark.place.position, mark.size[0] + mark.size[1])) continue;
                const assets = &marked.renderer.assets;
                const texture = self.pictures.markOf(assets, mark.sprite);
                // A square until its picture is there would be seen as one.
                if (texture == null and assets.isPending(mark.sprite)) continue;
                const turned = mark.place.turned;
                const box = zm.mul(
                    zm.mul(zm.scaling(mark.size[0], mark.size[1], mark.size[2]), zm.matFromQuat(.{ turned[0], turned[1], turned[2], turned[3] })),
                    zm.translation(mark.place.position[0], mark.place.position[1], mark.place.position[2]),
                );
                try marked.add(&.{
                    .box = box,
                    .color = mark.color,
                    .texture = texture,
                    .darkens = !mark.glows,
                });
            }
        }
    }

    // ─── Glass and water before them ─────────────────────────────────────────

    /// Which of the world's panes and waters lie before something that plays,
    /// by their places in the order those are drawn in: a layer of effects is
    /// drawn ahead of each, and what nothing lies over after all of them
    /// (`effects_behind.zig`). When that order is known and nothing of it is
    /// drawn yet.
    pub fn placeAmong(self: *WorldEffects, renderer: *const WorldRenderer, arena: Allocator) ![]const u32 {
        if (self.system == null) return &.{};
        const panes = renderer.translucent.items;
        if (panes.len == self.thrown.clear_end - self.thrown.clear_first) return &.{};
        const look = &self.look;
        const Body = struct { middle: [3]f32 = undefined, half: [3]f32 = undefined, share: [4]f32 = nothing_bent };
        const bodies = try arena.alloc(Body, self.seen.items.len);
        const before = try arena.alloc(u32, self.seen.items.len);
        @memset(before, effects_behind.none);
        for (self.seen.items, bodies) |*seen, *body| {
            body.* = .{};
            if (!seen.in_view) continue;
            const cloud = cloudOf(&seen.moment);
            if (!(cloud.weight > 0)) continue;
            const box = cloud.box();
            body.* = .{ .middle = box.middle, .half = box.half, .share = look.shareOf(box.middle, lengthOf(box.half)) };
        }
        const eye: effects_behind.Eye = .{
            .place = look.eye[0..3].*,
            .right = look.right[0..3].*,
            .up = look.up[0..3].*,
            .forward = look.forward[0..3].*,
            .perspective = look.eye[3] > 0.5,
        };
        for (renderer.translucent_order.items, 0..) |number, place| {
            // What an effect threw is its own, and lies in it.
            if (number >= self.thrown.clear_first and number < self.thrown.clear_end) continue;
            const mesh = &panes[number];
            const model: math.Mat = .{ mesh.instance.model_c0, mesh.instance.model_c1, mesh.instance.model_c2, mesh.instance.model_c3 };
            const share = if (mesh.bounds) |bounds| shareOfBox(look, culling.transformBox(bounds, model)) else [4]f32{ 0, 0, 1, 1 };
            var pane: ?effects_behind.Pane = null;
            for (bodies, before) |*body, *first| {
                if (first.* != effects_behind.none or !meet(body.share, share)) continue;
                if (pane == null) pane = .of(mesh.bounds, model);
                if (pane.?.hides(&eye, body.middle, body.half)) first.* = @intCast(place);
            }
        }
        const ahead = effects_behind.layers(before, &self.ahead_of);
        self.layers = @intCast(ahead.len + 1);
        for (self.seen.items, before) |*seen, layer| {
            seen.layer = layer;
            for (self.airs.wanted[0..self.airs.wanted_count]) |*box| {
                if (box.moment.instance == seen.instance) box.layer = layer;
            }
        }
        return ahead;
    }

    /// Where the particles of `from` are on average, those that the weather's
    /// wind took along counted.
    fn middleOf(moment: *const Moment, from: *const definition_mod.Emitter, emitter: *const effects.compile.Emitter) [3]f32 {
        var out = moment.placeOf(from.where).of(.{ .position = scaled(emitter.extent.middle, moment.size) }).position;
        if (from.space == .effect) return out;
        const carried = effects.compile.carriedFor(from.drift, 0.5 * from.life.high);
        for (&out, moment.instance.windOn()) |*lane, wind| lane.* += wind * carried;
        return out;
    }

    /// Where what is drawn over the world of the effect at `moment` is, each
    /// part of it as heavy as it is large on average.
    fn cloudOf(moment: *const Moment) effects_behind.Cloud {
        const instance = moment.instance;
        const definition = instance.definition();
        const compiled = instance.variant.compiled;
        const size = moment.size;
        var out: effects_behind.Cloud = .{};
        for (definition.emitters, compiled.emitters, 0..) |*from, *emitter, index| {
            if (from.draw == .mesh) continue;
            const extent = &emitter.extent;
            const wide = (extent.wide + 0.25 * extent.across) * size;
            out.add(middleOf(moment, from, emitter), @splat(wide), extent.covers * size * size * @as(f32, @floatFromInt(instance.emitters[index].places)));
        }
        for (definition.beams) |*part| {
            const from = moment.at(part.from);
            const to = if (part.toward == .target) moment.aim else moment.at(part.to);
            addSpan(&out, from, to, part.width * size, distance(from, to) * part.width * size * @as(f32, @floatFromInt(part.strands)));
        }
        for (definition.ribbons) |*part| {
            const from = moment.at(part.from);
            const to = moment.at(part.to);
            addSpan(&out, from, to, 0, distance(from, to) * distance(from, to));
        }
        for (definition.fluids, compiled.flows) |*part, *flow| {
            // (`offset` is the middle of its floor.)
            const sides = scaled(flow.size(), size);
            const floor = moment.at(part.offset);
            const wide = 0.5 * @max(sides[0], sides[2]);
            out.add(.{ floor[0], floor[1] + 0.5 * sides[1], floor[2] }, .{ wide, 0.5 * sides[1], wide }, sides[0] * sides[1]);
        }
        return out;
    }

    fn addSpan(cloud: *effects_behind.Cloud, from: [3]f32, to: [3]f32, wide: f32, area: f32) void {
        var middle: [3]f32 = undefined;
        var half: [3]f32 = undefined;
        for (&middle, &half, from, to) |*lane, *side, one, other| {
            lane.* = 0.5 * (one + other);
            side.* = 0.5 * (@abs(one - other) + wide);
        }
        cloud.add(middle, half, area);
    }

    /// The part of the picture `box` can cover.
    fn shareOfBox(look: *const Look, box: culling.Box) [4]f32 {
        const middle = box.center();
        return look.shareOf(middle, distance(middle, box.max));
    }

    fn meet(left: [4]f32, right: [4]f32) bool {
        return left[0] < right[2] and right[0] < left[2] and left[1] < right[3] and right[1] < left[3];
    }

    // ─── Particles ───────────────────────────────────────────────────────────

    /// What of all that plays is in `layer` (`placeAmong`), drawn over what
    /// the picture has by then: onto `target`, tested against the depth the
    /// world left. The layers are drawn in their order, and the first brings
    /// all of them up to the moment that is drawn. `as_light`: it is the
    /// picture the post pass reads, written as light.
    pub fn draw(self: *WorldEffects, renderer: *WorldRenderer, target: wgpu.WGPUTextureView, as_light: bool, layer: u32, leaves_small: bool) !void {
        self.left_small = false;
        if (self.rest > 0) return;
        const missing = gpu_errors.unmadeSubmits();
        const format: wgpu.WGPUTextureFormat = if (as_light) post_pipeline.hdr_format else renderer.pipeline.surface_format;
        if (layer == 0) if (self.expecting) |system| self.ahead.getReady(self, renderer, system, format, leaves_small);
        const system = self.system orelse return;
        if (layer == 0) {
            // (What lies over the whole picture lies over the smallest spark.)
            self.small_apart = leaves_small and self.veil_count == 0;
            if (!try self.list(renderer, system, as_light)) return;
            self.startClock();
        } else if (self.laid_on == null) return;
        const last = layer + 1 == self.layers;
        defer if (last) self.meter.stop();
        const without_small = last and self.small_apart and self.guests.items.len > 0;
        const encoder = buffers.newEncoder(self.device, "effects");
        // Of one that is alone nobody has to ask what is in it.
        self.look.forward[3] = if (self.layers > 1) Look.only(layer) else 0;
        const light = sceneLight(renderer);
        if (layer == 0) try self.workOut(encoder, renderer, system, &light) else self.drawing.setLook(&self.look);
        const behind = self.laid_on.?;
        const views = self.pictures.views();
        const onto: effects_screen.Onto = .{ .view = target, .format = format, .depth = behind.depth, .facing = behind.facing, .width = @intFromFloat(self.look.size[0]), .height = @intFromFloat(self.look.size[1]) };
        // Hot air first: the flames in it are not bent by it.
        if (self.bent[0] < self.bent[2]) {
            try self.listBends(layer);
            self.screen.bend(encoder, &onto, &self.drawing, &self.strips, self.bends.items, self.strips.bending(layer), &views, .of(self.bent, onto.width, onto.height));
        }
        const soft: effects_screen.Rect = .of(self.softOf(layer).share, onto.width, onto.height);
        const halved = self.halves and !soft.empty();
        if (halved) {
            const small = self.half.begin(encoder, self.queue, &onto, &self.look, &self.drawing.look, soft);
            self.airs.draw(small, effects_half.format, &light, &self.half.look, self.half.depth.view, .{ .sizes = .coarse, .layer = layer });
            self.drawing.draw(small, &self.simulation, effects_half.format, &self.half.look, &self.half.behind(), &views);
            passes.endRender(small);
        }
        // A picture with nothing but a flash in it begins no pass for the rest:
        // an empty one still loads and stores all of the picture, and on a Mac
        // it leaves the whole frame without a time.
        const boxes: effects_air.Which = .{ .sizes = if (halved) .fine else .all, .layer = layer };
        if (halved or self.drawing.ready or self.airs.has(boxes) or self.strips.has(layer)) {
            const pass = effects_draw.beginOn(encoder, "effects", target, onto.depth);
            if (halved) self.half.lay(pass, &onto, &self.drawing.look, soft);
            self.airs.draw(pass, format, &light, &self.drawing.look, onto.depth, boxes);
            if (halved) self.small.drawWithin(pass, self.queue, &self.drawing, &self.simulation, format, &behind, &views, .{ .layer = layer, .without_small = without_small }) else if (without_small) self.small.drawLarge(pass, &self.drawing, &self.simulation, format, &behind, &views) else self.drawing.draw(pass, &self.simulation, format, &self.drawing.look, &behind, &views);
            self.strips.draw(pass, format, &light, &self.drawing, &behind, &views, layer);
            passes.endRender(pass);
        }
        if (last) self.screen.lay(encoder, &onto, &self.look, &self.drawing.look, self.veils[0..self.veil_count], as_light, views.sampler);
        // Something they keep was refused on the way: this would draw from what never was.
        const whole = self.refused == buffers.refused;
        if (!whole) submit.drop(encoder);
        if (!whole or !submit.submitEncoderChecked(self.queue, encoder, "effects")) return self.startAgain(missing);
        if (last) self.failures = 0;
        self.left_small = without_small and self.drawing.ready;
        if (layer == 0) self.airs.submitted();
        if (last and self.layers > 1) {
            // Whoever counts their pixels counts them all.
            self.look.forward[3] = 0;
            self.drawing.setLook(&self.look);
            if (self.halves) self.half.setLook(self.queue, &self.look);
        }
    }

    /// What was recorded of them did not reach the card, as when it has no
    /// memory left for a buffer or a sheet: they are not in this picture, and
    /// what lies there of them cannot be trusted. They give all of it back, and
    /// the next picture has every one again from its record. When that fails as
    /// well they are left out for a while between one try and the next; their
    /// lights, their marks and their sounds go on. `missing`: `unmadeSubmits` before
    /// any of it was recorded.
    fn startAgain(self: *WorldEffects, missing: u32) void {
        self.laid_on = null;
        self.refused = buffers.refused;
        // (Nothing reaches a card that is gone.)
        if (gpu_errors.deviceLost()) return;
        self.failures +|= 1;
        if (self.failures > 1) {
            self.rest = pictures_between_tries;
            self.left_out +%= gpu_errors.unmadeSubmits() -% missing;
        }
        if (self.failures == 2) log.warn("the graphics card has no room for what this picture's effects need: they are left out, and it is asked again every {d} pictures", .{pictures_between_tries});
        self.giveBack();
    }

    /// All they keep on the graphics card. The next picture makes it anew.
    fn giveBack(self: *WorldEffects) void {
        self.refused = buffers.refused;
        self.simulation.letGo();
        self.drawing.letGo();
        self.strips.letGo();
        self.screen.letGo();
        self.airs.letGo();
        self.half.letGo();
        self.facing.sheet.deinit();
        self.pictures.letGo();
        self.ahead = .{};
    }

    /// List what of this picture's effects is drawn over the world, and how
    /// much of it; false when that is nothing.
    fn list(self: *WorldEffects, renderer: *WorldRenderer, system: *System, as_light: bool) !bool {
        self.look.written = Look.writtenAs(as_light);
        if (self.small_apart) self.look.smallOnto(renderer.frame_size.ratio()[1], self.layers - 1);
        self.guests.clearRetainingCapacity();
        self.items.clearRetainingCapacity();
        self.strips.clear();
        self.simulation.models = .{ .ctx = self, .surface = surfaceOf, .all = allSurfaces, .version = self.surfaces.version };
        for (self.seen.items) |*seen| {
            if (!seen.in_view) continue;
            self.bringUp(system, seen.instance);
            if (hasSprites(seen.instance)) try self.guests.append(self.allocator, .{ .system = system.id, .instance = seen.instance });
        }
        for (0..self.layers) |layer| {
            for (self.seen.items) |*seen| if (seen.in_view and seen.layer == layer) try self.addLines(renderer, seen);
            self.strips.endLayer();
        }
        if (self.guests.items.len == 0 and !self.strips.any() and self.veil_count == 0 and !self.airs.any()) return false;
        try self.draft(renderer, system);
        return true;
    }

    /// The small particles the scene was drawn without, onto the whole picture
    /// it became (`effects_small.zig`).
    pub fn drawSmall(self: *WorldEffects, renderer: *WorldRenderer, target: wgpu.WGPUTextureView, as_light: bool, size: FrameSize, jitter: [2]f32) void {
        if (!self.left_small) return;
        const behind = self.laid_on orelse return;
        self.left_small = false;
        const missing = gpu_errors.unmadeSubmits();
        const encoder = buffers.newEncoder(self.device, "effects_small");
        if (self.layers > 1) {
            self.look.forward[3] = Look.only(self.layers - 1);
            self.drawing.setLook(&self.look);
        }
        const format: wgpu.WGPUTextureFormat = if (as_light) post_pipeline.hdr_format else renderer.pipeline.surface_format;
        self.small.draw(encoder, self.queue, &self.drawing, &self.simulation, &.{ .view = target, .format = format, .size = size, .jitter = jitter }, &behind, &self.pictures.views());
        if (!submit.submitEncoderChecked(self.queue, encoder, "effects_small")) return self.startAgain(missing);
        if (self.layers > 1) {
            self.look.forward[3] = 0;
            self.drawing.setLook(&self.look);
        }
    }

    /// Bring what is listed up to the moment that is drawn, sort and light it.
    fn workOut(self: *WorldEffects, encoder: wgpu.WGPUCommandEncoder, renderer: *WorldRenderer, system: *System, light: *const effects_draw.SceneLight) !void {
        const depth = renderer.pipeline.depth_view;
        const width: u32 = @intFromFloat(self.look.size[0]);
        const height: u32 = @intFromFloat(self.look.size[1]);
        // The boxes first: how much of its stand-in each has replaced is known
        // then.
        self.airs.move(encoder);
        self.airs.light(encoder, &self.look, light);
        self.meter.stepped(self.airs.stepped, self.airs.lit);
        try self.simulation.run(encoder, self.guests.items, &self.view, .{ .view = depth, .generation = renderer.pipeline.depth_generation });
        self.chooseHalves(width, height);
        for (self.drafts.items) |*one| try self.addItem(system, one);
        self.look.up[3] = if (self.halves) effects_draw.all_but_coarse else 0;
        self.drawing.setLook(&self.look);
        self.strips.upload();
        try self.drawing.gather(encoder, &self.simulation, self.items.items, light);
        self.laid_on = self.facing.of(encoder, &self.drawing.look, depth, width, height, .of(self.wholeShare(), width, height));
    }

    /// Draw what this picture has of them once more in `pass`, every pixel
    /// they shade for one (`frame_views.zig`), and at half the resolution for
    /// a quarter. Not among them: hot air, and what lies over the whole
    /// picture.
    pub fn countPixels(self: *WorldEffects, pass: wgpu.WGPURenderPassEncoder, counting: *effects_draw.Counting) void {
        const behind = self.laid_on orelse return;
        const views = self.pictures.views();
        const light = sceneLight(self.renderer);
        effects_draw.Counting.weigh(pass, 1);
        self.airs.countPixels(pass, counting, &light, &self.drawing.look, behind.depth, .{ .sizes = if (self.halves) .fine else .all });
        self.drawing.countPixels(pass, counting, &self.simulation, &self.drawing.look, &behind, &views);
        self.strips.countPixels(pass, counting, &light, &self.drawing, &behind, &views);
        if (!self.halves) return;
        const small = self.half.behind();
        effects_draw.Counting.weigh(pass, 0.25);
        self.airs.countPixels(pass, counting, &light, &self.half.look, small.depth, .{ .sizes = .coarse });
        self.drawing.countPixels(pass, counting, &self.simulation, &self.half.look, &small, &views);
    }

    /// Where the particles of `layer` that bend lie among those worked out for
    /// this picture.
    fn listBends(self: *WorldEffects, layer: u32) !void {
        self.bends.clearRetainingCapacity();
        for (self.items.items) |*item| {
            if (!item.bends or item.show.ids[3] != layer) continue;
            const first = item.slot.firstPlace();
            const end = item.stretch.first + item.stretch.count;
            const until = @min(end, item.places);
            try self.bends.append(self.allocator, .{ .first = first + item.stretch.first, .count = until - item.stretch.first });
            if (end > item.places) try self.bends.append(self.allocator, .{ .first = first, .count = @min(end - item.places, item.stretch.first) });
        }
    }

    fn hasSprites(instance: *const Instance) bool {
        for (instance.definition().emitters) |*from| if (from.draw == .sprite) return true;
        return false;
    }

    /// What there is to draw, what that takes, and how much of it is drawn so
    /// that it stays within the budget.
    fn draft(self: *WorldEffects, renderer: *WorldRenderer, system: *System) !void {
        self.drafts.clearRetainingCapacity();
        self.wishes.clearRetainingCapacity();
        self.names.clearRetainingCapacity();
        for (self.seen.items) |*seen| {
            if (!seen.in_view) continue;
            const instance = seen.instance;
            const compiled = instance.variant.compiled;
            var load: budget.Load = .{};
            var air: budget.Load = .{};
            var high: f32 = 0;
            for (instance.definition().emitters, compiled.emitters, 0..) |*from, *emitter, index| {
                if (from.draw != .sprite or (self.simple and from.distort > 0)) continue;
                const stretch = instance.stretchOf(index, instance.steps - 1, instance.steps);
                if (stretch.count == 0 or self.leftOf(system, instance, index) <= 0) continue;
                var picture = self.pictures.of(&renderer.assets, from.sprite.slice(), from.normal.slice(), from.sheet.columns, from.sheet.rows);
                // A flame no one gave the colours of its heat burns in its own.
                if (picture & effects_pictures.hot != 0 and from.heat == null) picture |= effects_pictures.plain_heat;
                if (from.facing != .camera) picture |= effects_pictures.slanted;
                var count: f32 = @floatFromInt(stretch.count);
                if (emitter.parent != null) {
                    // Far fewer live than there is room for: a place waits for
                    // as long as the one it comes from lives.
                    const least, const most = emitter.params.speed_life[2..4].*;
                    const alive: f32 = @floatFromInt(instance.expected(index));
                    count = @min(count, @ceil(alive * most / (0.5 * (least + most))));
                }
                const area: effects_meter.Area = .of(&self.look, middleOf(&seen.moment, from, emitter), &emitter.extent, seen.moment.size);
                high = @max(high, area.high);
                const one: Draft = .{
                    .seen = seen,
                    .index = @intCast(index),
                    .picture = picture,
                    .stretch = stretch,
                    .count = count,
                    .pixels = count * area.pixels,
                    // (The small ones go onto the whole picture, not onto a
                    // smaller one still.)
                    .coarse = from.distort == 0 and area.across > @max(2 * self.pictures.detailOf(picture), if (self.small_apart) effects_small.large_from else least_halved),
                };
                try self.drafts.append(self.allocator, one);
                load.add(&.{
                    .pixels = if (self.halves and one.coarse) 0.25 * one.pixels else one.pixels,
                    .particles = count,
                    .places = @floatFromInt(stretch.blockCount(instance.emitters[index].places) * params.block_size),
                    .emitters = 1,
                });
            }
            for (self.airs.wanted[0..self.airs.wanted_count], 0..) |*box, number| {
                // (What is only tried takes nothing from the others.)
                if (box.moment.instance != instance or !(box.kept.seated or self.airs.patient)) continue;
                const cells = self.airs.seats.stepped(box.kept.cellCount(), number > 0 and !box.kept.catchesUp());
                const looks = if (box.kept.share > 0) box.looks else 0;
                air.add(&.{ .cells = cells, .lit = @floatFromInt(box.kept.cellCount()), .looks = if (self.halves and box.coarse) 0.25 * looks else looks });
            }
            try self.wishes.append(self.allocator, .{
                .load = load,
                .air = air,
                .importance = instance.definition().importance,
                // What has no particles is drawn whole.
                .high = if (high > 0) high else 1,
            });
            try self.names.append(self.allocator, instance.variant.name());
        }
        const budget_ms = self.budgetOf(system);
        self.base = self.baseLoad();
        const level = self.meter.decide(self.wishes.items, &self.base, budget_ms);
        // A picture somebody took meanwhile leaves the next ones as they are.
        if (!self.airs.patient) self.meter.level = level;
        // Steps the picture has no room for wait.
        self.airs.may_step = self.meter.cellsLeft(self.wishes.items, &self.base, budget_ms);
        var cells: f32 = 0;
        for (self.wishes.items) |*one| cells += one.air.cells;
        const room: f32 = @floatFromInt(self.airs.may_step);
        if (cells > room) for (self.wishes.items) |*one| {
            one.air.cells *= room / cells;
        };
        var number: usize = 0;
        for (self.seen.items) |*seen| {
            if (!seen.in_view) continue;
            seen.share = self.wishes.items[number].share;
            number += 1;
        }
        system.costs = self.meter.costs(self.names.items, self.wishes.items, &self.base, budget_ms, level);
    }

    /// What this picture takes however few particles there are in it: the
    /// surfaces, the small picture, what bends and what lies over all of it.
    fn baseLoad(self: *const WorldEffects) budget.Load {
        const whole = self.look.size[0] * self.look.size[1];
        var pixels = surfaces_pixels * whole * areaOf(self.wholeShare());
        if (self.halves) pixels += half_pixels * self.soft_pixels;
        if (self.bent[0] < self.bent[2]) pixels += bend_pixels * whole * areaOf(self.bent);
        if (self.veil_count > 0) pixels += veil_pixels * whole;
        return .{ .pixels = pixels, .emitters = if (self.drafts.items.len > 0) no_emitters else 0 };
    }

    /// How much of the picture `share` of it is.
    fn areaOf(share: [4]f32) f32 {
        const wide = std.math.clamp(share[2], 0, 1) - std.math.clamp(share[0], 0, 1);
        const high = std.math.clamp(share[3], 0, 1) - std.math.clamp(share[1], 0, 1);
        return @max(wide, 0) * @max(high, 0);
    }

    /// Time this picture's passes, when it is time to.
    fn startClock(self: *WorldEffects) void {
        var load = self.base;
        for (self.wishes.items) |*one| load.add(&one.drawn());
        self.meter.start(self.allocator, self.device, self.queue, &load, passes.timedFrame());
    }

    /// The part of the picture what is soft and large lies in, and how many
    /// pixels all of that covers: in `layer`, or in any when that is null.
    fn softOf(self: *const WorldEffects, layer: ?u32) struct { share: [4]f32, covers: f32 } {
        var share: [4]f32 = nothing_bent;
        var covers: f32 = 0;
        for (self.drafts.items) |*one| {
            if (!one.coarse or one.seen.share == 0 or one.seen.layer != (layer orelse one.seen.layer)) continue;
            covers += one.pixels;
            share = joined(share, self.shareWithin(one.seen));
        }
        for (self.airs.wanted[0..self.airs.wanted_count]) |*box| {
            if (!box.coarse or box.kept.share <= 0 or box.layer != (layer orelse box.layer)) continue;
            covers += layers_of_air * box.looks;
            const reach = box.moment.instance.reachAt(box.moment.size);
            share = joined(share, self.look.shareOf(box.moment.place.position, reach));
        }
        return .{ .share = share, .covers = covers };
    }

    /// Whether what is soft and large is drawn at half the resolution.
    fn chooseHalves(self: *WorldEffects, width: u32, height: u32) void {
        const soft = self.softOf(null);
        const rect: effects_screen.Rect = .of(soft.share, width, height);
        const pixels = @as(f32, @floatFromInt(rect.width)) * @as(f32, @floatFromInt(rect.height));
        self.soft_pixels = pixels;
        self.halves = !rect.empty() and switch (self.halving) {
            // (A picture somebody looks at by itself takes the time it takes.)
            .when_it_pays => !self.airs.patient and soft.covers > pixels * @as(f32, if (self.halves) layers_until else layers_from),
            .never => false,
            .always => true,
        };
        if (!self.halves) self.half.rest();
    }

    /// The part of the picture anything that plays can be in.
    fn wholeShare(self: *const WorldEffects) [4]f32 {
        var share: [4]f32 = nothing_bent;
        for (self.seen.items) |*seen| {
            if (!seen.in_view) continue;
            share = joined(share, self.shareWithin(seen));
        }
        return share;
    }

    /// The part of the picture all of one effect is in. A ray from the one end
    /// to the other is where both ends are, and between them.
    fn shareWithin(self: *const WorldEffects, seen: *const Seen) [4]f32 {
        const here = self.look.shareOf(seen.here.middle, seen.here.radius);
        return if (seen.there) |ball| joined(here, self.look.shareOf(ball.middle, ball.radius)) else here;
    }

    fn joined(left: [4]f32, right: [4]f32) [4]f32 {
        return .{ @min(left[0], right[0]), @min(left[1], right[1]), @max(left[2], right[2]), @max(left[3], right[3]) };
    }

    fn addItem(self: *WorldEffects, system: *const System, one: *const Draft) !void {
        const instance = one.seen.instance;
        const held = self.simulation.find(.{ .system = system.id, .instance = instance }) orelse return;
        const from = &instance.definition().emitters[one.index];
        const place = one.seen.moment.placeOf(from.where);
        const slot = held.slots[one.index];
        if (slot.emitter == effects_sim.Slot.none) return;
        const left = self.leftOf(system, instance, one.index) * if (flashing.isFlash(from)) self.flashShare(system) else 1;
        const share = budget.shareOf(one.seen.share, @intFromFloat(one.count));
        if (left <= 0 or share <= 0) return;
        const lean = if (from.space == .effect and from.facing == .camera) instance.leanIn(from.drift) else @as([3]f32, @splat(0));
        try self.items.append(self.allocator, .{
            .show = .{
                .place = .{ place.position[0], place.position[1], place.position[2], one.seen.moment.size },
                .turned = place.turned,
                .more = .{ one.seen.moment.back, share, budget.largerFor(share), left },
                .ids = .{ slot.emitter, one.picture | if (one.coarse) effects_pictures.coarse else 0, @bitCast(budget.denserFor(share, from.blend == .additive)), one.seen.layer },
                .lean = .{ lean[0], lean[1], lean[2], 0 },
            },
            .slot = slot,
            .stretch = one.stretch,
            .places = instance.emitters[one.index].places,
            .lit = from.lit > 0,
            .bends = from.distort > 0,
            .coarse = one.coarse,
        });
    }

    /// How much of emitter `index` is drawn: less while a live box of smoke
    /// shows what it stands for (`definition.Fluid.instead`).
    fn leftOf(self: *const WorldEffects, system: *const System, instance: *const Instance, index: usize) f32 {
        const part = instance.variant.compiled.instead[index] orelse return 1;
        return 1 - self.airs.shareOf(system.id, instance, part);
    }

    // ─── Beams, ribbons and trails ───────────────────────────────────────────

    fn addLines(self: *WorldEffects, renderer: *WorldRenderer, seen: *const Seen) !void {
        const moment = &seen.moment;
        const definition = seen.instance.definition();
        for (definition.beams, 0..) |*part, index| {
            const picture = self.pictures.of(&renderer.assets, part.sprite.slice(), "", 1, 1);
            var turns = moment.turns(part.at, part.lasts);
            while (turns.next()) |turn| for (0..part.strands) |strand| {
                const branches = if (part.jagged > 0) part.branches else 0;
                for (0..branches + 1) |branch| {
                    var points: [parts.most_line_points]parts.LinePoint = undefined;
                    const count = parts.beam(moment, index, turn, @intCast(strand), @intCast(branch), &points);
                    const lines = try self.strips.add(count);
                    const reach = if (count > 0) @max(points[count - 1].along, 1e-4) else 1;
                    const each = if (part.repeat > 0) part.repeat * moment.size else reach;
                    const run = if (part.scroll != 0) part.scroll * moment.time * moment.size / each else 0;
                    for (lines, 0..) |*line, number| {
                        const point = &points[number];
                        const before = points[number -| 1].place;
                        const after = points[@min(number + 1, count - 1)].place;
                        const side = self.across(point.place, before, after);
                        line.* = .{
                            .left = moved(point.place, side, point.half),
                            .right = moved(point.place, side, -point.half),
                            .along = point.along / each - run,
                            .color = point.color,
                            .soft = softOver(part.soft, moment, 2 * point.half),
                            .kind = effects_strips.Line.rod | blendOf(part.blend) | evenOf(part.sprite.slice()),
                            .picture = picture,
                        };
                    }
                    // (A branch begins on the way of another line.)
                    try self.roundEnds(points[0..lines.len], part.sprite.slice(), branch == 0);
                }
            };
        }
        for (definition.emitters, 0..) |*from, index| {
            if (from.draw != .trail or self.leftOf(self.system.?, seen.instance, index) <= 0) continue;
            // The picture of a dot would leave both ends dark.
            const sprite = if (std.mem.eql(u8, from.sprite.slice(), "soft")) definition_mod.beam_sprite else from.sprite.slice();
            const picture = self.pictures.of(&renderer.assets, sprite, "", 1, 1);
            for (0..seen.instance.emitters[index].particles.len) |number| {
                var points: [parts.most_trail_points]parts.LinePoint = undefined;
                const count = parts.trail(moment, index, number, &points);
                if (count == 0) continue;
                const lines = try self.strips.add(count);
                for (lines, 0..) |*line, nth| {
                    const point = &points[nth];
                    const side = self.across(point.place, points[nth -| 1].place, points[@min(nth + 1, count - 1)].place);
                    line.* = .{
                        .left = moved(point.place, side, point.half),
                        .right = moved(point.place, side, -point.half),
                        .along = @min(point.along, 0.999),
                        .color = point.color,
                        .soft = softOver(from.soft, moment, 2 * point.half),
                        .kind = effects_strips.Line.rod | blendOf(from.blend) | evenOf(sprite),
                        .picture = picture,
                    };
                }
                try self.roundEnds(points[0..lines.len], sprite, true);
            }
        }
        for (definition.ribbons, 0..) |*part, index| {
            if (self.simple and part.distort > 0) continue;
            const picture = self.pictures.of(&renderer.assets, part.sprite.slice(), "", 1, 1);
            var turns = parts.ribbonTurns(moment, index);
            while (turns.next()) |turn| {
                var points: [parts.most_band_points]parts.BandPoint = undefined;
                const count = parts.ribbon(moment, index, turn, &points);
                const lines = if (part.distort > 0) try self.strips.addBending(count) else try self.strips.add(count);
                for (lines, points[0..lines.len]) |*line, *point| line.* = .{
                    .distort = part.distort,
                    .left = point.to,
                    .right = point.from,
                    // Its picture runs from the newest end to the oldest, once.
                    .along = @min(point.age, 0.999),
                    .color = point.color,
                    .soft = softOver(part.soft, moment, parts.distance(point.from, point.to)),
                    .picture = picture,
                    .kind = blendOf(part.blend) | evenOf(part.sprite.slice()),
                };
                // Its newest end is at the blade that draws it, until that has
                // stopped. From then on it gets round, but not in one picture:
                // a short band would lose most of its light at once.
                if (lines.len > 0 and part.distort <= 0 and isLight(part.sprite.slice())) effects_strips.roundBand(lines, .{ @min(points[0].age * part.seconds / @min(round_after, part.seconds), 1), 1 });
            }
        }
    }

    /// Round off the strip that was added last, which goes through `points` and
    /// turns to the camera, where it ends in nothing. What is thinner than a
    /// pixel there has no end to see.
    fn roundEnds(self: *WorldEffects, points: []const parts.LinePoint, sprite: []const u8, first: bool) !void {
        if (points.len < 2 or !isLight(sprite)) return;
        const ends: effects_strips.Round = .{ .first = first and self.endShows(&points[0]), .last = self.endShows(&points[points.len - 1]) };
        if (ends.first or ends.last) try ends.draw(&self.strips, points.len, &self.look);
    }

    fn endShows(self: *const WorldEffects, point: *const parts.LinePoint) bool {
        const sees = self.look.eye[3] > 0.5;
        const off = if (sees) self.look.depthOf(point.place) else 1;
        return point.color[3] > 0.004 and (!sees or off > self.look.reach[2]) and 2 * point.half > self.look.right[3] * off;
    }

    /// Within so many seconds after its blade has stopped a band's newest end is
    /// round.
    const round_after: f32 = 0.2;

    /// Whether it is the picture of a line of light, whose sides end in nothing,
    /// and so may its ends. Another picture is seen to its end and no farther.
    fn isLight(sprite: []const u8) bool {
        return std.mem.eql(u8, sprite, definition_mod.beam_sprite);
    }

    /// `Line.even`, for the picture that is about the same all along.
    fn evenOf(sprite: []const u8) u32 {
        return if (isLight(sprite)) effects_strips.Line.even else 0;
    }

    fn blendOf(blend: definition_mod.Blend) u32 {
        return if (blend == .additive) effects_strips.Line.adds else 0;
    }

    /// How softly something `wide` meets what stands behind it
    /// (`effects_soft.wgsl`), if its file `says` over how many metres or not.
    fn softOver(says: ?f32, moment: *const Moment, wide: f32) f32 {
        return if (says) |metres| metres * moment.size else -definition_mod.own_soft * wide;
    }

    /// Which way a line through `place` is wide, so it faces the camera.
    fn across(self: *const WorldEffects, place: [3]f32, before: [3]f32, after: [3]f32) [3]f32 {
        const way = math.vec3(after[0] - before[0], after[1] - before[1], after[2] - before[2]);
        const eye = self.look.eye;
        const to_eye = if (eye[3] > 0.5)
            math.vec3(eye[0] - place[0], eye[1] - place[1], eye[2] - place[2])
        else
            math.vec3(-self.look.forward[0], -self.look.forward[1], -self.look.forward[2]);
        const side = zm.cross3(way, to_eye);
        const long = zm.length3(side)[0];
        if (!(long > 1e-7)) return self.look.right[0..3].*;
        return .{ side[0] / long, side[1] / long, side[2] / long };
    }
};

/// `view`, the game's own camera, shaken by what plays near it: only what is
/// drawn shakes (`effects/shaking.zig`).
pub fn shaken(view: EntityCamera, world: *const World, presentation: ?smooth_motion.Presentation) EntityCamera {
    const lag = if (presentation) |shown| shown.lag() else 0;
    const thrown = effects.shaking.stand(world, view.pos, view.forward, view.up, lag) orelse return view;
    var out = view;
    out.pos = thrown.position;
    out.up = thrown.up;
    return out;
}

fn moved(place: [3]f32, way: [3]f32, by: f32) [3]f32 {
    return .{ place[0] + way[0] * by, place[1] + way[1] * by, place[2] + way[2] * by };
}

fn scaled(place: [3]f32, by: f32) [3]f32 {
    return .{ place[0] * by, place[1] * by, place[2] * by };
}

fn distance(left: [3]f32, right: [3]f32) f32 {
    return lengthOf(.{ left[0] - right[0], left[1] - right[1], left[2] - right[2] });
}

fn lengthOf(way: [3]f32) f32 {
    return @sqrt(way[0] * way[0] + way[1] * way[1] + way[2] * way[2]);
}

/// What the world is lit by this frame, for the particles that are lit too.
fn sceneLight(renderer: *const WorldRenderer) effects_draw.SceneLight {
    const pipeline = &renderer.pipeline;
    return .{
        .scene = pipeline.uniform_buffer,
        .scene_size = wgpu.wgpuBufferGetSize(pipeline.uniform_buffer),
        .lights = pipeline.light_buffer,
        .lights_size = wgpu.wgpuBufferGetSize(pipeline.light_buffer),
        .indices = pipeline.cluster_indices_buffer,
        .indices_size = wgpu.wgpuBufferGetSize(pipeline.cluster_indices_buffer),
        .offsets = pipeline.cluster_offsets_buffer,
        .offsets_size = wgpu.wgpuBufferGetSize(pipeline.cluster_offsets_buffer),
        .shadow = pipeline.shadow_data_buffer,
        .shadow_size = wgpu.wgpuBufferGetSize(pipeline.shadow_data_buffer),
        .environment = pipeline.env_uniform_buffer,
        .environment_size = wgpu.wgpuBufferGetSize(pipeline.env_uniform_buffer),
        .sun_map = pipeline.csm_view,
        .lamp_maps = pipeline.point_shadow_view,
        .spot_maps = pipeline.spot_shadow_view,
        .atlas = pipeline.shadow_atlas_buffer,
        .atlas_size = wgpu.wgpuBufferGetSize(pipeline.shadow_atlas_buffer),
        .air = pipeline.env_views[1],
        .table = pipeline.env_views[2],
        .bounces = renderer.bounced.used != null,
        .compare = pipeline.shadow_sampler,
        .compare_round = pipeline.shadow_wrap_sampler,
        .smooth = pipeline.env_sampler,
    };
}

test {
    _ = @import("world_effects_tests.zig");
    _ = @import("effects_panes_tests.zig");
    _ = @import("effects_simple_tests.zig");
    _ = @import("effects_small_tests.zig");
    _ = @import("effects_bounced_tests.zig");
    _ = @import("effects_strips_tests.zig");
}
