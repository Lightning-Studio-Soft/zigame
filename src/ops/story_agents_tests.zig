//! **Agents in a film, in a conversation and in a quest** (docs/STORY.md,
//! docs/NAVIGATION.md): who has them meanwhile, and that they go on afterwards.
const std = @import("std");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const state_snapshot = @import("../net/state_snapshot.zig");
const procgen_ops = @import("procgen_ops.zig");
const support = @import("nav_test_support.zig");
const Session = @import("ops.zig").Session;
const timeline_control = @import("../story/timeline_control.zig");
const variables = @import("../components/variables.zig");

const Fixture = support.Fixture;
const Level = support.Level;
const Transform = components.Transform;
const testing = std.testing;
const allocator = std.testing.allocator;

/// How often somebody arrived, and was called stuck, is counted in two variables.
fn counted(comptime came: []const u8) []const u8 {
    return ",\"reactions\":[{\"on\":\"arrived\",\"do\":\"add_to_variable\",\"target\":\"" ++ came ++ "\",\"value\":\"1\"}," ++
        "{\"on\":\"custom\",\"event\":\"stuck\",\"do\":\"add_to_variable\",\"target\":\"lost\",\"value\":\"1\"}]";
}

/// A yard with a wall in it. A guard goes to and fro on one side of it, with a body, and
/// a ghost beside them without one. `game` is what else the entity called Game has.
fn yard(game: []const u8) !Level {
    var level: Level = .{};
    try level.block(.{ -12, -1, -12 }, .{ 12, 0, 12 });
    try level.block(.{ -6, 0, 1 }, .{ 6, 2, 1.4 });
    const writer = try level.begin("Game", .{ 0, 0, 0 });
    try writer.print(",\"Variables\":{{\"vars\":[{{\"name\":\"guard\",\"number\":0}},{{\"name\":\"ghost\",\"number\":0}},{{\"name\":\"lost\",\"number\":0}}]}}{s}", .{game});
    try level.person("Guard", .{ -6, 0, -4 }, "\"points\":[{\"position\":[6,0,-4]},{\"position\":[-6,0,-4]}]" ++ comptime counted("guard"));
    const ghost = try level.begin("Ghost", .{ -6, 0, -7 });
    try ghost.writeAll(",\"NavAgent\":{\"points\":[{\"position\":[6,0,-7]},{\"position\":[-6,0,-7]}]" ++ comptime counted("ghost"));
    try ghost.writeAll("}");
    return level;
}

fn step(fixture: *Fixture, count: usize) void {
    for (0..count) |_| fixture.session.tick(1.0 / 60.0);
}

fn times(fixture: *Fixture, name: []const u8) f64 {
    return variables.getNumber(&fixture.session.world, name).?;
}

/// Both get to where they were going, and nobody was ever called stuck.
fn expectOnTheirWay(fixture: *Fixture) !void {
    errdefer fixture.tell();
    var ticks: usize = 0;
    while (times(fixture, "guard") == 0 or times(fixture, "ghost") == 0) : (ticks += 1) {
        if (ticks == 20 * 60) return error.NeverArrived;
        step(fixture, 1);
    }
    try testing.expectEqual(0, times(fixture, "lost"));
}

fn standing(fixture: *Fixture, name: []const u8) Transform {
    return fixture.session.world.getComponent(fixture.named(name), Transform).?.*;
}

test "story agents: whom a film holds stands as the film has it, is not called stuck, and finds the way back after it" {
    var level = try yard(",\"Timeline\":{\"file\":\"timelines/hold.timeline.json\"}");
    try level.person("Passer", .{ -10, 0, 10 }, "\"points\":[{\"position\":[10,0,10]},{\"position\":[-10,0,10]}]");
    var fixture = try level.play(1);
    defer fixture.deinit();
    const session = fixture.session;
    // Behind the wall, for longer than it takes to be called stuck.
    try session.project.writeFile("timelines/hold.timeline.json",
        \\{ "length": 8, "keys": [
        \\  { "at": 0, "entity": "Guard", "field": "Transform.position", "value": [0, 0.95, 6] },
        \\  { "at": 0, "entity": "Ghost", "field": "Transform.position", "value": [3, 0, 6] } ] }
    );
    step(&fixture, 60);
    try testing.expect(fixture.at("Guard")[0] > -5.5 and fixture.at("Ghost")[0] > -5.5);
    session.world.getComponentMut(fixture.named("Game"), components.Timeline).?.state = .playing;
    step(&fixture, 1);
    const names = [_][]const u8{ "Guard", "Ghost" };
    const looks = [_]math.Vec{ standing(&fixture, "Guard").rotation, standing(&fixture, "Ghost").rotation };
    const places = [_][3]f32{ .{ 0, 0.95, 6 }, .{ 3, 0, 6 } };
    for (0..7 * 60) |tick| {
        step(&fixture, 1);
        for (names, looks, places) |name, look, place| {
            const turned = standing(&fixture, name).rotation;
            const at = fixture.at(name);
            errdefer std.debug.print("tick {d}: {s} at {any}, turned {any}\n", .{ tick, name, at, turned });
            for (place, at) |wanted, lane| try testing.expectApproxEqAbs(wanted, lane, 1e-3);
            try testing.expectEqual(look, turned);
        }
    }
    try testing.expectEqual(0, times(&fixture, "lost"));
    // The others go round whoever has a body, as round anybody.
    for (session.nav.agents.others.marks.items) |mark| {
        if (mark.entity == fixture.named("Guard")) break;
    } else return error.WalkedThrough;
    step(&fixture, 2 * 60);
    try testing.expectEqual(components.timeline_mod.State.done, session.world.getComponent(fixture.named("Game"), components.Timeline).?.state);
    try expectOnTheirWay(&fixture);
}

