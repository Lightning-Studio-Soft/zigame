//! **A file that several zigames write**: two commands at the same moment, two
//! editors, an editor and a command beside it. `replace` puts a whole file in
//! place, so whoever reads it gets the old one or the new one, and two writers
//! never share a file on the way. Whoever changes what others change too, such
//! as a list they all add to, takes its `Turn` first and reads the file then:
//!
//! ```zig
//! var turn: whole_file.Turn = try .take(io, path);
//! defer turn.end(io);
//! var list = try load(io, path);
//! list.add(one);
//! try whole_file.replace(io, path, list.encode(), .{});
//! ```
const std = @import("std");
const builtin = @import("builtin");
const held_file = @import("held_file.zig");
const patient_lock = @import("patient_lock.zig");
const shared_file = @import("shared_file.zig");
const staged_file = @import("staged_file.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// Whose the file is, and what happens where it cannot be replaced.
pub const Options = struct {
    /// The person's alone, such as a key, whoever could read the one before.
    private: bool = false,
    /// Written where it is, as an ordinary write does, when it is a link or
    /// when its folder takes no new file; and refused, as that is, when this
    /// program may not write the file: somebody made it read-only.
    in_place: bool = false,
    /// On the disk before it takes its place, not only on its way there: something that
    /// can't be made again relies on it, should the computer stop.
    flushed: bool = false,
};

/// `0600` where a file has such a mode; Windows keeps the folder's.
pub const private_file: std.Io.File.Permissions = if (@hasDecl(std.Io.File.Permissions, "fromMode")) .fromMode(0o600) else .default_file;

/// Write `bytes` to `path`, in a folder that is there. The file is written
/// under a name of its own beside it and then takes its place; one that
/// another program has open is asked for again (`held_file.zig`). It keeps the
/// permissions of the one before: a script stays a program.
pub fn replace(io: std.Io, path: []const u8, bytes: []const u8, options: Options) !void {
    const cwd = Dir.cwd();
    // Windows' library asks four seconds for a file that another program keeps shut, each time somebody opens it.
    var held = false;
    const there: ?std.Io.File.Stat = if (options.private and !options.in_place) null else cwd.statFile(io, path, .{ .follow_symlinks = !options.in_place }) catch |err| blk: {
        held = err == error.FileBusy;
        break :blk null;
    };
    if (options.in_place) if (there) |stat| {
        if (stat.kind == .sym_link) return cwd.writeFile(io, .{ .sub_path = path, .data = bytes });
        held = try isHeld(io, path);
    };
    const permissions: std.Io.File.Permissions = if (options.private) private_file else if (there) |stat| stat.permissions else .default_file;
    put(io, path, bytes, permissions, options.flushed) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied, error.FileBusy => {
            if (!options.in_place) return err;
            // Whoever keeps everybody from writing it does so here too.
            if (held) return error.FileBusy;
            try cwd.writeFile(io, .{ .sub_path = path, .data = bytes });
        },
        else => return err,
    };
}

/// Whether another program keeps everybody from writing the file; an error when nobody may. Taking its place asks only
/// whether the folder may be written.
fn isHeld(io: std.Io, path: []const u8) error{ AccessDenied, PermissionDenied }!bool {
    var tries: held_file.Tries = .{};
    while (true) {
        const file = Dir.cwd().openFile(io, path, .{ .mode = .write_only }) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => |refused| if (tries.again(io, err)) continue else return refused,
            error.FileBusy => return true,
            // Whatever else it is, the write says it.
            else => return false,
        };
        file.close(io);
        return false;
    }
}

/// What was written to `file` is on the disk, and not only on its way there. A disk that
/// can't say so is taken as it is.
pub fn flush(io: std.Io, file: std.Io.File) !void {
    file.sync(io) catch |err| switch (err) {
        error.InputOutput, error.NoSpaceLeft, error.DiskQuota, error.Canceled => return err,
        error.AccessDenied, error.Unexpected => {},
    };
}

fn put(io: std.Io, path: []const u8, bytes: []const u8, permissions: std.Io.File.Permissions, flushed: bool) !void {
    var staged = try staged_file.create(.cwd(), io, path, .{ .replace = true, .permissions = permissions });
    defer staged.deinit(io);
    try staged.file.writeStreamingAll(io, bytes);
    if (flushed) try flush(io, staged.file);
    var tries: held_file.Tries = .{};
    while (true) {
        staged.replace(io) catch |err| if (tries.again(io, err)) continue else return switch (err) {
            // What the library makes of Windows' word for a file that somebody has open and lets nobody replace.
            error.Unexpected => if (builtin.os.tag == .windows) error.FileBusy else err,
            else => err,
        };
        return;
    }
}

/// The file at `path`, or null when there is none. One that another program
/// has open is asked for again, so that a list that is busy for a moment is not
/// taken for an empty one. Caller frees.
pub fn read(allocator: Allocator, io: std.Io, path: []const u8, limit: usize) !?[]u8 {
    var tries: held_file.Tries = .{};
    while (true) return Dir.cwd().readFileAlloc(io, path, allocator, .limited(limit)) catch |err| {
        if (err == error.FileNotFound or err == error.NotDir) return null;
        if (tries.again(io, err)) continue;
        return err;
    };
}

/// What a `Turn` locks: one file for all those of a folder. It stays there,
/// the lock does not: the system lets go of it when a program ends.
pub const lock_name = "writing.lock";

/// So long may nothing move in the folder while another one has the turn: it hangs
/// then. The lock of one that ended is gone, and a slow one's files come and go.
/// The editor waits on the thread that draws, so it is no longer than a window may
/// stand still. A test makes it short.
pub var quiet_ms: u32 = 2_000;
/// So long is waited in all, whatever moves in the folder: Windows calls a window that stands still for five seconds
/// "Not responding".
pub var most_ms: u32 = 4_000;

/// **One at a time**, from the read to the write of a file that others change
/// too. Never one inside another in the same folder.
pub const Turn = struct {
    lock: ?std.Io.File = null,

    /// Wait for the turn to change `path`, and make its folder. Where a file
    /// cannot be locked there are no turns, and it is still replaced whole. An error
    /// when another one hangs with the turn: whoever wrote without it would write
    /// over what the other one adds.
    pub fn take(io: std.Io, path: []const u8) error{AnotherZigameIsWriting}!Turn {
        return ask(io, path, true);
    }

    /// `take` for who comes again on a later frame: the error at once when another one has the turn.
    pub fn takeNow(io: std.Io, path: []const u8) error{AnotherZigameIsWriting}!Turn {
        return ask(io, path, false);
    }

    fn ask(io: std.Io, path: []const u8, patient: bool) error{AnotherZigameIsWriting}!Turn {
        const folder_path = std.fs.path.dirname(path) orelse ".";
        Dir.cwd().createDirPath(io, folder_path) catch return .{};
        var folder = Dir.cwd().openDir(io, folder_path, .{}) catch return .{};
        defer folder.close(io);
        const lock = shared_file.create(folder, io, lock_name, .{}) catch return .{};
        const had = (if (patient) patient_lock.takeWithin(io, lock, .exclusive, &.{.{ .path = folder_path }}, quiet_ms, most_ms) else lock.tryLock(io, .exclusive)) catch {
            lock.close(io);
            return .{};
        };
        if (had) return .{ .lock = lock };
        lock.close(io);
        return error.AnotherZigameIsWriting;
    }

    pub fn end(self: *Turn, io: std.Io) void {
        const lock = self.lock orelse return;
        lock.unlock(io);
        lock.close(io);
        self.lock = null;
    }
};

test {
    _ = @import("whole_file_tests.zig");
}
