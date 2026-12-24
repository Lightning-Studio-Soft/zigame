//! Tests for a conversation spoken in a world (`talk_runner.zig`).
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const animation = @import("../animation/animation.zig");
const digest = @import("../harness/digest.zig");
const file_mod = @import("talk_file.zig");
const film_stage = @import("film_stage.zig");
const runner_mod = @import("talk_runner.zig");
const quest_control = @import("quest_control.zig");
const talk_control = @import("talk_control.zig");
const timeline_runner = @import("timeline_runner.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const Talk = components.Talk;
const Press = runner_mod.Press;
const variables = components.variables_mod;
const dt: f32 = 1.0 / 60.0;
const path = "talks/t.talk.json";
const expect = testing.expect;
const expectEqual = testing.expectEqual;

/// A guard and a hero three metres apart, the player's camera behind the hero,
/// and a conversation, stepped as the session steps it.
const Set = struct {
    world: World,
    registry: ComponentRegistry,
    bus: event_bus.Bus,
    runner: runner_mod.Runner,
    films: timeline_runner.Runner,
    quests: quest_control.Cache,
    talk: u32 = 0,
    guard: u32 = 0,
    hero: u32 = 0,
    camera: u32 = 0,
    here: u32 = 1,
    told: std.ArrayList(u8) = .empty,

    fn init(self: *Set, text: []const u8) !void {
        const allocator = testing.allocator;
        self.* = .{
            .world = .init(allocator),
            .registry = .init(allocator),
            .bus = .init(allocator),
            .runner = .init(allocator, ""),
            .films = .init(allocator, ""),
            .quests = .init(allocator, ""),
        };
        errdefer self.deinit();
        try components.registerBuiltins(&self.registry);
        try self.write(text);
        self.guard = try self.person("Guard", .{ 0, 1, 0 }, 0);
        self.hero = try self.person("Hero", .{ 0, 1, 3 }, 180);
        self.camera = try self.world.createNamedEntity("Player Camera");
        try self.world.setComponent(self.camera, Transform, .{ .position = math.vec3(4, 3, 8) });
        try self.world.setComponent(self.camera, components.CameraComponent, .{ .fov = 60 });
        const game = try self.world.createNamedEntity("Game");
        var table: components.Variables = .{};
        table.declare("coins").?.number = 4;
        table.declare("has_key").?.kind = .flag;
        table.declare("met").?.kind = .flag;
        try self.world.setComponent(game, components.Variables, table);
        self.talk = try self.world.createNamedEntity("Gate");
        var talk: Talk = .{ .state = .on };
        talk.setFile(path);
        try self.world.setComponent(self.talk, Talk, talk);
    }

    /// Somebody 1.8 m tall who faces the way of +z turned by `degrees`.
    fn person(self: *Set, name: []const u8, position: [3]f32, degrees: f32) !u32 {
        const entity = try self.world.createNamedEntity(name);
        const turn = @import("../math/euler.zig").quatFromDegrees(.{ 0, degrees + 180, 0 });
        try self.world.setComponent(entity, Transform, .{ .position = math.vec3(position[0], position[1], position[2]), .rotation = turn });
        try self.world.setComponent(entity, components.CharacterBody, .{ .height = 1.8 });
        try self.world.setComponent(entity, components.Animator, .{});
        return entity;
    }

    fn deinit(self: *Set) void {
        self.told.deinit(testing.allocator);
        self.films.deinit();
        self.quests.deinit();
        self.runner.deinit();
        self.bus.deinit();
        self.registry.deinit();
        self.world.deinit();
    }

    fn write(self: *Set, text: []const u8) !void {
        var diag: file_mod.Diag = .{};
        self.runner.cache.put(path, text, &diag) catch |err| {
            std.debug.print("{s}\n", .{diag.message()});
            return err;
        };
    }

    fn state(self: *Set) *Talk {
        return self.world.getComponentMut(self.talk, Talk).?;
    }

    fn number(self: *Set, name: []const u8) f64 {
        return variables.getNumber(&self.world, name).?;
    }

    fn step(self: *Set, presses: []const Press) !void {
        self.bus.beginFrame();
        var frame: runner_mod.Frame = .{
            .runner = &self.runner,
            .films = &self.films,
            .quests = &self.quests,
            .world = &self.world,
            .bus = &self.bus,
            .hooks = .{ .ctx = self, .cue = cue, .talk = startTalk },
            .dt = dt,
            .here = self.here,
        };
        @memcpy(frame.presses[0..presses.len], presses);
        const film: timeline_runner.Frame = .{
            .runner = &self.films,
            .world = &self.world,
            .registry = &self.registry,
            .bus = &self.bus,
            .hooks = frame.hooks,
            .dt = dt,
        };
        runner_mod.advance(&frame);
        timeline_runner.advance(&film);
        runner_mod.begin(&frame);
        for (self.bus.queue.items) |event| {
            if (event.kind == .custom) try self.told.print(testing.allocator, "{s}({d}) ", .{ event.name(), event.number });
        }
        animation.tick(&self.world, dt);
        timeline_runner.film(&film);
        runner_mod.film(&frame);
    }

    fn steps(self: *Set, count: usize) !void {
        for (0..count) |_| try self.step(&.{});
    }

    /// Player 1 waits until the words are out, and presses.
    fn press(self: *Set) !void {
        try self.steps(45);
        try self.step(&.{.{ .accept = true }});
    }

    fn expectClips(self: *Set, guard: []const u8, hero: []const u8) !void {
        try testing.expectEqualStrings(guard, self.world.getComponent(self.guard, components.Animator).?.getClip());
        try testing.expectEqualStrings(hero, self.world.getComponent(self.hero, components.Animator).?.getClip());
    }

    fn expectTold(self: *Set, wanted: []const u8) !void {
        try testing.expectEqualStrings(wanted, std.mem.trimEnd(u8, self.told.items, " "));
        self.told.clearRetainingCapacity();
    }

    fn view(self: *Set) @import("camera_rig.zig").View {
        return film_stage.viewOf(&self.world, components.camera_mod.activeEntity(&self.world).?).?;
    }

    fn cue(ctx: *anyopaque, owner: u32, what: timeline_runner.Cue) void {
        const self: *Set = @ptrCast(@alignCast(ctx));
        _ = owner;
        switch (what) {
            .sound => |sound| self.told.print(testing.allocator, "sound:{s} ", .{sound.file}) catch {},
            .cut => self.told.appendSlice(testing.allocator, "cut ") catch {},
            else => {},
        }
    }

    fn startTalk(ctx: *anyopaque, owner: u32, name: []const u8) bool {
        const self: *Set = @ptrCast(@alignCast(ctx));
        const entity = talk_control.findOrGive(&self.world, owner, name) catch return false;
        talk_control.start(&self.world, entity, null);
        return true;
    }
};

const gate =
    \\{ "speakers": [ { "id": "guard", "entity": "Guard" }, { "id": "hero", "entity": "Hero" } ],
    \\  "lines": [
    \\    { "if": "met", "who": "guard", "say": "You again.", "go": "ask" },
    \\    { "who": "guard", "say": "Halt!", "voice": "assets/halt.wav", "do": ["met = true", "coins += 1"], "once": true },
    \\    { "id": "ask", "who": "guard", "say": "Do you have the key?", "choices": [
    \\      { "say": "Here it is.", "if": "has_key", "do": "emit gate_open 2", "go": "thanks" },
    \\      { "say": "What key?", "once": true },
    \\      { "say": "Not yet.", "go": "end" } ] },
    \\    { "who": "hero", "say": "I never had one.", "do": "has_key = true", "go": "ask" },
    \\    { "id": "thanks", "who": "guard", "say": "Go through." },
    \\    { "do": "coins += 10" } ] }
;

test "a conversation goes on when somebody presses, and does what its lines say" {
    var set: Set = undefined;
    try set.init(gate);
    defer set.deinit();
    try set.step(&.{});
    try set.expectTold("sound:assets/halt.wav talk_start(0) talk_line(2)");
    try expectEqual(@as(f64, 5), set.number("coins"));
    // Nobody presses: it waits.
    try set.steps(300);
    try expectEqual(@as(?usize, 1), set.state().current());
    try set.step(&.{.{ .accept = true }});
    try set.expectTold("talk_line(3)");
    // Without the key two answers are there, and the first of them is lit.
    try expectEqual(@as(i32, 0b110), set.state().offered);
    try expectEqual(@as(?u8, 1), set.state().focusOf(0));
    try set.press();
    // The hero speaks: another picture.
    try set.expectTold("talk_choice(2) talk_line(4) cut");
    try set.press();
    // The question again: the key is there now, and what was asked once is gone.
    try set.expectTold("talk_line(3) cut");
    try expectEqual(@as(i32, 0b101), set.state().offered);
    try set.press();
    try set.expectTold("talk_choice(1) gate_open(2) talk_line(5)");
    try expectEqual(@as(f64, 5), set.number("coins"));
    try set.press();
    // The last line says nothing: it is done on the way out.
    try set.expectTold("talk_line(6) talk_end(0)");
    try expectEqual(@as(f64, 15), set.number("coins"));
    try expectEqual(.leaving, set.state().state);
    try set.steps(60);
    try expectEqual(.off, set.state().state);

    // Spoken to again it knows who it met, and what it said.
    talk_control.start(&set.world, set.talk, null);
    try set.step(&.{});
    try set.expectTold("talk_start(0) talk_line(1)");
    try set.press();
    try expectEqual(@as(i32, 0b101), set.state().offered);
}

test "the first press shows the words still coming, and a question can be read" {
    var set: Set = undefined;
    try set.init(gate);
    defer set.deinit();
    try set.steps(5);
    try set.step(&.{.{ .accept = true }});
    try expectEqual(@as(?usize, 1), set.state().current());
    try expectEqual(@as(f64, 0.4), set.state().time);
    try set.step(&.{.{ .accept = true }});
    try expectEqual(@as(?usize, 2), set.state().current());
    // Two presses in a row, meant for the line before, answer nothing.
    try set.step(&.{.{ .accept = true }});
    try set.step(&.{.{ .accept = true }});
    try expectEqual(@as(?usize, 2), set.state().current());
    try set.steps(20);
    try set.step(&.{.{ .down = true }});
    try set.step(&.{.{ .accept = true }});
    set.told.clearRetainingCapacity();
    try expectEqual(.leaving, set.state().state);
}

const vote =
    \\{ "WAITS" "lines": [ { "say": "Which way?", "choices": [ { "say": "Left", "go": "left" }, { "say": "Right", "go": "right" }, { "say": "Back", "go": "back" } ] },
    \\    { "id": "left", "say": "Left." }, { "id": "right", "say": "Right." }, { "id": "back", "say": "Back." } ] }
;

fn voting(set: *Set, comptime waits: []const u8) !void {
    const at = comptime std.mem.indexOf(u8, vote, "\"WAITS\"").?;
    try set.init(vote[0..at] ++ "\"waits_for\": \"" ++ waits ++ "\"," ++ vote[at + 7 ..]);
    set.here = 0b111;
    try set.steps(45);
}

test "while two are spoken at once the presses are the first one's, and then the other's" {
    var set: Set = undefined;
    try set.init(
        \\{ "lines": [ { "say": "One." }, { "say": "Two." } ] }
    );
    defer set.deinit();
    const second = try set.world.createNamedEntity("Second");
    var talk: Talk = .{ .state = .on };
    talk.setFile(path);
    try set.world.setComponent(second, Talk, talk);
    try set.step(&.{});
    try expectEqual(set.talk, runner_mod.whoAsks(&set.runner, &set.world).?);
    try set.press();
    try expectEqual(@as(?usize, 1), set.state().current());
    try expectEqual(@as(?usize, 0), set.world.getComponent(second, Talk).?.current());
    try set.press();
    try expect(set.state().state != .on);
    try expectEqual(second, runner_mod.whoAsks(&set.runner, &set.world).?);
    try set.press();
    try expectEqual(@as(?usize, 1), set.world.getComponent(second, Talk).?.current());
}

test "for the first who answers, for everybody, or for the host" {
    const accept: Press = .{ .accept = true };
    const down: Press = .{ .down = true };
    {
        var set: Set = undefined;
        try voting(&set, "any");
        defer set.deinit();
        try set.step(&.{ .{}, down, .{} });
        try set.step(&.{ .{}, accept, .{} });
        try expectEqual(@as(?usize, 2), set.state().current());
    }
    {
        // Everybody: the answer most of them gave, however long the slowest takes.
        var set: Set = undefined;
        try voting(&set, "all");
        defer set.deinit();
        try set.step(&.{ accept, down, down });
        try set.step(&.{ .{}, accept, .{} });
        try set.steps(600);
        try expectEqual(@as(?usize, 0), set.state().current());
        try expectEqual(@as(i32, 0b011), set.state().ready);
        // One who thinks again is not done.
        try set.step(&.{ .{}, down, .{} });
        try expectEqual(@as(i32, 0b001), set.state().ready);
        try set.step(&.{ .{}, .{ .up = true }, .{} });
        try set.step(&.{ .{}, accept, accept });
        try expectEqual(@as(?usize, 2), set.state().current());
    }
    {
        // As many for each: the first player's.
        var set: Set = undefined;
        try voting(&set, "all");
        defer set.deinit();
        set.here = 0b011;
        try set.step(&.{ .{}, down, .{} });
        try set.step(&.{ accept, accept, .{} });
        try expectEqual(@as(?usize, 1), set.state().current());
    }
    {
        // Somebody who left is not waited for.
        var set: Set = undefined;
        try voting(&set, "all");
        defer set.deinit();
        try set.step(&.{ accept, accept, .{} });
        try set.steps(10);
        try expectEqual(@as(?usize, 0), set.state().current());
        set.here = 0b011;
        try set.step(&.{});
        try expectEqual(@as(?usize, 1), set.state().current());
    }
    {
        var set: Set = undefined;
        try voting(&set, "host");
        defer set.deinit();
        try set.step(&.{ .{}, accept, accept });
        try expectEqual(@as(?usize, 0), set.state().current());
        try set.step(&.{ down, .{}, .{} });
        try set.step(&.{ accept, .{}, .{} });
        try expectEqual(@as(?usize, 2), set.state().current());
    }
}

test "said in passing it goes on by itself, and nobody's press or picture is taken" {
    var set: Set = undefined;
    try set.init(
        \\{ "aside": true, "speakers": [ { "id": "guard", "entity": "Guard" } ],
        \\  "lines": [ { "who": "guard", "say": "Mind the step.", "for": 1 }, { "who": "guard", "say": "It is steep.", "for": 0.5, "go": "end" }, { "say": "never" } ] }
    );
    defer set.deinit();
    for (0..59) |_| try set.step(&.{.{ .accept = true, .hurry = true }});
    try expectEqual(@as(?usize, 0), set.state().current());
    try set.steps(3);
    try expectEqual(@as(?usize, 1), set.state().current());
    try expect(set.world.entitiesWith(film_stage.TalkCamera).len == 0);
    try set.steps(31);
    try expectEqual(.off, set.state().state);
    try set.expectTold("talk_start(0) talk_line(1) talk_line(2) talk_end(0)");
}

test "a question nobody answers in time goes where its line goes" {
    var set: Set = undefined;
    try set.init(
        \\{ "lines": [ { "say": "Quick!", "for": 2, "go": "late", "choices": [ { "say": "Run", "go": "end" } ] }, { "say": "never" }, { "id": "late", "say": "Too late." } ] }
    );
    defer set.deinit();
    try set.steps(119);
    try expectEqual(@as(?usize, 0), set.state().current());
    try set.steps(3);
    try expectEqual(@as(?usize, 2), set.state().current());
}

test "hurried it goes to the next answer to give, and everything on the way is done" {
    var set: Set = undefined;
    try set.init(gate);
    defer set.deinit();
    const hold: Press = .{ .hurry = true };
    for (0..36) |_| try set.step(&.{hold});
    try expectEqual(@as(?usize, 1), set.state().current());
    for (0..2) |_| try set.step(&.{hold});
    // A question is not answered for anybody, however long the button is held.
    for (0..100) |_| try set.step(&.{hold});
    try expectEqual(@as(?usize, 2), set.state().current());
    try set.expectTold("sound:assets/halt.wav talk_start(0) talk_line(2) talk_line(3)");
    try expectEqual(@as(f64, 5), set.number("coins"));
    try set.step(&.{.{ .accept = true }});
    set.told.clearRetainingCapacity();
    talk_control.hurry(&set.world, set.talk);
    try set.step(&.{});
    // From the hero, who had just begun to speak, to the guard, who asks.
    try set.expectTold("talk_line(3) cut");
}

test "one that goes round with nothing said, or nothing asked, ends" {
    var set: Set = undefined;
    try set.init("{ \"lines\": [ { \"id\": \"a\", \"do\": \"coins += 1\", \"go\": \"b\" }, { \"id\": \"b\", \"go\": \"a\" } ] }");
    defer set.deinit();
    try set.steps(2);
    try expectEqual(.off, set.state().state);
    try set.write("{ \"lines\": [ { \"id\": \"a\", \"say\": \"One\" }, { \"say\": \"Two\", \"go\": \"a\" } ] }");
    talk_control.start(&set.world, set.talk, null);
    try set.step(&.{});
    talk_control.hurry(&set.world, set.talk);
    try set.step(&.{});
    try expect(set.state().state != .on);
}

test "started at a line, stopped in the middle, and its file changed under it" {
    var set: Set = undefined;
    try set.init(gate);
    defer set.deinit();
    talk_control.start(&set.world, set.talk, 4);
    try set.step(&.{});
    try set.expectTold("talk_start(0) talk_line(5)");
    talk_control.stop(&set.world, set.talk);
    try set.step(&.{});
    try set.expectTold("talk_end(1) cut");
    try expectEqual(set.camera, components.camera_mod.activeEntity(&set.world).?);
    try set.steps(5);
    try set.expectTold("");

    talk_control.start(&set.world, set.talk, null);
    try set.press();
    try expectEqual(@as(?usize, 2), set.state().current());
    set.told.clearRetainingCapacity();
    // The same line is said again by the new file, and does nothing twice.
    try set.write("{ \"lines\": [ { \"say\": \"A\" }, { \"say\": \"B\" }, { \"say\": \"C\", \"do\": \"coins += 100\", \"voice\": \"assets/c.wav\" } ] }");
    try set.step(&.{});
    try set.expectTold("sound:assets/c.wav");
    try expectEqual(@as(f64, 5), set.number("coins"));
    // One with fewer lines ends it.
    try set.write("{ \"lines\": [ { \"say\": \"A\" } ] }");
    try set.step(&.{});
    try expect(set.state().state != .on);
    try set.expectTold("talk_end(0)");
}

test "whoever speaks is seen over the shoulder of whom they speak to, from one side" {
    var set: Set = undefined;
    try set.init(gate);
    defer set.deinit();
    // The picture goes there from the player's own, with no jump on the way.
    var last = set.view();
    try expectEqual(@as(f32, 60), last.fov);
    for (0..60) |_| {
        try set.step(&.{});
        const now = set.view();
        try expect(@sqrt(distance(last.position, now.position)) < 0.35);
        last = now;
    }
    // Behind the hero, who stands at z 3, looking at the guard at 0.
    try expect(last.position[2] > 3 and last.position[2] < 5);
    try expect(forward(last)[2] < -0.9);
    try expect(last.fov < 45);
    const side = last.position[0];
    try expect(@abs(side) > 0.2);
    try set.press();
    try set.press();
    set.told.clearRetainingCapacity();
    try set.step(&.{});
    // The hero speaks: behind the guard, and on the same side of the two.
    const other = set.view();
    try expectEqual(@as(?usize, 3), set.state().current());
    try expect(other.position[2] < 0 and other.position[2] > -2);
    try expect(forward(other)[2] > 0.9);
    try expect(other.position[0] * side > 0);
}

test "a line that comes while the picture is still on its way there does not make it jump" {
    var set: Set = undefined;
    try set.init(
        \\{ "speakers": [ { "id": "guard", "entity": "Guard" }, { "id": "hero", "entity": "Hero" } ], "blend": 0.5, "reveal": 0,
        \\  "lines": [ { "who": "guard", "say": "One." }, { "who": "guard", "say": "Two.", "shot": { "position": [0, 2, -6], "look_at": "Guard", "blend": 0.5 } } ] }
    );
    defer set.deinit();
    var last = set.view();
    for (0..75) |index| {
        try set.step(&.{.{ .accept = index == 14 }});
        const now = set.view();
        errdefer std.debug.print("step {d}: {any} after {any}\n", .{ index, now.position, last.position });
        try expect(@sqrt(distance(last.position, now.position)) < 0.7);
        last = now;
    }
    try expectEqual(@as(?usize, 1), set.state().current());
    try expectEqual(@as(f32, -6), last.position[2]);
    try set.expectTold("talk_start(0) talk_line(1) talk_line(2)");
}

test "the picture goes back to the player's camera wherever that is by then" {
    var set: Set = undefined;
    try set.init("{ \"speakers\": [ { \"id\": \"guard\", \"entity\": \"Guard\" } ], \"lines\": [ { \"who\": \"guard\", \"say\": \"Go.\" } ] }");
    defer set.deinit();
    try set.steps(60);
    try set.step(&.{.{ .accept = true }});
    try expectEqual(.leaving, set.state().state);
    var last = set.view();
    set.told.clearRetainingCapacity();
    for (0..45) |index| {
        // The player walks already.
        set.world.getComponentMut(set.camera, Transform).?.position[0] += 0.05;
        try set.step(&.{});
        const now = set.view();
        errdefer std.debug.print("step {d}: {any} after {any}\n", .{ index, now.position, last.position });
        try expect(@sqrt(distance(last.position, now.position)) < 0.45);
        last = now;
    }
    try expectEqual(.off, set.state().state);
    try expectEqual(set.camera, components.camera_mod.activeEntity(&set.world).?);
    // Nothing on the screen has to be reset: it never jumped.
    try set.expectTold("");
}

test "a world moved back near zero does not make a conversation's picture jump, on the way there, between two lines or on the way back" {
    var sets: [2]Set = undefined;
    var made: usize = 0;
    defer for (sets[0..made]) |*set| set.deinit();
    for (&sets) |*set| {
        try set.init(
            \\{ "speakers": [ { "id": "guard", "entity": "Guard" }, { "id": "hero", "entity": "Hero" } ], "blend": 0.5, "reveal": 0,
            \\  "lines": [ { "who": "guard", "say": "One." }, { "who": "guard", "say": "Two.", "shot": { "position": [0, 2, -6], "look_at": "Guard", "blend": 0.5 } } ] }
        );
        made += 1;
        const walker = try set.world.createNamedEntity("Walker");
        try set.world.setComponent(walker, Transform, .{});
        const origin = try set.world.createNamedEntity("Origin");
        try set.world.setComponent(origin, components.FloatingOrigin, .{ .focus = walker });
    }
    const still = &sets[0];
    const moved = &sets[1];
    for (0..120) |index| {
        if (index == 10 or index == 40 or index == 90) {
            moved.world.getComponentMut(components.reactions.findByName(&moved.world, "Walker").?, Transform).?.position[0] += 1500;
        }
        _ = floating_origin.recentre(&moved.world);
        for (&sets) |*set| try set.step(&.{.{ .accept = index == 30 or index == 80 }});
        const wanted = still.view();
        const seen = moved.view();
        const state = floating_origin.stateOf(&moved.world).?;
        const found = floating_origin.worldOf(state.origin, state.cell, seen.position);
        errdefer std.debug.print("step {d}: seen from {any}, not from {any}\n", .{ index, found, wanted.position });
        for (wanted.position, found) |want, have| try testing.expectApproxEqAbs(@as(f64, want), have, 1e-3);
        for (wanted.rotation, seen.rotation) |want, have| try testing.expectApproxEqAbs(want, have, 1e-3);
        if (index == 90) try expectEqual(.leaving, still.state().state);
    }
    try expectEqual(@as(u32, 3), floating_origin.stateOf(&moved.world).?.shifts);
    try expectEqual(.off, still.state().state);
}

test "spoken or hurried, the world is the same afterwards" {
    const text =
        \\{ "speakers": [ { "id": "guard", "entity": "Guard" }, { "id": "hero", "entity": "Hero" } ],
        \\  "lines": [ { "who": "guard", "say": "One.", "do": "coins += 1", "once": true }, { "who": "hero", "say": "Two.", "do": "play intro" }, { "who": "guard", "say": "Three.", "do": "has_key = true" } ] }
    ;
    var digests: [2]u64 = undefined;
    for (&digests, [_]bool{ false, true }) |*into, hurried| {
        var set: Set = undefined;
        try set.init(text);
        defer set.deinit();
        try set.step(&.{});
        if (hurried) talk_control.hurry(&set.world, set.talk) else for (0..3) |_| try set.press();
        try set.steps(120);
        try expectEqual(.off, set.state().state);
        // Whatever is made next has the same id either way.
        _ = try set.world.createNamedEntity("Next");
        into.* = digest.worldDigest(&set.world, &set.registry);
    }
    try expectEqual(digests[0], digests[1]);
}

test "a time line waits for its conversation, and a skip goes on to the question" {
    var set: Set = undefined;
    try set.init(gate);
    defer set.deinit();
    set.state().state = .off;
    var diag: @import("timeline_file.zig").Diag = .{};
    try set.films.cache.put("timelines/f.timeline.json",
        \\{ "shots": [ { "at": 0, "position": [0, 5, 9], "look_at": "Guard" } ],
        \\  "talks": [ { "at": 1, "talk": "t" } ],
        \\  "events": [ { "at": 1.5, "event": "after" } ], "length": 2 }
    , &diag);
    const film = try set.world.createNamedEntity("Film");
    var line: components.Timeline = .{ .state = .playing };
    line.setFile("timelines/f.timeline.json");
    try set.world.setComponent(film, components.Timeline, line);

    try set.steps(200);
    const clock = set.world.getComponent(film, components.Timeline).?;
    try expect(clock.waiting and clock.time > 1 and clock.time < 1.01);
    // The talk the scene has is the one that is spoken; nobody was given another.
    try expectEqual(@as(usize, 1), set.world.entitiesWith(Talk).len);
    try expectEqual(@as(?usize, 1), set.state().current());
    set.told.clearRetainingCapacity();
    @import("timeline_control.zig").skip(&set.world, film);
    try set.steps(3);
    try set.expectTold("talk_line(3)");
    const asked = set.world.getComponent(film, components.Timeline).?;
    try expect(asked.waiting and !asked.skipping);
    // It was answered: the clock runs on from where it stood.
    try set.steps(45);
    try set.step(&.{.{ .down = true }});
    try set.step(&.{.{ .accept = true }});
    try set.expectTold("talk_choice(3) talk_end(0)");
    try set.steps(20);
    try expect(!set.world.getComponent(film, components.Timeline).?.waiting);
    try set.steps(60);
    // The time line had a picture of its own, and cuts back from it.
    try set.expectTold("after(0) timeline_end(0) cut");
}

test "a conversation at the very end of a time line is spoken once, and two at one moment one after the other" {
    const both = "timeline_start(0) talk_start(0) talk_line(1) one(0) talk_end(0) talk_start(0) talk_line(1) two(0) talk_end(0) timeline_end(0)";
    for ([_]struct { film: []const u8, told: []const u8 = both }{
        // Nothing says how long it is: it is over with the last of them.
        .{ .film = "{ \"talks\": [ { \"at\": 0, \"talk\": \"t\" }, { \"at\": 0, \"talk\": \"second\" } ] }" },
        .{ .film = "{ \"talks\": [ { \"at\": 0.5, \"talk\": \"t\" }, { \"at\": 0.5, \"talk\": \"second\" } ] }" },
        .{ .film = "{ \"length\": 0.5, \"talks\": [ { \"at\": 0.5, \"talk\": \"t\" }, { \"at\": 0.5, \"talk\": \"second\" } ] }" },
        .{ .film = "{ \"length\": 0, \"talks\": [ { \"at\": 0, \"talk\": \"t\" }, { \"at\": 0, \"talk\": \"second\" } ] }" },
        // A time that is not on the clock's grid.
        .{ .film = "{ \"talks\": [ { \"at\": 0.33333, \"talk\": \"t\" }, { \"at\": 0.333337, \"talk\": \"second\" } ] }" },
        // One nobody waits for: the time line is over while it is still spoken.
        .{
            .film = "{ \"length\": 0.5, \"talks\": [ { \"at\": 0.5, \"talk\": \"t\", \"wait\": false } ], \"events\": [ { \"at\": 0.5, \"event\": \"last\" } ] }",
            .told = "timeline_start(0) talk_start(0) talk_line(1) one(0) last(0) timeline_end(0) talk_end(0)",
        },
    }) |way| {
        var set: Set = undefined;
        try set.init("{ \"camera\": false, \"lines\": [ { \"say\": \"One.\", \"for\": 0.1, \"do\": \"emit one\" } ] }");
        defer set.deinit();
        set.state().state = .off;
        var diag: @import("timeline_file.zig").Diag = .{};
        try set.runner.cache.put("talks/second.talk.json", "{ \"camera\": false, \"lines\": [ { \"say\": \"Two.\", \"for\": 0.1, \"do\": \"emit two\" } ] }", &diag);
        try set.films.cache.put("timelines/f.timeline.json", way.film, &diag);
        const film = try set.world.createNamedEntity("Film");
        var line: components.Timeline = .{ .state = .playing };
        line.setFile("timelines/f.timeline.json");
        try set.world.setComponent(film, components.Timeline, line);
        try set.steps(120);
        errdefer std.debug.print("{s}\n", .{way.film});
        try set.expectTold(way.told);
        try expectEqual(components.timeline_mod.State.done, set.world.getComponent(film, components.Timeline).?.state);
    }
}

/// Whose picture is seen now, by where the test films put their two cameras.
const Seen = enum {
    first,
    talk,
    second,
    player,

    fn of(world: *const World) Seen {
        const camera = components.camera_mod.activeEntity(world).?;
        if (world.hasComponent(camera, film_stage.TalkCamera)) return .talk;
        if (!world.hasComponent(camera, components.Timeline)) return .player;
        return if (world.getComponent(camera, Transform).?.position[0] == 9) .second else .first;
    }
};

test "a conversation that begins where a shot does has the picture from that step on, and the shot has it when it is over" {
    const halt = "\"speakers\": [ { \"id\": \"guard\", \"entity\": \"Guard\" } ], \"blend\": 0, \"lines\": [ { \"who\": \"guard\", \"say\": \"Halt!\", \"for\": 0.5 } ] }";
    for ([_]struct { talk: []const u8, at: []const u8, seen: []const u8 }{
        .{ .talk = "{ " ++ halt, .at = "1", .seen = "first 59, talk 30, second 59, player 2" },
        // Between two steps of the game.
        .{ .talk = "{ " ++ halt, .at = "1.007", .seen = "first 60, talk 30, second 59, player 1" },
        // With no picture of its own: its words are under the shot.
        .{ .talk = "{ \"camera\": false, " ++ halt, .at = "1", .seen = "first 59, second 89, player 2" },
    }) |way| {
        var set: Set = undefined;
        try set.init(way.talk);
        defer set.deinit();
        set.state().state = .off;
        var buffer: [700]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer,
            \\{{ "length": 2,
            \\  "shots": [ {{ "at": 0, "position": [0, 5, 9], "look_at": "Guard" }}, {{ "at": {0s}, "position": [9, 5, 0], "look_at": "Guard" }} ],
            \\  "keys": [ {{ "at": 0, "entity": "Hero", "field": "Transform.position", "value": [0, 1, 3] }},
            \\            {{ "at": {0s}, "entity": "Hero", "field": "Transform.position", "value": [2, 1, 3], "ease": "step" }} ],
            \\  "talks": [ {{ "at": {0s}, "talk": "t" }} ] }}
        , .{way.at});
        var diag: @import("timeline_file.zig").Diag = .{};
        try set.films.cache.put("timelines/f.timeline.json", text, &diag);
        const film = try set.world.createNamedEntity("Film");
        var line: components.Timeline = .{ .state = .playing };
        line.setFile("timelines/f.timeline.json");
        try set.world.setComponent(film, components.Timeline, line);

        var seen: std.Io.Writer.Allocating = .init(testing.allocator);
        defer seen.deinit();
        var last: ?Seen = null;
        var steps: usize = 0;
        for (0..150) |_| {
            try set.step(&.{});
            const now: Seen = .of(&set.world);
            defer last = now;
            // Whoever moves with the cut has moved, and the words are on.
            const moved = set.world.getComponent(set.hero, Transform).?.position[0] == 2;
            try expectEqual(now != .first, moved);
            if (last == .first and now != .first) try expectEqual(@as(?usize, 0), set.state().current());
            if (last != null and last.? != now) {
                try seen.writer.print("{t} {d}, ", .{ last.?, steps });
                steps = 0;
            }
            steps += 1;
        }
        try seen.writer.print("{t} {d}", .{ last.?, steps });
        try testing.expectEqualStrings(way.seen, seen.written());
    }
}

test "speakers play their clips, and the one a line begins with once" {
    var set: Set = undefined;
    try set.init(
        \\{ "speakers": [ { "id": "guard", "entity": "Guard", "speaking": "Talk", "listening": "Idle" }, { "id": "hero", "entity": "Hero", "speaking": "Speak", "listening": "Listen" } ],
        \\  "lines": [ { "who": "guard", "say": "Halt!", "clip": "Point" }, { "who": "hero", "say": "Me?" } ] }
    );
    defer set.deinit();
    try set.steps(2);
    try set.expectClips("Point", "Listen");
    set.world.getComponentMut(set.guard, components.Animator).?.finished = true;
    try set.steps(2);
    try set.expectClips("Talk", "Listen");
    try set.press();
    try set.steps(1);
    try set.expectClips("Idle", "Speak");
}

fn distance(from: [3]f32, to: [3]f32) f32 {
    var sum: f32 = 0;
    for (from, to) |here, there| sum += (there - here) * (there - here);
    return sum;
}

fn forward(view: @import("camera_rig.zig").View) [3]f32 {
    const way = zm.rotate(zm.loadArr4(view.rotation), math.vec3_forward);
    return .{ way[0], way[1], way[2] };
}
