//! **Ask the person** — the `ask_person` tool.
//! The person directs the
//! build: what the game is, how long, how it looks, where its art and sound come
//! from are theirs to decide, and the agent asks rather than assumes.
//!
//! The agent asks one to four questions, each with two to four options — a
//! short label, a one-line description, the one it recommends first — and the
//! card always has a box for the person's own words. The questions go to the
//! SAME card the editor draws for Claude Code's own `AskUserQuestion`: the
//! `approve` bridge is handed `card_tool_name` with the card's input
//! (`cardInputJson`), the editor's session raises the question card for
//! whichever CLI is running (Codex has no structured question of its own, so
//! this tool is how it asks), and the call blocks on the bridge until the
//! person answers, the card's ten minutes pass or the session ends. Nothing
//! changes in the project, so a read-only turn may ask, and the tool is on the
//! default allowlist: there is no approval card in front of a question. A
//! question is an answer, never a permission, so "Always allow" never applies
//! (`project/permissions.never_remembered`).
//!
//! Everything a call needs besides the bridge lives here, pure, so the MCP
//! handler is three lines: `parse` checks the questions and names what is
//! wrong in a sentence, `cardInputJson` is what the card reads, `readReply`
//! reads the bridge's answer back and `answerText` is what the agent reads —
//! including, with no person at a card (`zigame mcp`, a CLI run outside the
//! editor), that nobody is there to ask.
//!
//! No CLI door and no `/` row (`editor/slash_commands.excluded`): the question
//! is the agent's to a person in a live conversation, and the person's door is
//! the card itself.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Stringify = std.json.Stringify;

/// The tool's name in `api.tools`.
pub const tool_name = "ask_person";
/// **What the `approve` bridge is handed**: Claude Code's own name for a
/// structured question, which the editor's session turns into the question
/// card for whichever CLI asked.
pub const card_tool_name = "AskUserQuestion";

/// Questions one call may ask: what the card shows at once.
pub const max_questions: usize = 4;
/// Options each question offers (the card adds a box for the person's own
/// words beside them).
pub const min_options: usize = 2;
pub const max_options: usize = 4;
/// The card's chip holds this many bytes.
pub const max_header_bytes: usize = 12;
pub const max_question_bytes: usize = 300;
pub const max_label_bytes: usize = 60;
pub const max_description_bytes: usize = 200;
/// The chip a question without a header shows.
pub const default_header = "Question";
/// **How the card marks the option the agent recommends**: Claude Code's own
/// convention for `AskUserQuestion`, so a recommendation reads the same on the
/// card whichever CLI asked.
pub const recommended_suffix = " (Recommended)";
/// **How the card joins the person's own words to the options they picked**
/// in one answer (`editor/chat_pane.zig` writes it, `readReply` splits it).
pub const own_words_joiner = " — in their own words: ";

/// One option of a question.
pub const Option = struct {
    label: []const u8,
    description: []const u8 = "",
    /// The one the agent recommends; only ever the first.
    recommended: bool = false,
};

/// One question, checked.
pub const Question = struct {
    question: []const u8,
    header: []const u8 = default_header,
    options: []const Option,
    multi_select: bool = false,
};

pub const ParseError = error{ InvalidQuestions, OutOfMemory };

/// **Read and check the tool's `questions` argument.** Every refusal names
/// the question (and the option) and what the card needs instead in
/// `problem.*`. Strings are borrowed from `value`; the slices live in `arena`.
pub fn parse(arena: Allocator, value: ?Value, problem: *[]const u8) ParseError![]const Question {
    const list = value orelse return fail(arena, problem, "missing required argument \"questions\"", .{});
    const items = switch (list) {
        .array => |array| array.items,
        else => return fail(arena, problem, "\"questions\" must be an array of 1 to {d} questions", .{max_questions}),
    };
    if (items.len == 0 or items.len > max_questions) {
        return fail(arena, problem, "ask 1 to {d} questions at a time; this call has {d} (ask the rest after these are answered)", .{ max_questions, items.len });
    }
    const questions = try arena.alloc(Question, items.len);
    for (items, questions, 1..) |item, *question, number| {
        const object = switch (item) {
            .object => |object| object,
            else => return fail(arena, problem, "question {d} must be an object with \"question\", \"header\" and \"options\"", .{number}),
        };
        const text = try stringField(arena, problem, object, "question", number, null) orelse
            return fail(arena, problem, "question {d} has no \"question\" text", .{number});
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) return fail(arena, problem, "question {d} has no \"question\" text", .{number});
        if (text.len > max_question_bytes) return fail(arena, problem, "question {d} is {d} bytes; keep it under {d}", .{ number, text.len, max_question_bytes });
        for (questions[0 .. number - 1], 1..) |earlier, earlier_number| {
            if (std.mem.eql(u8, earlier.question, text)) {
                return fail(arena, problem, "questions {d} and {d} ask the same thing; each answer is keyed by its question's text", .{ earlier_number, number });
            }
        }
        const header = try stringField(arena, problem, object, "header", number, null) orelse default_header;
        if (header.len > max_header_bytes) {
            return fail(arena, problem, "question {d}'s header \"{s}\" is {d} bytes; the card's chip holds {d} (Scope, Art style, Assets)", .{ number, header, header.len, max_header_bytes });
        }
        const multi = try boolField(arena, problem, object, "multi_select", number) orelse
            try boolField(arena, problem, object, "multiSelect", number) orelse false;
        question.* = .{
            .question = text,
            .header = if (header.len == 0) default_header else header,
            .options = try parseOptions(arena, problem, object.get("options"), number),
            .multi_select = multi,
        };
    }
    return questions;
}

