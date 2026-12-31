//! **Turbo mode as an editor's agent session holds it** (`turbo.zig` has the
//! rules): the policy, the run going now, its log file and what the chat has
//! not shown yet. Thread-safe: the approve bridge answers on the MCP listener
//! thread while the frame loop starts runs, counts turns and ends them.
//!
//! Turbo mode stays on until the person turns it off; **a run** starts with
//! the next message sent while it is on (`begin`) and ends at its first limit
//! or when the agent is done (`afterTurn`, `finish`). A prompt that arrives
//! between runs — a turn still finishing after its run ended — is refused.
const std = @import("std");
const turbo = @import("turbo.zig");
const log = @import("../util/log.zig").scoped(.turbo);

const Allocator = std.mem.Allocator;

/// What the chat is told about one answer.
pub const Note = struct {
    answer: turbo.Answer,
    /// The engine's name for the tool (`permissions.toolKey`).
    tool: []u8,
    /// The rule that gave the answer ("default: refused", "never: publish").
    rule: []u8,
};

/// What the chat's Turbo line shows.
pub const Status = struct {
    running: bool,
    started_ms: i64,
    ms_left: i64,
    cost_usd: f64,
    tokens: u64,
    turns: u32,
    allowed: u32,
    refused: u32,
    decided: u32,
    /// `turbo.Run.counted_both_ways`.
    counted_both_ways: bool = false,
    /// How the last run ended, while no other has started.
    last_end: ?turbo.End,
};

