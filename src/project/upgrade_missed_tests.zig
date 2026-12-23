//! **The upgrade's report never says less than it knows** (`upgrade.zig`): an
//! older zigame of which nothing ran is no side to compare with, and what one of
//! the two could not do is named, with why. The records are the JSON that a side
//! is kept as.
const std = @import("std");
const upgrade = @import("upgrade.zig");

const Allocator = std.mem.Allocator;

/// The report's words for the sides `old` and `new`, each the inside of a
/// record, and the report itself.
const Compared = struct {
    report: upgrade.Report,
    words: []const u8,

    fn says(self: Compared, wanted: []const u8) !void {
        if (std.mem.indexOf(u8, self.words, wanted) != null) return;
        std.debug.print("\"{s}\" is not in:\n{s}\n", .{ wanted, self.words });
        return error.NotSaid;
    }

    fn silentOn(self: Compared, unwanted: []const u8) !void {
        if (std.mem.indexOf(u8, self.words, unwanted) == null) return;
        std.debug.print("\"{s}\" is in:\n{s}\n", .{ unwanted, self.words });
        return error.Said;
    }
};

fn compared(arena: Allocator, old: []const u8, new: []const u8) !Compared {
    const before = upgrade.parseRecord(arena, try std.fmt.allocPrint(arena, "{{\"engine\":\"1.0.0\",{s}}}", .{old})) orelse return error.OldRecord;
    const after = upgrade.parseRecord(arena, try std.fmt.allocPrint(arena, "{{\"engine\":\"1.2.0\",{s}}}", .{new})) orelse return error.NewRecord;
    const report = try upgrade.compare(arena, std.testing.io, "1.0.0", before, after, .{});
    var words: std.Io.Writer.Allocating = .init(arena);
    try upgrade.writeWords(&words.writer, report, 10);
    return .{ .report = report, .words = words.written() };
}

/// A part that both sides did, and that is the same.
const bench =
    \\"bench":{"frames":120,"ms_per_frame":1}
;

test "upgrade report: an older zigame that is here and starts nothing is no side to compare with: one-sided, with why" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const found = try compared(arena_state.allocator(),
        \\"pictures":[{"scene":"scenes/main.json","problem":"ended by signal 4"}],
        \\"screens_problem":"ended by signal 4",
        \\"tests":{"problem":"ended by signal 4"},
        \\"replays":[{"name":"replays/a.replay","problem":"ended by signal 4"}],
        \\"bench":{"problem":"ended by signal 4"}
    ,
        \\"pictures":[{"scene":"scenes/main.json","path":"/new/000.png"}],
        \\"tests":{"cases":[{"name":"jumps","file":"tests/jump.lua","outcome":"failed","message":"too low"}]},
        \\"replays":[{"name":"replays/a.replay","digests":[1,2],"frames":2,"left_recording":1}],
        \\"bench":{"frames":120,"ms_per_frame":1}
    );
    try std.testing.expect(found.report.one_sided);
    try found.says("One-sided: 1.0.0 did not play it");
    try found.says("nothing of it ran: ended by signal 4");
    try found.says("fails on 1.2.0: too low");
    try found.says("no longer plays as it was recorded, from frame 1");
    try found.silentOn("No differences");
}

