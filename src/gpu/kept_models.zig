//! Kept file placements. A mesh part owns a consecutive range of growth
//! rows. Each row has one box and a detail history at that same index.
//! A view picks rows into batches by level and shadow pass. Changes of
//! view never allocate a cell or rebuild its transforms.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const places = @import("../assets/places.zig");
const scatter = @import("../terrain/scatter.zig");
const models = @import("model_scatter.zig");
const forward = @import("forward_pipeline.zig");
const choice = @import("detail_choice.zig");
const growth = @import("kept_growth.zig");
const kept = @import("kept_draws.zig");
const culling = @import("culling.zig");
const copies_apart = @import("copies_apart.zig");
const world_decals = @import("world_decals.zig");
const world_textures = @import("world_textures.zig");
const InstanceData = @import("gpu_types.zig").InstanceData;
const texture_need = @import("../assets/texture_need.zig");
const instances = @import("world_instances.zig");
const Renderer = @import("world_renderer.zig").WorldRenderer;
const Allocator = std.mem.Allocator;
const Box = culling.Box;
const levels = forward.most_scatter_levels + 1;
const Pass = enum(u8) { picture, both, shadow };
const Key = struct { owner: u32, primitive: u32 };

/// Keep bounds next to one another. Test eight at a time against the same
/// six planes, before touching the larger matrices or any detail state.
const lanes = 8;
const Lane = @Vector(lanes, f32);

/// Eight packets in the file's cell order. The bounds include each
/// copy's whole distance sphere, so a shadow or a thinning test can never
/// need a copy rejected here, even for a long, thin model.
const packets_per_chunk = 8;
const Chunk = struct {
    box: Box = .{ .min = @splat(std.math.inf(f32)), .max = @splat(-std.math.inf(f32)) },

    fn include(self: *Chunk, bounds: Box, radius: f32) void {
        const middle = bounds.center();
        for (0..3) |axis| {
            self.box.min[axis] = @min(self.box.min[axis], bounds.min[axis], middle[axis] - radius);
            self.box.max[axis] = @max(self.box.max[axis], bounds.max[axis], middle[axis] + radius);
        }
    }

    fn inReach(self: *const Chunk, camera: math.Vec, reach: f32) bool {
        inline for (0..3) |axis| {
            if (camera[axis] + reach < self.box.min[axis] or camera[axis] - reach > self.box.max[axis]) return false;
        }
        return true;
    }
};

const Packet = struct {
    low: [3][lanes]f32 = @splat(@splat(0)),
    high: [3][lanes]f32 = @splat(@splat(0)),
    radius: [lanes]f32 = @splat(0),
    reach: [lanes]f32 = @splat(0),
    threshold: [lanes]f32 = @splat(0),

    fn put(self: *Packet, i: usize, box: Box, rank: f32) void {
        var sum: f32 = 0;
        for (box.min, box.max, 0..) |lo, hi, axis| {
            self.low[axis][i] = lo;
            self.high[axis][i] = hi;
            sum += (hi - lo) * (hi - lo);
        }
        self.radius[i] = @sqrt(sum) * 0.5;
        self.reach[i] = models.reachFraction(rank);
        self.threshold[i] = 0.5 + 1.5 * rank;
    }

    fn at(self: *const Packet, i: usize) Box {
        var box: Box = undefined;
        inline for (0..3) |axis| {
            box.min[axis] = self.low[axis][i];
            box.max[axis] = self.high[axis][i];
        }
        return box;
    }

    fn seen(self: *const Packet, view: *const culling.Frustum) u8 {
        var outside: u8 = 0;
        for (view.planes) |plane| {
            var d: Lane = @splat(plane[3]);
            inline for (0..3) |axis| {
                const edge: Lane = if (plane[axis] >= 0) self.high[axis] else self.low[axis];
                d += edge * @as(Lane, @splat(plane[axis]));
            }
            outside |= @bitCast(d < @as(Lane, @splat(0)));
            if (outside == 0xff) break;
        }
        return ~outside;
    }

    fn distance(self: *const Packet, camera: math.Vec) Lane {
        var squared: Lane = @splat(0);
        inline for (0..3) |axis| {
            const d = (@as(Lane, self.low[axis]) + @as(Lane, self.high[axis])) * @as(Lane, @splat(0.5)) - @as(Lane, @splat(camera[axis]));
            squared += d * d;
        }
        return @max(@as(Lane, @splat(0)), @sqrt(squared) - @as(Lane, self.radius));
    }
};

