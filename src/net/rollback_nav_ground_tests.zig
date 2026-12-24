//! Agents in a rollback match on land that is dug, felled and made anew
//! (docs/NAVIGATION.md → "Over a network"): whatever a wrong guess did to the
//! ground, to what grows on it and to who walks there is as if it never was. The
//! land and its two machines are those of `rollback_ground_tests.zig`.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const nav_ops = @import("../ops/nav_ops.zig");
const procgen_ops = @import("../ops/procgen_ops.zig");
const sim_harness = @import("sim_harness.zig");
const playground_mod = @import("rollback_ground_tests.zig");
const InputFrame = @import("input_frame.zig").InputFrame;
const Session = @import("../ops/ops.zig").Session;
const StateSnapshot = @import("state_snapshot.zig").StateSnapshot;
const Transform = @import("../math/transform.zig").Transform;

const testing = std.testing;
const allocator = std.testing.allocator;
const Land = playground_mod.Land;
const NavAgent = components.NavAgent;
const Playground = playground_mod.Playground;
const TerrainVolume = components.TerrainVolume;
const turn = playground_mod.turn;

const strollers = [_][]const u8{ "Ann", "Ben", "Cyd", "Dov", "Eve", "Fay", "Gil", "Hal" };
/// How far from the middle they begin, in rows of four.
const row_at = 13.5;

/// Eight who go to and fro over the land, every other one without a body.
fn addStrollers(playground: *Playground) !void {
    const session = try Session.open(allocator, testing.io, playground.root);
    defer session.deinit();
    try session.loadDefaultScene();
    procgen_ops.sync(session);
    // Another file of digs for the same land.
    try playground.tmp.dir.writeFile(testing.io, .{ .sub_path = "dig/assets/other.edits.json", .data =
        \\{"version":1,"edits":[{"op":"dig","at":[6,0,-7],"radius":2}]}
    });
    var text: [640]u8 = undefined;
    for (strollers, 0..) |name, index| {
        const x = (@as(f32, @floatFromInt(index % 4)) - 1.5) * 8 + 1.2;
        const z: f32 = if (index < 4) -row_at else row_at;
        const here = playground_mod.heightOf(session, playground.land, x, z);
        const there = playground_mod.heightOf(session, playground.land, -x, -z);
        const has_body = index % 2 == 0;
        _ = try session.ops().spawn(.{ .name = name, .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},{s}\"NavAgent\":{{\"points\":[{{\"position\":[{d},{d},{d}]}},{{\"position\":[{d},{d},{d}]}}],\"loop\":\"ping_pong\"}}}}", .{
            x,                                             here + @as(f32, if (has_body) 1 else 0), z,
            if (has_body) "\"CharacterBody\":{}," else "", -x,                                      there,
            -z,                                            x,                                       here,
            z,
        }) });
    }
    try session.ops().saveScene(session.project.defaultScenePath());
}

/// Something that changes the ground, what grows on it, or who walks there.
const Upset = enum {
    ask,
    dig,
    fill,
    other_wood,
    solid_or_not,
    send,
    block,
    other_digs,
    other_land,
    nothing_grows,
    land_gone,
    somebody_gone,

    /// The first ones happen in the match too, not only in a guess.
    const true_ones = 8;
};

