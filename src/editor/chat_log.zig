//! **The chat is there again when a project reopens** (docs/EDITOR.md).
//! The agent's CLI remembers the conversation; what the person read of it was
//! only ever in the pane. The pane writes its entries to `.zigame/chat.jsonl`,
//! one JSON object a line, when a message is sent, when a turn ends, now and
//! then while a long one runs, and when the project closes. Opening the
//! project puts them back, whichever CLI it uses.
//!
//! - **What was said and done is kept**: messages, replies, notes, tool calls,
//!   pictures, reasoning, checklists and checkpoints. An answered card is a
//!   note by then. A card still open, or one about a moment (a console, a play
//!   session's changes, a recording), belongs to the session that drew it and
//!   is left out.
//! - **Bounded**: the newest `max_entries` entries and `max_pictures` pictures,
//!   long tool output cut. A picture is its thumbnail, a file of its own in
//!   `.zigame/chat/`.
//! - **A stranger's file is hostile**: read only once the project is trusted,
//!   never past `max_file_bytes`, a line that does not read is passed over, and
//!   a picture is named by sixteen hex digits or not at all.
const std = @import("std");
const ds = @import("dvui_ds");
const chat_images = @import("chat_images.zig");
const conversation = @import("conversation.zig");
const json_depth = @import("../util/json_depth.zig");
const png = @import("../image/png.zig");
const Project = @import("../project/project.zig").Project;
const log = @import("../util/log.zig").scoped(.chat);

const Allocator = std.mem.Allocator;
const Conversation = conversation.Conversation;

pub const file = ".zigame/chat.jsonl";
/// The pictures' folder.
pub const pictures_dir = ".zigame/chat";

pub const max_entries: usize = 600;
pub const max_pictures: usize = 60;
pub const max_file_bytes: usize = 16 * 1024 * 1024;
/// Bytes kept of a message or a reply, and of a tool's output.
pub const max_text_bytes: usize = 64 * 1024;
pub const max_details_bytes: usize = 4 * 1024;

/// What the first line says.
const Head = struct {
    zigame_chat: u32,
    /// The last turn's number, so the next one counts on.
    turn: u32 = 0,
};
const version: u32 = 1;

/// The note in place of what came before the newest `max_entries`.
pub const cut_note = "Earlier messages are not shown. The agent still has its own record of them.";

/// One entry, one line.
const Line = struct {
    is: enum { user, reply, note, tool, picture, thinking, checklist, checkpoint },
    /// The words; a tool's output, a picture's caption, a checkpoint's label.
    text: ?[]const u8 = null,
    /// A tool's name, a thought's title, a picture's file.
    name: ?[]const u8 = null,
    /// A tool's summary, a picture's few words.
    summary: ?[]const u8 = null,
    /// A note that is an answer (`conversation.System.answer`), and to what.
    answer: ?bool = null,
    question: ?[]const u8 = null,
    path: ?[]const u8 = null,
    status: ?conversation.ToolStatus = null,
    items: ?[]const conversation.TodoItem = null,
    turn: ?u32 = null,
    files: ?u32 = null,
    changes: ?@FieldType(conversation.Checkpoint, "changes") = null,
};

/// Write the conversation, unless the person has said nothing in it: a
/// project opened and closed keeps the chat it had.
pub fn save(allocator: Allocator, project: *const Project, convo: *const Conversation, turn: u32) void {
    if (!project.side_files or !spokenIn(convo)) return;
    const text = encode(allocator, convo, turn) catch |err| return log.warn("the chat was not saved: {s}", .{@errorName(err)});
    defer allocator.free(text);
    project.writeFile(file, text) catch |err| log.warn("{s} not written: {s}", .{ file, @errorName(err) });
}

/// Take the saved chat away (`/clear`).
pub fn forget(allocator: Allocator, project: *const Project) void {
    if (!project.side_files) return;
    if (project.exists(file)) project.writeFile(file, "") catch |err| log.warn("{s} not cleared: {s}", .{ file, @errorName(err) });
    prunePictures(allocator, project, &.{});
}

