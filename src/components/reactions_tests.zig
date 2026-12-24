//! Tests for the reaction rows: matching, every action, and the rules that keep
//! a row from doing damage (an unknown variable, a destroyed source).
const std = @import("std");
const reactions = @import("reactions.zig");
const event_bus = @import("event_bus.zig");
const variables = @import("variables.zig");
const components = @import("mod.zig");
const label_mod = @import("label.zig");
const spinner_mod = @import("spinner.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Transform = @import("../math/transform.zig").Transform;

const Row = reactions.Row;
const Event = event_bus.Event;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

/// A world, a registry and a bus, with a variable table on a `Game` entity.
const Fixture = struct {
    world: World,
    registry: ComponentRegistry,
    bus: event_bus.Bus,

    fn init() !Fixture {
        var self = Fixture{
            .world = World.init(allocator),
            .registry = ComponentRegistry.init(allocator),
            .bus = event_bus.Bus.init(allocator),
        };
        try components.registerBuiltins(&self.registry);
        const game = try self.world.createNamedEntity("Game");
        var table = components.Variables{};
        table.declare("coins").?.number = 0;
        try self.world.setComponent(game, components.Variables, table);
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.bus.deinit();
        self.registry.deinit();
        self.world.deinit();
    }

    fn context(self: *Fixture) reactions.Context {
        return .{ .world = &self.world, .registry = &self.registry, .bus = &self.bus };
    }

    /// A `Timer` on `entity` carrying exactly these rows (any component with a
    /// `reactions` table would do — the runner never names one).
    fn withRows(self: *Fixture, entity: u32, table: []const Row) !void {
        var timer = components.Timer{ .running = false };
        for (table, 0..) |entry, index| timer.reactions[index] = entry;
        timer.reaction_count = @intCast(table.len);
        try self.world.setComponent(entity, components.Timer, timer);
    }
};

fn row(on: event_bus.Kind, action: reactions.Action, target: []const u8, value: []const u8) Row {
    var out = Row{ .on = on, .do = action };
    @memcpy(out.target[0..target.len], target);
    out.target_len = @intCast(target.len);
    @memcpy(out.value[0..value.len], value);
    out.value_len = @intCast(value.len);
    return out;
}

test "a row matches its own event, and a custom row matches by name" {
    var plain = Row{ .on = .timer, .do = .destroy };
    var timer_event = Event{ .kind = .timer };
    var death_event = Event{ .kind = .death };
    try expect(plain.matches(&timer_event));
    try expect(!plain.matches(&death_event));

    var custom = Row{ .on = .custom, .do = .destroy };
    @memcpy(custom.event[0.."boom".len], "boom");
    custom.event_len = 4;
    var named = Event{ .kind = .custom };
    named.setName("boom");
    var other = Event{ .kind = .custom };
    other.setName("fizz");
    try expect(custom.matches(&named));
    try expect(!custom.matches(&other));
}

test "add_to_variable adds, and emits a variable event of its own" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const clock = try fixture.world.createNamedEntity("Clock");
    try fixture.withRows(clock, &.{row(.timer, .add_to_variable, "coins", "5")});

    var ctx = fixture.context();
    fixture.bus.beginFrame();
    fixture.bus.emitAbout(.timer, clock, event_bus.null_entity, 0);
    reactions.run(&ctx);

    try expectEqual(@as(?f64, 5), variables.getNumber(&fixture.world, "coins"));
    // The change is on the bus for a `variable` row (or `zigame.on`) to see.
    var saw_variable = false;
    for (fixture.bus.events()) |event| {
        if (event.kind == .variable and std.mem.eql(u8, event.name(), "coins")) saw_variable = true;
    }
    try expect(saw_variable);
}

test "a row naming a variable nothing declared changes nothing" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const clock = try fixture.world.createNamedEntity("Clock");
    try fixture.withRows(clock, &.{row(.timer, .add_to_variable, "coinz", "5")});

    var ctx = fixture.context();
    fixture.bus.beginFrame();
    fixture.bus.emitAbout(.timer, clock, event_bus.null_entity, 0);
    reactions.run(&ctx);

    try expectEqual(@as(?f64, 0), variables.getNumber(&fixture.world, "coins"));
    try expect(variables.getNumber(&fixture.world, "coinz") == null);
}