fn upset(session: *Session, land: Land, random: std.Random, what: Upset) !void {
    const world = &session.world;
    var x = random.float(f32) * 26 - 13;
    var z = random.float(f32) * 26 - 13;
    // A question is about a place where nobody walks, so its ground is built for it.
    if (what == .ask) {
        for ([_]*f32{ &x, &z }) |along| along.* += std.math.copysign(@as(f32, 14), along.*);
    }
    const wide = 1 + random.float(f32) * 1.5;
    const name = strollers[random.uintLessThan(usize, strollers.len)];
    const ground = session.findEntityByName("Ground") orelse return;
    const y = if (session.procgen.registry.get(ground)) |instance| (if (land == .wood) 10 else instance.world.surfacePoint(.{ x, 0, z })[1]) else 0;
    const wood = session.findEntityByName("Wood");
    const growing = if (wood) |entity| world.getComponentMut(entity, components.TerrainScatter) else null;
    const volume = world.getComponentMut(ground, TerrainVolume);
    switch (what) {
        .send => if (session.findEntityByName(name)) |entity| world.getComponentMut(entity, NavAgent).?.goTo(.{ x, y, z }),
        .dig, .fill => if (volume != null) {
            _ = try procgen_ops.edit(session, .{ .entity = ground, .op = if (what == .dig) .dig else .fill, .space = .world, .center = .{ x, y, z }, .radius = wide });
        },
        .other_wood => if (growing) |set| {
            set.rules[0].seed +%= 1;
        },
        .solid_or_not => if (growing) |set| {
            set.rules[1].solid = if (set.rules[1].solid == .none) .trunk else .none;
        },
        .ask => {
            var questions = try nav_ops.ask(session, false);
            _ = try questions.nearest(&.{}, .{ .point = .{ x, y, z } }, 2);
        },
        .block => {
            const block = try world.createNamedEntity("Block");
            try world.setComponent(block, Transform, .{ .position = math.vec3(x, y, z) });
            try world.setComponent(block, components.Collider, .{ .size = math.vec3(wide, 1, 1) });
            try world.setComponent(block, components.RigidBody, .{ .motion = .static });
        },
        .other_digs => if (volume) |own| own.setEdits(if (own.edits_len == 0) "assets/other.edits.json" else ""),
        .other_land => if (volume) |own| {
            own.seed +%= 1;
        },
        .nothing_grows => if (wood) |entity| world.removeComponent(entity, components.TerrainScatter),
        .land_gone => world.removeComponent(ground, TerrainVolume),
        .somebody_gone => if (session.findEntityByName(name)) |entity| world.destroyEntity(entity),
    }
}

/// A tick in which nobody presses anything.
fn rest(session: *Session) !void {
    session.setNetworkInputs(&.{ .{}, .{} });
    try session.ops().step(1);
}

test "a guess that dug, felled and made the land anew under the agents is as if it never was, tick by tick" {
    for (std.enums.values(Land)) |land| {
        var playground = try Playground.init(land);
        defer playground.deinit();
        try addStrollers(&playground);
        const one = try playground.play();
        defer one.deinit();
        const twin = try playground.play();
        defer twin.deinit();
        one.crowds.threads = 3;
        twin.crowds.threads = 1;
        var generator = std.Random.DefaultPrng.init(4);
        const random = generator.random();
        var guesses: usize = 0;
        for (0..80) |tick| {
            errdefer std.debug.print("{t}, tick {d}, after {d} guesses\n", .{ land, tick, guesses });
            // Both are saved, as in every tick of a match.
            const saves = [_]*StateSnapshot{ try StateSnapshot.capture(allocator, one), try StateSnapshot.capture(allocator, twin) };
            defer for (saves, [_]*Session{ one, twin }) |save, session| save.destroy(session);
            if (tick % 5 == 4) {
                guesses += 1;
                var later: [5]*StateSnapshot = undefined;
                var held: usize = 0;
                defer for (later[0..held]) |save| save.destroy(one);
                // Before anybody dug, the first one asks for ground on another land
                // where the match itself asks for it one tick later.
                const first = guesses == 1;
                for (0..if (first) 3 else random.intRangeAtMost(usize, 1, later.len)) |ahead| {
                    if (first) {
                        var same = std.Random.DefaultPrng.init(4000 + tick + 1);
                        if (ahead < 2) try upset(one, land, same.random(), if (ahead == 0) .other_land else .ask);
                        try rest(one);
                    } else {
                        for (0..2) |_| try upset(one, land, random, random.enumValue(Upset));
                        try turn(one, 1000 + tick, tick + ahead);
                    }
                    later[held] = try StateSnapshot.capture(allocator, one);
                    held += 1;
                }
                // Now and then by way of a tick in between.
                if (held > 1 and random.boolean()) try later[held / 2].restore(one);
                try saves[0].restore(one);
                try testing.expectEqual(saves[0].digest, one.stateDigest());
            }
            for ([_]*Session{ one, twin }) |session| {
                if (tick % 8 == 5) {
                    var same = std.Random.DefaultPrng.init(4000 + tick);
                    try upset(session, land, same.random(), @fromBackingInt(@intCast(tick / 8 % Upset.true_ones)));
                }
                if (tick < 6) try rest(session) else try turn(session, 9, tick);
            }
            try testing.expectEqual(twin.nav.grounds.digest(), one.nav.grounds.digest());
            try testing.expectEqual(twin.stateDigest(), one.stateDigest());
        }
        // They walked, on ground that was there.
        var furthest: f32 = 0;
        for (strollers, 0..) |name, index| {
            const place = twin.world.getComponent(twin.findEntityByName(name).?, Transform).?.position;
            furthest = @max(furthest, @abs(place[2] - @as(f32, if (index < 4) -row_at else row_at)));
        }
        try testing.expect(furthest > 1);
        try testing.expect(twin.nav.grounds.stats().tiles > 4);
    }
}

