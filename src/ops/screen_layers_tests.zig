//! **As many screens as a game needs** (docs/UI.md -> "Screens", "Layers"): a
//! screen is shown by its file's name with no list to keep, a list may be long,
//! and a pause menu stays over the windows of the game whatever was opened last.
const std = @import("std");
const kit_mod = @import("screen_test_kit.zig");
const ops_mod = @import("ops.zig");

const Session = ops_mod.Session;
const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A window over the game: a panel and one button, its layer said in the file.
const bag_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Root","components":{"Screen":{"name":"bag","pauses_world":false,"captures_input":false,"layer":"window"}}},
    \\{"id":1,"name":"Box","parent":0,"components":{"Panel":{"size":[400,300],"width_mode":"pixels","height_mode":"pixels"}}},
    \\{"id":2,"name":"Close","parent":1,"components":{"Button":{"label":"Close","size":[200,60]}}}]}
;

const pause_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Root","components":{"Screen":{"name":"pause"}}},
    \\{"id":1,"name":"Resume","parent":0,"components":{"Button":{"label":"Resume","size":[200,60]}}}]}
;

test "a screen nobody listed is shown by its file's name, listed, and checked" {
    var game = try Kit.init(&.{.{ .path = "ui/bag.json", .text = bag_json }});
    defer game.deinit();
    try game.show("bag");
    try expect(game.shown("bag"));

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const rows = try game.session.ops().getScreens(arena.allocator());
    const bag = for (rows) |row| {
        if (std.mem.eql(u8, row.name, "bag")) break row;
    } else return error.NotListed;
    try expect(bag.shown);
    try expect(!bag.show_on_start);
    try expectEqualStrings("ui/bag.json", bag.path);
    try expectEqualStrings("window", bag.layer);

    // `check` reads it like a listed one, and no longer says nothing can show it.
    const result = try game.session.ops().check(arena.allocator());
    for (result.diagnostics) |diagnostic| {
        const about = std.mem.indexOf(u8, diagnostic.path orelse "", "bag.json") != null;
        if (about or std.mem.indexOf(u8, diagnostic.message, "bag.json") != null) {
            std.debug.print("{s}\n", .{diagnostic.message});
            return error.StillAnOrphan;
        }
    }
    // A name with no file is still refused, by name, and one that leaves ui/ is no name.
    try std.testing.expectError(error.NotFound, game.session.ops().showScreen(.{ .name = "satchel" }));
    try std.testing.expectError(error.NotFound, game.session.ops().showScreen(.{ .name = "../scenes/main" }));
}

test "a scene lists thirty screens, and nine of them are up at once" {
    var rows: std.Io.Writer.Allocating = .init(allocator);
    defer rows.deinit();
    try rows.writer.writeAll("{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Game\",\"components\":{\"Screens\":{\"screens\":[");
    for (0..30) |index| {
        if (index != 0) try rows.writer.writeAll(",");
        try rows.writer.print("{{\"name\":\"window{d}\",\"path\":\"ui/bag.json\"}}", .{index});
    }
    try rows.writer.writeAll("]}}}]}");
    var game = try Kit.init(&.{
        .{ .path = "ui/bag.json", .text = bag_json },
        .{ .path = "scenes/main.json", .text = rows.written() },
    });
    defer game.deinit();
    for (0..9) |index| {
        var name: [16]u8 = undefined;
        try game.show(try std.fmt.bufPrint(&name, "window{d}", .{29 - index}));
    }
    try expectEqual(@as(usize, 9), game.session.screens.shown().len);
    try game.step(2);
}

test "a pause menu stays over a window opened after it, and keeps the input" {
    var game = try Kit.init(&.{
        .{ .path = "ui/bag.json", .text = bag_json },
        .{ .path = "ui/pause.json", .text = pause_json },
    });
    defer game.deinit();
    try game.show("pause");
    try game.show("bag");
    try game.step(1);
    const up = game.session.screens.shown();
    try expectEqualStrings("bag", up[0].name());
    try expectEqualStrings("pause", up[1].name());
    try expectEqualStrings("Resume", game.focus("pause"));
    try expectEqualStrings("pause", game.session.screens.front().?.name());
}
