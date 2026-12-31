//! `whole_file`: a file that several write at once is always one of theirs and
//! whole, and what each of them adds in its turn is there at the end.
const std = @import("std");
const builtin = @import("builtin");
const whole_file = @import("whole_file.zig");
const whole_file_testing = @import("whole_file_testing.zig");

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;

const Scratch = struct {
    tmp: testing.TmpDir,
    path: []u8,

    fn init() !Scratch {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        return .{ .tmp = tmp, .path = try std.fs.path.join(allocator, &.{ buffer[0..length], "list.txt" }) };
    }

    fn deinit(self: *Scratch) void {
        allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn write(self: *Scratch, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = "list.txt", .data = bytes });
    }

    fn expectText(self: *Scratch, wanted: []const u8) !void {
        const bytes = (try whole_file.read(allocator, io, self.path, 1 << 20)).?;
        defer allocator.free(bytes);
        try testing.expectEqualStrings(wanted, bytes);
    }

    /// Nobody may write it: 0444, or Windows' read-only attribute.
    fn makeReadOnly(self: *Scratch) !void {
        const windows = builtin.os.tag == .windows;
        const file = try std.Io.Dir.cwd().openFile(io, self.path, .{ .mode = if (windows) .read_write else .read_only });
        defer file.close(io);
        try file.setPermissions(io, if (windows) @fromBackingInt(@bitCast(std.os.windows.FILE.ATTRIBUTE{ .READONLY = true })) else .fromMode(0o444));
    }

    /// What is in the folder beside the list and its lock.
    fn left(self: *Scratch) !usize {
        var folder = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(self.path).?, .{ .iterate = true });
        defer folder.close(io);
        var iterator = folder.iterate();
        var found: usize = 0;
        while (try iterator.next(io)) |entry| {
            if (std.mem.eql(u8, entry.name, "list.txt") or std.mem.eql(u8, entry.name, whole_file.lock_name)) continue;
            found += 1;
        }
        return found;
    }
};

/// One writer of several, with an `Io` of its own as another program has.
const Writer = struct {
    path: []const u8,
    letter: u8,
    failure: ?anyerror = null,

    const times = 12;
    const length = 96 << 10;

    fn replaceAll(self: *Writer) void {
        self.replaceTimes() catch |err| {
            self.failure = err;
        };
    }

    fn replaceTimes(self: *Writer) !void {
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
        defer threaded.deinit();
        const bytes = try std.heap.page_allocator.alloc(u8, length);
        defer std.heap.page_allocator.free(bytes);
        @memset(bytes, self.letter);
        for (0..times) |_| try whole_file.replace(threaded.io(), self.path, bytes, .{});
    }

    fn addAll(self: *Writer) void {
        self.addTimes() catch |err| {
            self.failure = err;
        };
    }

    /// Reads the list, adds a letter and writes it back, each time in its turn.
    fn addTimes(self: *Writer) !void {
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
        defer threaded.deinit();
        const own = threaded.io();
        for (0..times) |_| {
            // However slow the machine is: what is asked here is that nobody writes without a turn.
            var turn = while (true) break whole_file.Turn.take(own, self.path) catch continue;
            defer turn.end(own);
            const before: []const u8 = try whole_file.read(std.heap.page_allocator, own, self.path, 1 << 20) orelse "";
            defer std.heap.page_allocator.free(before);
            const after = try std.mem.concat(std.heap.page_allocator, u8, &.{ before, &.{self.letter} });
            defer std.heap.page_allocator.free(after);
            try whole_file.replace(own, self.path, after, .{});
        }
    }
};

test "a file that two write at once is always one of theirs and whole, and nothing is left beside it" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try scratch.write("a");
    var writers = [_]Writer{ .{ .path = scratch.path, .letter = 'a' }, .{ .path = scratch.path, .letter = 'b' } };
    var threads: [writers.len]std.Thread = undefined;
    for (&writers, &threads) |*writer, *thread| thread.* = try std.Thread.spawn(.{}, Writer.replaceAll, .{writer});
    var torn: usize = 0;
    for (0..60) |_| {
        const bytes = (whole_file.read(allocator, io, scratch.path, 1 << 20) catch continue) orelse {
            torn += 1;
            continue;
        };
        defer allocator.free(bytes);
        torn += @intFromBool(bytes.len != 1 and bytes.len != Writer.length);
        for (bytes) |byte| if (byte != bytes[0]) {
            torn += 1;
            break;
        };
    }
    for (threads) |thread| thread.join();
    for (writers) |writer| if (writer.failure) |err| return err;
    try testing.expectEqual(@as(usize, 0), torn);
    try testing.expectEqual(@as(usize, 0), try scratch.left());
}

