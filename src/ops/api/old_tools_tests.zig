//! A renamed tool, argument or argument word keeps its old name
//! (docs/PROJECT_FORMAT.md -> "When a name changes"). Nothing real is renamed:
//! `advance_ticks` is a made-up row of the table.
const std = @import("std");
const api = @import("../api.zig");
const old_name = @import("../../ecs/old_name.zig");
const tool_table = @import("tool_table.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const made_up = [_]api.Tool{.{
    .name = "advance_ticks",
    .description = "Run the simulation a number of ticks.",
    .input_schema =
    \\{"type":"object","properties":{"count":{"type":"integer"},"pace":{"type":"string","enum":["quick","real"]}}}
    ,
    .mutates = true,
    .was = &.{ .{ .name = "advance_frames", .since = "1.2.0" }, .{ .name = "run_frames", .since = "1.1.0" } },
    .old_arguments = &.{.{ .word = "frames", .now = "count", .since = "1.2.0" }},
    .old_words = &.{.{ .argument = "pace", .word = "fast", .now = "quick", .since = "1.3.0" }},
}};

fn said(arena: std.mem.Allocator, heard: *const old_name.Heard) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    for (heard.uses()) |use| try out.writer.print("{f}\n", .{use});
    return out.written();
}

test "old_tools: a call by an old tool name and old argument names is the call of today, and says each once" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pretended = tool_table.pretend(&made_up);
    defer _ = tool_table.pretend(pretended);

    var heard: old_name.Heard = .{};
    const before = old_name.listen(&heard);
    defer _ = old_name.listen(before);

    const tool = api.findTool("advance_frames").?;
    try expectEqualStrings("advance_ticks", tool.name);
    const given = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"frames\":30,\"pace\":\"fast\",\"scene\":\"main\"}", .{});
    const now = (try api.toolArgumentsToday(arena, tool, given.object)).?;
    try expectEqual(@as(i64, 30), now.get("count").?.integer);
    try expect(!now.contains("frames"));
    try expectEqualStrings("quick", now.get("pace").?.string);
    try expectEqualStrings("main", now.get("scene").?.string);
    // The caller's own arguments are as they were.
    try expect(given.object.contains("frames"));

    // The same call again says nothing new.
    _ = api.findTool("advance_frames");
    _ = try api.toolArgumentsToday(arena, tool, given.object);
    try expectEqualStrings(
        \\the tool advance_frames is called advance_ticks since zigame 1.2.0
        \\advance_ticks's argument "frames" is called "count" since zigame 1.2.0
        \\pace's word "fast" is "quick" since zigame 1.3.0
        \\
    , try said(arena, &heard));

    // The name before that one too.
    try expectEqualStrings("advance_ticks", api.findTool("run_frames").?.name);
}

test "old_tools: today's names are found first, are told to nobody and cost no copy" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pretended = tool_table.pretend(&made_up);
    defer _ = tool_table.pretend(pretended);

    var heard: old_name.Heard = .{};
    const before = old_name.listen(&heard);
    defer _ = old_name.listen(before);

    const tool = api.findTool("advance_ticks").?;
    const given = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"count\":30,\"pace\":\"quick\"}", .{});
    const now = (try api.toolArgumentsToday(std.testing.failing_allocator, tool, given.object)).?;
    try expectEqual(@as(i64, 30), now.get("count").?.integer);
    try expect(try api.toolArgumentsToday(std.testing.failing_allocator, tool, null) == null);
    for (api.tools) |real| try expectEqualStrings(real.name, api.findTool(real.name).?.name);
    try expect(api.findTool("no_such_tool") == null);
    // A rule or a list asks what a name is today without being told off for it.
    try expectEqualStrings("advance_ticks", api.toolNameToday("advance_frames"));
    try expectEqualStrings("no_such_tool", api.toolNameToday("no_such_tool"));
    try expectEqual(@as(usize, 0), heard.uses().len);
}

test "old_tools: of an argument said by both its names the new one is read" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const given = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"frames\":30,\"count\":4}", .{});
    const now = (try api.toolArgumentsToday(arena, &made_up[0], given.object)).?;
    try expectEqual(@as(i64, 4), now.get("count").?.integer);
    try expect(!now.contains("frames"));
}

/// What is wrong with a row's old names: they are only good while the names
/// they stand for are in the tool's schema, and the old ones are not.
fn problem(arena: std.mem.Allocator, tool: api.Tool) !?[]const u8 {
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena, tool.input_schema, .{});
    const properties = if (schema.object.get("properties")) |listed| listed.object else std.json.ObjectMap.empty;
    for (tool.old_arguments) |old| {
        if (!properties.contains(old.now)) return try std.fmt.allocPrint(arena, "{s}: \"{s}\" became \"{s}\", which its schema has not", .{ tool.name, old.word, old.now });
        if (properties.contains(old.word)) return try std.fmt.allocPrint(arena, "{s}: \"{s}\" is still an argument, so it is no old name", .{ tool.name, old.word });
    }
    for (tool.old_words) |old| {
        const argument = properties.get(old.argument) orelse
            return try std.fmt.allocPrint(arena, "{s}: \"{s}\" is no argument of it", .{ tool.name, old.argument });
        const words = argument.object.get("enum") orelse continue;
        var there = false;
        for (words.array.items) |word| {
            there = there or std.mem.eql(u8, word.string, old.now);
            if (std.mem.eql(u8, word.string, old.word)) return try std.fmt.allocPrint(arena, "{s}: {s}'s \"{s}\" is still a word", .{ tool.name, old.argument, old.word });
        }
        if (!there) return try std.fmt.allocPrint(arena, "{s}: {s} has no word \"{s}\"", .{ tool.name, old.argument, old.now });
    }
    return null;
}

test "old_tools: every old name in the table stands for one the tool's schema has" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (api.tools ++ made_up) |tool| if (try problem(arena, tool)) |text| {
        std.debug.print("{s}\n", .{text});
        return error.OldNameOfNothing;
    };
    // …and the look finds one that does not.
    var wrong = made_up[0];
    wrong.old_arguments = &.{.{ .word = "frames", .now = "ticks", .since = "1.2.0" }};
    try expectEqualStrings("advance_ticks: \"frames\" became \"ticks\", which its schema has not", (try problem(arena, wrong)).?);
    wrong.old_arguments = &.{.{ .word = "pace", .now = "count", .since = "1.2.0" }};
    try expectEqualStrings("advance_ticks: \"pace\" is still an argument, so it is no old name", (try problem(arena, wrong)).?);
    wrong.old_arguments = &.{};
    wrong.old_words = &.{.{ .argument = "pace", .word = "fast", .now = "brisk", .since = "1.2.0" }};
    try expectEqualStrings("advance_ticks: pace has no word \"brisk\"", (try problem(arena, wrong)).?);
}
