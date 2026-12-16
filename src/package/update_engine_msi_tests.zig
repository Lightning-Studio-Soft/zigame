//! Tests for the MSI install's update (`update_engine_msi.zig`): what the
//! helper asks msiexec for, what it keeps for Go back, and what it does when
//! msiexec fails or an editor stays open. msiexec never runs: a fake `Runner`
//! answers.
const std = @import("std");
const engine = @import("update_engine.zig");
const swap = @import("update_engine_swap.zig");
const msi = @import("update_engine_msi.zig");
const testing_support = @import("update_engine_testing.zig");

const Sandbox = testing_support.Sandbox;
const FakeNet = testing_support.FakeNet;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const FakeMsiexec = struct {
    code: u32 = 0,
    calls: usize = 0,
    /// The `.msi` it was asked to install, and the whole command line.
    msi: [512]u8 = undefined,
    msi_len: usize = 0,
    argc: usize = 0,
    flags: [4][512]u8 = undefined,

    fn runner(self: *FakeMsiexec) msi.Runner {
        return .{ .context = self, .run = run };
    }

    fn run(context: ?*anyopaque, _: std.mem.Allocator, _: std.Io, argv: []const []const u8) anyerror!u32 {
        const self: *FakeMsiexec = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        self.argc = argv.len;
        @memcpy(self.msi[0..argv[2].len], argv[2]);
        self.msi_len = argv[2].len;
        for (argv[3..7], 0..) |text, index| {
            @memset(&self.flags[index], 0);
            @memcpy(self.flags[index][0..text.len], text);
        }
        return self.code;
    }

    fn flag(self: *const FakeMsiexec, index: usize) []const u8 {
        return std.mem.sliceTo(&self.flags[index], 0);
    }
};

/// An MSI install running `from`, with `to` staged.
fn stagedMsi(sandbox: *Sandbox, from: []const u8, to: []const u8) !engine.Install {
    var install = try testing_support.installed(sandbox, .windows_msi, from);
    errdefer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveRelease(&net, sandbox, .windows_msi, to, .{ .version = to });
    const public = try testing_support.testPublic(7);
    const staged = engine.stage(.{
        .allocator = allocator,
        .io = io,
        .fetcher = net.fetcher(),
        .install = &install,
        .public_key = &public,
        .current_version = from,
        .manifest_url = testing_support.list_url,
    });
    try expectEqual(engine.Outcome.staged, staged.outcome);
    return install;
}

fn finishWith(install: *const engine.Install, fake: *FakeMsiexec, current: []const u8) msi.Outcome {
    return msi.finish(.{
        .allocator = allocator,
        .io = io,
        .install = install,
        .current_version = current,
        .system_root = "C:\\Windows",
        .runner = fake.runner(),
        .wait_ms = 0,
    });
}

test "msiexec is found by its absolute path under the system root" {
    const path = try msi.msiexecPath(allocator, "D:\\Win\\");
    defer allocator.free(path);
    try expectEqualStrings("D:\\Win\\System32\\msiexec.exe", path);
    const fallback = try msi.msiexecPath(allocator, null);
    defer allocator.free(fallback);
    try expectEqualStrings("C:\\Windows\\System32\\msiexec.exe", fallback);
}

test "the helper installs the staged .msi quietly, without a restart, and keeps it" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try stagedMsi(&sandbox, "1.1.0", "1.2.0");
    defer install.deinit(allocator);
    var fake: FakeMsiexec = .{};
    try expectEqual(msi.Outcome.installed, finishWith(&install, &fake, "1.1.0"));
    try expectEqual(@as(usize, 1), fake.calls);
    try expectEqual(@as(usize, 7), fake.argc);
    try expectEqualStrings("/qn", fake.flag(0));
    try expectEqualStrings("/norestart", fake.flag(1));
    try expect(std.mem.endsWith(u8, fake.msi[0..fake.msi_len], engine.Kind.windows_msi.assetName()));
    // Kept as the installed package; the hand-installed one before it was
    // never kept, so there is nothing to go back to yet.
    const kept = try install.workPath(allocator, msi.installed_dir_name ++ "/" ++ "zigame-windows-x86_64.msi");
    defer allocator.free(kept);
    try expect(testing_support.exists(kept));
    try expect((try swap.requestGoBack(allocator, io, &install)) == null);
    const pending = try install.workPath(allocator, engine.pending_name);
    defer allocator.free(pending);
    try expect(!testing_support.exists(pending));
    var trial = engine.readMarker(engine.Trial, allocator, io, &install, engine.trial_name).?;
    defer trial.deinit();
    try expectEqualStrings("1.2.0", trial.value.version);
}

