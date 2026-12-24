//! **What Blender's jobs came to** (docs/ASSETS.md → "Side by side"). A job
//! whose call was answered when it started has nobody waiting for its end, so
//! it is told twice:
//!
//! - **`News`**: one short line on the agent's next answer, whatever tool that
//!   is (`mcp/tools.zig` → `Context.job_note`). The owner thread adds, the MCP
//!   server's connections take, so it has a lock of its own and allocates
//!   nothing under it.
//! - **`Reports`**: the last jobs whole, for `blender_status` with the job's
//!   number. Owner thread.
const std = @import("std");
const api = @import("api.zig");
const bridge = @import("../blender/bridge.zig");
const scripts = @import("../blender/scripts.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const News = struct {
    /// Lines kept until they are told; past them the oldest goes (it is still
    /// in `Reports`).
    pub const max_lines = 16;
    /// Longest line: one that failed, and who stands there without its model.
    pub const max_line_bytes = 600;

    const Line = struct { bytes: [max_line_bytes]u8 = undefined, len: usize = 0 };

    guard: std.atomic.Mutex = .unlocked,
    lines: [max_lines]Line = @splat(.{}),
    count: usize = 0,

    fn lock(self: *News) void {
        while (!self.guard.tryLock()) std.atomic.spinLoopHint();
    }

    /// Owner thread: something to tell.
    pub fn add(self: *News, text: []const u8) void {
        self.lock();
        defer self.guard.unlock();
        if (self.count == max_lines) {
            std.mem.copyForwards(Line, self.lines[0 .. max_lines - 1], self.lines[1..max_lines]);
            self.count -= 1;
        }
        const slot = &self.lines[self.count];
        slot.len = cut(text, max_line_bytes).len;
        @memcpy(slot.bytes[0..slot.len], text[0..slot.len]);
        @atomicStore(usize, &self.count, self.count + 1, .monotonic);
    }

    /// Any thread: everything not told yet as one note, told from now on; null
    /// when there is nothing.
    pub fn take(self: *News, arena: Allocator) error{OutOfMemory}!?[]const u8 {
        if (@atomicLoad(usize, &self.count, .monotonic) == 0) return null;
        var lines: [max_lines]Line = undefined;
        const count = blk: {
            self.lock();
            defer self.guard.unlock();
            const count = self.count;
            @memcpy(lines[0..count], self.lines[0..count]);
            @atomicStore(usize, &self.count, 0, .monotonic);
            break :blk count;
        };
        if (count == 0) return null;
        var text: Writer.Allocating = .init(arena);
        text.writer.writeAll("[blender] ") catch return error.OutOfMemory;
        for (lines[0..count], 0..) |*told, index| {
            if (index > 0) text.writer.writeAll(" ") catch return error.OutOfMemory;
            text.writer.writeAll(told.bytes[0..told.len]) catch return error.OutOfMemory;
        }
        return text.written();
    }
};

