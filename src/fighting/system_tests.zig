const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const Transform = @import("../math/transform.zig").Transform;
const fighter_mod = @import("../components/fighter.zig");
const stage_mod = @import("../components/fight_stage.zig");
const match_mod = @import("match.zig");
const frame_data = @import("frame_data.zig");
const system = @import("system.zig");

const Animator = @import("../components/animator.zig").Animator;
const HitFlash = @import("../components/hit_flash.zig").HitFlash;
const PostProcess = @import("../components/post_process.zig").PostProcess;
const FightCamera = @import("../components/fight_camera.zig").FightCamera;
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;

const World = world_mod.World;
const Fighter = fighter_mod.Fighter;
const FightStage = stage_mod.FightStage;

const rei_json = @embedFile("fixtures/rei.moves.json");
const rei_path = "assets/fighters/rei.moves.json";

/// A pretend input map: which action names are held, per player.
const Pad = struct {
    held: [2][8][]const u8 = .{ @splat(""), @splat("") },
    counts: [2]usize = .{ 0, 0 },
    /// The slot each player borrows its prefixed names from (`InputSource.borrow`):
    /// the keyboard's, 1, until a player holds a controller of its own.
    borrows: [2]u8 = .{ 1, 1 },

    fn press(self: *Pad, player: u8, name: []const u8) void {
        const slot = player - 1;
        self.held[slot][self.counts[slot]] = name;
        self.counts[slot] += 1;
    }

    fn releaseAll(self: *Pad) void {
        self.counts = .{ 0, 0 };
    }

    fn source(self: *Pad) system.InputSource {
        return .{ .context = self, .heldFn = heldFn, .borrowFn = borrowFn };
    }

    fn borrowFn(context: *anyopaque, player: u8) u8 {
        const self: *Pad = @ptrCast(@alignCast(context));
        if (player < 1 or player > 2) return 0;
        return self.borrows[player - 1];
    }

    fn heldFn(context: *anyopaque, player: u8, name: []const u8) bool {
        const self: *Pad = @ptrCast(@alignCast(context));
        if (player < 1 or player > 2) return false;
        for (self.held[player - 1][0..self.counts[player - 1]]) |held| {
            if (std.mem.eql(u8, held, name)) return true;
        }
        return false;
    }
};

/// Records every event.
const Log = struct {
    events: [64]match_mod.Event = undefined,
    names: [64][]const u8 = undefined,
    count: usize = 0,

    fn sink(self: *Log) system.EventSink {
        return .{ .context = self, .recordFn = record };
    }

    fn record(context: *anyopaque, _: world_mod.Entity, _: world_mod.Entity, _: world_mod.Entity, event: match_mod.Event, name: []const u8) void {
        const self: *Log = @ptrCast(@alignCast(context));
        if (self.count == self.events.len) return;
        self.events[self.count] = event;
        self.names[self.count] = name;
        self.count += 1;
    }

    fn countOf(self: *const Log, kind: match_mod.Event.Kind) usize {
        var total: usize = 0;
        for (self.events[0..self.count]) |event| total += @intFromBool(event.kind == kind);
        return total;
    }
};

