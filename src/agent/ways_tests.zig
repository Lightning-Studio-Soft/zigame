//! The table of ways into an agent, and what is shown of a sign-in.
const std = @import("std");
const builtin = @import("builtin");
const account_mod = @import("account.zig");
const api = @import("api.zig");
const launch = @import("launch.zig");
const stand_ins = @import("setup_stand_ins.zig");
const ways = @import("ways.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqualStrings = testing.expectEqualStrings;
const is_windows = builtin.os.tag == .windows;

test "every way has a name of its own, says who it is for, and can be kept as an account where it is one" {
    for (std.enums.values(api.Provider)) |provider| {
        const all = ways.of(provider);
        try expect(all.len > 1);
        for (all, 0..) |way, index| {
            for (all[0..index]) |before| try expect(!std.mem.eql(u8, before.id, way.id) and !std.mem.eql(u8, before.name, way.name));
            try expect(way.name.len > 0 and std.mem.endsWith(u8, way.about, "."));
            try expect(ways.find(provider, way.id).? == &ways.of(provider)[index]);
            switch (way.how) {
                .account => |form| {
                    const account: account_mod.Account = .{ .agent = provider, .name = way.name, .variables = form.variables, .arguments = form.arguments };
                    if (account_mod.check(account, false)) |problem| {
                        std.debug.print("{t} {s}: {t}\n", .{ provider, way.id, problem });
                        return error.WayCannotBeKept;
                    }
                    // A key is never written where it could be read again.
                    for (form.variables) |variable| {
                        const is_key = std.mem.endsWith(u8, variable.name, "KEY") or std.mem.endsWith(u8, variable.name, "TOKEN");
                        try expect(variable.secret == is_key and (!is_key or variable.value.len == 0));
                    }
                },
                // What a program is told is in its help, so an older one is not offered it.
                .browser, .device => |args| if (args.len > 1 and provider != .claude) try expectEqualStrings(args[args.len - 1], way.needs),
                .key => |key| try expectEqualStrings(key.args[key.args.len - 1], way.needs),
                .outside => try expect(ways.plainSignIn(provider) == null),
            }
        }
    }
    try expect(ways.find(.claude, "device") == null);
}

test "only what the program that is there takes is offered" {
    const now = "Usage: codex login [OPTIONS]\n      --with-api-key\n      --with-access-token\n      --device-auth\n";
    const before = "Usage: codex login [OPTIONS]\n      --with-api-key\n";
    try expect(ways.isTaken(ways.find(.codex, "device").?, now));
    try expect(!ways.isTaken(ways.find(.codex, "device").?, before));
    try expect(!ways.isTaken(ways.find(.codex, "token").?, before));
    try expect(ways.isTaken(ways.find(.codex, "key").?, before));
    // Nobody knows: what every version takes.
    try expect(ways.isTaken(ways.find(.codex, "plan").?, ""));
    try expect(ways.isTaken(ways.find(.codex, "gateway").?, ""));
    try expect(!ways.isTaken(ways.find(.codex, "device").?, ""));

    var stand = try stand_ins.StandIn.init();
    defer stand.deinit();
    try stand.write("bin/helpful" ++ if (is_windows) ".cmd" else "", if (is_windows) "@echo off\r\necho --console --sso>&2\r\n" else "#!/bin/sh\necho '--console --sso' >&2\n");
    const help = try ways.askHelp(testing.allocator, testing.io, .claude, try stand.join("bin/helpful" ++ if (is_windows) ".cmd" else ""), null);
    defer testing.allocator.free(help);
    try expect(ways.isTaken(ways.find(.claude, "sso").?, help));
    try expect(!ways.isTaken(ways.find(.claude, "plan").?, help));
    const nothing = try ways.askHelp(testing.allocator, testing.io, .claude, try stand.join("bin/not-there"), null);
    defer testing.allocator.free(nothing);
    try expectEqualStrings("", nothing);
}

test "a page is shown and opened only on its maker's own hosts" {
    for ([_][]const u8{
        "https://claude.ai/oauth/authorize?code=true",
        "https://platform.claude.com/oauth/authorize?x=1",
        "https://CLAUDE.COM/x",
        "https://console.anthropic.com",
    }) |link| try expect(ways.isMakersLink(.claude, link));
    try expect(ways.isMakersLink(.codex, "https://auth.openai.com/codex/device"));
    try expect(ways.isMakersLink(.antigravity, "https://accounts.google.com/o/oauth2/auth?x=1"));
    for ([_][]const u8{
        "http://claude.ai/oauth",
        "https://claude.ai.example.com/oauth",
        "https://notclaude.ai/oauth",
        "https://claude.ai@example.com/oauth",
        "https://claude.ai:8443/oauth",
        "https://example.com/https://claude.ai/",
        "https://claude.ai\\@example.com/",
        "https://claude.ai/a b",
        "https://auth.openai.com/oauth",
        "https:///claude.ai",
        "https://",
        "",
    }) |link| {
        if (!ways.isMakersLink(.claude, link)) continue;
        std.debug.print("taken for Claude's: {s}\n", .{link});
        return error.NotTheMakers;
    }
    // Anybody may have a page under these.
    try expect(!ways.isMakersLink(.antigravity, "https://sites.google.com/view/sign-in"));
}

test "the code for another device is told from the words around it" {
    try expectEqualStrings("ABCD-EF9HI", ways.deviceCode("   ABCD-EF9HI\r").?);
    for ([_][]const u8{ "", "Follow these steps", "ABCD EFGHI", "abcd-efghi", "A-B", "2. Enter this one-time code", "-ABCDEFG", "ABC-DEF-GHI", "ONE-TIME CODE" }) |line| try expect(ways.deviceCode(line) == null);
}

test "why a sign-in did not work is said in plain words where its program says it" {
    const off = ways.whyNot(.codex, "Error logging in with device code: device code login is not enabled for this Codex server.").?;
    try expect(std.mem.indexOf(u8, off, "security settings") != null);
    try expectEqualStrings(off, ways.whyNot(.codex, "Device code request failed with status 403 Forbidden").?);
    try expect(ways.whyNot(.claude, "Couldn't log in: That code wasn't accepted. It may be incomplete").?.len > 0);
    try expect(ways.whyNot(.claude, "request failed: getaddrinfo ENOTFOUND claude.ai") != null);
    // Another maker's words say nothing here, and neither do words nobody knows.
    try expect(ways.whyNot(.claude, "device code login is not enabled") == null);
    try expect(ways.whyNot(.codex, "something went wrong") == null);
}

test "the command for a terminal is this set-up's own, and names no secret" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqualStrings("claude auth login", try ways.terminalCommand(arena, .claude, null, ways.plainSignIn(.claude)));
    try expectEqualStrings("gemini", try ways.terminalCommand(arena, .gemini, null, null));
    const home = if (is_windows) "C:\\home" else "/home/person";
    const work = try launch.SetUp.make(testing.allocator, .{
        .id = "codex-2",
        .agent = .codex,
        .name = "Work",
        .program = if (is_windows) "C:\\my programs\\codex.exe" else "/opt/my programs/codex",
        .folder = "~/.codex-work",
        .variables = &.{ .{ .name = "HTTPS_PROXY", .value = "http://proxy:8080" }, .{ .name = "WORK_TOKEN", .value = "marker-of-a-secret", .secret = true } },
    }, home);
    defer work.release();
    const command = try ways.terminalCommand(arena, .codex, work, &.{ "login", "--device-auth" });
    try expectEqualStrings(if (is_windows)
        "$env:CODEX_HOME='C:\\home\\.codex-work'; $env:HTTPS_PROXY='http://proxy:8080'; & 'C:\\my programs\\codex.exe' login --device-auth"
    else
        "CODEX_HOME=/home/person/.codex-work HTTPS_PROXY=http://proxy:8080 '/opt/my programs/codex' login --device-auth", command);
    try expect(std.mem.indexOf(u8, command, "marker-of-a-secret") == null);
}
