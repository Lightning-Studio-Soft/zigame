const std = @import("std");
const builtin = @import("builtin");
const console_process = @import("console_process.zig");
const discover = @import("discover.zig");
const secret_words = @import("../util/secret_words.zig");
const ConsoleProcess = console_process.ConsoleProcess;
const bench = @import("../harness/bench.zig");
const open_files = @import("../harness/open_files.zig");
const stand_in = @import("../util/stand_in_testing.zig");
const Patience = @import("../harness/patience.zig").Patience;
const stand_ins = @import("setup_stand_ins.zig");
const StandIn = stand_ins.StandIn;

const testing = std.testing;
const is_windows = builtin.os.tag == .windows;

/// Block until `process` is no longer running: every child a test waits
/// for exits by itself, however long a busy machine takes.
fn waitUntilDone(process: *ConsoleProcess) void {
    var patience: Patience = .start(testing.io, "the console's child to exit");
    while (process.isRunning()) {
        _ = patience.due();
        std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    }
}

/// Poll `probe` until it answers (its thread's child ends by itself).
fn waitForAnswer(probe: *console_process.Probe) discover.SignInStatus {
    var patience: Patience = .start(testing.io, "the probe's answer");
    while (true) {
        if (probe.poll()) |answer| return answer;
        _ = patience.due();
        std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
    }
}

test "a command that exits 0 reports its exit code and its output lines" {
    const argv: []const []const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "echo one && echo two" }
    else
        &.{ "sh", "-c", "echo one; echo two" };
    const process = try ConsoleProcess.start(testing.allocator, argv, ".", "echo one/two");
    defer process.destroy();
    waitUntilDone(process);

    const info = process.snapshotStatus();
    try testing.expectEqual(console_process.Status.exited, info.status);
    try testing.expectEqual(@as(?i32, 0), info.exit_code);

    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    {
        const snapshot = process.lockLines();
        defer snapshot.unlock();
        try testing.expect(snapshot.len() >= 2);
        for (0..snapshot.len()) |index| writer.print("{s}|", .{snapshot.get(index)}) catch break;
    }
    const text = writer.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "one") != null);
    try testing.expect(std.mem.indexOf(u8, text, "two") != null);
}

test "a killed process reports as stopped, not exited" {
    const argv: []const []const u8 = if (is_windows)
        &.{ "powershell.exe", "-NoProfile", "-Command", "Start-Sleep -Seconds 30" }
    else
        &.{ "sh", "-c", "sleep 30" };
    const process = try ConsoleProcess.start(testing.allocator, argv, ".", "sleep 30");
    defer process.destroy();
    try testing.expect(process.isRunning());

    process.stop();

    try testing.expect(!process.isRunning());
    const info = process.snapshotStatus();
    try testing.expectEqual(console_process.Status.stopped, info.status);
    // A second stop (destroy's own) must not panic or change the verdict.
    process.stop();
    try testing.expectEqual(console_process.Status.stopped, process.snapshotStatus().status);
}

/// Starts a process that holds the command's output until `go` is written.
const holds_output = "(echo ready; while [ ! -e go ]; do sleep 0.05; done; echo > survived) & wait";

fn waitForFirstLine(process: *ConsoleProcess) void {
    var patience: Patience = .start(testing.io, "the command's first line");
    while (true) {
        const snapshot = process.lockLines();
        const count = snapshot.len();
        snapshot.unlock();
        if (count > 0) return;
        _ = patience.due();
        std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
    }
}

test "stopping an installer ends what it started too" {
    // On Windows a job object holds them (`agent/process_tree_tests.zig`).
    if (is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = cwd_buffer[0..try tmp.dir.realPath(testing.io, &cwd_buffer)];
    const process = try ConsoleProcess.startWith(testing.allocator, &.{ "sh", "-c", holds_output }, cwd, "install", .{ .whole_tree = true });
    defer process.destroy();
    waitForFirstLine(process);
    process.stop();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "go", .data = "" });
    try std.Io.sleep(testing.io, .fromMilliseconds(300), .awake);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "survived", .{}));
}