const Arena = struct {
    world: World,
    library: system.Library,
    stage: world_mod.Entity,
    fighters: [2]world_mod.Entity,

    fn init(start_distance: f32) !Arena {
        var world = World.init(std.testing.allocator);
        errdefer world.deinit();
        var library = system.Library.init(std.testing.allocator);
        errdefer library.deinit();
        var diagnostic: frame_data.Diagnostic = .{};
        try library.put(rei_path, rei_json, &diagnostic);

        var fighters: [2]world_mod.Entity = undefined;
        for (&fighters, 0..) |*entity, index| {
            entity.* = try world.createEntity();
            try world.setComponent(entity.*, Transform, .{});
            var component: Fighter = .{ .player = @intCast(index + 1) };
            component.setMoveset(rei_path);
            try world.setComponent(entity.*, Fighter, component);
        }
        const stage = try world.createEntity();
        try world.setComponent(stage, Transform, .{ .position = .{ 0, 0.5, -2, 0 } });
        try world.setComponent(stage, FightStage, .{
            .fighter_a = fighters[0],
            .fighter_b = fighters[1],
            .start_distance = start_distance,
            .intro_frames = 10,
            .outro_frames = 20,
            .round_seconds = 10,
        });
        return .{ .world = world, .library = library, .stage = stage, .fighters = fighters };
    }

    fn deinit(self: *Arena) void {
        self.library.deinit();
        self.world.deinit();
    }

    fn step(self: *Arena, pad: *Pad, log: ?*Log) void {
        system.tick(&self.world, &self.library, pad.source(), if (log) |events| events.sink() else null, 1.0 / 60.0);
    }

    fn fighter(self: *Arena, index: usize) *const Fighter {
        return self.world.getComponent(self.fighters[index], Fighter).?;
    }

    fn stageState(self: *Arena) *const FightStage {
        return self.world.getComponent(self.stage, FightStage).?;
    }
};

test "a stage starts its round at the marks with full health, then lets the fight begin" {
    var arena = try Arena.init(2.4);
    defer arena.deinit();
    var pad: Pad = .{};
    pad.press(1, "right");
    arena.step(&pad, null);
    try std.testing.expectEqual(stage_mod.Phase.intro, arena.stageState().phase);
    try std.testing.expectEqual(@as(i32, 1000), arena.fighter(0).health);
    // Held input does nothing in the intro.
    const start = arena.world.getComponent(arena.fighters[0], Transform).?.position;
    try std.testing.expectApproxEqAbs(@as(f32, -1.2), start[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), start[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -2), start[2], 1e-5);
    for (0..9) |_| arena.step(&pad, null);
    try std.testing.expectEqual(stage_mod.Phase.fight, arena.stageState().phase);
    try std.testing.expectApproxEqAbs(@as(f32, -1.2), arena.world.getComponent(arena.fighters[0], Transform).?.position[0], 1e-5);
    arena.step(&pad, null);
    try std.testing.expectEqual(match_mod.Action.walk_forward, arena.fighter(0).action);
    try std.testing.expect(arena.world.getComponent(arena.fighters[0], Transform).?.position[0] > -1.2);
    // The fighters face each other: A looks +X, B looks -X.
    try std.testing.expect(arena.world.getComponent(arena.fighters[0], Transform).?.rotation[1] > 0);
    try std.testing.expect(arena.world.getComponent(arena.fighters[1], Transform).?.rotation[1] < 0);
}

test "a press of the light action is a jab that hits and is reported with its move's name" {
    var arena = try Arena.init(0.7);
    defer arena.deinit();
    var pad: Pad = .{};
    var log: Log = .{};
    for (0..12) |_| arena.step(&pad, &log);
    pad.press(1, "light");
    arena.step(&pad, &log);
    pad.releaseAll();
    for (0..10) |_| arena.step(&pad, &log);
    try std.testing.expectEqual(@as(usize, 1), log.countOf(.hit));
    try std.testing.expectEqualStrings("5L", log.names[0]);
    try std.testing.expectEqual(@as(i32, 970), arena.fighter(1).health);
    try std.testing.expect(arena.stageState().shake > 0);
}

test "a fighter reads its own player slot by the plain action name" {
    var arena = try Arena.init(0.7);
    defer arena.deinit();
    var pad: Pad = .{};
    var log: Log = .{};
    for (0..12) |_| arena.step(&pad, &log);
    pad.press(2, "light");
    arena.step(&pad, &log);
    pad.releaseAll();
    for (0..10) |_| arena.step(&pad, &log);
    try std.testing.expectEqual(@as(usize, 1), log.countOf(.hit));
    try std.testing.expectEqual(@as(u1, 1), log.events[0].attacker);
    try std.testing.expectEqual(@as(i32, 970), arena.fighter(0).health);
}

