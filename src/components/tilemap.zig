//! Tilemap — a grid of sprites cut from one sheet (`tileset`), laid out in the
//! entity's local XY plane (like a `Sprite` with `billboard = false`) and
//! drawn through the same pass (`gpu/sprite_pipeline.zig`,
//! `docs/RENDERING.md` → "Sprites and tilemaps").
//!
//! The grid itself cannot live in a fixed-size component (a real map is
//! thousands of cells; the component budget is bytes, not kilobytes), so
//! `map` names a project-relative text file under `assets/` instead — loaded
//! and hot-reloaded through the asset cache exactly like a texture. See
//! `docs/PROJECT_FORMAT.md` for the file format.
//!
//! `width`/`height` are the map's *declared* size (useful to a script that
//! wants the map's bounds without reading the file); the renderer always
//! draws exactly what `map` parses to, which may differ if the file was
//! hand-edited to a different size.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// How the tileset texture is sampled — see `components.SpriteFilter`
/// (kept as its own type so `Sprite` and `Tilemap` stay independent files).
pub const Filter = enum(u8) {
    /// Smooth magnification.
    linear = 0,
    /// Crisp pixel art at any scale.
    nearest = 1,
    /// Whatever the texture's `<file>.import.json` sidecar says (`linear`
    /// when there is none) — the default, so a pixel-art project sets
    /// `filter: "nearest"` once per file instead of once per entity
    /// (docs/ASSETS.md -> "Import settings").
    auto = 2,
};

/// Which cells of a map are solid — what a `Collider` would be, for a grid.
pub const Solid = enum(u8) {
    /// Nothing: the map is scenery.
    none = 0,
    /// Every cell that holds a tile at all.
    filled = 1,
    /// Every cell whose tile index is between `solid_first` and `solid_last`,
    /// which is how a sheet with walls in one block of it says so.
    range = 2,
};

