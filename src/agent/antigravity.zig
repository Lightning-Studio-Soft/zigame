//! **The Antigravity CLI adapter**: Google's `agy`, which speaks the Agent
//! Client Protocol over `agy acp`. The host that runs Gemini CLI runs it too
//! (`gemini.GeminiHost`); this file is what it does its own way
//! (`acp_cli.Cli`), and `antigravity_acp.zig` is what it says and is told.
//!
//! **Checked with the published `agy` 1.6.3**: whole turns on Linux, Windows
//! and macOS against a stand-in for the model on loopback, with nobody signed
//! in. No turn has run on a Google account; what only one can show is in
//! `antigravity_acp.guesses`.
//! The editor offers it after the other three and never picks it ahead of them
//! by itself (`api.offered_providers`).
//!
//! What a session is held to:
//! - **Its `default` mode**, set before the first prompt and put back when it
//!   changes: the one that asks before it writes, runs or calls a tool. Where
//!   it can, the program starts in `auto`, which asks about little.
//! - **`decide`, then the engine's own door**, for every question, as with
//!   Gemini. A person who skips every prompt gets no flag of the program's
//!   (`--dangerously-skip-permissions`): the door says yes without a card, so
//!   what they always deny stays denied and Explain still changes nothing.
//! - **Explain** runs in the same mode, and the host refuses everything but
//!   reads: the program's `plan` mode writes once it is allowed to.
//! - **A refused call is not the end.** The program ends the whole turn there,
//!   whoever said no, and its model hears no reason: the host sends the turn
//!   on with it (`refused_words`).
//! - **A folder nobody trusted starts nothing.** Over this protocol the
//!   program runs the folder's own hooks and servers as soon as a session
//!   opens, without a question, and nothing it takes leaves them out.
//! - **Nor does a program that was told to ask nobody** (`asksNobody`).
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const acp = @import("gemini_acp.zig");
const acp_cli = @import("acp_cli.zig");
const antigravity_acp = @import("antigravity_acp.zig");
const claude = @import("claude.zig");
const gemini = @import("gemini.zig");
const launch = @import("launch.zig");
const models = @import("models.zig");
const project_file = @import("project_file.zig");
const turn_usage = @import("turn_usage.zig");

const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const ObjectMap = std.json.ObjectMap;
const GeminiHost = gemini.GeminiHost;
const log = @import("../util/log.zig").scoped(.agent);
const is_windows = builtin.os.tag == .windows;

/// How the chat names the engine's tools for this provider.
pub const tool_name_prefix = antigravity_acp.tool_name_prefix;
/// Tools the host answers "this once" itself.
pub const default_allowed_tools = api.default_allowed_tools;
/// What the standing instructions say of lanes (`gemini.lane_guide` has the why).
pub const lane_guide =
    \\
    \\## Lanes
    \\
    \\- `lane_agent` does not run under Antigravity CLI. For another take on something, `lane_new`
    \\  makes a copy of the project: pass its name as `lane` to any zigame tool to work in it
    \\  yourself. The person picks what to keep (`merge_lane`).
    \\
;

// ─── What a person reads ─────────────────────────────────────────────────────

