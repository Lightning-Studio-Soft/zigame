//! **The shadow maps the renderer keeps** (docs/RENDERING.md → "Kept shadow
//! maps"): which of the sun's cascades, the lamps' faces and the spots' maps a
//! frame can take over from the frames before, and what of them it draws again.
//!
//! `chooseShadowMaps` comes before anything is culled: a cascade may be looked
//! up in a map drawn for an earlier camera, and a light keeps the slot its map
//! is in. `planShadowMaps` comes once the frame's draws are collected, and
//! `beginShadowMaps` hands the passes to `ForwardPipeline.renderWithSky`.
//!
//! A frame that keeps nothing (`Keeping.ready`, a reflection probe's capture,
//! `keep_shadow_maps` off) draws every map as it always was, over whatever was
//! kept: `forget` then.
const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const air_block_turns = @import("air_block_turns.zig");
const caster_changes = @import("caster_changes.zig");
const constants = @import("constants.zig");
const crowd_draw = @import("crowd_draw.zig");
const culling = @import("culling.zig");
const forward = @import("forward_pipeline.zig");
const kept_draws = @import("kept_draws.zig");
const kept_gather = @import("kept_gather.zig");
const lamp_count = @import("lamp_count.zig");
const shadow = @import("shadow_system.zig");
const shadow_atlas = @import("shadow_atlas.zig");
const shadow_contact = @import("shadow_contact.zig");
const shadow_cull = @import("shadow_cull.zig");
const shadow_keep = @import("shadow_keep.zig");
const world_downfall = @import("world_downfall.zig");
const world_renderer = @import("world_renderer.zig");

const Allocator = std.mem.Allocator;
const Mat = math.Mat;
const Rect = shadow_keep.Rect;
const Region = shadow_keep.Region;
const GpuLight = @import("../scene/light/light.zig").GpuLight;
const World = @import("../ecs/world.zig").World;
const WorldRenderer = world_renderer.WorldRenderer;

const most_suns = constants.MAX_SUN_CASCADES;
const most_lamps = constants.MAX_SHADOW_CASTING_LIGHTS;
const most_spots = constants.MAX_SPOT_SHADOWS;
const lamps_from = most_suns;
const spots_from = lamps_from + most_lamps * 6;
const under_map = spots_from + most_spots;
const map_count = under_map + 4;
/// Boxes of moving casters a map looks at one by one; of more, neighbours are
/// taken together.
const most_boxes = 256;
comptime {
    // A layer of the fog's blocks remembers two frames of them.
    std.debug.assert(2 * most_boxes <= air_block_turns.most_stirred);
}

/// What a map is a picture of this frame.
const Wanted = struct {
    /// Its index in `Maps.maps`.
    map: u32,
    /// The matrix of the map's own first corner, and for a cascade the way to
    /// the windows around it.
    view_proj: Mat,
    sun: ?*const shadow.SunShadow = null,
    side: u32,
    window: Rect,
    list: u32,
    name: []const u8,
    whose: shadow_cull.Whose,
};

const Back = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    side: u32,

    fn bytes(self: *const Back) u64 {
        return bytesOf(self.side);
    }

    fn bytesOf(side: u32) u64 {
        return @as(u64, side) * side * @sizeOf(f32);
    }

    fn deinit(self: *const Back) void {
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureRelease(self.texture);
    }
};

