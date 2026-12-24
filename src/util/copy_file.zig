//! A file copy that fails with the reason when it cannot be written.
//!
//! The pinned std's `Dir.copyFile` sends the bytes with sendfile, whose
//! failure the file writer keeps in `write_file_err`, and then unwraps
//! `file_writer.err.?`, which is null: a copy that runs out of disk, quota or
//! file size panics ("attempt to use null value") instead of returning
//! `error.NoSpaceLeft`. The 2026-11-13 Linux verify hit it in a /publish
//! Build while the disk was full. This is std's copy step for step, with the
//! writer's three error fields read in turn; nothing in src/ calls std's
//! (`copy_file_tests.zig` scans for it).
const std = @import("std");
const staged_file = @import("staged_file.zig");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;

/// What std's `Dir.copyFile` can fail with, and what its sendfile and seek
/// paths can.
pub const Error = Dir.CopyFileError || File.Writer.WriteFileError || File.Writer.SeekError;

/// Atomically creates `dest_path` within `dest_dir` with the bytes of
/// `source_path` within `source_dir`, as std's `Dir.copyFile` does; a write
/// that fails returns its error and leaves nothing under `dest_path`.
pub fn copyFile(
    source_dir: Dir,
    source_path: []const u8,
    dest_dir: Dir,
    dest_path: []const u8,
    io: Io,
    options: Dir.CopyFileOptions,
) Error!void {
    const file = try source_dir.openFile(io, source_path, .{});
    var file_reader: File.Reader = .init(file, io, &.{});
    defer file_reader.file.close(io);

    const permissions = options.permissions orelse blk: {
        const stat = try file_reader.file.stat(io);
        file_reader.size = stat.size;
        break :blk stat.permissions;
    };

    var atomic_file = try staged_file.create(dest_dir, io, dest_path, .{
        .permissions = permissions,
        .make_path = options.make_path,
        .replace = options.replace,
    });
    defer atomic_file.deinit(io);

    var buffer: [1024]u8 = undefined; // used only when fd-to-fd is not available
    var file_writer = atomic_file.file.writer(io, &buffer);

    _ = file_writer.interface.sendFileAll(&file_reader, .unlimited) catch |err| switch (err) {
        error.ReadFailed => return file_reader.err orelse error.ReadFailed,
        error.WriteFailed => return writeFailure(&file_writer),
    };
    file_writer.flush() catch return writeFailure(&file_writer);

    switch (options.replace) {
        true => try atomic_file.replace(io),
        false => try atomic_file.link(io),
    }
}

/// Why `writer` failed: a plain write keeps it in `err`, sendfile in
/// `write_file_err`, a seek in `seek_err`.
fn writeFailure(writer: *const File.Writer) Error {
    if (writer.err) |err| return err;
    if (writer.write_file_err) |err| return err;
    if (writer.seek_err) |err| return err;
    return error.Unexpected; // a failed write that kept no reason

}
