//! Fuzz target: the look into a packed file of a project
//! (`project/packed_files.zig`), which a build does for every one it finds.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const packed_files = @import("../../project/packed_files.zig");

/// A `.zip`, `.tar`, `.tar.gz` or `.deb` of anybody's.
pub const target = fuzz.Target{
    .name = "packed_file",
    .format = .binary,
    .run = run,
    .dictionary = &.{ "PK\x01\x02", "PK\x05\x06", "PK\x06\x06", "PK\x06\x07", "ustar\x00", "\x1f\x8b\x08", "!<arch>\ndebian-binary", "`\n", "control.tar.gz", "md5sums", "zigame-launch.json", "THIRD_PARTY_NOTICES.md", "\x7fELF", ".env", "77777777777\x00" },
};

fn run(_: std.mem.Allocator, input: []const u8) anyerror!void {
    var buffer: [packed_files.max_path]u8 = undefined;
    switch (packed_files.lookIn(.{ .bytes = input }, .{}, &buffer)) {
        .private => |path| {
            // It is printed as it is.
            for (path) |byte| if (byte < ' ' or byte == 0x7f) return error.FuzzOracle;
            if (path.len == 0) return error.FuzzOracle;
        },
        // Nobody gave it a time.
        .unlooked => return error.FuzzOracle,
        .nothing, .build, .sealed => {},
    }
}
