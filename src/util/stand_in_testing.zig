//! **Where the stand-in is** (`tests/stand_in/main.zig`): the small program a
//! test starts in the place of one that is not zigame's own, such as an older
//! zigame. `build.zig` gives every test binary one for its own target, so such a
//! test runs on every system and needs no shell.
const std = @import("std");

/// Its absolute path, so that it starts in whatever folder a test runs it in.
pub fn path(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, @import("stand_in").exe, arena);
}
