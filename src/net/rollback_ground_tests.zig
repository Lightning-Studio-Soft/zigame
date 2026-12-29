//! **A rollback match in which both players dig** (docs/NETWORKING.md →
//! "Rollback"): on ground that stands only under what moves, and on a height
//! map with rocks and trees and a piece that can be dug. What a wrong guess
//! dug is there again, what slept on it sleeps, the ground that sleeping
//! things have given up for others is given up on every machine, and the
//! rocks are back. On a bad wire both machines end where one that never
//! guessed ends, to the bit, though each looks somewhere else and asks other
//! questions.
const std = @import("std");
const sim_harness = @import("sim_harness.zig");
const input_frame = @import("input_frame.zig");
const state_snapshot = @import("state_snapshot.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const ops_mod = @import("../ops/ops.zig");
const procgen_ops = @import("../ops/procgen_ops.zig");
const solid_growth_ops = @import("../ops/solid_growth_ops.zig");
const voxel_ground_ops = @import("../ops/voxel_ground_ops.zig");
const Driver = @import("driver.zig").Driver;

const Entity = @import("../ops/api.zig").Entity;
const InputFrame = input_frame.InputFrame;
const Session = ops_mod.Session;
const Project = ops_mod.Project;
const StateSnapshot = state_snapshot.StateSnapshot;
const Transform = components.Transform;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Runs, jumps, and digs a step ahead, from where a ball flies on. How often,
/// and how high the ground is where nobody stands, is in the scene.
const player_script =
    \\function on_start(self)
    \\  self.state.slot = self:get("PlayerSlot").slot
    \\  self.state.dug, self.state.way = 0, self.state.slot == 1 and 1 or -1
    \\end
    \\function on_update(self, dt)
    \\  local input = zigame.input.player(self.state.slot)
    \\  local run = input.axis("Horizontal")
    \\  if input.action("right") then run = run + 1 end
    \\  if input.action("left") then run = run - 1 end
    \\  if run ~= 0 then self.state.way = run > 0 and 1 or -1 end
    \\  local way, place = self.state.way, self:get("Transform").position
    \\  zigame.physics.move(self.id, { x = run * 5, y = 0, z = 0 })
    \\  if input.pressed("jump") and zigame.physics.is_grounded(self.id) then zigame.physics.jump(self.id, 6) end
    \\  if input.pressed("fire") then
    \\    self.state.dug = self.state.dug + 1
    \\    zigame.planet.dig(place.x + way * 1.6, place.y - 0.9, place.z, 1.2)
    \\    local ball = zigame.world.spawn("Ball " .. self.state.slot .. "-" .. self.state.dug)
    \\    ball:add("Transform", { position = { x = place.x + way, y = place.y + 1.4, z = place.z } })
    \\    ball:add("RigidBody", { mass = 3, restitution = 0.4 })
    \\    ball:add("Collider", { shape = "sphere", radius = 0.3 })
    \\    ball:add("Script", { path = "scripts/ball.lua" })
    \\    ball:add("Lifetime", { seconds = 3 })
    \\  end
    \\  local below = zigame.physics.raycast({ x = place.x + way * 7, y = place.y + 9, z = place.z + 4 }, { x = 0, y = -1, z = 0 }, 40)
    \\  local score = zigame.world.find("Score " .. self.state.slot)
    \\  score:set("Transform", { position = { x = self.state.dug, y = below and below.point.y or -99, z = 90 } })
    \\end
;
const ball_script =
    \\function on_update(self, dt)
    \\  if self.state.flies then return end
    \\  local way = self:get("Transform").position.x < 0 and 1 or -1
    \\  self.state.flies = zigame.physics.set_velocity(self.id, { x = way * 7, y = 3, z = 2 })
    \\end
;
/// Hills of eighty metres down to five.
const rolling_graph =
    \\{"surface": "hills", "nodes": [{"name": "hills", "kind": "fbm", "frequency": 0.012, "octaves": 5}]}
;

const next_level =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Elsewhere", "parent": null, "components": { "Transform": {}, "TerrainVolume": { "size": [8, 8, 8], "resolution": 8, "detail": 0, "max_height": 1 } } } ] }
;

pub const Land = enum {
    /// Its finest chunks are a metre wide.
    hills,
    /// Ten metres up, level, and overgrown; what is dug is a piece set into it.
    wood,

    fn componentsJson(self: Land) []const u8 {
        return switch (self) {
            .hills =>
            \\{"Transform":{"position":[0,0,0]},"TerrainVolume":{"size":[64,32,64],"seed":5,"max_height":4,"resolution":8,"detail":6,"seamless":false,"graph":"assets/rolling.gen.json"}}
            ,
            .wood =>
            \\{"Transform":{"position":[0,10,0]},"TerrainVolume":{"size":[40,20,40],"resolution":8,"detail":4,"cuts_terrain":true}}
            ,
        };
    }

    /// Less than what lies there takes when all of it moves, and than it lies on.
    fn mostStanding(self: Land) usize {
        return if (self == .hills) 110 else 2048;
    }
};

/// Crates in rows of so many, five metres apart.
const row = 6;

fn placeOf(index: usize) [2]f32 {
    return .{ (@as(f32, @floatFromInt(index % row)) - 2.5) * 5, (@as(f32, @floatFromInt(index / row)) - 2) * 5 };
}

/// How high the ground is there, as the world was made.
pub fn heightOf(session: *Session, land: Land, x: f32, z: f32) f32 {
    if (land == .wood) return 10;
    return session.procgen.registry.get(session.findEntityByName("Ground").?).?.world.surfacePoint(.{ x, 0, z })[1];
}

pub const Playground = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    land: Land,

    pub fn init(land: Land) !Playground {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "dig" });
        errdefer allocator.free(root);
        {
            var project = try Project.createWithOptions(allocator, root, "empty", "dig", .{ .git = false });
            project.deinit();
        }
        try tmp.dir.createDirPath(std.testing.io, "dig/scripts");
        try tmp.dir.createDirPath(std.testing.io, "dig/assets");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dig/scripts/player.lua", .data = player_script });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dig/scripts/ball.lua", .data = ball_script });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dig/assets/rolling.gen.json", .data = rolling_graph });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dig/scenes/next.json", .data = next_level });
        // A quarter of the forty metres a sample may stand for.
        const level = try allocator.alloc(u8, 129 * 129 * 2);
        defer allocator.free(level);
        for (0..129 * 129) |index| std.mem.writeInt(u16, level[index * 2 ..][0..2], 16384, .little);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dig/assets/level.r16", .data = level });

        const session = try Session.open(allocator, std.testing.io, root);
        defer session.deinit();
        try session.loadDefaultScene();
        const world = &session.world;
        while (true) {
            var entities = world.entityIterator();
            world.destroyEntity(entities.next() orelse break);
        }
        const ops = session.ops();
        if (land == .wood) _ = try ops.spawn(.{ .name = "Wood", .components_json =
            \\{"Transform":{"position":[0,0,0]},"Terrain":{"size":128,"height":40,"heightmap":"level.r16"},"TerrainScatter":{"rules":[
            \\{"mesh":"cube","density":0.05,"spacing":3.6,"scale":[0.9,0.7,0.9],"scale_jitter":0.2,"solid":"whole"},
            \\{"mesh":"cylinder","density":0.03,"spacing":5,"scale":[1,5,1],"solid":"trunk","trunk_width":0.5}]}}
        });
        _ = try ops.spawn(.{ .name = "Ground", .components_json = land.componentsJson() });
        procgen_ops.sync(session);
        var name: [16]u8 = undefined;
        var text: [320]u8 = undefined;
        for (1..3) |slot| {
            const x: f32 = if (slot == 1) -5 else 5;
            _ = try ops.spawn(.{ .name = try std.fmt.bufPrint(&name, "Player {d}", .{slot}), .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},{d},0]}},\"CharacterBody\":{{}},\"PlayerSlot\":{{\"slot\":{d}}},\"Script\":{{\"path\":\"scripts/player.lua\"}}}}", .{ x, heightOf(session, land, x, 0) + 1.1, slot }) });
            _ = try ops.spawn(.{ .name = try std.fmt.bufPrint(&name, "Score {d}", .{slot}), .components_json = "{\"Transform\":{\"position\":[0,0,90]}}" });
        }
        for (0..row * row) |index| {
            const x, const z = placeOf(index);
            _ = try ops.spawn(.{ .name = "Crate", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"RigidBody\":{{\"friction\":1}},\"Collider\":{{\"shape\":\"box\",\"size\":[0.5,0.5,0.5]}}}}", .{ x, heightOf(session, land, x, z) + 0.7, z }) });
        }
        try ops.saveScene(session.project.defaultScenePath());
        return .{ .tmp = tmp, .root = root, .land = land };
    }

    pub fn deinit(self: *Playground) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The game, about to run its first tick.
    pub fn play(self: *Playground) !*Session {
        const session = try Session.open(allocator, std.testing.io, self.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.procgen.ground.most_standing = self.land.mostStanding();
        try session.ops().setPlayState(.playing);
        return session;
    }
};