pub const Mode = struct {
    allocator: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    policy: turbo.Policy,
    project_root: []u8,
    /// The CLI's name, for the log ("claude", "codex").
    cli: []const u8,
    /// Whether the CLI reports money (`api.Capabilities.reports_cost`).
    reports_cost: bool,
    /// Where run logs go; null: nowhere (the chat says so).
    logs_dir: ?[]u8,
    /// Milliseconds since the epoch (a test's own clock).
    clock: *const fn (std.Io) i64 = realMs,

    running: bool = false,
    run: turbo.Run = .{ .started_ms = 0 },
    run_id_buffer: [96]u8 = undefined,
    run_id_len: usize = 0,
    log_path: ?[]u8 = null,
    /// A log line could not be written in this run (said once).
    log_failed: bool = false,
    last_end: ?turbo.End = null,
    notes: std.ArrayList(Note) = .empty,
    /// Tools already noted as allowed in this run: one chat line each.
    allowed_noted: std.ArrayList([]u8) = .empty,

    /// Take `policy` and `logs_dir` (owned). Nothing runs yet.
    pub fn create(allocator: Allocator, io: std.Io, policy: turbo.Policy, project_root: []const u8, cli: []const u8, reports_cost: bool, logs_dir: ?[]u8) Allocator.Error!*Mode {
        const self = try allocator.create(Mode);
        errdefer allocator.destroy(self);
        const root = try allocator.dupe(u8, project_root);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .policy = policy,
            .project_root = root,
            .cli = cli,
            .reports_cost = reports_cost,
            .logs_dir = logs_dir,
        };
        return self;
    }

    /// End a run still going (`turned_off`) and free everything.
    pub fn destroy(self: *Mode) void {
        _ = self.finish(.turned_off);
        self.policy.deinit();
        self.allocator.free(self.project_root);
        if (self.logs_dir) |dir| self.allocator.free(dir);
        if (self.log_path) |path| self.allocator.free(path);
        self.freeNotes();
        self.notes.deinit(self.allocator);
        self.clearAllowedNoted();
        self.allowed_noted.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// The person changed the CLI with Turbo mode on: what it spends is said the new one's
    /// way (both ways in a run already going), and the next run's log names it.
    pub fn setCli(self: *Mode, cli: []const u8, reports_cost: bool) void {
        self.lock();
        defer self.unlock();
        self.cli = cli;
        if (self.running and self.reports_cost != reports_cost) self.run.counted_both_ways = true;
        self.reports_cost = reports_cost;
    }

    fn freeNotes(self: *Mode) void {
        for (self.notes.items) |note| {
            self.allocator.free(note.tool);
            self.allocator.free(note.rule);
        }
        self.notes.clearRetainingCapacity();
    }

    fn clearAllowedNoted(self: *Mode) void {
        for (self.allowed_noted.items) |name| self.allocator.free(name);
        self.allowed_noted.clearRetainingCapacity();
    }

    fn lock(self: *Mode) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *Mode) void {
        self.mutex.unlock(self.io);
    }

    pub fn now(self: *const Mode) i64 {
        return self.clock(self.io);
    }

    /// The run's id ("" between runs).
    pub fn runId(self: *const Mode) []const u8 {
        return self.run_id_buffer[0..self.run_id_len];
    }

    /// Whether a run is going.
    pub fn isRunning(self: *Mode) bool {
        self.lock();
        defer self.unlock();
        return self.running;
    }

    /// **Start a run** (the first message sent while Turbo mode is on): its
    /// clock, its id and its log's first line. `notes` goes into that line
    /// ("skip every prompt is off for the run"). No-op while one is going.
    pub fn begin(self: *Mode, notes: []const u8) void {
        self.lock();
        defer self.unlock();
        if (self.running) return;
        const started = self.now();
        self.running = true;
        self.run = .{ .started_ms = started };
        self.last_end = null;
        self.log_failed = false;
        self.clearAllowedNoted();
        self.run_id_len = turbo.runId(&self.run_id_buffer, started, self.project_root).len;
        if (self.log_path) |path| self.allocator.free(path);
        self.log_path = null;
        if (self.logs_dir) |dir| self.log_path = self.freshLogPath(dir);
        const line = turbo.startLine(self.allocator, started, &self.policy, self.project_root, self.cli, notes) catch return;
        defer self.allocator.free(line);
        self.writeLine(line);
        log.info("Turbo run {s} started under the policy '{s}'", .{ self.runId(), self.policy.name });
    }

    /// The run's log, `<dir>/<run-id>.jsonl`: a run that starts in the same
    /// second as one already logged (a short run, a test) gets an id of its
    /// own, `-2`, `-3`…, so no two runs share a log.
    fn freshLogPath(self: *Mode, dir: []const u8) ?[]u8 {
        const base_len = self.run_id_len;
        var attempt: u32 = 1;
        while (attempt < 100) : (attempt += 1) {
            if (attempt > 1) {
                const suffix = std.fmt.bufPrint(self.run_id_buffer[base_len..], "-{d}", .{attempt}) catch return null;
                self.run_id_len = base_len + suffix.len;
            }
            const path = turbo.logPath(self.allocator, dir, self.runId()) catch return null;
            std.Io.Dir.cwd().access(self.io, path, .{}) catch return path;
            self.allocator.free(path);
        }
        return null;
    }

    /// **The bridge's answer to one prompt**, logged and counted. Between
    /// runs, every prompt is refused. Formatted strings go into `buffer`.
    /// `person_denies` is the reply when the person always denies the tool,
    /// which wins over the policy.
    pub fn answer(self: *Mode, tool_name: []const u8, input_json: []const u8, person_denies: ?[]const u8, buffer: []u8) turbo.Verdict {
        self.lock();
        defer self.unlock();
        const tool = toolKey(tool_name);
        const verdict: turbo.Verdict = if (person_denies) |message|
            .{ .answer = .refuse, .rule = "always denied by the person", .message = message }
        else if (self.running)
            turbo.decide(&self.policy, tool_name, input_json, buffer)
        else
            .{
                .answer = if (isQuestion(tool)) .decide else .refuse,
                .rule = "no run: refused",
                .message = if (isQuestion(tool)) turbo.decide_message else std.fmt.bufPrint(buffer, "No one is here to answer and this Turbo run has ended ({s}): nothing more runs. End your turn with a short summary of what you made.", .{if (self.last_end) |end| end.text() else "not started"}) catch "this Turbo run has ended",
            };
        switch (verdict.answer) {
            .allow, .approve_plan => self.run.allowed += 1,
            .refuse => self.run.refused += 1,
            .decide => self.run.decided += 1,
        }
        self.record(tool, input_json, verdict);
        return verdict;
    }

    fn record(self: *Mode, tool: []const u8, input_json: []const u8, verdict: turbo.Verdict) void {
        const args = turbo.argsSummary(self.allocator, input_json) catch return;
        defer self.allocator.free(args);
        const line = turbo.answerLine(self.allocator, self.now(), tool, args, verdict, self.run.cost_usd) catch return;
        defer self.allocator.free(line);
        self.writeLine(line);
        // The chat: every refusal and decision; an allowed tool once a run.
        if (verdict.answer == .allow) {
            for (self.allowed_noted.items) |name| {
                if (std.mem.eql(u8, name, tool)) return;
            }
            const copy = self.allocator.dupe(u8, tool) catch return;
            self.allowed_noted.append(self.allocator, copy) catch {
                self.allocator.free(copy);
                return;
            };
        }
        const tool_copy = self.allocator.dupe(u8, tool) catch return;
        const rule_copy = self.allocator.dupe(u8, verdict.rule) catch {
            self.allocator.free(tool_copy);
            return;
        };
        self.notes.append(self.allocator, .{ .answer = verdict.answer, .tool = tool_copy, .rule = rule_copy }) catch {
            self.allocator.free(tool_copy);
            self.allocator.free(rule_copy);
        };
    }

    fn writeLine(self: *Mode, line: []const u8) void {
        const path = self.log_path orelse return;
        turbo.appendLine(self.io, path, line) catch |err| {
            if (!self.log_failed) log.warn("the Turbo log {s} was not written ({s})", .{ path, @errorName(err) });
            self.log_failed = true;
        };
    }

    /// **A turn of the run ended**: count it and say what follows. An end
    /// writes the log's summary line. Null between runs.
    pub fn afterTurn(self: *Mode, turn: turbo.TurnEnd) ?turbo.Next {
        self.lock();
        defer self.unlock();
        if (!self.running) return null;
        const next = self.run.afterTurn(&self.policy, turn, self.now());
        switch (next) {
            .go_on, .wait => {},
            .end => |end| self.finishLocked(end),
        }
        return next;
    }

    /// **Tokens spent outside the main agent's turns** (its lanes' Codex
    /// sessions, `lanes/codex_lanes.zig`): counted toward the run's limit.
    pub fn addTokens(self: *Mode, tokens: u64) void {
        if (tokens == 0) return;
        self.lock();
        defer self.unlock();
        if (self.running) self.run.tokens +|= tokens;
    }

    /// A limit the run is past now (time, money, tokens), else null.
    pub fn overLimit(self: *Mode) ?turbo.End {
        self.lock();
        defer self.unlock();
        if (!self.running) return null;
        return self.run.overLimit(&self.policy, self.now());
    }

    /// **End the run now** with `end`: the log's summary line. Answers the
    /// run as it ended, or null when none was going.
    pub fn finish(self: *Mode, end: turbo.End) ?turbo.Run {
        self.lock();
        defer self.unlock();
        if (!self.running) return null;
        self.finishLocked(end);
        return self.run;
    }

    fn finishLocked(self: *Mode, end: turbo.End) void {
        self.running = false;
        self.last_end = end;
        const line = turbo.endLine(self.allocator, self.now(), &self.run, end) catch return;
        defer self.allocator.free(line);
        self.writeLine(line);
        log.info("Turbo run {s} ended: {s}", .{ self.runId(), end.text() });
    }

    /// The last run's figures (the one going, or the one that ended).
    pub fn lastRun(self: *Mode) turbo.Run {
        self.lock();
        defer self.unlock();
        return self.run;
    }

    /// What the chat's Turbo line shows.
    pub fn status(self: *Mode) Status {
        self.lock();
        defer self.unlock();
        return .{
            .running = self.running,
            .started_ms = self.run.started_ms,
            .ms_left = if (self.running) self.run.msLeft(&self.policy, self.now()) else 0,
            .cost_usd = self.run.cost_usd,
            .tokens = self.run.tokens,
            .turns = self.run.turns,
            .allowed = self.run.allowed,
            .refused = self.run.refused,
            .decided = self.run.decided,
            .counted_both_ways = self.run.counted_both_ways,
            .last_end = self.last_end,
        };
    }

    /// Whether a log line failed in this run.
    pub fn logFailed(self: *Mode) bool {
        self.lock();
        defer self.unlock();
        return self.log_failed;
    }

    /// The answers the chat has not shown yet, oldest first (`allocator`'s;
    /// free with `freeNotes`).
    pub fn takeNotes(self: *Mode, allocator: Allocator) Allocator.Error![]Note {
        self.lock();
        defer self.unlock();
        const out = try allocator.alloc(Note, self.notes.items.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |note| {
                allocator.free(note.tool);
                allocator.free(note.rule);
            }
            allocator.free(out);
        }
        for (self.notes.items) |note| {
            const tool = try allocator.dupe(u8, note.tool);
            errdefer allocator.free(tool);
            out[filled] = .{ .answer = note.answer, .tool = tool, .rule = try allocator.dupe(u8, note.rule) };
            filled += 1;
        }
        self.freeNotes();
        return out;
    }
};

pub fn freeNotes(allocator: Allocator, notes: []Note) void {
    for (notes) |note| {
        allocator.free(note.tool);
        allocator.free(note.rule);
    }
    allocator.free(notes);
}

fn realMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toMilliseconds();
}

fn toolKey(tool_name: []const u8) []const u8 {
    return @import("../project/permissions.zig").toolKey(tool_name);
}

fn isQuestion(tool: []const u8) bool {
    const ask_ops = @import("../ops/ask_ops.zig");
    return std.mem.eql(u8, tool, ask_ops.card_tool_name) or std.mem.eql(u8, tool, ask_ops.tool_name);
}

test {
    _ = @import("turbo_run_tests.zig");
}