/// What `WorldRenderer` keeps of its shadow maps from frame to frame.
pub const Maps = struct {
    models: @import("kept_models.zig").Casters = .{},
    maps: [map_count]shadow_keep.Map = @splat(.{}),
    backs: [map_count]?Back = @splat(null),
    /// The maps this frame draws or looks at, and for how many frames each
    /// back's map was none of them.
    planned: std.StaticBitSet(map_count) = .empty,
    unused: [map_count]u32 = @splat(0),
    /// Frames after which the back of a map nobody asks for is let go; fewer in
    /// a test.
    rest: u32 = shadow_keep.back_rest,
    /// Bytes all backs together may take (`Environment.shadow_memory`).
    back_limit: u64 = std.math.maxInt(u64),
    suns: [most_suns]?shadow_keep.Sun = @splat(null),
    windows: [most_suns]Rect = undefined,
    /// Of which changes the fog's blocks were told, of each of the sun's maps (`air_blocks.zig`); null: they know of
    /// no map. A mirror draws over a map and not over the blocks: the window's map is drawn whole again then, and
    /// what is in it may be the same.
    told_blocks: [most_suns]?u64 = @splat(null),
    drawer: ?shadow_cull.Drawer = null,
    /// A test's: the same maps, but each drawn whole every frame.
    whole: bool = false,
    /// Texels of the atlas drawn in a frame before the rest waits.
    budget: u64 = shadow_atlas.budget,
    /// From how many triangles on a map has a back (`shadow_keep.Want`).
    worth_a_back: u64 = shadow_keep.worth_a_back,
    /// Whether this frame's maps are kept ones.
    choosing: bool = false,
    work: ?shadow_cull.Work = null,
    /// The buffer the movers' instances were to be in when they were listed.
    listed_in: wgpu.WGPUBuffer = null,
    /// This frame's layer views, released once its passes are recorded.
    views: std.ArrayList(wgpu.WGPUTextureView) = .empty,
    /// The sun's texture its maps were drawn into (`ForwardPipeline.sun_shadow_made`).
    sun_texture: u32 = 0,
    /// The lamps' and spots' maps where a scene asks for more than eight of each.
    /// On the heap, made the first time one does: it is large.
    atlas: ?*shadow_atlas.Atlas = null,
    /// Whose `suns` and `atlas` are, and those of the others: a still taken between
    /// two pictures of a film changes nothing in it.
    line: Line = .window,
    suns_of: std.EnumArray(Line, [most_suns]?shadow_keep.Sun) = .initFill(@splat(null)),
    atlas_of: std.EnumArray(Line, ?*shadow_atlas.Atlas) = .initFill(null),
    /// The film the last picture of one was of (`WorldRenderer.film_number`).
    film_of: u64 = 0,
    /// Whether this frame's lamps look their shadows up there.
    atlas_active: bool = false,
    /// Whether the shader was last told of an atlas.
    atlas_told: bool = false,
    /// The world its maps are of.
    atlas_world: u64 = 0,
    /// The world of a line's last picture that got the atlas by itself (`lamp_count.zig`).
    crowded: std.EnumArray(Line, u64) = .initFill(0),
    /// This frame's lamps, while the atlas is on.
    lamps: []const shadow_atlas.Lamp = &.{},
    /// Thousands of triangles this frame's maps are drawn with, by mesh
    /// (`meshKey`), for the view of what the shadows cost. The frame's own, and
    /// null while nobody looks or no map is a kept one.
    triangles_by_mesh: ?std.AutoHashMapUnmanaged(usize, f64) = null,

    pub fn deinit(self: *Maps, allocator: Allocator) void {
        self.releaseViews();
        self.views.deinit(allocator);
        self.atlas_of.set(self.line, self.atlas);
        for (self.atlas_of.values) |made| if (made) |atlas| allocator.destroy(atlas);
        for (0..map_count) |map| self.dropBack(map);
        if (self.drawer) |*drawer| drawer.deinit(allocator);
        self.* = undefined;
    }

    /// The pictures that go on from each other: a window's, those of a film or a
    /// measurement, and a still's, which has none before it.
    const Line = enum { window, film, still };

    /// Go on with the suns and lamps of `line`.
    fn goOnWith(self: *Maps, line: Line) void {
        self.suns_of.set(self.line, self.suns);
        self.atlas_of.set(self.line, self.atlas);
        self.suns = self.suns_of.get(line);
        self.atlas = self.atlas_of.get(line);
        self.line = line;
    }

    /// No map holds a picture any more, nor may the fog's blocks.
    pub fn forget(self: *Maps) void {
        self.drawnOver();
        self.told_blocks = @splat(null);
    }

    /// No map holds a picture any more.
    fn drawnOver(self: *Maps) void {
        for (&self.maps) |*map| map.forget();
        self.suns = @splat(null);
        if (self.atlas) |atlas| atlas.forget();
        self.atlas_active = false;
        self.work = null;
        self.choosing = false;
    }

    /// The front holds what it did: where movers were in it, its own still
    /// casters are drawn again.
    fn dropBack(self: *Maps, map: usize) void {
        if (self.backs[map]) |*made| made.deinit();
        self.backs[map] = null;
        self.maps[map].backed = false;
        self.unused[map] = 0;
    }

    /// Bytes the backs take now.
    pub fn backBytes(self: *const Maps) u64 {
        var sum: u64 = 0;
        for (&self.backs) |*back| if (back.*) |*made| {
            sum += made.bytes();
        };
        return sum;
    }

    /// Whether `map` may have a back of `bytes`: the maps before it come first,
    /// which are the sun's near cascades, then its far ones, the lamps, the spots.
    fn hasRoom(self: *const Maps, map: usize, bytes: u64) bool {
        var sum = bytes;
        for (self.backs[0..map]) |*back| if (back.*) |*made| {
            sum += made.bytes();
        };
        return sum <= self.back_limit;
    }

    /// Let the last maps' backs go until all of them and `bytes` more fit.
    fn makeRoom(self: *Maps, bytes: u64) void {
        var sum = self.backBytes() +| bytes;
        var map: usize = map_count;
        while (map > 0 and sum > self.back_limit) {
            map -= 1;
            const back = &(self.backs[map] orelse continue);
            sum -= back.bytes();
            self.dropBack(map);
        }
    }

    /// Let go what a light that went away, or a frame that keeps nothing, left
    /// behind. Once a frame.
    fn settle(self: *Maps) void {
        for (&self.backs, &self.unused, 0..) |*back, *unused, map| {
            if (back.* == null or self.planned.isSet(map)) {
                unused.* = 0;
                continue;
            }
            unused.* += 1;
            if (unused.* > self.rest) self.dropBack(map);
        }
    }

    fn releaseViews(self: *Maps) void {
        for (self.views.items) |view| wgpu.wgpuTextureViewRelease(view);
        self.views.clearRetainingCapacity();
    }

    /// Passes ever drawn into a map: what a test asserts stands still when the
    /// world does.
    pub fn drawnPasses(self: *const Maps) u64 {
        return if (self.drawer) |*drawer| drawer.drawn_passes else 0;
    }
};

/// Whether the atlas holds this world's lamps from the frame before.
fn hasLamps(self: *const WorldRenderer, lights: []const GpuLight) bool {
    const maps = &self.shadow_maps;
    if (!self.keep_shadow_maps or !self.kept.ready or !maps.atlas_active or !maps.atlas_told) return false;
    return self.light_entities.len == lights.len and maps.atlas_world == self.kept.from.?.world >> 40;
}

/// How many lamps and spots of `world` have their maps in the atlas; 0 is eight of each in
/// maps of their own.
fn lampsWanted(self: *WorldRenderer, world: *const World) u32 {
    const maps = &self.shadow_maps;
    const asked = lamp_count.Asked.of(world, self.effect_draw.casting);
    if (!asked.by_scene) return asked.lamps;
    // A level that streams in may bring the ninth lamp and take it away again, and so may a
    // fire. Every shadow would change to and fro with it: once is enough.
    const its = world.write_revision >> 40;
    const crowded = maps.crowded.getPtr(maps.line);
    if (asked.lamps > 0) crowded.* = its;
    return if (crowded.* == its) lamp_count.by_itself else 0;
}

