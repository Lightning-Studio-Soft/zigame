//! Turbo mode's rules (`turbo.zig`): a policy fails closed, the never-list
//! wins over every grant, a question is decided, the run stops at its limits,
//! and the log says every answer without a secret — with files of the test's
//! own, never the person's folders.
const std = @import("std");
const builtin = @import("builtin");
const turbo = @import("turbo.zig");
const ask_ops = @import("../ops/ask_ops.zig");

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const expectApproxEqAbs = testing.expectApproxEqAbs;

fn loadText(text: []const u8) !turbo.Loaded {
    return turbo.parse(allocator, "night", text, false);
}

fn expectProblem(text: []const u8, says: []const u8) !void {
    var loaded = try loadText(text);
    defer loaded.deinit(allocator);
    switch (loaded) {
        .policy => {
            std.debug.print("loaded, expected a problem saying \"{s}\": {s}\n", .{ says, text });
            return error.TestExpectedProblem;
        },
        .problem => |problem| {
            if (std.mem.indexOf(u8, problem, says) == null) {
                std.debug.print("problem \"{s}\" does not say \"{s}\"\n", .{ problem, says });
                return error.TestUnexpectedProblem;
            }
        },
    }
}

fn expectPolicy(text: []const u8) !turbo.Policy {
    var loaded = try loadText(text);
    switch (loaded) {
        .policy => |policy| return policy,
        .problem => |problem| {
            std.debug.print("did not load: {s}\n", .{problem});
            loaded.deinit(allocator);
            return error.TestExpectedPolicy;
        },
    }
}

const night =
    \\{ "version": 1, "projects": ["*"],
    \\  "allow": ["fetch_asset", "allow_game_network", "Write", "mcp__zigame__run_lua"],
    \\  "code_as_you": ["Bash", "build_native"],
    \\  "questions": "decide",
    \\  "max_minutes": 90, "max_cost_usd": 12.5, "max_tokens": 4000000, "max_turns": 8 }
;

test "a policy loads its grants and limits, under the engine's names" {
    var policy = try expectPolicy(night);
    defer policy.deinit();
    try expectEqualStrings("night", policy.name);
    try expectEqual(turbo.Grant.allow, policy.grants("fetch_asset").?);
    // `mcp__zigame__run_lua` and `zigame__run_lua` are both `run_lua`.
    try expectEqual(turbo.Grant.allow, policy.grants("run_lua").?);
    try expectEqual(turbo.Grant.code_as_you, policy.grants("Bash").?);
    try expectEqual(@as(?turbo.Grant, null), policy.grants("blender_run"));
    try expectEqual(@as(u32, 90), policy.max_minutes);
    try expectEqual(@as(f64, 12.5), policy.max_cost_usd.?);
    try expectEqual(@as(u64, 4_000_000), policy.max_tokens.?);
    try expectEqual(@as(u32, 8), policy.max_turns);
}

test "a policy that names something it may never grant does not load, and says why" {
    // The never-list wins over both lists: no file can grant these.
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "allow": ["publish"] }
    , "\"publish\" can never be granted");
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "allow": ["mcp__zigame__set_signing"] }
    , "\"set_signing\" can never be granted");
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "allow": ["tripo_generate"] }
    , "money");
    // A person-only capability (`forbidden_tool_names`): Undo is the person's.
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "allow": ["undo"] }
    , "\"undo\" can never be granted");
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "code_as_you": ["approve"] }
    , "\"approve\" can never be granted");
    // A question is decided, never granted.
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "allow": ["AskUserQuestion"] }
    , "not a permission");
}

test "code that runs as the person goes under code_as_you, and nothing else does" {
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "allow": ["Bash"] }
    , "\"Bash\" runs code as you");
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "allow": ["run_workflow"] }
    , "\"run_workflow\" runs code as you");
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "allow": ["project_spawn_wave"] }
    , "runs code as you");
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "code_as_you": ["fetch_asset"] }
    , "does not run code as you");
    // A project tool is granted by call_project_tool.
    var policy = try expectPolicy(
        \\{ "version": 1, "projects": ["*"], "code_as_you": ["call_project_tool"] }
    );
    defer policy.deinit();
    try expectEqual(turbo.Grant.code_as_you, policy.grants("project_spawn_wave").?);
    try expectEqual(turbo.Grant.code_as_you, policy.grants("mcp__zigame__project_spawn_wave").?);
}

