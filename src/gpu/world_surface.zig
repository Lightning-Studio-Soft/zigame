//! **What a `Material` asks of its surface beyond its maps**, resolved for a
//! draw: depth from a height map, detail up close, maps that do not repeat for
//! the eye far off, and a layout in metres where the mesh has none; and what a
//! `SurfaceWear` puts on it (docs/RENDERING.md → "Depth in a surface", "Close
//! and far", "Wear"). Split out of `world_materials.zig`; the pipelines are
//! `surface_pipeline.zig`'s.
//!
//! A toon surface, one with a layer (a clear coat, glass) and one with a shader
//! of the game's own are drawn by other shaders, which have none of this.
const std = @import("std");
const components = @import("../components/mod.zig");
const Entity = @import("../ecs/world.zig").Entity;
const World = @import("../ecs/world.zig").World;
const forward = @import("forward_pipeline.zig");
const math = @import("../math/vec.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const texture_mod = @import("../assets/texture.zig");
const gpu_types = @import("gpu_types.zig");
const adapter_class = @import("adapter_class.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const texture_need = @import("../assets/texture_need.zig");
const world_camera = @import("world_camera.zig");
const world_materials = @import("world_materials.zig");
const world_renderer = @import("world_renderer.zig");

const Material = components.MaterialComponent;
const PartSet = surface_pipeline.PartSet;
const ResolvedMaterial = world_materials.ResolvedMaterial;
const SurfaceParams = surface_pipeline.SurfaceParams;
const SurfaceWear = components.SurfaceWear;
const WearParams = surface_pipeline.WearParams;
const WorldRenderer = world_renderer.WorldRenderer;
const finite = world_camera.finite;

/// The deepest a surface goes, in metres.
pub const deepest = 10;

/// A repeat of the maps smaller than this in the picture, of its height, gives
/// way to a larger one: `surface_layout.wgsl`'s `WIDEST_REPEAT`.
pub const widest_repeat = 0.2;

/// Patches of a wear's noise after which each of its sizes comes round, and how
/// many such rounds are told apart: `surface_wear.wgsl` counts those by itself.
const noise_round = 500;
const most_rounds = 1 << 22;

/// A surface's own look. Its height map is `MaterialMaps.ramp`, its detail
/// `MaterialMaps.face_shadow`.
pub const Look = struct {
    /// Metres from the mesh down to where the height map is black; 0 is flat.
    depth: f32 = 0,
    /// How dark a height's shadow is.
    shadow: f32 = 1,
    /// How hard the heights bend the normal: 0 where a normal map does.
    bend: f32 = 0,
    /// Draw nothing past the mesh's own layout.
    cut: bool = false,
    /// How often the detail lies in one repeat of the maps, and how hard it
    /// bends the normal: 0 without one.
    detail_scale: f32 = 1,
    detail_strength: f32 = 0,
    /// How many times larger the maps are laid each time a repeat is that many
    /// times smaller in the picture; 0 never.
    far_step: f32 = 0,
    /// Every patch of the maps shifted its own way.
    scattered: bool = false,
    /// What the maps are laid out on.
    mapping: components.MaterialMapping = .mesh,
    /// What lies on all of it.
    wear: ?*const SurfaceWear = null,
    /// The picture somebody painted that in; null is everywhere.
    mask: ?*const texture_mod.Texture = null,
    /// There are heights, only for where it gathers.
    hollows: bool = false,
    /// log2 of the longer side of the file that is read from, whichever of its
    /// levels are in memory; 0 without one.
    side_log: f32 = 0,

    pub fn parts(self: *const Look) PartSet {
        return .init(.{
            .wear = self.wear != null,
            .hollows = self.hollows and self.depth <= 0,
            .depth = self.depth > 0,
            .cut = self.depth > 0 and self.cut and self.mapping == .mesh,
            .detail = self.detail_strength > 0,
            .far = self.far_step > 0,
            .scatter = self.scattered,
            .world = self.mapping != .mesh,
        });
    }

    /// Whether these numbers are others wherever the thing stands.
    pub fn isPlaced(self: *const Look) bool {
        return self.mapping == .object or (if (self.wear) |wear| wear.moves else false);
    }

    /// These numbers for a mesh whose first UV layout covers `uv_bounds`, which
    /// `material` scales and shifts, on something that `frame` places in a world
    /// whose origin has moved to `origin`.
    pub fn params(self: *const Look, uv_bounds: [4]f32, material: *const gpu_types.InstanceData.Material, frame: *const math.Mat, origin: [3]f64) SurfaceParams {
        var bounds = uv_bounds;
        for (0..2) |axis| {
            const one = uv_bounds[axis] * material.uv_scale[axis] + material.uv_offset[axis];
            const two = uv_bounds[axis + 2] * material.uv_scale[axis] + material.uv_offset[axis];
            bounds[axis] = @min(one, two);
            bounds[axis + 2] = @max(one, two);
        }
        const place = switch (self.mapping) {
            .mesh, .world => [3][4]f32{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 } },
            .object => ownMetres(frame),
        };
        const goes_on = self.mapping == .world and !std.meta.eql(origin, @as([3]f64, @splat(0)));
        return .{
            .depth = .{ self.depth, self.shadow, self.bend, if (goes_on) 1 else 0 },
            .bounds = if (self.cut) bounds else @splat(0),
            // `FrameSurfaces.add` says which of the wears it has.
            .range = .{ self.detail_scale, self.detail_strength, self.far_step, 0 },
            .tile = .{ material.uv_scale[0], material.uv_scale[1], material.uv_offset[0], material.uv_offset[1] },
            .place_x = place[0],
            .place_y = place[1],
            .place_z = place[2],
            .away = if (goes_on) repeatsTo(origin, material.uv_scale) else @splat(@splat(0)),
        };
    }

    /// What `mesh` brings for the wear on it.
    pub fn wearMaps(self: *const Look, mesh: *const forward.MeshBuffer) surface_pipeline.WearMaps {
        const wear = self.wear orelse return .{};
        return .{
            .mask = if (self.mask) |mask| mask.view else null,
            .colors = if (self.mask == null and wear.vertex_mask) mesh.color_buffer orelse null else null,
            .rest = if (wear.moves) mesh.rest_positions else null,
            .wet = wear.wetness > 0,
        };
    }
};

/// The first level read of a picture whose `size_log` is log2 of its side, where
/// a mesh laid out plainly reads `level` first, once its maps are laid larger far
/// off (`Look.far_step`): a repeat is `widest_repeat` of the picture high
/// somewhere, and more of it towards its corners.
pub fn farLevel(level: f32, size_log: f32, view: *const texture_need.View) f32 {
    const pixels = widest_repeat * view.high / @max(view.corner * view.corner, 0.01);
    return @min(level, size_log - @log2(@max(pixels, 1)) + view.bias);
}

/// How many repeats of maps that are laid `tile` times a metre it is to `origin`:
/// what u takes along x and along z, and v along y and along z. Each is the sum
/// of four numbers of twelve bits, from the largest down to a hundred thousandth
/// of a repeat, so that `pbr_surface.wgsl` can multiply it by any scale and lose
/// nothing (`turned`).
fn repeatsTo(origin: [3]f64, tile: [2]f32) [4][4]f32 {
    const all = [4]f64{ origin[0] * tile[0], origin[2] * tile[0], origin[1] * tile[1], origin[2] * tile[1] };
    var parts: [4][4]f32 = undefined;
    for (all, 0..) |repeats, lane| {
        var left = @rem(repeats, 0x1p31);
        for (&parts, [_]f64{ 0x1p19, 0x1p7, 0x1p-5, 0x1p-17 }) |*part, unit| {
            const some = @trunc(left / unit) * unit;
            part[lane] = @floatCast(some);
            left -= some;
        }
    }
    return parts;
}

/// The rows that take a point of the world to metres along the axes of what
/// `frame` places, whatever it is scaled by.
fn ownMetres(frame: *const math.Mat) [3][4]f32 {
    var rows: [3][4]f32 = undefined;
    const middle = [3]f32{ frame[3][0], frame[3][1], frame[3][2] };
    for (&rows, 0..) |*row, axis| {
        const from: [4]f32 = frame[axis];
        const long = @sqrt(from[0] * from[0] + from[1] * from[1] + from[2] * from[2]);
        const part = if (long > 1e-12 and std.math.isFinite(long)) 1 / long else 0;
        const way = [3]f32{ from[0] * part, from[1] * part, from[2] * part };
        row.* = .{ way[0], way[1], way[2], -(way[0] * middle[0] + way[1] * middle[1] + way[2] * middle[2]) };
    }
    return rows;
}

/// Give `resolved` what `material` asks for beyond its maps, and the pictures
/// that takes: the heights, or those its normal map's slopes add up to, and the
/// detail.
pub fn resolve(self: *WorldRenderer, material: *const Material, resolved: *ResolvedMaterial) void {
    if (material.isToon() or material.getShader().len > 0) return;
    if (!resolved.layers.numbers.worn().eql(.empty)) return;
    var look = Look{ .scattered = material.tiling == .scattered, .mapping = material.mapping };
    const far = finite(material.far_scale, 0);
    if (far > 1) look.far_step = std.math.clamp(far, 1.5, 16);
    const detail = material.getDetailNormalTexture();
    const strength = std.math.clamp(finite(material.detail_strength, 1), 0, 4);
    if (detail.len > 0 and strength > 0) {
        resolved.maps.face_shadow = self.assets.materialTexture(detail, .detail);
        look.detail_scale = std.math.clamp(finite(material.detail_scale, 8), 0.01, 1000);
        look.detail_strength = strength;
    }
    const depth = std.math.clamp(finite(material.depth, 0), 0, deepest);
    const heights = material.getHeightTexture();
    const normals = material.getNormalTexture();
    if (depth > 0 and heights.len + normals.len > 0) {
        // A picture that is not there yet is white: flat, until it is.
        resolved.maps.ramp = if (heights.len > 0)
            self.assets.materialTexture(heights, .single)
        else
            self.assets.materialTexture(normals, .relief);
        look.depth = depth;
        look.shadow = std.math.clamp(finite(material.depth_shadow, 1), 0, 1);
        look.bend = if (resolved.maps.normal == null) std.math.clamp(finite(material.normal_scale, 1), 0, 2) else 0;
        look.cut = material.depth_cut;
    }
    resolved.surface = look;
}

/// Put what wears the entity being drawn (`WorldRenderer.surface_wear`) on
/// `resolved`, which `overrides` made: over whatever it is made of, but for a
/// shader of the game's own, a layer, and what no light falls on.
pub fn putWear(self: *WorldRenderer, overrides: ?*const Material, resolved: *ResolvedMaterial) void {
    const wear = self.surface_wear orelse return;
    if (resolved.custom != null or resolved.params.unlit or !resolved.layers.numbers.worn().eql(.empty)) return;
    const look = &resolved.surface;
    if (wear.getMaskTexture().len > 0) {
        // Until it is there nobody knows where it lies, so it does not.
        look.mask = self.assets.materialTexture(wear.getMaskTexture(), .numbers) orelse return;
    }
    look.wear = wear;
    if (surface_pipeline.isDrawnFlat(look.parts(), adapter_class.current())) {
        // As with a `depth` of 0.
        const flat = Look{};
        look.depth = flat.depth;
        look.shadow = flat.shadow;
        look.bend = flat.bend;
        look.cut = flat.cut;
        resolved.maps.ramp = null;
    }
    // Heights that are not there are flat: the normal map says nothing of them.
    look.side_log = sideOf(if (look.depth > 0) resolved.maps.ramp else resolved.maps.normal);
    if (look.depth > 0) return;
    const material = overrides orelse return;
    const heights = material.getHeightTexture();
    const normals = material.getNormalTexture();
    if (heights.len + normals.len == 0) return;
    const lie = if (heights.len > 0) self.assets.materialTexture(heights, .single) else self.assets.materialTexture(normals, .relief);
    if (lie == null) return;
    resolved.maps.ramp = lie;
    look.hollows = true;
    look.side_log = sideOf(lie);
}

fn sideOf(map: ?*const texture_mod.Texture) f32 {
    const known = map orelse return 0;
    return @log2(@as(f32, @floatFromInt(@max(known.width, known.height, 1))));
}

/// What wears `entity`: a `SurfaceWear` of its own, or else that of the nearest
/// entity over it that has one and no mesh. One that is 0 throughout keeps a
/// mesh clean.
pub fn wearOf(self: *WorldRenderer, world: *const World, entity: Entity) ?*const SurfaceWear {
    const wear = world.getComponent(entity, SurfaceWear) orelse self.surfaces.sharedWear(self.allocator, world, world.getParent(entity) orelse return null) orelse return null;
    return if (wear.any()) wear else null;
}

/// `putWear` for what is drawn without a `MeshRenderer`: the ground.
pub fn putWearOf(self: *WorldRenderer, world: *const World, entity: Entity, overrides: ?*const Material, resolved: *ResolvedMaterial) void {
    self.surface_wear = wearOf(self, world, entity);
    defer self.surface_wear = null;
    putWear(self, overrides, resolved);
}

fn wearParams(wear: *const SurfaceWear, look: *const Look, material: *const gpu_types.InstanceData.Material, frame: *const math.Mat, origin: [3]f64) WearParams {
    const patches = 1 / std.math.clamp(finite(wear.patch_size, 1.5), 0.01, 1000);
    var place = if (wear.moves) ownMetres(frame) else [3][4]f32{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 } };
    // The way to the world's origin, once that has moved: whole rounds of the
    // noise, and the metres that are left.
    var rounds: [3]f32 = @splat(0);
    if (!wear.moves) for (&place, &rounds, origin) |*row, *round, metres| {
        const whole = @floor(metres * patches / noise_round);
        row[3] = @floatCast(metres - whole * noise_round / patches);
        round.* = @floatCast(@rem(whole, most_rounds));
    };
    var mask: [4]f32 = @splat(0);
    for (0..2) |axis| if (material.uv_scale[axis] != 0) {
        mask[axis] = 1 / material.uv_scale[axis];
        mask[axis + 2] = -material.uv_offset[axis] / material.uv_scale[axis];
    };
    return .{
        .amounts = .{ share(wear.dirt), share(wear.dust), share(wear.moss), share(wear.snow) },
        .more = .{ share(wear.wetness), share(wear.edge_wear), patches, if (look.mask != null) 1 else if (wear.vertex_mask) 2 else 0 },
        .dirt = color(wear.dirt_color, if (wear.moves) 1 else 0),
        .dust = color(wear.dust_color, rounds[0]),
        .moss = color(wear.moss_color, rounds[1]),
        .snow = color(wear.snow_color, rounds[2]),
        .edge = color(wear.edge_color, share(wear.edge_metallic)),
        .place_x = place[0],
        .place_y = place[1],
        .place_z = place[2],
        .mask = mask,
        .maps = .{ look.side_log, 0, 0, 0 },
    };
}

