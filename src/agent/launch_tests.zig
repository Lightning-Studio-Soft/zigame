//! What an agent's program is given, and that none is started any other way.
const std = @import("std");
const builtin = @import("builtin");
const account_mod = @import("account.zig");
const api = @import("api.zig");
const claude = @import("claude.zig");
const codex = @import("codex.zig");
const discover = @import("discover.zig");
const folder_walk = @import("../util/folder_walk.zig");
const gemini = @import("gemini.zig");
const antigravity = @import("antigravity.zig");
const launch = @import("launch.zig");
const models = @import("models.zig");
const program_path = @import("../util/program_path.zig");
const secret_words = @import("../util/secret_words.zig");
const stand_ins = @import("setup_stand_ins.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Map = std.process.Environ.Map;
const testing = std.testing;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const is_windows = builtin.os.tag == .windows;

const home = if (is_windows) "C:\\home" else "/home/person";

/// A computer's environment for a test, with a home folder and nothing else.
fn aComputer() !Map {
    var map: Map = .init(testing.allocator);
    errdefer map.deinit();
    try map.put(launch.home_variable, home);
    try map.put("PATH", "/bin");
    return map;
}

test "an agent gets this computer's environment, less what an outer session of one left there" {
    var computer = try aComputer();
    defer computer.deinit();
    try computer.put("CLAUDECODE", "1");
    try computer.put("CLAUDE_CODE_SESSION_ID", "outer");
    try computer.put("CLAUDE_CODE_SESSION_ACCESS_TOKEN", "outer-token");
    try computer.put("CLAUDE_CODE_ENTRYPOINT", "another-program");
    try computer.put("CLAUDE_CODE_HOST_AUTH_ENV_VAR", "outer");
    try computer.put("CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST", "1");
    try computer.put("CODEX_THREAD_ID", "outer");
    // The person's own, for every start of theirs.
    try computer.put("CLAUDE_CONFIG_DIR", "/elsewhere/claude");
    try computer.put("ANTHROPIC_API_KEY", "of-the-computer");
    var given = try launch.environ(testing.allocator, &computer, null);
    defer given.deinit();
    for ([_][]const u8{ "CLAUDECODE", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_SESSION_ACCESS_TOKEN", "CLAUDE_CODE_HOST_AUTH_ENV_VAR", "CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST", "CODEX_THREAD_ID" }) |name| try expect(given.map.get(name) == null);
    // zigame says who it is, and never that it is another program.
    try expectEqualStrings("zigame", given.map.get("CLAUDE_CODE_ENTRYPOINT").?);
    try expectEqualStrings("/elsewhere/claude", given.map.get("CLAUDE_CONFIG_DIR").?);
    try expectEqualStrings("of-the-computer", given.map.get("ANTHROPIC_API_KEY").?);
    try expectEqualStrings(home, given.map.get(launch.home_variable).?);
    try expect(given.folder == null);
}

test "an account's folder and variables win over the computer's, and the home folder stays" {
    var computer = try aComputer();
    defer computer.deinit();
    try computer.put("CLAUDE_CONFIG_DIR", "/elsewhere/claude");
    try computer.put("ANTHROPIC_BASE_URL", "https://of-the-computer.example.com");
    const set_up = try launch.SetUp.make(testing.allocator, .{
        .id = "claude-2",
        .agent = .claude,
        .name = "Work",
        .folder = "~/.claude-work",
        .variables = &.{ .{ .name = "ANTHROPIC_BASE_URL", .value = "https://gateway.example.com" }, .{ .name = "ANTHROPIC_AUTH_TOKEN", .value = "made-up-token", .secret = true } },
    }, home);
    defer set_up.release();
    var given = try launch.environ(testing.allocator, &computer, set_up);
    defer given.deinit();
    const folder = try std.fs.path.join(testing.allocator, &.{ home, ".claude-work" });
    defer testing.allocator.free(folder);
    try expectEqualStrings(folder, given.map.get("CLAUDE_CONFIG_DIR").?);
    try expectEqualStrings(folder, given.folder.?);
    try expectEqualStrings("https://gateway.example.com", given.map.get("ANTHROPIC_BASE_URL").?);
    try expectEqualStrings("made-up-token", given.map.get("ANTHROPIC_AUTH_TOKEN").?);
    try expectEqualStrings(home, given.map.get(launch.home_variable).?);
    // The computer's own is as it was.
    try expectEqualStrings("/elsewhere/claude", computer.get("CLAUDE_CONFIG_DIR").?);
}

/// Whether `computer`'s own `name` is still there for an agent of `account`.
fn reaches(computer: *const Map, account: account_mod.Account, name: []const u8) !bool {
    const set_up = try launch.SetUp.make(testing.allocator, account, home);
    defer set_up.release();
    var given = try launch.environ(testing.allocator, computer, set_up);
    defer given.deinit();
    if (given.map.get(name) == null) return false;
    std.debug.print("{s} reaches {s} ({t})\n", .{ name, account.name, account.agent });
    return true;
}

test "this computer's own key does not pay for an account with a sign-in or a key of its own" {
    var computer = try aComputer();
    defer computer.deinit();
    const theirs = "the-computers-own";
    const Case = struct { account: account_mod.Account, name: []const u8, value: ?[]const u8 };
    const names = comptime account_mod.payers(.claude) ++ account_mod.payers(.codex);
    for (names) |name| try computer.put(name, theirs);
    try computer.put("AWS_REGION", theirs);
    for (account_mod.payers(.claude)) |name| try expect(!try reaches(&computer, .{ .id = "claude-2", .agent = .claude, .name = "Work", .folder = "~/.claude-work" }, name));
    for (account_mod.payers(.codex)) |name| try expect(!try reaches(&computer, .{ .id = "codex-2", .agent = .codex, .name = "Work", .folder = "~/.codex-work" }, name));
    const key = [_]account_mod.Variable{.{ .name = "ANTHROPIC_API_KEY", .value = "its-own-key", .secret = true }};
    // One made from "API key" has no folder, and its key would go to the computer's gateway.
    for ([_][]const u8{ "ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK" }) |name| try expect(!try reaches(&computer, .{ .id = "claude-2", .agent = .claude, .name = "By use", .variables = &key }, name));
    for ([_]Case{
        .{ .account = .{ .id = "claude-2", .agent = .claude, .name = "By use", .variables = &key }, .name = "ANTHROPIC_API_KEY", .value = "its-own-key" },
        // The cloud's own sign-in is this computer's.
        .{ .account = .{ .id = "claude-2", .agent = .claude, .name = "Bedrock", .variables = &.{.{ .name = "CLAUDE_CODE_USE_BEDROCK", .value = "1" }} }, .name = "AWS_REGION", .value = theirs },
        // Its own counts, and the other agent's is nothing to it.
        .{ .account = .{ .id = "claude-2", .agent = .claude, .name = "Work", .folder = "~/.claude-work", .variables = &key }, .name = "ANTHROPIC_API_KEY", .value = "its-own-key" },
        .{ .account = .{ .id = "claude-2", .agent = .claude, .name = "Work", .folder = "~/.claude-work", .variables = &key }, .name = "ANTHROPIC_AUTH_TOKEN", .value = null },
        .{ .account = .{ .id = "codex-2", .agent = .codex, .name = "Work", .folder = "~/.codex-work" }, .name = "ANTHROPIC_API_KEY", .value = theirs },
        // Without a folder it shares the usual one's sign-in, and so whatever pays there.
        .{ .account = .{ .id = "claude-2", .agent = .claude, .name = "Quiet", .variables = &.{.{ .name = "DISABLE_TELEMETRY", .value = "1" }} }, .name = "ANTHROPIC_API_KEY", .value = theirs },
        .{ .account = .{ .id = "claude", .agent = .claude, .folder = "~/elsewhere" }, .name = "ANTHROPIC_API_KEY", .value = theirs },
    }, 0..) |case, number| {
        errdefer std.debug.print("case {d}\n", .{number});
        const set_up = try launch.SetUp.make(testing.allocator, case.account, home);
        defer set_up.release();
        var given = try launch.environ(testing.allocator, &computer, set_up);
        defer given.deinit();
        const is = given.map.get(case.name);
        if (case.value) |wanted| try expectEqualStrings(wanted, is orelse "") else try expect(is == null);
    }
    var plain = try launch.environ(testing.allocator, &computer, null);
    defer plain.deinit();
    for (names) |name| try expectEqualStrings(theirs, plain.map.get(name).?);
}

test "an account's gateway inside a company goes past the system's proxy, and a proxy of its own stands" {
    program_path.forget();
    defer program_path.forget();
    try program_path.learn(.{ .path = "/of-a-new-terminal", .proxy = .{ .address = "http://proxy.example:8080", .past = "a.example," ++ program_path.short_names } });
    var computer = try aComputer();
    defer computer.deinit();
    const Given = struct { name: []const u8, value: ?[]const u8 };
    const past = "localhost,127.0.0.1,::1,a.example";
    const cases = [_]struct { variables: []const account_mod.Variable = &.{}, arguments: []const []const u8 = &.{}, given: []const Given }{
        .{ .given = &.{ .{ .name = "HTTPS_PROXY", .value = "http://proxy.example:8080" }, .{ .name = "NO_PROXY", .value = past }, .{ .name = "PATH", .value = "/of-a-new-terminal" } } },
        .{ .variables = &.{.{ .name = "SOME_GATEWAY", .value = "https://gateway:8443" }}, .given = &.{ .{ .name = "HTTPS_PROXY", .value = "http://proxy.example:8080" }, .{ .name = "NO_PROXY", .value = past ++ ",gateway" } } },
        // Codex has its gateway's address there, with quotes or without.
        .{ .arguments = &.{ "-c", "model_providers.gateway.base_url=https://gateway/v1" }, .given = &.{.{ .name = "no_proxy", .value = past ++ ",gateway" }} },
        .{ .arguments = &.{ "-c", "model_providers.gateway.base_url=\"https://gateway\"" }, .given = &.{.{ .name = "no_proxy", .value = past ++ ",gateway" }} },
        .{ .variables = &.{.{ .name = "HTTPS_PROXY", .value = "http://own.example:1" }}, .given = &.{ .{ .name = "HTTPS_PROXY", .value = "http://own.example:1" }, .{ .name = "https_proxy", .value = if (is_windows) "http://own.example:1" else null }, .{ .name = "NO_PROXY", .value = null } } },
        .{ .variables = &.{.{ .name = "NO_PROXY", .value = "own.example" }}, .given = &.{ .{ .name = "NO_PROXY", .value = "own.example" }, .{ .name = "no_proxy", .value = "own.example" } } },
        .{ .variables = &.{.{ .name = "PATH", .value = "/own" }}, .given = &.{.{ .name = "PATH", .value = "/own" }} },
    };
    for (cases, 0..) |case, number| {
        errdefer std.debug.print("case {d}\n", .{number});
        const set_up = try launch.SetUp.make(testing.allocator, .{ .id = "codex-2", .agent = .codex, .name = "Work", .variables = case.variables, .arguments = case.arguments }, home);
        defer set_up.release();
        var given = try launch.environ(testing.allocator, &computer, set_up);
        defer given.deinit();
        for (case.given) |one| {
            errdefer std.debug.print("{s} is {s}\n", .{ one.name, given.map.get(one.name) orelse "not there" });
            if (one.value) |wanted| try expectEqualStrings(wanted, given.map.get(one.name) orelse "") else try expect(given.map.get(one.name) == null);
        }
    }
    // Without an account it is what the computer has, and the proxy.
    var plain = try launch.environ(testing.allocator, &computer, null);
    defer plain.deinit();
    try expectEqualStrings(past, plain.map.get("NO_PROXY").?);
}

test "on Windows a variable is the same whatever its case, and the account's is the one that counts" {
    if (!is_windows) return error.SkipZigTest;
    var computer = try aComputer();
    defer computer.deinit();
    try computer.put("Https_Proxy", "http://of-the-computer:1");
    const set_up = try launch.SetUp.make(testing.allocator, .{ .id = "codex-2", .agent = .codex, .name = "Work", .variables = &.{.{ .name = "HTTPS_PROXY", .value = "http://of-the-account:2" }} }, home);
    defer set_up.release();
    var given = try launch.environ(testing.allocator, &computer, set_up);
    defer given.deinit();
    try expectEqualStrings("http://of-the-account:2", given.map.get("https_proxy").?);
    try expectEqual(computer.count() + 2, given.map.count());
}

test "a set-up in use hides its secrets in every text, and forgets them with its last holder" {
    const before = secret_words.count();
    const account: account_mod.Account = .{ .agent = .claude, .name = "Work", .variables = &.{ .{ .name = "ANTHROPIC_AUTH_TOKEN", .value = "marker-of-a-secret", .secret = true }, .{ .name = "PLAIN", .value = "marker-of-a-plain-one" } } };
    const first = try launch.SetUp.make(testing.allocator, account, null);
    const second = first.retain();
    var text = "the token marker-of-a-secret and marker-of-a-plain-one".*;
    secret_words.hide(&text);
    try expect(std.mem.indexOf(u8, &text, "marker-of-a-secret") == null);
    try expect(std.mem.indexOf(u8, &text, "marker-of-a-plain-one") != null);
    first.release();
    try expectEqual(before + 1, secret_words.count());
    second.release();
    try expectEqual(before, secret_words.count());
}

test "whoever would be started otherwise is another: a name and a list of models start nothing" {
    const Set = struct {
        fn same(one: ?account_mod.Account, other: ?account_mod.Account) !bool {
            const left = if (one) |account| try launch.SetUp.make(testing.allocator, account, home) else null;
            defer if (left) |set_up| set_up.release();
            const right = if (other) |account| try launch.SetUp.make(testing.allocator, account, home) else null;
            defer if (right) |set_up| set_up.release();
            return launch.startsTheSame(left, right);
        }
    };
    const work: account_mod.Account = .{
        .id = "claude-2",
        .agent = .claude,
        .name = "Work",
        .program = "/opt/claude",
        .folder = "~/.claude-work",
        .arguments = &.{ "--add-dir", "shared" },
        .variables = &.{ .{ .name = "ANTHROPIC_AUTH_TOKEN", .value = "a-made-up-token", .secret = true }, .{ .name = "PLAIN", .value = "one" } },
        .models = &.{"a-model"},
    };
    try expect(try Set.same(work, work));
    var renamed = work;
    renamed.name = "Day job";
    renamed.models = &.{};
    try expect(try Set.same(work, renamed));

    var changed: [7]account_mod.Account = @splat(work);
    changed[0].program = "/opt/another";
    changed[1].folder = "~/.claude-other";
    changed[2].arguments = &.{ "--add-dir", "another" };
    changed[3].arguments = &.{};
    changed[4].variables = &.{ .{ .name = "ANTHROPIC_AUTH_TOKEN", .value = "a-second-token!", .secret = true }, .{ .name = "PLAIN", .value = "one" } };
    changed[5].variables = &.{ .{ .name = "ANTHROPIC_AUTH_TOKEN", .value = "a-made-up-token", .secret = true }, .{ .name = "OTHER", .value = "one" } };
    changed[6].variables = work.variables[0..1];
    for (changed, 0..) |account, index| {
        errdefer std.debug.print("change {d} is not seen\n", .{index});
        try expect(!try Set.same(work, account));
        try expect(!try Set.same(account, work));
    }

    // The agent as it is found, and an account with nothing of its own.
    const usual: account_mod.Account = .{ .id = "claude", .agent = .claude, .name = "Claude Code" };
    try expect(try Set.same(null, null));
    try expect(try Set.same(null, usual));
    try expect(!try Set.same(null, work));
}

test "the person's arguments come before zigame's, which win" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const set_up = try launch.SetUp.make(testing.allocator, .{ .id = "codex-2", .agent = .codex, .name = "Router", .arguments = &.{ "-c", "model_provider=\"mine\"" } }, null);
    defer set_up.release();
    const config: api.SpawnConfig = .{ .provider = .codex, .executable = "codex", .cwd = "project", .mcp_url = "http://127.0.0.1:1/mcp", .set_up = set_up };
    const turn = try codex.CodexHost.buildArgv(arena, config, .workspace_write, null, &.{}, null);
    const server = try codex.CodexHost.buildAppServerArgv(arena, config, &.{}, null, null);
    // Before the command, where Codex takes them for either one.
    for ([_][]const []const u8{ turn, server }, [_][]const u8{ "exec", "app-server" }) |argv, command| {
        try expectEqualStrings("-c", argv[1]);
        try expectEqualStrings("model_provider=\"mine\"", argv[2]);
        try expectEqualStrings(command, argv[3]);
    }
    const work = try launch.SetUp.make(testing.allocator, .{ .id = "claude-2", .agent = .claude, .name = "Work", .arguments = &.{ "--add-dir", "shared" } }, null);
    defer work.release();
    const session = try claude.ClaudeHost.spawnArgv(arena, .{ .provider = .claude, .executable = "claude", .cwd = "project", .mcp_url = "http://127.0.0.1:1/mcp", .set_up = work }, "id", .{ .extra_args = &.{"--ours"} });
    try expectEqualStrings("--add-dir", session[session.len - 3]);
    try expectEqualStrings("shared", session[session.len - 2]);
    try expectEqualStrings("--ours", session[session.len - 1]);
}

test "the folder two set-ups share is told from two of their own" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var computer = try aComputer();
    defer computer.deinit();
    const usual = try std.fs.path.join(arena, &.{ home, ".codex" });
    try expectEqualStrings(usual, (try launch.folderOf(arena, .codex, null, &computer)).?);
    const key_only = try launch.SetUp.make(testing.allocator, .{ .id = "codex-2", .agent = .codex, .name = "Key" }, home);
    defer key_only.release();
    try expectEqualStrings(usual, (try launch.folderOf(arena, .codex, key_only, &computer)).?);
    const work = try launch.SetUp.make(testing.allocator, .{ .id = "codex-3", .agent = .codex, .name = "Work", .folder = "~/.codex-work" }, home);
    defer work.release();
    try expectEqualStrings(try std.fs.path.join(arena, &.{ home, ".codex-work" }), (try launch.folderOf(arena, .codex, work, &computer)).?);
}

// ─── Every start ─────────────────────────────────────────────────────────────

/// Says what it was started with, answers its version, and ends.
const script = if (is_windows)
    "@echo off\r\n>>\"%~dp0starts\" echo %~1^|%CLAUDE_CONFIG_DIR%%CODEX_HOME%^|%WORK_TOKEN%^|%CLAUDE_CODE_ENTRYPOINT%\r\nif \"%~1\"==\"--version\" echo 9.9.9\r\n"
else
    "#!/bin/sh\necho \"$1|$CLAUDE_CONFIG_DIR$CODEX_HOME|$WORK_TOKEN|$CLAUDE_CODE_ENTRYPOINT\" >> \"$(dirname \"$0\")/starts\"\nif [ \"$1\" = --version ]; then echo 9.9.9; fi\n";

/// Waits until the script was started with each of `firsts`, in any order, and checks that
/// every start had the account's folder and variable.
fn expectStarts(stand: *stand_ins.StandIn, firsts: []const []const u8, folder: []const u8) !void {
    var patience: Patience = .start(io, "the program's starts");
    while (true) : (try std.Io.sleep(io, .fromMilliseconds(20), .awake)) {
        const text = stand.tmp.dir.readFileAlloc(io, "bin/starts", stand.arena.allocator(), .limited(64 * 1024)) catch "";
        const there = for (firsts) |first| {
            const line = try std.fmt.allocPrint(stand.arena.allocator(), "{s}|", .{first});
            if (std.mem.indexOf(u8, text, line) == null) break false;
        } else true;
        if (!there) {
            _ = patience.due();
            continue;
        }
        const rest = try std.fmt.allocPrint(stand.arena.allocator(), "|{s}|made-up-token|zigame", .{folder});
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| if (!std.mem.endsWith(u8, std.mem.trimEnd(u8, line, " "), rest)) {
            std.debug.print("a start without the account: {s}\nexpected at its end:        {s}\n", .{ line, rest });
            return error.StartedWithoutTheAccount;
        };
        return;
    }
}

test "every question and every session of an agent is started with its account" {
    for ([_]api.Provider{ .claude, .codex, .antigravity }) |provider| {
        var stand = try stand_ins.StandIn.init();
        defer stand.deinit();
        const below = try std.fs.path.join(stand.arena.allocator(), &.{ "bin", stand_ins.nameOf(provider) });
        try stand.write(below, script);
        const executable = try stand.join(below);
        const has_folder = account_mod.folderVariable(provider) != null;
        const folder = if (has_folder) try stand.join("its-own") else "";
        const set_up = try launch.SetUp.make(testing.allocator, .{
            .id = try std.fmt.allocPrint(stand.arena.allocator(), "{t}-2", .{provider}),
            .agent = provider,
            .name = "Work",
            .program = executable,
            .folder = folder,
            .variables = &.{.{ .name = "WORK_TOKEN", .value = "made-up-token", .secret = true }},
        }, stand.path);
        defer set_up.release();

        // Its version, found where the person said.
        var found = try discover.discoverWith(testing.allocator, .{ .io = io, .env = .{}, .set_up = set_up }, provider);
        defer discover.deinitDiscovery(testing.allocator, &found);
        try expectEqualStrings(executable, found.executable.?);
        // Whether it is signed in.
        _ = discover.checkSignedIn(testing.allocator, io, executable, provider, set_up);
        const config: api.SpawnConfig = .{ .provider = provider, .executable = executable, .cwd = stand.path, .mcp_url = "http://127.0.0.1:1/mcp", .set_up = set_up };
        switch (provider) {
            .claude => {
                const host = try claude.ClaudeHost.create(testing.allocator, .{});
                defer host.destroy();
                try host.host().spawn(config);
                try expectStarts(&stand, &.{ "--version", "auth", "-p" }, folder);
            },
            .codex => {
                // Its models, the hook's trust, a turn.
                var list = try models.askCodex(testing.allocator, io, executable, set_up, false);
                defer list.deinit();
                const host = try codex.CodexHost.create(testing.allocator, .{ .transport = .exec });
                defer host.destroy();
                try host.host().spawn(config);
                try host.host().send(.{ .text = "hello" });
                try expectStarts(&stand, &.{ "--version", "login", "debug", "app-server", "exec" }, folder);
                // Codex starts in no folder that is not there.
                try expect(stand.exists("its-own"));
            },
            .antigravity => {
                var person = try launch.environ(testing.allocator, null, null);
                defer person.deinit();
                try person.put(launch.home_variable, stand.path);
                const host = try gemini.GeminiHost.create(testing.allocator, .{ .cli = &antigravity.antigravity_cli, .environ = &person.map });
                defer host.destroy();
                try host.host().spawn(config);
                try expectStarts(&stand, &.{ "--version", "login", "acp" }, folder);
            },
            .gemini => unreachable,
        }
    }
}

/// Who else in src/ starts a program, and what it is: never an agent. A new one goes here
/// with its reason, or through `launch.zig` when it is an agent's.
const others = [_]struct { file: []const u8, what: []const u8 }{
    .{ .file = "agent/launch.zig", .what = "the one place an agent is started" },
    .{ .file = "agent/maker_install.zig", .what = "the makers' installers and updates; no account has a part in them" },
    .{ .file = "blender/bridge.zig", .what = "Blender" },
    .{ .file = "blender/discover.zig", .what = "Blender's version" },
    .{ .file = "cli/launched_game.zig", .what = "a game" },
    .{ .file = "editor/agent_sign_in.zig", .what = "an agent's sign-in, in the environment launch.zig made" },
    .{ .file = "editor/assets_sheet.zig", .what = "the file manager" },
    .{ .file = "editor/chat_setup.zig", .what = "a command in the chat" },
    .{ .file = "agent/console_process.zig", .what = "what its callers hand it, and each of them is in this table" },
    .{ .file = "editor/lane_views_play.zig", .what = "a lane's game" },
    .{ .file = "editor/reveal.zig", .what = "the file manager" },
    .{ .file = "editor/video_maker.zig", .what = "zigame capture" },
    .{ .file = "lanes/workers.zig", .what = "zigame, a lane's engine" },
    .{ .file = "native/compiler.zig", .what = "the Zig compiler" },
    .{ .file = "native/web_link.zig", .what = "the linker of a browser build" },
    .{ .file = "ops/capture_ops.zig", .what = "ffmpeg" },
    .{ .file = "ops/gate14/fixture.zig", .what = "a test's git" },
    .{ .file = "ops/publish_ops.zig", .what = "a game on this computer" },
    .{ .file = "ops/test_children.zig", .what = "a play test's own zigame" },
    .{ .file = "ops/this_computer.zig", .what = "a program's version" },
    .{ .file = "ops/video_capture.zig", .what = "ffmpeg" },
    .{ .file = "package/engine_store_start.zig", .what = "zigame, from the Store's starter" },
    .{ .file = "package/platform_tools.zig", .what = "the systems' packaging tools" },
    .{ .file = "package/publish_butler.zig", .what = "itch.io's butler" },
    .{ .file = "package/signing.zig", .what = "the signing tools" },
    .{ .file = "package/signing_check.zig", .what = "the signing tools" },
    .{ .file = "package/update_engine.zig", .what = "zigame's own update" },
    .{ .file = "package/update_engine_msi.zig", .what = "Windows' installer" },
    .{ .file = "package/update_engine_run.zig", .what = "zigame's own update" },
    .{ .file = "packages/test_repo.zig", .what = "a test's git" },
    .{ .file = "platform/system_voice.zig", .what = "the system's voice" },
    .{ .file = "util/child_run.zig", .what = "every start of a program" },
    .{ .file = "util/git_process.zig", .what = "Git" },
    .{ .file = "util/system_proxy.zig", .what = "the system's proxy settings" },
    .{ .file = "util/tied_child.zig", .what = "a program that ends with this one" },
};

/// Whether the line `code` starts a program: `child_run` has a way of its own for each kind,
/// and whatever is added there is called `run…`, `start…` or `spawn…` too.
fn startsProgram(code: []const u8) bool {
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, code, " \t"), "//")) return false;
    for ([_][]const u8{ "child_run.start", "child_run.spawn", "child_run.run", "ConsoleProcess.start" }) |call| {
        if (std.mem.indexOf(u8, code, call) != null) return true;
    }
    return false;
}

