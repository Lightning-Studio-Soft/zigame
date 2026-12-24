//! The ground of a `TerrainVolume` as a game meets it (docs/PROCGEN.md →
//! "Collision"): whatever the host does between two ticks — draw them all, draw
//! none, take pictures from elsewhere, look around for a while before Play —
//! and however many threads mesh the chunks, a ball a hundred metres off lands
//! on the same ground and a ray across the land meets the same hill on the same
//! tick; a dig is there for the ray cast right after it.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const chunk_join = @import("../procgen/chunk_join.zig");
const edits_mod = @import("../procgen/edits.zig");
const voxel_ground_ops = @import("voxel_ground_ops.zig");
const components = @import("../components/mod.zig");
const physics = @import("../physics/physics.zig");
const math = @import("../math/vec.zig");
const steady_memory = @import("../util/steady_memory.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Transform = components.Transform;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const land_json =
    \\{"Transform":{"position":[0,0,0]},"TerrainVolume":{"size":[512,128,512],"seed":5,"max_height":14,"resolution":8,"detail":5,"seamless":false,"graph":"assets/hills.gen.json"}}
;
const hills_graph =
    \\{"surface": "hills", "materials": ["#3f7a34", "#c9b784"], "nodes": [
    \\  {"name": "hills", "kind": "fbm", "frequency": 0.012, "octaves": 3}
    \\]}
;
/// Smaller hills on the long ones.
const rolling_graph =
    \\{"surface": "hills", "nodes": [{"name": "hills", "kind": "fbm", "frequency": 0.012, "octaves": 5}]}
;
/// Long enough to fall thirty metres and lie still.
const ticks: usize = 180;
/// Where the balls are dropped: beside the camera's path, and far from it.
const ball_places = [_][2]f32{ .{ -100, 4 }, .{ 40, 130 }, .{ -20, -150 }, .{ 190, 60 } };

/// What a host does before each tick of the game.
const Host = enum {
    /// Nothing: a test that only steps.
    bare,
    /// A window's frame.
    drawn,
    /// A picture of what the camera sees, every chunk of it.
    pictured,
    /// A picture from the other end of the land.
    elsewhere,
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    camera: api.Entity,
    land: api.Entity,
    balls: [ball_places.len]api.Entity,

    fn init() !Fixture {
        return initOn(land_json, &ball_places);
    }

    fn initOn(land_components: []const u8, places: *const [ball_places.len][2]f32) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "land" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "land", .{ .git = false });
        project.deinit();
        try tmp.dir.createDirPath(std.testing.io, "land/assets");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "land/assets/hills.gen.json", .data = hills_graph });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "land/assets/rolling.gen.json", .data = rolling_graph });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "land/assets/raised.gen.json", .data = raised_graph });
        // Ground is made anew for a file that somebody else changed: not at some time of its own.
        const session = try Session.openWith(allocator, std.testing.io, root, .{ .watch = false });
        errdefer session.deinit();
        try session.loadDefaultScene();
        const ops = session.ops();
        const land = try ops.spawn(.{ .name = "Land", .components_json = land_components });
        var balls: [ball_places.len]api.Entity = undefined;
        for (places, &balls) |place, *ball| {
            var text: [256]u8 = undefined;
            ball.* = try ops.spawn(.{ .name = "Ball", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},16,{d}]}},\"RigidBody\":{{\"motion\":\"dynamic\"}},\"Collider\":{{\"shape\":\"sphere\",\"radius\":0.5}}}}", .{ place[0], place[1] }) });
        }
        const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
        var self = Fixture{ .tmp = tmp, .root = root, .session = session, .camera = camera, .land = land, .balls = balls };
        self.placeCamera(0);
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The camera flies along at 40 m/s, so the chunks it wants keep changing.
    fn placeCamera(self: *Fixture, tick: usize) void {
        const transform = self.session.world.getComponentMut(self.camera, Transform).?;
        transform.position = math.vec3(-120 + @as(f32, @floatFromInt(tick)) * 40.0 / 60.0, 26, 0);
    }

    fn at(self: *Fixture, entity: api.Entity) math.Vec {
        return self.session.world.getComponent(entity, Transform).?.position;
    }

    /// Play `ticks` ticks as `host` does and answer all the game saw of its
    /// ground, in one number.
    fn play(self: *Fixture, host: Host) !u64 {
        var witness = Witness{ .fixture = self };
        self.session.after_physics = .{ .ctx = &witness, .call = Witness.look };
        defer self.session.after_physics = null;
        try self.session.ops().setPlayState(.playing);
        for (0..ticks) |tick| {
            self.placeCamera(tick);
            switch (host) {
                .bare => {},
                .drawn => _ = self.session.pump(),
                .pictured => self.session.flushProcgen(null),
                .elsewhere => self.session.flushProcgen(.{ 200, 30, 200 }),
            }
            try self.session.ops().step(1);
        }
        return witness.hasher.final();
    }
};

