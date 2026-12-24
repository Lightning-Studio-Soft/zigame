//! **A rollback match whose game is its physics** (docs/NETWORKING.md →
//! "Rollback"): two players run, jump, push crates over, ride a seesaw, kick
//! a doll and throw balls that knock each other about, in 3D and in 2D. On a
//! bad wire both machines end where one that never guessed ends, to the bit.
//! Cloth is each machine's own: it plays in such a match and nothing a rule
//! asks it is answered.
const std = @import("std");
const sim_harness = @import("sim_harness.zig");
const input_frame = @import("input_frame.zig");
const components = @import("../components/mod.zig");
const physics = @import("../physics/physics.zig");
const ragdoll = @import("../physics/ragdoll.zig");
const ops_mod = @import("../ops/ops.zig");
const Driver = @import("driver.zig").Driver;

const InputFrame = input_frame.InputFrame;
const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Runs, jumps, and throws a ball at the other side; what it touches is
/// counted, so a contact that came twice or never shows too.
const player_script =
    \\function on_start(self)
    \\  self.state.slot = self:get("PlayerSlot").slot
    \\  self.state.thrown, self.state.touched = 0, 0
    \\  local me = self.id
    \\  zigame.on("collision", function(event)
    \\    if event.began and (event.a == me or event.b == me) then self.state.touched = self.state.touched + 1 end
    \\  end)
    \\end
    \\function on_update(self, dt)
    \\  local input = zigame.input.player(self.state.slot)
    \\  local run = input.axis("Horizontal")
    \\  if input.action("right") then run = run + 1 end
    \\  if input.action("left") then run = run - 1 end
    \\  zigame.physics.move(self.id, { x = run * 5, y = 0, z = 0 })
    \\  if input.pressed("jump") and zigame.physics.is_grounded(self.id) then zigame.physics.jump(self.id, 6) end
    \\  if input.pressed("fire") then
    \\    self.state.thrown = self.state.thrown + 1
    \\    local place = self:get("Transform").position
    \\    local way = self.state.slot == 1 and 1 or -1
    \\    local ball = zigame.world.spawn("Ball " .. self.state.slot .. "-" .. self.state.thrown)
    \\    ball:add("Transform", { position = { x = place.x + way, y = place.y + 0.6, z = place.z } })
    \\    ball:add("RigidBody", { mass = 3, restitution = 0.4 })
    \\    ball:add("Collider", { shape = "sphere", radius = 0.3 })
    \\    ball:add("Script", { path = "scripts/ball.lua" })
    \\    ball:add("Lifetime", { seconds = 4 })
    \\  end
    \\  local score = zigame.world.find("Score " .. self.state.slot)
    \\  score:set("Transform", { position = { x = self.state.thrown, y = self.state.touched, z = 50 } })
    \\  local answer = zigame.cloth and zigame.cloth.particle(zigame.world.find("Flag"), 0)
    \\  if answer then score:set("Transform", { rotation = { x = 1, y = 0, z = 0, w = 0 } }) end
    \\end
;
const ball_script =
    \\function on_update(self, dt)
    \\  if self.state.flies then return end
    \\  local way = self:get("Transform").position.x < 0 and 1 or -1
    \\  self.state.flies = zigame.physics.set_velocity(self.id, { x = way * 11, y = 2.5, z = 0 })
    \\end
;

