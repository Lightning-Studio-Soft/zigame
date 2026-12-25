//! `behaviour.zig`: whose behaviour a project has, how one change is turned,
//! and what an upgrade writes so the project goes on as it was. Made-up
//! changes, so nothing here moves when a real one joins the table; the real
//! ones have their tests beside the code that asks for them.
const std = @import("std");
const behaviour = @import("behaviour.zig");
const manifest_mod = @import("manifest.zig");
const validate = @import("validate.zig");
const components = @import("../components/mod.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Project = @import("project.zig").Project;

const Said = behaviour.Said;
const Value = std.json.Value;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// What an upgrade from 1.0.0 to 1.1.0 says of the game: every change that came with 1.1.0,
/// in the table's order. For the tests of upgrades, so a new row does not break them.
pub const goes_on_as_1_0: []const u8 = said: {
    var text: []const u8 = "the project still behaves as on zigame 1.0.0: ";
    var first = true;
    for (behaviour.table) |change| {
        if (!std.mem.eql(u8, change.since, "1.1.0")) continue;
        text = text ++ (if (first) "" else ", ") ++ change.name;
        first = false;
    }
    break :said text;
};

const made_up = [_]behaviour.Change{
    .{ .name = "soft_landing", .title = "A soft landing", .since = "1.1.0", .now = "a fall ends softly", .before = "a fall ends hard" },
    .{ .name = "slow_doors", .title = "Slow doors", .since = "1.2.0", .now = "a door takes a second", .before = "a door opens at once" },
    .{ .name = "loud_rain", .title = "Rain indoors", .since = "1.2.0", .now = "rain is heard indoors", .before = "rain is heard outside" },
};

/// The made-up changes, and a place for what is parsed.
const Bench = struct {
    arena: std.heap.ArenaAllocator,

    fn start() Bench {
        behaviour.pretended = &made_up;
        return .{ .arena = .init(std.testing.allocator) };
    }

    fn deinit(self: *Bench) void {
        behaviour.pretended = &.{};
        self.arena.deinit();
    }

    fn said(self: *Bench, engine: []const u8, block: ?[]const u8) !Said {
        const text = block orelse return .{ .engine = engine };
        return .{ .engine = engine, .block = try std.json.parseFromSliceLeaky(Value, self.arena.allocator(), text, .{}) };
    }

    /// The names of the changes that are on, in the table's order.
    fn on(self: *Bench, project: Said) ![]const u8 {
        var names: std.ArrayList(u8) = .empty;
        for (behaviour.rows()) |change| {
            if (!project.isOn(change)) continue;
            if (names.items.len != 0) try names.append(self.arena.allocator(), ' ');
            try names.appendSlice(self.arena.allocator(), change.name);
        }
        return names.items;
    }

    fn json(self: *Bench, block: ?Value) ![]const u8 {
        return std.json.Stringify.valueAlloc(self.arena.allocator(), block orelse return "none", .{});
    }
};

test "behaviour: every change has a plain name of its own for the page that turns it, and says both ways" {
    for (behaviour.table, 0..) |change, index| {
        errdefer std.debug.print("{s}: \"{s}\"\n", .{ change.name, change.title });
        // As every setting is named: a few words, a capital, no full stop.
        try expect(change.title.len > 0 and change.title.len <= 48);
        try expect(std.ascii.isUpper(change.title[0]) and !std.mem.endsWith(u8, change.title, "."));
        try expect(std.mem.indexOfScalar(u8, change.title, '_') == null);
        for (behaviour.table[0..index]) |other| try expect(!std.mem.eql(u8, other.title, change.title));
        // Both ways are put into a sentence, which ends itself.
        for ([_][]const u8{ change.now, change.before }) |way| {
            try expect(way.len > 0 and !std.mem.endsWith(u8, way, "."));
        }
    }
}

test "behaviour: a project has what its version brought, one with nothing written the newest" {
    var bench: Bench = .start();
    defer bench.deinit();
    try expectEqualStrings("", try bench.on(try bench.said("1.0.0", null)));
    try expectEqualStrings("soft_landing", try bench.on(try bench.said("1.1.0", null)));
    try expectEqualStrings("soft_landing", try bench.on(try bench.said("1.1.7", null)));
    try expectEqualStrings("soft_landing slow_doors loud_rain", try bench.on(try bench.said("1.2.0", null)));
    try expectEqualStrings("soft_landing slow_doors loud_rain", try bench.on(try bench.said("2.0.0", null)));
    // A release candidate has what its release will, and what is no version is taken for this zigame's.
    try expectEqualStrings("soft_landing", try bench.on(try bench.said("1.1.0-rc.1", null)));
    try expectEqualStrings("soft_landing slow_doors loud_rain", try bench.on(try bench.said("main", null)));
}

test "behaviour: a block says another version, and a change by its name wins over both" {
    var bench: Bench = .start();
    defer bench.deinit();
    try expectEqualStrings("", try bench.on(try bench.said("1.2.0", "{\"as\":\"1.0.0\"}")));
    try expectEqualStrings("slow_doors", try bench.on(try bench.said("1.2.0", "{\"as\":\"1.0.0\",\"slow_doors\":true}")));
    try expectEqualStrings("soft_landing loud_rain", try bench.on(try bench.said("1.2.0", "{\"slow_doors\":false}")));
    try expectEqualStrings("loud_rain", try bench.on(try bench.said("1.0.0", "{\"loud_rain\":true}")));
}

test "behaviour: what of a block cannot be used is ignored and named" {
    var bench: Bench = .start();
    defer bench.deinit();
    const arena = bench.arena.allocator();
    const messy = try bench.said("1.1.0", "{\"as\":\"last year\",\"slow_doors\":\"yes\",\"rain\":true,\"loud_rain\":true}");
    try expectEqualStrings("soft_landing loud_rain", try bench.on(messy));
    const found = try messy.problems(arena);
    try expectEqual(@as(usize, 3), found.len);
    try expect(std.mem.indexOf(u8, found[0], "the project has the behaviour of its engine, 1.1.0") != null);
    try expectEqualStrings("\"behaviour\": \"slow_doors\" is true or false; it is ignored", found[1]);
    try expect(std.mem.indexOf(u8, found[2], "nothing called \"rain\"") != null);

    const no_object = try bench.said("1.1.0", "\"1.0.0\"");
    try expectEqualStrings("soft_landing", try bench.on(no_object));
    try expectEqual(@as(usize, 1), (try no_object.problems(arena)).len);

    try expectEqual(@as(usize, 0), (try (try bench.said("1.1.0", null)).problems(arena)).len);
    try expectEqual(@as(usize, 0), (try (try bench.said("1.2.0", "{\"as\":\"1.0.0\",\"loud_rain\":false}")).problems(arena)).len);
}

test "behaviour: turning a change writes no more than it takes, and nothing once all are on" {
    var bench: Bench = .start();
    defer bench.deinit();
    const arena = bench.arena.allocator();
    const newest = try bench.said("1.2.0", null);
    try expectEqualStrings("{\"slow_doors\":false}", try bench.json(try newest.turned(arena, "slow_doors", false)));
    try expectEqualStrings("none", try bench.json(try newest.turned(arena, "slow_doors", true)));
    try expectEqualStrings("{\"soft_landing\":false,\"slow_doors\":false,\"loud_rain\":false}", try bench.json(try newest.turned(arena, null, false)));

    // One an upgrade moved here takes them one at a time.
    var kept = try bench.said("1.2.0", "{\"as\":\"1.0.0\"}");
    for ([_]struct { []const u8, []const u8 }{
        .{ "loud_rain", "{\"as\":\"1.0.0\",\"loud_rain\":true}" },
        .{ "soft_landing", "{\"as\":\"1.0.0\",\"soft_landing\":true,\"loud_rain\":true}" },
        .{ "slow_doors", "none" },
    }) |step| {
        kept.block = try kept.turned(arena, step[0], true);
        try expectEqualStrings(step[1], try bench.json(kept.block));
    }
    try expectEqualStrings("soft_landing slow_doors loud_rain", try bench.on(kept));

    // A project still on the older version has to say it.
    const old = try bench.said("1.0.0", null);
    try expectEqualStrings("{\"soft_landing\":true}", try bench.json(try old.turned(arena, "soft_landing", true)));

    // What a newer zigame wrote stays.
    const newer = try bench.said("1.2.0", "{\"as\":\"1.0.0\",\"warm_snow\":false}");
    try expectEqualStrings("{\"warm_snow\":false}", try bench.json(try newer.turned(arena, null, true)));
}

test "behaviour: a project that moves to another version goes on as it was" {
    var bench: Bench = .start();
    defer bench.deinit();
    const arena = bench.arena.allocator();
    const roads = [_]struct { from: []const u8, block: ?[]const u8 = null, to: []const u8, wrote: []const u8 }{
        .{ .from = "1.0.0", .to = "1.2.0", .wrote = "{\"as\":\"1.0.0\"}" },
        .{ .from = "1.1.0", .to = "1.2.0", .wrote = "{\"as\":\"1.1.0\"}" },
        // No change between the two: nothing to say.
        .{ .from = "1.2.0", .to = "1.3.0", .wrote = "none" },
        .{ .from = "1.0.0", .to = "1.0.1", .wrote = "none" },
        // A second move keeps the first one's version.
        .{ .from = "1.1.0", .block = "{\"as\":\"1.0.0\"}", .to = "1.2.0", .wrote = "{\"as\":\"1.0.0\"}" },
        .{ .from = "1.1.0", .block = "{\"as\":\"1.0.0\",\"soft_landing\":true}", .to = "1.2.0", .wrote = "{\"as\":\"1.0.0\",\"soft_landing\":true}" },
        // One that has every change already needs no block.
        .{ .from = "1.1.0", .block = "{\"slow_doors\":true,\"loud_rain\":true}", .to = "1.2.0", .wrote = "none" },
        .{ .from = "1.2.0", .block = "{\"slow_doors\":false}", .to = "1.3.0", .wrote = "{\"as\":\"1.2.0\",\"slow_doors\":false}" },
        // One whose engine is no version has every change there is, and says so by name.
        .{ .from = "mine", .to = "1.1.0", .wrote = "{\"slow_doors\":true,\"loud_rain\":true}" },
        .{ .from = "mine", .block = "{\"as\":\"older\",\"slow_doors\":false}", .to = "1.1.0", .wrote = "{\"loud_rain\":true}" },
    };
    for (roads) |road| {
        errdefer std.debug.print("{s} {?s} to {s}\n", .{ road.from, road.block, road.to });
        const before = try bench.said(road.from, road.block);
        const block = try before.moved(arena, road.to);
        try expectEqualStrings(road.wrote, try bench.json(block));
        try expectEqualStrings(try bench.on(before), try bench.on(.{ .engine = road.to, .block = block }));
    }
}

test "behaviour: project.json holds the block, and a new project has no need of one" {
    const allocator = std.testing.allocator;
    const old = try manifest_mod.parse(allocator, "{\"name\":\"Old\",\"engine\":\"1.0.0\"}");
    defer old.deinit();
    try expect(!behaviour.of(&old.value).strict_save_keys);
    const taken = try manifest_mod.parse(allocator, "{\"name\":\"Old\",\"engine\":\"1.0.0\",\"behaviour\":{\"strict_save_keys\":true}}");
    defer taken.deinit();
    try expect(behaviour.of(&taken.value).strict_save_keys);

    const bytes = try manifest_mod.encode(allocator, .{ .name = "New" });
    defer allocator.free(bytes);
    try expect(std.mem.indexOf(u8, bytes, behaviour.key) == null);
    const new = try manifest_mod.parse(allocator, bytes);
    defer new.deinit();
    try std.testing.expectEqualDeep(behaviour.Set{}, behaviour.of(&new.value));
}

test "behaviour: check says of a project that names no version whose behaviour it has, and what to write" {
    const allocator = std.testing.allocator;
    const nothing = "\"engine\" is missing, so the project counts as made with this zigame, " ++ manifest_mod.engine_version ++ ". If an older one made it, write that version, such as \"engine\": \"1.0.0\", and it goes on as it did there";
    for ([_][]const u8{
        "{ \"name\": \"Old\" }",
        // One of another block is none of the project's.
        "{ \"name\": \"Old\", \"editor\": { \"engine\": \"1.0.0\" } }",
        "{ \"name\": \"Old\", \"engine\": \"1.0.0\" }",
        "{ \"name\": \"Old\", \"engine\": \"" ++ manifest_mod.engine_version ++ "\" }",
    }, [_]usize{ 1, 1, 0, 0 }) |text, times| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project.json", .data = text });
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var project = try Project.openWith(allocator, buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)], .{ .side_files = false });
        defer project.deinit();
        var registry: ComponentRegistry = .init(allocator);
        defer registry.deinit();
        try components.registerBuiltins(&registry);
        const found = try validate.validateProject(allocator, &project, &registry);
        defer validate.freeDiagnostics(allocator, found);
        var said: usize = 0;
        for (found) |one| {
            if (!std.mem.eql(u8, one.message, nothing)) continue;
            said += 1;
            try expectEqual(validate.Severity.warn, one.severity);
        }
        try expectEqual(times, said);
    }
}

test "behaviour: check names what of the block counts for nothing, at its line" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project.json", .data = "{\n  \"name\": \"Old\",\n  \"behaviour\": { \"as\": \"1.0.0\", \"strict_save_keys\": \"no\", \"slow_doors\": true }\n}\n" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var project = try Project.openWith(allocator, buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)], .{ .side_files = false });
    defer project.deinit();
    var registry: ComponentRegistry = .init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const found = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, found);
    var named: usize = 0;
    for (found) |one| {
        if (std.mem.indexOf(u8, one.message, "\"behaviour\"") == null) continue;
        named += 1;
        try expectEqual(validate.Severity.warn, one.severity);
        try expectEqual(@as(?u32, 3), one.line);
    }
    try expectEqual(@as(usize, 2), named);
}