/// Asked in the middle of every tick, where a script asks.
const Witness = struct {
    fixture: *Fixture,
    hasher: std.hash.Wyhash = .init(7),
    asked: usize = 0,
    hits: usize = 0,

    fn look(ctx: *anyopaque, session: *Session) void {
        const self: *Witness = @ptrCast(@alignCast(ctx));
        for (self.fixture.balls) |ball| {
            const position = self.fixture.at(ball);
            self.hasher.update(std.mem.asBytes(&[3]f32{ position[0], position[1], position[2] }));
        }
        const simulation = session.physics.?;
        const eye = self.fixture.at(self.fixture.camera);
        for (0..6) |index| {
            const angle = @as(f32, @floatFromInt(index)) * std.math.tau / 6.0 + 0.3;
            const hit = simulation.raycast(eye, math.vec3(@cos(angle), -0.12, @sin(angle)), 200);
            const distance: f32 = if (hit) |found| found.distance else -1;
            self.hasher.update(std.mem.asBytes(&distance));
            self.asked += 1;
            self.hits += @intFromBool(hit != null);
        }
    }
};

test "voxel_ground: a game sees the same ground on the same tick whatever its host draws" {
    const hosts = [_]Host{ .bare, .drawn, .pictured, .elsewhere };
    var seen: [hosts.len]u64 = undefined;
    for (&seen, hosts) |*number, host| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        number.* = try fixture.play(host);
        // They fell, and lie on the finest ground there is, wherever the camera went.
        const instance = fixture.session.procgen.registry.get(fixture.land).?;
        for (fixture.balls) |ball| {
            const position = fixture.at(ball);
            const surface = instance.world.surfacePoint(.{ position[0], 0, position[2] })[1];
            if (@abs(position[1] - surface) < 1.5) continue;
            std.debug.print("host {s}: a ball ended at {d:.1} m where the ground is at {d:.1} m\n", .{ @tagName(host), position[1], surface });
            return error.TestFellThroughTheGround;
        }
    }
    try expectEqual(seen[0], seen[1]);
    try expectEqual(seen[0], seen[2]);
    try expectEqual(seen[0], seen[3]);
}

test "voxel_ground: a long look around before Play, and a Stop, change nothing of the game" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const straight = try fixture.play(.bare);
    try fixture.session.ops().setPlayState(.stopped);
    // The editor's camera wanders, and what it sees is solid meanwhile.
    for ([_][3]f32{ .{ 0, 30, 0 }, .{ 150, 40, -90 }, .{ -210, 25, 200 } }) |focus| {
        fixture.session.setProcgenFocus(focus);
        for (0..3) |_| _ = fixture.session.pump();
        fixture.session.flushProcgen(null);
        const simulation = fixture.session.physics.?;
        const hit = simulation.raycast(math.vec3(focus[0], focus[1], focus[2]), math.vec3(0, -1, 0), 100) orelse return error.TestUnexpectedResult;
        try expectEqual(fixture.land, hit.entity);
    }
    fixture.placeCamera(0);
    try expectEqual(straight, try fixture.play(.drawn));
}

/// Digs in the middle of a tick and looks where the ground went.
const Digger = struct {
    x: f32,
    z: f32,
    before: f32 = 0,
    after: f32 = 0,
    chunks: ?u32 = null,

    fn dig(ctx: *anyopaque, session: *Session) void {
        const self: *Digger = @ptrCast(@alignCast(ctx));
        self.before = self.groundOf(session);
        self.chunks = procgen_ops.scriptEdit(session, .dig, .{ self.x, self.before, self.z }, 5);
        self.after = self.groundOf(session);
    }

    fn groundOf(self: *const Digger, session: *Session) f32 {
        const hit = session.physics.?.raycast(math.vec3(self.x, 60, self.z), math.vec3(0, -1, 0), 200) orelse return -1000;
        return hit.point[1];
    }
};

test "voxel_ground: a dig is solid for the ray cast right after it, near and far, and answers the same number on every host" {
    // At the camera's feet, and where what is drawn is coarse.
    for ([_][2]f32{ .{ -118, 6 }, .{ 60, 110 } }) |place| {
        var answers: [2]Digger = undefined;
        for (&answers, [_]Host{ .bare, .pictured }) |*digger, host| {
            var fixture = try Fixture.init();
            defer fixture.deinit();
            digger.* = .{ .x = place[0], .z = place[1] };
            try fixture.session.ops().setPlayState(.playing);
            if (host == .pictured) fixture.session.flushProcgen(null);
            fixture.session.after_physics = .{ .ctx = digger, .call = Digger.dig };
            defer fixture.session.after_physics = null;
            try fixture.session.ops().step(1);
            try expect(digger.before > -40 and digger.after < digger.before - 2);
        }
        try expect(answers[0].chunks.? > 0);
        try expectEqual(answers[0], answers[1]);
    }
}