test "player two on player one's keyboard reads slot 1 through its prefix" {
    var arena = try Arena.init(0.7);
    defer arena.deinit();
    arena.world.getComponentMut(arena.fighters[1], Fighter).?.setInputPrefix("p2_");
    var pad: Pad = .{};
    var log: Log = .{};
    for (0..12) |_| arena.step(&pad, &log);
    pad.press(1, "p2_light");
    arena.step(&pad, &log);
    pad.releaseAll();
    for (0..10) |_| arena.step(&pad, &log);
    try std.testing.expectEqual(@as(usize, 1), log.countOf(.hit));
    try std.testing.expectEqual(@as(u1, 1), log.events[0].attacker);
    try std.testing.expectEqual(@as(i32, 970), arena.fighter(0).health);
}

// Run 8's game named every action with a prefix, and player 2's own
// controller drove nothing: a fighter read its prefixed names from slot 1 alone.
test "player two's own controller drives a prefixed fighter through its prefix" {
    var arena = try Arena.init(0.7);
    defer arena.deinit();
    arena.world.getComponentMut(arena.fighters[1], Fighter).?.setInputPrefix("p2_");
    var pad: Pad = .{};
    var log: Log = .{};
    for (0..12) |_| arena.step(&pad, &log);
    pad.press(2, "p2_light");
    arena.step(&pad, &log);
    pad.releaseAll();
    for (0..10) |_| arena.step(&pad, &log);
    try std.testing.expectEqual(@as(usize, 1), log.countOf(.hit));
    try std.testing.expectEqual(@as(u1, 1), log.events[0].attacker);
    try std.testing.expectEqual(@as(i32, 970), arena.fighter(0).health);
}

// Run 8's game bound `p2_light` to a key AND to a pad button, so player 1's pad
// pressed it in slot 1 too: the fighter of a player who holds a controller
// reads only that controller.
test "a player holding its own controller is not driven from the keyboard's slot" {
    var arena = try Arena.init(0.7);
    defer arena.deinit();
    arena.world.getComponentMut(arena.fighters[1], Fighter).?.setInputPrefix("p2_");
    var pad: Pad = .{ .borrows = .{ 0, 0 } };
    var log: Log = .{};
    for (0..12) |_| arena.step(&pad, &log);
    pad.press(1, "p2_light");
    arena.step(&pad, &log);
    pad.releaseAll();
    for (0..10) |_| arena.step(&pad, &log);
    try std.testing.expectEqual(@as(usize, 0), log.countOf(.hit));
    try std.testing.expectEqual(@as(i32, 1000), arena.fighter(0).health);
    // Nobody holds one for player 2 now: the keyboard's `p2_` keys are theirs.
    pad.borrows = .{ 0, 1 };
    pad.press(1, "p2_light");
    arena.step(&pad, &log);
    pad.releaseAll();
    for (0..10) |_| arena.step(&pad, &log);
    try std.testing.expectEqual(@as(usize, 1), log.countOf(.hit));
    try std.testing.expectEqual(@as(u1, 1), log.events[0].attacker);
}

// Run 7's game put both fighters on player 1, each with its own prefix, and
// `left` moved them both.
test "two fighters on one player: a prefixed one answers to its prefix alone" {
    var arena = try Arena.init(2.4);
    defer arena.deinit();
    const second = arena.world.getComponentMut(arena.fighters[1], Fighter).?;
    second.player = 1;
    second.setInputPrefix("p2_");
    var pad: Pad = .{};
    for (0..11) |_| arena.step(&pad, null);
    pad.press(1, "right");
    arena.step(&pad, null);
    try std.testing.expectEqual(match_mod.Action.walk_forward, arena.fighter(0).action);
    try std.testing.expectEqual(match_mod.Action.idle, arena.fighter(1).action);
    pad.releaseAll();
    pad.press(1, "p2_left");
    arena.step(&pad, null);
    try std.testing.expectEqual(match_mod.Action.idle, arena.fighter(0).action);
    try std.testing.expectEqual(match_mod.Action.walk_forward, arena.fighter(1).action);
}

