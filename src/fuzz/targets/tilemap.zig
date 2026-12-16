//! Fuzz target: the tile-index text a `Tilemap.map` names
//! (`assets/tilemap.zig`), parsed and auto-tiled.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const tilemap = @import("../../assets/tilemap.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// The tile-index text a `Tilemap.map` names (`assets/tilemap.zig`).
pub const target = Target{
    .name = "tilemap",
    .format = .text,
    .run = runTilemap,
    .dictionary = &.{ ",", "-1", "\n", "\r\n", " ", "65535", "65536", "-2", "1024" },
};

fn runTilemap(allocator: Allocator, input: []const u8) anyerror!void {
    var grid = try tilemap.parse(allocator, input);
    defer grid.deinit(allocator);
    _ = tilemap.neighbourMask(&grid, 0, 0);
    _ = tilemap.neighbourMask(&grid, grid.width - 1, grid.height - 1);
    try tilemap.autoTile(allocator, &grid, 0);
    try tilemap.autoTile(allocator, &grid, @intCast(tilemap.max_tile_index));
}