test "what another one has half written beside the file is neither used nor touched" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    // The one name that every writer shared before.
    const half_written = "list.txt.tmp";
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = half_written, .data = "half of ano" });
    try whole_file.replace(io, scratch.path, "mine", .{});
    try scratch.expectText("mine");
    const theirs = try scratch.tmp.dir.readFileAlloc(io, half_written, allocator, .limited(64));
    defer allocator.free(theirs);
    try testing.expectEqualStrings("half of ano", theirs);
}

test "what each of four adds to one list in its turn is in it at the end" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    var writers: [4]Writer = undefined;
    for (&writers, "abcd") |*writer, letter| writer.* = .{ .path = scratch.path, .letter = letter };
    var threads: [writers.len]std.Thread = undefined;
    for (&writers, &threads) |*writer, *thread| thread.* = try std.Thread.spawn(.{}, Writer.addAll, .{writer});
    for (threads) |thread| thread.join();
    for (writers) |writer| if (writer.failure) |err| return err;
    const bytes = (try whole_file.read(allocator, io, scratch.path, 1 << 20)).?;
    defer allocator.free(bytes);
    try testing.expectEqual(@as(usize, writers.len * Writer.times), bytes.len);
    for ("abcd") |letter| try testing.expectEqual(@as(usize, Writer.times), std.mem.countScalar(u8, bytes, letter));
}

test "a turn that somebody never gives back is an error, and not a turn without its lock" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    var hung: whole_file_testing.Hung = try .begin(io, scratch.path);
    defer hung.end(io);
    try expect(hung.turn.lock != null);
    try testing.expectError(error.AnotherZigameIsWriting, whole_file.Turn.take(io, scratch.path));
    try testing.expectError(error.AnotherZigameIsWriting, whole_file.Turn.takeNow(io, scratch.path));
}

test "a turn is waited for no longer than its limit in all, whatever moves in the folder" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    var hung: whole_file_testing.Hung = try .begin(io, scratch.path);
    defer hung.end(io);
    // As if something always moved: without the limit this waits for weeks.
    whole_file.quiet_ms = std.math.maxInt(u32);
    const usual = whole_file.most_ms;
    whole_file.most_ms = 20;
    defer whole_file.most_ms = usual;
    try testing.expectError(error.AnotherZigameIsWriting, whole_file.Turn.take(io, scratch.path));
}

test "a turn that was given back is there for the next one" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    for (0..3) |_| {
        var turn: whole_file.Turn = try .take(io, scratch.path);
        defer turn.end(io);
        try expect(turn.lock != null);
    }
}

test "a key is the person's alone, whoever could read the file before it" {
    if (comptime !std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try scratch.write("before");
    try scratch.tmp.dir.setFilePermissions(io, "list.txt", .fromMode(0o644), .{});
    try whole_file.replace(io, scratch.path, "a key", .{ .private = true });
    const stat = try std.Io.Dir.cwd().statFile(io, scratch.path, .{});
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    try scratch.expectText("a key");
}

test "settings that are a link are written where the link leads, and it stays one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // A link needs a right there.
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "kept elsewhere.txt", .data = "before" });
    try scratch.tmp.dir.symLink(io, "kept elsewhere.txt", "list.txt", .{});
    try whole_file.replace(io, scratch.path, "after", .{ .in_place = true });
    const stat = try std.Io.Dir.cwd().statFile(io, scratch.path, .{ .follow_symlinks = false });
    try testing.expectEqual(std.Io.File.Kind.sym_link, stat.kind);
    try scratch.expectText("after");
}