test "no agent is started past launch.zig: whoever else starts a program is known, with the reason" {
    try expect(startsProgram("    const result = child_run.run(allocator, io, .{"));
    try expect(startsProgram("        const process = console_card.ConsoleProcess.startWith(allocator, argv, cwd, display, .{});"));
    try expect(startsProgram("    const result = child_run.runScript(arena, io, options, handle) catch |err| switch (err) {"));
    try expect(!startsProgram("    const result = launch.run(allocator, io, &environ, .{"));
    try expect(!startsProgram("/// `child_run.run(…)` with what it holds"));
    var seen: [others.len]bool = @splat(false);
    var strangers: usize = 0;
    // A test binary runs at the build root.
    var dir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(testing.allocator);
    defer folder_walk.end(&walker, testing.io);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (std.mem.endsWith(u8, entry.basename, "_tests.zig")) continue;
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = path_buffer[0..entry.path.len];
        _ = std.mem.replace(u8, entry.path, "\\", "/", path);
        const source = try entry.dir.readFileAlloc(io, entry.basename, testing.allocator, .limited(4 * 1024 * 1024));
        defer testing.allocator.free(source);
        const known = for (others, 0..) |other, index| {
            if (std.mem.eql(u8, other.file, path)) break index;
        } else null;
        var number: usize = 0;
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            number += 1;
            if (!startsProgram(line)) continue;
            if (known) |index| {
                seen[index] = true;
                continue;
            }
            strangers += 1;
            std.debug.print("src/{s}:{d}: a program is started. An agent goes through agent/launch.zig, or a person's account is not the one that runs; another program goes into this test's table with its reason\n", .{ path, number });
        }
    }
    try expectEqual(@as(usize, 0), strangers);
    // The table names nobody who starts none any more. `child_run` and its own wrappers
    // start by other names.
    for (others, seen) |other, was_seen| {
        if (was_seen or std.mem.startsWith(u8, other.file, "util/")) continue;
        std.debug.print("{s} starts no program any more: take it out of the table\n", .{other.file});
        return error.TableIsOld;
    }
}