test "story agents: whoever speaks stands until it is over and goes on; said in passing, they walk on" {
    const files = [_][]const u8{
        \\{ "speakers": [ { "id": "guard", "entity": "Guard" }, { "id": "ghost", "entity": "Ghost" } ],
        \\  "lines": [ { "who": "guard", "say": "Who is there?", "choices": [ { "say": "Me." }, { "say": "Nobody." } ] } ] }
        ,
        \\{ "aside": true, "speakers": [ { "id": "guard", "entity": "Guard" }, { "id": "ghost", "entity": "Ghost" } ],
        \\  "lines": [ { "who": "guard", "say": "What a night.", "for": 20 } ] }
    };
    for (files, [_]bool{ true, false }) |file, stands| {
        var level = try yard(",\"Talk\":{\"file\":\"talks/night.talk.json\"}");
        var fixture = try level.play(1);
        defer fixture.deinit();
        const session = fixture.session;
        try session.project.writeFile("talks/night.talk.json", file);
        step(&fixture, 60);
        const game = fixture.named("Game");
        session.world.getComponentMut(game, components.Talk).?.state = .on;
        // Half a second to come to a stand.
        step(&fixture, 30);
        const before = [_][3]f32{ fixture.at("Guard"), fixture.at("Ghost") };
        step(&fixture, 60);
        try testing.expectEqual(components.talk_mod.State.on, session.world.getComponent(game, components.Talk).?.state);
        for (before, [_][]const u8{ "Guard", "Ghost" }) |place, name| {
            const went = @abs(fixture.at(name)[0] - place[0]);
            errdefer std.debug.print("{s} went {d:.3} m while they spoke\n", .{ name, went });
            try testing.expect(if (stands) went < 0.02 else went > 1);
        }
        if (stands) {
            const report = try session.ops().navReport(allocator, .{});
            defer report.deinit();
            for (report.agents) |*agent| {
                try testing.expectEqualStrings("it speaks in a conversation", agent.why);
                try testing.expect(!agent.trouble);
            }
            // For as long as a player thinks about it.
            step(&fixture, 6 * 60);
            session.world.getComponentMut(game, components.Talk).?.state = .off;
        }
        try expectOnTheirWay(&fixture);
    }
}

test "story agents: a step of a quest counts how often one of them arrived, and nobody else" {
    var level = try yard(",\"Quests\":{\"quests\":[{\"name\":\"round\",\"state\":\"on\"}]}");
    // Is there long before the guard, again and again.
    try level.person("Dog", .{ -10, 0, 8 }, "\"points\":[{\"position\":[-9,0,8]},{\"position\":[-10,0,8]}]");
    var fixture = try level.open(1);
    defer fixture.deinit();
    const session = fixture.session;
    try session.project.writeFile("quests/round.quest.json",
        \\{ "title": "The round", "steps": [ { "id": "round", "text": "Watch the guard", "on": "arrived Guard", "times": 2 } ] }
    );
    try session.ops().setPlayState(.playing);
    var ticks: usize = 0;
    while (components.quests_mod.table(&session.world).?.quests[0].state != .done) : (ticks += 1) {
        errdefer fixture.tell();
        if (ticks == 30 * 60) return error.NeverDone;
        step(&fixture, 1);
    }
    try testing.expectEqual(2, times(&fixture, "guard"));
}

