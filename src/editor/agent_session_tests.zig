//! `AgentSession`: the state file, the instructions file, the approve bridge's
//! deny shapes and the pure helpers the chat pane leans on. Nothing here spawns
//! a CLI (the host is covered by `agent/claude_tests.zig`, the real CLI by the
//! probe).
const std = @import("std");
const agent_session = @import("agent_session.zig");
const agent = @import("../agent/agent.zig");
const Project = @import("../project/project.zig").Project;
const agent_recipes = @import("../project/agent_recipes.zig");
const art_styles = @import("../project/art_styles.zig");
const ops_api = @import("../ops/api.zig");

const AgentSession = agent_session.AgentSession;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

/// A fresh temp directory plus its absolute path.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        sandbox.len = try sandbox.tmp.dir.realPath(std.testing.io, &sandbox.buffer);
        return sandbox;
    }

    fn path(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }
};

fn noCli() agent.Discovery {
    return .{ .provider = .claude, .executable = null, .version = null, .install_hint = agent.discover.installHint(.claude) };
}

/// A discovery set where exactly `installed` providers have an executable.
/// The strings are static, so `deinitDiscovery` must not be given a real
/// allocator for them — `AgentSession` only frees non-null ones it owns, and
/// these tests pass `run_version = false` equivalents with `null` versions.
fn fakeDiscoveries(comptime installed: []const agent.Provider) [agent_session.provider_count]agent.Discovery {
    var set: [agent_session.provider_count]agent.Discovery = undefined;
    inline for (comptime std.enums.values(agent.Provider), 0..) |provider, index| {
        comptime var present = false;
        inline for (installed) |one| {
            if (one == provider) present = true;
        }
        set[index] = .{
            .provider = provider,
            // Owned copies: the session frees these on destroy.
            .executable = if (present) (testing.allocator.dupe(u8, "C:/fake/cli.exe") catch unreachable) else null,
            .version = null,
            .install_hint = agent.discover.installHint(provider),
        };
    }
    return set;
}

test "every CLI waits for an approval card longer than the card waits for the person" {
    // Run 3 of the dogfood game (docs/GAME_QUALITY.md): Claude Code gave each
    // MCP tool call 60 seconds, so a card nobody had answered within a minute
    // failed the call ("The operation timed out") while the card still waited
    // its ten minutes. The CLI's own limits must outlast the card's.
    const card_ms = agent_session.answer_timeout_seconds * std.time.ms_per_s;
    try testing.expect(agent.claude.tool_timeout_ms > card_ms);
    try testing.expect(agent.codex_hook.timeout_seconds * std.time.ms_per_s > card_ms);
}

test "agent.json round-trips the session id, provider and model; unknown fields are ignored" {
    const json = try agent_session.encodeState(testing.allocator, .{ .session_id = "b8ac497a-6e62-4b8b-a134-dc4a9677e136", .model = "claude-fable-5-1" });
    defer testing.allocator.free(json);
    try expect(std.mem.indexOf(u8, json, "\"session_id\": \"b8ac497a") != null);
    try expect(std.mem.indexOf(u8, json, "\"provider\": \"claude\"") != null);

    var parsed = try agent_session.parseState(testing.allocator, json);
    defer parsed.deinit();
    try expectEqualStrings("b8ac497a-6e62-4b8b-a134-dc4a9677e136", parsed.value.session_id.?);
    try expectEqualStrings("claude", parsed.value.provider);
    try expectEqualStrings("claude-fable-5-1", parsed.value.model.?);

    var sparse = try agent_session.parseState(testing.allocator, "{\"provider\":\"claude\",\"future\":1}");
    defer sparse.deinit();
    try expect(sparse.value.session_id == null);
    try expect(sparse.value.model == null);
    try expect(std.meta.isError(agent_session.parseState(testing.allocator, "not json")));
}

test "the instructions file names the project and the three verification habits" {
    const text = try agent_session.renderSystemPrompt(testing.allocator, "My Game");
    defer testing.allocator.free(text);
    try expect(std.mem.startsWith(u8, text, "# zigame editor session — My Game"));
    try expect(std.mem.indexOf(u8, text, "`screenshot`") != null);
    try expect(std.mem.indexOf(u8, text, "`check`") != null);
    try expect(std.mem.indexOf(u8, text, "`checkpoint`") != null);
    try expect(std.mem.indexOf(u8, text, "Undo") != null);
}

