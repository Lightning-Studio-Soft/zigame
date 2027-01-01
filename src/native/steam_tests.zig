//! The only runtime these tests load is built from tests/steam/service.zig.
const std = @import("std");
const service = @import("steam.zig");
const config = @import("../project/steam_settings.zig");
const trust = @import("../project/trust.zig");
const Library = @import("library.zig").Library;
const Session = @import("../ops/ops.zig").Session;
const game = @import("../net/test_project.zig");
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const strings = std.testing.expectEqualStrings;
const relative = "runtime/" ++ config.file_name;
const valid = "{\"app_id\":12345,\"directory\":\"runtime\"}";

test "Steam settings: all builds explain the player table" {
    const online = @import("../project/features.zig").find("online") orelse return error.MissingFeature;
    for (online.more_docs) |section| {
        if (std.mem.eql(u8, section.heading, "Optional Steam runtime")) return;
    }
    return error.MissingSteamHelp;
}

test "Steam settings: only a positive App ID and a project directory" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    try expect(try config.read(scratch, "{}") == null);
    const beside = (try config.read(scratch, "{\"steam\":{\"app_id\":12345}}")).?;
    try equal(12345, beside.app_id);
    try expect(beside.path == null);
    const within = (try config.read(scratch, "{\"steam\":" ++ valid ++ "}")).?;
    try strings(relative, within.path.?);
    for ([_][]const u8{ "0", "-1", "4294967296", "2.5", "\"5\"", "false" }) |value| {
        const text = try std.fmt.allocPrint(scratch, "{{\"steam\":{{\"app_id\":{s}}}}}", .{value});
        try std.testing.expectError(error.InvalidSettings, config.read(scratch, text));
    }
    for ([_][]const u8{ "../bin", "/tmp", "C:/bin", "bin\\u0000more", "bin/../../other" }) |value| {
        const text = try std.fmt.allocPrint(scratch, "{{\"steam\":{{\"app_id\":1,\"directory\":\"{s}\"}}}}", .{value});
        try std.testing.expectError(error.InvalidDirectory, config.read(scratch, text));
    }
}

fn checkLua(session: *Session, source: []const u8, text: []const u8) !void {
    const answer = try session.ops().eval(allocator, .{ .source = source, .allow_writes = true });
    defer Session.freeEvalResult(allocator, answer);
    try strings("", answer.err);
    try strings(text, answer.value);
}

test "Steam loader: tests, check, headless play and projects without an App ID stay offline" {
    if (comptime !service.enabled) return error.SkipZigTest;
    service.Probe.attempts = 0;
    defer service.Probe.attempts = 0;
    var project = try game.create();
    defer project.deinit();
    const session = try Session.openWith(allocator, std.testing.io, project.root, .{ .watch = false });
    defer session.deinit();
    try session.loadDefaultScene();
    try session.project.writeFile(relative, @embedFile("steam_fixture"));
    const path = try session.project.resolve(allocator, relative);
    defer allocator.free(path);
    var observer = try Library.open(path);
    defer observer.close();
    const counts = observer.lookup(*const fn () callconv(.c) u32, "testCounts").?;
    var client = service.Client{};
    defer finishFixture(&client, session);

    session.interactive_play = true;
    client.startFixture(session);
    try strings("Steam is not configured for this game", client.info.reason.?);
    try session.project.setManifestKey(allocator, "steam", "{\"directory\":\"runtime\"}");
    client.startFixture(session);
    try strings("Check the Steam App ID in project.json", client.info.reason.?);
    client.stop(session);

    // Even a trusted project with a working library cannot opt a test runner in.
    try session.project.setManifestKey(allocator, "steam", valid);
    client.start(session);
    try equal(1, service.Probe.attempts);
    try expect(session.scripts.?.steam_info == null);
    session.interactive_play = false;
    service.Probe.attempts = 0;
    const checked = try session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, checked);
    client.startFixture(session);
    try session.ops().setPlayState(.playing);
    _ = session.advance(1.0 / 60.0);
    try equal(0, service.Probe.attempts);
    try checkLua(session, "zigame.steam.player().reason", "\"Steam is inactive in this session\"");
    try expect(client.lib == null);
    try equal(0, counts());
}