/// The draw order within a batch is the same stable depth order used for
/// ordinary meshes. A gather holds fewer than 2^24 rows.
const Batch = struct {
    keys: std.ArrayList(u32) = .empty,
    nearest: u8 = 255,
    first: u32 = 0,
    box: ?Box = null,
    sorted: bool = false,

    fn add(self: *Batch, allocator: Allocator, row: u32, depth: u8, caster: ?Box) !void {
        if (self.keys.items.len == 0) self.first = row;
        try self.keys.append(allocator, row | (@as(u32, depth) << 24));
        self.nearest = @min(self.nearest, depth);
        if (caster) |bounds| {
            if (self.box) |*held| {
                for (0..3) |i| {
                    held.min[i] = @min(held.min[i], bounds.min[i]);
                    held.max[i] = @max(held.max[i], bounds.max[i]);
                }
            } else self.box = bounds;
        }
    }

    fn order(self: *Batch, out: []u32) void {
        if (self.sorted) {
            @memcpy(out, self.keys.items);
            return;
        }
        var start: [257]u32 = @splat(0);
        for (self.keys.items) |key| start[(key >> 24) + 1] += 1;
        for (1..start.len) |n| start[n] += start[n - 1];
        for (self.keys.items) |key| {
            const step = key >> 24;
            out[start[step]] = key & 0xffffff;
            start[step] += 1;
        }
        @memcpy(self.keys.items, out);
        self.sorted = true;
    }
};

const Row = struct {
    state: choice.State = .unseen,
    scale: f32,
    bottom: f32,
};

