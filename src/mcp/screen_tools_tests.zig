//! What the agent is told of a game's screens (docs/UI.md -> "Measuring a
//! screen"), through the tools it calls.
const std = @import("std");
const tools = @import("tools.zig");
const answer_budget = @import("answer_budget.zig");
const kit_mod = @import("../ops/screen_test_kit.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The text of a tool's answer.
fn call(ctx: tools.Context, name: []const u8, arguments_json: []const u8) ![]const u8 {
    const arguments = try std.json.parseFromSlice(std.json.Value, ctx.arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(ctx, name, arguments.value.object, &out, &problem);
    const reply = try std.json.parseFromSlice(std.json.Value, ctx.arena, document.written(), .{});
    return reply.value.object.get("content").?.array.items[0].object.get("text").?.string;
}

test "mcp.screen_tools: a list of 300 rows is a line about it and one of its rows" {
    var kit = try kit_mod.Kit.init(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Script\":{\"path\":\"scripts/bag.lua\"}") },
        .{ .path = "scripts/bag.lua", .text =
        \\function on_start(self)
        \\  local rows = {}
        \\  for index = 1, 300 do rows[index] = { id = "thing" .. index, name = "Thing " .. index, kind = index % 3 == 0 and "gem" or "tool" } end
        \\  zigame.ui.set_items("bag", rows)
        \\end
        },
        .{ .path = "ui/bag.json", .text =
        \\{"zigame_scene":1,"entities":[
        \\ {"id":0,"name":"Goods","components":{"List":{"items":"bag","filter":"kind == gem","sort":"-name","row_height":40,"size":[600,400],
        \\   "width_mode":"pixels","height_mode":"pixels"}}},
        \\ {"id":1,"name":"Name","parent":0,"components":{"Text":{"text":"{item.name}","size":[100,40],"height_mode":"pixels"}}}
        \\]}
        },
    });
    defer kit.deinit();
    try kit.show("bag");
    try kit.step(2);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const ctx: tools.Context = .{ .arena = arena_state.allocator(), .io = std.testing.io, .ops = kit.session.ops(), .project_dir = kit.root };

    const answer = try call(ctx, "screen_layout", "{\"screen\":\"bag\"}");
    try expect(answer.len < answer_budget.ceiling);
    const laid = (try std.json.parseFromSlice(std.json.Value, ctx.arena, answer, .{})).value.object;
    const list = laid.get("lists").?.array.items[0].object;
    try std.testing.expectEqualStrings("Goods", list.get("name").?.string);
    try std.testing.expectEqualStrings("bag", list.get("items").?.string);
    try std.testing.expectEqualStrings("-name", list.get("sort").?.string);
    try expectEqual(@as(i64, 300), list.get("rows").?.integer);
    try expectEqual(@as(i64, 100), list.get("shown").?.integer);
    try expectEqual(@as(i64, 1), list.get("first").?.integer);
    const in_sight = list.get("last").?.integer;
    try expectEqual(@as(i64, 9), in_sight);
    try expectEqual(@as(usize, 1), rowsNamed(laid, "Name"));

    const every = try call(ctx, "screen_layout", "{\"screen\":\"bag\",\"detail\":true}");
    const whole = (try std.json.parseFromSlice(std.json.Value, ctx.arena, every, .{})).value.object;
    try expectEqual(@as(usize, @intCast(in_sight)), rowsNamed(whole, "Name"));
}

/// How many widgets called `name` the answer holds, each in a row of its own.
fn rowsNamed(laid: std.json.ObjectMap, name: []const u8) usize {
    var count: usize = 0;
    var last: i64 = 0;
    for (laid.get("widgets").?.array.items) |widget| {
        if (!std.mem.eql(u8, widget.object.get("name").?.string, name)) continue;
        const row = widget.object.get("row") orelse continue;
        if (row.integer <= last) continue;
        last = row.integer;
        count += 1;
    }
    return count;
}