pub fn buttonsOf(session: *Session, seed: u64, slot: u8, tick: u64) InputFrame {
    var frame: InputFrame = .{};
    for ([_][]const u8{ "left", "right", "jump", "fire" }, [_]u64{ 23, 17, 31, 19 }, 0..) |name, lasts, index| {
        var generator = std.Random.DefaultPrng.init(seed ^ (@as(u64, slot) << 32) ^ (index << 40) ^ (tick / lasts));
        const wanted = generator.random().float(f32) < 0.45;
        const button = InputFrame.buttonIndex(&session.input_map, name) orelse continue;
        // Held for its whole stretch, let go at the end of it.
        if (wanted and tick % lasts < lasts - 2) frame.buttons |= @as(u64, 1) << button;
    }
    return frame;
}

/// What stands, and what nobody asked for yet, as this machine has it.
const Stood = struct {
    ground: voxel_ground_ops.Marks,
    grown: solid_growth_ops.Marks,

    fn of(session: *Session) !Stood {
        var ground = try voxel_ground_ops.Marks.of(session);
        errdefer ground.deinit(allocator);
        return .{ .ground = ground, .grown = try solid_growth_ops.Marks.of(session) };
    }

    fn deinit(self: *Stood) void {
        self.ground.deinit(allocator);
        self.grown.deinit(allocator);
    }

    fn expectSame(self: *const Stood, other: *const Stood) !void {
        try expectEqual(self.ground.steps, other.ground.steps);
        try std.testing.expectEqualDeep(self.ground.standing.items, other.ground.standing.items);
        try std.testing.expectEqualDeep(self.ground.untold.items, other.ground.untold.items);
        try std.testing.expectEqualDeep(self.grown.standing.items, other.grown.standing.items);
    }

    /// Crates with no ground anywhere near them.
    fn bare(self: *const Stood, session: *Session) usize {
        const land = session.world.getComponent(session.findEntityByName("Ground").?, Transform).?.position;
        var count: usize = 0;
        for (session.world.entitiesWith(components.RigidBody)) |entity| {
            if (!std.mem.startsWith(u8, session.world.getName(entity) orelse "", "Crate")) continue;
            const place: [4]f32 = session.world.getComponent(entity, Transform).?.position - land;
            for (self.ground.standing.items) |chunk| {
                const near = for (0..3) |axis| {
                    if (place[axis] + 0.8 < chunk.stood_in.min[axis] or place[axis] - 0.8 > chunk.stood_in.max[axis]) break false;
                } else true;
                if (near) break;
            } else count += 1;
        }
        return count;
    }
};

