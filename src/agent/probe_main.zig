//! `zig build agent-probe -- <chat|approve|interrupt|question|stream>
//! [--provider claude|codex|gemini|antigravity] [--claude <exe>] [--out <dir>]
//! [--max-turns N] [--fake-model <url>] [--home <dir>] [--deny]
//! [--transport app-server|exec] [--multi-agent]`: drives a REAL agent CLI through its
//! adapter and records what it sends (docs/AGENT_PROTOCOL.md is written from
//! these captures). Every mode costs API money (prompts are tiny and
//! `--max-turns` is small) EXCEPT a run with `--fake-model`, which points the
//! real CLI at a scripted stand-in for the model on this machine:
//! - Codex: `tools/agent/codex_fake_model.mjs serve`, with CODEX_HOME set to
//!   the codex_home the tool prints, so the person's own is not used;
//! - Gemini: `tools/agent/gemini_fake_model.mjs serve`, with HOME set to the
//!   home the tool prints. The key the CLI is given is made up, so no account
//!   is ever used;
//! - Antigravity: `tools/agent/antigravity_fake_model.mjs`, with `--home` set to
//!   the home the tool prints. Only that home's settings send the CLI to the
//!   stand-in, so the probe does not start without them.
//!
//! Codex turns run `codex app-server` (the reply streams) unless
//! `--transport exec` asks for `codex exec --json`; `--multi-agent` turns on
//! Codex's sub-agent tools for the stand-in's `--scenario collab`.
//!
//! `--provider` selects the adapter; `--claude` names the executable for any of
//! them (the flag keeps its old name so existing invocations still work).
//! `question` is **Claude-only** (no other CLI has AskUserQuestion). `approve`
//! runs for Claude (its `--permission-prompt-tool`), for Codex (its
//! PermissionRequest hook: the real
//! CodexHost looks up the hook's trust, runs the turn under
//! `--approve-for-me`, and the REAL MCP server's `approve` tool answers in
//! Codex's shape) and for Google's two (the CLI asks its host, which asks the
//! same real `approve` tool: Part III); `--deny` answers every request with a no. `interrupt` runs everywhere, but on a one-process-per-turn
//! provider it verifies the process kill, not an in-band interrupt — which is
//! exactly what `Capabilities.supports_interrupt` says. Raw stdout JSONL lands
//! in `<out>/<mode>.jsonl`, stderr in `<out>/<mode>.stderr.txt`, the Claude
//! approve tool's arguments in `<out>/<mode>.approve.jsonl`.
//!
//! - `chat`: an in-process MCP stub (`zigame.mcp.StubOps`) is the only MCP
//!   server; asks for the entity count; expects init (mcp connected), a
//!   tool_use + tool_result pair and a result.
//! - `approve`: Claude — a throwaway MCP endpoint whose only tool is
//!   `approve`; the allowlist is empty and the prompt forces a Write, so the
//!   CLI must ask; the tool's raw arguments are logged and answered through the
//!   real `requestPermission` → `takeAnswer` bridge. Codex — the stub's real
//!   server with the probe's bridge; with `serve --script lua` the model
//!   calls `run_lua`, which the allowlist does not pre-approve, so the hook
//!   must ask (`--script fetch`: `fetch_asset`, a tool that needs the person;
//!   `destroy` is pre-approved and never asks).
//! - `question`: same endpoint; the prompt asks the agent to use
//!   AskUserQuestion, so the payload of a question prompt is captured.
//! - `stream`: the stub server; the reply must come in more than one piece,
//!   spread over time, before its result (Codex: `serve --script stream`).
//! - `interrupt`: the stub server; a long-running prompt is interrupted with the
//!   in-band control request after the first text delta, then a second short
//!   turn checks the session survived.
const std = @import("std");
const zigame = @import("zigame");

const agent = zigame.agent;
const api = agent.api;
const ClaudeHost = agent.ClaudeHost;
const jsonrpc = zigame.mcp.jsonrpc;
const Stringify = std.json.Stringify;

const Mode = enum { chat, approve, interrupt, question, stream };

const Args = struct {
    mode: Mode,
    provider: api.Provider = .claude,
    claude: ?[]const u8 = null,
    out: []const u8 = "zig-out/agent-probe",
    max_turns: []const u8 = "3",
    /// The base URL of `tools/agent/<codex|gemini|antigravity>_fake_model.mjs`,
    /// a scripted stand-in for the model — the run costs nothing (set
    /// CODEX_HOME, HOME or `home` to the one it prints).
    fake_model: ?[]const u8 = null,
    /// Google's two with `--fake-model`: the home folder the CLI gets, null for
    /// this process's own.
    home: ?[]const u8 = null,
    /// Answer every permission request with a no.
    deny: bool = false,
    /// Codex: how a turn talks to the CLI (`--transport app-server|exec`).
    transport: agent.codex.Transport = .app_server,
    /// Codex with `--fake-model`: turn on its sub-agent tools, for the
    /// stand-in's `collab` script (`--multi-agent`).
    multi_agent: bool = false,
};

