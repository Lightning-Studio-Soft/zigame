//! Ring buffer of the most recent `std.log` lines: the `logs` op reads it and the
//! preview's log drawer lists it.
//!
//! Install it from the executable's root source file:
//!
//! ```zig
//! pub const std_options: std.Options = .{ .logFn = zigame.ops.log_buffer.logFn };
//! ```
//!
//! Every line still reaches stderr, as `std.log.defaultLog` writes it; a copy is kept here.
//! Fixed storage, no allocation, safe to call from any thread (the MCP listener and
//! the agent reader log from workers).
const std = @import("std");
const secret_words = @import("../util/secret_words.zig");
// Only the generic functions below may name it: a browser has no console, and
// `core_web.zig` compiles every other function here.
const log_console = @import("log_console.zig");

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

/// `std.Options.logFn`: onto stderr as the default logger writes it, and into the buffer.
pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    log_console.write(level, comptime nameOf(scope), true, .of(format, &args));
}

/// Onto stderr only, with the person's secrets hidden while an account that has
/// some is in use.
pub fn toConsole(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const line: Line = .of(format, &args);
    var text: Text = undefined;
    text.fill(line, text.buffer.len);
    log_console.show(level, comptime nameOf(scope), line, &text);
}

/// Into the buffer only.
pub fn record(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    var text: Text = undefined;
    text.fill(.of(format, &args), max_line_len);
    keep(level, comptime nameOf(scope), &text);
}

/// A line that is not written out yet. Every line has a format of its own, so
/// the compiler makes a function for each; what is behind this is plain code,
/// made once.
pub const Line = struct {
    values: *const anyopaque,
    print: *const fn (values: *const anyopaque, writer: *std.Io.Writer) std.Io.Writer.Error!void,

    /// `args` is a pointer to the format's arguments. It has to outlive the line.
    pub inline fn of(comptime format: []const u8, args: anytype) Line {
        return .{ .values = @ptrCast(args), .print = struct {
            fn print(values: *const anyopaque, writer: *std.Io.Writer) std.Io.Writer.Error!void {
                return writer.print(format, @as(@TypeOf(args), @ptrCast(@alignCast(values))).*);
            }
        }.print };
    }
};

/// A line written out, once for the console and the buffer.
pub const Text = struct {
    buffer: [4 * max_line_len]u8,
    length: usize,
    /// Whether all of the line is here.
    whole: bool,

    /// Write out the first `most` bytes of `line`.
    pub fn fill(self: *Text, line: Line, most: usize) void {
        var writer: std.Io.Writer = .fixed(self.buffer[0..most]);
        self.whole = if (line.print(line.values, &writer)) true else |_| false;
        self.length = writer.end;
    }
};

/// The name of `scope`; empty for the default scope.
pub fn nameOf(comptime scope: @EnumLiteral()) []const u8 {
    return if (scope == .default) "" else @tagName(scope);
}

/// The start of `text` into the buffer, without the person's secrets.
pub fn keep(level: std.log.Level, scope_name: []const u8, text: *Text) void {
    const start = text.buffer[0..@min(text.length, max_line_len)];
    if (text.whole and text.length <= max_line_len) secret_words.hide(start) else _ = secret_words.hideCut(start);
    pushScoped(level, scope_name, start);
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
