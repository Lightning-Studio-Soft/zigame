//! **Turbo mode at the session**: with
//! no one at the keyboard the approve bridge answers every prompt from the
//! run's policy and raises no card, whichever CLI asks: allowed,
//! refused with the reason, a question answered "decide", the never-list over
//! the grants, the person's Always denied over the policy, their Always
//! allowed and the switch to skip every prompt not read; every answer is in
//! the run's log; Claude Code is started with the run's money limit and the
//! standing instructions say no one is here. The store and the log are files
//! in the test's sandbox, and every CLI is a stand-in script — no paid turn.
const std = @import("std");
const builtin = @import("builtin");
const agent_session = @import("agent_session.zig");
const agent = @import("../agent/agent.zig");
const stream = agent.stream;
const permissions = @import("../project/permissions.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const Project = @import("../project/project.zig").Project;
const Patience = @import("../harness/patience.zig").Patience;

const AgentSession = agent_session.AgentSession;
const api = agent.api;
const turbo = agent.turbo;
const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectError = testing.expectError;
const is_windows = builtin.os.tag == .windows;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    base: []u8,
    root: []u8,
    store_file: []u8,
    logs: []u8,
    project: Project,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const base = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(base);
        const root = try std.fs.path.join(allocator, &.{ base, "game" });
        errdefer allocator.free(root);
        const store_file = try std.fs.path.join(allocator, &.{ base, "config", "permissions.json" });
        errdefer allocator.free(store_file);
        const logs = try std.fs.path.join(allocator, &.{ base, "state", "turbo" });
        errdefer allocator.free(logs);
        const project = try Project.createWithOptions(allocator, root, "empty", "Game", .{ .git = false });
        return .{ .tmp = tmp, .base = base, .root = root, .store_file = store_file, .logs = logs, .project = project };
    }

    fn deinit(self: *Fixture) void {
        self.project.deinit();
        allocator.free(self.logs);
        allocator.free(self.store_file);
        allocator.free(self.root);
        allocator.free(self.base);
        self.tmp.cleanup();
    }

    fn sessionOver(self: *Fixture, provider: api.Provider, executable: []const u8) !*AgentSession {
        const live = try AgentSession.createWith(allocator, &self.project, .{}, .{
            .provider = provider,
            .executable = try allocator.dupe(u8, executable),
            .version = null,
            .install_hint = agent.discover.installHint(provider),
        });
        errdefer live.destroy();
        try live.setPermissionsFile(self.store_file);
        try live.setMcpUrl("http://127.0.0.1:1/mcp");
        return live;
    }

    /// Turbo mode on under `text`, logging into the sandbox.
    fn turboOn(self: *Fixture, live: *AgentSession, text: []const u8) !void {
        var loaded = try turbo.parse(allocator, "night", text, false);
        switch (loaded) {
            .policy => |policy| try live.startTurbo(policy, try allocator.dupe(u8, self.logs)),
            .problem => |problem| {
                std.debug.print("policy did not load: {s}\n", .{problem});
                loaded.deinit(allocator);
                return error.TestPolicy;
            },
        }
    }

    /// The run's log, whole. Caller frees.
    fn log(self: *Fixture, live: *AgentSession) ![]u8 {
        const mode = live.turboMode() orelse return error.TurboOff;
        var name_buffer: [128]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "state/turbo/{s}.jsonl", .{mode.runId()});
        return self.tmp.dir.readFileAlloc(io, name, allocator, .limited(1 << 20));
    }

    /// A stand-in CLI that prints `ARGS <argv>` on stderr and `stdout_line`
    /// on stdout (`agent_session_bypass_tests.zig` has the same one).
    fn writeCli(self: *Fixture, name: []const u8, stdout_line: []const u8, reads_prompt: bool) ![]u8 {
        var text: std.Io.Writer.Allocating = .init(allocator);
        defer text.deinit();
        const file_name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ name, if (is_windows) ".cmd" else "" });
        defer allocator.free(file_name);
        if (is_windows) {
            try text.writer.print("@echo off\r\necho ARGS %* 1>&2\r\necho {s}\r\n", .{stdout_line});
            if (reads_prompt) try text.writer.writeAll(stream.fake_cli_wait_cmd);
        } else {
            try text.writer.print("#!/bin/sh\necho ARGS \"$@\" >&2\necho '{s}'\n", .{stdout_line});
            if (reads_prompt) try text.writer.writeAll(stream.fake_cli_wait_sh);
        }
        try self.tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = text.written() });
        if (!is_windows) try self.tmp.dir.setFilePermissions(io, file_name, @fromBackingInt(@intCast(0o755)), .{});
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPathFile(io, file_name, &buffer);
        return allocator.dupe(u8, buffer[0..length]);
    }
};

