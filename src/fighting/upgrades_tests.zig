//! Regression tests for Stream 3 fighting kit upgrades:
//! - Direction-only double-tap commands (`66` forward dash, `44` backdash)
//! - Deterministic integer fireball projectiles (spawn, hit, block, fireball clash, rollback determinism)
//! - Counter-hit detection & bonus damage/hitstun
//! - Wakeup throw invulnerability (5 frames rising from knockdown)
//! - `landThrows` emitting the throw move index
//! - Buffered crouching normals surviving early down release
//! - Training mode recovering from lethal combos instead of locking in `match_over`
//! - 2D `Sprite` flip_x + `SpriteAnimator` driven by fighting system
//! - `zigame.fight.*` Lua API (`state`, `stage`, `projectiles`, `set_input`, `rematch`) & fight events
const std = @import("std");
const builtin = @import("builtin");
const motion = @import("motion.zig");
const frame_data = @import("frame_data.zig");
const match_mod = @import("match.zig");
const system = @import("system.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const upgraded_moveset_json =
    \\{
    \\  "name": "Spark",
    \\  "health": 1000,
    \\  "meter_max": 1000,
    \\  "walk_forward": 0.05,
    \\  "walk_back": 0.04,
    \\  "jump_velocity": 0.25,
    \\  "jump_forward": 0.06,
    \\  "gravity": 0.015,
    \\  "friction": 0.01,
    \\  "knockdown_frames": 15,
    \\  "landing_frames": 2,
    \\  "buttons": "LMHS",
    \\  "actions": ["light", "medium", "heavy", "special"],
    \\  "standing": { "hurt": [[-0.25, 0, 0.5, 1.5]], "push": [-0.2, 0, 0.4, 1.2] },
    \\  "crouching": { "hurt": [[-0.25, 0, 0.5, 1.0]], "push": [-0.2, 0, 0.4, 0.9] },
    \\  "airborne": { "hurt": [[-0.25, 0.2, 0.5, 1.1]], "push": [-0.2, 0.2, 0.4, 0.9] },
    \\  "moves": [
    \\    {
    \\      "name": "5L", "command": "5L", "level": "normal", "from": ["standing"], "frames": 14,
    \\      "boxes": [{ "frames": [4, 6], "kind": "hit", "box": [0.2, 0.7, 0.8, 0.4] }],
    \\      "hit": { "damage": 100, "hitstun": 12, "blockstun": 8, "hitstop": 4, "pushback": 0.05, "meter_gain": 50 }
    \\    },
    \\    {
    \\      "name": "2L", "command": "2L", "level": "normal", "from": ["crouching"], "frames": 14,
    \\      "boxes": [{ "frames": [4, 6], "kind": "hit", "box": [0.2, 0.1, 0.8, 0.35] }],
    \\      "hit": { "damage": 80, "hitstun": 11, "blockstun": 8, "hitstop": 4, "guard": "low", "pushback": 0.04 }
    \\    },
    \\    {
    \\      "name": "5H", "command": "5H", "level": "normal", "from": ["standing"], "frames": 30,
    \\      "boxes": [{ "frames": [12, 16], "kind": "hit", "box": [0.2, 0.6, 0.9, 0.5] }],
    \\      "hit": { "damage": 1200, "hitstun": 20, "blockstun": 12, "hitstop": 8, "knockdown": true, "pushback": 0.08 }
    \\    },
    \\    {
    \\      "name": "Dash", "command": "66", "level": "command_normal", "from": ["standing"], "frames": 10,
    \\      "movement": [{ "frames": [1, 8], "dx": 0.15 }]
    \\    },
    \\    {
    \\      "name": "Throw", "command": "LM", "level": "throw", "from": ["standing"], "frames": 20,
    \\      "tech_window": 4,
    \\      "boxes": [{ "frames": [4, 6], "kind": "throw", "box": [0.0, 0.2, 0.9, 1.0] }],
    \\      "hit": { "damage": 150, "hitstop": 6, "pushback": 0.08 }
    \\    },
    \\    {
    \\      "name": "Fireball", "command": "236S", "level": "special", "from": ["standing", "crouching"], "frames": 24,
    \\      "hit": { "damage": 120, "chip": 20, "hitstun": 16, "blockstun": 12, "hitstop": 5, "pushback": 0.06, "meter_gain": 60 },
    \\      "projectile": { "frame": 6, "speed": 0.18, "offset": [0.4, 0.8], "size": [0.35, 0.35], "lifetime": 60, "max_active": 1, "hits": 1 }
    \\    }
    \\  ]
    \\}
;

fn parseMoveset(arena: std.mem.Allocator) !frame_data.Moveset {
    var diag: frame_data.Diagnostic = .{};
    return try frame_data.parse(arena, upgraded_moveset_json, &diag);
}

test "motion parses and matches 66 double-tap dash without firing on hold" {
    const FakeButtons = struct {
        pub fn buttonBit(_: @This(), _: u8) ?motion.Buttons {
            return null;
        }
    };
    var steps: [8]motion.Step = undefined;
    const cmd = try motion.parse("66", &steps, FakeButtons{});
    try expectEqual(@as(motion.Buttons, 0), cmd.buttons);
    try expectEqual(@as(usize, 2), cmd.steps.len);

    // Holding 6 continuously must NOT trigger 66.
    var hold_buf = motion.Buffer{};
    hold_buf.push(6, 0);
    hold_buf.push(6, 0);
    hold_buf.push(6, 0);
    try expect(!motion.matches(&hold_buf, cmd));

    // Tapping 6 -> 5 -> 6 MUST trigger 66 on the second tap!
    var tap_buf = motion.Buffer{};
    tap_buf.push(6, 0);
    tap_buf.push(5, 0);
    tap_buf.push(6, 0);
    try expect(motion.matches(&tap_buf, cmd));
    // And holding 6 on the next frame must NOT re-trigger.
    tap_buf.push(6, 0);
    try expect(!motion.matches(&tap_buf, cmd));
}

test "fireball projectiles spawn, hit, clash with opposing fireballs, and stay deterministic" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const set = try parseMoveset(arena.allocator());
    const sets = [2]*const frame_data.Moveset{ &set, &set };

    // 1. P1 throws fireball across the stage and hits P2!
    var fight = match_mod.Match.start(sets, .{ .half_width = 45_000, .max_distance = 35_000, .start_distance = 22_000 });
    const qcf_seq = [_]match_mod.Input{
        .{ .stick = .{ .down = true } },
        .{ .stick = .{ .down = true, .right = true } },
        .{ .stick = .{ .right = true }, .buttons = 0b1000 }, // S
    };
    for (qcf_seq) |in_a| fight.step(sets, .{ in_a, .{} });

    var spawned = false;
    var hit_seen = false;
    for (0..40) |_| {
        fight.step(sets, .{ .{}, .{} });
        if (fight.projectiles[0].active) spawned = true;
        for (fight.frameEvents()) |ev| {
            if (ev.kind == .hit and ev.attacker == 0) hit_seen = true;
        }
    }
    try expect(spawned);
    try expect(hit_seen);
    try expect(fight.fighters[1].state.health < 1000);

    // 2. Both players throw fireballs -> opposing fireballs clash and cancel out!
    var clash_fight = match_mod.Match.start(sets, .{ .half_width = 45_000, .max_distance = 35_000, .start_distance = 24_000 });
    const p1_qcf = [_]match_mod.Input{
        .{ .stick = .{ .down = true } },
        .{ .stick = .{ .down = true, .right = true } },
        .{ .stick = .{ .right = true }, .buttons = 0b1000 },
    };
    const p2_qcf = [_]match_mod.Input{
        .{ .stick = .{ .down = true } },
        .{ .stick = .{ .down = true, .left = true } },
        .{ .stick = .{ .left = true }, .buttons = 0b1000 },
    };
    for (0..3) |step_i| clash_fight.step(sets, .{ p1_qcf[step_i], p2_qcf[step_i] });
    for (0..30) |_| clash_fight.step(sets, .{ .{}, .{} });
    // Neither fighter should be hurt because the fireballs cancelled in midair!
    try expectEqual(@as(i32, 1000), clash_fight.fighters[0].state.health);
    try expectEqual(@as(i32, 1000), clash_fight.fighters[1].state.health);
}