test "the instructions send every question to how_to first, about zigame itself too, and answer a person in plain words" {
    // Asked "can I sell my game" or "where are the settings", the agent
    // answered from memory: the line spoke of how a thing is built, no more.
    const text = try agent_session.renderSystemPrompt(testing.allocator, "My Game");
    defer testing.allocator.free(text);
    var lines = std.mem.splitSequence(u8, text, "\n- ");
    const line = while (lines.next()) |each| {
        if (std.mem.indexOf(u8, each, "`how_to`") != null) break each;
    } else return error.HowToMissing;
    for ([_][]const u8{ "what can zigame do", "never from memory", "plain words", "where to click" }) |needle| {
        if (std.mem.indexOf(u8, line, needle) == null) {
            std.debug.print("the standing instructions do not say \"{s}\" of how_to: {s}\n", .{ needle, line });
            return error.QuestionRuleMissing;
        }
    }
}

/// Bytes the standing instructions may take: they ride EVERY turn, a "make it
/// blue" as much as "make me a game", so growth is a cost every turn pays.
const system_prompt_budget_bytes: usize = 3 * 1024;

test "the instructions ask for craft when a game is asked for: a design, real assets, passes, the bar, a playtest" {
    // The 2026-10-10 baseline's shortfall 9 (docs/GAME_QUALITY.md): the agent
    // was told the mechanics — tools, screenshot, check, checkpoint — and
    // nothing about making a game good.
    const text = try agent_session.renderSystemPrompt(testing.allocator, "My Game");
    defer testing.allocator.free(text);

    // It points at the recipe by the recipe's own title and file, never a copy.
    const recipe = agent_recipes.find("real_game") orelse return error.RecipeMissing;
    try expect(std.mem.indexOf(u8, text, recipe.title) != null);
    try expect(std.mem.indexOf(u8, text, agent_recipes.pathFor("real_game").?) != null);

    for ([_][]const u8{
        "`DESIGN.md`", "art direction", "references", // plan first
        "CC0", "`CREDITS.md`", "never primitives as the look", // real assets
        "greybox", "dress", "light", "score", "feel", // passes
        "against the bar", // judge
        "`play_look`", "`run_tests`", // playtest
    }) |needle| {
        if (std.mem.indexOf(u8, text, needle) == null) {
            std.debug.print("the standing instructions do not say \"{s}\"\n", .{needle});
            return error.CraftMissing;
        }
    }

    // Every tool it names is one this engine has, and none is the person's alone.
    var tools_named: usize = 0;
    var parts = std.mem.splitScalar(u8, text, '`');
    var inside = false;
    while (parts.next()) |part| : (inside = !inside) {
        if (!inside or part.len < 3 or std.mem.indexOfScalar(u8, part, '_') == null) continue;
        const snake = for (part) |char| {
            if (!(std.ascii.isLower(char) or std.ascii.isDigit(char) or char == '_')) break false;
        } else true;
        if (!snake) continue;
        const known = for (ops_api.tools) |tool| {
            if (std.mem.eql(u8, tool.name, part)) break true;
        } else false;
        if (!known) {
            std.debug.print("the standing instructions name `{s}`, which is no tool of this engine\n", .{part});
            return error.UnknownTool;
        }
        for (ops_api.forbidden_tool_names) |forbidden| try expect(!std.mem.eql(u8, forbidden, part));
        tools_named += 1;
    }
    try expect(tools_named >= 4);

    if (text.len > system_prompt_budget_bytes) {
        std.debug.print("the standing instructions are {d} bytes; their budget is {d}\n", .{ text.len, system_prompt_budget_bytes });
        return error.InstructionsOverBudget;
    }
}

test "the full pass asks the person before building it: a few questions with a recommendation, their decisions in DESIGN.md, a check-in after every pass" {
    // Until then the
    // instructions said "Tell the person in three lines, then build". Since
    // 2026-12-05 the questions open the full pass, after the first look.
    const text = try agent_session.renderSystemPrompt(testing.allocator, "My Game");
    defer testing.allocator.free(text);
    for ([_][]const u8{
        "`ask_person`", "recommend", // how it asks
        "one level or several", "art style", "made for this game", "CC0 kit", "sound", "camera", // what it asks
        "Never assume", "small things", "\"just build it\"", // what it decides itself
        "\"Decisions\"", "show the plan", // the answers kept, the plan before building
        "ask before the next pass", // the check-in
    }) |needle| {
        if (std.mem.indexOf(u8, text, needle) == null) {
            std.debug.print("the standing instructions do not say \"{s}\"\n", .{needle});
            return error.JourneyMissing;
        }
    }
    try expect(std.mem.indexOf(u8, text, "then build") == null);
    try expect(text.len <= system_prompt_budget_bytes);
}

