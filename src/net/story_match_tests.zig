//! **Stories in a match** (docs/NETWORKING.md → "Stories in a match"), whole
//! matches through the simulated network: 150 ms each way, 20 ms of jitter, one
//! packet in twenty lost. The host plays a film with a conversation in it, and a
//! quest; what every guest sees and hears of them, and what it can do to them.
//! The parts are proved in `story_share_tests.zig` and beside the runners.
const std = @import("std");
const components = @import("../components/mod.zig");
const driver_mod = @import("driver.zig");
const film_stage = @import("../story/film_stage.zig");
const input_frame_mod = @import("input_frame.zig");
const live_mod = @import("live.zig");
const ops_mod = @import("../ops/ops.zig");
const sim_harness = @import("sim_harness.zig");
const sim_network = @import("sim_network.zig");
const still_project = @import("test_project.zig");
const sync_project = @import("state_sync_test_project.zig");
const wav = @import("../audio/wav.zig");
const world_mod = @import("../ecs/world.zig");

const Entity = world_mod.Entity;
const InputFrame = input_frame_mod.InputFrame;
const Live = live_mod.Live;
const Session = ops_mod.Session;
const SimNetwork = sim_network.SimNetwork;
const Talk = components.Talk;
const Timeline = components.Timeline;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

pub const bad_line: sim_network.Conditions = .{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 5 };

/// Eight seconds and a question: a bell at once and one at 2 s, the gate goes up
/// from 1 to 3 s, a cart is there from 2.5 s to 5.5 s, the guard speaks at 4 s and
/// the film waits for it, and the lamp comes on after that.
pub const film =
    \\{ "length": 8,
    \\  "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Gate" }, { "at": 7, "camera": "game", "blend": 0.5 } ],
    \\  "keys": [ { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [0, 1, -6] },
    \\            { "at": 3, "entity": "Gate", "field": "Transform.position", "value": [0, 4, -6], "ease": "linear" },
    \\            { "at": 5, "entity": "Lamp", "field": "Light.intensity", "value": 0 },
    \\            { "at": 6, "entity": "Lamp", "field": "Light.intensity", "value": 5 } ],
    \\  "sounds": [ { "at": 0, "sound": "assets/sfx/bell.wav" }, { "at": 2, "sound": "assets/sfx/bell.wav", "entity": "Gate" } ],
    \\  "events": [ { "at": 6.5, "event": "film_over" } ],
    \\  "actors": [ { "at": 2.5, "for": 3, "name": "Cart", "prefab": "prefabs/cart.json", "position": [3, 0, 0] } ],
    \\  "talks": [ { "at": 4, "talk": "guard" } ] }
;

/// How high the gate is `time` seconds into it.
fn heightAt(time: f64) f64 {
    return 1 + 3 * std.math.clamp((time - 1) / 2, 0, 1);
}

pub const guard =
    \\{ "speakers": [ { "id": "guard", "name": "Guard", "entity": "Guard" } ],
    \\  "lines": [
    \\    { "who": "guard", "say": "Who goes there?" },
    \\    { "id": "ask", "who": "guard", "say": "What do you want?", "choices": [
    \\      { "say": "To sleep.", "go": "no" },
    \\      { "say": "To pass.", "go": "yes" } ] },
    \\    { "id": "no", "who": "guard", "say": "Then sleep.", "go": "end" },
    \\    { "id": "yes", "who": "guard", "say": "Go through.", "do": "emit gate_open 3" } ] }
;

/// The line with the question, as the file counts them.
const question: i32 = 1;

const pass =
    \\{ "title": "The way in",
    \\  "steps": [ { "id": "ask", "text": "Talk to the guard", "on": "gate_open" },
    \\             { "id": "see", "text": "Watch", "on": "film_over" } ],
    \\  "do": "opened = true" }
;

const cart =
    \\{ "zigame_scene": 1, "entities": [ { "id": 0, "name": "Cart", "parent": null, "components": {
    \\    "Transform": {}, "MeshRenderer": { "mesh": "cube", "material": "gold" } } } ] }
;

