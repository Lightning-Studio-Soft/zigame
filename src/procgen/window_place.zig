//! **Whether a volume can be set into a landscape** (docs/PROCGEN.md → "A volume
//! set into a height map"): the rules that need nothing but the two transforms and
//! the terrain's numbers, for the Session that sets it in
//! (`ops/terrain_window_ops.zig`) and for `zigame check`, which has no map to read.
const std = @import("std");
const zm = @import("zmath");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const Transform = @import("../math/transform.zig").Transform;

/// Why a volume with `cuts_terrain` stands by itself.
pub const Why = enum {
    nothing_under,
    turned,
    scaled,
    stretched,
    small_map,
    overlaps,
    many,
    memory,

    pub fn text(self: Why) []const u8 {
        return switch (self) {
            .nothing_under => "no Terrain with a height map is under its middle",
            .turned => "it is turned another way than the terrain, and its cells lie on the map's samples",
            .scaled => "it is scaled, and its cells lie on the map's samples: give it a scale of 1",
            .stretched => "the terrain is stretched more along one side than along the other",
            .small_map => "the height map is smaller than an opening",
            .overlaps => "another volume is set into the same part of the terrain: move them apart, or make them one",
            .many => "too many volumes are set into this terrain",
            .memory => "there is no memory for it",
        };
    }
};

/// The volume's middle as the terrain sees it, in metres of the world but turned
/// as the terrain is, or null where the terrain is not under it. Both transforms
/// are of the world.
pub fn over(volume: Transform, ground: Transform, terrain: *const components.Terrain) ?[3]f32 {
    const away = zm.rotate(zm.conjugate(ground.rotation), volume.position - ground.position);
    const half = height_map.Scale.of(terrain.size, terrain.height).size * 0.5;
    // The negation refuses what is not a number.
    if (!(@abs(away[0]) <= half * @abs(ground.scale[0]) and @abs(away[2]) <= half * @abs(ground.scale[2]))) return null;
    return .{ away[0], away[1], away[2] };
}

/// What keeps a volume over a terrain from being its ground there, or null.
pub fn refusal(volume: Transform, ground: Transform) ?Why {
    // The sine of half the angle between the two: four millimetres over a
    // hundred metres.
    const turn: [4]f32 = zm.qmul(volume.rotation, zm.conjugate(ground.rotation));
    for (turn[0..3]) |lane| if (!(@abs(lane) < 2e-5)) return .turned;
    const sizes: [4]f32 = volume.scale;
    for (sizes[0..3]) |lane| if (!(@abs(lane - 1) < 1e-4)) return .scaled;
    const wide = ground.scale[0];
    if (!(wide > 0 and ground.scale[1] > 0 and @abs(ground.scale[2] - wide) <= wide * 1e-5)) return .stretched;
    return null;
}
