//! Script failures as data. A Lua error never panics the engine: it is captured
//! here with the entity, the file, the phase it happened in, the line and the
//! Lua traceback, and the host drains the list with `ScriptRuntime.takeErrors`
//! (the editor turns each one into an error card).
const std = @import("std");
const core = @import("../core.zig");

pub const Entity = core.ecs.Entity;

/// Which callback (or internal step) the failure happened in.
pub const Phase = enum {
    /// Reading or compiling the chunk, or running its top level.
    load,
    /// `on_start(self)`.
    start,
    /// `on_update(self, dt)`.
    update,
    /// `on_destroy(self)`.
    destroy,
    /// An `after`/`every` callback.
    timer,
    /// An `on(name, fn)` listener, a `zigame.net.on_action` handler, or a
    /// coroutine started with `spawn`.
    event,

    /// Lower-case name used in messages and in the docs.
    pub fn name(self: Phase) []const u8 {
        return @tagName(self);
    }
};

/// One recorded failure. All slices are owned by the list that holds it and stay
/// valid until `ScriptRuntime.freeErrors` (or `deinit`) releases them.
pub const ScriptError = struct {
    /// The entity whose script failed.
    entity: Entity,
    /// Project-relative script path.
    path: []const u8,
    /// Where it failed.
    phase: Phase,
    /// The Lua error message, with the `path:line:` prefix Lua adds.
    message: []const u8,
    /// Line in `path` parsed out of the message, when Lua reported one.
    line: ?u32,
    /// The Lua traceback (may be empty when Lua produced none).
    traceback: []const u8,

    /// `path:line: phase: message` on one line. Caller frees.
    pub fn format(self: ScriptError, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        if (self.line) |line| {
            return std.fmt.allocPrint(allocator, "{s}:{d}: {s}: {s}", .{ self.path, line, self.phase.name(), self.message });
        }
        return std.fmt.allocPrint(allocator, "{s}: {s}: {s}", .{ self.path, self.phase.name(), self.message });
    }
};

/// The line number in `message` when it starts with the chunk name Lua was given
/// (`path:12: attempt to …`). Returns null when the message has no such prefix.
pub fn parseLine(message: []const u8, path: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, message, path)) return null;
    const rest = message[path.len..];
    if (rest.len < 2 or rest[0] != ':') return null;
    const end = std.mem.indexOfScalarPos(u8, rest, 1, ':') orelse return null;
    return std.fmt.parseInt(u32, rest[1..end], 10) catch null;
}

/// Split what the traceback message handler produced into the message and the
/// traceback below it (`luaL_traceback` always starts the tail with this marker).
pub fn splitTraceback(combined: []const u8) struct { message: []const u8, traceback: []const u8 } {
    const marker = "\nstack traceback:";
    const at = std.mem.indexOf(u8, combined, marker) orelse
        return .{ .message = combined, .traceback = "" };
    return .{ .message = combined[0..at], .traceback = combined[at + 1 ..] };
}
