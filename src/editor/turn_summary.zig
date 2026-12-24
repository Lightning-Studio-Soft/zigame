//! **What a turn cost, and what to do next** — the chat's two answers at the
//! end of every agent turn (faster turns"). Pure: the chat
//! pane collects `TurnFacts` from the events it folds and draws what this file
//! says, so every wording and every rule is a test rather than a screenshot.
//!
//! **Nothing here costs a turn.** The next steps are derived from the turn
//! that just ended — the files it changed, the tools it ran, the errors it met
//! — never from another call to the agent. Each one is either a free `ops`
//! door the pane runs at once (Play, a screenshot, the play tests, Undo,
//! check) or text put in the composer for the person to send (Fix the error):
//! a chip never sends a paid turn on its own.
const std = @import("std");

/// Most next-step chips after a turn.
pub const max_suggestions = 3;
/// Bytes of the first error the turn met, kept for "Fix the error".
pub const error_text_max = 200;

/// What the chat saw during one turn.
pub const TurnFacts = struct {
    /// Tool cards the turn produced.
    tools: u32 = 0,
    /// Tool results that came back as errors.
    tool_errors: u32 = 0,
    /// Of those, the ones since the last passing `check` or `run_tests`: the
    /// errors still there. A passing check answers what came before it.
    unresolved_errors: u32 = 0,
    /// What the turn's last `check` or `run_tests` said.
    last_verify: Verdict = .none,
    /// The turn called the engine's `screenshot` or `play_look` (the agent already looked).
    screenshot_taken: bool = false,
    /// The turn started the game (`play`).
    played: bool = false,
    /// The turn wrote a Lua script (a file tool whose input names a `.lua`).
    scripts_touched: bool = false,
    /// The first error the turn met, one line: a failing tool's name and
    /// output, or a failed turn's own text.
    first_error: [error_text_max]u8 = undefined,
    first_error_len: usize = 0,
    /// The status bar's error count (`log_buffer.errorCount`) at the turn's
    /// start, moved up by each passing check: errors past it are the turn's.
    log_errors_seen: usize = 0,

    /// One tool card: count it and learn what it was. `name` is the display
    /// name (the provider's engine prefix already stripped).
    pub fn noteToolUse(self: *TurnFacts, name: []const u8, input_json: []const u8) void {
        self.tools +|= 1;
        if (std.mem.eql(u8, name, "screenshot") or std.mem.eql(u8, name, "play_look")) self.screenshot_taken = true;
        if (std.mem.eql(u8, name, "play")) self.played = true;
        if (writesFiles(name) and std.mem.indexOf(u8, input_json, ".lua") != null) self.scripts_touched = true;
    }

    /// A tool came back as an error.
    pub fn noteToolError(self: *TurnFacts, name: []const u8, content: []const u8) void {
        self.tool_errors +|= 1;
        self.unresolved_errors +|= 1;
        self.noteError(name, content);
    }

    /// Keep `name: content`'s first line as the error to fix, unless one is
    /// kept already.
    fn noteError(self: *TurnFacts, name: []const u8, content: []const u8) void {
        if (self.first_error_len > 0) return;
        const line = firstLine(content);
        const shown = line[0..clipToCodePoint(line, error_text_max)];
        var scratch: [2 * error_text_max]u8 = undefined;
        const joined = std.fmt.bufPrint(&scratch, "{s}: {s}", .{ name, shown }) catch shown;
        self.keep(joined);
    }

    /// Copy `text` in, cut on a code point so it fits.
    fn keep(self: *TurnFacts, text: []const u8) void {
        const length = clipToCodePoint(text, self.first_error.len);
        @memcpy(self.first_error[0..length], text[0..length]);
        self.first_error_len = length;
    }

    /// The turn itself failed with `text` (not an interrupt).
    pub fn noteFailedTurn(self: *TurnFacts, text: []const u8) void {
        if (self.first_error_len > 0) return;
        self.keep(firstLine(text));
    }

    /// The first error, or "" when the turn met none.
    pub fn firstError(self: *const TurnFacts) []const u8 {
        return self.first_error[0..self.first_error_len];
    }

    /// One tool's result; `log_errors` is the status bar's count now. A
    /// passing `check` or `run_tests` answers every error before it — the
    /// tools that failed, the errors logged — so only what comes after it,
    /// or a failing one, is left to fix (the Windows 1.0 session, 2026-12-05:
    /// "Fix the error" after its play tests and check had passed).
    pub fn noteToolResult(self: *TurnFacts, name: []const u8, content: []const u8, is_error: bool, log_errors: usize) void {
        if (!isVerify(name)) {
            if (is_error) self.noteToolError(name, content);
            return;
        }
        const verdict: Verdict = if (is_error) .failed else verdictOf(content);
        switch (verdict) {
            .none => {},
            .passed => {
                self.last_verify = .passed;
                self.unresolved_errors = 0;
                self.first_error_len = 0;
                self.log_errors_seen = log_errors;
            },
            .failed => {
                self.last_verify = .failed;
                if (is_error) self.noteToolError(name, content) else self.noteError(name, content);
            },
        }
    }

    /// Errors the status bar gained since the turn started or its last
    /// passing check, given its count `now`. A count below the mark means
    /// the drawer's "clear" emptied it: all of what is there is new.
    pub fn newLogErrors(self: *const TurnFacts, now: usize) usize {
        return if (now >= self.log_errors_seen) now - self.log_errors_seen else now;
    }
};