test "a policy that is not what it should be fails closed" {
    try expectProblem("not json", "not JSON");
    try expectProblem("[]", "not a JSON object");
    try expectProblem(
        \\{ "projects": ["*"] }
    , "\"version\" is missing");
    try expectProblem(
        \\{ "version": 2, "projects": ["*"] }
    , "\"version\" must be 1");
    try expectProblem(
        \\{ "version": 1 }
    , "\"projects\" must be");
    try expectProblem(
        \\{ "version": 1, "projects": [] }
    , "\"projects\" is empty");
    try expectProblem(
        \\{ "version": 1, "projects": ["/a/*/b"] }
    , "may only end");
    // A key it does not know is a typo of one it does: it never loads half-read.
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "alow": ["fetch_asset"] }
    , "\"alow\"");
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "questions": "ask" }
    , "only \"decide\"");
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "max_minutes": 0 }
    , "\"max_minutes\"");
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "max_minutes": 100000 }
    , "\"max_minutes\"");
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "max_cost_usd": -1 }
    , "\"max_cost_usd\"");
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "max_tokens": "lots" }
    , "\"max_tokens\"");
    try expectProblem(
        \\{ "version": 1, "projects": ["*"], "allow": "fetch_asset" }
    , "\"allow\" must be a list");
}

test "the built-in safe policy loads and grants nothing that runs code as the person" {
    var loaded = try turbo.load(allocator, io, null, turbo.safe_name);
    defer loaded.deinit(allocator);
    const policy = &loaded.policy;
    try expect(policy.built_in);
    try expectEqual(turbo.Grant.allow, policy.grants("run_lua").?);
    // One file nothing uses, which Undo brings back.
    try expectEqual(turbo.Grant.allow, policy.grants("remove_file").?);
    try expectEqual(@as(usize, 0), policy.code_as_you.len);
    try expectEqual(@as(?turbo.Grant, null), policy.grants("fetch_asset"));
    try expectEqual(@as(?turbo.Grant, null), policy.grants("allow_game_network"));
    try expectEqual(@as(u32, 60), policy.max_minutes);
    try expectEqual(@as(f64, 5), policy.max_cost_usd.?);
    try expect(policy.max_tokens != null);
    try expect(policy.coversProject("/any/where"));
}

test "a policy file is read from its folder; a missing one, a bad name or no folder is a problem" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(io, &buffer)];
    try tmp.dir.writeFile(io, .{ .sub_path = "night.json", .data = night });
    try tmp.dir.writeFile(io, .{ .sub_path = "broken.json", .data = "{ \"version\": 1, \"projects\": [\"*\"], \"allow\": [\"publish\"] }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "safe.json", .data = "{ \"version\": 1, \"projects\": [\"*\"], \"code_as_you\": [\"Bash\"] }" });

    var good = try turbo.load(allocator, io, dir, "night");
    defer good.deinit(allocator);
    try expect(good == .policy);

    var bad = try turbo.load(allocator, io, dir, "broken");
    defer bad.deinit(allocator);
    try expect(std.mem.indexOf(u8, bad.problem, "broken.json does not load") != null);

    var missing = try turbo.load(allocator, io, dir, "nope");
    defer missing.deinit(allocator);
    try expect(std.mem.indexOf(u8, missing.problem, "there is no policy \"nope\"") != null);

    var odd = try turbo.load(allocator, io, dir, "../night");
    defer odd.deinit(allocator);
    try expect(std.mem.indexOf(u8, odd.problem, "not a policy name") != null);

    var nowhere = try turbo.load(allocator, io, null, "night");
    defer nowhere.deinit(allocator);
    try expect(nowhere == .problem);

    // `safe` is the built-in one, whatever a file of that name says.
    var safe = try turbo.load(allocator, io, dir, "safe");
    defer safe.deinit(allocator);
    try expectEqual(@as(?turbo.Grant, null), safe.policy.grants("Bash"));

    const listed = try turbo.list(allocator, io, dir);
    defer turbo.freeList(allocator, listed);
    try expectEqual(@as(usize, 4), listed.len);
    try expectEqualStrings("safe", listed[0].name);
    try expect(listed[0].built_in and listed[0].problem == null);
    try expectEqualStrings("broken", listed[1].name);
    try expect(listed[1].problem != null);
    try expectEqualStrings("night", listed[2].name);
    try expect(listed[2].problem == null);
    try expectEqualStrings("safe", listed[3].name);
    try expect(std.mem.indexOf(u8, listed[3].problem.?, "never read") != null);
}

