//! The same game on every host (docs/PROCGEN.md → "Collision"): how fast a machine
//! builds what it draws, what it draws, which pictures it takes from elsewhere and where
//! it looks in a pause change neither the ground a game stands on nor the numbers of the
//! bodies that ground stands as. With all of it that can tell one host from another:
//! ground that is one surface over its levels or drawn in bands, a camera that cuts, digs in
//! the middle of a tick, a pause screen behind which a script flies the camera about, and a
//! picture taken before the game begins.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Transform = components.Transform;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Hills of eighty metres down to five.
const rolling_graph =
    \\{"surface": "hills", "nodes": [{"name": "hills", "kind": "fbm", "frequency": 0.012, "octaves": 5}]}
;
const menus =
    \\{"Screens":{"screens":[{"name":"pause","path":"ui/pause.json","show_on_start":false},{"name":"title","path":"ui/title.json","show_on_start":false}]}}
;

/// A menu's script that asks how high the land is, close to the camera and far off.
const asks_lua =
    \\local function height(x, z)
    \\  local hit = zigame.physics.raycast({x = x, y = 100, z = z}, {x = 0, y = -1, z = 0}, 200)
    \\  return hit and hit.point.y or -1000
    \\end
    \\function on_update(self, dt)
    \\  zigame.vars.set("near", height(2, 3))
    \\  zigame.vars.set("far", height(-55, 48))
    \\end
;

/// The height map's samples along a side, one a metre.
const side: u32 = 257;
const map_height: f32 = 40;

/// The map's hills, metres.
fn hillsAt(x: f32, z: f32) f32 {
    return 14 + 4 * @sin(x * 0.05) * @cos(z * 0.07) + 0.4 * @sin(x * 0.31 + 0.4) * @cos(z * 0.23);
}

/// What the balls fall on.
const Land = enum {
    /// A volume half a kilometre wide, one surface over all its levels.
    seamless,
    /// A cave of several levels, set into a height map.
    cave,

    /// The land, and what is set into it.
    fn entities(self: Land) []const []const u8 {
        return switch (self) {
            .seamless => &.{
                \\{"Transform":{"position":[0,0,0]},"TerrainVolume":{"size":[512,128,512],"seed":5,"max_height":14,"resolution":8,"detail":5,"seamless":true,"graph":"assets/rolling.gen.json"}}
            },
            .cave => &.{
                \\{"Transform":{"position":[0,0,0]},"Terrain":{"size":256,"height":40,"heightmap":"land.r16"}}
                ,
                \\{"Transform":{"position":[0,14,0]},"TerrainVolume":{"size":[190,60,190],"resolution":8,"detail":7,"lod_distance":2.5,"cuts_terrain":true}}
            },
        };
    }

    /// Where the camera is on a tick.
    fn camera(self: Land, tick: usize) [3]f32 {
        // It cuts back and forth between a few places, and flies over the cave.
        const cuts = [_][3]f32{ .{ -40, 26, 0 }, .{ 20, 30, 40 }, .{ -40, 26, 0 }, .{ -90, 22, -50 }, .{ -38, 26, 3 } };
        return switch (self) {
            .seamless => cuts[(tick / 12) % cuts.len],
            .cave => .{ -70 + 1.4 * @as(f32, @floatFromInt(tick)), 26, -20 },
        };
    }

    /// Where the pictures from elsewhere are taken.
    fn elsewhere(self: Land) [3]f32 {
        return switch (self) {
            .seamless => .{ 200, 30, 200 },
            .cave => .{ 85, 30, 85 },
        };
    }
};

/// What a host does before each tick of the game.
const Host = enum {
    /// Nothing: a server, a test.
    bare,
    /// A window's frame, on a machine with time for one chunk of the picture in it.
    slow,
    /// One on a machine with time for all of them.
    quick,
    /// Now and then a picture of the land from elsewhere.
    pictures,
    /// A pause in the middle of the game, with a look around.
    paused,
    /// A slow machine whose player has the levels drawn in bands from the twentieth tick on.
    banded,
};

