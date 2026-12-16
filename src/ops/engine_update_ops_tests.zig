//! `check_engine_update` (`engine_update_ops.zig`): the agent's door to the
//! editor's version check. It reads the person's setting and asks GitHub only
//! when the person turned the daily check on and a day has passed; it never
//! turns the check on. GitHub is a fake; nothing reaches the network.
const std = @import("std");
const ops_mod = @import("ops.zig");
const engine_update_ops = @import("engine_update_ops.zig");
const engine_release = @import("../package/engine_release.zig");
const release_tests = @import("../package/engine_release_tests.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const FakeGitHub = release_tests.FakeGitHub;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const start: i64 = 1_800_000_000;

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        var project = try Project.createWithOptions(allocator, buffer[0..length], "empty", "VersionCheck", .{ .git = false });
        project.deinit();
        return .{ .tmp = tmp, .session = try Session.open(allocator, std.testing.io, buffer[0..length]) };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.tmp.cleanup();
    }

    fn ask(self: *Fixture) ![]u8 {
        return self.session.ops().checkEngineUpdate(allocator);
    }
};

test "check_engine_update asks GitHub nothing while the daily check is off or never asked" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var body_buffer: [512]u8 = undefined;
    var github: FakeGitHub = .{ .body = release_tests.releaseBody(&body_buffer, "999.0.0") };
    for ([_]engine_release.Choice{ .not_asked, .off }) |choice| {
        var state: engine_release.State = .{ .choice = choice };
        fixture.session.engine_update_host = .{ .state = &state, .fetcher = github.fetcher(), .now = start };
        const answer = try fixture.ask();
        defer allocator.free(answer);
        try expectEqual(@as(usize, 0), github.calls);
        // It never turns the check on, and says who can.
        try expectEqual(choice, state.choice);
        try expect(contains(answer, "\"checked_now\":false"));
        try expect(contains(answer, "only the person turns it on"));
        try expect(answer.len < 600);
    }
}

test "check_engine_update asks once a day when the person turned the check on" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var body_buffer: [512]u8 = undefined;
    var github: FakeGitHub = .{ .body = release_tests.releaseBody(&body_buffer, "999.0.0") };
    var state: engine_release.State = .{ .choice = .on };
    fixture.session.engine_update_host = .{ .state = &state, .fetcher = github.fetcher(), .now = start };
    {
        const answer = try fixture.ask();
        defer allocator.free(answer);
        try expectEqual(@as(usize, 1), github.calls);
        try expect(contains(answer, "\"checked_now\":true"));
        try expect(contains(answer, "\"newest\":\"999.0.0\""));
        try expect(contains(answer, "\"newer\":true"));
    }
    // An hour later: the last result, no request.
    fixture.session.engine_update_host.now = start + 3600;
    const again = try fixture.ask();
    defer allocator.free(again);
    try expectEqual(@as(usize, 1), github.calls);
    try expect(contains(again, "\"checked_now\":false"));
    try expect(contains(again, "\"newest\":\"999.0.0\""));
}

test "check_engine_update in a host without the editor's settings says it cannot tell" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var github: FakeGitHub = .{};
    fixture.session.engine_update_host = .{ .fetcher = github.fetcher(), .now = start };
    const answer = try fixture.ask();
    defer allocator.free(answer);
    try expectEqual(@as(usize, 0), github.calls);
    try std.testing.expectEqualStrings(engine_update_ops.unavailable_json, answer);
}
