//! State sync end to end on a small physics game (`state_sync_test_project`):
//! the input message's bytes, the host's input delay, the authority rule on a
//! client's world, and whole matches through the simulated network — every
//! snapshot a client read equal to what the host sent, the host's frames
//! reproducing its digest in a fresh Session, predicted players corrected by
//! a few centimetres, entities spawned and despawned on every client.
const std = @import("std");
const state_sync = @import("state_sync.zig");
const sim_harness = @import("sim_harness.zig");
const quantize = @import("quantize.zig");
const replication = @import("replication.zig");
const test_project = @import("state_sync_test_project.zig");
const input_frame_mod = @import("input_frame.zig");
const components = @import("../components/mod.zig");
const component_registry = @import("../ecs/component_registry.zig");
const world_mod = @import("../ecs/world.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

test "an input message carries its frames and acknowledgements, and a bad one is Malformed" {
    const shape = input_frame_mod.Shape{};
    const third = input_frame_mod.InputFrame{ .buttons = 4, .axes = .{ 100, -5, 0, 0, 0, 0, 0, 0 } };
    var frames: [3 * input_frame_mod.wire_len]u8 = @splat(0);
    shape.encode(&.{.{ .buttons = 1 }}, frames[0..24]);
    shape.encode(&.{third}, frames[48..72]);
    var message = state_sync.InputMessage{ .newest_tick = 40, .ack_newest = 7, .ack_mask = 0b1011, .count = 3, .frames = &frames };
    message.view_lags[2] = 9;
    var buffer: [state_sync.inputMessageMax(.{})]u8 = undefined;
    const bytes = message.encode(&buffer);
    const back = try state_sync.InputMessage.decode(bytes, shape);
    try expectEqual(@as(u64, 40), back.newest_tick);
    try expectEqual(@as(usize, 3), back.count);
    var page: [1]input_frame_mod.InputFrame = undefined;
    try shape.decode(back.frameBytes(2), &page);
    try expect(page[0].eql(third));
    try expectEqual(@as(?u32, 7), back.ack_newest);
    try expectEqual(@as(u32, 0b1011), back.ack_mask);
    try expectEqual(@as(u8, 9), back.view_lags[2]);
    try expectError(error.Malformed, state_sync.InputMessage.decode(bytes[0 .. bytes.len - 1], shape));
    var lying = buffer;
    lying[8] = 13;
    try expectError(error.Malformed, state_sync.InputMessage.decode(lying[0..bytes.len], shape));
    // No acknowledgement yet is its own value.
    const empty: [input_frame_mod.wire_len]u8 = @splat(0);
    const none = try state_sync.InputMessage.decode((state_sync.InputMessage{ .newest_tick = 0, .count = 1, .frames = &empty }).encode(&buffer), shape);
    try expectEqual(@as(?u32, null), none.ack_newest);
}

test "a client's frames are its map's own length: another map's length, or a bit past this map's actions, is refused" {
    // 200 actions: 198 digital (the menu's eight among them) and 10 axes.
    const mine = input_frame_mod.Shape{ .buttons = 198, .axes = 10 };
    var frames: [2 * 45]u8 = @splat(0);
    var pressed: [4]input_frame_mod.InputFrame = @splat(.{});
    pressed[2].buttons = 1 << 22;
    pressed[1].axes[1] = 7;
    mine.encode(&pressed, frames[45..90]);
    var buffer: [state_sync.inputMessageMax(mine)]u8 = undefined;
    const bytes = (state_sync.InputMessage{ .newest_tick = 9, .count = 2, .frames = &frames, .shape = mine }).encode(&buffer);
    try expectEqual(state_sync.input_header_len + 2 * 46, bytes.len);
    const back = try state_sync.InputMessage.decode(bytes, mine);
    var read: [4]input_frame_mod.InputFrame = undefined;
    try mine.decode(back.frameBytes(1), &read);
    try expect(input_frame_mod.eqlPages(&pressed, &read));
    // A map of 20 actions reads another length: refused, both ways.
    const theirs = input_frame_mod.Shape{ .buttons = 24, .axes = 4 };
    try expectError(error.Malformed, state_sync.InputMessage.decode(bytes, theirs));
    var small: [2 * 11]u8 = @splat(0);
    var small_buffer: [state_sync.inputMessageMax(theirs)]u8 = undefined;
    const short = (state_sync.InputMessage{ .newest_tick = 9, .count = 2, .frames = &small, .shape = theirs }).encode(&small_buffer);
    _ = try state_sync.InputMessage.decode(short, theirs);
    try expectError(error.Malformed, state_sync.InputMessage.decode(short, mine));
    // A press of a 199th digital action this map has not got.
    var past = buffer;
    past[9 + 45 + 24] |= 0x40;
    try expectError(error.Malformed, state_sync.InputMessage.decode(past[0..bytes.len], mine));
}

test "the host's input buffer covers both ways' jitter" {
    // 20 ms of jitter either way: 40 ms is 3 ticks, plus two.
    try expectEqual(@as(u32, 5), state_sync.Host.bufferFor(20));
    try expectEqual(@as(u32, 2), state_sync.Host.bufferFor(0));
}

test "on a client, what is not its own keeps only what draws it and what it collides with" {
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, components.Transform, .{});
    try world.setComponent(crate, components.MeshRenderer, .{});
    try world.setComponent(crate, components.RigidBody, .{ .motion = .dynamic });
    try world.setComponent(crate, components.Collider, .{});
    try world.setComponent(crate, components.Lifetime, .{});
    try world.setComponent(crate, components.ActiveRagdoll, .{});
    try world.setComponent(crate, components.Grab, .{});
    try world.setComponent(crate, components.Breakable, .{ .threshold = 5 });
    try world.setComponent(crate, components.ScriptComponent, .{});
    try world.setComponent(crate, components.PlayerSlot, .{ .slot = 2 });
    try world.setComponent(crate, components.Replicated, .{});
    try world.setComponent(crate, components.NavAgent, .{});
    try world.setComponent(crate, components.NavArea, .{});
    try world.setComponent(crate, components.NavLink, .{});
    state_sync.stripForClient(&world, &registry, crate, true, null);
    try expect(world.getComponent(crate, components.MeshRenderer) != null);
    try expect(world.getComponent(crate, components.Collider) != null);
    try expect(world.getComponent(crate, components.Replicated) != null);
    try expect(world.getComponent(crate, components.PlayerSlot) != null);
    try expect(world.getComponent(crate, components.RigidBody).?.motion == .kinematic);
    try expect(world.getComponent(crate, components.RigidBody).?.is_trigger);
    try expect(!world.getComponent(crate, components.ScriptComponent).?.enabled);
    try expect(world.getComponent(crate, components.Lifetime) == null);
    try expect(world.getComponent(crate, components.ActiveRagdoll) == null);
    try expect(world.getComponent(crate, components.Grab) == null);
    try expect(world.getComponent(crate, components.Breakable).?.threshold > 1e8);
    // The host walks it; what the level says about its ground stays.
    try expect(world.getComponent(crate, components.NavAgent) == null);
    try expect(world.getComponent(crate, components.NavArea) != null);
    try expect(world.getComponent(crate, components.NavLink) != null);
    // A picture's pages are turned on every machine; what follows from the last
    // one is the host's.
    const torch = try world.createNamedEntity("Torch");
    try world.setComponent(torch, components.SpriteAnimator, .{ .reaction_count = 1 });
    state_sync.stripForClient(&world, &registry, torch, false, null);
    try expectEqual(@as(u8, 0), world.getComponent(torch, components.SpriteAnimator).?.reaction_count);
    // Who owns what: an entity's own slot, or its nearest ancestor's.
    const hand = try world.createNamedEntity("Hand");
    try world.setParent(hand, crate);
    try expectEqual(@as(u8, 2), state_sync.ownerSlot(&world, hand));
    try expectEqual(@as(u8, 0), state_sync.ownerSlot(&world, try world.createEntity()));
}

