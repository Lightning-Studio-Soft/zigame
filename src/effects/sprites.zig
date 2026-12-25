//! **The pictures an effect can use without a file** (docs/EFFECTS.md ->
//! "Built-in pictures"): their names, what each one is and how it is cut into
//! frames. All of them are drawn by the engine's own code: the single ones by
//! `sprite_paint.zig` when one is first used, the moving ones from the small
//! smoke and fire simulation (`zigame effect <project> bake`), kept as
//! pictures in `sheets/`.
const std = @import("std");

/// What a built-in picture is.
pub const Facts = struct {
    name: []const u8,
    /// One line for lists.
    about: []const u8,
    /// Frames across and down.
    columns: u32 = 1,
    rows: u32 = 1,
    /// It has hot parts an emitter's `heat` colours.
    hot: bool = false,
    /// It has a surface the scene's lights can shade (`lit`).
    shaped: bool = false,
    /// What it is for: particles, a beam or a ribbon, a decal.
    use: Use = .particle,
};

pub const Use = enum { particle, strip, mark };

pub const all = [_]Facts{
    .{ .name = "soft", .about = "a round, soft dot" },
    .{ .name = "glow", .about = "a bright middle with a wide, faint halo" },
    .{ .name = "spark", .about = "a thin, hot streak; give it `stretch`" },
    .{ .name = "star", .about = "a four-pointed glint" },
    .{ .name = "flare", .about = "a burst of many thin rays" },
    .{ .name = "ring", .about = "a thin, soft ring" },
    .{ .name = "wave", .about = "a ring with a sharp front and a soft trail inside: a shock wave" },
    .{ .name = "dust", .about = "ragged puffs, four kinds", .columns = 2, .rows = 2, .shaped = true },
    .{ .name = "drop", .about = "a falling drop; give it `stretch`" },
    .{ .name = "flake", .about = "a snowflake" },
    .{ .name = "shard", .about = "sharp splinters, four kinds", .columns = 2, .rows = 2 },
    .{ .name = "leaf", .about = "a leaf" },
    .{ .name = "bubble", .about = "a bubble with a bright rim" },
    .{ .name = "rune", .about = "sixteen invented signs", .columns = 4, .rows = 4 },
    .{ .name = "swirl", .about = "a spiral of light: the inside of a portal" },
    .{ .name = "hexes", .about = "a round shield of six-sided cells" },
    .{ .name = "smoke", .about = "rolling smoke, 64 frames, lit", .columns = 8, .rows = 8, .shaped = true },
    .{ .name = "fire", .about = "a licking flame, 64 frames, with heat", .columns = 8, .rows = 8, .hot = true },
    .{ .name = "blast", .about = "a bursting fireball that turns to smoke, 64 frames, with heat, lit", .columns = 8, .rows = 8, .hot = true, .shaped = true },
    .{ .name = "beam", .about = "a bright line with soft sides", .use = .strip },
    .{ .name = "slash", .about = "the streaks of a swung blade", .use = .strip },
    .{ .name = "scorch", .about = "a burnt patch", .use = .mark },
    .{ .name = "crack", .about = "cracks running out from the middle", .use = .mark },
    .{ .name = "splash", .about = "a wet splash", .use = .mark },
    .{ .name = "circle", .about = "a magic circle", .use = .mark },
};

/// The facts of the built-in picture called `name`; null when it is a file.
pub fn factsOf(name: []const u8) ?*const Facts {
    for (&all) |*facts| if (std.mem.eql(u8, facts.name, name)) return facts;
    return null;
}

/// How many frames the picture `name` holds across and down when a file says
/// `columns` by `rows`: a built-in one knows its own when the file says none.
pub fn cutOf(name: []const u8, columns: u32, rows: u32) [2]u32 {
    if (columns <= 1 and rows <= 1) if (factsOf(name)) |facts| return .{ facts.columns, facts.rows };
    return .{ columns, rows };
}

/// Its place in `all`.
pub fn indexOf(name: []const u8) ?usize {
    for (&all, 0..) |*facts, index| if (std.mem.eql(u8, facts.name, name)) return index;
    return null;
}

/// Whether `name` is a file of the project rather than a built-in picture.
pub fn isFile(name: []const u8) bool {
    return std.mem.findScalar(u8, name, '.') != null or std.mem.findScalar(u8, name, '/') != null;
}

test {
    _ = @import("sprite_paint.zig");
    _ = @import("sprites_tests.zig");
}