test "voxel_ground: a dig answers a script the same number wherever the camera is and however the land is drawn" {
    const View = struct { camera: [3]f32, seamless: bool };
    // Beside the place, at the other end of the land, and high over it.
    const beside = [3]f32{ 50, 26, 100 };
    var first: ?Digger = null;
    for ([_]View{
        .{ .camera = beside, .seamless = false },
        .{ .camera = .{ -240, 26, -240 }, .seamless = false },
        .{ .camera = beside, .seamless = true },
        .{ .camera = .{ 0, 4000, 0 }, .seamless = true },
    }) |view| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const session = fixture.session;
        session.world.getComponentMut(fixture.land, components.TerrainVolume).?.seamless = view.seamless;
        session.world.getComponentMut(fixture.camera, Transform).?.position = math.vec3(view.camera[0], view.camera[1], view.camera[2]);
        var digger = Digger{ .x = 60, .z = 110 };
        try session.ops().setPlayState(.playing);
        session.after_physics = .{ .ctx = &digger, .call = Digger.dig };
        defer session.after_physics = null;
        try session.ops().step(1);
        errdefer std.debug.print("from {any}, seamless {}: {any}, and before {any}\n", .{ view.camera, view.seamless, digger, first });
        if (first) |other| try expectEqual(other, digger) else first = digger;
    }
    try expect(first.?.chunks.? > 0 and first.?.after < first.?.before - 2);
}

test "voxel_ground: a chunk that is kept is the ground there is now, however far beside it was dug" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try session.ops().setPlayState(.playing);
    try session.ops().step(1);
    const simulation = session.physics.?;
    const world = &session.procgen.registry.get(fixture.land).?.world;
    const size = world.chunkSize(0);
    const cell = world.cellSize(0);
    var beside: usize = 0;
    var looked: usize = 0;
    for (0..24) |index| {
        // Holes that end one to two cells before the sides of their chunk: what is noted of a
        // dig is a cell more than its shape, and a chunk reads as far past its own box.
        const column: f32 = @floatFromInt(index % 6);
        const row: f32 = @floatFromInt(index / 6);
        const place = [2]f32{ (column * 2 - 5.5) * size, (row * 2 - 3.5) * size };
        const radius = size / 2 - cell * (1.05 + 0.04 * @as(f32, @floatFromInt(index)));
        const surface = world.surfacePoint(.{ place[0], 0, place[1] });
        // Rays that stop at the ground of all the chunks about it, which are kept from then on.
        for (0..12) |x| for (0..12) |z| {
            const from = math.vec3(place[0] + (@as(f32, @floatFromInt(x)) - 5.5) * size / 5, 60, place[1] + (@as(f32, @floatFromInt(z)) - 5.5) * size / 5);
            _ = simulation.raycast(from, math.vec3(0, -1, 0), 120);
        };
        const change = edits_mod.Edit{ .op = .dig, .center = surface, .radius = radius };
        var kept: std.ArrayList(struct { key: u64, digest: u64 }) = .empty;
        defer kept.deinit(allocator);
        const blocks = &session.procgen.ground.grounds.getPtr(fixture.land).?.blocks;
        var known = blocks.iterator();
        while (known.next()) |entry| {
            if (entry.value_ptr.stale) continue;
            const middle = world.chunkBox(.unpack(entry.key_ptr.*));
            var near = true;
            for (middle.min, middle.max, surface) |low, high, at| near = near and @abs((low + high) / 2 - at) < size * 1.6;
            if (near) try kept.append(allocator, .{ .key = entry.key_ptr.*, .digest = entry.value_ptr.digest });
        }
        _ = try procgen_ops.edit(session, .{ .entity = fixture.land, .op = .dig, .center = surface, .radius = radius });
        // Any question takes note of it.
        _ = simulation.raycast(math.vec3(surface[0], 60, surface[2]), math.vec3(0, -1, 0), 120);
        for (kept.items) |before| {
            const block = blocks.getPtr(before.key) orelse continue;
            var mesh = try chunk_join.solidOf(world, .unpack(before.key));
            defer if (mesh) |*one| one.deinit();
            const now: u64 = if (mesh) |*one| one.digest() | 1 else 0;
            looked += 1;
            if (now != before.digest and !change.bounds(cell).intersects(world.chunkBox(.unpack(before.key)))) beside += 1;
            errdefer std.debug.print("dig {d}: a chunk kept beside it is not the ground there is\n", .{index});
            // It is made again when it is asked for, or is as it would be.
            try expect(block.stale or block.digest == now);
        }
    }
    errdefer std.debug.print("of {d} chunks beside a dig {d} changed\n", .{ looked, beside });
    try expect(beside > 0);
}