fn runMatch(options: sim_harness.Options) !sim_harness.Report {
    var project = try test_project.create();
    defer project.deinit();
    return sim_harness.run(allocator, std.testing.io, project.root, options);
}

fn printReport(report: *const sim_harness.Report) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    std.debug.print("{s}", .{out.written()});
}

test "three peers at 60 ms with loss: every snapshot a client read is the host's, and the host's frames replay its digest" {
    var report = try runMatch(.{
        .model = .state_sync,
        .peers = 3,
        .ticks = 600,
        .conditions = .{ .latency_ms = 60, .jitter_ms = 10, .loss_percent = 3, .duplicate_percent = 1, .reorder_percent = 2 },
        .input_rate = 0.2,
        .seed = 9,
        .verify_replay = true,
    });
    defer report.deinit(allocator);
    try printReport(&report);
    try expect(report.refusal == null);
    try expect(report.in_sync);
    try expectEqual(@as(u64, 600), report.replay_ticks_compared);
    try expect(report.replay_first_mismatch == null);
    try expect(report.peers[0].snapshots_sent > 500);
    for (report.peers[1..]) |client| {
        try expect(client.snapshots_checked > 200);
        try expectEqual(@as(u64, 0), client.entries_mismatched);
        try expect(client.entries_decoded > 500);
        try expect(client.corrections > 100);
        try expect(client.correction_max_cm < 10);
        try expect(client.interpolation_ms > 80 and client.interpolation_ms < 160);
        // The ball the host dropped, and took away.
        try expectEqual(@as(u64, 1), client.spawns);
        try expectEqual(@as(u64, 1), client.despawns);
    }
    // The JSON says the same.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeJson(&out.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
    defer parsed.deinit();
    try expectEqual(@as(i64, 600), parsed.value.object.get("replay_ticks_compared").?.integer);
    try expect(parsed.value.object.get("peers").?.array.items[1].object.get("correction_max_cm") != null);
}

