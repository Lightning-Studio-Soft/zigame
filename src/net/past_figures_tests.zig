//! A shot fired as a player saw it, over a real match (`past_figures.zig`): it
//! names the bone that player saw in their sights, although on the host that
//! character has walked half a stride since.
const std = @import("std");
const body_sample = @import("../animation/body_sample.zig");
const figure_fixture = @import("../animation/figure_fixture.zig");
const components = @import("../components/mod.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const math = @import("../math/vec.zig");
const body_plan = @import("../physics/body_plan.zig");
const ragdoll_fixture = @import("../physics/ragdoll_fixture.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const input_frame_mod = @import("input_frame.zig");
const lag_comp = @import("lag_comp.zig");
const past_figures = @import("past_figures.zig");
const sim_harness = @import("sim_harness.zig");
const test_project = @import("state_sync_test_project.zig");
const ops_mod = @import("../ops/ops.zig");
const Driver = @import("driver.zig").Driver;

const Frame = body_plan.Frame;
const Session = ops_mod.Session;
const InputFrame = input_frame_mod.InputFrame;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Walks across the range, 2 m/s, and turns round at its ends.
const target_script =
    \\function on_start(self)
    \\  self.state.t = 0
    \\end
    \\function on_update(self, dt)
    \\  self.state.t = self.state.t + dt
    \\  local x = (self.state.t % 1.6) < 0.8 and 2 or -2
    \\  zigame.physics.move(self.id, { x = x, y = 0, z = 0 })
    \\end
;

/// Fires down the range when its slot presses fire, as its person saw it; the
/// host keeps an entity named after what each shot hit, and after what it would
/// have hit where everything is now.
const shooter_script =
    \\function on_update(self, dt)
    \\  if zigame.input.player(2).pressed("fire") then
    \\    local at = self:get("Transform").position
    \\    local ahead = { x = 0, y = 0, z = -1 }
    \\    local hit = zigame.physics.raycast(at, ahead, 50, { as_seen_by = 2, ignore = self.id })
    \\    zigame.world.spawn("Shot at " .. (hit and hit.region or "nothing"))
    \\    local now = zigame.physics.raycast(at, ahead, 50, { ignore = self.id })
    \\    zigame.world.spawn("Now at " .. (now and now.region or "nothing"))
    \\  end
    \\end
;

const aim_height: f32 = 0.3;

const extras = [_]test_project.Extra{
    .{ .name = "Shooter", .json = "{\"Transform\":{\"position\":[0,0.3,6]},\"PlayerSlot\":{\"slot\":2},\"Script\":{\"path\":\"scripts/shooter.lua\"},\"Replicated\":{}}" },
    // It walks sideways past the shooter, who sees its legs swing apart.
    .{ .name = "Target", .json = "{\"Transform\":{\"position\":[-0.8,0.9,0],\"rotation\":[0,0.7071068,0,0.7071068]},\"CharacterBody\":{\"height\":1.8,\"radius\":0.3,\"layer\":\"players\"},\"PlayerSlot\":{\"slot\":3},\"Script\":{\"path\":\"scripts/target.lua\"},\"Replicated\":{}}" },
    .{ .name = "Walker", .parent = "Target", .json = "{\"Transform\":{\"position\":[0,-0.9,0]},\"MeshRenderer\":{\"mesh\":\"assets/hero.glb\"},\"Animator\":{\"clip\":\"Walk\",\"speed\":1.6},\"Ragdoll\":{},\"Replicated\":{\"fields\":\"Animator, Ragdoll\",\"velocity\":false}}" },
};

/// The client's trigger finger: it fires when the left shin it draws is in its
/// sights and the right one is not near them.
const Trigger = struct {
    arena: std.heap.ArenaAllocator = .init(allocator),
    waits: u32 = 0,
    shots: u32 = 0,
    /// What the host's shots hit, and would have hit where all of it is now.
    left: u32 = 0,
    left_now: u32 = 0,
    right: u32 = 0,
    nothing: u32 = 0,
    /// The host's end of the match, and how far any part of the walker as the
    /// host keeps it was from where this client had just drawn it.
    host: ?struct { session: *Session, driver: *Driver } = null,
    compared: u32 = 0,
    apart: f32 = 0,

    failed: ?anyerror = null,

    fn drive(ctx: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        const self: *Trigger = @ptrCast(@alignCast(ctx));
        var frame = InputFrame{};
        if (slot != 2) return frame;
        self.waits -|= 1;
        if (tick < 120 or self.waits > 0) return frame;
        const left = self.shinAt(session, "LeftLeg", "LeftFoot") catch return frame;
        const right = self.shinAt(session, "RightLeg", "RightFoot") catch return frame;
        if (@abs(left) > 0.03 or @abs(right - left) < 0.14) return frame;
        self.waits = 20;
        self.shots += 1;

        frame.setButton(&session.input_map, "fire", true);
        return frame;
    }

    /// Where along the range a shin is drawn at the height of the shots.
    fn shinAt(self: *Trigger, session: *Session, knee: []const u8, ankle: []const u8) !f32 {
        _ = self.arena.reset(.retain_capacity);
        const walker = session.findEntityByName("Walker") orelse return error.NoSuchCharacter;
        const model = &session.animation_library.get("assets/hero.glb").?.model;
        const matrices = try ragdoll_fixture.drawnIn(self.arena.allocator(), &session.world, &session.animation_library, walker);
        const from = limb_ik.positionOf(matrices[limb_ik.nodeNamed(model, knee).?]);
        const to = limb_ik.positionOf(matrices[limb_ik.nodeNamed(model, ankle).?]);
        return std.math.lerp(from[0], to[0], std.math.clamp((from[1] - aim_height) / @max(from[1] - to[1], 1e-3), 0, 1));
    }

    /// Every part of the walker as this client drew it, against what the host
    /// would say it was drawn like.
    fn compare(self: *Trigger, session: *Session, driver: *Driver) !void {
        const host = self.host orelse return;
        const client = driver.syncClient() orelse return;
        const view = host.driver.syncHost().?.history.figuresAt(client.render_tick) orelse return;
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();
        const walker = session.findEntityByName("Walker") orelse return error.NoSuchCharacter;
        const loaded = session.animation_library.get("assets/hero.glb").?;
        const body = session.animation_library.body("assets/hero.glb", "").?;
        const drawn = body_sample.placesOf(arena, &session.world, walker, loaded, body, .shown) orelse return error.NoPose;
        const drawn_in = Frame.of(world_matrices.worldOf(&session.world, walker));
        for (view.older) |*figure| {
            if (figure.slot != 3) continue;
            const kept = past_figures.posedOf(arena, &host.session.world, &host.session.animation_library, &view, figure) orelse return error.NoPose;
            const kept_in = Frame.of(kept.matrix);
            for (drawn[0..body.plan.count], kept.places[0..body.plan.count]) |here, there| {
                self.apart = @max(self.apart, math.length3(drawn_in.place(here).at - kept_in.place(there).at)[0]);
            }
            self.compared += 1;
        }
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, driver: *Driver) void {
        const self: *Trigger = @ptrCast(@alignCast(ctx));
        if (slot == 2 and tick > 120 and self.failed == null) self.compare(session, driver) catch |err| {
            self.failed = err;
        };

        if (slot != 1) return;
        self.host = .{ .session = session, .driver = driver };

        self.left = test_project.countNamed(session, "Shot at left leg");
        self.left_now = test_project.countNamed(session, "Now at left leg");
        self.right = test_project.countNamed(session, "Shot at right leg");
        self.nothing = test_project.countNamed(session, "Shot at nothing");
    }
};

// A project can be worked on while its match runs. What is written down of a
// character names its model's bones and clips by their numbers.
test "a model that is exported again is not posed by what its last version played" {
    const stage = try ragdoll_fixture.Stage.init(.climber);
    defer stage.deinit();
    try stage.world.setComponent(stage.hero, components.PlayerSlot, .{ .slot = 2 });
    const mesh = stage.who.file();
    const model = &stage.library.get(mesh).?.model;
    stage.clips().setClip(model.animations[model.animations.len - 1].name);
    var history = lag_comp.History.init(allocator);
    defer history.deinit();
    for (0..4) |tick| {
        stage.tick();
        try history.record(&stage.world, &stage.library, tick);
    }
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const view = history.figuresAt(1.5).?;
    try expectEqual(@as(usize, 1), view.older.len);
    try expect(past_figures.posedOf(scratch.allocator(), &stage.world, &stage.library, &view, &view.older[0]) != null);

    // Another skeleton, with one clip.
    try stage.write(mesh, try figure_fixture.stockyGlb(scratch.allocator()));
    stage.library.invalidate(mesh);
    try expect(stage.library.body(mesh, "") != null);
    try expect(past_figures.posedOf(scratch.allocator(), &stage.world, &stage.library, &view, &view.older[0]) == null);
    // From then on it is met as it is now.
    for (4..8) |tick| {
        stage.tick();
        try history.record(&stage.world, &stage.library, tick);
    }
    const later = history.figuresAt(5.5).?;
    try expect(past_figures.posedOf(scratch.allocator(), &stage.world, &stage.library, &later, &later.older[0]) != null);
}

test "a shot as the shooter saw it names the leg it saw there, half a stride later" {
    const glb = try figure_fixture.heroGlb(allocator);
    defer allocator.free(glb);
    var project = try test_project.createWith(.{
        .players = 0,
        .crates = 0,
        .dropper = false,
        .extra = &extras,
        .files = &.{ .{ "assets/hero.glb", glb }, .{ "scripts/target.lua", target_script }, .{ "scripts/shooter.lua", shooter_script } },
    });
    defer project.deinit();
    var trigger = Trigger{};
    defer trigger.arena.deinit();
    const ticks = 900;
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 2,
        .players = 3,
        .ticks = ticks,
        .conditions = .{ .latency_ms = 150, .jitter_ms = 10, .loss_percent = 2 },
        .seed = 12,
        // They look 31 ticks back, 517 ms: a little more than hosts go by default.
        .sync = .{ .rewind_max_ms = 600 },
        .verify_replay = true,
        .drive = .{ .ctx = &trigger, .call = Trigger.drive },
        .watch = .{ .ctx = &trigger, .call = Trigger.watch },
    });
    defer report.deinit(allocator);
    if (trigger.failed) |err| return err;
    std.debug.print("\n[shots] {d} fired at the left shin: {d} hit the left leg, {d} the right one, {d} nothing; where it is by then {d} would have; in {d} ticks a part is at most {d:.4} m from where the client drew it\n", .{ trigger.shots, trigger.left, trigger.right, trigger.nothing, trigger.left_now, trigger.compared, trigger.apart });
    try expect(report.in_sync);
    try expectEqual(@as(u64, ticks), report.replay_ticks_compared);
    try expect(trigger.compared > 700);
    try expect(trigger.apart < 0.01);
    try expect(trigger.shots >= 5);
    try expectEqual(trigger.shots, trigger.left);
    try expect(trigger.left_now < trigger.shots / 2);
}