/// What a match was, on either machine.
const Plan = struct {
    seed: u64,
    ticks: u64,
    land: Land,
    /// Digs that were taken back, all in all.
    undone: [2]u64 = @splat(0),
    digs: [2]usize = @splat(0),
    edits: [2]u64 = @splat(0),
    /// The most that stood, and at the end the crates that lie on none of it.
    standing: usize = 0,
    grown: usize = 0,
    bare: usize = 0,
    ends: [2]?Stood = @splat(null),
    failed: ?anyerror = null,

    fn deinit(self: *Plan) void {
        for (&self.ends) |*end| if (end.*) |*stood| stood.deinit();
    }

    fn drive(ctx: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        const self: *Plan = @ptrCast(@alignCast(ctx));
        session.procgen.ground.most_standing = self.land.mostStanding();
        // Each looks at another end of the land, and one asks where the other does not.
        const way: f32 = if (slot == 1) -1 else 1;
        session.procgen.focus = .{ way * 18, 14, @floatFromInt(tick % 40) };
        if (slot == 2 and tick % 7 == 0) _ = session.physics.?.raycast(math.vec3(@floatFromInt(tick % 13), 30, -9), math.vec3(0, -1, 0), 60);
        return buttonsOf(session, self.seed, slot, tick);
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Plan = @ptrCast(@alignCast(ctx));
        self.look(slot - 1, tick, session) catch |err| {
            self.failed = err;
        };
    }

    fn look(self: *Plan, index: usize, tick: u64, session: *Session) !void {
        self.standing = @max(self.standing, session.procgen.ground.standing);
        self.grown = @max(self.grown, session.procgen.growth.standing);
        if (tick < self.ticks) return;
        const world = &session.procgen.registry.get(session.findEntityByName("Ground").?).?.world;
        self.digs[index] = world.edits.count();
        self.edits[index] = world.edits.digest();
        // One that is taken back was a change twice.
        self.undone[index] = (world.changes.count - world.edits.count()) / 2;
        if (self.ends[index]) |*stood| stood.deinit();
        self.ends[index] = null;
        self.ends[index] = try Stood.of(session);
        self.bare = self.ends[index].?.bare(session);
    }
};