test "a KO ends the round, the next starts fresh, two wins end the match" {
    var arena = try Arena.init(0.7);
    defer arena.deinit();
    var pad: Pad = .{};
    var log: Log = .{};
    for (0..2) |round| {
        for (0..12) |_| arena.step(&pad, &log);
        try std.testing.expectEqual(stage_mod.Phase.fight, arena.stageState().phase);
        try std.testing.expectEqual(@as(u8, @intCast(round + 1)), arena.stageState().round);
        try std.testing.expectEqual(@as(i32, 1000), arena.fighter(1).health);
        arena.world.getComponentMut(arena.fighters[1], Fighter).?.state.health = 10;
        pad.press(1, "light");
        arena.step(&pad, &log);
        pad.releaseAll();
        for (0..10) |_| arena.step(&pad, &log);
        try std.testing.expectEqual(stage_mod.Phase.round_over, arena.stageState().phase);
        try std.testing.expectEqual(@as(u8, @intCast(round + 1)), arena.stageState().wins_a);
        for (0..21) |_| arena.step(&pad, &log);
    }
    try std.testing.expectEqual(stage_mod.Phase.match_over, arena.stageState().phase);
    try std.testing.expectEqual(@as(usize, 2), log.countOf(.ko));
}

test "the timer runs out and the healthier fighter takes the round" {
    var arena = try Arena.init(2.4);
    defer arena.deinit();
    var pad: Pad = .{};
    for (0..11) |_| arena.step(&pad, null);
    try std.testing.expectEqual(@as(u16, 10), arena.stageState().time_left);
    arena.world.getComponentMut(arena.fighters[0], Fighter).?.state.health = 500;
    for (0..60) |_| arena.step(&pad, null);
    try std.testing.expectEqual(@as(u16, 9), arena.stageState().time_left);
    for (0..9 * 60) |_| arena.step(&pad, null);
    try std.testing.expectEqual(stage_mod.Phase.round_over, arena.stageState().phase);
    try std.testing.expectEqual(@as(u8, 0), arena.stageState().wins_a);
    try std.testing.expectEqual(@as(u8, 1), arena.stageState().wins_b);
}

test "a fighter whose moveset will not load waits, and says so once" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var library = system.Library.init(std.testing.allocator);
    defer library.deinit();
    const first = try world.createEntity();
    const second = try world.createEntity();
    var fighter: Fighter = .{};
    fighter.setMoveset("assets/missing.moves.json");
    try world.setComponent(first, Fighter, fighter);
    try world.setComponent(second, Fighter, fighter);
    const stage = try world.createEntity();
    try world.setComponent(stage, FightStage, .{ .fighter_a = first, .fighter_b = second });
    var pad: Pad = .{};
    for (0..3) |_| system.tick(&world, &library, pad.source(), null, 1.0 / 60.0);
    try std.testing.expect(!world.getComponent(first, Fighter).?.ready);
    try std.testing.expectEqual(stage_mod.Phase.intro, world.getComponent(stage, FightStage).?.phase);
}

test "the fight's state lives in the components: copying them is a save" {
    var arena = try Arena.init(1.0);
    defer arena.deinit();
    var pad: Pad = .{};
    for (0..12) |_| arena.step(&pad, null);
    pad.press(1, "right");
    pad.press(2, "light");
    for (0..5) |_| arena.step(&pad, null);
    const saved_fighters = [2]Fighter{ arena.fighter(0).*, arena.fighter(1).* };
    const saved_stage = arena.stageState().*;
    var script = [_]struct { player: u8, name: []const u8 }{ .{ .player = 1, .name = "medium" }, .{ .player = 2, .name = "down" }, .{ .player = 1, .name = "heavy" } };
    var first_run: [2]i32 = undefined;
    for (0..2) |run| {
        if (run == 1) {
            arena.world.getComponentMut(arena.fighters[0], Fighter).?.* = saved_fighters[0];
            arena.world.getComponentMut(arena.fighters[1], Fighter).?.* = saved_fighters[1];
            arena.world.getComponentMut(arena.stage, FightStage).?.* = saved_stage;
        }
        for (script) |entry| {
            pad.releaseAll();
            pad.press(entry.player, entry.name);
            for (0..20) |_| arena.step(&pad, null);
        }
        const now = [2]i32{ arena.fighter(0).state.x, arena.fighter(1).state.health };
        if (run == 0) first_run = now else try std.testing.expectEqual(first_run, now);
    }
    _ = &script;
}