/// Nobody is signed in. It keeps the stem `AgentSession.isAuthError` looks for,
/// and ⚠ no other text here may: that would open the sign-in card.
pub const sign_in_text = "Antigravity CLI is not signed in. Sign in with a Google account here, or run `agy login` once in a terminal, then press Look again.";
pub const untrusted_text = "Antigravity CLI starts only in a project you trust: it runs the hooks and servers in the folder's own .agents files as soon as it starts, and has no way to leave them out. Reopen the project and choose Trust, or use another agent.";
pub const open_timeout_text = "Antigravity CLI did not open a session within two minutes. Run `agy` once in a terminal to see what it asks for.";
pub const empty_answer_text = "Antigravity answered with nothing. Google's safety filter may have stopped the answer: try saying it another way.";
pub const mode_refused_text = "Antigravity CLI would not go into the mode in which it asks before it changes anything, so nothing was asked of it.";
pub const refused_often_text = "Antigravity CLI asked for one thing after another that was refused, so the editor let the turn end. Say what it should do instead.";
pub const too_old_text = "This Antigravity CLI is too old for the editor. Run `agy update` in a terminal, then try again: it takes version " ++ antigravity_acp.oldest_version ++ " or later.";
pub const ended_early_text = "Antigravity CLI ended before it answered; the log has what it said. If it is older than version " ++ antigravity_acp.oldest_version ++ ", run `agy update` in a terminal and try again.";
/// The person's own settings for the program (`asksNobody`).
pub const asks_nobody_text = "Antigravity CLI is set to use its tools without asking you (`toolPermission` in its settings), so nothing would come to the editor to be asked about. Run `agy`, open /config, set Tool Permission to request-review, then try again.";
/// Why a turn ends for a tool that ran although nobody may allow it.
pub const ran_denied_text = "Antigravity CLI used a tool you always deny in this project. It does not ask about that one, so the editor stopped the turn as soon as it saw it.";
pub const ran_read_only_text = "Antigravity CLI changed something in a turn that may change nothing, and did not ask first. The editor stopped the turn; Undo takes the change in the project back.";

/// What the agent hears of a call that may not run now.
const read_only_refusal = "this turn may only read: explain, and change nothing";
/// In front of the message of a read-only turn.
const read_only_words = "(This turn may only read. Answer in words: change no file, run no command and write no plan file.)\n\n";
/// In front of the calls that were refused and why. The program keeps it in
/// the conversation as if the person had typed it, so it says who did.
const refused_words = "(From the editor, not typed by the person.) The calls below, yours or a subagent's, were refused. They did not run, and neither did a call made after one in the same answer. Do not make them again: go on with the person's message as the reasons say, or leave that part out and say in a few words what you left out.\n\n";

pub const capabilities: api.Capabilities = .{
    .supports_resume = true,
    .supports_interrupt = true,
    // The program asks the host, and the host asks the same `approve` door.
    .approvals_via_mcp = true,
    .exact_calls = true,
    .tool_name_prefix = tool_name_prefix,
    // The session says nothing about its servers' health.
    .reports_mcp_status = false,
    .streams_text = true,
    // Token counts, no money.
    .reports_cost = false,
    // Through the engine's `ask_person`, like Codex.
    .supports_questions = true,
    .display_name = "Antigravity CLI",
    .read_only_turns = true,
    // Its plan mode writes a file of its own for the person to approve in it.
    .plan_turns = false,
    .starts_own_turns = true,
    .needs_trust = true,
};

/// What Antigravity CLI does its own way.
pub const antigravity_cli: acp_cli.Cli = .{
    .provider = .antigravity,
    .label = "antigravity",
    .checked_with = antigravity_acp.verified_version,
    .vtable = GeminiHost.vtableOf(capabilities),
    .words = acp_cli.Words.of("Antigravity CLI", "Antigravity", antigravity_acp.verified_version, .{
        .sign_in = sign_in_text,
        .untrusted = untrusted_text,
        .open_timeout = open_timeout_text,
        .empty_answer = empty_answer_text,
        .ended_early = ended_early_text,
        .mode_refused = mode_refused_text,
        .refused_often = refused_often_text,
    }),
    .usage_fields = turn_usage.antigravity_fields,
    // `sessionLine` adds them to the program's own, and it reads `AGENTS.md`.
    .guide_in_prompt = false,
    .read_only = .host,
    .read_only_words = read_only_words,
    .refused_words = refused_words,
    .starts_own_turns = true,
    .numbered_messages = true,
    .prepare = prepare,
    .sessionLine = sessionLine,
    .readSession = readSession,
    .readCall = readCall,
    .resultText = antigravity_acp.resultText,
    .decide = decide,
    .replyLine = replyLine,
    .fatalLine = fatalLine,
    .tooOld = tooOld,
    .settingLine = antigravity_acp.setOptionLine,
    .settingRefused = settingRefused,
    .modeIn = antigravity_acp.modeIn,
    .readSteps = antigravity_acp.readSteps,
    .isNotice = antigravity_acp.isNotice,
    .noticeText = noticeText,
    .ranUnasked = ranUnasked,
    .endHelpers = endSandboxes,
};