/// What a game could tell after each of its ticks, a number a tick.
const Told = struct {
    /// Which ground stands, and as which bodies.
    ground: std.ArrayList(u64) = .empty,
    /// Where the balls are.
    balls: std.ArrayList(u64) = .empty,
    /// The most pieces of ground that stood at once.
    most: usize = 0,
    /// The game's state at the end, as two machines of a match compare it.
    state: u64 = 0,

    fn deinit(self: *Told) void {
        self.ground.deinit(allocator);
        self.balls.deinit(allocator);
    }

    fn expectSame(self: *const Told, other: *const Told, host: []const u8) !void {
        var ground: usize = 0;
        for (self.ground.items, other.ground.items) |one, two| ground += @intFromBool(one != two);
        var parted: ?usize = null;
        for (self.balls.items, other.balls.items, 0..) |one, two, tick| {
            if (one != two and parted == null) parted = tick;
        }
        errdefer std.debug.print("{s}: other ground on {d} of {d} ticks, and the balls part at {?d}\n", .{ host, ground, self.ground.items.len, parted });
        try expectEqual(@as(usize, 0), ground);
        try expectEqual(@as(?usize, null), parted);
        try expectEqual(self.state, other.state);
    }
};

const Stage = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    camera: api.Entity,
    /// The last of the land's entities: what is dug.
    dug: api.Entity = undefined,
    balls: std.ArrayList(api.Entity) = .empty,

    fn init() !Stage {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "land" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "land", .{ .git = false });
        project.deinit();
        try tmp.dir.createDirPath(std.testing.io, "land/assets");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "land/assets/rolling.gen.json", .data = rolling_graph });
        const samples = try allocator.alloc(u8, @as(usize, side) * side * 2);
        defer allocator.free(samples);
        for (0..side) |row| for (0..side) |column| {
            const height = hillsAt(@as(f32, @floatFromInt(column)) - 128, @as(f32, @floatFromInt(row)) - 128);
            const sample: u16 = @round(height / map_height * 65535);
            std.mem.writeInt(u16, samples[(row * side + column) * 2 ..][0..2], sample, .little);
        };
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "land/assets/land.r16", .data = samples });
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
        return .{ .tmp = tmp, .root = root, .session = session, .camera = camera };
    }

    fn deinit(self: *Stage) void {
        self.balls.deinit(allocator);
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn add(self: *Stage, name: []const u8, components_json: []const u8) !api.Entity {
        return self.session.ops().spawn(.{ .name = name, .components_json = components_json });
    }

    fn lookFrom(self: *Stage, place: [3]f32) void {
        self.session.world.getComponentMut(self.camera, Transform).?.position = math.vec3(place[0], place[1], place[2]);
    }

    fn ball(self: *Stage, place: [3]f32) !void {
        var text: [320]u8 = undefined;
        const entity = try self.add("Ball", try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"RigidBody\":{{\"motion\":\"dynamic\"}},\"Collider\":{{\"shape\":\"sphere\",\"radius\":0.5}}}}", .{ place[0], place[1], place[2] }));
        try self.balls.append(allocator, entity);
    }

    /// Take down what the game could tell after a tick.
    fn tell(self: *Stage, told: *Told) !void {
        var stands: std.ArrayList([2]u64) = .empty;
        defer stands.deinit(allocator);
        var records = self.session.physics.?.backend.three_d.static_meshes.iterator();
        while (records.next()) |entry| try stands.append(allocator, .{ entry.key_ptr.*, @backingInt(entry.value_ptr.id) });
        std.mem.sort([2]u64, stands.items, {}, lowerKey);
        told.most = @max(told.most, stands.items.len);
        try told.ground.append(allocator, std.hash.Wyhash.hash(1, std.mem.sliceAsBytes(stands.items)));
        var hasher = std.hash.Wyhash.init(2);
        for (self.balls.items) |entity| {
            const position = self.session.world.getComponent(entity, Transform).?.position;
            hasher.update(std.mem.asBytes(&[3]f32{ position[0], position[1], position[2] }));
        }
        try told.balls.append(allocator, hasher.final());
    }

    fn lowerKey(_: void, one: [2]u64, other: [2]u64) bool {
        return one[0] < other[0];
    }
};

/// Digs and fills beside the camera in the middle of a tick, as a script does.
const Spade = struct {
    stage: *Stage,
    land: Land,
    random: std.Random.DefaultPrng = .init(3),
    tick: usize = 0,

    fn dig(ctx: *anyopaque, session: *Session) void {
        const self: *Spade = @ptrCast(@alignCast(ctx));
        if (self.tick % 9 != 4) return;
        const random = self.random.random();
        const eye = self.land.camera(self.tick);
        const x = eye[0] + (random.float(f32) - 0.5) * 60;
        const z = eye[2] + (random.float(f32) - 0.5) * 60;
        _ = procgen_ops.scriptEdit(session, if (self.tick % 2 == 0) .dig else .fill, .{ x, groundOf(self.stage, self.land, x, z), z }, 3);
    }
};