test "set_field writes any field type, here and on another entity" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cube = try fixture.world.createNamedEntity("Cube");
    try fixture.world.setComponent(cube, Transform, Transform.ident);
    try fixture.world.setComponent(cube, components.Spinner, .{});
    const hud = try fixture.world.createNamedEntity("Hud");
    try fixture.world.setComponent(hud, components.Label, .{});

    try fixture.withRows(cube, &.{
        row(.timer, .set_field, "Spinner.degrees_per_second", "45"),
        row(.timer, .set_field, "Spinner.enabled", "false"),
        row(.timer, .set_field, "Transform.position", "1, 2, 3"),
        row(.timer, .set_field, "Hud/Label.text", "hello"),
    });

    var ctx = fixture.context();
    fixture.bus.beginFrame();
    fixture.bus.emitAbout(.timer, cube, event_bus.null_entity, 0);
    reactions.run(&ctx);

    const spinner = fixture.world.getComponent(cube, components.Spinner).?;
    try expectEqual(@as(f32, 45), spinner.degrees_per_second);
    try expect(!spinner.enabled);
    try expectEqual(@as(f32, 2), fixture.world.getComponent(cube, Transform).?.position[1]);
    try expectEqualStrings("hello", fixture.world.getComponent(hud, components.Label).?.getText());
}

test "a number that no whole number is writes nothing, whoever typed it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const nest = try fixture.world.createNamedEntity("Nest");
    try fixture.world.setComponent(nest, components.Spawner, .{ .max_alive = 7 });
    try fixture.world.setComponent(nest, components.FightStage, .{ .fighter_a = nest });
    for ([_][]const u8{ "1e30", "-1e30", "9223372036854775808", "1e999", "nan" }) |typed| {
        try fixture.withRows(nest, &.{ row(.timer, .set_field, "Spawner.max_alive", typed), row(.timer, .set_field, "FightStage.fighter_a", "4294967296") });
        var ctx = fixture.context();
        fixture.bus.beginFrame();
        fixture.bus.emitAbout(.timer, nest, event_bus.null_entity, 0);
        reactions.run(&ctx);
        try expectEqual(@as(i64, 7), @as(i64, fixture.world.getComponent(nest, components.Spawner).?.max_alive));
        try expectEqual(nest, fixture.world.getComponent(nest, components.FightStage).?.fighter_a);
    }
}

test "enable and disable find whichever switch the component has" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cube = try fixture.world.createNamedEntity("Cube");
    try fixture.world.setComponent(cube, Transform, Transform.ident);
    try fixture.world.setComponent(cube, components.Spinner, .{});
    try fixture.world.setComponent(cube, components.MeshRenderer, .{});

    try fixture.withRows(cube, &.{
        row(.timer, .disable, "Spinner", ""),
        row(.timer, .disable, "MeshRenderer", ""),
    });

    var ctx = fixture.context();
    fixture.bus.beginFrame();
    fixture.bus.emitAbout(.timer, cube, event_bus.null_entity, 0);
    reactions.run(&ctx);

    try expect(!fixture.world.getComponent(cube, components.Spinner).?.enabled);
    // MeshRenderer has no `enabled`; `visible` is its switch.
    try expect(!fixture.world.getComponent(cube, components.MeshRenderer).?.visible);
}

test "destroy removes the source, and the rows after it do not run on freed bytes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const doomed = try fixture.world.createNamedEntity("Doomed");
    try fixture.withRows(doomed, &.{
        row(.death, .destroy, "", ""),
        row(.death, .add_to_variable, "coins", "1"),
    });

    var ctx = fixture.context();
    fixture.bus.beginFrame();
    fixture.bus.emitAbout(.death, doomed, event_bus.null_entity, 0);
    reactions.run(&ctx);

    try expect(!fixture.world.isAlive(doomed));
    // The row after the destroy is skipped: the entity it belonged to is gone.
    try expectEqual(@as(?f64, 0), variables.getNumber(&fixture.world, "coins"));
}

