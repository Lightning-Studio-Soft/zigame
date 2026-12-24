//! What `screen check` says to write, written: it has to come to an end (`ui/screen_rules.zig`).
const std = @import("std");
const kit_mod = @import("screen_test_kit.zig");
const Session = @import("ops.zig").Session;

const Allocator = std.mem.Allocator;
const Kit = kit_mod.Kit;
const Value = std.json.Value;
const allocator = std.testing.allocator;

const scene = kit_mod.gameScene(
    \\"Screens":{"screens":[{"name":"m"}]},"Script":{"path":"scripts/game.lua"},"Variables":{"vars":[{"name":"ready","kind":"flag"}]}
);
const game_lua =
    \\function on_start()
    \\  local goods = {}
    \\  for index = 1, 40 do goods[index] = { id = index, name = "Thing " .. index } end
    \\  zigame.ui.set_items("goods", goods)
    \\end
;
const box = "{\"id\":1,\"name\":\"Box\",\"parent\":0,\"components\":{\"Panel\":{\"layout\":\"column\",\"justify\":\"start\",\"gap\":12,\"size\":[640,560],\"width_mode\":\"pixels\",\"height_mode\":\"pixels\"}}}";
const leave = "{\"id\":9,\"name\":\"Leave\",\"parent\":1,\"components\":{\"Button\":{\"label\":\"@leave\",\"size\":[260,60],\"width_mode\":\"fit\",\"reactions\":[{\"on\":\"click\",\"do\":\"hide_screen\"}]}}}";

/// The most changes a screen of these tests takes.
const max_rounds: usize = 8;

/// A screen with one mistake, and how it ends for somebody who writes what they are told:
/// with nothing left to say, or with words only a person can shorten.
fn expectEnds(comptime entities: []const u8, end: enum { clean, words }) !void {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = scene },
        .{ .path = "scripts/game.lua", .text = game_lua },
        .{ .path = "ui/m.json", .text = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"M\",\"components\":{\"Screen\":{}}}," ++ entities ++ "]}" },
        .{ .path = "strings.json", .text = "{\"leave\":\"Leave\",\"page\":\"Page\",\"sound\":\"Sound\",\"ready\":\"Ready\",\"invert\":\"Invert the camera\"}" },
        .{ .path = "strings.de.json", .text = "{\"leave\":\"Zurueck zum Spiel\",\"page\":\"Ausruestung\",\"sound\":\"Lautstaerke\",\"ready\":\"Ich bin jetzt bereit\",\"invert\":\"Kamerasteuerung umkehren\"}" },
    });
    defer kit.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var file = try std.json.parseFromSliceLeaky(Value, arena, "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"M\",\"components\":{\"Screen\":{}}}," ++ entities ++ "]}", .{});
    var trail: std.ArrayList(u8) = .empty;
    errdefer std.debug.print("{s}\n", .{trail.items});
    for (0..max_rounds) |_| {
        const checked = try kit.session.ops().screenCheck(allocator, .{ .screen = "m" });
        defer Session.freeScreenCheck(allocator, checked);
        var has_written = false;
        for (checked.faults) |fault| {
            const line = try std.fmt.allocPrint(arena, "{s} {s}: {s} -> {s}\n", .{ fault.rule, fault.widget, fault.message, fault.fix });
            const is_again = std.mem.indexOf(u8, trail.items, line) != null;
            try trail.appendSlice(arena, line);
            if (fault.message.len == 0 or fault.fix.len == 0) return error.NothingIsSaid;
            if (has_written or !try write(arena, &file, fault.widget, fault.fix)) continue;
            // The very thing that was written a round ago.
            if (is_again) return error.GoesInCircles;
            has_written = true;
        }
        if (!has_written) {
            const has_ended: @TypeOf(end) = if (checked.faults.len == 0) .clean else .words;
            return std.testing.expectEqual(end, has_ended);
        }
        try trail.appendSlice(arena, "  and that is written\n");
        try kit.save("ui/m.json", try std.json.Stringify.valueAlloc(arena, file, .{}));
    }
    return error.NeverEnds;
}

