const std = @import("std");
const compare = @import("compare.zig");
const releases = @import("releases.zig");
const surface = @import("surface.zig");
const version = @import("../version.zig");
const whole = @import("whole.zig");

const testing = std.testing;

fn expectLine(text: []const u8, line: []const u8) !void {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |each| if (std.mem.eql(u8, each, line)) return;
    std.debug.print("no line `{s}`\n", .{line});
    return error.TestExpectedEqual;
}

test "surface: a component, a tool, a command, a script's names and project.json are each in it" {
    const text = try whole.text(testing.allocator);
    defer testing.allocator.free(text);
    try expectLine(text, "component Transform");
    try expectLine(text, "field Terrain.size\ttype=number\tmin=0.1\tmax=100000\tdefault=64");
    try expectLine(text, "tool get_entity");
    try expectLine(text, "arg get_entity.entity\ttype=integer\trequired=true");
    try expectLine(text, "command scene move");
    try expectLine(text, "command scene rotate");
    try expectLine(text, "flag scene move --absolute");
    try expectLine(text, "flag scene move --space\tvalues=world|local");
    try expectLine(text, "command editor");
    try expectLine(text, "flag check-creature --entity");
    try expectLine(text, "flag check-creature --questions");
    try expectLine(text, "flag aside restore --json");
    try expectLine(text, "flag aside delete --json");
    try expectLine(text, "lua zigame.world.find\ttype=function");
    try expectLine(text, "lua entity:set_position\ttype=function");
    try expectLine(text, "lua handle:cancel\ttype=function");
    try expectLine(text, "lua math.sin\ttype=function");
    try expectLine(text, "project window.width\ttype=integer\tdefault=1280");
    try expectLine(text, "format scene\tversion=1");
    try expectLine(text, "shader light_radiance\tkind=fn\tparameters=(GpuLight, vec3<f32>)\tresult=vec3<f32>");
    try expectLine(text, "shader Surface.uv\ttype=vec2<f32>");
}

test "surface: two builds of one engine write the same text, whose lines are sorted and say each name once" {
    const one = try whole.text(testing.allocator);
    defer testing.allocator.free(one);
    const two = try whole.text(testing.allocator);
    defer testing.allocator.free(two);
    try testing.expectEqualStrings(one, two);
    var lines = std.mem.tokenizeScalar(u8, one, '\n');
    var last: []const u8 = "";
    while (lines.next()) |line| : (last = line) try testing.expect(std.mem.lessThan(u8, last, line));
}

test "surface: this engine has everything each release of its major version had" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now = try whole.text(arena);
    var broken: usize = 0;
    for (releases.all) |release| {
        if (!releases.holds(version.semantic, release)) continue;
        const changes = try compare.compare(arena, release.surface, now);
        for (changes) |change| {
            if (change.kind != .breaks) continue;
            broken += 1;
            std.debug.print("since {s}: {s} {s}\n", .{ release.version, change.name, change.what });
        }
        for (compare.advice(changes)) |sentence| std.debug.print("{s}", .{sentence});
    }
    if (broken != 0) return error.PublicSurfaceBroken;
}

test "surface: the version this engine says it is has its surface frozen" {
    // A pre-release freezes nothing: the release it leads to does.
    if (!releases.freezes(version.semantic)) return error.SkipZigTest;
    for (releases.all) |release| {
        if (std.mem.eql(u8, release.version, version.engine)) return testing.expect(release.surface.len != 0);
    }
    std.debug.print("src/surface/{s}.txt is missing: `tools/zig build surface -- release`\n", .{version.engine});
    return error.ReleaseSurfaceMissing;
}

test "surface: a pre-release freezes no surface and makes no museum game; the release it leads to does" {
    try testing.expect(!releases.freezes(try std.SemanticVersion.parse("1.1.0-rc.1")));
    try testing.expect(!releases.freezes(try std.SemanticVersion.parse("2.0.0-beta")));
    try testing.expect(releases.freezes(try std.SemanticVersion.parse("1.1.0")));
    // Nothing frozen here is one: its file would hold the release after it to names it may still drop.
    for (releases.all) |release| try testing.expect(releases.freezes(try std.SemanticVersion.parse(release.version)));
}

