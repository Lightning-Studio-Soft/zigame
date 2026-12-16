//! **One engine version, and everything that names it says the same thing**
//! (`version.zig`). The version is written once; these tests
//! hold every reader to it, so a release bump that forgets one fails here
//! rather than in a player's bug report.
const std = @import("std");
const version = @import("version.zig");
const manifest = @import("project/manifest.zig");
const agent_files = @import("project/agent_files.zig");
const runtimes = @import("package/runtimes.zig");
const launch = @import("package/launch.zig");
const mcp_server = @import("mcp/server.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "the engine version is a plain semantic version, and pre-1.0 is initial development" {
    const parsed = try std.SemanticVersion.parse(version.engine);
    try expectEqual(version.semantic.major, parsed.major);
    try expectEqual(version.semantic.minor, parsed.minor);
    try expectEqual(version.semantic.patch, parsed.patch);
    // Build metadata would put a `+` in a pin's file name and a git tag.
    try expect(std.mem.indexOfScalar(u8, version.engine, '+') == null);
    try expectEqual(parsed.major == 0, version.initial_development);
    try expectEqualStrings("v" ++ version.engine, version.tag);
    try expectEqualStrings("zigame " ++ version.engine, version.caption);
}

test "every reader of the engine version names the one in version.zig" {
    // A new project's `engine`, a replay header's `engine`, the agent guide's
    // stamp: all `manifest.engine_version`, which is this.
    try expectEqualStrings(version.engine, manifest.engine_version);
    try expectEqualStrings(version.engine, agent_files.engine_version);
    // What an MCP client sees in `serverInfo.version`.
    try expectEqualStrings(version.engine, mcp_server.version);
    // A fresh manifest is stamped with it.
    const fresh: manifest.Manifest = .{ .name = "Fresh" };
    try expectEqualStrings(version.engine, fresh.engine);
}

test "the embedded runtime pin is the one for this engine version and names its release tag" {
    var pin = try runtimes.parse(allocator, runtimes.pinned_json);
    defer pin.deinit();
    try expectEqualStrings(version.engine, pin.engine());
    // The pin's `release` is the GitHub Release of `v<engine>`: the tag
    // `release.yml` builds on.
    try expect(std.mem.endsWith(u8, pin.release(), "/releases/tag/" ++ version.tag));
}

test "a launch file records the engine that packaged the game, and one without it still reads" {
    const json = try launch.render(allocator, .{ .engine = version.engine });
    defer allocator.free(json);
    try expect(std.mem.indexOf(u8, json, "\"engine\": \"" ++ version.engine ++ "\"") != null);
    var parsed = try launch.parse(allocator, json);
    defer parsed.deinit();
    try expectEqualStrings(version.engine, parsed.value.engine);

    // A bundle built before the field existed still plays: the key is simply
    // absent, and "" means "an engine from before launch files said".
    var old = try launch.parse(allocator, "{\"zigame_launch\":1,\"project\":\"game\"}");
    defer old.deinit();
    try expectEqualStrings("", old.value.engine);
}
