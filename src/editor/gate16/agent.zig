//! **The agent's side of the Phase 16 gate**, played by a stand-in (`src/editor/gate16_tests.zig`).
//!
//! The gate is the Phase 3 non-developer test: a person types "make a red ball
//! bounce on the ground" and an agent CLI makes it so. No paid turn may be
//! spent in a test, so the CLI is a stand-in — but only the MODEL is scripted.
//! Everything a real Claude Code turn touches is the real thing:
//!
//!   * **the process**: `writeStandIn` writes a small script that the editor's
//!     own `ClaudeHost` spawns with its own argv, reads the user message off
//!     stdin like the CLI does, and prints Claude Code's stream-json on stdout
//!     (`system/init`, the `tool_use` and `tool_result` lines, the reply, the
//!     `result` with a running `total_cost_usd`) — so the chat pane's tool
//!     cards, cost caption, next-step chips and turn checkpoint all come from
//!     the host's real parse of real lines;
//!   * **the tools**: every engine tool the model uses is a JSON-RPC
//!     `tools/call` POSTed to the editor's running MCP server over HTTP, which
//!     hands it to the session through the mailbox, exactly the path a hosted
//!     CLI's call takes — the gate's ball is spawned, coloured and checkpointed
//!     by the same `mcp/tools.zig` handlers Claude reaches;
//!   * **the approvals**: a tool outside the allowlist is first sent to the
//!     server's `approve` tool — Claude's `--permission-prompt-tool` — which
//!     blocks on the editor's approve bridge until the person clicks the card;
//!     in a plan turn Claude's `ExitPlanMode` goes the same way to the plan
//!     card, and the engine's `ask_person` raises the question card from
//!     inside its own call;
//!   * **Claude's own Write tool** writes the file into the project, as Claude
//!     does, and says so in its `tool_use` / `tool_result` pair.
//!
//! What is scripted is only what a model would decide: which tools, with which
//! arguments, and the reply's words (`Turn`). Entity ids are learned from the
//! answers, as a model learns them: an argument written `"$Ball"` becomes the id
//! the `spawn` of "Ball" answered.
//!
//! The model runs on its own thread (a real CLI is another process), writing
//! each batch of stdout lines to a numbered file the stand-in prints as soon as
//! it appears; `hold` parks it mid-turn so the test can look at the editor
//! while the reply is still being written ("visible before the reply
//! finishes").
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const is_windows = builtin.os.tag == .windows;

/// The session id the stand-in's `init` reports.
pub const session_id = "gate16-session";
/// How the CLI names the engine's tools (Claude Code's MCP prefix).
pub const tool_prefix = "mcp__zigame__";
/// The file the test writes to let a stand-in that is waiting mid-turn go.
pub const stop_file = "stop";
/// On a `result`, **more of the turn follows**: the subagents it left working
/// end in turns of their own, printed with no user message between
/// (`Model.playSubagents`). The stand-in's own mark; no CLI writes it.
pub const more_marker = "\"zigame_stand_in_more\":true";
/// The header Claude Code puts the hooks' token in (`agent/claude.zig`).
const hooks_token_header = @import("../../agent/claude.zig").hooks_token_header;

const init_line = "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"" ++ session_id ++
    "\",\"model\":\"claude-gate-stand-in\",\"mcp_servers\":[{\"name\":\"zigame\",\"status\":\"connected\"}]," ++
    "\"tools\":[\"Read\",\"Write\",\"mcp__zigame__spawn\",\"mcp__zigame__set_component\",\"mcp__zigame__checkpoint\"]}";

/// One thing the model does in a turn, in order.
pub const Action = union(enum) {
    /// An engine tool over MCP.
    tool: Tool,
    /// Claude's own Write tool.
    write: Write,
    /// Park here until `Model.release` — the reply is still being written.
    hold,
    /// Claude's own `ExitPlanMode` in a plan turn ("Plan first"): the plan,
    /// as markdown, goes through `approve` to the editor's plan card, and the
    /// turn goes on only when the person approves it.
    plan: []const u8,
    /// **Background `lane` subagents**, as Claude Code runs them (L0's
    /// capture). Last in a turn: it
    /// ends the main turn itself, then plays each subagent and the turn its
    /// end starts (`playSubagents`).
    subagents: []const Subagent,
    /// **One `lane` subagent the turn waits for** (`run_in_background`
    /// false): it works while the turn is still open, a plan turn's
    /// included, and its words are the `Agent` call's answer (`playLane`).
    lane: Subagent,
};

/// One `lane` subagent: its task, its zigame calls (each stamped by the
/// editor's `PreToolUse` hook before it goes out) and its last words.
pub const Subagent = struct {
    agent_id: []const u8,
    description: []const u8,
    tools: []const Tool = &.{},
    /// Claude Code's own `Write`s, after its zigame calls; each `path` is
    /// relative to its copy's folder (a `..` may leave it).
    writes: []const Write = &.{},
    words: []const u8 = "Done.",
};

/// An engine tool call. `arguments` is the JSON object the model sends, with
/// `"$Name"` standing for the id the spawn of `Name` answered.
pub const Tool = struct {
    name: []const u8,
    arguments: []const u8 = "{}",
    /// Outside the allowlist: ask through `approve` first (an approval card).
    ask: bool = false,
    /// Keep the answer's text (`Model.keptReplies`): what the model read back,
    /// for a test to hold — the person's answer to an `ask_person`.
    keep_reply: bool = false,
};

/// A file Claude writes with its own tool, project-relative.
pub const Write = struct {
    path: []const u8,
    content: []const u8,
    /// Claude Code asks through `approve` first: in a plan turn it asks for
    /// every write, its allow list notwithstanding ("Cannot write to …
    /// while in plan mode."). A refused one writes nothing.
    ask: bool = false,
    /// **Park once the call is out, before the file lands** (`Model.release`),
    /// as Claude Code prints the call and only then writes: a test waits there
    /// until the editor has seen the call begin.
    park_before_file: bool = false,
    /// **Park once the file has landed, before the answer is printed**: the
    /// answer reaches the editor when the test lets it, as a busy machine's
    /// late line does.
    park_before_answer: bool = false,
};

/// One scripted turn: what the model does, what it replies, and what the CLI
/// reports at the end of it.
pub const Turn = struct {
    actions: []const Action,
    reply: []const u8,
    /// The conversation's RUNNING total after this turn, as Claude reports it.
    total_cost_usd: f64,
    duration_ms: u64,
};