/// Let `frame` be looked up in the kept maps wherever they hold what it wants.
/// True when it was, and what follows from `frame` has to follow from it anew.
/// Where `world` has more lamps and spots with a shadow than eight of each (`lamp_count.zig`),
/// theirs are in the atlas.
pub fn chooseShadowMaps(self: *WorldRenderer, arena: Allocator, frame: *shadow.ShadowFrameData, lights: []const GpuLight, camera: math.Vec, world: *const World) !bool {
    const maps = &self.shadow_maps;
    maps.triangles_by_mesh = null;
    // Choose before any probe or material binds the array. A live mirror
    // that reuses the lamps must not replace the texture containing them.
    if (!self.capturing) {
        frame.under = frame.underProjection(camera, self.pipeline.sun_shadow_size);
        if (self.pipeline.setSunUnder(frame.needsUnder(self.pipeline.sun_shadow_size))) {
            for (maps.maps[spots_from..]) |*map| map.forget();
            if (maps.atlas) |atlas| atlas.forget();
        }
    }
    // The window goes on from where its own sun's maps lie and how large its own lamps' are, and a
    // film or what is measured from its own; any other picture is of its moment alone. All of them draw
    // into the same textures: whoever has them next draws every map again, and no mirror takes
    // another's for those of the frame before. What shadows cost is looked at once they are kept.
    const alone = self.readback and !self.film and self.views.shown != .shadows;
    const line: Maps.Line = if (alone) .still else if (self.readback or self.measured) .film else .window;
    // Another film doesn't go on from the last one's.
    const begins = self.readback and self.film and maps.film_of != self.film_number;
    if (begins) maps.film_of = self.film_number;
    if (alone or begins or line != maps.line) {
        maps.goOnWith(line);
        for (&maps.maps) |*map| map.forget();
        if (alone or begins) maps.suns = @splat(null);
        if (maps.atlas) |atlas| if (alone or begins) atlas.choose(&.{}) else atlas.forget();
        if (maps.atlas_told) self.pipeline.uploadShadowAtlas(null);
        maps.atlas_told = false;
        maps.atlas_active = false;
    }
    if (alone or begins) maps.crowded.set(line, 0);
    const wanted_lamps = lampsWanted(self, world);
    if (self.capturing and self.capturing_again and wanted_lamps > 0 and hasLamps(self, lights)) {
        // A mirror that is drawn every frame looks into the lamps' maps as they stand,
        // or all of them would be drawn anew for it and once more for the picture. The
        // sun's are fitted to the mirror's own eye.
        for (maps.maps[0..most_suns]) |*map| map.forget();
        maps.suns = @splat(null);
        maps.work = null;
        maps.choosing = false;
        maps.planned = .empty;
        maps.settle();
        const table = try arena.create(shadow_atlas.GpuAtlas);
        maps.atlas.?.renumber(lights, self.light_entities);
        maps.atlas.?.write(table);
        self.pipeline.uploadShadowAtlas(table);
        frame.local_shadow_count = 0;
        frame.spot_shadow_count = 0;
        return true;
    }
    if (!self.keep_shadow_maps or !self.kept.ready or self.capturing or self.kept.table.rows.len > kept_gather.max_instances) {
        if (self.capturing) maps.drawnOver() else maps.forget();
        // Its pages are drawn over, and the shader must not look there.
        if (maps.atlas_told) self.pipeline.uploadShadowAtlas(null);
        maps.atlas_told = false;
        maps.planned = .empty;
        maps.settle();
        if (maps.drawer) |*drawer| drawer.settleLists(0);
        return false;
    }
    if (maps.sun_texture != self.pipeline.sun_shadow_made) {
        for (maps.maps[0..most_suns]) |*map| map.forget();
        maps.suns = @splat(null);
        maps.sun_texture = self.pipeline.sun_shadow_made;
    }
    maps.choosing = true;
    if (frame.has_directional) chooseCascades(maps, frame, self.pipeline.sun_shadow_size, @min(frame.cascade_count, self.pipeline.sun_shadow_layers), self.pipeline.sun_map_read);
    // Use the kept light direction even on a frame that defers its turn.
    if (frame.under != null) frame.under = frame.underProjection(camera, self.pipeline.sun_shadow_size);
    if (wanted_lamps > 0 and self.light_entities.len == lights.len) {
        // By what the viewer sees, so a scale that changes draws no map again.
        const scale = 0.5 * self.view_up * @as(f32, @floatFromInt(self.frame_size.detailHeight()));
        const flat = self.view_depth[0] == 0 and self.view_depth[1] == 0 and self.view_depth[2] == 0;
        // Another world has other lamps under the same numbers.
        const its = self.kept.from.?.world >> 40;
        if (maps.atlas_world != its) if (maps.atlas) |atlas| atlas.forget();
        maps.atlas_world = its;
        const lamps = try shadow_atlas.lampsOf(arena, lights, self.light_entities, camera, self.cull_view, scale, flat, maps.atlas);
        maps.lamps = lamps[0..@min(lamps.len, wanted_lamps, shadow_atlas.most_lights)];
        if (maps.atlas == null) {
            maps.atlas = try self.allocator.create(shadow_atlas.Atlas);
            maps.atlas.?.* = .{};
        }
        const atlas = maps.atlas.?;
        // Before the probes' own bind groups are made, which name the texture.
        if (maps.lamps.len > 0 and self.pipeline.ensureSpotShadowPages(shadow_atlas.pages)) {
            for (maps.maps[spots_from..]) |*map| map.forget();
            atlas.forget();
        }
        atlas.choose(maps.lamps);
        maps.atlas_active = true;
        frame.local_shadow_count = 0;
        frame.spot_shadow_count = 0;
        return true;
    }
    if (maps.atlas_active) {
        // Its pages are the spots' own maps again.
        maps.atlas.?.choose(&.{});
        maps.atlas_active = false;
        self.pipeline.uploadShadowAtlas(null);
        maps.atlas_told = false;
        for (maps.maps[spots_from..]) |*map| map.forget();
    }
    keepSlots(shadow.LocalShadowData, frame.local_shadows[0..frame.local_shadow_count], maps.maps[lamps_from..spots_from], 6);
    keepSlots(shadow.SpotShadowData, frame.spot_shadows[0..frame.spot_shadow_count], maps.maps[spots_from..under_map], 1);
    return true;
}

/// With `in_place` no map goes round: a game's own shader looks into it, and knows only the matrix.
fn chooseCascades(maps: *Maps, frame: *shadow.ShadowFrameData, side: u32, count: u32, in_place: bool) void {
    // Of a turning sun's cascades the one that is off by most is drawn anew,
    // the others wait for their turn while it doesn't show. With one cascade
    // there is nobody to take turns with.
    var next: ?usize = null;
    if (count > 1) {
        var most: f32 = shadow_keep.turn_texels;
        for (maps.suns[0..count], frame.cascades[0..count], 0..) |*known, *wanted, index| {
            const sun = &(known.* orelse continue);
            const off = sun.turnedBy(wanted.direction);
            if (off > most) {
                most = off;
                next = index;
            }
        }
    }
    for (maps.suns[0..count], frame.cascades[0..count], 0..) |*known, *cascade, index| {
        const wanted = cascade.*;
        var slack: f32 = 0;
        const use = found: {
            const sun = &(known.* orelse break :found null);
            const turned = @reduce(.Or, sun.anchor.direction != wanted.direction);
            // One that had to reach further once will have to again.
            slack = sun.slack;
            if (turned and (count == 1 or next == index or !(sun.turnedBy(wanted.direction) <= shadow_keep.most_turn_texels))) break :found null;
            const held = sun.use(&wanted, side);
            if (held) |found| if (in_place and !std.meta.eql(found.window, Rect.square(side))) break :found null;
            if (held == null) slack = shadow_keep.sun_slack;
            break :found held;
        } orelse anew: {
            const anchor = if (slack > 0) shadow.buildSunShadowWith(wanted.direction, .{ .center = wanted.center, .radius = wanted.radius }, side, slack) else wanted;
            known.* = .{ .anchor = anchor, .side = side, .slack = slack };
            break :anew shadow_keep.Sun.Use{ .cascade = anchor, .window = .square(side) };
        };
        cascade.* = use.cascade;
        maps.windows[index] = use.window;
        frame.cascade_offsets[index] = shadow_keep.Sun.offset(use.window, side);
    }
    frame.sun = frame.cascades[0];
}