/// Follows three sprites on the client: how many of their cells it saw, and
/// whether all of them were of the clip the host has them play.
const Pages = struct {
    const names = [_][]const u8{ "Torch", "Guard", "Dial" };
    seen: [names.len]std.StaticBitSet(16) = @splat(.empty),
    gone: bool = false,

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *@import("../ops/ops.zig").Session, _: *@import("driver.zig").Driver) void {
        const self: *Pages = @ptrCast(@alignCast(ctx));
        if (slot != 2 or tick < 120) return;
        for (names, &self.seen) |name, *cells| {
            const entity = session.findEntityByName(name) orelse {
                self.gone = true;
                continue;
            };
            cells.set(session.world.getComponent(entity, components.Sprite).?.frame);
        }
    }
};

test "on a client the sprites go on: a torch by itself, a guard by the state it is sent, a dial by the cell the host turns" {
    const clips = "\"clips\":[{\"name\":\"idle\",\"first\":0,\"count\":4,\"fps\":10},{\"name\":\"run\",\"first\":8,\"count\":4,\"fps\":10}]";
    const torch = "{\"Transform\":{},\"Sprite\":{\"frames\":[8,2]},\"SpriteAnimator\":{" ++ clips ++ ",\"reactions\":[{\"on\":\"clip_end\",\"do\":\"emit_event\",\"target\":\"burnt\"}]}}";
    const guard = "{\"Transform\":{},\"Sprite\":{\"frames\":[8,2]},\"SpriteAnimator\":{" ++ clips ++ "},\"Script\":{\"path\":\"scripts/guard.lua\"},\"Replicated\":{\"fields\":\"SpriteAnimator.state\"}}";
    const dial = "{\"Transform\":{},\"Sprite\":{\"frames\":[8,2]},\"SpriteAnimator\":{" ++ clips ++ "},\"Script\":{\"path\":\"scripts/dial.lua\"},\"Replicated\":{\"fields\":\"Sprite.frame\"}}";
    var project = try @import("state_sync_test_project.zig").createWith(.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .extra = &.{ .{ .name = "Torch", .json = torch }, .{ .name = "Guard", .json = guard }, .{ .name = "Dial", .json = dial } },
        .files = &.{
            .{ "scripts/guard.lua", "function on_start(self) self:set(\"SpriteAnimator\", { state = \"run\" }) end" },
            .{ "scripts/dial.lua", "function on_start(self) self:set(\"SpriteAnimator\", { playing = false }) self:set(\"Sprite\", { frame = 15 }) end" },
        },
    });
    defer project.deinit();
    var pages: Pages = .{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 2,
        .ticks = 240,
        .conditions = .{ .latency_ms = 40, .jitter_ms = 5 },
        .seed = 4,
        .watch = .{ .ctx = &pages, .call = Pages.watch },
    });
    defer report.deinit(allocator);
    try expect(report.in_sync);
    try expect(!pages.gone);
    const cells = [_]usize{ pages.seen[0].mask, pages.seen[1].mask, pages.seen[2].mask };
    std.debug.print("cells seen on the client: torch {b}, guard {b}, dial {b}\n", .{ cells[0], cells[1], cells[2] });
    try expectEqual([_]usize{ 0b1111, 0b1111 << 8, 1 << 15 }, cells);
}

/// Two of each kind, 4 m apart on x and otherwise alike on the host. Of the
/// first only the `Transform` is sent, of the second a field of the behaviour
/// that moves it too.
const Twins = struct {
    const kinds = [_][]const u8{ "Lift", "Guard", "Shell" };
    /// The furthest one was from where its twin has it, on the host and on the
    /// client.
    apart: [2][kinds.len]f32 = @splat(@splat(0)),
    /// The most the second dummy's health was under the first's.
    hurt: [2]f32 = @splat(0),
    copies: [2]usize = @splat(0),
    /// How far the third lift, whose place is not sent, went from its middle.
    swung: [2]f32 = @splat(0),

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *@import("../ops/ops.zig").Session, _: *@import("driver.zig").Driver) void {
        const self: *Twins = @ptrCast(@alignCast(ctx));
        if (tick < 120) return;
        const side = slot - 1;
        const third = session.world.getComponent(named(session, "Lift", 3) orelse return, components.Transform).?.position;
        self.swung[side] = @max(self.swung[side], @abs(third[1] - 4));
        for (kinds, &self.apart[side]) |kind, *apart| {
            var places: [2][3]f32 = undefined;
            for (&places, 1..) |*place, number| {
                const at = session.world.getComponent(named(session, kind, number) orelse return, components.Transform).?.position;
                place.* = .{ at[0], at[1], at[2] };
            }
            places[1][0] -= 4;
            apart.* = @max(apart.*, @import("state_sync_client.zig").distance(places[0], places[1]));
        }
        var health: [2]f32 = undefined;
        for (&health, 1..) |*left, number| left.* = session.world.getComponent(named(session, "Dummy", number) orelse return, components.Health).?.current;
        self.hurt[side] = @max(self.hurt[side], health[0] - health[1]);
        self.copies[side] = 0;
        for (session.world.entitiesWith(components.Tag)) |entity| {
            self.copies[side] += @intFromBool(std.mem.eql(u8, session.world.getComponent(entity, components.Tag).?.slice(), "wasp"));
        }
    }

    fn named(session: *@import("../ops/ops.zig").Session, kind: []const u8, number: usize) ?u32 {
        var buffer: [16]u8 = undefined;
        return session.findEntityByName(std.fmt.bufPrint(&buffer, "{s} {d}", .{ kind, number }) catch return null);
    }
};

