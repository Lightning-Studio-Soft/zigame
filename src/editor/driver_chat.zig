//! **What the driver's tools do to the chat**.
//! Each runs on the frame thread, between
//! frames, through the function the click or the key already calls: Enter is
//! `ChatPane.submit`, a card's click is `queue` + `applyFollowups`, Stop is
//! `interrupt`. Nothing here talks to the agent another way, so what the agent
//! receives is what a person's click sends.
//!
//! Every answer is plain text and lean: a status under
//! `answer_budget.ceiling`, a transcript page under it unless `detail` asks
//! for the whole texts.
const std = @import("std");
const chat_pane = @import("chat_pane.zig");
const chat_followups = @import("chat_followups.zig");
const approval_text = @import("approval_text.zig");
const conversation = @import("conversation.zig");
const driver_tools = @import("../mcp/driver_tools.zig");
const answer_budget = @import("../mcp/answer_budget.zig");
const permissions_skipped = @import("permissions_skipped.zig");
const chat_turbo = @import("chat_turbo.zig");
const ChatPane = chat_pane.ChatPane;
const Writer = std.Io.Writer;

comptime {
    // `editor_send` refuses what the composer could not hold.
    std.debug.assert(driver_tools.max_text_bytes + 1 == chat_pane.composer_bytes);
    std.debug.assert(driver_tools.max_answers == conversation.max_questions);
}

/// How one call ended: done, or refused with the reason written.
pub const Outcome = enum { done, refused };

/// The most a `detail` transcript page holds before it says where to go on.
pub const detail_page_bytes: usize = 60_000;
/// The most of the open card's text a status holds before it says how much it cut.
pub const status_card_bytes: usize = 2_900;
/// One entry's text in a summary page.
pub const summary_entry_bytes: usize = 200;

/// The card a person would answer next: the newest one still open.
pub const OpenCard = union(enum) {
    none,
    question: usize,
    approval: usize,
    plan: usize,
};

/// The newest unanswered question, approval or plan card.
pub fn openCard(chat: *const ChatPane) OpenCard {
    const entries = chat.convo.entries.items;
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        if (entries[index].waits()) switch (entries[index]) {
            .question => return .{ .question = index },
            .approval => return .{ .approval = index },
            .plan => return .{ .plan = index },
            else => {},
        };
    }
    return .none;
}

/// The newest tool call still running.
fn runningTool(chat: *const ChatPane) ?*const conversation.Tool {
    const entries = chat.convo.entries.items;
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        switch (entries[index]) {
            .tool => |*tool| if (tool.status == .running) return tool,
            else => {},
        }
    }
    return null;
}

/// **`editor_status`**: the agent, its turn, the open card, the run's cost
/// and the transcript's cursor.
pub fn status(out: *Writer, chat: *ChatPane) Writer.Error!void {
    switch (chat.mode) {
        .demo => try out.writeAll("agent: demo (the scripted conversation)"),
        .live => |agent| {
            try out.print("agent: {s}", .{agent.capabilities().display_name});
            if (agent.model) |model| try out.print(" · {s}", .{model});
            try out.print(" · {s}", .{@tagName(agent.status)});
        },
    }
    if (chat.isBusy()) {
        try out.writeAll(" · busy");
        if (runningTool(chat)) |tool| try out.print(" (running {s}: {s})", .{ tool.name, answer_budget.cut(firstLine(tool.summary), 120) });
    } else try out.writeAll(" · idle");
    try out.writeByte('\n');

    if (chat.trust_prompt != null) {
        try out.writeAll("card: trust — this folder is not trusted yet and the agent waits for it; only a person answers it, in the window (or `zigame trust add` in a terminal)\n");
    }
    // D49: the person's switch; no driver tool reads or changes it otherwise.
    if (permissions_skipped.shown(chat)) try out.writeAll("permissions: every permission prompt is skipped in this project — only the person turns it off (Ask first in the agent picker, Settings > Permissions)\n");
    // Turbo mode: no card comes up, so a driver knows the policy answers.
    var turbo_buffer: [240]u8 = undefined;
    if (chat_turbo.statusText(chat, &turbo_buffer)) |line| try out.print("turbo: {s} — no card comes up: the policy answers; only the person turns it off\n", .{line});
    try writeOpenCard(out, chat);
    try out.print("run: {d} turns · ${d:.4} · {d} tokens\n", .{ chat.session_turns, chat.session_cost_usd, chat.session_tokens });
    const count = chat.convo.count();
    try out.print("transcript: {d} entries (editor_transcript since={d} reads what comes next)\n", .{ count, count });
}