/// A yard and a guard in it, who counts what they tell (`came`, `lost`, `links`) and
/// starts a film each time they tell `starts`. The film turns them to somebody, and may
/// put them elsewhere.
const Watch = struct {
    fixture: Fixture,
    /// How often the film began.
    films: usize = 0,
    on: bool = false,

    const Kind = struct {
        /// Fields of the guard's `NavAgent`.
        told: []const u8 = "\"points\":[{\"position\":[2,0,-4]}]",
        /// The row's `on`, and its `event`.
        starts: []const u8 = "\"on\":\"arrived\"",
        body: bool = true,
        /// The place its film puts them, when it does.
        puts: ?[3]f32 = null,
        /// What each of the three has besides: `,"Persist":{}`.
        more: []const u8 = "",
        from: [3]f32 = .{ -6, 0, -4 },
    };

    fn open(kind: Kind, level: *Level) !Watch {
        const writer = try level.begin("Game", .{ 0, 0, 0 });
        try writer.print(",\"Variables\":{{\"vars\":[{{\"name\":\"came\",\"number\":0}},{{\"name\":\"lost\",\"number\":0}},{{\"name\":\"links\",\"number\":0}}]}}{s}", .{kind.more});
        const reel = try level.begin("Film", .{ 0, 0, 0 });
        try reel.print(",\"Timeline\":{{\"file\":\"timelines/turn.timeline.json\"}}{s}", .{kind.more});
        const guard = try level.begin("Guard", .{ kind.from[0], kind.from[1] + feet(kind), kind.from[2] });
        if (kind.body) try guard.writeAll(",\"CharacterBody\":{}");
        try guard.print("{s},\"NavAgent\":{{{s},\"reactions\":[" ++
            "{{\"on\":\"arrived\",\"do\":\"add_to_variable\",\"target\":\"came\",\"value\":\"1\"}}," ++
            "{{\"on\":\"custom\",\"event\":\"stuck\",\"do\":\"add_to_variable\",\"target\":\"lost\",\"value\":\"1\"}}," ++
            "{{\"on\":\"custom\",\"event\":\"link\",\"do\":\"add_to_variable\",\"target\":\"links\",\"value\":\"1\"}}," ++
            "{{{s},\"do\":\"play_timeline\",\"target\":\"Film\"}}]}}", .{ kind.more, kind.told, kind.starts });
        var fixture = try level.open(1);
        errdefer fixture.deinit();
        var place: [160]u8 = undefined;
        const puts = if (kind.puts) |at| try std.fmt.bufPrint(&place, ", {{ \"at\": 0, \"entity\": \"Guard\", \"field\": \"Transform.position\", \"value\": [{d}, {d}, {d}] }}", .{ at[0], at[1] + feet(kind), at[2] }) else "";
        const file = try std.fmt.allocPrint(allocator, "{{ \"length\": 1, \"keys\": [ {{ \"at\": 0, \"entity\": \"Guard\", \"field\": \"Transform.rotation\", \"value\": [0, 90, 0] }}{s} ] }}", .{puts});
        defer allocator.free(file);
        try fixture.session.project.writeFile("timelines/turn.timeline.json", file);
        try fixture.session.ops().setPlayState(.playing);
        return .{ .fixture = fixture };
    }

    fn feet(kind: Kind) f32 {
        return if (kind.body) 0.95 else 0;
    }

    fn film(self: *Watch) *components.Timeline {
        return self.fixture.session.world.getComponentMut(self.fixture.named("Film"), components.Timeline).?;
    }

    fn tick(self: *Watch, count: usize) void {
        for (0..count) |_| {
            step(&self.fixture, 1);
            const now = self.film().state == .playing;
            self.films += @intFromBool(now and !self.on);
            self.on = now;
        }
    }

    /// Until the film plays, and then for `more` ticks.
    fn untilFilm(self: *Watch, more: usize) !void {
        for (0..20 * 60) |_| {
            self.tick(1);
            if (self.on) return self.tick(more);
        }
        self.fixture.tell();
        return error.NoFilm;
    }

    fn expectTold(self: *Watch, name: []const u8, count: usize, films: usize) !void {
        errdefer {
            std.debug.print("{s} {d} times, and the film began {d} times\n", .{ name, times(&self.fixture, name), self.films });
            self.fixture.tell();
        }
        try testing.expectEqual(@as(f64, @floatFromInt(count)), times(&self.fixture, name));
        try testing.expectEqual(films, self.films);
    }
};

const never = "\"on\":\"custom\",\"event\":\"never\"";

