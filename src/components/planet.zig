//! Planet — a round world generated from a seed (docs/PROCGEN.md): a sphere
//! of `radius` metres, centred on the entity, whose surface, caves and biomes
//! come from a generator graph (`graph`, a `.gen.json` under `assets/`; empty
//! is the engine's earth-like default) scaled to `max_height`. It streams in
//! chunks around the camera at `detail` levels of an octree, each chunk
//! `resolution` cells a side, and everything a person or a script digs, fills
//! or smooths is an ordered log in `edits` — seed + graph + edits IS the world,
//! and the same numbers make the same planet on every machine.
//!
//! The component holds numbers and paths only; the live chunks are the
//! Session's `procgen` side table (`ops/procgen_ops.zig`), drawn by the
//! renderer's chunk pass and, with `collision`, solid in the physics world.
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// Longest project-relative path a graph or edit-log field holds.
pub const max_path_len: usize = 128;

pub const Planet = struct {
    /// The nominal radius, metres, before the surface is displaced.
    radius: f32 = 200,
    /// Which planet: another seed, another world from the same graph.
    seed: i32 = 1,
    /// Metres the graph's surface value 1 stands for: the highest peak
    /// above (and the deepest valley below) the nominal radius.
    max_height: f32 = 20,
    /// The generator graph, `assets/<name>.gen.json`; empty is the default.
    graph: [max_path_len]u8 = @splat(0),
    graph_len: u8 = 0,
    /// The edit log, `assets/<name>.edits.json`; empty until the first edit
    /// made while stopped names one.
    edits: [max_path_len]u8 = @splat(0),
    edits_len: u8 = 0,
    /// Cells along a chunk's side (8..32).
    resolution: u32 = 16,
    /// Octree levels below the root (0..8): 5 splits a 200 m planet down to
    /// 13 m chunks of 0.8 m cells.
    detail: u32 = 5,
    /// A chunk splits while the camera is closer than this many chunk sizes.
    lod_distance: f32 = 1.5,
    /// Chunks of different levels are drawn as one surface, without a band
    /// where they meet (docs/PROCGEN.md → "Where detail levels meet"). What
    /// is solid, and what a script reads, is the same either way. Off here, for
    /// the scenes that do not say; the doors that make a new one turn it on
    /// (`procgen_ops.startNew`).
    seamless: bool = false,
    /// What a biome the graph names no material for is drawn with — the names
    /// `MeshRenderer.material` takes.
    material: [128]u8 = component_meta.fixedString(128, "ground"),
    material_len: u8 = 6,
    cast_shadows: bool = true,
    receive_shadows: bool = true,
    /// The streamed chunks are static collision in the physics world.
    collision: bool = true,
    /// Structures by rule: a tile set, `assets/<name>.wfc.json`, whose ruins
    /// the seed stands on the surface (docs/PROCGEN.md → "Structures by
    /// rule"); empty places none.
    structures: [max_path_len]u8 = @splat(0),
    structures_len: u8 = 0,

    pub fn getStructures(self: *const Planet) []const u8 {
        return self.structures[0..self.structures_len];
    }

    pub fn setStructures(self: *Planet, path: []const u8) void {
        setFixed(&self.structures, &self.structures_len, path);
    }

    pub fn getGraph(self: *const Planet) []const u8 {
        return self.graph[0..self.graph_len];
    }

    pub fn setGraph(self: *Planet, path: []const u8) void {
        setFixed(&self.graph, &self.graph_len, path);
    }

    pub fn getEdits(self: *const Planet) []const u8 {
        return self.edits[0..self.edits_len];
    }

    pub fn setEdits(self: *Planet, path: []const u8) void {
        setFixed(&self.edits, &self.edits_len, path);
    }

    pub fn getMaterial(self: *const Planet) []const u8 {
        return self.material[0..self.material_len];
    }

    pub fn setMaterial(self: *Planet, name: []const u8) void {
        setFixed(&self.material, &self.material_len, name);
    }
};

/// Copy `text` into a fixed buffer (truncated to fit), NUL-terminated.
pub fn setFixed(buffer: []u8, len: *u8, text: []const u8) void {
    const copy_len = @min(text.len, buffer.len - 1);
    @memcpy(buffer[0..copy_len], text[0..copy_len]);
    buffer[copy_len] = 0;
    len.* = @intCast(copy_len);
}

pub const fields = [_]FieldDescriptor{
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = 1.0, .max = 100000.0, .speed = 1.0, .tooltip = "The nominal radius in metres, before the surface is displaced." },
    .{ .name = "seed", .display_name = "Seed", .field_type = .int, .tooltip = "Which planet: another seed, another world from the same graph." },
    .{ .name = "max_height", .display_name = "Max Height", .field_type = .float, .min = 0.0, .max = 10000.0, .speed = 0.5, .tooltip = "Metres the graph's surface value 1 stands for: the highest peak above the nominal radius." },
    .{ .name = "graph", .display_name = "Graph", .field_type = .string, .len_field = "graph_len", .tooltip = "The generator graph file, assets/<name>.gen.json; empty is the engine's earth-like default." },
    .{ .name = "edits", .display_name = "Edits", .field_type = .string, .len_field = "edits_len", .tooltip = "The edit log file, assets/<name>.edits.json: every dig, fill and smooth, replayed on load." },
    .{ .name = "resolution", .display_name = "Resolution", .field_type = .int, .min = 8.0, .max = 32.0, .tooltip = "Cells along a chunk's side (8..32)." },
    .{ .name = "detail", .display_name = "Detail", .field_type = .int, .min = 0.0, .max = 8.0, .tooltip = "Octree levels below the root (0..8); each halves the finest chunk." },
    .{ .name = "lod_distance", .display_name = "LOD Distance", .field_type = .float, .min = 0.5, .max = 8.0, .speed = 0.1, .tooltip = "A chunk splits while the camera is closer than this many chunk sizes." },
    .{ .name = "seamless", .display_name = "Seamless", .field_type = .bool, .omit_default = true, .presentation = true, .since = "1.1.0", .tooltip = "Join chunks of different detail into one surface, with no band where they meet." },
    .{ .name = "material", .display_name = "Material", .field_type = .string, .len_field = "material_len", .tooltip = "What a biome the graph names no material for is drawn with, as for a MeshRenderer." },
    .{ .name = "cast_shadows", .display_name = "Cast Shadows", .field_type = .bool, .tooltip = "Whether the terrain casts shadows." },
    .{ .name = "receive_shadows", .display_name = "Receive Shadows", .field_type = .bool, .tooltip = "Whether other objects' shadows fall on it." },
    .{ .name = "collision", .display_name = "Collision", .field_type = .bool, .tooltip = "The streamed chunks are static collision in the physics world (3D)." },
    .{ .name = "structures", .display_name = "Structures", .field_type = .string, .len_field = "structures_len", .tooltip = "A tile set, assets/<name>.wfc.json: ruins placed by rule from the seed. Empty places none." },
};

pub const meta = component_meta.describe(Planet, .{
    .name = "Planet",
    .category = "Rendering",
    .description = "A round world generated from a seed and a generator graph, streamed in chunks around the camera; digs, fills and smooths are an edit log saved with the project.",
}, &fields);
