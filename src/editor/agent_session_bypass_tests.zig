//! **Always denied and skipping every permission prompt, at the session**
//! (docs/PRIVACY.md → "What you always allow"): with the switch on in a
//! trusted project the approve bridge answers a shell command and a file
//! write with no card, whichever CLI asks; a tool the person
//! always denies is refused without a card, in that mode and outside it, and
//! the agent is told why; an Explain turn stays read-only; a project.json key
//! and an untrusted project turn nothing on; what the person allows for every
//! project answers in a second one; each CLI is started in its own no-ask
//! mode. The store is a file in the test's sandbox, and every CLI here is a
//! stand-in script that prints the argv it was started with — no paid turn.
const std = @import("std");
const builtin = @import("builtin");
const agent_session = @import("agent_session.zig");
const agent = @import("../agent/agent.zig");
const stream = agent.stream;
const permissions = @import("../project/permissions.zig");
const whole_file_testing = @import("../util/whole_file_testing.zig");
const Project = @import("../project/project.zig").Project;
const Patience = @import("../harness/patience.zig").Patience;

const AgentSession = agent_session.AgentSession;
const api = agent.api;
const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const is_windows = builtin.os.tag == .windows;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    base: []u8,
    root: []u8,
    store_file: []u8,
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
        const project = try Project.createWithOptions(allocator, root, "empty", "Game", .{ .git = false });
        return .{ .tmp = tmp, .base = base, .root = root, .store_file = store_file, .project = project };
    }

    fn deinit(self: *Fixture) void {
        self.project.deinit();
        allocator.free(self.store_file);
        allocator.free(self.root);
        allocator.free(self.base);
        self.tmp.cleanup();
    }

    /// A session over `project` with `provider` "installed" at `executable`
    /// and the store pointed at the sandbox's file.
    fn sessionOver(self: *Fixture, project: *const Project, provider: api.Provider, executable: []const u8, options: agent_session.Options) !*AgentSession {
        const live = try AgentSession.createWith(allocator, project, options, .{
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

    /// A session nothing is ever spawned for: the bridge works without it.
    fn session(self: *Fixture, provider: api.Provider) !*AgentSession {
        const live = try self.sessionOver(&self.project, provider, "C:/fake/zigame-bypass-test.exe", .{});
        // Google's host takes a question only from a CLI that runs.
        if (provider == .antigravity) live.host.antigravity.refusing = false;
        return live;
    }

    fn bypass(self: *Fixture, on: bool) !void {
        try permissions.setBypassIn(allocator, io, self.store_file, self.project.root, on);
    }

    fn deny(self: *Fixture, tool: []const u8, scope: permissions.Scope) !void {
        try expect(try permissions.denyIn(allocator, io, self.store_file, self.project.root, tool, scope));
    }

    /// A stand-in CLI that prints `ARGS <argv>` on stderr and `stdout_line`
    /// on stdout (`agent_session_trust_tests.zig` has the same one).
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

const init_line =
    \\{"type":"system","subtype":"init","session_id":"bypass-session-1","model":"fake-model","mcp_servers":[{"name":"zigame","status":"connected"}],"tools":["Read"]}
;

/// Poll until a Codex turn's process has been reaped (its host's `child` is
/// gone), so the next `send` may start one. No deadline.
fn untilTurnEnds(live: *AgentSession) !void {
    var patience: Patience = .start(io, "the stand-in Codex's turn to end");
    while (true) {
        const events = try live.poll(allocator);
        live.freeEvents(allocator, events);
        if (live.host.codex.child == null) return;
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
}

/// The first `ARGS …` stderr line of a run, polled with no deadline until the
/// stand-in exits (Codex: until the line). Caller frees.
fn argsOf(live: *AgentSession) ![]u8 {
    var found: ?[]u8 = null;
    errdefer if (found) |text| allocator.free(text);
    var patience: Patience = .start(io, "the stand-in's ARGS line");
    while (true) {
        const events = try live.poll(allocator);
        defer live.freeEvents(allocator, events);
        var exited = false;
        for (events) |event| switch (event) {
            .stderr_line => |line| if (found == null and std.mem.startsWith(u8, std.mem.trim(u8, line, " "), "ARGS")) {
                found = try allocator.dupe(u8, line);
            },
            .exited => exited = true,
            .result => exited = true,
            else => {},
        };
        if (found != null and (exited or live.provider == .codex)) return found.?;
        if (exited) return error.NoArgv;
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
}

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
                    else => {},
                };
                std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
            }
        }
    };
    var watch: Watch = .{ .live = live };
    const thread = try std.Thread.spawn(.{}, Watch.run, .{&watch});
    const handler = live.approveHandler();
    const reply = handler.call(handler.ctx, allocator, .{ .tool_name = tool_name, .input_json = input_json, .tool_use_id = "toolu_bypass" });
    watch.done.store(true, .release);
    thread.join();
    const text = try reply;
    if (watch.carded) {
        allocator.free(text);
        return error.CardRaised;
    }
    return text;
}