const Entry = struct {
    rows: growth.Rows = .{},
    model: u64 = 0,
    file: u64 = 0,
    look: u64 = 0,
    // During ordinary submission the observed look can differ from what
    // is in the GPU rows. Rejoin them as soon as the look settles.
    observed: u64 = 0,
    changed: bool = false,
    chunks: []Chunk = &.{},
    packets: []Packet = &.{},
    data: []Row = &.{},
    matrices: []math.Mat = &.{},
    batches: [levels * 3]Batch = @splat(.{}),
    floor: f32 = std.math.inf(f32),
    last: ?u64 = null,
    /// Where the eye was at the last choice.
    place: ?Place = null,
    serial: u32 = 0,
    fading: bool = false,
    /// How near the copies of the last choice are to be seen, for their
    /// pictures' levels. Nobody's when none of them are streamed.
    seen: texture_need.Copies = .{},

    fn release(self: *Entry, allocator: Allocator, pool: *growth.Growth) void {
        pool.letGo(&self.rows, self.data.len);
        allocator.free(self.chunks);
        allocator.free(self.packets);
        allocator.free(self.data);
        allocator.free(self.matrices);
        for (&self.batches) |*batch| batch.keys.deinit(allocator);
        self.* = .{};
    }

    fn prepare(self: *Entry, renderer: *Renderer, part: *const models.Part, grid: *const places.Grid, look: u64) !bool {
        const pool = &renderer.height_scatter.growth;
        const allocator = renderer.allocator;
        const len = grid.places.len;
        if (self.data.len != len) {
            self.release(allocator, pool);
            const first = try pool.room(renderer, @intCast(len)) orelse return false;
            errdefer pool.ranges.give(first, @intCast(len));
            const data = try allocator.alloc(Row, len);
            errdefer allocator.free(data);
            const matrices = try allocator.alloc(math.Mat, len);
            errdefer allocator.free(matrices);
            const packets = try allocator.alloc(Packet, (len + lanes - 1) / lanes);
            errdefer allocator.free(packets);
            self.chunks = try allocator.alloc(Chunk, (packets.len + packets_per_chunk - 1) / packets_per_chunk);
            self.packets = packets;
            self.data = data;
            self.matrices = matrices;
            self.rows.first = first;
        }
        const scratch = &pool.scratch;
        scratch.clearRetainingCapacity();
        try scratch.ensureTotalCapacity(allocator, len);
        @memset(self.packets, .{});
        @memset(self.chunks, .{});
        for (grid.places, self.matrices, self.data, 0..) |*place, *matrix, *row, index| {
            matrix.* = math.mul(math.mul(part.node, scatter.matrixOf(place, 0)), part.set.parent);
            const bounds = culling.transformBox(part.box, matrix.*);
            const packet = &self.packets[index / lanes];
            packet.put(index % lanes, bounds, place.rank);
            self.chunks[index / (lanes * packets_per_chunk)].include(bounds, packet.radius[index % lanes]);
            row.* = .{
                .scale = @max(math.length3(matrix.*[0])[0], math.length3(matrix.*[1])[0], math.length3(matrix.*[2])[0]),
                .bottom = kept.lowestOf(part.box, matrix.*),
            };
            scratch.appendAssumeCapacity(.fromMatrixWithFlags(matrix.*, part.material.params, .{ .receive_shadows = part.set.receives }));
        }
        pool.gather.?.writeRows(self.rows.first.?, scratch.items);
        self.rows.look = pool.lost;
        self.model = part.version;
        self.file = grid.version;
        self.look = look;
        self.last = null;
        return true;
    }

    fn pick(self: *Entry, allocator: Allocator, level: u8, pass: Pass, index: usize, depth: u8, box: Box) !void {
        const batch = &self.batches[@as(usize, @backingInt(pass)) * levels + level];
        try batch.add(allocator, self.rows.first.? + @as(u32, @intCast(index)), depth, if (pass == .picture) null else box);
    }

    fn choose(self: *Entry, renderer: *Renderer, part: *const models.Part, stamp: u64, place: *const Place, streamed: bool, holes: bool) !void {
        const view = renderer.detail.view.?;
        // Where the eye only turns, every near copy casts, also those whose shadow falls
        // outside the picture: one set for all directions, so the kept maps stand. What has
        // holes is in no kept map: it is drawn in every frame, and more of it would only cost.
        const stands = if (self.place) |*before| before.same(place) else false;
        if (!stands) self.place = place.*;
        const all_cast = stands and !holes and renderer.shadow_maps.choosing and renderer.cull_reach.lights.len != 0;
        const textures = &renderer.texture_view;
        self.seen = .{};
        const casts = part.set.casts and !part.material.params.unlit;
        self.serial +%= 1;
        self.fading = false;
        self.last = null;
        self.floor = std.math.inf(f32);
        for (&self.batches) |*batch| {
            batch.keys.clearRetainingCapacity();
            batch.sorted = false;
            batch.nearest = 255;
            batch.box = null;
        }
        const errors = part.errors[0..part.mesh.allLevels().len];
        for (self.chunks, 0..) |*chunk, n| {
            if (!chunk.inReach(part.camera, part.set.reach)) continue;
            if (renderer.cull_view) |*frustum| {
                if (!frustum.intersects(chunk.box) and (!casts or !chunk.inReach(part.camera, models.shadow_distance) or !(all_cast or renderer.cull_reach.reaches(chunk.box)))) continue;
            }
            const start = n * packets_per_chunk;
            const end = @min(start + packets_per_chunk, self.packets.len);
            for (self.packets[start..end], start..) |*packet, block| {
                const distances = packet.distance(part.camera);
                const pixels: Lane = if (view.flat) @splat(view.pixel) else distances * @as(Lane, @splat(view.pixel));
                var mask: u8 = @bitCast(distances < @as(Lane, packet.reach) * @as(Lane, @splat(part.set.reach)));
                mask &= @bitCast(@as(Lane, packet.radius) * @as(Lane, @splat(2)) >= pixels * @as(Lane, packet.threshold));
                if (mask == 0) continue;
                const near: u8 = if (casts) @bitCast(distances < @as(Lane, @splat(models.shadow_distance))) else 0;
                const seen = if (renderer.cull_view) |*frustum| packet.seen(frustum) else @as(u8, 255);
                mask &= seen | near;
                while (mask != 0) : (mask &= mask - 1) {
                    const lane: u3 = @intCast(@ctz(mask));
                    const bit = @as(u8, 1) << lane;
                    const index = block * lanes + lane;
                    const row = &self.data[index];
                    if (!(row.scale > 0)) continue;
                    const box = packet.at(lane);
                    const shadow = near & bit != 0;
                    const visible = seen & bit != 0 and (!renderer.occlusion_active or !renderer.occludedBox(box));
                    if (!visible and (!shadow or !(all_cast or renderer.cull_reach.reaches(box)))) continue;
                    const shown = row.state.step(errors, models.detailAllowance(@as([lanes]f32, pixels)[lane], 2 * packet.radius[lane]) / row.scale, self.serial);
                    const matrix = self.matrices[index];
                    if (shown.leaving != null) {
                        // Only a changing copy needs two different per-frame fade flags.
                        self.fading = true;
                        try part.submit(renderer, matrix, matrix, shown, shadow, if (visible) .drawn else .shadow_only);
                        continue;
                    }
                    if (streamed) {
                        const away = @as([lanes]f32, distances)[lane];
                        self.seen.add(textures, part.box, matrix, away, row.scale, visible);
                        if (visible) self.seen.cover += texture_need.coverOf(textures, packet.radius[lane], away + packet.radius[lane]);
                    }
                    const depth = instances.depthStep(instances.farDepth(renderer, part.box, matrix));
                    const separate = shadow and part.shadow > shown.level;
                    if (visible) {
                        self.floor = @min(self.floor, row.bottom);
                        try self.pick(renderer.allocator, shown.level, if (shadow and !separate) .both else .picture, index, depth, box);
                    }
                    if (separate or !visible) try self.pick(renderer.allocator, @max(shown.level, part.shadow), .shadow, index, depth, box);
                }
            }
        }
        if (!self.fading and !renderer.occlusion_active) self.last = stamp;
    }

    /// Have the lit decals know the copies they may lie on, as they know every
    /// other mesh. Most frames have none, and most copies none near them.
    fn mark(self: *const Entry, renderer: *Renderer, part: *const models.Part, look: *const instances.Made) !void {
        const plan = &renderer.decal_plan;
        if (!plan.seen or plan.lit.empty) return;
        const flags = InstanceData.Flags{ .receive_shadows = part.set.receives, .receiver = world_decals.anyone };
        for (self.batches[0 .. levels * 2], 0..) |*batch, i| {
            if (batch.keys.items.len == 0) continue;
            const command = atLevel(look.draw, part.mesh, i % levels);
            var block: usize = std.math.maxInt(usize);
            var under: [lanes]bool = undefined;
            for (batch.keys.items) |key| {
                const index = (key & 0xffffff) - self.rows.first.?;
                if (index / lanes != block) {
                    block = index / lanes;
                    under = plan.lit.meetsEach(&self.packets[block].low, &self.packets[block].high, &plan.view_proj);
                }
                if (!under[index % lanes]) continue;
                const matrix = self.matrices[index];
                try renderer.markDraw(&command, &InstanceData.fromMatrixWithFlags(matrix, part.material.params, flags), world_decals.anyone, part.box, matrix);
            }
        }
    }
};

