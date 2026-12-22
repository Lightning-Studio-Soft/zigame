//! **Who asked the editor's window to close.** SDL sends the same quit event
//! for a person's click on the X and for a signal, and only one of them has
//! somebody there to answer a question (docs/EDITOR.md -> "Closing the
//! editor").
//!
//! On Windows and Linux a person's close is a request to the window (the
//! system's X, Alt+F4), or our own button's `ask`; a bare quit event is a
//! signal, or the desktop gone. On a Mac, Cmd+Q and Quit in the Dock are bare
//! quit events too, so there every one is a person's unless a signal came or
//! the Mac says the session is ending.
const std = @import("std");
const builtin = @import("builtin");
const sdl3 = @import("sdl3");
const macos_window = @import("macos_window.zig");

pub const Asker = enum {
    /// Someone at the window: they can answer.
    person,
    /// A signal, or the session ending: nobody can.
    system,
};

const is_macos = builtin.os.tag == .macos;

var by_person: std.atomic.Value(bool) = .init(false);

/// From here on `take` can tell. The window's own request no longer brings a
/// quit event behind it, which would read as the system's.
pub fn watch() void {
    sdl3.hints.set(.quit_on_last_window_close, "0") catch |err| std.log.warn("a close of the window comes twice: {s}", .{@errorName(err)});
    if (!sdl3.c.SDL_AddEventWatch(note, null)) std.log.warn("a close by a person cannot be told from the system's: {s}", .{sdl3.c.SDL_GetError()});
    if (is_macos) signals.follow();
}

pub fn unwatch() void {
    sdl3.c.SDL_RemoveEventWatch(note, null);
    if (is_macos) signals.unfollow();
}

/// Close the editor, as its X does: the title bar's own button, and Update and
/// restart.
pub fn ask() !void {
    by_person.store(true, .release);
    try sdl3.events.push(.{ .quit = .{ .common = .{ .timestamp = 0 } } });
}

/// Who the close that just arrived is from; the next one starts afresh.
pub fn take() Asker {
    return if (by_person.swap(false, .acq_rel)) .person else .system;
}

/// SDL calls this as it queues an event, on a Mac from inside the message that
/// asks the app to end.
fn note(_: ?*anyopaque, event: [*c]sdl3.c.SDL_Event) callconv(.c) bool {
    switch (event.*.type) {
        sdl3.c.SDL_EVENT_WINDOW_CLOSE_REQUESTED => by_person.store(true, .release),
        sdl3.c.SDL_EVENT_QUIT => if (is_macos and !signals.came() and !macos_window.sessionIsEnding()) by_person.store(true, .release),
        else => {},
    }
    return true;
}

/// SDL turns SIGINT and SIGTERM into its quit event; this notes them first.
const signals = struct {
    const posix = std.posix;
    const followed = [_]posix.SIG{ .INT, .TERM };
    var before: [followed.len]posix.Sigaction = undefined;
    var arrived: std.atomic.Value(bool) = .init(false);

    fn came() bool {
        return arrived.load(.acquire);
    }

    fn follow() void {
        const action: posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = posix.sigemptyset(), .flags = 0 };
        for (followed, &before) |signal, *kept| posix.sigaction(signal, &action, kept);
    }

    fn unfollow() void {
        for (followed, &before) |signal, *kept| posix.sigaction(signal, kept, null);
    }

    fn onSignal(signal: posix.SIG) callconv(.c) void {
        arrived.store(true, .release);
        for (followed, &before) |candidate, *kept| {
            if (candidate != signal) continue;
            const next = kept.handler.handler orelse return;
            if (next != posix.SIG.DFL and next != posix.SIG.IGN) next(signal);
        }
    }
};

test {
    _ = @import("close_request_tests.zig");
}