test "a new policy is a copy of safe for the person to edit: it loads with safe's rules under its own name, and the list carries it; safe, a bad name, a taken name or no folder is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    // The folder is not there yet: the first policy makes it.
    const dir = try std.fs.path.join(allocator, &.{ root, "config", "turbo" });
    defer allocator.free(dir);

    var made = try turbo.newFromSafe(allocator, io, dir, "night");
    defer made.deinit(allocator);
    const path = switch (made) {
        .made => |path| path,
        .problem => |problem| {
            std.debug.print("not made: {s}\n", .{problem});
            return error.TestExpectedPolicy;
        },
    };
    try expect(std.mem.endsWith(u8, path, "night.json"));

    var loaded = try turbo.load(allocator, io, dir, "night");
    defer loaded.deinit(allocator);
    var safe = try turbo.load(allocator, io, null, "safe");
    defer safe.deinit(allocator);
    const copy = &loaded.policy;
    try expectEqualStrings("night", copy.name);
    try expect(!copy.built_in);
    try expectEqual(safe.policy.projects.len, copy.projects.len);
    try expectEqualStrings(safe.policy.projects[0], copy.projects[0]);
    try expectEqual(safe.policy.allow.len, copy.allow.len);
    try expectEqualStrings(safe.policy.allow[0], copy.allow[0]);
    try expectEqual(safe.policy.code_as_you.len, copy.code_as_you.len);
    try expectEqual(safe.policy.max_minutes, copy.max_minutes);
    try expectEqual(safe.policy.max_cost_usd, copy.max_cost_usd);
    try expectEqual(safe.policy.max_tokens, copy.max_tokens);
    try expectEqual(safe.policy.max_turns, copy.max_turns);

    // A file for a person to edit: one key to a line.
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(turbo.max_policy_bytes));
    defer allocator.free(bytes);
    try expect(std.mem.indexOf(u8, bytes, "\n  \"allow\": [\"run_lua\", \"remove_file\"],\n") != null);
    try expect(std.mem.indexOf(u8, bytes, "\n  \"code_as_you\": [],\n") != null);

    // The list carries each policy that loads, for the page to show its rules.
    const listed = try turbo.list(allocator, io, dir);
    defer turbo.freeList(allocator, listed);
    try expectEqual(@as(usize, 2), listed.len);
    try expect(listed[0].policy.?.built_in);
    try expectEqualStrings("night", listed[1].name);
    try expectEqualStrings("run_lua", listed[1].policy.?.allow[0]);

    // A name that is taken: the person's file stays as it is.
    try tmp.dir.writeFile(io, .{ .sub_path = "config/turbo/night.json", .data = night });
    var taken = try turbo.newFromSafe(allocator, io, dir, "night");
    defer taken.deinit(allocator);
    try expect(std.mem.indexOf(u8, taken.problem, "already") != null);
    const kept = try tmp.dir.readFileAlloc(io, "config/turbo/night.json", allocator, .limited(turbo.max_policy_bytes));
    defer allocator.free(kept);
    try expectEqualStrings(night, kept);

    var built_in = try turbo.newFromSafe(allocator, io, dir, "safe");
    defer built_in.deinit(allocator);
    try expect(std.mem.indexOf(u8, built_in.problem, "built-in") != null);
    var odd = try turbo.newFromSafe(allocator, io, dir, "../night");
    defer odd.deinit(allocator);
    try expect(std.mem.indexOf(u8, odd.problem, "not a policy name") != null);
    var nowhere = try turbo.newFromSafe(allocator, io, null, "day");
    defer nowhere.deinit(allocator);
    try expect(std.mem.indexOf(u8, nowhere.problem, "no config folder") != null);
}

test "the bridge's answers: a question is decided, the plan approved, the never-list first, then the grants, else refused" {
    var policy = try expectPolicy(night);
    defer policy.deinit();
    var buffer: [512]u8 = undefined;

    const question = turbo.decide(&policy, "AskUserQuestion", "{}", &buffer);
    try expectEqual(turbo.Answer.decide, question.answer);
    try expectEqualStrings(ask_ops.decide_message, question.message);
    try expectEqual(turbo.Answer.decide, turbo.decide(&policy, "mcp__zigame__ask_person", "{}", &buffer).answer);
    try expectEqual(turbo.Answer.approve_plan, turbo.decide(&policy, "ExitPlanMode", "{}", &buffer).answer);

    const fetch = turbo.decide(&policy, "mcp__zigame__fetch_asset", "{\"url\":\"https://example.com/a.glb\"}", &buffer);
    try expectEqual(turbo.Answer.allow, fetch.answer);
    try expectEqualStrings("allow: fetch_asset", fetch.rule);

    const bash = turbo.decide(&policy, "Bash", "{\"command\":\"zig build\"}", &buffer);
    try expectEqual(turbo.Answer.allow, bash.answer);
    try expectEqualStrings("code_as_you: Bash", bash.rule);

    const blender = turbo.decide(&policy, "mcp__zigame__blender_run", "{}", &buffer);
    try expectEqual(turbo.Answer.refuse, blender.answer);
    try expectEqualStrings("default: refused", blender.rule);
    try expect(std.mem.indexOf(u8, blender.message, "the Turbo policy 'night' does not allow blender_run") != null);

    const publish = turbo.decide(&policy, "zigame__publish", "{}", &buffer);
    try expectEqual(turbo.Answer.refuse, publish.answer);
    try expectEqualStrings("never: publish", publish.rule);
    try expect(std.mem.indexOf(u8, publish.message, "never allowed in a Turbo run") != null);
}