const story_files = [_][2][]const u8{
    .{ "timelines/gate.timeline.json", film },
    .{ "talks/guard.talk.json", guard },
    .{ "quests/pass.quest.json", pass },
    .{ "prefabs/cart.json", cart },
};

/// Starts everything half a second in, by its name.
const director =
    \\function on_start(self)
    \\  zigame.after(0.5, function()
    \\    zigame.quest.start("pass")
    \\    zigame.timeline.play("gate")
    \\  end)
    \\end
    \\
;

pub const Extra = sync_project.Extra;
const set_pieces = [_]Extra{
    .{ .name = "Gate", .json = "{\"Transform\":{\"position\":[0,1,-6]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"}}" },
    .{ .name = "Lamp", .json = "{\"Transform\":{\"position\":[2,3,-5]},\"Light\":{\"intensity\":1}}" },
    .{ .name = "Guard", .json = "{\"Transform\":{\"position\":[1,0,-5]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"blue\"}}" },
};
pub const directed = Extra{ .name = "Game", .json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/director.lua\"},\"Variables\":{\"vars\":[{\"name\":\"opened\",\"kind\":\"flag\"},{\"name\":\"came\"}]}}" };

/// A project of `players` players with the files above; `extra` comes after the
/// gate, the lamp and the guard.
pub fn createProject(players: u8, extra: []const Extra, files: []const [2][]const u8) !sync_project.Created {
    var all: [16]Extra = undefined;
    @memcpy(all[0..set_pieces.len], &set_pieces);
    @memcpy(all[set_pieces.len..][0..extra.len], extra);
    var written: [16][2][]const u8 = undefined;
    @memcpy(written[0..story_files.len], &story_files);
    written[story_files.len] = .{ "scripts/director.lua", director };
    @memcpy(written[story_files.len + 1 ..][0..files.len], files);
    var project = try sync_project.createWith(.{
        .players = players,
        .crates = 0,
        .dropper = false,
        .extra = all[0 .. set_pieces.len + extra.len],
        .files = written[0 .. story_files.len + 1 + files.len],
    });
    errdefer project.deinit();
    try writeClip(project.root);
    return project;
}

fn writeClip(root: []const u8) !void {
    const clip = try wav.blip(allocator, .{}, 0.05, 440, 0.5);
    defer allocator.free(clip);
    const path = try std.fs.path.join(allocator, &.{ root, "assets/sfx/bell.wav" });
    defer allocator.free(path);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(std.testing.io, std.fs.path.dirname(path).?);
    try cwd.writeFile(std.testing.io, .{ .sub_path = path, .data = clip });
}

/// A host and the guests at the other ends of a bad line.
pub const Match = struct {
    root: []const u8,
    network: *SimNetwork,
    /// The host first; a seat nobody has taken is null.
    seats: [4]?*Session = @splat(null),

    /// A match for `players`, begun by the host alone.
    pub fn init(root: []const u8, players: u8) !Match {
        const network = try SimNetwork.create(allocator, 4, bad_line, 7);
        errdefer network.destroy();
        const session = try open(root);
        errdefer session.deinit();
        session.net_live = try Live.host(allocator, std.testing.io, session, network.transport(0), null, .{ .model = .state_sync, .expected_players = 1, .max_players = players });
        return .{ .root = root, .network = network, .seats = .{ session, null, null, null } };
    }

    pub fn deinit(self: *Match) void {
        for (self.seats) |seat| if (seat) |session| session.deinit();
        self.network.destroy();
    }

    /// The project at `root`, its default scene playing.
    pub fn open(root: []const u8) !*Session {
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.ops().setPlayState(.playing);
        return session;
    }

    pub fn host(self: *Match) *Session {
        return self.seats[0].?;
    }

    pub fn join(self: *Match, seat: usize) !*Session {
        const session = try open(self.root);
        self.seats[seat] = session;
        session.net_live = try Live.join(allocator, std.testing.io, session, self.network.transport(@intCast(seat)), null, .{ .hub = 0 }, .{ .model = .state_sync });
        return session;
    }

    pub fn frame(self: *Match) void {
        for (self.seats) |seat| if (seat) |session| {
            _ = session.advance(1.0 / 60.0);
        };
        self.network.advanceMicros(16_667);
    }

    pub fn frames(self: *Match, count: usize) void {
        for (0..count) |_| self.frame();
    }

    /// Until the guest at `seat` plays.
    pub fn waitFor(self: *Match, seat: usize) !void {
        for (0..240) |_| {
            if (self.seats[seat].?.net_live.?.isRunning()) return;
            self.frame();
        }
        return error.NeverJoined;
    }
};