test "each frame writes the boxes a fighter shows, for the overlay" {
    var arena = try Arena.init(0.7);
    defer arena.deinit();
    var pad: Pad = .{};
    for (0..12) |_| arena.step(&pad, null);
    const idle_boxes = arena.fighter(0).shownBoxes();
    // Standing: one hurt box and the push box, nothing attacking.
    try std.testing.expectEqual(@as(usize, 2), idle_boxes.len);
    try std.testing.expectEqual(frame_data.BoxKind.hurt, idle_boxes[0].kind);
    try std.testing.expectEqual(frame_data.BoxKind.push, idle_boxes[1].kind);
    // Fighter A stands at -0.35 m on a stage at x 0: its hurt box spans -0.6 .. -0.1, on the stage's plane.
    try std.testing.expectApproxEqAbs(@as(f32, -0.6), idle_boxes[0].min[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), idle_boxes[0].min[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -2), arena.fighter(0).plane_z, 1e-6);
    // On the jab's active frames a hit box is shown too.
    pad.press(1, "light");
    arena.step(&pad, null);
    pad.releaseAll();
    // The press is the jab's frame 1; its hit box is out on frames 5 to 7.
    for (0..4) |_| arena.step(&pad, null);
    var saw_hit = false;
    for (arena.fighter(0).shownBoxes()) |shown| saw_hit = saw_hit or shown.kind == .hit;
    try std.testing.expect(saw_hit);
}

test "a super's first frame marks the stage for the camera's close shot" {
    var arena = try Arena.init(0.9);
    defer arena.deinit();
    var pad: Pad = .{};
    for (0..12) |_| arena.step(&pad, null);
    arena.world.getComponentMut(arena.fighters[0], Fighter).?.state.meter = 1000;
    const motion_steps = [_][]const []const u8{ &.{"down"}, &.{ "down", "right" }, &.{ "right", "special" } };
    for (motion_steps) |held| {
        pad.releaseAll();
        for (held) |name| pad.press(1, name);
        arena.step(&pad, null);
    }
    try std.testing.expectEqual(@as(u8, 1), arena.stageState().cinematic_side);
    try std.testing.expect(arena.stageState().cinematic_frames > 20);
    pad.releaseAll();
    for (0..60) |_| arena.step(&pad, null);
    try std.testing.expectEqual(@as(u8, 0), arena.stageState().cinematic_side);
}

test "training mode: no timer, health back to full after a combo, the advantage measured" {
    var arena = try Arena.init(0.7);
    defer arena.deinit();
    arena.world.getComponentMut(arena.stage, FightStage).?.training = true;
    var pad: Pad = .{};
    for (0..12) |_| arena.step(&pad, null);
    pad.press(1, "light");
    arena.step(&pad, null);
    pad.releaseAll();
    // The jab connects on its frame 5; then hit-stop, then the stuns run out.
    for (0..40) |_| arena.step(&pad, null);
    try std.testing.expectEqual(@as(i32, 1000), arena.fighter(1).health);
    try std.testing.expectEqual(@as(i32, 3), arena.stageState().advantage);
    try std.testing.expectEqual(@as(u16, 10), arena.stageState().time_left);
    for (0..120) |_| arena.step(&pad, null);
    try std.testing.expectEqual(@as(u16, 10), arena.stageState().time_left);
}

