//! **The editor driver's tools**:
//! what an agent OUTSIDE the editor — a
//! coordinator in a terminal — may do to a running editor whose person started
//! it with `--driver`: read the chat and its cards, type and send, answer the
//! question card, approve or deny, stop, capture the window.
//!
//! The table and the reading of a call's arguments live here, in the core
//! tier, so the command line (`cli/drive_command.zig`) and the tests share
//! them; running a call is the editor's (`editor/driver.zig`), on its frame
//! thread, through the same functions a click calls. These tools are served
//! ONLY by the driver's own server (`server.Options.tool_set`, behind a bearer
//! token): the agent's server (`api.tools`) never lists them, and
//! `driver_tools_tests.zig` holds that.
//!
//! They drive the editor's UI, not the Session, so they are not `ops`
//! functions — like `zigame ui dump`.
const std = @import("std");
const builtin = @import("builtin");
const tools = @import("tools.zig");
const answer_budget = @import("answer_budget.zig");

const Stringify = std.json.Stringify;
const CallError = tools.CallError;

/// `serverInfo.name` of the driver's server.
pub const server_name = "zigame-editor-driver";

/// Sent in the driver's `initialize` result.
pub const instructions =
    "zigame editor driver: drives a running editor's chat as its person would. Call " ++
    "editor_status first (the agent, the open card, the cursor), then editor_transcript " ++
    "with since=<cursor> to read what is new. editor_send types and sends, editor_answer " ++
    "answers the question card, editor_decide approves or denies the approval or plan " ++
    "card, editor_stop is the Stop button, editor_capture writes the window as a PNG, " ++
    "editor_dismiss closes the first-run tour over the chat (as Esc does).";

/// How many bytes `editor_send` takes: the composer's own size, less its 0.
pub const max_text_bytes: usize = 2047;

/// The most answers `editor_answer` reads, and picks per answer.
pub const max_answers: usize = 4;
pub const max_picks: usize = 8;

pub const Tool = enum {
    editor_status,
    editor_transcript,
    editor_send,
    editor_answer,
    editor_decide,
    editor_stop,
    editor_capture,
    editor_dismiss,
};

pub const Row = struct {
    tool: Tool,
    description: []const u8,
    input_schema: []const u8,
    read_only: bool,
};

pub const rows = [_]Row{
    .{
        .tool = .editor_status,
        .read_only = true,
        .description = "The editor's chat right now: the agent (provider, model, idle or busy, the tool it is running), the open card if any (a question card's questions and options, an approval card's whole request, a plan card's whole plan: one too long for this answer is cut, saying by how much and how to read all of it), the run's cost so far, and the transcript's entry count — the cursor editor_transcript reads from.",
        .input_schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .tool = .editor_transcript,
        .read_only = true,
        .description = "The chat's entries after `since` (an entry index; editor_status gives the cursor), one line each, under 4,000 characters; `detail: true` gives each entry's whole text. The newest entry may still be growing while a turn runs.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"since\":{\"type\":\"integer\",\"minimum\":0},\"detail\":{\"type\":\"boolean\"}}}",
    },
    .{
        .tool = .editor_send,
        .read_only = false,
        .description = "Type `text` into the composer and press Enter, exactly as the person would: a message starts a turn (Plan first applies if it is on), a line starting with / runs that command. Refused while a turn runs.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}},\"required\":[\"text\"]}",
    },
    .{
        .tool = .editor_answer,
        .read_only = false,
        .description = "Answer the open question card as picking options, typing under a question's \"Other…\" and pressing Submit would. `answers` has one item per question, in order: an option's label (or its 1-based number), a list of them (a multi-select question), or {\"pick\": label or list, \"words\": \"your own words\"}. Every question needs an answer, as Submit does.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"answers\":{\"type\":\"array\",\"items\":{}}},\"required\":[\"answers\"]}",
    },
    .{
        .tool = .editor_decide,
        .read_only = false,
        .description = "Press the open approval card's Allow once or Deny, or the plan card's Approve or Reject. `note` is the words typed under an approval card, which a Deny tells the agent. Approve is refused until the card's whole text was given to you (editor_status, or editor_transcript with detail: true): read it as what will run, whatever its title says. Never Always allow: that stays the person's click.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"verdict\":{\"type\":\"string\",\"enum\":[\"approve\",\"deny\"]},\"note\":{\"type\":\"string\"}},\"required\":[\"verdict\"]}",
    },
    .{
        .tool = .editor_stop,
        .read_only = false,
        .description = "Press Stop: interrupt the running turn.",
        .input_schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .tool = .editor_capture,
        .read_only = true,
        .description = "Write the editor window as it is drawn on screen to `path`, an absolute .png path, at its pixel size.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}",
    },
    .{
        .tool = .editor_dismiss,
        .read_only = false,
        .description = "Close the first-run tour bubble that sits over the chat, as the person's Esc or its close button does; it is remembered as seen. editor_status says when it is open. Refused when nothing is open.",
        .input_schema = "{\"type\":\"object\",\"properties\":{}}",
    },
};

