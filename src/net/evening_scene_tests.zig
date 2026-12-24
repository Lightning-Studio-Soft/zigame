//! **The evening before** (docs/STORY.md → "One to take apart"): what the example
//! `afterimage` has in `scenes/gate.json`. A film with cameras of its own, two people
//! who talk, a question, a gate with its sound and its dust; then the player walks
//! through it. Here it is watched, skipped, shared with guests who come late, and
//! played in lockstep and with rollback: every time the same evening.
const std = @import("std");
const api = @import("../ops/api.zig");
const components = @import("../components/mod.zig");
const digest_mod = @import("../harness/digest.zig");
const Live = @import("live.zig").Live;
const match_tests = @import("story_match_tests.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const serialization = @import("../scene/serialization.zig");
const sim_harness = @import("sim_harness.zig");
const sim_network = @import("sim_network.zig");

const Match = match_tests.Match;
const Person = match_tests.Person;
const Session = ops_mod.Session;
const Table = match_tests.Table;
const Transform = components.Transform;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const dt: f32 = 1.0 / 60.0;

/// What the evening leaves behind it, before she takes a step of her own; `bold` is
/// what she answered.
fn leftBehind(comptime bold: bool) []const u8 {
    return "the film done at 21.800 s, the talk off, bold " ++ (if (bold) "1" else "0") ++
        ", gate_open 1, evening on , the leaves at 104.000 and -104.000, the light 9.00" ++
        ", Kai at 2.15 1.80 turned -52.00, idle, Rei at -0.30 3.50 turned 180.00, idle";
}

fn told(session: *Session, buffer: []u8) anyerror![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    const world = &session.world;
    const film = filmOf(session);
    try writer.print("the film {t} at {d:.3} s, the talk {t}, ", .{ film.state, film.time, talkOf(session).state });
    for ([_][]const u8{ "bold", "gate_open" }) |name| {
        try writer.print("{s} {d}, ", .{ name, components.variables_mod.getNumber(world, name) orelse -1 });
    }
    for (questsOf(session).all()) |*quest| try writer.print("{s} {t} {s}, ", .{ quest.getName(), quest.state, quest.steps[0..quest.steps_len] });
    const light = world.getComponent(session.findEntityByName("Yard Glow").?, components.LightComponent).?;
    try writer.print("the leaves at {d:.3} and {d:.3}, the light {d:.2}", .{ turnOf(session, "Gate Left"), turnOf(session, "Gate Right"), light.intensity });
    for ([_][]const u8{ "Kai", "Rei" }) |name| {
        const entity = session.findEntityByName(name).?;
        const at = world.getComponent(entity, Transform).?.position;
        const clip = world.getComponent(entity, components.Animator).?.getClip();
        try writer.print(", {s} at {d:.2} {d:.2} turned {d:.2}, {s}", .{ name, at[0], at[2], turnOf(session, name), clip });
    }
    return writer.buffered();
}

fn expectTold(expected: []const u8, session: *Session) !void {
    var buffer: [512]u8 = undefined;
    try expectEqualStrings(expected, try told(session, &buffer));
}

/// A copy of the example, as `zigame new --example afterimage` makes it, that opens on
/// the evening before.
const Copy = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !Copy {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "evening" });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "afterimage", "Evening", .{ .git = false });
        defer project.deinit();
        try project.setManifestKey(allocator, "default_scene", "\"scenes/gate.json\"");
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *Copy) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

fn filmOf(session: *Session) *const components.Timeline {
    return session.world.getComponent(session.findEntityByName("Film").?, components.Timeline).?;
}

fn talkOf(session: *Session) *const components.Talk {
    return session.world.getComponent(session.findEntityByName("Kai").?, components.Talk).?;
}

fn questsOf(session: *Session) *const components.Quests {
    return session.world.getComponent(session.findEntityByName("Game").?, components.Quests).?;
}

fn placeOf(session: *Session, name: []const u8) *const Transform {
    return session.world.getComponent(session.findEntityByName(name).?, Transform).?;
}

/// How far somebody or something is turned about the upright, in degrees.
fn turnOf(session: *Session, name: []const u8) f32 {
    const rotation = placeOf(session, name).rotation;
    return std.math.radiansToDegrees(2 * std.math.atan2(rotation[1], rotation[3]));
}

