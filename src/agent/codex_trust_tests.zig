//! `codex_trust.lookup` with stand-ins for `codex app-server`: one that prints
//! the real 0.155 `hooks/list` answer, one that never answers, and one that
//! is not there. The real app-server is exercised by
//! `tools/agent/codex_fake_model.mjs --hook` and `zig build agent-probe --
//! approve --provider codex --fake-model`.
const std = @import("std");
const builtin = @import("builtin");
const codex_hook = @import("codex_hook.zig");
const codex_trust = @import("codex_trust.zig");

const bench = @import("../harness/bench.zig");

const testing = std.testing;
const expect = testing.expect;
const is_windows = builtin.os.tag == .windows;

const hooks_list = @embedFile("fixtures/codex_hooks_list.json");

/// The lookup's own timeout where it should answer: a day, past any hang
/// stop, so only the answer ends a passing lookup however slow the machine
/// is to start the stand-in (docs/TESTING.md).
const patience_ms: i64 = 24 * 60 * 60 * 1000;

/// A temp dir holding the real answer as `answer.json`, and its absolute path.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    root: [std.Io.Dir.max_path_bytes]u8 = undefined,
    root_len: usize = 0,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}) };
        try sandbox.tmp.dir.writeFile(testing.io, .{ .sub_path = "answer.json", .data = hooks_list });
        sandbox.root_len = try sandbox.tmp.dir.realPath(testing.io, &sandbox.root);
        return sandbox;
    }

    fn path(self: *const Sandbox) []const u8 {
        return self.root[0..self.root_len];
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }
};

test "a stand-in that prints the real hooks/list answer gives the override that trusts exactly our hook" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    // `/bin/sh` is the one POSIX path every system has (NixOS's `/bin` holds
    // nothing else); the shell finds `cat` on the inherited `PATH`.
    const argv: []const []const u8 = if (is_windows) &.{ "cmd.exe", "/c", "type", "answer.json" } else &.{ "/bin/sh", "-c", "exec cat answer.json" };
    const result = codex_trust.lookup(testing.allocator, testing.io, argv, sandbox.path(), null, patience_ms);
    const arg = switch (result) {
        .trust_arg => |text| text,
        .problem => |problem| {
            std.debug.print("lookup problem: {s}\n", .{problem});
            return error.TestExpectedTrust;
        },
    };
    defer testing.allocator.free(arg);
    try testing.expectEqualStrings(
        "hooks.state={ \"C:\\\\<session-flags>\\\\config.toml:permission_request:0:0\" = { trusted_hash = \"sha256:b18815615ac706af49383191af68d3ccb46727fec6cf06d82be3fbdd7f76d6bb\" } }",
        arg,
    );
}

test "a stand-in that never answers is given up on in time, and the session goes on without the hook" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    // Prints lines that are not JSON for ten minutes.
    const argv: []const []const u8 = if (is_windows) &.{ "ping", "-n", "600", "127.0.0.1" } else &.{ "/bin/sh", "-c", "exec sleep 600" };
    const started = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds();
    const result = codex_trust.lookup(testing.allocator, testing.io, argv, sandbox.path(), null, 300);
    const elapsed = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds() - started;
    try expect(result == .problem);
    try expect(std.mem.indexOf(u8, result.problem, "in time") != null);
    // The timeout, the kill and at most the reader's own budget, which a slow
    // machine stretches to seconds: not the stand-in's ten minutes. A time,
    // so held only where the clock is trusted, and printed everywhere else.
    if (bench.clockVerdict().trusted)
        try expect(elapsed < 120_000)
    else
        std.debug.print("the lookup gave up on a silent app-server in {d} ms\n", .{elapsed});
}

test "a missing executable is a problem for the log, not an error" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const result = codex_trust.lookup(testing.allocator, testing.io, &.{"C:/definitely/not/codex-app-server.exe"}, sandbox.path(), null, 1_000);
    try expect(result == .problem);
}