pub fn lineOf(session: *Session) ?*Timeline {
    const films = session.world.entitiesWith(Timeline);
    return if (films.len > 0) session.world.getComponentMut(films[0], Timeline) else null;
}

pub fn talkOf(session: *Session) ?*Talk {
    const talks = session.world.entitiesWith(Talk);
    return if (talks.len > 0) session.world.getComponentMut(talks[0], Talk) else null;
}

fn expectFilm(state: components.timeline_mod.State, session: *Session) !void {
    try expectEqual(state, (lineOf(session) orelse return error.NoFilm).state);
}

pub fn heightOf(session: *Session) f64 {
    return session.world.getComponent(session.findEntityByName("Gate").?, components.Transform).?.position[1];
}

/// What this machine has of the stories, and what they did to its world.
pub fn told(session: *Session, buffer: []u8) anyerror![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    const world = &session.world;
    for (world.entitiesWith(Timeline)) |entity| {
        const line = world.getComponent(entity, Timeline).?;
        try writer.print("{s} {t} at {d:.3}, ", .{ line.getFile(), line.state, line.time });
    }
    for (world.entitiesWith(Talk)) |entity| {
        const talk = world.getComponent(entity, Talk).?;
        try writer.print("{s} {t} on {d}, ", .{ talk.getFile(), talk.state, talk.line });
    }
    for (world.entitiesWith(components.Quests)) |entity| {
        for (world.getComponent(entity, components.Quests).?.all()) |*quest| try writer.print("{s} {t} {s}, ", .{ quest.getName(), quest.state, quest.steps[0..quest.steps_len] });
    }
    const lamp = world.getComponent(session.findEntityByName("Lamp").?, components.LightComponent).?;
    try writer.print("gate {d:.3}, lamp {d:.2}, {s}", .{ heightOf(session), lamp.intensity, if (session.findEntityByName("Cart") == null) "no cart" else "a cart" });
    return writer.buffered();
}

pub fn expectSame(host: *Session, guest: *Session) !void {
    var buffers: [2][512]u8 = undefined;
    try expectEqualStrings(try told(host, &buffers[0]), try told(guest, &buffers[1]));
}

/// How often this machine heard the bell.
pub fn heard(session: *Session) !usize {
    const rows = try session.ops().events(allocator, .{ .kind = "audio_play", .max = 500 });
    defer Session.freeEventRecords(allocator, rows);
    var count: usize = 0;
    for (rows) |row| {
        if (std.mem.indexOf(u8, row.detail_json, "bell.wav") != null) count += 1;
    }
    return count;
}

/// Whoever sits at a machine: they read a line for a moment and go on, and what
/// they want is the second answer.
pub const Person = struct {
    /// Their player, from 0.
    player: usize,
    action: []const u8 = "",
    /// Frames since they last pressed something: it is down for `press_frames`.
    since: u32 = rest_frames,

    const press_frames: u32 = 3;
    const rest_frames: u32 = 60;

    /// The button that is down in this frame.
    fn button(self: *Person, session: *Session) ?[]const u8 {
        self.since +|= 1;
        if (self.since <= press_frames) return self.action;
        if (self.since < rest_frames) return null;
        const talk = talkOf(session) orelse return null;
        if (talk.current() == null or talk.time < 0.75) return null;
        self.action = if (talk.focusOf(self.player) == 0) "ui_down" else "ui_accept";
        self.since = 1;
        return self.action;
    }

    /// The same at a machine in a live match.
    pub fn act(self: *Person, session: *Session) !void {
        const action = self.button(session) orelse return;
        if (self.since == 1) try tap(session, action);
    }
};