test "the instructions show the look before the layout and run the passes in the plan's order, reading one recipe file at a time" {
    // Fox run 5 (2026-10-18): asked for cel anime with art made in Blender, the
    // agent read every recipe at once (40.9 KB), scored 24 sounds and showed a
    // greybox of primitives before it made one model; the run was stopped at
    // the greybox. The first build pass is the look, and it is agreed.
    const text = try agent_session.renderSystemPrompt(testing.allocator, "My Game");
    defer testing.allocator.free(text);
    for ([_][]const u8{
        "the hero", "one piece of the world", // what the look pass makes
        "`blender_render`", "`screenshot`", // how it is shown
        "\"Is this the look?\"", // the question
        "only after a yes", // the layout waits
        "\"layout only — the art comes in pass N\"", // a greybox shown says what it is
        "in the plan's order", "no sound or screens before the look is approved", // the order holds
        "the one recipe a step needs", // a recipe file at a time, never all of them
    }) |needle| {
        if (std.mem.indexOf(u8, text, needle) == null) {
            std.debug.print("the standing instructions do not say \"{s}\":\n{s}\n", .{ needle, text });
            return error.LookFirstMissing;
        }
    }
    // The look is the first build pass: named before the greybox.
    const look_at = std.mem.indexOf(u8, text, "the hero") orelse return error.LookFirstMissing;
    const greybox_at = std.mem.indexOf(u8, text, "greybox") orelse return error.CraftMissing;
    try expect(look_at < greybox_at);
    // The old single file is never named.
    try expect(std.mem.indexOf(u8, text, agent_recipes.legacy_file_path) == null);
    if (text.len > system_prompt_budget_bytes) {
        std.debug.print("the standing instructions are {d} bytes; their budget is {d}\n", .{ text.len, system_prompt_budget_bytes });
        return error.InstructionsOverBudget;
    }
}

/// Whether the editor's session calls `name` with no approval card.
fn raisesNoCard(name: []const u8) bool {
    for (agent.api.engine_tool_names) |allowed| {
        if (std.mem.eql(u8, allowed, name)) return true;
    }
    return false;
}

test "a first idea gets a playable first look before any question: the engine's own pieces, no card, played, checked and kept, then ONE card offering the full art pass" {
    // The first hour's
    // first turn ("a top-down game where I'm a fox collecting mushrooms in a
    // forest") began with two cards of questions, as these instructions then
    // said ("Your first engine call is `ask_person`"), planned for 15 minutes,
    // raised about 40 approval cards (curl, unzip, Python, web searches and
    // fetches) and showed its first look after 25 min 55 s and $7.68. The
    // full pass's questions (fox run 5, 2026-10-18: every look by its label)
    // are the real-game recipe's first step, read before they are asked.
    const text = try agent_session.renderSystemPrompt(testing.allocator, "My Game");
    defer testing.allocator.free(text);

    const first_look = agent_recipes.find("first_look") orelse return error.FirstLookRecipeMissing;
    const real_game = agent_recipes.find("real_game") orelse return error.RecipeMissing;
    const section_at = std.mem.indexOf(u8, text, "## A first idea for a game") orelse {
        std.debug.print("the standing instructions have no first-look section:\n{s}\n", .{text});
        return error.FirstLookMissing;
    };
    const section_end = std.mem.indexOfPos(u8, text, section_at + 3, "\n## ") orelse return error.FullPassMissing;
    const section = text[section_at..section_end];
    for ([_][]const u8{
        first_look.title, agent_recipes.pathFor("first_look").?, // the recipe, by its own title and file
        "without asking", "too vague", // the question waits unless the idea cannot start
        "no web, downloads or shell", "`make_sound`", "`make_music`", // the engine's own pieces
        "`play_look`", "`check`", "`checkpoint`", // played and looked at in one call, checked and kept
        "ONE `ask_person` card", "full art and asset pass", "more gameplay", "own direction", // then one card
    }) |needle| {
        if (std.mem.indexOf(u8, section, needle) == null) {
            std.debug.print("the first-look section does not say \"{s}\":\n{s}\n", .{ needle, section });
            return error.FirstLookMissing;
        }
    }
    // Every tool it names raises no approval card, but the one question.
    var parts = std.mem.splitScalar(u8, section, '`');
    var inside = false;
    while (parts.next()) |part| : (inside = !inside) {
        if (!inside or std.mem.indexOfScalar(u8, part, '_') == null or std.mem.indexOfScalar(u8, part, '/') != null) continue;
        if (std.mem.eql(u8, part, "ask_person")) continue;
        if (!raisesNoCard(part)) {
            std.debug.print("the first-look section names `{s}`, which raises an approval card\n", .{part});
            return error.ApprovalCard;
        }
    }
    // The first look comes before the full pass; the old first rule is gone.
    const real_at = std.mem.indexOf(u8, text, real_game.title) orelse return error.RecipeMissing;
    try expect(section_at < real_at);
    try expect(std.mem.indexOf(u8, text, "first engine call is `ask_person`") == null);
    if (text.len > system_prompt_budget_bytes) {
        std.debug.print("the standing instructions are {d} bytes; their budget is {d}\n", .{ text.len, system_prompt_budget_bytes });
        return error.InstructionsOverBudget;
    }
}