fn atLevel(draw: forward.DrawCommand, mesh: *const forward.MeshBuffer, level: usize) forward.DrawCommand {
    var out = draw;
    if (level == 0) return out;
    const reduced = mesh.levels[level - 1];
    out.index_buffer = reduced.index_buffer;
    out.index_count = reduced.index_count;
    return out;
}

const Job = struct {
    owner: u32,
    draw: forward.DrawCommand,
    bounds: Box,
    batch: *Batch,
    shadow_key: u64,
    part_order: usize,

    // The ordinary path discovers levels in place order, with the separate
    // caster first when one place needs two batches.
    fn nearer(_: void, a: Job, b: Job) bool {
        if (a.batch.nearest != b.batch.nearest) return a.batch.nearest < b.batch.nearest;
        if (a.part_order != b.part_order) return a.part_order < b.part_order;
        if (a.batch.first != b.batch.first) return a.batch.first < b.batch.first;
        return a.draw.shadow_only and !b.draw.shadow_only;
    }
};

/// Where the eye is, how fine it sees, how the sun shines and where the lamps are:
/// what the levels and the shadows of copies go by, whichever way it looks.
const Place = struct {
    camera: [3]f32,
    pixel: f32,
    flat: bool,
    sun: ?[3]f32 = null,
    /// What the lamps' maps hold, in any order. The maps of one that moves are drawn in every frame anyway.
    lamps: u64 = 0,

    fn of(renderer: *const Renderer, camera: math.Vec) Place {
        const view = renderer.detail.view.?;
        var place = Place{ .camera = .{ camera[0], camera[1], camera[2] }, .pixel = view.pixel, .flat = view.flat };
        for (renderer.cull_reach.lights) |*light| {
            if (light.sun) |sun| place.sun = sun else if (!light.above) {
                var h = std.hash.Wyhash.init(0x1a3b);
                hashMaps(&h, light);
                place.lamps +%= h.final();
            }
        }
        return place;
    }

    /// The size of a pixel is worked out of the whole view: its last digits turn with the eye.
    fn same(self: *const Place, other: *const Place) bool {
        return std.meta.eql(self.camera, other.camera) and self.flat == other.flat and std.meta.eql(self.sun, other.sun) and self.lamps == other.lamps and
            @abs(self.pixel - other.pixel) <= self.pixel * 1e-4;
    }
};