test "emit_event is delivered next frame, so a row cannot loop inside one tick" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const source = try fixture.world.createNamedEntity("Source");
    try fixture.withRows(source, &.{
        row(.timer, .emit_event, "again", ""),
        row(.custom, .add_to_variable, "coins", "1"),
    });

    var ctx = fixture.context();
    fixture.bus.beginFrame();
    fixture.bus.emitAbout(.timer, source, event_bus.null_entity, 0);
    reactions.run(&ctx);
    try expectEqual(@as(?f64, 0), variables.getNumber(&fixture.world, "coins"));

    // Next frame the custom event arrives and its row runs — once.
    fixture.bus.beginFrame();
    reactions.run(&ctx);
    try expectEqual(@as(?f64, 1), variables.getNumber(&fixture.world, "coins"));
}

test "what the rows make of a guess is a guess as well: the score at once, their own event a frame later" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const Heard = struct {
        guesses: usize = 0,
        others: usize = 0,

        fn hear(ctx: *anyopaque, event: *const Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (event.predicted) self.guesses += 1 else self.others += 1;
        }
    };
    var heard: Heard = .{};
    var ctx = fixture.context();
    ctx.watch = .{ .ctx = &heard, .call = Heard.hear };
    const coin = try fixture.world.createNamedEntity("Coin");
    try fixture.withRows(coin, &.{ row(.collect, .add_to_variable, "coins", "1"), row(.collect, .emit_event, "ding", "") });

    fixture.bus.beginFrame();
    fixture.bus.predicting = true;
    fixture.bus.emitAbout(.collect, coin, event_bus.null_entity, 1);
    fixture.bus.predicting = false;
    reactions.run(&ctx);
    try expectEqual(Heard{ .guesses = 2 }, heard);
    fixture.bus.beginFrame();
    reactions.run(&ctx);
    try expectEqual(Heard{ .guesses = 3 }, heard);

    // The same again, and this one did happen.
    fixture.bus.beginFrame();
    fixture.bus.emitAbout(.collect, coin, event_bus.null_entity, 1);
    reactions.run(&ctx);
    fixture.bus.beginFrame();
    reactions.run(&ctx);
    try expectEqual(Heard{ .guesses = 3, .others = 3 }, heard);
}

test "what an action says is answered in it, and what follows from that; the next frame only tells of it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const Told = struct {
        count: usize = 0,

        fn hear(ctx: *anyopaque, _: *const Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
        }
    };
    var told = Told{};
    var ctx = fixture.context();
    ctx.watch = .{ .ctx = &told, .call = Told.hear };
    const game = fixture.world.entitiesWith(components.Variables)[0];
    _ = fixture.world.getComponentMut(game, components.Variables).?.declare("changes").?;
    var rows = [_]Row{ row(.custom, .add_to_variable, "coins", "1"), row(.custom, .emit_event, "echo", ""), row(.custom, .add_to_variable, "coins", "10"), row(.variable, .add_to_variable, "changes", "1") };
    for (rows[0..3], [_][]const u8{ "shout", "shout", "echo" }) |*one, name| {
        @memcpy(one.event[0..name.len], name);
        one.event_len = @intCast(name.len);
    }
    @memcpy(rows[3].event[0.."coins".len], "coins");
    rows[3].event_len = "coins".len;
    try fixture.withRows(game, &rows);

    // One said before the action waits for its frame, as ever.
    fixture.bus.emitAbout(.timer, game, event_bus.null_entity, 0);
    fixture.bus.emitNextFrame(.{ .kind = .timer, .source = game });
    const from = fixture.bus.waiting().len;
    var shout = Event{ .kind = .custom, .source = game };
    shout.setName("shout");
    fixture.bus.emitNextFrame(shout);
    reactions.answerSaid(&ctx, from);
    try expectEqual([3]f64{ 11, 2, 0 }, [3]f64{ numberOf(&fixture, "coins"), numberOf(&fixture, "changes"), @floatFromInt(told.count) });
    try expectEqual(@as(usize, 1), fixture.bus.events().len);
    // The timer, the shout, its echo and four changes, each told once.
    fixture.bus.beginFrame();
    reactions.run(&ctx);
    try expectEqual([3]f64{ 11, 2, 7 }, [3]f64{ numberOf(&fixture, "coins"), numberOf(&fixture, "changes"), @floatFromInt(told.count) });
}

