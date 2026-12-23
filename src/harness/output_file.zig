//! **Where a run's output files go**: the event trace (`zigame run --trace`),
//! the recording (`--record`) and the timeline (`--chrome-trace` on `run` and
//! `bench`) — docs/TESTING.md → "Where output files go".
//!
//! One rule for all of them, the one `zigame screenshot --out` has always had
//! (`ops.Session` → `opScreenshot`): an ABSOLUTE path is used as it is, anywhere
//! on the disk; a RELATIVE one is the project's, `bug.replay` is
//! `<project>/bug.replay` wherever the command was run from, and it may not
//! climb out of the project with `..`.
const std = @import("std");
const json_depth = @import("../util/json_depth.zig");

pub const ResolveError = error{ OutOfMemory, PathEscapesProject };

/// `path` as the file to write: itself when absolute, else under
/// `project_root`. Caller frees.
///
/// ⚠ Never `std.fs.path.join(root, path)` for a path a person typed: joined in
/// front of an absolute Windows path it makes `<root>\C:\...`, which the OS
/// refuses as `BadPathName` — and on POSIX it quietly writes under the project
/// instead of where they asked. That is how `zigame run --trace C:\...` wrote
/// nothing at all.
pub fn resolvePath(allocator: std.mem.Allocator, project_root: []const u8, path: []const u8) ResolveError![]u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    // The same walk as `Project.resolve`: `.` is nothing, `..` is refused.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, project_root);
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) return error.PathEscapesProject;
        try out.append(allocator, std.fs.path.sep);
        try out.appendSlice(allocator, part);
    }
    // A project-relative output goes through no link and never into .git/
    // (`Project.resolveForWrite`'s rule): a cloned project's dangling
    // `trace.json -> ~/.ssh/authorized_keys` would otherwise be created.
    if (!@import("../project/project.zig").writableUnder(@import("../util/blocking_io.zig").io(), project_root, out.items)) {
        return error.PathEscapesProject;
    }
    return out.toOwnedSlice(allocator);
}

/// A `.jsonl` sink for the session's event log (`zigame run --trace`).
/// Buffered; written out as each frame that said something ends.
pub const TraceFile = struct {
    file: std.Io.File,
    io: std.Io,
    writer: std.Io.File.Writer,
    buffer: [16 * 1024]u8 = undefined,
    /// Lines dropped because a write failed (reported once at the end).
    dropped: u32 = 0,

    /// Create (truncate) the trace at `path`, resolved by `resolvePath`, with
    /// its parent directories.
    pub fn open(allocator: std.mem.Allocator, io: std.Io, project_root: []const u8, path: []const u8) !*TraceFile {
        const self = try allocator.create(TraceFile);
        errdefer allocator.destroy(self);
        const absolute = try resolvePath(allocator, project_root, path);
        defer allocator.free(absolute);
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(absolute)) |dir| try cwd.createDirPath(io, dir);
        self.* = .{ .file = undefined, .io = io, .writer = undefined };
        self.file = try cwd.createFile(io, absolute, .{ .truncate = true });
        self.writer = self.file.writerStreaming(io, &self.buffer);
        return self;
    }

    /// The sink to hand to `EventLog.sink`. Valid until `close`.
    pub fn sink(self: *TraceFile) @import("events.zig").Sink {
        return .{ .ctx = self, .write = writeLine, .flush = writeOut };
    }

    fn writeOut(ctx: *anyopaque) void {
        const self: *TraceFile = @ptrCast(@alignCast(ctx));
        // A frame that said nothing asks nothing of the system.
        if (self.writer.interface.buffered().len == 0) return;
        self.writer.interface.flush() catch {
            self.dropped += 1;
        };
    }

    fn writeLine(ctx: *anyopaque, line: []const u8) void {
        const self: *TraceFile = @ptrCast(@alignCast(ctx));
        self.writer.interface.writeAll(line) catch {
            self.dropped += 1;
        };
    }

    /// Flush, close and free.
    pub fn close(self: *TraceFile, allocator: std.mem.Allocator) void {
        self.writer.interface.flush() catch {};
        self.file.close(self.io);
        allocator.destroy(self);
    }
};

// ─── Reading a trace back (`zigame events`) ─────────────────────────

/// Which of the trace's rows `traceRows` keeps.
pub const TraceFilter = struct {
    since: ?u64 = null,
    kind: ?[]const u8 = null,
    entity: ?u32 = null,
};

/// The lines of a trace file that pass `filter`, in order. A variable that went on changing
/// has two lines, one as its row starts and one as it ends (`EventLog.recordWritten`): the
/// second takes the first one's place.
pub fn traceRows(arena: std.mem.Allocator, text: []const u8, filter: TraceFilter) error{OutOfMemory}![]const []const u8 {
    var kept: std.ArrayList([]const u8) = .empty;
    // Each kept line up to its detail: frame, number, kind and entity, the same in both.
    var heads: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        // What prints a row writes its detail out again, which calls itself once a level.
        if (json_depth.exceeds(trimmed, json_depth.max_depth)) continue;
        var parsed = std.json.parseFromSlice(std.json.Value, arena, trimmed, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const object = parsed.value.object;
        const until = lastFrame(object);
        if (filter.since) |since| if (@max(jsonFrame(object), until orelse 0) < since) continue;
        if (filter.kind) |kind| {
            const found = if (object.get("kind")) |value| (if (value == .string) value.string else "") else "";
            if (!std.mem.eql(u8, found, kind)) continue;
        }
        if (filter.entity) |entity| {
            const found = object.get("entity") orelse continue;
            if (found != .integer or found.integer != entity) continue;
        }
        const head = trimmed[0 .. std.mem.indexOf(u8, trimmed, "\"detail\":") orelse trimmed.len];
        if (until != null) {
            var index = heads.items.len;
            const first = while (index > 0) {
                index -= 1;
                if (std.mem.eql(u8, heads.items[index], head)) break index;
            } else null;
            if (first) |at| {
                kept.items[at] = trimmed;
                continue;
            }
        }
        try kept.append(arena, trimmed);
        try heads.append(arena, head);
    }
    return kept.items;
}

/// The last frame of a row that grew; null for every other.
fn lastFrame(object: std.json.ObjectMap) ?u64 {
    const detail = object.get("detail") orelse return null;
    if (detail != .object or detail.object.get("changes") == null) return null;
    const until = detail.object.get("until") orelse return null;
    return if (until == .integer and until.integer >= 0) @intCast(until.integer) else null;
}

/// A trace row's frame number as an unsigned value. `std.json` gives back an
/// `i64`, and on this Zig master `{d}` prints an explicit `+` in front of a
/// non-negative SIGNED integer — so "frame 30" would read "+30".
pub fn jsonFrame(object: std.json.ObjectMap) u64 {
    const value = object.get("frame") orelse return 0;
    if (value != .integer or value.integer < 0) return 0;
    return @intCast(value.integer);
}

test {
    _ = @import("output_file_tests.zig");
}