pub fn tap(session: *Session, action: []const u8) !void {
    try session.ops().injectInput(.{ .kind = .action, .name = action, .phase = .press, .frames = Person.press_frames });
}

pub fn holdDown(session: *Session, action: []const u8) !void {
    try session.ops().injectInput(.{ .kind = .action, .name = action, .phase = .hold });
}

/// A look at one guest's film after every frame: its clock only stands or goes back
/// when the host's stands, and the gate is where the file has it at that clock.
const Eyes = struct {
    last: ?f64 = null,
    stood: u32 = 0,
    stood_most: u32 = 0,
    step_most: f64 = 0,
    behind_most: f64 = 0,
    talked: bool = false,

    fn look(self: *Eyes, guest: *Session, host: *Session) !void {
        const line = lineOf(guest) orelse return;
        // Its first step is still to come.
        if (line.seen_time < 0) return;
        const now = line.seen_time;
        expectApprox(heightAt(now), heightOf(guest), 0.001) catch |err| {
            std.debug.print("the gate at {d:.4} s: {d:.4}\n", .{ now, heightOf(guest) });
            return err;
        };
        if (talkOf(guest)) |talk| if (talk.current() != null) {
            self.talked = self.talked or guest.screens.isShown("talk");
        };
        defer self.last = now;
        const before = self.last orelse return;
        const stands = line.waiting or line.state != .playing;
        if (now < before and !stands) {
            std.debug.print("a guest's film went back from {d:.4} s to {d:.4} s\n", .{ before, now });
            return error.WentBack;
        }
        self.step_most = @max(self.step_most, @abs(now - before));
        self.stood = if (now == before and !stands) self.stood + 1 else 0;
        self.stood_most = @max(self.stood_most, self.stood);
        if (!stands) self.behind_most = @max(self.behind_most, lineOf(host).?.time - now);
    }

    fn check(self: *const Eyes, who: []const u8) !void {
        std.debug.print("stories in a match: {s}: at most {d:.3} s behind the host, {d:.3} s in one frame, {d} frames stood\n", .{ who, self.behind_most, self.step_most, self.stood_most });
        try expect(self.stood_most <= 10);
        try expect(self.step_most <= 0.3);
        try expect(self.behind_most <= 0.75);
        try expect(self.talked);
    }
};

test "a film, the conversation in it and a quest are everybody's in a match: from the start, from the middle, and after the end" {
    var project = try createProject(4, &.{directed}, &.{});
    defer project.deinit();
    var match = try Match.init(project.root, 4);
    defer match.deinit();
    const host = match.host();
    const two = try match.join(1);
    var seen_two: Eyes = .{};
    var seen_three: Eyes = .{};
    var person: Person = .{ .player = 1 };
    var asked: u32 = 0;
    var after: u32 = 0;
    for (0..60 * 40) |_| {
        // The guard asks, and somebody comes in.
        if (talkOf(host)) |talk| if (talk.current() == question) {
            asked += 1;
            if (asked == 1) _ = try match.join(2);
        };
        // Whoever was there answers once the newcomer has seen the question.
        if (asked == 0 or asked > 150) try person.act(two);
        match.frame();
        try seen_two.look(two, host);
        if (match.seats[2]) |three| try seen_three.look(three, host);
        if (lineOf(host)) |line| if (line.state == .done) {
            after += 1;
            if (after > 60) break;
        };
    }
    var buffer: [512]u8 = undefined;
    try expectEqualStrings(played_out, try told(host, &buffer));
    try expectEqual(@as(?f64, 1), components.variables_mod.getNumber(&host.world, "opened"));
    try expectSame(host, two);
    try expectSame(host, match.seats[2].?);
    try seen_two.check("there from the start");
    try seen_three.check("in from the middle");
    try expectEqual(@as(usize, 2), try heard(host));
    try expectEqual(@as(usize, 2), try heard(two));
    try expectEqual(@as(usize, 0), try heard(match.seats[2].?));
    for (match.seats[0..3]) |seat| try expect(!seat.?.screens.isShown("talk"));

    // Somebody comes in after the end.
    const four = try match.join(3);
    try match.waitFor(3);
    match.frames(60);
    try expectSame(host, four);
    try expectEqual(@as(usize, 0), try heard(four));
}