// ─── Starting ────────────────────────────────────────────────────────────────

/// Antigravity CLI's argv, allocated from `arena`.
pub fn buildArgv(arena: Allocator, config: api.SpawnConfig, extra_args: []const []const u8) Allocator.Error![]const []const u8 {
    return std.mem.concat(arena, []const u8, &.{ &.{ config.executable, "acp" }, try launch.sessionArguments(arena, config.set_up, extra_args) });
}

/// `agy acp` in the environment of the person's set-up. It takes no settings on its
/// command line, so what the person told it about asking is looked at first.
fn prepare(host: *GeminiHost, arena: Allocator, config: api.SpawnConfig) api.Error!acp_cli.Start {
    var environ = try host.childEnviron(arena, config.set_up);
    // A test build looks into no home folder but one its test made.
    const has_home = !builtin.is_test or host.options.environ != null;
    if (has_home and try asksNobody(host.io, arena, &environ.map)) return .{ .refused = asks_nobody_text };
    try moveTempFolder(host.io, arena, &environ.map, config.cwd);
    return .{ .run = .{ .argv = try buildArgv(arena, config, host.options.extra_args), .environ = environ } };
}

/// Largest settings file of the program's that is looked at.
const max_settings_bytes = 1024 * 1024;

/// **Whether the person told the program to use its tools without asking**
/// (`toolPermission` in its own settings): then no question ever comes to the
/// host, in any mode, and neither the person's lists nor Explain would hold.
/// `proceed-in-sandbox` does it for the commands a sandbox runs. A file that
/// cannot be read as JSON counts as saying what is written in it.
/// Outside: https://antigravity.google/docs/settings.md,
/// https://antigravity.google/docs/sandbox.md, checked 2026-12-23.
pub fn asksNobody(io: std.Io, arena: Allocator, environ: *const Environ.Map) Allocator.Error!bool {
    const home = environ.get(if (is_windows) "USERPROFILE" else "HOME") orelse return false;
    const path = try std.fs.path.join(arena, &.{ home, ".gemini", "antigravity-cli", "settings.json" });
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_settings_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const always = "always-proceed";
    const in_sandbox = "proceed-in-sandbox";
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return std.mem.indexOf(u8, text, "\"" ++ always ++ "\"") != null or std.mem.indexOf(u8, text, "\"" ++ in_sandbox ++ "\"") != null,
    };
    if (root != .object) return false;
    const said = acp.getString(root.object, "toolPermission") orelse return false;
    if (std.mem.eql(u8, said, always)) return true;
    return std.mem.eql(u8, said, in_sandbox) and acp.getFlag(root.object, "enableTerminalSandbox");
}

/// **The program asks about no file it writes in its temp folder**, so a
/// project that lies in one (a copy somebody tries out) gets it a temp folder
/// inside the project's own `.zigame/` instead.
fn moveTempFolder(io: std.Io, arena: Allocator, environ: *Environ.Map, project: []const u8) Allocator.Error!void {
    const names: []const []const u8 = if (is_windows) &.{ "TMP", "TEMP" } else &.{"TMPDIR"};
    const temp = for (names) |name| {
        const value = environ.get(name) orelse continue;
        if (value.len > 0) break value;
    } else if (is_windows) return else "/tmp";
    if (!try project_file.isIn(io, arena, temp, project)) return;
    const own = try std.fs.path.join(arena, &.{ project, ".zigame", "tmp" });
    std.Io.Dir.cwd().createDirPath(io, own) catch |err| {
        log.warn("{s} not made ({s}): Antigravity CLI asks about no file it writes in this project", .{ own, @errorName(err) });
        return;
    };
    for (names) |name| try environ.put(name, own);
}

/// The name the engine's MCP server gets in every session on `project`.
/// ⚠ Never plain `zigame`: a server of that name in the person's own settings
/// or in the project's keeps it, the program then renames the engine's, and a
/// call to `zigame` would be the other one's. The same for a project every
/// time, so a resumed conversation finds the tools under the name it knows.
pub fn serverName(buffer: *[server_name_bytes]u8, project: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, server_name_start ++ "{x:0>8}", .{std.hash.Crc32.hash(project)}) catch unreachable;
}