test "voxel_ground: what sleeps on ground that is dug away falls, and what sleeps beside it sleeps on" {
    for ([_]bool{ false, true }) |seamless| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const session = fixture.session;
        const ops = session.ops();
        session.world.getComponentMut(fixture.land, components.TerrainVolume).?.seamless = seamless;
        // Flat on the ground at the camera's feet, twelve metres apart.
        var crates: [2]api.Entity = undefined;
        for (&crates, [_]f32{ 6, -6 }) |*crate, z| {
            var text: [256]u8 = undefined;
            crate.* = try ops.spawn(.{ .name = "Crate", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[-118,16,{d}]}},\"RigidBody\":{{\"motion\":\"dynamic\",\"friction\":1}},\"Collider\":{{\"shape\":\"box\",\"size\":[1.5,0.5,1.5]}}}}", .{z}) });
        }
        try ops.setPlayState(.playing);
        try ops.step(300);
        const rested = [2]math.Vec{ fixture.at(crates[0]), fixture.at(crates[1]) };
        try ops.step(1);
        for (crates, rested) |crate, before| try expect(@reduce(.And, before == fixture.at(crate)));
        const under = [3]f32{ rested[0][0], rested[0][1] - 0.5, rested[0][2] };
        const dug = try procgen_ops.edit(session, .{ .entity = fixture.land, .op = .dig, .center = under, .radius = 4 });
        try expect(dug.chunks > 0);
        try ops.step(60);
        errdefer std.debug.print("seamless {}: over the pit {d} m, before {d}; beside it {d} m, before {d}\n", .{ seamless, fixture.at(crates[0])[1], rested[0][1], fixture.at(crates[1])[1], rested[1][1] });
        try expect(fixture.at(crates[0])[1] < rested[0][1] - 2);
        try expect(@reduce(.And, rested[1] == fixture.at(crates[1])));
    }
}

test "voxel_ground: a chunk of the agent's Lua that fails wakes nothing it dug under, and what was dug before it falls all the same" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    // Flat on the ground at the camera's feet, twelve metres apart.
    var crates: [2]api.Entity = undefined;
    for (&crates, [_]f32{ 6, -6 }) |*crate, z| {
        var text: [256]u8 = undefined;
        crate.* = try ops.spawn(.{ .name = "Crate", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[-118,16,{d}]}},\"RigidBody\":{{\"motion\":\"dynamic\",\"friction\":1}},\"Collider\":{{\"shape\":\"box\",\"size\":[1.5,0.5,1.5]}}}}", .{z}) });
    }
    try ops.setPlayState(.playing);
    const simulation = session.physics.?;
    for (0..1200) |_| {
        try ops.step(1);
        if (session.frame > 120 and !simulation.isAwake(crates[0]) and !simulation.isAwake(crates[1])) break;
    } else return error.NothingSleeps;
    const rested = [2]math.Vec{ fixture.at(crates[0]), fixture.at(crates[1]) };
    // Between the same two ticks: what holds the first one up goes, and stays gone.
    _ = try procgen_ops.edit(session, .{ .entity = fixture.land, .op = .dig, .center = .{ rested[0][0], rested[0][1] - 0.5, rested[0][2] }, .radius = 4 });
    var text: [256]u8 = undefined;
    const source = try std.fmt.bufPrint(&text, "assert(zigame.planet.dig({d}, {d}, {d}, 4) > 0) error('stop')", .{ rested[1][0], rested[1][1] - 0.5, rested[1][2] });
    var ran = try session.agentOps().runLua(allocator, .{ .source = source });
    defer ran.deinit();
    try expect(std.mem.indexOf(u8, ran.err, "stop") != null);
    try expect(ran.taken_back != null);
    try ops.step(1);
    try expect(simulation.isAwake(crates[0]) and !simulation.isAwake(crates[1]));
    try ops.step(60);
    try expect(fixture.at(crates[0])[1] < rested[0][1] - 2);
    try expect(@reduce(.And, rested[1] == fixture.at(crates[1])));
}

/// Where the balls are step by step from above ground that nobody knows yet, in the step
/// `starved` with memory that runs out at its allocation number `failures`. The second one
/// is at the ground within the first step, and the first one within that from `dug_before`
/// on, had a pit not been dug under it right then: what goes on without its ground, or with
/// the one there was, is somewhere else at once.
const Drop = struct {
    const steps = 28;
    const dug_before = 10;
    /// How high above the ground a ball's middle is at first, and how fast it comes down.
    const from = [ball_places.len]f32{ 4.86, 0.75, 0.8, 0.8 };
    const speed = [ball_places.len]f32{ 24, 30, 0, 0 };
    /// How high it is once it lies there.
    const lies = 0.5;

    path: [steps + 1][ball_places.len][3]f32 = undefined,
    ran_out: bool = false,

    fn of(fixture: *Fixture, failing: *std.testing.FailingAllocator, starved: usize, failures: usize) !Drop {
        const session = fixture.session;
        const simulation = session.physics.?;
        const world = &session.procgen.registry.get(fixture.land).?.world;
        failing.* = .init(steady_memory.allocator, .{});
        _ = try world.truncateEdits(0);
        simulation.reset();
        voxel_ground_ops.forget(session);
        var pit: [3]f32 = undefined;
        for (fixture.balls, ball_places, from, 0..) |ball, place, height, index| {
            const ground = world.surfacePoint(.{ place[0], 0, place[1] })[1];
            session.world.getComponentMut(ball, Transform).?.position = math.vec3(place[0], ground + height, place[1]);
            // One place, wherever the ball is by then.
            if (index == 0) pit = .{ place[0], ground + 0.2, place[1] };
        }
        try expect(voxel_ground_ops.tick(session));
        simulation.sync(&session.world);
        for (fixture.balls, speed) |ball, down| try expect(simulation.setVelocity(ball, math.vec3(0, -down, 0)));
        var self = Drop{};
        for (0..steps + 1) |step| {
            for (fixture.balls, &self.path[step]) |ball, *out| {
                const at = fixture.at(ball);
                out.* = .{ at[0], at[1], at[2] };
            }
            if (step == steps) break;
            if (step == dug_before) _ = try world.edit(.{ .op = .dig, .center = pit, .radius = 5 });
            if (step == starved) {
                failing.* = .init(steady_memory.allocator, .{ .fail_index = failures });
                session.allocator = failing.allocator();
            }
            simulation.step(physics.fixed_dt);
            session.allocator = allocator;
            self.ran_out = self.ran_out or failing.has_induced_failure;
            failing.* = .init(steady_memory.allocator, .{});
            simulation.writeBack(&session.world);
        }
        return self;
    }
};