/// `text` in at most `most` bytes, never half a character.
pub fn cut(text: []const u8, most: usize) []const u8 {
    if (text.len <= most) return text;
    var end = most;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

pub const Report = struct {
    arena: *std.heap.ArenaAllocator,
    job: api.BlenderJob,

    pub fn deinit(self: *Report) void {
        api.freeArena(self.arena);
        self.* = undefined;
    }
};

/// The last jobs that ended after their call was answered, oldest first.
pub const Reports = struct {
    pub const most = 24;

    list: std.ArrayList(Report) = .empty,

    /// Keep a copy of `job`; memory short, it is only not listed.
    pub fn add(self: *Reports, allocator: Allocator, job: api.BlenderJob) void {
        const arena = api.newArena(allocator) catch return;
        const kept = copy(arena.allocator(), job) catch return api.freeArena(arena);
        if (self.list.items.len == most) {
            var oldest = self.list.orderedRemove(0);
            oldest.deinit();
        }
        self.list.append(allocator, .{ .arena = arena, .job = kept }) catch api.freeArena(arena);
    }

    pub fn deinit(self: *Reports, allocator: Allocator) void {
        for (self.list.items) |*report| report.deinit();
        self.list.deinit(allocator);
        self.* = .{};
    }
};

/// `job` with strings of `arena`'s.
pub fn copy(arena: Allocator, job: api.BlenderJob) error{OutOfMemory}!api.BlenderJob {
    var kept = job;
    kept.what = try arena.dupe(u8, job.what);
    kept.file = try arena.dupe(u8, job.file);
    kept.asset_path = try arena.dupe(u8, job.asset_path);
    kept.to = try arena.dupe(u8, job.to);
    kept.result_json = try arena.dupe(u8, job.result_json);
    kept.problem = try arena.dupe(u8, job.problem);
    return kept;
}

/// **The line for a job that ended**: "Job 3, rock, is done (1.9 s):
/// assets/models/rock.glb, 1422 triangles, 0.73 x 0.58 x 0.69 m." `arena`'s.
pub fn line(arena: Allocator, job: api.BlenderJob) error{OutOfMemory}![]const u8 {
    var text: Writer.Allocating = .init(arena);
    writeLine(arena, &text.writer, job) catch return error.OutOfMemory;
    return text.written();
}

fn writeLine(arena: Allocator, out: *Writer, job: api.BlenderJob) Writer.Error!void {
    const seconds = @as(f64, @floatFromInt(job.milliseconds)) / 1000.0;
    try out.print("Job {d}, ", .{job.id});
    switch (job.state) {
        .waiting => return out.print("{s} on {s}, waits its turn.", .{ job.what, job.file }),
        .working => return out.print("{s} on {s}, works ({d:.1} s so far).", .{ job.what, job.file, seconds }),
        .stopped => return out.print("{s} on {s}, was stopped.", .{ job.what, job.file }),
        .failed => return out.print("{s} on {s}, FAILED ({d:.1} s): {s}.", .{ job.what, job.file, seconds, std.mem.trimEnd(u8, cut(job.problem, 240), ". \n") }),
        .done => {},
    }
    // What the stage wrote itself, before what its file is exported to.
    const made = if (job.to.len > 0) job.to else if (job.asset_path.len > 0) job.asset_path else job.file;
    try out.print("{s}, is done ({d:.1} s): {s}", .{ job.what, seconds, made });
    try writeNumbers(arena, out, job.result_json);
    if (job.problem.len > 0) try out.print(", but no .glb: {s}", .{std.mem.trimEnd(u8, cut(job.problem, 160), ". \n")});
    try out.writeAll(".");
    if (scripts.stage(job.what)) |stage| {
        if (stage.answers) try out.print(" Its answer: blender_status {{\"job\": {d}}}.", .{job.id});
    }
}

/// What a stage's answer says that the next call may need: how many triangles,
/// how big in the engine's own axes, its clips.
fn writeNumbers(arena: Allocator, out: *Writer, result_json: []const u8) Writer.Error!void {
    if (result_json.len == 0) return;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, result_json, .{}) catch return;
    if (value != .object) return;
    const object = value.object;
    if (object.get("triangles")) |triangles| if (triangles == .integer) try out.print(", {d} triangles", .{triangles.integer});
    if (object.get("size")) |size| {
        if (size == .array and size.array.items.len == 3) {
            // Blender's z is up; the engine's is y.
            const axes = size.array.items;
            try out.writeAll(", ");
            try writeMetres(out, axes[0]);
            try out.writeAll(" x ");
            try writeMetres(out, axes[2]);
            try out.writeAll(" x ");
            try writeMetres(out, axes[1]);
            try out.writeAll(" m");
        }
    } else if (object.get("height")) |height| {
        try out.writeAll(", ");
        try writeMetres(out, height);
        try out.writeAll(" m tall");
    }
    if (object.get("clips")) |clips| if (clips == .array and clips.array.items.len > 0) {
        for (clips.array.items, 0..) |clip, index| {
            const name = switch (clip) {
                .object => |fields| fields.get("name") orelse continue,
                else => clip,
            };
            if (name != .string) continue;
            try out.print("{s}{s}", .{ if (index == 0) ", clips " else " ", name.string });
        }
    };
}

fn writeMetres(out: *Writer, value: std.json.Value) Writer.Error!void {
    switch (value) {
        .float => |metres| try out.print("{d:.2}", .{metres}),
        .integer => |metres| try out.print("{d}", .{metres}),
        else => try out.writeAll("?"),
    }
}

/// Why the run `answer` made nothing when Blender ended by itself: the line of
/// whoever knew. When nobody did, how Blender ended, and the last line it
/// printed as no more than that: it may be about a sound card. `arena`'s, or
/// the answer's own.
pub fn whyNot(arena: Allocator, answer: api.BlenderRunResult) []const u8 {
    const last = lastWords(answer.stderr, answer.stdout);
    // The connected window ends nothing, and says itself what went wrong.
    if (answer.mode == .window or answer.exit_code == 0 or answer.exit_code == script_raised or isPythonsLine(last)) return last;
    if (std.mem.eql(u8, last, said_nothing)) return std.fmt.allocPrint(arena, "Blender ended with exit {d} and said nothing", .{answer.exit_code}) catch last;
    return std.fmt.allocPrint(arena, "Blender ended with exit {d}. The last line it printed: {s}", .{ answer.exit_code, last }) catch last;
}

/// The exit code of a Blender whose script raised.
const script_raised = std.fmt.parseInt(i32, bridge.python_exit_code, 10) catch unreachable;

const said_nothing = "Blender said nothing";

/// Blender's last words that say something: Python's own line about what went
/// wrong, else the last line there is.
pub fn lastWords(stderr: []const u8, stdout: []const u8) []const u8 {
    for ([_][]const u8{ stderr, stdout }) |stream| {
        var last: []const u8 = "";
        var lines = std.mem.splitBackwardsScalar(u8, std.mem.trimEnd(u8, stream, " \r\n\t"), '\n');
        while (lines.next()) |raw| {
            const text = std.mem.trim(u8, raw, " \r\t");
            if (text.len == 0) continue;
            if (last.len == 0) last = text;
            if (isPythonsLine(text)) return text;
        }
        if (last.len > 0) return last;
    }
    return said_nothing;
}

/// "ValueError: the reason", said last by a traceback.
fn isPythonsLine(text: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return false;
    return std.mem.endsWith(u8, text[0..colon], "Error") and std.mem.indexOfScalar(u8, text[0..colon], ' ') == null;
}

test {
    _ = @import("blender_news_tests.zig");
}
