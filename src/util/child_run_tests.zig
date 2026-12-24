//! `child_run` against a child that starts another process and never ends by
//! itself: without `endAll` a run of it waits forever.
const std = @import("std");
const builtin = @import("builtin");
const child_run = @import("child_run.zig");
const stand_in_testing = @import("stand_in_testing.zig");
const open_files = @import("../harness/open_files.zig");
const Patience = @import("../harness/patience.zig").Patience;
const folder_walk = @import("folder_walk.zig");

const testing = std.testing;
const io = testing.io;
const expect = testing.expect;
const is_windows = builtin.os.tag == .windows;

/// A program in a scratch folder: it writes `started`, then waits for `go`
/// in a process of its own and, unless that is ended first, writes `survived`.
const StandIn = struct {
    tmp: testing.TmpDir,
    path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    argv: [1][]const u8 = undefined,
    cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    cwd_len: usize = 0,
    /// Who may end it from another thread.
    handle: ?*child_run.Handle = null,
    /// It goes on to start a hundred processes like that one (POSIX).
    starts_many: bool = false,

    fn write(self: *StandIn) !void {
        const name = if (is_windows) "waits.cmd" else "waits";
        if (is_windows) {
            try self.tmp.dir.writeFile(io, .{ .sub_path = "waits.ps1", .data = "Set-Content -Path started -Value x\r\nwhile (-not (Test-Path -LiteralPath 'go')) { Start-Sleep -Milliseconds 50 }\r\nSet-Content -Path survived -Value x\r\n" });
            try self.tmp.dir.writeFile(io, .{ .sub_path = name, .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0waits.ps1\"\r\n" });
        } else {
            const first = "#!/bin/sh\n(echo > started; while [ ! -e go ]; do sleep 0.05; done; echo > survived) &\n";
            const many = "i=0; while [ $i -lt 100 ]; do (while [ ! -e go ]; do sleep 0.05; done; echo > survived) & i=$((i + 1)); done\n";
            try self.tmp.dir.writeFile(io, .{ .sub_path = name, .data = if (self.starts_many) first ++ many ++ "wait\n" else first ++ "wait\n" });
            try self.tmp.dir.setFilePermissions(io, name, @fromBackingInt(@intCast(0o755)), .{});
        }
        self.argv = .{self.path_buffer[0..try self.tmp.dir.realPathFile(io, name, &self.path_buffer)]};
        self.cwd_len = try self.tmp.dir.realPath(io, &self.cwd_buffer);
    }

    fn has(self: *StandIn, name: []const u8) bool {
        self.tmp.dir.access(io, name, .{}) catch return false;
        return true;
    }

    fn run(self: *StandIn) std.process.RunError!std.process.RunResult {
        return child_run.runHeld(std.heap.page_allocator, io, self.options(), self.handle);
    }

    fn options(self: *StandIn) std.process.RunOptions {
        return .{ .argv = &self.argv, .cwd = .{ .path = self.cwd_buffer[0..self.cwd_len] } };
    }
};

const Running = struct {
    stand_in: *StandIn,
    unheld: bool = false,
    term: ?std.process.Child.Term = null,
    failure: ?anyerror = null,

    fn main(self: *Running) void {
        const result = (if (self.unheld) child_run.runUnheld(std.heap.page_allocator, io, self.stand_in.options()) else self.stand_in.run()) catch |err| {
            self.failure = err;
            return;
        };
        self.term = result.term;
        std.heap.page_allocator.free(result.stdout);
        std.heap.page_allocator.free(result.stderr);
    }
};