fn numberOf(fixture: *Fixture, name: []const u8) f64 {
    return components.variables_mod.getNumber(&fixture.world, name).?;
}

test "two rows that answer each other for ever fill no action: the rest waits for the frames that come" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var ctx = fixture.context();
    const hero = try fixture.world.createNamedEntity("Hero");
    var rows = [_]Row{ row(.custom, .emit_event, "pong", ""), row(.custom, .emit_event, "ping", "") };
    for (&rows, [_][]const u8{ "ping", "pong" }) |*one, name| {
        @memcpy(one.event[0..name.len], name);
        one.event_len = @intCast(name.len);
    }
    try fixture.withRows(hero, &rows);
    var ping = Event{ .kind = .custom, .source = hero };
    ping.setName("ping");
    fixture.bus.emitNextFrame(ping);
    reactions.answerSaid(&ctx, 0);
    const waiting = fixture.bus.waiting();
    try expectEqual(reactions.max_said + 1, waiting.len);
    for (waiting, 0..) |*event, index| try expectEqual(index < reactions.max_said, event.answered);
    fixture.bus.beginFrame();
    reactions.run(&ctx);
    try expectEqual(@as(usize, 1), fixture.bus.waiting().len);
}

test "load_scene leaves a request for the host, it does not load anything itself" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const finish = try fixture.world.createNamedEntity("Finish");
    try fixture.withRows(finish, &.{row(.enter, .load_scene, "scenes/win.json", "")});

    var ctx = fixture.context();
    try expect(ctx.requestedScene() == null);
    fixture.bus.beginFrame();
    fixture.bus.emitAbout(.enter, finish, event_bus.null_entity, 0);
    reactions.run(&ctx);

    try expectEqualStrings("scenes/win.json", ctx.requestedScene().?);
    ctx.clearScene();
    try expect(ctx.requestedScene() == null);
}

test "show_text writes a Label, and play_sound reaches the host's mixer" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const hud = try fixture.world.createNamedEntity("Hud");
    try fixture.world.setComponent(hud, components.Label, .{});
    const source = try fixture.world.createNamedEntity("Source");
    try fixture.withRows(source, &.{
        row(.collect, .show_text, "Hud", "You win!"),
        row(.collect, .play_sound, "assets/coin.wav", "0.5"),
    });

    const Heard = struct {
        var clip: [64]u8 = @splat(0);
        var clip_len: usize = 0;
        var volume: f32 = 0;
        fn play(_: *anyopaque, path: []const u8, level: f32) void {
            @memcpy(clip[0..path.len], path);
            clip_len = path.len;
            volume = level;
        }
    };
    var ctx = fixture.context();
    var nothing: u8 = 0;
    ctx.sound = .{ .ctx = @ptrCast(&nothing), .call = Heard.play };

    fixture.bus.beginFrame();
    fixture.bus.emitAbout(.collect, source, event_bus.null_entity, 0);
    reactions.run(&ctx);

    try expectEqualStrings("You win!", fixture.world.getComponent(hud, components.Label).?.getText());
    try expectEqualStrings("assets/coin.wav", Heard.clip[0..Heard.clip_len]);
    try expectEqual(@as(f32, 0.5), Heard.volume);
}

test "the rows table is the same shape wherever it is declared" {
    for ([_]*const @TypeOf(components.timer_meta){
        &components.timer_meta,
        &components.lifetime_meta,
        &components.trigger_meta,
        &components.collectible_meta,
    }) |meta| {
        const table = meta.rowTable("reactions") orelse return error.NoReactions;
        try expectEqual(reactions.capacity, table.capacity);
        try expectEqual(@sizeOf(Row), table.stride);
        try expectEqual(@as(usize, 5), table.fields.len);
        for (table.fields) |field| try expect(field.tooltip.len > 0);
    }
}

