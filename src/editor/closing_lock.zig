//! **A project one zigame is closing and another opens** (docs/EDITOR.md ->
//! "Closing the editor"). The window goes at once and what the editor started
//! ends a moment later, so a person can open the project again in between: the
//! new editor would resume a conversation the old CLI still writes, and find
//! the MCP port taken.
//!
//! The closing editor holds a lock on `.zigame/closing.lock` until its agents
//! are gone and the chat is written; an editor that opens the project waits
//! for it, and says so in the chat when that took a while. It is the system's
//! file lock, so an editor that crashed holds nothing. Two editors open on one
//! project, neither closing, are as they always were.
const std = @import("std");
const project_mod = @import("../project/project.zig");
const shared_file = @import("../util/shared_file.zig");
const log = @import("../util/log.zig").scoped(.editor);

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub const file_name = ".zigame/closing.lock";

/// The longest an editor waits for another: past the grace of what it stops
/// (`agent/process_tree.zig` `Grace`), for a lane's merge being written.
pub const wait_ms: i64 = 5_000;

/// A wait shorter than this is nobody's news.
const told_after_ms: i64 = 250;

/// The closing editor's hold.
pub const Lock = struct {
    io: std.Io,
    file: ?std.Io.File = null,

    /// Hold the project while it closes; nothing where its files may not be
    /// written, or another editor holds it already.
    pub fn take(allocator: Allocator, io: std.Io, project: *const project_mod.Project) Lock {
        var lock: Lock = .{ .io = io };
        if (!project.side_files) return lock;
        const path = std.fs.path.join(allocator, &.{ project.root, file_name }) catch return lock;
        defer allocator.free(path);
        if (!project_mod.writableUnder(io, project.root, path)) return lock;
        const file = shared_file.create(.cwd(), io, path, .{}) catch |err| {
            log.debug("{s} not opened: {s}", .{ file_name, @errorName(err) });
            return lock;
        };
        if (file.tryLock(io, .exclusive) catch false) lock.file = file else file.close(io);
        return lock;
    }

    /// Let go; nothing the second time.
    pub fn release(self: *Lock) void {
        const file = self.file orelse return;
        self.file = null;
        file.close(self.io);
    }
};

/// How opening a project waited for another zigame.
pub const Waited = struct {
    ms: i64 = 0,
    /// The other one still closes it.
    gave_up: bool = false,

    /// What the chat says about it, when it is worth a line.
    pub fn sentence(self: Waited) ?[]const u8 {
        if (self.gave_up) return "Another zigame is still closing this project. What it is finishing may change files here.";
        if (self.ms < told_after_ms) return null;
        return "Another zigame was still closing this project, so this one waited for it.";
    }
};

/// Wait, at most `limit_ms`, for a zigame that is closing `project_dir`.
pub fn waitFor(allocator: Allocator, io: std.Io, project_dir: []const u8, limit_ms: i64) Waited {
    const path = std.fs.path.join(allocator, &.{ project_dir, file_name }) catch return .{};
    defer allocator.free(path);
    // No editor closed it yet: nothing to wait for.
    const file = Dir.cwd().openFile(io, path, .{}) catch return .{};
    defer file.close(io);
    const started = nowMs(io);
    while (true) {
        if (file.tryLock(io, .shared) catch return .{}) {
            const waited: Waited = .{ .ms = nowMs(io) - started };
            if (waited.ms >= told_after_ms) log.info("waited {d} ms for the zigame that was closing this project", .{waited.ms});
            return waited;
        }
        if (nowMs(io) - started >= limit_ms) {
            log.warn("another zigame still closes this project after {d} ms; opening it now", .{limit_ms});
            return .{ .ms = nowMs(io) - started, .gave_up = true };
        }
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch return .{};
    }
}

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

test {
    _ = @import("closing_lock_tests.zig");
}
