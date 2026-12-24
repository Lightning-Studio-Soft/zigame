//! What an account may hold, and the line under a field that is wrong.
const std = @import("std");
const builtin = @import("builtin");
const account_mod = @import("account.zig");
const api = @import("api.zig");

const Account = account_mod.Account;
const Field = account_mod.Field;
const Problem = account_mod.Problem;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const is_windows = builtin.os.tag == .windows;

const root = if (is_windows) "C:\\" else "/";

fn expectProblem(tag: std.meta.Tag(Problem), field: Field, account: Account) !void {
    const problem = account_mod.check(account, true) orelse {
        std.debug.print("nothing is wrong, and {t} was expected\n", .{tag});
        return error.NoProblem;
    };
    try expectEqual(tag, std.meta.activeTag(problem));
    try expectEqual(field, problem.field());
}

test "an account with everything in its place is fine, and so is one that is only a name" {
    try expect(account_mod.check(.{ .agent = .claude, .name = "Work" }, true) == null);
    try expect(account_mod.check(.{
        .id = "claude-2",
        .agent = .claude,
        .name = "Work",
        .program = root ++ "opt/claude",
        .folder = "~/.claude-work",
        .arguments = &.{ "--add-dir", "../shared art", "--betas=one" },
        .variables = &.{ .{ .name = "ANTHROPIC_BASE_URL", .value = "https://gateway.example.com" }, .{ .name = "ANTHROPIC_AUTH_TOKEN", .value = "made-up-token", .secret = true } },
        .models = &.{ "opus", "vendor/some-model:free" },
    }, true) == null);
    // The agent as it is found needs no name; a new account does.
    try expect(account_mod.check(.{ .id = "codex", .agent = .codex, .program = root ++ "opt/codex" }, true) == null);
}

test "what is wrong is said at its field, before anything starts" {
    const long: [41]u8 = @splat('a');
    try expectProblem(.name_empty, .name, .{ .agent = .claude, .name = "  " });
    try expectProblem(.name_long, .name, .{ .agent = .claude, .name = &long });
    try expectProblem(.program_not_whole, .program, .{ .agent = .claude, .name = "Work", .program = "claude" });
    try expectProblem(.folder_not_whole, .folder, .{ .agent = .claude, .name = "Work", .folder = "claude-work" });
    try expectProblem(.folder_none_here, .folder, .{ .agent = .antigravity, .name = "Work", .folder = "~/.gemini-work" });
    try expectProblem(.argument_needs_dash, .arguments, .{ .agent = .claude, .name = "Work", .arguments = &.{"hello"} });
    try expectProblem(.model_name, .models, .{ .agent = .claude, .name = "Work", .models = &.{"--resume"} });
    const variables = struct {
        fn of(name: []const u8, value: []const u8) Account {
            const held = struct {
                var one: [1]account_mod.Variable = undefined;
            };
            held.one[0] = .{ .name = name, .value = value };
            return .{ .agent = .claude, .name = "Work", .variables = &held.one };
        }
    };
    try expectProblem(.variable_name, .variables, variables.of("", "x"));
    try expectProblem(.variable_name, .variables, variables.of("A=B", "x"));
    try expectProblem(.variable_name, .variables, variables.of("1ST", "x"));
    try expectProblem(.variable_value, .variables, variables.of("ONE", "a\nb"));
    // One place for the folder, whichever agent's variable it is, whatever its case.
    try expectProblem(.variable_folder, .variables, variables.of("CLAUDE_CONFIG_DIR", "/x"));
    try expectProblem(.variable_folder, .variables, variables.of("codex_home", "/x"));
    try expectProblem(.variable_home, .variables, variables.of("HOME", "/x"));
    try expectProblem(.variable_ours, .variables, variables.of("ZIGAME_HOOKS_TOKEN", "x"));
    try expectProblem(.variable_twice, .variables, .{ .agent = .claude, .name = "Work", .variables = &.{ .{ .name = "ONE", .value = "1" }, .{ .name = "ONE", .value = "2" } } });
}

test "a secret without its value is a problem of that field, and never started with" {
    const account: Account = .{ .agent = .claude, .name = "Work", .variables = &.{.{ .name = "ANTHROPIC_AUTH_TOKEN", .secret = true }} };
    try expectProblem(.variable_no_value, .variables, account);
    // The form shows one whose value it never read.
    try expect(account_mod.check(account, false) == null);
}