const night =
    \\{ "version": 1, "projects": ["*"],
    \\  "allow": ["fetch_asset", "WebFetch"], "code_as_you": [],
    \\  "max_minutes": 30, "max_cost_usd": 5, "max_tokens": 100000, "max_turns": 4 }
;

const init_line =
    \\{"type":"system","subtype":"init","session_id":"turbo-session-1","model":"fake-model","mcp_servers":[{"name":"zigame","status":"connected"}],"tools":["Read"]}
;

/// The bridge's reply for a prompt that must NOT raise a card: a watcher
/// denies any card that appears, so a failure is an error, never a hang.
fn answeredWithoutCard(live: *AgentSession, tool_name: []const u8, input_json: []const u8) ![]u8 {
    const Watch = struct {
        live: *AgentSession,
        done: std.atomic.Value(bool) = .init(false),
        carded: bool = false,

        fn run(self: *@This()) void {
            while (!self.done.load(.acquire)) {
                const events = self.live.poll(allocator) catch return;
                defer self.live.freeEvents(allocator, events);
                for (events) |event| switch (event) {
                    .permission_request => |request| {
                        self.carded = true;
                        self.live.answerPermission(request.id, .{ .deny = .{ .message = "a card came up" } }) catch {};
                    },
                    .question => |question| {
                        self.carded = true;
                        self.live.answerPermission(question.id, .{ .deny = .{ .message = "a card came up" } }) catch {};
                    },
                    else => {},
                };
                std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
            }
        }
    };
    var watch: Watch = .{ .live = live };
    const thread = try std.Thread.spawn(.{}, Watch.run, .{&watch});
    const handler = live.approveHandler();
    const reply = handler.call(handler.ctx, allocator, .{ .tool_name = tool_name, .input_json = input_json, .tool_use_id = "toolu_turbo" });
    watch.done.store(true, .release);
    thread.join();
    const text = try reply;
    if (watch.carded) {
        allocator.free(text);
        return error.CardRaised;
    }
    return text;
}

fn isAllow(reply: []const u8) bool {
    return std.mem.indexOf(u8, reply, "\"behavior\":\"allow\"") != null;
}

fn says(reply: []const u8, words: []const u8) bool {
    return std.mem.indexOf(u8, reply, words) != null;
}

fn expectSays(reply: []const u8, words: []const u8) !void {
    if (says(reply, words)) return;
    std.debug.print("the reply does not say \"{s}\": {s}\n", .{ words, reply });
    return error.TestMissingWords;
}

