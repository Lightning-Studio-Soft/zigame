//! **What is in a picture and is no model** (docs/TESTING.md → "Why is it
//! slow?"): the ground of a planet or a terrain, water, cloth, crowds, and
//! what stands there without an entity of its own. The frame report has a row
//! for each, so that a cube on a planet is not told to be what the picture
//! takes long for.
//!
//! Read from the draws of the frame that was just made: whose a draw is, its
//! vertex buffer says.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const crowd_mod = @import("../crowd/crowd.zig");
const cloth_mod = @import("../cloth/cloth.zig");
const report = @import("../harness/frame_report.zig");
const culling = @import("culling.zig");
const forward = @import("forward_pipeline.zig");
const frame_costs = @import("frame_costs.zig");

const Walk = frame_costs.Walk;

/// Fewer than this, or than a fiftieth of the picture's, and what has no
/// entity is not worth a row: a stand-in for a model that is being read.
const fewest_scattered = 500;
const least_scattered_share = 50;

/// The pieces of all effects together: they belong to no entity.
const thrown_name = "what effects throw";

const Whose = struct { sort: report.Sort, entity: Entity };

/// Where a buffer belongs, and the box of what is in it, in its entity's own
/// space.
const Owner = struct { whose: Whose, box: ?culling.Box = null };

const Drawn = struct {
    triangles: u64 = 0,
    casting: u64 = 0,
    /// There is depth in its surface, and something wears it.
    deep: bool = false,
    worn: bool = false,
    /// Around all of it, in the world.
    box: ?culling.Box = null,
};

/// What of one name is drawn: "Flag 1" to "Flag 40" are one row.
const Row = struct {
    drawn: report.Drawn,
    /// The first one's whole name, which it keeps while it is the only one.
    name: []const u8,
    casting: u64 = 0,
    members: std.ArrayList(u32) = .empty,
};

pub const Found = struct {
    drawn: []const report.Drawn = &.{},
    /// Who of them throws the largest shadow, and with how many triangles.
    caster: ?report.Named = null,
    casting: u64 = 0,
};

/// `of_models`: the triangles of the picture's models. Everything in the
/// answer is the walk's arena's.
pub fn collect(walk: *const Walk, of_models: u64) !Found {
    const arena = walk.arena;
    const self = walk.self;
    const owners = try ownersOf(walk);
    var found: std.AutoArrayHashMapUnmanaged(Whose, Drawn) = .empty;
    var unowned: u64 = 0;
    var all: u64 = 0;
    var pieces: Drawn = .{};
    const thrown = &self.effect_draw.thrown;
    const copies = &self.height_scatter.models;
    for (self.draws.items, 0..) |*draw, index| {
        const triangles = trianglesOf(draw);
        if (!draw.shadow_only) all += triangles;
        if (draw.instance_buffer == self.instance_buffer and draw.instance_offset >= thrown.first and draw.instance_offset < thrown.end) {
            pieces.triangles += triangles;
            pieces.casting += triangles;
            continue;
        }
        const owner: Owner = if (draw.indirect) |indirect|
            .{ .whose = .{ .sort = .crowd, .entity = crowdOf(walk, indirect) orelse continue } }
        else if (copies.ownerOf(index)) |scatter|
            .{ .whose = .{ .sort = .copies, .entity = scatter } }
        else
            owners.get(@intFromPtr(draw.vertex_buffer)) orelse {
                if (!draw.shadow_only) unowned += triangles;
                continue;
            };
        const slot = try found.getOrPutValue(arena, owner.whose, .{});
        const drawn = slot.value_ptr;
        // A crowd's shadows are drawn from lists of their own.
        if (draw.cast_shadows and !draw.lets_light and draw.indirect == null) drawn.casting += triangles;
        if (draw.shadow_only) continue;
        drawn.triangles += triangles;
        // A ground of several materials has neither (`gpu/height_ground.zig`).
        if (draw.ground == null) {
            drawn.deep = drawn.deep or draw.surface.contains(.depth);
            drawn.worn = drawn.worn or draw.surface.contains(.wear);
        }
        const box = culling.transformBox(owner.box orelse continue, self.world_matrices.worldOf(owner.whose.entity));
        drawn.box = if (drawn.box) |sofar| frame_costs.joined(sofar, box) else box;
    }

    var rows: std.StringArrayHashMapUnmanaged(Row) = .empty;
    for (found.keys(), found.values()) |whose, *drawn| {
        const name = try arena.dupe(u8, walk.world.getName(whose.entity) orelse nameless(whose.sort));
        const stem = report.stemOf(name);
        const slot = try rows.getOrPut(arena, try std.fmt.allocPrint(arena, "{t} {s}", .{ whose.sort, stem }));
        const file = fileOf(walk, whose);
        if (!slot.found_existing) slot.value_ptr.* = .{ .name = name, .drawn = .{
            .who = .{ .entity = whose.entity, .name = stem, .copies = 0 },
            .sort = whose.sort,
            .material = try arena.dupe(u8, file orelse ""),
            .of_file = file != null,
            .ms = 0,
        } };
        const row = slot.value_ptr;
        row.drawn.of_file = row.drawn.of_file and file != null;
        row.drawn.deep = row.drawn.deep or drawn.deep;
        row.drawn.worn = row.drawn.worn or drawn.worn;
        try row.members.append(arena, whose.entity);
        row.casting += drawn.casting;
        row.drawn.who.copies += 1;
        row.drawn.triangles += drawn.triangles;
        row.drawn.pixels += pixelsOf(walk, whose, drawn);
    }
    var out: std.ArrayList(report.Drawn) = .empty;
    var most = Found{};
    for (rows.values()) |*row| {
        if (row.drawn.who.copies == 1) row.drawn.who.name = row.name;
        // It stays in every picture, and can be drawn without those.
        if (row.drawn.deep or row.drawn.worn) row.drawn.members = row.members.items;
        // The ground covers a pixel once, however many hills are behind.
        row.drawn.pixels = @min(row.drawn.pixels, wholePicture(walk));
        if (row.drawn.triangles != 0) try out.append(arena, row.drawn);
        if (row.casting <= most.casting) continue;
        most.casting = row.casting;
        most.caster = row.drawn.who;
    }
    const clear = @min(thrown.clear_triangles, unowned);
    pieces.triangles += clear;
    if (worthRow(pieces.triangles, all)) try out.append(arena, .{
        .who = .{ .name = thrown_name },
        .sort = .thrown,
        .triangles = pieces.triangles,
        .ms = 0,
    });
    if (pieces.casting > most.casting) {
        most.casting = pieces.casting;
        most.caster = .{ .name = thrown_name };
    }
    const scattered = unowned - clear -| of_models;
    if (worthRow(scattered, all)) try out.append(arena, .{
        .who = try growsOn(walk),
        .sort = .scattered,
        .triangles = scattered,
        .ms = 0,
    });
    most.drawn = out.items;
    return most;
}