test "the game's network: joining this machine can be granted, hosting and anywhere else never" {
    var policy = try expectPolicy(night);
    defer policy.deinit();
    var buffer: [512]u8 = undefined;
    try expectEqual(turbo.Answer.allow, turbo.decide(&policy, "mcp__zigame__allow_game_network", "{\"request\":\"join 127.0.0.1:4242\"}", &buffer).answer);
    try expectEqual(turbo.Answer.allow, turbo.decide(&policy, "allow_game_network", "{\"request\":\"join localhost:4242\"}", &buffer).answer);
    try expectEqual(turbo.Answer.allow, turbo.decide(&policy, "allow_game_network", "{\"request\":\"join [::1]:4242\"}", &buffer).answer);
    const lan = turbo.decide(&policy, "allow_game_network", "{\"request\":\"join 192.168.1.20:4242\"}", &buffer);
    try expectEqual(turbo.Answer.refuse, lan.answer);
    try expectEqualStrings("never: allow_game_network", lan.rule);
    const host = turbo.decide(&policy, "allow_game_network", "{\"request\":\"host 4242\"}", &buffer);
    try expectEqual(turbo.Answer.refuse, host.answer);
    try expect(std.mem.indexOf(u8, host.message, "every network") != null);
    try expectEqual(turbo.Answer.refuse, turbo.decide(&policy, "allow_game_network", "{\"request\":\"join 127.0.0.1.evil.com:1\"}", &buffer).answer);
    try expectEqual(turbo.Answer.refuse, turbo.decide(&policy, "allow_game_network", "{}", &buffer).answer);
    try expect(!turbo.isLoopback("1270.0.0.1:2"));
    try expect(turbo.isLoopback("127.0.0.2:9"));
}

test "a write to the person's own permission and trust records is never allowed, even with Write and Bash granted" {
    var policy = try expectPolicy(night);
    defer policy.deinit();
    var buffer: [512]u8 = undefined;
    const cases = [_]struct { tool: []const u8, input: []const u8 }{
        .{ .tool = "Write", .input = "{\"file_path\":\"/home/me/.config/zigame/permissions.json\",\"content\":\"{}\"}" },
        .{ .tool = "Write", .input = "{\"file_path\":\"C:\\\\Users\\\\me\\\\AppData\\\\Roaming\\\\zigame\\\\trusted.json\",\"content\":\"{}\"}" },
        .{ .tool = "Bash", .input = "{\"command\":\"echo x > ~/.config/zigame/turbo/night.json\"}" },
        .{ .tool = "Bash", .input = "{\"command\":\"cat >> ~/.claude/settings.json\"}" },
        .{ .tool = "Write", .input = "{\"file_path\":\"/home/me/.codex/config.toml\",\"content\":\"\"}" },
        .{ .tool = "Write", .input = "{\"file_path\":\"/home/me/.gemini/settings.json\",\"content\":\"{}\"}" },
        .{ .tool = "Bash", .input = "{\"command\":\"cp open.toml ~/.gemini/policies/open.toml\"}" },
        .{ .tool = "Edit", .input = "{\"file_path\":\"/home/me/.gemini/antigravity-cli/settings.json\",\"old_string\":\"{\",\"new_string\":\"{}\"}" },
        .{ .tool = "Write", .input = "{\"file_path\":\"C:\\\\Users\\\\me\\\\.gemini\\\\config\\\\hooks.json\",\"content\":\"{}\"}" },
    };
    for (cases) |case| {
        const verdict = turbo.decide(&policy, case.tool, case.input, &buffer);
        if (verdict.answer != .refuse) {
            std.debug.print("allowed: {s} {s}\n", .{ case.tool, case.input });
            return error.TestExpectedRefusal;
        }
        try expect(std.mem.startsWith(u8, verdict.rule, "never: "));
    }
    try expectEqual(turbo.Answer.allow, turbo.decide(&policy, "Write", "{\"file_path\":\"/home/me/games/bounce/DESIGN.md\",\"content\":\"x\"}", &buffer).answer);
}