test "stopping an installer while it starts programs ends every one of them" {
    if (is_windows) return error.SkipZigTest;
    const starts_many = "echo ready; i=0; while [ $i -lt 100 ]; do sleep 60 & i=$((i + 1)); done; wait";
    for (0..10) |_| {
        // One that is missed holds the output for a minute. What its readers use is never
        // freed then: not the allocator that counts.
        const process = try ConsoleProcess.startWith(std.heap.page_allocator, &.{ "sh", "-c", starts_many }, ".", "install", .{ .whole_tree = true, .reader_exit_ms = 20_000 });
        waitForFirstLine(process);
        process.stop();
        const one_was_missed = process.left_alone;
        process.destroy();
        try testing.expect(!one_was_missed);
    }
}

test "stopping a sign-in never waits for what it opened, and leaves it running" {
    // On Windows closing the pipe ends the read.
    if (is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = cwd_buffer[0..try tmp.dir.realPath(testing.io, &cwd_buffer)];
    // Its readers outlive it, and what they use is never freed: not the
    // allocator that counts.
    const process = try ConsoleProcess.startWith(std.heap.page_allocator, &.{ "sh", "-c", holds_output }, cwd, "sign in", .{ .reader_exit_ms = 100 });
    waitForFirstLine(process);
    // The browser holds the pipes until `go`: a stop that joined the readers
    // would never return.
    process.destroy();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "go", .data = "" });
    var patience: Patience = .start(testing.io, "what the sign-in opened to go on");
    while (true) {
        if (tmp.dir.access(testing.io, "survived", .{})) |_| break else |_| {}
        _ = patience.due();
        try std.Io.sleep(testing.io, .fromMilliseconds(5), .awake);
    }
}

test "a stop waits for a reader that a busy machine runs late, which still uses what the test frees" {
    // Closing the pipe ends the read on Windows.
    if (is_windows) return error.SkipZigTest;
    // The pipes stay open for longer than the editor would wait, as they seem
    // to when the machine runs the reader late.
    const late = "(echo ready; sleep 2.2) & wait";
    const process = try ConsoleProcess.start(testing.allocator, &.{ "sh", "-c", late }, ".", "late");
    waitForFirstLine(process);
    // A reader left behind is a leak here, and writes into memory the next
    // test was given.
    process.destroy();
}

test "a command that cannot even start reports failed_to_start with one explanatory line" {
    const process = try ConsoleProcess.start(testing.allocator, &.{"zigame-test-does-not-exist-anywhere"}, ".", "nope");
    defer process.destroy();

    const info = process.snapshotStatus();
    try testing.expectEqual(console_process.Status.failed_to_start, info.status);
    try testing.expect(!process.isRunning());
    const snapshot = process.lockLines();
    defer snapshot.unlock();
    try testing.expectEqual(@as(usize, 1), snapshot.len());
    try testing.expect(snapshot.get(0).len > 0);
}

test "a child that never sends a newline is cut into capped lines and stops cleanly" {
    // A `\r`-only progress bar (npm, curl) is a "line" that never ends. The
    // reader used to stream it into an unbounded `Allocating` writer: nothing
    // was ever pushed (there is no '\n' to end a line) and the buffer grew for
    // as long as the child ran. `stop` then killed the child, which closed
    // stdout and stderr out from under both blocked reader threads.
    const argv: []const []const u8 = if (is_windows)
        &.{ "powershell.exe", "-NoProfile", "-Command", "while ($true) { [Console]::Out.Write('x' * 500); [Console]::Out.Flush() }" }
    else
        &.{ "sh", "-c", "while :; do printf 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'; done" };
    const process = try ConsoleProcess.start(testing.allocator, argv, ".", "no newlines");
    defer process.destroy();

    // The first cut line, however long the child takes to start (a cold
    // PowerShell takes a moment).
    var patience: Patience = .start(testing.io, "the child's first cut line");
    while (true) {
        const snapshot = process.lockLines();
        const lines = snapshot.len();
        snapshot.unlock();
        if (lines > 0) break;
        _ = patience.due();
        std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    }

    process.stop();
    try testing.expect(!process.isRunning());
    try testing.expectEqual(console_process.Status.stopped, process.snapshotStatus().status);

    const snapshot = process.lockLines();
    defer snapshot.unlock();
    for (0..snapshot.len()) |index| {
        try testing.expect(snapshot.get(index).len <= console_process.max_line_len);
    }
}