test "denyReply is the CLI's deny shape" {
    const reply = try agent_session.denyReply(testing.allocator, "no \"answer\"");
    defer testing.allocator.free(reply);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, reply, .{});
    defer parsed.deinit();
    try expectEqualStrings("deny", parsed.value.object.get("behavior").?.string);
    try expectEqualStrings("no \"answer\"", parsed.value.object.get("message").?.string);
}

test "questionsArrayJson extracts the questions array and refuses anything else" {
    const input = "{\"questions\":[{\"question\":\"Red or blue?\",\"header\":\"Color\",\"options\":[{\"label\":\"Red\"},{\"label\":\"Blue\"}],\"multiSelect\":false}]}";
    const questions = (try agent_session.questionsArrayJson(testing.allocator, input)).?;
    defer testing.allocator.free(questions);
    try expect(std.mem.startsWith(u8, questions, "[{\"question\":\"Red or blue?\""));
    try expect((try agent_session.questionsArrayJson(testing.allocator, "{\"questions\":\"nope\"}")) == null);
    try expect((try agent_session.questionsArrayJson(testing.allocator, "{}")) == null);
    try expect((try agent_session.questionsArrayJson(testing.allocator, "[1,2]")) == null);
    try expect((try agent_session.questionsArrayJson(testing.allocator, "{broken")) == null);
}

test "isAuthError recognises the CLI's sign-in failures and nothing else" {
    try expect(agent_session.isAuthError("Not logged in · Please run /login"));
    try expect(agent_session.isAuthError("Invalid API key"));
    try expect(agent_session.isAuthError("OAuth token has expired"));
    // Claude Code 2.1.295 on the Mac, 2026-12-05, with an expired login: the
    // chips offered "Fix the error" (a paid turn failing the same way) instead
    // of Sign in, because neither "authentication" nor "oauth token" matched.
    try expect(agent_session.isAuthError("Failed to authenticate: OAuth session expired and could not be refreshed"));
    // The editor's own words for a Gemini CLI that has no key.
    try expect(agent_session.isAuthError(@import("../agent/gemini.zig").sign_in_text));
    try expect(!agent_session.isAuthError("interrupted"));
    try expect(!agent_session.isAuthError("Reached max turns (12)"));
    try expect(!agent_session.isAuthError(""));
}

test "firstLine skips blank and markdown-only lines and cuts at a code point boundary" {
    try expectEqualStrings("Done. The ball is red.", agent_session.firstLine("\n\n## Done. The ball is red.\nMore text", 80));
    try expectEqualStrings("héllo wörld", agent_session.firstLine("héllo wörld", 80));
    // "héllo" is 6 bytes; a cut inside the two-byte 'é' moves back to its start.
    try expectEqualStrings("h", agent_session.firstLine("héllo", 2));
    try expectEqualStrings("hé", agent_session.firstLine("héllo", 3));
    try expectEqualStrings("", agent_session.firstLine("  \n\t\n", 80));
}

test "without a CLI the session reports no_cli, spawn is NotInstalled, and the approve bridge denies a malformed question" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "Agentless", .{ .git = false });
    defer project.deinit();

    const session = try AgentSession.createWith(testing.allocator, &project, .{ .max_turns = 12 }, noCli());
    defer session.destroy();
    try expectEqual(agent_session.Status.no_cli, session.status);
    try expect(!session.available());
    // `--max-turns` is a Claude Code flag, so it lands on the Claude adapter.
    try expectEqualStrings("12", session.host.claude.options.extra_args[1]);
    try session.setMcpUrl("http://127.0.0.1:1/mcp");
    try testing.expectError(error.NotInstalled, session.spawn());
    try expect(!session.isRunning());

    // A question without a questions array is denied without waiting on anyone.
    const handler = session.approveHandler();
    const reply = try handler.call(handler.ctx, testing.allocator, .{ .tool_name = "AskUserQuestion", .input_json = "{\"nope\":1}", .tool_use_id = "toolu_1" });
    defer testing.allocator.free(reply);
    try expect(std.mem.startsWith(u8, reply, "{\"behavior\":\"deny\""));
    try expectEqual(0, session.host.claude.pending.count());
}

