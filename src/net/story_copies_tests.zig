//! **A guest with another copy of a story's files than the host's**
//! (docs/NETWORKING.md → "Stories in a match"): friends who play from their own
//! copies of a project, one of them a version behind, get into the same match.
//! Whatever the host says of a line, an answer or a film's clock is held against
//! the file this machine has, and what that has not is not there to be seen.
const std = @import("std");
const components = @import("../components/mod.zig");
const match_tests = @import("story_match_tests.zig");
const ops_mod = @import("../ops/ops.zig");
const replication = @import("replication.zig");
const story_json = @import("../story/story_json.zig");
const story_share = @import("story_share.zig");
const talk_mod = components.talk_mod;
const world_mod = @import("../ecs/world.zig");

const Match = match_tests.Match;
const Session = ops_mod.Session;
const Talk = components.Talk;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const talk_path = "talks/guard.talk.json";
const film_path = "timelines/gate.timeline.json";

/// The match of `story_match_tests.zig` with one guest in it, who has `text` for
/// the conversation.
const Pair = struct {
    project: @import("state_sync_test_project.zig").Created,
    match: Match,
    guest: *Session,

    fn init() !Pair {
        var project = try match_tests.createProject(2, &.{match_tests.directed}, &.{});
        errdefer project.deinit();
        var match = try Match.init(project.root, 2);
        errdefer match.deinit();
        const guest = try match.join(1);
        try match.waitFor(1);
        return .{ .project = project, .match = match, .guest = guest };
    }

    fn deinit(self: *Pair) void {
        self.match.deinit();
        self.project.deinit();
    }

    fn giveTalk(self: *Pair, text: []const u8) !void {
        var diag: story_json.Diag = .{};
        try self.guest.stories.talking.runner.cache.put(talk_path, text, &diag);
    }

    /// Until the host's conversation is at `line`.
    fn untilLine(self: *Pair, line: usize) !void {
        for (0..60 * 20) |_| {
            if (match_tests.talkOf(self.match.host())) |talk| if (talk.current() == line) return;
            self.match.frame();
        }
        return error.NeverSaid;
    }

    fn everybodyGoesOn(self: *Pair) !void {
        try match_tests.tap(self.match.host(), "ui_accept");
        try match_tests.tap(self.guest, "ui_accept");
    }

    /// Whether the guest's screen shows the box, or an answer, of this name.
    fn sees(self: *Pair, name: []const u8) bool {
        const instance = self.guest.screens.find("talk") orelse return false;
        const widget = components.reactions.findByName(&instance.world, name) orelse return false;
        if (instance.world.getComponent(widget, components.Button)) |button| return button.visible;
        return instance.world.getComponent(widget, components.Panel).?.visible;
    }
};

test "a guest whose conversation has fewer lines than the host's shows nothing of the ones it has not, and says so once" {
    var pair = try Pair.init();
    defer pair.deinit();
    try pair.giveTalk(
        \\{ "speakers": [ { "id": "guard", "name": "Guard", "entity": "Guard" } ],
        \\  "lines": [ { "who": "guard", "say": "Who goes there?" } ] }
    );
    try pair.untilLine(0);
    pair.match.frames(30);
    try expect(pair.sees("TalkBox"));
    try pair.everybodyGoesOn();
    try pair.untilLine(1);
    pair.match.frames(60);
    try expectEqual(@as(?usize, null), match_tests.talkOf(pair.guest).?.current());
    try expect(!pair.sees("TalkBox"));
    try expectEqual(@as(usize, 1), pair.guest.stories.talking.runner.warned.count());
    // The host answers, and the match goes on for both.
    try match_tests.tap(pair.match.host(), "ui_accept");
    for (0..60 * 20) |frame| {
        const line = match_tests.lineOf(pair.match.host()).?;
        if (line.state == .done) break;
        const is_last = match_tests.talkOf(pair.match.host()).?.current() == 2;
        if (is_last and frame % 30 == 0) try match_tests.tap(pair.match.host(), "ui_accept");
        pair.match.frame();
    }
    pair.match.frames(60);
    try expectEqual(components.timeline_mod.State.done, match_tests.lineOf(pair.guest).?.state);
}