fn writeOpenCard(out: *Writer, chat: *ChatPane) Writer.Error!void {
    const entries = chat.convo.entries.items;
    switch (openCard(chat)) {
        .none => try out.writeAll("card: none\n"),
        .question => |index| {
            const question = &entries[index].question;
            try out.print("card: question (entry {d}){s} — editor_answer, one answer per question:\n", .{ index, if (question.expired) ", the agent stopped waiting: the answer becomes the next message" else "" });
            for (question.questions, 0..) |one, number| {
                try out.print("  {d}. [{s}] {s} — {s}: ", .{ number + 1, one.header, one.question, if (one.multi_select) "pick any" else "pick one" });
                for (one.options, 1..) |option, option_number| {
                    if (option_number > 1) try out.writeAll(", ");
                    try out.print("{d} \"{s}\"", .{ option_number, option.label });
                }
                if (question.words[number].len > 0) try out.writeAll(if (one.multi_select) ", and/or your own words (Other…)" else ", or your own words (Other…)");
                try out.writeByte('\n');
            }
        },
        .approval => |index| {
            const approval = &entries[index].approval;
            try out.print("card: approval (entry {d}) — editor_decide approve|deny: ", .{index});
            if (try writeCard(chat.allocator, out, index, .of(approval), status_card_bytes)) approval.given_whole = true;
            try out.writeByte('\n');
        },
        .plan => |index| {
            const plan = &entries[index].plan;
            try out.print("card: plan (entry {d}) — editor_decide approve|deny: ", .{index});
            if (try writeCard(chat.allocator, out, index, .{ .title = plan.title, .body = plan.body }, status_card_bytes)) plan.given_whole = true;
            try out.writeByte('\n');
        },
    }
}

/// What a card says, for the driver: the approval card's words, or a plan.
const Card = struct {
    title: []const u8,
    about: []const u8 = "",
    body: []const u8 = "",

    fn of(approval: *const conversation.Approval) Card {
        return .{ .title = approval.title, .about = approval.about, .body = approval.detail };
    }
};

/// `card` on one line when it is one, else its title and each line of it after
/// "  | " (so no line of it passes for one of ours). Past `limit` bytes it is cut
/// and says by how much and how to read all of it. Whether it went out whole.
fn writeCard(allocator: std.mem.Allocator, out: *Writer, index: usize, card: Card, limit: usize) Writer.Error!bool {
    var text: Writer.Allocating = .init(allocator);
    defer text.deinit();
    const writer = &text.writer;
    try writer.writeAll(card.title);
    if (card.about.len > 0) try writer.print(" · {s}", .{card.about});
    if (card.body.len > 0 and card.about.len == 0 and std.mem.findScalar(u8, card.body, '\n') == null) {
        try writer.print(" · {s}", .{card.body});
    } else if (card.body.len > 0) {
        var lines = std.mem.splitScalar(u8, card.body, '\n');
        while (lines.next()) |line| try writer.print("\n  | {s}", .{line});
    }
    const whole = text.written();
    const kept = answer_budget.cut(whole, limit);
    try out.writeAll(kept);
    if (kept.len == whole.len) return true;
    try out.print("… {d} characters cut: editor_transcript since={d} detail=true gives all of it", .{ approval_text.characters(whole[kept.len..]), index });
    return false;
}

