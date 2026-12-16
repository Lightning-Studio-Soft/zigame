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
/// Buffered; flushed on `close`.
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
        return .{ .ctx = self, .write = writeLine };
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

test {
    _ = @import("output_file_tests.zig");
}
