//! A sign-in as the maker's program does it, with a stand-in for the program: whose folder
//! it works in, which page and code are taken from what it prints, and where a key goes.
const std = @import("std");
const builtin = @import("builtin");
const agent_sign_in = @import("agent_sign_in.zig");
const agent = @import("../agent/agent.zig");
const console_card = @import("../agent/console_process.zig");

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqualStrings = testing.expectEqualStrings;
const is_windows = builtin.os.tag == .windows;

/// A scratch folder with one program in it.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    path: []const u8,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try arena.allocator().dupe(u8, buffer[0..try tmp.dir.realPath(io, &buffer)]);
        return .{ .tmp = tmp, .arena = arena, .path = path };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn join(self: *Fixture, below: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), &.{ self.path, below });
    }

    fn program(self: *Fixture, comptime lines: []const []const u8) ![]const u8 {
        const name = if (is_windows) "codex.cmd" else "codex";
        const head = if (is_windows) "@echo off\r\n" else "#!/bin/sh\n";
        const end = if (is_windows) "\r\n" else "\n";
        comptime var data: []const u8 = head;
        inline for (lines) |line| data = data ++ line ++ end;
        try self.tmp.dir.writeFile(io, .{ .sub_path = name, .data = data, .flags = .{ .permissions = .executable_file } });
        return self.join(name);
    }
};

fn waitForEnd(process: *console_card.ConsoleProcess) !void {
    for (0..6000) |_| {
        if (process.snapshotStatus().status != .running) return;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.StillRunning;
}

fn said(process: *console_card.ConsoleProcess, needle: []const u8) bool {
    const lines = process.lockLines();
    defer lines.unlock();
    for (0..lines.len()) |index| if (std.mem.indexOf(u8, lines.get(index), needle) != null) return true;
    return false;
}

test "a sign-in shows the maker's own page and the code for it, and no other address" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const executable = try fixture.program(&.{
        "echo See https://example.com/help first",
        "echo Open this page: https://auth.openai.com/codex/device",
        "echo    ABCD-EFGHI",
    });
    const process = try agent_sign_in.start(allocator, .codex, executable, null, &.{ "login", "--device-auth" }, null);
    defer process.destroy();
    try waitForEnd(process);
    var link: [console_card.max_link_bytes]u8 = undefined;
    try expectEqualStrings("https://auth.openai.com/codex/device", process.linkText(&link));
    var code: [agent.ways.max_code_len]u8 = undefined;
    try expectEqualStrings("ABCD-EFGHI", process.codeText(&code));
    try expectEqualStrings("codex login --device-auth", process.commandText());
}

test "a sign-in works in its account's folder, which is made for it, and prints none of its secrets" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const executable = try fixture.program(&.{
        if (is_windows) "echo in %CODEX_HOME%" else "echo \"in $CODEX_HOME\"",
        if (is_windows) "echo the key is %GATEWAY_KEY%." else "echo \"the key is $GATEWAY_KEY.\"",
    });
    const folder = try fixture.join("codex-work");
    const set_up = try agent.launch.SetUp.make(allocator, .{ .id = "codex-2", .agent = .codex, .name = "Work", .folder = folder, .variables = &.{
        .{ .name = "GATEWAY_KEY", .value = "marker-of-a-secret", .secret = true },
    } }, null);
    defer set_up.release();
    const process = try agent_sign_in.start(allocator, .codex, executable, set_up, &.{"login"}, null);
    defer process.destroy();
    try waitForEnd(process);
    try expect(said(process, folder));
    try expect(said(process, "the key is ******************."));
    try expect(!said(process, "marker-of-a-secret"));
    var dir = try std.Io.Dir.cwd().openDir(io, folder, .{});
    dir.close(io);
}

test "a key goes to the program's input, never onto its command line" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const executable = try fixture.program(if (is_windows)
        &.{ "echo line: %*", "set /p key=", "echo length: %key:~0,4%" }
    else
        &.{ "echo \"line: $*\"", "read key", "echo \"length: ${#key}\"" });
    const process = try agent_sign_in.start(allocator, .codex, executable, null, &.{ "login", "--with-api-key" }, "sk-1-and-the-rest");
    defer process.destroy();
    try waitForEnd(process);
    try expect(said(process, "line: login --with-api-key"));
    try expect(said(process, if (is_windows) "length: sk-1" else "length: 17"));
    const lines = process.lockLines();
    defer lines.unlock();
    try expect(std.mem.indexOf(u8, process.commandText(), "sk-1") == null);
}