/// **`editor_transcript`**: entries `since` on, one line each (whole texts
/// with `detail`), and where the next page starts when this one is full.
pub fn transcript(allocator: std.mem.Allocator, out: *Writer, chat: *ChatPane, since: u64, detail: bool) Writer.Error!void {
    const entries = chat.convo.entries.items;
    const count = entries.len;
    if (since >= count) {
        try out.print("no entries from {d} on: the transcript has {d}{s}\n", .{ since, count, if (chat.isBusy()) " (a turn is running)" else "" });
        return;
    }
    const budget = if (detail) detail_page_bytes else answer_budget.ceiling - 200;
    var written: usize = 0;
    var index: usize = @intCast(since);
    var line: Writer.Allocating = .init(allocator);
    defer line.deinit();
    while (index < count) : (index += 1) {
        line.clearRetainingCapacity();
        const whole = writeEntry(allocator, &line.writer, index, &entries[index], detail) catch return error.WriteFailed;
        const text = line.written();
        if (written > 0 and written + text.len + 1 > budget) break;
        try out.writeAll(text);
        try out.writeByte('\n');
        written += text.len + 1;
        // Given whole: `editor_decide` may approve it.
        if (whole) switch (entries[index]) {
            .approval => |*approval| approval.given_whole = true,
            .plan => |*plan| plan.given_whole = true,
            else => {},
        };
    }
    if (index < count) {
        try out.print("… {d} more: editor_transcript since={d}\n", .{ count - index, index });
    } else {
        try out.print("(end: {d} entries{s}; editor_transcript since={d} reads what comes next)\n", .{ count, if (chat.isBusy()) ", a turn is running" else "", count });
    }
}

/// One entry; whether a card's text went out whole.
fn writeEntry(allocator: std.mem.Allocator, out: *Writer, index: usize, entry: *const conversation.Entry, detail: bool) Writer.Error!bool {
    const card_limit: usize = if (detail) std.math.maxInt(usize) else summary_entry_bytes;
    try out.print("#{d} ", .{index});
    switch (entry.*) {
        .user => |user| try out.print("you: {s}", .{shown(user.text, detail)}),
        .assistant => |assistant| try out.print("agent{s}: {s}", .{ if (assistant.streaming) " (still arriving)" else "", shown(assistant.text, detail) }),
        .system => |system| {
            if (system.question.len > 0) try out.print("you: {s}\n  ", .{shown(system.question, detail)});
            try out.print("note: {s}", .{shown(system.text, detail)});
        },
        .tool => |tool| {
            try out.print("tool {s} [{s}]: {s}", .{ tool.name, @tagName(tool.status), shown(tool.summary, detail) });
            if (detail and tool.details.len > 0) try out.print("\n  {s}", .{tool.details});
        },
        .approval => |*approval| {
            try out.print("approval [{s}]: ", .{if (approval.choice == .none) "open" else @tagName(approval.choice)});
            return writeCard(allocator, out, index, .of(approval), card_limit);
        },
        .question => |question| {
            try out.print("question [{s}]:", .{if (question.submitted) "submitted" else "open"});
            for (question.questions) |one| try out.print(" [{s}] {s}", .{ one.header, shown(one.question, detail) });
        },
        .plan => |plan| {
            try out.print("plan [{s}]: ", .{if (plan.choice == .none) "open" else @tagName(plan.choice)});
            return writeCard(allocator, out, index, .{ .title = plan.title, .body = plan.body }, card_limit);
        },
        .err => |failure| {
            try out.writeAll("error: ");
            if (failure.location) |location| try out.print("{s}: ", .{location});
            try out.writeAll(shown(failure.message, detail));
            if (detail and failure.details.len > 0) try out.print("\n  {s}", .{failure.details});
        },
        .screenshot => |screenshot| try out.print("screenshot: {s}", .{shown(screenshot.caption, detail)}),
        .checkpoint => |checkpoint| try out.print("checkpoint: {s} ({d} files)", .{ shown(checkpoint.label, detail), checkpoint.files_changed }),
        .thinking => |thinking| {
            try out.print("thinking: {s}", .{shown(thinking.title, detail)});
            if (detail) try out.print("\n  {s}", .{thinking.body});
        },
        .todo => |todo| try out.print("todo: {d}/{d} done", .{ todo.doneCount(), todo.items.len }),
        else => try out.writeAll(@tagName(entry.*)),
    }
    return false;
}

/// A summary line's text: its first line, cut; the whole text with `detail`.
fn shown(text: []const u8, detail: bool) []const u8 {
    if (detail) return text;
    return answer_budget.cut(firstLine(text), summary_entry_bytes);
}

fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
    return std.mem.trimEnd(u8, trimmed[0..end], "\r");
}

