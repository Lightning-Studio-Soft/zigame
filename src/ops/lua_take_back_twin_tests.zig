//! **A chunk that fails, and the game that goes on** (docs/SCRIPTING.md → "The
//! agent's Lua"; `lua_take_back.zig`): one game is given chunks that fail, its
//! twin is given none, and the two stay alike, at once and frame by frame.
//! Each call alone, calls mixed at random, and what a take-back has to help
//! with: bodies broken in the chunk, ground dug in it, an id it handed on.
const std = @import("std");
const components = @import("../components/mod.zig");
const crowd = @import("../crowd/crowd.zig");
const ops_mod = @import("ops.zig");
const physics = @import("../physics/physics.zig");
const scene_set = @import("../scene/scene_set.zig");
const scripting = @import("../scripting/scripting.zig");
const serialization = @import("../scene/serialization.zig");
const stage = @import("lua_take_back_stage.zig");
const wav = @import("../audio/wav.zig");

const Session = ops_mod.Session;
const World = @import("../ecs/world.zig").World;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// How alike the two have to be. `nearly`: within a millimetre, for a chunk
/// that moved shapes in a 2D physics world (docs/PHYSICS.md → "A trial").
const Likeness = enum { exactly, nearly };

/// Two sessions of one game, as many frames into it.
const Twins = struct {
    game: stage.Game,
    frames: u32,
    /// The one that is given the chunks.
    one: *Session,
    twin: *Session,

    fn init(kind: stage.Kind, frames: u32) !Twins {
        var game = try stage.Game.init(kind);
        errdefer game.deinit();
        const one = try game.play(frames);
        errdefer one.deinit();
        return .{ .game = game, .frames = frames, .one = one, .twin = try game.play(frames) };
    }

    fn deinit(self: *Twins) void {
        self.one.deinit();
        self.twin.deinit();
        self.game.deinit();
    }

    /// Both from the start again.
    fn renew(self: *Twins) !void {
        const one = try self.game.play(self.frames);
        errdefer one.deinit();
        const twin = try self.game.play(self.frames);
        self.one.deinit();
        self.twin.deinit();
        self.one = one;
        self.twin = twin;
    }

    fn step(self: *Twins) !void {
        try self.one.ops().step(1);
        try self.twin.ops().step(1);
    }

    /// Give both a chunk that ends well.
    fn both(self: *Twins, source: []const u8) !void {
        for ([_]*Session{ self.one, self.twin }) |session| {
            allocator.free(try stage.answer(session, source));
            // The planets and the volumes follow the world before each chunk,
            // and only `one` has another to come.
            allocator.free(try stage.answer(session, "1"));
        }
    }

    /// Give `one` a chunk that fails with `why` in its error. What that left
    /// behind, in words, at once or within the next `steps` frames; null when
    /// nothing did.
    fn left(self: *Twins, source: []const u8, why: []const u8, steps: usize, likeness: Likeness) !?[]const u8 {
        try stage.fails(self.one, source, why);
        if (try difference(self.one, self.twin, likeness)) |what| return what;
        for (0..steps) |frame| {
            try self.step();
            const what = switch (likeness) {
                .exactly => try difference(self.one, self.twin, .exactly),
                .nearly => strayed(self.one, self.twin),
            } orelse continue;
            std.debug.print("{d} step(s) on: ", .{frame + 1});
            return what;
        }
        return null;
    }
};