/// What a `check` or `run_tests` said: both answer `{"ok":true|false,…}`.
pub const Verdict = enum { none, passed, failed };

/// The engine's own verdicts on the project.
fn isVerify(name: []const u8) bool {
    return std.mem.eql(u8, name, "check") or std.mem.eql(u8, name, "run_tests");
}

/// The leading `"ok"` of a verdict's JSON; `.none` for anything else.
fn verdictOf(content: []const u8) Verdict {
    const blank = " \t\r\n";
    var rest = std.mem.trimStart(u8, content, blank);
    inline for (.{ "{", "\"ok\"", ":" }) |token| {
        if (!std.mem.startsWith(u8, rest, token)) return .none;
        rest = std.mem.trimStart(u8, rest[token.len..], blank);
    }
    if (std.mem.startsWith(u8, rest, "true")) return .passed;
    if (std.mem.startsWith(u8, rest, "false")) return .failed;
    return .none;
}

/// The provider's own file-writing tools, and Codex's patch (the display
/// names the chat shows).
fn writesFiles(name: []const u8) bool {
    const writers = [_][]const u8{ "Write", "Edit", "MultiEdit", "NotebookEdit", "apply_patch" };
    for (writers) |writer| {
        if (std.mem.eql(u8, writer, name)) return true;
    }
    return false;
}

fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
    return std.mem.trimEnd(u8, trimmed[0..end], " \t\r");
}

/// The length of the longest prefix of `bytes` that is at most `limit` bytes
/// and ends on a code point.
fn clipToCodePoint(bytes: []const u8, limit: usize) usize {
    var cut = @min(limit, bytes.len);
    if (cut == bytes.len) return cut;
    while (cut > 0 and (bytes[cut] & 0xC0) == 0x80) cut -= 1;
    return cut;
}

// ─── The caption ────────────────────────────────────────────────────────────

/// What the turn's quiet caption is made of.
pub const CaptionFacts = struct {
    /// What the turn cost, when the provider reports money and it could be
    /// known (`api.Event.result.turn_cost_usd`).
    cost_usd: ?f64 = null,
    /// The provider reports money at all: then tokens are not shown (the
    /// money is the number that matters), and an unknown cost shows nothing.
    reports_cost: bool = false,
    duration_ms: u64 = 0,
    tools: u32 = 0,
    /// The turn's tokens, when the provider reports them.
    tokens: ?u64 = null,
};

/// **"$0.04 · 12 s · 3 tools"** — or, from a provider that reports tokens
/// and no money, "12 s · 3 tools · 29.5k tokens". Nothing is invented: a
/// number the provider did not give is left out, never shown as zero.
pub fn caption(buffer: []u8, facts: CaptionFacts) []const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    var parts: usize = 0;
    if (facts.reports_cost) {
        if (facts.cost_usd) |cost| {
            writeMoney(&writer, cost) catch return writer.buffered();
            parts += 1;
        }
    }
    if (facts.duration_ms > 0) {
        if (parts > 0) writer.writeAll(" · ") catch return writer.buffered();
        writeDuration(&writer, facts.duration_ms) catch return writer.buffered();
        parts += 1;
    }
    if (parts > 0) writer.writeAll(" · ") catch return writer.buffered();
    switch (facts.tools) {
        0 => writer.writeAll("no tools") catch return writer.buffered(),
        1 => writer.writeAll("1 tool") catch return writer.buffered(),
        else => writer.print("{d} tools", .{facts.tools}) catch return writer.buffered(),
    }
    if (!facts.reports_cost) {
        if (facts.tokens) |tokens| {
            writer.writeAll(" · ") catch return writer.buffered();
            writeTokens(&writer, tokens) catch return writer.buffered();
        }
    }
    return writer.buffered();
}