const server_name_start = "zigame_";
/// How long the name is, for the buffer `serverName` writes it in.
pub const server_name_bytes = server_name_start.len + 8;

fn sessionLine(host: *GeminiHost, arena: Allocator, rpc_id: i64, resume_id: ?[]const u8) Allocator.Error![]const u8 {
    var name_buffer: [server_name_bytes]u8 = undefined;
    const server_name = serverName(&name_buffer, host.cwd());
    const session: antigravity_acp.Session = .{
        .cwd = host.cwd(),
        .mcp_url = if (host.config) |config| config.mcp_url else "",
        .server_name = server_name,
        .standing_words = try standingWords(host, arena, server_name),
    };
    const id = resume_id orelse return try antigravity_acp.newSessionLine(arena, rpc_id, session);
    return try antigravity_acp.resumeSessionLine(arena, rpc_id, id, session);
}

/// The editor's standing instructions, and what only this program has to be
/// told: which server is the engine, what its own instructions name that nobody
/// can open or use here, and that a web search the person always denies is not
/// to be made (it asks nobody about one).
fn standingWords(host: *GeminiHost, arena: Allocator, server_name: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const config = host.config orelse return "";
    if (config.system_prompt_file) |path| {
        if (std.Io.Dir.cwd().readFileAlloc(host.io, path, arena, .limited(GeminiHost.max_guide_bytes))) |text| {
            try out.appendSlice(arena, std.mem.trimEnd(u8, text, "\r\n"));
            try out.appendSlice(arena, "\n\n");
        } else |err| log.warn("{s} not read ({s}); Antigravity CLI runs without the editor's instructions", .{ path, @errorName(err) });
    }
    try out.print(arena, "The engine's tools are on the MCP server `{s}`; a server with any other name is not the engine.\n", .{server_name});
    try out.appendSlice(arena, "The person reads your replies in the editor's chat and cannot open an artifact there: put a report, a plan or a summary into the reply itself, whole, and write no artifact. Your slash commands (`/goal`, `/compact`, `/plan`…) do not exist there: recommend none.\n");
    if (GeminiHost.isOn(config.disallowed_tools, "WebSearch")) try out.appendSlice(arena, "The person does not allow web searches in this project: never call `search_web`.\n");
    return out.items;
}

fn tooOld(result: ObjectMap) ?[]const u8 {
    return if (antigravity_acp.takesServers(result)) null else too_old_text;
}

/// What the program says on stderr when it ends at once, and why.
fn fatalLine(line: []const u8) ?[]const u8 {
    for ([_][]const u8{ "Error: not signed in", "Error: modelProvider is set to" }) |words| {
        if (std.mem.startsWith(u8, line, words)) return sign_in_text;
    }
    // It does not know the word `acp`.
    for ([_][]const u8{ "Error: unexpected argument \"acp\"", "Error: unknown command \"acp\"" }) |words| {
        if (std.mem.startsWith(u8, line, words)) return too_old_text;
    }
    return null;
}

// ─── An open session ─────────────────────────────────────────────────────────

fn readSession(allocator: Allocator, result: ObjectMap) Allocator.Error!acp_cli.Offer {
    return .{
        .models = try models.fromAntigravitySession(allocator, result),
        .current = antigravity_acp.currentValue(result, "model") orelse "",
    };
}

fn readCall(host: *const GeminiHost, arena: Allocator, tool_call: ObjectMap) Allocator.Error!?acp.Call {
    var name_buffer: [server_name_bytes]u8 = undefined;
    return antigravity_acp.readCall(arena, tool_call, serverName(&name_buffer, host.cwd()));
}

fn settingRefused(arena: Allocator, setting: acp_cli.Setting, value: []const u8, said: []const u8) Allocator.Error![]const u8 {
    return switch (setting) {
        .model => try std.fmt.allocPrint(arena, "Antigravity CLI does not offer the model {s} to this account, so nothing was sent. Choose another model, or its default, and send the message again. It says: {s}", .{ value, said }),
        .thought_level => try std.fmt.allocPrint(arena, "The model does not think at the level \"{s}\", so nothing was sent. Choose another level and send the message again. Antigravity CLI says: {s}", .{ value, said }),
    };
}

