//! `ctrl_c`: pressed while it is followed it is only noted, and afterwards the system's own
//! behaviour is back.
const std = @import("std");
const builtin = @import("builtin");
const ctrl_c = @import("ctrl_c.zig");

const expect = std.testing.expect;
const posix = std.posix;
const is_windows = builtin.os.tag == .windows;

/// Ctrl+C as a terminal's program has it, until `restore`: a build server starts its steps
/// with it ignored, and an ignored one stays so.
pub const Heard = struct {
    before: if (is_windows) void else posix.Sigaction,

    pub fn begin() Heard {
        if (is_windows) return .{ .before = {} };
        const default: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
        var before: posix.Sigaction = undefined;
        posix.sigaction(.INT, &default, &before);
        return .{ .before = before };
    }

    pub fn restore(self: *const Heard) void {
        if (!is_windows) posix.sigaction(.INT, &self.before, null);
    }
};

test "Ctrl+C is noted while a command follows it, and forgotten by the next one" {
    const heard: Heard = .begin();
    defer heard.restore();
    ctrl_c.follow();
    defer ctrl_c.end();
    try expect(!ctrl_c.pressed());
    if (is_windows) {
        try expect(ctrl_c.noteForTest(0) == 1);
    } else {
        try posix.kill(std.c.getpid(), .INT);
        // Any thread of the process may be the one that takes it.
        for (0..400) |_| {
            if (ctrl_c.pressed()) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
        }
    }
    try expect(ctrl_c.pressed());
    ctrl_c.end();
    try expect(!ctrl_c.isFollowed());
    ctrl_c.follow();
    try expect(!ctrl_c.pressed());
}

test "what the system did on Ctrl+C is back after `end`, and a signal that was ignored stays ignored" {
    if (comptime is_windows) return error.SkipZigTest;
    const heard: Heard = .begin();
    defer heard.restore();
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    var hang_up: posix.Sigaction = undefined;
    posix.sigaction(.HUP, &ignore, &hang_up);
    defer posix.sigaction(.HUP, &hang_up, null);
    var before: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &before);

    ctrl_c.follow();
    var now: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &now);
    try expect(now.handler.handler != before.handler.handler);
    posix.sigaction(.HUP, null, &now);
    try expect(now.handler.handler == posix.SIG.IGN);
    ctrl_c.end();
    posix.sigaction(.INT, null, &now);
    try expect(now.handler.handler == before.handler.handler);
}
