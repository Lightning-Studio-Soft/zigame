//! Who asked the window to close (`close_request.zig`): a person's request to
//! the window and our own button against SDL's bare quit event, which is what a
//! signal sends. No window is made and no signal is sent.
const std = @import("std");
const builtin = @import("builtin");
const sdl3 = @import("sdl3");
const close_request = @import("close_request.zig");

const expectEqual = std.testing.expectEqual;

/// Take what is queued, so the next test starts with nothing.
fn drain() void {
    while (sdl3.events.poll()) |_| {}
}

test "a click on the window's X is a person's, a bare quit event is the system's, and each is told once" {
    // On a Mac a bare quit event is Cmd+Q.
    if (builtin.os.tag == .macos) return error.SkipZigTest;
    try sdl3.init(.{ .events = true });
    defer sdl3.quit(.{ .events = true });
    close_request.watch();
    defer close_request.unwatch();
    drain();
    defer drain();
    try sdl3.events.push(.{ .window_close_requested = .{ .common = .{ .timestamp = 0 }, .id = 1 } });
    try expectEqual(close_request.Asker.person, close_request.take());
    try expectEqual(close_request.Asker.system, close_request.take());
    try sdl3.events.push(.{ .quit = .{ .common = .{ .timestamp = 0 } } });
    try expectEqual(close_request.Asker.system, close_request.take());
    // The title bar's own X, and Update and restart.
    try close_request.ask();
    try expectEqual(close_request.Asker.person, close_request.take());
}