/// What `compare` says breaks from `old` to `new`, one `name what` a line.
fn breaks(arena: std.mem.Allocator, old: []const u8, new: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try compare.compare(arena, old, new)) |change| {
        if (change.kind != .breaks) continue;
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "{s} {s}\n", .{ change.name, change.what }));
    }
    return out.items;
}

fn expectBreaks(expected: []const u8, old: []const u8, new: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(expected, try breaks(arena_state.allocator(), old, new));
}

test "surface compare: a name gone breaks, and its parts are not named again" {
    const light = "component Light\nfield Light.range\ttype=number\ntool ping\n";
    try expectBreaks("component Light is gone\n", light, "tool ping\n");
    try expectBreaks("field Light.range is gone\n", light, "component Light\ntool ping\n");
    try expectBreaks("command scene is gone\n", "command scene\ncommand scene move\nflag scene move --absolute\n", "");
}

test "surface compare: another default, type, word or version breaks" {
    try expectBreaks("field A.b its default went from 1 to 2\n", "field A.b\tdefault=1\n", "field A.b\tdefault=2\n");
    try expectBreaks("field A.b no longer takes the type string\n", "field A.b\ttype=string\n", "field A.b\ttype=number\n");
    try expectBreaks("field A.b no longer takes the word spot\n", "field A.b\tvalues=point|spot\n", "field A.b\tvalues=point|area\n");
    try expectBreaks("abi native its version went from 1 to 2\n", "abi native\tversion=1\n", "abi native\tversion=2\n");
    // A file of an earlier number is carried forward; one of a later is refused.
    try expectBreaks("", "format scene\tversion=1\n", "format scene\tversion=2\n");
    try expectBreaks("format scene its version went from 2 back to 1, so a file that was read is refused\n", "format scene\tversion=2\n", "format scene\tversion=1\n");
}

test "surface compare: a narrower range breaks and a wider one does not" {
    try expectBreaks("field A.b its max went from 10 to 5, which refuses values that worked\n", "field A.b\tmax=10\n", "field A.b\tmax=5\n");
    try expectBreaks("field A.b its min went from 0 to 1, which refuses values that worked\n", "field A.b\tmin=0\n", "field A.b\tmin=1\n");
    try expectBreaks("field A.b has a max of 5 now and had none\n", "field A.b\n", "field A.b\tmax=5\n");
    try expectBreaks("", "field A.b\tmin=0\tmax=10\n", "field A.b\tmin=-1\tmax=20\n");
    try expectBreaks("", "field A.b\tmin=0\tmax=10\n", "field A.b\n");
}

test "surface compare: an argument that must be given now breaks, and an optional one does not" {
    const ping = "tool ping\narg ping.to\ttype=string\n";
    try expectBreaks("arg ping.to must be given now, so a call that worked is refused\n", ping, "tool ping\narg ping.to\ttype=string\trequired=true\n");
    try expectBreaks("arg ping.by is new and must be given, so a call that worked is refused\n", ping, ping ++ "arg ping.by\ttype=string\trequired=true\n");
    try expectBreaks("", ping, ping ++ "arg ping.by\ttype=string\n");
    // A new tool may ask for what it likes: nobody calls it yet.
    try expectBreaks("", ping, ping ++ "tool pong\narg pong.to\ttype=string\trequired=true\n");
    try expectBreaks("", "tool ping\narg ping.n\ttype=integer\n", "tool ping\narg ping.n\ttype=number|string\n");
}

test "surface: a later version owes what its own major version had, and no other" {
    const release: releases.Release = .{ .version = "1.2.0", .surface = "" };
    try testing.expect(releases.holds(try .parse("1.3.0"), release));
    try testing.expect(!releases.holds(try .parse("2.0.0"), release));
}