test "Turbo: the policy answers every prompt with no card, the same for every CLI it can judge, and every answer is logged" {
    for (agent.api.offered_providers) |provider| {
        if (!agent.capabilitiesOf(provider).exact_calls) continue;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        // The person's own answers: skip every prompt, a deny the policy
        // would grant, and an allow the policy does not.
        try permissions.setBypassIn(allocator, io, fixture.store_file, fixture.project.root, true);
        try expect(try permissions.denyIn(allocator, io, fixture.store_file, fixture.project.root, "WebFetch", .project));
        try expect(permissions.remember(allocator, io, fixture.store_file, fixture.project.root, .of("mcp__zigame__blender_run")));
        const live = try fixture.sessionOver(provider, "C:/fake/zigame-turbo-test.exe");
        defer live.destroy();
        try expect(live.bypassOn());

        try fixture.turboOn(live, night);
        // Skip every prompt is off for the run.
        try expect(!live.bypassOn());
        try live.beginTurboRun();

        const fetch = try answeredWithoutCard(live, "mcp__zigame__fetch_asset", "{\"url\":\"https://example.com/a.glb\"}");
        defer allocator.free(fetch);
        try expect(isAllow(fetch));

        const bash = try answeredWithoutCard(live, "Bash", "{\"command\":\"rm -rf build\"}");
        defer allocator.free(bash);
        try expect(!isAllow(bash));
        try expectSays(bash, "the Turbo policy 'night' does not allow Bash");

        // Always allowed is not read: the policy is the whole grant.
        const blender = try answeredWithoutCard(live, "mcp__zigame__blender_run", "{}");
        defer allocator.free(blender);
        try expect(!isAllow(blender));

        // Always denied wins over the policy.
        const web = try answeredWithoutCard(live, "WebFetch", "{\"url\":\"https://example.com\"}");
        defer allocator.free(web);
        try expect(!isAllow(web));
        try expectSays(web, "always denies WebFetch");

        // The never-list wins over every grant.
        const publish = try answeredWithoutCard(live, "mcp__zigame__publish", "{}");
        defer allocator.free(publish);
        try expectSays(publish, "never allowed in a Turbo run");

        // A question is answered "decide it yourself and write down why".
        const question = try answeredWithoutCard(live, "AskUserQuestion", "{\"questions\":[{\"question\":\"Which art style?\",\"header\":\"Style\",\"options\":[{\"label\":\"Pixel\"},{\"label\":\"Toon\"}],\"multiSelect\":false}]}");
        defer allocator.free(question);
        try expect(!isAllow(question));
        try expectSays(question, "decide it yourself");
        try expectSays(question, "Decisions");

        // …and nothing was written to the person's stores.
        try expect(!permissions.allowsIn(allocator, io, fixture.store_file, fixture.project.root, .of("mcp__zigame__fetch_asset")));

        const status = live.turboMode().?.status();
        try expectEqual(@as(u32, 1), status.allowed);
        try expectEqual(@as(u32, 4), status.refused);
        try expectEqual(@as(u32, 1), status.decided);

        const written = try fixture.log(live);
        defer allocator.free(written);
        try expectEqual(@as(usize, 1 + 6), std.mem.count(u8, written, "\n"));
        try expectSays(written, "\"tool\":\"fetch_asset\",\"args\":\"url=https://example.com/a.glb\",\"answer\":\"allowed\",\"rule\":\"allow: fetch_asset\"");
        try expectSays(written, "\"rule\":\"always denied by the person\"");
        try expectSays(written, "\"rule\":\"never: publish\"");
        try expectSays(written, "\"answer\":\"decided\"");
        try expectSays(written, "skip every prompt (D49) is off for the run");

        // Turned off: the run ends in the log, and the next prompt asks again.
        const ended = live.stopTurbo().?;
        try expectEqual(@as(u32, 4), ended.refused);
        try expect(live.bypassOn());
        try expect(live.turboMode() == null);
    }
}

test "Turbo: Claude Code starts out of its no-ask mode with the run's money limit, and the standing instructions say no one is here" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try permissions.setBypassIn(allocator, io, fixture.store_file, fixture.project.root, true);
    // A stand-in that stays open (it waits on its stdin), like a CLI between turns.
    const cli = try fixture.writeCli("turbo-claude", init_line, true);
    defer allocator.free(cli);
    const live = try fixture.sessionOver(.claude, cli);
    defer live.destroy();
    try fixture.turboOn(live, night);
    try live.spawn();
    const argv = try argsOf(live);
    defer allocator.free(argv);
    try expectSays(argv, "--permission-mode default");
    try expectSays(argv, "--max-budget-usd 5.00");
    try expectSays(argv, "--permission-prompt-tool mcp__zigame__approve");

    const prompt = try fixture.project.readFile(allocator, agent_session.system_prompt_file, 1 << 20);
    defer allocator.free(prompt);
    try expectSays(prompt, "Turbo mode: no one is at the keyboard");
    try expectSays(prompt, "never ask");
    // No lanes here (no hooks): the guide says nothing of them.
    try expect(std.mem.indexOf(u8, prompt, "## Lanes") == null);

    // A run on a CLI that has spent since it started is begun on a fresh
    // start, so the money limit counts this run alone.
    const spawns = live.spawns;
    try live.beginTurboRun();
    try expectEqual(spawns, live.spawns);
    _ = live.turboMode().?.finish(.done);
    live.cost_total = 1.25;
    try live.beginTurboRun();
    try expectEqual(spawns + 1, live.spawns);
}

