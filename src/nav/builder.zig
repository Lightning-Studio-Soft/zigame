//! From the shapes of a level to one tile of its navigation mesh
//! (docs/NAVIGATION.md → "How the ground is found").
const std = @import("std");
const settings_mod = @import("settings.zig");
const voxels = @import("voxels.zig");
const open_field = @import("open_field.zig");
const shapes_mod = @import("shapes.zig");
const tile_mod = @import("tile.zig");

const Allocator = std.mem.Allocator;
const Settings = settings_mod.Settings;
const Shape = shapes_mod.Shape;
const Bounds = shapes_mod.Bounds;
pub const Volume = open_field.Volume;
pub const Tile = tile_mod.Tile;
pub const Report = tile_mod.Report;

/// The part of the level a tile's build looks at: its own ground and the border
/// round it.
pub fn boundsOf(settings: *const Settings, x: i32, z: i32) Bounds {
    const grid = voxels.Grid.of(settings, x, z);
    const limits = grid.bounds();
    const inf = std.math.inf(f32);
    return .{ .min = .{ limits[0], -inf, limits[1] }, .max = .{ limits[2], inf, limits[3] } };
}

/// The tile at `x`, `z` from every shape and volume that touches it. The result
/// and everything on the way there is made with `arena`; `Tile.clone` keeps it.
pub fn build(
    arena: Allocator,
    settings: *const Settings,
    shapes: []const *const Shape,
    volumes: []const Volume,
    x: i32,
    z: i32,
    report: ?*Report,
) Allocator.Error!Tile {
    return (try buildWithin(arena, settings, shapes, volumes, x, z, settings.most_pieces, report)).?;
}

/// The same tile, or null when it is made of more than `within` pieces and of
/// no more than it may be: whoever builds others beside it has no room for it.
pub fn buildWithin(
    arena: Allocator,
    settings: *const Settings,
    shapes: []const *const Shape,
    volumes: []const Volume,
    x: i32,
    z: i32,
    within: u32,
    report: ?*Report,
) Allocator.Error!?Tile {
    var rasterizer = try voxels.Rasterizer.init(arena, settings, .of(settings, x, z));
    rasterizer.within = within;
    for (shapes) |shape| {
        try shape.emit(arena, &rasterizer);
        if (rasterizer.outgrown) return null;
    }
    var solids = try rasterizer.finish();
    var tile = try tile_mod.build(arena, settings, &solids, volumes, x, z, report);
    tile.overfull = rasterizer.overfull;
    return tile;
}

test {
    _ = @import("builder_tests.zig");
}