test "a rollback match in which both dig ends, on a bad wire, where one that never guessed ends, on hills and in a wood" {
    for (std.enums.values(Land)) |land| {
        var playground = try Playground.init(land);
        defer playground.deinit();
        var ends: [2]u64 = undefined;
        for (&ends, [_]bool{ false, true }) |*end, bad| {
            const ticks = 400;
            var plan = Plan{ .seed = 21, .ticks = ticks, .land = land };
            defer plan.deinit();
            var report = try sim_harness.run(allocator, std.testing.io, playground.root, .{
                .model = .rollback,
                .ticks = ticks,
                .digest_interval = 30,
                .input_delay = 2,
                .conditions = if (bad) .{ .latency_ms = 60, .jitter_ms = 20, .loss_percent = 5 } else .{},
                .seed = 5,
                .drive = .{ .ctx = &plan, .call = Plan.drive },
                .watch = .{ .ctx = &plan, .call = Plan.watch },
            });
            defer report.deinit(allocator);
            if (report.refusal) |why| std.debug.print("refused: {s}\n", .{why});
            try expect(report.refusal == null);
            if (plan.failed) |err| return err;
            const one = report.peers[0];
            const two = report.peers[1];
            std.debug.print("\nrollback on dug ground, {s}, {s} wire: {d} digs, {d} + {d} taken back, {d} chunks and {d} squares of growth at most, {d} crates on no ground, {d} + {d} rollbacks, {d} + {d} ticks run again, {d} KB a save, {d} us to save on average, {d} us at most to restore\n", .{
                @tagName(land),            if (bad) "bad" else "perfect",          plan.digs[0],
                plan.undone[0],            plan.undone[1],                         plan.standing,
                plan.grown,                plan.bare,                              one.rollbacks,
                two.rollbacks,             one.resimulated,                        two.resimulated,
                one.snapshot_bytes / 1024, one.save_us_total / @max(one.saves, 1), one.restore_us_max,
            });
            if (report.desync) |parted| std.debug.print("the two machines are apart from tick {d}: {x:0>16} and {x:0>16}\n", .{ parted.tick, parted.mine, parted.theirs });
            try expect(report.desync == null and report.in_sync);
            try expectEqual(one.final_digest, two.final_digest);
            try expectEqual(plan.edits[0], plan.edits[1]);
            try plan.ends[0].?.expectSame(&plan.ends[1].?);
            try expect(plan.digs[0] > 8);
            if (bad) try expect(one.rollbacks > 30 and plan.undone[0] + plan.undone[1] > 3);
            switch (land) {
                .hills => {
                    try expectEqual(land.mostStanding(), plan.standing);
                    try expect(plan.bare > 0);
                },
                .wood => try expect(plan.grown > 0 and plan.standing > 0),
            }
            end.* = one.final_digest;
        }
        try expectEqual(ends[0], ends[1]);
    }
}