/// How high the land is at a place before it is dug.
fn groundOf(stage: *Stage, land: Land, x: f32, z: f32) f32 {
    return switch (land) {
        .seamless => stage.session.procgen.registry.get(stage.dug).?.world.surfacePoint(.{ x, 0, z })[1],
        .cave => hillsAt(x, z),
    };
}

/// What `host` does before a tick.
fn frame(stage: *Stage, land: Land, host: Host, tick: usize) !void {
    const session = stage.session;
    if (session.procgen.registry.get(stage.dug)) |instance| instance.world.options.frame_budget_ms = if (host == .quick) 60 else 0;
    switch (host) {
        .bare => {},
        .slow, .quick => _ = session.pump(),
        .banded => {
            if (tick == 20) session.world.getComponentMut(stage.dug, components.TerrainVolume).?.seamless = false;
            _ = session.pump();
        },
        .pictures => if (tick % 8 == 3) session.flushProcgen(land.elsewhere()),
        .paused => {
            _ = session.pump();
            if (tick != 30) return;
            try session.ops().setPlayState(.paused);
            session.setProcgenFocus(land.elsewhere());
            for (0..20) |_| _ = session.pump();
            session.setProcgenFocus(null);
            try session.ops().setPlayState(.playing);
        },
    }
}

/// The game's own photo mode: its pause screen stops the world, and a script flies the
/// camera about behind it.
fn photograph(stage: *Stage, land: Land, host: Host) !void {
    const ops = stage.session.ops();
    try ops.showScreen(.{ .name = "pause" });
    try expect(stage.session.screens.pausesWorld());
    for (0..30) |index| {
        const angle = @as(f32, @floatFromInt(index)) * 0.06;
        const far = land.elsewhere();
        stage.lookFrom(.{ far[0] - 40 + 20 * @cos(angle), far[1], far[2] - 40 + 20 * @sin(angle) });
        try frame(stage, land, host, 100 + index);
        try ops.step(1);
    }
    try ops.hideScreen(.{ .name = "pause" });
    try expect(!stage.session.screens.pausesWorld());
}

/// Play a hundred ticks as `host` does: balls that fall on the land and roll, digs, and
/// after forty of them the photo mode.
fn play(land: Land, host: Host) !Told {
    var told: Told = .{};
    errdefer told.deinit();
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    for (land.entities()) |text| stage.dug = try stage.add("Land", text);
    _ = try stage.add("Menus", menus);
    procgen_ops.sync(session);
    const apart: [2]f32 = if (land == .seamless) .{ 10, 8 } else .{ 21, 28 };
    for (0..48) |index| {
        const x = (@as(f32, @floatFromInt(index % 8)) - 3.5) * apart[0] - if (land == .seamless) @as(f32, 40) else 0;
        const z = (@as(f32, @floatFromInt(index / 8)) - 2.5) * apart[1];
        try stage.ball(.{ x, groundOf(&stage, land, x, z) + 1.5 + 0.3 * @as(f32, @floatFromInt(index % 5)), z });
    }
    stage.lookFrom(land.camera(0));
    var spade = Spade{ .stage = &stage, .land = land };
    session.after_physics = .{ .ctx = &spade, .call = Spade.dig };
    defer session.after_physics = null;
    try session.ops().setPlayState(.playing);
    for (0..100) |tick| {
        if (tick == 40) try photograph(&stage, land, host);
        stage.lookFrom(land.camera(tick));
        spade.tick = tick;
        try frame(&stage, land, host, tick);
        try session.ops().step(1);
        try stage.tell(&told);
    }
    told.state = session.stateDigest();
    return told;
}

test "ground_hosts: a game on ground that is one surface is the same on a slow machine and a fast one, whatever they draw" {
    var first = try play(.seamless, .bare);
    defer first.deinit();
    try expect(first.most > 10);
    for ([_]Host{ .slow, .quick, .pictures, .paused, .banded }) |host| {
        var other = try play(.seamless, host);
        defer other.deinit();
        try first.expectSame(&other, @tagName(host));
    }
}

test "ground_hosts: and so is one in a cave of several levels that is set into a landscape" {
    var first = try play(.cave, .bare);
    defer first.deinit();
    try expect(first.most > 10);
    for ([_]Host{ .quick, .pictures }) |host| {
        var other = try play(.cave, host);
        defer other.deinit();
        try first.expectSame(&other, @tagName(host));
    }
}