/// Every tool's name, for the test that the agent's server lists none of them.
pub const names: [rows.len][]const u8 = blk: {
    var list: [rows.len][]const u8 = undefined;
    for (rows, 0..) |row, index| list[index] = @tagName(row.tool);
    break :blk list;
};

/// The `tools` array of the driver's `tools/list`.
pub fn writeToolList(out: *Stringify) Stringify.Error!void {
    try out.beginArray();
    for (rows) |row| {
        try out.beginObject();
        try out.objectField("name");
        try out.write(@tagName(row.tool));
        try out.objectField("description");
        try out.write(row.description);
        try out.objectField("inputSchema");
        try out.print("{s}", .{row.input_schema});
        try out.objectField("annotations");
        try out.beginObject();
        try out.objectField("readOnlyHint");
        try out.write(row.read_only);
        try out.endObject();
        try out.endObject();
    }
    try out.endArray();
}

/// One answer to one question: the options picked (labels or 1-based
/// numbers, as text) and the person's own words under its "Other…".
pub const Answer = struct {
    picks: []const []const u8 = &.{},
    words: []const u8 = "",
};

pub const Verdict = enum { approve, deny };

/// A call, read and checked against its schema; the strings live in the
/// request's arena.
pub const Call = union(Tool) {
    editor_status: void,
    editor_transcript: struct { since: u64 = 0, detail: bool = false },
    editor_send: struct { text: []const u8 },
    editor_answer: struct { answers: []const Answer },
    editor_decide: struct { verdict: Verdict, note: []const u8 = "" },
    editor_stop: void,
    editor_capture: struct { path: []const u8 },
    editor_dismiss: void,
};

fn fail(arena: std.mem.Allocator, problem: *[]const u8, comptime format: []const u8, format_args: anytype) CallError {
    problem.* = std.fmt.allocPrint(arena, format, format_args) catch return error.OutOfMemory;
    return error.InvalidParams;
}