/// Whether the prompt raises a card: it is answered Deny on the card when it
/// does (the reply is freed), and false when the bridge answered by itself.
fn raisesCard(live: *AgentSession, tool_name: []const u8) !bool {
    const reply = answeredWithoutCard(live, tool_name, "{\"command\":\"ls\"}") catch |err| switch (err) {
        error.CardRaised => return true,
        else => return err,
    };
    allocator.free(reply);
    return false;
}

fn isAllow(reply: []const u8) bool {
    return std.mem.indexOf(u8, reply, "\"behavior\":\"allow\"") != null;
}

fn says(reply: []const u8, words: []const u8) bool {
    return std.mem.indexOf(u8, reply, words) != null;
}

/// Whether a stand-in's `ARGS` line holds `words`, quotes aside: on Windows
/// the stand-in is a `.cmd`, and cmd.exe's `%*` shows an argument with a
/// comma or a quote in quotes, a quote inside doubled — `"Bash,mcp__zigame__run_lua"`
/// (the PC, 2026-12-08). The CLI itself gets the argument as written.
fn argsSay(line: []const u8, words: []const u8) bool {
    const bare_line = withoutQuotes(line) catch return false;
    defer allocator.free(bare_line);
    const bare_words = withoutQuotes(words) catch return false;
    defer allocator.free(bare_words);
    return std.mem.indexOf(u8, bare_line, bare_words) != null;
}

fn withoutQuotes(text: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, text.len - std.mem.count(u8, text, "\""));
    var at: usize = 0;
    for (text) |byte| {
        if (byte == '"') continue;
        out[at] = byte;
        at += 1;
    }
    return out;
}

test "D49: bypass on in a trusted project: a shell command and a file write are answered with no card, whichever CLI asks" {
    for (agent.api.offered_providers) |provider| {
        if (!agent.capabilitiesOf(provider).exact_calls) continue;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.bypass(true);
        const live = try fixture.session(provider);
        defer live.destroy();
        const bash = try answeredWithoutCard(live, "Bash", "{\"command\":\"rm -rf build\"}");
        defer allocator.free(bash);
        try expect(isAllow(bash));
        const write = try answeredWithoutCard(live, "Write", "{\"file_path\":\"notes.txt\",\"content\":\"x\"}");
        defer allocator.free(write);
        try expect(isAllow(write));
        // An engine tool that asks (money, the game's network) as well.
        const network = try answeredWithoutCard(live, "mcp__zigame__allow_game_network", "{}");
        defer allocator.free(network);
        try expect(isAllow(network));
        // …and nothing was remembered as always allowed.
        try expect(!permissions.allowsIn(allocator, io, fixture.store_file, fixture.project.root, .of("Bash")));
        // Turn off: the next prompt asks again.
        try expectEqual(.saved, live.turnOffBypass());
        try expect(!live.bypassOn());
        try expect(!permissions.bypassIn(allocator, io, fixture.store_file, fixture.project.root));
        try expect(try raisesCard(live, "Bash"));
    }
}

test "D49: a tool the person always denies is refused with no card and the reason, in bypass and outside it" {
    for (agent.api.offered_providers) |provider| {
        if (!agent.capabilitiesOf(provider).exact_calls) continue;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.deny("Bash", .project);
        try fixture.deny("run_lua", .all_projects);
        // Also always allowed: the deny wins.
        try expect(permissions.remember(allocator, io, fixture.store_file, fixture.project.root, .of("run_lua")));
        const live = try fixture.session(provider);
        defer live.destroy();
        for ([_]bool{ false, true }) |on| {
            try fixture.bypass(on);
            const bash = try answeredWithoutCard(live, "Bash", "{\"command\":\"ls\"}");
            defer allocator.free(bash);
            try expect(!isAllow(bash));
            try expect(says(bash, "always denies Bash"));
            try expect(says(bash, "/permissions"));
            const lua = try answeredWithoutCard(live, "mcp__zigame__run_lua", "{\"source\":\"return 1\"}");
            defer allocator.free(lua);
            try expect(!isAllow(lua));
            try expect(says(lua, "always denies run_lua"));
        }
        // The engine's own door refuses a denied engine tool too, whatever
        // the CLI's allowlist says (`ToolGate.denied`).
        live.followPermissions(false);
        const gate = live.toolGate();
        try expect(gate.denied.?(gate.ctx, "run_lua"));
        try expect(!gate.denied.?(gate.ctx, "spawn"));
    }
}

