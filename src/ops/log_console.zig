//! The log's way onto stderr. A file of its own because a browser has none: there
//! `log_buffer.zig` is the whole logger, and it has to compile without this one.
const std = @import("std");
const log_buffer = @import("log_buffer.zig");
const secret_words = @import("../util/secret_words.zig");

/// One line into the buffer, and onto stderr when it `shows` there.
pub fn write(level: std.log.Level, scope_name: []const u8, shows: bool, line: log_buffer.Line) void {
    var text: log_buffer.Text = undefined;
    text.fill(line, if (shows) text.buffer.len else log_buffer.max_line_len);
    if (shows) show(level, scope_name, line, &text);
    log_buffer.keep(level, scope_name, &text);
}

/// What `std.log.defaultLog` does.
pub fn show(level: std.log.Level, scope_name: []const u8, line: log_buffer.Line, text: *log_buffer.Text) void {
    const io = std.Options.debug_io;
    const before = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(before);
    var buffer: [64]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer).terminal();
    defer std.debug.unlockStderr();
    showOn(stderr, level, scope_name, line, text) catch {};
}

/// Write the line as `std.log.defaultLogFileTerminal` does. One that is longer
/// than `text` has room for is still shown whole, unless there are secrets to
/// hide: then it is cut.
pub fn showOn(terminal: std.Io.Terminal, level: std.log.Level, scope_name: []const u8, line: log_buffer.Line, text: *log_buffer.Text) std.Io.Writer.Error!void {
    terminal.setColor(switch (level) {
        .err => .red,
        .warn => .yellow,
        .info => .green,
        .debug => .magenta,
    }) catch {};
    terminal.setColor(.bold) catch {};
    try terminal.writer.writeAll(switch (level) {
        inline else => |known| known.asText(),
    });
    terminal.setColor(.reset) catch {};
    terminal.setColor(.dim) catch {};
    terminal.setColor(.bold) catch {};
    if (scope_name.len > 0) {
        try terminal.writer.writeByte('(');
        try terminal.writer.writeAll(scope_name);
        try terminal.writer.writeByte(')');
    }
    try terminal.writer.writeAll(": ");
    terminal.setColor(.reset) catch {};
    if (!text.whole and secret_words.count() == 0) {
        try line.print(line.values, terminal.writer);
    } else {
        const shown = text.buffer[0..text.length];
        if (text.whole) secret_words.hide(shown) else _ = secret_words.hideCut(shown);
        try terminal.writer.writeAll(shown);
    }
    try terminal.writer.writeByte('\n');
}
