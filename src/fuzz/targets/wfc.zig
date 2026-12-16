//! Fuzz target: a wave-function-collapse tile set (`*.wfc.json`,
//! `procgen/wfc.zig`) — a project asset generating structures on worlds.
//! What parses is solved deterministically; whenever a layout is produced,
//! every cell's variant is checked to be valid, adjacent sockets must match,
//! and solving a second time with the same seed must produce the same digest.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const wfc = @import("../../procgen/wfc.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// A WFC structure tile set (`procgen/wfc.zig`).
pub const target = Target{
    .name = "wfc",
    .format = .json,
    .run = runWfc,
    .dictionary = &.{
        "version", "size",     "tile_size", "border",      "placement",
        "count",   "biomes",   "slope_max", "seed_offset", "tiles",
        "name",    "weight",   "sockets",   "rotations",   "pieces",
        "mesh",    "material", "offset",    "scale",       "turns",
        "cube",    "sphere",   "plane",     "cylinder",    "cone",
        "torus",   "open",     "wall",
    },
};

fn runWfc(allocator: Allocator, input: []const u8) anyerror!void {
    var diag: wfc.Diag = .{};
    const set = try wfc.TileSet.parseDiagnosed(input, allocator, &diag);

    for (0..set.variant_count) |variant| {
        _ = set.deadSide(@intCast(variant));
        _ = set.tileOf(@intCast(variant));
    }

    var layout: wfc.Layout = undefined;
    var contradiction: wfc.Contradiction = .{};
    wfc.solve(&set, 0x5EED_0001, 4, &layout, &contradiction) catch |err| switch (err) {
        error.Contradiction => return,
    };

    // Every solved cell must hold a valid variant, agree with its neighbours,
    // and match the border socket when one is declared.
    for (0..layout.height) |row| {
        for (0..layout.width) |column| {
            const variant_id = layout.at(@intCast(column), @intCast(row));
            if (variant_id >= set.variant_count) {
                return common.oracle("wfc: solved cell holds an out-of-range variant", input, "");
            }
            const variant = set.variants[variant_id];
            if (set.border) |border| {
                if (row == 0 and variant.sockets[@backingInt(wfc.Direction.north)] != border)
                    return common.oracle("wfc: north edge violates border socket", input, "");
                if (row == layout.height - 1 and variant.sockets[@backingInt(wfc.Direction.south)] != border)
                    return common.oracle("wfc: south edge violates border socket", input, "");
                if (column == 0 and variant.sockets[@backingInt(wfc.Direction.west)] != border)
                    return common.oracle("wfc: west edge violates border socket", input, "");
                if (column == layout.width - 1 and variant.sockets[@backingInt(wfc.Direction.east)] != border)
                    return common.oracle("wfc: east edge violates border socket", input, "");
            }
            if (column + 1 < layout.width) {
                const east_id = layout.at(@intCast(column + 1), @intCast(row));
                if (variant.sockets[@backingInt(wfc.Direction.east)] != set.variants[east_id].sockets[@backingInt(wfc.Direction.west)]) {
                    return common.oracle("wfc: east/west neighbours disagree on socket", input, "");
                }
            }
            if (row + 1 < layout.height) {
                const south_id = layout.at(@intCast(column), @intCast(row + 1));
                if (variant.sockets[@backingInt(wfc.Direction.south)] != set.variants[south_id].sockets[@backingInt(wfc.Direction.north)]) {
                    return common.oracle("wfc: north/south neighbours disagree on socket", input, "");
                }
            }
        }
    }

    var second: wfc.Layout = undefined;
    wfc.solve(&set, 0x5EED_0001, 4, &second, null) catch {
        return common.oracle("wfc: second solve with the same seed contradicted", input, "");
    };
    if (layout.digest() != second.digest()) {
        return common.oracle("wfc: solving twice with the same seed produced different digests", input, "");
    }
}