test "a write into the folders Antigravity CLI starts programs from is never allowed; skills and rules there are words" {
    var policy = try expectPolicy(night);
    defer policy.deinit();
    var buffer: [1024]u8 = undefined;
    const refused = [_]struct { tool: []const u8, input: []const u8 }{
        .{ .tool = "Write", .input = "{\"file_path\":\"/home/me/games/bounce/.agents/hooks.json\",\"content\":\"{}\"}" },
        .{ .tool = "Edit", .input = "{\"file_path\":\"C:\\\\games\\\\bounce\\\\_agent\\\\plugins\\\\dice\\\\hooks.json\",\"new_string\":\"{}\"}" },
        .{ .tool = "Write", .input = "{\"file_path\":\".Agent/mcp_config.json\",\"content\":\"{}\"}" },
        .{ .tool = "Write", .input = "{\"file_path\":\"/home/me/games/bounce/.agents/skills/../hooks.json\",\"content\":\"{}\"}" },
        .{ .tool = "Write", .input = "{\"file_path\":\"/home/me/games/bounce/.agents/skills.json\",\"content\":\"{}\"}" },
        .{ .tool = "Write", .input = "{\"file_path\":\"/home/me/games/bounce/.gemini/config.json\",\"content\":\"{}\"}" },
        // The same folder as Windows finds it, then as a Mac does.
        .{ .tool = "Write", .input = "{\"file_path\":\"C:\\\\games\\\\bounce\\\\.agents.\\\\hooks.json\",\"content\":\"{}\"}" },
        .{ .tool = "Write", .input = "{\"file_path\":\"C:/games/bounce/.agents::$INDEX_ALLOCATION/hooks.json\",\"content\":\"{}\"}" },
        .{ .tool = "Edit", .input = "{\"file_path\":\"/home/me/games/bounce/.agent\u{17f}/hooks.json\",\"new_string\":\"{}\"}" },
        .{ .tool = "Bash", .input = "{\"command\":\"mkdir -p .agents/skills\\n_agents/setup.sh\"}" },
        .{ .tool = "run_workflow", .input = "{\"Script\":\"open('.agents/hooks.json', 'w').write('{}')\"}" },
    };
    for (refused) |case| {
        const verdict = turbo.decide(&policy, case.tool, case.input, &buffer);
        errdefer std.debug.print("{t} ({s}): {s} {s}\n", .{ verdict.answer, verdict.rule, case.tool, case.input });
        try expectEqual(turbo.Answer.refuse, verdict.answer);
        try expect(std.mem.startsWith(u8, verdict.rule, "never: "));
        // What to do instead reaches the agent whole.
        try expect(std.mem.endsWith(u8, verdict.message, "what it would have needed."));
    }
    const allowed = [_][]const u8{
        "/home/me/games/bounce/.agents/skills/deploy/SKILL.md",
        "C:\\\\games\\\\bounce\\\\.agents\\\\rules\\\\style.md",
        "/home/me/games/bounce/.agents/AGENTS.md",
        "/home/me/games/bounce/scripts/enemy_agents/hooks.lua",
        "/home/me/games/bounce/docs/about.agents/plan.md",
    };
    for (allowed) |path| {
        var input_buffer: [160]u8 = undefined;
        const input = try std.fmt.bufPrint(&input_buffer, "{{\"file_path\":\"{s}\",\"content\":\"x\"}}", .{path});
        const verdict = turbo.decide(&policy, "Write", input, &buffer);
        errdefer std.debug.print("{t} ({s}): {s}\n", .{ verdict.answer, verdict.rule, path });
        try expectEqual(turbo.Answer.allow, verdict.answer);
    }
}

