//! The second try for a file that another program has open.
const std = @import("std");
const builtin = @import("builtin");
const held_file = @import("held_file.zig");

const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A file that lets go after `left` more tries.
const Held = struct {
    left: u32,
    asked: u32 = 0,

    fn replace(self: *Held) error{ FileBusy, NoSpaceLeft }!void {
        self.asked += 1;
        if (self.left == 0) return;
        self.left -= 1;
        return error.FileBusy;
    }
};

test "held file: asked again until the other program lets go, and no longer than its tries" {
    var soon: Held = .{ .left = 2 };
    var tries: held_file.Tries = .{ .left = 3 };
    while (true) {
        soon.replace() catch |err| if (tries.again(io, err)) continue else return err;
        break;
    }
    try expectEqual(3, soon.asked);
    try expectEqual(1, tries.left);

    var never: Held = .{ .left = 100 };
    tries = .{ .left = 3 };
    const refused = while (true) {
        never.replace() catch |err| if (tries.again(io, err)) continue else break err;
        return error.NotRefused;
    };
    try expectEqual(error.FileBusy, refused);
    try expectEqual(4, never.asked);
}

test "held file: a full disk is no file another program holds, and only Windows is asked twice by itself" {
    var tries: held_file.Tries = .{ .left = 3 };
    try expect(!tries.again(io, error.NoSpaceLeft));
    try expect(!tries.again(io, error.FileNotFound));
    try expectEqual(3, tries.left);
    const own: held_file.Tries = .{};
    try expectEqual(builtin.os.tag == .windows, own.left > 0);
}