/// The `-c` overrides that point Codex at `tools/agent/codex_fake_model.mjs
/// serve` instead of a real model (the same list the tool passes itself).
fn fakeModelArgs(arena: std.mem.Allocator, base_url: []const u8, multi_agent: bool) ![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    const overrides = [_][]const u8{
        "model_provider=\"zfake\"",
        "model_providers.zfake.name=\"zfake\"",
        try std.fmt.allocPrint(arena, "model_providers.zfake.base_url=\"{s}\"", .{base_url}),
        "model_providers.zfake.wire_api=\"responses\"",
        "model_providers.zfake.experimental_bearer_token=\"fake\"",
        "model_providers.zfake.supports_websockets=false",
        "model_providers.zfake.request_max_retries=0",
        "model_providers.zfake.stream_max_retries=0",
        "features.plugins=false",
        "features.apps=false",
        "features.goals=false",
        if (multi_agent) "features.multi_agent=true" else "features.multi_agent=false",
        "tools.update_plan.enabled=true",
    };
    for (overrides) |override| try args.appendSlice(arena, &.{ "-c", override });
    return args.toOwnedSlice(arena);
}

/// The editor's approve bridge in miniature (`AgentSession.handleApprove`
/// without its question and read-only branches), for the REAL MCP server: the
/// listener thread queues the request on the host and blocks until `drive`
/// answers it. The server itself turns a Codex hook call's answer into Codex's
/// hook shape (`mcp/tools.zig` `approve`).
const ProbeApprover = struct {
    host: agent.Host,

    fn handler(self: *ProbeApprover) zigame.mcp.tools.ApproveHandler {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: *anyopaque, allocator: std.mem.Allocator, request: zigame.mcp.tools.ApprovalRequest) error{OutOfMemory}![]u8 {
        const self: *ProbeApprover = @ptrCast(@alignCast(ctx));
        std.debug.print("[approve] tool={s} input={s} tool_use_id={s}\n", .{ request.tool_name, request.input_json, request.tool_use_id });
        const id = try self.host.requestPermission(allocator, request.tool_name, request.input_json, request.suggestions_json);
        defer allocator.free(id);
        return self.host.takeAnswer(allocator, id, .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.fmt.allocPrint(allocator, "{{\"behavior\":\"deny\",\"message\":\"{s}\"}}", .{@errorName(err)}),
        };
    }
};

/// This process's environment with the CLI pointed at the stand-in model and
/// a key nobody issued. Only this machine: a real address here would send it
/// the prompts.
fn fakeGoogleEnviron(arena: std.mem.Allocator, url: []const u8, home: ?[]const u8) !*const std.process.Environ.Map {
    if (!std.mem.startsWith(u8, url, "http://127.0.0.1:")) {
        std.debug.print("--fake-model takes the 127.0.0.1 address the stand-in prints\n", .{});
        return error.InvalidArguments;
    }
    const environ = try arena.create(std.process.Environ.Map);
    environ.* = try zigame.util.program_path.readEnviron(arena);
    try environ.put("GOOGLE_GEMINI_BASE_URL", url);
    try environ.put("GEMINI_API_KEY", "offline-stand-in");
    if (home) |folder| {
        try environ.put("HOME", folder);
        try environ.put("USERPROFILE", folder);
    }
    return environ;
}