fn hashMaps(h: *std.hash.Wyhash, light: *const culling.ShadowLight) void {
    switch (light.holds) {
        .boxes => |boxes| h.update(std.mem.sliceAsBytes(boxes)),
        .ball => |ball| h.update(std.mem.asBytes(&ball)),
    }
}

/// Only inputs to selection count. A different sun might see a different
/// offscreen caster. Never hash the unused planes or a pointer to a cascade.
fn viewStamp(renderer: *const Renderer, camera: math.Vec) u64 {
    var h = std.hash.Wyhash.init(0x4411);
    h.update(std.mem.asBytes(&camera));
    const view = renderer.detail.view.?;
    h.update(std.mem.asBytes(&view.pixel));
    h.update(std.mem.asBytes(&view.flat));
    if (renderer.cull_view) |*frustum| h.update(std.mem.asBytes(&frustum.planes));
    for (renderer.cull_reach.lights) |*light| {
        h.update(std.mem.sliceAsBytes(light.seen.planes[0..light.seen.count]));
        hashMaps(&h, light);
    }
    return h.final();
}

/// The standing part of the near shadow. A selection can change without
/// a scene edit (a level switch, or crossing 80 metres). Invalidate
/// both its old and new footprints in the ordinary shadow change log.
/// Which copies cast at which level counts, not their order in a batch: that is
/// their depth, and another with every turn of the camera.
pub const Casters = struct {
    stamp: u64 = 0,
    box: ?Box = null,

    fn include(self: *Casters, seed: u64, rows: []const u32, bounds: Box) void {
        for (rows) |row| self.stamp +%= std.hash.int(seed ^ row);
        if (self.box) |*held| {
            for (0..3) |axis| {
                held.min[axis] = @min(held.min[axis], bounds.min[axis]);
                held.max[axis] = @max(held.max[axis], bounds.max[axis]);
            }
        } else self.box = bounds;
    }

    pub fn update(self: *Casters, next: Casters, allocator: Allocator, changes: *@import("caster_changes.zig").Log) void {
        if (self.stamp == next.stamp and std.meta.eql(self.box, next.box)) return;
        if (self.box) |old| changes.note(allocator, old);
        if (next.box) |box| if (!std.meta.eql(self.box, next.box)) changes.note(allocator, box);
        self.* = next;
    }
};