/// Whether so many triangles without an entity, of `all`, are told.
fn worthRow(triangles: u64, all: u64) bool {
    return triangles >= fewest_scattered and triangles * least_scattered_share >= all;
}

fn ownersOf(walk: *const Walk) !std.AutoHashMapUnmanaged(usize, Owner) {
    const self = walk.self;
    var owners: std.AutoHashMapUnmanaged(usize, Owner) = .empty;
    var chunks = self.chunk_buffers.iterator();
    while (chunks.next()) |chunk| try owners.put(walk.arena, addressOf(&chunk.value_ptr.buffer), .{
        .whose = .{ .sort = .planet, .entity = chunk.key_ptr.entity },
        .box = chunk.value_ptr.bounds,
    });
    var terrains = self.terrain_meshes.iterator();
    while (terrains.next()) |terrain| try owners.put(walk.arena, addressOf(&terrain.value_ptr.buffer), .{
        .whose = .{ .sort = .terrain, .entity = terrain.key_ptr.* },
        .box = terrain.value_ptr.bounds,
    });
    for (self.height_terrains.tiles.items) |*tile| {
        const terrain = walk.world.getComponent(tile.owner.entity, components.Terrain) orelse continue;
        const half = terrain.size * 0.5;
        try owners.put(walk.arena, @intFromPtr(tile.vertices), .{
            .whose = .{ .sort = .terrain, .entity = tile.owner.entity },
            .box = .{ .min = .{ -half, 0, -half }, .max = .{ half, terrain.height, half } },
        });
    }
    var waters = self.water_meshes.iterator();
    while (waters.next()) |water| try owners.put(walk.arena, addressOf(&water.value_ptr.buffer), .{
        .whose = .{ .sort = .water, .entity = water.key_ptr.* },
        .box = water.value_ptr.bounds,
    });
    var cloths = self.cloth_meshes.iterator();
    while (cloths.next()) |cloth| try owners.put(walk.arena, addressOf(&cloth.value_ptr.buffer), .{
        .whose = .{ .sort = .cloth, .entity = cloth.key_ptr.* },
    });
    return owners;
}