/// What a person reads for a turn that failed, from the program's own words.
fn noticeText(arena: Allocator, notice: []const u8) Allocator.Error![]const u8 {
    const failure = antigravity_acp.readFailure(notice);
    const said = failure.said;
    return switch (failure.kind) {
        .quota => try std.fmt.allocPrint(arena, "This Google account's Antigravity quota is used up for now. It fills up again by itself (`agy usage` in a terminal says when); until then use another model or another agent. Google says: {s}", .{said}),
        .credits => try std.fmt.allocPrint(arena, "This Google account has no Antigravity credits left. Add some in Antigravity, or use another agent. Google says: {s}", .{said}),
        .sign_in => sign_in_text,
        .no_access => try std.fmt.allocPrint(arena, "This Google account may not use the model. Choose another model, or its default, and send the message again. Google says: {s}", .{said}),
        .no_model => try std.fmt.allocPrint(arena, "This Google account has no such model. Choose another model, or its default, and send the message again. Google says: {s}", .{said}),
        .network => "Antigravity CLI could not reach Google. Check the connection and send the message again.",
        .other => try std.fmt.allocPrint(arena, "Antigravity CLI could not finish the turn: {s}", .{said}),
    };
}

// ─── Permissions ─────────────────────────────────────────────────────────────

/// `GeminiHost.decide` for Antigravity CLI. Its calls carry their exact
/// arguments, so the engine's door is asked about a project's own tools too,
/// and a file is known by its path.
fn decide(host: *const GeminiHost, call: acp.Call) GeminiHost.Decision {
    const config = host.config orelse return .{ .refuse = "no session" };
    if (claude.ClaudeHost.isBridge(call.name)) return .{ .refuse = GeminiHost.bridge_refusal };
    if (GeminiHost.isOn(config.disallowed_tools, call.name)) return .{ .refuse = GeminiHost.denied_refusal };
    if (call.unreadable) return .{ .refuse = host.options.cli.words.unreadable_call };
    const read_only = if (host.turn) |turn| turn.read_only else false;
    if (read_only and !onlyReads(call.name)) return .{ .refuse = read_only_refusal };
    if (GeminiHost.isOn(config.allowed_tools, call.name) and (call.path.len == 0 or isOwnFile(host, call))) return .allow;
    if (!config.approvals and config.permission_mode != .bypass) return .{ .refuse = GeminiHost.alone_refusal };
    return .ask;
}

/// Tools a turn that may change nothing still has. An engine tool is the
/// engine's to refuse: its gate knows what each one changes.
fn onlyReads(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, tool_name_prefix)) return true;
    return GeminiHost.isOn(&.{ "Read", "Grep", "Glob", "WebSearch", "WebFetch" }, name);
}

/// Whether the person's list means this file. ⚠ "Read", "Write" and "Edit" on
/// it are for the project's own: the program also asks about files elsewhere,
/// under the same names, and what an agent CLI starts may only be read.
fn isOwnFile(host: *const GeminiHost, call: acp.Call) bool {
    const place = project_file.placeOf(host.io, host.allocator, host.cwd(), call.path);
    return place.inside and (!place.starts or std.mem.eql(u8, call.name, "Read"));
}

fn replyLine(allocator: Allocator, request_id: []const u8, choices: acp_cli.Choices, answer: acp_cli.Answer) Allocator.Error![]u8 {
    const chosen = switch (answer) {
        // An answer for "this once" is the only yes there is.
        .allow => if (choices.once.len > 0) choices.once else choices.no,
        .refuse => choices.no,
        .cancel => "",
    };
    return antigravity_acp.permissionReplyLine(allocator, request_id, if (chosen.len > 0) chosen else null);
}

