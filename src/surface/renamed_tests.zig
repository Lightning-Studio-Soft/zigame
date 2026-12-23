//! What the surface makes of a rename (docs/PROJECT_FORMAT.md -> "When a name
//! changes"): with the old name still taken it takes nothing away, and without
//! it is gone. The renames are made up.
const std = @import("std");
const api = @import("../ops/api.zig");
const args = @import("../cli/args.zig");
const component_meta = @import("../ecs/component_meta.zig");
const old_keys = @import("../project/old_keys.zig");
const renamed_fixture = @import("../ecs/renamed_fixture.zig");
const compare = @import("compare.zig");
const surface = @import("surface.zig");

const testing = std.testing;
const since = "1.2.0";

const tools = [_]api.Tool{.{
    .name = "advance_ticks",
    .description = "",
    .input_schema =
    \\{"type":"object","required":["count"],"properties":{"count":{"type":"integer"},"pace":{"type":"string","enum":["quick","real"],"default":"quick"}}}
    ,
    .mutates = true,
    .was = &.{.{ .name = "advance_frames", .since = since }},
    .old_arguments = &.{.{ .word = "frames", .now = "count", .since = since }},
    .old_words = &.{.{ .argument = "pace", .word = "fast", .now = "quick", .since = since }},
}};
const lines = [_]args.UsageLine{.{
    .syntax = "zigame scene <dir> move|rotate <id> [--absolute] [--space world|local]",
    .old_commands = &.{.{ .word = "scene shift", .now = "scene move", .since = since }},
    .old_flags = &.{ .{ .word = "--frame", .now = "--space", .since = since }, .{ .word = "--space=global", .now = "--space=world", .since = since } },
}};

/// What these tables were before every rename, as an older release's file has it.
const before =
    "component Clasp\n" ++
    "field Clasp.range\ttype=number\tmin=0\tmax=100\tdefault=1.5\n" ++
    "field Clasp.shape\ttype=string\tvalues=cube|ball\tdefault=\"ball\"\n" ++
    "field Clasp.digits\ttype=array\tmax_items=4\n" ++
    "field Clasp.digits[]\ttype=object\n" ++
    "field Clasp.digits[].width\ttype=number\n" ++
    "field Clasp.digits[].shape\ttype=string\tvalues=cube|ball\n" ++
    "tool advance_frames\n" ++
    "arg advance_frames.frames\ttype=integer\trequired=true\n" ++
    "arg advance_frames.pace\ttype=string\tvalues=fast|real\tdefault=\"fast\"\n" ++
    "command scene\ncommand scene shift\ncommand scene rotate\n" ++
    "flag scene shift --absolute\n" ++
    "flag scene shift --frame\n" ++
    "flag scene shift --frame\tvalues=global|local\n" ++
    "flag scene rotate --frame\tvalues=global|local\n";

fn after(arena: std.mem.Allocator, tables: surface.Tables) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try surface.writeTables(arena, &out.writer, tables);
    return out.written();
}

fn said(arena: std.mem.Allocator, changes: []const compare.Change, kind: compare.Kind) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (changes) |change| if (change.kind == kind) try out.print(arena, "{s} {s}\n", .{ change.name, change.what });
    return out.items;
}

test "surface renamed: a component, a field, a table, a word, a tool, an argument, a command and a flag whose old name is taken break nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now = try after(arena, .{ .metas = &.{renamed_fixture.grip}, .tools = &tools, .lines = &lines });
    const changes = try compare.compare(arena, before, now);
    try testing.expectEqualStrings("", try said(arena, changes, .breaks));
    const adds = try said(arena, changes, .adds);
    try testing.expect(std.mem.indexOf(u8, adds, "old component Clasp is component Grip now, and still taken\n") != null);
    // Neither the new name of an old thing nor an argument it always asked for is news.
    try testing.expect(std.mem.indexOf(u8, adds, "component Grip is new") == null);
    try testing.expect(std.mem.indexOf(u8, adds, "advance_ticks.count is new") == null);
}

test "surface renamed: with no old name beside it each is gone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.ArrayList(u8) = .empty;
    var each = std.mem.tokenizeScalar(u8, try after(arena, .{ .metas = &.{renamed_fixture.grip}, .tools = &tools, .lines = &lines }), '\n');
    while (each.next()) |line| if (!std.mem.startsWith(u8, line, "old ")) try out.print(arena, "{s}\n", .{line});
    try testing.expectEqualStrings(
        \\component Clasp is gone
        \\tool advance_frames is gone
        \\command scene shift is gone
        \\flag scene rotate --frame is gone
        \\
    , try said(arena, try compare.compare(arena, before, out.items), .breaks));
}

test "surface renamed: an old name that is dropped later breaks who still says it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = "component Grip\nold component Clasp\tnow=component Grip\tsince=1.2.0\n";
    try testing.expectEqualStrings("old component Clasp is no longer taken\n", try said(arena, try compare.compare(arena, first, "component Grip\n"), .breaks));
    // Renamed again, both old names lead to the newest.
    const again = "component Hold\nold component Clasp\tnow=component Hold\tsince=1.2.0\nold component Grip\tnow=component Hold\tsince=1.3.0\n";
    try testing.expectEqualStrings("", try said(arena, try compare.compare(arena, first, again), .breaks));
    // Two that point at each other end.
    const round = "old component Clasp\tnow=component Grip\nold component Grip\tnow=component Clasp\n";
    try testing.expectEqualStrings("component Clasp is gone\n", try said(arena, try compare.compare(arena, "component Clasp\n", round), .breaks));
}

test "surface renamed: a project.json key by its old name is the new one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const keys = [_]old_keys.OldKey{.{ .path = "window.fullscreen", .now = "full_screen", .since = since }};
    const names = try after(arena, .{ .keys = &keys });
    try testing.expectEqualStrings("old project window.fullscreen\tnow=project window.full_screen\tsince=1.2.0\n", names);
    const old = "project window\ttype=object\nproject window.fullscreen\ttype=boolean\tdefault=false\n";
    const now = try std.mem.concat(arena, u8, &.{ "project window\ttype=object\nproject window.full_screen\ttype=boolean\tdefault=false\n", names });
    try testing.expectEqualStrings("", try said(arena, try compare.compare(arena, old, now), .breaks));
    const other = try std.mem.concat(arena, u8, &.{ "project window\ttype=object\nproject window.full_screen\ttype=boolean\tdefault=true\n", names });
    try testing.expectEqualStrings("project window.fullscreen its default went from false to true\n", try said(arena, try compare.compare(arena, old, other), .breaks));
}