/// What is not in `one` as it is in `twin`, in words. `nearly` leaves out the
/// bodies' own state.
fn difference(one: *Session, twin: *Session, likeness: Likeness) !?[]const u8 {
    if (one.stateDigest() != twin.stateDigest()) return "the digest";
    if (!try sameText(one, &one.world, &twin.world)) return "the scene's text";
    var entities = one.world.entityIterator();
    while (entities.next()) |entity| {
        if (!std.meta.eql(memberOf(one, entity), memberOf(twin, entity))) return "the scene something belongs to";
    }
    if (likeness == .exactly) {
        const bodies = try one.physics.?.saveState(allocator);
        defer allocator.free(bodies);
        const others = try twin.physics.?.saveState(allocator);
        defer allocator.free(others);
        if (!std.mem.eql(u8, bodies, others)) return "the bodies";
    }
    if (!std.meta.eql(one.physics.?.getGravity(), twin.physics.?.getGravity())) return "gravity";
    if (!sameEdits(one, twin)) return "what was dug";
    if (one.screens.shown().len != twin.screens.shown().len) return "how many screens are shown";
    for (one.screens.shown(), twin.screens.shown()) |shown, other| {
        if (shown.focus != other.focus) return "a screen's focus";
        if (!try sameText(one, &shown.world, &other.world)) return "a screen's text";
    }
    const draws = scripting.snapshot.randomState(one.scripts.?).?.*;
    if (!std.meta.eql(draws, scripting.snapshot.randomState(twin.scripts.?).?.*)) return "math.random";
    if (one.scripts.?.pending.items.len != twin.scripts.?.pending.items.len) return "the scripts' events";
    if (one.bus.queue.items.len != twin.bus.queue.items.len or one.bus.next.items.len != twin.bus.next.items.len) return "the events";
    // They step, strike and report in this order.
    if (!std.mem.eql(scene_set.Entity, one.crowds.instances.keys(), twin.crowds.instances.keys())) return "which crowds there are, or their order";
    if (crowdsDrawn(one) != crowdsDrawn(twin)) return "how many crowds are drawn";
    if (one.crowds.attacks.items.len != twin.crowds.attacks.items.len or one.crowds.deaths.items.len != twin.crowds.deaths.items.len) return "the crowds' reports";
    if (!std.meta.eql(one.scene_fade, twin.scene_fade)) return "the fade";
    if (one.time_scale != twin.time_scale) return "the time scale";
    if (one.quit_requested != twin.quit_requested) return "whether it is to end";
    if (one.cursor_locked != twin.cursor_locked or one.cursor_visible != twin.cursor_visible) return "the cursor";
    if (one.pending_scene_count != twin.pending_scene_count) return "the scenes that wait";
    if (one.pending_save_load_len != twin.pending_save_load_len) return "the save that waits";
    if (one.gameflow.pending_count != twin.gameflow.pending_count) return "the levels that wait";
    if (one.play_state != twin.play_state) return "whether it plays";
    return null;
}

/// How many crowds are found by what draws them (`crowd.Handle`).
fn crowdsDrawn(session: *Session) usize {
    var count: usize = 0;
    for (session.world.entitiesWith(crowd.Handle)) |entity| {
        const handle = session.world.getComponent(entity, crowd.Handle) orelse continue;
        count += @intFromBool(session.crowds.instanceOf(entity) == handle.instance);
    }
    return count;
}

fn sameText(session: *Session, world: *const World, other: *const World) !bool {
    const text = try serialization.worldToJson(allocator, world, &session.registry);
    defer allocator.free(text);
    const other_text = try serialization.worldToJson(allocator, other, &session.registry);
    defer allocator.free(other_text);
    return std.mem.eql(u8, text, other_text);
}

fn memberOf(session: *const Session, entity: scene_set.Entity) ?scene_set.SceneMember {
    return if (session.world.getComponent(entity, scene_set.SceneMember)) |member| member.* else null;
}

/// Whether every planet and every volume has the same edits. When its chunks
/// are built is the clock's to say.
fn sameEdits(one: *Session, twin: *Session) bool {
    if (one.procgen.registry.count() != twin.procgen.registry.count()) return false;
    var instances = one.procgen.registry.iterator();
    while (instances.next()) |entry| {
        const other = twin.procgen.registry.get(entry.*.entity) orelse return false;
        const edits = entry.*.world.edits.slice();
        if (edits.len != other.world.edits.count()) return false;
        for (edits, other.world.edits.slice()) |edit, other_edit| if (!std.meta.eql(edit, other_edit)) return false;
    }
    return true;
}

/// A body more than a millimetre from where its twin is.
fn strayed(one: *Session, twin: *Session) ?[]const u8 {
    if (one.world.entityCount() != twin.world.entityCount()) return "how many entities there are";
    for (twin.world.entitiesWith(components.RigidBody)) |entity| {
        const expected = twin.world.getComponent(entity, components.Transform) orelse continue;
        const found = one.world.getComponent(entity, components.Transform) orelse return "an entity without its place";
        const gap = found.position - expected.position;
        if (@sqrt(gap[0] * gap[0] + gap[1] * gap[1] + gap[2] * gap[2]) > 0.001) return one.world.getName(entity) orelse "a body";
    }
    return null;
}

