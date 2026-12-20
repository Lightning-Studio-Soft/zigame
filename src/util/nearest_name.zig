//! **The name somebody probably meant**: the closest of a list to one that is
//! not in it, for a message that says "did you mean" (`zigame check` on a bone
//! or a clip, a script naming one).
//!
//! In order: the same letters in another case, a name that holds the asked one
//! whole (`mixamorig:Spine` for `Spine`, `hand.L` for `hand`), then a typo
//! away. Nothing close is null: a guess that shares nothing only misleads.
const std = @import("std");

/// Names past this are compared whole or not at all.
const max_length = 64;

pub const Nearest = struct {
    wanted: []const u8,
    best: ?[]const u8 = null,
    best_score: usize = std.math.maxInt(usize),

    pub fn init(wanted: []const u8) Nearest {
        return .{ .wanted = wanted };
    }

    /// One more name to choose from. Equal scores keep the first one offered.
    pub fn consider(self: *Nearest, name: []const u8) void {
        const score = scoreOf(self.wanted, name) orelse return;
        if (score >= self.best_score) return;
        self.best = name;
        self.best_score = score;
    }
};

/// Lower is closer; null is not close at all.
fn scoreOf(wanted: []const u8, name: []const u8) ?usize {
    if (wanted.len == 0 or name.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(wanted, name)) return 0;
    const longest = @max(wanted.len, name.len);
    // A bone list says `Arm` where the rig says `mixamorig:LeftArm`. The
    // shortest name that holds it is the nearest.
    if (wanted.len >= 3 and std.ascii.findIgnoreCase(name, wanted) != null) return 1 + name.len - wanted.len;
    if (longest > max_length) return null;
    const distance = editDistance(wanted, name);
    if (distance > @max(1, longest / 3)) return null;
    return max_length * 4 + distance;
}

/// Letters to add, drop, change or swap with their neighbour to turn one into
/// the other, case ignored (optimal string alignment).
fn editDistance(first: []const u8, second: []const u8) usize {
    var rows: [3][max_length + 1]usize = undefined;
    for (0..second.len + 1) |column| rows[0][column] = column;
    for (first, 1..) |first_byte, line| {
        const row = &rows[line % 3];
        const above = &rows[(line - 1) % 3];
        row[0] = line;
        for (second, 1..) |second_byte, column| {
            const changed: usize = @intFromBool(!same(first_byte, second_byte));
            row[column] = @min(@min(row[column - 1] + 1, above[column] + 1), above[column - 1] + changed);
            if (line < 2 or column < 2) continue;
            if (!same(first_byte, second[column - 2]) or !same(first[line - 2], second_byte)) continue;
            row[column] = @min(row[column], rows[(line - 2) % 3][column - 2] + 1);
        }
    }
    return rows[first.len % 3][second.len];
}

fn same(first: u8, second: u8) bool {
    return std.ascii.toLower(first) == std.ascii.toLower(second);
}

test {
    _ = @import("nearest_name_tests.zig");
}
