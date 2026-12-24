//! **Gateways, routers and clouds**: each of the ways that is an account of its own
//! (`ways.zig`), filled in as a person would, reaches the maker's program in the variables
//! and arguments that program reads. The program is a script that writes down what it was
//! given; what the real ones do with it was asked of them by hand.
const std = @import("std");
const builtin = @import("builtin");
const account_mod = @import("account.zig");
const accounts = @import("accounts.zig");
const antigravity = @import("antigravity.zig");
const api = @import("api.zig");
const claude = @import("claude.zig");
const codex = @import("codex.zig");
const gemini = @import("gemini.zig");
const launch = @import("launch.zig");
const stand_ins = @import("setup_stand_ins.zig");
const ways = @import("ways.zig");
const Patience = @import("../harness/patience.zig").Patience;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const is_windows = builtin.os.tag == .windows;

/// Writes down its arguments and its variables, answers its version, and ends.
const script = if (is_windows)
    "@echo off\r\n>>\"%~dp0told\" echo started: %*\r\n>>\"%~dp0told\" set\r\n>>\"%~dp0told\" echo that was all\r\nif \"%~1\"==\"--version\" echo 9.9.9\r\n"
else
    "#!/bin/sh\nhere=\"$(dirname \"$0\")\"\n{ echo \"started: $*\"; env; echo 'that was all'; } >> \"$here/told\"\nif [ \"$1\" = --version ]; then echo 9.9.9; fi\n";

const Case = struct {
    provider: api.Provider,
    way: []const u8,
    /// What the person fills in or adds.
    fills: []const account_mod.Variable = &.{},
    /// What the program has to be told, a line or a part of one each.
    told: []const []const u8,
};

const cases = [_]Case{
    .{ .provider = .claude, .way = "key", .fills = &.{.{ .name = "ANTHROPIC_API_KEY", .value = "made-up-key", .secret = true }}, .told = &.{"ANTHROPIC_API_KEY=made-up-key"} },
    .{ .provider = .claude, .way = "gateway", .fills = &.{
        .{ .name = "ANTHROPIC_BASE_URL", .value = "https://gateway.example.com" },
        .{ .name = "ANTHROPIC_AUTH_TOKEN", .value = "made-up-token", .secret = true },
    }, .told = &.{ "ANTHROPIC_BASE_URL=https://gateway.example.com", "ANTHROPIC_AUTH_TOKEN=made-up-token" } },
    .{ .provider = .claude, .way = "bedrock", .fills = &.{.{ .name = "AWS_BEARER_TOKEN_BEDROCK", .value = "made-up-bedrock-key", .secret = true }}, .told = &.{ "CLAUDE_CODE_USE_BEDROCK=1", "AWS_REGION=us-east-1", "AWS_BEARER_TOKEN_BEDROCK=made-up-bedrock-key" } },
    .{ .provider = .claude, .way = "vertex", .fills = &.{.{ .name = "ANTHROPIC_VERTEX_PROJECT_ID", .value = "made-up-project" }}, .told = &.{ "CLAUDE_CODE_USE_VERTEX=1", "CLOUD_ML_REGION=global", "ANTHROPIC_VERTEX_PROJECT_ID=made-up-project" } },
    .{ .provider = .codex, .way = "gateway", .fills = &.{.{ .name = "GATEWAY_KEY", .value = "made-up-gateway-key", .secret = true }}, .told = &.{
        "started: -c model_provider=gateway",
        "model_providers.gateway.base_url=https://gateway.example.com/v1",
        "model_providers.gateway.wire_api=responses",
        "model_providers.gateway.env_key=GATEWAY_KEY",
        "GATEWAY_KEY=made-up-gateway-key",
    } },
    .{ .provider = .codex, .way = "bedrock", .told = &.{ "started: -c model_provider=amazon-bedrock-runtime -c web_search=disabled", "AWS_REGION=us-east-2" } },
    .{ .provider = .antigravity, .way = "key", .fills = &.{.{ .name = "GEMINI_API_KEY", .value = "made-up-gemini-key", .secret = true }}, .told = &.{"GEMINI_API_KEY=made-up-gemini-key"} },
    .{ .provider = .antigravity, .way = "cloud", .told = &.{ "AGY_ADC_AUTH=true", "GOOGLE_CLOUD_LOCATION=global" } },
};