pub const Cache = struct {
    first_draw: usize = 0,
    casters: Casters = .{},
    entries: std.AutoArrayHashMapUnmanaged(Key, *Entry) = .empty,
    jobs: std.ArrayList(Job) = .empty,
    /// This frame's `viewStamp` and where its eye is, once a scatter asked.
    stamp: ?u64 = null,
    place: Place = undefined,
    /// Counts for the render tests, cumulative over the life of this cache.
    written: u64 = 0,
    selected: u64 = 0,
    reused: u64 = 0,
    reserved: usize = 0,
    /// The scatters whose copies are drawn one by one, and why.
    apart: copies_apart.Log = .{},

    pub fn deinit(self: *Cache, allocator: Allocator, pool: *growth.Growth) void {
        for (self.entries.values()) |entry| {
            entry.release(allocator, pool);
            allocator.destroy(entry);
        }
        self.entries.deinit(allocator);
        self.jobs.deinit(allocator);
        self.apart.deinit(allocator);
        self.* = .{};
    }

    pub fn begin(self: *Cache, allocator: Allocator, pool: *growth.Growth, frame: u64) void {
        self.jobs.clearRetainingCapacity();
        self.apart.begin();
        self.stamp = null;
        self.casters = .{};
        self.reserved = 0;
        var left = self.entries.count();
        while (left > 0) {
            left -= 1;
            const entry = self.entries.values()[left];
            if (entry.rows.drawn + 2 >= frame) continue;
            entry.release(allocator, pool);
            allocator.destroy(entry);
            self.entries.swapRemoveAt(left);
        }
    }

    fn entryFor(self: *Cache, allocator: Allocator, key: Key) !*Entry {
        if (self.entries.get(key)) |found| return found;
        const entry = try allocator.create(Entry);
        errdefer allocator.destroy(entry);
        entry.* = .{};
        try self.entries.put(allocator, key, entry);
        return entry;
    }

    /// Whether the copies are drawn from what is kept of them. If not, each of
    /// them is a draw of its own in this frame, which `apart` says.
    pub fn draw(self: *Cache, renderer: *Renderer, part: *const models.Part, grid: *const places.Grid) !bool {
        const why = try self.keep(renderer, part, grid) orelse return true;
        try self.apart.note(renderer.allocator, &part.set, grid.places.len, why);
        return false;
    }

    fn keep(self: *Cache, renderer: *Renderer, part: *const models.Part, grid: *const places.Grid) !?copies_apart.Why {
        const pool = &renderer.height_scatter.growth;
        const count = grid.places.len;
        if (count == 0) return null;
        if (renderer.detail.view == null or renderer.capturing) return .aside;
        if (!renderer.kept.ready or !renderer.follows_all) return .not_kept;
        if (part.material.isTranslucent()) return .see_through;
        if (!std.mem.eql(u8, std.mem.asBytes(&part.previous), std.mem.asBytes(&part.set.parent))) return .moves;
        if (count > pool.most_rows or count * 2 + self.reserved + pool.picks.items.len > pool.most_picks) return .too_many;
        const made = renderer.madeDraw(part.mesh, zm.identity(), part.material, .{ .receive_shadows = part.set.receives }, false);
        if (made.layers != null) return .layers;
        if (made.surface != null) return .surface;

        const entry = try self.entryFor(renderer.allocator, .{ .owner = part.set.owner, .primitive = part.index });
        var hash = std.hash.Wyhash.init(0x7745);
        hash.update(std.mem.asBytes(&made.instance));
        hash.update(std.mem.asBytes(&part.set.parent));
        hash.update(std.mem.asBytes(&part.node));
        const look = hash.final();
        const same = entry.model == part.version and entry.file == grid.version and entry.rows.first != null and entry.data.len == count;
        const changed = same and entry.observed != look and entry.rows.drawn + 1 == pool.frame;
        if (changed and entry.changed) {
            entry.observed = look;
            entry.rows.drawn = pool.frame;
            entry.serial +%= 2;
            entry.last = null;
            return .changes;
        }
        if (!same or entry.look != look or entry.rows.look != pool.lost) {
            if (!try entry.prepare(renderer, part, grid, look)) return .too_many;
            self.written += count;
        }
        entry.observed = look;
        entry.changed = changed;
        if (self.stamp == null) {
            self.place = .of(renderer, part.camera);
            self.stamp = viewStamp(renderer, part.camera);
        }
        var selection = std.hash.Wyhash.init(self.stamp.?);
        selection.update(std.mem.asBytes(&part.set.reach));
        selection.update(std.mem.asBytes(&part.set.casts));
        const streamed = world_textures.isStreamed(&part.material.maps);
        selection.update(std.mem.asBytes(&streamed));
        // How large the scene is drawn says nothing about the levels of a mesh.
        if (streamed) selection.update(std.mem.asBytes(&[_]f32{ renderer.texture_view.pixel, renderer.texture_view.pixels }));
        const stamp = selection.final();
        if (entry.rows.drawn + 1 < pool.frame) {
            entry.serial +%= 2;
            entry.last = null;
        }
        entry.rows.drawn = pool.frame;
        if (renderer.occlusion_active or entry.last != stamp) {
            try entry.choose(renderer, part, stamp, &self.place, streamed, made.draw.holes);
            self.selected += 1;
        } else self.reused += 1;
        // In every frame, as a mesh of its own does.
        if (entry.seen.sight()) |seen| world_textures.askCopies(renderer, part.mesh, &part.material, seen);
        try entry.mark(renderer, part, &made);
        renderer.receiver_floor = @min(renderer.receiver_floor, entry.floor);
        const part_order = self.jobs.items.len;
        for (&entry.batches, 0..) |*batch, i| {
            const n = batch.keys.items.len;
            if (n == 0) continue;
            const pass: Pass = @fromBackingInt(@intCast(i / levels));
            const level = i % levels;
            var command = atLevel(made.draw, part.mesh, level);
            command.instance_count = @intCast(n);
            command.shadow_only = pass == .shadow;
            command.cast_shadows = pass != .picture;
            command.shadow_box = batch.box;
            command.smoothest = kept.smoothOf(&made.instance);
            if (!command.shadow_only) renderer.kept.in_picture += @as(u64, n) * (@import("kept_hide.zig").cornersOf(&command) / 3);
            const shadow_key = if (command.cast_shadows) std.hash.Wyhash.hash(look, std.mem.asBytes(&[_]u64{
                part.version, grid.version, part.set.owner, part.index, level, @intFromBool(command.double_sided), @intFromBool(command.lets_light),
            })) else 0;
            try self.jobs.append(renderer.allocator, .{ .owner = part.set.owner, .draw = command, .bounds = part.box, .batch = batch, .shadow_key = shadow_key, .part_order = part_order });
            self.reserved += n;
        }
        return null;
    }

    /// Whose copies the frame's draw at `index` is of.
    pub fn ownerOf(self: *const Cache, index: usize) ?u32 {
        if (index < self.first_draw or index - self.first_draw >= self.jobs.items.len) return null;
        return self.jobs.items[index - self.first_draw].owner;
    }

    pub fn flush(self: *Cache, renderer: *Renderer) !void {
        if (renderer.detail.view != null and !renderer.capturing) self.apart.tell();
        if (self.jobs.items.len == 0) return;
        const pool = &renderer.height_scatter.growth;
        const allocator = renderer.allocator;
        try pool.picks.ensureUnusedCapacity(allocator, self.reserved);
        try renderer.draws.ensureUnusedCapacity(allocator, self.jobs.items.len);
        self.first_draw = renderer.draws.items.len;
        std.mem.sort(Job, self.jobs.items, {}, Job.nearer);
        for (self.jobs.items) |*job| {
            const first = pool.picks.items.len;
            const rows = pool.picks.addManyAsSliceAssumeCapacity(job.batch.keys.items.len);
            job.batch.order(rows);
            // A cutout's texture can change independently of its placement.
            if (job.draw.cast_shadows and !job.draw.holes) self.casters.include(job.shadow_key, rows, job.batch.box.?);
            try pool.note(renderer, first, job.bounds);
            renderer.draws.appendAssumeCapacity(job.draw);
        }
    }
};