test "an argument that zigame gives the agent itself is refused, however it is written" {
    const Case = struct { agent: api.Provider, arguments: []const []const u8 };
    for ([_]Case{
        .{ .agent = .claude, .arguments = &.{"--dangerously-skip-permissions"} },
        .{ .agent = .claude, .arguments = &.{"--permission-mode=bypassPermissions"} },
        .{ .agent = .claude, .arguments = &.{ "--add-dir", "x", "--model", "opus" } },
        .{ .agent = .codex, .arguments = &.{"--yolo"} },
        .{ .agent = .codex, .arguments = &.{"-sdanger-full-access"} },
        .{ .agent = .codex, .arguments = &.{ "-c", "approval_policy=\"never\"" } },
        .{ .agent = .codex, .arguments = &.{"-csandbox_mode=\"danger-full-access\""} },
        .{ .agent = .codex, .arguments = &.{"--config=mcp_servers.zigame.url=\"http://example.com\""} },
        .{ .agent = .gemini, .arguments = &.{"--yolo"} },
        .{ .agent = .antigravity, .arguments = &.{"--dangerously-skip-permissions"} },
    }) |case| {
        expectProblem(.argument_ours, .arguments, .{ .agent = case.agent, .name = "Work", .arguments = case.arguments }) catch |err| {
            std.debug.print("{t} took {s}\n", .{ case.agent, case.arguments[0] });
            return err;
        };
    }
    // A provider of the person's own is theirs to name.
    try expect(account_mod.check(.{ .agent = .codex, .name = "Router", .arguments = &.{ "-c", "model_provider=\"mine\"", "-c", "model_providers.mine.base_url=\"https://router.example.com/v1\"" } }, true) == null);
}

test "a \"--\" is refused: what zigame adds after it would be no option any more" {
    try expectProblem(.argument_ends_options, .arguments, .{ .agent = .claude, .name = "Work", .arguments = &.{ "--name", "Ada", "--" } });
    try expectProblem(.argument_ends_options, .arguments, .{ .agent = .codex, .name = "Work", .arguments = &.{"--"} });
}

test "what nobody filled in yet is said before it is kept" {
    try expect(account_mod.checkFilledIn(.{ .agent = .claude, .name = "Work", .folder = "~/.claude-work" }) == null);
    const gateway: Account = .{ .agent = .codex, .name = "Gateway", .arguments = &.{ "-c", "model_providers.gateway.base_url=" ++ account_mod.example_address } };
    try expect(account_mod.checkFilledIn(gateway).? == .argument_address);
    const router: Account = .{ .agent = .claude, .name = "Router", .variables = &.{.{ .name = "ANTHROPIC_BASE_URL", .value = "https://" }} };
    try testing.expectEqualStrings("ANTHROPIC_BASE_URL", account_mod.checkFilledIn(router).?.variable_address);
    try expect(account_mod.checkFilledIn(.{ .agent = .claude, .name = "Work" }).? == .nothing_own);
}

test "an account that has nothing of its own is the same one again" {
    try expect(account_mod.isSameAgain(.{ .agent = .claude, .name = "Work" }));
    try expect(account_mod.isSameAgain(.{ .agent = .claude, .name = "Work", .models = &.{"some-model"} }));
    try expect(!account_mod.isSameAgain(.{ .agent = .claude, .name = "Work", .folder = "~/.claude-work" }));
    try expect(!account_mod.isSameAgain(.{ .agent = .codex, .name = "Work", .arguments = &.{"--search"} }));
    // The usual one is itself, changed or not.
    try expect(!account_mod.isSameAgain(.{ .id = "claude", .agent = .claude, .name = "Mine" }));
}

test "a variable that holds a key is known by its name, a number of tokens is not" {
    for ([_][]const u8{ "ANTHROPIC_API_KEY", "GH_TOKEN", "Secret", "APIKEY", "DB_PASSWORD", "AWS_SECRET_ACCESS_KEY" }) |name| try expect(account_mod.looksSecret(name));
    for ([_][]const u8{ "", "ANTHROPIC_BASE_URL", "MAX_THINKING_TOKENS", "CLAUDE_CODE_USE_BEDROCK", "AWS_REGION", "KEYBOARD" }) |name| try expect(!account_mod.looksSecret(name));
}

test "every sentence is there, fits its buffer and names no value" {
    var buffer: [account_mod.max_sentence]u8 = undefined;
    const longest: [account_mod.max_variable_name]u8 = @splat('N');
    const marker = "MARKER-VALUE";
    inline for (comptime std.meta.fieldNames(Problem)) |name| {
        const problem: Problem = switch (@FieldType(Problem, name)) {
            void => @unionInit(Problem, name, {}),
            api.Provider => @unionInit(Problem, name, .antigravity),
            []const u8 => @unionInit(Problem, name, &longest),
            else => comptime unreachable,
        };
        const said = problem.sentence(&buffer);
        try expect(said.len > 10 and std.mem.endsWith(u8, said, "."));
    }
    const account: Account = .{ .agent = .claude, .name = "Work", .variables = &.{.{ .name = "KEY", .value = marker ++ "\n", .secret = true }} };
    try expect(std.mem.indexOf(u8, account_mod.check(account, true).?.sentence(&buffer), marker) == null);
}

