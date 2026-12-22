//! **Stopping the lanes' workers takes one grace, not one each**: against
//! stand-in workers that end only once every one of them was asked to.
const std = @import("std");
const builtin = @import("builtin");
const workers_mod = @import("workers.zig");
const Patience = @import("../harness/patience.zig").Patience;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const is_windows = builtin.os.tag == .windows;

const lanes = [_][]const u8{ "one", "two", "three" };

/// Says its port, waits to be asked, then for the others to have been asked,
/// and ends by itself.
const sh_together = "#!/bin/sh\necho '{\"port\":1,\"pid\":1}'\nread handshake\nread stop\necho > asked\n" ++
    "while [ ! -e ../one/asked ] || [ ! -e ../two/asked ] || [ ! -e ../three/asked ]; do sleep 0.05; done\necho > ended\n";
const ps_together = "[Console]::Out.WriteLine('{\"port\":1,\"pid\":1}'); [Console]::Out.Flush()\r\n" ++
    "$null = [Console]::In.ReadLine()\r\n$null = [Console]::In.ReadLine()\r\nSet-Content -Path asked -Value x\r\n" ++
    "while (-not ((Test-Path ../one/asked) -and (Test-Path ../two/asked) -and (Test-Path ../three/asked))) { Start-Sleep -Milliseconds 50 }\r\nSet-Content -Path ended -Value x\r\n";

/// Says its port and never ends by itself, nor does what it starts.
const sh_deaf = "#!/bin/sh\ntrap '' TERM\necho '{\"port\":1,\"pid\":1}'\n(while [ ! -e ../go ]; do sleep 0.05; done; echo > survived) &\nwait\n";
const ps_deaf = "[Console]::Out.WriteLine('{\"port\":1,\"pid\":1}'); [Console]::Out.Flush()\r\n" ++
    "while (-not (Test-Path ../go)) { Start-Sleep -Milliseconds 50 }\r\nSet-Content -Path survived -Value x\r\n";

const Fixture = struct {
    tmp: testing.TmpDir,
    base: []u8,
    workers: *workers_mod.Workers,

    fn init(posix: []const u8, windows: []const u8) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const name = if (is_windows) "stand-in.cmd" else "stand-in";
        if (is_windows) try tmp.dir.writeFile(io, .{ .sub_path = "stand-in.ps1", .data = windows });
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = if (is_windows) "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0stand-in.ps1\"\r\n" else posix });
        if (!is_windows) try tmp.dir.setFilePermissions(io, name, @fromBackingInt(@intCast(0o755)), .{});
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const base = try allocator.dupe(u8, buffer[0..try tmp.dir.realPath(io, &buffer)]);
        errdefer allocator.free(base);
        const executable = try std.fs.path.join(allocator, &.{ base, name });
        defer allocator.free(executable);
        const workers = try workers_mod.Workers.create(allocator, io, .{ .exe_path = executable, .quiet = true });
        errdefer workers.destroy();
        for (lanes) |lane| {
            try tmp.dir.createDirPath(io, lane);
            const folder = try std.fs.path.join(allocator, &.{ base, lane });
            defer allocator.free(folder);
            try workers.start(lane, folder, false);
        }
        for (lanes) |lane| {
            var patience: Patience = .start(io, "a stand-in worker to serve");
            while (!workers.waitRunning(lane, 1000)) _ = patience.due();
        }
        return .{ .tmp = tmp, .base = base, .workers = workers };
    }

    fn deinit(self: *Fixture) void {
        allocator.free(self.base);
        self.tmp.cleanup();
    }

    fn has(self: *Fixture, lane: []const u8, name: []const u8) bool {
        var buffer: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ lane, name }) catch unreachable;
        self.tmp.dir.access(io, path, .{}) catch return false;
        return true;
    }
};

test "closing asks every lane's worker to go before it waits for one" {
    var fixture = try Fixture.init(sh_together, ps_together);
    defer fixture.deinit();
    fixture.workers.destroy();
    for (lanes) |lane| try testing.expect(fixture.has(lane, "ended"));
}

test "workers that never go are killed together, with what they started" {
    var fixture = try Fixture.init(sh_deaf, ps_deaf);
    defer fixture.deinit();
    fixture.workers.stopBy(.startWith(io, 50, 200));
    fixture.workers.destroy();
    // Let go, a process one of them started would write `survived`.
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "go", .data = "" });
    try std.Io.sleep(io, .fromMilliseconds(300), .awake);
    for (lanes) |lane| try testing.expect(!fixture.has(lane, "survived"));
}
