//! `project.json` → `publish`: the targets, the itch.io page
//! and channels, the update URL — their rules, the defaults the doors print,
//! and the patch the set op merges.
const std = @import("std");
const publish_settings = @import("publish_settings.zig");
const manifest = @import("manifest.zig");

const Target = publish_settings.Target;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

test "no publish block builds this machine's own platform, pushes nowhere and ships no updater" {
    const settings = publish_settings.Settings{};
    try settings.validate();
    var buffer: [publish_settings.max_targets]Target = undefined;
    const targets = settings.targetList(&buffer);
    if (publish_settings.hostTarget()) |host| {
        try expectEqual(@as(usize, 1), targets.len);
        try expectEqual(host, targets[0]);
    } else try expectEqual(@as(usize, 0), targets.len);
    try expectEqualStrings("", settings.itch);
    try expectEqualStrings("", settings.update_url);
}

test "every target has its itch.io channel and an operating system" {
    try expectEqualStrings("windows", Target.windows.defaultChannel());
    try expectEqualStrings("windows-installer", Target.installer.defaultChannel());
    try expectEqualStrings("linux", Target.linux.defaultChannel());
    try expectEqualStrings("mac", Target.macos.defaultChannel());
    // itch.io reads "html5" in a channel's name as a game played in the browser.
    try expectEqualStrings("html5", Target.web.defaultChannel());
    try expectEqualStrings("Web", Target.web.label());
    try expectEqual(std.Target.Os.Tag.wasi, Target.web.os());
    try expectEqual(std.Target.Os.Tag.windows, Target.installer.os());
    try expectEqual(std.Target.Os.Tag.macos, Target.macos.os());
    for (publish_settings.all_targets) |target| try expectEqual(target, Target.parse(target.text()).?);
    try expectEqual(@as(?Target, null), Target.parse("amiga"));
}

test "an itch.io page is user/game, a channel is one word and an update URL is https" {
    for ([_][]const u8{ "", "someone/my-game", "a_b/c-d-9" }) |good| try expect(publish_settings.validItchPage(good));
    for ([_][]const u8{ "someone", "/game", "someone/", "a/b/c", "some one/game", "a/b?c" }) |bad| try expect(!publish_settings.validItchPage(bad));
    for ([_][]const u8{ "windows", "win-64.beta", "mac_os" }) |good| try expect(publish_settings.validChannel(good));
    const too_long: [publish_settings.max_channel_bytes + 1]u8 = @splat('x');
    for ([_][]const u8{ "", "has space", "a/b", &too_long }) |bad| try expect(!publish_settings.validChannel(bad));
    for ([_][]const u8{ "", "https://example.com/game", "HTTPS://Example.com" }) |good| try expect(publish_settings.validUpdateUrl(good));
    for ([_][]const u8{ "http://example.com", "https://", "ftp://x", "https://a b" }) |bad| try expect(!publish_settings.validUpdateUrl(bad));
}

test "a target listed twice is refused, and so is a channel for no target" {
    try expectError(error.InvalidPublishSettings, (publish_settings.Settings{ .targets = &.{ .windows, .windows } }).validate());
    const good = try manifest.parse(allocator, "{\"name\":\"G\",\"publish\":{\"targets\":[\"linux\",\"windows\"],\"channels\":{\"linux\":\"linux-64\"}}}");
    defer good.deinit();
    const settings = good.value.publish.?;
    try expectEqualStrings("linux-64", settings.channel(.linux));
    try expectEqualStrings("windows", settings.channel(.windows));
    try expect(settings.builds(.windows) and !settings.builds(.macos));
    try expectError(error.InvalidPublishSettings, manifest.parse(allocator, "{\"name\":\"G\",\"publish\":{\"channels\":{\"amiga\":\"x\"}}}"));
    const browser = try manifest.parse(allocator, "{\"name\":\"G\",\"publish\":{\"targets\":[\"web\",\"windows\"]}}");
    defer browser.deinit();
    try expect(browser.value.publish.?.builds(.web));
    try expectEqualStrings("html5", browser.value.publish.?.channel(.web));
}