test "a behaviour that Replicated.fields names is worked by the host alone: a lift, a trap, a walker, a shell and a nest are on the client as the host has them" {
    const Extra = @import("state_sync_test_project.zig").Extra;
    const lift = "\"Mover\":{\"mode\":\"oscillate\",\"amplitude\":2,\"period\":4},\"Replicated\":{\"fields\":\"Transform";
    const guard = "\"CharacterBody\":{},\"Script\":{\"path\":\"scripts/pacer.lua\"},\"Replicated\":{\"fields\":\"Transform";
    const shell = "\"Projectile\":{\"speed\":1,\"lifetime\":600},\"Replicated\":{\"fields\":\"Transform";
    const trap = "\"Hitbox\":{},\"Damage\":{\"amount\":1},\"Replicated\":{\"fields\":\"Transform";
    const dummy = "\"Health\":{\"current\":1000,\"max\":1000,\"invulnerable\":0},\"Replicated\":{\"fields\":\"Transform,Health.current\"}}";
    var project = try @import("state_sync_test_project.zig").createWith(.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .extra = &[_]Extra{
            .{ .name = "Lift 1", .json = "{\"Transform\":{\"position\":[10,4,10]}," ++ lift ++ "\"}}" },
            .{ .name = "Lift 2", .json = "{\"Transform\":{\"position\":[14,4,10]}," ++ lift ++ ",Mover.amplitude\"}}" },
            .{ .name = "Lift 3", .json = "{\"Transform\":{\"position\":[18,4,10]},\"Mover\":{\"mode\":\"oscillate\",\"amplitude\":2,\"period\":4},\"Replicated\":{\"fields\":\"Mover\"}}" },
            .{ .name = "Guard 1", .json = "{\"Transform\":{\"position\":[-8,0.9,6]}," ++ guard ++ "\"}}" },
            .{ .name = "Guard 2", .json = "{\"Transform\":{\"position\":[-4,0.9,6]}," ++ guard ++ ",CharacterBody.height\"}}" },
            .{ .name = "Shell 1", .json = "{\"Transform\":{\"position\":[10,9,0]}," ++ shell ++ "\"}}" },
            .{ .name = "Shell 2", .json = "{\"Transform\":{\"position\":[14,9,0]}," ++ shell ++ ",Projectile.damage\"}}" },
            .{ .name = "Dummy 1", .json = "{\"Transform\":{\"position\":[10,1,-10]}," ++ dummy },
            .{ .name = "Dummy 2", .json = "{\"Transform\":{\"position\":[14,1,-10]}," ++ dummy },
            .{ .name = "Trap 1", .json = "{\"Transform\":{\"position\":[10,1,-10]}," ++ trap ++ "\"}}" },
            .{ .name = "Trap 2", .json = "{\"Transform\":{\"position\":[14,1,-10]}," ++ trap ++ ",Hitbox.enabled,Damage.amount\"}}" },
            .{ .name = "Nest", .json = "{\"Transform\":{},\"Spawner\":{\"prefab_path\":\"prefabs/wasp.json\",\"interval\":0.5,\"max_alive\":40},\"Replicated\":{\"fields\":\"Transform,Spawner.count\"}}" },
        },
        .files = &.{
            .{ "scripts/pacer.lua", "function on_start(self) self.t = 0 end function on_update(self, dt) self.t = self.t + dt zigame.physics.move(self.id, { x = (self.t % 3) < 1.5 and 2 or -2, y = 0, z = 0 }) end" },
            .{ "prefabs/wasp.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Wasp\",\"components\":{\"Transform\":{},\"Tag\":{\"value\":\"wasp\"}}}]}" },
        },
    });
    defer project.deinit();
    var twins: Twins = .{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 2,
        .ticks = 360,
        .conditions = .{ .latency_ms = 75, .jitter_ms = 15 },
        .seed = 4,
        .watch = .{ .ctx = &twins, .call = Twins.watch },
    });
    defer report.deinit(allocator);
    std.debug.print("twins apart, m (lift, guard, shell): {any} on the host, {any} on the client; health of the second under the first's: {any}; copies {any}; the third lift swings {any}\n", .{ twins.apart[0], twins.apart[1], twins.hurt, twins.copies, twins.swung });
    try expect(report.in_sync);
    // The shell is a tick ahead on the client.
    for (twins.apart) |side| for (side) |apart| try expect(apart < 0.02);
    try expectEqual([_]f32{ 0, 0 }, twins.hurt);
    // One whose place is not sent goes by each machine's own clock, which
    // `zigame check` warns of (`project/net_check.zig`, its `rules`).
    for (twins.swung) |swung| try expect(swung > 1.9);
    try expect(twins.copies[0] >= 8);
    try expectEqual(@as(usize, 0), twins.copies[1]);
}