test "surface: a field added to a component a release had is marked, so old files and replays stay as they were" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var registry = @import("../ecs/component_registry.zig").ComponentRegistry.init(arena);
    try @import("../components/mod.zig").registerBuiltins(&registry);
    const now = try whole.text(arena);
    var unmarked: usize = 0;
    for (releases.all) |release| {
        for (try compare.compare(arena, release.surface, now)) |change| {
            if (change.kind != .adds or !std.mem.startsWith(u8, change.name, "field ")) continue;
            var path = std.mem.splitScalar(u8, change.name["field ".len..], '.');
            const meta = registry.getMetaByName(path.first()) orelse return error.UnknownComponent;
            const name = path.next() orelse continue;
            const column = path.next();
            const marked = if (column) |column_name| blk: {
                // A column added to an old table: `Reactions.rows[].delay`.
                const table = meta.rowTable(std.mem.trimEnd(u8, name, "[]")) orelse break :blk true;
                for (table.fields) |*descriptor| {
                    if (std.mem.eql(u8, descriptor.name, column_name)) break :blk descriptor.omit_default and descriptor.since.len != 0;
                }
                break :blk true;
            } else if (meta.field(name)) |descriptor|
                descriptor.omit_default and descriptor.since.len != 0
            else if (meta.rowTable(name)) |table|
                table.omit_default and table.since.len != 0
            else
                true;
            if (marked) continue;
            unmarked += 1;
            std.debug.print("{s} is newer than {s}: give it `.omit_default = true` and `.since` (src/ecs/component_meta.zig)\n", .{ change.name, release.version });
        }
    }
    try testing.expectEqual(@as(usize, 0), unmarked);
}

test "surface: no field of a row that 1.0.0 had is draw-only, because its digests counted every one" {
    var registry = @import("../ecs/component_registry.zig").ComponentRegistry.init(testing.allocator);
    defer registry.deinit();
    try @import("../components/mod.zig").registerBuiltins(&registry);
    const first = releases.all[0];
    try testing.expectEqualStrings("1.0.0", first.version);
    // The name is written as the surface writes it, or the search below would find nothing and pass.
    try testing.expect(std.mem.indexOf(u8, first.surface, "\nfield Variables.vars[].name\t") != null);
    var line: [256]u8 = undefined;
    var counted: usize = 0;
    for (registry.allMetas()) |*meta| for (meta.rows) |*table| for (table.fields) |*descriptor| {
        if (!descriptor.presentation) continue;
        const name = try std.fmt.bufPrint(&line, "\nfield {s}.{s}[].{s}\t", .{ meta.name, table.name, descriptor.name });
        if (std.mem.indexOf(u8, first.surface, name) == null) continue;
        counted += 1;
        std.debug.print("1.0.0 counted {s} in its digests: leave it state and add a new field, or every replay recorded on it splits\n", .{std.mem.trim(u8, name, "\n\t")});
    };
    try testing.expectEqual(@as(usize, 0), counted);
}

test "surface: a flag is a dash and a name, never the arrow of a usage line" {
    const text = try surface.declared(testing.allocator);
    defer testing.allocator.free(text);
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    var flags: usize = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "flag ")) continue;
        flags += 1;
        const name = line[0 .. std.mem.indexOfScalar(u8, line, '\t') orelse line.len];
        const flag = name[std.mem.lastIndexOfScalar(u8, name, ' ').? + 1 ..];
        errdefer std.debug.print("not a flag: `{s}`\n", .{line});
        const word = std.mem.trimStart(u8, flag, "-");
        try testing.expect(word.len != 0 and std.ascii.isAlphabetic(word[0]));
        // Nor a part of what it takes: `--local|--keep-world` is as much as there is.
        for (word) |letter| try testing.expect(std.ascii.isAlphanumeric(letter) or letter == '-' or letter == '|');
    }
    try testing.expect(flags > 300);
}