test "voxel_ground: what there is no memory to carry stays where it is, and goes on a step later" {
    // It outlives what was made with it.
    var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{});
    for ([_]bool{ false, true }) |seamless| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const session = fixture.session;
        session.world.getComponentMut(fixture.land, components.TerrainVolume).?.seamless = seamless;
        // On this thread alone: that memory is not for several.
        session.procgen.threads = 1;
        // From here on the steps are taken by hand, as its ticks take them.
        try session.ops().setPlayState(.playing);
        try session.ops().step(1);
        const world = &session.procgen.registry.get(fixture.land).?.world;
        world.options.chunk_allocator = failing.allocator();
        const right = try Drop.of(&fixture, &failing, 0, std.math.maxInt(usize));
        // The first is in the pit, and no other in the ground.
        for (right.path[Drop.steps], 0..) |ended, ball| {
            const ground = world.surfacePoint(.{ ended[0], 0, ended[2] })[1];
            try expect((ended[1] < ground + Drop.lies - 0.2) == (ball == 0));
        }
        // Before anything of the ground is known, and with the pit just dug.
        for ([_]usize{ 0, Drop.dug_before }) |starved| {
            var failures: usize = 0;
            var held: usize = 0;
            while (true) : (failures += 1 + failures / 4) {
                const run = try Drop.of(&fixture, &failing, starved, failures);
                errdefer std.debug.print("seamless {}, step {d}: allocation {d} failed\n", .{ seamless, starved, failures });
                for (run.path[0 .. starved + 1], right.path[0 .. starved + 1]) |one, other| try expectEqual(other, one);
                for (0..ball_places.len) |ball| {
                    // Not a step without its ground: either it waited, or it had all it needs.
                    const waited = std.meta.eql(run.path[starved + 1][ball], right.path[starved][ball]);
                    held += @intFromBool(waited);
                    if (!waited) try expectEqual(right.path[starved + 1][ball], run.path[starved + 1][ball]);
                    const late = @intFromBool(waited);
                    for (starved + 2..Drop.steps + 1) |step| for (right.path[step - late][ball], run.path[step][ball]) |wanted, found| {
                        try std.testing.expectApproxEqAbs(wanted, found, 0.002);
                    };
                }
                if (!run.ran_out) break;
            }
            try expect(failures > 4 and held > 0);
        }
    }
}

test "voxel_ground: a question there was no memory to answer is answered right the next time" {
    var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{});
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    session.procgen.threads = 1;
    session.flushProcgen(null);
    const simulation = session.physics.?;
    const world = &session.procgen.registry.get(fixture.land).?.world;
    world.options.chunk_allocator = failing.allocator();
    const eye = math.vec3(-60, 26, 30);
    const along = math.vec3(1, -0.2, 0.3);
    const right = simulation.raycast(eye, along, 300) orelse return error.TestUnexpectedResult;
    var near: [4]u32 = undefined;
    var failures: usize = 0;
    while (true) : (failures += 1 + failures / 4) {
        errdefer std.debug.print("allocation {d} failed\n", .{failures});
        for (0..2) |kind| {
            simulation.reset();
            voxel_ground_ops.forget(session);
            try expect(voxel_ground_ops.tick(session));
            failing = .init(steady_memory.allocator, .{ .fail_index = failures });
            session.allocator = failing.allocator();
            _ = if (kind == 0) @intFromBool(simulation.raycast(eye, along, 300) != null) else simulation.overlapSphere(right.point, 1, .{}, &near);
            session.allocator = allocator;
            const ran_out = failing.has_induced_failure;
            failing = .init(steady_memory.allocator, .{});
            const found = simulation.raycast(eye, along, 300) orelse return error.TestUnexpectedResult;
            try expectEqual(right.distance, found.distance);
            try expectEqual(@as(usize, 1), simulation.overlapSphere(right.point, 1, .{}, &near));
            if (!ran_out and kind == 0) {
                try expect(failures > 4);
                return;
            }
        }
    }
}