/// Somebody at the keys: they read a line and go on, and give the answer they came
/// with; and they watch the film, or hold the button that skips it.
const Player = struct {
    answer: u8 = 0,
    skips: bool = false,
    holding: bool = false,
    rested: u32 = 60,
    /// Frames of the host the whole of it took.
    frames: u32 = 0,

    /// Long enough to read a line, in seconds.
    const reading: f32 = 2.2;

    fn act(self: *Player, session: *Session) !void {
        const talk = talkOf(session);
        const asked = talk.offered != 0;
        const hold = self.skips and self.frames >= 60 and !asked;
        if (hold != self.holding) try send(session, "ui_back", if (hold) .hold else .release);
        self.holding = hold;
        self.rested += 1;
        if (hold or talk.current() == null or self.rested < 30 or talk.time < reading) return;
        try send(session, if (asked and talk.focusOf(0) != self.answer) "ui_down" else "ui_accept", .press);
        self.rested = 0;
    }

    /// From the first frame to the last of the film, and two seconds of play after it.
    fn play(self: *Player, session: *Session) !void {
        while (filmOf(session).state != .done) : (self.frames += 1) {
            if (self.frames > 60 * 90) return error.NeverOver;
            try self.act(session);
            _ = session.advance(dt);
        }
        if (self.holding) try send(session, "ui_back", .release);
        for (0..120) |_| _ = session.advance(dt);
    }

    fn send(session: *Session, action: []const u8, phase: api.InputPhase) !void {
        try session.ops().injectInput(.{ .kind = .action, .name = action, .phase = phase, .frames = 3 });
    }
};

test "the evening before is the same one watched or skipped, and her other answer ends in another" {
    var copy = try Copy.init();
    defer copy.deinit();
    var digests: [3]u64 = undefined;
    inline for ([_]Player{ .{ .answer = 1 }, .{ .answer = 1, .skips = true }, .{ .answer = 0, .skips = true } }, &digests) |who, *digest| {
        const session = try Match.open(copy.root);
        defer session.deinit();
        var player = who;
        try player.play(session);
        digest.* = session.stateDigest();
        try expectTold(leftBehind(who.answer == 0), session);
        std.debug.print("the evening before, {s}, {s}: over after {d:.1} s, digest {x:0>16}\n", .{
            if (who.answer == 0) "to fight" else "to look", if (who.skips) "skipped" else "watched", @as(f32, @floatFromInt(player.frames)) * dt, digest.*,
        });
    }
    try expectEqual(digests[0], digests[1]);
    try expect(digests[1] != digests[2]);
}

/// She walks with `action` held until her place on `axis` is past `there`.
fn walk(match: *Match, action: []const u8, comptime axis: usize, there: f32) !void {
    const host = match.host();
    const short = placeOf(host, "Rei").position[axis] < there;
    try match_tests.holdDown(host, action);
    for (0..60 * 10) |_| {
        if ((placeOf(host, "Rei").position[axis] < there) != short) break;
        match.frame();
    } else return error.NeverThere;
    try host.ops().injectInput(.{ .kind = .action, .name = action, .phase = .release });
}

/// Every component `guest` has as the host has it, to the last bit, but for what is a
/// guest's own: it runs no script, switch, trigger or loader, its clips are a moment
/// behind, and a `Replicated` marks what the host plays for it. Who comes after the
/// end has its own cameras too: the film's and the talk's never took a picture there.
fn expectSameWorld(host: *Session, guest: *Session, who: []const u8, saw_it: bool) !void {
    const own = [_][]const u8{ "Script", "Switch", "Trigger", "SceneLoader", "Animator", "Replicated" };
    // The first two are sent, so their numbers are rounded: where she stands, and the
    // film's `speed` and `skip_seconds`, which only the host asks.
    const named = [_][]const u8{ "Rei.Transform", "Film.Timeline", "Camera.Transform", "Film.Transform", "Talk Camera.Transform", "Talk Camera.Camera" };
    const allowed = named[0..if (saw_it) 2 else named.len];
    var compared: usize = 0;
    var otherwise: usize = 0;
    var entities = host.world.entityIterator();
    while (entities.next()) |entity| next: for (host.registry.allMetas()) |*meta| {
        const mine = host.world.getComponentByMeta(entity, meta);
        const theirs = guest.world.getComponentByMeta(entity, meta);
        if (mine == null and theirs == null) continue;
        compared += 1;
        if (mine != null and theirs != null and digest_mod.componentDigest(meta, mine.?) == digest_mod.componentDigest(meta, theirs.?)) continue;
        for (own) |name| if (std.mem.eql(u8, name, meta.name)) continue :next;
        var buffer: [128]u8 = undefined;
        const called = try std.fmt.bufPrint(&buffer, "{s}.{s}", .{ host.world.getName(entity) orelse "", meta.name });
        for (allowed) |name| if (std.mem.eql(u8, name, called)) continue :next;
        otherwise += 1;
        for ([_]?[*]const u8{ mine, theirs }, [_][]const u8{ "the host's", who }) |found, whose| {
            const text = if (found) |ptr| try serialization.componentToJson(allocator, meta, ptr) else null;
            defer if (text) |json| allocator.free(json);
            std.debug.print("{s} {s}: {s}\n", .{ whose, called, text orelse "none" });
        }
    };
    try expect(compared > 400);
    try expectEqual(@as(usize, 0), otherwise);
    try expectEqual(filmOf(host).time, filmOf(guest).time);
}