fn openYard(level: *Level) !void {
    try level.block(.{ -12, -1, -12 }, .{ 12, 0, 12 });
}

test "story agents: who got there or can't get on says so once, also when a film of their own has them afterwards" {
    const stuck = "\"on\":\"custom\",\"event\":\"stuck\"";
    const kinds = [_]struct { kind: Watch.Kind, tells: []const u8, count: usize }{
        .{ .kind = .{}, .tells = "came", .count = 1 },
        .{ .kind = .{ .body = false }, .tells = "came", .count = 1 },
        // At both points of a round that is walked once, and with a stand at each.
        .{ .kind = .{ .told = "\"loop\":\"once\",\"points\":[{\"position\":[-2,0,-4]},{\"position\":[2,0,-4]}]" }, .tells = "came", .count = 2 },
        .{ .kind = .{ .told = "\"loop\":\"once\",\"wait\":1.5,\"points\":[{\"position\":[-2,0,-4]},{\"position\":[2,0,-4]}]" }, .tells = "came", .count = 2 },
        // Up on a block no way leads to.
        .{ .kind = .{ .told = "\"points\":[{\"position\":[8,3,8]}]", .starts = stuck }, .tells = "lost", .count = 1 },
    };
    for (kinds) |own| {
        var level: Level = .{};
        try openYard(&level);
        try level.block(.{ 5, 0, 5 }, .{ 11, 3, 11 });
        var watch: Watch = try .open(own.kind, &level);
        defer watch.fixture.deinit();
        errdefer std.debug.print("told {s}\n", .{own.kind.told});
        watch.tick(20 * 60);
        try watch.expectTold(own.tells, own.count, own.count);
    }
}

test "story agents: a film that has somebody on a ladder, in a jump or at a door leaves them to go on there, and `link` is told once" {
    const link = "\"on\":\"custom\",\"event\":\"link\"";
    for ([_]enum { ladder, jump, door }{ .ladder, .jump, .door }) |what| for ([_]bool{ true, false }) |body| {
        var level: Level = .{};
        try level.block(.{ -12, -1, -8 }, .{ 12, 0, 8 });
        var kind: Watch.Kind = .{ .starts = link, .body = body, .from = .{ -6, 0, 0 } };
        switch (what) {
            .ladder => {
                try level.block(.{ 2, 0, -5 }, .{ 10, 4, 5 });
                try level.box("Ladder", .{ 1.8, 0, -0.3 }, .{ 2, 4, 0.3 }, "static", ",\"NavLink\":{\"kind\":\"ladder\",\"start\":[-0.7,-2,0],\"end\":[0.8,2,0]}");
                kind.told = "\"points\":[{\"position\":[6,4,0]}]";
            },
            .jump => {
                try level.block(.{ -6, 0, -3 }, .{ -1, 3, 3 });
                try level.block(.{ 1, 0, -3 }, .{ 5, 3, 3 });
                kind.from = .{ -4, 3, 0 };
                kind.told = "\"points\":[{\"position\":[3,3,0]}],\"jump_far\":2.4,\"jump_up\":1.2,\"drop\":3.5";
            },
            .door => {
                try level.block(.{ -0.1, 0, -8 }, .{ 0.1, 3, -0.6 });
                try level.block(.{ -0.1, 0, 0.6 }, .{ 0.1, 3, 8 });
                try level.box("Leaf", .{ -0.05, 0, -0.6 }, .{ 0.05, 2.2, 0.6 }, "kinematic", ",\"Door\":{}");
                kind.told = "\"points\":[{\"position\":[6,0,0]}]";
            },
        }
        var watch: Watch = try .open(kind, &level);
        defer watch.fixture.deinit();
        errdefer std.debug.print("at the {t}, {s}\n", .{ what, if (body) "with a body" else "without one" });
        watch.tick(20 * 60);
        try watch.expectTold("links", 1, 1);
        try testing.expectEqual(1, times(&watch.fixture, "came"));
        try testing.expectEqual(0, times(&watch.fixture, "lost"));
    };
}

test "story agents: a film that is skipped leaves who had arrived where they had arrived" {
    // The rest played unseen, and a jump to the end.
    for ([_]@FieldType(components.Timeline, "skip"){ .run, .jump }) |way| {
        var level: Level = .{};
        try openYard(&level);
        var watch: Watch = try .open(.{}, &level);
        defer watch.fixture.deinit();
        watch.film().skip = way;
        try watch.untilFilm(20);
        timeline_control.skip(&watch.fixture.session.world, watch.fixture.named("Film"));
        // As a host does, which plays as much of the rest as fits in a frame.
        for (0..120) |_| {
            if (watch.film().state == .done) break;
            _ = watch.fixture.session.advance(1.0 / 60.0);
        } else return error.NeverOver;
        watch.on = false;
        watch.tick(10 * 60);
        try watch.expectTold("came", 1, 1);
    }
}