test "the manifest refuses a bad publish block and diagnose puts it on its line" {
    const text =
        \\{
        \\  "name": "G",
        \\  "publish": { "update_url": "http://insecure.example" }
        \\}
    ;
    try expectError(error.InvalidPublishSettings, manifest.parse(allocator, text));
    const problem = (try manifest.diagnose(allocator, text)) orelse return error.NoProblem;
    defer allocator.free(problem.message);
    try expectEqual(@as(u64, 3), problem.line);
    try expect(std.mem.indexOf(u8, problem.message, "publish") != null);
}

test "the doors print the resolved targets and a channel for every target" {
    const settings = publish_settings.Settings{ .targets = &.{ .windows, .installer }, .itch = "a/b", .update_url = "https://x.dev/g" };
    const text = try settings.json(allocator);
    defer allocator.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    const targets = parsed.value.object.get("targets").?.array.items;
    try expectEqual(@as(usize, 2), targets.len);
    try expectEqualStrings("installer", targets[1].string);
    try expectEqualStrings("mac", parsed.value.object.get("channels").?.object.get("macos").?.string);
    try expectEqualStrings("https://x.dev/g", parsed.value.object.get("update_url").?.string);
}

test "what a build takes along is named by its path in the project, and no other way" {
    const parsed = try manifest.parse(allocator, "{\"name\":\"G\",\"publish\":{\"include\":[\"server/prod.env\",\"packages/x/.codex/\"]}}");
    defer parsed.deinit();
    const settings = parsed.value.publish.?;
    try expectEqual(@as(usize, 2), settings.include.len);
    try expectEqualStrings("server/prod.env", settings.include[0]);
    const text = try settings.json(allocator);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"packages/x/.codex/\"") != null);
    for ([_][]const u8{ "", "/etc/prod.env", "../prod.env", "server/../../prod.env", "C:/prod.env", "server\\\\prod.env", "a\\nb.env" }) |path| {
        errdefer std.debug.print("{s}\n", .{path});
        const json = try std.fmt.allocPrint(allocator, "{{\"name\":\"G\",\"publish\":{{\"include\":[\"{s}\"]}}}}", .{path});
        defer allocator.free(json);
        try expectError(error.InvalidPublishSettings, manifest.parse(allocator, json));
    }
    const patch = try publish_settings.manifestPatch(allocator, "{\"include\":[\"server/prod.env\"]}");
    defer allocator.free(patch);
    try expectEqualStrings("{\"publish\":{\"include\":[\"server/prod.env\"]}}", patch);
    for ([_][]const u8{ "{\"include\":\"server/prod.env\"}", "{\"include\":[3]}" }) |bad| try expectError(error.InvalidPublishSettings, publish_settings.manifestPatch(allocator, bad));
}

test "a patch names only the known keys, with the right types, and null resets" {
    const patch = try publish_settings.manifestPatch(allocator, "{\"targets\":[\"windows\"],\"itch\":null,\"channels\":{\"windows\":\"win\"}}");
    defer allocator.free(patch);
    try expectEqualStrings("{\"publish\":{\"targets\":[\"windows\"],\"itch\":null,\"channels\":{\"windows\":\"win\"}}}", patch);
    for ([_][]const u8{
        "{\"butler\":\"C:/b.exe\"}",
        "{\"targets\":\"windows\"}",
        "{\"targets\":[\"amiga\"]}",
        "{\"itch\":3}",
        "{\"channels\":{\"amiga\":\"x\"}}",
        "{\"channels\":{\"windows\":7}}",
        "[\"windows\"]",
        "not json",
    }) |bad| try expectError(error.InvalidPublishSettings, publish_settings.manifestPatch(allocator, bad));
}