test "closing the editor ends a program it asked something, with what that program started, and starts no more" {
    var stand_in: StandIn = .{ .tmp = testing.tmpDir(.{}) };
    defer stand_in.tmp.cleanup();
    try stand_in.write();
    child_run.open();
    defer child_run.reset();

    var running: Running = .{ .stand_in = &stand_in };
    const thread = try std.Thread.spawn(.{}, Running.main, .{&running});
    var patience: Patience = .start(io, "the program to start");
    while (!stand_in.has("started") or child_run.count() == 0) {
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    child_run.endAll();
    // It never ends by itself: a run that `endAll` did not reach hangs here.
    thread.join();
    try expect(running.failure == null);
    try expect(running.term.? != .exited or running.term.?.exited != 0);
    try testing.expectEqual(@as(usize, 0), child_run.count());

    // Its own child is gone too: let go, a survivor writes `survived`.
    try stand_in.tmp.dir.writeFile(io, .{ .sub_path = "go", .data = "" });
    try std.Io.sleep(io, .fromMilliseconds(300), .awake);
    try expect(!stand_in.has("survived"));
    try testing.expectError(error.Canceled, stand_in.run());
}

test "closing the editor ends what a program is starting at that moment too" {
    // A job object misses nobody (`agent/process_tree_tests.zig`).
    if (is_windows) return error.SkipZigTest;
    for (0..10) |_| {
        var stand_in: StandIn = .{ .tmp = testing.tmpDir(.{}), .starts_many = true };
        defer stand_in.tmp.cleanup();
        try stand_in.write();
        child_run.open();
        defer child_run.reset();

        var running: Running = .{ .stand_in = &stand_in };
        const thread = try std.Thread.spawn(.{}, Running.main, .{&running});
        var patience: Patience = .start(io, "the program to start");
        while (!stand_in.has("started") or child_run.count() == 0) {
            _ = patience.due();
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        child_run.endAll();
        // Let go, a survivor writes `survived`, and until then it holds the output that
        // the run reads to its end.
        try stand_in.tmp.dir.writeFile(io, .{ .sub_path = "go", .data = "" });
        thread.join();
        try expect(!stand_in.has("survived"));
    }
}

test "whoever asked for a program ends it by its handle, with what it started and no other; ended first, it never starts" {
    var stand_in: StandIn = .{ .tmp = testing.tmpDir(.{}) };
    defer stand_in.tmp.cleanup();
    try stand_in.write();
    var beside: StandIn = .{ .tmp = testing.tmpDir(.{}) };
    defer beside.tmp.cleanup();
    try beside.write();
    // Outside the editor, whose closing ends every child: the handle is enough.
    child_run.reset();
    var handles: [2]child_run.Handle = @splat(.{});
    stand_in.handle = &handles[0];
    beside.handle = &handles[1];

    var running: [2]Running = .{ .{ .stand_in = &stand_in }, .{ .stand_in = &beside } };
    var threads: [2]std.Thread = undefined;
    for (&running, &threads) |*one, *thread| thread.* = try std.Thread.spawn(.{}, Running.main, .{one});
    var patience: Patience = .start(io, "both programs to start");
    while (!stand_in.has("started") or !beside.has("started")) {
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    handles[0].end();
    // Neither ends by itself: a run its handle did not reach hangs here.
    threads[0].join();
    try expect(running[0].failure == null);
    try expect(running[0].term.? != .exited or running[0].term.?.exited != 0);
    // Let go, what it started would write `survived`: it is gone too.
    try stand_in.tmp.dir.writeFile(io, .{ .sub_path = "go", .data = "" });
    // The one beside it goes on to its own end.
    try beside.tmp.dir.writeFile(io, .{ .sub_path = "go", .data = "" });
    threads[1].join();
    try expect(running[1].term.?.success());
    try expect(beside.has("survived"));
    try std.Io.sleep(io, .fromMilliseconds(300), .awake);
    try expect(!stand_in.has("survived"));

    try stand_in.tmp.dir.deleteFile(io, "started");
    try testing.expectError(error.Canceled, stand_in.run());
    try expect(!stand_in.has("started"));
}

test "a program's time is up however often it says something, and nobody waits for it past that" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Something to say, oftener than its limit, for ten seconds.
    const name = if (is_windows) "talks.cmd" else "talks";
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = if (is_windows)
        "@for /l %%i in (1,1,10) do @(echo still at it & ping -n 2 127.0.0.1 >nul)\r\n"
    else
        "#!/bin/sh\nn=0; while [ $n -lt 100 ]; do echo still at it; sleep 0.1; n=$((n + 1)); done\n" });
    if (!is_windows) try tmp.dir.setFilePermissions(io, name, @fromBackingInt(@intCast(0o755)), .{});
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const program = path_buffer[0..try tmp.dir.realPathFile(io, name, &path_buffer)];
    child_run.reset();
    const limit_ms: u32 = if (is_windows) 2500 else 500;
    try testing.expectError(error.Timeout, child_run.run(testing.allocator, io, .{
        .argv = &.{program},
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(limit_ms), .clock = .awake } },
    }));
}