/// Keep a picture's thumbnail beside the chat: its name, in `arena`, or "".
/// Named by its pixels, so one picture shown twice is one file.
pub fn keepPicture(arena: Allocator, allocator: Allocator, project: *const Project, picture: chat_images.Picture) []const u8 {
    if (!project.side_files) return "";
    var hasher = std.hash.Wyhash.init(picture.width);
    hasher.update(picture.rgba);
    const name = std.fmt.allocPrint(arena, "{x:0>16}", .{hasher.final()}) catch return "";
    var buffer: [64]u8 = undefined;
    const path = picturePath(&buffer, name);
    if (project.exists(path)) return name;
    const bytes = png.encodeRgbaOptions(allocator, picture.width, picture.height, picture.rgba, .{ .compression = .level_1 }) catch return "";
    defer allocator.free(bytes);
    project.writeFile(path, bytes) catch |err| {
        log.warn("{s} not written: {s}", .{ path, @errorName(err) });
        return "";
    };
    return name;
}

/// Put the saved chat into `convo`; the last turn's number (0: nothing was).
pub fn restore(allocator: Allocator, project: *const Project, convo: *Conversation) u32 {
    const text = project.readFile(allocator, file, max_file_bytes) catch return 0;
    defer allocator.free(text);
    return decode(allocator, project, convo, text) catch |err| blk: {
        log.warn("the saved chat was not read to its end: {s}", .{@errorName(err)});
        break :blk 0;
    };
}

fn spokenIn(convo: *const Conversation) bool {
    for (convo.entries.items) |entry| if (entry == .user) return true;
    return false;
}

// ─── Writing ─────────────────────────────────────────────────────────────

fn encode(allocator: Allocator, convo: *const Conversation, turn: u32) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;
    const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    try std.json.Stringify.value(Head{ .zigame_chat = version, .turn = turn }, options, writer);
    try writer.writeByte('\n');
    const entries = convo.entries.items;
    var first: usize = entries.len;
    var kept: usize = 0;
    while (first > 0 and kept < max_entries) {
        first -= 1;
        if (lineOf(&entries[first]) != null) kept += 1;
    }
    const cut = for (entries[0..first]) |*entry| {
        if (lineOf(entry) != null) break true;
    } else false;
    if (cut) {
        try std.json.Stringify.value(Line{ .is = .note, .text = cut_note }, options, writer);
        try writer.writeByte('\n');
    }
    for (entries[first..]) |*entry| {
        const line = lineOf(entry) orelse continue;
        try std.json.Stringify.value(line, options, writer);
        try writer.writeByte('\n');
    }
    return out.toOwnedSlice();
}

/// An entry as a line (its strings borrowed), or null for one that stays in
/// its own session.
fn lineOf(entry: *const conversation.Entry) ?Line {
    return switch (entry.*) {
        .user => |user| .{ .is = .user, .text = head(user.text, max_text_bytes) },
        .assistant => |*assistant| if (assistant.text.len == 0) null else .{ .is = .reply, .text = head(assistant.text, max_text_bytes) },
        .system => |system| .{
            .is = .note,
            .text = head(system.text, max_text_bytes),
            .answer = if (system.answer) true else null,
            .question = if (system.question.len > 0) head(system.question, max_text_bytes) else null,
        },
        .tool => |tool| .{
            .is = .tool,
            .name = tool.name,
            .summary = tool.summary,
            .path = if (tool.path.len > 0) tool.path else null,
            .status = tool.status,
            .text = if (tool.details.len > 0) head(tool.details, max_details_bytes) else null,
        },
        .screenshot => |picture| .{ .is = .picture, .text = picture.caption, .name = if (picture.kept.len > 0) picture.kept else null, .summary = if (picture.label.len > 0) picture.label else null },
        .thinking => |thinking| .{ .is = .thinking, .name = thinking.title, .text = head(thinking.body, max_text_bytes) },
        .todo => |todo| .{ .is = .checklist, .items = todo.items },
        .checkpoint => |checkpoint| .{ .is = .checkpoint, .text = checkpoint.label, .turn = checkpoint.turn, .files = checkpoint.files_changed, .changes = checkpoint.changes },
        .plan => |plan| .{ .is = .reply, .text = head(plan.body, max_text_bytes) },
        .err => |err| .{ .is = .note, .text = head(err.message, max_text_bytes) },
        .approval, .question, .console, .play_changes, .test_run, .events, .recording, .history_confirm, .comparison, .perf_warning => null,
    };
}

