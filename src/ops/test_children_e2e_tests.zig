//! **Test files in real processes** (docs/TESTING.md → "Files side by side"):
//! the zigame this build made plays a suite's files beside a session's own
//! run, and off a frame loop, and both reports are what one process says.
//! Every process's home, settings and trust files point into the test's
//! temporary folder (AGENTS.md rule 5).
const std = @import("std");
const builtin = @import("builtin");
const lane_paths = @import("lane_paths");
/// The zigame this build made; a build without one (no GPU deps) skips these tests.
const zigame_exe: ?[]const u8 = if (@hasDecl(lane_paths, "zigame_exe")) lane_paths.zigame_exe else null;
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const test_children = @import("test_children.zig");
const Patience = @import("../harness/patience.zig").Patience;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const Session = ops_mod.Session;

const Fixture = struct {
    tmp: testing.TmpDir,
    base: []u8,
    environ: std.process.Environ.Map,
    session: *Session,

    fn init(self: *Fixture) !void {
        if (zigame_exe == null or builtin.single_threaded) return error.SkipZigTest;
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        self.base = try allocator.dupe(u8, buffer[0..try self.tmp.dir.realPath(io, &buffer)]);
        errdefer allocator.free(self.base);
        const root = try std.fs.path.join(allocator, &.{ self.base, "game" });
        defer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Suite", .{ .git = false });
        project.deinit();
        try self.tmp.dir.createDirPath(io, "game/suite");
        for ([_][2][]const u8{
            .{ "game/suite/a.lua", "test(\"a walks\", function(t) t.load(\"scenes/main.json\") t.step(600) end)" },
            .{ "game/suite/b.lua", "test(\"b starts where the run did\", function(t) t.step(1) t.expect(t.frame() == 1, \"one step\") end)\ntest(\"b skips\", function(t) t.load(\"scenes/main.json\") t.step(1) t.screenshot(\"b\") end)" },
            .{ "game/suite/c.lua", "test(\"c falls\", function(t) t.load(\"scenes/main.json\") t.step(3) t.expect(false, \"it \\\"fell\\\"\") end)" },
        }) |file| try self.tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });

        self.environ = try testing.environ.createMap(allocator);
        errdefer self.environ.deinit();
        try self.tmp.dir.createDirPath(io, "home");
        const home = try std.fs.path.join(allocator, &.{ self.base, "home" });
        defer allocator.free(home);
        for ([_][]const u8{ "HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "APPDATA", "LOCALAPPDATA" }) |name| try self.environ.put(name, home);
        for ([_][2][]const u8{
            .{ "ZIGAME_TRUSTED_PROJECTS", "trusted.json" },
            .{ "ZIGAME_PERMISSIONS", "permissions.json" },
            .{ "ZIGAME_EDITOR_SETTINGS", "settings.json" },
            .{ "ZIGAME_RECENT_PROJECTS", "recent.json" },
        }) |pair| {
            const path = try std.fs.path.join(allocator, &.{ home, pair[1] });
            defer allocator.free(path);
            try self.environ.put(pair[0], path);
        }
        try self.environ.put("ZIGAME_AUDIO", "none");

        self.session = try Session.open(allocator, io, root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.environ.deinit();
        allocator.free(self.base);
        self.tmp.cleanup();
    }

    /// From here on this session may start the real thing.
    fn allow(self: *Fixture) void {
        const state = &self.session.play_tests;
        @memcpy(state.exe_buffer[0..zigame_exe.?.len], zigame_exe.?);
        state.exe_len = zigame_exe.?.len;
        state.helpers = 2;
        state.patience_ms = 0;
        state.environ = &self.environ;
    }
};

fn expectSame(one: api.TestRunResult, other: api.TestRunResult) !void {
    try testing.expectEqual(one.passed, other.passed);
    try testing.expectEqual(one.failed, other.failed);
    try testing.expectEqual(one.skipped, other.skipped);
    try testing.expectEqual(one.cases.len, other.cases.len);
    for (one.cases, other.cases) |left, right| {
        try testing.expectEqualStrings(left.name, right.name);
        try testing.expectEqualStrings(left.file, right.file);
        try testing.expectEqual(left.outcome, right.outcome);
        try testing.expectEqualStrings(left.message, right.message);
        try testing.expectEqual(left.frame, right.frame);
    }
}

test "a suite played in several processes reports what one process does" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const alone = try session.ops().runTests(allocator, .{ .dir = "suite" });
    defer Session.freeTestRunResult(allocator, alone);
    try testing.expectEqual(@as(usize, 4), alone.cases.len);
    try testing.expectEqual(@as(u32, 1), alone.failed);

    fixture.allow();
    const before = test_children.started_count.load(.monotonic);
    const shared = try session.ops().runTests(allocator, .{ .dir = "suite" });
    defer Session.freeTestRunResult(allocator, shared);
    try testing.expect(test_children.started_count.load(.monotonic) > before);
    try expectSame(alone, shared);

    // The person's `/test` in a host that draws: every file in a process.
    _ = session.pump();
    const all = test_children.started_count.load(.monotonic);
    try testing.expect(session.play_tests.jobs.startForPerson(session, .{ .dir = "suite" }) == .started);
    // No deadline: three real processes, which a busy machine starts late.
    var patience: Patience = .start(io, "the person's suite in processes to be answered");
    const answer = while (true) {
        _ = patience.due();
        _ = session.pump();
        if (session.play_tests.jobs.takePerson()) |answer| break answer;
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    };
    defer answer.deinit(session);
    try testing.expectEqual(all + 3, test_children.started_count.load(.monotonic));
    try expectSame(alone, try answer.result);
}