test "story agents: whom a film puts elsewhere walks back, and has arrived anew only from farther off than a push" {
    // The second goal is in a wall, a little more than a metre from the ground beside it.
    for ([_][]const u8{ "\"points\":[{\"position\":[2,0,-4]}]", "\"points\":[{\"position\":[5.6,0,-4]}]" }, [_]f32{ 2, 4.2 }) |told, stands| {
        for ([_]f32{ 0.5, 6 }, [_]usize{ 1, 2 }) |away, count| {
            var level: Level = .{};
            try openYard(&level);
            try level.block(.{ 5, 0, -8 }, .{ 9, 3, 0 });
            var watch: Watch = try .open(.{ .told = told, .starts = never, .puts = .{ stands - away, 0, -4 } }, &level);
            defer watch.fixture.deinit();
            errdefer std.debug.print("{s}, put {d} m away\n", .{ told, away });
            watch.tick(6 * 60);
            try watch.expectTold("came", 1, 0);
            const before = watch.fixture.at("Guard");
            timeline_control.play(&watch.fixture.session.world, watch.fixture.named("Film"), .{});
            watch.tick(30);
            try testing.expectApproxEqAbs(stands - away, watch.fixture.at("Guard")[0], 1e-3);
            watch.tick(10 * 60);
            try watch.expectTold("came", count, 1);
            try testing.expectApproxEqAbs(before[0], watch.fixture.at("Guard")[0], 0.4);
        }
    }
}

test "story agents: a rollback into a film, or to before it, knows what the agent in it had told" {
    var level: Level = .{};
    try openYard(&level);
    var watch: Watch = try .open(.{}, &level);
    defer watch.fixture.deinit();
    const session = watch.fixture.session;
    // From its first tick, as in a match.
    try state_snapshot.begin(session);
    defer {
        state_snapshot.end(session);
        session.nav.reset();
    }
    while (watch.fixture.at("Guard")[0] < 1) watch.tick(1);
    const before = try state_snapshot.StateSnapshot.capture(allocator, session);
    defer before.destroy(session);
    try watch.untilFilm(20);
    const within = try state_snapshot.StateSnapshot.capture(allocator, session);
    defer within.destroy(session);
    watch.tick(200);
    const after = session.stateDigest();
    const agents = session.nav.digest();
    try watch.expectTold("came", 1, 1);
    try within.restore(session);
    watch.on = true;
    // Whom the film has counts as well: two machines that differ in them differ.
    const held = &session.nav.agents.walkers.items[0];
    try testing.expect(held.held and held.told_arrived);
    const same = session.nav.digest();
    held.told_arrived = false;
    try testing.expect(!std.meta.eql(same, session.nav.digest()));
    held.told_arrived = true;
    watch.tick(200);
    try testing.expectEqual(after, session.stateDigest());
    try testing.expectEqual(agents, session.nav.digest());
    try before.restore(session);
    watch.on = false;
    try testing.expectEqual(0, times(&watch.fixture, "came"));
    watch.tick(10 * 60);
    try watch.expectTold("came", 1, 2);
}

test "story agents: a game saved in the middle of a film, and after it, does not have the agent arrive again" {
    // In the save, and left where they are by it.
    for ([_][]const u8{ ",\"Persist\":{}", "" }) |more| {
        var level: Level = .{};
        try openYard(&level);
        var watch: Watch = try .open(.{ .more = more }, &level);
        defer watch.fixture.deinit();
        const session = watch.fixture.session;
        errdefer std.debug.print("with \"{s}\"\n", .{more});
        try watch.untilFilm(20);
        try session.ops().saveGame(.{ .slot = "within" });
        watch.tick(120);
        try session.ops().saveGame(.{ .slot = "after" });
        if (more.len == 0) for ([_][]const u8{ "within", "after" }) |slot| {
            // Whom no save holds is where they were when it was saved.
            try session.ops().loadGame(slot);
            watch.tick(5 * 60);
            try watch.expectTold("came", 1, 1);
        };
        // Elsewhere by now, and on the way there again.
        session.world.getComponentMut(watch.fixture.named("Guard"), components.NavAgent).?.goTo(.{ -8, 0, 8 });
        watch.tick(120);
        for ([_][]const u8{ "within", "after" }) |slot| {
            errdefer std.debug.print("after the load of \"{s}\"\n", .{slot});
            const films = watch.films;
            if (more.len == 0) {
                // Or stays where they were sent since: in that game they only arrive there now.
                watch.tick(10 * 60);
                try session.ops().loadGame(slot);
                try testing.expectEqual(1, times(&watch.fixture, "came"));
                watch.tick(10 * 60);
                try testing.expectEqual(2, times(&watch.fixture, "came"));
                try testing.expectApproxEqAbs(@as(f32, -8), watch.fixture.at("Guard")[0], 0.4);
                continue;
            }
            try session.ops().loadGame(slot);
            // A film that the save holds goes on from its middle.
            watch.on = watch.film().state == .playing;
            try testing.expectEqual(slot[0] == 'w', watch.on);
            watch.tick(10 * 60);
            try testing.expectEqual(1, times(&watch.fixture, "came"));
            try testing.expectEqual(films, watch.films);
            try testing.expectApproxEqAbs(@as(f32, 2), watch.fixture.at("Guard")[0], 0.4);
        }
    }
}