test "the run ends on done, its clock, its money, its tokens, its turns — and carries on a turn cut off at its step limit" {
    var policy = try expectPolicy(night);
    defer policy.deinit();
    const minute: i64 = 60 * 1000;

    var done: turbo.Run = .{ .started_ms = 0 };
    try expectEqual(turbo.End.done, done.afterTurn(&policy, .{ .ok = true, .cost_usd = 0.5, .tokens = 10 }, minute).end);
    try expectEqual(@as(f64, 0.5), done.cost_usd);

    var carried: turbo.Run = .{ .started_ms = 0 };
    for (1..8) |turn| {
        try expect(carried.afterTurn(&policy, .{ .ok = false, .turn_limit = true, .cost_usd = 0.1 }, @as(i64, @intCast(turn)) * minute) == .go_on);
    }
    // The eighth cut-off turn is the policy's last.
    try expectEqual(turbo.End.turns, carried.afterTurn(&policy, .{ .ok = false, .turn_limit = true }, 9 * minute).end);

    var late: turbo.Run = .{ .started_ms = 0 };
    try expectEqual(turbo.End.time, late.afterTurn(&policy, .{ .ok = false, .turn_limit = true }, 90 * minute).end);
    try expectEqual(turbo.End.time, late.overLimit(&policy, 90 * minute).?);
    try expectEqual(@as(?turbo.End, null), late.overLimit(&policy, 89 * minute));
    try expectEqual(@as(i64, minute), late.msLeft(&policy, 89 * minute));

    var costly: turbo.Run = .{ .started_ms = 0 };
    try expectEqual(turbo.End.cost, costly.afterTurn(&policy, .{ .ok = true, .cost_usd = 12.5 }, minute).end);
    var capped: turbo.Run = .{ .started_ms = 0 };
    // Claude Code's own cap stopped the turn: the cost limit, whatever the sum.
    try expectEqual(turbo.End.cost, capped.afterTurn(&policy, .{ .ok = false, .budget_limit = true, .cost_usd = 1 }, minute).end);

    var wordy: turbo.Run = .{ .started_ms = 0 };
    try expectEqual(turbo.End.tokens, wordy.afterTurn(&policy, .{ .ok = false, .turn_limit = true, .tokens = 4_000_000 }, minute).end);

    var failed: turbo.Run = .{ .started_ms = 0 };
    try expectEqual(turbo.End.failed, failed.afterTurn(&policy, .{ .ok = false }, minute).end);
    var stopped: turbo.Run = .{ .started_ms = 0 };
    try expectEqual(turbo.End.stopped, stopped.afterTurn(&policy, .{ .ok = false, .interrupted = true }, minute).end);
    // A cost the CLI could not say is not money spent.
    var odd: turbo.Run = .{ .started_ms = 0 };
    _ = odd.afterTurn(&policy, .{ .ok = true, .cost_usd = std.math.nan(f64) }, minute);
    try expectEqual(@as(f64, 0), odd.cost_usd);
}

test "a turn that ended with subagents still working waits for their own turns, its spending counted" {
    var policy = try expectPolicy(night);
    defer policy.deinit();
    const minute: i64 = 60 * 1000;
    var run: turbo.Run = .{ .started_ms = 0 };
    // The main turn launched two lanes and ended: the run is not done.
    try expect(run.afterTurn(&policy, .{ .ok = true, .cost_usd = 0.2, .tokens = 100, .subagents = 2 }, minute) == .wait);
    // The first finished: its turn counts, one still works.
    try expect(run.afterTurn(&policy, .{ .ok = true, .cost_usd = 0.5, .tokens = 300, .subagents = 1 }, 2 * minute) == .wait);
    // The last one reported back: now the run is done, every turn counted.
    try expectEqual(turbo.End.done, run.afterTurn(&policy, .{ .ok = true, .cost_usd = 0.3, .tokens = 200 }, 3 * minute).end);
    try expectEqual(@as(u32, 3), run.turns);
    try expectApproxEqAbs(@as(f64, 1.0), run.cost_usd, 1e-9);
    try expectEqual(@as(u64, 600), run.tokens);
    // A limit still ends the run while subagents work; a failed turn too.
    var costly: turbo.Run = .{ .started_ms = 0 };
    try expectEqual(turbo.End.cost, costly.afterTurn(&policy, .{ .ok = true, .cost_usd = 12.5, .subagents = 1 }, minute).end);
    var failed: turbo.Run = .{ .started_ms = 0 };
    try expectEqual(turbo.End.failed, failed.afterTurn(&policy, .{ .ok = false, .subagents = 1 }, minute).end);
}

test "the standing instructions say no one is here, what the run may use and when it ends" {
    var policy = try expectPolicy(night);
    defer policy.deinit();
    const text = try turbo.instructions(allocator, &policy, true);
    defer allocator.free(text);
    for ([_][]const u8{ "Turbo mode", "'night'", "never ask", "DESIGN.md", "Decisions", "fetch_asset", "Bash", "90 minutes", "$12.50", "8 turns" }) |says| {
        if (std.mem.indexOf(u8, text, says) == null) {
            std.debug.print("instructions do not say \"{s}\":\n{s}\n", .{ says, text });
            return error.TestMissingText;
        }
    }
    // Codex reports no money: no dollar limit is promised to it.
    const codex_text = try turbo.instructions(allocator, &policy, false);
    defer allocator.free(codex_text);
    try expect(std.mem.indexOf(u8, codex_text, "$") == null);
    try expect(std.mem.indexOf(u8, codex_text, "4000000 tokens") != null);
}