/// Give twins chunk after chunk and tell of each that left something behind.
const Trials = struct {
    twins: Twins,
    parted: usize = 0,

    fn run(self: *Trials, source: []const u8, why: []const u8, steps: usize, likeness: Likeness) !void {
        const what = try self.twins.left(source, why, steps, likeness);
        if (what) |words| {
            std.debug.print("not as it was: {s}, after\n{s}\n", .{ words, source });
            self.parted += 1;
            if (self.parted == 6) return error.TooManyToTell;
        }
        // Nearly alike is no start for the next one.
        if (what != null or likeness == .nearly) try self.twins.renew();
    }
};

test "each call alone in a chunk that fails leaves a playing game as its twin, in 3D and in 2D" {
    for ([_]stage.Kind{ .three_d, .two_d }) |kind| {
        var trials: Trials = .{ .twins = try .init(kind, 30) };
        defer trials.twins.deinit();
        for (stage.calls) |call| {
            const source = try std.mem.concat(allocator, u8, &.{ stage.head, call.source, "\n", stage.stop });
            defer allocator.free(source);
            try trials.run(source, "stop", 8, if (kind == .two_d and call.shapes) .nearly else .exactly);
        }
        try expectEqual(@as(usize, 0), trials.parted);
    }
}

/// Chunks whose calls lean on each other, or that end some other way.
const chunks = [_]struct { source: []const u8, why: []const u8 = "stop" }{
    // The new thing takes the id, and with it what is kept by entity: a body
    // that falls, a script half way through its count.
    .{ .source = "world.destroy(f('Ball2')) body('New', 2, 6, 1) error('stop')" },
    .{ .source = "world.destroy(f('Table')) body('New', 2, 6, 1) error('stop')" },
    .{ .source = "world.destroy(f('Hero')) body('New', 2, 6, 1) error('stop')" },
    .{ .source = "world.destroy(f('Ground')) body('New', 2, 6, 1) error('stop')" },
    .{ .source = "f('Ball'):remove('RigidBody') body('New', 2, 6, 1) error('stop')" },
    .{ .source = "world.destroy(f('Counter')) world.spawn('New'):add('Script', { path = 'scripts/pawn.lua' }) error('stop')" },
    .{ .source = "f('Counter'):remove('Script') f('Counter'):add('Script', { path = 'scripts/counter.lua' }) error('stop')" },
    .{ .source = "f('Counter'):set('Script', { path = 'scripts/none.lua' }) error('stop')" },
    // Broken after everything else in the physics world had been moved.
    .{ .source = "physics.set_velocity(f('Ball'), { x = 0, y = 30, z = 0 }) assert(physics.break_now(f('Vase'))) error('stop')" },
    .{ .source = "physics.teleport(f('Ball'), { x = 3, y = 1.2, z = 3 }) assert(physics.break_now(f('Vase'))) physics.set_velocity(f('Bob'), { x = 9, y = 9, z = 0 }) error('stop')" },
    .{ .source = "assert(physics.break_now(f('Vase'))) world.destroy(f('Vase')) world.destroy(f('Bob')) for i = 1, 9 do body('New' .. i, i, 6, 1) end error('stop')" },
    .{ .source = "world.destroy(f('Ball')) world.destroy(f('Ball2')) assert(physics.break_now(f('Vase'))) assert(physics.break_now(body('New', 3, 1.5, 3)) == nil) error('stop')" },
    .{ .source = "for _, each in ipairs(world.entities()) do if each:has('Transform') then each:set('Transform', { position = { x = 9, y = 9, z = 9 } }) end end error('stop')" },
    // Ends that are not an `error`.
    .{ .source = "local run = coroutine.wrap(function() world.spawn('A') math.random() coroutine.yield() error('stop') end) run() run()" },
    .{ .source = "world.spawn('A') math.random() while true do end", .why = "instructions" },
    .{ .source = "pcall(function() world.spawn('A') while true do end end) error('stop')", .why = "instructions" },
    .{ .source = "world.spawn('A') local all = {} while true do all[#all + 1] = string.rep('x', 100000) .. #all end", .why = "memory" },
    .{ .source = "world.spawn('A') math.random() return function() end", .why = "answered with" },
};

