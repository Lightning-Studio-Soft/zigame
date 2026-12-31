const std = @import("std");
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const log_buffer = @import("log_buffer.zig");
const log_console = @import("log_console.zig");
const secret_words = @import("../util/secret_words.zig");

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

test "a line that is cut in the middle of a secret keeps nothing of it" {
    log_buffer.clear();
    try secret_words.hold("made-up-token");
    defer secret_words.letGo("made-up-token");
    const before: [log_buffer.max_line_len - 9]u8 = @splat('x');
    log_buffer.record(.info, .agent, "{s}{s}", .{ &before, "made-up-token" });
    const snap = log_buffer.lock();
    defer snap.unlock();
    try expect(std.mem.endsWith(u8, snap.get(0).slice(), "x*********"));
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

/// Hold one line, as the console shows it and as the buffer keeps it, against
/// what the standard library writes.
fn expectSameLine(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) !void {
    const allocator = std.testing.allocator;
    const line: log_buffer.Line = .of(format, &args);
    for ([_]std.Io.Terminal.Mode{ .no_color, .escape_codes }) |mode| {
        var wanted: std.Io.Writer.Allocating = .init(allocator);
        defer wanted.deinit();
        try std.log.defaultLogFileTerminal(level, scope, format, args, .{ .writer = &wanted.writer, .mode = mode });
        var shown: std.Io.Writer.Allocating = .init(allocator);
        defer shown.deinit();
        var text: log_buffer.Text = undefined;
        text.fill(line, text.buffer.len);
        try log_console.showOn(.{ .writer = &shown.writer, .mode = mode }, level, log_buffer.nameOf(scope), line, &text);
        try expectEqualStrings(wanted.written(), shown.written());
    }

    const whole = try std.fmt.allocPrint(allocator, format, args);
    defer allocator.free(whole);
    log_buffer.clear();
    log_buffer.record(level, scope, format, args);
    log_console.write(level, log_buffer.nameOf(scope), false, line);
    const snap = log_buffer.lock();
    defer snap.unlock();
    try expect(snap.len() == 2);
    for (0..2) |index| {
        try expectEqualStrings(whole[0..@min(whole.len, log_buffer.max_line_len)], snap.get(index).slice());
        try expectEqualStrings(if (scope == .default) "" else @tagName(scope), snap.get(index).scopeName());
        try expect(snap.get(index).level == level);
    }
}

test "a line is the standard library's to the letter, on the console and in the buffer" {
    var number: u32 = 7;
    _ = &number;
    const Color = enum { red, green };
    try expectSameLine(.info, .default, "nothing to fill in", .{});
    try expectSameLine(.warn, .scene, "{d} of {d} rows, {d:.3} s, {d}", .{ number, 12, 0.12345, -1.5e-7 });
    try expectSameLine(.err, .ops, "{s}: {s} ({t}, {any})", .{ "save", @errorName(error.AccessDenied), error.NotFound, @as(?u8, null) });
    try expectSameLine(.debug, .net, "{t} {any} {x:0>4} {c}{{}}", .{ Color.green, [_]u8{ 1, 2, 3 }, number, 'z' });
    try expectSameLine(.info, .net, "{f} {s:>12}|{s:<6}|", .{ std.json.fmt(.{ .name = "a \"b\"", .rows = number }, .{}), "right", "left" });
}

test "a line is cut where the buffer ends, and whole on the console however long it is" {
    const long: [4 * log_buffer.max_line_len + 100]u8 = @splat('x');
    inline for (.{ log_buffer.max_line_len - 1, log_buffer.max_line_len, log_buffer.max_line_len + 1, 4 * log_buffer.max_line_len, long.len }) |length| {
        try expectSameLine(.warn, .ops, "{s}", .{long[0..length]});
        try expectSameLine(.warn, .ops, "{s}{d}", .{ long[0..length], 1234 });
    }
}

test "a secret is on neither the console nor in the buffer, also where the line is cut" {
    try secret_words.hold("made-up-token");
    defer secret_words.letGo("made-up-token");
    const before: [4 * log_buffer.max_line_len - 9]u8 = @splat('x');
    for ([_][]const u8{ "", &before }) |start| {
        const line: log_buffer.Line = .of("{s}{s} and more", &.{ start, "made-up-token" });
        var shown: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer shown.deinit();
        var text: log_buffer.Text = undefined;
        text.fill(line, text.buffer.len);
        try log_console.showOn(.{ .writer = &shown.writer, .mode = .no_color }, .info, "agent", line, &text);
        try expect(std.mem.indexOf(u8, shown.written(), "made") == null);
        try expect(std.mem.indexOf(u8, shown.written(), "*********") != null);
    }
}
