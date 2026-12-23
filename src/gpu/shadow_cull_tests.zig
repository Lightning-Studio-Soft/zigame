//! `gpu/shadow_cull.zig` without a GPU.
const std = @import("std");
const Slack = @import("shadow_cull.zig").Slack;

const expectEqual = std.testing.expectEqual;

test "shadow lists: a buffer is made smaller only when half of it was enough for long" {
    var slack = Slack{};
    // One frame in ten needs most of it: it stays.
    for (0..40) |frame| try expectEqual(null, slack.note(if (frame % 10 == 0) 3000 else 10, 4096, 20));
    // Never more than half: it is made to the most there was, once.
    var shrunk: usize = 0;
    for (0..20) |frame| {
        if (slack.note(if (frame == 3) 1000 else 10, 4096, 20)) |room| {
            shrunk += 1;
            try expectEqual(1000, room);
        }
    }
    try expectEqual(1, shrunk);
    // The smallest there is stays, and nothing at all is given back whole.
    for (0..40) |_| try expectEqual(null, slack.note(10, 256, 20));
    for (0..19) |_| try expectEqual(null, slack.note(0, 256, 20));
    try expectEqual(0, slack.note(0, 256, 20).?);
    for (0..40) |_| try expectEqual(null, slack.note(0, 0, 20));
}
