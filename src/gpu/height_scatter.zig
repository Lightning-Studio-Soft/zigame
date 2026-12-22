//! **What grows on a height-mapped terrain, drawn** (docs/RENDERING.md → "What
//! grows on the ground"): the `TerrainScatter` rules of each terrain, placed by
//! `terrain/scatter.zig` one 32 m cell at a time around the eye and drawn as
//! one instanced draw a rule.
//!
//! - **Near drawn, far thinned, past it nothing.** A cell within a rule's
//!   `draw_distance` is drawn whole out to two thirds of it, then fewer and
//!   fewer of its places, the lowest ranks kept (`scatter.keptAt`), so the
//!   edge of the growth is a thinning, never a line.
//! - **Memory bounded.** The places of a cell are kept once made, at most
//!   `most_held` across every terrain; past it the cells seen longest ago go.
//!   A frame draws at most `most_drawn`, and makes at most `builds_per_frame`
//!   cells, all of them for a still picture.
//! - **Nothing of the game's.** What is drawn is the scatter's own arithmetic
//!   on the map; the Session keeps no state of it and nothing here is
//!   simulated. What a rule makes solid is worked out from the same places, by
//!   the tick, wherever the eye is (`ops/solid_growth_ops.zig`).
//! - **Gone where it was dug** (docs/PROCGEN.md → "A volume set into a height
//!   map"): the cells over what changed are made again, each when its turn
//!   comes, and until then it stands as it was.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const gpu_types = @import("gpu_types.zig");
const culling = @import("culling.zig");
const height_map = @import("../terrain/height_map.zig");
const ground_rules = @import("../terrain/ground_rules.zig");
const scatter = @import("../terrain/scatter.zig");
const planet = @import("../procgen/planet.zig");
const window_ground = @import("../procgen/window_ground.zig");
const velocity_pass_mod = @import("velocity_pass.zig");
const world_renderer = @import("world_renderer.zig");
const log = @import("../util/log.zig").scoped(.render);

const Mat = math.Mat;
const Vec = math.Vec;
const InstanceData = gpu_types.InstanceData;
const Primitive = world_renderer.Primitive;
const WorldRenderer = world_renderer.WorldRenderer;

/// Places kept across every terrain and rule (about 52 bytes each).
pub const most_held: usize = 1 << 21;
/// Cells kept, empty ones included.
pub const most_cells: usize = 1 << 16;
/// Places drawn in one frame, every rule of every terrain together.
pub const most_drawn: usize = 1 << 20;
/// Cells made in one frame while the eye moves; a still picture makes them all.
pub const builds_per_frame: usize = 48;
/// Frames a cell nobody looks at is kept.
const kept_frames: u64 = 600;

const Key = struct {
    entity: Entity,
    rule: u32,
    x: u32,
    z: u32,
};

const Cell = struct {
    placed: []scatter.Placed,
    /// The lowest and highest ground under its places, metres.
    low: f32,
    high: f32,
    /// What it was made from (`scatter.signatureOf`).
    signature: u64,
    seen: u64,
};