test "more than max_lines of output keeps only the newest, oldest first" {
    const argv: []const []const u8 = if (is_windows)
        &.{ "powershell.exe", "-NoProfile", "-Command", "1..450 | ForEach-Object { 'line ' + $_ }" }
    else
        &.{ "sh", "-c", "i=1; while [ $i -le 450 ]; do echo \"line $i\"; i=$((i+1)); done" };
    const process = try ConsoleProcess.start(testing.allocator, argv, ".", "450 lines");
    defer process.destroy();
    waitUntilDone(process);

    try testing.expectEqual(console_process.Status.exited, process.snapshotStatus().status);

    const snapshot = process.lockLines();
    defer snapshot.unlock();
    try testing.expectEqual(@as(usize, console_process.max_lines), snapshot.len());
    try testing.expect(snapshot.droppedCount() > 0);
    // "line 1" was dropped; "line 450" survived somewhere near the end.
    try testing.expect(!std.mem.eql(u8, snapshot.get(0), "line 1"));
    var found_450 = false;
    for (0..snapshot.len()) |index| {
        if (std.mem.eql(u8, snapshot.get(index), "line 450")) found_450 = true;
    }
    try testing.expect(found_450);
}

test "a sign-in probe reports unknown for an executable that cannot run, and never errors" {
    const probe = try console_process.Probe.start(testing.allocator, .claude, "zigame-test-does-not-exist-anywhere", null);
    defer probe.destroy();

    try testing.expectEqual(discover.SignInStatus.unknown, waitForAnswer(probe));
    // Polling again is idempotent.
    try testing.expect(probe.poll() != null);
}

test "a sign-in question leaves nothing open once it is answered" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
    try computer.put(.claude, .{ .version = "", .broken = true, .folder = "broken" });
    const arena = computer.arena.allocator();
    const name = stand_ins.nameOf(.claude);
    const Case = struct { executable: []const u8, answer: discover.SignInStatus };
    // Asked when a chat opens; the person may not have the agent at all.
    for ([_]Case{
        .{ .executable = try std.fs.path.join(arena, &.{ computer.bin, name }), .answer = .signed_in },
        .{ .executable = try std.fs.path.join(arena, &.{ computer.path, "broken", name }), .answer = .unknown },
        .{ .executable = "/no/such/agent", .answer = .unknown },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.executable});
        try open_files.expectNoneKept(8, case, struct {
            fn ask(asked: Case) !void {
                const probe = try console_process.Probe.start(testing.allocator, .claude, asked.executable, null);
                defer probe.destroy();
                try testing.expectEqual(asked.answer, waitForAnswer(probe));
            }
        }.ask);
    }
}

test "a command in a card leaves nothing open, whether it ended by itself or was stopped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try open_files.expectNoneKept(8, try stand_in.path(arena_state.allocator(), testing.io), struct {
        fn run(path: []const u8) !void {
            const ended = try ConsoleProcess.start(testing.allocator, &.{ path, "ends", "0" }, ".", "ends");
            defer ended.destroy();
            waitUntilDone(ended);
            const stopped = try ConsoleProcess.start(testing.allocator, &.{ path, "hold" }, ".", "hold");
            defer stopped.destroy();
            stopped.stop();
        }
    }.run);
}

