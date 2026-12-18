//! `StdinWriter` against a real child that does not read its stdin at
//! first: a `sh` script on POSIX; on Windows PowerShell run by a `.cmd`, as
//! npm's `codex.cmd` runs node.
const std = @import("std");
const builtin = @import("builtin");
const stdin_writer = @import("stdin_writer.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const is_windows = builtin.os.tag == .windows;

fn nowMs() i64 {
    return std.Io.Timestamp.now(testing.io, .awake).toMilliseconds();
}

/// A child in a scratch folder running `posix` (a `sh` script) or, on
/// Windows, `windows` (PowerShell, run by a `.cmd`).
const StandIn = struct {
    tmp: testing.TmpDir,
    child: std.process.Child,

    fn start(posix: []const u8, windows: []const u8) !StandIn {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const name = if (is_windows) "stand-in.cmd" else "stand-in";
        if (is_windows) {
            try tmp.dir.writeFile(testing.io, .{ .sub_path = "stand-in.ps1", .data = windows });
            try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0stand-in.ps1\"\r\n" });
        } else {
            try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = posix });
            try tmp.dir.setFilePermissions(testing.io, name, @fromBackingInt(@intCast(0o755)), .{});
        }
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path_len = try tmp.dir.realPathFile(testing.io, name, &path_buffer);
        var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cwd_len = try tmp.dir.realPath(testing.io, &cwd_buffer);
        const child = try std.process.spawn(testing.io, .{
            .argv = &.{path_buffer[0..path_len]},
            .cwd = .{ .path = cwd_buffer[0..cwd_len] },
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
            .create_no_window = true,
        });
        return .{ .tmp = tmp, .child = child };
    }

    /// Hands the child's stdin to a new writer.
    fn writer(self: *StandIn) !*stdin_writer.StdinWriter {
        const started = try stdin_writer.StdinWriter.start(testing.allocator, self.child.stdin.?, "the stand-in");
        self.child.stdin = null;
        return started;
    }

    /// Waits at most `limit_ms` for the file `name` to appear, and returns it.
    fn file(self: *StandIn, name: []const u8, limit_ms: i64) ![]u8 {
        const started = nowMs();
        while (nowMs() - started < limit_ms) {
            if (self.tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .limited(16 * 1024 * 1024))) |text| return text else |err| switch (err) {
                error.FileNotFound => try std.Io.sleep(testing.io, .fromMilliseconds(50), .awake),
                else => return err,
            }
        }
        return error.Timeout;
    }

    fn deinit(self: *StandIn) void {
        if (self.child.id != null) _ = self.child.wait(testing.io) catch {};
        self.tmp.cleanup();
    }
};

/// Starts reading its stdin only `seconds` later (a cold start), then
/// copies all of it into `got` (through `got.part`, so `got` appears whole).
fn slowReader(comptime seconds: []const u8) !StandIn {
    return StandIn.start("#!/bin/sh\nsleep " ++ seconds ++ "\ncat > got.part && mv got.part got\n", "Start-Sleep -Seconds " ++ seconds ++ "\r\n" ++
        "$text = [Console]::In.ReadToEnd()\r\n" ++
        "$here = (Get-Location).Path\r\n" ++
        "[IO.File]::WriteAllText((Join-Path $here 'got.part'), $text)\r\n" ++
        "Move-Item -Path (Join-Path $here 'got.part') -Destination (Join-Path $here 'got')\r\n");
}

