//! **The moving pictures the engine carries** (docs/EFFECTS.md -> "Built-in
//! pictures"): smoke, fire and a blast, baked from its own simulation. The
//! effect files they come from stand beside them; to bake one again, copy its
//! file into a project's `effects/` and run
//!
//!     zigame effect <project> bake smoke --out assets/smoke.six.jpg
//!
//! **A browser's engine carries none of them.** They are half as much again as
//! all else a page downloads, no zip makes them smaller, and most games show
//! none. A game takes along the ones its effects may need, as files of its own
//! (`package/web_pictures.zig`).
const std = @import("std");
const builtin = @import("builtin");
const format = @import("format.zig");
const six_file = @import("six_file.zig");
const sprites = @import("sprites.zig");

/// Whether this program has their bytes.
pub const carried = !builtin.cpu.arch.isWasm();

/// One of them.
pub const Sheet = struct {
    name: []const u8,
    /// Its bytes (`six_file.zig` reads them); none unless `carried`.
    file: []const u8,
    /// Where a game for the browser has it. No project's own file is packed
    /// from there: a `.zigame` folder stays behind (`bundle.isSkipped`).
    place: []const u8,
};

pub const all = [_]Sheet{
    sheet("smoke", if (carried) @embedFile("sheets/smoke.six.jpg") else ""),
    sheet("fire", if (carried) @embedFile("sheets/fire.six.jpg") else ""),
    sheet("blast", if (carried) @embedFile("sheets/blast.six.jpg") else ""),
};

fn sheet(comptime name: []const u8, comptime file: []const u8) Sheet {
    return .{ .name = name, .file = file, .place = "assets/.zigame/" ++ name ++ six_file.small_ending };
}

/// Where in `all` the built-in moving picture called `name` is; null when it is
/// painted or is no built-in one.
pub fn indexOf(name: []const u8) ?usize {
    for (&all, 0..) |*one, index| if (std.mem.eql(u8, one.name, name)) return index;
    return null;
}

test "effects: every moving picture is a sheet of its own frames, and has the file it was baked from" {
    if (!carried) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    for (&all) |*one| {
        const facts = sprites.factsOf(one.name) orelse return error.NoSuchPicture;
        var layers = try six_file.decode(allocator, one.file);
        defer layers.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1024), layers.width);
        try std.testing.expectEqual(@as(usize, 1024), layers.height);
        try std.testing.expectEqual(facts.hot, layers.hot);
        // No frame is empty but the last ones of what goes.
        const side = layers.width / facts.columns;
        const solid = layers.each[0];
        const heat = layers.each[1];
        for (0..facts.columns * facts.rows / 2) |number| {
            var most: u8 = 0;
            for (0..side) |row| for (0..side) |column| {
                const pixel = (number / facts.columns * side + row) * layers.width + number % facts.columns * side + column;
                most = @max(most, @max(solid[pixel * 4 + 3], heat[pixel * 4 + 3]));
            };
            try std.testing.expect(most > 150);
        }
    }
    const recipes = [_][]const u8{ @embedFile("sheets/smoke.effect.json"), @embedFile("sheets/fire.effect.json"), @embedFile("sheets/blast.effect.json") };
    for (recipes) |text| {
        var why: format.Diag = .{};
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const recipe = try format.parse(arena.allocator(), text, &why);
        try std.testing.expectEqual(@as(usize, 1), recipe.fluids.len);
    }
}