/// Write the stand-in CLI into `dir_path` and return its absolute path (the
/// caller frees it). It prints `init`, then for every user message it reads,
/// keeps the line as `u<turn>.json` (what reached the CLI, for a test to read)
/// and prints the files `t<turn>-<step>.jsonl` as they appear until one carries
/// the turn's `result` (one with `more_marker` is not the last). It exits when
/// stdin closes or `stop_file` appears.
///
/// ⚠ **PowerShell on Windows, not `cmd`** (the stand-ins of
/// `chat_turn_tests.zig` found why: `set /p` reads a long line in pieces), and
/// every line it prints is ASCII — PowerShell writes the console's code page.
/// A file it cannot read yet (another process holds it a moment) is read
/// again, never skipped: a skipped file was a turn one tool short
/// (`gate16_stand_in_tests.zig`).
pub fn writeStandIn(allocator: Allocator, io: std.Io, dir_path: []const u8) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    const writer = &text.writer;
    var dir = try Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    if (is_windows) {
        try writer.print("$dir = '{s}'\r\n", .{dir_path});
        try writer.print("[Console]::Out.WriteLine('{s}'); [Console]::Out.Flush()\r\n", .{init_line});
        try writer.writeAll(
            \\$turn = 0
            \\while ($true) {
            \\  $line = [Console]::In.ReadLine()
            \\  if ($line -eq $null) { break }
            \\  if (-not $line.StartsWith('{"type":"user"')) { continue }
            \\  [System.IO.File]::WriteAllText((Join-Path $dir ('u' + $turn + '.json')), $line)
            \\  $step = 0
            \\  $done = $false
            \\  while (-not $done) {
            \\    $file = Join-Path $dir ('t' + $turn + '-' + $step + '.jsonl')
            \\    while (-not (Test-Path $file)) {
            \\      if (Test-Path (Join-Path $dir 'stop')) { exit 0 }
            \\      Start-Sleep -Milliseconds 5
            \\    }
            \\    $lines = $null
            \\    while ($null -eq $lines) {
            \\      try { $lines = [System.IO.File]::ReadAllLines($file) }
            \\      catch { [Console]::Error.WriteLine('stand-in: ' + $file + ' not readable yet: ' + $_.Exception.Message); Start-Sleep -Milliseconds 5 }
            \\    }
            \\    foreach ($out in $lines) {
            \\      [Console]::Out.WriteLine($out)
            \\      if ($out.StartsWith('{"type":"result"') -and -not $out.Contains('"zigame_stand_in_more":true')) { $done = $true }
            \\    }
            \\    [Console]::Out.Flush()
            \\    $step++
            \\  }
            \\  $turn++
            \\}
            \\
        );
        try dir.writeFile(io, .{ .sub_path = "claude-gate.ps1", .data = text.written() });
        try dir.writeFile(io, .{ .sub_path = "claude-gate.cmd", .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0claude-gate.ps1\"\r\n" });
        return std.fs.path.join(allocator, &.{ dir_path, "claude-gate.cmd" });
    }
    try writer.print("#!/bin/sh\ndir='{s}'\necho '{s}'\n", .{ dir_path, init_line });
    try writer.writeAll(
        \\turn=0
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    '{"type":"user"'*) ;;
        \\    *) continue ;;
        \\  esac
        \\  printf '%s\n' "$line" > "$dir/u$turn.json"
        \\  step=0
        \\  done=0
        \\  while [ "$done" -eq 0 ]; do
        \\    file="$dir/t$turn-$step.jsonl"
        \\    while [ ! -f "$file" ]; do
        \\      [ -f "$dir/stop" ] && exit 0
        \\      sleep 0.01
        \\    done
        \\    cat "$file"
        \\    if grep -q '^{"type":"result"' "$file" && ! grep -q '"zigame_stand_in_more":true' "$file"; then done=1; fi
        \\    step=$((step + 1))
        \\  done
        \\  turn=$((turn + 1))
        \\done
        \\
    );
    try dir.writeFile(io, .{ .sub_path = "claude-gate", .data = text.written() });
    try dir.setFilePermissions(io, "claude-gate", @fromBackingInt(@intCast(0o755)), .{});
    return std.fs.path.join(allocator, &.{ dir_path, "claude-gate" });
}

