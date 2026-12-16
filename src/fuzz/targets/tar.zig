//! Fuzz target: the ustar reader (`package/archive.zig`) — the single-file
//! game's payload and a downloaded update's `.tar.gz`, both read as untrusted.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const archive = @import("../../package/archive.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// The ustar reader (`package/archive.zig`): the single-file game's payload
/// and a downloaded update's `.tar.gz`, both read as untrusted.
pub const target = Target{
    .name = "tar",
    .format = .binary,
    .run = runTar,
    .dictionary = &.{ "ustar\x0000", "../", "/", "C:", "0000644\x00", "00000000000\x00" },
};

fn runTar(allocator: Allocator, input: []const u8) anyerror!void {
    _ = allocator;
    var source = std.Io.Reader.fixed(input);
    var entries = archive.Reader{ .in = &source };
    var sink_buffer: [256]u8 = undefined;
    var sink = std.Io.Writer.Discarding.init(&sink_buffer);
    var count: usize = 0;
    while (try entries.next()) |entry| : (count += 1) {
        // Every entry a reader returns is one the extractor would write.
        try archive.validatePath(entry.path);
        if (count % 2 == 0 and entry.kind == .file) try entries.streamEntry(&sink.writer);
    }
}