test "story agents: who had arrived beside a wall does not arrive again while the ground of a loaded game is still being built" {
    var level: Level = .{};
    try openYard(&level);
    try level.block(.{ 5, 0, -8 }, .{ 9, 3, 0 });
    // More than a metre into the wall: as near as the ground beside it lets them.
    var watch: Watch = try .open(.{ .told = "\"points\":[{\"position\":[6,0,-4]}]", .starts = never, .more = ",\"Persist\":{}" }, &level);
    defer watch.fixture.deinit();
    const session = watch.fixture.session;
    watch.tick(6 * 60);
    try watch.expectTold("came", 1, 0);
    try testing.expect(6 - watch.fixture.at("Guard")[0] > 1.35);
    try session.ops().saveGame(.{ .slot = "there" });
    // As in a big level, where the ground under them waits its turn.
    session.nav.pace = .{ .at_first = 0, .a_tick = 1, .rounds = 1 };
    try session.ops().loadGame("there");
    watch.tick(10 * 60);
    try watch.expectTold("came", 1, 0);
    try testing.expectEqual(.arrived, watch.fixture.walker("Guard").state);
}

test "story agents: a patrol to and fro that is saved on its way back goes on back, after the rest of its stand" {
    var level: Level = .{};
    try openYard(&level);
    const told = "\"loop\":\"ping_pong\",\"wait\":2,\"points\":[{\"position\":[-6,0,-4]},{\"position\":[-2,0,-4]},{\"position\":[2,0,-4]}]";
    var watch: Watch = try .open(.{ .told = told, .starts = never, .more = ",\"Persist\":{}" }, &level);
    defer watch.fixture.deinit();
    const session = watch.fixture.session;
    // There, on to the end, and back in the middle.
    for (0..60 * 60) |_| {
        if (times(&watch.fixture, "came") == 4) break;
        watch.tick(1);
    } else return error.NeverBack;
    watch.tick(60);
    try session.ops().saveGame(.{ .slot = "back" });
    watch.tick(5 * 60);
    try session.ops().loadGame("back");
    watch.tick(30);
    try testing.expectEqual(4, times(&watch.fixture, "came"));
    try testing.expectApproxEqAbs(@as(f32, -2), watch.fixture.at("Guard")[0], 0.4);
    watch.tick(3 * 60);
    try testing.expectApproxEqAbs(@as(f32, -6), watch.fixture.at("Guard")[0], 0.4);
    try testing.expectEqual(5, times(&watch.fixture, "came"));
}