/// One tick of the game with these buttons down, and the same between them for both.
pub fn turn(session: *Session, seed: u64, tick: u64) !void {
    session.setNetworkInputs(&.{ buttonsOf(session, seed, 1, tick), buttonsOf(session, seed, 2, tick) });
    try session.ops().step(1);
}

test "a guess that dug, filled and struck things down is as if it never was, tick by tick, on hills and in a wood" {
    for (std.enums.values(Land)) |land| {
        var playground = try Playground.init(land);
        defer playground.deinit();
        const one = try playground.play();
        defer one.deinit();
        const twin = try playground.play();
        defer twin.deinit();
        const ground = one.findEntityByName("Ground").?;
        var generator = std.Random.DefaultPrng.init(4);
        const random = generator.random();
        var undone: usize = 0;
        for (0..240) |tick| {
            errdefer std.debug.print("{s}, tick {d}, after {d} guesses\n", .{ @tagName(land), tick, undone });
            // Both are saved, as in every tick of a match.
            const saves = [_]*StateSnapshot{ try StateSnapshot.capture(allocator, one), try StateSnapshot.capture(allocator, twin) };
            defer for (saves, [_]*Session{ one, twin }) |save, session| save.destroy(session);
            if (tick % 6 == 5) {
                undone += 1;
                for (0..random.intRangeAtMost(usize, 1, 7)) |later| {
                    // Under a crate that may sleep, or on it.
                    const x, const z = placeOf(random.uintLessThan(usize, row * row));
                    const at = [3]f32{ x + 0.3, heightOf(one, land, x, z), z };
                    _ = try procgen_ops.edit(one, .{ .entity = ground, .op = if (later % 3 == 2) .fill else .dig, .space = .world, .center = at, .radius = 1 + random.float(f32) });
                    for (one.world.entitiesWith(components.RigidBody)) |entity| {
                        if (random.uintLessThan(u32, 12) == 0) _ = one.physics.?.setVelocity(entity, math.vec3(2, -6, 1));
                    }
                    try turn(one, 1000 + tick, tick + later);
                }
                try saves[0].restore(one);
            }
            {
                var stood = [_]Stood{ try .of(one), try .of(twin) };
                defer for (&stood) |*each| each.deinit();
                try stood[0].expectSame(&stood[1]);
            }
            for ([_]*Session{ one, twin }) |session| try turn(session, 9, tick);
            try expectEqual(twin.stateDigest(), one.stateDigest());
        }
        try expect(undone == 40);
        const world = &twin.procgen.registry.get(ground).?.world;
        try expect(world.edits.count() > 3);
        try expectEqual(world.edits.digest(), one.procgen.registry.get(ground).?.world.edits.digest());
    }
}

