//! TerrainVolume — a flat, bounded, diggable ground generated from a seed
//! (docs/PROCGEN.md): a box `size` metres across, centred on the entity, solid
//! from the graph's surface (over its ground plane, y = 0, scaled to
//! `max_height`) down to the box's floor, with caves and biomes from the same
//! generator graph a `Planet` uses. Where `Terrain` is one mesh of hills that
//! nothing can dig, this streams in chunks and takes the edit log — the level
//! for a game that is not round.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const planet_mod = @import("planet.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

pub const TerrainVolume = struct {
    /// The box, metres (x, y, z); the ground plane is at half its height.
    /// Two-digit lanes: a three-digit one is clipped in the narrowest drawer.
    size: math.Vec = .{ 96, 32, 96, 0 },
    /// Which terrain: another seed, another ground from the same graph.
    seed: i32 = 1,
    /// Metres the graph's surface value 1 stands for.
    max_height: f32 = 8,
    /// The generator graph, `assets/<name>.gen.json`; empty is the default.
    graph: [planet_mod.max_path_len]u8 = @splat(0),
    graph_len: u8 = 0,
    /// The edit log, `assets/<name>.edits.json`.
    edits: [planet_mod.max_path_len]u8 = @splat(0),
    edits_len: u8 = 0,
    /// Cells along a chunk's side (8..32).
    resolution: u32 = 16,
    /// Octree levels below the root (0..8).
    detail: u32 = 4,
    /// A chunk splits while the camera is closer than this many chunk sizes.
    lod_distance: f32 = 1.5,
    /// Chunks of different levels are drawn as one surface, without a band
    /// where they meet (docs/PROCGEN.md → "Where detail levels meet"). What
    /// is solid, and what a script reads, is the same either way. Off here, for
    /// the scenes that do not say; the doors that make a new one turn it on
    /// (`procgen_ops.startNew`).
    seamless: bool = false,
    /// Set into the landscape: the height map under it is left open there, and
    /// the volume's ground in its place is the map's own until it is dug, filled
    /// or carved (docs/PROCGEN.md → "A volume set into a height map").
    cuts_terrain: bool = false,
    /// What a biome the graph names no material for is drawn with.
    material: [128]u8 = component_meta.fixedString(128, "ground"),
    material_len: u8 = 6,
    cast_shadows: bool = true,
    receive_shadows: bool = true,
    /// The streamed chunks are static collision in the physics world.
    collision: bool = true,
    /// Structures by rule: a tile set, `assets/<name>.wfc.json`; empty
    /// places none.
    structures: [planet_mod.max_path_len]u8 = @splat(0),
    structures_len: u8 = 0,

    pub fn getStructures(self: *const TerrainVolume) []const u8 {
        return self.structures[0..self.structures_len];
    }

    pub fn setStructures(self: *TerrainVolume, path: []const u8) void {
        planet_mod.setFixed(&self.structures, &self.structures_len, path);
    }

    pub fn getGraph(self: *const TerrainVolume) []const u8 {
        return self.graph[0..self.graph_len];
    }

    pub fn setGraph(self: *TerrainVolume, path: []const u8) void {
        planet_mod.setFixed(&self.graph, &self.graph_len, path);
    }

    pub fn getEdits(self: *const TerrainVolume) []const u8 {
        return self.edits[0..self.edits_len];
    }

    pub fn setEdits(self: *TerrainVolume, path: []const u8) void {
        planet_mod.setFixed(&self.edits, &self.edits_len, path);
    }

    pub fn getMaterial(self: *const TerrainVolume) []const u8 {
        return self.material[0..self.material_len];
    }

    pub fn setMaterial(self: *TerrainVolume, name: []const u8) void {
        planet_mod.setFixed(&self.material, &self.material_len, name);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .speed = 1.0, .tooltip = "The box in metres (x, y, z), centred on the entity; the ground is at half its height." },
    .{ .name = "seed", .display_name = "Seed", .field_type = .int, .tooltip = "Which terrain: another seed, another ground from the same graph." },
    .{ .name = "max_height", .display_name = "Max Height", .field_type = .float, .min = 0.0, .max = 10000.0, .speed = 0.5, .tooltip = "Metres the graph's surface value 1 stands for: the highest hill above the ground plane." },
    .{ .name = "graph", .display_name = "Graph", .field_type = .string, .len_field = "graph_len", .tooltip = "The generator graph file, assets/<name>.gen.json; empty is the engine's default." },
    .{ .name = "edits", .display_name = "Edits", .field_type = .string, .len_field = "edits_len", .tooltip = "The edit log file, assets/<name>.edits.json: every dig, fill and smooth, replayed on load." },
    .{ .name = "resolution", .display_name = "Resolution", .field_type = .int, .min = 8.0, .max = 32.0, .tooltip = "Cells along a chunk's side (8..32)." },
    .{ .name = "detail", .display_name = "Detail", .field_type = .int, .min = 0.0, .max = 8.0, .tooltip = "Octree levels below the root (0..8); each halves the finest chunk." },
    .{ .name = "lod_distance", .display_name = "LOD Distance", .field_type = .float, .min = 0.5, .max = 8.0, .speed = 0.1, .tooltip = "A chunk splits while the camera is closer than this many chunk sizes." },
    .{ .name = "seamless", .display_name = "Seamless", .field_type = .bool, .omit_default = true, .presentation = true, .since = "1.1.0", .tooltip = "Join chunks of different detail into one surface, with no band where they meet." },
    .{ .name = "cuts_terrain", .display_name = "Cuts Terrain", .field_type = .bool, .omit_default = true, .since = "1.1.0", .tooltip = "Set into the height-mapped Terrain under it, for a cave or a hole in a landscape: the ground stays the map's until you dig, fill or carve it." },
    .{ .name = "material", .display_name = "Material", .field_type = .string, .len_field = "material_len", .tooltip = "What a biome the graph names no material for is drawn with, as for a MeshRenderer." },
    .{ .name = "cast_shadows", .display_name = "Cast Shadows", .field_type = .bool, .tooltip = "Whether the ground casts shadows." },
    .{ .name = "receive_shadows", .display_name = "Receive Shadows", .field_type = .bool, .tooltip = "Whether other objects' shadows fall on it." },
    .{ .name = "collision", .display_name = "Collision", .field_type = .bool, .tooltip = "The streamed chunks are static collision in the physics world (3D)." },
    .{ .name = "structures", .display_name = "Structures", .field_type = .string, .len_field = "structures_len", .tooltip = "A tile set, assets/<name>.wfc.json: ruins placed by rule from the seed. Empty places none." },
};

pub const meta = component_meta.describe(TerrainVolume, .{
    .name = "TerrainVolume",
    .category = "Rendering",
    .description = "A flat box of ground to dig holes, tunnels and caves in, from a seed and a graph; `cuts_terrain` sets it into a height-mapped Terrain.",
}, &fields);