/// Whether a home's settings make Antigravity CLI use the address and the key of
/// its environment. ⚠ Any other home would answer with the account signed in there.
fn homeAsksTheStandIn(io: std.Io, arena: std.mem.Allocator, home: ?[]const u8) !bool {
    const folder = home orelse return false;
    const path = try std.fs.path.join(arena, &.{ folder, ".gemini", "antigravity-cli", "settings.json" });
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return std.mem.indexOf(u8, text, "\"modelProvider\":\"gemini\"") != null;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;

    const args = try parseArgs(init, arena);
    try std.Io.Dir.cwd().createDirPath(io, args.out);
    const project_dir = try std.fs.path.join(arena, &.{ args.out, "project" });
    try std.Io.Dir.cwd().createDirPath(io, project_dir);

    // Nobody but Claude has AskUserQuestion.
    if (args.mode == .question and args.provider != .claude) {
        std.debug.print("{s} cannot run the {s} probe\n", .{ @tagName(args.provider), @tagName(args.mode) });
        return error.ProviderHasNoApprovals;
    }
    if (args.fake_model != null and args.provider == .claude) {
        std.debug.print("--fake-model stands in for the model of every CLI but Claude Code\n", .{});
        return error.InvalidArguments;
    }
    if (args.fake_model != null and args.provider == .antigravity and !try homeAsksTheStandIn(io, arena, args.home)) {
        std.debug.print("--fake-model takes --home with Antigravity CLI: the home the stand-in prints\n", .{});
        return error.InvalidArguments;
    }

    const executable = args.claude orelse blk: {
        var discovery = try agent.discover.discover(gpa, args.provider, null);
        defer agent.discover.deinitDiscovery(gpa, &discovery);
        const found = discovery.executable orelse {
            std.debug.print("{s} not found; pass --claude <exe>\n", .{@tagName(args.provider)});
            return error.ClaudeNotFound;
        };
        std.debug.print("{s}: {s} ({s})\n", .{ @tagName(args.provider), found, discovery.version orelse "version unknown" });
        break :blk try arena.dupe(u8, found);
    };

    const mode_name = @tagName(args.mode);
    const capture_path = try std.fmt.allocPrint(arena, "{s}/{s}.jsonl", .{ args.out, mode_name });
    const stderr_path = try std.fmt.allocPrint(arena, "{s}/{s}.stderr.txt", .{ args.out, mode_name });
    const approve_path = try std.fmt.allocPrint(arena, "{s}/{s}.approve.jsonl", .{ args.out, mode_name });
    const capture = try std.Io.Dir.cwd().createFile(io, capture_path, .{});
    defer capture.close(io);
    const stderr_file = try std.Io.Dir.cwd().createFile(io, stderr_path, .{});
    defer stderr_file.close(io);

    // The adapter for the chosen provider. Options differ per provider, so they
    // are set after construction rather than through a shared struct.
    const host_union = try agent.Host.create(gpa, args.provider);
    defer host_union.destroy();
    switch (host_union) {
        .claude => |claude_host| {
            claude_host.options.capture = capture;
            // `--max-turns` exists only on Claude Code.
            claude_host.options.extra_args = &.{ "--max-turns", args.max_turns };
        },
        .codex => |codex_host| {
            codex_host.options.capture = capture;
            if (args.fake_model) |url| codex_host.options.extra_args = try fakeModelArgs(arena, url, args.multi_agent);
            codex_host.options.transport = args.transport;
        },
        .gemini, .antigravity => |google_host| {
            google_host.options.capture = capture;
            if (args.fake_model) |url| google_host.options.environ = try fakeGoogleEnviron(arena, url, args.home);
        },
    }
    const capabilities = host_union.capabilities();
    std.debug.print("capabilities: resume={} interrupt={} approvals_via_mcp={} prefix={s}\n", .{
        capabilities.supports_resume,
        capabilities.supports_interrupt,
        capabilities.approvals_via_mcp,
        capabilities.tool_name_prefix,
    });

    // The MCP side: the stub for chat/interrupt, the throwaway approve endpoint otherwise.
    var mcp_url: []const u8 = undefined;
    var stub: ?*zigame.mcp.StubOps = null;
    var stub_server: ?*zigame.mcp.Server = null;
    var approve_server: ?*ApproveServer = null;
    var approver: ProbeApprover = .{ .host = host_union };
    switch (args.mode) {
        .chat, .interrupt, .stream => {
            stub = try zigame.mcp.StubOps.create(gpa, io);
            stub_server = try zigame.mcp.Server.start(gpa, .{ .port = 0, .io = io }, stub.?.ops());
            mcp_url = try stub_server.?.url(arena);
        },
        .approve => if (args.provider != .claude) {
            // The real server, with the stub's engine tools and the probe's
            // bridge: the question reaches `approve` exactly as in the editor.
            stub = try zigame.mcp.StubOps.create(gpa, io);
            stub_server = try zigame.mcp.Server.start(gpa, .{ .port = 0, .io = io, .approve = approver.handler() }, stub.?.ops());
            mcp_url = try stub_server.?.url(arena);
        } else {
            const approve_log = try std.Io.Dir.cwd().createFile(io, approve_path, .{});
            approve_server = try ApproveServer.start(gpa, io, host_union.claude, approve_log);
            mcp_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{approve_server.?.port()});
        },
        .question => {
            const approve_log = try std.Io.Dir.cwd().createFile(io, approve_path, .{});
            // Claude-only (guarded above), so the concrete host is available.
            approve_server = try ApproveServer.start(gpa, io, host_union.claude, approve_log);
            mcp_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{approve_server.?.port()});
        },
    }
    defer if (stub_server) |server| server.stop();
    defer if (stub) |ops| ops.destroy();
    defer if (approve_server) |server| server.stop();
    std.debug.print("mcp: {s}\n", .{mcp_url});

    var project_abs_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const project_abs_len = try std.Io.Dir.cwd().realPathFile(io, project_dir, &project_abs_buffer);
    const project_abs = project_abs_buffer[0..project_abs_len];

    // Each provider prefixes the engine's tools its own way.
    const provider_allowed: []const []const u8 = switch (args.provider) {
        .claude => &api.default_allowed_tools,
        .codex => &agent.codex.default_allowed_tools,
        .gemini => &agent.gemini.default_allowed_tools,
        .antigravity => &agent.antigravity.default_allowed_tools,
    };
    const allowed: []const []const u8 = switch (args.mode) {
        .chat, .interrupt, .stream => provider_allowed,
        .approve, .question => &.{},
    };
    const config: api.SpawnConfig = .{
        .provider = args.provider,
        .executable = executable,
        .cwd = project_abs,
        .mcp_url = mcp_url,
        .allowed_tools = allowed,
        // The stub has no `approve` tool; naming one that does not exist kills the
        // session on the first tool call (verified 2026-09-02).
        // A provider without an approval hook never routes prompts this way.
        .approvals_via_mcp = capabilities.approvals_via_mcp and (args.mode == .approve or args.mode == .question),
        // The scripted stand-in answers to any name; an unknown one makes Codex
        // print one warning item about its missing metadata.
        .model = if (args.fake_model != null and args.provider == .codex) "fake-model" else null,
    };
    var arena_argv = std.heap.ArenaAllocator.init(gpa);
    defer arena_argv.deinit();
    const argv_preview: []const []const u8 = switch (host_union) {
        .claude => |claude_host| try ClaudeHost.buildArgv(arena_argv.allocator(), config, "<uuid>", claude_host.options.extra_args),
        .codex => |codex_host| switch (agent.CodexHost.turnTransport(codex_host.options.transport, config)) {
            .exec => try agent.CodexHost.buildArgv(arena_argv.allocator(), config, codex_host.options.sandbox, null, codex_host.options.extra_args, null),
            .app_server => try agent.CodexHost.buildAppServerArgv(arena_argv.allocator(), config, codex_host.options.extra_args, null, null),
        },
        .gemini => |gemini_host| try agent.GeminiHost.buildArgv(arena_argv.allocator(), config, agent.gemini.policy_file, gemini_host.options.extra_args),
        .antigravity => try arena_argv.allocator().dupe([]const u8, &.{ executable, "acp" }),
    };
    // For Codex this is the turn without its approval hook: the hook's trust
    // is looked up at spawn, and a turn that has it runs under
    // --approve-for-me with the hook instead of --sandbox (CodexHost.buildArgv).
    std.debug.print("argv (before any hook):", .{});
    for (argv_preview) |arg| std.debug.print(" {s}", .{arg});
    std.debug.print("\n", .{});

    const agent_host = host_union.interface();
    try agent_host.spawn(config);
    std.debug.print("spawned; session {s}\n", .{host_union.sessionId() orelse "(none until the first turn)"});

    const prompt: []const u8 = switch (args.mode) {
        .chat => "Call list_entities and reply with the entity count only.",
        .approve => "Use the Write tool to create a file named hello.txt containing hi, then reply done.",
        .question => "Use the AskUserQuestion tool to ask me whether I prefer red or blue (two options), then reply with my answer only.",
        .interrupt => "Count from 1 to 300, one number per line, no other text.",
        .stream => "Count from one to twenty in words, one per line, no other text.",
    };
    try agent_host.send(.{ .text = prompt });
    std.debug.print("sent: {s}\n", .{prompt});

    var outcome = try drive(gpa, io, agent_host, args.mode, args.deny, stderr_file);
    if (args.mode == .interrupt and outcome.result_seen) {
        // Second turn after the interrupt: does the session still answer?
        outcome.result_seen = false;
        try agent_host.send(.{ .text = "Reply with the single word ok." });
        std.debug.print("sent second turn after interrupt\n", .{});
        const second = try drive(gpa, io, agent_host, .chat, args.deny, stderr_file);
        outcome.second_turn_ok = second.result_seen;
    }

    std.debug.print("stopping\n", .{});
    agent_host.stop();
    const tail = try agent_host.poll(gpa);
    defer agent_host.freeEvents(gpa, tail);
    for (tail) |event| if (event == .exited) std.debug.print("exited with code {d}\n", .{event.exited.code});
    if (host_union.sessionId()) |id| std.debug.print("session id to resume: {s}\n", .{id});

    std.debug.print("\n== {s}: init={} mcp_connected={} tool_use={d} tool_result={d} text_deltas={d} result={} ok={} permission_requests={d} second_turn_ok={?}\n", .{
        mode_name,            outcome.init_seen,      outcome.mcp_connected, outcome.tool_uses,
        outcome.tool_results, outcome.text_deltas,    outcome.result_seen,   outcome.result_ok,
        outcome.permissions,  outcome.second_turn_ok,
    });
    std.debug.print("== reply pieces from +{?d}ms to +{?d}ms, result at +{?d}ms; sub-agent news={d}\n", .{
        outcome.first_delta_ms, outcome.last_delta_ms, outcome.result_ms, outcome.subagent_news,
    });
    const passed = switch (args.mode) {
        // `mcp_connected` is only evidence when the provider reports it; Codex
        // and Gemini never mention MCP health in their streams.
        .chat => outcome.init_seen and
            (outcome.mcp_connected or !capabilities.reports_mcp_status) and
            outcome.tool_uses > 0 and outcome.tool_results > 0 and outcome.result_seen,
        .approve, .question => outcome.init_seen and outcome.permissions > 0 and outcome.result_seen,
        .interrupt => outcome.init_seen and outcome.second_turn_ok == true,
        // The reply came in more than one piece, spread over time, before
        // its result.
        .stream => outcome.init_seen and outcome.result_seen and outcome.text_deltas > 1 and
            outcome.last_delta_ms.? > outcome.first_delta_ms.?,
    };
    std.debug.print("{s}\n", .{if (passed) "PROBE PASSED" else "PROBE FAILED"});
    if (!passed) return error.ProbeFailed;
}

