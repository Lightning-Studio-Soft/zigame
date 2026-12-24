//! Ring buffer of the most recent `std.log` lines: the `logs` op reads it and the
//! preview's log drawer lists it.
//!
//! Install it from the executable's root source file:
//!
//! ```zig
//! pub const std_options: std.Options = .{ .logFn = zigame.ops.log_buffer.logFn };
//! ```
//!
//! Every line still reaches stderr through `std.log.defaultLog`; a copy is kept here.
//! Fixed storage, no allocation, safe to call from any thread (the MCP listener and
//! the agent reader log from workers).
const std = @import("std");
const secret_words = @import("../util/secret_words.zig");

/// How many lines are kept (the drawer lists them all).
pub const capacity = 200;
/// Longer lines are cut; log lines are single-line summaries by convention.
pub const max_line_len = 200;
/// Longer scope names are cut.
pub const max_scope_len = 32;

/// One captured line.
pub const Entry = struct {
    level: std.log.Level,
    /// Monotonic per-line counter; stable identity for immediate-mode widgets.
    seq: u64,
    len: u16,
    scope_len: u8,
    text: [max_line_len]u8,
    /// The `std.log` scope name; empty for the default scope.
    scope: [max_scope_len]u8,

    /// The line's text (without the scope).
    pub fn slice(self: *const Entry) []const u8 {
        return self.text[0..self.len];
    }

    /// The scope name, or "" for the default scope.
    pub fn scopeName(self: *const Entry) []const u8 {
        return self.scope[0..self.scope_len];
    }
};

/// A spinlock rather than `std.Io.Mutex`: log calls must not need an `Io`, the
/// critical sections are a few hundred bytes of memcpy, and contention is rare.
const SpinLock = struct {
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn lock(self: *SpinLock) void {
        while (self.locked.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    fn unlock(self: *SpinLock) void {
        self.locked.store(false, .release);
    }
};

var mutex: SpinLock = .{};
var entries: [capacity]Entry = undefined;
/// Index of the oldest entry.
var head: usize = 0;
var count: usize = 0;
var next_seq: u64 = 0;
var error_count: usize = 0;
/// Every `.err` line ever recorded: never cleared, so a `Mark` taken before a
/// `clear` still counts from where it was.
var total_errors: u64 = 0;

/// `std.Options.logFn`: forwards to the default stderr logger, then records the line.
pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    toConsole(level, scope, format, args);
    record(level, scope, format, args);
}

/// The default stderr logger, with the person's secrets hidden while an account that has
/// some is in use.
pub fn toConsole(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (secret_words.count() == 0) return std.log.defaultLog(level, scope, format, args);
    var buf: [4 * max_line_len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    printHidden(&writer, format, args);
    std.log.defaultLog(level, scope, "{s}", .{writer.buffered()});
}

/// Format one line and push it (without touching stderr).
pub fn record(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    var buf: [max_line_len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    printHidden(&writer, format, args);
    const scope_name = if (scope == .default) "" else @tagName(scope);
    pushScoped(level, scope_name, writer.buffered());
}

/// One line without the person's secrets. One longer than `writer`'s buffer is simply cut.
fn printHidden(writer: *std.Io.Writer, comptime format: []const u8, args: anytype) void {
    if (writer.print(format, args)) secret_words.hide(writer.buffered()) else |_| _ = secret_words.hideCut(writer.buffered());
}

/// Append an already-formatted line in the default scope.
pub fn push(level: std.log.Level, text: []const u8) void {
    pushScoped(level, "", text);
}

/// Append an already-formatted line with a scope name.
pub fn pushScoped(level: std.log.Level, scope_name: []const u8, text: []const u8) void {
    mutex.lock();
    defer mutex.unlock();
    const slot = (head + count) % capacity;
    if (count == capacity) {
        head = (head + 1) % capacity;
    } else {
        count += 1;
    }
    const entry = &entries[slot];
    entry.level = level;
    entry.seq = next_seq;
    next_seq += 1;
    const len = @min(text.len, max_line_len);
    @memcpy(entry.text[0..len], text[0..len]);
    entry.len = @intCast(len);
    const scope_len = @min(scope_name.len, max_scope_len);
    @memcpy(entry.scope[0..scope_len], scope_name[0..scope_len]);
    entry.scope_len = @intCast(scope_len);
    if (level == .err) {
        error_count += 1;
        total_errors += 1;
    }
}

/// Read access to the lines, oldest first. Holds the lock: iterate, then `unlock()`.
pub const Snapshot = struct {
    /// Number of lines currently kept.
    pub fn len(_: Snapshot) usize {
        return count;
    }

    /// Line `index`, where 0 is the oldest kept line.
    pub fn get(_: Snapshot, index: usize) *const Entry {
        return &entries[(head + index) % capacity];
    }

    /// Release the lock.
    pub fn unlock(_: Snapshot) void {
        mutex.unlock();
    }
};

/// Lock the buffer for reading.
pub fn lock() Snapshot {
    mutex.lock();
    return .{};
}

/// **A point in the log** (`mark`): the next line's `seq` and how many errors
/// came before it. The editor counts errors from one — a Play or a scene reload
/// (`Session.log_mark`) — while the drawer keeps every line.
pub const Mark = struct {
    /// The `seq` of the first line after the mark.
    seq: u64 = 0,
    /// `.err` lines recorded before it, all told.
    errors: u64 = 0,
};

/// The log as it stands now: what comes after counts.
pub fn mark() Mark {
    mutex.lock();
    defer mutex.unlock();
    return .{ .seq = next_seq, .errors = total_errors };
}

/// `.err` lines recorded since `from` — and since the last `clear`, if that
/// came later (the drawer's "clear" empties the count it shows). The default
/// mark counts from the start, as `errorCount` does.
pub fn errorsSince(from: Mark) usize {
    mutex.lock();
    defer mutex.unlock();
    const since: usize = @intCast(total_errors -| from.errors);
    return @min(since, error_count);
}

/// Number of `.err` lines recorded since start (or `clear`).
pub fn errorCount() usize {
    mutex.lock();
    defer mutex.unlock();
    return error_count;
}

/// Drop every line (tests, and "clear" in the drawer).
pub fn clear() void {
    mutex.lock();
    defer mutex.unlock();
    head = 0;
    count = 0;
    error_count = 0;
}

test {
    _ = @import("log_buffer_tests.zig");
}