/// **`editor_send`**: `text` typed into the composer and Enter pressed —
/// `ChatPane.submit`, slash commands included. A draft the person left in the
/// composer is put back afterwards. Refused while a turn runs.
pub fn send(out: *Writer, chat: *ChatPane, text: []const u8) Writer.Error!Outcome {
    if (chat.isBusy()) {
        try out.writeAll("a turn is running: wait for it to end (editor_status says idle) or stop it with editor_stop\n");
        return .refused;
    }
    if (chat.trust_prompt != null) {
        try out.writeAll("the trust card is open and the agent waits for it: only a person answers it, in the window (or `zigame trust add` in a terminal)\n");
        return .refused;
    }
    if (text.len >= chat.composer_buffer.len) {
        try out.print("the text is {d} bytes; the composer holds {d}\n", .{ text.len, chat.composer_buffer.len - 1 });
        return .refused;
    }
    const before = chat.convo.count();
    const draft = chat.composer_buffer;
    @memcpy(chat.composer_buffer[0..text.len], text);
    @memset(chat.composer_buffer[text.len..], 0);
    chat.submit();
    // What nobody got is still in the box, and the chat says why.
    const sent = chat.composerIsEmpty();
    // The person's own draft goes back where it was.
    chat.composer_buffer = draft;
    const after = chat.convo.count();
    if (!sent) {
        const entries = chat.convo.entries.items;
        const why = if (after > 0 and entries[after - 1] == .system) entries[after - 1].system.text else "Not sent.";
        try out.print("{s}\n", .{why});
        return .refused;
    }
    try out.print("sent{s}; {d} new entries, the transcript has {d}; {s}. editor_transcript since={d} reads on\n", .{
        if (text[0] == '/') " as a command" else "",
        after -| before,
        after,
        if (chat.isBusy()) "a turn is running" else "idle",
        before,
    });
    return .done;
}

/// **`editor_answer`**: the open question card answered the way a person
/// answers it — each option picked as its click picks it, its Other… chosen
/// with the words typed in its field — then Submit (`queue(.question)` +
/// `applyFollowups`, the button's own path).
pub fn answer(out: *Writer, chat: *ChatPane, answers: []const driver_tools.Answer) Writer.Error!Outcome {
    const index = switch (openCard(chat)) {
        .question => |index| index,
        else => {
            try out.writeAll("no question card is open (editor_status shows the open card)\n");
            return .refused;
        },
    };
    const question = &chat.convo.entries.items[index].question;
    const questions = question.questions;
    if (answers.len != questions.len) {
        try out.print("the card asks {d} question{s}; give one answer each, in order\n", .{ questions.len, if (questions.len == 1) "" else "s" });
        return .refused;
    }
    // Checked whole before anything is touched: a refused answer leaves the
    // card as the person would find it.
    var selections: [conversation.max_questions]conversation.Selection = @splat(.{});
    for (answers, questions, 0..) |given, one, number| {
        if (!one.multi_select and given.picks.len + @intFromBool(given.words.len > 0) > 1) {
            try out.print("question {d} ([{s}]) takes one answer: one option, or your own words\n", .{ number + 1, one.header });
            return .refused;
        }
        var labels: [8][]const u8 = undefined;
        const option_count = @min(one.options.len, labels.len);
        for (one.options[0..option_count], 0..) |option, option_index| labels[option_index] = option.label;
        for (given.picks) |pick| {
            const option = driver_tools.findOption(labels[0..option_count], pick) orelse {
                try out.print("question {d} ([{s}]) has no option \"{s}\"; its options: ", .{ number + 1, one.header, pick });
                for (labels[0..option_count], 1..) |label, option_number| try out.print("{s}{d} \"{s}\"", .{ if (option_number > 1) ", " else "", option_number, label });
                try out.writeByte('\n');
                return .refused;
            };
            selections[number].chosen[option] = true;
        }
        if (given.words.len > 0) {
            if (question.words[number].len == 0) {
                try out.print("question {d} ([{s}]) has no Other…: pick one of its options\n", .{ number + 1, one.header });
                return .refused;
            }
            if (given.words.len >= question.words[number].len) {
                try out.print("question {d}'s own words are {d} bytes; its field holds {d}\n", .{ number + 1, given.words.len, question.words[number].len - 1 });
                return .refused;
            }
            selections[number].other = true;
        }
    }
    for (answers, 0..) |given, number| {
        question.selections[number] = selections[number];
        if (given.words.len > 0) {
            const field = question.words[number];
            @memcpy(field[0..given.words.len], given.words);
            @memset(field[given.words.len..], 0);
        }
    }
    // Submit, as the card's button does it.
    question.submitted = true;
    const before = chat.convo.count();
    chat.queue(.{ .question = index });
    chat_followups.applyFollowups(chat);
    try writeOutcome(out, chat, index, "answered", before);
    return .done;
}