/// A call that ran and was never asked about: a web search, what the agent
/// types into a running command, a note of the program's own, or what the
/// person's own rules for the program allow. The editor sees it when it is
/// done; where it breaks a promise of the editor's, it stops the turn.
fn ranUnasked(host: *const GeminiHost, call: acp.Call) ?[]const u8 {
    const config = host.config orelse return null;
    if (isOwnNote(call.path)) return null;
    if (GeminiHost.isOn(config.disallowed_tools, call.name)) return ran_denied_text;
    const turn = host.turn orelse return null;
    const changes = GeminiHost.isOn(&.{ "Bash", "run_workflow", "Write", "Edit" }, call.name) or
        (std.mem.startsWith(u8, call.name, "mcp__") and !std.mem.startsWith(u8, call.name, tool_name_prefix));
    return if (turn.read_only and changes) ran_read_only_text else null;
}

/// Whether `path` is in the folder where the program has its model write notes
/// and long answers ("artifacts"): its own, so nothing of the person's changes.
/// ⚠ Not for a path that goes up out of it, nor for an address (`file://`),
/// which can hide that it does (`%2e%2e`).
fn isOwnNote(path: []const u8) bool {
    if (std.mem.indexOf(u8, path, "://") != null) return false;
    const folder = [_][]const u8{ ".gemini", "antigravity-cli", "brain" };
    var found: usize = 0;
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
        if (found < folder.len) found = if (std.mem.eql(u8, part, folder[found])) found + 1 else 0;
    }
    return found == folder.len;
}

// ─── Ending ─────────────────────────────────────────────────────────────────

/// What stands in the environment of the first process of a command's sandbox
/// (`agy` 1.6.3 on Linux).
const sandbox_mark = "_EXEBOX_SBOXSERVE=";

/// **Ends the sandboxes the program runs commands in** (its setting
/// `enableTerminalSandbox`). The first process of one leads a group of its own,
/// where a kill of the program's tree does not reach it. The program ends it
/// with its command, but it leaves one behind that never came up, as on a
/// system whose program loader it does not get on with, and that one keeps a
/// core busy for nobody. Only the program's own children are looked at, while it
/// lives: afterwards nothing says whose they were.
fn endSandboxes(io: std.Io, program: *const std.process.Child) void {
    if (builtin.os.tag != .linux) return;
    const parent = program.id orelse return;
    // All there are, for their parent. A process's own list of its children leaves one that lives
    // out when another ends during the look, as a command does that has just been cancelled.
    var processes = std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch return;
    defer processes.close(io);
    var iterator = processes.iterate();
    while (iterator.next(io) catch null) |process| {
        const id = std.fmt.parseInt(std.posix.pid_t, process.name, 10) catch continue;
        if (parentOf(io, id) != parent or !holdsSandbox(io, id)) continue;
        log.info("a sandbox of {s}'s is ended with the session", .{capabilities.display_name});
        std.posix.kill(id, .KILL) catch |err| log.debug("it was gone: {s}", .{@errorName(err)});
    }
}

/// Null: it is gone. Its name, which may hold anything, stands in brackets before what is read here.
fn parentOf(io: std.Io, id: std.posix.pid_t) ?std.posix.pid_t {
    var path_buffer: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/stat", .{id}) catch return null;
    var buffer: [512]u8 = undefined;
    const stat = std.Io.Dir.cwd().readFile(io, path, &buffer) catch return null;
    var fields = std.mem.tokenizeScalar(u8, stat[(std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null) + 1 ..], ' ');
    _ = fields.next(); // its state
    return std.fmt.parseInt(std.posix.pid_t, fields.next() orelse return null, 10) catch null;
}

/// Whether process `id` was started with the sandbox's mark. The mark can stand behind any amount
/// of other text (a shell's functions, a list a build hands on), so its environment is read to the end.
fn holdsSandbox(io: std.Io, id: std.posix.pid_t) bool {
    var path_buffer: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/environ", .{id}) catch return false;
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return false;
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const entries = &reader.interface;
    while (true) {
        const start = entries.peek(sandbox_mark.len) catch return false;
        if (std.mem.eql(u8, start, sandbox_mark)) return true;
        _ = entries.discardDelimiterInclusive(0) catch return false;
    }
}

test {
    _ = antigravity_acp;
    _ = @import("antigravity_tests.zig");
}