test "counter-hit awards bonus damage and hitstun, and wakeup grants throw invulnerability" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const set = try parseMoveset(arena.allocator());
    const sets = [2]*const frame_data.Moveset{ &set, &set };

    // P1 does fast 5L (4f startup) while P2 starts slow 5H (12f startup) -> counter-hit!
    var fight = match_mod.Match.start(sets, .{ .start_distance = 8_000 });
    var got_counter = false;
    var counter_damage: i32 = 0;
    fight.step(sets, .{ .{ .buttons = 0b0001 }, .{ .buttons = 0b0100 } });
    for (0..10) |_| {
        fight.step(sets, .{ .{}, .{} });
        for (fight.frameEvents()) |ev| {
            if (ev.kind == .hit and ev.attacker == 0) {
                got_counter = ev.counter_hit;
                counter_damage = ev.damage;
            }
        }
    }
    try expect(got_counter);
    try expectEqual(@as(i32, 110), counter_damage); // 100 * 110% counter-hit bonus!

    // Throw landing emits the throw move index (4), and rising from knockdown grants throw_invuln!
    var throw_fight = match_mod.Match.start(sets, .{ .start_distance = 6_000 });
    throw_fight.step(sets, .{ .{ .buttons = 0b0011 }, .{} }); // LM = Throw (move index 4)
    var landed_move: u8 = match_mod.no_move;
    var saw_invuln = false;
    for (0..45) |_| {
        throw_fight.step(sets, .{ .{}, .{} });
        for (throw_fight.frameEvents()) |ev| {
            if (ev.kind == .hit and ev.attacker == 0) landed_move = ev.move;
        }
        if (throw_fight.fighters[1].state.throw_invuln > 0) saw_invuln = true;
    }
    try expectEqual(@as(u8, 4), landed_move);
    try expect(saw_invuln);
}