pub const Tilemap = struct {
    /// A PNG under `assets/`: the sheet every tile index is cut from.
    tileset: [128]u8 = @splat(0),
    tileset_len: u8 = 0,
    /// One tile's size in the sheet, in pixels.
    tile_size: math.Vec = .{ 16, 16, 0, 0 },
    /// Columns of tiles in the sheet (tile index `n`'s column is `n % columns`,
    /// row is `n / columns`, both from the top-left).
    columns: u32 = 1,
    /// The map's declared width in cells (informational — see the file comment).
    width: u32 = 1,
    /// The map's declared height in cells (informational — see the file comment).
    height: u32 = 1,
    /// One cell's size in world metres, before `Transform.scale`.
    cell_size: math.Vec = .{ 1, 1, 0, 0 },
    /// Draw order within the sprite pass: higher draws on top of lower on any
    /// overlap.
    layer: i32 = 0,
    /// A project-relative path (≤ 127 bytes) to the map's tile-index file
    /// under `assets/` — see `docs/PROJECT_FORMAT.md` for the text format.
    map: [128]u8 = @splat(0),
    map_len: u8 = 0,
    /// How the tileset texture is sampled.
    filter: Filter = .auto,
    /// Which cells stop things. The solid cells are merged into as few boxes
    /// as they make (a wall is one body, not forty) and given to physics as
    /// static geometry — `docs/PHYSICS.md` -> "Tile colliders".
    solid: Solid = .none,
    /// `range`: the first tile index that counts as solid.
    solid_first: i32 = 0,
    /// `range`: the last one.
    solid_last: i32 = 0,
    /// How thick a solid cell is on the Z axis, in metres. A 2D level wants
    /// enough that nothing tunnels through and little enough that nothing
    /// behind the map catches on it.
    solid_depth: f32 = 1,
    /// Rewrite every filled cell's tile index to `auto_base` plus its
    /// four-neighbour bitmask, so a map drawn as "wall or not" picks its own
    /// corners and edges out of a 16-tile block of the sheet.
    auto_tile: bool = false,
    /// The first of those sixteen tiles.
    auto_base: u32 = 0,
    /// Which collision layer the solid cells are on, by name — the same names
    /// a `Collider` uses. Empty is `default`.
    solid_layer: [24]u8 = @splat(0),
    solid_layer_len: u8 = 0,
    /// Runtime-only: bumped by `zigame.tilemap.set` so both the renderer and
    /// physics tile colliders rebuild immediately.
    edit_revision: u32 = 0,

    /// Set the tileset path (truncated at 127 bytes, NUL-terminated).
    pub fn setTileset(self: *Tilemap, path: []const u8) void {
        const copy_len = @min(path.len, self.tileset.len - 1);
        @memcpy(self.tileset[0..copy_len], path[0..copy_len]);
        self.tileset[copy_len] = 0;
        self.tileset_len = @intCast(copy_len);
    }

    /// The tileset path, without the NUL.
    pub fn getTileset(self: *const Tilemap) []const u8 {
        return self.tileset[0..self.tileset_len];
    }

    /// Set the map data path (truncated at 127 bytes, NUL-terminated).
    pub fn setMap(self: *Tilemap, path: []const u8) void {
        const copy_len = @min(path.len, self.map.len - 1);
        @memcpy(self.map[0..copy_len], path[0..copy_len]);
        self.map[copy_len] = 0;
        self.map_len = @intCast(copy_len);
    }

    /// The map data path, without the NUL.
    pub fn getMap(self: *const Tilemap) []const u8 {
        return self.map[0..self.map_len];
    }

    /// The collision layer the solid cells are on ("" means `default`).
    pub fn getSolidLayer(self: *const Tilemap) []const u8 {
        return self.solid_layer[0..self.solid_layer_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "tileset", .display_name = "Tileset", .field_type = .string, .len_field = "tileset_len", .tooltip = "A PNG or JPEG under assets/: the sheet every tile index is cut from." },
    .{ .name = "tile_size", .display_name = "Tile Size", .field_type = .vec2, .min = 1.0, .max = 8192.0, .speed = 1.0, .tooltip = "One tile's size in the sheet, in pixels." },
    .{ .name = "columns", .display_name = "Columns", .field_type = .int, .min = 1.0, .max = 8192.0, .tooltip = "Columns of tiles in the sheet." },
    .{ .name = "width", .display_name = "Width", .field_type = .int, .min = 1.0, .max = 100000.0, .tooltip = "The map's declared width in cells (informational; the file drives what draws)." },
    .{ .name = "height", .display_name = "Height", .field_type = .int, .min = 1.0, .max = 100000.0, .tooltip = "The map's declared height in cells (informational; the file drives what draws)." },
    .{ .name = "cell_size", .display_name = "Cell Size", .field_type = .vec2, .min = 0.001, .max = 1000.0, .speed = 0.05, .tooltip = "One cell's size in world metres, before Transform.scale." },
    .{ .name = "layer", .display_name = "Layer", .field_type = .int, .tooltip = "Draw order within the sprite pass: higher draws on top on overlap." },
    .{ .name = "map", .display_name = "Map", .field_type = .string, .len_field = "map_len", .tooltip = "A project-relative path under assets/ to the map's tile-index text file." },
    .{ .name = "filter", .display_name = "Filter", .field_type = .enum_field, .tooltip = "auto (the texture's import sidecar decides), linear (smooth) or nearest (crisp pixel art)." },
    .{ .name = "solid", .display_name = "Solid", .field_type = .enum_field, .tooltip = "Which cells stop things: none, filled (every tile) or range (a block of tile indices)." },
    .{ .name = "solid_first", .display_name = "Solid First", .field_type = .int, .min = 0.0, .max = 65535.0, .tooltip = "Range: the first tile index that counts as solid." },
    .{ .name = "solid_last", .display_name = "Solid Last", .field_type = .int, .min = 0.0, .max = 65535.0, .tooltip = "Range: the last tile index that counts as solid." },
    .{ .name = "solid_depth", .display_name = "Solid Depth", .field_type = .float, .min = 0.01, .max = 1000.0, .speed = 0.05, .tooltip = "How thick a solid cell is on the Z axis, in metres." },
    .{ .name = "auto_tile", .display_name = "Auto Tile", .field_type = .bool, .tooltip = "Pick each filled cell's tile from a 16-tile block by its four neighbours." },
    .{ .name = "auto_base", .display_name = "Auto Base", .field_type = .int, .min = 0.0, .max = 65535.0, .tooltip = "The first of those sixteen tiles in the sheet." },
    .{ .name = "solid_layer", .display_name = "Solid Layer", .field_type = .string, .len_field = "solid_layer_len", .tooltip = "Which collision layer the solid cells are on, by name. Empty is default." },
};

pub const meta = component_meta.describe(Tilemap, .{
    .name = "Tilemap",
    .category = "Rendering",
    .description = "A grid of tiles cut from one sheet, laid out in the entity's local XY plane.",
    .also = "tiles 2d map level",
}, &fields);