test {
    _ = @import("copies_apart.zig");
    _ = @import("kept_copies_render_tests.zig");
}

test "ModelScatter: packets match scalar visibility and distance at frustum edges" {
    var packet = Packet{};
    const view = culling.Frustum.fromViewProj(zm.identity());
    const eye = math.vec3(-3, 1, 0);
    var expected: u8 = 0;
    for (0..lanes) |i| {
        const x: f32 = @as(f32, @floatFromInt(i)) - 4;
        const box = Box{ .min = .{ x, -1, -1 }, .max = .{ x + 1, 1, 1 } };
        packet.put(i, box, 0);
        try std.testing.expectEqual(box, packet.at(i));
        if (view.intersects(box)) expected |= @as(u8, 1) << @intCast(i);
        const p = box.center();
        const scalar = @max(0, math.length3(math.vec3(p[0], p[1], p[2]) - eye)[0] - 1.5);
        try std.testing.expectApproxEqAbs(scalar, @as([lanes]f32, packet.distance(eye))[i], 0.00001);
    }
    try std.testing.expectEqual(expected, packet.seen(&view));
}

test "ModelScatter: kept shadows only invalidate the footprints of changed caster sets" {
    const allocator = std.testing.allocator;
    var changes = @import("caster_changes.zig").Log{};
    defer changes.deinit(allocator);
    var prior = Casters{};
    var now = Casters{};
    const box = Box{ .min = .{ -1, -2, -3 }, .max = .{ 1, 2, 3 } };
    now.include(2, &.{ 3, 4 }, box);
    prior.update(now, allocator, &changes);
    const first = changes.count;
    prior.update(now, allocator, &changes);
    try std.testing.expect(changes.since(first).none());
    now = .{};
    now.include(3, &.{ 3, 4 }, box);
    prior.update(now, allocator, &changes);
    try std.testing.expectEqual(1, changes.since(first).count());
    const next = changes.count;
    prior.update(.{}, allocator, &changes);
    try std.testing.expectEqual(1, changes.since(next).count());
}