/// Four seconds in, between two steps, the picture is another, the guard
/// stands elsewhere and says something.
const cut_film =
    \\{ "length": 6,
    \\  "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Gate" }, { "at": 4.007, "position": [9, 2, 3], "look_at": "Guard" } ],
    \\  "keys": [ { "at": 0, "entity": "Guard", "field": "Transform.position", "value": [1, 0, -5] },
    \\            { "at": 4.007, "entity": "Guard", "field": "Transform.position", "value": [2, 0, -5], "ease": "step" } ],
    \\  "talks": [ { "at": 4.007, "talk": "cut" } ] }
;
const cut_talk =
    \\{ "speakers": [ { "id": "guard", "name": "Guard", "entity": "Guard" } ], "blend": 0,
    \\  "lines": [ { "who": "guard", "say": "Halt!", "for": 1 } ] }
;

/// The pictures a machine has had, in their order, a word for each.
const Pictures = struct {
    seen: [16]Picture = undefined,
    count: usize = 0,

    const Picture = enum { player, first, talk, second };

    fn look(self: *Pictures, session: *Session) !void {
        const world = &session.world;
        const camera = components.camera_mod.activeEntity(world).?;
        const now: Picture = if (world.hasComponent(camera, film_stage.TalkCamera))
            .talk
        else if (!world.hasComponent(camera, Timeline))
            .player
        else if (world.getComponent(camera, components.Transform).?.position[0] == 9) .second else .first;
        // Whoever moves with the cut has moved with it.
        const place = world.getComponent(session.findEntityByName("Guard").?, components.Transform).?.position[0];
        if (now == .first) try expectEqual(@as(f32, 1), place);
        if (now == .talk or now == .second) try expectEqual(@as(f32, 2), place);
        if (self.count > 0 and self.seen[self.count - 1] == now) return;
        if (self.count == self.seen.len) return error.TooManyPictures;
        self.seen[self.count] = now;
        self.count += 1;
    }

    fn expectSeen(self: *const Pictures, wanted: []const Picture) !void {
        try std.testing.expectEqualSlices(Picture, wanted, self.seen[0..self.count]);
    }
};

test "the picture goes from a shot to the conversation that begins with the next one on every machine, and nothing is seen between" {
    var project = try createProject(2, &.{
        .{ .name = "Film", .json = "{\"Timeline\":{\"file\":\"timelines/cut.timeline.json\",\"state\":\"playing\"}}" },
    }, &.{ .{ "timelines/cut.timeline.json", cut_film }, .{ "talks/cut.talk.json", cut_talk } });
    defer project.deinit();
    var match = try Match.init(project.root, 2);
    defer match.deinit();
    const host = match.host();
    const guest = try match.join(1);
    try match.waitFor(1);
    match.frames(30);
    try expectFilm(.playing, guest);
    var pictures: [2]Pictures = @splat(.{});
    for (0..60 * 9) |_| {
        match.frame();
        for ([_]*Session{ host, guest }, &pictures) |session, *seen| try seen.look(session);
    }
    for (&pictures) |*seen| try seen.expectSeen(&.{ .first, .talk, .second, .player });
}