test "saveState writes .zigame/agent.json and loadState reads it back" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "State", .{ .git = false });
    defer project.deinit();

    const session = try AgentSession.createWith(testing.allocator, &project, .{}, noCli());
    defer session.destroy();
    var empty = session.loadState();
    defer empty.deinit();
    try expect(empty.session_id == null);

    session.session_id = try testing.allocator.dupe(u8, "0f0f0f0f-0f0f-4f0f-8f0f-0f0f0f0f0f0f");
    session.model = try testing.allocator.dupe(u8, "claude-fable-5-1");
    try session.saveState();
    try expect(project.exists(agent_session.state_file));

    var loaded = session.loadState();
    defer loaded.deinit();
    try expectEqualStrings("0f0f0f0f-0f0f-4f0f-8f0f-0f0f0f0f0f0f", loaded.session_id.?);
    try expectEqualStrings("claude-fable-5-1", loaded.model.?);

    // Another provider's active file cannot overwrite this provider's archive.
    try project.writeFile(agent_session.state_file, "{\"session_id\":\"x\",\"provider\":\"codex\"}");
    var foreign = session.loadState();
    defer foreign.deinit();
    try expectEqualStrings("0f0f0f0f-0f0f-4f0f-8f0f-0f0f0f0f0f0f", foreign.session_id.?);
}

// ─── Provider selection ─────────────────────────────────────────────────────

test "agent.provider is read out of raw project.json, which Manifest does not model" {
    try expect(agent_session.providerFromManifestJson(
        \\{"name":"G","agent":{"provider":"codex"}}
    ).? == .codex);
    try expect(agent_session.providerFromManifestJson(
        \\{"name":"G","agent":{"provider":"gemini","allow":["Read"]}}
    ).? == .gemini);
    try expect(agent_session.providerFromManifestJson(
        \\{"name":"G","agent":{"provider":"antigravity"}}
    ).? == .antigravity);
    // Absent, unknown or malformed: no opinion, so discovery decides.
    try expect(agent_session.providerFromManifestJson("{\"name\":\"G\"}") == null);
    try expect(agent_session.providerFromManifestJson(
        \\{"agent":{"provider":"copilot"}}
    ) == null);
    try expect(agent_session.providerFromManifestJson("{\"agent\":5}") == null);
    try expect(agent_session.providerFromManifestJson("not json") == null);
}

test "provider names round-trip through the spellings agent.json uses" {
    inline for (comptime std.enums.values(agent.Provider)) |provider| {
        const name = agent_session.providerName(provider);
        try expect(agent_session.providerFromName(name).? == provider);
    }
    try expectEqualStrings("codex", agent_session.providerName(.codex));
    try expect(agent_session.providerFromName("nope") == null);
}

test "an explicit provider wins over discovery and builds that adapter" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "Picky", .{ .git = false });
    defer project.deinit();

    const session = try AgentSession.createWithAll(
        testing.allocator,
        &project,
        .{ .provider = .codex },
        fakeDiscoveries(&.{ .claude, .codex }),
    );
    defer session.destroy();
    try expect(session.provider == .codex);
    try expect(session.host == .codex);
    // Read off the host, never assumed: Codex's prompts reach the engine
    // through its PermissionRequest hook.
    try expect(session.capabilities().approvals_via_mcp);
    try expectEqualStrings("Codex CLI", session.capabilities().display_name);
}

test "an explicitly selected missing Codex stays selected instead of silently using Claude" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "Choice", .{ .git = false });
    defer project.deinit();
    const session = try AgentSession.createWithAll(testing.allocator, &project, .{ .provider = .codex }, fakeDiscoveries(&.{.claude}));
    defer session.destroy();
    try expectEqual(agent.Provider.codex, session.provider);
    try expectEqual(agent_session.Status.no_cli, session.status);
}