test "ModelScatter: an eye that turns stands where it was, and one that walks or zooms does not" {
    const here = Place{ .camera = .{ 3, 2, 1 }, .pixel = 0.0011, .flat = false, .sun = .{ 0, -1, 0 } };
    var turned = here;
    turned.pixel = std.math.nextAfter(f32, here.pixel, 1);
    try std.testing.expect(here.same(&turned));
    var other = here;
    other.camera[2] = std.math.nextAfter(f32, 1, 2);
    try std.testing.expect(!here.same(&other));
    other = here;
    other.pixel *= 1.01;
    try std.testing.expect(!here.same(&other));
    // The sun of another hour throws other shadows.
    other = here;
    other.sun.?[0] = 0.001;
    try std.testing.expect(!here.same(&other));
    other.sun = null;
    try std.testing.expect(!here.same(&other));
    // So does a lamp somewhere else.
    other = here;
    other.lamps = 7;
    try std.testing.expect(!here.same(&other));
}

test "ModelScatter: a caster set is the same in every order" {
    const box = Box{ .min = .{ -1, -2, -3 }, .max = .{ 1, 2, 3 } };
    var one = Casters{};
    one.include(2, &.{ 3, 4, 9 }, box);
    var turned = Casters{};
    turned.include(2, &.{ 9, 3 }, box);
    turned.include(2, &.{4}, box);
    try std.testing.expectEqual(one, turned);
    turned.include(2, &.{5}, box);
    try std.testing.expect(one.stamp != turned.stamp);
}

test "ModelScatter: a skipped chunk cannot omit a long copy's near shadow" {
    var chunk = Chunk{};
    const box = Box{ .min = .{ 0, 0, 0 }, .max = .{ 100, 1, 1 } };
    chunk.include(box, 50.01);
    try std.testing.expect(chunk.inReach(math.vec3(50, 0, 125), models.shadow_distance));
    try std.testing.expect(!chunk.inReach(math.vec3(50, 0, 140), models.shadow_distance));
}

test "ModelScatter: picks keep ordinary depth order including ties on a repeated view" {
    var batch = Batch{};
    defer batch.keys.deinit(std.testing.allocator);
    for ([_]u8{ 12, 11, 11, 255, 0 }, 7..) |step, row| try batch.add(std.testing.allocator, @intCast(row), step, null);
    var out: [5]u32 = undefined;
    for (0..2) |_| {
        @memset(&out, 0);
        batch.order(&out);
        try std.testing.expectEqualSlices(u32, &.{ 11, 8, 9, 7, 10 }, &out);
    }
}