test "what a guest does to its own copy of a story changes nobody else's, and is put right" {
    var project = try createProject(2, &.{
        .{ .name = "Film", .json = "{\"Timeline\":{\"file\":\"timelines/gate.timeline.json\",\"state\":\"playing\"}}" },
        .{ .name = "Game", .json = "{\"Variables\":{\"vars\":[{\"name\":\"opened\",\"kind\":\"flag\"}]},\"Quests\":{\"quests\":[{\"name\":\"pass\",\"state\":\"on\"}]}}" },
    }, &.{});
    defer project.deinit();
    var match = try Match.init(project.root, 2);
    defer match.deinit();
    const host = match.host();
    const guest = try match.join(1);
    try match.waitFor(1);
    match.frames(60);
    try expectFilm(.playing, guest);

    // Its film is over, its gate up, its quest done, and it says so to everybody.
    const began = lineOf(host).?.time;
    for (0..60) |_| {
        const line = lineOf(guest).?;
        line.state = .done;
        line.time = 8;
        const quests = components.quests_mod.tableMut(&guest.world).?;
        quests.quests[0].state = .done;
        quests.quests[0].setStep(0, components.quests_mod.step_done);
        guest.world.getComponentMut(guest.findEntityByName("Gate").?, components.Transform).?.position[1] = 9;
        guest.bus.emitNamed(.custom, "gate_open", guest.findEntityByName("Gate").?, 3);
        match.frame();
    }
    try expectApprox(began + 1, lineOf(host).?.time, 1e-4);
    try expectApprox(heightAt(lineOf(host).?.time), heightOf(host), 1e-4);
    const quest = &components.quests_mod.table(&host.world).?.quests[0];
    try expect(quest.state == .on and quest.step(0) == 0);

    match.frames(30);
    try expectFilm(.playing, guest);
    try expectApprox(heightAt(lineOf(guest).?.seen_time), heightOf(guest), 0.001);
    try expect(components.quests_mod.table(&guest.world).?.quests[0].state == .on);
}

/// A player who starts the film with `fire`, and the guard's words with `jump`.
const starter =
    \\function on_start(self)
    \\  self.state.slot = self:get("PlayerSlot").slot
    \\end
    \\function on_update(self, dt)
    \\  local input = zigame.input.player(self.state.slot)
    \\  if input.pressed("fire") then zigame.timeline.play("gate") end
    \\  if input.pressed("jump") then zigame.talk.start("guard") end
    \\end
    \\
;

test "a story a guest's player starts by its name is there once, for everybody, and it is the host's" {
    var project = try createProject(2, &.{}, &.{.{ "scripts/player.lua", starter }});
    defer project.deinit();
    var match = try Match.init(project.root, 2);
    defer match.deinit();
    const host = match.host();
    const guest = try match.join(1);
    try match.waitFor(1);
    match.frames(30);
    // Both at once: a film takes the buttons.
    try tap(guest, "fire");
    try tap(guest, "jump");
    for (0..60) |step| {
        match.frame();
        // The host has not heard of it yet, so there is nothing of it here.
        if (step < 6) try expectEqual(@as(usize, 0), guest.world.entitiesWith(Timeline).len + guest.world.entitiesWith(Talk).len);
    }
    for ([_]*Session{ host, guest }) |session| {
        try expectEqual(@as(usize, 1), session.world.entitiesWith(Timeline).len);
        try expectFilm(.playing, session);
        try expectEqual(@as(usize, 1), session.world.entitiesWith(Talk).len);
        try expectEqual(@as(?usize, 0), talkOf(session).?.current());
    }
    try expect(lineOf(guest).?.seen_time > 0.2 and lineOf(guest).?.seen_time < lineOf(host).?.time);

    // The agent beside a guest can't move the host's film either.
    const answer = try guest.ops().playTimeline(allocator, .{ .name = "gate", .action = .pause });
    defer answer.deinit();
    try expectEqualStrings("the host of the match plays its time lines", answer.refused);
}

/// Words everybody has to be done with, and the gate's film without the guard.
const slow_talk =
    \\{ "speakers": [ { "id": "guard", "name": "Guard", "entity": "Guard" } ], "waits_for": "all",
    \\  "lines": [ { "who": "guard", "say": "Hear, hear." }, { "who": "guard", "say": "That is all." } ] }
;
const plain_film =
    \\{ "length": 8,
    \\  "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Gate" } ],
    \\  "keys": [ { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [0, 1, -6] },
    \\            { "at": 3, "entity": "Gate", "field": "Transform.position", "value": [0, 4, -6], "ease": "linear" } ] }
;