/// Two machines with one game, saved in every tick as in a match. What a wrong guess does
/// is done on the first of them alone.
pub const Two = struct {
    playground: Playground,
    machines: [2]*Session,
    ground: Entity,
    tick: usize = 0,

    pub fn init(land: Land) !Two {
        var playground = try Playground.init(land);
        errdefer playground.deinit();
        const one = try playground.play();
        errdefer one.deinit();
        const other = try playground.play();
        return .{ .playground = playground, .machines = .{ one, other }, .ground = one.findEntityByName("Ground").? };
    }

    pub fn deinit(self: *Two) void {
        for (self.machines) |session| session.deinit();
        self.playground.deinit();
    }

    /// Both play on, and stay together.
    pub fn play(self: *Two, ticks: usize) !void {
        for (0..ticks) |_| {
            for (self.machines) |session| {
                const save = try StateSnapshot.capture(allocator, session);
                save.destroy(session);
                try turn(session, 9, self.tick);
            }
            self.tick += 1;
            errdefer std.debug.print("apart after tick {d}\n", .{self.tick});
            try expectEqual(self.machines[1].stateDigest(), self.machines[0].stateDigest());
            try self.expectSameDigs();
        }
    }

    pub fn dig(self: *Two, places: []const usize) !void {
        for (self.machines) |session| for (places) |index| {
            const x, const z = placeOf(index);
            _ = try procgen_ops.edit(session, .{ .entity = self.ground, .op = .dig, .space = .world, .center = .{ x + 0.3, heightOf(session, self.playground.land, x, z), z }, .radius = 1.6 });
        };
    }

    fn expectSameDigs(self: *const Two) !void {
        const one, const other = .{ &self.machines[0].procgen.registry, &self.machines[1].procgen.registry };
        try expectEqual(other.count(), one.count());
        var instances = other.iterator();
        while (instances.next()) |entry| {
            const theirs = &entry.*.world.edits;
            const ours = &(one.get(entry.*.entity) orelse return error.TheGroundIsGone).world.edits;
            errdefer std.debug.print("entity {d}: {d} digs, and {d} on the other machine\n", .{ entry.*.entity, ours.count(), theirs.count() });
            try expectEqual(theirs.digest(), ours.digest());
        }
    }
};

test "a guess that takes ground away, makes it anew or loads something leaves what was dug before it" {
    var two = try Two.init(.hills);
    defer two.deinit();
    const one = two.machines[0];
    try two.play(6);
    try two.dig(&.{ 7, 9 });
    try one.ops().saveGame(.{ .slot = "early" });
    try two.dig(&.{ 14, 21 });
    try two.play(10);
    for (std.enums.values(enum { destroyed, another_seed, taken_off, another_level, this_level_again, a_saved_game })) |guess| {
        errdefer std.debug.print("the guess: {t}\n", .{guess});
        const save = try StateSnapshot.capture(allocator, one);
        defer save.destroy(one);
        switch (guess) {
            .destroyed => one.world.destroyEntity(two.ground),
            .another_seed => one.world.getComponentMut(two.ground, components.TerrainVolume).?.seed = 77,
            .taken_off => one.world.removeComponent(two.ground, components.TerrainVolume),
            .another_level => try one.ops().loadScene("scenes/next.json"),
            .this_level_again => try one.loadDefaultScene(),
            .a_saved_game => try one.ops().loadGame("early"),
        }
        // As the program does that a game runs in.
        if (one.play_state == .stopped) one.resumeGameAfterLoad();
        for (0..3) |later| try turn(one, 1000, two.tick + later);
        try save.restore(one);
        try two.play(8);
        try expect(one.procgen.registry.get(two.ground).?.world.edits.count() >= 4);
    }
}

/// Eight metres of flat land.
fn addLand(session: *Session, x: f32) !Entity {
    const land = try session.world.createEntity();
    try session.world.setComponent(land, Transform, .{ .position = math.vec3(x, 0, 0) });
    try session.world.setComponent(land, components.TerrainVolume, .{ .size = .{ 8, 8, 8, 0 }, .resolution = 8, .detail = 0, .max_height = 1 });
    return land;
}