test "a chunk that hands an id on, breaks what it pushed or runs out of time leaves a playing game as its twin" {
    var trials: Trials = .{ .twins = try .init(.three_d, 24) };
    defer trials.twins.deinit();
    for (chunks) |chunk| {
        const source = try std.mem.concat(allocator, u8, &.{ stage.head, chunk.source });
        defer allocator.free(source);
        try trials.run(source, chunk.why, 30, .exactly);
    }
    try expectEqual(@as(usize, 0), trials.parted);
}

/// Forty chunks of calls mixed at random, one after another in one game, and
/// two seconds more: what no look at one moment shows.
fn mixes(seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    var trials: Trials = .{ .twins = try .init(.three_d, 20) };
    defer trials.twins.deinit();
    for (0..40) |_| {
        const source = try stage.mix(prng.random(), stage.stop);
        defer allocator.free(source);
        try trials.run(source, "stop", 8, .exactly);
    }
    try expectEqual(@as(usize, 0), trials.parted);
    for (0..120) |frame| {
        try trials.twins.step();
        if (trials.twins.one.stateDigest() == trials.twins.twin.stateDigest()) continue;
        std.debug.print("the two parted {d} step(s) after the last chunk\n", .{frame + 1});
        return error.TestUnexpectedResult;
    }
}

test "calls mixed at random in a chunk that fails leave a playing game as its twin, first forty" {
    try mixes(1);
}

test "calls mixed at random in a chunk that fails leave a playing game as its twin, second forty" {
    try mixes(2);
}

test "calls mixed at random in a chunk that fails leave a playing game as its twin, third forty" {
    try mixes(3);
}

test "calls mixed at random in a chunk that fails leave a playing game as its twin, fourth forty" {
    try mixes(4);
}

test "a chunk that fails right after one that ended well, with no step between, leaves what that one did" {
    var prng = std.Random.DefaultPrng.init(5);
    var trials: Trials = .{ .twins = try .init(.three_d, 20) };
    defer trials.twins.deinit();
    for (0..24) |round| {
        // After a few that end well there is little left of the game.
        if (round % 4 == 3) try trials.twins.renew();
        const lasting = try stage.mix(prng.random(), "");
        defer allocator.free(lasting);
        try trials.twins.both(lasting);
        const source = try stage.mix(prng.random(), stage.stop);
        defer allocator.free(source);
        try trials.run(source, "stop", 8, .exactly);
    }
    try expectEqual(@as(usize, 0), trials.parted);
}

test "crowds that went, grew, moved or came in the chunk before a failed one are as they were, in a game that a menu pauses too" {
    for ([_]bool{ false, true }) |is_paused| {
        var twins: Twins = try .init(.three_d, 5);
        defer twins.deinit();
        try twins.both(stage.head ++ "for index, name in ipairs({ 'Gone', 'Bare', 'Grown', 'Moved', 'Herd' }) do herd(name, index * 12) end");
        for (0..10) |_| try twins.step();
        if (is_paused) try twins.both("assert(zigame.ui.show('menu'))");
        try twins.both(stage.head ++
            \\herd('New', 72)
            \\world.destroy(f('Gone'))
            \\assert(f('Bare'):remove('Crowd'))
            \\f('Grown'):set('Crowd', { capacity = 90 })
            \\f('Moved'):set('Transform', { position = { x = 48, y = 0, z = -23 } })
            \\assert(zigame.crowd.set_target(f('Herd'), { x = 58, y = 0, z = -18 }))
        );
        // By crowds that a step has yet to drop or to make anew, by one it has
        // yet to make, and by one that is made only here.
        for ([_][]const u8{
            "zigame.crowd.clear(f('Herd')) error('stop')",
            "assert(zigame.crowd.spawn(f('Herd'), 5) == 5) assert(zigame.crowd.set_target(f('Herd'), nil)) error('stop')",
            "for _, name in ipairs({ 'Bare', 'Grown', 'Moved', 'New' }) do zigame.crowd.spawn(f(name), 5) end error('stop')",
            "assert(f('Horde'):remove('Crowd')) assert(zigame.crowd.spawn(herd('Other', 84), 2) == 2) error('stop')",
        }) |chunk| {
            const source = try std.mem.concat(allocator, u8, &.{ stage.head, chunk });
            defer allocator.free(source);
            const what = try twins.left(source, "stop", if (is_paused) 2 else 0, .exactly) orelse continue;
            std.debug.print("not as it was{s}: {s}, after\n{s}\n", .{ if (is_paused) " (paused)" else "", what, chunk });
            return error.TestUnexpectedResult;
        }
        if (is_paused) try twins.both("zigame.ui.hide('menu')");
        for (0..30) |frame| {
            try twins.step();
            const what = try difference(twins.one, twins.twin, .exactly) orelse continue;
            std.debug.print("not as it was{s}, {d} step(s) on: {s}\n", .{ if (is_paused) " (paused)" else "", frame + 1, what });
            return error.TestUnexpectedResult;
        }
        try expectEqual(@as(usize, 5), crowdsDrawn(twins.one));
    }
}

