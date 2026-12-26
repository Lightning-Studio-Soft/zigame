//! **The person's door to a lane's worker**:
//! what the editor sends when the person edits inside
//! a lane's view. It rides the worker's standard input, the control door only
//! the editor holds, never its MCP endpoint, which is the agent's. So an edit
//! here is the person's by construction: it opens no agent window, it lands
//! on the lane's own edit trail, and the agent working in that copy is told
//! on its next call (docs/HISTORY.md → "The edit trail").
//!
//! One line each, `person <json>`, run in order on the worker's own thread:
//!
//! - `{"seq":N,"do":"call","tool":"set_component","arguments":{…}}`: one op,
//!   as the MCP tool of that name with the person's table (`Session.ops()`)
//!   and `Context.person`; `"quiet":true` is a drag's preview, never answered.
//! - `{"seq":N,"do":"trail","edit":{…}}`: an entry on the lane's trail
//!   (`edit_trail.PersonEdit`).
//! - `{"seq":N,"do":"checkpoint","caption":"…"}`: the person's `edit:`
//!   checkpoint in the lane's folder.
//! - `{"seq":N,"do":"undo"}`, `{"seq":N,"do":"redo"}`: the lane's Undo and
//!   Redo (never MCP tools), told on its trail as on main.
//! - `{"seq":N,"do":"scene","path":"…"}`: the lane's world written to that
//!   file as its scene document, for the editor's copy of it.
//!
//! Answers, one line each on standard output: `{"reply":{"seq":N,"ok":…,
//! "text":"…"}}` (a scene's adds `"scene"`, the open scene's path, and
//! `"revision"`), and `{"revision":R,"playing":b}` whenever the world moved,
//! at most every `revision_every_ms`.
const std = @import("std");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const checkpoint_ops = @import("../ops/checkpoint_ops.zig");
const tools = @import("../mcp/tools.zig");
const edit_trail = @import("../ops/edit_trail.zig");
const edit_trail_ops = @import("../ops/edit_trail_ops.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Stringify = std.json.Stringify;
const Session = ops_mod.Session;
const log = std.log.scoped(.lanes);

/// What starts a person's line on the worker's standard input.
pub const prefix = "person ";
/// The longest control line a worker reads; a longer one is skipped whole.
pub const max_line_bytes: usize = 256 * 1024;
/// How often at most a worker says its world moved.
pub const revision_every_ms: i64 = 100;

pub const Do = enum { call, trail, checkpoint, undo, redo, scene };

/// One line, as the worker reads it.
pub const Request = struct {
    seq: u64 = 0,
    do: Do,
    tool: []const u8 = "",
    arguments: ?std.json.Value = null,
    quiet: bool = false,
    edit: ?edit_trail.PersonEdit = null,
    caption: []const u8 = "",
    path: []const u8 = "",
};

/// One answer, as the editor reads it.
pub const Reply = struct {
    seq: u64 = 0,
    ok: bool = true,
    text: []const u8 = "",
    /// A scene's: the open scene's project-relative path, and the world's
    /// revision as written.
    scene: []const u8 = "",
    revision: u64 = 0,
};

/// A worker's word that its world moved.
pub const Moved = struct {
    revision: u64,
    playing: bool = false,
};

// ─── The editor's side: the lines ──────────────────────────────────────────

/// `person {"seq":…,"do":"call",…}` and a newline (caller frees).
pub fn callLine(allocator: Allocator, seq: u64, tool: []const u8, arguments_json: []const u8, quiet: bool) error{OutOfMemory}![]u8 {
    var out: Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var json: Stringify = .{ .writer = &out.writer };
    writeCall(&out.writer, &json, seq, tool, arguments_json, quiet) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

fn writeCall(writer: *Writer, json: *Stringify, seq: u64, tool: []const u8, arguments_json: []const u8, quiet: bool) Writer.Error!void {
    try writer.writeAll(prefix);
    try json.beginObject();
    try json.objectField("seq");
    try json.write(seq);
    try json.objectField("do");
    try json.write("call");
    try json.objectField("tool");
    try json.write(tool);
    try json.objectField("arguments");
    try json.print("{s}", .{if (arguments_json.len == 0) "{}" else arguments_json});
    if (quiet) {
        try json.objectField("quiet");
        try json.write(true);
    }
    try json.endObject();
    try writer.writeByte('\n');
}

/// `person {"seq":…,"do":"trail","edit":{…}}` and a newline (caller frees).
pub fn trailLine(allocator: Allocator, seq: u64, edit: edit_trail.PersonEdit) error{OutOfMemory}![]u8 {
    return line(allocator, .{ .seq = seq, .do = .trail, .edit = edit });
}

/// `person {"seq":…,"do":"checkpoint","caption":"…"}` and a newline.
pub fn checkpointLine(allocator: Allocator, seq: u64, caption: []const u8) error{OutOfMemory}![]u8 {
    return line(allocator, .{ .seq = seq, .do = .checkpoint, .caption = caption });
}

/// `undo` or `redo`.
pub fn historyLine(allocator: Allocator, seq: u64, redo: bool) error{OutOfMemory}![]u8 {
    return line(allocator, .{ .seq = seq, .do = if (redo) .redo else .undo });
}

/// The lane's world into `path`.
pub fn sceneLine(allocator: Allocator, seq: u64, path: []const u8) error{OutOfMemory}![]u8 {
    return line(allocator, .{ .seq = seq, .do = .scene, .path = path });
}

fn line(allocator: Allocator, request: Request) error{OutOfMemory}![]u8 {
    var out: Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    out.writer.writeAll(prefix) catch return error.OutOfMemory;
    Stringify.value(request, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// A line a worker wrote after it served: an answer, or its world moving.
pub const Said = union(enum) {
    reply: Reply,
    moved: Moved,
};

/// Read one line a worker wrote (strings in `arena`); null for anything else.
pub fn parseSaid(arena: Allocator, text: []const u8) ?Said {
    if (std.mem.startsWith(u8, text, "{\"reply\":")) {
        const Wrapped = struct { reply: Reply };
        const parsed = std.json.parseFromSliceLeaky(Wrapped, arena, text, .{ .ignore_unknown_fields = true }) catch return null;
        return .{ .reply = parsed.reply };
    }
    if (std.mem.startsWith(u8, text, "{\"revision\":")) {
        const parsed = std.json.parseFromSliceLeaky(Moved, arena, text, .{ .ignore_unknown_fields = true }) catch return null;
        return .{ .moved = parsed };
    }
    return null;
}

// ─── The worker's side ─────────────────────────────────────────────────────

/// The person's lines a worker has read and not yet run. The control thread
/// pushes; the worker's loop runs them in order (`run`).
pub const Door = struct {
    allocator: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    queue: std.ArrayList([]u8) = .empty,
    /// What the editor was last told of the world.
    told_revision: u64 = 0,
    told_playing: bool = false,
    told_at_ms: i64 = 0,

    pub fn deinit(self: *Door) void {
        for (self.queue.items) |text| self.allocator.free(text);
        self.queue.deinit(self.allocator);
    }

    /// The control thread: one `person …` line's JSON.
    pub fn push(self: *Door, json: []const u8) void {
        const copy = self.allocator.dupe(u8, json) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.queue.append(self.allocator, copy) catch self.allocator.free(copy);
    }

    fn take(self: *Door) ?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.queue.items.len == 0) return null;
        return self.queue.orderedRemove(0);
    }

    /// The worker's loop: every line waiting, in order, each answered on `out`.
    /// True when there was any.
    pub fn run(self: *Door, session: *Session, out: *Writer) bool {
        var ran = false;
        while (self.take()) |json| {
            defer self.allocator.free(json);
            var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
            defer arena_state.deinit();
            runOne(arena_state.allocator(), session, json, out) catch |err| log.warn("worker: a person's line not run: {s}", .{@errorName(err)});
            ran = true;
        }
        if (ran) out.flush() catch {};
        return ran;
    }

    /// After a pass of the loop: say the world moved. `throttle` (a loop that
    /// comes round again by itself, drawing frames) says it at most every
    /// `revision_every_ms`; a loop about to block says it now, or the last
    /// move would wait for the next call.
    pub fn tellRevision(self: *Door, session: *Session, out: *Writer, throttle: bool) void {
        const revision = session.world.write_revision;
        const playing = session.play_state != .stopped;
        if (revision == self.told_revision and playing == self.told_playing) return;
        const now = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
        if (throttle and now - self.told_at_ms < revision_every_ms and playing == self.told_playing) return;
        self.told_revision = revision;
        self.told_playing = playing;
        self.told_at_ms = now;
        out.print("{{\"revision\":{d},\"playing\":{}}}\n", .{ revision, playing }) catch return;
        out.flush() catch {};
    }
};

fn runOne(arena: Allocator, session: *Session, json: []const u8, out: *Writer) !void {
    const request = std.json.parseFromSliceLeaky(Request, arena, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch {
        return writeReply(out, .{ .ok = false, .text = "a person's line the worker cannot read" });
    };
    var reply: Reply = .{ .seq = request.seq };
    switch (request.do) {
        .call => {
            call(arena, session, request, &reply);
            if (request.quiet) return;
        },
        .trail => {
            const edit = request.edit orelse return writeReply(out, .{ .seq = request.seq, .ok = false, .text = "trail: no edit" });
            edit_trail_ops.recordPerson(session, edit);
        },
        .checkpoint => {
            const made = session.ops().checkpoint(arena, .{ .summary = request.caption, .kind = .direct_edit }) catch |err| {
                reply.ok = false;
                reply.text = @errorName(err);
                return writeReply(out, reply);
            };
            reply.text = if (made.commit.len == 0) "nothing to commit" else made.commit;
        },
        .undo, .redo => history(arena, session, request.do == .redo, &reply),
        .scene => {
            const bytes = session.ops().sceneJson(arena) catch |err| {
                reply.ok = false;
                reply.text = @errorName(err);
                return writeReply(out, reply);
            };
            std.Io.Dir.cwd().writeFile(session.io, .{ .sub_path = request.path, .data = bytes }) catch |err| {
                reply.ok = false;
                reply.text = @errorName(err);
                return writeReply(out, reply);
            };
            reply.scene = session.scene_path orelse "";
            reply.revision = session.world.write_revision;
        },
    }
    return writeReply(out, reply);
}

/// One op as its MCP tool, the person's: their table, no agent window, no
/// note taken, no reminder counted.
fn call(arena: Allocator, session: *Session, request: Request, reply: *Reply) void {
    const arguments: ?std.json.ObjectMap = if (request.arguments) |value| switch (value) {
        .object => |object| object,
        else => null,
    } else null;
    var document: Writer.Allocating = .init(arena);
    var json: Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    tools.call(.{
        .arena = arena,
        .io = session.io,
        .ops = session.ops(),
        .project_dir = session.project.root,
        .person = true,
    }, request.tool, arguments, &json, &problem) catch |err| {
        reply.ok = false;
        reply.text = if (problem.len > 0) problem else @errorName(err);
        return;
    };
    const answer = std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{}) catch return;
    if (answer != .object) return;
    if (answer.object.get("isError")) |flag| reply.ok = !(flag == .bool and flag.bool);
    const content = answer.object.get("content") orelse return;
    if (content != .array or content.array.items.len == 0) return;
    const first = content.array.items[0];
    if (first != .object) return;
    if (first.object.get("text")) |text| if (text == .string) {
        reply.text = text.string;
    };
}

fn history(arena: Allocator, session: *Session, redo: bool, reply: *Reply) void {
    var caption_buffer: [160]u8 = undefined;
    var aside: checkpoint_ops.Aside = .{};
    const caption = if (redo) blk: {
        const result = session.redoLastUndo(arena) catch |err| {
            reply.ok = false;
            reply.text = switch (err) {
                error.NotAnUndo => "Nothing to redo",
                error.WorkingTreeDirty => "Save or undo your edits first, then redo",
                error.FileInTheWay => checkpoint_ops.in_the_way_of_redo,
                else => "Redo failed",
            };
            return;
        };
        aside = result.aside;
        break :blk std.fmt.bufPrint(&caption_buffer, "Redid {s}", .{result.caption()}) catch "Redid";
    } else blk: {
        const result = session.undoLastCheckpoint(arena) catch |err| {
            reply.ok = false;
            reply.text = switch (err) {
                error.NotAnAgentCheckpoint => "Nothing to undo",
                error.FileInTheWay => checkpoint_ops.in_the_way_of_undo,
                else => "Undo failed",
            };
            return;
        };
        aside = result.aside;
        break :blk std.fmt.bufPrint(&caption_buffer, "Undid {s}", .{result.caption()}) catch "Undid";
    };
    edit_trail_ops.recordPerson(session, .{ .caption = caption, .kind = .history });
    reply.text = (if (aside.id.len == 0)
        arena.dupe(u8, caption)
    else
        std.fmt.allocPrint(arena, "{s}. Kept aside as {s}: {s}", .{ caption, aside.id, aside.note })) catch "";
}

fn writeReply(out: *Writer, reply: Reply) !void {
    try out.writeAll("{\"reply\":");
    try Stringify.value(reply, .{}, out);
    try out.writeAll("}\n");
}

test {
    _ = @import("person_door_tests.zig");
}