test "D49: an Explain turn stays read-only in bypass, and the plan card and a question still come up" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.bypass(true);
    const live = try fixture.session(.claude);
    defer live.destroy();
    live.read_only_turn.store(true, .release);
    defer live.read_only_turn.store(false, .release);
    const bash = try answeredWithoutCard(live, "Bash", "{\"command\":\"ls\"}");
    defer allocator.free(bash);
    try expect(!isAllow(bash));
    try expect(says(bash, "read-only turn"));
    // The engine's door: a mutating tool is refused in the read-only turn.
    const gate = live.toolGate();
    try expect(gate.refuses(gate.ctx, "spawn"));
    // A plan turn's ExitPlanMode is the person's card even in bypass.
    live.plan_turn.store(true, .release);
    defer live.plan_turn.store(false, .release);
    try expect(try raisesCard(live, api.plan_tool_name));
}

test "D49: a project.json key turns nothing on, and neither does the switch in an untrusted project" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.project.writeFile("project.json",
        \\{"name":"Game","agent":{"bypass":true,"skip_permissions":true,"dangerously_skip_permissions":true},"permissions":{"bypass":true}}
    );
    {
        const live = try fixture.session(.claude);
        defer live.destroy();
        try expect(!live.bypassOn());
        try expect(try raisesCard(live, "Bash"));
    }
    // The person's own switch, but the folder was opened without trusting.
    try fixture.bypass(true);
    {
        const live = try fixture.session(.claude);
        defer live.destroy();
        live.trust = .untrusted;
        live.followPermissions(false);
        try expect(!live.bypassOn());
        try expect(try raisesCard(live, "Bash"));
    }
    // `--dangerously-skip-permissions` for one run: trusted only, too.
    try fixture.bypass(false);
    {
        const live = try fixture.sessionOver(&fixture.project, .claude, "C:/fake/zigame-bypass-test.exe", .{ .skip_permissions = true });
        defer live.destroy();
        live.trust = .untrusted;
        live.followPermissions(false);
        try expect(try raisesCard(live, "Bash"));
        live.trust = .trusted;
        live.followPermissions(false);
        try expect(live.bypassOn());
        try expect(!try raisesCard(live, "Bash"));
        // It is this run's, never written down; Turn off ends it.
        try expect(!permissions.bypassIn(allocator, io, fixture.store_file, fixture.project.root));
        try expectEqual(.saved, live.turnOffBypass());
        try expect(!live.bypassOn());
        try expect(try raisesCard(live, "Bash"));
    }
}

test "D49: what the person always allows for every project answers in a second project" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expect(permissions.rememberIn(allocator, io, fixture.store_file, fixture.project.root, .of("WebFetch"), .all_projects));
    try expect(permissions.rememberIn(allocator, io, fixture.store_file, fixture.project.root, .of("Bash"), .project));
    const other_root = try std.fs.path.join(allocator, &.{ fixture.base, "other" });
    defer allocator.free(other_root);
    var other = try Project.createWithOptions(allocator, other_root, "empty", "Other", .{ .git = false });
    defer other.deinit();
    const live = try fixture.sessionOver(&other, .codex, "C:/fake/zigame-bypass-test.exe", .{});
    defer live.destroy();
    const fetch = try answeredWithoutCard(live, "WebFetch", "{\"url\":\"https://example.invalid\"}");
    defer allocator.free(fetch);
    try expect(isAllow(fetch));
    // This project's own allow is not the other one's.
    try expect(try raisesCard(live, "Bash"));
}

test "D49: Claude Code starts in bypassPermissions with the denied tools disallowed, and in default mode without the switch" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cli = try fixture.writeCli("bypass-claude", init_line, false);
    defer allocator.free(cli);
    const live = try fixture.sessionOver(&fixture.project, .claude, cli, .{});
    defer live.destroy();

    try live.spawn();
    const asks = try argsOf(live);
    defer allocator.free(asks);
    try expect(argsSay(asks, "--permission-mode default"));
    try expect(!argsSay(asks, "--disallowedTools"));

    try fixture.bypass(true);
    try fixture.deny("Bash", .project);
    try fixture.deny("run_lua", .all_projects);
    try live.spawn();
    const skips = try argsOf(live);
    defer allocator.free(skips);
    try expect(argsSay(skips, "--permission-mode bypassPermissions"));
    try expect(argsSay(skips, "--disallowedTools Bash,mcp__zigame__run_lua"));
    // Any prompt left still reaches the bridge, which answers it.
    try expect(argsSay(skips, "--permission-prompt-tool mcp__zigame__approve"));
}