test "ground a failed chunk dug or filled is as it was under what lies on it, and a hole dug before it stays" {
    var trials: Trials = .{ .twins = try .init(.three_d, 150) };
    defer trials.twins.deinit();
    for ([_][]const u8{
        "dig(at.x, at.z, 3)",
        "fill(at.x, at.z, 4)",
        "dig(at.x, at.z, 3) zigame.planet.smooth(at.x, at.y, at.z, 5) zigame.planet.fill_box(at.x, at.y + 2, at.z, 2, 2, 2)",
        "for _ = 1, 8 do dig(at.x, at.z, 3) fill(at.x, at.z, 3) end",
        "world.destroy(f('Hill'))",
        "world.destroy(f('Hill')) assert(zigame.planet.density(at.x, at.y, at.z) == nil)",
        // With other hills it is made anew, and has none of what play dug.
        "f('Hill'):set('TerrainVolume', { max_height = 6 }) dig(at.x, at.z, 3) f('Hill'):set('TerrainVolume', { max_height = 2 }) dig(at.x, at.z, 3)",
        "local mound = world.spawn('Mound') mound:add('Transform', { position = { x = -200, y = 0, z = 0 } }) mound:add('TerrainVolume', { resolution = 8 }) dig(-200, 0, 3)",
    }) |chunk| {
        // Dug by a chunk that ended well, deep down, in the game and its twin.
        for ([_]*Session{ trials.twins.one, trials.twins.twin }) |session| {
            const dug = try stage.answer(session, "if zigame.planet.density(30, -6, 0) < 0 then zigame.planet.dig(30, -6, 0, 1) end return zigame.planet.density(30, -6, 0) > 0");
            defer allocator.free(dug);
            try expectEqualStrings("true", dug);
        }
        const source = try std.mem.concat(allocator, u8, &.{ stage.head, "local at = f('Roller'):get('Transform').position\n", chunk, "\n", stage.stop });
        defer allocator.free(source);
        try trials.run(source, "stop", 60, .exactly);
    }
    try expectEqual(@as(usize, 0), trials.parted);
}