fn share(value: f32) f32 {
    return std.math.clamp(finite(value, 0), 0, 1);
}

fn color(value: math.Vec, last: f32) [4]f32 {
    return .{ @max(finite(value[0], 0), 0), @max(finite(value[1], 0), 0), @max(finite(value[2], 0), 0), last };
}

/// What a surface with parts is drawn with, and what lies on it.
pub const Numbers = struct {
    surface: SurfaceParams,
    wear: ?WearParams,
};

/// This frame's surfaces: entry 0 the plain one, each set of numbers once.
/// Empty until a surface has a part.
pub const FrameSurfaces = struct {
    params: std.ArrayList(SurfaceParams) = .empty,
    lookup: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// What lies on them, each set of numbers once.
    wears: std.ArrayList(WearParams) = .empty,
    wear_lookup: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// What an entity's children wear, so a street under one asks once.
    shared: std.AutoHashMapUnmanaged(Entity, ?*const SurfaceWear) = .empty,
    /// How far the world's origin has moved, in metres (`FloatingOrigin`): what
    /// is laid out in the world stays where it is.
    origin: [3]f64 = @splat(0),

    pub fn deinit(self: *FrameSurfaces, allocator: std.mem.Allocator) void {
        self.params.deinit(allocator);
        self.lookup.deinit(allocator);
        self.wears.deinit(allocator);
        self.wear_lookup.deinit(allocator);
        self.shared.deinit(allocator);
    }

    pub fn begin(self: *FrameSurfaces, world: *const World) void {
        self.origin = if (floating_origin.stateOf(world)) |state| floating_origin.worldOf(state.origin, state.cell, @splat(0)) else @splat(0);
        self.params.clearRetainingCapacity();
        self.lookup.clearRetainingCapacity();
        self.wears.clearRetainingCapacity();
        self.wear_lookup.clearRetainingCapacity();
        self.shared.clearRetainingCapacity();
    }

    /// Begin with what the kept draws name by number: `params` from entry 1 on,
    /// which name `wears` (`gpu/kept_draws.zig`).
    pub fn keep(self: *FrameSurfaces, allocator: std.mem.Allocator, params: []const SurfaceParams, wears: []const WearParams) error{OutOfMemory}!void {
        if (params.len == 0) return;
        std.debug.assert(self.params.items.len == 0 and self.wears.items.len == 0);
        try self.params.ensureTotalCapacity(allocator, params.len + 1);
        self.params.appendAssumeCapacity(std.mem.zeroes(SurfaceParams));
        self.params.appendSliceAssumeCapacity(params);
        try self.wears.appendSlice(allocator, wears);
    }

    /// `look`'s numbers for a mesh whose first UV layout covers `uv_bounds`, on
    /// something that `frame` places.
    pub fn numbersOf(self: *const FrameSurfaces, look: *const Look, uv_bounds: [4]f32, material: *const gpu_types.InstanceData.Material, frame: *const math.Mat) Numbers {
        return .{
            .surface = look.params(uv_bounds, material, frame, self.origin),
            .wear = if (look.wear) |wear| wearParams(wear, look, material, frame, self.origin) else null,
        };
    }

    /// The index of `numbers` among the frame's; 0, the plain surface, with no
    /// memory for one more.
    pub fn add(self: *FrameSurfaces, allocator: std.mem.Allocator, numbers: *const Numbers) u32 {
        var params = numbers.surface;
        if (numbers.wear) |wear| {
            const index = intern(WearParams, allocator, &self.wears, &self.wear_lookup, wear) orelse return 0;
            params.range[3] = @floatFromInt(index);
        }
        if (self.params.items.len == 0) self.params.append(allocator, std.mem.zeroes(SurfaceParams)) catch return 0;
        return intern(SurfaceParams, allocator, &self.params, &self.lookup, params) orelse 0;
    }

    /// The index of `value` in `list`, where it is once; null with no memory.
    fn intern(comptime T: type, allocator: std.mem.Allocator, list: *std.ArrayList(T), lookup: *std.AutoHashMapUnmanaged(u64, u32), value: T) ?u32 {
        const bytes = std.mem.asBytes(&value);
        const digest = std.hash.Wyhash.hash(0x5af7, bytes);
        if (lookup.get(digest)) |index| {
            if (std.mem.eql(u8, std.mem.asBytes(&list.items[index]), bytes)) return index;
        }
        const index: u32 = @intCast(list.items.len);
        list.append(allocator, value) catch return null;
        lookup.put(allocator, digest, index) catch {};
        return index;
    }

    /// What the children of `parent` wear that have nothing of their own.
    fn sharedWear(self: *FrameSurfaces, allocator: std.mem.Allocator, world: *const World, parent: Entity) ?*const SurfaceWear {
        if (self.shared.get(parent)) |known| return known;
        var over: ?Entity = parent;
        const found: ?*const SurfaceWear = while (over) |one| : (over = world.getParent(one)) {
            const wear = world.getComponent(one, SurfaceWear) orelse continue;
            if (world.getComponent(one, components.MeshRenderer) == null) break wear;
        } else null;
        self.shared.put(allocator, parent, found) catch {};
        return found;
    }
};