test "training mode: the block-all dummy blocks a low and a mid" {
    var arena = try Arena.init(0.7);
    defer arena.deinit();
    const stage = arena.world.getComponentMut(arena.stage, FightStage).?;
    stage.training = true;
    stage.dummy = .block_all;
    var pad: Pad = .{};
    var log: Log = .{};
    for (0..12) |_| arena.step(&pad, &log);
    pad.press(1, "down");
    pad.press(1, "light");
    arena.step(&pad, &log);
    pad.releaseAll();
    pad.press(1, "down");
    for (0..30) |_| arena.step(&pad, &log);
    pad.releaseAll();
    pad.press(1, "medium");
    arena.step(&pad, &log);
    pad.releaseAll();
    for (0..40) |_| arena.step(&pad, &log);
    try std.testing.expectEqual(@as(usize, 2), log.countOf(.block));
    try std.testing.expectEqual(@as(usize, 0), log.countOf(.hit));
    // A blocked jab on its first frame: blockstun 10 - (16 - 5) = -1.
    try std.testing.expect(arena.stageState().advantage < 0);
}

test "training mode: a recording of player two plays back the same" {
    var arena = try Arena.init(2.4);
    defer arena.deinit();
    const stage = arena.world.getComponentMut(arena.stage, FightStage).?;
    stage.training = true;
    stage.dummy = .record;
    var pad: Pad = .{};
    for (0..12) |_| arena.step(&pad, null);
    // Player two walks forward (left, for Kai) for 20 frames.
    const start = arena.fighter(1).state.x;
    pad.press(2, "left");
    for (0..20) |_| arena.step(&pad, null);
    pad.releaseAll();
    const walked = start - arena.fighter(1).state.x;
    try std.testing.expect(walked > 0);
    arena.world.getComponentMut(arena.stage, FightStage).?.dummy = .playback;
    const before = arena.fighter(1).state.x;
    // The recording is the 2 fight frames before the press, then the 20 of it.
    for (0..22) |_| arena.step(&pad, null);
    // Played back with nobody pressing: the same walk forward, as far.
    try std.testing.expect(before - arena.fighter(1).state.x >= walked);
}

/// The pose a fighter's `Animator` shows now: its clip and time.
const Shown = struct {
    clip: [64]u8 = @splat(0),
    clip_len: u8 = 0,
    time: f32 = 0,
    loop: bool = false,

    fn of(animator: *const Animator) Shown {
        return .{ .clip = animator.clip, .clip_len = animator.clip_len, .time = animator.time, .loop = animator.loop };
    }

    fn name(self: *const Shown) []const u8 {
        return self.clip[0..self.clip_len];
    }
};

test "a fighter's model plays its move at the move's frame: the clip time is the frame over 60" {
    var arena = try Arena.init(0.7);
    defer arena.deinit();
    // The model on the fighter, and a second node of it (a head) on a child:
    // both are posed, and neither keeps a clock of its own.
    try arena.world.setComponent(arena.fighters[0], Animator, .{});
    const head = try arena.world.createEntity();
    try arena.world.setParent(head, arena.fighters[0]);
    try arena.world.setComponent(head, Animator, .{ .playing = true, .time = 3 });
    var pad: Pad = .{};
    for (0..12) |_| arena.step(&pad, null);
    for ([_]world_mod.Entity{ arena.fighters[0], head }) |entity| {
        const animator = arena.world.getComponent(entity, Animator).?;
        try std.testing.expectEqualStrings("idle", animator.getClip());
        try std.testing.expect(animator.loop and !animator.playing);
        try std.testing.expectEqual(@as(f32, @floatFromInt(arena.fighter(0).state.frame)) / 60.0, animator.time);
    }
    pad.press(1, "light");
    arena.step(&pad, null);
    pad.releaseAll();
    var frames_seen: usize = 0;
    var hit_stop_frames: usize = 0;
    var last_time: f32 = -1;
    while (arena.fighter(0).state.action == .attack) : (arena.step(&pad, null)) {
        const state = arena.fighter(0).state;
        for ([_]world_mod.Entity{ arena.fighters[0], head }) |entity| {
            const animator = arena.world.getComponent(entity, Animator).?;
            try std.testing.expectEqualStrings("5L", animator.getClip());
            try std.testing.expectEqual(@as(f32, @floatFromInt(state.frame)) / 60.0, animator.time);
            try std.testing.expect(!animator.loop and !animator.playing);
        }
        // Hit-stop freezes the frame, and so the pose.
        const time = arena.world.getComponent(arena.fighters[0], Animator).?.time;
        if (time == last_time) hit_stop_frames += 1;
        last_time = time;
        frames_seen += 1;
        if (frames_seen > 64) return error.TestUnexpectedResult;
    }
    // The jab's frames 1 to 15 (its 16th settles to neutral inside the step,
    // so the fighter acts on the 17th) and its eight of hit-stop.
    try std.testing.expectEqual(@as(usize, 15 + 8), frames_seen);
    try std.testing.expectEqual(@as(usize, 8), hit_stop_frames);
    try std.testing.expectEqualStrings("idle", arena.world.getComponent(arena.fighters[0], Animator).?.getClip());
}