test "mcp.screen_tools: a game's lines are read, written and measured in any of its languages" {
    var kit = try kit_mod.Kit.init(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[]}") },
        .{ .path = "strings.json", .text = "{\"play\":\"Play\"}" },
        .{ .path = "ui/menu.json", .text = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Play\",\"components\":{\"Button\":{\"label\":\"@play\"}}}]}" },
    });
    defer kit.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const ctx: tools.Context = .{ .arena = arena_state.allocator(), .io = std.testing.io, .ops = kit.session.ops(), .project_dir = kit.root };

    _ = try call(ctx, "set_string", "{\"key\":\"play\",\"value\":\"Jetzt spielen\",\"language\":\"de\"}");
    try expect(std.mem.indexOf(u8, try call(ctx, "get_strings", "{\"language\":\"de\"}"), "Jetzt spielen") != null);
    try expect(std.mem.indexOf(u8, try call(ctx, "get_strings", "{}"), "Jetzt") == null);
    try expect(std.mem.indexOf(u8, try call(ctx, "screen_layout", "{\"screen\":\"menu\",\"language\":\"de\"}"), "Jetzt spielen") != null);
    try expect(std.mem.indexOf(u8, try call(ctx, "screen_layout", "{\"screen\":\"menu\"}"), "\"Play\"") != null);
}

test "mcp.screen_tools: what is wrong with a game's screens is told the worst first, within the answer's room, and all of it on request" {
    // Forty buttons on one another, each with words that nobody can read, on three shelves.
    var screen: std.ArrayList(u8) = .empty;
    defer screen.deinit(allocator);
    try screen.appendSlice(allocator, "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Crowded\",\"components\":{\"Screen\":{}}}");
    for (1..4) |index| try screen.print(allocator, ",{{\"id\":{d},\"name\":\"Shelf {d}\",\"parent\":0,\"components\":{{\"Panel\":{{\"color\":\"none\",\"offset\":[0,{d}],\"size\":[100,20],\"padding\":0}}}}}}", .{ index, index, index * 200 });
    for (4..44) |index| try screen.print(allocator, ",{{\"id\":{d},\"name\":\"Choice {d}\",\"parent\":{d},\"components\":{{\"Button\":{{\"label\":\"Choice number {d}\",\"text_color\":\"#2{d}2{d}2a\",\"color\":\"#202020\",\"offset\":[{d},0],\"size\":[300,60]}}}}}}", .{ index, index, 1 + index % 3, index, index % 10, index % 10, index * 20 });
    try screen.appendSlice(allocator, "]}");
    var kit = try kit_mod.Kit.init(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[{\"name\":\"crowded\"}]}") },
        .{ .path = "ui/crowded.json", .text = screen.items },
    });
    defer kit.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const ctx: tools.Context = .{ .arena = arena_state.allocator(), .io = std.testing.io, .ops = kit.session.ops(), .project_dir = kit.root };

    const answer = try call(ctx, "screen_check", "{\"screen\":\"crowded\",\"sizes\":[\"1920x1080\"],\"language\":\"en\"}");
    errdefer std.debug.print("{d} characters:\n{s}\n", .{ answer.len, answer });
    try expect(answer.len < answer_budget.ceiling);
    const checked = (try std.json.parseFromSlice(std.json.Value, ctx.arena, answer, .{})).value.object;
    try std.testing.expectEqualStrings("1 screen (crowded) at 1920x1080 in en", checked.get("checked").?.string);
    const errors = checked.get("errors").?.integer;
    const warnings = checked.get("warnings").?.integer;
    try expect(errors >= 30 and warnings >= 1);
    const told = checked.get("faults").?.array.items;
    try expect(told.len > 3 and told.len < errors);
    for (told) |fault| {
        try std.testing.expectEqualStrings("error", fault.object.get("severity").?.string);
        try std.testing.expectEqualStrings("ui/crowded.json", fault.object.get("file").?.string);
        try expect(fault.object.get("fix").?.string.len != 0);
    }
    try expect(std.mem.indexOf(u8, checked.get("more").?.string, "detail: true") != null);

    const whole = (try std.json.parseFromSlice(std.json.Value, ctx.arena, try call(ctx, "screen_check", "{\"screen\":\"crowded\",\"sizes\":[\"1920x1080\"],\"language\":\"en\",\"detail\":true}"), .{})).value.object;
    try expectEqual(errors + warnings, @as(i64, @intCast(whole.get("faults").?.array.items.len)));
    try expect(whole.get("more") == null);

    // A window that is no window is refused in words.
    try std.testing.expectError(error.InvalidParams, call(ctx, "screen_check", "{\"sizes\":[\"wide\"]}"));
    try expect(std.mem.startsWith(u8, try call(ctx, "screen_check", "{\"screen\":\"nowhere\"}"), "NotFound"));
}
