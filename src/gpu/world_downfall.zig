//! What a `WorldRenderer` does about rain, snow and sand (docs/RENDERING.md →
//! "Rain, snow and sand", "Wet and snowed-on ground"): asks the weather what
//! falls this frame and what lies, asks for the casters over the camera when the
//! map from above has to be drawn again, and lays the drops over the finished
//! scene. `gpu/downfall.zig` has the card's side.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const ShownShapes = @import("../animation/shown_shapes.zig").ShownShapes;
const asset_cache = @import("../assets/cache.zig");
const asset_path = @import("../assets/asset_path.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const cloth_mod = @import("../cloth/cloth.zig");
const height_map = @import("../terrain/height_map.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const weather_rules = @import("../environment/weather.zig");
const sky_clouds = @import("../environment/clouds.zig");
const numbers = @import("../environment/downfall.zig");
const cluster = @import("cluster.zig");
const per_view = @import("per_view.zig");
const PerView = per_view.PerView;
const wet_ground = @import("../environment/wet_ground.zig");
const Haze = @import("../environment/haze.zig").Haze;
const rendering_settings = @import("../project/rendering_settings.zig");
const adapter_class = @import("adapter_class.zig");
const culling = @import("culling.zig");
const downfall_mod = @import("downfall.zig");
const forward = @import("forward_pipeline.zig");
const world_air = @import("world_air.zig");
const world_lightning = @import("world_lightning.zig");
const world_materials = @import("world_materials.zig");
const world_visibility = @import("world_visibility.zig");
const shadow_cull = @import("shadow_cull.zig");
const world_renderer = @import("world_renderer.zig");
const FrameSize = @import("render_scale.zig").FrameSize;
const WorldRenderer = world_renderer.WorldRenderer;

/// Which picture the drops are laid over. One is a pixel or two wide and somewhere
/// else on the next frame: what looks into the past keeps a tenth of it.
pub const Shows = enum {
    /// The scene as it is drawn.
    scene,
    /// The scene once `taa` has smoothed it, and never its history.
    smoothed,
    /// The picture that was rebuilt over time or made larger, at its own size
    /// (docs/RENDERING.md → "Small particles").
    whole,
};

/// That, with the size of the scene's depth and how far this frame's jitter moved it.
pub const Onto = struct {
    on: Shows = .scene,
    size: FrameSize = .native(1, 1),
    jitter: [2]f32 = .{ 0, 0 },
};

/// Everything it keeps for a renderer; null in one nothing has fallen in.
pub const State = struct {
    downfall: downfall_mod.Downfall,
    /// Each view's camera in its frame before: a drop is as long as the way
    /// it goes past the camera, not past the ground.
    before: PerView(Before) = .{},
    volume: culling.Frustum = undefined,
    /// Where this frame's drops go.
    shows: Shows = .scene,
    /// The waters that blend, in a frame that draws the map from above.
    waters: std.ArrayList(forward.DrawCommand) = .empty,
    /// Which step each cloth hangs in for the map from above (`stepFrom`).
    hung: std.AutoArrayHashMapUnmanaged(Hanging, Hung) = .empty,
    /// Counts the frames that asked whether that map has to be drawn.
    looks: u32 = 0,

    const Before = struct { world: u64, time: f32, eye: [3]f32 };
    const Hanging = struct { world: u64, cloth: Entity };
    const Hung = struct { steps: [3]i32, look: u32 };

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.hung.deinit(allocator);
        self.waters.deinit(allocator);
        self.downfall.deinit();
        self.* = undefined;
    }
};

/// A camera that went farther than this in a second was set down there.
const fastest: f32 = 300;
/// How wet the ground is when the first water stands on it (`env_weathered`).
const wet_enough: f32 = 0.35;

/// Which of the lit shader's pipelines this frame draws with: a scene with a
/// `Weather` and an `Environment` has those that know of it, plain or full by
/// `weather_quality`. A project's own
/// shaders are compiled for one or the other, so a change compiles them again.
pub fn choose(self: *WorldRenderer, world: *const World, outdoors: bool, settings: rendering_settings.Settings) void {
    const weathered: forward.Weathering = if (!outdoors or weather_rules.now(world) == null) .none else if (pictureOf(settings).puddles) .full else .plain;
    if (weathered == self.pipeline.weathered) return;
    self.pipeline.weathered = weathered;
    self.pipeline.layered.forgetWeather(weathered);
    self.pipeline.surfaced.forgetWeather(weathered);
    if (self.reflections) |*there| there.surfaces.forgetWeather(weathered);
    if (self.past_aside.reflections) |*there| there.surfaces.forgetWeather(weathered);
    self.forgetKept();
    self.dropCustomPipelines();
    // A host that warmed up compiles them all now, together, as the scene
    // comes, not one in each frame that first asks.
    if (weathered != .none and self.pipeline.lit.plain_ready) self.pipeline.warmUp();
    if (self.pipeline.lit.plain_ready) warmUp(self);
}

/// The drops' own pipelines, for a host that warms up: there while the scene
/// has a `Weather`, dry or not.
pub fn warmUp(self: *WorldRenderer) void {
    if (self.pipeline.weathered != .none) {
        if (self.downfall == null) self.downfall = .{ .downfall = .init(self.device, self.queue) };
        self.downfall.?.downfall.warmUp(&self.pipeline, self.follows_all);
    } else if (self.downfall) |*state| {
        state.downfall.warm = false;
        self.pipeline.last_before_main = null;
        self.pipeline.bindRainMap(null);
        state.downfall.release();
    }
}

fn pictureOf(settings: rendering_settings.Settings) numbers.Picture {
    const quality: numbers.Quality = settings.weather_quality orelse .auto;
    return quality.picture(!adapter_class.isOwnCard());
}

/// This frame's rain and wet ground, readied. Before anything is collected.
pub fn begin(self: *WorldRenderer, input: world_air.Input, uniforms: *env_uniforms.EnvUniforms) void {
    self.pipeline.last_before_main = null;
    self.pipeline.wet = false;
    // A reflection probe keeps its picture: no drop belongs in it.
    if (self.capturing) {
        if (self.downfall) |*state| state.downfall.begun = null;
        return;
    }
    if (input.target.width == 0 or input.target.height == 0) return off(self);
    const now = weather_rules.now(input.world) orelse return off(self);
    const lies = wet_ground.lies(&now);
    if (!(now.rain + now.snow + now.sand + now.lightning > 0) and !lies) return off(self);

    const ground = groundOf(self, input.world);
    const eye: [4]f32 = input.camera.position();
    const view: downfall_mod.ViewName = if (self.readback) .picture else .{ .live = world_air.liveView(self) };
    const world_identity = input.world.write_revision >> 40;
    const projection = input.camera.projectionMatrix(@as(f32, @floatFromInt(input.target.width)) / @as(f32, @floatFromInt(input.target.height)));
    const around = if (projection[2][3] == 0) lookedAt(self, &input, ground) else eye[0..3].*;
    uniforms.rain_around = .{ around[0], around[1], around[2], 0 };
    const above: numbers.Above = if (self.downfall) |*held| held.downfall.aboveFor(view, world_identity, around, ground) else .around(around, ground);
    const share = if (sky_clouds.of(input.world, input.time)) |sky| numbers.shareAt(ground.heightOf(eye[0..3].*), sky.bottom, sky.top) else 1;
    const weather = components.weather_mod.active(input.world).?;
    const wind = weather_rules.windOf(input.world).?;
    const picture = pictureOf(input.settings);
    const falling = numbers.falling(&.{
        .now = now,
        .carried = if (weather.begun) wind.carried else null,
        .seconds = input.time,
        .up = above.up,
        .share = share,
        .bolt = if (world_lightning.flashOf(self, &input)) |flash| flash.asBolt() else null,
    }, picture.part);
    if (falling.total == 0 and !lies) return off(self);

    if (self.downfall == null) self.downfall = .{ .downfall = .init(self.device, self.queue) };
    const state = &self.downfall.?;
    const onto = input.drops;
    state.shows = onto.on;
    const velocity = cameraVelocity(state, view, world_identity, input.time, eye[0..3].*);
    const pixel = 2 / @max(@abs(projection[1][1]) * @as(f32, @floatFromInt(if (onto.on == .whole) onto.size.shown_height else input.drawn_height)), 1e-3);
    const splash = numbers.splashAt(input.time);
    const ratio = onto.size.ratio();
    var params = downfall_mod.Params{
        .view_proj = math.matToColMajor(input.view_proj),
        .eye = .{ eye[0], eye[1], eye[2], pixel },
        .eye_velocity = .{ velocity[0], velocity[1], velocity[2], if (projection[2][3] == 0) 1 else 0 },
        .up = .{ above.up[0], above.up[1], above.up[2], numbers.swayAt(input.time) },
        .map_u = above.row(above.u),
        .map_v = above.row(above.v),
        .map_up = above.row(above.up),
        .map = .{ numbers.Above.side, numbers.Above.over, numbers.Above.over + numbers.Above.under, 0 },
        .splash = .{ splash[0], splash[1], 0, 0 },
        .drawn = .{ ratio[0], ratio[1], onto.jitter[0], onto.jitter[1] },
        .count = .{ falling.len, falling.total, 0, 0 },
        .layers = std.mem.zeroes([numbers.most_layers]numbers.Layer),
    };
    @memcpy(params.layers[0..falling.len], falling.slice());
    if (!state.downfall.begin(&.{
        .view = view,
        .world_identity = world_identity,
        .texels = picture.texels,
        .above = above,
        .total = falling.total,
        .params = params,
    }, &self.pipeline)) {
        // Everything is out in the open then.
        self.pipeline.bindRainMap(null);
        uniforms.wet = wet_ground.of(&now, &above, 0, input.time);
        self.pipeline.wet = now.wetness > wet_enough and picture.puddles;
        return;
    }
    // Bound while it is there, so that ground that dries makes no new group.
    self.pipeline.bindRainMap(state.downfall.mapOfFrame().?.forGround());
    uniforms.wet = wet_ground.of(&now, &above, picture.texels, input.time);
    self.pipeline.wet = now.wetness > wet_enough and picture.puddles;
    self.pipeline.last_before_main = .{ .context = &state.downfall, .record = record };
}

/// The weather's haze as fog over the frame's uniforms, which hold the light
/// under the clouds by now.
pub fn hazeOver(self: *const WorldRenderer, input: world_air.Input, haze: *const Haze, uniforms: *env_uniforms.EnvUniforms) void {
    const eye: [4]f32 = input.camera.position();
    haze.intoFog(uniforms, groundOf(self, input.world).heightOf(eye[0..3].*));
}

/// Nothing falls and nothing is wet this frame: what it held is given back.
pub fn off(self: *WorldRenderer) void {
    self.pipeline.last_before_main = null;
    self.pipeline.wet = false;
    // Before its buffer goes.
    self.pipeline.bindRainMap(null);
    const state = if (self.downfall) |*held| held else return;
    state.before = .{};
    state.hung.clearRetainingCapacity();
    if (state.downfall.holdsMemory()) state.downfall.release();
}

/// Whether the map from above is drawn this frame, and then everything it holds
/// is asked for, seen or not. After `syncKept`, before anything is collected.
pub fn reach(self: *WorldRenderer, world: *const World) void {
    const state = if (self.downfall) |*held| held else return;
    const map = state.downfall.mapOfFrame() orelse return;
    const mark = [2]u64{ self.casterMark(), groundMark(self, state, world, numbers.Above.side / @as(f32, @floatFromInt(map.texels))) };
    if (map.mark) |drawn| if (drawn[1] == mark[1] and !changedIn(self, map, drawn[0])) {
        map.mark = mark;
        return;
    };
    state.downfall.drawMap(mark);
    state.waters.clearRetainingCapacity();
    if (self.cull_view == null) return;
    var matrix: math.Mat = undefined;
    for (&matrix, map.above.viewProj()) |*row, lane| row.* = lane;
    state.volume = .fromViewProj(matrix);
    const count = self.cull_reach.lights.len;
    const lights = world_visibility.roomOf(self).lights;
    lights[count] = .{ .seen = .{}, .holds = .{ .boxes = (&state.volume)[0..1] }, .above = true };
    self.cull_reach = .{ .lights = lights[0 .. count + 1] };
}

/// Where the frame's shadow maps are kept ones, no draw of the frame holds a
/// kept caster that the camera does not see (docs/RENDERING.md → "Kept shadow
/// maps"): the map from above is planned as one of them, with or without a light
/// that casts. Of its own keeping it knows by its mark, so it is drawn whole.
pub fn planMap(self: *WorldRenderer, arena: std.mem.Allocator, work: *shadow_cull.Work) !void {
    const state = if (self.downfall) |*held| held else return;
    const map = state.downfall.mapOfFrame() orelse return;
    if (state.downfall.redraw == null) return;
    var matrix: math.Mat = undefined;
    for (&matrix, map.above.viewProj()) |*row, lane| row.* = lane;
    const first = work.pieces.items.len;
    // What moved lately is with the restless ones, wherever it stands now.
    for ([_]@FieldType(shadow_cull.Piece, "layer"){ .still, .moving }) |layer| try work.pieces.append(arena, .{
        .matrix = matrix,
        .rect = .square(map.texels),
        .side = map.texels,
        .fill = .nothing,
        .layer = layer,
    });
    try work.passes.append(arena, .{
        .target = .{ .view = map.view, .name = "rain_map", .list = 0 },
        .clear = true,
        .first = @intCast(first),
        .count = 2,
        .from_above = true,
    });
    state.downfall.planned = true;
}

/// The frame did not reach the card, nor did what it drew from above.
pub fn lost(self: *WorldRenderer) void {
    if (self.downfall) |*state| state.downfall.lost();
}

/// Whether the map from above is drawn this frame, and wants the grid of every water
/// that blends.
pub fn takesWater(self: *const WorldRenderer) bool {
    return if (self.downfall) |*state| state.downfall.redraw != null else false;
}

/// A `Water` that blends casts no shadow, and what falls ends at it all the same:
/// the map from above takes it by itself, seen or not.
pub fn addWater(self: *WorldRenderer, mesh: *const forward.MeshBuffer, model: math.Mat, material: world_materials.ResolvedMaterial) !void {
    if (!takesWater(self)) return;
    const state = &self.downfall.?;
    var made = self.madeDraw(mesh, model, material, .{}, false);
    made.draw.instance_offset = @intCast(self.instances.items.len);
    made.draw.cast_shadows = true;
    try self.instances.append(self.allocator, made.instance);
    if (self.velocity_frame) try self.instance_previous.append(self.allocator, .of(model));
    try state.waters.append(self.allocator, made.draw);
}

/// The solid draws of the frame, right before its passes are recorded.
pub fn ready(self: *WorldRenderer, draws: []const forward.DrawCommand) void {
    const state = if (self.downfall) |*held| held else return;
    state.downfall.casters = draws;
    // The buffer can have grown since they were gathered.
    for (state.waters.items) |*draw| draw.instance_buffer = self.instance_buffer;
    state.downfall.waters = state.waters.items;
}

/// Whether drops are drawn over the picture a history is made of, which it has
/// to know (`layer_change.zig`): they leave no motion vector.
pub fn falls(self: *const WorldRenderer) bool {
    const state = if (self.downfall) |*held| held else return false;
    return state.shows == .scene and state.downfall.falls();
}

/// What falls, over the picture so far.
pub fn show(self: *WorldRenderer, picture: wgpu.WGPUTextureView, hdr: bool) void {
    const state = if (self.downfall) |*held| held else return;
    state.downfall.show(picture, self.pipeline.depth_view, if (hdr) self.pipeline.hdr_format else self.pipeline.surface_format, .{ .light = hdr, .whole = state.shows == .whole });
}

/// The same over a picture `taa` has smoothed: it would keep a tenth of a streak
/// that is somewhere else in every frame.
pub fn overSmoothed(self: *WorldRenderer) ?forward.Over {
    const state = if (self.downfall) |*held| held else return null;
    if (state.downfall.falls()) return .{ .context = self, .draw = showOver };
    state.downfall.begun = null;
    return null;
}

fn showOver(context: *anyopaque, target: wgpu.WGPUTextureView) void {
    show(@ptrCast(@alignCast(context)), target, true);
}

/// What falls, in the picture behind glass too: a window would show dry weather.
pub fn behindGlass(self: *WorldRenderer) ?forward.Over {
    const state = if (self.downfall) |*held| held else return null;
    return if (state.downfall.falls()) .{ .context = self, .draw = layBehind } else null;
}

fn layBehind(context: *anyopaque, target: wgpu.WGPUTextureView) void {
    const self: *WorldRenderer = @ptrCast(@alignCast(context));
    self.downfall.?.downfall.lay(target, self.pipeline.depth_view, self.pipeline.hdr_format, .{ .light = true });
}

fn record(context: *anyopaque, encoder: wgpu.WGPUCommandEncoder, pipeline: *const forward.ForwardPipeline) void {
    const downfall: *downfall_mod.Downfall = @ptrCast(@alignCast(context));
    downfall.record(encoder, pipeline);
}

fn changedIn(self: *const WorldRenderer, map: *const downfall_mod.Map, mark: u64) bool {
    const changes = self.castersChangedSince(mark);
    if (changes.all) return true;
    for (changes.boxes) |boxes| for (boxes) |box| {
        if (map.above.holds(box.min, box.max)) return true;
    };
    return false;
}

/// The ground is no kept draw: which height maps and noise fields there are,
/// where they stand, and how much of them has arrived.
fn groundMark(self: *const WorldRenderer, state: *State, world: *const World, texel: f32) u64 {
    var hasher = std.hash.Wyhash.init(0xD0F4);
    for (world.entitiesWith(components.Terrain)) |entity| {
        const terrain = world.getComponent(entity, components.Terrain) orelse continue;
        hasher.update(std.mem.asBytes(&entity));
        const placed = math.matToBytes(self.world_matrices.worldOf(entity));
        hasher.update(&placed);
        if (world.getComponent(entity, height_map.Handle)) |handle| std.hash.autoHash(&hasher, handle.id);
        for ([_]f32{ terrain.size, terrain.height, terrain.frequency }) |number| std.hash.autoHash(&hasher, @as(u32, @bitCast(number)));
        std.hash.autoHash(&hasher, .{ terrain.cast_shadows, terrain.resolution, terrain.octaves, terrain.seed });
    }
    // Where water stands that blends.
    for (world.entitiesWith(components.Water)) |entity| {
        const water = world.getComponent(entity, components.Water) orelse continue;
        hasher.update(std.mem.asBytes(&entity));
        const placed = math.matToBytes(self.world_matrices.worldOf(entity));
        hasher.update(&placed);
        std.hash.autoHash(&hasher, [2]u32{ @bitCast(water.size[0]), @bitCast(water.size[1]) });
        // A tide is a map every few seconds, not one a frame.
        std.hash.autoHash(&hasher, steps(water.tideAt(self.frame_time), 8));
    }
    // What grows by rule is no kept draw either: a new cell of it over the
    // ground of the map, or another rule.
    std.hash.autoHash(&hasher, self.height_scatter.grown_near);
    std.hash.autoHash(&hasher, self.height_terrains.stats.missing);
    std.hash.autoHash(&hasher, self.chunk_uploads_total);
    std.hash.autoHash(&hasher, self.chunk_drops_total);
    inline for (.{ components.Planet, components.TerrainVolume }) |Made| for (world.entitiesWith(Made)) |entity| {
        const made = world.getComponent(entity, Made) orelse continue;
        hasher.update(std.mem.asBytes(&entity));
        hashPlace(self, &hasher, entity);
        std.hash.autoHash(&hasher, made.cast_shadows);
    };
    // Nor is a mesh that every frame collects anew, for its ink line, its face or
    // its shape: which one it is, where it stands, and how far it has morphed. An
    // animated body is not in the map.
    inline for (.{ components.Outline, components.FaceShading, components.Morph, components.BlendShapes, ShownShapes }) |Loosens| for (world.entitiesWith(Loosens)) |entity| {
        const known = self.kept.table.stateOf(entity);
        if (known.kind != .loose or known.animated) continue;
        const renderer = world.getComponent(entity, components.MeshRenderer) orelse continue;
        if (!renderer.cast_shadows or !renderer.visible) continue;
        hasher.update(std.mem.asBytes(&entity));
        hasher.update(renderer.getMesh());
        hashPlace(self, &hasher, entity);
        if (!shapesShow(self, renderer.getMesh(), entity, texel)) continue;
        if (Loosens == components.Morph) {
            const morph = world.getComponent(entity, components.Morph) orelse continue;
            // In eighths: a shape on its way is a few maps, not one a frame.
            for ([_][4]f32{ morph.weights, morph.more_weights }) |weights| for (weights) |weight| {
                std.hash.autoHash(&hasher, steps(weight, 8));
            };
            hasher.update(morph.named[0..morph.named_len]);
        }
        if (Loosens == components.BlendShapes or Loosens == ShownShapes) {
            const there = world.getComponent(entity, Loosens) orelse continue;
            const shapes: *const components.BlendShapes = if (Loosens == ShownShapes) &there.worn else there;
            std.hash.autoHash(&hasher, shapes.replace);
            for (shapes.list()) |*row| {
                hasher.update(row.getShape());
                std.hash.autoHash(&hasher, steps(row.weight, 8));
            }
        }
    };
    // Cloth is somewhere else in every frame: where it hangs, and roughly where it
    // is, so that a flag that waves has no map drawn and one that falls has.
    state.looks +%= 1;
    for (world.entitiesWith(cloth_mod.Handle)) |entity| {
        const cloth = world.getComponent(entity, components.Cloth) orelse continue;
        const handle = world.getComponent(entity, cloth_mod.Handle) orelse continue;
        if (!cloth.enabled or !cloth.cast_shadows) continue;
        hasher.update(std.mem.asBytes(&entity));
        hashPlace(self, &hasher, entity);
        std.hash.autoHash(&hasher, hangsIn(self, state, world, entity, &handle.instance.sim.bounds));
    }
    // A cloth nobody has asked about for a while is gone, or its scene is.
    var index = state.hung.count();
    while (index > 0) {
        index -= 1;
        if (state.looks -% state.hung.values()[index].look > 600) state.hung.swapRemoveAt(index);
    }
    return hasher.final();
}

/// The steps the middle of a cloth's `bounds` is in, kept for the next frame.
fn hangsIn(self: *const WorldRenderer, state: *State, world: *const World, cloth: Entity, bounds: *const cloth_mod.Aabb) [3]i32 {
    const key = State.Hanging{ .world = world.write_revision >> 40, .cloth = cloth };
    const last = state.hung.get(key);
    var now: [3]i32 = undefined;
    for (&now, 0..) |*step, axis| step.* = stepFrom((bounds.min[axis] + bounds.max[axis]) * 0.5, if (last) |known| known.steps[axis] else null);
    // Without the memory for it each frame counts alone, which is only slower.
    state.hung.put(self.allocator, key, .{ .steps = now, .look = state.looks }) catch return now;
    return now;
}

/// Whether a shape of `entity`'s model moves a point by as much as a `texel` of the
/// map. A mouth that speaks and an eye that blinks do not: no map is drawn for them.
/// Each is looked at worn whole and by itself: many small ones that push one point the
/// same way are not added up.
fn shapesShow(self: *const WorldRenderer, mesh: []const u8, entity: Entity, texel: f32) bool {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const key = asset_cache.keyOf(&buffer, asset_path.parseRef(mesh).path) orelse return true;
    const asset = (self.assets.meshes.get(key) orelse return true) orelse return true;
    const scale = largestScale(self.world_matrices.worldOf(entity));
    for (asset.model.primitives) |*primitive| {
        if (primitive.morph == null) continue;
        const bends = primitive.pose_bounds orelse return true;
        const larger = scale * largestScale(primitive.transform);
        // Written so that a NaN counts as a move.
        for (bends.morphs) |far| if (!(far * larger < texel)) return true;
    }
    return false;
}

fn largestScale(placed: math.Mat) f32 {
    var most: f32 = 0;
    for (0..3) |axis| most = @max(most, math.length3(placed[axis])[0]);
    return most;
}

/// Which step of two metres `middle` is in: the one it was in (`last`) while it
/// is no more than a metre and a half from the middle of that, so what waves
/// over the border of two stays in one.
fn stepFrom(middle: f32, last: ?i32) i32 {
    if (last) |step| if (@abs(middle - 2 * @as(f32, @floatFromInt(step))) <= 1.5) return step;
    return steps(middle, 0.5);
}

fn hashPlace(self: *const WorldRenderer, hasher: *std.hash.Wyhash, entity: Entity) void {
    const placed = math.matToBytes(self.world_matrices.worldOf(entity));
    hasher.update(&placed);
}

/// `value` in whole steps, of which one is `1 / to_one` long.
fn steps(value: f32, to_one: f32) i32 {
    return @intFromFloat(std.math.clamp(@round(env_uniforms.finite(value, 0) * to_one), -1e6, 1e6));
}

/// Metres a second of a view's camera; 0 in a picture by itself and after a cut.
fn cameraVelocity(state: *State, view: downfall_mod.ViewName, world: u64, time: f32, eye: [3]f32) [3]f32 {
    if (view != .live) return .{ 0, 0, 0 };
    const then = state.before.swap(view.live, .{ .world = world, .time = time, .eye = eye }) orelse return .{ 0, 0, 0 };
    const step = time - then.time;
    if (then.world != world or !(step > 1e-4 and step < 0.25)) return .{ 0, 0, 0 };
    var out: [3]f32 = undefined;
    var speed: f32 = 0;
    for (&out, eye, then.eye) |*axis, here, there| {
        axis.* = (here - there) / step;
        speed += axis.* * axis.*;
    }
    return if (speed < fastest * fastest) out else .{ 0, 0, 0 };
}

/// Where a camera without perspective looks, by the meshes in its picture (`numbers.Looked`).
fn lookedAt(self: *const WorldRenderer, input: *const world_air.Input, ground: numbers.Ground) [3]f32 {
    const view = input.camera.viewMatrix();
    const eye: [4]f32 = input.camera.position();
    var looked = numbers.Looked.from(eye[0..3].*, .{ -view[0][2], -view[1][2], -view[2][2] }, ground);
    for (input.world.entitiesWith(components.MeshRenderer)) |entity| {
        const mesh = input.world.getComponent(entity, components.MeshRenderer) orelse continue;
        if (!mesh.visible) continue;
        const at = self.world_matrices.worldOf(entity)[3];
        const shown: [4]f32 = math.mul(at, input.view_proj);
        if (@abs(shown[0]) <= 1 and @abs(shown[1]) <= 1 and shown[2] >= 0 and shown[2] <= 1) looked.add(.{ at[0], at[1], at[2] });
    }
    return looked.place(ground, cluster.clipPlanes(input.camera.projectionMatrix(1)).far);
}

fn groundOf(self: *const WorldRenderer, world: *const World) numbers.Ground {
    const planet = world_renderer.planetOf(world, &self.world_matrices) orelse return .flat(world);
    return .{ .centre = planet.center, .radius = @max(env_uniforms.finite(planet.radius, 1), 1) };
}

test {
    _ = @import("per_view.zig");
    _ = @import("downfall.zig");
    _ = @import("downfall_render_tests.zig");
    _ = @import("wet_ground_render_tests.zig");
    _ = @import("weather_corners_render_tests.zig");
}

test "a cloth that waves over a border stays in its step, and one that goes on is in the next" {
    try std.testing.expectEqual(@as(i32, 0), stepFrom(0.9, null));
    try std.testing.expectEqual(@as(i32, 1), stepFrom(1.1, null));
    for ([_]f32{ 1.1, 0.9, 1.4, -1.4 }) |middle| try std.testing.expectEqual(@as(i32, 0), stepFrom(middle, 0));
    try std.testing.expectEqual(@as(i32, 1), stepFrom(1.6, 0));
    try std.testing.expectEqual(@as(i32, 1), stepFrom(0.6, 1));
    try std.testing.expectEqual(@as(i32, -20), stepFrom(-40, 1));
    // What no cloth should say has a step as well.
    try std.testing.expectEqual(@as(i32, 0), stepFrom(std.math.nan(f32), 3));
    try std.testing.expectEqual(@as(i32, 0), stepFrom(std.math.inf(f32), 3));
    try std.testing.expectEqual(@as(i32, 1_000_000), stepFrom(3e38, 3));
}

test "a drop is as long as the way it goes past a moving camera, and a cut is no way" {
    var state = State{ .downfall = .init(null, null) };
    const live = downfall_mod.ViewName{ .live = 1 };
    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, cameraVelocity(&state, live, 1, 1, .{ 0, 0, 0 }));
    try std.testing.expectApproxEqAbs(@as(f32, 30), cameraVelocity(&state, live, 1, 1.1, .{ 3, 0, 0 })[0], 1e-3);
    // The other half of a split screen, drawn in between: each goes its own way.
    const other = downfall_mod.ViewName{ .live = 2 };
    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, cameraVelocity(&state, other, 1, 1.1, .{ 50, 0, 0 }));
    try std.testing.expectApproxEqAbs(@as(f32, 30), cameraVelocity(&state, live, 1, 1.15, .{ 4.5, 0, 0 })[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, -20), cameraVelocity(&state, other, 1, 1.15, .{ 49, 0, 0 })[0], 1e-3);
    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, cameraVelocity(&state, live, 1, 1.2, .{ 900, 0, 0 }));
    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, cameraVelocity(&state, live, 2, 1.3, .{ 901, 0, 0 }));
    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, cameraVelocity(&state, .picture, 2, 1.35, .{ 902, 0, 0 }));
}