/// The renderer's cells, one in every `WorldRenderer`.
pub const Cache = struct {
    cells: std.AutoHashMapUnmanaged(Key, Cell) = .empty,
    /// Where the ground under them was changed.
    watch: window_ground.Watch = .{},
    /// Metres past its cell the furthest thing stands.
    overhang: f32 = 0,
    held: usize = 0,
    frame: u64 = 0,
    /// Instances drawn by the last frame, for a test.
    drawn: usize = 0,
    warned: bool = false,

    pub fn deinit(self: *Cache, allocator: std.mem.Allocator) void {
        var cells = self.cells.valueIterator();
        while (cells.next()) |cell| allocator.free(cell.placed);
        self.cells.deinit(allocator);
        self.watch.deinit(allocator);
        self.* = .{};
    }

    /// Before the growth of `terrain` is collected: the cells over what changed of
    /// the volumes set into it are to be made again.
    fn follow(self: *Cache, allocator: std.mem.Allocator, registry: *const planet.Registry, terrain: Entity, scale: height_map.Scale) error{OutOfMemory}!void {
        var changed: std.ArrayList(window_ground.Square) = .empty;
        defer changed.deinit(allocator);
        try self.watch.follow(allocator, registry, terrain, scale, &changed);
        for (changed.items) |square| self.touch(terrain, scale, square);
    }

    /// The cells with something on a square of `terrain` are stale.
    fn touch(self: *Cache, terrain: Entity, scale: height_map.Scale, square: [2][2]f32) void {
        const across = scatter.cellsAcross(scale);
        const half = scale.size * 0.5;
        const low = [2]u32{ cellIndex(square[0][0] + half - self.overhang, across), cellIndex(square[0][1] + half - self.overhang, across) };
        const high = [2]u32{ cellIndex(square[1][0] + half + self.overhang, across), cellIndex(square[1][1] + half + self.overhang, across) };
        for (0..components.terrain_scatter_mod.max_rules) |rule| {
            var row = low[1];
            while (row <= high[1]) : (row += 1) {
                var column = low[0];
                while (column <= high[0]) : (column += 1) {
                    if (self.cells.getPtr(.{ .entity = terrain, .rule = @intCast(rule), .x = column, .z = row })) |cell| cell.signature = outdated;
                }
            }
        }
    }

    /// Before a frame's terrains are collected.
    pub fn begin(self: *Cache, allocator: std.mem.Allocator) void {
        self.frame += 1;
        self.drawn = 0;
        if (self.frame % 64 == 0 or self.held > most_held or self.cells.count() > most_cells) self.sweep(allocator);
    }

    /// Bytes of the places kept.
    pub fn bytes(self: *const Cache) usize {
        return self.held * @sizeOf(scatter.Placed);
    }

    fn drop(self: *Cache, allocator: std.mem.Allocator, key: Key) void {
        const removed = self.cells.fetchRemove(key) orelse return;
        self.held -= removed.value.placed.len;
        allocator.free(removed.value.placed);
    }

    /// Let go of the cells nobody looked at for a while, and past the bounds
    /// the ones seen longest ago.
    fn sweep(self: *Cache, allocator: std.mem.Allocator) void {
        var old: std.ArrayList(struct { key: Key, seen: u64 }) = .empty;
        defer old.deinit(allocator);
        var entries = self.cells.iterator();
        while (entries.next()) |entry| {
            if (entry.value_ptr.seen == self.frame) continue;
            old.append(allocator, .{ .key = entry.key_ptr.*, .seen = entry.value_ptr.seen }) catch break;
        }
        std.mem.sort(@TypeOf(old.items[0]), old.items, {}, struct {
            fn earlier(_: void, a: @TypeOf(old.items[0]), b: @TypeOf(old.items[0])) bool {
                return a.seen < b.seen;
            }
        }.earlier);
        for (old.items) |item| {
            const stale = item.seen + kept_frames < self.frame;
            const over = self.held > most_held * 3 / 4 or self.cells.count() > most_cells * 3 / 4;
            if (!stale and !over) break;
            self.drop(allocator, item.key);
        }
    }
};

/// The signature of a cell whose ground was changed: no `scatter.signatureOf`.
const outdated: u64 = 0;