/// A guard whose arriving a quest waits for, in a yard with a block nobody gets up on.
const Gate = struct {
    fixture: Fixture,

    const there = "\"points\":[{\"position\":[2,0,-4]}]";
    const kept = ",\"Persist\":{}";

    /// `more` is what the guard has besides, `from` where the scene has them.
    fn open(told: []const u8, more: []const u8, from: f32) !Gate {
        var level: Level = .{};
        try openYard(&level);
        try level.block(.{ 5, 0, 5 }, .{ 11, 3, 11 });
        const game = try level.begin("Game", .{ 0, 0, 0 });
        try game.writeAll(",\"Variables\":{\"vars\":[{\"name\":\"came\",\"number\":0},{\"name\":\"lost\",\"number\":0}]},\"Quests\":{\"quests\":[{\"name\":\"gate\",\"state\":\"on\"}]}");
        const guard = try level.begin("Guard", .{ from, 0.95, -4 });
        try guard.print(",\"CharacterBody\":{{}},\"NavAgent\":{{{s}{s}}}{s}", .{ told, comptime counted("came"), more });
        var fixture = try level.open(1);
        errdefer fixture.deinit();
        try fixture.session.project.writeFile("quests/gate.quest.json",
            \\{ "title": "The gate", "steps": [ { "id": "wait", "text": "Wait for the guard", "on": "arrived Guard" } ] }
        );
        try fixture.session.ops().setPlayState(.playing);
        return .{ .fixture = fixture };
    }

    fn isDone(self: *Gate) bool {
        return components.quests_mod.table(&self.fixture.session.world).?.quests[0].state == .done;
    }

    fn save(self: *Gate, slot: []const u8) !void {
        try self.fixture.session.ops().saveGame(.{ .slot = slot });
    }

    fn agent(self: *Gate) *components.NavAgent {
        return self.fixture.session.world.getComponentMut(self.fixture.named("Guard"), components.NavAgent).?;
    }

    const Where = enum {
        /// In the game that goes on.
        here,
        /// In a program started anew, which plays the scene the save is from.
        anew,
        /// In one that has its title screen open: another scene, with somebody of the
        /// guard's id who had arrived there.
        from_title,
    };

    fn load(self: *Gate, slot: []const u8, where: Where) !void {
        if (where != .here) {
            const session = try Session.open(allocator, testing.io, self.fixture.root);
            self.fixture.session.deinit();
            self.fixture.session = session;
            session.crowds.threads = 1;
            if (where == .from_title) {
                var title: Level = .{};
                try openYard(&title);
                try title.block(.{ 5, 0, 5 }, .{ 11, 3, 11 });
                try title.person("Game", .{ 0, 0, 0 }, "");
                try title.person("Guard", .{ 2, 0, -4 }, there);
                try title.text.writer.writeAll("}}\n]}\n");
                defer title.text.deinit();
                try session.project.writeFile("scenes/title.json", title.text.written());
                try session.ops().loadScene("scenes/title.json");
            } else try session.loadDefaultScene();
            try session.ops().setPlayState(.playing);
            // Long enough to arrive on the title screen, and not to go anywhere in the scene.
            step(&self.fixture, if (where == .from_title) 60 else 5);
        }
        try self.fixture.session.ops().loadGame(slot);
    }

    fn untilCame(self: *Gate, count: f64) !void {
        for (0..60 * 60) |_| {
            if (times(&self.fixture, "came") == count) return;
            step(&self.fixture, 1);
        }
        self.fixture.tell();
        return error.NeverCame;
    }

    /// `seconds` later the guard has come and been stuck so often.
    fn expectTold(self: *Gate, seconds: usize, came: usize, lost: usize) !void {
        step(&self.fixture, seconds * 60);
        errdefer {
            std.debug.print("came {d} times, was stuck {d} times\n", .{ times(&self.fixture, "came"), times(&self.fixture, "lost") });
            self.fixture.tell();
        }
        try testing.expectEqual(@as(f64, @floatFromInt(came)), times(&self.fixture, "came"));
        try testing.expectEqual(@as(f64, @floatFromInt(lost)), times(&self.fixture, "lost"));
    }
};

test "story agents: a quest that waits for a guard no save knows is done again after an older save was loaded" {
    // The guard, in no save and in every one, with the game going on or started anew.
    for ([_][]const u8{ "", Gate.kept }) |more| for (std.enums.values(Gate.Where)) |where| {
        errdefer std.debug.print("\"{s}\", {t}\n", .{ more, where });
        var gate: Gate = try .open(Gate.there, more, -6);
        defer gate.fixture.deinit();
        step(&gate.fixture, 30);
        try gate.save("early");
        try gate.expectTold(10, 1, 0);
        try testing.expect(gate.isDone());
        try gate.save("late");
        try gate.load("early", where);
        try testing.expect(!gate.isDone());
        try gate.expectTold(10, 1, 0);
        try testing.expect(gate.isDone());
        // Where they had come when it was saved they do not come again. Whom the scene
        // has at the beginning of their way once more, they come.
        try gate.load("late", where);
        try testing.expect(gate.isDone());
        try gate.expectTold(10, if (where != .here and more.len == 0) 2 else 1, 0);
        // Nor who stands there from the beginning.
        var post: Gate = try .open(Gate.there, more, 2);
        defer post.fixture.deinit();
        try post.expectTold(5, 1, 0);
        try post.save("late");
        try post.load("late", where);
        try post.expectTold(5, 1, 0);
    };
}