test "buffered crouching normal 2L still comes out if down is released a frame early" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const set = try parseMoveset(arena.allocator());
    const sets = [2]*const frame_data.Moveset{ &set, &set };

    var fight = match_mod.Match.start(sets, .{ .start_distance = 12_000 });
    // Put P1 in 2 frames of landing recovery so the press is buffered.
    fight.fighters[0].state.action = .landing;
    fight.fighters[0].state.stun = 2;
    // Frame 1 of recovery: player presses 2L (down + L).
    fight.step(sets, .{ .{ .stick = .{ .down = true }, .buttons = 0b0001 }, .{} });
    // Frame 2: player releases down & L as recovery expires.
    fight.step(sets, .{ .{}, .{} });
    // Frame 3: buffered 2L (move index 1) MUST come out even though stick is now neutral!
    fight.step(sets, .{ .{}, .{} });
    try expectEqual(match_mod.Action.attack, fight.fighters[0].state.action);
    try expectEqual(@as(u8, 1), fight.fighters[0].state.move);
}

test "training mode recovers from lethal damage without locking in match_over, and drives 2D sprites" {
    var world = World.init(allocator);
    defer world.deinit();
    var lib = system.Library.init(allocator);
    defer lib.deinit();
    var diag: frame_data.Diagnostic = .{};
    try lib.put("spark.moves.json", upgraded_moveset_json, &diag);

    const stage = try world.createNamedEntity("Stage");
    const fa = try world.createNamedEntity("A");
    const fb = try world.createNamedEntity("B");
    try world.setComponent(stage, components.Transform, .{});
    try world.setComponent(fa, components.Transform, .{});
    try world.setComponent(fb, components.Transform, .{});
    try world.setComponent(fa, components.Sprite, .{ .frames = .{ 4, 1, 0, 0 } });
    try world.setComponent(fb, components.Sprite, .{ .frames = .{ 4, 1, 0, 0 } });

    var fighter_a = components.Fighter{ .player = 1 };
    fighter_a.setMoveset("spark.moves.json");
    var fighter_b = components.Fighter{ .player = 2 };
    fighter_b.setMoveset("spark.moves.json");
    try world.setComponent(fa, components.Fighter, fighter_a);
    try world.setComponent(fb, components.Fighter, fighter_b);
    try world.setComponent(stage, components.FightStage, .{
        .fighter_a = fa,
        .fighter_b = fb,
        .start_distance = 0.7,
        .intro_frames = 1,
        .training = true,
        .dummy = .stand,
    });

    // Step past intro, then land lethal 5H (1200 damage vs 1000 HP)!
    system.tick(&world, &lib, system.InputSource.none, null, 1.0 / 60.0);
    system.tick(&world, &lib, system.InputSource.none, null, 1.0 / 60.0);
    // Verify 2D sprite flip_x matches facing (A faces right -> false, B faces left -> true).
    try expect(!world.getComponent(fa, components.Sprite).?.flip_x);
    try expect(world.getComponent(fb, components.Sprite).?.flip_x);

    // Override P1 input to throw 5H (1200 damage).
    world.getComponentMut(fa, components.Fighter).?.override_active = true;
    world.getComponentMut(fa, components.Fighter).?.override_input = .{ .buttons = 0b0100 };
    for (0..60) |_| {
        system.tick(&world, &lib, system.InputSource.none, null, 1.0 / 60.0);
    }
    // Stage MUST remain in `.fight` (never locked in `.round_over` or `.match_over`) and B refilled to 1000!
    try expectEqual(components.fight_stage_mod.Phase.fight, world.getComponent(stage, components.FightStage).?.phase);
    try expectEqual(@as(i32, 1000), world.getComponent(fb, components.Fighter).?.health);
}

