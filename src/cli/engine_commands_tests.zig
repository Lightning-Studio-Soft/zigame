//! Tests for `zigame engine`: what is typed, what it prints and asks for.
const std = @import("std");
const args_mod = @import("args.zig");
const engine_commands = @import("engine_commands.zig");
const testing = @import("../package/engine_store_testing.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Ran = struct { code: u8, text: []u8 };

fn runOn(fixture: *testing.Fixture, words: []const []const u8) !Ran {
    const store = fixture.store();
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    const code = try engine_commands.runWith(fixture.arena.allocator(), &store, fixture.net.fetcher(), try args_mod.parse(words), &out.writer);
    return .{ .code = code, .text = try out.toOwnedSlice() };
}

fn expectSays(text: []const u8, wanted: []const u8) !void {
    if (std.mem.indexOf(u8, text, wanted) != null) return;
    std.debug.print("\"{s}\" is not in:\n{s}\n", .{ wanted, text });
    return error.NotSaid;
}

test "engine_commands: the words parse, and a wrong one says what there is" {
    try expectEqual(args_mod.EngineAction.ls, (try args_mod.parse(&.{"engine"})).engine_action.?);
    const of_project = try args_mod.parse(&.{ "engine", "ls", "./game", "--json" });
    try expectEqualStrings("./game", of_project.dir.?);
    try expect(of_project.json);
    const fetch = try args_mod.parse(&.{ "engine", "fetch", "1.0.0" });
    try expectEqualStrings("1.0.0", fetch.rest()[0]);
    try expectEqual(null, fetch.dir);
    try std.testing.expectError(error.MissingArgument, args_mod.parse(&.{ "engine", "fetch" }));
    try std.testing.expectError(error.UnknownEngineAction, args_mod.parse(&.{ "engine", "get" }));
}

test "engine_commands: ls asks nobody, and fetch downloads the one version named" {
    var fixture: testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const listed = try runOn(&fixture, &.{ "engine", "ls" });
    defer allocator.free(listed.text);
    try expectEqual(0, listed.code);
    try expectSays(listed.text, "1.0.0");
    try expectEqual(0, fixture.net.asked.items.len);

    const fetched = try runOn(&fixture, &.{ "engine", "fetch", "1.0.0" });
    defer allocator.free(fetched.text);
    try expectEqual(0, fetched.code);
    try expectSays(fetched.text, "zigame 1.0.0: 1 MB from https://example.invalid/v1.0.0/zigame");
    try expectSays(fetched.text, "fetched and checked");
    try expectEqual(1, fixture.net.asked.items.len);

    fixture.net.offline = true;
    const none = try runOn(&fixture, &.{ "engine", "fetch", "3.0.0" });
    defer allocator.free(none.text);
    try expectEqual(1, none.code);
    try expectSays(none.text, "the list of releases could not be fetched");
    const refresh = try runOn(&fixture, &.{ "engine", "ls", "--refresh" });
    defer allocator.free(refresh.text);
    try expectEqual(1, refresh.code);
}

test "engine_commands: ls with a project names the version it runs on" {
    var fixture: testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const root = try fixture.sandbox.join(&.{"game"});
    defer allocator.free(root);
    const manifest = try std.fs.path.join(allocator, &.{ root, "project.json" });
    defer allocator.free(manifest);
    try testing.writeFile(manifest, "{\"name\":\"Game\",\"engine\":\"1.0.0\",\"later\":{}}");
    const listed = try runOn(&fixture, &.{ "engine", "ls", root });
    defer allocator.free(listed.text);
    try expectSays(listed.text, "this project runs on zigame 1.0.0");
    const nowhere = try runOn(&fixture, &.{ "engine", "ls", fixture.sandbox.path() });
    defer allocator.free(nowhere.text);
    try expectEqual(1, nowhere.code);
    try expectSays(nowhere.text, "names no engine version");
}

test "engine_commands: keep fetches nothing, says what to type, and then what it took" {
    var fixture: testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const root = try std.fs.path.join(arena, &.{ fixture.sandbox.path(), "game" });
    try testing.writeFile(try std.fs.path.join(arena, &.{ root, "project.json" }), "{\"name\":\"Game\",\"engine\":\"1.0.0\"}");
    const absent = try runOn(&fixture, &.{ "engine", "keep", root });
    defer allocator.free(absent.text);
    try expectEqual(1, absent.code);
    try expectSays(absent.text, "zigame engine fetch 1.0.0");
    try expectEqual(0, fixture.net.asked.items.len);
    const bytes = (try fixture.fetch("1.0.0")).bytes;
    const kept = try runOn(&fixture, &.{ "engine", "keep", root });
    defer allocator.free(kept.text);
    try expectEqual(0, kept.code);
    try expectSays(kept.text, try std.fmt.allocPrint(arena, "{d} bytes", .{bytes}));
}

test "engine_commands: whatever a project calls its engine, keep suggests a command with one word there" {
    for ([_][2][]const u8{
        .{ "1.0.0; echo met", "  zigame engine fetch \"1.0.0; echo met\"\n" },
        .{ "1.0.0$(echo met)", "  zigame engine fetch <version>\n" },
    }) |case| {
        var fixture: testing.Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const arena = fixture.arena.allocator();
        const root = try std.fs.path.join(arena, &.{ fixture.sandbox.path(), "game" });
        try testing.writeFile(try std.fs.path.join(arena, &.{ root, "project.json" }), try std.fmt.allocPrint(arena, "{{\"name\":\"Game\",\"engine\":\"{s}\"}}", .{case[0]}));
        const absent = try runOn(&fixture, &.{ "engine", "keep", root });
        defer allocator.free(absent.text);
        try expectEqual(1, absent.code);
        try expectSays(absent.text, case[1]);
    }
}

test "engine_commands: where another version runs the project's own, fetch brings that one and keep names it, both saying why" {
    var fixture: testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.standIn();
    const arena = fixture.arena.allocator();
    const root = try std.fs.path.join(arena, &.{ fixture.sandbox.path(), "game" });
    try testing.writeFile(try std.fs.path.join(arena, &.{ root, "project.json" }), "{\"name\":\"Game\",\"engine\":\"1.0.0\"}");
    const absent = try runOn(&fixture, &.{ "engine", "keep", root });
    defer allocator.free(absent.text);
    try expectEqual(1, absent.code);
    try expectSays(absent.text, "zigame 1.0.1");
    try expectSays(absent.text, "This project names zigame 1.0.0");
    try expectSays(absent.text, "zigame engine fetch 1.0.1");

    const fetched = try runOn(&fixture, &.{ "engine", "fetch", "1.0.0" });
    defer allocator.free(fetched.text);
    try expectEqual(0, fetched.code);
    try expectSays(fetched.text, "zigame 1.0.0 does not start on every computer with this system: 1.0.1 is the same version");
    try expectSays(fetched.text, "zigame 1.0.1: 1 MB from https://example.invalid/v1.0.1/zigame");
    try expectEqual(1, fixture.net.asked.items.len);

    const kept = try runOn(&fixture, &.{ "engine", "keep", root });
    defer allocator.free(kept.text);
    try expectEqual(0, kept.code);
    try expectSays(kept.text, "zigame 1.0.1");
    try expectSays(kept.text, "This project names zigame 1.0.0");
}
