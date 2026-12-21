//! `check_engine_update` (`engine_update_ops.zig`): the agent's door to the
//! editor's version check. It reads the person's setting and asks GitHub only
//! when the person turned the daily check on and a day has passed; it never
//! turns the check on. GitHub is a fake; nothing reaches the network.
const std = @import("std");
const ops_mod = @import("ops.zig");
const engine_update_ops = @import("engine_update_ops.zig");
const api = @import("api.zig");
const engine_release = @import("../package/engine_release.zig");
const release_tests = @import("../package/engine_release_tests.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const FakeGitHub = release_tests.FakeGitHub;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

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

/// An installer that records what it was asked, as the editor's would start it.
const FakeUpdater = struct {
    applied: usize = 0,
    rolled_back: usize = 0,

    fn updater(self: *FakeUpdater) engine_update_ops.Updater {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable: engine_update_ops.Updater.VTable = .{ .apply = apply, .rollback = rollback };

    fn apply(context: *anyopaque, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        const self: *FakeUpdater = @ptrCast(@alignCast(context));
        self.applied += 1;
        return gpa.dupe(u8, "{\"started\":true}");
    }

    fn rollback(context: *anyopaque, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        const self: *FakeUpdater = @ptrCast(@alignCast(context));
        self.rolled_back += 1;
        return gpa.dupe(u8, "{\"started\":false}");
    }
};

test "apply_engine_update and rollback_engine_update ask the editor's installer, and a host without one says so" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    // No editor: nothing starts, and the person's own command is named.
    {
        const answer = try ops.applyEngineUpdate(allocator);
        defer allocator.free(answer);
        try std.testing.expectEqualStrings(engine_update_ops.no_updater_json, answer);
        const back = try ops.rollbackEngineUpdate(allocator);
        defer allocator.free(back);
        try std.testing.expectEqualStrings(engine_update_ops.no_updater_json, back);
    }
    var fake: FakeUpdater = .{};
    fixture.session.engine_update_host = .{ .updater = fake.updater() };
    const applied = try ops.applyEngineUpdate(allocator);
    defer allocator.free(applied);
    try std.testing.expectEqualStrings("{\"started\":true}", applied);
    const back = try ops.rollbackEngineUpdate(allocator);
    defer allocator.free(back);
    try std.testing.expectEqualStrings("{\"started\":false}", back);
    try expectEqual(@as(usize, 1), fake.applied);
    try expectEqual(@as(usize, 1), fake.rolled_back);
}

test "the agent's update and go-back tools ask the person on the approval card first" {
    for ([_][]const u8{ "apply_engine_update", "rollback_engine_update" }) |name| {
        var found = false;
        for (api.tools) |tool| {
            if (!std.mem.eql(u8, tool.name, name)) continue;
            found = true;
            try expect(tool.requires_user_interaction);
            try expect(tool.mutates);
        }
        try expect(found);
    }
}

test "the agent's update and go-back tools ask every time: the card offers no Always allow, and skipping prompts skips none" {
    const permissions = @import("../project/permissions.zig");
    for ([_][]const u8{ "apply_engine_update", "rollback_engine_update", "mcp__zigame__apply_engine_update", "zigame__rollback_engine_update" }) |name| {
        const key = permissions.toolKey(name);
        try expect(!permissions.isRememberable(.{ .tool = key }));
        try expect(!permissions.skippable(name));
        // The person may still deny them for good.
        try expect(permissions.isDeniable(name));
    }
}

test "set_update_channel switches what the check reads, forgets the other channel's answer, and refuses a word it does not know" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var latest_buffer: [512]u8 = undefined;
    var pre_buffer: [512]u8 = undefined;
    var github: FakeGitHub = .{
        .body = release_tests.releaseBody(&latest_buffer, "1.0.0"),
        .pre_body = release_tests.releaseBody(&pre_buffer, "999.1.0-rc.1"),
    };
    var state: engine_release.State = .{ .choice = .on, .checked_at = start, .newest = .of("1.0.0") };
    fixture.session.engine_update_host = .{ .state = &state, .fetcher = github.fetcher(), .now = start + 60 };

    const switched = try fixture.session.ops().setUpdateChannel(allocator, "pre-release");
    defer allocator.free(switched);
    try expect(contains(switched, "\"channel\":\"pre-release\""));
    try expect(contains(switched, "\"changed\":true"));
    try expectEqual(engine_release.Channel.pre_release, state.channel);
    // Nothing was fetched by the switch; the other channel's answer is gone.
    try expectEqual(@as(usize, 0), github.calls);
    try expectEqual(@as(u8, 0), state.newest.len);
    // The next daily check is due at once, and reads channel-pre.
    const asked = try fixture.ask();
    defer allocator.free(asked);
    try expectEqual(@as(usize, 1), github.calls);
    try expect(std.mem.eql(u8, engine_release.pre_release_url, github.lastUrl()));
    try expect(contains(asked, "\"channel\":\"pre-release\""));
    try expect(contains(asked, "\"newest\":\"999.1.0-rc.1\""));

    // The same channel again changes nothing.
    const again = try fixture.session.ops().setUpdateChannel(allocator, "pre-release");
    defer allocator.free(again);
    try expect(contains(again, "\"changed\":false"));
    try expectEqualStrings("999.1.0-rc.1", state.newest.slice());

    // A word that names no channel changes nothing and says which words do.
    const unknown = try fixture.session.ops().setUpdateChannel(allocator, "nightly");
    defer allocator.free(unknown);
    try expect(contains(unknown, "\"changed\":false"));
    try expect(contains(unknown, "names no channel"));
    try expectEqual(engine_release.Channel.pre_release, state.channel);

    const back = try fixture.session.ops().setUpdateChannel(allocator, "stable");
    defer allocator.free(back);
    try expect(contains(back, "\"channel\":\"stable\""));
    try expectEqual(engine_release.Channel.stable, state.channel);

    // A host without the editor's settings keeps no channel.
    fixture.session.engine_update_host = .{};
    const none = try fixture.session.ops().setUpdateChannel(allocator, "pre-release");
    defer allocator.free(none);
    try expectEqualStrings(engine_update_ops.no_channel_json, none);
}
