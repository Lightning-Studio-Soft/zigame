//! A fatal signal says what happened before the process dies of it
//! (`fatal_signal.zig`). On Linux a forked child really crashes; nowhere else,
//! because macOS shows "quit unexpectedly" for one: there the same handler
//! takes a signal that kills nobody.

const std = @import("std");
const builtin = @import("builtin");
const crash_report = @import("crash_report.zig");
const fatal_signal = @import("fatal_signal.zig");

const posix = std.posix;
const linux = std.os.linux;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A scratch folder for the reports and for what went to stderr.
const Scratch = struct {
    tmp: std.testing.TmpDir,
    path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    path_length: usize = 0,
    stderr: std.Io.File,

    fn init() !Scratch {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        var scratch: Scratch = .{ .tmp = tmp, .stderr = try tmp.dir.createFile(io, "stderr.txt", .{}) };
        scratch.path_length = try tmp.dir.realPath(io, &scratch.path_buffer);
        return scratch;
    }

    fn deinit(self: *Scratch) void {
        self.stderr.close(io);
        self.tmp.cleanup();
    }

    fn path(self: *const Scratch) []const u8 {
        return self.path_buffer[0..self.path_length];
    }

    /// The one report in the folder, or null. Caller frees.
    fn report(self: *Scratch) !?[]u8 {
        var found: ?[]u8 = null;
        errdefer if (found) |text| allocator.free(text);
        var files = self.tmp.dir.iterate();
        while (try files.next(io)) |file| {
            if (!std.mem.startsWith(u8, file.name, "crash-")) continue;
            try expect(found == null);
            found = try self.tmp.dir.readFileAlloc(io, file.name, allocator, .limited(1024 * 1024));
        }
        return found;
    }

    fn said(self: *Scratch) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, "stderr.txt", allocator, .limited(1024 * 1024));
    }
};

/// How a child ends.
const End = enum { bad_write, bad_call, panic_then_abort, sent };

noinline fn writeNowhere() void {
    var address: usize = 0x1230;
    std.mem.doNotOptimizeAway(&address);
    @as(*volatile u32, @ptrFromInt(address)).* = 1;
    std.mem.doNotOptimizeAway(&address);
}

noinline fn callNowhere() void {
    var address: usize = 0x1230;
    std.mem.doNotOptimizeAway(&address);
    @as(*const fn () callconv(.c) void, @ptrFromInt(address))();
    std.mem.doNotOptimizeAway(&address);
}

noinline fn crash(end: End) void {
    switch (end) {
        .bad_write => writeNowhere(),
        .bad_call => callNowhere(),
        .panic_then_abort => {
            _ = crash_report.onPanic("a deliberate panic", null, null);
            posix.raise(.ABRT) catch {};
        },
        .sent => posix.raise(.SEGV) catch {},
    }
    std.mem.doNotOptimizeAway(&end);
}

/// A forked copy of this process that crashes, holding the lock every print
/// takes. The signal it died of. Only system calls between the fork and the
/// crash: this process has other threads.
fn crashChild(scratch: *Scratch, end: End, reports_on: bool) !posix.SIG {
    const child = linux.fork();
    if (linux.errno(child) != .SUCCESS) return error.ForkFailed;
    if (child == 0) {
        // No core dump, and no crash notification, for a crash on purpose.
        _ = linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
        _ = linux.dup2(scratch.stderr.handle, posix.STDERR_FILENO);
        crash_report.configure(.{ .enabled = reports_on, .directory = scratch.path() });
        // The safe builds' own handler is in place: this one is told of a
        // process that has none.
        const default: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
        for (fatal_signal.fatal_signals) |signal| posix.sigaction(signal, &default, null);
        fatal_signal.installOn(&fatal_signal.fatal_signals);
        var buffer: [64]u8 = undefined;
        _ = std.debug.lockStderr(&buffer);
        crash(end);
        linux.exit_group(0);
    }
    var status: i32 = 0;
    while (true) switch (linux.errno(linux.waitpid(@intCast(child), &status, 0))) {
        .SUCCESS => break,
        .INTR => continue,
        else => return error.WaitFailed,
    };
    if (!linux.W.IFSIGNALED(@bitCast(status))) return error.ChildLived;
    return linux.W.TERMSIG(@bitCast(status));
}