test "switching away and back restores each provider's own conversation and model" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "Conversations", .{ .git = false });
    defer project.deinit();
    const session = try AgentSession.createWithAll(testing.allocator, &project, .{ .provider = .claude, .max_turns = 12 }, fakeDiscoveries(&.{ .claude, .codex }));
    defer session.destroy();
    try session.rememberSessionId("claude-conversation");
    session.model = try testing.allocator.dupe(u8, "claude-fable-5-1");
    try session.saveState();
    try session.switchProvider(.codex);
    try expect(session.session_id == null);
    try session.rememberSessionId("codex-conversation");
    session.model = try testing.allocator.dupe(u8, "configured-codex-model");
    try session.saveState();
    try session.switchProvider(.claude);
    var claude_state = session.loadState();
    defer claude_state.deinit();
    try expectEqualStrings("claude-conversation", claude_state.session_id orelse "");
    try expectEqualStrings("claude-fable-5-1", claude_state.model orelse "");
    try expectEqualStrings("12", session.host.claude.options.extra_args[1]);
    try session.switchProvider(.codex);
    var codex_state = session.loadState();
    defer codex_state.deinit();
    try expectEqualStrings("codex-conversation", codex_state.session_id orelse "");
    try expectEqualStrings("configured-codex-model", codex_state.model orelse "");
}

test "without a preference Claude wins, and without Claude whichever CLI exists" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "Fallback", .{ .git = false });
    defer project.deinit();

    {
        const session = try AgentSession.createWithAll(testing.allocator, &project, .{}, fakeDiscoveries(&.{ .gemini, .claude }));
        defer session.destroy();
        try expect(session.provider == .claude);
    }
    {
        const session = try AgentSession.createWithAll(testing.allocator, &project, .{}, fakeDiscoveries(&.{.codex}));
        defer session.destroy();
        try expect(session.provider == .codex);
        try expect(session.available());
    }
}

test "Google's two CLIs run when they are chosen, and are the last pick when nothing is" {
    inline for (.{ agent.Provider.gemini, agent.Provider.antigravity }) |google| {
        const name = @tagName(google);
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "Google", .{ .git = false });
        defer project.deinit();

        // Untested, so neither comes ahead of
        // a tested CLI by itself.
        {
            const session = try AgentSession.createWithAll(testing.allocator, &project, .{}, fakeDiscoveries(&.{ google, .codex }));
            defer session.destroy();
            try expect(session.provider == .codex);
        }
        {
            const session = try AgentSession.createWithAll(testing.allocator, &project, .{}, fakeDiscoveries(&.{google}));
            defer session.destroy();
            try expect(session.provider == google);
            try expect(session.available());
        }
        // The person's, the project's or the last session's choice is obeyed.
        {
            const session = try AgentSession.createWithAll(testing.allocator, &project, .{ .provider = google }, fakeDiscoveries(&.{ google, .claude }));
            defer session.destroy();
            try expect(session.provider == google);
        }
        try project.writeFile("project.json", "{\"name\":\"Google\",\"engine\":\"0.1.0\",\"default_scene\":\"scenes/main.json\",\"agent\":{\"provider\":\"" ++ name ++ "\"}}");
        {
            const session = try AgentSession.createWithAll(testing.allocator, &project, .{}, fakeDiscoveries(&.{ google, .codex }));
            defer session.destroy();
            try expect(session.provider == google);
        }
        const state = try agent_session.encodeState(testing.allocator, .{ .session_id = name ++ "-1", .provider = name });
        defer testing.allocator.free(state);
        try project.writeFile(agent_session.state_file, state);
        {
            const session = try AgentSession.createWithAll(testing.allocator, &project, .{}, fakeDiscoveries(&.{ google, .claude }));
            defer session.destroy();
            try expect(session.provider == google);
            var saved = session.loadState();
            defer saved.deinit();
            try expectEqualStrings(name ++ "-1", saved.session_id.?);
        }
    }
}

test "a project that names an agent this zigame does not know opens with one it does, and keeps its files as they were" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "Later", .{ .git = false });
    defer project.deinit();
    const manifest =
        \\{"name":"Later","engine":"0.1.0","default_scene":"scenes/main.json","agent":{"provider":"an-agent-of-tomorrow"}}
    ;
    try project.writeFile("project.json", manifest);
    const state = try agent_session.encodeState(testing.allocator, .{ .session_id = "not-ours", .provider = "an-agent-of-tomorrow" });
    defer testing.allocator.free(state);
    try project.writeFile(agent_session.state_file, state);
    inline for (comptime std.enums.values(agent.Provider)) |installed| {
        const session = try AgentSession.createWithAll(testing.allocator, &project, .{}, fakeDiscoveries(&.{installed}));
        defer session.destroy();
        try expectEqual(installed, session.provider);
        try expect(session.available());
        // The other agent's conversation is nobody's here.
        try expect(session.session_id == null);
    }
    const kept = try project.readFile(testing.allocator, "project.json", 1 << 20);
    defer testing.allocator.free(kept);
    try expectEqualStrings(manifest, kept);
}