/// One program, run on a thread of its own from the moment `begin` says.
const Racer = struct {
    path: []const u8,
    begin: *std.atomic.Value(bool),
    finished: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,

    fn main(self: *Racer) void {
        while (!self.begin.load(.acquire)) std.atomic.spinLoopHint();
        if (child_run.run(std.heap.page_allocator, io, .{ .argv = &.{self.path} })) |result| {
            std.heap.page_allocator.free(result.stdout);
            std.heap.page_allocator.free(result.stderr);
        } else |err| self.failure = err;
        self.finished.store(true, .release);
    }
};

test "a program's end is seen while another, started at the same moment, still runs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const names: [2][]const u8 = if (is_windows) .{ "quick.cmd", "slow.cmd" } else .{ "quick", "slow" };
    const programs: [2][]const u8 = if (is_windows) .{
        "@echo done\r\n",
        "@echo off\r\n:wait\r\nif exist \"%~dp0go\" exit /b 0\r\nping -n 2 127.0.0.1 >nul\r\ngoto wait\r\n",
    } else .{
        "#!/bin/sh\necho done\n",
        "#!/bin/sh\nwhile [ ! -e \"$(dirname \"$0\")/go\" ]; do sleep 0.05; done\n",
    };
    var buffers: [2][std.Io.Dir.max_path_bytes]u8 = undefined;
    var paths: [2][]const u8 = undefined;
    for (names, programs, &buffers, &paths) |name, program, *buffer, *path| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = program });
        if (!is_windows) try tmp.dir.setFilePermissions(io, name, @fromBackingInt(@intCast(0o755)), .{});
        path.* = buffer[0..try tmp.dir.realPathFile(io, name, buffer)];
    }
    child_run.open();
    defer child_run.reset();
    // On Windows each round failed, before there was one start at a time.
    for (0..3) |_| {
        tmp.dir.deleteFile(io, "go") catch {};
        var begin: std.atomic.Value(bool) = .init(false);
        var quick: Racer = .{ .path = paths[0], .begin = &begin };
        var slow: Racer = .{ .path = paths[1], .begin = &begin };
        const first = try std.Thread.spawn(.{}, Racer.main, .{&quick});
        const second = try std.Thread.spawn(.{}, Racer.main, .{&slow});
        begin.store(true, .release);
        // Far longer than a busy machine needs for it.
        const began = std.Io.Timestamp.now(io, .awake);
        while (!quick.finished.load(.acquire) and began.durationTo(std.Io.Timestamp.now(io, .awake)).toSeconds() < 20) {
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        const seen = quick.finished.load(.acquire);
        // Let go only now: a quick one still open was waiting for this one.
        try tmp.dir.writeFile(io, .{ .sub_path = "go", .data = "" });
        first.join();
        second.join();
        try expect(quick.failure == null and slow.failure == null);
        try expect(seen);
    }
}