test "Turbo: Codex is started out of its no-ask mode too, so its prompts reach the bridge" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try permissions.setBypassIn(allocator, io, fixture.store_file, fixture.project.root, true);
    const cli = try fixture.writeCli("turbo-codex", "{\"type\":\"turn.completed\"}", true);
    defer allocator.free(cli);
    const live = try fixture.sessionOver(.codex, cli);
    defer live.destroy();
    try fixture.turboOn(live, night);
    try live.spawn();
    try live.beginTurboRun();
    try live.send(.{ .text = "build the game in DESIGN.md" });
    const argv = try argsOf(live);
    defer allocator.free(argv);
    try expect(!says(argv, "danger-full-access"));
    // Not every engine tool pre-approved, as in its no-ask mode: the ones that
    // ask reach the bridge (through the PermissionRequest hook where the CLI
    // has it), which answers from the policy.
    try expect(says(argv, "run_lua" ++ agent.codex.tool_asks));
}

test "Turbo: a run needs a trusted project, and a policy that does not name the project does not turn on" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const live = try fixture.sessionOver(.claude, "C:/fake/zigame-turbo-test.exe");
    defer live.destroy();
    const loaded = try turbo.parse(allocator, "elsewhere", "{ \"version\": 1, \"projects\": [\"/nowhere/at/all\"] }", false);
    try expectError(error.NotCovered, live.startTurbo(loaded.policy, null));
    try expect(live.turboMode() == null);
    try fixture.turboOn(live, night);
    live.trust = .untrusted;
    try expectError(error.TrustPending, live.beginTurboRun());
    try expect(!live.turboMode().?.isRunning());
}

test "Turbo: a policy limited by money alone neither turns on under a CLI that reports none, nor goes along to one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const money = "{ \"version\": 1, \"projects\": [\"*\"], \"max_cost_usd\": 5 }";
    const codex = try fixture.sessionOver(.codex, "C:/fake/zigame-turbo-test.exe");
    defer codex.destroy();
    const refused = try turbo.parse(allocator, "money", money, false);
    try expectError(error.MoneyOnly, codex.startTurbo(refused.policy, null));
    try expect(codex.turboMode() == null);

    const live = try fixture.sessionOver(.claude, "C:/fake/zigame-turbo-test.exe");
    defer live.destroy();
    try fixture.turboOn(live, money);
    try live.beginTurboRun();
    try live.switchProvider(.codex);
    try expect(live.turboMode() == null);
    try expect(!live.turbo_on.load(.acquire));
    // One with another limit goes along, and counts tokens there.
    try live.switchProvider(.claude);
    try fixture.turboOn(live, night);
    try expect(live.turboMode().?.reports_cost);
    try live.switchProvider(.codex);
    try expect(!live.turboMode().?.reports_cost);
    try std.testing.expectEqualStrings("codex", live.turboMode().?.cli);
}

/// The first `ARGS …` stderr line of a run, polled with no deadline. Caller
/// frees.
fn argsOf(live: *AgentSession) ![]u8 {
    var patience: Patience = .start(io, "the stand-in's ARGS line");
    while (true) {
        const events = try live.poll(allocator);
        defer live.freeEvents(allocator, events);
        for (events) |event| switch (event) {
            .stderr_line => |line| if (std.mem.startsWith(u8, std.mem.trim(u8, line, " "), "ARGS")) {
                return allocator.dupe(u8, line);
            },
            else => {},
        };
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
}

test {
    _ = ask_ops;
}