test "a guess that loads a level or a saved game, or takes the land away, leaves the agents on the ground they had" {
    for (std.enums.values(Land)) |land| {
        var two: playground_mod.Two = undefined;
        {
            var playground = try Playground.init(land);
            errdefer playground.deinit();
            try addStrollers(&playground);
            const one = try playground.play();
            errdefer one.deinit();
            const other = try playground.play();
            two = .{ .playground = playground, .machines = .{ one, other }, .ground = one.findEntityByName("Ground").? };
        }
        defer two.deinit();
        const one = two.machines[0];
        try two.play(6);
        try two.dig(&.{ 7, 9 });
        try two.play(12);
        try one.ops().saveGame(.{ .slot = "early" });
        try two.dig(&.{ 14, 21 });
        try two.play(12);
        for (std.enums.values(enum { gone, other_land, taken_off, other_level, this_level_again, a_saved_game })) |guess| {
            errdefer std.debug.print("{t}, the guess: {t}\n", .{ land, guess });
            const save = try StateSnapshot.capture(allocator, one);
            defer save.destroy(one);
            switch (guess) {
                .gone => one.world.destroyEntity(two.ground),
                .other_land => one.world.getComponentMut(two.ground, TerrainVolume).?.seed = 77,
                .taken_off => one.world.removeComponent(two.ground, TerrainVolume),
                .other_level => try one.ops().loadScene("scenes/next.json"),
                .this_level_again => try one.loadDefaultScene(),
                .a_saved_game => try one.ops().loadGame("early"),
            }
            // As the program does that a game runs in.
            if (one.play_state == .stopped) one.resumeGameAfterLoad();
            for (0..3) |later| try turn(one, 1000, two.tick + later);
            try save.restore(one);
            try testing.expectEqual(two.machines[1].nav.grounds.digest(), one.nav.grounds.digest());
            try two.play(5);
            for (strollers) |name| try testing.expect(one.nav.agents.walkerOf(one.findEntityByName(name).?) != null);
        }
    }
}

/// The land is made anew for whoever holds `fire` for 21 ticks. Nobody does: the
/// buttons are let go before that, and only a guess holds on to them.
const spell_script =
    \\function on_update(self, dt)
    \\  for slot = 1, 2 do
    \\    local key = "held" .. slot
    \\    local held = zigame.input.player(slot).action("fire") and (self.state[key] or 0) + 1 or 0
    \\    self.state[key] = held
    \\    if held == 21 then zigame.world.find("Ground"):set("TerrainVolume", { seed = 77 }) end
    \\  end
    \\end
;

const Spell = struct {
    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        return playground_mod.buttonsOf(session, 21, slot, tick);
    }
};

test "a match in which a wrong guess makes the land anew under the agents stays together, and ends where nobody guessed" {
    var playground = try Playground.init(.hills);
    defer playground.deinit();
    try addStrollers(&playground);
    try playground.tmp.dir.writeFile(testing.io, .{ .sub_path = "dig/scripts/spell.lua", .data = spell_script });
    {
        const session = try Session.open(allocator, testing.io, playground.root);
        defer session.deinit();
        try session.loadDefaultScene();
        _ = try session.ops().spawn(.{ .name = "Spell", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/spell.lua\"}}" });
        try session.ops().saveScene(session.project.defaultScenePath());
    }
    var ends: [2]u64 = undefined;
    for (&ends, [_]bool{ false, true }) |*end, bad| {
        var spell: Spell = .{};
        var report = try sim_harness.run(allocator, testing.io, playground.root, .{
            .model = .rollback,
            .ticks = 190,
            .digest_interval = 5,
            .input_delay = 2,
            .conditions = if (bad) .{ .latency_ms = 110, .jitter_ms = 20, .loss_percent = 5 } else .{},
            .seed = 7,
            .drive = .{ .ctx = &spell, .call = Spell.drive },
        });
        defer report.deinit(allocator);
        if (report.refusal) |why| std.debug.print("refused: {s}\n", .{why});
        try testing.expect(report.refusal == null);
        if (report.desync) |parted| std.debug.print("the two machines are apart from tick {d}\n", .{parted.tick});
        try testing.expect(report.desync == null and report.in_sync);
        if (bad) try testing.expect(report.peers[0].rollbacks > 15);
        end.* = report.peers[0].final_digest;
    }
    try testing.expectEqual(ends[0], ends[1]);
}
