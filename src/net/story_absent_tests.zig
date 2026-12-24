//! **A match with somebody missing**: a server nobody plays at, whose first player has
//! left, and a guest nothing comes through to. Over the bad line of
//! `story_match_tests.zig`, with its film and its guard.
const std = @import("std");
const components = @import("../components/mod.zig");
const live_mod = @import("live.zig");
const match_tests = @import("story_match_tests.zig");
const sim_network = @import("sim_network.zig");
const story_ops = @import("../ops/story_ops.zig");
const sync_project = @import("state_sync_test_project.zig");
const talk_tests = @import("../ops/talk_ops_tests.zig");

const Match = match_tests.Match;
const SimNetwork = sim_network.SimNetwork;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A server nobody plays at, and two players at it.
const Server = struct {
    project: sync_project.Created,
    match: Match,

    fn init(files: []const [2][]const u8) !Server {
        var project = try match_tests.createProject(3, &.{match_tests.directed}, files);
        errdefer project.deinit();
        const network = try SimNetwork.create(allocator, 4, match_tests.bad_line, 7);
        var match: Match = .{ .root = project.root, .network = network };
        errdefer match.deinit();
        const session = try Match.open(project.root);
        match.seats[0] = session;
        session.net_live = try live_mod.Live.host(allocator, std.testing.io, session, network.transport(0), null, .{ .model = .state_sync, .server = true, .max_players = 3 });
        for (1..3) |seat| {
            _ = try match.join(seat);
            try match.waitFor(seat);
        }
        return .{ .project = project, .match = match };
    }

    fn deinit(self: *Server) void {
        self.match.deinit();
        self.project.deinit();
    }

    fn leave(self: *Server, seat: usize) void {
        self.match.seats[seat].?.deinit();
        self.match.seats[seat] = null;
    }

    fn line(self: *Server) ?usize {
        return (match_tests.talkOf(self.match.host()) orelse return null).current();
    }

    /// Until the guard has said the first line, and for a second more.
    fn untilSaid(self: *Server) !void {
        for (0..60 * 20) |_| {
            if (self.line() == 0) return self.match.frames(60);
            self.match.frame();
        }
        return error.NeverSaid;
    }

    /// What the talk screen of whoever sits there has on it.
    fn expectRead(self: *Server, seat: usize, wanted: []const u8) !void {
        var buffer: [2048]u8 = undefined;
        errdefer std.debug.print("at seat {d}\n", .{seat});
        try expectEqualStrings(wanted, try talk_tests.seenAt(self.match.seats[seat].?, &buffer));
    }

    /// The one who is left does it every second, until it helped.
    fn untilOn(self: *Server, seat: usize, action: []const u8) !void {
        const now = self.line();
        for (0..20) |_| {
            try match_tests.tap(self.match.seats[seat].?, action);
            self.match.frames(60);
            if (self.line() != now) return;
        }
        return error.WaitsForNobody;
    }
};

test "on a server nobody plays at, what waits for the host waits for the first player who is there" {
    const theirs = "{ \"waits_for\": \"host\"," ++ match_tests.guard[1..];
    var server = try Server.init(&.{.{ "talks/guard.talk.json", theirs }});
    defer server.deinit();
    try server.untilSaid();
    // Both are there: the second one's word is not the host's.
    try match_tests.tap(server.match.seats[2].?, "ui_accept");
    server.match.frames(90);
    try expectEqual(@as(?usize, 0), server.line());
    // The first goes. The words go on for the other, and the answer is theirs.
    server.leave(1);
    try server.untilOn(2, "ui_accept");
    try expectEqual(@as(?usize, 1), server.line());
    server.match.frames(60);
    try match_tests.tap(server.match.seats[2].?, "ui_down");
    server.match.frames(60);
    try server.untilOn(2, "ui_accept");
    try expectEqual(@as(?usize, 3), server.line());
}

test "who waits for the host's word is told so, and has nothing to press or to pick" {
    const theirs = "{ \"waits_for\": \"host\"," ++ match_tests.guard[1..];
    var server = try Server.init(&.{.{ "talks/guard.talk.json", theirs }});
    defer server.deinit();
    try server.untilSaid();
    const said = "TalkName=Guard | TalkText=Who goes there?";
    try server.expectRead(1, said ++ " | TalkHint=[Enter]: go on");
    try server.expectRead(2, said ++ " | TalkHint=Waiting for 1 more");
    // They press all the same: nothing goes on, and nothing says that it would.
    try match_tests.tap(server.match.seats[2].?, "ui_accept");
    server.match.frames(90);
    try expectEqual(@as(?usize, 0), server.line());
    try server.expectRead(2, said ++ " | TalkHint=Waiting for 1 more");

    // Both read the question, and the one whose answer counts is on one.
    try server.untilOn(1, "ui_accept");
    server.match.frames(60);
    const asked = "TalkName=Guard | TalkText=What do you want?";
    try server.expectRead(1, asked ++ " | *TalkChoice1=To sleep. | TalkChoice2=To pass.");
    try server.expectRead(2, asked ++ " | TalkChoice1=To sleep. | TalkChoice2=To pass. | TalkHint=Waiting for 1 more");
    for ([_]usize{ 1, 2 }, [_]bool{ true, false }) |seat, picks| try expectEqual(picks, server.match.seats[seat].?.screens.find("talk").?.asks);

    // The first goes, and the word is the other's: their machine hears who is there.
    server.leave(1);
    const other = server.match.seats[2].?;
    for (0..60 * 20) |_| {
        if (story_ops.playersHere(other) == 0b10) break;
        server.match.frame();
    } else return error.NeverHeard;
    server.match.frames(30);
    try server.expectRead(2, asked ++ " | *TalkChoice1=To sleep. | TalkChoice2=To pass.");
}

