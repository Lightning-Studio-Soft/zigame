//! **Whether a volume can be set into a landscape** (docs/PROCGEN.md → "A volume
//! set into a height map"): the rules that need nothing but the transforms, the
//! terrain's numbers and how many samples its map has, for the Session that sets
//! it in (`ops/terrain_window_ops.zig`) and for `zigame check`, which reads no
//! more of a map than its files' headers.
const std = @import("std");
const zm = @import("zmath");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const opening_mod = @import("../terrain/opening.zig");
const Entity = @import("../ecs/world.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;

const Allocator = std.mem.Allocator;
const Opening = opening_mod.Opening;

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
            .small_map => std.fmt.comptimePrint("the height map is smaller than an opening, which takes {d} samples a side", .{opening_mod.alignment + 1}),
            .overlaps => "another volume is set into the same part of the terrain: move them apart, or make them one",
            .many => std.fmt.comptimePrint("{d} volumes are set into this terrain already, the most it takes", .{opening_mod.most_openings}),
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

/// How a volume lies on the map of the terrain it is over. Lengths are metres of
/// the world, turned as the terrain is.
pub const Lie = struct {
    /// The square of the map it takes.
    opening: Opening,
    /// Where the map's first sample stands from the volume's middle, along X and Z.
    corner: [2]f32,
    /// Between two samples.
    step: f32,

    /// `offset` is what `over` said, the map is `quads` quads a side and the
    /// volume `size` metres wide. Null where the map is smaller than an opening.
    pub fn of(offset: [3]f32, ground: Transform, terrain: *const components.Terrain, quads: u32, size: [3]f32) ?Lie {
        const wide = ground.scale[0];
        const scale = height_map.Scale.of(terrain.size, terrain.height);
        const step = scale.stepOf(quads) * wide;
        const corner = [2]f32{ -scale.size * 0.5 * wide - offset[0], -scale.size * 0.5 * wide - offset[2] };
        const opening = Opening.over(quads, .{ -corner[0] / step, -corner[1] / step }, .{ size[0] / step, size[2] / step }) orelse return null;
        return .{ .opening = opening, .corner = corner, .step = step };
    }
};

/// The squares given to the volumes looked at so far. Lowest entity first, and
/// every machine gives them alike.
pub const Squares = struct {
    list: std.ArrayList(Square) = .empty,

    const Square = struct { terrain: Entity, opening: Opening, volume: Entity };

    pub fn deinit(self: *Squares, allocator: Allocator) void {
        self.list.deinit(allocator);
        self.* = undefined;
    }

    /// Who has a part of `opening` of `terrain` already.
    pub fn holder(self: *const Squares, terrain: Entity, opening: Opening) ?Entity {
        for (self.list.items) |square| {
            if (square.terrain == terrain and square.opening.overlaps(opening)) return square.volume;
        }
        return null;
    }

    /// Give `volume` its square of `terrain`, or say why it can't have it.
    pub fn take(self: *Squares, allocator: Allocator, terrain: Entity, opening: Opening, volume: Entity) error{OutOfMemory}!?Why {
        if (self.holder(terrain, opening) != null) return .overlaps;
        var given: usize = 0;
        for (self.list.items) |square| given += @intFromBool(square.terrain == terrain);
        if (given == opening_mod.most_openings) return .many;
        try self.list.append(allocator, .{ .terrain = terrain, .opening = opening, .volume = volume });
        return null;
    }
};

/// Whether a volume `size` metres wide goes on past the terrain it is set into and
/// over the ground of `other`. Nothing is left open in that one, so a tunnel ends
/// in a wall where the two meet. To end on the border is not to go past it.
pub fn reachesOver(volume: Transform, size: [3]f32, ground: Transform, terrain: *const components.Terrain, other_ground: Transform, other: *const components.Terrain) bool {
    const parts = 8;
    for (0..parts + 1) |row| for (0..parts + 1) |column| {
        const along = (@as(f32, @floatFromInt(column)) / parts - 0.5) * 0.999 * size[0];
        const across = (@as(f32, @floatFromInt(row)) / parts - 0.5) * 0.999 * size[2];
        var place = volume;
        place.position += zm.rotate(volume.rotation, zm.f32x4(along, 0, across, 0));
        if (over(place, ground, terrain) == null and over(place, other_ground, other) != null) return true;
    };
    return false;
}