/// The addresses in zigame a report's stack names, in order.
fn addressesIn(text: []const u8) !std.ArrayList(usize) {
    var out: std.ArrayList(usize) = .empty;
    errdefer out.deinit(allocator);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "0x") or !std.mem.endsWith(u8, line, " in zigame")) continue;
        try out.append(allocator, try std.fmt.parseInt(usize, line[2..std.mem.findScalar(u8, line, ' ').?], 16));
    }
    return out;
}

fn inFunction(address: usize, function: anytype) bool {
    const start = fatal_signal.asLinked(@intFromPtr(function));
    return address >= start and address < start + 1024;
}

test "a bad memory access writes its report and its stack, with a lock held, and the process still dies of it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try expectEqual(posix.SIG.SEGV, try crashChild(&scratch, .bad_write, true));
    const said = try scratch.said();
    defer allocator.free(said);
    const report = try scratch.report() orelse return error.NoReport;
    defer allocator.free(report);
    try expect(std.mem.find(u8, report, "message: Segmentation fault at address 0x1230 (signal 11)\n") != null);
    try expect(std.mem.find(u8, said, ": Segmentation fault at address 0x1230 (signal 11)\n0x") != null);
    var addresses = try addressesIn(report);
    defer addresses.deinit(allocator);
    try expect(addresses.items.len >= 3);
    try expect(inFunction(addresses.items[0], &writeNowhere));
    try expect(inFunction(addresses.items[1], &crash));
    try expect(inFunction(addresses.items[2], &crashChild));
    // The same stack in both.
    try expect(std.mem.endsWith(u8, said, report[std.mem.find(u8, report, "stack:\n").? + "stack:\n".len ..]));
}

test "a call of a bad function pointer names who called it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try expectEqual(posix.SIG.SEGV, try crashChild(&scratch, .bad_call, true));
    const report = try scratch.report() orelse return error.NoReport;
    defer allocator.free(report);
    try expect(std.mem.find(u8, report, "stack:\n0x1230 in no file\n") != null);
    var addresses = try addressesIn(report);
    defer addresses.deinit(allocator);
    try expect(addresses.items.len >= 2);
    try expect(inFunction(addresses.items[0], &callNowhere));
    try expect(inFunction(addresses.items[1], &crash));
}

test "with crash reports off, a fatal signal is said on stderr and writes no file" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try expectEqual(posix.SIG.SEGV, try crashChild(&scratch, .sent, false));
    try expect(try scratch.report() == null);
    const said = try scratch.said();
    defer allocator.free(said);
    // Sent by a process, so there is no address to name.
    try expect(std.mem.find(u8, said, ": Segmentation fault (signal 11)\n0x") != null);
}

test "a panic's own abort is not reported a second time" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try expectEqual(posix.SIG.ABRT, try crashChild(&scratch, .panic_then_abort, false));
    const said = try scratch.said();
    defer allocator.free(said);
    try expectEqualStrings("", said);
}

/// Standard error in a file, until `restore`.
const Redirected = struct {
    old: posix.fd_t,

    fn to(file: std.Io.File) Redirected {
        const old: posix.fd_t = @intCast(posix.system.dup(posix.STDERR_FILENO));
        _ = posix.system.dup2(file.handle, posix.STDERR_FILENO);
        return .{ .old = old };
    }

    fn restore(self: Redirected) void {
        _ = posix.system.dup2(self.old, posix.STDERR_FILENO);
        _ = posix.system.close(self.old);
    }
};

