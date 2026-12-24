const std = @import("std");
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const log_buffer = @import("log_buffer.zig");

test "log buffer keeps lines oldest first" {
    log_buffer.clear();
    log_buffer.push(.info, "first");
    log_buffer.push(.warn, "second");
    const snap = log_buffer.lock();
    defer snap.unlock();
    try expect(snap.len() == 2);
    try expectEqualStrings("first", snap.get(0).slice());
    try expectEqualStrings("second", snap.get(1).slice());
    try expect(snap.get(1).level == .warn);
    try expect(snap.get(1).seq == snap.get(0).seq + 1);
}

test "log buffer drops the oldest line once full" {
    log_buffer.clear();
    var buf: [16]u8 = undefined;
    for (0..log_buffer.capacity + 5) |index| {
        const text = try std.fmt.bufPrint(&buf, "line {d}", .{index});
        log_buffer.push(.info, text);
    }
    const snap = log_buffer.lock();
    defer snap.unlock();
    try expect(snap.len() == log_buffer.capacity);
    try expectEqualStrings("line 5", snap.get(0).slice());
    const last = try std.fmt.bufPrint(&buf, "line {d}", .{log_buffer.capacity + 4});
    try expectEqualStrings(last, snap.get(snap.len() - 1).slice());
}

test "log buffer cuts long lines and counts errors" {
    log_buffer.clear();
    const long: [log_buffer.max_line_len + 50]u8 = @splat('x');
    log_buffer.push(.err, &long);
    try expect(log_buffer.errorCount() == 1);
    const snap = log_buffer.lock();
    defer snap.unlock();
    try expect(snap.get(0).slice().len == log_buffer.max_line_len);
}

test "record keeps the scope apart from the text" {
    log_buffer.clear();
    log_buffer.record(.info, .preview, "target {d}x{d}", .{ 640, 480 });
    log_buffer.record(.debug, .default, "plain", .{});
    const snap = log_buffer.lock();
    defer snap.unlock();
    try expectEqualStrings("preview", snap.get(0).scopeName());
    try expectEqualStrings("target 640x480", snap.get(0).slice());
    try expectEqualStrings("", snap.get(1).scopeName());
    try expectEqualStrings("plain", snap.get(1).slice());
}

test "errors are counted from a mark, the total goes on, and a clear empties the count" {
    log_buffer.clear();
    log_buffer.push(.err, "before the mark");
    const start: log_buffer.Mark = .{};
    try expect(log_buffer.errorsSince(start) == 1);

    const mark = log_buffer.mark();
    try expect(log_buffer.errorsSince(mark) == 0);
    log_buffer.push(.warn, "not an error");
    log_buffer.push(.err, "after the mark");
    try expect(log_buffer.errorsSince(mark) == 1);
    // The total the chat's turn facts take deltas of is untouched.
    try expect(log_buffer.errorCount() == 2);
    // The first line after the mark is the warning.
    {
        const snap = log_buffer.lock();
        defer snap.unlock();
        try expect(snap.get(1).seq == mark.seq);
    }

    // The drawer's clear empties what is shown, from either mark.
    log_buffer.clear();
    try expect(log_buffer.errorsSince(mark) == 0);
    try expect(log_buffer.errorsSince(start) == 0);
    log_buffer.push(.err, "after the clear");
    try expect(log_buffer.errorsSince(mark) == 1);
    try expect(log_buffer.errorsSince(start) == 1);
}