test "Claude Code is told what is approved in a file of zigame's own, and on its command line where there is no folder for one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cli = try fixture.writeCli("settings-claude", init_line, false);
    defer allocator.free(cli);
    const live = try fixture.sessionOver(&fixture.project, .claude, cli, .{});
    defer live.destroy();
    const folder = try std.fs.path.join(allocator, &.{ fixture.base, "state" });
    defer allocator.free(folder);

    try live.setClaudeSettingsFolder(folder);
    try live.spawn();
    const filed = try argsOf(live);
    defer allocator.free(filed);
    try expect(argsSay(filed, "settings-1.json"));
    try expect(!argsSay(filed, "--allowedTools"));

    try live.setClaudeSettingsFolder(null);
    try live.spawn();
    const named = try argsOf(live);
    defer allocator.free(named);
    try expect(!argsSay(named, "settings-1.json"));
    try expect(argsSay(named, "--allowedTools Read,Grep,Glob,Edit,Write,mcp__zigame__list_entities"));
    // Nothing of the last start stays behind.
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "state/settings-1.json", .{}));
}

test "D49: Codex runs each turn with full access and approvals never in bypass; an Explain turn stays in the read-only sandbox" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cli = try fixture.writeCli("bypass-codex", "{\"type\":\"turn.completed\"}", true);
    defer allocator.free(cli);
    try fixture.bypass(true);
    const live = try fixture.sessionOver(&fixture.project, .codex, cli, .{});
    defer live.destroy();
    // The flags below are `codex exec`'s; through the app-server the same
    // sandbox and policy open the thread (codex_tests.zig, "D49 through the
    // app-server").
    live.host.codex.options.transport = .exec;
    try live.spawn();
    try live.send(.{ .text = "hello" });
    const skips = try argsOf(live);
    defer allocator.free(skips);
    try expect(argsSay(skips, "--sandbox danger-full-access"));
    try expect(argsSay(skips, "approval_policy=\"never\""));
    try expect(!argsSay(skips, "--approve-for-me"));
    // Every engine tool is approved, the ones that ask included: the
    // server's default approves them, and the tools table names none.
    try expect(argsSay(skips, agent.codex.mcp_default_approval_override));
    try expect(!argsSay(skips, "run_lua" ++ agent.codex.tool_asks));

    // The turn's process must be gone before the next `send` (Codex runs one
    // per turn): the result line can arrive before it is reaped.
    try untilTurnEnds(live);
    try live.send(.{ .text = "explain", .read_only = true });
    const explain = try argsOf(live);
    defer allocator.free(explain);
    try expect(argsSay(explain, "--sandbox read-only"));
}

test "D49: a change to the lists restarts an idle agent on its conversation, and waits for a busy one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // A stand-in that stays open (it waits on its stdin), like a CLI between turns.
    const cli = try fixture.writeCli("follow-claude", init_line, true);
    defer allocator.free(cli);
    const live = try fixture.sessionOver(&fixture.project, .claude, cli, .{});
    defer live.destroy();
    try live.spawn();
    try expect(live.isRunning());
    const spawns = live.spawns;
    // Nothing changed: nothing restarts.
    live.followPermissions(false);
    try expectEqual(spawns, live.spawns);
    try fixture.deny("WebFetch", .project);
    live.followPermissions(true);
    try expectEqual(spawns, live.spawns);
    live.followPermissions(false);
    try expectEqual(spawns + 1, live.spawns);
}

test "Ask first while another zigame hangs with the permissions asks from that moment, and is written on a later frame or at the end" {
    for ([_]bool{ true, false }) |by_a_frame| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.bypass(true);
        const live = try fixture.session(agent.api.offered_providers[0]);
        var there = true;
        defer if (there) live.destroy();
        try expect(live.bypassOn());
        {
            var hung: whole_file_testing.Hung = try .begin(io, fixture.store_file);
            defer hung.end(io);
            try expectEqual(.later, live.turnOffBypass());
            live.followPermissions(false);
            try expect(!live.bypassOn());
            try expect(try raisesCard(live, "Bash"));
            try expect(permissions.bypassIn(allocator, io, fixture.store_file, fixture.project.root));
        }
        if (by_a_frame) {
            live.followPermissions(false);
            try expect(!live.bypassOn());
            try expect(try raisesCard(live, "Bash"));
        } else {
            live.destroy();
            there = false;
        }
        try expect(!permissions.bypassIn(allocator, io, fixture.store_file, fixture.project.root));
    }
}