fn firstMatrix(light: anytype) *const Mat {
    return if (@hasField(@TypeOf(light.*), "face_view_projs")) &light.face_view_projs[0] else &light.view_proj;
}

/// Order `lights` so that each is in the slot its map is in: they come by how
/// much they matter to the camera, which changes as it moves.
fn keepSlots(comptime Light: type, lights: []Light, maps: []const shadow_keep.Map, faces: usize) void {
    for (0..lights.len) |slot| {
        // Where a swap puts another light it is asked again, and there are only
        // so many slots a light can be in the right one of.
        while (true) {
            const matrix = std.mem.asBytes(firstMatrix(&lights[slot]));
            const home = for (0..lights.len) |other| {
                const map = &maps[other * faces];
                if (map.drawn and std.mem.eql(u8, std.mem.asBytes(&map.view_proj), matrix)) break other;
            } else break;
            if (home == slot) break;
            // Two lights alike: one of them has the slot already.
            if (std.mem.eql(u8, std.mem.asBytes(firstMatrix(&lights[home])), matrix)) break;
            std.mem.swap(Light, &lights[slot], &lights[home]);
        }
    }
}

fn drawerOf(self: *WorldRenderer) *shadow_cull.Drawer {
    const drawer = &self.shadow_maps.drawer;
    if (drawer.* == null) drawer.* = .init(self.device, self.queue, self.pipeline.shadow_bind_group_layout, self.pipeline.material_bind_group_layout);
    return &drawer.*.?;
}

/// Make what draws the kept maps: the first frame of a scene would wait for it.
pub fn warmShadowMaps(self: *WorldRenderer) void {
    if (!self.keep_draws or !self.keep_shadow_maps) return;
    _ = drawerOf(self);
    if (self.kept.gather == null) self.kept.gather = .init(self.device, self.queue);
}

/// Make what draws the maps that a hair asks, for a scene that has a coat: the frame that first sees it would wait for it.
pub fn warmCoatShadows(self: *WorldRenderer) void {
    self.pipeline.ensureShortShadows();
    if (self.keep_draws and self.keep_shadow_maps) _ = drawerOf(self).keptFor(.short);
}

/// Work out what of the maps this frame draws. The frame's draws are collected;
/// its instances are not on the GPU yet, and those of the casters that move are
/// put behind them. The maps' second pictures may take `memory` megabytes.
pub fn planShadowMaps(self: *WorldRenderer, arena: Allocator, frame: *const shadow.ShadowFrameData, memory: u32) !void {
    const maps = &self.shadow_maps;
    maps.work = null;
    if (!maps.choosing) return;
    maps.planned = .empty;
    maps.back_limit = @as(u64, memory) << 20;
    maps.makeRoom(0);
    errdefer maps.forget();
    if (maps.whole) for (&maps.maps) |*map| map.forget();
    if (maps.whole and maps.atlas_active) for (&maps.atlas.?.slots) |*slot| for (&slot.maps) |*map| map.forget();
    const table = &self.kept.table;
    try table.throwers.settle(self.allocator, table);
    maps.models.update(self.height_scatter.models.casters, self.allocator, &table.throwers.changes);
    const drawer = drawerOf(self);
    drawer.rest = maps.rest;
    try drawer.sync(self.allocator, arena, table);

    var work = shadow_cull.Work{ .drawer = drawer };
    maps.listed_in = self.instance_buffer;
    work.movers = try listMovers(self, arena);
    const moving = try movingBoxes(self, arena, work.movers);

    if (frame.spot_shadow_count > 0 and self.pipeline.ensureSpotShadowPages(most_spots)) {
        for (maps.maps[spots_from..]) |*map| map.forget();
    }
    if (frame.under) |*under| try planUnder(self, arena, &work, moving, under);
    if (frame.has_directional) for (0..@min(frame.cascade_count, self.pipeline.sun_shadow_layers)) |index| {
        const sun = &maps.suns[index].?;
        const wanted = Wanted{
            .map = @intCast(index),
            .view_proj = sun.anchor.view_proj,
            .sun = &sun.anchor,
            .side = sun.side,
            .window = maps.windows[index],
            .list = @intCast(index),
            .name = "sun_shadow",
            .whose = .sun,
        };
        try planMap(self, arena, &work, moving, &wanted);
        if (self.pipeline.coat_maps.coats * 2 != wanted.side or index >= self.pipeline.coat_reach) continue;
        try planThings(self, arena, &work, &wanted);
        try planUndercoats(self, arena, &work, &wanted, frame.cascades[index].view_proj);
    };
    for (frame.local_shadows[0..frame.local_shadow_count], 0..) |*local, light| {
        for (local.face_view_projs[0..local.face_count], 0..) |*matrix, face| try planMap(self, arena, &work, moving, &.{
            .map = @intCast(lamps_from + light * 6 + face),
            .view_proj = matrix.*,
            .side = constants.POINT_SHADOW_SIZE,
            .window = .square(constants.POINT_SHADOW_SIZE),
            .list = most_suns,
            .name = "point_shadow",
            .whose = .{ .light = local.light_index },
        });
    }
    for (frame.spot_shadows[0..frame.spot_shadow_count], 0..) |*spot, index| try planMap(self, arena, &work, moving, &.{
        .map = @intCast(spots_from + index),
        .view_proj = spot.view_proj,
        .side = constants.SPOT_SHADOW_SIZE,
        .window = .square(constants.SPOT_SHADOW_SIZE),
        .list = most_suns,
        .name = "spot_shadow",
        .whose = .{ .light = spot.light_index },
    });
    if (maps.atlas_active) try planAtlas(self, arena, &work, moving);
    try world_downfall.planMap(self, arena, &work);
    maps.settle();
    try drawer.prepare(arena, &work, table.throwers.rows.items(.box));
    if (self.views.shown == .shadows) maps.triangles_by_mesh = try trianglesByMesh(arena, &work);
    maps.work = work;
}

