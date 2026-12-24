//! **As many quests as a scene may have, in a match** (docs/NETWORKING.md → "The
//! host"): together they are more than a snapshot carries, over the bad line of
//! `story_match_tests.zig`. A guest has all of them, sees a change of one at once,
//! and loses none while the others are on their way; who comes late is told all of
//! them at once.
const std = @import("std");
const components = @import("../components/mod.zig");
const match_tests = @import("story_match_tests.zig");
const ops_mod = @import("../ops/ops.zig");
const quest_control = @import("../story/quest_control.zig");

const Match = match_tests.Match;
const Session = ops_mod.Session;
const quests_mod = components.quests_mod;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const count = quests_mod.capacity;
const steps = 12;

fn nameOf(buffer: *[32]u8, index: usize) []const u8 {
    return std.fmt.bufPrint(buffer, "what_there_is_to_do_{d:0>2}", .{index}) catch unreachable;
}

const Pair = struct {
    project: @import("state_sync_test_project.zig").Created,
    match: Match,
    guest: *Session,
    /// How many quests the guest has had on, and how many steps done, at most.
    most: [2]usize = .{ 0, 0 },

    fn init() !Pair {
        var project = try match_tests.createProject(2, &.{}, &.{});
        errdefer project.deinit();
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(allocator);
        try text.appendSlice(allocator, "{ \"title\": \"One of many\", \"any_order\": true, \"steps\": [");
        for (0..steps) |step| try text.print(allocator, "{s} {{ \"text\": \"Do it\" }}", .{if (step == 0) "" else ","});
        try text.appendSlice(allocator, " ] }");
        for (0..count) |index| {
            var name: [32]u8 = undefined;
            const file = try std.fmt.allocPrint(allocator, "{s}/quests/{s}.quest.json", .{ project.root, nameOf(&name, index) });
            defer allocator.free(file);
            const cwd = std.Io.Dir.cwd();
            try cwd.createDirPath(std.testing.io, std.fs.path.dirname(file).?);
            try cwd.writeFile(std.testing.io, .{ .sub_path = file, .data = text.items });
        }
        var match = try Match.init(project.root, 3);
        errdefer match.deinit();
        const guest = try match.join(1);
        try match.waitFor(1);
        return .{ .project = project, .match = match, .guest = guest };
    }

    fn deinit(self: *Pair) void {
        self.match.deinit();
        self.project.deinit();
    }

    fn start(self: *Pair, index: usize) !void {
        var name: [32]u8 = undefined;
        try quest_control.start(&self.match.host().world, nameOf(&name, index), false);
    }

    /// The bytes of all the snapshots the host has sent the guest.
    fn sent(self: *Pair) u64 {
        return self.match.host().net_live.?.driver.?.syncHost().?.linkFor(2).?.bytes;
    }

    /// One frame, and nothing the guest had is gone after it.
    fn frame(self: *Pair) !void {
        self.match.frame();
        const quests = quests_mod.table(&self.guest.world) orelse return;
        var had: [2]usize = .{ 0, 0 };
        for (quests.all()) |*quest| {
            if (quest.state != .off) had[0] += 1;
            for (0..steps) |step| had[1] += @intFromBool(quest.step(step) == quests_mod.step_done);
        }
        for (&self.most, had) |*most, now| {
            try expect(now >= most.*);
            most.* = now;
        }
    }

    /// Frames until the guest's quests are the host's.
    fn untilSame(self: *Pair, limit: usize) !usize {
        for (0..limit) |frames| {
            try self.frame();
            const theirs = quests_mod.table(&self.match.host().world).?;
            const own = quests_mod.table(&self.guest.world) orelse continue;
            if (own.all().len != theirs.all().len) continue;
            for (own.all(), theirs.all()) |*mine, *wanted| {
                if (mine.state != wanted.state or !std.mem.eql(u8, mine.getName(), wanted.getName())) break;
                if (!std.mem.eql(u8, &mine.steps, &wanted.steps)) break;
            } else return frames;
        }
        return error.NeverTheSame;
    }
};

test "a guest has all the quests a scene may hold, and sees a change of one at once" {
    var pair = try Pair.init();
    defer pair.deinit();
    // One after the other, by name.
    for (0..count) |index| {
        try pair.start(index);
        try pair.frame();
        try pair.frame();
    }
    _ = try pair.untilSame(120);
    try expectEqual(count, quests_mod.table(&pair.guest.world).?.all().len);
    // Nothing happens for a while; then one of them is over.
    for (0..240) |_| try pair.frame();
    const before = pair.sent();
    var name: [32]u8 = undefined;
    _ = try quest_control.end(&pair.match.host().world, nameOf(&name, 40), .done);
    try pair.frame();
    try expect(try pair.untilSame(120) < 45);
    const seen = quests_mod.table(&pair.guest.world).?;
    try expect(seen.all()[seen.find(nameOf(&name, 40)).?].isOver());
    // That one was sent until the guest had it, and not all of them again.
    for (0..60) |_| try pair.frame();
    const cost = pair.sent() - before;
    errdefer std.debug.print("one quest that is over cost {d} bytes\n", .{cost});
    try expect(cost < 5_000);
}

test "who comes late has every quest there is, as it stands" {
    var pair = try Pair.init();
    defer pair.deinit();
    // Started by name, so the scene's file has none of them.
    for (0..count) |index| try pair.start(index);
    var name: [32]u8 = undefined;
    try expect(quest_control.endStep(&pair.match.host().world, nameOf(&name, count - 1), 2, .done));
    try pair.frame();
    _ = try pair.untilSame(240);

    pair.guest = try pair.match.join(2);
    pair.most = @splat(0);
    try pair.match.waitFor(2);
    _ = try pair.untilSame(240);
    try expectEqual(count, quests_mod.table(&pair.guest.world).?.all().len);
    // And what happens from then on.
    try expect(quest_control.endStep(&pair.match.host().world, nameOf(&name, 0), 1, .done));
    try pair.frame();
    try expect(try pair.untilSame(120) < 45);
}

test "a guest has every quest again after a step in which all of them changed" {
    var pair = try Pair.init();
    defer pair.deinit();
    try pair.start(0);
    _ = try pair.untilSame(240);
    // All the others at one moment: they are more than a snapshot carries.
    for (1..count) |index| try pair.start(index);
    try pair.frame();
    _ = try pair.untilSame(240);
    // Half the steps of each, and what comes in between is not lost.
    for (0..count) |index| {
        var name: [32]u8 = undefined;
        for (0..steps / 2) |step| try expect(quest_control.endStep(&pair.match.host().world, nameOf(&name, index), step * 2, .done));
    }
    for (0..10) |_| try pair.frame();
    var name: [32]u8 = undefined;
    try expect(quest_control.endStep(&pair.match.host().world, nameOf(&name, count - 1), 1, .done));
    try pair.frame();
    _ = try pair.untilSame(240);
}