test "a guest whose question has fewer answers than the host's is offered the ones it has" {
    var pair = try Pair.init();
    defer pair.deinit();
    try pair.giveTalk(
        \\{ "speakers": [ { "id": "guard", "name": "Guard", "entity": "Guard" } ],
        \\  "lines": [
        \\    { "who": "guard", "say": "Who goes there?" },
        \\    { "id": "ask", "who": "guard", "say": "What do you want?", "choices": [
        \\      { "say": "To sleep.", "go": "end" } ] },
        \\    { "id": "no", "who": "guard", "say": "Then sleep.", "go": "end" },
        \\    { "id": "yes", "who": "guard", "say": "Go through." } ] }
    );
    try pair.untilLine(0);
    pair.match.frames(30);
    try pair.everybodyGoesOn();
    try pair.untilLine(1);
    pair.match.frames(60);
    try expect(pair.sees("TalkBox"));
    try expect(pair.sees("TalkChoice1"));
    try expect(!pair.sees("TalkChoice2"));
    try expectEqual(@as(i32, 1), match_tests.talkOf(pair.guest).?.offered);
}

test "a guest whose film is shorter than the host's stands at its end" {
    var pair = try Pair.init();
    defer pair.deinit();
    var diag: story_json.Diag = .{};
    try pair.guest.stories.runner.cache.put(film_path,
        \\{ "length": 2, "keys": [ { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [0, 1, -6] },
        \\                         { "at": 2, "entity": "Gate", "field": "Transform.position", "value": [0, 2, -6], "ease": "linear" } ] }
    , &diag);
    try pair.untilLine(0);
    pair.match.frames(60);
    try expectEqual(@as(f64, 2), match_tests.lineOf(pair.guest).?.time);
    try expectEqual(@as(f64, 2), match_tests.heightOf(pair.guest));
    try expectEqual(@as(usize, 1), pair.guest.stories.runner.warned.count());
}

// ─── A host that says anything at all ────────────────────────────────────────

const strange_numbers = [_]f64{ 0, -0.0, 1e-300, 0.1, 1, 2.5, 3.999999, 4, 4.0001, 7, 7.5, 8, 8.1, 59, 3599, 3600, 3601, 1e6, 1e15, 1e30, 1e300, 1.7976931348623157e308, -1, -1e-9, -1e300 };
const strange_texts = [_][]const u8{
    "",                                 "timelines/gate.timeline.json", "talks/guard.talk.json", "pass", "quests/pass.quest.json", "../../etc/passwd",
    "timelines/none.timeline.json",     "ui_back",                      "ui_accept",             "ffff", "0123456789abcdef",       "99999999",
    "::::",                             "do",                           "\xff\xfe\x80",          "/",    "a/b/c/d/e/f",            "77777777777777777777777777777777",
    "ffffffffffffffffffffffffffffffff", "pass\x00pass",                 "C:\\windows\\x",        "-",    "zz",                     "8",
};