test "the handler reports a signal, puts back the action it replaced and sends the signal on" {
    if (builtin.os.tag != .linux and !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    var scratch = try Scratch.init();
    defer scratch.deinit();
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    var before: posix.Sigaction = undefined;
    posix.sigaction(.USR1, &ignore, &before);
    defer posix.sigaction(.USR1, &before, null);
    crash_report.configure(.{ .enabled = true, .directory = scratch.path() });
    defer crash_report.resetForTest();
    fatal_signal.installOn(&.{.USR1});
    defer fatal_signal.resetForTest();
    {
        const redirected = Redirected.to(scratch.stderr);
        defer redirected.restore();
        try posix.raise(.USR1);
    }
    const report = try scratch.report() orelse return error.NoReport;
    defer allocator.free(report);
    const said = try scratch.said();
    defer allocator.free(said);
    var message_buffer: [64]u8 = undefined;
    const message = try std.fmt.bufPrint(&message_buffer, "message: Signal (signal {d})\n", .{@backingInt(posix.SIG.USR1)});
    try expect(std.mem.find(u8, report, message) != null);
    try expect(std.mem.find(u8, report, " in zigame\n") != null);
    try expect(std.mem.find(u8, said, " in zigame\n") != null);
    var now: posix.Sigaction = undefined;
    posix.sigaction(.USR1, null, &now);
    try expect(now.handler.handler == posix.SIG.IGN);
}

/// Who called this, as a report tells it from the registers a processor has at the start of a
/// function: no frame of its own yet, its caller's frame pointer, and where it returns to on the
/// stack (x86_64) or in the link register (arm64).
noinline fn toldAtTheStart(writer: *std.Io.Writer) void {
    var registers: std.debug.cpu_context.Native = .current();
    const frame: *const [2]usize = @ptrFromInt(@frameAddress());
    switch (builtin.cpu.arch) {
        .x86_64 => {
            registers.gprs.set(.rbp, frame[0]);
            registers.gprs.set(.rsp, @intFromPtr(&frame[1]));
        },
        .aarch64 => {
            registers.x[29] = frame[0];
            registers.x[30] = frame[1];
            registers.sp = @intFromPtr(frame) + @sizeOf(@TypeOf(frame.*));
        },
        else => comptime unreachable,
    }
    fatal_signal.writeCalls(writer, &registers);
}

noinline fn callsIt(writer: *std.Io.Writer) void {
    toldAtTheStart(writer);
    std.mem.doNotOptimizeAway(writer);
}

test "a function that has no frame of its own does not hide who called it" {
    if (builtin.os.tag != .linux and !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    defer fatal_signal.resetForTest();
    fatal_signal.findImage();
    var buffer: [8 * 1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    callsIt(&writer);
    var addresses = try addressesIn(writer.buffered());
    defer addresses.deinit(allocator);
    var found: usize = 0;
    for (addresses.items) |address| found += @intFromBool(inFunction(address, &callsIt));
    try expectEqual(1, found);
}

test "Windows: an exception nobody handles is reported, and left to Windows" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const windows = std.os.windows;
    var scratch = try Scratch.init();
    defer scratch.deinit();
    crash_report.configure(.{ .enabled = true, .directory = scratch.path() });
    defer crash_report.resetForTest();
    defer fatal_signal.resetForTest();
    var context: windows.CONTEXT = std.mem.zeroes(windows.CONTEXT);
    windows.ntdll.RtlCaptureContext(&context);
    var record: windows.EXCEPTION_RECORD = std.mem.zeroes(windows.EXCEPTION_RECORD);
    record.ExceptionCode = windows.EXCEPTION_ACCESS_VIOLATION;
    record.ExceptionInformation[1] = 0x1230;
    var pointers: windows.EXCEPTION_POINTERS = .{ .ExceptionRecord = &record, .ContextRecord = &context };
    fatal_signal.findImage();
    try expectEqual(windows.EXCEPTION_CONTINUE_SEARCH, fatal_signal.onException(&pointers));
    const report = try scratch.report() orelse return error.NoReport;
    defer allocator.free(report);
    try expect(std.mem.find(u8, report, "message: Segmentation fault at address 0x1230 (exception 0xc0000005)\n") != null);
    try expect(std.mem.count(u8, report, " in zigame\n") >= 2);
}

test "the kernel's list of mapped files is read: a library's part, and memory that is no file's" {
    const library = fatal_signal.Mapping.parse("7f12a4028000-7f12a41bd000 r-xp 00028000 103:02 5505130                    /usr/lib/my libc.so.6").?;
    try expectEqual(@as(usize, 0x7f12a4028000), library.start);
    try expectEqual(@as(usize, 0x7f12a41bd000), library.end);
    try expectEqual(@as(u64, 5505130), library.inode);
    try expectEqualStrings("/usr/lib/my libc.so.6", library.path);
    try expectEqualStrings("", fatal_signal.Mapping.parse("7ffd1a5c0000-7ffd1a5e1000 rw-p 00000000 00:00 0                          [stack]").?.path);
    try expectEqualStrings("", fatal_signal.Mapping.parse("7f12a3e00000-7f12a3e21000 rw-p 00000000 00:00 0 ").?.path);
    try expect(fatal_signal.Mapping.parse("not a mapping") == null);
}