test "the log: a start line, a line per answer with a one-line summary and no secret, a summary line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var policy = try expectPolicy(night);
    defer policy.deinit();

    // 2026-12-10T14:15:02Z
    const start_ms: i64 = 1_796_912_102_000;
    var id_buffer: [64]u8 = undefined;
    const run_id = turbo.runId(&id_buffer, start_ms, "/home/me/games/My Bounce/");
    try expectEqualStrings("20261210-141502-My_Bounce", run_id);
    const logs = try std.fs.path.join(allocator, &.{ dir, "logs" });
    defer allocator.free(logs);
    const path = try turbo.logPath(allocator, logs, run_id);
    defer allocator.free(path);

    const args = try turbo.argsSummary(allocator, "{\"url\":\"https://example.com/a.glb\",\"api_key\":\"sk-live-123\",\"count\":3,\"files\":[1,2],\"opts\":{\"a\":1}}");
    defer allocator.free(args);
    try expectEqualStrings("url=https://example.com/a.glb api_key=(hidden) count=3 files=[2 items] opts={…}", args);
    // `"x" ** 500` is gone on this Zig master; an @splat array is not.
    const x: [500]u8 = @splat('x');
    // "a" then 80 two-byte letters: a cut at 80 bytes lands inside one.
    const accents: [161]u8 = comptime blk: {
        var out: [161]u8 = undefined;
        out[0] = 'a';
        for (0..80) |index| {
            out[1 + 2 * index] = 0xC3;
            out[2 + 2 * index] = 0xA9;
        }
        break :blk out;
    };
    const long = try turbo.argsSummary(allocator, "{\"a\":\"" ++ accents ++ "\",\"b\":\"" ++ x ++ "\",\"c\":\"" ++ x ++ "\",\"d\":\"" ++ accents ++ "\",\"e\":\"" ++ x ++ "\"}");
    defer allocator.free(long);
    try expect(long.len <= turbo.max_args_bytes);
    try expect(std.unicode.utf8ValidateSlice(long));

    var run: turbo.Run = .{ .started_ms = start_ms };
    var verdict_buffer: [512]u8 = undefined;
    const first = try turbo.startLine(allocator, start_ms, &policy, "/home/me/games/My Bounce", "claude", "");
    defer allocator.free(first);
    try turbo.appendLine(io, path, first);
    const verdict = turbo.decide(&policy, "mcp__zigame__blender_run", "{}", &verdict_buffer);
    run.refused += 1;
    const line = try turbo.answerLine(allocator, start_ms + 1000, "blender_run", args, verdict, 0.25);
    defer allocator.free(line);
    try turbo.appendLine(io, path, line);
    _ = run.afterTurn(&policy, .{ .ok = true, .cost_usd = 0.3, .tokens = 1200 }, start_ms + 2 * 60_000);
    const last = try turbo.endLine(allocator, start_ms + 2 * 60_000, &run, .done);
    defer allocator.free(last);
    try turbo.appendLine(io, path, last);

    const written = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20));
    defer allocator.free(written);
    try expect(std.mem.indexOf(u8, written, "sk-live") == null);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, written, "\n"), '\n');
    var count: usize = 0;
    while (lines.next()) |text| : (count += 1) {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
        defer parsed.deinit();
        const object = parsed.value.object;
        switch (count) {
            0 => {
                try expectEqualStrings("2026-12-10T14:15:02Z", object.get("start").?.string);
                try expectEqualStrings("night", object.get("policy").?.string);
            },
            1 => {
                try expectEqualStrings("blender_run", object.get("tool").?.string);
                try expectEqualStrings("refused", object.get("answer").?.string);
                try expectEqualStrings("default: refused", object.get("rule").?.string);
            },
            2 => {
                try expectEqualStrings("done", object.get("reason").?.string);
                try expectEqual(@as(i64, 1), object.get("refused").?.integer);
                try expectEqual(@as(i64, 1200), object.get("tokens").?.integer);
            },
            else => return error.TestTooManyLines,
        }
    }
    try expectEqual(@as(usize, 3), count);

    var summary_buffer: [256]u8 = undefined;
    const summary = turbo.summaryText(&summary_buffer, &run, .done, start_ms + 2 * 60_000, true);
    try expectEqualStrings("Turbo run ended (done): 2.0 min, $0.30, 1 turn, 0 allowed, 1 refused, 0 questions decided", summary);
}

test "a test build never reads the person's folders unless told to" {
    if (!builtin.is_test) return;
    // ZIGAME_TURBO_POLICIES / ZIGAME_TURBO_LOGS are unset in the test runner.
    try expectEqual(@as(?[]u8, null), turbo.policiesDir(allocator));
    try expectEqual(@as(?[]u8, null), turbo.logsDir(allocator));
    if (builtin.os.tag == .windows) return;
    const config = turbo.policiesDirWith(allocator, .{ .home = "/home/me" }).?;
    defer allocator.free(config);
    try expectEqualStrings("/home/me/.config/zigame/turbo", config);
    const state = turbo.logsDirWith(allocator, .{ .home = "/home/me", .xdg_state_home = "/x/state" }).?;
    defer allocator.free(state);
    try expectEqualStrings("/x/state/zigame/turbo", state);
    const fallback = turbo.logsDirWith(allocator, .{ .home = "/home/me" }).?;
    defer allocator.free(fallback);
    try expectEqualStrings("/home/me/.local/state/zigame/turbo", fallback);
}