/// "$0.04"; "<$0.01" for a cost under a cent that is not zero; "$0.00".
pub fn writeMoney(writer: *std.Io.Writer, cost: f64) !void {
    if (cost > 0 and cost < 0.005) return writer.writeAll("<$0.01");
    try writer.print("${d:.2}", .{@max(0, cost)});
}

/// "0.8 s", "4.2 s", "12 s", "2 min 5 s".
pub fn writeDuration(writer: *std.Io.Writer, milliseconds: u64) !void {
    if (milliseconds < 10_000) {
        const seconds = @as(f64, @floatFromInt(milliseconds)) / 1000;
        return writer.print("{d:.1} s", .{seconds});
    }
    const seconds = (milliseconds + 500) / 1000;
    if (seconds < 60) return writer.print("{d} s", .{seconds});
    return writer.print("{d} min {d} s", .{ seconds / 60, seconds % 60 });
}

/// "940 tokens", "29.5k tokens", "1.2M tokens".
pub fn writeTokens(writer: *std.Io.Writer, tokens: u64) !void {
    if (tokens < 1000) return writer.print("{d} tokens", .{tokens});
    const value = @as(f64, @floatFromInt(tokens));
    if (tokens < 1_000_000) return writer.print("{d:.1}k tokens", .{value / 1000});
    return writer.print("{d:.1}M tokens", .{value / 1_000_000});
}

// ─── Next steps ─────────────────────────────────────────────────────────────

/// What a next-step chip does when clicked.
pub const Action = enum {
    /// `ops.setPlayState(.playing)` — free.
    play,
    /// `ops.screenshot` — free.
    screenshot,
    /// `ops.runTests` — free, answered with the test card.
    run_tests,
    /// `Session.undoLastCheckpoint` — free.
    undo,
    /// `ops.check` — free.
    check,
    /// Puts "fix the error" text in the composer. Never sent by the chip:
    /// sending it is the person's click, and the person's money.
    fix_error,
    /// The setup card's **Sign in** row, scrolled to and armed (the turn
    /// failed to sign in) — free: it runs nothing until the card's own
    /// confirming click.
    sign_in,
    /// Look for the agent again, signed in elsewhere meanwhile — free.
    check_again,
    /// Puts "carry on" in the composer after a turn that stopped at its step
    /// limit (`--max-turns`) — a budget ran out, nothing failed. Never sent by
    /// the chip, like "Fix the error".
    carry_on,

    /// The chip's words.
    pub fn label(self: Action) []const u8 {
        return switch (self) {
            .play => "Play it",
            .screenshot => "Take a screenshot",
            .run_tests => "Run the play tests",
            .undo => "Undo this turn",
            .check => "Check the project",
            .fix_error => "Fix the error",
            .sign_in => "Sign in",
            .check_again => "Look again",
            .carry_on => "Carry on",
        };
    }

    /// Whether the chip runs an `ops` door at once (no agent, no cost), as
    /// opposed to filling the composer.
    pub fn isFree(self: Action) bool {
        return self != .fix_error and self != .carry_on;
    }

    /// **Whether the chip is about THAT turn** — its checkpoint (Undo) or its
    /// error (Fix) — and so goes stale the moment the history moves on
    /// without it (a rollback, an undo, a fork switch, a person's edit): the
    /// live gate's "Undo this turn" after a rollback (`48-rolled-back.png`).
    pub fn isTurnScoped(self: Action) bool {
        return self == .undo or self == .fix_error or self == .carry_on;
    }
};

/// What the editor knows about the project when the turn ends.
pub const Situation = struct {
    /// Files the turn's checkpoint committed (0: nothing changed).
    files_changed: u32 = 0,
    /// The turn ended in success (a failed turn has an error to fix).
    ok: bool = true,
    /// The person stopped it: no error to fix, nothing to celebrate.
    interrupted: bool = false,
    /// The project has `tests/*.lua` play tests.
    has_tests: bool = false,
    /// The game is running already (Play would be a no-op).
    playing: bool = false,
    /// The turn's checkpoint is the one Undo reverts.
    can_undo: bool = false,
    /// The turn failed to sign in (`agent_session.isAuthError`): another turn
    /// fails the same way, so the next steps are the setup card's.
    auth_error: bool = false,
    /// The turn stopped at its step limit (`--max-turns`): not an error to
    /// fix — the next step is to carry on.
    turn_limit: bool = false,
    /// Errors the status bar gained in the turn that no passing check came
    /// after (`TurnFacts.newLogErrors`): a script that broke in play.
    new_log_errors: usize = 0,
};