test "after a second update, Go back reinstalls the kept older .msi" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try stagedMsi(&sandbox, "1.1.0", "1.2.0");
    defer install.deinit(allocator);
    var fake: FakeMsiexec = .{};
    try expectEqual(msi.Outcome.installed, finishWith(&install, &fake, "1.1.0"));
    // 1.3.0 arrives while 1.2.0 runs.
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveRelease(&net, &sandbox, .windows_msi, "1.3.0", .{ .version = "1.3.0" });
    const public = try testing_support.testPublic(7);
    try expectEqual(engine.Outcome.staged, engine.stage(.{
        .allocator = allocator,
        .io = io,
        .fetcher = net.fetcher(),
        .install = &install,
        .public_key = &public,
        .current_version = "1.2.0",
        .manifest_url = testing_support.list_url,
    }).outcome);
    try expectEqual(msi.Outcome.installed, finishWith(&install, &fake, "1.2.0"));
    const back = (try swap.requestGoBack(allocator, io, &install)).?;
    try expectEqualStrings("1.2.0", back.slice());
    try expectEqual(msi.Outcome.installed, finishWith(&install, &fake, "1.3.0"));
    try expect(std.mem.indexOf(u8, fake.msi[0..fake.msi_len], engine.previous_dir_name) != null);
    // Now 1.3.0's package is the one kept.
    try expectEqualStrings("1.3.0", swap.readStatus(allocator, io, &install).previous.slice());
}

test "msiexec failing leaves the installed version, drops the update and says so" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try stagedMsi(&sandbox, "1.1.0", "1.2.0");
    defer install.deinit(allocator);
    var fake: FakeMsiexec = .{ .code = 1603 };
    try expectEqual(msi.Outcome.failed, finishWith(&install, &fake, "1.1.0"));
    var result = engine.readMarker(msi.ResultFile, allocator, io, &install, msi.result_name).?;
    defer result.deinit();
    try expectEqualStrings("failed", result.value.outcome);
    try expectEqual(@as(u32, 1603), result.value.exit_code);
    try expect(!hasWork(&install, engine.pending_name));
    try expect(!hasWork(&install, engine.trial_name));
}

test "a restart Windows still owes counts as installed" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try stagedMsi(&sandbox, "1.1.0", "1.2.0");
    defer install.deinit(allocator);
    var fake: FakeMsiexec = .{ .code = 3010 };
    try expectEqual(msi.Outcome.installed, finishWith(&install, &fake, "1.1.0"));
}

test "an editor still open past the wait installs nothing" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try stagedMsi(&sandbox, "1.1.0", "1.2.0");
    defer install.deinit(allocator);
    var editor = (try engine.takeLock(allocator, io, install.work, engine.in_use_lock_name, .shared)).?;
    defer editor.close(io);
    var fake: FakeMsiexec = .{};
    try expectEqual(msi.Outcome.still_open, finishWith(&install, &fake, "1.1.0"));
    try expectEqual(@as(usize, 0), fake.calls);
}

test "a staged .msi changed after staging is never installed" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try stagedMsi(&sandbox, "1.1.0", "1.2.0");
    defer install.deinit(allocator);
    const staged = try install.workPath(allocator, engine.staged_dir_name ++ "/1.2.0/set/zigame-windows-x86_64.msi");
    defer allocator.free(staged);
    try testing_support.writeFile(staged, "not the signed package");
    var fake: FakeMsiexec = .{};
    try expectEqual(msi.Outcome.refused, finishWith(&install, &fake, "1.1.0"));
    try expectEqual(@as(usize, 0), fake.calls);
}

fn hasWork(install: *const engine.Install, name: []const u8) bool {
    const path = install.workPath(allocator, name) catch return false;
    defer allocator.free(path);
    return testing_support.exists(path);
}