test "a write never waits for a child that leaves its stdin unread, and the child gets every byte in order" {
    // Written on the frame's thread, a prompt past the pipe's buffer (4 KiB
    // on Windows, up to 64 KiB elsewhere) held the editor until the CLI read
    // it: a cold start of npm's `codex.cmd`, or an agent busy elsewhere.
    var reader = try slowReader("3");
    defer reader.deinit();
    const writer = try reader.writer();
    var finished = false;
    defer if (!finished) writer.finish();

    const filler = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(testing.allocator);
    const started = nowMs();
    var slowest_ms: i64 = 0;
    // 2,000 lines of 100 bytes: 200 KB, past every platform's pipe buffer.
    for (0..2000) |index| {
        var line_buffer: [128]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buffer, "line {d:0>5} {s}\n", .{ index, filler[0..88] });
        const before = nowMs();
        try writer.write(line);
        slowest_ms = @max(slowest_ms, nowMs() - before);
        try expected.appendSlice(testing.allocator, line);
    }
    writer.close();
    try expect(slowest_ms < 200);
    try expect(nowMs() - started < 1_000);
    // The child has read nothing yet: past what its pipe holds, the bytes
    // wait in the writer.
    try expect(writer.pendingBytes() > 64 * 1024);

    const text = try reader.file("got", 20_000);
    defer testing.allocator.free(text);
    try expectEqual(expected.items.len, text.len);
    try expectEqualStrings(expected.items, text);
    finished = true;
    writer.finish();
}

test "after close the stdin takes nothing more, and finish does not wait once the child is gone" {
    var reader = try slowReader("0");
    defer reader.deinit();
    const writer = try reader.writer();
    try writer.write("the only line\n");
    writer.close();
    try testing.expectError(error.Closed, writer.write("one more line\n"));
    const text = try reader.file("got", 20_000);
    defer testing.allocator.free(text);
    try expectEqualStrings("the only line\n", text);
    _ = try reader.child.wait(testing.io);
    const before = nowMs();
    writer.finish();
    try expect(nowMs() - before < 1_000);
}

test "a write to the stdin of a child that has ended fails on the writer's thread, and the next write says so" {
    var gone = try StandIn.start("#!/bin/sh\nexit 0\n", "exit 0\r\n");
    defer gone.deinit();
    const writer = try gone.writer();
    defer writer.finish();
    _ = try gone.child.wait(testing.io);
    // Each write is taken by the writer's thread before the next goes in: the
    // first one the ended child cannot take marks its stdin broken. No clock:
    // a busy machine only makes this take longer.
    while (true) {
        writer.write("for no one\n") catch |err| {
            try expectEqual(error.Closed, err);
            return;
        };
        writer.waitTaken();
    }
}

test "Windows: a write to a stdin pipe whose reader has closed its end is a broken pipe" {
    if (!is_windows) return error.SkipZigTest;
    // The pipe the pinned std makes for a child's stdin; closing the reader's
    // end is what a child's exit does. The pipe is then closing
    // (STATUS_PIPE_CLOSING), which std's own write answers as
    // error.Unexpected, with a stack trace.
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const ends = try threaded.windowsCreatePipe(.{
        .server = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
        .client = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
        .outbound = true,
    });
    std.os.windows.CloseHandle(ends[1]);
    const stdin: std.Io.File = .{ .handle = ends[0], .flags = .{ .nonblocking = false } };
    defer stdin.close(testing.io);
    try testing.expectError(error.BrokenPipe, stdin_writer.writeAll(stdin, testing.io, "for no one\n"));
}

test "a write past what a stdin may hold queued fails and says so, and the writes around it still reach the child in order" {
    var reader = try slowReader("2");
    defer reader.deinit();
    const writer = try stdin_writer.StdinWriter.startLimited(testing.allocator, reader.child.stdin.?, "the stand-in", 1024 * 1024);
    reader.child.stdin = null;
    var finished = false;
    defer if (!finished) writer.finish();

    const first = try testing.allocator.alloc(u8, 600 * 1024);
    defer testing.allocator.free(first);
    @memset(first, 'a');
    const second = try testing.allocator.alloc(u8, 600 * 1024);
    defer testing.allocator.free(second);
    @memset(second, 'b');
    // The child reads nothing for two seconds, so the first stays queued and
    // the second would pass the 1 MiB this writer holds.
    try writer.write(first);
    try testing.expectError(error.Full, writer.write(second));
    try writer.write("the last line\n");
    writer.close();

    const text = try reader.file("got", 20_000);
    defer testing.allocator.free(text);
    try expectEqual(first.len + "the last line\n".len, text.len);
    try expect(std.mem.startsWith(u8, text, first));
    try expect(std.mem.endsWith(u8, text, "the last line\n"));
    finished = true;
    writer.finish();
}