/// The material file a ground wears, when its look is in there.
fn fileOf(walk: *const Walk, whose: Whose) ?[]const u8 {
    if (whose.sort != .terrain or walk.world.getComponent(whose.entity, components.MaterialComponent) != null) return null;
    const terrain = walk.world.getComponent(whose.entity, components.Terrain) orelse return null;
    return if (walk.self.materialFileFor(terrain.getMaterial()) != null) terrain.getMaterial() else null;
}

fn addressOf(mesh: *const forward.MeshBuffer) usize {
    return @intFromPtr(mesh.vertex_buffer);
}

fn trianglesOf(draw: *const forward.DrawCommand) u64 {
    const corners: u64 = if (draw.index_buffer != null) draw.index_count else draw.vertex_count;
    // A crowd's are counted on the graphics card, and none is none.
    const copies = if (draw.indirect == null) @max(draw.instance_count, 1) else draw.instance_count;
    return corners / 3 * copies;
}

/// Whose units a draw of the graphics card's own is.
fn crowdOf(walk: *const Walk, indirect: *const forward.IndirectDraw) ?Entity {
    var crowds = walk.self.crowd_draw.states.iterator();
    while (crowds.next()) |crowd| {
        const state = crowd.value_ptr.*;
        if (indirect == &state.mesh_draw or indirect == &state.lod_draw or indirect == &state.impostor_draw) return crowd.key_ptr.*;
    }
    return null;
}

/// How much of the picture it may cover.
fn pixelsOf(walk: *const Walk, whose: Whose, drawn: *const Drawn) u64 {
    const area: f32 = switch (whose.sort) {
        .crowd => crowdArea(walk, whose.entity),
        // Its box is the simulation's, in the world already.
        .cloth => if (walk.world.getComponent(whose.entity, cloth_mod.Handle)) |handle| frame_costs.roomOf(walk, .{ .min = handle.instance.sim.bounds.min, .max = handle.instance.sim.bounds.max }).area_px else 0,
        else => if (drawn.box) |box| frame_costs.roomOf(walk, box).area_px else 0,
    };
    return if (std.math.isFinite(area)) @trunc(@max(area, 0)) else 0;
}

fn wholePicture(walk: *const Walk) u64 {
    return @trunc(walk.width * walk.height * walk.fineness);
}

/// The units in view, each as large as it stands there.
fn crowdArea(walk: *const Walk, entity: Entity) f32 {
    const settings = walk.world.getComponent(entity, components.Crowd) orelse return 0;
    const handle = walk.world.getComponent(entity, crowd_mod.Handle) orelse return 0;
    // Where the picture has them; without the memory for it, where the rows do.
    var heights: std.ArrayList(f32) = .empty;
    const units = handle.instance.sim.drawnUnits(walk.arena, &heights) catch handle.instance.sim.units;
    const tall = @max(settings.unit_height, 0.01);
    const wide = @max(settings.radius, 0.01) * 2;
    // Pixels of a metre, a metre from the eye.
    const metre = @abs(walk.projection[1][1]) * walk.height * 0.5;
    var area: f32 = 0;
    for (0..units.count) |index| {
        if (!units.isAlive(@intCast(index))) continue;
        const clip: [4]f32 = zm.mul(math.vec4(units.x[index], units.y[index] + tall * 0.5, units.z[index], 1), walk.view_proj);
        if (clip[3] <= 0.0001 or @abs(clip[0]) > clip[3] or @abs(clip[1]) > clip[3]) continue;
        const scale = metre / clip[3];
        area += @min(tall * scale, walk.height) * @min(wide * scale, walk.width);
    }
    return area * walk.fineness * @as(f32, @floatFromInt(settings.followers + 1));
}

/// Things without an entity are what grows on a ground, most of the time.
fn growsOn(walk: *const Walk) !report.Named {
    const world = walk.world;
    const ground = for ([2][]const Entity{ world.entitiesWith(components.TerrainScatter), world.entitiesWith(components.Planet) }) |entities| {
        if (entities.len != 0) break entities[0];
    } else return .{ .name = "what has no entity of its own" };
    return .{ .entity = ground, .name = try std.fmt.allocPrint(walk.arena, "what grows on {s}", .{world.getName(ground) orelse "the ground"}) };
}

fn nameless(sort: report.Sort) []const u8 {
    return switch (sort) {
        .planet => "a planet without a name",
        .terrain => "a terrain without a name",
        .water => "water without a name",
        .cloth => "a cloth without a name",
        .crowd => "a crowd without a name",
        .copies => "a ModelScatter without a name",
        .model, .scattered, .thrown => "",
    };
}

test {
    _ = @import("frame_others_tests.zig");
}