test "a scene every machine adds during a match brings its film once, and it is the host's" {
    const cellar =
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "Film", "parent": null, "components": { "Transform": {}, "Timeline": { "file": "timelines/gate.timeline.json", "state": "playing" } } },
        \\  { "id": 1, "name": "Barrel", "parent": null, "components": { "Transform": {}, "MeshRenderer": { "mesh": "cube", "material": "gold" } } } ] }
    ;
    var created = try createProject(2, &.{}, &.{.{ "scenes/cellar.json", cellar }});
    defer created.deinit();
    var match = try Match.init(created.root, 2);
    defer match.deinit();
    const guest = try match.join(1);
    try match.waitFor(1);
    for ([_]*Session{ match.host(), guest }) |session| try session.ops().loadSceneWith(.{ .path = "scenes/cellar.json", .mode = .additive });
    match.frames(90);
    for ([_]*Session{ match.host(), guest }) |session| {
        try expectEqual(@as(usize, 1), session.world.entitiesWith(Timeline).len);
        // The bell it begins with, once.
        try expectEqual(@as(usize, 1), try heard(session));
        try expect(session.findEntityByName("Barrel") != null);
    }
    try expectFilm(.playing, guest);
    try expect(guest.world.getComponent(guest.world.entitiesWith(Timeline)[0], components.Replicated) != null);
}

test "words everybody has to read, and a film everybody has to want to skip: the others are waited for, the game's own players are not" {
    var project = try createProject(4, &.{
        .{ .name = "Speech", .json = "{\"Talk\":{\"file\":\"talks/slow.talk.json\",\"state\":\"on\"}}" },
        .{ .name = "Film", .json = "{\"Timeline\":{\"file\":\"timelines/plain.timeline.json\",\"skip_by\":\"all\"}}" },
    }, &.{ .{ "talks/slow.talk.json", slow_talk }, .{ "timelines/plain.timeline.json", plain_film } });
    defer project.deinit();
    // Four players, two of them the game's own.
    var match = try Match.init(project.root, 4);
    defer match.deinit();
    const host = match.host();
    const guest = try match.join(1);
    try match.waitFor(1);
    match.frames(90);
    try expectEqual(@as(?usize, 0), talkOf(host).?.current());
    for ([_]*Session{ host, guest }, [_]usize{ 0, 1 }) |session, line| {
        try tap(session, "ui_accept");
        match.frames(60);
        try expectEqual(@as(?usize, line), talkOf(host).?.current());
    }

    // The film: the host alone holds the button, then both.
    talkOf(host).?.state = .off;
    lineOf(host).?.state = .playing;
    match.frames(60);
    try expectFilm(.playing, guest);
    try holdDown(host, "ui_back");
    match.frames(60);
    try expectFilm(.playing, host);
    try holdDown(guest, "ui_back");
    match.frames(60);
    try expectFilm(.done, host);
    match.frames(30);
    try expectSame(host, guest);
    try expectEqual(@as(f64, 4), heightOf(guest));
}

/// The keys of a simulated match: nobody presses anything but whoever plays
/// `person`, and what each machine had of the stories in the end.
pub const Table = struct {
    person: Person = .{ .player = 1 },
    /// They hold the skip button, but while they are asked something.
    skips: bool = false,
    /// What a machine has, in words.
    tell: *const fn (session: *Session, buffer: []u8) anyerror![]const u8 = told,
    ends: [2][512]u8 = undefined,
    lens: [2]usize = .{ 0, 0 },

    fn press(ctx: *anyopaque, slot: u8, _: u64, session: *Session) ?InputFrame {
        const self: *Table = @ptrCast(@alignCast(ctx));
        var frame: InputFrame = .{};
        if (slot != self.person.player + 1) return frame;
        const asked = if (talkOf(session)) |talk| talk.offered != 0 else false;
        const pressed = if (self.skips and !asked) "ui_back" else self.person.button(session);
        if (pressed) |action| frame.setButton(&session.input_map, action, true);
        return frame;
    }

    fn look(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *driver_mod.Driver) void {
        const self: *Table = @ptrCast(@alignCast(ctx));
        const text = self.tell(session, &self.ends[slot - 1]) catch return;
        self.lens[slot - 1] = text.len;
    }

    pub fn end(self: *const Table, slot: u8) []const u8 {
        return self.ends[slot - 1][0..self.lens[slot - 1]];
    }

    pub fn run(self: *Table, root: []const u8, model: sim_harness.Model, ticks: u64) !sim_harness.Report {
        const report = try sim_harness.run(allocator, std.testing.io, root, .{
            .model = model,
            .conditions = bad_line,
            .ticks = ticks,
            .seed = 11,
            .verify_replay = model == .state_sync,
            .drive = .{ .ctx = self, .call = press },
            .watch = .{ .ctx = self, .call = look },
        });
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        report.writeText(&out.writer) catch {};
        std.debug.print("stories in a match: {s}\n", .{out.written()});
        return report;
    }
};

