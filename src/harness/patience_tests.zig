const std = @import("std");
const Patience = @import("patience.zig").Patience;

const expect = std.testing.expect;

test "a wait says what it still waits for once a minute, and never gives up" {
    var patience: Patience = .start(std.testing.io, "the stand-in's answer");
    const started = patience.started_ms;
    try expect(!patience.dueAt(started));
    try expect(!patience.dueAt(started + Patience.report_ms - 1));
    try expect(patience.dueAt(started + Patience.report_ms));
    // The next line is a minute after that one, however long it has waited.
    try expect(!patience.dueAt(started + Patience.report_ms + 1));
    try expect(patience.dueAt(started + 2 * Patience.report_ms));
    try expect(patience.dueAt(started + 60 * Patience.report_ms));
}