test "a guess leaves no dig in any of twenty pieces of land, nor in one that came right before it" {
    var two = try Two.init(.hills);
    defer two.deinit();
    const one = two.machines[0];
    var lands: [21]Entity = undefined;
    for (two.machines) |session| for (lands[0..20], 0..) |*land, index| {
        land.* = try addLand(session, 300 + 20 * @as(f32, @floatFromInt(index)));
    };
    try two.play(2);
    // Nobody has looked for this one when the save is made.
    for (two.machines) |session| lands[20] = try addLand(session, 700);
    const save = try StateSnapshot.capture(allocator, one);
    defer save.destroy(one);
    for (lands, 0..) |land, index| _ = try procgen_ops.edit(one, .{ .entity = land, .op = .dig, .space = .world, .center = .{ 300 + 20 * @as(f32, @floatFromInt(index)), 0, 0 }, .radius = 2 });
    for (0..2) |later| try turn(one, 1000, two.tick + later);
    try save.restore(one);
    for (lands) |land| {
        errdefer std.debug.print("entity {d} of {any}\n", .{ land, lands });
        try expectEqual(@as(usize, 0), one.procgen.registry.get(land).?.world.edits.count());
    }
    try two.play(3);
}

test "where two pieces of land meet a dig is in the same one on both machines, whatever a guess had made" {
    var two = try Two.init(.hills);
    defer two.deinit();
    const one = two.machines[0];
    const pairs = 8;
    for (two.machines) |session| for (0..pairs) |index| for ([_]f32{ -1, 1 }) |aside| {
        _ = try addLand(session, 300 + 20 * @as(f32, @floatFromInt(index)) + aside);
    };
    try two.play(2);
    const save = try StateSnapshot.capture(allocator, one);
    defer save.destroy(one);
    for (0..60) |index| _ = try addLand(one, 900 + 10 * @as(f32, @floatFromInt(index)));
    try turn(one, 1000, two.tick);
    try save.restore(one);
    for (two.machines) |session| for (0..pairs) |index| {
        try expect(procgen_ops.scriptEdit(session, .dig, .{ 300 + 20 * @as(f32, @floatFromInt(index)), 0, 0 }, 2) != null);
    };
    try two.play(1);
}

test "one that draws between the ticks and keeps no shape it can spare goes back as well" {
    for (std.enums.values(Land)) |land| {
        var two = try Two.init(land);
        defer two.deinit();
        const one = two.machines[0];
        one.procgen.ground.most_kept = 0;
        for (two.machines) |session| session.world.getComponentMut(two.ground, components.TerrainVolume).?.seamless = true;
        try two.play(4);
        var generator = std.Random.DefaultPrng.init(8);
        const random = generator.random();
        for (0..8) |round| {
            errdefer std.debug.print("{t}, round {d}\n", .{ land, round });
            const save = try StateSnapshot.capture(allocator, one);
            defer save.destroy(one);
            for (0..random.intRangeAtMost(usize, 1, 7)) |later| {
                const x, const z = placeOf(random.uintLessThan(usize, row * row));
                _ = try procgen_ops.edit(one, .{ .entity = two.ground, .op = if (later % 3 == 2) .fill else .dig, .space = .world, .center = .{ x + 0.3, heightOf(one, land, x, z), z }, .radius = 1 + random.float(f32) });
                try turn(one, 1000 + round, two.tick + later);
                one.procgen.focus = .{ random.float(f32) * 40 - 20, 14, random.float(f32) * 40 - 20 };
                procgen_ops.update(one);
            }
            // Taken back twice: the second time from a save made right after the first.
            try save.restore(one);
            const again = try StateSnapshot.capture(allocator, one);
            defer again.destroy(one);
            try turn(one, 5, two.tick);
            procgen_ops.update(one);
            try again.restore(one);
            try two.play(5);
            procgen_ops.update(one);
        }
    }
}