/// Whose triangles a draw's are: its mesh's, or its crowd's as a whole.
pub fn meshKey(draw: *const forward.DrawCommand) usize {
    return @intFromPtr(if (draw.indirect) |indirect| indirect.args else draw.vertex_buffer);
}

/// What each mesh adds to the maps `work` draws. A part of a map drawn again
/// counts by how much of the map it is, since only the graphics card knows
/// which casters are in it; what moves counts whole in every map where
/// something does.
fn trianglesByMesh(arena: Allocator, work: *const shadow_cull.Work) !std.AutoHashMapUnmanaged(usize, f64) {
    var still: f64 = 0;
    var moving: f64 = 0;
    var moving_lists: [forward.indirect_shadow_lists]u64 = @splat(0);
    for (work.passes.items) |*pass| {
        if (pass.from_above) continue;
        // A page of the atlas has many lights' maps, one after another.
        var moved_in: u64 = 0;
        var last_at: ?[2]u32 = null;
        for (work.pieces.items[pass.first..][0..pass.count]) |*piece| switch (piece.layer) {
            .none => {},
            .still => {
                const side: f64 = @floatFromInt(piece.side);
                still += @as(f64, @floatFromInt(piece.rect.area())) / (side * side);
            },
            .moving, .things, .undercoats => if (last_at == null or !std.meta.eql(last_at.?, piece.at)) {
                moved_in += 1;
                last_at = piece.at;
            },
        };
        moving += @floatFromInt(moved_in);
        moving_lists[pass.target.list] += moved_in;
    }
    var meshes: std.AutoHashMapUnmanaged(usize, f64) = .empty;
    for (work.drawer.sections, [_]f64{ still, moving }) |section, times| {
        for (work.drawer.lots.items[section.first_run..][0..section.run_count]) |*lot| {
            try addTriangles(arena, &meshes, &lot.draw, times * @as(f64, @floatFromInt(lot.count)));
        }
    }
    for (work.movers) |*mover| {
        var copies: f64 = (if (mover.still) still else moving) * @as(f64, @floatFromInt(@max(mover.draw.instance_count, 1)));
        if (mover.draw.indirect) |indirect| {
            var count: u64 = 0;
            for (indirect.shadow_copies, moving_lists) |in_list, times| count += in_list * times;
            copies = @floatFromInt(count);
        }
        try addTriangles(arena, &meshes, &mover.draw, copies);
    }
    return meshes;
}

fn addTriangles(arena: Allocator, meshes: *std.AutoHashMapUnmanaged(usize, f64), draw: *const forward.DrawCommand, copies: f64) !void {
    if (copies == 0) return;
    const corners = if (draw.index_buffer != null) draw.index_count else draw.vertex_count;
    const slot = try meshes.getOrPutValue(arena, meshKey(draw), 0);
    slot.value_ptr.* += copies * @as(f64, @floatFromInt(corners / 3)) / 1000;
}

/// Direct shadow draws. A kept model batch is tracked in the same change
/// log as other standing casters. The rest may move every frame.
fn listMovers(self: *WorldRenderer, arena: Allocator) ![]shadow_cull.Work.Mover {
    var movers: std.ArrayList(shadow_cull.Work.Mover) = .empty;
    const picked = self.kept.picked_draws;
    const models = &self.height_scatter.models;
    for ([_]usize{ 0, picked.end }, [_]usize{ picked.first, self.opaque_count }) |first, end| {
        for (self.draws.items[first..end], first..) |*draw, i| {
            if (!draw.cast_shadows) continue;
            const still = i >= models.first_draw and i < models.first_draw + models.jobs.items.len and !draw.holes;
            try movers.append(arena, .{ .draw = draw.*, .box = draw.shadow_box, .still = still });
        }
    }
    var last: ?*const forward.DrawCommand = null;
    for (self.opaque_pending.items, 0..) |*item, index| {
        if (!item.draw.cast_shadows) continue;
        const at: u32 = @intCast(self.instances.items.len);
        try self.instances.append(self.allocator, item.instance);
        if (self.velocity_frame) try self.instance_previous.append(self.allocator, self.pending_previous.items[index]);
        if (last) |before| if (before.skin_vertex_buffer == null and std.meta.eql(kept_draws.batchKey(before.*), kept_draws.batchKey(item.draw))) {
            const mover = &movers.items[movers.items.len - 1];
            mover.draw.instance_count += 1;
            mover.box = if (mover.box != null and item.draw.shadow_box != null) around(mover.box.?, item.draw.shadow_box.?) else null;
            continue;
        };
        last = &item.draw;
        var draw = item.draw;
        draw.instance_buffer = self.instance_buffer;
        draw.instance_offset = at;
        draw.instance_count = 1;
        try movers.append(arena, .{ .draw = draw, .box = item.draw.shadow_box });
    }
    return movers.items;
}

fn around(left: culling.Box, right: culling.Box) culling.Box {
    var out = left;
    for (0..3) |axis| {
        out.min[axis] = @min(left.min[axis], right.min[axis]);
        out.max[axis] = @max(left.max[axis], right.max[axis]);
    }
    return out;
}

/// Where the casters are that no kept map holds; null: anywhere.
fn movingBoxes(self: *WorldRenderer, arena: Allocator, movers: []const shadow_cull.Work.Mover) !?[]const culling.Box {
    const throwers = &self.kept.table.throwers;
    const restless = throwers.restless.items;
    const known = throwers.rows.items(.box);
    const together = (restless.len + movers.len) / most_boxes + 1;
    var boxes: std.ArrayList(culling.Box) = .empty;
    var count: usize = 0;
    const put = struct {
        fn put(list: *std.ArrayList(culling.Box), into: Allocator, number: *usize, share: usize, box: culling.Box) !void {
            if (number.* % share == 0) try list.append(into, box) else {
                const last = &list.items[list.items.len - 1];
                last.* = around(last.*, box);
            }
            number.* += 1;
        }
    }.put;
    for (movers) |*mover| if (!mover.still) try put(&boxes, arena, &count, together, mover.box orelse return null);
    for (restless) |row| try put(&boxes, arena, &count, together, known[row]);
    return boxes.items;
}