test "project.json's agent.provider is used when nothing overrides it" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "FromManifest", .{ .git = false });
    defer project.deinit();
    try project.writeFile("project.json",
        \\{"name":"FromManifest","engine":"0.1.0","default_scene":"scenes/main.json","agent":{"provider":"codex"}}
    );

    const session = try AgentSession.createWithAll(testing.allocator, &project, .{}, fakeDiscoveries(&.{ .claude, .codex }));
    defer session.destroy();
    // Claude is installed and would otherwise win; the project asked for Codex.
    try expect(session.provider == .codex);
}

test "the saved provider outranks project.json, so reopening resumes the same conversation" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "Saved", .{ .git = false });
    defer project.deinit();
    try project.writeFile("project.json",
        \\{"name":"Saved","engine":"0.1.0","default_scene":"scenes/main.json","agent":{"provider":"gemini"}}
    );
    const state = try agent_session.encodeState(testing.allocator, .{ .session_id = "thread-1", .provider = "codex" });
    defer testing.allocator.free(state);
    try project.writeFile(agent_session.state_file, state);

    const session = try AgentSession.createWithAll(testing.allocator, &project, .{}, fakeDiscoveries(&.{ .claude, .codex, .gemini }));
    defer session.destroy();
    try expect(session.provider == .codex);
}

test "a session id from another provider is never resumed" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "Cross", .{ .git = false });
    defer project.deinit();
    const state = try agent_session.encodeState(testing.allocator, .{ .session_id = "codex-thread", .provider = "codex" });
    defer testing.allocator.free(state);
    try project.writeFile(agent_session.state_file, state);

    // Forced onto Claude: a Codex thread id means nothing to it.
    const session = try AgentSession.createWithAll(
        testing.allocator,
        &project,
        .{ .provider = .claude },
        fakeDiscoveries(&.{ .claude, .codex }),
    );
    defer session.destroy();
    try expect(session.provider == .claude);
    var loaded = session.loadState();
    defer loaded.deinit();
    try expect(loaded.session_id == null);
}

test "a saved session id that could be read as a flag is never passed to the CLI" {
    // The model name from the same file was checked (`isFlagSafe`), the session
    // id went straight into `--resume <id>`: a hand-edited
    // or unzipped `.zigame/agent.json` could smuggle a second flag in.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "Flags", .{ .git = false });
    defer project.deinit();
    const session = try AgentSession.createWithAll(testing.allocator, &project, .{ .provider = .claude }, fakeDiscoveries(&.{.claude}));
    defer session.destroy();
    for ([_][]const u8{ "--dangerously-skip-permissions", "abc def", "line\nbreak", "" }) |hostile| {
        const state = try agent_session.encodeState(testing.allocator, .{ .session_id = hostile, .provider = "claude" });
        defer testing.allocator.free(state);
        try project.writeFile(agent_session.state_file, state);
        var loaded = session.loadState();
        defer loaded.deinit();
        try expect(loaded.session_id == null);
    }
    const good = try agent_session.encodeState(testing.allocator, .{ .session_id = "0f0f0f0f-0f0f-4f0f-8f0f-0f0f0f0f0f0f", .provider = "claude" });
    defer testing.allocator.free(good);
    try project.writeFile(agent_session.state_file, good);
    var loaded = session.loadState();
    defer loaded.deinit();
    try expectEqualStrings("0f0f0f0f-0f0f-4f0f-8f0f-0f0f0f0f0f0f", loaded.session_id.?);
}

test "switching provider drops the remembered session and rebuilds the adapter" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "Switch", .{ .git = false });
    defer project.deinit();

    const session = try AgentSession.createWithAll(
        testing.allocator,
        &project,
        .{ .provider = .claude },
        fakeDiscoveries(&.{ .claude, .codex }),
    );
    defer session.destroy();
    try session.rememberSessionId("claude-session");
    try expect(session.host == .claude);

    try session.switchProvider(.codex);
    try expect(session.host == .codex);
    try expect(session.session_id == null);
    // And the state file now names the new provider.
    var loaded = session.loadState();
    defer loaded.deinit();
    try expect(loaded.session_id == null);
}