/// Where each part of a character is drawn, by its middle.
const Drawn = struct {
    at: [body_plan.max_parts]math.Vec = @splat(math.vec3_zero),
    state: components.RagdollState,

    fn of(stage: *ragdoll_fixture.Stage) !Drawn {
        const loaded = stage.library.get(stage.who.file()).?;
        const body = stage.library.body(stage.who.file(), "").?;
        const places = body_sample.placesOf(stage.library.frameAllocator(), &stage.world, stage.model, loaded, body, .shown) orelse return error.NoPose;
        const frame = Frame.of(world_matrices.worldOf(&stage.world, stage.model));
        var out = Drawn{ .state = stage.ragdoll().state };
        for (body.plan.list(), places[0..body.plan.count], out.at[0..body.plan.count]) |*part, place, *at| at.* = middleOf(part, frame, place);
        return out;
    }
};

fn middleOf(part: anytype, frame: Frame, place: body_plan.Place) math.Vec {
    return frame.place(place).point(part.middle * math.splat3(frame.scale));
}

test "through a whole fall and rise the host remembers every part where it was drawn, between two ticks too" {
    for ([_]ragdoll_fixture.Who{ .climber, .fox }) |who| for ([_]f32{ 1, -1 }) |side| {
        var stage = try ragdoll_fixture.Stage.init(who);
        defer stage.deinit();
        try stage.world.setComponent(stage.hero, components.PlayerSlot, .{ .slot = 2 });
        try stage.world.setComponent(stage.hero, components.Replicated, .{});
        stage.ragdoll().get_up_after = 0.4;
        const body = stage.library.body(who.file(), "").?;
        var history = lag_comp.History.init(allocator);
        defer history.deinit();
        history.fair = .{ .snapshot_interval = 2 };
        var drawn: std.ArrayList(Drawn) = .empty;
        defer drawn.deinit(allocator);
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        var worst: f32 = 0;
        for (0..520) |tick| {
            if (tick == 20) {
                stage.ragdoll().fall();
                const heavy: f32 = if (who == .fox) 0.6 else 1;
                _ = stage.simulation.pushPart(stage.hero, 2, math.vec3(side * 60 * heavy, 10, side * 80 * heavy), stage.heroAt() + math.vec3(side * 0.3, 0.4, 0.2));
            }
            stage.tick();
            try history.record(&stage.world, &stage.library, tick);
            try drawn.append(allocator, try .of(stage));
            if (tick < 12) continue;
            const then = tick - 10;
            for ([_]f32{ 0, 0.25, 0.5, 0.75 }) |blend| {
                _ = scratch.reset(.retain_capacity);
                const view = history.figuresAt(@as(f64, @floatFromInt(then)) + blend) orelse return error.Forgotten;
                if (view.older.len == 0) return error.NobodyThere;
                const posed = past_figures.posedOf(scratch.allocator(), &stage.world, &stage.library, &view, &view.older[0]) orelse return error.NoPose;
                const frame = Frame.of(posed.matrix);
                for (body.plan.list(), posed.places[0..body.plan.count], 0..) |*part, place, index| {
                    const at = middleOf(part, frame, place);
                    // It was drawn between the two ticks round about, or a tick on.
                    var least: f32 = std.math.inf(f32);
                    for (0..2) |later| {
                        const there = math.lerp(drawn.items[then + later].at[index], drawn.items[then + later + 1].at[index], blend);
                        least = @min(least, math.length3(at - there)[0]);
                    }
                    errdefer std.debug.print("\n[{t}, side {d}] part {d} is {d:.3} m off in tick {d} + {d:.2}: {t}, then {t}\n", .{ who, side, index, least, then, blend, drawn.items[then].state, drawn.items[then + 1].state });
                    try expect(least < 0.06);
                    worst = @max(worst, least);
                }
            }
        }
        try expectEqual(.animated, stage.ragdoll().state);
        std.debug.print("\n[remembered] {t}, side {d}: at most {d:.3} m off", .{ who, side, worst });
    };
    std.debug.print("\n", .{});
}