/// Where in a map something moves.
fn moversIn(moving: ?[]const culling.Box, view_proj: Mat, side: u32, window: Rect) Region {
    const boxes = moving orelse return .of(window);
    var movers = Region.none;
    for (boxes) |box| {
        if (shadow_keep.rectOf(box, view_proj, side, window)) |rect| movers.add(rect);
        if (movers.count == 1 and movers.rects[0].holds(window)) break;
    }
    return movers;
}

/// Where `lists` of boxes lie in a map, one by one.
fn placesIn(arena: Allocator, lists: []const []const culling.Box, wanted: *const Wanted) ![]const Rect {
    var places: std.ArrayList(Rect) = .empty;
    for (lists) |boxes| for (boxes) |box| {
        if (shadow_keep.rectOf(box, wanted.view_proj, wanted.side, wanted.window)) |rect| try places.append(arena, rect);
    };
    return places.items;
}

/// The atlas's lights: all of what one needs in one frame, or it waits.
fn planAtlas(self: *WorldRenderer, arena: Allocator, work: *shadow_cull.Work, moving: ?[]const culling.Box) !void {
    const maps = &self.shadow_maps;
    const atlas = maps.atlas.?;
    const changes = &self.kept.table.throwers.changes;
    const Turn = struct {
        slot: usize,
        waited: u32,
        area: u64,
        maps: [6]shadow_keep.Map,
        plans: [6]shadow_keep.Plan,

        fn first(_: void, left: @This(), right: @This()) bool {
            if (left.waited != right.waited) return left.waited > right.waited;
            return left.slot < right.slot;
        }
    };
    var turns: std.ArrayList(Turn) = .empty;
    for (&atlas.slots, 0..) |*slot, index| {
        if (!slot.used or slot.now[0] == null) continue;
        var turn = Turn{ .slot = index, .waited = slot.waited, .area = 0, .maps = slot.maps, .plans = @splat(.{}) };
        for (turn.maps[0..slot.wanted.faces()], turn.plans[0..slot.wanted.faces()], 0..) |*map, *plan, face| {
            const matrix = slot.wanted.matrices[face];
            plan.* = map.plan(&.{
                .view_proj = matrix,
                .side = slot.side,
                .window = .square(slot.side),
                .mark = changes.count,
                .changes = changes.since(map.since()),
                .movers = moversIn(moving, matrix, slot.side, .square(slot.side)),
                // A light's maps are small: those that stand still are drawn again.
                .worth_a_back = std.math.maxInt(u64),
            });
            turn.area += plan.front.area() + plan.movers.area();
        }
        // Its maps of another size are there at once, and so is a new light's shadow.
        if (!turn.maps[0].drawn or !slot.maps[0].drawn) turn.waited = std.math.maxInt(u32);
        if (turn.area == 0) {
            slot.maps = turn.maps;
            slot.shown = slot.wanted;
            slot.waited = 0;
            continue;
        }
        try turns.append(arena, turn);
    }
    std.mem.sort(Turn, turns.items, {}, Turn.first);
    var spent: u64 = 0;
    var pieces: [shadow_atlas.pages]std.ArrayList(shadow_cull.Piece) = @splat(.empty);
    var over: [shadow_atlas.pages]std.ArrayList(shadow_cull.Piece) = @splat(.empty);
    for (turns.items) |*turn| {
        const slot = &atlas.slots[turn.slot];
        const must = turn.waited == std.math.maxInt(u32);
        if (!must and spent > 0 and spent + turn.area > maps.budget) {
            slot.waited += 1;
            continue;
        }
        spent += turn.area;
        slot.waited = 0;
        // Its maps before were drawn from where it stood then, and what moves stands still in them.
        const moves = for (turn.plans[0..slot.wanted.faces()]) |*plan| {
            if (!plan.movers.isEmpty()) break true;
        } else false;
        if (slot.drawn and (moves or !std.mem.eql(u8, std.mem.asBytes(&slot.shown.matrices[0]), std.mem.asBytes(&slot.wanted.matrices[0])))) atlas.free(&slot.before);
        slot.maps = turn.maps;
        slot.shown = slot.wanted;
        slot.drawn = true;
        for (turn.plans[0..slot.wanted.faces()], 0..) |*plan, face| {
            const place = slot.now[face].?;
            const piece = shadow_cull.Piece{ .matrix = slot.wanted.matrices[face], .rect = undefined, .side = slot.side, .at = .{ place.x, place.y }, .fill = .far, .layer = .still };
            for (plan.front.slice()) |rect| {
                var still = piece;
                still.rect = rect;
                try pieces[place.page].append(arena, still);
            }
            for (plan.movers.slice()) |rect| {
                var mover = piece;
                mover.rect = rect;
                mover.fill = .nothing;
                mover.layer = .moving;
                try over[place.page].append(arena, mover);
            }
        }
    }
    for (&pieces, &over, 0..) |*still, *movers, page| {
        if (still.items.len + movers.items.len == 0) continue;
        const view = try self.shadowLayer(self.pipeline.spot_shadow_texture, @intCast(page));
        const first = work.pieces.items.len;
        try work.pieces.appendSlice(arena, still.items);
        try work.pieces.appendSlice(arena, movers.items);
        try work.passes.append(arena, .{ .target = .{ .view = view, .name = "lamp_shadows", .list = most_suns }, .clear = false, .first = @intCast(first), .count = @intCast(work.pieces.items.len - first) });
    }
    const table = try arena.create(shadow_atlas.GpuAtlas);
    atlas.write(table);
    self.pipeline.uploadShadowAtlas(table);
    maps.atlas_told = true;
}

/// One layer of a shadow texture to draw into, until the frame is on its way.
pub fn shadowLayer(self: *WorldRenderer, texture: wgpu.WGPUTexture, layer: u32) !wgpu.WGPUTextureView {
    const views = &self.shadow_maps.views;
    try views.ensureUnusedCapacity(self.allocator, 1);
    const view = forward.createArrayLayerView(texture, layer, "shadow_layer");
    views.appendAssumeCapacity(view);
    return view;
}