test "a rollback puts the pose back, and the frames played again pose the same" {
    var arena = try Arena.init(0.7);
    defer arena.deinit();
    for (arena.fighters) |entity| try arena.world.setComponent(entity, Animator, .{});
    var pad: Pad = .{};
    for (0..12) |_| arena.step(&pad, null);
    pad.press(1, "light");
    arena.step(&pad, null);
    pad.releaseAll();
    for (0..3) |_| arena.step(&pad, null);
    // Mid-jab, just before it connects: save.
    var saved = try WorldSnapshot.capture(std.testing.allocator, &arena.world);
    defer saved.deinit(std.testing.allocator);
    const at_save = [2]Shown{
        Shown.of(arena.world.getComponent(arena.fighters[0], Animator).?),
        Shown.of(arena.world.getComponent(arena.fighters[1], Animator).?),
    };
    try std.testing.expectEqualStrings("5L", at_save[0].name());
    // The straight run: the jab lands, hit-stop, the other reels.
    var straight: [40][2]Shown = undefined;
    for (&straight) |*frame| {
        arena.step(&pad, null);
        for (frame, arena.fighters) |*shown, entity| shown.* = Shown.of(arena.world.getComponent(entity, Animator).?);
    }
    try std.testing.expectEqualStrings("hitstun", straight[10][1].name());
    // Roll back: the pose is the saved one again.
    try saved.restore(&arena.world);
    for (at_save, arena.fighters) |expected, entity| {
        const now = Shown.of(arena.world.getComponent(entity, Animator).?);
        try std.testing.expectEqualStrings(expected.name(), now.name());
        try std.testing.expectEqual(expected.time, now.time);
    }
    // And the same frames played again pose frame for frame the same.
    for (straight, 0..) |frame, index| {
        arena.step(&pad, null);
        for (frame, arena.fighters) |expected, entity| {
            const now = Shown.of(arena.world.getComponent(entity, Animator).?);
            errdefer std.debug.print("frame {d}: {s} {d} vs {s} {d}\n", .{ index, expected.name(), expected.time, now.name(), now.time });
            try std.testing.expectEqualStrings(expected.name(), now.name());
            try std.testing.expectEqual(expected.time, now.time);
            try std.testing.expectEqual(expected.loop, now.loop);
        }
    }
}

/// A fighter with a jab and a super whose hit shows impact frames.
const tester_json =
    \\{ "name": "Tester", "buttons": "LS",
    \\  "standing": { "hurt": [[-0.25, 0, 0.5, 1.7]], "push": [-0.2, 0, 0.4, 1.6] },
    \\  "moves": [
    \\    { "name": "5L", "command": "L", "frames": 16,
    \\      "boxes": [{ "frames": [5, 7], "kind": "hit", "box": [0.2, 1.1, 0.55, 0.25] }],
    \\      "hit": { "damage": 30, "hitstun": 14, "blockstun": 10, "hitstop": 8 } },
    \\    { "name": "Super", "command": "S", "level": "super", "frames": 40,
    \\      "boxes": [{ "frames": [5, 8], "kind": "hit", "box": [0.2, 0.5, 1.0, 1.0] }],
    \\      "hit": { "damage": 100, "hitstun": 30, "hitstop": 16, "impact_frames": 4 } }
    \\  ] }
