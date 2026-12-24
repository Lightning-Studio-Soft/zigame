//! **A file that is written beside the one whose place it takes**, and lets go
//! of the folder whatever happens. The pinned standard library's
//! `Dir.createFileAtomic` opens the folder of the path it is given, and leaves
//! it open when no file can be made in there: a folder that may only be read,
//! a full disk. So each save held one folder more open, and on Windows nobody
//! can rename a folder above one that is open until zigame ends.
//!
//! ```
//! var staged = try staged_file.create(.cwd(), io, path, .{ .replace = true });
//! defer staged.deinit(io);
//! try staged.file.writeStreamingAll(io, bytes);
//! try staged.replace(io);
//! ```
//!
//! `staged_file_tests.zig` reads `src/` for a call of the library's own.
const std = @import("std");

const Dir = std.Io.Dir;

/// What the library's `Dir.createFileAtomic` can fail with, and what making
/// the folder can.
pub const Error = Dir.CreateFileAtomicError || Dir.CreateDirPathError;

/// The file that will stand at `path` within `dir`. The caller ends it with its
/// `deinit`, after its `replace` or `link` too.
pub fn create(dir: Dir, io: std.Io, path: []const u8, options: Dir.CreateFileAtomicOptions) Error!std.Io.File.Atomic {
    const folder_path = std.fs.path.dirname(path) orelse return dir.createFileAtomic(io, path, options);
    if (options.make_path) try dir.createDirPath(io, folder_path);
    const folder = try dir.openDir(io, folder_path, .{});
    errdefer folder.close(io);
    var staged = try folder.createFileAtomic(io, std.fs.path.basename(path), .{
        .permissions = options.permissions,
        .replace = options.replace,
    });
    staged.close_dir_on_deinit = true;
    return staged;
}

test {
    _ = @import("staged_file_tests.zig");
}