/// Where the second player is after each tick, on its own machine and on the
/// host's.
const Steps = struct {
    const Row = [2]?[3]f32;
    rows: [600]Row = @splat(.{ null, null }),

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *@import("../ops/ops.zig").Session, _: *@import("driver.zig").Driver) void {
        const self: *Steps = @ptrCast(@alignCast(ctx));
        if (tick >= self.rows.len) return;
        const at = session.world.getComponent(session.findEntityByName("Two") orelse return, components.Transform).?.position;
        self.rows[@intCast(tick)][slot - 1] = .{ at[0], at[1], at[2] };
    }
};

test "a client's own player that walks and jumps, a CharacterBody, does what its keys say in the same tick as on the host" {
    var project = try test_project.createWith(.{ .players = 2, .crates = 0, .dropper = false, .walkers = true });
    defer project.deinit();
    var steps: Steps = .{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 2,
        .ticks = 600,
        .conditions = .{ .latency_ms = 75, .jitter_ms = 15 },
        .input_rate = 0.2,
        .seed = 9,
        .watch = .{ .ctx = &steps, .call = Steps.watch },
    });
    defer report.deinit(allocator);
    var compared: u32 = 0;
    var elsewhere: u32 = 0;
    var furthest: f32 = 0;
    var highest: f32 = 0;
    for (steps.rows) |row| {
        const there = row[0] orelse continue;
        const here = row[1] orelse continue;
        const apart = @import("state_sync_client.zig").distance(there, here);
        compared += 1;
        elsewhere += @intFromBool(apart > 0.02);
        furthest = @max(furthest, apart);
        highest = @max(highest, here[1]);
    }
    const client = &report.peers[1];
    std.debug.print("a walking client's own player: elsewhere than on the host in {d} of {d} ticks, {d:.3} m at most; corrections {d:.2} cm on average, {d:.2} at most; it jumped to {d:.2} m\n", .{ elsewhere, compared, furthest, client.correction_mean_cm, client.correction_max_cm, highest });
    try expect(report.in_sync);
    try expect(compared > 500 and highest > 1);
    try expectEqual(@as(u32, 0), elsewhere);
    try expect(client.correction_max_cm < 1);
}

/// The second player, the box beside it, a statue and somebody who walks about,
/// which the host puts 12 m further on z in one tick, as each machine shows them.
const Jump = struct {
    const names = [_][]const u8{ "Two", "Box", "Statue", "Guard" };
    /// Frames in which each stood somewhere on the way, and where it is now.
    on_the_way: [2][names.len]u32 = @splat(@splat(0)),
    at: [2][names.len]f32 = @splat(@splat(0)),

    /// One step, so that the script stops walking its player in a circle.
    fn drive(_: *anyopaque, _: u8, tick: u64, session: *@import("../ops/ops.zig").Session) ?input_frame_mod.InputFrame {
        const right = input_frame_mod.InputFrame.buttonIndex(&session.input_map, "right") orelse return null;
        return if (tick < 3) .{ .buttons = @as(u64, 1) << right } else .{};
    }

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *@import("../ops/ops.zig").Session, _: *@import("driver.zig").Driver) void {
        const self: *Jump = @ptrCast(@alignCast(ctx));
        for (names, &self.at[slot - 1], &self.on_the_way[slot - 1]) |name, *at, *on_the_way| {
            const entity = session.findEntityByName(name) orelse continue;
            at.* = session.world.getComponent(entity, components.Transform).?.position[2];
            on_the_way.* += @intFromBool(at.* > 1 and at.* < 11);
        }
    }
};

test "what the host puts far away is there at once on a client's screen, its own player and what it stood beside too: nothing slides there" {
    var project = try test_project.createWith(.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .extra = &.{
            .{ .name = "Box", .json = "{\"Transform\":{\"position\":[1.1,0.25,0],\"scale\":[0.5,0.5,0.5]},\"RigidBody\":{},\"Collider\":{\"shape\":\"box\",\"size\":[0.25,0.25,0.25]},\"Replicated\":{}}" },
            .{ .name = "Statue", .json = "{\"Transform\":{\"position\":[-6,1,0]},\"Replicated\":{}}" },
            .{ .name = "Guard", .json = "{\"Transform\":{\"position\":[-12,0.9,0]},\"CharacterBody\":{},\"Script\":{\"path\":\"scripts/guard.lua\"},\"Replicated\":{}}" },
            .{ .name = "Portal", .json = "{\"Script\":{\"path\":\"scripts/portal.lua\"}}" },
        },
        .files = &.{
            .{ "scripts/guard.lua", "function on_start(self) self.t = 0 end function on_update(self, dt) self.t = self.t + dt zigame.physics.move(self.id, { x = (self.t % 3) < 1.5 and 2 or -2, y = 0, z = 0 }) end" },
            .{
                "scripts/portal.lua",
                \\function on_start(self) self.ticks = 0 end
                \\function on_update(self, dt)
                \\  self.ticks = self.ticks + 1
                \\  if self.ticks % 180 ~= 0 then return end
                \\  local way = self.ticks % 360 == 0 and -12 or 12
                \\  for _, name in ipairs({ "Two", "Box", "Guard" }) do
                \\    local thing = zigame.world.find(name)
                \\    local at = thing:get("Transform").position
                \\    zigame.physics.teleport(thing, { x = at.x, y = at.y, z = at.z + way })
                \\  end
                \\  local statue = zigame.world.find("Statue")
                \\  local at = statue:get("Transform").position
                \\  statue:set_position(at.x, at.y, at.z + way)
                \\end
            },
        },
    });
    defer project.deinit();
    var jump: Jump = .{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 2,
        .ticks = 1500,
        .conditions = .{ .latency_ms = 75, .jitter_ms = 15, .loss_percent = 20 },
        .seed = 4,
        .drive = .{ .ctx = &jump, .call = Jump.drive },
        .watch = .{ .ctx = &jump, .call = Jump.watch },
    });
    defer report.deinit(allocator);
    std.debug.print("put 12 m away eight times: frames on the way (own player, box, statue, guard) {any} on the host, {any} on the client; at the end {any} and {any}\n", .{ jump.on_the_way[0], jump.on_the_way[1], jump.at[0], jump.at[1] });
    try expect(report.in_sync);
    try expectEqual([_]u32{ 0, 0, 0, 0 }, jump.on_the_way[0]);
    try expectEqual([_]u32{ 0, 0, 0, 0 }, jump.on_the_way[1]);
    for (jump.at[0], jump.at[1]) |there, here| {
        try expect(@abs(there) < 1);
        try std.testing.expectApproxEqAbs(there, here, 0.05);
    }
}