/// Run a program that ends by itself only after 20 s, in each way it can be
/// run: every one gives `wanted`, and long before that.
fn expectEndedEarly(wanted: anyerror, options: std.process.RunOptions) !void {
    defer child_run.reset();
    const Way = enum { in_the_editor, waited_for_by_the_editor, outside_it };
    for (std.enums.values(Way)) |way| {
        if (way == .outside_it) child_run.reset() else child_run.open();
        const began = std.Io.Timestamp.now(io, .awake);
        const answer = if (way == .waited_for_by_the_editor) child_run.runUnheld(testing.allocator, io, options) else child_run.run(testing.allocator, io, options);
        try testing.expectError(wanted, answer);
        const took_s = began.durationTo(std.Io.Timestamp.now(io, .awake)).toSeconds();
        errdefer std.debug.print("{t}: ended after {d} s\n", .{ way, took_s });
        try expect(took_s < 15);
    }
}

test "a program that says nothing more is ended when its time is up, and nobody waits for it any longer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try expectEndedEarly(error.Timeout, .{
        .argv = &.{ try stand_in_testing.path(arena_state.allocator(), io), "hold" },
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(500), .clock = .awake } },
    });
}

test "a program that says more than it may is ended there, though it has much more to say and no time limit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try expectEndedEarly(error.StreamTooLong, .{
        .argv = &.{ try stand_in_testing.path(arena_state.allocator(), io), "talk" },
        .stdout_limit = .limited(4096),
    });
}

test "a program the closing editor waits for is neither held nor ended by it" {
    var stand_in: StandIn = .{ .tmp = testing.tmpDir(.{}) };
    defer stand_in.tmp.cleanup();
    try stand_in.write();
    child_run.open();
    defer child_run.reset();

    var running: Running = .{ .stand_in = &stand_in, .unheld = true };
    const thread = try std.Thread.spawn(.{}, Running.main, .{&running});
    var patience: Patience = .start(io, "the program to start");
    while (!stand_in.has("started")) {
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    const held = child_run.count();
    child_run.endAll();
    try stand_in.tmp.dir.writeFile(io, .{ .sub_path = "go", .data = "" });
    thread.join();
    try testing.expectEqual(@as(usize, 0), held);
    try expect(running.failure == null);
    try expect(running.term.?.success());
    try expect(stand_in.has("survived"));
}

/// A program that cannot be started, tried in each way zigame starts one.
const Refused = struct {
    program: []const u8,

    fn tryIt(self: *const Refused) !void {
        const argv = [_][]const u8{self.program};
        try testing.expect(std.meta.isError(child_run.start(io, .{ .argv = &argv, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe })));
        try testing.expect(std.meta.isError(child_run.run(testing.allocator, io, .{ .argv = &argv })));
        try testing.expect(std.meta.isError(child_run.runUnheld(testing.allocator, io, .{ .argv = &argv })));
    }
};

test "a program that is not there, or that nobody can run, leaves no pipe open behind it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "words.txt", .data = "no program\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "no_interpreter", .data = "#!/no/such/shell\n" });
    if (!is_windows) try tmp.dir.setFilePermissions(io, "no_interpreter", @fromBackingInt(@intCast(0o755)), .{});
    const folder = try tmp.dir.realPathFileAlloc(io, ".", arena_state.allocator());
    for ([_][]const u8{
        try std.fs.path.join(arena_state.allocator(), &.{ folder, "gone" }),
        "no/such/program",
        try std.fs.path.join(arena_state.allocator(), &.{ folder, "words.txt" }),
        try std.fs.path.join(arena_state.allocator(), &.{ folder, "no_interpreter" }),
    }) |program| {
        errdefer std.debug.print("{s}\n", .{program});
        try open_files.expectNoneKept(8, &Refused{ .program = program }, Refused.tryIt);
    }
}