test "a failed chunk with more digs and pieces than there are places for bodies leaves the ground and the vase whole, and says what is not as it was" {
    var twins: Twins = try .init(.three_d, 10);
    defer twins.deinit();
    for ([_]*Session{ twins.one, twins.twin }) |session| session.flushProcgen(null);
    // Far away, ground takes every place but three.
    const bodies = twins.one.physics.?;
    const system = bodies.backend.three_d.system;
    const slab = [_][3]f32{ .{ -1, 0, -1 }, .{ 1, 0, 1 }, .{ 1, 0, -1 } };
    var laid: u64 = 0;
    while (system.getNumBodies() + 3 < system.getMaxBodies()) : (laid += 1) {
        try bodies.setStaticMesh(laid, 0, &slab, &.{ 0, 1, 2 }, .{ 9000, 0, 10 * @as(f32, @floatFromInt(laid)) }, .{ 0, 0, 0, 1 });
    }

    // Each heap is solid as soon as it is there.
    const source = stage.head ++
        \\local below = { ignore = f('Ground') }
        \\local function top(x) return physics.raycast({ x = x, y = 20, z = 1 }, { x = 0, y = -1, z = 0 }, 40, below).point.y end
        \\for x = 14, 34, 4 do
        \\  local was = top(x)
        \\  fill(x, 1, 2)
        \\  assert(top(x) > was + 1, 'no ground at ' .. x)
        \\end
        \\assert(physics.break_now(f('Vase')))
        \\
    ++ stage.stop;
    {
        var ran = try twins.one.agentOps().runLua(allocator, .{ .source = source });
        defer ran.deinit();
        try expect(std.mem.indexOf(u8, ran.err, "stop") != null);
        try expect(ran.taken_back != null);
        try expectEqual(@as(usize, 1), ran.not_taken_back.len);
        try expectEqualStrings("the bodies' speeds", ran.not_taken_back[0]);
    }
    for ([_]*Session{ twins.one, twins.twin }) |session| {
        try session.ops().step(2);
        session.flushProcgen(null);
    }
    const flat = [_]scene_set.Entity{twins.one.findEntityByName("Ground").?};
    const below: physics.QueryFilter = .{ .ignore = &flat };
    for (0..6) |row| for (0..6) |column| {
        const from: [4]f32 = .{ 12 + 4 * @as(f32, @floatFromInt(column)), 20, -9 + 4 * @as(f32, @floatFromInt(row)), 0 };
        const expected = twins.twin.physics.?.raycastFiltered(from, .{ 0, -1, 0, 0 }, 40, below) orelse return error.TestUnexpectedResult;
        const found = bodies.raycastFiltered(from, .{ 0, -1, 0, 0 }, 40, below) orelse return error.TestUnexpectedResult;
        try std.testing.expectApproxEqAbs(expected.point[1], found.point[1], 0.001);
    };
    try expect(bodies.hasBody(twins.one.findEntityByName("Vase").?));
    try expectEqual(twins.twin.physics.?.bodyCount(), bodies.bodyCount());
}

test "a dig in ground nothing had looked at yet is taken back as well" {
    var game = try stage.Game.init(.three_d);
    defer game.deinit();
    const one = try game.open();
    defer one.deinit();
    const twin = try game.open();
    defer twin.deinit();
    try stage.fails(one, "zigame.planet.dig(24, -6, 0, 1) assert(zigame.planet.density(24, -6, 0) > 0) error('stop')", "stop");
    const asks = "return zigame.planet.density(24, -6, 0)";
    const found = try stage.answer(one, asks);
    defer allocator.free(found);
    const expected = try stage.answer(twin, asks);
    defer allocator.free(expected);
    try expect(expected[0] == '-');
    try expectEqualStrings(expected, found);
}

test "a song goes on through a chunk that failed, though its entity had gone and its id had passed on" {
    var game = try stage.Game.init(.three_d);
    defer game.deinit();
    const track = try std.fs.path.join(allocator, &.{ game.root, "assets", "song.wav" });
    defer allocator.free(track);
    try wav.writeBlip(allocator, track, .{ .sample_rate = 48_000, .channels = 1 }, 5, 220);
    const session = try game.open();
    defer session.deinit();
    _ = try session.ops().spawn(.{ .name = "Band", .components_json = "{\"Transform\":{},\"Music\":{\"track\":\"assets/song.wav\",\"fade_in\":0}}" });
    try session.ops().setPlayState(.playing);
    try session.ops().step(30);
    const playing = playerOf(session) orelse return error.TestUnexpectedResult;
    try stage.fails(session, "zigame.world.destroy(zigame.world.find('Band')) zigame.world.spawn('New') error('stop')", "stop");
    try session.ops().step(1);
    try expectEqual(playing, playerOf(session) orelse return error.TestUnexpectedResult);
}

/// The one sound the one `Music` of the game plays.
fn playerOf(session: *Session) ?*anyopaque {
    var players = session.audio.?.music.valueIterator();
    const record = players.next() orelse return null;
    return if (record.active) |active| active.sound else null;
}

test "what a failed chunk made persistent still goes with the scene it came in" {
    var game = try stage.Game.init(.three_d);
    defer game.deinit();
    const session = try game.open();
    defer session.deinit();
    try session.ops().loadSceneWith(.{ .path = "scenes/more.json", .mode = .additive });
    try session.ops().setPlayState(.playing);
    try session.ops().step(5);
    try stage.fails(session, "assert(zigame.scene.set_persistent(zigame.world.find('More'), true)) error('stop')", "stop");
    try expect(session.findEntityByName("More") != null);
    allocator.free(try stage.answer(session, "return zigame.scene.unload('scenes/more.json')"));
    try session.ops().step(1);
    try expectEqual(null, session.findEntityByName("More"));
}