test "settings that somebody made read-only stay as they are" {
    // Such a mode stops everybody but root.
    if (builtin.os.tag == .linux and std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try scratch.write("mine");
    try scratch.makeReadOnly();
    try testing.expectError(error.AccessDenied, whole_file.replace(io, scratch.path, "another's", .{ .in_place = true }));
    try scratch.expectText("mine");
}

/// The test's own `Io`, but for the list, which another program has open and lets nobody replace: how often somebody
/// waited for it.
const Held = struct {
    vtable: std.Io.VTable,

    const Others = enum { read_and_write, read, nothing };
    var others: Others = undefined;
    var waits: usize = 0;

    fn init(may: Others) Held {
        others = may;
        waits = 0;
        var vtable = io.vtable.*;
        vtable.dirStatFile = stat;
        vtable.dirOpenFile = open;
        vtable.dirCreateFile = create;
        vtable.dirRename = rename;
        return .{ .vtable = vtable };
    }

    fn is(path: []const u8) bool {
        return std.mem.endsWith(u8, path, "list.txt");
    }

    fn stat(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.StatFileOptions) std.Io.Dir.StatFileError!std.Io.File.Stat {
        if (!is(path) or others != .nothing) return io.vtable.dirStatFile(userdata, dir, path, options);
        waits += 1;
        return error.FileBusy;
    }

    fn open(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
        if (!is(path) or others == .read_and_write or (others == .read and options.mode == .read_only)) return io.vtable.dirOpenFile(userdata, dir, path, options);
        waits += 1;
        return error.FileBusy;
    }

    fn create(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
        if (!is(path) or others == .read_and_write) return io.vtable.dirCreateFile(userdata, dir, path, options);
        waits += 1;
        return error.FileBusy;
    }

    fn rename(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, new_dir: std.Io.Dir, new_path: []const u8) std.Io.Dir.RenameError!void {
        if (is(new_path)) return if (builtin.os.tag == .windows) error.Unexpected else error.AccessDenied;
        return io.vtable.dirRename(userdata, dir, path, new_dir, new_path);
    }
};

test "a file that another program keeps from being written is waited for once, and stays" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try scratch.write("before");
    for ([_]Held.Others{ .read, .nothing }) |others| {
        const held = Held.init(others);
        const own: std.Io = .{ .userdata = io.userdata, .vtable = &held.vtable };
        try testing.expectError(error.FileBusy, whole_file.replace(own, scratch.path, "after", .{ .in_place = true }));
        // On Windows a wait is four seconds long.
        try testing.expectEqual(1, Held.waits);
        try scratch.expectText("before");
        try testing.expectEqual(0, try scratch.left());
    }
}

test "a file that another program lets others write and not replace is written where it is" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try scratch.write("before");
    const held = Held.init(.read_and_write);
    const own: std.Io = .{ .userdata = io.userdata, .vtable = &held.vtable };
    try testing.expectError(if (builtin.os.tag == .windows) error.FileBusy else error.AccessDenied, whole_file.replace(own, scratch.path, "after", .{}));
    try scratch.expectText("before");
    try whole_file.replace(own, scratch.path, "after", .{ .in_place = true });
    try scratch.expectText("after");
    try testing.expectEqual(0, try scratch.left());
}

test "a folder where the file should be is an error, and not a file that is not there" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try std.Io.Dir.cwd().createDirPath(io, scratch.path);
    if (whole_file.read(allocator, io, scratch.path, 1 << 10)) |read| {
        if (read) |bytes| allocator.free(bytes);
        return error.TestExpectedError;
    } else |_| {}
}

test "settings in a folder that takes no new file are written all the same" {
    if (builtin.os.tag != .linux or std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try scratch.write("before");
    var folder = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(scratch.path).?, .{ .iterate = true });
    defer folder.close(io);
    try folder.setPermissions(io, .fromMode(0o555));
    defer folder.setPermissions(io, .fromMode(0o755)) catch {};
    try testing.expectError(error.AccessDenied, whole_file.replace(io, scratch.path, "refused", .{}));
    try scratch.expectText("before");
    try whole_file.replace(io, scratch.path, "after", .{ .in_place = true });
    try scratch.expectText("after");
}