const Outcome = struct {
    init_seen: bool = false,
    mcp_connected: bool = false,
    tool_uses: u32 = 0,
    tool_results: u32 = 0,
    text_deltas: u32 = 0,
    /// When the first and the last piece of the reply came, and the result:
    /// ms after the turn was sent. A reply that streams has them apart.
    first_delta_ms: ?i64 = null,
    last_delta_ms: ?i64 = null,
    result_ms: ?i64 = null,
    /// Sub-agent news (`Event.subagent`) and the cards it names.
    subagent_news: u32 = 0,
    result_seen: bool = false,
    result_ok: bool = false,
    permissions: u32 = 0,
    second_turn_ok: ?bool = null,
};

/// Polls until the turn's `result` (or exit / timeout), printing every event
/// and answering permission requests with allow.
fn drive(gpa: std.mem.Allocator, io: std.Io, agent_host: api.AgentHost, mode: Mode, deny: bool, stderr_file: std.Io.File) !Outcome {
    var outcome: Outcome = .{};
    var waited_ms: i64 = 0;
    const started_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const timeout_ms: i64 = 240_000;
    var interrupted = false;
    while (waited_ms < timeout_ms) {
        const events = try agent_host.poll(gpa);
        defer agent_host.freeEvents(gpa, events);
        for (events) |event| switch (event) {
            .init => |init| {
                outcome.init_seen = true;
                outcome.mcp_connected = init.mcp_connected;
                std.debug.print("[init] session={s} model={s} mcp_connected={} tools={d}\n", .{ init.session_id, init.model, init.mcp_connected, init.tool_count });
            },
            .text_delta => |text| {
                outcome.text_deltas += 1;
                const at_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds() - started_ms;
                if (outcome.first_delta_ms == null) outcome.first_delta_ms = at_ms;
                outcome.last_delta_ms = at_ms;
                if (outcome.text_deltas <= 3) std.debug.print("[delta +{d}ms] {s}\n", .{ at_ms, text });
                if (mode == .interrupt and !interrupted) {
                    interrupted = true;
                    std.debug.print("[probe] sending interrupt\n", .{});
                    try agent_host.interrupt();
                }
            },
            .assistant_text => |text| std.debug.print("[assistant] {s}\n", .{text}),
            .tool_use => |tool_use| {
                outcome.tool_uses += 1;
                std.debug.print("[tool_use] {s} {s} {s}\n", .{ tool_use.id, tool_use.name, tool_use.input_json });
            },
            .tool_result => |tool_result| {
                outcome.tool_results += 1;
                std.debug.print("[tool_result] {s} is_error={} {s}\n", .{ tool_result.tool_use_id, tool_result.is_error, tool_result.content[0..@min(tool_result.content.len, 200)] });
            },
            .permission_request => |request| {
                outcome.permissions += 1;
                std.debug.print("[permission_request] id={s} tool={s} input={s} suggestions={s}\n", .{ request.id, request.tool_name, request.input_json, request.suggestions_json });
                if (std.mem.eql(u8, request.tool_name, "AskUserQuestion")) {
                    const answers = try questionAnswers(gpa, request.input_json);
                    defer gpa.free(answers);
                    std.debug.print("[probe] answering question with {s}\n", .{answers});
                    try agent_host.answerQuestion(request.id, answers);
                } else if (deny) {
                    try agent_host.answerPermission(request.id, .{ .deny = .{ .message = "the probe says no" } });
                } else {
                    try agent_host.answerPermission(request.id, .{ .allow = .{} });
                }
            },
            .question => |question| {
                outcome.permissions += 1;
                std.debug.print("[question] id={s} {s}\n", .{ question.id, question.questions_json });
                const answers = try questionAnswers(gpa, question.questions_json);
                defer gpa.free(answers);
                try agent_host.answerQuestion(question.id, answers);
            },
            .result => |result| {
                outcome.result_seen = true;
                outcome.result_ok = result.ok;
                outcome.result_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds() - started_ms;
                std.debug.print("[result] ok={} turns={d} cost=${d:.4} duration={d}ms session={s} text={s}\n", .{ result.ok, result.num_turns, result.cost_usd, result.duration_ms, result.session_id, result.text[0..@min(result.text.len, 300)] });
            },
            .retry => |retry| std.debug.print("[retry] {d}/{d} {s}\n", .{ retry.attempt, retry.max_retries, retry.error_kind }),
            .thinking => |thinking| std.debug.print("[thinking] {s} {s}\n", .{ thinking.id, thinking.text[0..@min(thinking.text.len, 200)] }),
            .todo => |todo| {
                std.debug.print("[todo] {s}:", .{todo.id});
                for (todo.items) |item| std.debug.print(" [{s}] {s};", .{ if (item.done) "x" else " ", item.text });
                std.debug.print("\n", .{});
            },
            .subagent => |news| {
                outcome.subagent_news += 1;
                std.debug.print("[subagent] {s} {s} {s}: {s}\n", .{ news.parent_id, news.agent_id, @tagName(news.what), news.text[0..@min(news.text.len, 200)] });
            },
            .stderr_line => |line| {
                std.debug.print("[stderr] {s}\n", .{line});
                stderr_file.writeStreamingAll(io, line) catch {};
                stderr_file.writeStreamingAll(io, "\n") catch {};
            },
            .exited => |exited| {
                std.debug.print("[exited] code={d} {s}\n", .{ exited.code, exited.reason });
                return outcome;
            },
        };
        if (outcome.result_seen) return outcome;
        if (!agent_host.isRunning() and events.len == 0) {
            std.debug.print("[probe] child gone before a result\n", .{});
            return outcome;
        }
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
        waited_ms += 50;
    }
    std.debug.print("[probe] timed out waiting for the result\n", .{});
    return outcome;
}