test "with places free in a match, a player who is done waits for the players who are there" {
    // Room for three, and two of them there.
    const theirs = "{ \"waits_for\": \"all\"," ++ match_tests.guard[1..];
    var server = try Server.init(&.{.{ "talks/guard.talk.json", theirs }});
    defer server.deinit();
    try server.untilSaid();
    try match_tests.tap(server.match.seats[2].?, "ui_accept");
    server.match.frames(90);
    try expectEqual(@as(?usize, 0), server.line());
    try server.expectRead(2, "TalkName=Guard | TalkText=Who goes there? | TalkHint=Waiting for 1 more");
    try server.untilOn(1, "ui_accept");
    try expectEqual(@as(?usize, 1), server.line());
}

test "on a server nobody plays at, the first player who is there skips what the host may skip" {
    var server = try Server.init(&.{.{
        "timelines/gate.timeline.json",
        \\{ "length": 600, "shots": [ { "at": 0, "position": [0, 2, 3], "look_at": "Gate" } ],
        \\  "keys": [ { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [0, 1, -6] },
        \\            { "at": 599, "entity": "Gate", "field": "Transform.position", "value": [0, 4, -6] } ] }
    }});
    defer server.deinit();
    const host = server.match.host();
    for (0..60 * 10) |_| {
        if (match_tests.lineOf(host)) |line| if (line.time > 0.5) break;
        server.match.frame();
    } else return error.NeverPlayed;
    match_tests.lineOf(host).?.skip_by = .host;
    const second = server.match.seats[2].?;
    server.match.frames(60);
    try match_tests.holdDown(second, "ui_back");
    server.match.frames(120);
    try expectEqual(components.timeline_mod.State.playing, match_tests.lineOf(host).?.state);
    // They are shown no way to skip it, on the screen or among the touch controls.
    try server.expectRead(2, "");
    try expectEqual(@as(?[]const u8, null), story_ops.skipAction(second));
    try expectEqualStrings("ui_back", story_ops.skipAction(server.match.seats[1].?) orelse "");
    server.leave(1);
    for (0..60 * 20) |_| {
        if (match_tests.lineOf(host).?.state == .done) return;
        server.match.frame();
    }
    return error.WaitsForNobody;
}

test "with nothing coming from the host a guest's film runs on for a quarter of a second, stands, and never goes back" {
    var project = try match_tests.createProject(2, &.{match_tests.directed}, &.{});
    defer project.deinit();
    var match = try Match.init(project.root, 2);
    defer match.deinit();
    const host = match.host();
    const guest = try match.join(1);
    try match.waitFor(1);
    // Between the bell at once and the one at 2 s.
    for (0..60 * 10) |_| {
        if (match_tests.lineOf(guest)) |line| if (line.seen_time > 1.1) break;
        match.frame();
    } else return error.NeverPlayed;
    try expectEqual(@as(usize, 1), try match_tests.heard(guest));
    const cut_at = match_tests.lineOf(host).?.time;
    match.network.conditions.loss_percent = 100;
    var last = match_tests.lineOf(guest).?.seen_time;
    for (0..180) |frame| {
        match.frame();
        const now = match_tests.lineOf(guest).?.seen_time;
        try expect(now >= last);
        // Well after what was on its way has come, and the quarter of a second is over.
        if (frame > 60) try expectEqual(last, now);
        last = now;
    }
    // The last snapshot is at most two behind the cut: a snapshot is two steps.
    try expect(last <= cut_at + 0.25 + 1e-6 and last >= cut_at + 0.25 - 0.1);
    match.network.conditions.loss_percent = match_tests.bad_line.loss_percent;
    for (0..60) |_| {
        match.frame();
        const now = match_tests.lineOf(guest).?.seen_time;
        try expect(now >= last);
        last = now;
    }
    // It is where the host is again. The bell that rang there meanwhile is not rung
    // after the fact.
    try expect(match_tests.lineOf(host).?.time - last < 0.75);
    try expectEqual(@as(usize, 1), try match_tests.heard(guest));
}