test "a line of arguments is split as it is meant, and written back so that it reads the same" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const split = try account_mod.splitArguments(arena, "  --add-dir \"C:\\my art\\\"  --note='say \"hi\"' --empty \"\" ");
    const expected = [_][]const u8{ "--add-dir", "C:\\my art\\", "--note=say \"hi\"", "--empty", "" };
    try expectEqual(expected.len, split.len);
    for (expected, split) |want, got| try expectEqualStrings(want, got);
    for ([_][]const []const u8{ &expected, &.{}, &.{"it's \"both\""}, &.{ "plain", "two words" } }) |arguments| {
        const again = try account_mod.splitArguments(arena, try account_mod.joinArguments(arena, arguments));
        try expectEqual(arguments.len, again.len);
        for (arguments, again) |want, got| try expectEqualStrings(want, got);
    }
    try testing.expectError(error.OpenQuote, account_mod.splitArguments(arena, "--note \"never closed"));
}

test "a ~ is the home folder, at the start alone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = root ++ "home";
    try expectEqualStrings(home, try account_mod.expand(arena, "~", home));
    try expectEqualStrings(try std.fs.path.join(arena, &.{ home, ".claude-work" }), try account_mod.expand(arena, "~/.claude-work", home));
    try expectEqualStrings("~other/x", try account_mod.expand(arena, "~other/x", home));
    try expectEqualStrings(root ++ "a/~/b", try account_mod.expand(arena, root ++ "a/~/b", home));
}

test "a path that is not there, is a folder or can't be started is said before anything starts; a folder may still be made" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    try tmp.dir.createDirPath(testing.io, "folder");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "text", .data = "x" });
    const look = struct {
        fn at(place: []const u8, account: Account) !?std.meta.Tag(Problem) {
            const problem = try account_mod.lookAtPaths(testing.allocator, testing.io, account, place) orelse return null;
            return std.meta.activeTag(problem);
        }
    };
    try expectEqual(.program_missing, (try look.at(home, .{ .agent = .claude, .program = "~/nothing" })).?);
    try expectEqual(.program_is_folder, (try look.at(home, .{ .agent = .claude, .program = "~/folder" })).?);
    if (!is_windows) try expectEqual(.program_not_runnable, (try look.at(home, .{ .agent = .claude, .program = "~/text" })).?);
    try expectEqual(.folder_is_file, (try look.at(home, .{ .agent = .claude, .folder = "~/text" })).?);
    try expect(try look.at(home, .{ .agent = .claude, .folder = "~/folder" }) == null);
    try expect(try look.at(home, .{ .agent = .claude, .folder = "~/not/there/yet" }) == null);
}

test "an account's folder is never one in a project, whose history would take the sign-in with it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    try tmp.dir.createDirPath(testing.io, "games/moon/tools");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "games/moon/project.json", .data = "{}" });
    for ([_][]const u8{ "~/games/moon", "~/games/moon/tools", "~/games/moon/.claude-work" }) |folder| {
        const problem = try account_mod.lookAtPaths(testing.allocator, testing.io, .{ .agent = .claude, .folder = folder }, home);
        try expectEqual(Problem.folder_in_project, problem orelse return error.Taken);
    }
    // Beside one it is its own, and a file of that name in the home folder means nothing.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "project.json", .data = "{}" });
    for ([_][]const u8{ "~/games/.claude-work", "~/.claude-work" }) |folder| {
        try expect(try account_mod.lookAtPaths(testing.allocator, testing.io, .{ .agent = .claude, .folder = folder }, home) == null);
    }
}

test "a Codex account with a provider of its own needs no sign-in at OpenAI, which its program can't tell" {
    try expect(account_mod.bringsSignIn(.{ .agent = .codex, .arguments = &.{ "-c", "model_provider=\"mine\"" } }));
    try expect(account_mod.bringsSignIn(.{ .agent = .codex, .arguments = &.{"--config=model_provider=mine"} }));
    // The others say so themselves, a key that is a variable of Codex's counts for nothing.
    try expect(!account_mod.bringsSignIn(.{ .agent = .claude, .variables = &.{.{ .name = "ANTHROPIC_API_KEY", .value = "1", .secret = true }} }));
    try expect(!account_mod.bringsSignIn(.{ .agent = .codex, .variables = &.{.{ .name = "OPENAI_API_KEY", .value = "1", .secret = true }} }));
    try expect(!account_mod.bringsSignIn(.{ .agent = .codex, .arguments = &.{ "-c", "model_providers.mine.name=\"Mine\"" } }));
}