test "story agents: sent elsewhere since the save, a guard no save knows has not arrived there yet for the quests that went back" {
    var gate: Gate = try .open(Gate.there, "", -6);
    defer gate.fixture.deinit();
    try gate.expectTold(10, 1, 0);
    try gate.save("first");
    gate.agent().goTo(.{ -8, 0, 8 });
    try gate.expectTold(10, 2, 0);
    // At the other place they come once more, on the way there or back once as well.
    try gate.load("first", .here);
    try gate.expectTold(0, 1, 0);
    try gate.expectTold(10, 2, 0);
    gate.agent().goTo(.{ 2, 0, -4 });
    step(&gate.fixture, 60);
    try gate.load("first", .here);
    try gate.expectTold(10, 2, 0);
    // Back where they were, and nothing is new.
    try gate.load("first", .here);
    try gate.expectTold(10, 1, 0);
}

test "story agents: who was stuck in a saved game is not called stuck again, and is when the save is from before" {
    const up = "\"points\":[{\"position\":[8,3,8]}]";
    for ([_][]const u8{ "", Gate.kept }) |more| for (std.enums.values(Gate.Where)) |where| {
        errdefer std.debug.print("\"{s}\", {t}\n", .{ more, where });
        var gate: Gate = try .open(up, more, -6);
        defer gate.fixture.deinit();
        step(&gate.fixture, 30);
        try gate.save("early");
        try gate.expectTold(15, 0, 1);
        try gate.save("late");
        try gate.load("early", where);
        try gate.expectTold(15, 0, 1);
        try gate.load("late", where);
        try gate.expectTold(15, 0, if (where != .here and more.len == 0) 2 else 1);
    };
}

test "story agents: a round that is walked once is walked again in a game started anew by a guard no save knows, and not in the one that goes on" {
    const once = "\"loop\":\"once\",\"wait\":0.5,\"points\":[{\"position\":[-4,0,-4]},{\"position\":[-1,0,-4]},{\"position\":[2,0,-4]}]";
    const Case = struct { more: []const u8, where: Gate.Where, came: usize };
    for ([_]Case{
        .{ .more = "", .where = .here, .came = 3 },
        .{ .more = "", .where = .anew, .came = 6 },
        .{ .more = "", .where = .from_title, .came = 6 },
        .{ .more = Gate.kept, .where = .here, .came = 3 },
        .{ .more = Gate.kept, .where = .anew, .came = 3 },
        .{ .more = Gate.kept, .where = .from_title, .came = 3 },
    }) |case| {
        errdefer std.debug.print("\"{s}\", {t}\n", .{ case.more, case.where });
        var gate: Gate = try .open(once, case.more, -6);
        defer gate.fixture.deinit();
        try gate.expectTold(15, 3, 0);
        try gate.save("over");
        try gate.load("over", case.where);
        try gate.expectTold(15, case.came, 0);
        try testing.expectApproxEqAbs(@as(f32, 2), gate.fixture.at("Guard")[0], 0.4);
    }
}

test "story agents: a load that moves the origin back finds a guard no save knows where they stood" {
    var gate: Gate = try .open(Gate.there, "", -6);
    defer gate.fixture.deinit();
    const session = gate.fixture.session;
    try session.world.setComponent(gate.fixture.named("Game"), components.FloatingOrigin, .{ .cell = 16 });
    try gate.expectTold(10, 1, 0);
    try gate.save("there");
    procgen_ops.moveOriginTo(session, .{ .cells = .{ 2, 0, 0 }, .cell = 16 });
    try gate.expectTold(5, 1, 0);
    try testing.expectApproxEqAbs(@as(f32, 2 - 32), gate.fixture.at("Guard")[0], 0.4);
    try gate.load("there", .here);
    try gate.expectTold(5, 1, 0);
    try testing.expectApproxEqAbs(@as(f32, 2), gate.fixture.at("Guard")[0], 0.4);
}

test "story agents: a guard no save knows goes on round the way they were going when an older save is loaded" {
    const told = "\"loop\":\"ping_pong\",\"wait\":1,\"points\":[{\"position\":[-6,0,-4]},{\"position\":[-2,0,-4]},{\"position\":[2,0,-4]}]";
    var gate: Gate = try .open(told, "", -6);
    defer gate.fixture.deinit();
    // On their way out, and then on their way back.
    try gate.untilCame(2);
    try gate.save("out");
    try gate.untilCame(3);
    step(&gate.fixture, 90);
    try gate.load("out", .here);
    try gate.expectTold(0, 2, 0);
    try gate.untilCame(4);
    try testing.expectApproxEqAbs(@as(f32, -6), gate.fixture.at("Guard")[0], 0.4);
}