test "a program that is started has the pipes it was given, and they are closed once it is over" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const program = try stand_in_testing.path(arena_state.allocator(), io);
    try open_files.expectNoneKept(8, program, struct {
        fn ask(path: []const u8) !void {
            // Its input alone is a pipe to it, and its output one from it.
            var child = try child_run.start(io, .{ .argv = &.{ path, "answer" }, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore, .create_no_window = true });
            errdefer child.kill(io);
            try expect(child.stderr == null);
            try child.stdin.?.writeStreamingAll(io, "a line\n");
            child.stdin.?.close(io);
            child.stdin = null;
            var buffer: [64]u8 = undefined;
            var reader = child.stdout.?.readerStreaming(io, &buffer);
            const said = try reader.interface.allocRemaining(testing.allocator, .limited(1024));
            defer testing.allocator.free(said);
            try testing.expectStringStartsWith(said, "read:a line\n");
            try testing.expectEqual(std.process.Child.Term{ .exited = 7 }, try child.wait(io));
        }
    }.ask);
}

test "a program that is not where its path says leaves no ended process behind either" {
    const before = try unwaited();
    for (0..4) |_| try testing.expectError(error.FileNotFound, child_run.start(io, .{ .argv = &.{"/no/such/program"}, .stdout = .pipe }));
    try testing.expectEqual(before, try unwaited());
}

/// How many processes this thread started that nobody has waited for yet.
/// Linux alone lists them.
fn unwaited() !usize {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const listed = std.Io.Dir.cwd().readFileAlloc(io, "/proc/thread-self/children", testing.allocator, .limited(64 * 1024)) catch return error.SkipZigTest;
    defer testing.allocator.free(listed);
    var ids = std.mem.tokenizeAny(u8, listed, " \n");
    var found: usize = 0;
    while (ids.next()) |_| found += 1;
    return found;
}

/// Whether `source` calls this function of the standard library, in code and
/// not in a comment.
fn calls(source: []const u8, function: []const u8) bool {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const code = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, code, "//")) continue;
        if (std.mem.indexOf(u8, code, function) != null) return true;
    }
    return false;
}

const direct_run = "std.process.run(";
const direct_start = "std.process.spawn(";

test "nothing in src/ starts a program with the standard library's own functions: one hangs on Windows, the other keeps pipes" {
    try expect(calls("    const ran = std.process.run(gpa, io, .{ .argv = argv });", direct_run));
    try expect(!calls("    // Never std.process.run(...): it hangs.\n    const ran = git_process.run(gpa, io, root, argv);", direct_run));
    try expect(calls("    var child = std.process.spawn(self.io, .{", direct_start));
    // A test binary runs at the build root.
    var dir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(testing.allocator);
    defer folder_walk.end(&walker, io);
    var scanned: usize = 0;
    var offenders: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig") or std.mem.endsWith(u8, entry.basename, "_tests.zig")) continue;
        const source = try entry.dir.readFileAlloc(io, entry.basename, testing.allocator, .limited(4 * 1024 * 1024));
        defer testing.allocator.free(source);
        scanned += 1;
        const starts = calls(source, direct_start) and !std.mem.eql(u8, entry.basename, "child_run.zig");
        if (!calls(source, direct_run) and !starts) continue;
        offenders += 1;
        std.debug.print("src/{s}: calls {s}...); use util/child_run.zig\n", .{ entry.path, if (starts) direct_start else direct_run });
    }
    // A green run that read nothing is not a green run.
    try expect(scanned > 100);
    try testing.expectEqual(@as(usize, 0), offenders);
}

test "outside the editor a program is run as the standard library runs it" {
    var stand_in: StandIn = .{ .tmp = testing.tmpDir(.{}) };
    defer stand_in.tmp.cleanup();
    try stand_in.write();
    try stand_in.tmp.dir.writeFile(io, .{ .sub_path = "go", .data = "" });
    child_run.reset();
    const result = try stand_in.run();
    defer std.heap.page_allocator.free(result.stdout);
    defer std.heap.page_allocator.free(result.stderr);
    try expect(result.term.success());
    try testing.expectEqual(@as(usize, 0), child_run.count());
    try expect(stand_in.has("survived"));
}