test "the first-run card can list every offered provider with an install command" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "Card", .{ .git = false });
    defer project.deinit();

    const session = try AgentSession.createWithAll(testing.allocator, &project, .{}, fakeDiscoveries(&.{}));
    defer session.destroy();
    try expect(!session.anyAvailable());
    const all = session.allDiscoveries();
    try expectEqual(agent_session.provider_count, all.len);
    // Claude Code first: it is the one the editor was built against.
    try expect(all[0].provider == .claude);
    for (all) |found| try expect(found.install_hint.len > 0);
}

// ─── A read-only turn (Explain) ─────────────────────────────────────────────

test "during a read-only turn the approve bridge denies at once and the MCP gate refuses every mutating tool" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "Explain", .{ .git = false });
    defer project.deinit();
    const session = try AgentSession.createWith(testing.allocator, &project, .{}, noCli());
    defer session.destroy();

    const gate = session.toolGate();
    try expect(!gate.refuses(gate.ctx, "set_component"));
    session.read_only_turn.store(true, .release);
    // The engine's own door: every tool that changes something is refused,
    // every one that reads is not — whatever the CLI's own permissions say.
    try expect(gate.refuses(gate.ctx, "set_component"));
    try expect(gate.refuses(gate.ctx, "checkpoint"));
    try expect(gate.refuses(gate.ctx, "spawn"));
    // The agent's Lua writes (D24 as amended); its read-only watch does not.
    try expect(gate.refuses(gate.ctx, "run_lua"));
    try expect(!gate.refuses(gate.ctx, "get_entity"));
    try expect(!gate.refuses(gate.ctx, "eval"));
    // …and anything the CLI asks permission for (an Edit, a Bash) is denied
    // without a card, so nobody can click it through.
    const handler = session.approveHandler();
    const reply = try handler.call(handler.ctx, testing.allocator, .{ .tool_name = "Edit", .input_json = "{\"file_path\":\"scripts/enemy.lua\"}", .tool_use_id = "toolu_9" });
    defer testing.allocator.free(reply);
    try expect(std.mem.startsWith(u8, reply, "{\"behavior\":\"deny\""));
    try expect(std.mem.indexOf(u8, reply, "read-only") != null);
    try expectEqual(0, session.host.claude.pending.count());

    session.read_only_turn.store(false, .release);
    try expect(!gate.refuses(gate.ctx, "set_component"));
}

test "sending a read-only turn marks it until it ends, and a send that fails leaves nothing marked" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "Explain", .{ .git = false });
    defer project.deinit();
    const session = try AgentSession.createWith(testing.allocator, &project, .{}, noCli());
    defer session.destroy();
    try testing.expectError(error.NotRunning, session.send(.{ .text = "explain", .read_only = true }));
    try expect(!session.read_only_turn.load(.acquire));
}

// ─── Approval parity ────────────────

test "the setup card's approval sentence follows the CLI's capability, and a CLI without a hook says so" {
    try expectEqualStrings(agent_session.approvals_via_card_sentence, agent_session.approvalsSentence(agent.capabilitiesOf(.claude)));
    try expectEqualStrings(agent_session.approvals_via_card_sentence, agent_session.approvalsSentence(agent.capabilitiesOf(.codex)));
    const without: agent.Capabilities = .{ .approvals_via_mcp = false };
    const sentence = agent_session.approvalsSentence(without);
    try expect(std.mem.indexOf(u8, sentence, "no approval hook") != null);
    try expect(std.mem.indexOf(u8, sentence, "refused") != null);
}

test "adversarial-gpu: AgentSession store operations lock approvals_mutex and do not use init_single_threaded" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(testing.allocator, sandbox.path(), "empty", "Perms", .{ .git = false });
    defer project.deinit();
    const session = try AgentSession.createWith(testing.allocator, &project, .{}, noCli());
    defer session.destroy();
    const perms_path = try std.fs.path.join(testing.allocator, &.{ sandbox.path(), "permissions.json" });
    defer testing.allocator.free(perms_path);
    try session.setPermissionsFile(perms_path);

    // Concurrent reads (`alwaysAllows` on MCP thread) vs `setPermissionsFile` (UI thread)
    // must never race on `permissions_file` or on a single-threaded `Io`.
    const Reader = struct {
        session: *AgentSession,
        stop: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                _ = self.session.alwaysAllows(.{ .tool = "Bash" });
            }
        }
    };
    var reader = Reader{ .session = session };
    const thread = try std.Thread.spawn(.{}, Reader.run, .{&reader});
    defer {
        reader.stop.store(true, .release);
        thread.join();
    }
    var step: usize = 0;
    while (step < 80) : (step += 1) {
        try session.setPermissionsFile(if (step % 2 == 0) perms_path else null);
    }
}