/// How low and how high two people who stay where they are stand, as each
/// machine shows them: the host's player, who jumps every two seconds, and a
/// guard who never does anything.
const Stand = struct {
    const names = [_][]const u8{ "One", "Guard" };
    lowest: [2][names.len]f32 = @splat(@splat(100)),
    highest: [2][names.len]f32 = @splat(@splat(-100)),

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *@import("../ops/ops.zig").Session) ?input_frame_mod.InputFrame {
        const jump = input_frame_mod.InputFrame.buttonIndex(&session.input_map, "jump") orelse return null;
        return if (slot == 1 and tick % 120 > 100 and tick % 120 < 104) .{ .buttons = @as(u64, 1) << jump } else .{};
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *@import("../ops/ops.zig").Session, _: *@import("driver.zig").Driver) void {
        const self: *Stand = @ptrCast(@alignCast(ctx));
        if (tick < 60) return;
        for (names, &self.lowest[slot - 1], &self.highest[slot - 1]) |name, *lowest, *highest| {
            const entity = session.findEntityByName(name) orelse continue;
            const height = session.world.getComponent(entity, components.Transform).?.position[1];
            lowest.* = @min(lowest.*, height);
            highest.* = @max(highest.*, height);
        }
    }
};

test "somebody who stands still, or comes down from a jump, stands on the floor on everybody's screen, never in it" {
    var project = try test_project.createWith(.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .walkers = true,
        .extra = &.{.{ .name = "Guard", .json = "{\"Transform\":{\"position\":[-12,0.9,0]},\"CharacterBody\":{},\"Replicated\":{}}" }},
    });
    defer project.deinit();
    var stand: Stand = .{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 2,
        .ticks = 600,
        .conditions = .{ .latency_ms = 75, .jitter_ms = 15 },
        .seed = 4,
        .drive = .{ .ctx = &stand, .call = Stand.drive },
        .watch = .{ .ctx = &stand, .call = Stand.watch },
    });
    defer report.deinit(allocator);
    std.debug.print("somebody who jumps and somebody who stands, lowest and highest: {any} {any} on the host, {any} {any} on the client\n", .{ stand.lowest[0], stand.highest[0], stand.lowest[1], stand.highest[1] });
    try expect(report.in_sync);
    try expect(stand.highest[1][0] > stand.lowest[1][0] + 0.7);
    for (stand.lowest[0], stand.lowest[1]) |there, here| try std.testing.expectApproxEqAbs(there, here, 0.002);
}

test "a snapshot budget too small for everything still sends the own player every time, and the rest by priority" {
    var report = try runMatch(.{
        .model = .state_sync,
        .peers = 2,
        .players = 3,
        .ticks = 300,
        .conditions = .{ .latency_ms = 40, .jitter_ms = 5 },
        .input_rate = 0.3,
        .seed = 4,
        .sync = .{ .snapshot_budget = 60 },
    });
    defer report.deinit(allocator);
    try printReport(&report);
    try expect(report.in_sync);
    const client = report.peers[1];
    try expectEqual(@as(u64, 0), client.entries_mismatched);
    // Every snapshot carried the player, so every one could correct it…
    try expect(client.corrections + 5 >= client.snapshots_received);
    // …and the budget kept each small: fewer entries than a full snapshot.
    try expect(report.peers[0].entries_sent < report.peers[0].snapshots_sent * 6);
}