fn parseOptions(arena: Allocator, problem: *[]const u8, value: ?Value, number: usize) ParseError![]const Option {
    const items = switch (value orelse Value.null) {
        .array => |array| array.items,
        else => return fail(arena, problem, "question {d} needs \"options\": {d} to {d} of them (the card adds a box for the person's own words)", .{ number, min_options, max_options }),
    };
    if (items.len < min_options or items.len > max_options) {
        return fail(arena, problem, "question {d} needs {d} to {d} options; it has {d} (the card adds a box for the person's own words)", .{ number, min_options, max_options, items.len });
    }
    const options = try arena.alloc(Option, items.len);
    for (items, options, 1..) |item, *option, option_number| {
        const object = switch (item) {
            .object => |object| object,
            else => return fail(arena, problem, "question {d}, option {d} must be an object with a \"label\"", .{ number, option_number }),
        };
        const label = try stringField(arena, problem, object, "label", number, option_number) orelse
            return fail(arena, problem, "question {d}, option {d} has no \"label\"", .{ number, option_number });
        const trimmed = std.mem.trim(u8, label, " \t\r\n");
        if (trimmed.len == 0) return fail(arena, problem, "question {d}, option {d} has no \"label\"", .{ number, option_number });
        if (label.len > max_label_bytes) {
            return fail(arena, problem, "question {d}, option {d}'s label is {d} bytes; keep it under {d} and put the rest in \"description\"", .{ number, option_number, label.len, max_label_bytes });
        }
        if (std.mem.indexOfAny(u8, label, "\r\n") != null or std.mem.indexOf(u8, label, own_words_joiner) != null) {
            return fail(arena, problem, "question {d}, option {d}'s label must be one short line", .{ number, option_number });
        }
        for (options[0 .. option_number - 1], 1..) |earlier, earlier_number| {
            if (std.mem.eql(u8, earlier.label, trimmed)) {
                return fail(arena, problem, "question {d}: options {d} and {d} have the same label", .{ number, earlier_number, option_number });
            }
        }
        const description = try stringField(arena, problem, object, "description", number, option_number) orelse "";
        if (description.len > max_description_bytes) {
            return fail(arena, problem, "question {d}, option {d}'s description is {d} bytes; one line, under {d}", .{ number, option_number, description.len, max_description_bytes });
        }
        const recommended = try boolField(arena, problem, object, "recommended", number) orelse false;
        if (recommended and option_number != 1) {
            return fail(arena, problem, "question {d}: only the first option may be recommended (put the one you recommend first)", .{number});
        }
        option.* = .{ .label = trimmed, .description = description, .recommended = recommended };
    }
    return options;
}

fn stringField(arena: Allocator, problem: *[]const u8, object: std.json.ObjectMap, key: []const u8, number: usize, option_number: ?usize) ParseError!?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        .null => null,
        else => if (option_number) |option|
            fail(arena, problem, "question {d}, option {d}: \"{s}\" must be a string", .{ number, option, key })
        else
            fail(arena, problem, "question {d}: \"{s}\" must be a string", .{ number, key }),
    };
}

fn boolField(arena: Allocator, problem: *[]const u8, object: std.json.ObjectMap, key: []const u8, number: usize) ParseError!?bool {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .bool => |flag| flag,
        .null => null,
        else => fail(arena, problem, "question {d}: \"{s}\" must be true or false", .{ number, key }),
    };
}

fn fail(arena: Allocator, problem: *[]const u8, comptime format: []const u8, format_args: anytype) ParseError {
    problem.* = try std.fmt.allocPrint(arena, format, format_args);
    return error.InvalidQuestions;
}