/// What reaches this frame's lamps' maps, for the crowds' cull pass: it knows of
/// sixteen lights, so of more it is told of one that holds them all.
pub fn reachCrowds(self: *const WorldRenderer, cull: *crowd_draw.Cull) void {
    const maps = &self.shadow_maps;
    // A mirror draws none of them.
    if (!maps.atlas_active or self.capturing) return;
    if (maps.lamps.len <= cull.spheres.len) {
        for (maps.lamps, cull.spheres[0..maps.lamps.len]) |*lamp, *sphere| sphere.* = lamp.position ++ [1]f32{lamp.range};
        cull.sphere_count = @intCast(maps.lamps.len);
        return;
    }
    var box = culling.Box{ .min = @splat(std.math.inf(f32)), .max = @splat(-std.math.inf(f32)) };
    for (maps.lamps) |*lamp| for (0..3) |axis| {
        box.min[axis] = @min(box.min[axis], lamp.position[axis] - lamp.range);
        box.max[axis] = @max(box.max[axis], lamp.position[axis] + lamp.range);
    };
    var squared: f32 = 0;
    for (0..3) |axis| {
        const half = (box.max[axis] - box.min[axis]) * 0.5;
        cull.spheres[0][axis] = box.min[axis] + half;
        squared += half * half;
    }
    cull.spheres[0][3] = @sqrt(squared);
    cull.sphere_count = 1;
}

/// Where the opaque picture is drawn that `drawContactShadows` brings to its target.
pub fn contactPicture(self: *WorldRenderer, width: u32, height: u32) wgpu.WGPUTextureView {
    return contactPass(self).pictureView(width, height);
}

fn contactPass(self: *WorldRenderer) *shadow_contact.ContactPass {
    if (self.contact_pass == null) self.contact_pass = .init(self.device, self.queue, self.pipeline.surface_format);
    return &self.contact_pass.?;
}

/// The contact shadows, over the opaque picture in `target`, or without `hdr`
/// over the one in `contactPicture`.
pub fn drawContactShadows(self: *WorldRenderer, target: wgpu.WGPUTextureView, view: *const shadow_contact.ContactPass.View, width: u32, height: u32, hdr: bool) void {
    contactPass(self).render(&self.pipeline, target, view, width, height, hdr);
}

/// The four tiles have different clipping volumes and independent dirty
/// rectangles, but share one render pass and never need a backup texture.
fn planUnder(self: *WorldRenderer, arena: Allocator, work: *shadow_cull.Work, moving: ?[]const culling.Box, under: *const shadow.ShadowFrameData.Under) !void {
    const side = constants.SPOT_SHADOW_SIZE / 2;
    const window = Rect.square(side);
    const maps = &self.shadow_maps;
    const changes = &self.kept.table.throwers.changes;
    const first = work.pieces.items.len;
    var clear = true;
    for (under.matrices, 0..) |matrix, tile| {
        const map = &maps.maps[under_map + tile];
        maps.planned.set(under_map + tile);
        const plan = map.plan(&.{
            .view_proj = matrix,
            .side = side,
            .window = window,
            .mark = changes.count,
            .changes = changes.since(map.since()),
            .movers = moversIn(moving, matrix, side, window),
            .triangles = 0,
            .worth_a_back = 0,
            .room = false,
        });
        clear = clear and plan.front.count == 1 and plan.front.rects[0].holds(window);
        for ([_]*const Region{ &plan.front, &plan.movers }, 0..) |region, layer| {
            for (region.slice()) |rect| try work.pieces.append(arena, .{
                .matrix = matrix,
                .rect = rect,
                .side = side,
                .at = .{ @intCast((tile % 2) * side), @intCast((tile / 2) * side) },
                .fill = if (layer == 0) .far else .nothing,
                .layer = if (layer == 0) .still else .moving,
            });
        }
    }
    const count = work.pieces.items.len - first;
    if (count == 0) return;
    if (clear) for (work.pieces.items[first..]) |*piece| {
        piece.fill = .nothing;
    };
    const view = try self.shadowLayer(self.pipeline.spot_shadow_texture, self.pipeline.spot_shadow_layers);
    try work.passes.append(arena, .{
        .target = .{ .view = view, .name = "sun_under", .whose = .sun, .list = forward.under_list },
        .clear = clear,
        .first = @intCast(first),
        .count = @intCast(count),
    });
}

fn planMap(self: *WorldRenderer, arena: Allocator, work: *shadow_cull.Work, moving: ?[]const culling.Box, wanted: *const Wanted) !void {
    const maps = &self.shadow_maps;
    const map = &maps.maps[wanted.map];
    maps.planned.set(wanted.map);
    const changes = &self.kept.table.throwers.changes;
    const movers = moversIn(moving, wanted.view_proj, wanted.side, wanted.window);
    const plan = map.plan(&.{
        .view_proj = wanted.view_proj,
        .side = wanted.side,
        .window = wanted.window,
        .mark = changes.count,
        .changes = changes.since(map.since()),
        .movers = movers,
        .triangles = work.drawer.triangles,
        .worth_a_back = maps.worth_a_back,
        .room = maps.hasRoom(wanted.map, Back.bytesOf(wanted.side)),
    });
    if (wanted.sun != null) {
        const told = &maps.told_blocks[wanted.map];
        const since: caster_changes.Changes = if (told.*) |mark| changes.since(mark) else .{ .all = true };
        work.sun_other[wanted.map] = if (since.all) null else try placesIn(arena, &since.boxes, wanted);
        work.sun_moving[wanted.map] = if (moving) |boxes| try placesIn(arena, &.{boxes}, wanted) else try arena.dupe(Rect, &.{wanted.window});
        told.* = changes.count;
    }
    const back = &maps.backs[wanted.map];
    if (!plan.backed) {
        maps.dropBack(wanted.map);
    } else if (back.* == null or back.*.?.side != wanted.side) {
        if (back.*) |*made| made.deinit();
        back.* = null;
        maps.makeRoom(Back.bytesOf(wanted.side));
        const texture = forward.createDepthTexture(self.device, wanted.side, wanted.side, "shadow_back");
        back.* = .{ .texture = texture, .view = forward.createArrayLayerView(texture, 0, "shadow_back"), .side = wanted.side };
    }
    if (plan.isEmpty()) return;
    if (wanted.sun != null) {
        const drawn = &work.sun[wanted.map];
        drawn.addAll(&plan.front);
        drawn.addAll(&plan.movers);
    }
    if (!plan.back.isEmpty()) try addPass(arena, work, wanted, .{ .view = back.*.?.view, .name = wanted.name, .whose = wanted.whose, .list = wanted.list }, &plan.back, .far, &.none);
    const array, const layer = if (wanted.map < lamps_from)
        .{ self.pipeline.csm_texture, wanted.map }
    else if (wanted.map < spots_from)
        .{ self.pipeline.point_shadow_texture, wanted.map - lamps_from }
    else
        .{ self.pipeline.spot_shadow_texture, wanted.map - spots_from };
    const view = try self.shadowLayer(array, layer);
    try addPass(arena, work, wanted, .{
        .view = view,
        .back = if (back.*) |*made| made.view else null,
        .name = wanted.name,
        .whose = wanted.whose,
        .list = wanted.list,
    }, &plan.front, if (plan.backed) .restore else .far, &plan.movers);
}