/// Read `name`'s `arguments` into a `Call`; `error.UnknownTool` for a name
/// that is not a driver tool, `error.InvalidParams` with `problem` in words
/// for arguments that do not fit.
pub fn parse(arena: std.mem.Allocator, name: []const u8, arguments: ?std.json.ObjectMap, problem: *[]const u8) CallError!Call {
    const tool = std.meta.stringToEnum(Tool, name) orelse return error.UnknownTool;
    const map = arguments orelse std.json.ObjectMap.empty;
    switch (tool) {
        .editor_status => return .editor_status,
        .editor_stop => return .editor_stop,
        .editor_dismiss => return .editor_dismiss,
        .editor_transcript => {
            var since: u64 = 0;
            if (map.get("since")) |value| switch (value) {
                .integer => |number| {
                    if (number < 0) return fail(arena, problem, "\"since\" is an entry index, 0 or more", .{});
                    since = @intCast(number);
                },
                .null => {},
                else => return fail(arena, problem, "\"since\" must be an integer", .{}),
            };
            var detail = false;
            if (map.get("detail")) |value| switch (value) {
                .bool => |flag| detail = flag,
                .null => {},
                else => return fail(arena, problem, "\"detail\" must be true or false", .{}),
            };
            return .{ .editor_transcript = .{ .since = since, .detail = detail } };
        },
        .editor_send => {
            const text = try requiredString(arena, map, "text", problem);
            if (std.mem.trim(u8, text, " \t\r\n").len == 0) return fail(arena, problem, "\"text\" is empty: there is nothing to send", .{});
            if (text.len > max_text_bytes) return fail(arena, problem, "\"text\" is {d} bytes; the composer holds {d}", .{ text.len, max_text_bytes });
            return .{ .editor_send = .{ .text = text } };
        },
        .editor_answer => {
            const value = map.get("answers") orelse return fail(arena, problem, "missing required argument \"answers\"", .{});
            if (value != .array) return fail(arena, problem, "\"answers\" must be an array, one item per question", .{});
            const items = value.array.items;
            if (items.len == 0) return fail(arena, problem, "\"answers\" is empty: give one per question", .{});
            if (items.len > max_answers) return fail(arena, problem, "\"answers\" has {d} items; a card has at most {d} questions", .{ items.len, max_answers });
            const answers = try arena.alloc(Answer, items.len);
            for (items, answers, 1..) |item, *answer, number| {
                answer.* = try readAnswer(arena, item, number, problem);
            }
            return .{ .editor_answer = .{ .answers = answers } };
        },
        .editor_decide => {
            const text = try requiredString(arena, map, "verdict", problem);
            const verdict = std.meta.stringToEnum(Verdict, text) orelse
                return fail(arena, problem, "\"verdict\" is approve or deny, not \"{s}\"", .{text});
            const note = (try optionalString(arena, map, "note", problem)) orelse "";
            return .{ .editor_decide = .{ .verdict = verdict, .note = note } };
        },
        .editor_capture => {
            const path = try requiredString(arena, map, "path", problem);
            if (!std.fs.path.isAbsolute(path)) return fail(arena, problem, "\"path\" must be absolute: the editor runs in another folder", .{});
            if (!std.ascii.endsWithIgnoreCase(path, ".png")) return fail(arena, problem, "\"path\" must end in .png", .{});
            return .{ .editor_capture = .{ .path = path } };
        },
    }
}

fn requiredString(arena: std.mem.Allocator, map: std.json.ObjectMap, key: []const u8, problem: *[]const u8) CallError![]const u8 {
    return (try optionalString(arena, map, key, problem)) orelse fail(arena, problem, "missing required argument \"{s}\"", .{key});
}

fn optionalString(arena: std.mem.Allocator, map: std.json.ObjectMap, key: []const u8, problem: *[]const u8) CallError!?[]const u8 {
    const value = map.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        .null => null,
        else => fail(arena, problem, "\"{s}\" must be a string", .{key}),
    };
}

/// One item of `answers`: a label or number, a list of them, or
/// `{"pick": …, "words": "…"}`.
fn readAnswer(arena: std.mem.Allocator, item: std.json.Value, number: usize, problem: *[]const u8) CallError!Answer {
    switch (item) {
        .string, .integer, .array => return .{ .picks = try readPicks(arena, item, number, problem) },
        .object => |object| {
            var answer: Answer = .{};
            var it = object.iterator();
            while (it.next()) |field| {
                const key = field.key_ptr.*;
                if (std.mem.eql(u8, key, "pick") or std.mem.eql(u8, key, "picks")) {
                    answer.picks = try readPicks(arena, field.value_ptr.*, number, problem);
                } else if (std.mem.eql(u8, key, "words")) {
                    answer.words = switch (field.value_ptr.*) {
                        .string => |text| std.mem.trim(u8, text, " \t\r\n"),
                        .null => "",
                        else => return fail(arena, problem, "answer {d}: \"words\" must be a string", .{number}),
                    };
                } else return fail(arena, problem, "answer {d}: \"{s}\" is not a field of an answer (pick, words)", .{ number, key });
            }
            if (answer.picks.len == 0 and answer.words.len == 0) return fail(arena, problem, "answer {d} picks nothing and has no words", .{number});
            return answer;
        },
        else => return fail(arena, problem, "answer {d} must be a label, a list of labels, or {{\"pick\":…,\"words\":…}}", .{number}),
    }
}

fn readPicks(arena: std.mem.Allocator, value: std.json.Value, number: usize, problem: *[]const u8) CallError![]const []const u8 {
    switch (value) {
        .array => |array| {
            if (array.items.len > max_picks) return fail(arena, problem, "answer {d} picks {d} options; a question has at most {d}", .{ number, array.items.len, max_picks });
            const picks = try arena.alloc([]const u8, array.items.len);
            for (array.items, picks) |one, *pick| pick.* = try readPick(arena, one, number, problem);
            return picks;
        },
        else => {
            const picks = try arena.alloc([]const u8, 1);
            picks[0] = try readPick(arena, value, number, problem);
            return picks;
        },
    }
}