/// The label the card shows for `option`: a recommended one ends in
/// `recommended_suffix` (once, even if the agent wrote it itself).
pub fn cardLabel(arena: Allocator, option: Option) Allocator.Error![]const u8 {
    if (!option.recommended or std.mem.endsWith(u8, option.label, recommended_suffix)) return option.label;
    return std.fmt.allocPrint(arena, "{s}{s}", .{ option.label, recommended_suffix });
}

/// **What the card reads**: `{"questions":[{"question","header","options":
/// [{"label","description"}],"multiSelect"}]}` — the input of Claude Code's own
/// `AskUserQuestion`, so the editor draws one card for both.
pub fn cardInputJson(arena: Allocator, questions: []const Question) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: Stringify = .{ .writer = &out.writer };
    writeCardInput(arena, &json, questions) catch return error.OutOfMemory;
    return out.written();
}

fn writeCardInput(arena: Allocator, json: *Stringify, questions: []const Question) !void {
    try json.beginObject();
    try json.objectField("questions");
    try json.beginArray();
    for (questions) |question| {
        try json.beginObject();
        try json.objectField("question");
        try json.write(question.question);
        try json.objectField("header");
        try json.write(question.header);
        try json.objectField("options");
        try json.beginArray();
        for (question.options) |option| {
            try json.beginObject();
            try json.objectField("label");
            try json.write(try cardLabel(arena, option));
            try json.objectField("description");
            try json.write(option.description);
            try json.endObject();
        }
        try json.endArray();
        try json.objectField("multiSelect");
        try json.write(question.multi_select);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

/// What the person answered to one question.
pub const Answer = struct {
    /// The labels they picked, as the agent wrote them (no recommendation
    /// mark), in the card's order.
    chosen: []const []const u8 = &.{},
    /// What they typed in the card's box, if it went with this question.
    own_words: []const u8 = "",
};

/// How a question went.
pub const Outcome = union(enum) {
    /// One `Answer` per question, in order.
    answered: []const Answer,
    /// Nobody is at a card: the host has no person (`zigame mcp`, a CLI run
    /// outside the editor).
    no_person,
    /// The card got no answer — its ten minutes passed, the session ended, or
    /// the editor refused it; the message says which.
    unanswered: []const u8,
};

/// **Read the `approve` bridge's answer** to the card: `{"behavior":"allow",
/// "updatedInput":{"questions":…,"answers":{"<question>":"<labels>"}}}` or a
/// deny with the reason. Strings live in `arena`.
pub fn readReply(arena: Allocator, questions: []const Question, reply_json: []const u8) Allocator.Error!Outcome {
    const root = std.json.parseFromSliceLeaky(Value, arena, reply_json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .unanswered = "the editor's answer could not be read" },
    };
    if (root != .object) return .{ .unanswered = "the editor's answer could not be read" };
    const behavior = if (root.object.get("behavior")) |value| if (value == .string) value.string else "" else "";
    if (!std.mem.eql(u8, behavior, "allow")) {
        const message = if (root.object.get("message")) |value| if (value == .string) value.string else "" else "";
        return .{ .unanswered = if (message.len > 0) message else "the editor did not show the question" };
    }
    const answers_value: ?Value = blk: {
        const updated = root.object.get("updatedInput") orelse break :blk null;
        if (updated != .object) break :blk null;
        break :blk updated.object.get("answers");
    };
    const answers = if (answers_value) |value| if (value == .object) value.object else null else null;
    const out = try arena.alloc(Answer, questions.len);
    for (questions, out) |question, *answer| {
        const text: []const u8 = if (answers) |map| if (map.get(question.question)) |value| if (value == .string) value.string else "" else "" else "";
        answer.* = try splitAnswer(arena, question, text);
    }
    return .{ .answered = out };
}

/// **One question's answer, read back from the card's text**: the labels it
/// picked (matched against the options, so a label with a comma in it is
/// still one label) and, after `own_words_joiner`, the person's own words. A
/// text that names no option is all their own words.
pub fn splitAnswer(arena: Allocator, question: Question, text: []const u8) Allocator.Error!Answer {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return .{};
    const joined_at = std.mem.indexOf(u8, trimmed, own_words_joiner);
    const labels_part = if (joined_at) |at| trimmed[0..at] else trimmed;
    const words_part = if (joined_at) |at| std.mem.trim(u8, trimmed[at + own_words_joiner.len ..], " \t\r\n") else "";
    if (try matchLabels(arena, question, labels_part)) |chosen| {
        return .{ .chosen = chosen, .own_words = words_part };
    }
    return .{ .own_words = trimmed };
}

/// The options `text` names, joined by ", " as the card joins them; null when
/// it is not exactly such a list. Longest label first at every step.
fn matchLabels(arena: Allocator, question: Question, text: []const u8) Allocator.Error!?[]const []const u8 {
    var chosen: std.ArrayList([]const u8) = .empty;
    var rest = text;
    while (rest.len > 0) {
        var best: ?struct { label: []const u8, length: usize } = null;
        for (question.options) |option| {
            const card = try cardLabel(arena, option);
            // The card's label, or the agent's own (a hand-written answer).
            for ([_][]const u8{ card, option.label }) |candidate| {
                if (!std.mem.startsWith(u8, rest, candidate)) continue;
                const after = rest[candidate.len..];
                if (after.len != 0 and !std.mem.startsWith(u8, after, ", ")) continue;
                if (best == null or candidate.len > best.?.length) best = .{ .label = option.label, .length = candidate.len };
            }
        }
        const found = best orelse return null;
        try chosen.append(arena, found.label);
        rest = rest[found.length..];
        if (std.mem.startsWith(u8, rest, ", ")) rest = rest[2..];
    }
    if (chosen.items.len == 0) return null;
    return chosen.items;
}

/// What the agent reads when the person answered.
pub const answered_lead = "The person answered:";
/// ...and the line under the answers: the journey's rule.
pub const answered_rule = "These are the person's decisions: write them into DESIGN.md under \"Decisions\" and build to them. Decide the small things yourself and say what you decided.";
/// What the agent reads with nobody at a card.
pub const no_person_text = "Nobody can answer: this host has no person at a question card (a headless `zigame mcp`, or a CLI run outside the editor). Ask in your reply and stop there; only when the work cannot wait, take the recommended options, write them into DESIGN.md as assumptions the person can change, and say so.";

/// **The deny the bridge answers with when its wait ends unanswered**: the card
/// is NOT gone — it stays answerable in the chat, and its Submit is the
/// person's next message.
/// Claude Code's own `AskUserQuestion` reads this sentence as it is.
pub const left_open_message = "the person has not answered yet; the card stays open in the chat and their answers will arrive as their next message, so end your turn now and wait for it";
/// ...and what `ask_person` answers then.
pub const left_open_text = "The person has not answered yet. Their card stays open in the chat: when they answer, the answers arrive as their next message. End your turn now, saying in a line that you are waiting for their answers, and do not assume what they did not say.";

/// **The deny a Turbo run answers every question with**: no one is at the
/// keyboard. Claude Code's own
/// `AskUserQuestion` reads this sentence as it is.
pub const decide_message = "no one is here to answer (a Turbo run): decide it yourself, as you would recommend it, write the decision and why under \"Decisions\" in DESIGN.md, and go on without asking again";
/// ...and what `ask_person` answers then.
pub const decide_text = "No one is here to answer: this is a Turbo run. Decide it yourself from what DESIGN.md and the first message say, choosing as you would recommend; write each decision and why under \"Decisions\" in DESIGN.md, and go on. Do not ask again.";

/// **The text the agent reads** for `outcome`.
pub fn answerText(arena: Allocator, questions: []const Question, outcome: Outcome) Allocator.Error![]const u8 {
    switch (outcome) {
        .no_person => return no_person_text,
        .unanswered => |message| {
            if (std.mem.eql(u8, message, left_open_message)) return left_open_text;
            if (std.mem.eql(u8, message, decide_message)) return decide_text;
            return std.fmt.allocPrint(arena, "The person did not answer ({s}). Do not assume what they did not say: ask again in your reply, or wait for them to write.", .{message});
        },
        .answered => |answers| {
            var out: std.Io.Writer.Allocating = .init(arena);
            const writer = &out.writer;
            writer.writeAll(answered_lead) catch return error.OutOfMemory;
            for (questions, answers, 1..) |question, answer, number| {
                writer.print("\n{d}. [{s}] {s} -> ", .{ number, question.header, question.question }) catch return error.OutOfMemory;
                for (answer.chosen, 0..) |label, index| {
                    writer.print("{s}{s}", .{ if (index == 0) "" else ", ", label }) catch return error.OutOfMemory;
                }
                if (answer.own_words.len > 0) {
                    writer.print("{s}in their own words: \"{s}\"", .{ if (answer.chosen.len > 0) "; " else "", answer.own_words }) catch return error.OutOfMemory;
                }
                if (answer.chosen.len == 0 and answer.own_words.len == 0) writer.writeAll("(no answer)") catch return error.OutOfMemory;
            }
            writer.print("\n{s}", .{answered_rule}) catch return error.OutOfMemory;
            return out.written();
        },
    }
}

test {
    _ = @import("ask_ops_tests.zig");
}