test "a guess that moved the origin over dug ground is taken back" {
    var two = try Two.init(.hills);
    defer two.deinit();
    const one = two.machines[0];
    var cameras: [2]Entity = undefined;
    for (two.machines, &cameras) |session, *camera| {
        camera.* = try session.world.createNamedEntity("Eye");
        try session.world.setComponent(camera.*, Transform, .{ .position = math.vec3(0, 8, 0) });
        try session.world.setComponent(camera.*, components.CameraComponent, .{ .active = true });
        const origin = try session.world.createNamedEntity("Origin");
        try session.world.setComponent(origin, components.FloatingOrigin, .{ .threshold = 16, .cell = 8 });
    }
    try two.play(6);
    try two.dig(&.{ 7, 9, 14, 21 });
    try two.play(10);
    for (0..4) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        const save = try StateSnapshot.capture(allocator, one);
        defer save.destroy(one);
        one.world.getComponentMut(cameras[0], Transform).?.position[0] += 20;
        for (0..4) |later| try turn(one, 1000 + round, two.tick + later);
        try save.restore(one);
        try two.play(6);
        // And then both do go.
        if (round % 2 == 1) for (two.machines, cameras) |session, camera| {
            session.world.getComponentMut(camera, Transform).?.position[0] += 17;
        };
    }
    try two.play(2);
    try expect(procgen_ops.toWorld(one, two.ground, .{ 0, 0, 0 })[0] != 0);
}

test "behaviour ground_made_anew: in a match a game of 1.0.0 has its new ground at once, wherever each machine looks" {
    var two = try Two.init(.hills);
    defer two.deinit();
    // Before it, what is right before the camera goes on being the ground it was.
    for (two.machines) |session| {
        try session.project.setManifestKey(allocator, "engine", "\"1.0.0\"");
        session.procgen.focus = .{ 0, 0, 0 };
        session.world.getComponentMut(two.ground, components.TerrainVolume).?.detail = 3;
        try session.ops().step(1);
        session.world.getComponentMut(two.ground, components.TerrainVolume).?.seed = 6;
        try session.ops().step(1);
        try expect(session.procgen.registry.get(two.ground).?.before != null);
    }
    two.machines[1].procgen.focus = .{ 400, 0, 0 };
    try two.play(10);
    for (two.machines) |session| session.world.getComponentMut(two.ground, components.TerrainVolume).?.seed = 7;
    try two.play(30);
}

test "a guess that had a copy of a model stand is as if it never was" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "stones" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "stones", .{ .git = false });
    project.deinit();
    try tmp.dir.createDirPath(std.testing.io, "stones/assets");
    const mesh = try @import("../assets/fixtures.zig").boxGlb(allocator, .{ 2, 1, 2 });
    defer allocator.free(mesh);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "stones/assets/stone.glb", .data = mesh });
    const records = try @import("../assets/places.zig").encode(allocator, &.{.ident});
    defer allocator.free(records);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "stones/assets/stones.places", .data = records });
    var ends: [2]f32 = undefined;
    for (&ends, [_]bool{ false, true }) |*end, guesses| {
        const session = try Session.open(allocator, std.testing.io, root);
        defer session.deinit();
        try session.loadDefaultScene();
        const stones = try session.ops().spawn(.{ .name = "Stones", .components_json =
            \\{"Transform":{},"ModelScatter":{"mesh":"assets/stone.glb","places":"assets/stones.places","solid":true}}
        });
        const ball = try session.ops().spawn(.{ .name = "Ball", .components_json =
            \\{"Transform":{"position":[0,9,0]},"RigidBody":{"motion":"dynamic"},"Collider":{"shape":"sphere","radius":0.5}}
        });
        try session.ops().setPlayState(.playing);
        try session.ops().step(10);
        try expectEqual(0, session.procgen.growth.bodyCount(stones));
        // A match saves in every tick, and goes back to any of them: here to the last one
        // before the stone stood.
        var ticks: usize = 0;
        while (session.procgen.growth.bodyCount(stones) == 0) : (ticks += 1) {
            try expect(ticks < 200);
            const save = try StateSnapshot.capture(allocator, session);
            defer save.destroy(session);
            try session.ops().step(1);
            if (guesses and session.procgen.growth.bodyCount(stones) == 1) {
                try save.restore(session);
                break;
            }
        }
        try session.ops().step(180);
        end.* = session.world.getComponent(ball, Transform).?.position[1];
    }
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), ends[0], 0.05);
    // To the bit: every machine of the match has the same.
    try expectEqual(ends[0], ends[1]);
}