test "voxel_ground: what nobody asks for any more is let go, though no step is taken" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    _ = try ops.spawn(.{ .name = "Menus", .components_json =
        \\{"Screens":{"screens":[{"name":"pause","path":"ui/pause.json","show_on_start":false}]}}
    });
    const state = &session.procgen.ground;
    state.most_kept = 40;
    const down = math.vec3(0, -1, 0);
    const When = enum { stopped, playing, behind_a_menu, in_one_tick };
    for (std.enums.values(When)) |when| {
        switch (when) {
            .stopped, .in_one_tick => {},
            .playing => try ops.setPlayState(.playing),
            .behind_a_menu => try ops.showScreen(.{ .name = "pause" }),
        }
        try expectEqual(when == .behind_a_menu or when == .in_one_tick, session.screens.pausesWorld());
        // From one end of the land to the other, half a chunk at a time.
        for (0..60) |place| {
            const x = -240 + @as(f32, @floatFromInt(place)) * 8;
            switch (when) {
                .stopped => {
                    session.setProcgenFocus(.{ x, 40, 20 });
                    _ = session.pump();
                },
                .playing, .behind_a_menu => try ops.step(1),
                .in_one_tick => {},
            }
            // Whatever was let go, a ray finds the ground there.
            try expect(session.physics.?.raycast(math.vec3(x, 60, -90), down, 200) != null);
            const kept = state.grounds.getPtr(fixture.land).?.blocks.count();
            errdefer std.debug.print("{s}, place {d}: {d} chunks kept\n", .{ @tagName(when), place, kept });
            try expect(kept <= state.most_kept);
        }
    }
}

test "voxel_ground: one thread, three and eight build the same game" {
    var seen: [3]u64 = undefined;
    for (&seen, [_]u32{ 1, 3, 8 }) |*number, threads| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        fixture.session.procgen.threads = threads;
        number.* = try fixture.play(.drawn);
        try expectEqual(threads, fixture.session.procgen.pool.?.threadCount());
    }
    try expectEqual(seen[0], seen[1]);
    try expectEqual(seen[0], seen[2]);
}

test "voxel_ground: land that is moved takes its ground along" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(1);
    const simulation = fixture.session.physics.?;
    const down = math.vec3(0, -1, 0);
    const before = simulation.raycast(math.vec3(-120, 60, 0), down, 200) orelse return error.TestUnexpectedResult;
    fixture.session.world.getComponentMut(fixture.land, Transform).?.position = math.vec3(0, -9, 0);
    try ops.step(1);
    const after = simulation.raycast(math.vec3(-120, 60, 0), down, 200) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(before.point[1] - 9, after.point[1], 0.01);
}

test "voxel_ground: other physics settings, and another engine and back, leave the land solid" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const down = math.vec3(0, -1, 0);
    session.flushProcgen(null);
    const before = session.physics.?.raycast(math.vec3(-120, 60, 0), down, 200) orelse return error.TestUnexpectedResult;
    for ([_][]const u8{ "{\"gravity\":[0,-3,0]}", "{\"mode\":\"2d\"}", "{\"mode\":\"3d\"}" }) |settings| {
        try session.ops().setPhysicsSettings(settings);
        _ = session.pump();
        if (session.physics.?.engine() == .two_d) continue;
        const after = session.physics.?.raycast(math.vec3(-120, 60, 0), down, 200) orelse {
            std.debug.print("after {s} the land is not solid\n", .{settings});
            return error.TestUnexpectedResult;
        };
        try expectEqual(before.point, after.point);
    }
}

test "voxel_ground: a moved origin stands the land up again from the shapes it has" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    _ = try ops.spawn(.{ .name = "Origin", .components_json = "{\"FloatingOrigin\":{\"cell\":64,\"threshold\":125}}" });
    try ops.setPlayState(.playing);
    // A fall of thirty metres and two bounces: then all of them are on the ground, and it
    // stands under each.
    for (0..300) |_| try ops.step(1);
    const down = math.vec3(0, -1, 0);
    const before = session.physics.?.raycast(math.vec3(-120, 60, 0), down, 200) orelse return error.TestUnexpectedResult;
    const stood = session.procgen.ground.bodyCount(fixture.land);
    const made = session.procgen.ground.shapes_made;
    // Six metres on, past the threshold: the world moves by two cells.
    session.world.getComponentMut(fixture.camera, Transform).?.position[0] -= 6;
    try ops.step(1);
    try std.testing.expectApproxEqAbs(@as(f32, 2), fixture.at(fixture.camera)[0], 0.01);
    // It moves at the end of a tick, and what the balls lie on stands in the next one.
    try ops.step(1);
    // What they passed on the way down is not needed again; what they lie on is.
    try expect(stood >= ball_places.len);
    try expect(session.procgen.ground.bodyCount(fixture.land) >= ball_places.len);
    // Had the shapes gone with the bodies, each of them would have one made at least.
    try expect(session.procgen.ground.shapes_made - made < ball_places.len);
    const after = session.physics.?.raycast(math.vec3(-120 + 128, 60, 0), down, 200) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(before.point[1], after.point[1], 0.01);
}

