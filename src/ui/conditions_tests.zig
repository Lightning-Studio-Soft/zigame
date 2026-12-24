//! What a line asks of a row, or of the game: `src/ui/conditions.zig`.
const std = @import("std");
const testing = std.testing;
const conditions = @import("conditions.zig");
const data = @import("data.zig");
const words = @import("words.zig");

/// The game a line is asked in.
const Game = struct {
    search: []const u8 = "",
    lowest: f64 = 0,

    fn lookup(ctx: *anyopaque, name: []const u8, _: []u8) ?data.Value {
        const self: *Game = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, name, "search")) return .{ .text = self.search };
        if (std.mem.eql(u8, name, "lowest")) return .{ .number = self.lowest };
        return null;
    }

    fn scope(self: *Game) words.Scope {
        return .{ .outside = .{ .ctx = self, .lookup = lookup } };
    }
};

fn sampleRow(set: *data.Set) !*const data.Row {
    try set.insert(0, &.{
        .{ .name = "name", .value = .{ .text = "Épée longue" } },
        .{ .name = "level", .value = .{ .number = 12 } },
        .{ .name = "slot", .value = .{ .text = "hand" } },
        .{ .name = "worn", .value = .{ .boolean = false } },
        .{ .name = "count", .value = .{ .number = 1 } },
    });
    return &set.rows.items[0];
}

test "a filter lets a row through when every clause holds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var set = data.Set.init(testing.allocator);
    defer set.deinit();
    const row = try sampleRow(&set);
    const cases = [_]struct { line: []const u8, search: []const u8 = "", lowest: f64 = 0, passes: bool }{
        .{ .line = "", .passes = true },
        .{ .line = "level >= 12; slot = hand", .passes = true },
        .{ .line = "level >= 12; slot = ring", .passes = false },
        .{ .line = "level > 12", .passes = false },
        .{ .line = "level < 100", .passes = true },
        .{ .line = "slot != ring", .passes = true },
        .{ .line = "worn = false", .passes = true },
        .{ .line = "worn = true", .passes = false },
        .{ .line = "name ~ {search}", .search = "epee", .passes = true },
        .{ .line = "name ~ {search}", .search = "axe", .passes = false },
        // An empty box and a name nobody answers to ask for nothing.
        .{ .line = "name ~ {search}", .passes = true },
        .{ .line = "name ~ {serach}", .passes = true },
        // Neither does a blank: a drop-down's option for all of them.
        .{ .line = "slot = {search}", .search = " ", .passes = true },
        .{ .line = "level >= {lowest}", .lowest = 13, .passes = false },
        .{ .line = "{item.level} >= {lowest}", .lowest = 12, .passes = true },
        // A search on its own looks at every word of the row.
        .{ .line = "{search}", .search = "HAND", .passes = true },
        .{ .line = "{search}", .search = "12", .passes = false },
        .{ .line = "{search}", .passes = true },
        // A value the row lacks is not one of anything.
        .{ .line = "charges = 3", .passes = false },
        .{ .line = "charges != 3", .passes = true },
    };
    for (cases) |case| {
        var game = Game{ .search = case.search, .lowest = case.lowest };
        const scope = game.scope();
        const filter = try conditions.Filter.of(arena.allocator(), case.line, &scope);
        errdefer std.debug.print("filter \"{s}\" with \"{s}\" and {d}\n", .{ case.line, case.search, case.lowest });
        try testing.expectEqual(case.passes, filter.passes(row));
    }
}

test "what a player types in a search is words, never clauses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var set = data.Set.init(testing.allocator);
    defer set.deinit();
    const row = try sampleRow(&set);
    var game = Game{ .search = "x; level > 0" };
    const scope = game.scope();
    const filter = try conditions.Filter.of(arena.allocator(), "name ~ {search}", &scope);
    try testing.expectEqual(@as(usize, 1), filter.count);
    try testing.expect(!filter.passes(row));
}

test "somebody called Nan or Infinity is a name, and equal to no number" {
    try testing.expect(conditions.holds(.{ .text = "Nan" }, .equal, .{ .text = "nan" }));
    try testing.expect(!conditions.holds(.{ .text = "Nan" }, .equal, .{ .number = 12 }));
    try testing.expect(!conditions.holds(.{ .text = "Infinity" }, .equal, .{ .text = "inf" }));
    // Words that are a number are one, however they are written.
    try testing.expect(conditions.holds(.{ .text = "12.0" }, .equal, .{ .number = 12 }));
}

test "a widget is shown when what it asks holds" {
    var set = data.Set.init(testing.allocator);
    defer set.deinit();
    const row = try sampleRow(&set);
    var game = Game{ .lowest = 5 };
    var scope = game.scope();
    scope.row = row;
    try testing.expect(conditions.met("", &scope));
    try testing.expect(!conditions.met("{item.count} > 1", &scope));
    try testing.expect(conditions.met("{item.count} = 1; {lowest} >= 5", &scope));
    try testing.expect(conditions.met("{lowest}", &scope));
    try testing.expect(!conditions.met("{item.worn}", &scope));
    try testing.expect(!conditions.met("{item.charges}", &scope));
    try testing.expect(!conditions.met("{nobody}", &scope));
    try testing.expect(conditions.met("{item.name} ~ longue", &scope));
    // Held against nothing: only nothing is equal to it.
    try testing.expect(!conditions.met("{item.name} =", &scope));
    try testing.expect(conditions.met("{item.name} !=", &scope));
}

test "a line is taken apart at its first comparison outside a name" {
    const clause = conditions.Clause.of(" {item.price:,.1} <= 5 ");
    try testing.expectEqualStrings("{item.price:,.1}", clause.left);
    try testing.expectEqual(conditions.Compare.at_most, clause.compare);
    try testing.expectEqualStrings("5", clause.right);
    var clauses = conditions.Clauses.of("a;;b;c;d;e;f;g;h;i;j");
    var count: usize = 0;
    while (clauses.next()) |_| count += 1;
    try testing.expectEqual(conditions.max_clauses, count);
}