/// Every rule of `entity`'s `TerrainScatter` this frame: the cells around the
/// eye made or found, culled, thinned with distance and drawn.
pub fn collect(self: *WorldRenderer, world: *const World, entity: Entity, terrain: *const components.Terrain, model: Mat, camera_pos: Vec) !void {
    const set = world.getComponent(entity, components.TerrainScatter) orelse return;
    const handle = world.getComponent(entity, height_map.Handle) orelse return;
    const masks = world.getComponent(entity, ground_rules.Masks);
    const materials = world.getComponent(entity, components.TerrainMaterials);
    const cache = &self.height_scatter;
    const scale = height_map.Scale.of(terrain.size, terrain.height);
    const eye4 = zm.mul(math.vec4(camera_pos[0], camera_pos[1], camera_pos[2], 1), zm.inverse(model));
    const eye = [3]f32{ eye4[0], eye4[1], eye4[2] };
    const half = scale.size * 0.5;
    const across = scatter.cellsAcross(scale);
    const still = self.chunk_stream_on_render or self.readback or self.capturing;
    if (self.chunk_source) |registry| try cache.follow(self.allocator, registry, entity, scale);
    const no_masks: [ground_rules.max_materials]?*const ground_rules.Mask = @splat(null);
    const ground = scatter.Ground{
        .map = handle.map,
        .scale = scale,
        .materials = if (materials) |rows| rows.rows() else &.{},
        .material_masks = if (masks) |held| &held.materials else &no_masks,
    };
    for (set.used(), 0..) |*rule, rule_index| {
        const reach = rule.draw_distance;
        if (!(reach > 0) or !std.math.isFinite(reach)) continue;
        if (scatter.pitchOf(rule) == null) continue;
        const primitive = Primitive.fromName(rule.getMesh()) orelse continue;
        const rule_mask: ?*const ground_rules.Mask = if (masks) |held| held.rules[rule_index] else null;
        const signature = scatter.signatureOf(ground, handle.id, if (masks) |held| held.id else 0, rule, @intCast(rule_index));
        const mesh = try self.meshBuffer(primitive);
        const name = if (rule.getMaterial().len > 0) rule.getMaterial() else "white";
        const choice = self.materialChoice(name);
        const material = self.resolveMaterial(choice.material, choice.texture, self.materialFileFor(name), choice.filter);
        const flags = InstanceData.Flags{ .receive_shadows = terrain.receive_shadows };
        const casts = rule.cast_shadows and !material.isTranslucent() and !material.params.unlit;
        // A primitive is centred on its origin, a metre each way: lifted by
        // half its height to stand on the ground.
        const lift: f32 = if (primitive == .plane) 0 else 0.5;

        const first_x = cellIndex(eye[0] + half - reach, across);
        const last_x = cellIndex(eye[0] + half + reach, across);
        const first_z = cellIndex(eye[2] + half - reach, across);
        const last_z = cellIndex(eye[2] + half + reach, across);
        const start = self.instances.items.len;
        var built: usize = 0;
        var cell_z = first_z;
        while (cell_z <= last_z) : (cell_z += 1) {
            var cell_x = first_x;
            while (cell_x <= last_x) : (cell_x += 1) {
                const x0 = -half + @as(f32, @floatFromInt(cell_x)) * scatter.cell_size;
                const z0 = -half + @as(f32, @floatFromInt(cell_z)) * scatter.cell_size;
                const flat = flatDistance(eye, x0, z0);
                if (flat > reach) continue;
                const key = Key{ .entity = entity, .rule = @intCast(rule_index), .x = cell_x, .z = cell_z };
                var cell = cache.cells.getPtr(key);
                if (cell == null or cell.?.signature != signature) {
                    if (still or built < builds_per_frame) {
                        built += 1;
                        cell = try makeCell(self, cache, key, ground, rule, rule_mask, signature);
                    } else if (cell == null or cell.?.signature != outdated) continue;
                }
                const there = cell.?;
                there.seen = cache.frame;
                if (there.placed.len == 0) continue;
                const below = @max(there.low - eye[1], 0) + @max(eye[1] - there.high, 0);
                const distance = @sqrt(flat * flat + below * below);
                if (distance > reach) continue;
                const tallest = @max(@abs(rule.scale[1]), 0) * (1 + @abs(rule.scale_jitter)) + @abs(rule.scale[0]) + @abs(rule.scale[2]);
                const box = culling.Box{
                    .min = .{ x0 - tallest, there.low - tallest, z0 - tallest },
                    .max = .{ x0 + scatter.cell_size + tallest, there.high + tallest, z0 + scatter.cell_size + tallest },
                };
                if (self.visibilityOf(box, model, casts) == .culled) continue;
                var kept = scatter.keptAt(there.placed.len, distance, reach);
                if (cache.drawn + kept > most_drawn) {
                    if (!cache.warned) log.warn("a terrain's growth asks to draw more than {d} things at once; the rest are left out (a smaller density or draw_distance draws them all)", .{most_drawn});
                    cache.warned = true;
                    kept = most_drawn -| cache.drawn;
                }
                if (kept == 0) continue;
                cache.drawn += kept;
                try self.instances.ensureUnusedCapacity(self.allocator, kept);
                if (self.velocity_frame) try self.instance_previous.ensureUnusedCapacity(self.allocator, kept);
                for (there.placed[0..kept]) |place| {
                    const local = Mat{
                        math.vec4(place.axis_x[0], place.axis_x[1], place.axis_x[2], 0),
                        math.vec4(place.axis_y[0], place.axis_y[1], place.axis_y[2], 0),
                        math.vec4(place.axis_z[0], place.axis_z[1], place.axis_z[2], 0),
                        math.vec4(place.position[0] + place.axis_y[0] * lift, place.position[1] + place.axis_y[1] * lift, place.position[2] + place.axis_y[2] * lift, 1),
                    };
                    const matrix = math.mul(local, model);
                    self.instances.appendAssumeCapacity(InstanceData.fromMatrixWithFlags(matrix, material.params, flags));
                    if (self.velocity_frame) self.instance_previous.appendAssumeCapacity(velocity_pass_mod.PreviousModel.of(matrix));
                }
            }
        }
        const made: u32 = @intCast(self.instances.items.len - start);
        if (made == 0) continue;
        try self.draws.append(self.allocator, .{
            .vertex_buffer = mesh.vertex_buffer,
            .vertex_count = mesh.vertex_count,
            .index_buffer = mesh.index_buffer,
            .index_count = mesh.index_count,
            .instance_buffer = self.instance_buffer,
            .instance_offset = @intCast(start),
            .instance_count = made,
            .material_bind_group = self.assets.materialGroup(material.maps, material.filter),
            .roughness_map = material.maps.metallic_roughness != null,
            .cast_shadows = casts,
            .alpha_cutoff = material.params.alpha_cutoff,
            .translucent = false,
            .double_sided = material.double_sided or primitive == .plane,
            .toon = material.params.style > 0,
            .holes = material.params.alpha_cutoff > 0,
            .skin_vertex_buffer = null,
            .joint_offset = 0,
            .scene_bind_group = self.draw_scene_group,
        });
    }
}

