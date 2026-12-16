//! Tests for the Tilemap component (struct + descriptors only — the text
//! format parser is `assets/tilemap.zig` and the render path is
//! `gpu/sprite_pipeline.zig` / `gpu/world_renderer.zig`, tested there).
const std = @import("std");
const components = @import("mod.zig");

test "Tilemap defaults" {
    const tilemap = components.Tilemap{};
    try std.testing.expectEqualStrings("", tilemap.getTileset());
    try std.testing.expectEqualStrings("", tilemap.getMap());
    try std.testing.expectEqual(@as(f32, 16), tilemap.tile_size[0]);
    try std.testing.expectEqual(@as(f32, 16), tilemap.tile_size[1]);
    try std.testing.expectEqual(@as(u32, 1), tilemap.columns);
    try std.testing.expectEqual(@as(u32, 1), tilemap.width);
    try std.testing.expectEqual(@as(u32, 1), tilemap.height);
    try std.testing.expectEqual(@as(f32, 1), tilemap.cell_size[0]);
    try std.testing.expectEqual(@as(f32, 1), tilemap.cell_size[1]);
    try std.testing.expectEqual(@as(i32, 0), tilemap.layer);
    // `auto` defers to the texture's import sidecar, which with no
    // sidecar is `linear` — so the default picture is unchanged.
    try std.testing.expectEqual(components.TilemapFilter.auto, tilemap.filter);
}

test "Tilemap get/set tileset and map" {
    var tilemap = components.Tilemap{};
    tilemap.setTileset("assets/tiles.png");
    tilemap.setMap("assets/level.tiles.txt");
    try std.testing.expectEqualStrings("assets/tiles.png", tilemap.getTileset());
    try std.testing.expectEqualStrings("assets/level.tiles.txt", tilemap.getMap());
}

test "Tilemap set tileset truncates at 127 bytes" {
    var tilemap = components.Tilemap{};
    const long_name: [200]u8 = @splat('x');
    tilemap.setTileset(&long_name);
    try std.testing.expectEqual(@as(u8, 127), tilemap.tileset_len);
    const expected: [127]u8 = @splat('x');
    try std.testing.expectEqualStrings(&expected, tilemap.getTileset());
}

test "tilemap_meta describes every field" {
    try std.testing.expectEqualStrings("Tilemap", components.tilemap_meta.name);
    try std.testing.expectEqualStrings("Rendering", components.tilemap_meta.category);
    try std.testing.expectEqual(@as(usize, 16), components.tilemap_meta.fields.len);
}