test "upgrade report: what neither could do, or only one of them, is named, and no differences is said of the rest" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Side = struct { old: []const u8, new: []const u8, says: []const []const u8 };
    const sides = [_]Side{
        .{
            .old =
            \\"tests":{"problem":"its answer did not parse"}
            ,
            .new =
            \\"tests":{"problem":"its answer did not parse"}
            ,
            .says = &.{ "neither ran the play tests", "No differences in what was compared.", "1 thing could not be compared:" },
        },
        .{
            .old =
            \\"tests":{"problem":"ended by signal 11"}
            ,
            .new =
            \\"tests":{"cases":[{"name":"jumps","outcome":"failed","message":"too low"},{"name":"runs","outcome":"passed"}]}
            ,
            .says = &.{ "fails on 1.2.0: too low", "1.0.0 could not run the play tests: ended by signal 11", "2 things could not be compared:" },
        },
        .{
            .old =
            \\"screens_problem":"ui/hud.json does not parse"
            ,
            .new =
            \\"screens":[{"name":"hud"},{"name":"title","problem":"no such font"}]
            ,
            .says = &.{ "1.2.0 could not lay it out: no such font", "1.0.0 could not say which there are: ui/hud.json does not parse" },
        },
        .{
            .old =
            \\"screens":[{"name":"hud"}]
            ,
            .new =
            \\"screens_problem":"ui/hud.json does not parse"
            ,
            .says = &.{"1.0.0 said which there are; 1.2.0 could not: ui/hud.json does not parse"},
        },
        .{
            .old =
            \\"screens":[{"name":"hud","problem":"no such font"}]
            ,
            .new =
            \\"screens":[{"name":"hud","problem":"no such font either"}]
            ,
            .says = &.{ "screen hud: neither could lay it out: no such font either", "1 thing could not be compared:" },
        },
        .{
            .old =
            \\"pictures":[{"scene":"scenes/cave.json","problem":"no such model"}]
            ,
            .new =
            \\"pictures":[{"scene":"scenes/cave.json","problem":"no such model either"}]
            ,
            .says = &.{ "scenes/cave.json: neither could draw it: no such model either", "1 thing could not be compared:" },
        },
        .{
            .old =
            \\"replays":[{"name":"replays/a.replay","problem":"it printed no digest"}]
            ,
            .new =
            \\"replays":[{"name":"replays/a.replay","digests":[1,2],"frames":2,"left_recording":1}]
            ,
            .says = &.{ "1.0.0 could not play it: it printed no digest", "no longer plays as it was recorded, from frame 1" },
        },
        .{
            .old =
            \\"replays":[{"name":"replays/a.replay","problem":"it printed no digest"}]
            ,
            .new =
            \\"replays":[{"name":"replays/a.replay","problem":"exited 1"}]
            ,
            .says = &.{"replays/a.replay: neither could play it: exited 1"},
        },
        .{
            .old =
            \\"saves":{"problem":"ended by signal 11"}
            ,
            .new =
            \\"saves":{"samples":[{"file":"tests/saves/v1.json"}]}
            ,
            .says = &.{"only 1.2.0 loaded them, as 1.0.0 could not: ended by signal 11"},
        },
        // Every scene past the most that are pictured.
        .{
            .old =
            \\"unpictured":["scenes/a.json","scenes/b.json","scenes/c.json","scenes/d.json","scenes/e.json","scenes/f.json","scenes/g.json"]
            ,
            .new =
            \\"unpictured":["scenes/a.json","scenes/b.json","scenes/c.json","scenes/d.json","scenes/e.json","scenes/f.json","scenes/g.json"]
            ,
            .says = &.{ "7 scenes past the first 0 were not pictured: scenes/a.json, scenes/b.json, scenes/c.json, scenes/d.json, scenes/e.json and 2 more", "7 things could not be compared:" },
        },
    };
    for (sides) |side| {
        const found = try compared(arena, try std.mem.concat(arena, u8, &.{ bench, ",", side.old }), try std.mem.concat(arena, u8, &.{ bench, ",", side.new }));
        try std.testing.expect(!found.report.one_sided);
        for (side.says) |wanted| try found.says(wanted);
        try found.silentOn("No differences.");
    }
    // The bench is all that is left to say it of.
    const found = try compared(arena,
        \\"bench":{"problem":"ended by signal 11"},"screens":[{"name":"hud"}]
    ,
        \\"bench":{"problem":"it took longer than 300 s and was stopped"},"screens":[{"name":"hud"}]
    );
    try found.says("neither ran it, so speed and memory are not compared: it took longer than 300 s and was stopped");
    // With everything compared it is said as it always was.
    try (try compared(arena, bench, bench)).says("No differences.");
}

test "upgrade report: two tests of a file with one name are told apart by their order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const passes =
        \\{"name":"the hero stands","file":"tests/play.lua","outcome":"passed"}
    ;
    const fails =
        \\{"name":"the hero stands","file":"tests/play.lua","outcome":"failed","message":"it fell"}
    ;
    const both = try std.fmt.allocPrint(arena, "\"tests\":{{\"cases\":[{s},{s}]}}", .{ passes, passes });
    const second = try compared(arena, both, try std.fmt.allocPrint(arena, "\"tests\":{{\"cases\":[{s},{s}]}}", .{ passes, fails }));
    try second.says("passed on 1.0.0, fails on 1.2.0: it fell");
    try second.says("Compared: 0 pictures, 0 screens, 2 tests");
    // And one that only the new version has.
    const third = try compared(arena, both, try std.fmt.allocPrint(arena, "\"tests\":{{\"cases\":[{s},{s},{s}]}}", .{ passes, passes, fails }));
    try third.says("the hero stands: fails on 1.2.0: it fell");
    // One that is gone is said too.
    const gone = try compared(arena, both, try std.fmt.allocPrint(arena, "\"tests\":{{\"cases\":[{s}]}}", .{passes}));
    try std.testing.expectEqual(1, gone.report.real());
}