/// Where the coats in view are in the sun's map, and `margin` texels more. None: no hair asks this map.
fn coatsIn(self: *const WorldRenderer, view_proj: Mat, side: u32, window: Rect, margin: i32) Region {
    var where = Region.none;
    for (self.fur_draws.items) |*draw| {
        if (draw.shadow_only) continue;
        const box = draw.shadow_box orelse {
            where.add(window);
            continue;
        };
        const rect = shadow_keep.rectOf(box, view_proj, side, window) orelse continue;
        where.add((Rect{ .x0 = rect.x0 - margin, .y0 = rect.y0 - margin, .x1 = rect.x1 + margin, .y1 = rect.y1 + margin }).within(window));
    }
    return where;
}

/// The sun's map with only the things in it, where coats are. Drawn anew every frame.
fn planThings(self: *WorldRenderer, arena: Allocator, work: *shadow_cull.Work, wanted: *const Wanted) !void {
    // A soft sun reads as far around (`PCSS_MAX_TEXELS`), and its reads take their neighbours.
    const where = coatsIn(self, wanted.view_proj, wanted.side, wanted.window, 64 + 8);
    if (where.isEmpty()) return;
    const first = work.pieces.items.len;
    // What stands still may be there already (`planMap`).
    const kept = self.shadow_maps.backs[wanted.map];
    for (where.slice()) |rect| {
        try addPieces(arena, work, wanted, rect, if (kept == null) .nothing else .restore, if (kept == null) .still else .none);
        try addPieces(arena, work, wanted, rect, .nothing, .things);
    }
    try work.passes.append(arena, .{
        .target = .{ .view = try self.shadowLayer(self.pipeline.things_texture, wanted.map), .back = if (kept) |*made| made.view else null, .name = "sun_things", .whose = wanted.whose, .list = wanted.list, .depth = .short },
        .clear = true,
        .first = @intCast(first),
        .count = @intCast(work.pieces.items.len - first),
    });
}

/// The undercoats alone, half as fine. They are few and have no holes to look up, so they are drawn anew every frame, and the map is where the
/// cascade is: it needs no kept part, and so none that wraps around. Also when none throws a shadow, for a hair looks here all the same.
fn planUndercoats(self: *WorldRenderer, arena: Allocator, work: *shadow_cull.Work, wanted: *const Wanted, view_proj: Mat) !void {
    const side = self.pipeline.coat_maps.coats;
    const all = Rect.square(side);
    const where = coatsIn(self, view_proj, side, all, 4);
    if (where.isEmpty()) return;
    const first = work.pieces.items.len;
    for (where.slice()) |rect| try work.pieces.append(arena, .{ .matrix = view_proj, .rect = rect, .side = side, .fill = .nothing, .layer = .undercoats });
    try work.passes.append(arena, .{
        .target = .{ .view = try self.shadowLayer(self.pipeline.coats_texture, wanted.map), .name = "sun_undercoats", .whose = wanted.whose, .list = wanted.list, .depth = .short },
        .clear = true,
        .first = @intCast(first),
        .count = @intCast(work.pieces.items.len - first),
    });
}

fn addPass(arena: Allocator, work: *shadow_cull.Work, wanted: *const Wanted, target: shadow_cull.Target, still: *const Region, fill: shadow_cull.Fill, movers: *const Region) !void {
    const whole = fill == .far and still.count == 1 and still.rects[0].holds(wanted.window);
    const first = work.pieces.items.len;
    for (still.slice()) |rect| try addPieces(arena, work, wanted, rect, if (whole) .nothing else fill, if (fill == .restore) .none else .still);
    for (movers.slice()) |rect| try addPieces(arena, work, wanted, rect, .nothing, .moving);
    try work.passes.append(arena, .{ .target = target, .clear = whole, .first = @intCast(first), .count = @intCast(work.pieces.items.len - first) });
}

fn addPieces(arena: Allocator, work: *shadow_cull.Work, wanted: *const Wanted, rect: Rect, fill: shadow_cull.Fill, layer: @FieldType(shadow_cull.Piece, "layer")) !void {
    if (wanted.sun == null) return work.pieces.append(arena, .{ .matrix = wanted.view_proj, .rect = rect, .side = wanted.side, .fill = fill, .layer = layer });
    var cut: [4]shadow_keep.Tile = undefined;
    for (shadow_keep.tiles(rect, wanted.side, &cut)) |tile| try work.pieces.append(arena, .{
        .matrix = wanted.sun.?.neighbour(tile.across, -tile.down),
        .rect = tile.rect,
        .side = wanted.side,
        .fill = fill,
        .layer = layer,
    });
}

/// Hand the planned passes to the pipeline, now that the frame's instances are
/// uploaded: nothing that can fail may come between this and the frame.
pub fn beginShadowMaps(self: *WorldRenderer) void {
    const maps = &self.shadow_maps;
    var work = maps.work orelse return;
    maps.work = null;
    for (work.movers) |*mover| if (mover.draw.instance_buffer == maps.listed_in) {
        mover.draw.instance_buffer = self.instance_buffer;
    };
    if (work.views > 0) {
        if (self.kept.gather == null) self.kept.gather = .init(self.device, self.queue);
        const gather = &self.kept.gather.?;
        const table = &self.kept.table;
        if (self.pipeline.begun == null) self.pipeline.begun = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = kept_gather.label("lay_out") });
        gather.bringRows(self.allocator, self.pipeline.begun.?, table.rows.items(.instance), table.stale.items);
        table.forgetStale();
        work.rows = &gather.rows;
    }
    self.pipeline.shadow_work = work;
}

/// The frame was submitted, or else a GPU error dropped it and its maps with it.
pub fn endShadowMaps(self: *WorldRenderer, arrived: bool) void {
    self.shadow_maps.releaseViews();
    if (!arrived) self.shadow_maps.forget();
}

test {
    _ = @import("world_shadows_render_tests.zig");
    _ = @import("shadow_changes_render_tests.zig");
    _ = @import("shadow_lamps_render_tests.zig");
    _ = @import("joined_parts_render_tests.zig");
    _ = @import("ninth_lamp_render_tests.zig");
}