/// `{"questions":<questions>,"answers":{<question>:<first option label>}}` from
/// an AskUserQuestion input (`{"questions":[{"question":…,"options":[{"label":…}]}]}`).
fn questionAnswers(gpa: std.mem.Allocator, input_json: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, input_json, .{});
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var json: Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    try json.objectField("questions");
    const questions = if (root == .object) root.object.get("questions") orelse std.json.Value{ .array = .init(arena) } else std.json.Value{ .array = .init(arena) };
    try json.write(questions);
    try json.objectField("answers");
    try json.beginObject();
    if (questions == .array) for (questions.array.items) |question| {
        if (question != .object) continue;
        const text = question.object.get("question") orelse continue;
        if (text != .string) continue;
        var label: []const u8 = "yes";
        if (question.object.get("options")) |options| if (options == .array and options.array.items.len > 0 and options.array.items[0] == .object) {
            if (options.array.items[0].object.get("label")) |first| if (first == .string) {
                label = first.string;
            };
        };
        try json.objectField(text.string);
        try json.write(label);
    };
    try json.endObject();
    try json.endObject();
    return out.toOwnedSlice();
}

fn parseArgs(init: std.process.Init, arena: std.mem.Allocator) !Args {
    var mode: ?Mode = null;
    var args: Args = .{ .mode = .chat };
    var iterator = try init.minimal.args.iterateAllocator(init.gpa);
    defer iterator.deinit();
    _ = iterator.skip();
    while (iterator.next()) |arg| {
        if (std.mem.eql(u8, arg, "--provider")) {
            const name = iterator.next() orelse return usage();
            args.provider = std.meta.stringToEnum(api.Provider, name) orelse return usage();
        } else if (std.mem.eql(u8, arg, "--claude") or std.mem.eql(u8, arg, "--exe")) {
            args.claude = try arena.dupe(u8, iterator.next() orelse return usage());
        } else if (std.mem.eql(u8, arg, "--out")) {
            args.out = try arena.dupe(u8, iterator.next() orelse return usage());
        } else if (std.mem.eql(u8, arg, "--max-turns")) {
            args.max_turns = try arena.dupe(u8, iterator.next() orelse return usage());
        } else if (std.mem.eql(u8, arg, "--fake-model")) {
            args.fake_model = try arena.dupe(u8, iterator.next() orelse return usage());
        } else if (std.mem.eql(u8, arg, "--home")) {
            args.home = try arena.dupe(u8, iterator.next() orelse return usage());
        } else if (std.mem.eql(u8, arg, "--deny")) {
            args.deny = true;
        } else if (std.mem.eql(u8, arg, "--multi-agent")) {
            args.multi_agent = true;
        } else if (std.mem.eql(u8, arg, "--transport")) {
            const name = iterator.next() orelse return usage();
            if (std.mem.eql(u8, name, "app-server")) {
                args.transport = .app_server;
            } else if (std.mem.eql(u8, name, "exec")) {
                args.transport = .exec;
            } else return usage();
        } else if (std.meta.stringToEnum(Mode, arg)) |parsed| {
            mode = parsed;
        } else {
            return usage();
        }
    }
    args.mode = mode orelse return usage();
    return args;
}