/// Put the first thing a fix says into the file: `in its Button: "size": [280, 60], or …`.
/// False when it is nothing a program can write.
fn write(arena: Allocator, file: *Value, widget: []const u8, fix: []const u8) !bool {
    const start = "in its ";
    if (!std.mem.startsWith(u8, fix, start)) return false;
    const colon = std.mem.indexOf(u8, fix, ": ") orelse return false;
    const component = fix[start.len..colon];
    const said = fix[colon + 2 ..];
    var end = said.len;
    const fields = while (true) {
        const text = try std.fmt.allocPrint(arena, "{{{s}}}", .{said[0..end]});
        if (std.json.parseFromSliceLeaky(Value, arena, text, .{})) |found| break found else |_| {}
        end = std.mem.lastIndexOf(u8, said[0..end], ", ") orelse return false;
    };
    for (file.object.getPtr("entities").?.array.items) |*entity| {
        const name = entity.object.get("name").?.string;
        // `Name in a row of Goods`: what is said of the list is written there.
        if (!std.mem.startsWith(u8, widget, name) and !std.mem.endsWith(u8, widget, name)) continue;
        const written = entity.object.getPtr("components").?.object.getPtr(component) orelse continue;
        var each = fields.object.iterator();
        while (each.next()) |field| try written.object.put(arena, field.key_ptr.*, field.value_ptr.*);
        return true;
    }
    return error.NoSuchWidget;
}

test "ops.screen_fixes: a tick box whose words are a hair too wide is told so, or not told at all" {
    try expectEnds(box ++ "," ++ leave ++
        \\,{"id":2,"name":"Turn","parent":1,"components":{"Toggle":{"label":"@invert","bind":"ready","size":[240,50],"width_mode":"pixels","height_mode":"pixels"}}}
    , .clean);
    // What was once said to write, and then found wrong with no word of what.
    inline for (.{ "424", "426", "428", "430", "432", "434" }) |wide| try expectEnds(box ++ "," ++ leave ++
        ",{\"id\":2,\"name\":\"Turn\",\"parent\":1,\"components\":{\"Toggle\":{\"label\":\"@invert\",\"bind\":\"ready\",\"size\":[" ++ wide ++ ",50],\"width_mode\":\"pixels\",\"height_mode\":\"pixels\"}}}", .clean);
}

test "ops.screen_fixes: what is wider than its room is told a size that fits into it" {
    try expectEnds(
        \\{"id":1,"name":"Box","parent":0,"components":{"Panel":{"size":[500,400],"width_mode":"pixels","height_mode":"pixels"}}},
        \\{"id":2,"name":"Title","parent":1,"components":{"Text":{"text":"The quest of the long road","size":[900,60],"width_mode":"pixels","height_mode":"pixels"}}},
        \\{"id":3,"name":"Go","parent":1,"components":{"Button":{"label":"Go","anchor":"bottom","pivot":"bottom","size":[260,60],"reactions":[{"on":"click","do":"hide_screen"}]}}}
    , .clean);
    try expectEnds(
        \\{"id":1,"name":"Go","parent":0,"components":{"Button":{"label":"Go","size":[1600,60],"reactions":[{"on":"click","do":"hide_screen"}]}}}
    , .clean);
}

test "ops.screen_fixes: rows too low for their words are told of the rows, whether one can choose them or not" {
    inline for (.{ "one", "none" }) |select| try expectEnds(box ++ "," ++ leave ++
        ",{\"id\":2,\"name\":\"Goods\",\"parent\":1,\"components\":{\"List\":{\"items\":\"goods\",\"select\":\"" ++ select ++ "\",\"row_height\":20,\"size\":[100,380],\"width_mode\":\"percent\",\"height_mode\":\"pixels\"}}}" ++
        ",{\"id\":3,\"name\":\"Name\",\"parent\":2,\"components\":{\"Text\":{\"text\":\"{item.name}\",\"text_size\":28,\"size\":[100,40],\"width_mode\":\"percent\",\"height_mode\":\"pixels\"}}}", .clean);
}

test "ops.screen_fixes: tabs with more words than their panel is wide are not told to be wider than it" {
    try expectEnds(box ++ "," ++ leave ++
        \\,{"id":2,"name":"Pages","parent":1,"components":{"Tabs":{"bind":"screen.page","tabs":[{"label":"@page","value":"page"},{"label":"@sound","value":"sound"},{"label":"@ready","value":"ready"},{"label":"@invert","value":"invert"}],"size":[560,50],"width_mode":"pixels","height_mode":"pixels"}}}
    , .clean);
}

test "ops.screen_fixes: a line too long for any window ends with a person who shortens it" {
    try expectEnds(box ++ "," ++ leave ++
        \\,{"id":2,"name":"Buy","parent":1,"components":{"Button":{"label":"A button that says all there is to say of the sword that was forged in the first age of the world","size":[190,60]}}}
    , .words);
}