/// The first `most` bytes of `text`, never half a character.
fn head(text: []const u8, most: usize) []const u8 {
    if (text.len <= most) return text;
    var end = most;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

// ─── Reading ─────────────────────────────────────────────────────────────

fn decode(allocator: Allocator, project: *const Project, convo: *Conversation, text: []const u8) !u32 {
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var rows = std.mem.splitScalar(u8, text, '\n');
    const first = std.json.parseFromSliceLeaky(Head, scratch, rows.first(), .{ .ignore_unknown_fields = true }) catch return 0;
    if (first.zigame_chat != version) return 0;

    var lines: std.ArrayList(Line) = .empty;
    var pictures: usize = 0;
    while (rows.next()) |row| {
        if (row.len == 0 or json_depth.exceeds(row, json_depth.max_depth)) continue;
        const line = std.json.parseFromSliceLeaky(Line, convo.arena.allocator(), row, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (line.is == .picture) pictures += 1;
        try lines.append(scratch, line);
    }
    const list = lines.items[lines.items.len -| (max_entries + 1)..];
    var shown: std.ArrayList([]const u8) = .empty;
    for (list) |line| {
        if (line.is == .picture) {
            defer pictures -= 1;
            if (pictures <= max_pictures) if (openPicture(allocator, project, convo, line)) |entry| {
                try convo.append(entry);
                try shown.append(scratch, entry.screenshot.kept);
                continue;
            };
        }
        try convo.append(entryOf(line));
    }
    prunePictures(allocator, project, shown.items);
    return first.turn;
}

/// No entry gets its provider's id back: a resumed Codex counts its items from
/// the start again, and would write over an old card.
fn entryOf(line: Line) conversation.Entry {
    const text = line.text orelse "";
    return switch (line.is) {
        .user => .{ .user = .{ .text = text } },
        .reply => .{ .assistant = .{ .text = text, .visible = text.len, .streaming = false } },
        // A picture whose file is gone is still named.
        .note, .picture => .{ .system = .{ .text = text, .answer = line.answer orelse false, .question = line.question orelse "" } },
        .tool => .{
            .tool = .{
                .name = line.name orelse "",
                .summary = line.summary orelse "",
                // What ran when the project closed never came back.
                .status = if (line.status == null or line.status.? == .running) .failed else line.status.?,
                .details = text,
                .path = line.path orelse "",
            },
        },
        .thinking => .{ .thinking = .{ .id = "", .title = line.name orelse "", .body = text } },
        .checklist => .{ .todo = .{ .id = "", .items = line.items orelse &.{} } },
        .checkpoint => .{ .checkpoint = .{ .label = text, .turn = line.turn orelse 0, .files_changed = line.files orelse 0, .changes = line.changes orelse .{} } },
    };
}

fn openPicture(allocator: Allocator, project: *const Project, convo: *Conversation, line: Line) ?conversation.Entry {
    const name = line.name orelse return null;
    if (!isPictureName(name)) return null;
    var buffer: [64]u8 = undefined;
    const bytes = project.readFile(allocator, picturePath(&buffer, name), chat_images.max_png_bytes) catch return null;
    defer allocator.free(bytes);
    var picture = chat_images.decode(allocator, bytes) catch return null;
    defer picture.deinit(allocator);
    const arena = convo.arena.allocator();
    // A copy no larger than a thumbnail, whatever the file holds.
    const thumb = chat_images.thumbnail(arena, picture, chat_images.max_thumbnail_side) catch return null;
    return .{ .screenshot = .{
        .caption = line.text orelse "",
        .label = line.summary orelse "",
        .image = ds.Source.pixels(thumb.rgba, thumb.width, thumb.height),
        .kept = name,
    } };
}

// ─── The pictures' folder ────────────────────────────────────────────────

fn picturePath(buffer: *[64]u8, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, pictures_dir ++ "/{s}.png", .{name}) catch unreachable;
}

fn isPictureName(name: []const u8) bool {
    if (name.len != 16) return false;
    for (name) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return false;
    return true;
}

/// Delete the kept pictures the chat no longer shows.
fn prunePictures(allocator: Allocator, project: *const Project, shown: []const []const u8) void {
    const path = project.resolveForWrite(allocator, pictures_dir) catch return;
    defer allocator.free(path);
    const io = @import("../util/blocking_io.zig").io();
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var gone: std.ArrayList([16]u8) = .empty;
    defer gone.deinit(allocator);
    var files = dir.iterate();
    next: while (files.next(io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".png")) continue;
        const name = entry.name[0 .. entry.name.len - ".png".len];
        if (!isPictureName(name)) continue;
        for (shown) |one| if (std.mem.eql(u8, one, name)) continue :next;
        gone.append(allocator, name[0..16].*) catch return;
    }
    for (gone.items) |name| {
        var buffer: [20]u8 = undefined;
        dir.deleteFile(io, std.fmt.bufPrint(&buffer, "{s}.png", .{name}) catch continue) catch {};
    }
}

test {
    _ = @import("chat_log_tests.zig");
}