const played_out = "timelines/gate.timeline.json done at 8.000, talks/guard.talk.json off on -1, pass done ffff, gate 4.000, lamp 5.00, no cart";

test "with stories on, the host's match is what a replay of its frames makes of it, and a film costs a guest little" {
    var bytes: [2]f64 = undefined;
    for ([_][]const Extra{ &.{}, &.{directed} }, &bytes) |extra, *each| {
        var project = try createProject(2, extra, &.{});
        defer project.deinit();
        var table: Table = .{};
        var report = try table.run(project.root, .state_sync, 960);
        defer report.deinit(allocator);
        try expect(report.in_sync);
        try expectEqual(@as(?u64, null), report.replay_first_mismatch);
        if (extra.len > 0) for ([_]u8{ 1, 2 }) |slot| try expectEqualStrings(played_out, table.end(slot));
        each.* = report.host_bytes_per_second;
    }
    std.debug.print("stories in a match: the host sends {d:.0} B/s without, {d:.0} B/s with\n", .{ bytes[0], bytes[1] });
    try expect(bytes[1] - bytes[0] < 600);
}

/// A screen of the game's own for what is said, that counts in the game how often it came
/// up on this machine.
const own_words = [2][]const u8{
    "ui/talk.json",
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Screen", "components": { "Screen": { "name": "talk", "pauses_world": false, "captures_input": false,
    \\    "reactions": [ { "on": "custom", "event": "screen_shown", "do": "add_to_variable", "target": "came", "value": "1" },
    \\      { "on": "custom", "event": "screen_hidden", "do": "add_to_variable", "target": "came", "value": "1" } ] } } },
    \\  { "id": 1, "name": "TalkText", "parent": 0, "components": { "Text": { "text": "", "size": [400, 40] } } } ] }
};
const lists_words: Extra = .{ .name = "Words", .json = "{ \"Screens\": { \"screens\": [ { \"name\": \"talk\", \"path\": \"ui/talk.json\" } ] }}" };

/// The project without physics that rollback can run, with the same stories.
fn createStill(extra: []const Extra) !still_project.Created {
    var project = try still_project.create();
    errdefer project.deinit();
    try writeClip(project.root);
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    for (story_files ++ .{own_words}) |file| try session.project.writeFile(file[0], file[1]);
    try session.project.writeFile("scripts/director.lua", director);
    try session.loadDefaultScene();
    for (set_pieces ++ .{directed}) |piece| _ = try session.ops().spawn(.{ .name = piece.name, .components_json = piece.json });
    for (extra) |piece| _ = try session.ops().spawn(.{ .name = piece.name, .components_json = piece.json });
    try session.ops().saveScene(session.project.defaultScenePath());
    return project;
}

test "stories in lockstep are the same on every machine" {
    try runStill(.lockstep, &.{});
}

test "stories that are rolled back and played again are the same on every machine" {
    try runStill(.rollback, &.{});
}

test "a game's own screen for what is said is each machine's, and a match that goes back is the same with it" {
    try runStill(.rollback, &.{lists_words});
}

fn runStill(model: sim_harness.Model, extra: []const Extra) !void {
    var project = try createStill(extra);
    defer project.deinit();
    var table: Table = .{};
    var report = try table.run(project.root, model, 960);
    defer report.deinit(allocator);
    try expect(report.refusal == null);
    try expect(report.desync == null);
    try expect(report.in_sync);
    try expect(report.digests_compared > 0);
    if (model == .rollback) try expect(report.peers[0].rollbacks > 0);
    for ([_]u8{ 1, 2 }) |slot| try expectEqualStrings(played_out, table.end(slot));
}