test "Steam loader: absent runtime leaves the game playable and explains why to Lua" {
    var project = try game.create();
    defer project.deinit();
    const session = try Session.openWith(allocator, std.testing.io, project.root, .{ .watch = false });
    defer session.deinit();
    try session.loadDefaultScene();
    try session.project.setManifestKey(allocator, "steam", valid);
    if (comptime !service.enabled) {
        try checkLua(session, "zigame.steam.player().ready", "false");
        const reason = if (@import("builtin").cpu.arch.isWasm()) "\"Steam is not available in a browser\"" else "\"This build has no Steam runtime support\"";
        try checkLua(session, "zigame.steam.player().reason", reason);
        return;
    }
    session.interactive_play = true;
    var client = service.Client{};
    client.startFixture(session);
    defer client.stop(session);
    try checkLua(session, "zigame.steam.player().ready", "false");
    try checkLua(session, "zigame.steam.player().reason", "\"The Steam runtime is missing or cannot be loaded\"");
    var line: [1024]u8 = undefined;
    try strings("The Steam runtime is missing or cannot be loaded. Continuing offline.", @import("../util/log.zig").last.take(&line));
    try session.ops().setPlayState(.playing);
    for (0..4) |_| {
        client.pump();
        _ = session.advance(1.0 / 60.0);
    }
    try equal(4, session.frame);
    try strings("", @import("../util/log.zig").last.take(&line));
}

test "Steam loader: trust covers the library bytes and a replacement asks again" {
    if (comptime !service.enabled) return error.SkipZigTest;
    var project = try game.create();
    defer project.deinit();
    const session = try Session.openWith(allocator, std.testing.io, project.root, .{ .watch = false, .trusted = false });
    defer session.deinit();
    try session.project.setManifestKey(allocator, "steam", valid);
    try session.project.writeFile(relative, "not a library");
    var before = try trust.scan(allocator, std.testing.io, project.root);
    defer before.deinit();
    try expect(before.count(.native_code) > 0);
    try session.project.writeFile(relative, @embedFile("steam_fixture"));
    var after = try trust.scan(allocator, std.testing.io, project.root);
    defer after.deinit();
    try expect(!std.mem.eql(u8, &before.digest, &after.digest));
    session.interactive_play = true;
    var client = service.Client{};
    client.startFixture(session);
    defer client.stop(session);
    try expect(client.lib == null);
    try strings("The project is not trusted to load Steam", client.info.reason.?);
}

test "Steam loader: an old interface is refused before initialization" {
    if (comptime !service.enabled) return error.SkipZigTest;
    try expectIncompatible(@embedFile("old_fixture"));
    try expectIncompatible(@embedFile("no_utils_fixture"));
}

fn expectIncompatible(library: []const u8) !void {
    var project = try game.create();
    defer project.deinit();
    const session = try Session.openWith(allocator, std.testing.io, project.root, .{ .watch = false });
    defer session.deinit();
    try session.project.setManifestKey(allocator, "steam", valid);
    try session.project.writeFile(relative, library);
    const path = try session.project.resolve(allocator, relative);
    defer allocator.free(path);
    var observer = try Library.open(path);
    defer observer.close();
    const counts = observer.lookup(*const fn () callconv(.c) u32, "testCounts").?;
    session.interactive_play = true;
    var client = service.Client{};
    client.startFixture(session);
    defer client.stop(session);
    try strings("This Steam runtime version is incompatible", client.info.reason.?);
    try expect(client.lib == null);
    try equal(0, counts());
}

// The test libraries have no client threads. Only a test may unmap them
// before process exit so Windows can remove its temporary directory.
fn finishFixture(client: *service.Client, session: *Session) void {
    client.stop(session);
    if (client.lib) |*lib| lib.close();
    client.* = .{};
}

test "Steam loader: a runtime offering only Utils 011 starts" {
    if (comptime !service.enabled) return error.SkipZigTest;
    var project = try game.create();
    defer project.deinit();
    const session = try Session.openWith(allocator, std.testing.io, project.root, .{ .watch = false });
    defer session.deinit();
    try session.project.setManifestKey(allocator, "steam", valid);
    try session.project.writeFile(relative, @embedFile("next_fixture"));
    session.interactive_play = true;
    var client = service.Client{};
    defer finishFixture(&client, session);
    client.startFixture(session);
    try expect(client.info.reason == null);
}