fn usage() error{InvalidArguments} {
    std.debug.print("usage: zig build agent-probe -- <chat|approve|interrupt|question|stream> [--provider claude|codex|gemini|antigravity] [--exe <path>] [--out <dir>] [--max-turns N] [--fake-model <url>] [--home <dir>] [--deny] [--transport app-server|exec] [--multi-agent]\n", .{});
    return error.InvalidArguments;
}

// ─── The throwaway approve endpoint ─────────────────────────────────────────

/// A minimal Streamable-HTTP MCP server with one tool, `approve`, whose calls
/// are logged raw and answered through the host's approval bridge.
const ApproveServer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    host: *ClaudeHost,
    log_file: std.Io.File,
    listener: std.Io.net.Server,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),

    fn start(gpa: std.mem.Allocator, io: std.Io, host: *ClaudeHost, log_file: std.Io.File) !*ApproveServer {
        const self = try gpa.create(ApproveServer);
        errdefer gpa.destroy(self);
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.* = .{ .gpa = gpa, .io = io, .host = host, .log_file = log_file, .listener = try address.listen(io, .{}) };
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
        return self;
    }

    fn port(self: *const ApproveServer) u16 {
        return self.listener.socket.address.getPort();
    }

    fn stop(self: *ApproveServer) void {
        self.stopping.store(true, .release);
        if (self.thread) |thread| {
            const address = self.listener.socket.address;
            if (address.connect(self.io, .{ .mode = .stream })) |stream| stream.close(self.io) else |_| {}
            thread.join();
        }
        self.listener.deinit(self.io);
        self.log_file.close(self.io);
        self.gpa.destroy(self);
    }

    fn loop(self: *ApproveServer) void {
        while (!self.stopping.load(.acquire)) {
            const stream = self.listener.accept(self.io) catch continue;
            if (self.stopping.load(.acquire)) {
                stream.close(self.io);
                return;
            }
            self.handle(stream);
        }
    }

    fn handle(self: *ApproveServer, stream: std.Io.net.Stream) void {
        defer stream.close(self.io);
        var in_buffer: [64 * 1024]u8 = undefined;
        var out_buffer: [64 * 1024]u8 = undefined;
        var reader = stream.reader(self.io, &in_buffer);
        var writer = stream.writer(self.io, &out_buffer);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = http.receiveHead() catch return;
        self.respond(&request) catch |err| std.debug.print("[approve-server] request failed: {s}\n", .{@errorName(err)});
        stream.shutdown(self.io, .send) catch {};
    }

    fn respond(self: *ApproveServer, request: *std.http.Server.Request) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        if (request.head.method != .POST) {
            return request.respond("POST only\n", .{ .status = .method_not_allowed, .keep_alive = false });
        }
        var transfer: [8 * 1024]u8 = undefined;
        const body_reader = try request.readerExpectContinue(&transfer);
        const body = try body_reader.allocRemaining(arena, .limited(4 * 1024 * 1024));

        const parsed = jsonrpc.parse(arena, body) catch {
            return request.respond("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"parse error\"}}", .{ .status = .bad_request, .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
        };
        var out: std.Io.Writer.Allocating = .init(arena);
        var json: Stringify = .{ .writer = &out.writer };
        var responses: usize = 0;
        for (parsed.items) |item| switch (item) {
            .message => |message| {
                const id = message.id orelse {
                    std.debug.print("[approve-server] notification {s}\n", .{message.method});
                    continue;
                };
                try jsonrpc.beginResult(&json, id);
                try self.result(arena, &json, message);
                try jsonrpc.endResponse(&json);
                responses += 1;
            },
            else => {},
        };
        if (responses == 0) return request.respond("", .{ .status = .accepted, .keep_alive = false });
        return request.respond(out.written(), .{
            .status = .ok,
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        });
    }

    fn result(self: *ApproveServer, arena: std.mem.Allocator, json: *Stringify, message: jsonrpc.Message) !void {
        if (std.mem.eql(u8, message.method, "initialize")) {
            try json.write(.{
                .protocolVersion = "2025-06-18",
                .capabilities = .{ .tools = .{ .listChanged = false } },
                .serverInfo = .{ .name = "zigame", .version = "probe" },
            });
        } else if (std.mem.eql(u8, message.method, "tools/list")) {
            try json.beginObject();
            try json.objectField("tools");
            try json.beginArray();
            try json.beginObject();
            try json.objectField("name");
            try json.write("approve");
            try json.objectField("description");
            try json.write("Permission prompt tool: shows an approval card in the zigame editor and returns the decision.");
            try json.objectField("inputSchema");
            try json.beginWriteRaw();
            try json.writer.writeAll("{\"type\":\"object\",\"properties\":{\"tool_name\":{\"type\":\"string\"},\"input\":{\"type\":\"object\"},\"tool_use_id\":{\"type\":\"string\"}},\"additionalProperties\":true}");
            json.endWriteRaw();
            try json.endObject();
            try json.endArray();
            try json.endObject();
        } else if (std.mem.eql(u8, message.method, "tools/call")) {
            const raw = try Stringify.valueAlloc(arena, message.params orelse std.json.Value.null, .{});
            std.debug.print("[approve-server] tools/call params: {s}\n", .{raw});
            self.log_file.writeStreamingAll(self.io, raw) catch {};
            self.log_file.writeStreamingAll(self.io, "\n") catch {};

            var tool_name: []const u8 = "";
            var input_json: []const u8 = "{}";
            var suggestions_json: []const u8 = "[]";
            if (message.params) |params| if (params == .object) {
                if (params.object.get("arguments")) |arguments| if (arguments == .object) {
                    if (arguments.object.get("tool_name")) |value| if (value == .string) {
                        tool_name = value.string;
                    };
                    if (arguments.object.get("input")) |value| {
                        input_json = try Stringify.valueAlloc(arena, value, .{});
                    }
                    if (arguments.object.get("permission_suggestions")) |value| {
                        suggestions_json = try Stringify.valueAlloc(arena, value, .{});
                    } else if (arguments.object.get("suggestions")) |value| {
                        suggestions_json = try Stringify.valueAlloc(arena, value, .{});
                    }
                };
            };
            const request_id = try self.host.requestPermission(arena, tool_name, input_json, suggestions_json);
            const answer = self.host.takeAnswer(arena, request_id, .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } }) catch |err| blk: {
                std.debug.print("[approve-server] no answer: {s}\n", .{@errorName(err)});
                break :blk try arena.dupe(u8, "{\"behavior\":\"deny\",\"message\":\"no answer\"}");
            };
            std.debug.print("[approve-server] replying {s}\n", .{answer});
            try json.beginObject();
            try json.objectField("content");
            try json.beginArray();
            try json.beginObject();
            try json.objectField("type");
            try json.write("text");
            try json.objectField("text");
            try json.write(answer);
            try json.endObject();
            try json.endArray();
            try json.endObject();
        } else if (std.mem.eql(u8, message.method, "ping")) {
            try json.beginObject();
            try json.endObject();
        } else {
            try json.beginObject();
            try json.objectField("resources");
            try json.beginArray();
            try json.endArray();
            try json.endObject();
        }
    }
};