test "play_timeline starts the time line its target names, stop and skip act on it, and an unknown one is made to play its file" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    const film = try world.createNamedEntity("Opening");
    try world.setComponent(film, components.Timeline, .{});
    const gate = try world.createNamedEntity("Gate");
    const steps = [_]struct { do: reactions.Action, state: components.timeline_mod.State, skipping: bool }{
        .{ .do = .play_timeline, .state = .playing, .skipping = false },
        .{ .do = .skip_timeline, .state = .playing, .skipping = true },
        .{ .do = .stop_timeline, .state = .stopped, .skipping = true },
    };
    for (steps) |step| {
        try fixture.withRows(gate, &.{row(.enter, step.do, "Opening", "")});
        var ctx = fixture.context();
        fixture.bus.beginFrame();
        fixture.bus.emitAbout(.enter, gate, event_bus.null_entity, 0);
        reactions.run(&ctx);
        const line = world.getComponent(film, components.Timeline).?;
        try expect(line.state == step.state and line.skipping == step.skipping);
    }
    // With no target it is this entity's own; a name nobody has is a file.
    try fixture.withRows(gate, &.{ row(.enter, .play_timeline, "", ""), row(.enter, .play_timeline, "ending", ""), row(.enter, .stop_timeline, "nothing", "") });
    try world.setComponent(gate, components.Timeline, .{});
    var ctx = fixture.context();
    fixture.bus.beginFrame();
    fixture.bus.emitAbout(.enter, gate, event_bus.null_entity, 0);
    reactions.run(&ctx);
    try expect(world.getComponent(gate, components.Timeline).?.state == .playing);
    try expectEqual(@as(usize, 3), world.entitiesWith(components.Timeline).len);
    const ending = @import("../story/timeline_control.zig").find(world, "ending").?;
    try expectEqualStrings("timelines/ending.timeline.json", world.getComponent(ending, components.Timeline).?.getFile());
    try expect(world.getComponent(ending, components.Timeline).?.state == .playing);
}

test "start_talk starts the conversation its target names, or this entity's own, and stop_talk ends it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    const guard = try world.createNamedEntity("Guard");
    try world.setComponent(guard, components.Talk, .{});
    try fixture.withRows(guard, &.{ row(.enter, .start_talk, "", ""), row(.enter, .start_talk, "harbour", ""), row(.exit, .stop_talk, "Guard", ""), row(.exit, .stop_talk, "nobody", "") });
    var ctx = fixture.context();
    fixture.bus.beginFrame();
    fixture.bus.emitAbout(.enter, guard, event_bus.null_entity, 0);
    reactions.run(&ctx);
    const talk = world.getComponent(guard, components.Talk).?;
    try expectEqual(components.talk_mod.State.on, talk.state);
    // A name nobody has is a file: whoever says it is made.
    try expectEqual(@as(usize, 2), world.entitiesWith(components.Talk).len);
    const harbour = @import("../story/talk_control.zig").find(world, "harbour").?;
    try expectEqualStrings("talks/harbour.talk.json", world.getComponent(harbour, components.Talk).?.getFile());
    // Spoken to again it goes on where it is.
    world.getComponentMut(guard, components.Talk).?.line = 4;
    fixture.bus.beginFrame();
    fixture.bus.emitAbout(.enter, guard, event_bus.null_entity, 0);
    reactions.run(&ctx);
    try expectEqual(@as(i32, 4), world.getComponent(guard, components.Talk).?.line);
    fixture.bus.beginFrame();
    fixture.bus.emitAbout(.exit, guard, event_bus.null_entity, 0);
    reactions.run(&ctx);
    try expectEqual(components.talk_mod.State.off, world.getComponent(guard, components.Talk).?.state);
    try expectEqual(@as(usize, 2), world.entitiesWith(components.Talk).len);
}

test "start_quest asks for the quest its target names, by its file's name or its path" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    const quests_mod = components.quests_mod;
    const guard = try world.createNamedEntity("Guard");
    try fixture.withRows(guard, &.{ row(.enter, .start_quest, "harbour", ""), row(.enter, .start_quest, "quests/lamp.quest.json", ""), row(.enter, .start_quest, "", "") });
    var ctx = fixture.context();
    fixture.bus.beginFrame();
    fixture.bus.emitAbout(.enter, guard, event_bus.null_entity, 0);
    reactions.run(&ctx);
    const quests = quests_mod.table(world).?;
    try expectEqual(@as(usize, 2), quests.all().len);
    try expectEqualStrings("lamp", quests.quests[1].getName());
    for (quests.all()) |*quest| try expectEqual(quests_mod.Wish.start, quest.wish);
}