test "copyLines keeps the newest lines that fit and reports the rest as skipped" {
    // The chat pane used to draw a whole card's widgets while holding the
    // process's mutex (and unlock it after the loop, not with `defer`), so both
    // reader threads waited on the UI's layout. It copies now, under the lock,
    // and draws from the copy.
    const argv: []const []const u8 = if (is_windows)
        &.{ "powershell.exe", "-NoProfile", "-Command", "'one';'two';'three'" }
    else
        &.{ "sh", "-c", "echo one; echo two; echo three" };
    const process = try ConsoleProcess.start(testing.allocator, argv, ".", "three lines");
    defer process.destroy();
    waitUntilDone(process);
    try testing.expectEqual(console_process.Status.exited, process.snapshotStatus().status);

    var spans: [console_process.max_lines]ConsoleProcess.LineSpan = undefined;
    var roomy: [4096]u8 = undefined;
    const all = process.copyLines(&roomy, &spans);
    try testing.expectEqual(@as(usize, 3), all.spans.len);
    try testing.expectEqual(@as(usize, 0), all.skipped);
    // Oldest first, and each span really points at its own line.
    try testing.expectEqualStrings("one", roomy[all.spans[0].start..][0..all.spans[0].len]);
    try testing.expectEqualStrings("two", roomy[all.spans[1].start..][0..all.spans[1].len]);
    try testing.expectEqualStrings("three", roomy[all.spans[2].start..][0..all.spans[2].len]);

    // A buffer with room for one line keeps the NEWEST and says how many it
    // left behind — an older line is dropped whole, never half-copied.
    var tiny: [5]u8 = undefined;
    const last = process.copyLines(&tiny, &spans);
    try testing.expectEqual(@as(usize, 1), last.spans.len);
    try testing.expectEqual(@as(usize, 2), last.skipped);
    try testing.expectEqualStrings("three", tiny[last.spans[0].start..][0..last.spans[0].len]);

    // No room at all is not a crash.
    var nothing: [0]u8 = undefined;
    const none = process.copyLines(&nothing, &spans);
    try testing.expectEqual(@as(usize, 0), none.spans.len);
    try testing.expectEqual(@as(usize, 3), none.skipped);
}

// ─── The program that runs (the 2026-09-26 pass) ─────────

test "a cmd.exe planted in the working directory is never the one that runs" {
    if (!is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A real program under the name the card asks for: `whoami.exe` answers
    // the user name, so its output tells the two apart.
    const environ: std.process.Environ = .{ .block = .global };
    var map = try environ.createMap(testing.allocator);
    defer map.deinit();
    const system_root = map.get("SystemRoot") orelse return error.SkipZigTest;
    const whoami = try std.fs.path.join(testing.allocator, &.{ system_root, "System32", "whoami.exe" });
    defer testing.allocator.free(whoami);
    const bytes = std.Io.Dir.cwd().readFileAlloc(testing.io, whoami, testing.allocator, .limited(4 * 1024 * 1024)) catch return error.SkipZigTest;
    defer testing.allocator.free(bytes);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "cmd.exe", .data = bytes });
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = try tmp.dir.realPath(testing.io, &cwd_buffer);

    const process = try ConsoleProcess.start(testing.allocator, &.{ "cmd.exe", "/d", "/c", "echo the-real-cmd" }, cwd_buffer[0..cwd_len], "echo");
    defer process.destroy();
    waitUntilDone(process);
    const snapshot = process.lockLines();
    defer snapshot.unlock();
    var saw_real = false;
    for (0..snapshot.len()) |index| {
        if (std.mem.indexOf(u8, snapshot.get(index), "the-real-cmd") != null) saw_real = true;
    }
    try testing.expect(saw_real);
}

test "a link longer than a line is kept whole, joined from the pieces the reader cut it into" {
    // An OAuth link is ~400 characters; one past `max_line_len` is cut into
    // two lines by the reader, and the card still shows (and copies) it whole.
    var link_buffer: [900]u8 = undefined;
    const prefix = "https://example.invalid/oauth?state=";
    @memcpy(link_buffer[0..prefix.len], prefix);
    for (link_buffer[prefix.len..]) |*byte| byte.* = 'a';
    const link = link_buffer[0..];
    var command_buffer: [1024]u8 = undefined;
    const command = try std.fmt.bufPrint(&command_buffer, "echo visit: {s}", .{link});
    const argv: []const []const u8 = if (is_windows) &.{ "cmd.exe", "/d", "/c", command } else &.{ "sh", "-c", command };
    const process = try ConsoleProcess.start(testing.allocator, argv, ".", "echo a long link");
    defer process.destroy();
    waitUntilDone(process);
    var out: [console_process.max_link_bytes]u8 = undefined;
    try testing.expectEqualStrings(link, process.linkText(&out));
}