test "the evening before is every guest's: there from its first moment, come while she is on the steps, or after it" {
    var copy = try Copy.init();
    defer copy.deinit();
    var match = try Match.init(copy.root, 4);
    defer match.deinit();
    const host = match.host();
    const two = try match.join(1);
    var person: Person = .{ .player = 1 };
    for (0..60 * 60) |_| {
        if (match.seats[2] == null and filmOf(host).time > 9) _ = try match.join(2);
        try person.act(two);
        match.frame();
        if (filmOf(host).state == .done) break;
    } else return error.NeverOver;
    match.frames(60);
    _ = try match.join(3);
    try match.waitFor(3);
    match.frames(60);
    for (match.seats) |seat| try expectTold(leftBehind(false), seat.?);
    for (match.seats[1..], [_][]const u8{ "the first guest's", "the late one's", "the last one's" }, 0..) |seat, who, index| {
        try expectSameWorld(host, seat.?, who, index < 2);
    }

    // Then she walks in, and that is everybody's too: each of her steps, a moment later.
    try match_tests.holdDown(host, "up");
    match.frames(60 * 4);
    const stride = host.world.getComponent(host.findEntityByName("Rei").?, components.Animator).?;
    for (match.seats[1..]) |seat| {
        const seen = seat.?.world.getComponent(seat.?.findEntityByName("Rei").?, components.Animator).?;
        try expectEqualStrings("walk_forward", seen.getClip());
        std.debug.print("{d:.2} s into her walk, and {d:.2} s where the host has her\n", .{ seen.time, stride.time });
        try expect(seen.time <= stride.time and seen.time > stride.time - 0.6);
    }
    try host.ops().injectInput(.{ .kind = .action, .name = "up", .phase = .release });
    match.frames(60);
    const there = placeOf(host, "Rei").position[2];
    try expect(there < -3);
    for (match.seats) |seat| {
        try expectApprox(there, placeOf(seat.?, "Rei").position[2], 0.02);
        try expectEqual(@as(u8, 0xff), questsOf(seat.?).all()[0].step(0));
    }

    // And everybody hears the bell she strikes there, once.
    const bell = placeOf(host, "Bell").position;
    try walk(&match, "up", 2, bell[2]);
    try walk(&match, "right", 0, bell[0]);
    var before: [4]usize = undefined;
    for (match.seats, &before) |seat, *count| count.* = try match_tests.heard(seat.?);
    try match_tests.tap(host, "light");
    match.frames(60);
    for (match.seats, before) |seat, count| try expectEqual(count + 1, try match_tests.heard(seat.?));
}

test "the evening before on a server nobody plays at: who joins has everybody in it" {
    var copy = try Copy.init();
    defer copy.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 4, match_tests.bad_line, 7);
    var match: Match = .{ .root = copy.root, .network = network };
    defer match.deinit();
    const server = try Match.open(copy.root);
    match.seats[0] = server;
    server.net_live = try Live.host(allocator, std.testing.io, server, network.transport(0), null, .{ .model = .state_sync, .server = true, .max_players = 3 });
    match.frames(30);
    const guest = try match.join(1);
    try match.waitFor(1);
    match.frames(60 * 3);
    var everybody = server.world.entityIterator();
    var missing: usize = 0;
    while (everybody.next()) |entity| {
        const name = server.world.getName(entity) orelse continue;
        if (guest.findEntityByName(name) != null) continue;
        std.debug.print("who joined has no \"{s}\"\n", .{name});
        missing += 1;
    }
    try expectEqual(0, missing);
    const players = server.world.entitiesWith(components.PlayerSlot).len;
    try expect(players > 0);
    try expectEqual(players, guest.world.entitiesWith(components.PlayerSlot).len);
}

test "the evening before, skipped in lockstep and with rollback, is the evening that was watched" {
    var copy = try Copy.init();
    defer copy.deinit();
    for ([_]sim_harness.Model{ .lockstep, .rollback }) |model| {
        var table: Table = .{ .tell = told, .skips = true };
        var report = try table.run(copy.root, model, 60 * 6);
        defer report.deinit(allocator);
        try expectEqual(@as(?[]const u8, null), report.refusal);
        try expect(report.desync == null and report.in_sync and report.digests_compared > 0);
        if (model == .rollback) try expect(report.peers[0].rollbacks > 0);
        for ([_]u8{ 1, 2 }) |slot| try expectEqualStrings(leftBehind(false), table.end(slot));
    }
}