fn cellIndex(metres: f32, across: u32) u32 {
    if (!(metres > 0)) return 0;
    const index = @floor(metres / scatter.cell_size);
    return @intFromFloat(@min(index, @as(f32, @floatFromInt(across - 1))));
}

/// Metres across the ground from the eye to the nearest point of the cell
/// whose corner is `x0`, `z0`.
fn flatDistance(eye: [3]f32, x0: f32, z0: f32) f32 {
    const dx = @max(x0 - eye[0], 0) + @max(eye[0] - (x0 + scatter.cell_size), 0);
    const dz = @max(z0 - eye[2], 0) + @max(eye[2] - (z0 + scatter.cell_size), 0);
    return @sqrt(dx * dx + dz * dz);
}

fn makeCell(self: *WorldRenderer, cache: *Cache, key: Key, ground: scatter.Ground, rule: *const components.ScatterRule, rule_mask: ?*const ground_rules.Mask, signature: u64) !*Cell {
    cache.drop(self.allocator, key);
    var placed: std.ArrayList(scatter.Placed) = .empty;
    errdefer placed.deinit(self.allocator);
    try scatter.place(self.allocator, ground, rule, rule_mask, key.rule, key.x, key.z, &placed);
    const corner = [2]f32{ @as(f32, @floatFromInt(key.x)) * scatter.cell_size - ground.scale.size * 0.5, @as(f32, @floatFromInt(key.z)) * scatter.cell_size - ground.scale.size * 0.5 };
    for (placed.items) |place| for (corner, [2]f32{ place.position[0], place.position[2] }) |start, at| {
        cache.overhang = @max(cache.overhang, start - at, at - start - scatter.cell_size);
    };
    if (self.chunk_source) |registry| try window_ground.keepRooted(self.allocator, registry, key.entity, ground.scale, &placed);
    const owned = try placed.toOwnedSlice(self.allocator);
    errdefer self.allocator.free(owned);
    var low: f32 = std.math.inf(f32);
    var high: f32 = -std.math.inf(f32);
    for (owned) |place| {
        low = @min(low, place.position[1]);
        high = @max(high, place.position[1]);
    }
    if (owned.len == 0) {
        low = 0;
        high = 0;
    }
    try cache.cells.put(self.allocator, key, .{ .placed = owned, .low = low, .high = high, .signature = signature, .seen = cache.frame });
    cache.held += owned.len;
    return cache.cells.getPtr(key).?;
}