/// The scripted model: runs one `Turn` at a time on its own thread.
pub const Model = struct {
    allocator: Allocator,
    io: std.Io,
    /// The stand-in's folder (the numbered files go here).
    dir_path: []const u8,
    /// The project the Write tool writes into.
    project_root: []const u8,
    /// The editor's MCP endpoint.
    mcp_url: []const u8,
    /// **Where Claude Code's lane hooks post** (`<origin>/hooks/`, what the
    /// editor put in `--settings`) and the token its environment carries;
    /// empty: the CLI was given no lanes.
    hooks_url: []const u8 = "",
    hooks_token: []const u8 = "",
    /// Each subagent's folder, as `WorktreeCreate` answered it, in order
    /// (`worktreeOf`).
    worktrees: [4][std.Io.Dir.max_path_bytes]u8 = undefined,
    worktree_lens: [4]usize = @splat(0),
    /// What the `PreToolUse` hook changed each subagent call into, one
    /// arguments object per line, in order.
    stamped: [4096]u8 = @splat(0),
    stamped_len: usize = 0,
    /// Set by a turn whose subagents wrote its `result` already.
    turn_ended: bool = false,

    turn_index: usize = 0,
    step_index: usize = 0,
    tool_counter: usize = 0,
    /// The ids the model learned, by the spawned entity's name.
    ids: [8]struct { name: [32]u8 = @splat(0), name_len: usize = 0, id: u32 = 0 } = @splat(.{}),
    id_count: usize = 0,
    /// Every tool the turns called, and how many approval prompts it raised
    /// and how they were answered — the gate's "at most two approval clicks".
    approvals_asked: usize = 0,
    approvals_allowed: usize = 0,
    /// Tool answers the engine marked as errors (a scripted model should make
    /// none; the gate fails on any).
    tool_errors: usize = 0,
    last_tool_error: [256]u8 = @splat(0),
    /// Plans the person approved on the plan card.
    plans_approved: usize = 0,
    /// Own `Write`s refused (by a hook or through `approve`): nothing written.
    writes_refused: usize = 0,
    /// The turn's waited-for lanes so far (`playLane`'s slot in `worktrees`).
    lanes_played: usize = 0,
    /// The answers of every call with `keep_reply`, one after another.
    kept: [8192]u8 = @splat(0),
    kept_len: usize = 0,

    thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = .init(false),
    held: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    abort: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,

    /// Start `turn` on the model's thread. The previous one must have ended.
    pub fn start(self: *Model, turn: *const Turn) !void {
        if (self.thread != null) return error.TurnStillRunning;
        self.running.store(true, .release);
        self.held.store(false, .release);
        self.released.store(false, .release);
        self.failure = null;
        self.thread = try std.Thread.spawn(.{}, run, .{ self, turn });
    }

    /// Whether the turn's thread has finished (its `result` is written).
    pub fn finished(self: *const Model) bool {
        return !self.running.load(.acquire);
    }

    /// Whether the model is parked at a `hold`.
    pub fn isHeld(self: *const Model) bool {
        return self.held.load(.acquire);
    }

    /// Let a held model go on. It is not held from here on, so a test can wait
    /// for its next park.
    pub fn release(self: *Model) void {
        self.held.store(false, .release);
        self.released.store(true, .release);
    }

    /// Collect the finished turn's thread; answers what went wrong on it.
    pub fn join(self: *Model) !void {
        const thread = self.thread orelse return;
        thread.join();
        self.thread = null;
        self.turn_index += 1;
        self.step_index = 0;
        if (self.failure) |err| return err;
    }

    /// A failed test: stop at the next action and collect the thread. The
    /// caller unblocks anything the thread may be waiting on first (the
    /// approve bridge, the mailbox).
    pub fn abandon(self: *Model) void {
        self.abort.store(true, .release);
        self.released.store(true, .release);
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }

    /// **Lines the CLI prints while the model waits on a call** — `count`
    /// finished tool cards (`get_state`, its `tool_use` and `tool_result`),
    /// written as the next numbered file. Call it only while the model's thread
    /// is blocked inside an engine call (an `ask_person` waiting on its card):
    /// the step counter is the thread's, and it is not touching it then. A test
    /// uses it to put cards into the transcript at a moment of its choosing —
    /// the moment between a click's aim and its press.
    pub fn interject(self: *Model, count: usize) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var lines: std.ArrayList([]const u8) = .empty;
        for (0..count) |_| {
            self.tool_counter += 1;
            const id = try std.fmt.allocPrint(arena, "toolu_{d:0>3}", .{self.tool_counter});
            try lines.append(arena, try toolUseLine(arena, id, tool_prefix ++ "get_state", "{}"));
            try lines.append(arena, try toolResultLine(arena, id, "{\"frame\":0}", false));
        }
        try self.emit(lines.items);
    }

    /// What the calls with `keep_reply` answered, in order, each ending in a
    /// newline.
    pub fn keptReplies(self: *const Model) []const u8 {
        return self.kept[0..self.kept_len];
    }

    /// The id the model learned for `name`, if it did.
    pub fn idOf(self: *const Model, name: []const u8) ?u32 {
        for (self.ids[0..self.id_count]) |*entry| {
            if (std.mem.eql(u8, entry.name[0..entry.name_len], name)) return entry.id;
        }
        return null;
    }

    fn run(self: *Model, turn: *const Turn) void {
        defer self.running.store(false, .release);
        self.play(turn) catch |err| {
            self.failure = err;
            std.debug.print("gate 16 model: turn {d} failed: {s}\n", .{ self.turn_index + 1, @errorName(err) });
            // Always end the turn, so the editor is not left waiting on it.
            if (!self.turn_ended) self.emitResult(turn, false) catch {};
        };
    }

    /// The folder `WorktreeCreate` answered for the `index`th subagent of the
    /// last `subagents` action.
    pub fn worktreeOf(self: *const Model, index: usize) []const u8 {
        return self.worktrees[index][0..self.worktree_lens[index]];
    }

    /// What the `PreToolUse` hook made of every subagent call, one
    /// arguments object per line.
    pub fn stampedCalls(self: *const Model) []const u8 {
        return self.stamped[0..self.stamped_len];
    }

    // ─── Background subagents (Claude Code's `lane` type) ───────────────────

    /// **The main turn launches every subagent and ends**, then each one
    /// works and reports back in a turn of its own, as Claude Code does:
    ///
    ///   1. per subagent: the `Agent` call, its `PreToolUse`, `WorktreeCreate`
    ///      (its folder), its `task_started`, and the call's `async_launched`
    ///      answer; a denied call, or a `WorktreeCreate` that did not answer
    ///      200, fails the call as Claude Code 2.1.337 does (its error as the
    ///      `tool_result`, `PostToolUseFailure` for a failed copy), and that
    ///      subagent never runs;
    ///   2. the main reply and its `result`, with `subagent_stats` saying
    ///      they all still work;
    ///   3. per subagent: its calls (each one's input from `PreToolUse`, then
    ///      the call over MCP), its words, `SubagentStop`, its
    ///      `task_notification`, and the turn that starts (`system/init`, a
    ///      reply, a `result` whose `origin` is the notification).
    ///
    /// Every line but the last `result` carries `"zigame_stand_in_more":true`
    /// on its result, so the stand-in keeps printing (`writeStandIn`).
    fn playSubagents(self: *Model, turn: *const Turn, subagents: []const Subagent) !void {
        if (subagents.len > self.worktrees.len) return error.TooManySubagents;
        if (self.hooks_url.len == 0) return error.NoLaneHooks;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // A subagent whose `Agent` call failed never runs (the 2026-12-10 probe).
        var launched: [4]bool = @splat(false);
        var spawned: usize = 0;
        for (subagents, 0..) |subagent, index| {
            launched[index] = try self.launch(arena, subagent, index, true);
            spawned += @intFromBool(launched[index]);
        }
        var total = turn.total_cost_usd;
        try self.emit(&.{
            try assistantText(arena, turn.reply),
            try resultLine(arena, turn.reply, total, turn.duration_ms, spawned, 0, null),
        });
        self.turn_ended = true;

        var completed: usize = 0;
        for (subagents, 0..) |subagent, index| {
            if (self.abort.load(.acquire)) return error.Aborted;
            if (!launched[index]) continue;
            completed += 1;
            const agent_call = try agentCallId(arena, subagent);
            try self.work(arena, subagent, agent_call, self.worktreeOf(index));
            total += 0.01;
            const reply = try std.fmt.allocPrint(arena, "The lane for \"{s}\" finished: {s}", .{ subagent.description, subagent.words });
            try self.emit(&.{
                try std.fmt.allocPrint(arena, "{{\"type\":\"system\",\"subtype\":\"task_notification\",\"task_id\":\"{s}\",\"tool_use_id\":\"{s}\",\"status\":\"completed\",\"summary\":{f},\"session_id\":\"" ++ session_id ++ "\"}}", .{ subagent.agent_id, agent_call, ascii(subagent.words) }),
                init_line,
                try assistantText(arena, reply),
                try resultLine(arena, reply, total, 1000, spawned, completed, "task-notification"),
            });
        }
    }

    /// **A `lane` subagent the turn waits for**, as Claude Code runs one with
    /// `run_in_background` false: it starts (`launch`), works and stops while
    /// the main turn is still open — a plan turn's gate still closed — and
    /// its words are the `Agent` call's answer; then the turn goes on.
    fn playLane(self: *Model, subagent: Subagent) !void {
        if (self.hooks_url.len == 0) return error.NoLaneHooks;
        const slot = self.lanes_played;
        if (slot >= self.worktrees.len) return error.TooManySubagents;
        self.lanes_played += 1;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        if (!try self.launch(arena, subagent, slot, false)) return;
        const agent_call = try agentCallId(arena, subagent);
        try self.work(arena, subagent, agent_call, self.worktreeOf(slot));
        try self.emit(&.{try toolResultLine(arena, agent_call, subagent.words, false)});
    }

    /// **Claude Code starts one `lane` subagent**: the `Agent` call, its
    /// `PreToolUse`, `WorktreeCreate` (its folder, kept in `worktrees[slot]`)
    /// and its `task_started`; a background one's call answers
    /// `async_launched` at once. A denied call, or a `WorktreeCreate` that did
    /// not answer 200, fails the call as Claude Code 2.1.337 does (its error as
    /// the `tool_result`, `PostToolUseFailure` for a failed copy): false, and
    /// that subagent never runs.
    fn launch(self: *Model, arena: Allocator, subagent: Subagent, slot: usize, background: bool) !bool {
        self.worktree_lens[slot] = 0;
        const agent_call = try agentCallId(arena, subagent);
        const input = try std.fmt.allocPrint(arena, "{{\"description\":{f},\"subagent_type\":\"lane\",\"prompt\":{f},\"run_in_background\":{}}}", .{ ascii(subagent.description), ascii(subagent.description), background });
        try self.emit(&.{try toolUseLine(arena, agent_call, "Agent", input)});
        // `PreToolUse` on the `Agent` call itself: the task, before its copy.
        const pre = try self.hook(arena, "PreToolUse", try std.fmt.allocPrint(arena, "{{\"session_id\":\"" ++ session_id ++ "\",\"cwd\":{f},\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"Agent\",\"tool_input\":{s},\"tool_use_id\":\"{s}\"}}", .{ ascii(self.project_root), input, agent_call }));
        if (try hookValue(arena, pre, "permissionDecision")) |decision| if (decision == .string and std.mem.eql(u8, decision.string, "deny")) {
            const reason = try hookValue(arena, pre, "permissionDecisionReason");
            try self.emit(&.{try toolResultLine(arena, agent_call, if (reason != null and reason.? == .string) reason.?.string else "denied", true)});
            return false;
        };
        const created = try self.hookReply(arena, "WorktreeCreate", try std.fmt.allocPrint(arena, "{{\"session_id\":\"" ++ session_id ++ "\",\"cwd\":{f},\"hook_event_name\":\"WorktreeCreate\",\"name\":\"agent-{s}\"}}", .{ ascii(self.project_root), subagent.agent_id }));
        if (created.status != .ok) {
            // Claude Code 2.1.337 fails the call with this text, the
            // answer's body unread, and says so to `PostToolUseFailure`.
            const url = try std.fmt.allocPrint(arena, "{s}WorktreeCreate", .{self.hooks_url});
            const failed = try std.fmt.allocPrint(arena, "WorktreeCreate hook failed: {s}: HTTP {d} from {s}", .{ url, @backingInt(created.status), url });
            _ = try self.hook(arena, "PostToolUseFailure", try std.fmt.allocPrint(arena, "{{\"session_id\":\"" ++ session_id ++ "\",\"cwd\":{f},\"hook_event_name\":\"PostToolUseFailure\",\"tool_name\":\"Agent\",\"tool_input\":{s},\"tool_use_id\":\"{s}\",\"error\":{f},\"is_interrupt\":false}}", .{ ascii(self.project_root), input, agent_call, ascii(failed) }));
            try self.emit(&.{try toolResultLine(arena, agent_call, failed, true)});
            return false;
        }
        const folder = try hookField(arena, created.value, "worktreePath");
        if (folder.len > self.worktrees[slot].len) return error.NameTooLong;
        @memcpy(self.worktrees[slot][0..folder.len], folder);
        self.worktree_lens[slot] = folder.len;
        const started = try std.fmt.allocPrint(arena, "{{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"{s}\",\"tool_use_id\":\"{s}\",\"description\":{f},\"subagent_type\":\"lane\",\"is_backgrounded\":{},\"session_id\":\"" ++ session_id ++ "\"}}", .{ subagent.agent_id, agent_call, ascii(subagent.description), background });
        if (!background) {
            try self.emit(&.{started});
            return true;
        }
        try self.emit(&.{
            started,
            try std.fmt.allocPrint(arena, "{{\"type\":\"user\",\"message\":{{\"role\":\"user\",\"content\":[{{\"tool_use_id\":\"{s}\",\"type\":\"tool_result\",\"content\":[{{\"type\":\"text\",\"text\":\"Async agent launched successfully.\"}}]}}]}},\"parent_tool_use_id\":null,\"session_id\":\"" ++ session_id ++ "\",\"tool_use_result\":{{\"isAsync\":true,\"status\":\"async_launched\",\"agentId\":\"{s}\"}}}}", .{ agent_call, subagent.agent_id }),
        });
        return true;
    }

    /// **A subagent's work in its folder**: its zigame calls, its own
    /// `Write`s, its words and `SubagentStop`.
    fn work(self: *Model, arena: Allocator, subagent: Subagent, agent_call: []const u8, folder: []const u8) !void {
        for (subagent.tools) |tool| try self.callSubagentTool(arena, subagent, agent_call, folder, tool);
        for (subagent.writes) |write| try self.subagentWrite(arena, subagent, agent_call, folder, write);
        try self.emit(&.{try std.fmt.allocPrint(arena, "{{\"type\":\"assistant\",\"message\":{{\"role\":\"assistant\",\"content\":[{{\"type\":\"text\",\"text\":{f}}}]}},\"parent_tool_use_id\":\"{s}\",\"session_id\":\"" ++ session_id ++ "\"}}", .{ ascii(subagent.words), agent_call })});
        _ = try self.hook(arena, "SubagentStop", try std.fmt.allocPrint(arena, "{{\"session_id\":\"" ++ session_id ++ "\",\"hook_event_name\":\"SubagentStop\",\"agent_id\":\"{s}\",\"agent_type\":\"lane\",\"cwd\":{f},\"last_assistant_message\":{f}}}", .{ subagent.agent_id, ascii(folder), ascii(subagent.words) }));
    }

    /// One own `Write` of a subagent, as Claude Code runs it in its folder:
    /// the `tool_use`, the `PreToolUse` hook (its `agent_id`, the folder as
    /// `cwd`), then as any `Write` (`finishWrite`). Its lines are under its
    /// `Agent` call.
    fn subagentWrite(self: *Model, arena: Allocator, subagent: Subagent, agent_call: []const u8, folder: []const u8, write: Write) !void {
        self.tool_counter += 1;
        const id = try std.fmt.allocPrint(arena, "toolu_{s}_{d:0>3}", .{ subagent.agent_id, self.tool_counter });
        const absolute = try std.fs.path.resolve(arena, &.{ folder, write.path });
        const input = try std.fmt.allocPrint(arena, "{{\"file_path\":{f},\"content\":{f}}}", .{ ascii(absolute), ascii(write.content) });
        try self.emit(&.{try toolUseLineUnder(arena, id, "Write", input, agent_call)});
        const answered = try self.hook(arena, "PreToolUse", try std.fmt.allocPrint(arena, "{{\"session_id\":\"" ++ session_id ++ "\",\"hook_event_name\":\"PreToolUse\",\"agent_id\":\"{s}\",\"agent_type\":\"lane\",\"cwd\":{f},\"tool_name\":\"Write\",\"tool_input\":{s},\"tool_use_id\":\"{s}\"}}", .{ subagent.agent_id, ascii(folder), input, id }));
        try self.finishWrite(arena, id, agent_call, absolute, input, write, answered);
    }

    /// **The rest of a `Write`**: a hook's deny refuses it; one that asks
    /// goes through `approve` (the card, or the bridge's own answer); then the
    /// file is written. A refused one writes nothing and answers an error.
    fn finishWrite(self: *Model, arena: Allocator, id: []const u8, parent: ?[]const u8, absolute: []const u8, input: []const u8, write: Write, hooked: std.json.Value) !void {
        if (try hookValue(arena, hooked, "permissionDecision")) |decision| if (decision == .string and std.mem.eql(u8, decision.string, "deny")) {
            const reason = try hookValue(arena, hooked, "permissionDecisionReason");
            self.writes_refused += 1;
            try self.emit(&.{try toolResultLineUnder(arena, id, if (reason != null and reason.? == .string) reason.?.string else "denied", true, parent)});
            return;
        };
        if (write.ask) {
            self.approvals_asked += 1;
            const request = try std.fmt.allocPrint(arena, "{{\"tool_name\":\"Write\",\"input\":{s},\"tool_use_id\":\"{s}\"}}", .{ input, id });
            const verdict = try self.post(arena, "approve", request);
            if (std.mem.indexOf(u8, verdict.text, "\"behavior\":\"allow\"") == null) {
                self.writes_refused += 1;
                try self.emit(&.{try toolResultLineUnder(arena, id, verdict.text, true, parent)});
                return;
            }
            self.approvals_allowed += 1;
        }
        if (write.park_before_file) try self.park();
        if (std.fs.path.dirname(absolute)) |folder| try Dir.cwd().createDirPath(self.io, folder);
        try Dir.cwd().writeFile(self.io, .{ .sub_path = absolute, .data = write.content });
        if (write.park_before_answer) try self.park();
        const said = try std.fmt.allocPrint(arena, "File created successfully at: {s}", .{absolute});
        try self.emit(&.{try toolResultLineUnder(arena, id, said, false, parent)});
    }

    fn agentCallId(arena: Allocator, subagent: Subagent) ![]u8 {
        return std.fmt.allocPrint(arena, "toolu_agent_{s}", .{subagent.agent_id});
    }

    /// One zigame call of a subagent: its `tool_use`, the `PreToolUse` hook
    /// (whose `updatedInput` is what goes out), the call over MCP, and the
    /// `tool_result`, both lines under its `Agent` call.
    fn callSubagentTool(self: *Model, arena: Allocator, subagent: Subagent, agent_call: []const u8, folder: []const u8, tool: Tool) !void {
        self.tool_counter += 1;
        const id = try std.fmt.allocPrint(arena, "toolu_{s}_{d:0>3}", .{ subagent.agent_id, self.tool_counter });
        const full_name = try std.fmt.allocPrint(arena, tool_prefix ++ "{s}", .{tool.name});
        try self.emit(&.{try std.fmt.allocPrint(arena, "{{\"type\":\"assistant\",\"message\":{{\"role\":\"assistant\",\"content\":[{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\",\"input\":{s}}}]}},\"parent_tool_use_id\":\"{s}\",\"session_id\":\"" ++ session_id ++ "\"}}", .{ id, full_name, tool.arguments, agent_call })});
        const answered = try self.hook(arena, "PreToolUse", try std.fmt.allocPrint(arena, "{{\"session_id\":\"" ++ session_id ++ "\",\"hook_event_name\":\"PreToolUse\",\"agent_id\":\"{s}\",\"agent_type\":\"lane\",\"cwd\":{f},\"tool_name\":\"{s}\",\"tool_input\":{s},\"tool_use_id\":\"{s}\"}}", .{ subagent.agent_id, ascii(folder), full_name, tool.arguments, id }));
        // Claude Code runs the hook's `updatedInput` in place of the model's.
        const arguments = if (try hookValue(arena, answered, "updatedInput")) |updated|
            try std.json.Stringify.valueAlloc(arena, updated, .{})
        else
            tool.arguments;
        if (self.stamped_len + arguments.len + 1 <= self.stamped.len) {
            @memcpy(self.stamped[self.stamped_len..][0..arguments.len], arguments);
            self.stamped[self.stamped_len + arguments.len] = '\n';
            self.stamped_len += arguments.len + 1;
        }
        if (tool.ask) {
            // The permission prompt, as the main agent's: it waits for the card.
            self.approvals_asked += 1;
            const request = try std.fmt.allocPrint(arena, "{{\"tool_name\":\"{s}\",\"input\":{s},\"tool_use_id\":\"{s}\"}}", .{ full_name, arguments, id });
            const verdict = try self.post(arena, "approve", request);
            if (std.mem.indexOf(u8, verdict.text, "\"behavior\":\"allow\"") == null) {
                try self.emit(&.{try std.fmt.allocPrint(arena, "{{\"type\":\"user\",\"message\":{{\"role\":\"user\",\"content\":[{{\"type\":\"tool_result\",\"tool_use_id\":\"{s}\",\"content\":\"The user denied this tool.\",\"is_error\":true}}]}},\"parent_tool_use_id\":\"{s}\",\"session_id\":\"" ++ session_id ++ "\"}}", .{ id, agent_call })});
                return;
            }
            self.approvals_allowed += 1;
        }
        const reply = try self.post(arena, tool.name, arguments);
        if (reply.is_error) {
            self.tool_errors += 1;
            std.debug.print("gate 16 model: lane {s}'s {s} answered an error: {s}\n", .{ subagent.agent_id, tool.name, reply.text });
        }
        try self.emit(&.{try std.fmt.allocPrint(arena, "{{\"type\":\"user\",\"message\":{{\"role\":\"user\",\"content\":[{{\"type\":\"tool_result\",\"tool_use_id\":\"{s}\",\"content\":{f},\"is_error\":{}}}]}},\"parent_tool_use_id\":\"{s}\",\"session_id\":\"" ++ session_id ++ "\"}}", .{ id, ascii(reply.text), reply.is_error, agent_call })});
    }

    /// A `result` line with the session's subagent counts; one that leaves
    /// subagents working tells the stand-in to keep printing.
    fn resultLine(arena: Allocator, reply: []const u8, total: f64, duration_ms: u64, spawned: usize, completed: usize, origin: ?[]const u8) ![]u8 {
        return std.fmt.allocPrint(arena, "{{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":{f},\"num_turns\":1,\"total_cost_usd\":{d},\"duration_ms\":{d},\"session_id\":\"" ++ session_id ++ "\",\"origin\":{s},\"subagent_stats\":{{\"spawned\":{d},\"completed\":{d},\"failed\":0}}{s}}}", .{
            ascii(reply),
            total,
            duration_ms,
            if (origin) |kind| try std.fmt.allocPrint(arena, "{{\"kind\":\"{s}\"}}", .{kind}) else "null",
            spawned,
            completed,
            if (completed < spawned) "," ++ more_marker else "",
        });
    }

    /// One hook, as Claude Code posts an HTTP hook: the event's body, the
    /// token header its settings name, and the editor's JSON answer.
    fn hook(self: *Model, arena: Allocator, event: []const u8, body: []const u8) !std.json.Value {
        const answered = try self.hookReply(arena, event, body);
        if (answered.status != .ok) return error.HookFailed;
        return answered.value;
    }

    /// `hook`, whatever its status: a failed one's value is null.
    fn hookReply(self: *Model, arena: Allocator, event: []const u8, body: []const u8) !struct { status: std.http.Status, value: std.json.Value } {
        const url = try std.fmt.allocPrint(arena, "{s}{s}", .{ self.hooks_url, event });
        var client: std.http.Client = .{ .allocator = arena, .io = self.io };
        defer client.deinit();
        var response: std.Io.Writer.Allocating = .init(arena);
        const fetched = try client.fetch(.{
            .location = .{ .url = url },
            .method = .POST,
            .payload = body,
            .keep_alive = false,
            .headers = .{ .content_type = .{ .override = "application/json" } },
            .extra_headers = &.{.{ .name = hooks_token_header, .value = self.hooks_token }},
            .response_writer = &response.writer,
        });
        if (fetched.status != .ok) {
            std.debug.print("gate 16 model: hook {s} answered {d}: {s}\n", .{ event, @backingInt(fetched.status), response.written() });
            return .{ .status = fetched.status, .value = .null };
        }
        return .{ .status = .ok, .value = try std.json.parseFromSliceLeaky(std.json.Value, arena, response.written(), .{}) };
    }

    fn hookValue(arena: Allocator, answer: std.json.Value, name: []const u8) !?std.json.Value {
        _ = arena;
        if (answer != .object) return null;
        const output = answer.object.get("hookSpecificOutput") orelse return null;
        if (output != .object) return null;
        return output.object.get(name);
    }

    fn hookField(arena: Allocator, answer: std.json.Value, name: []const u8) ![]const u8 {
        const value = try hookValue(arena, answer, name) orelse return error.HookAnsweredNothing;
        if (value != .string) return error.HookAnsweredNothing;
        return value.string;
    }

    fn play(self: *Model, turn: *const Turn) !void {
        self.turn_ended = false;
        self.lanes_played = 0;
        for (turn.actions) |action| {
            if (self.abort.load(.acquire)) return error.Aborted;
            switch (action) {
                .tool => |tool| try self.callEngineTool(tool),
                .write => |write| try self.writeFile(write),
                .plan => |plan| try self.exitPlanMode(plan),
                .lane => |subagent| try self.playLane(subagent),
                .subagents => |subagents| {
                    try self.playSubagents(turn, subagents);
                    return;
                },
                .hold => try self.park(),
            }
        }
        try self.emitResult(turn, true);
    }

    // ─── What the stand-in prints ───────────────────────────────────────────

    /// Park until `release` (each park takes one), or stop when abandoned.
    fn park(self: *Model) !void {
        self.held.store(true, .release);
        while (!self.released.swap(false, .acq_rel)) try std.Io.sleep(self.io, .fromMilliseconds(2), .awake);
        self.held.store(false, .release);
        if (self.abort.load(.acquire)) return error.Aborted;
    }

    /// Write one batch of stdout lines as the next numbered file, atomically
    /// (written beside it, then renamed), so the stand-in never reads half.
    fn emit(self: *Model, lines: []const []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var text: std.Io.Writer.Allocating = .init(arena);
        for (lines) |line| {
            try text.writer.writeAll(line);
            try text.writer.writeByte('\n');
        }
        const name = try std.fmt.allocPrint(arena, "t{d}-{d}.jsonl", .{ self.turn_index, self.step_index });
        const temp = try std.fmt.allocPrint(arena, "t{d}-{d}.part", .{ self.turn_index, self.step_index });
        var dir = try Dir.cwd().openDir(self.io, self.dir_path, .{});
        defer dir.close(self.io);
        try dir.writeFile(self.io, .{ .sub_path = temp, .data = text.written() });
        try dir.rename(temp, dir, name, self.io);
        self.step_index += 1;
    }

    fn emitResult(self: *Model, turn: *const Turn, ok: bool) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const assistant = try assistantText(arena, turn.reply);
        const result = try std.fmt.allocPrint(arena, "{{\"type\":\"result\",\"subtype\":\"{s}\",\"is_error\":{},\"result\":{f},\"num_turns\":{d},\"total_cost_usd\":{d},\"duration_ms\":{d},\"session_id\":\"" ++ session_id ++ "\"}}", .{
            if (ok) "success" else "error_during_execution",
            !ok,
            ascii(turn.reply),
            turn.actions.len + 1,
            turn.total_cost_usd,
            turn.duration_ms,
        });
        try self.emit(&.{ assistant, result });
    }

    fn assistantText(arena: Allocator, text: []const u8) ![]u8 {
        return std.fmt.allocPrint(arena, "{{\"type\":\"assistant\",\"message\":{{\"role\":\"assistant\",\"content\":[{{\"type\":\"text\",\"text\":{f}}}]}},\"parent_tool_use_id\":null,\"session_id\":\"" ++ session_id ++ "\"}}", .{ascii(text)});
    }

    fn toolUseLine(arena: Allocator, id: []const u8, name: []const u8, input_json: []const u8) ![]u8 {
        return std.fmt.allocPrint(arena, "{{\"type\":\"assistant\",\"message\":{{\"role\":\"assistant\",\"content\":[{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\",\"input\":{s}}}]}},\"parent_tool_use_id\":null,\"session_id\":\"" ++ session_id ++ "\"}}", .{ id, name, input_json });
    }

    fn toolResultLine(arena: Allocator, id: []const u8, content: []const u8, is_error: bool) ![]u8 {
        return toolResultLineUnder(arena, id, content, is_error, null);
    }

    /// A `tool_use` line of a subagent's, under its `Agent` call `parent`.
    fn toolUseLineUnder(arena: Allocator, id: []const u8, name: []const u8, input_json: []const u8, parent: []const u8) ![]u8 {
        return std.fmt.allocPrint(arena, "{{\"type\":\"assistant\",\"message\":{{\"role\":\"assistant\",\"content\":[{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\",\"input\":{s}}}]}},\"parent_tool_use_id\":\"{s}\",\"session_id\":\"" ++ session_id ++ "\"}}", .{ id, name, input_json, parent });
    }

    /// A `tool_result` line: the main agent's (`parent` null) or a
    /// subagent's, under its `Agent` call.
    fn toolResultLineUnder(arena: Allocator, id: []const u8, content: []const u8, is_error: bool, parent: ?[]const u8) ![]u8 {
        const under = if (parent) |call| try std.fmt.allocPrint(arena, "\"{s}\"", .{call}) else "null";
        return std.fmt.allocPrint(arena, "{{\"type\":\"user\",\"message\":{{\"role\":\"user\",\"content\":[{{\"type\":\"tool_result\",\"tool_use_id\":\"{s}\",\"content\":{f},\"is_error\":{}}}]}},\"parent_tool_use_id\":{s},\"session_id\":\"" ++ session_id ++ "\"}}", .{ id, ascii(content), is_error, under });
    }

    // ─── The turn's actions ─────────────────────────────────────────────────

    /// One engine tool, as Claude runs it: the `tool_use` line, the approval
    /// when it is outside the allowlist, the call over MCP, the `tool_result`.
    fn callEngineTool(self: *Model, tool: Tool) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        self.tool_counter += 1;
        const id = try std.fmt.allocPrint(arena, "toolu_{d:0>3}", .{self.tool_counter});
        const arguments = try self.substitute(arena, tool.arguments);
        const full_name = try std.fmt.allocPrint(arena, tool_prefix ++ "{s}", .{tool.name});
        try self.emit(&.{try toolUseLine(arena, id, full_name, arguments)});

        if (tool.ask) {
            self.approvals_asked += 1;
            // Claude's permission prompt: the `approve` tool with the tool's
            // own name and input. The call blocks until the card is answered.
            const request = try std.fmt.allocPrint(arena, "{{\"tool_name\":\"{s}\",\"input\":{s},\"tool_use_id\":\"{s}\"}}", .{ full_name, arguments, id });
            const verdict_reply = try self.post(arena, "approve", request);
            const allowed = std.mem.indexOf(u8, verdict_reply.text, "\"behavior\":\"allow\"") != null;
            if (!allowed) {
                try self.emit(&.{try toolResultLine(arena, id, "The user denied this tool.", true)});
                return;
            }
            self.approvals_allowed += 1;
        }

        const reply = try self.post(arena, tool.name, arguments);
        if (reply.is_error) {
            self.tool_errors += 1;
            const length = @min(reply.text.len, self.last_tool_error.len - 1);
            @memcpy(self.last_tool_error[0..length], reply.text[0..length]);
            self.last_tool_error[length] = 0;
            std.debug.print("gate 16 model: {s} answered an error: {s}\n", .{ tool.name, reply.text });
        }
        if (std.mem.eql(u8, tool.name, "spawn") and !reply.is_error) self.learnSpawn(arena, reply.text);
        if (tool.keep_reply) self.keep(reply.text);
        try self.emit(&.{try toolResultLine(arena, id, reply.text, reply.is_error)});
    }

    fn keep(self: *Model, text: []const u8) void {
        const room = self.kept.len - self.kept_len;
        if (text.len + 1 > room) return;
        @memcpy(self.kept[self.kept_len..][0..text.len], text);
        self.kept[self.kept_len + text.len] = '\n';
        self.kept_len += text.len + 1;
    }

    /// Claude's `ExitPlanMode`, as the CLI runs it in plan mode: the
    /// `tool_use` line, the permission prompt through `approve` (the editor's
    /// plan card), and the `tool_result`. A rejected plan ends the turn.
    fn exitPlanMode(self: *Model, plan: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        self.tool_counter += 1;
        const id = try std.fmt.allocPrint(arena, "toolu_{d:0>3}", .{self.tool_counter});
        const input = try std.fmt.allocPrint(arena, "{{\"plan\":{f}}}", .{ascii(plan)});
        try self.emit(&.{try toolUseLine(arena, id, "ExitPlanMode", input)});
        const request = try std.fmt.allocPrint(arena, "{{\"tool_name\":\"ExitPlanMode\",\"input\":{s},\"tool_use_id\":\"{s}\"}}", .{ input, id });
        const verdict = try self.post(arena, "approve", request);
        if (std.mem.indexOf(u8, verdict.text, "\"behavior\":\"allow\"") == null) {
            try self.emit(&.{try toolResultLine(arena, id, "The user doesn't want to proceed with this plan.", true)});
            return error.PlanRejected;
        }
        self.plans_approved += 1;
        try self.emit(&.{try toolResultLine(arena, id, "User has approved your plan. You can now start coding.", false)});
    }

    /// Claude's Write tool: the file lands in the project. With lanes, its
    /// `PreToolUse` posts to the editor first, as Claude Code's does (no
    /// `agent_id`: the main agent's); `ask` sends it through `approve`.
    fn writeFile(self: *Model, write: Write) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        self.tool_counter += 1;
        const id = try std.fmt.allocPrint(arena, "toolu_{d:0>3}", .{self.tool_counter});
        const absolute = try std.fs.path.join(arena, &.{ self.project_root, write.path });
        const input = try std.fmt.allocPrint(arena, "{{\"file_path\":{f},\"content\":{f}}}", .{ ascii(absolute), ascii(write.content) });
        try self.emit(&.{try toolUseLine(arena, id, "Write", input)});
        const hooked: std.json.Value = if (self.hooks_url.len == 0) .null else try self.hook(arena, "PreToolUse", try std.fmt.allocPrint(arena, "{{\"session_id\":\"" ++ session_id ++ "\",\"cwd\":{f},\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"Write\",\"tool_input\":{s},\"tool_use_id\":\"{s}\"}}", .{ ascii(self.project_root), input, id }));
        try self.finishWrite(arena, id, null, absolute, input, write, hooked);
    }

    /// Replace every `"$Name"` with the id learned for `Name`.
    fn substitute(self: *const Model, arena: Allocator, arguments: []const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        var rest = arguments;
        while (std.mem.indexOf(u8, rest, "\"$")) |at| {
            try out.writer.writeAll(rest[0..at]);
            const tail = rest[at + 2 ..];
            const end = std.mem.indexOfScalar(u8, tail, '"') orelse return error.BadPlaceholder;
            const name = tail[0..end];
            const id = self.idOf(name) orelse {
                std.debug.print("gate 16 model: no id learned for \"{s}\"\n", .{name});
                return error.UnknownEntity;
            };
            try out.writer.print("{d}", .{id});
            rest = tail[end + 1 ..];
        }
        try out.writer.writeAll(rest);
        return out.written();
    }

    fn learnSpawn(self: *Model, arena: Allocator, text: []const u8) void {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return;
        if (parsed != .object) return;
        const entity = parsed.object.get("entity") orelse return;
        const name = parsed.object.get("name") orelse return;
        if (entity != .integer or name != .string) return;
        if (self.id_count == self.ids.len or name.string.len > 32) return;
        var slot = &self.ids[self.id_count];
        @memcpy(slot.name[0..name.string.len], name.string);
        slot.name_len = name.string.len;
        slot.id = @intCast(entity.integer);
        self.id_count += 1;
    }

    const Reply = struct { text: []const u8, is_error: bool };

    /// One `tools/call` over HTTP to the editor's MCP server; the text blocks
    /// of its answer (an image block is summarised, as the CLI's card does).
    fn post(self: *Model, arena: Allocator, name: []const u8, arguments: []const u8) !Reply {
        const body = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ self.tool_counter, name, arguments });
        var client: std.http.Client = .{ .allocator = arena, .io = self.io };
        defer client.deinit();
        var response: std.Io.Writer.Allocating = .init(arena);
        const fetched = try client.fetch(.{
            .location = .{ .url = self.mcp_url },
            .method = .POST,
            .payload = body,
            .keep_alive = false,
            .headers = .{ .content_type = .{ .override = "application/json" } },
            .extra_headers = &.{.{ .name = "accept", .value = "application/json, text/event-stream" }},
            .response_writer = &response.writer,
        });
        if (fetched.status != .ok) return error.McpHttpFailed;
        const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, response.written(), .{});
        if (root != .object) return error.McpBadReply;
        if (root.object.get("error")) |problem| {
            const message = if (problem == .object) if (problem.object.get("message")) |text| if (text == .string) text.string else "" else "" else "";
            return .{ .text = try std.fmt.allocPrint(arena, "JSON-RPC error: {s}", .{message}), .is_error = true };
        }
        const result = root.object.get("result") orelse return error.McpBadReply;
        if (result != .object) return error.McpBadReply;
        const is_error = if (result.object.get("isError")) |flag| flag == .bool and flag.bool else false;
        var joined: std.Io.Writer.Allocating = .init(arena);
        if (result.object.get("content")) |content| if (content == .array) {
            for (content.array.items, 0..) |block, index| {
                if (block != .object) continue;
                if (index > 0) try joined.writer.writeByte('\n');
                const kind = if (block.object.get("type")) |value| if (value == .string) value.string else "" else "";
                if (std.mem.eql(u8, kind, "text")) {
                    if (block.object.get("text")) |value| if (value == .string) try joined.writer.writeAll(value.string);
                } else try joined.writer.print("[{s}]", .{kind});
            }
        };
        return .{ .text = joined.written(), .is_error = is_error };
    }
};

/// A JSON string with every non-ASCII byte escaped, so the stand-in prints
/// ASCII whatever its console's code page.
fn ascii(text: []const u8) std.json.Formatter([]const u8) {
    return std.json.fmt(text, .{ .escape_unicode = true });
}