const Thing = struct { name: []const u8, json: []const u8 };
const things = [_]Thing{
    .{ .name = "Floor", .json = "{\"Transform\":{\"position\":[0,-0.5,0]},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[14,0.5,6]}}" },
    .{ .name = "Wall left", .json = "{\"Transform\":{\"position\":[-13,4,0]},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[0.5,4,6]}}" },
    .{ .name = "Wall right", .json = "{\"Transform\":{\"position\":[13,4,0]},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[0.5,4,6]}}" },
    .{ .name = "One", .json = "{\"Transform\":{\"position\":[-6,1,0]},\"CharacterBody\":{},\"PlayerSlot\":{\"slot\":1},\"Script\":{\"path\":\"scripts/player.lua\"}}" },
    .{ .name = "Two", .json = "{\"Transform\":{\"position\":[6,1,0]},\"CharacterBody\":{},\"PlayerSlot\":{\"slot\":2},\"Script\":{\"path\":\"scripts/player.lua\"}}" },
    .{ .name = "Score 1", .json = "{\"Transform\":{\"position\":[0,0,50]}}" },
    .{ .name = "Score 2", .json = "{\"Transform\":{\"position\":[0,0,50]}}" },
    .{ .name = "Seesaw", .json = "{\"Transform\":{\"position\":[-9,1.2,0]},\"RigidBody\":{\"mass\":6},\"Collider\":{\"shape\":\"box\",\"size\":[1.6,0.1,0.6]},\"Joint\":{\"kind\":\"hinge\",\"axis\":[0,0,1],\"limited\":true,\"limit_min\":-25,\"limit_max\":25}}" },
    .{ .name = "Crate 1", .json = "{\"Transform\":{\"position\":[-1,0.45,0]},\"RigidBody\":{\"mass\":4},\"Collider\":{\"shape\":\"box\",\"size\":[0.45,0.45,0.45]}}" },
    .{ .name = "Crate 2", .json = "{\"Transform\":{\"position\":[0,0.45,0]},\"RigidBody\":{\"mass\":4},\"Collider\":{\"shape\":\"box\",\"size\":[0.45,0.45,0.45]}}" },
    .{ .name = "Crate 3", .json = "{\"Transform\":{\"position\":[-0.5,1.36,0]},\"RigidBody\":{\"mass\":4},\"Collider\":{\"shape\":\"box\",\"size\":[0.45,0.45,0.45]}}" },
    .{ .name = "Crate 4", .json = "{\"Transform\":{\"position\":[-0.5,2.27,0]},\"RigidBody\":{\"mass\":4},\"Collider\":{\"shape\":\"box\",\"size\":[0.45,0.45,0.45]}}" },
    .{ .name = "Load", .json = "{\"Transform\":{\"position\":[3.4,2.2,0]},\"RigidBody\":{\"mass\":8},\"Collider\":{\"shape\":\"sphere\",\"radius\":0.5}}" },
    .{ .name = "Flag", .json = "{\"Transform\":{\"position\":[9,5,-3]},\"Cloth\":{\"cols\":6,\"rows\":6}}" },
};

const Playground = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init(engine: physics.Engine) !Playground {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "playground" });
        errdefer allocator.free(root);
        {
            var project = try Project.createWithOptions(allocator, root, "empty", "playground", .{ .git = false });
            defer project.deinit();
            if (engine == .two_d) try project.setManifestKey(allocator, "physics", "\"2d\"");
        }
        try tmp.dir.createDirPath(std.testing.io, "playground/scripts");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "playground/scripts/player.lua", .data = player_script });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "playground/scripts/ball.lua", .data = ball_script });
        const session = try Session.open(allocator, std.testing.io, root);
        defer session.deinit();
        try session.loadDefaultScene();
        const world = &session.world;
        while (true) {
            var entities = world.entityIterator();
            world.destroyEntity(entities.next() orelse break);
        }
        for (things) |thing| _ = try session.ops().spawn(.{ .name = thing.name, .components_json = thing.json });
        const crane = try world.createNamedEntity("Crane");
        try world.setComponent(crane, components.Transform, .{ .position = .{ 3.4, 6, 0, 0 } });
        try world.setComponent(crane, components.Rope, .{ .target = session.findEntityByName("Load").?, .length = 3.2, .segments = 6 });
        // Its limbs lie beside each other: squeezed flat it only flies apart.
        if (engine == .three_d) _ = try ragdoll.spawnHumanoid(world, .{ .name = "Doll", .at = .{ 8.5, 0.05, 0, 0 } });
        try session.ops().saveScene(session.project.defaultScenePath());
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *Playground) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// What a player does on a tick: the same on any wire.
const Plan = struct {
    seed: u64,
    engine: physics.Engine,
    /// Ticks a machine ran another engine than that one.
    astray: usize = 0,
    /// The most bodies any machine had, and cloths it moved.
    bodies: usize = 0,
    garments: usize = 0,

    fn drive(ctx: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        const self: *Plan = @ptrCast(@alignCast(ctx));
        var frame: InputFrame = .{};
        for ([_][]const u8{ "left", "right", "jump", "fire" }, [_]u64{ 23, 17, 31, 43 }, 0..) |name, lasts, index| {
            var generator = std.Random.DefaultPrng.init(self.seed ^ (@as(u64, slot) << 32) ^ (index << 40) ^ (tick / lasts));
            const wanted = generator.random().float(f32) < 0.45;
            const button = InputFrame.buttonIndex(&session.input_map, name) orelse continue;
            // Held for its whole stretch, let go at the end of it.
            if (wanted and tick % lasts < lasts - 2) frame.buttons |= @as(u64, 1) << button;
        }
        return frame;
    }

    fn watch(ctx: *anyopaque, _: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Plan = @ptrCast(@alignCast(ctx));
        if (session.physics.?.engine() != self.engine) self.astray += 1;
        self.bodies = @max(self.bodies, session.physics.?.bodyCount() + session.physics.?.characterCount());
        self.garments = @max(self.garments, session.cloths.instances.count());
    }
};