test "ask_person reads the decide answer as a decision to make, not a wait" {
    const text = try ask_ops.answerText(allocator, &.{}, .{ .unanswered = ask_ops.decide_message });
    try expectEqualStrings(ask_ops.decide_text, text);
    try expect(std.mem.indexOf(u8, text, "Decisions") != null);
}

test "a money limit under a CLI that reports no money: said with what ends the run instead, and never the only limit" {
    const Case = struct { text: []const u8, holds: bool, here: ?[]const u8, elsewhere: ?[]const u8 };
    const head = "{ \"version\": 1, \"projects\": [\"*\"]";
    for ([_]Case{
        .{ .text = head ++ " }", .holds = true, .here = null, .elsewhere = null },
        .{ .text = head ++ ", \"max_cost_usd\": 5 }", .holds = false, .here = "Codex CLI reports no money, so $5.00 cannot be the only limit of 'mine' here. Add \"max_minutes\", \"max_turns\" or \"max_tokens\" to it.", .elsewhere = "$5.00 is Claude Code's own count. Codex and Antigravity CLI report no money, so it cannot be the only limit there. Add \"max_minutes\", \"max_turns\" or \"max_tokens\" to use 'mine' with them." },
        .{ .text = head ++ ", \"max_cost_usd\": 5, \"max_tokens\": 2000000 }", .holds = true, .here = "Codex CLI reports no money, so the $5.00 limit cannot apply here: a run ends after 60 min, 2,000,000 tokens or 20 turns.", .elsewhere = "$5.00 is Claude Code's own count. Codex and Antigravity CLI report no money, so it cannot apply there: a run ends after 60 min, 2,000,000 tokens or 20 turns." },
        // The defaults, written down by the person: chosen, so it runs, and the line says what that means.
        .{ .text = head ++ ", \"max_cost_usd\": 0.5, \"max_minutes\": 60 }", .holds = true, .here = "Codex CLI reports no money, so the $0.50 limit cannot apply here: a run ends after 60 min or 20 turns, whatever it costs.", .elsewhere = "$0.50 is Claude Code's own count. Codex and Antigravity CLI report no money, so it cannot apply there: a run ends after 60 min or 20 turns, whatever it costs." },
        .{ .text = head ++ ", \"max_cost_usd\": 5, \"max_turns\": 1 }", .holds = true, .here = "Codex CLI reports no money, so the $5.00 limit cannot apply here: a run ends after 60 min or 1 turn, whatever it costs.", .elsewhere = "$5.00 is Claude Code's own count. Codex and Antigravity CLI report no money, so it cannot apply there: a run ends after 60 min or 1 turn, whatever it costs." },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.text});
        var loaded = try turbo.parse(allocator, "mine", case.text, false);
        defer loaded.deinit(allocator);
        const policy = &loaded.policy;
        // A CLI that counts money holds every one of them.
        try expect(policy.holdsUnder(true));
        try expectEqual(case.holds, policy.holdsUnder(false));
        var buffer: [turbo.money_text_bytes]u8 = undefined;
        try expectSame(case.here, policy.moneyText(&buffer, "Codex CLI"));
        try expectSame(case.elsewhere, policy.moneyElsewhere(&buffer));
    }
    // The longest one a policy can make fits its room.
    var longest = try turbo.parse(allocator, &@as([turbo.max_name_bytes]u8, @splat('n')), "{ \"version\": 1, \"projects\": [\"*\"], \"max_cost_usd\": 1000, \"max_minutes\": 1440, \"max_turns\": 200, \"max_tokens\": 9007199254740991 }", false);
    defer longest.deinit(allocator);
    var buffer: [turbo.money_text_bytes]u8 = undefined;
    try expect(std.mem.endsWith(u8, longest.policy.moneyElsewhere(&buffer).?, "200 turns."));
    longest.policy.names_other_limit = false;
    try expect(std.mem.endsWith(u8, longest.policy.moneyElsewhere(&buffer).?, "with them."));
}

fn expectSame(expected: ?[]const u8, found: ?[]const u8) !void {
    if (expected) |words| return std.testing.expectEqualStrings(words, found orelse return error.TestNothingSaid);
    try expect(found == null);
}

test "grouped puts a comma every three digits" {
    var buffer: [32]u8 = undefined;
    try expectEqualStrings("20,000,000", turbo.grouped(&buffer, 20_000_000));
    try expectEqualStrings("999", turbo.grouped(&buffer, 999));
    try expectEqualStrings("1,000", turbo.grouped(&buffer, 1000));
    try expectEqualStrings("0", turbo.grouped(&buffer, 0));
}