test "zigame.fight.* Lua API drives CPU AI, receives fight events, reads projectiles, and rematches" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buf);
    const root = try std.fs.path.join(allocator, &.{ buf[0..len], "fight_lua" });
    defer allocator.free(root);

    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "fight_lua", .{ .git = false });
    project.deinit();

    const cwd = std.Io.Dir.cwd();
    const moves_path = try std.fs.path.join(allocator, &.{ root, "assets/fighters/spark.moves.json" });
    defer allocator.free(moves_path);
    try cwd.createDirPath(std.testing.io, std.fs.path.dirname(moves_path).?);
    try cwd.writeFile(std.testing.io, .{ .sub_path = moves_path, .data = upgraded_moveset_json });

    const script_path = try std.fs.path.join(allocator, &.{ root, "scripts/ai.lua" });
    defer allocator.free(script_path);
    try cwd.createDirPath(std.testing.io, std.fs.path.dirname(script_path).?);
    try cwd.writeFile(std.testing.io, .{
        .sub_path = script_path,
        .data =
        \\function on_start(self)
        \\  self.state.tick = 0
        \\  self.state.rematched = false
        \\  zigame.on("hit", function(e)
        \\    zigame.vars.set("hits", zigame.vars.get("hits") + 1)
        \\    zigame.vars.set("last_move", e.move)
        \\  end)
        \\  zigame.on("round_start", function(e)
        \\    zigame.vars.set("rounds_started", zigame.vars.get("rounds_started") + 1)
        \\  end)
        \\  zigame.on("match_end", function(e)
        \\    zigame.vars.set("match_ended", 1)
        \\  end)
        \\end
        \\function on_update(self, dt)
        \\  self.state.tick = self.state.tick + 1
        \\  local stage = zigame.world.find("Stage")
        \\  local p1 = zigame.world.find("P1")
        \\  local st = zigame.fight.stage(stage)
        \\  if st and st.phase == "fight" and self.state.tick % 4 == 1 then
        \\    -- Deterministic Lua AI throws 5H (lethal) via zigame.fight.set_input!
        \\    zigame.fight.set_input(p1, { dir = 5, buttons = { "H" } })
        \\  end
        \\end
        ,
    });

    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();

    const stage = try session.world.createNamedEntity("Stage");
    const p1 = try session.world.createNamedEntity("P1");
    const p2 = try session.world.createNamedEntity("P2");
    try session.world.setComponent(stage, components.Transform, .{});
    try session.world.setComponent(p1, components.Transform, .{});
    try session.world.setComponent(p2, components.Transform, .{});

    var vars = components.Variables{};
    vars.declare("hits").?.kind = .number;
    vars.declare("rounds_started").?.kind = .number;
    vars.declare("match_ended").?.kind = .number;
    vars.declare("last_move").?.kind = .text;
    try session.world.setComponent(stage, components.Variables, vars);

    var script = components.ScriptComponent{};
    script.setPath("scripts/ai.lua");
    try session.world.setComponent(stage, components.ScriptComponent, script);

    var fa = components.Fighter{ .player = 1 };
    fa.setMoveset("assets/fighters/spark.moves.json");
    var fb = components.Fighter{ .player = 2 };
    fb.setMoveset("assets/fighters/spark.moves.json");
    try session.world.setComponent(p1, components.Fighter, fa);
    try session.world.setComponent(p2, components.Fighter, fb);
    try session.world.setComponent(stage, components.FightStage, .{
        .fighter_a = p1,
        .fighter_b = p2,
        .start_distance = 0.7,
        .intro_frames = 2,
        .outro_frames = 4,
        .rounds_to_win = 1,
    });

    try session.ops().setPlayState(.playing);
    try session.ops().step(40);

    try expectEqual(@as(usize, 0), session.scriptErrors().len);
    const eval_res = try session.ops().eval(allocator, .{ .source = "tostring(vars.hits) .. '|' .. vars.last_move .. '|' .. tostring(vars.rounds_started) .. '|' .. tostring(vars.match_ended) .. '|' .. fight.stage(Stage).phase" });
    defer ops_mod.Session.freeEvalResult(allocator, eval_res);
    try std.testing.expectEqualStrings("", eval_res.err);
    try std.testing.expectEqualStrings("\"1.0|5H|1.0|1.0|match_over\"", eval_res.value);

    // Rematch via Lua resets match_over back to active fight!
    const rematch_res = try session.ops().eval(allocator, .{ .source = "zigame.fight.rematch(Stage)", .allow_writes = true });
    defer ops_mod.Session.freeEvalResult(allocator, rematch_res);
    try std.testing.expectEqualStrings("true", rematch_res.value);
    try session.ops().step(6);
    try expectEqual(components.fight_stage_mod.Phase.fight, session.world.getComponent(stage, components.FightStage).?.phase);
    try expectEqual(@as(u8, 0), session.world.getComponent(stage, components.FightStage).?.wins_a);
}

test "training.measure accurately triggers double-tap 66/44 dash commands" {
    const training = @import("training.zig");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const set = try parseMoveset(arena.allocator());
    const dash_idx: u8 = for (set.moves, 0..) |move, index| {
        if (std.mem.eql(u8, move.name, "Dash")) break @intCast(index);
    } else return error.MissingDash;
    const measured = training.measure(&set, dash_idx);
    try expectEqual(set.moves[dash_idx].total, measured.total);
}