test "an entity the host sends while its clip plays backwards arrives with its clip" {
    const sim_network = @import("sim_network.zig");
    const session_mod = @import("session.zig");
    const ops_mod = @import("../ops/ops.zig");
    const roster = @import("roster.zig");
    var project = try test_project.create();
    defer project.deinit();
    const game = try ops_mod.Session.open(allocator, std.testing.io, project.root);
    defer game.deinit();
    try game.loadDefaultScene();
    const walker = try game.world.createNamedEntity("Walker");
    try game.world.setComponent(walker, components.Replicated, .{});
    var animator = components.Animator{ .speed = -1, .time = -12.3 };
    animator.setClip("Walk");
    try game.world.setComponent(walker, components.Animator, animator);
    var told = try @import("description.zig").write(allocator, game, null, walker);
    defer told.deinit(allocator);
    game.world.destroyEntity(walker);

    const network = try sim_network.SimNetwork.create(allocator, 2, .{}, 1);
    defer network.destroy();
    var host_net = session_mod.NetSession.host(allocator, network.transport(0), 0x1234, 2);
    defer host_net.deinit();
    var client_net = try session_mod.NetSession.join(allocator, network.transport(1), 0x1234, .{ .hub = 0 });
    defer client_net.deinit();
    for (0..10) |step| {
        try host_net.update(step);
        try client_net.update(step);
        network.advance(1);
    }
    var sync_client = state_sync.Client.init(allocator, &client_net, 2, 2, .{});
    defer sync_client.deinit(null);
    var teller = roster.Teller.init(allocator);
    defer teller.deinit();
    _ = try teller.spawn(told.bytes, 1);
    while (teller.unsent() > 0) {
        const message = teller.front(1000);
        try host_net.broadcast(.roster, message, true);
        teller.took(message.len);
    }
    for (20..24) |step| {
        try host_net.update(step);
        network.advance(1);
        try client_net.update(step);
        _ = try sync_client.frame(game, &.{input_frame_mod.InputFrame{}}, false);
    }

    const arrived = game.world.entitiesWith(components.Animator);
    try expectEqual(@as(usize, 1), arrived.len);
    const shown = game.world.getComponent(arrived[0], components.Animator).?;
    try std.testing.expectEqualStrings("Walk", shown.getClip());
    try expectEqual(@as(f32, -1), shown.speed);
}

test "adversarial: what cannot be read of the host's world, or is nothing it may tell of, leaves no entity and no id behind" {
    const sim_network = @import("sim_network.zig");
    const session_mod = @import("session.zig");
    const ops_mod = @import("../ops/ops.zig");
    const roster = @import("roster.zig");
    var project = try test_project.create();
    defer project.deinit();
    const game = try ops_mod.Session.open(allocator, std.testing.io, project.root);
    defer game.deinit();
    try game.loadDefaultScene();
    const before = game.world.entityCount();

    const network = try sim_network.SimNetwork.create(allocator, 2, .{}, 1);
    defer network.destroy();
    var host_net = session_mod.NetSession.host(allocator, network.transport(0), 0x1234, 2);
    defer host_net.deinit();
    var client_net = try session_mod.NetSession.join(allocator, network.transport(1), 0x1234, .{ .hub = 0 });
    defer client_net.deinit();
    var step: u64 = 0;
    while (step < 10) : (step += 1) {
        try host_net.update(step);
        try client_net.update(step);
        network.advance(1);
    }

    var sync_client = state_sync.Client.init(allocator, &client_net, 2, 2, .{});
    defer sync_client.deinit(null);

    // The head of a snapshot (its number, its tick, no input, no answers, no
    // entries) from a tick no match gets to: nothing goes by it.
    var head_bytes: [32]u8 = undefined;
    var head = quantize.BitWriter.init(&head_bytes);
    for ([_]u64{ 1, std.math.maxInt(u64), 0 }) |number| head.varint(number);
    head.bits(0, 1);
    head.varint(0);
    try host_net.broadcast(.snapshot, head_bytes[0..head.byteLen()], false);

    // Entity 900, under nothing, with no name, made by no action, and then its
    // components: broken JSON, none at all, none that says it is told of, a
    // count of bytes that are not there; and a stream that is none.
    var teller = roster.Teller.init(allocator);
    defer teller.deinit();
    const descriptions = [_][]const u8{ "\x84\x07\x00\x00\x00\x01{", "\x84\x07\x00\x00\x00\x02{}", "\x84\x07\x00\x00\x00\x10{\"Transform\":{}}", "\x84\x07\x00\x00\x00\x7f{}", "\x84" };
    for (descriptions) |bytes| _ = try teller.spawn(bytes, 1);
    try host_net.broadcast(.roster, teller.front(1000), true);
    try host_net.broadcast(.roster, "\x03\x00\xff\xff", true);
    step = 20;
    while (step < 24) : (step += 1) {
        try host_net.update(step);
        network.advance(1);
        try client_net.update(step);
        _ = try sync_client.frame(game, &.{input_frame_mod.InputFrame{}}, false);
    }

    try expectEqual(@as(u32, descriptions.len), sync_client.roster.listener.count);
    try expect(sync_client.roster.listener.broken);
    try expectEqual(before, game.world.entityCount());
    try expectEqual(@as(usize, 0), sync_client.to_local.count());
    try expect(sync_client.remotes.getPtr(900) == null);
    try expectEqual(@as(u64, 0), sync_client.newest_tick);

    // newest_tick == maxInt(u64) must return error.Malformed instead of overflowing newest_tick + 1.
    var overflow_in: [state_sync.input_header_len + input_frame_mod.wire_len + 1]u8 = @splat(0);
    std.mem.writeInt(u64, overflow_in[0..8], std.math.maxInt(u64), .little);
    overflow_in[8] = 1;
    try expectError(error.Malformed, state_sync.InputMessage.decode(&overflow_in, .{}));
}

