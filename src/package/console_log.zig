//! The `zigame` executable's `std.log` function, with a runtime stderr level
//! and a scope gate.
//!
//! Every line always lands in the ring buffer the `logs` op and the editor's
//! log drawer read (`ops/log_buffer.zig`); this only decides what a person
//! watching the console sees. Two gates, in this order:
//!
//! 1. **The level.** The engine and the editor print everything, a **packaged
//!    game** prints warnings and errors — a double-clicked game must not
//!    narrate its frame loop into a console nobody asked for
//!    (docs/PACKAGING.md → "The launcher rule").
//! 2. **The scope.** A library we host talks about its own internals: dvui
//!    prints one `window logical …` line for every window it creates, and
//!    every `zigame run` and `zigame screenshot` creates one for the hidden
//!    HUD overlay (docs/HUD.md). That is chatter about our plumbing in the
//!    output of a tool the user ran for something else, so `info` and `debug`
//!    from `quiet_scopes` stay off the console. **Warnings and errors always
//!    print**, whatever the scope, and `ZIGAME_LOG=debug` turns the whole lot
//!    back on.
const std = @import("std");
const log_buffer = @import("../ops/log_buffer.zig");
const log_console = @import("../ops/log_console.zig");

/// `std.log.Level` as its integer (err = 0 … debug = 3), so the gate is one
/// atomic load and the launcher can lower it before the game starts.
var stderr_level: std.atomic.Value(u8) = .init(@backingInt(std.log.Level.debug));

/// Lines at this level or more severe reach stderr.
pub fn setStderrLevel(level: std.log.Level) void {
    stderr_level.store(@backingInt(level), .monotonic);
}

/// The current stderr threshold.
pub fn stderrLevel() std.log.Level {
    return @fromBackingInt(@intCast(stderr_level.load(.monotonic)));
}

/// Scopes whose `info` and `debug` lines are not the user's business: the
/// libraries we host, talking about themselves. Add one only when its chatter
/// is noise in *every* run, not just a loud one.
pub const quiet_scopes = [_][]const u8{"dvui"};

/// Environment variable that turns the quiet scopes back on: `ZIGAME_LOG=debug`.
pub const verbose_env = "ZIGAME_LOG";

/// `std.Options.logFn` for the binary: stderr when the level and the scope both
/// pass, the ring buffer always.
pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    log_console.write(level, comptime log_buffer.nameOf(scope), consoleShows(level, scope), .of(format, &args));
}

/// Whether one line reaches stderr: the runtime level gate, then the scope gate.
fn consoleShows(comptime level: std.log.Level, comptime scope: @EnumLiteral()) bool {
    if (@backingInt(level) > stderr_level.load(.monotonic)) return false;
    // A warning or an error is never chatter, and both gates are comptime, so a
    // loud scope costs nothing at runtime.
    if (comptime @backingInt(level) <= @backingInt(std.log.Level.warn)) return true;
    if (comptime !isQuietScope(scope)) return true;
    return verbose();
}

/// Whether `scope` is one of `quiet_scopes` (comptime).
pub fn isQuietScope(comptime scope: @EnumLiteral()) bool {
    const name = @tagName(scope);
    for (quiet_scopes) |quiet| {
        if (std.mem.eql(u8, quiet, name)) return true;
    }
    return false;
}

/// Tri-state cache of `ZIGAME_LOG=debug`: 0 no, 1 yes, `verbose_unknown` not
/// looked up yet. Read once per process instead of once per log line.
var verbose_state: std.atomic.Value(u8) = .init(verbose_unknown);
const verbose_unknown: u8 = 2;

/// Whether `ZIGAME_LOG=debug` asked for the quiet scopes back.
fn verbose() bool {
    const cached = verbose_state.load(.monotonic);
    if (cached != verbose_unknown) return cached == 1;
    const value = std.c.getenv(verbose_env);
    const on = value != null and std.mem.eql(u8, std.mem.span(value.?), "debug");
    verbose_state.store(@intFromBool(on), .monotonic);
    return on;
}