test "a secret that stands across two lines, where the reader cut one, is in neither" {
    const word = "made-up-token-of-a-person";
    try secret_words.hold(word);
    defer secret_words.letGo(word);
    const before: [console_process.max_line_len - 10]u8 = @splat('x');
    const command = "echo " ++ before ++ word ++ "-and-more";
    const argv: []const []const u8 = if (is_windows) &.{ "cmd.exe", "/d", "/c", command } else &.{ "sh", "-c", command };
    const process = try ConsoleProcess.start(testing.allocator, argv, ".", "echo a secret");
    defer process.destroy();
    waitUntilDone(process);
    const snapshot = process.lockLines();
    defer snapshot.unlock();
    try testing.expectEqual(@as(usize, 2), snapshot.len());
    try testing.expect(std.mem.endsWith(u8, snapshot.get(0), "x**********"));
    try testing.expectEqualStrings("***************-and-more", snapshot.get(1));
}

test "a piped stdin takes a line (a pasted sign-in code); an ignored one refuses" {
    const argv: []const []const u8 = if (is_windows)
        &.{ "powershell.exe", "-NoProfile", "-Command", "$l = [Console]::In.ReadLine(); [Console]::Out.WriteLine('got ' + $l)" }
    else
        &.{ "sh", "-c", "read l; echo \"got $l\"" };
    const process = try ConsoleProcess.startWith(testing.allocator, argv, ".", "read a line", .{ .stdin = .pipe });
    defer process.destroy();
    try testing.expect(process.acceptsInput());
    try process.sendLine("CODE-1234");
    waitUntilDone(process);
    try testing.expectEqual(@as(?i32, 0), process.snapshotStatus().exit_code);
    {
        const snapshot = process.lockLines();
        defer snapshot.unlock();
        var saw = false;
        for (0..snapshot.len()) |index| {
            if (std.mem.indexOf(u8, snapshot.get(index), "got CODE-1234") != null) saw = true;
        }
        try testing.expect(saw);
    }
    // Once it has exited there is nobody to write to.
    try testing.expectError(error.NotRunning, process.sendLine("again"));

    const quiet_argv: []const []const u8 = if (is_windows) &.{ "cmd.exe", "/d", "/c", "echo hi" } else &.{ "sh", "-c", "echo hi" };
    const quiet = try ConsoleProcess.start(testing.allocator, quiet_argv, ".", "echo hi");
    defer quiet.destroy();
    try testing.expect(!quiet.acceptsInput());
    try testing.expectError(error.NoInput, quiet.sendLine("anything"));
}

test "a line the console's child leaves unread never holds the caller, and reaches it whole" {
    // Written on the caller's thread, a line past the pipe's buffer (4 KiB on
    // Windows, up to 64 KiB elsewhere) held the editor until the child read it.
    const argv: []const []const u8 = if (is_windows)
        &.{ "powershell.exe", "-NoProfile", "-Command", "Start-Sleep -Seconds 2; $l = [Console]::In.ReadLine(); [Console]::Out.WriteLine('got ' + $l.Length)" }
    else
        &.{ "sh", "-c", "sleep 2; read l; echo \"got ${#l}\"" };
    const process = try ConsoleProcess.startWith(testing.allocator, argv, ".", "read a long line late", .{ .stdin = .pipe });
    defer process.destroy();
    const line = try testing.allocator.alloc(u8, 200 * 1024);
    defer testing.allocator.free(line);
    @memset(line, 'x');

    const before = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds();
    try process.sendLine(line);
    const took = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds() - before;
    // A held caller would wait out the child's two seconds. A time, so held
    // only where the clock is trusted (`bench.clockVerdict`), printed elsewhere.
    if (took >= 1_000) std.debug.print("sendLine took {d} ms\n", .{took});
    if (bench.clockVerdict().trusted) try testing.expect(took < 1_000);

    waitUntilDone(process);
    try testing.expectEqual(@as(?i32, 0), process.snapshotStatus().exit_code);
    const snapshot = process.lockLines();
    defer snapshot.unlock();
    var saw = false;
    for (0..snapshot.len()) |index| {
        if (std.mem.indexOf(u8, snapshot.get(index), "got 204800") != null) saw = true;
    }
    try testing.expect(saw);
}