/// Up to `max_suggestions` chips, in the order they are drawn.
pub const Suggestions = struct {
    actions: [max_suggestions]Action = undefined,
    count: usize = 0,

    /// The chips, first to last.
    pub fn slice(self: *const Suggestions) []const Action {
        return self.actions[0..self.count];
    }

    /// Take one chip away (it has been used); the rest keep their order.
    pub fn remove(self: *Suggestions, action: Action) void {
        var kept: usize = 0;
        for (self.actions[0..self.count]) |existing| {
            if (existing == action) continue;
            self.actions[kept] = existing;
            kept += 1;
        }
        self.count = kept;
    }

    /// Take away every chip about the turn itself (`Action.isTurnScoped`):
    /// the history moved on without it. The free looks stay.
    pub fn removeTurnScoped(self: *Suggestions) void {
        var kept: usize = 0;
        for (self.actions[0..self.count]) |existing| {
            if (existing.isTurnScoped()) continue;
            self.actions[kept] = existing;
            kept += 1;
        }
        self.count = kept;
    }

    fn add(self: *Suggestions, action: Action) void {
        if (self.count == max_suggestions) return;
        for (self.actions[0..self.count]) |existing| {
            if (existing == action) return;
        }
        self.actions[self.count] = action;
        self.count += 1;
    }
};

/// **The next steps after a turn**, 2–3 of them, from the turn alone:
///
/// 1. A turn its step limit stopped offers "Carry on" first (it fills the
///    composer). An error still there at the end comes next — a failed turn
///    (not an interrupt, not the step limit), a last `check` or `run_tests`
///    that failed, a tool that failed after the last passing one, errors the
///    status bar gained since — and "Fix the error" fills the composer. An
///    error a later passing check answered is not one (2026-12-05).
/// 2. A turn that changed files: see it run ("Play it", unless it is running
///    already), prove it ("Run the play tests" when a script changed and the
///    project has tests), look at it ("Take a screenshot" unless the agent
///    already did), take it back ("Undo this turn").
/// 3. A turn that changed nothing: look ("Take a screenshot"), test ("Run
///    the play tests"), check ("Check the project").
/// 4. Fewer than two so far: the free looks, in that order, fill the row.
///
/// Before all of that: **a turn that failed to sign in** offers the setup
/// card's two doors, **Sign in** and **Look again**, and nothing else — "Fix
/// the error" would be a paid turn failing the same way, and a screenshot is
/// not what a signed-out person needs (the clean-account live gate,
/// 2026-09-27, `24-after-send.png`).
pub fn suggest(facts: *const TurnFacts, situation: Situation) Suggestions {
    var out: Suggestions = .{};
    if (situation.auth_error) {
        out.add(.sign_in);
        out.add(.check_again);
        return out;
    }
    // A turn the step limit stopped is unfinished, not broken: carry on
    // first, and a failed tool on the way is still worth fixing.
    if (situation.turn_limit) out.add(.carry_on);
    const left = facts.unresolved_errors > 0 or facts.last_verify == .failed or situation.new_log_errors > 0;
    const errored = !situation.interrupted and ((!situation.ok and !situation.turn_limit) or left);
    if (errored) out.add(.fix_error);
    if (situation.files_changed > 0) {
        if (!situation.playing) out.add(.play);
        if (facts.scripts_touched and situation.has_tests) out.add(.run_tests);
        if (!facts.screenshot_taken) out.add(.screenshot);
        if (situation.can_undo) out.add(.undo);
    } else {
        if (!facts.screenshot_taken) out.add(.screenshot);
        if (situation.has_tests) out.add(.run_tests);
        out.add(.check);
    }
    if (out.count < 2) out.add(.screenshot);
    if (out.count < 2) out.add(.check);
    return out;
}

/// What "Carry on" puts in the composer.
pub const carry_on_prompt = "Carry on from where the last turn stopped at its step limit: finish what you were building, check it, and say what is left.";

/// What "Fix the error" puts in the composer: the error, and a plain ask.
pub fn fixPrompt(buffer: []u8, facts: *const TurnFacts) []const u8 {
    const failure = facts.firstError();
    if (failure.len == 0) return std.fmt.bufPrint(buffer, "The last turn hit an error. Find it, fix it, then check.", .{}) catch "";
    return std.fmt.bufPrint(buffer, "The last turn hit an error: {s}\nFix it, then check.", .{failure}) catch "";
}

test {
    _ = @import("turn_summary_tests.zig");
}