test "Steam loader: an invalid or clipped player name preserves the account and whole letters" {
    if (comptime !service.enabled) return error.SkipZigTest;
    var project = try game.create();
    defer project.deinit();
    const session = try Session.openWith(allocator, std.testing.io, project.root, .{ .watch = false });
    defer session.deinit();
    try session.project.setManifestKey(allocator, "steam", valid);
    try session.project.writeFile(relative, @embedFile("steam_fixture"));
    const path = try session.project.resolve(allocator, relative);
    defer allocator.free(path);
    var observer = try Library.open(path);
    defer observer.close();
    const setName = observer.lookup(*const fn ([*:0]const u8) callconv(.c) void, "testName").?;
    session.interactive_play = true;
    const prefix: [127]u8 = @splat('a');
    const long = prefix ++ "é".*;
    for ([_][:0]const u8{ "A\xffB", &long }, [_][]const u8{ "AB", &prefix }) |input, expected| {
        setName(input);
        var client = service.Client{};
        defer finishFixture(&client, session);
        client.startFixture(session);
        try expect(client.info.reason == null);
        try strings(expected, client.info.name[0..client.info.name_len]);
    }
}

test "Steam loader: callbacks, exact identity, version refusal, App ID mismatch and shutdown" {
    if (comptime !service.enabled) return error.SkipZigTest;
    var project = try game.create();
    defer project.deinit();
    const session = try Session.openWith(allocator, std.testing.io, project.root, .{ .watch = false });
    defer session.deinit();
    try session.loadDefaultScene();
    try session.project.setManifestKey(allocator, "steam", valid);
    try session.project.writeFile(relative, @embedFile("steam_fixture"));
    const path = try session.project.resolve(allocator, relative);
    defer allocator.free(path);
    // Keep the counters alive through each close.
    var observer = try Library.open(path);
    defer observer.close();
    const counts = observer.lookup(*const fn () callconv(.c) u32, "testCounts").?;
    const result = observer.lookup(*const fn (c_int) callconv(.c) void, "testResult").?;
    var client = service.Client{};
    defer finishFixture(&client, session);
    client.startFixture(session);
    session.interactive_play = true;
    session.agent_run = true;
    client.startFixture(session);
    session.agent_run = false;
    try equal(0, counts());
    client.startFixture(session);
    try expect(client.lib != null);
    try checkLua(session, "zigame.steam.player().ready", "true");
    try checkLua(session, "zigame.steam.player().id", "\"9007199254740993\"");
    try checkLua(session, "zigame.steam.player().name", "\"Player One\"");
    for (0..3) |_| client.pump();
    try equal(10300, counts());
    client.stop(session);
    client.pump();
    client.stop(session);
    try equal(10301, counts());
    try expect(client.lib != null);
    try checkLua(session, "zigame.steam.player().ready", "false");
    finishFixture(&client, session);

    result(3);
    client.startFixture(session);
    try strings("This Steam runtime version is incompatible", client.info.reason.?);
    client.pump();
    client.stop(session);
    try equal(20301, counts());
    try expect(client.lib != null);
    finishFixture(&client, session);
    result(2);
    client.startFixture(session);
    try strings("The Steam client is not running", client.info.reason.?);
    client.stop(session);
    try equal(30301, counts());
    finishFixture(&client, session);
    result(0);
    try session.project.setManifestKey(allocator, "steam", "{\"app_id\":777,\"directory\":\"runtime\"}");
    client.startFixture(session);
    try strings("Steam started a different App ID", client.info.reason.?);
    try expect(client.lib != null);
    try equal(40302, counts());
    finishFixture(&client, session);

    result(1);
    client.startFixture(session);
    try strings("Steam could not start", client.info.reason.?);
    var line: [1024]u8 = undefined;
    try strings("Steam could not start. No licence. Continuing offline.", @import("../util/log.zig").last.take(&line));
    try equal(50302, counts());
}