/// Balls dropped all over a place where three levels meet, and how many of
/// them went through the ground.
fn fallen(land: []const u8) !usize {
    // The four of the other tests far off, on the way down.
    var fixture = try Fixture.initOn(land, &.{ .{ 150, 150 }, .{ 153, 150 }, .{ 150, 153 }, .{ 153, 153 } });
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    session.world.getComponentMut(fixture.camera, Transform).?.position = math.vec3(10, 75, -6);
    procgen_ops.sync(session);
    const world = &session.procgen.registry.get(fixture.land).?.world;
    const across = 13;
    var balls: [across * across]api.Entity = undefined;
    for (&balls, 0..) |*ball, index| {
        const x = -20 + @as(f32, @floatFromInt(index % across)) * 1.5;
        const z = -18 + @as(f32, @floatFromInt(index / across)) * 1.5;
        var text: [256]u8 = undefined;
        ball.* = try ops.spawn(.{ .name = "Ball", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"RigidBody\":{{\"motion\":\"dynamic\"}},\"Collider\":{{\"shape\":\"sphere\",\"radius\":0.4}}}}", .{ x, world.surfacePoint(.{ x, 0, z })[1] + 1.5, z }) });
    }
    try ops.setPlayState(.playing);
    for (0..90) |_| try ops.step(1);
    var count: usize = 0;
    for (balls) |ball| {
        const at = fixture.at(ball);
        if (at[1] < world.surfacePoint(.{ at[0], 0, at[2] })[1] - 2) count += 1;
    }
    return count;
}

test "voxel_ground: nothing falls through a seamless land where its levels meet" {
    const land =
        \\{"Transform":{"position":[0,0,0]},"TerrainVolume":{"size":[400,80,400],"seed":5,"max_height":22,"resolution":8,"detail":5,"lod_distance":0.8,"seamless":true,"graph":"assets/rolling.gen.json"}}
    ;
    try expectEqual(@as(usize, 0), try fallen(land));
}

// ─── Ground whose numbers change while a game of 1.0.0 plays ───────────────

const season_land =
    \\{{"Transform":{{}},"TerrainVolume":{{"size":[128,32,128],"seed":{d},"max_height":12,"resolution":8,"detail":3,"seamless":false,"graph":"assets/raised.gen.json"}},"Script":{{"path":"scripts/season.lua"}}}}
;
/// Every hill of it, whatever the seed, is in one layer of chunks.
const raised_graph =
    \\{"surface": "raised", "nodes": [
    \\  {"name": "hills", "kind": "fbm", "frequency": 0.06, "octaves": 3},
    \\  {"name": "raised", "kind": "scale", "input": "hills", "factor": 0.5, "offset": 0.5}
    \\]}
;
/// Where the camera of that game is, and a place it sees from afar.
const season_near: f32 = -48;
const season_far: f32 = 48;
/// From here no chunk of that land is near enough to be drawn finely.
const season_away: f32 = 300;

/// A game made with 1.0.0 on ground from `seed`, whose script is `source`.
fn openSeason(seed: i32, source: []const u8) !Fixture {
    var text: [360]u8 = undefined;
    var fixture = try Fixture.initOn(try std.fmt.bufPrint(&text, season_land, .{seed}), &ball_places);
    errdefer fixture.deinit();
    const session = fixture.session;
    try session.project.setManifestKey(allocator, "engine", "\"1.0.0\"");
    try session.project.writeFile("scripts/season.lua", source);
    seasonCamera(&fixture, season_near);
    // A window's first frame builds ground before the first tick.
    session.flushProcgen(null);
    try session.ops().setPlayState(.playing);
    _ = session.pump();
    return fixture;
}

fn seasonCamera(fixture: *Fixture, x: f32) void {
    fixture.session.world.getComponentMut(fixture.camera, Transform).?.position = math.vec3(x, 14, 0);
}

fn seasonPlace(x: f32, index: usize) [2]f32 {
    const aside = [_]f32{ -9, -3, 6 };
    return .{ x + aside[index % 3], aside[index / 3] };
}

/// How high the ground holds a ray up at nine places around `x`.
fn seasonHeights(fixture: *const Fixture, x: f32) ![9]f32 {
    const simulation = fixture.session.physics orelse return error.SkipZigTest;
    var heights: [9]f32 = undefined;
    for (&heights, 0..) |*height, index| {
        const place = seasonPlace(x, index);
        const hit = simulation.raycast(math.vec3(place[0], 60, place[1]), math.vec3(0, -1, 0), 120) orelse return error.NothingSolid;
        height.* = hit.point[1];
    }
    return heights;
}

fn expectHeights(fixture: *const Fixture, x: f32, expected: [9]f32) !void {
    for (try seasonHeights(fixture, x), expected) |height, wanted| try std.testing.expectApproxEqAbs(wanted, height, 0.01);
}

