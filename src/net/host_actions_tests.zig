//! The host's side of predicted actions with a hostile or unlucky client: what
//! it claims, what it repeats, what it asks for that is not there.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const action_ops = @import("../ops/action_ops.zig");
const components = @import("../components/mod.zig");
const test_project = @import("state_sync_test_project.zig");
const actions = @import("actions.zig");
const host_actions = @import("host_actions.zig");
const quantize = @import("quantize.zig");

const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;
const Session = ops_mod.Session;
const HostActions = host_actions.HostActions;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Slot 2's script knows one action with a cooldown, and makes a thing.
const script =
    \\function on_start(self)
    \\  zigame.net.on_action("dash", function(action)
    \\    if action.tick < (self.ready or 0) then return false, "not ready" end
    \\    self.ready = action.tick + 30
    \\    zigame.vars.add("coins", action.data and action.data.worth or 1)
    \\    local trail = zigame.world.spawn("Trail")
    \\    trail:add("Transform", {})
    \\    trail:add("Replicated", {})
    \\    zigame.world.spawn("Dust")
    \\  end)
    \\end
;

/// A host in a match, without a network: `offer` is what the wire brings.
const Host = struct {
    made: test_project.Created,
    session: *Session,
    host: *HostActions,

    fn start() !Host {
        return startWith(script, &.{score});
    }

    fn startWith(player: []const u8, extras: []const test_project.Extra) !Host {
        var made = try test_project.createWith(.{
            .players = 3,
            .crates = 0,
            .dropper = false,
            .extra = extras,
            .files = &.{.{ "scripts/player.lua", player }},
        });
        errdefer made.deinit();
        const session = try Session.open(allocator, std.testing.io, made.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.ops().setPlayState(.playing);
        const host = try allocator.create(HostActions);
        errdefer allocator.destroy(host);
        host.* = HostActions.init(allocator, 1);
        try host.join(2);
        session.actions.side = .{ .host = host };
        return .{ .made = made, .session = session, .host = host };
    }

    fn deinit(self: *Host) void {
        self.session.actions.side = .alone;
        self.host.deinit();
        allocator.destroy(self.host);
        self.session.deinit();
        self.made.deinit();
    }

    fn step(self: *Host) !void {
        self.host.tick += 1;
        self.session.actions.tick = self.host.tick;
        try self.session.ops().step(1);
    }

    fn offer(self: *Host, slot: u8, action: actions.Incoming) !void {
        try self.host.offer(&self.session.world, slot, action);
    }

    fn ask(self: *Host, number: u32, tick: u64) !void {
        try self.offer(2, .{ .number = number, .tick = tick, .phase = .scripts, .name = actions.nameHash("dash") });
    }

    fn coins(self: *Host) f64 {
        return components.variables_mod.getNumber(&self.session.world, "coins") orelse -1;
    }

    fn find(self: *Host, name: []const u8) EntityRef {
        return .of(&self.session.world, self.session.findEntityByName(name).?);
    }

    /// A second in which slot 2's machine asks for `name` twice in every tick:
    /// none of them waits.
    fn flood(self: *Host, name: []const u8, thing: EntityRef) !void {
        for (1..121) |number| {
            try self.offer(2, .{ .number = @intCast(number), .tick = self.host.tick + 1, .phase = .behaviours, .name = actions.nameHash(name), .target = thing.entity, .who = thing });
            if (number % 2 == 0) try self.step();
        }
    }
};

const score = test_project.Extra{ .name = "Score", .json = "{\"Variables\":{\"vars\":[{\"name\":\"coins\",\"number\":0}]}}" };

test "what a component starts for its player tells the handler what it brought along" {
    var match = try Host.start();
    defer match.deinit();
    try match.step();
    const player = components.player_slot_mod.playerOf(&match.session.world, 1).?;
    const hook = action_ops.behaviourHook(match.session).?;
    try expect(hook.decides and !hook.asks(hook.ctx, player));
    hook.start(hook.ctx, "dash", player, player, "{\"worth\":7}");
    try expectEqual(@as(f64, 7), match.coins());
}

test "a client that claims an older tick for every action gets no more of them than the clock allows" {
    var match = try Host.start();
    defer match.deinit();
    while (match.host.tick < 100) try match.step();
    // Ten at once, each said to be from long ago and further apart than the
    // cooldown: 100, 70, 40 … and then upwards again.
    var number: u32 = 1;
    for ([_]u64{ 100, 70, 40, 10, 40, 70, 100, 100, 71, 99 }) |claimed| {
        try match.ask(number, claimed);
        number += 1;
    }
    try match.step();
    // The first is from tick 100. Every later claim is held to that one, so
    // the dash is not ready again before 130.
    try expectEqual(@as(f64, 1), match.coins());
    try expectEqual(@as(u64, 1), match.session.actions.stats.confirmed);
    try expectEqual(@as(u64, 9), match.session.actions.stats.refused);
    for (match.session.actions.recent[0..10]) |*one| try expectEqual(@as(u64, 100), one.tick);
    while (match.host.tick < 129) try match.step();
    try match.ask(number, 130);
    try match.step();
    try expectEqual(@as(f64, 2), match.coins());
}

test "a machine that asks for more than four actions a tick has the rest wait, and gets every one decided" {
    var match = try Host.start();
    defer match.deinit();
    while (match.host.tick < 100) try match.step();
    const state = &match.session.actions;
    // As many as the host holds of one client, again in every tick of a second.
    var asked: u32 = 0;
    while (match.host.tick < 160) {
        while (asked < state.logged + actions.max_undecided) : (asked += 1) try match.ask(asked + 1, match.host.tick + 1);
        const before = state.logged;
        try match.step();
        const most: u64 = if (match.host.tick == 101) host_actions.actions_at_once else host_actions.actions_a_tick;
        try expectEqual(most, state.logged - before);
    }
    while (state.logged < asked) try match.step();
    try expectEqual(@as(u64, 160 + 7), match.host.tick);
}

test "however often a machine asks, a plate, a lever and a gun work no oftener than a quick player works them" {
    // The box begins 0.7 m from slot 2's player, who never moves nor presses.
    const tagged = "function on_start(self) self:add(\"Tag\", { value = \"player\" }) end\n";
    var plate = try Host.startWith(tagged, &.{ score, .{ .name = "Plate", .json = "{\"Transform\":{\"position\":[1.2,0.4,0]},\"Switch\":{\"reactions\":[{\"on\":\"enter\",\"do\":\"add_to_variable\",\"target\":\"coins\",\"value\":\"1\"}]},\"Replicated\":{}}" } });
    defer plate.deinit();
    while (plate.host.tick < 20) try plate.step();
    try plate.flood("@use", plate.find("Plate"));
    try expectEqual(@as(f64, 2), plate.coins());

    // Down in one tick and up in the next is as fast as a key goes.
    var lever = try Host.startWith(tagged, &.{ score, .{ .name = "Lever", .json = "{\"Transform\":{\"position\":[0,0.4,0]},\"Switch\":{\"trigger\":\"interact\",\"action\":\"jump\",\"size\":[1,1,1],\"reactions\":[{\"on\":\"enter\",\"do\":\"add_to_variable\",\"target\":\"coins\",\"value\":\"1\"}]},\"Replicated\":{}}" } });
    defer lever.deinit();
    while (lever.host.tick < 20) try lever.step();
    try lever.flood("@use", lever.find("Lever"));
    try expectEqual(@as(f64, 30), lever.coins());

    inline for (.{ .{ "5", 5 }, .{ "7", 7 }, .{ "25", 20 }, .{ "61", 60 }, .{ "100", 60 } }) |case| {
        const player = "function on_start(self) self:add(\"Shooter\", { projectile = zigame.world.find(\"Bullet\"), rate = " ++ case[0] ++ ", action = \"fire\" }) end\n";
        var gun = try Host.startWith(player, &.{ score, .{ .name = "Bullet", .json = "{\"Transform\":{\"position\":[0,40,40]},\"Projectile\":{\"speed\":1,\"lifetime\":600},\"Replicated\":{}}" } });
        defer gun.deinit();
        while (gun.host.tick < 20) try gun.step();
        const bullets = gun.session.world.entityCount();
        try gun.flood("@shoot", .of(&gun.session.world, components.player_slot_mod.playerOf(&gun.session.world, 2).?));
        try expectEqual(@as(usize, case[1]), gun.session.world.entityCount() - bullets);
    }
}

test "a thing its client was never told of is answered as an id nobody has is" {
    var match = try Host.start();
    defer match.deinit();
    while (match.host.tick < 10) try match.step();
    const hidden = match.find("Two");
    try expect(hidden.isAlive(&match.session.world));
    try match.offer(2, .{ .number = 1, .tick = 11, .phase = .scripts, .name = actions.nameHash("dash"), .target = hidden.entity });
    try match.offer(2, .{ .number = 2, .tick = 11, .phase = .scripts, .name = actions.nameHash("dash"), .target = 3_999_999 });
    try match.offer(2, .{ .number = 3, .tick = 11, .phase = .scripts, .name = actions.nameHash("dash"), .target = hidden.entity, .who = hidden });
    try match.step();
    const log = &match.session.actions.recent;
    try expectEqual(@as(u64, 3), match.session.actions.logged);
    for (log[0..2]) |*one| {
        try expectEqualStrings("its target is gone", one.reason.slice());
        try expectEqual(@as(u64, 11), one.at);
    }
    try expect(log[2].outcome == .done);
}

test "a number is one action: the same again with other data is not another" {
    var match = try Host.start();
    defer match.deinit();
    while (match.host.tick < 10) try match.step();
    const dear = actions.Data.of("{\"worth\":100}");
    try match.offer(2, .{ .number = 1, .tick = 11, .phase = .scripts, .name = actions.nameHash("dash"), .data = actions.Data.of("{\"worth\":3}") });
    try match.offer(2, .{ .number = 1, .tick = 11, .phase = .scripts, .name = actions.nameHash("dash"), .data = dear });
    try match.step();
    try match.offer(2, .{ .number = 1, .tick = 12, .phase = .scripts, .name = actions.nameHash("dash"), .data = dear });
    // Past what the host holds of one client, number 0, and at the end of time.
    try match.offer(2, .{ .number = 2 + actions.max_undecided, .tick = 12, .phase = .scripts, .name = actions.nameHash("dash"), .data = dear });
    try match.offer(2, .{ .number = 0, .tick = 12, .phase = .scripts, .name = actions.nameHash("dash"), .data = dear });
    try match.offer(2, .{ .number = 2, .tick = std.math.maxInt(u64), .phase = .scripts, .name = actions.nameHash("dash"), .data = dear });
    for (0..40) |_| try match.step();
    try expectEqual(@as(f64, 3), match.coins());
    try expectEqual(@as(u64, 1), match.session.actions.logged);
}

test "an action from the far past counts as half a second old, one from the future waits" {
    var match = try Host.start();
    defer match.deinit();
    while (match.host.tick < 200) try match.step();
    try match.ask(1, 3);
    try match.step();
    const last = match.session.actions.recent[0];
    try expectEqual(@as(u64, 201 - host_actions.max_late), last.tick);
    try expectEqual(@as(u64, host_actions.max_late), match.session.actions.stats.late_max);

    try match.ask(2, 240);
    while (match.host.tick < 239) try match.step();
    try expectEqual(@as(f64, 1), match.coins());
    try match.step();
    try expectEqual(@as(f64, 2), match.coins());
}

test "the same action again and again is one action, and an unknown one is refused by name" {
    var match = try Host.start();
    defer match.deinit();
    while (match.host.tick < 10) try match.step();
    for (0..5) |_| {
        try match.ask(1, 10);
        try match.step();
    }
    try expectEqual(@as(f64, 1), match.coins());
    try expectEqual(@as(u64, 1), match.session.actions.stats.confirmed);

    try match.offer(2, .{ .number = 2, .tick = 12, .phase = .scripts, .name = actions.nameHash("no such thing") });
    try match.offer(2, .{ .number = 3, .tick = 12, .phase = .scripts, .name = actions.nameHash("dash"), .target = 3_999_999 });
    // A player with no inbox here is not heard at all.
    try match.offer(3, .{ .number = 1, .tick = 12, .phase = .scripts, .name = actions.nameHash("dash") });
    try match.step();
    try expectEqual(@as(f64, 1), match.coins());
    const log = &match.session.actions.recent;
    try expectEqualStrings("nothing there handles it", log[1].reason.slice());
    try expectEqualStrings("its target is gone", log[2].reason.slice());
    try expectEqual(@as(u64, 3), match.session.actions.logged);

    // What the client is told: decided up to three, and why two were not.
    var buffer: [actions.max_answer_len]u8 = undefined;
    var writer = quantize.BitWriter.init(&buffer);
    match.host.writeAnswers(2, &writer, 1, 0);
    var reader = quantize.BitReader.init(buffer[0..writer.byteLen()]);
    const answers = (try actions.readAnswers(&reader)).?;
    try expectEqual(@as(u32, 3), answers.up_to);
    try expect(answers.refusalOf(1) == null);
    try expectEqualStrings("nothing there handles it", answers.refusalOf(2).?.slice());
    try expectEqualStrings("its target is gone", answers.refusalOf(3).?.slice());
}

test "the host remembers which action made an entity, by its place among those the match sends" {
    var match = try Host.start();
    defer match.deinit();
    while (match.host.tick < 10) try match.step();
    try match.ask(1, 10);
    try match.step();
    const trail = match.session.findEntityByName("Trail").?;
    const made = match.host.madeBy(&match.session.world, trail).?;
    try expectEqual(@as(u8, 2), made.slot);
    try expectEqual(@as(u32, 1), made.number);
    try expectEqual(@as(u8, 0), made.ordinal);
    // Its dust is each machine's own.
    try expect(match.host.madeBy(&match.session.world, match.session.findEntityByName("Dust").?) == null);
}

test {
    std.testing.refAllDecls(host_actions);
}