/// The way's own variables with what the person filled in, and what they added.
fn filled(arena: std.mem.Allocator, form: ways.How.Form, fills: []const account_mod.Variable) ![]const account_mod.Variable {
    var out: std.ArrayList(account_mod.Variable) = .empty;
    try out.appendSlice(arena, form.variables);
    outer: for (fills) |fill| {
        for (out.items) |*variable| if (std.mem.eql(u8, variable.name, fill.name)) {
            // A key of the table's is a secret there already.
            try testing.expectEqual(fill.secret, variable.secret);
            variable.value = fill.value;
            continue :outer;
        };
        try out.append(arena, fill);
    }
    return out.items;
}

/// A session of `provider` with `set_up`, as the editor starts one, and a first message.
fn runSession(provider: api.Provider, config: api.SpawnConfig, home: []const u8) !void {
    switch (provider) {
        .claude => {
            const host = try claude.ClaudeHost.create(allocator, .{});
            defer host.destroy();
            try host.host().spawn(config);
            try waitForSession(config.cwd);
        },
        .codex => {
            const host = try codex.CodexHost.create(allocator, .{ .transport = .exec });
            defer host.destroy();
            try host.host().spawn(config);
            try host.host().send(.{ .text = "hello" });
            try waitForSession(config.cwd);
        },
        .antigravity => {
            var person = try launch.environ(allocator, null, null);
            defer person.deinit();
            try person.put(launch.home_variable, home);
            const host = try gemini.GeminiHost.create(allocator, .{ .cli = &antigravity.antigravity_cli, .environ = &person.map });
            defer host.destroy();
            try host.host().spawn(config);
            try waitForSession(config.cwd);
        },
        .gemini => unreachable,
    }
}

/// The program was started and wrote down all of it.
fn waitForSession(cwd: []const u8) !void {
    var patience: Patience = .start(io, "the program's start");
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/bin/told", .{cwd});
    while (true) : (try std.Io.sleep(io, .fromMilliseconds(20), .awake)) {
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch "";
        defer if (text.len > 0) allocator.free(text);
        if (std.mem.indexOf(u8, text, "\nthat was all") != null) return;
        _ = patience.due();
    }
}

/// `cmd.exe` shows a script the quotes its arguments came in, a shell takes them off.
fn unquoted(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    return if (is_windows) std.mem.replaceOwned(u8, arena, text, "\"", "") else text;
}

test "every gateway, router and cloud of the table reaches its program as that program reads it" {
    for (cases) |case| {
        errdefer std.debug.print("{t}, {s}\n", .{ case.provider, case.way });
        var stand = try stand_ins.StandIn.init();
        defer stand.deinit();
        const arena = stand.arena.allocator();
        const below = try std.fs.path.join(arena, &.{ "bin", stand_ins.nameOf(case.provider) });
        try stand.write(below, script);
        const executable = try stand.join(below);
        const place: accounts.Place = .{ .folder = try stand.join("settings"), .home = stand.path };
        const form = ways.find(case.provider, case.way).?.how.account;
        const saved = try accounts.save(allocator, io, place, .{
            .agent = case.provider,
            .name = "Studio",
            .variables = try filled(arena, form, case.fills),
            .arguments = form.arguments,
        });
        if (saved == .problem) return error.NotKept;
        defer allocator.free(saved.done);
        var book = try accounts.read(allocator, io, place);
        defer book.deinit();
        const ready = try accounts.ready(allocator, io, place, book.find(saved.done).?);
        if (ready == .problem) return error.NotReady;
        const set_up = ready.set_up;
        defer set_up.release();
        try runSession(case.provider, .{ .provider = case.provider, .executable = executable, .cwd = stand.path, .mcp_url = "http://127.0.0.1:1/mcp", .set_up = set_up }, stand.path);
        const text = try stand.tmp.dir.readFileAlloc(io, "bin/told", arena, .limited(1 << 20));
        const heard = try unquoted(arena, text);
        for (case.told) |line| if (std.mem.indexOf(u8, heard, try unquoted(arena, line)) == null) {
            // Only what the script was started with: the rest is the computer's own.
            var lines = std.mem.tokenizeAny(u8, text, "\r\n");
            while (lines.next()) |told| if (std.mem.startsWith(u8, told, "started: ")) std.debug.print("{s}\n", .{told});
            std.debug.print("it was not told: {s}\n", .{line});
            return error.NotTold;
        };
        // A key stands in no argument, where every program on the computer could read it.
        for (case.fills) |fill| if (fill.secret) {
            var lines = std.mem.tokenizeAny(u8, text, "\r\n");
            while (lines.next()) |told| if (std.mem.startsWith(u8, told, "started: ")) try testing.expect(std.mem.indexOf(u8, told, fill.value) == null);
        };
    }
}