/// **`editor_decide`**: the open approval card's Allow once or Deny (with
/// `note` in its "what you want instead" field), or the open plan card's
/// Approve or Reject — the card's own click. Never "Always allow": that is
/// the person's to give. Approve only what was read: a card whose text did not
/// go out whole (`editor_status`, or `editor_transcript` with `detail`) is
/// refused; a Deny needs no reading.
pub fn decide(out: *Writer, chat: *ChatPane, verdict: driver_tools.Verdict, note: []const u8) Writer.Error!Outcome {
    switch (openCard(chat)) {
        .approval => |index| {
            const approval = &chat.convo.entries.items[index].approval;
            if (verdict == .approve and !approval.given_whole) return refuseUnread(out, "approval", index);
            const choice: conversation.ApprovalChoice = switch (verdict) {
                .approve => .allow_once,
                .deny => .deny,
            };
            if (verdict == .deny and note.len > 0) {
                const kept = answer_budget.cut(note, approval.note.len - 1);
                @memcpy(approval.note[0..kept.len], kept);
                @memset(approval.note[kept.len..], 0);
            }
            approval.choice = choice;
            const before = chat.convo.count();
            chat.queue(.{ .approval = .{ .index = index, .choice = choice } });
            chat_followups.applyFollowups(chat);
            try writeOutcome(out, chat, index, "decided", before);
            return .done;
        },
        .plan => |index| {
            const plan = &chat.convo.entries.items[index].plan;
            if (verdict == .approve and !plan.given_whole) return refuseUnread(out, "plan", index);
            const choice: conversation.PlanChoice = switch (verdict) {
                .approve => .approve,
                .deny => .reject,
            };
            plan.choice = choice;
            const before = chat.convo.count();
            chat.queue(.{ .plan = .{ .index = index, .choice = choice } });
            chat_followups.applyFollowups(chat);
            try writeOutcome(out, chat, index, "decided", before);
            return .done;
        },
        .question => |index| {
            try out.print("the open card is a question (entry {d}): answer it with editor_answer\n", .{index});
            return .refused;
        },
        .none => {
            try out.writeAll("no approval or plan card is open (editor_status shows the open card)\n");
            return .refused;
        },
    }
}

fn refuseUnread(out: *Writer, kind: []const u8, index: usize) Writer.Error!Outcome {
    try out.print("the {s} card (entry {d}) was not read whole, so it was not approved: editor_transcript since={d} detail=true gives all of it, then decide\n", .{ kind, index, index });
    return .refused;
}

/// What the card became: the line that replaced it, as the person reads it,
/// and a note after it when the answer did not reach the agent.
fn writeOutcome(out: *Writer, chat: *ChatPane, index: usize, verb: []const u8, before: usize) Writer.Error!void {
    const entries = chat.convo.entries.items;
    if (index < entries.len and entries[index] == .system) {
        try out.print("{s}: {s}\n", .{ verb, entries[index].system.text });
    } else try out.print("{s} (entry {d})\n", .{ verb, index });
    if (entries.len > before) for (entries[before..]) |entry| {
        if (entry == .system) try out.print("note: {s}\n", .{entry.system.text});
    };
}

/// **`editor_stop`**: the composer's Stop button (`ChatPane.interrupt`).
pub fn stop(out: *Writer, chat: *ChatPane) Writer.Error!Outcome {
    if (!chat.isBusy()) {
        try out.writeAll("no turn is running\n");
        return .refused;
    }
    chat.interrupt();
    try out.writeAll("stop sent: the turn ends when the agent says so (editor_status)\n");
    return .done;
}
