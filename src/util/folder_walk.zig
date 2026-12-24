//! **The end of a walk through a folder**, which closes every folder it is
//! still in. The pinned standard library's own `deinit` gives the memory back
//! and leaves them open, whatever its comment says. So a walk that stops early,
//! at the file it looked for, at a limit or at an error, kept one folder open
//! for every level it was down: importing a file that the project already has
//! did it each time, and a program that a Mac's Finder started may have only
//! 256 files open. On Windows nobody, Git and the person included, can rename a
//! folder above one that is open ("Access is denied"), so the project's own
//! folders kept their names until zigame ended.
//!
//! ```
//! var walker = try dir.walk(allocator);
//! defer folder_walk.end(&walker, io);
//! ```
//!
//! `folder_walk_tests.zig` reads `src/` for a walk that ends in another way.
const std = @import("std");

/// Ends a `std.Io.Dir.Walker` or `std.Io.Dir.SelectiveWalker`, after its last
/// entry or before it. The folder that the walk began in stays open: who opened
/// it closes it.
pub fn end(walker: anytype, io: std.Io) void {
    const inner: *std.Io.Dir.SelectiveWalker = if (@TypeOf(walker) == *std.Io.Dir.Walker) &walker.inner else walker;
    for (inner.stack.items, 0..) |*folder, depth| {
        if (depth > 0) folder.iter.reader.dir.close(io);
    }
    inner.deinit();
}

test {
    _ = @import("folder_walk_tests.zig");
}