fn readPick(arena: std.mem.Allocator, value: std.json.Value, number: usize, problem: *[]const u8) CallError![]const u8 {
    return switch (value) {
        .string => |text| text,
        .integer => |option| try std.fmt.allocPrint(arena, "{d}", .{option}),
        else => fail(arena, problem, "answer {d}: an option is its label or its number", .{number}),
    };
}

/// **An option named by a pick**: its index among `labels`, matched by the
/// label as shown (any case), the label without " (Recommended)", or the
/// 1-based number; null when nothing matches.
pub fn findOption(labels: []const []const u8, pick: []const u8) ?usize {
    const wanted = std.mem.trim(u8, pick, " \t");
    if (std.fmt.parseInt(usize, wanted, 10)) |option| {
        if (option >= 1 and option <= labels.len) return option - 1;
        return null;
    } else |_| {}
    for (labels, 0..) |label, index| {
        if (std.ascii.eqlIgnoreCase(label, wanted)) return index;
        if (std.ascii.eqlIgnoreCase(withoutRecommended(label), wanted)) return index;
    }
    return null;
}

/// The suffix `ask_person` adds to the option it recommends.
pub const recommended_suffix = " (Recommended)";

fn withoutRecommended(label: []const u8) []const u8 {
    if (std.ascii.endsWithIgnoreCase(label, recommended_suffix)) return label[0 .. label.len - recommended_suffix.len];
    return label;
}

// ─── The driver file ─────────────────────────────────────────────────────────

/// The longest driver file read: three short fields.
pub const max_file_bytes: usize = 4096;

/// The driver's door, as the editor wrote it to its file.
pub const Endpoint = struct {
    port: u16,
    token: []const u8,
    pid: i64 = 0,
};

pub const EndpointError = error{
    /// The file is not `{port, token, pid}` (or is somebody else's).
    NotADriverFile,
};

/// Read `{port, token, pid}` from `bytes`; the strings live in `arena`.
pub fn parseEndpoint(arena: std.mem.Allocator, bytes: []const u8) EndpointError!Endpoint {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return error.NotADriverFile;
    if (parsed != .object) return error.NotADriverFile;
    const object = parsed.object;
    const port_value = object.get("port") orelse return error.NotADriverFile;
    const token_value = object.get("token") orelse return error.NotADriverFile;
    if (port_value != .integer or token_value != .string) return error.NotADriverFile;
    const port = std.math.cast(u16, port_value.integer) orelse return error.NotADriverFile;
    if (port == 0 or token_value.string.len == 0) return error.NotADriverFile;
    const pid: i64 = if (object.get("pid")) |value| (if (value == .integer) value.integer else 0) else 0;
    return .{ .port = port, .token = token_value.string, .pid = pid };
}

/// **Whether `file` would be inside `folder`**: by their real paths when the
/// folders exist (a link into the project is inside it), else as written.
/// The driver file never is: the agent can read and write the project.
pub fn isInside(io: std.Io, folder: []const u8, file: []const u8) bool {
    var folder_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var parent_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_folder = realDir(io, folder, &folder_buffer) orelse folder;
    const parent = std.fs.path.dirname(file) orelse return false;
    const real_parent = realDir(io, parent, &parent_buffer) orelse parent;
    return within(real_folder, real_parent);
}

/// `path` is `folder` or below it.
pub fn within(folder: []const u8, path: []const u8) bool {
    const root = std.mem.trimEnd(u8, folder, "/\\");
    if (path.len < root.len) return false;
    const head = path[0..root.len];
    const same = if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(head, root) else std.mem.eql(u8, head, root);
    if (!same) return false;
    return path.len == root.len or path[root.len] == '/' or path[root.len] == '\\';
}

fn realDir(io: std.Io, path: []const u8, buffer: []u8) ?[]const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return null;
    defer dir.close(io);
    const length = dir.realPath(io, buffer) catch return null;
    return buffer[0..length];
}

/// The budget every default answer of a driver tool is held to.
pub const ceiling = answer_budget.ceiling;

test {
    _ = @import("driver_tools_tests.zig");
}
