//! **The ground of a volume set into a height map, drawn** (docs/PROCGEN.md → "A
//! volume set into a height map"). Where nobody dug, a chunk is the map's ground
//! and is drawn with what the tiles beside it are drawn with. Where somebody did,
//! it is the volume's rock, read along all three axes (`shaders/height_ground.wgsl`,
//! `ground_rock`), and a triangle between the two goes from one into the other.
//!
//! - **One ground a terrain.** The rock of its volumes takes the slots its rows
//!   leave free, or that of the row with the same material, so the walls of a cave
//!   and the cliffs over it are the same rock.
//! - **A terrain with one material** is drawn as it always was, and its volumes'
//!   untouched ground the same way. It gets a ground for the rest of them alone.
const std = @import("std");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const height_ground = @import("height_ground.zig");
const planet = @import("../procgen/planet.zig");
const terrain_window = @import("../procgen/terrain_window.zig");
const world_materials = @import("world_materials.zig");
const world_renderer = @import("world_renderer.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;

const ResolvedMaterial = world_materials.ResolvedMaterial;
const WorldRenderer = world_renderer.WorldRenderer;

/// What stands in the parts of a chunk that nobody dug.
pub const map_biome = terrain_window.map_biome;

/// The rock of a terrain's volumes and the slot of its ground each has.
pub const Rocks = struct {
    /// Slices of the graphs' and the volumes' own, good for this frame.
    names: [height_ground.slots][]const u8 = undefined,
    slots: [height_ground.slots]u4 = undefined,
    count: usize = 0,
    /// The slots used once they are in.
    used: usize = 0,

    /// What the volumes set into `terrain` are made of, for the slots `rows` rows
    /// leave.
    pub fn of(registry: *const planet.Registry, terrain: Entity, rows: []const components.GroundMaterial) Rocks {
        var self = Rocks{ .used = 1 + rows.len };
        var last: ?Entity = null;
        // Lowest entity first, so that a slot stays whose it is from one frame to
        // the next.
        while (after(registry, terrain, last)) |instance| {
            last = instance.entity;
            for (0..@max(instance.graph.material_count, 1)) |biome| self.add(instance.materialFor(@intCast(biome)), rows);
        }
        return self;
    }

    fn after(registry: *const planet.Registry, terrain: Entity, last: ?Entity) ?*planet.Instance {
        var found: ?*planet.Instance = null;
        var instances = registry.iterator();
        while (instances.next()) |entry| {
            const instance = entry.*;
            if (instance.window == null or instance.terrain != terrain) continue;
            if (last) |entity| if (instance.entity <= entity) continue;
            if (found) |known| if (known.entity <= instance.entity) continue;
            found = instance;
        }
        return found;
    }

    fn add(self: *Rocks, name: []const u8, rows: []const components.GroundMaterial) void {
        if (self.slotOf(name) != null or self.count == self.names.len) return;
        const slot = for (rows, 1..) |*row, slot| {
            if (std.mem.eql(u8, row.getMaterial(), name)) break slot;
        } else if (self.used < height_ground.slots) fresh: {
            self.used += 1;
            break :fresh self.used - 1;
        } else for (0..rows.len) |back| {
            // No room: the last row that a wall is painted with.
            const slot = rows.len - back;
            if (rows[slot - 1].slope_max >= 90) break slot;
        } else 0;
        self.names[self.count] = name;
        self.slots[self.count] = @intCast(slot);
        self.count += 1;
    }

    pub fn slotOf(self: *const Rocks, name: []const u8) ?u4 {
        for (self.names[0..self.count], self.slots[0..self.count]) |known, slot| if (std.mem.eql(u8, known, name)) return slot;
        return null;
    }
};

/// What the volumes of one terrain are drawn with this frame.
pub const Look = struct {
    /// What the terrain's tiles are drawn with.
    own: ResolvedMaterial,
    ground: *const height_ground.Ground,
    rocks: Rocks,

    /// What a part of a chunk is drawn with: `material` is the volume's name for
    /// it, or null for the ground nobody dug.
    pub fn materialOf(self: *const Look, material: ?[]const u8) ResolvedMaterial {
        const slot = self.rocks.slotOf(material orelse return self.own) orelse return self.own;
        if (slot == 0) return self.own;
        // Flat colour, a toon's shading, how opaque it is: rock has all that from
        // the ground around it. What the ground wears over its picture it has not.
        var rock = self.own;
        rock.ground = self.ground;
        rock.custom = null;
        rock.layers = .{};
        rock.surface = .{};
        rock.params.uv_scale = .{ 1, 1 };
        rock.params.uv_offset = .{ 0, 0 };
        rock.params.second_uv = slot;
        return rock;
    }
};

/// The looks of the terrains drawn this frame, by entity.
pub const Looks = std.AutoHashMapUnmanaged(Entity, Look);

/// Metres from the map's own surface that a vertex still tells apart
/// (`GROUND_DUG_REACH` in `shaders/height_ground.wgsl`).
const dug_reach: f32 = 4;

/// A copy of a chunk's vertices that lie where they do on the map's pictures. The
/// caller's. One that was dug is off its place by two numbers, which the shader
/// has back since it knows the place:
///
/// - in u, how far the map's own ground is from it, two pictures for `dug_reach`
///   metres. So the edge of the turf runs at one depth around a hole, not from cell
///   to cell;
/// - in v, how much more the map's own ground faces up than it does. So the turf at
///   that edge is what grew there, not what grows on a slope as steep as the edge.
pub fn verticesOf(allocator: std.mem.Allocator, window: *const terrain_window.Window, mesh: *const planet.ChunkMesh) error{OutOfMemory}![]Vertex {
    const out = try allocator.dupe(Vertex, mesh.vertices);
    for (out, mesh.biomes) |*vertex, biome| {
        const at = window.uvOf(vertex.px, vertex.pz);
        vertex.u = at[0];
        vertex.v = at[1];
        if (biome == map_biome) continue;
        const up = window.normalAt(vertex.px, vertex.pz)[1];
        const away = @abs(window.heightAt(vertex.px, vertex.pz) - vertex.py) * up;
        // A roof is rock however little is over it. Its rim is not one yet.
        const roof = dug_reach * std.math.clamp((-0.4 - vertex.ny) / 0.4, 0, 1);
        vertex.u += 2 * @min(@max(away, roof) / dug_reach, 1);
        vertex.v += up - vertex.ny;
    }
    return out;
}
