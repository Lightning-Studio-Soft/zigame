//! Where the rows of `zigame scene <dir> edit` come from: the JSON itself, a
//! file that holds it, or standard input (`-`). Apart from the command so a
//! test reads it without the renderer the command opens.
const std = @import("std");
const Writer = std.Io.Writer;

/// The most bytes of rows a `scene edit` reads.
pub const max_rows_bytes = 16 * 1024 * 1024;

/// The rows a `scene edit` takes: the JSON itself (`[...]`), `-` for
/// standard input, or the path of a file that holds them. Null after saying
/// what could not be read.
pub fn readRows(io: std.Io, arena: std.mem.Allocator, source: []const u8, out: *Writer) !?[]const u8 {
    if (std.mem.eql(u8, source, "-")) {
        var buffer: [4096]u8 = undefined;
        var stdin = std.Io.File.stdin().readerStreaming(io, &buffer);
        return stdin.interface.allocRemaining(arena, .limited(max_rows_bytes)) catch |err| {
            try out.print("zigame: could not read the rows from standard input ({s})\n", .{@errorName(err)});
            return null;
        };
    }
    const start = std.mem.trimStart(u8, source, " \t\r\n");
    if (start.len > 0 and (start[0] == '[' or start[0] == '{')) return source;
    return std.Io.Dir.cwd().readFileAlloc(io, source, arena, .limited(max_rows_bytes)) catch |err| {
        try out.print("zigame: could not read the rows from {s} ({s})\n", .{ source, @errorName(err) });
        return null;
    };
}