fn expectOther(one: [9]f32, other: [9]f32) !void {
    var most: f32 = 0;
    for (one, other) |here, there| most = @max(most, @abs(here - there));
    try expect(most > 0.5);
}

const Season = struct {
    near: [9]f32,
    far: [9]f32,

    /// The ground from `seed` in a game that leaves it alone.
    fn of(seed: i32) !Season {
        var fixture = try openSeason(seed, "function on_update(self, dt) end");
        defer fixture.deinit();
        try fixture.session.ops().step(5);
        return .{ .near = try seasonHeights(&fixture, season_near), .far = try seasonHeights(&fixture, season_far) };
    }
};

/// Sets `fields` of its ground in the thirtieth tick.
fn seasonScript(comptime fields: []const u8) []const u8 {
    return "function on_update(self, dt)\n  self.state.ticks = (self.state.ticks or 0) + 1\n  if self.state.ticks == 30 then self:set(\"TerrainVolume\", { " ++ fields ++ " }) end\nend\n";
}

test "behaviour ground_made_anew: a script of 1.0.0 that gives its ground another seed changes it but for what is right before the camera, until that has left" {
    const first = try Season.of(5);
    const other = try Season.of(9);
    try expectOther(first.near, other.near);
    try expectOther(first.far, other.far);
    for ([_][]const u8{ seasonScript("seed = 9"), "function on_start(self) self:set(\"TerrainVolume\", { seed = 9 }) end" }) |source| {
        errdefer std.debug.print("with {s}\n", .{source});
        var fixture = try openSeason(5, source);
        defer fixture.deinit();
        const session = fixture.session;
        try session.ops().step(60);
        try expectHeights(&fixture, season_near, first.near);
        try expectHeights(&fixture, season_far, other.far);

        seasonCamera(&fixture, season_away);
        try session.ops().step(5);
        try expectHeights(&fixture, season_near, other.near);
        // It is not kept for nothing.
        try expect(session.procgen.registry.get(fixture.land).?.before == null);
    }

    // An edit of the running game may stay when that stops: then the ground is what it says.
    var fixture = try openSeason(5, "function on_update(self, dt) end");
    defer fixture.deinit();
    const session = fixture.session;
    try session.ops().step(30);
    try session.agentOps().setComponent(.{ .entity = fixture.land, .component = "TerrainVolume", .fields_json = "{\"seed\":9}" });
    try session.ops().step(30);
    try expectHeights(&fixture, season_near, first.near);
    const serial = session.procgen.registry.get(fixture.land).?.serial;
    try session.ops().setPlayState(.stopped);
    _ = session.pump();
    const now = session.procgen.registry.get(fixture.land).?;
    try expect(now.serial == serial and now.before == null);
    try expectHeights(&fixture, season_near, other.near);
}

test "behaviour ground_made_anew: a chunk of the ground before that a game of 1.0.0 digs in is the new one, with the hole" {
    const first = try Season.of(5);
    const other = try Season.of(9);
    // Where the ground before is the higher one: a ray would meet that first.
    var most: usize = 0;
    for (first.near, other.near, 0..) |old, new, index| if (old - new > first.near[most] - other.near[most]) {
        most = index;
    };
    try expect(first.near[most] - other.near[most] > 0.5);
    const place = seasonPlace(season_near, most);
    var fixture = try openSeason(5, seasonScript("seed = 9"));
    defer fixture.deinit();
    const session = fixture.session;
    try session.ops().step(60);
    try expect(procgen_ops.scriptEdit(session, .dig, .{ place[0], other.near[most], place[1] }, 3) != null);
    try session.ops().step(1);
    const dug = (try seasonHeights(&fixture, season_near))[most];
    try expect(dug < other.near[most] - 1 and dug > other.near[most] - 4);
}

test "behaviour ground_made_anew: ground that a script of 1.0.0 gives another size stays under those who stand on it, until the camera has left" {
    const first = try Season.of(5);
    var fixture = try openSeason(5, seasonScript("size = { 96, 32, 96 }"));
    defer fixture.deinit();
    const session = fixture.session;
    try session.ops().step(60);
    try expectHeights(&fixture, season_near, first.near);
    seasonCamera(&fixture, season_away);
    try session.ops().step(5);
    try expect(session.procgen.registry.get(fixture.land).?.before == null);
}

test "behaviour ground_made_anew: a chunk that a game of 1.0.0 had dug in before its script changed the ground is the new one" {
    const first = try Season.of(5);
    var fixture = try openSeason(5, seasonScript("seed = 9"));
    defer fixture.deinit();
    const session = fixture.session;
    try session.ops().step(10);
    const place = seasonPlace(season_near, 4);
    try expect(procgen_ops.scriptEdit(session, .dig, .{ place[0], first.near[4], place[1] }, 2) != null);
    try session.ops().step(50);
    const now = session.procgen.registry.get(fixture.land).?;
    const before = now.before orelse return error.NothingGoesOn;
    const digs = before.world.edits.slice();
    try expect(digs.len == 1 and now.kept.len > 0);
    for (now.kept) |key| try expect(!before.world.editTouches(digs[0], key));
}