;

test "a hit flashes the one it hits, and a super's hit shows the fight camera's impact frames" {
    var arena = try Arena.init(0.7);
    defer arena.deinit();
    var diagnostic: frame_data.Diagnostic = .{};
    try arena.library.put(rei_path, tester_json, &diagnostic);
    // Both fighters can flash; the defender's model is a child too.
    for (arena.fighters) |entity| try arena.world.setComponent(entity, HitFlash, .{});
    const body = try arena.world.createEntity();
    try arena.world.setParent(body, arena.fighters[1]);
    try arena.world.setComponent(body, HitFlash, .{});
    // The fight's camera, with the impact look set up but not running.
    const camera = try arena.world.createEntity();
    try arena.world.setComponent(camera, Transform, .{});
    try arena.world.setComponent(camera, FightCamera, .{ .stage = arena.stage });
    try arena.world.setComponent(camera, PostProcess, .{ .impact_style = .invert_posterize });
    // Another camera, not this fight's: never touched.
    const other = try arena.world.createEntity();
    try arena.world.setComponent(other, Transform, .{});
    try arena.world.setComponent(other, PostProcess, .{});

    var pad: Pad = .{};
    var log: Log = .{};
    for (0..12) |_| arena.step(&pad, &log);
    pad.press(1, "light");
    arena.step(&pad, &log);
    pad.releaseAll();
    while (log.countOf(.hit) == 0) {
        arena.step(&pad, &log);
        if (arena.stageState().frame > 60) return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(f32, 1), arena.world.getComponent(arena.fighters[1], HitFlash).?.strength);
    try std.testing.expectEqual(@as(f32, 1), arena.world.getComponent(body, HitFlash).?.strength);
    try std.testing.expectEqual(@as(f32, 0), arena.world.getComponent(arena.fighters[0], HitFlash).?.strength);
    // A jab has no impact frames.
    try std.testing.expectEqual(@as(i32, 0), arena.world.getComponent(camera, PostProcess).?.impact_frames);

    // Let it all settle, then the super.
    for (0..60) |_| arena.step(&pad, &log);
    arena.world.getComponentMut(arena.fighters[1], HitFlash).?.strength = 0;
    pad.press(1, "special");
    arena.step(&pad, &log);
    pad.releaseAll();
    const hits_before = log.countOf(.hit);
    while (log.countOf(.hit) == hits_before) {
        arena.step(&pad, &log);
        if (arena.stageState().frame > 200) return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(i32, 4), arena.world.getComponent(camera, PostProcess).?.impact_frames);
    try std.testing.expectEqual(@as(i32, 0), arena.world.getComponent(other, PostProcess).?.impact_frames);
    try std.testing.expectEqual(@as(f32, 1), arena.world.getComponent(arena.fighters[1], HitFlash).?.strength);
}

test "a blocked hit flashes nobody" {
    var arena = try Arena.init(0.7);
    defer arena.deinit();
    for (arena.fighters) |entity| try arena.world.setComponent(entity, HitFlash, .{});
    var pad: Pad = .{};
    var log: Log = .{};
    for (0..12) |_| arena.step(&pad, &log);
    pad.press(2, "right"); // back, for the one facing left
    pad.press(1, "light");
    arena.step(&pad, &log);
    pad.releaseAll();
    pad.press(2, "right");
    for (0..20) |_| arena.step(&pad, &log);
    try std.testing.expectEqual(@as(usize, 1), log.countOf(.block));
    try std.testing.expectEqual(@as(f32, 0), arena.world.getComponent(arena.fighters[1], HitFlash).?.strength);
}