test "of two records of one tick a client keeps the one told later, so nothing is divided by no time" {
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var layout = try replication.buildLayout(allocator, &registry, &components.Replicated{}, null);
    defer layout.deinit(allocator);
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    const crate = try world.createEntity();
    var remote = state_sync.client.Remote{ .local = crate, .layout = &layout, .mode = .proxy };
    defer remote.deinit(allocator);

    // What it was told of with, a snapshot, and then what no honest host sends:
    // another of each tick. What it was told with never takes a snapshot's place.
    const told = [_]struct { ?u32, u64, f32 }{ .{ null, 8, 0 }, .{ 4, 10, 1 }, .{ 5, 10, 2 }, .{ 6, 8, 5 }, .{ null, 8, 9 } };
    for (told) |one| {
        const seq, const tick, const x = one;
        try world.setComponent(crate, components.Transform, .{ .position = .{ x, 0, 0, 0 } });
        var record = try replication.capture(allocator, &layout, &world, crate, null, .{});
        if (!remote.insert(allocator, .{ .seq = seq, .tick = tick, .record = record })) record.deinit(allocator);
    }
    try expectEqual(@as(usize, 2), remote.count);
    for (remote.history[0..2], [_]u64{ 8, 10 }, [_]u32{ 6, 5 }, [_]f32{ 5, 2 }) |*received, tick, seq, x| {
        try expectEqual(tick, received.tick);
        try expectEqual(@as(?u32, seq), received.seq);
        try std.testing.expectApproxEqAbs(x, replication.positionOf(&layout, &received.record).?[0], 0.001);
    }
}

/// A speaker that walks and wears a face: at tick 150 it takes off most of what it wore.
const FaceWatch = struct {
    first: [2]usize,
    second: [2]usize,
    /// At the end: where the two have it, and how many of its shapes the client has not.
    host_x: f32 = 0,
    client_x: f32 = 0,
    wrong: usize = 0,

    fn wear(session: anytype, entity: world_mod.Entity, range: [2]usize) void {
        var worn = components.BlendShapes{};
        for (range[0]..range[1]) |index| {
            var name: [32]u8 = undefined;
            worn.set(std.fmt.bufPrint(&name, "Expression{d:0>8}", .{index}) catch unreachable, 0.5) catch unreachable;
        }
        session.world.setComponent(entity, components.BlendShapes, worn) catch unreachable;
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *@import("../ops/ops.zig").Session, _: *@import("driver.zig").Driver) void {
        const self: *FaceWatch = @ptrCast(@alignCast(ctx));
        if (slot == 1) {
            if (tick == 20) {
                const made = session.world.createNamedEntity("Speaker") catch unreachable;
                session.world.setComponent(made, @import("../math/transform.zig").Transform, .{}) catch unreachable;
                var spec = components.Replicated{ .velocity = false };
                spec.setFields("Transform.position, BlendShapes");
                session.world.setComponent(made, components.Replicated, spec) catch unreachable;
                wear(session, made, self.first);
            }
            const speaker = session.findEntityByName("Speaker") orelse return;
            if (tick == 150) wear(session, speaker, self.second);
            session.world.getComponentMut(speaker, @import("../math/transform.zig").Transform).?.position[0] = @as(f32, @floatFromInt(tick)) * 0.01;
            self.host_x = @as(f32, @floatFromInt(tick)) * 0.01;
            return;
        }
        const speaker = session.findEntityByName("Speaker") orelse return;
        self.client_x = session.world.getComponent(speaker, @import("../math/transform.zig").Transform).?.position[0];
        const worn = session.world.getComponent(speaker, components.BlendShapes) orelse return;
        self.wrong = 0;
        for (self.second[0]..self.second[1]) |index| {
            var name: [32]u8 = undefined;
            if (worn.weight(std.fmt.bufPrint(&name, "Expression{d:0>8}", .{index}) catch unreachable) == 0) self.wrong += 1;
        }
    }
};

test "a walking speaker that changes most of its face goes on walking on the client" {
    for ([_][2][2]usize{ .{ .{ 60, 250 }, .{ 0, 150 } }, .{ .{ 0, 150 }, .{ 60, 250 } } }) |faces| {
        var face = FaceWatch{ .first = faces[0], .second = faces[1] };
        var report = try runMatch(.{
            .model = .state_sync,
            .peers = 2,
            .players = 3,
            .ticks = 600,
            .conditions = .{ .latency_ms = 20 },
            .seed = 4,
            .watch = .{ .ctx = &face, .call = FaceWatch.watch },
        });
        defer report.deinit(allocator);
        try expectEqual(@as(usize, 0), face.wrong);
        try expect(@abs(face.host_x - face.client_x) < 0.5);
    }
}