test "a rollback match with physics ends, on a bad wire, where one that never guessed ends, in 3D and in 2D" {
    for ([_]physics.Engine{ .two_d, .three_d }) |engine| {
        var playground = try Playground.init(engine);
        defer playground.deinit();
        var ends: [2]u64 = undefined;
        for (&ends, [_]bool{ false, true }) |*end, bad| {
            var plan = Plan{ .seed = 77, .engine = engine };
            var report = try sim_harness.run(allocator, std.testing.io, playground.root, .{
                .model = .rollback,
                .ticks = 1200,
                .digest_interval = 30,
                .input_delay = 2,
                .conditions = if (bad) .{ .latency_ms = 60, .jitter_ms = 20, .loss_percent = 5 } else .{},
                .seed = 5,
                .drive = .{ .ctx = &plan, .call = Plan.drive },
                .watch = .{ .ctx = &plan, .call = Plan.watch },
            });
            defer report.deinit(allocator);
            const one = report.peers[0];
            const two = report.peers[1];
            std.debug.print("\nrollback with physics, {s}, {s} wire: {d} bodies at most, {d} + {d} rollbacks, {d} + {d} ticks run again (at most {d}), {d} KB a save, {d} us to save on average, {d} us at most to restore\n", .{
                @tagName(engine),                       if (bad) "bad" else "perfect",  plan.bodies,
                one.rollbacks,                          two.rollbacks,                  one.resimulated,
                two.resimulated,                        @max(one.deepest, two.deepest), one.snapshot_bytes / 1024,
                one.save_us_total / @max(one.saves, 1), one.restore_us_max,
            });
            try expect(report.refusal == null);
            if (report.desync) |parted| std.debug.print("the two machines are apart from tick {d}: {x:0>16} and {x:0>16}\n", .{ parted.tick, parted.mine, parted.theirs });
            try expect(report.desync == null and report.in_sync);
            try expectEqual(one.final_digest, two.final_digest);
            try expectEqual(@as(usize, 0), plan.astray);
            try expect(plan.bodies > @as(usize, if (engine == .three_d) 30 else 15) and plan.garments == 1);
            if (bad) try expect(one.rollbacks > 50 and one.resimulated + two.resimulated > 500);
            end.* = one.final_digest;
        }
        try expectEqual(ends[0], ends[1]);
    }
}

/// On one of the machines there is no room for a body any more.
fn outgrow(_: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
    if (slot == 2 and tick == 20) session.physics.?.rewind.?.block.spilled = true;
}

test "a rollback match whose simulation outgrows the memory it goes back in is not called in sync, and its report says why" {
    var playground = try Playground.init(.three_d);
    defer playground.deinit();
    var nothing: u8 = 0;
    var report = try sim_harness.run(allocator, std.testing.io, playground.root, .{
        .model = .rollback,
        .ticks = 60,
        .watch = .{ .ctx = &nothing, .call = outgrow },
    });
    defer report.deinit(allocator);
    try expect(!report.in_sync);
    try expect(std.mem.indexOf(u8, report.refusal orelse "", "the physics simulation outgrew") != null);
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try report.writeText(&text.writer);
    try expect(std.mem.indexOf(u8, text.written(), "state_sync") != null);
}

test "the examples with physics play a rollback match of two as they are: ragdolls on their joints, a crowd between walls, a climber on lifts" {
    for ([_][]const u8{ "knockabout", "swarmfall", "sky_climb" }) |name| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], name });
        defer allocator.free(root);
        {
            var project = try Project.createWithOptions(allocator, root, name, name, .{ .git = false });
            project.deinit();
        }
        var report = try sim_harness.run(allocator, std.testing.io, root, .{
            .model = .rollback,
            .ticks = 240,
            .digest_interval = 30,
            .conditions = .{ .latency_ms = 60, .jitter_ms = 20, .loss_percent = 5 },
            .seed = 1,
        });
        defer report.deinit(allocator);
        const one = report.peers[0];
        std.debug.print("\n{s} in rollback: refused {?s}; {d} rollbacks, {d} ticks run again, {d} KB a save\n", .{ name, report.refusal, one.rollbacks, one.resimulated, one.snapshot_bytes / 1024 });
        try expect(report.refusal == null);
        if (report.desync) |parted| std.debug.print("the two machines are apart from tick {d}: {x:0>16} and {x:0>16}\n", .{ parted.tick, parted.mine, parted.theirs });
        try expect(report.desync == null and report.in_sync);
        try expectEqual(one.final_digest, report.peers[1].final_digest);
        try expect(one.rollbacks > 10);
    }
}