/// A record with anything in it a peer can say (`replication.decode` lets no NaN
/// and no infinity in).
fn strangeRecord(random: std.Random, layout: *const replication.Layout, calm: bool) !replication.Record {
    const values = try allocator.alloc(u64, layout.slots.len);
    errdefer allocator.free(values);
    var texts: std.ArrayList(u8) = .empty;
    errdefer texts.deinit(allocator);
    for (layout.slots, values) |slot, *value| {
        value.* = switch (slot.codec) {
            .presence => if (calm or random.uintLessThan(u8, 40) > 0) 1 else 0,
            .boolean => random.int(u1),
            .bounded => if (slot.bits >= 64) random.int(u64) else random.int(u64) & ((@as(u64, 1) << @intCast(slot.bits)) - 1),
            .float64 => @bitCast(if (random.boolean()) strange_numbers[random.uintLessThan(usize, strange_numbers.len)] else random.float(f64) * 9),
            .float32 => @as(u32, @bitCast(@as(f32, @floatCast(@max(@min(strange_numbers[random.uintLessThan(usize, strange_numbers.len)], 3e38), -3e38))))),
            .integer => switch (random.uintLessThan(u8, 6)) {
                0 => @bitCast(@as(i64, random.int(i32))),
                1 => @bitCast(@as(i64, std.math.minInt(i32))),
                2 => @bitCast(@as(i64, std.math.maxInt(i32))),
                3 => @bitCast(@as(i64, -1)),
                else => random.uintLessThan(u64, 9),
            },
            .enumeration => random.uintLessThan(u64, 7),
            .entity => random.uintLessThan(u64, 12),
            .quaternion => random.int(u32),
            .colour => random.int(u8),
            .fixed => random.uintLessThan(u64, 4000),
            .text => blk: {
                var garbage: [40]u8 = undefined;
                random.bytes(&garbage);
                const text = if (random.uintLessThan(u8, 8) == 0) garbage[0..random.uintLessThan(usize, garbage.len)] else strange_texts[random.uintLessThan(usize, strange_texts.len)];
                try texts.append(allocator, @intCast(text.len));
                try texts.appendSlice(allocator, text);
                break :blk 0;
            },
        };
    }
    return .{ .values = values, .texts = try texts.toOwnedSlice(allocator) };
}

test "whatever a host says of a film, a conversation and quests, a guest's game goes on" {
    var project = try match_tests.createProject(1, &.{match_tests.directed}, &.{});
    defer project.deinit();
    const session = try Match.open(project.root);
    defer session.deinit();
    const bodies = [_][2][]const u8{
        .{ "Film", "{\"Timeline\":{\"file\":\"timelines/gate.timeline.json\",\"state\":\"playing\"},\"Talk\":{}}" },
        .{ "Words", "{\"Talk\":{\"file\":\"talks/guard.talk.json\",\"state\":\"on\"}}" },
        .{ "Book", "{\"Quests\":{\"quests\":[{\"name\":\"pass\",\"state\":\"on\"}]}}" },
    };
    var cache = replication.LayoutCache.init(allocator);
    defer cache.deinit();
    var entities: [bodies.len]world_mod.Entity = undefined;
    var layouts: [bodies.len]*const replication.Layout = undefined;
    for (bodies, &entities, &layouts) |body, *entity, *layout| {
        entity.* = try session.ops().spawn(.{ .name = body[0], .components_json = body[1] });
        try story_share.mark(&session.world, entity.*, story_share.kindsOf(&session.world, entity.*));
        layout.* = try cache.get(&session.registry, session.world.getComponent(entity.*, components.Replicated).?);
    }
    var source = std.Random.DefaultPrng.init(1);
    const random = source.random();
    for (0..300) |round| {
        for (entities, layouts) |entity, layout| {
            try expect(session.world.isAlive(entity));
            const calm = round % 3 != 0;
            var older = try strangeRecord(random, layout, calm);
            defer older.deinit(allocator);
            var newer = try strangeRecord(random, layout, calm);
            defer newer.deinit(allocator);
            const both = random.boolean();
            try replication.apply(&session.world, layout, entity, &older, .{ .toward = if (both) &newer else null, .blend = random.float(f32) });
            story_share.runClocks(&session.world, layout, entity, &older, if (both) &newer else null, random.float(f64) * 60);
        }
        // A few steps, as a guest takes them between two snapshots.
        for (0..1 + random.uintLessThan(usize, 3)) |_| {
            session.net_guest = true;
            defer session.net_guest = false;
            session.ops().step(1) catch {};
        }
        for (session.world.entitiesWith(Talk)) |entity| {
            const talk = session.world.getComponent(entity, Talk).?;
            const script = session.stories.talking.runner.cache.get(talk.getFile()) orelse continue;
            const line = talk.current() orelse continue;
            try expect(line < script.file.lines.len);
            for (script.file.lines[line].choices.len..talk_mod.max_choices) |choice| try expect(!talk.isOffered(choice));
        }
    }
}