/// What a host has drawn of a game before it begins.
const Drawn = enum { nothing, picture, frames };

/// Play sixty ticks on top of a planet whose origin moves on the first of them.
fn playOnTop(drawn: Drawn) !Told {
    var told: Told = .{};
    errdefer told.deinit();
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    stage.dug = try stage.add("World",
        \\{"Transform":{"position":[0,0,0]},"Planet":{"radius":2000,"seed":7,"max_height":20,"resolution":12,"detail":7,"seamless":false}}
    );
    const origin = try stage.add("Origin", "{\"FloatingOrigin\":{}}");
    procgen_ops.sync(session);
    const world = &session.procgen.registry.get(stage.dug).?.world;
    for (0..64) |index| {
        const ground = world.surfacePoint(.{ (@as(f32, @floatFromInt(index % 8)) - 3.5) * 30, 2000, (@as(f32, @floatFromInt(index / 8)) - 3.5) * 30 });
        // A metre and more over the ground: up is away from the middle.
        const over = 1 + (1.5 + 0.2 * @as(f32, @floatFromInt(index % 5))) / 2000;
        try stage.ball(.{ ground[0] * over, ground[1] * over, ground[2] * over });
    }
    stage.lookFrom(.{ 0, 2030, 0 });
    switch (drawn) {
        .nothing => {},
        .picture => session.flushProcgen(null),
        .frames => for (0..20) |_| {
            _ = session.pump();
        },
    }
    try session.ops().setPlayState(.playing);
    for (0..60) |_| {
        if (drawn == .frames) _ = session.pump();
        try session.ops().step(1);
        try stage.tell(&told);
    }
    try expectEqual(@as(u32, 1), session.world.getComponent(origin, components.FloatingOrigin).?.shifts);
    told.state = session.stateDigest();
    return told;
}

test "ground_hosts: a picture before Play changes nothing of a game whose origin moves on its first tick" {
    var first = try playOnTop(.nothing);
    defer first.deinit();
    try expect(first.most > 10);
    for ([_]Drawn{ .picture, .frames }) |drawn| {
        var other = try playOnTop(drawn);
        defer other.deinit();
        try first.expectSame(&other, @tagName(drawn));
    }
}

test "ground_hosts: a script behind a pausing title finds the ground from the first tick on" {
    for ([_][]const u8{
        \\{"Transform":{"position":[0,0,0]},"Terrain":{"size":160,"height":14,"seed":4}}
        ,
        \\{"Transform":{"position":[0,0,0]},"TerrainVolume":{"size":[160,64,160],"seed":3,"max_height":12,"resolution":12,"detail":4,"seamless":false}}
        ,
        \\{"Transform":{"position":[0,0,0]},"Terrain":{"size":256,"height":40,"heightmap":"land.r16"}}
    }) |land| {
        var stage = try Stage.init();
        defer stage.deinit();
        const session = stage.session;
        try session.project.writeFile("scripts/asks.lua", asks_lua);
        _ = try stage.add("Land", land);
        _ = try stage.add("Menus", menus);
        _ = try stage.add("Heights",
            \\{"Variables":{"vars":[{"name":"near","kind":"number","number":0},{"name":"far","kind":"number","number":0}]}}
        );
        _ = try stage.add("Asks",
            \\{"Script":{"path":"scripts/asks.lua","runs_while_paused":true}}
        );
        stage.lookFrom(.{ 10, 40, 10 });
        try session.ops().setPlayState(.playing);
        try session.ops().showScreen(.{ .name = "title" });
        try expect(session.screens.pausesWorld());
        var first: ?[2]f64 = null;
        // Twelve ticks behind the title, and as many without it.
        for (0..24) |tick| {
            if (tick == 12) try session.ops().hideScreen(.{ .name = "title" });
            try session.ops().step(1);
            var heights: [2]f64 = undefined;
            for (&heights, [_][]const u8{ "near", "far" }) |*height, name| height.* = components.variables_mod.getNumber(&session.world, name) orelse -1000;
            errdefer std.debug.print("{s}\ntick {d}: heights {any}, on the first {any}\n", .{ land, tick, heights, first });
            for (heights) |height| try expect(height > -100 and height != 0);
            if (first == null) first = heights;
            try expectEqual(first.?, heights);
        }
    }
}
