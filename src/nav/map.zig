//! A map: the walkable ground from above, or of a side view from the side, with
//! its links, the ways somebody asked about and who is where
//! (docs/NAVIGATION.md → "Seeing it").
const std = @import("std");
const mesh_mod = @import("mesh.zig");
const link_mod = @import("link.zig");
const picture_mod = @import("picture.zig");

const Allocator = std.mem.Allocator;
const Mesh = mesh_mod.Mesh;
const Picture = picture_mod.Picture;
const Color = picture_mod.Color;

/// Somebody or something to mark.
pub const Mark = struct {
    place: [3]f32,
    /// The way they look, of length one, or nothing.
    facing: [2]f32 = .{ 0, 0 },
    radius: f32 = 0.4,
    /// Seen from the side they stand this high.
    height: f32 = 1.8,
    kind: Kind = .agent,

    pub const Kind = enum { agent, hindered, goal };
};

/// A stretch of a way.
pub const Stretch = struct {
    from: [3]f32,
    to: [3]f32,
    /// It is not walked: a jump, a ladder.
    leaves: bool = false,
};

pub const Sheet = struct {
    /// The corners, x and z in metres; from the side x and y.
    low: [2]f32,
    high: [2]f32,
    /// A side view (a 2D project): x to the right and y up.
    from_the_side: bool = false,
    /// Only the ground between two heights: one storey of a house.
    from: f32 = -std.math.inf(f32),
    to: f32 = std.math.inf(f32),
    /// Pixels of the longer side.
    side: u32 = 1024,
    stretches: []const Stretch = &.{},
    marks: []const Mark = &.{},

    fn shows(self: *const Sheet, place: [3]f32) bool {
        return place[1] >= self.from and place[1] <= self.to;
    }

    /// Where a place is on the picture.
    fn spotOf(self: *const Sheet, place: [3]f32) [2]f32 {
        return .{ place[0], if (self.from_the_side) -place[1] else place[2] };
    }
};

const way_color: Color = .{ 255, 236, 120, 255 };
const way_leaving: Color = .{ 255, 150, 60, 255 };
const goal_color: Color = .{ 255, 236, 120, 255 };
const agent_color: Color = .{ 92, 220, 132, 255 };
const hindered_color: Color = .{ 240, 84, 84, 255 };

/// The colour of a kind of link, on the map and in the debug layer.
pub fn colorOf(kind: link_mod.Kind) Color {
    return switch (kind) {
        .jump => .{ 120, 200, 255, 255 },
        .drop => .{ 255, 170, 90, 255 },
        .climb => .{ 226, 140, 255, 255 },
        .ladder => .{ 226, 140, 255, 255 },
        .door => .{ 120, 235, 160, 255 },
        .custom => .{ 240, 240, 240, 255 },
    };
}

/// Draw one. The caller frees it.
pub fn draw(allocator: Allocator, mesh: *const Mesh, sheet: *const Sheet) Allocator.Error!Picture {
    var picture: Picture = if (sheet.from_the_side)
        try .init(allocator, .{ sheet.low[0], -sheet.high[1] }, .{ sheet.high[0], -sheet.low[1] }, sheet.side)
    else
        try .init(allocator, sheet.low, sheet.high, sheet.side);
    errdefer picture.deinit();
    if (sheet.from_the_side) picture.profile(mesh) else try picture.ground(mesh, sheet.from, sheet.to);
    var links = mesh.links();
    while (links.next()) |link| {
        if (!sheet.shows(link.from) and !sheet.shows(link.to)) continue;
        const color = colorOf(link.kind);
        const from = sheet.spotOf(link.from);
        const to = sheet.spotOf(link.to);
        picture.line(from, to, 1.6, color);
        // A dot where it is taken from; both ways has two.
        picture.disc(from, 0.1, color);
        if (link.both) picture.disc(to, 0.1, color);
    }
    for (sheet.stretches) |*stretch| {
        if (!sheet.shows(stretch.from) and !sheet.shows(stretch.to)) continue;
        const from = sheet.spotOf(stretch.from);
        const to = sheet.spotOf(stretch.to);
        picture.line(from, to, 5, .{ 12, 14, 18, 200 });
        picture.line(from, to, 2.6, if (stretch.leaves) way_leaving else way_color);
    }
    for (sheet.marks) |*mark| {
        if (!sheet.shows(mark.place)) continue;
        const place = sheet.spotOf(mark.place);
        switch (mark.kind) {
            .goal => {
                const away = @max(mark.radius, 5 / picture.scale);
                picture.line(.{ place[0] - away, place[1] - away }, .{ place[0] + away, place[1] + away }, 3, goal_color);
                picture.line(.{ place[0] - away, place[1] + away }, .{ place[0] + away, place[1] - away }, 3, goal_color);
            },
            .agent, .hindered => {
                const color = if (mark.kind == .agent) agent_color else hindered_color;
                // Never too small to be seen.
                const radius = @max(mark.radius, 4 / picture.scale);
                if (sheet.from_the_side) picture.standing(place, radius, mark.height, color) else picture.figure(place, mark.facing, radius, color);
            },
        }
    }
    return picture;
}

test {
    _ = @import("map_tests.zig");
}
