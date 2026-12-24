//! **A hillside with a cave through it** (docs/PROCGEN.md → "A volume set into a
//! height map"): the landscape a volume set into a height map is proved on as a
//! game has it. A meadow, a steep hill, and through the hill a cave: a mouth at the
//! foot of the slope, a passage, a hall with pillars and a hole in its roof, and
//! another mouth in the valley behind. Beside the first mouth stands the rock face
//! of `climb_voxel_fixture.zig`, so the climb is one of the hill's. Pines, boulders
//! and grass grow on it all by rule.
//!
//! Everything is generated, the pictures on the ground too. A metre of the world
//! about the origin is a metre from the foot of the rock face.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const rock_face = @import("climb_voxel_fixture.zig");
const climb = @import("../animation/climb_fixture.zig");
const components = @import("../components/mod.zig");
const edits_mod = @import("../procgen/edits.zig");
const png = @import("../image/png.zig");
const math = @import("../math/vec.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Allocator = std.mem.Allocator;
const EditLog = edits_mod.EditLog;
const Transform = components.Transform;

pub const Options = struct {
    /// Samples a side of the height map, a metre apart.
    side: u32 = 513,
    /// To be looked at: pictures on the ground, grass, a sky.
    dressed: bool = false,
    /// `TerrainVolume.detail` of the cave: 7 is cells of 6 cm where it is finest, 5
    /// of a quarter of a metre.
    detail: u32 = 7,
    /// `TerrainVolume.lod_distance` of it.
    lod_distance: f32 = 1.5,
};

/// Black to white of the map, in metres, and the sample the meadow's level is.
const tall: f32 = 320;
const level_sample: f32 = 8192;
/// Where the terrain stands: the meadow's level is 0.
pub const land_y: f32 = -level_sample / 65535.0 * tall;

/// Where the cave's volume stands, and its size.
pub const cave_at = [3]f32{ -6, 14, 44 };
const cave_size = [3]f32{ 60, 56, 112 };

// ─── The scene ──────────────────────────────────────────────────────────────

/// How far over its feet the middle of the walker is.
pub const walker_middle: f32 = 0.9;

/// The hillside in a Session, with somebody to walk through it.
pub const Scene = struct {
    allocator: Allocator,
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    land: api.Entity,
    cave: api.Entity,
    walker: api.Entity,
    camera: api.Entity,
    /// How far along the way the walker is headed (`wayAt`).
    along: f32 = 0.5,

    pub fn init(allocator: Allocator, options: Options) !Scene {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "hillside" });
        errdefer allocator.free(root);
        const session = try open(allocator, root, options);
        errdefer session.deinit();
        const land = session.findEntityByName("Hillside") orelse return error.NoLand;
        const cave = session.findEntityByName("Cave") orelse return error.NoCave;
        const from = way[0].at;
        var text: [320]u8 = undefined;
        const walker = try session.ops().spawn(.{ .name = "Walker", .components_json = try std.fmt.bufPrint(&text,
            \\{{"Transform":{{"position":[{d},{d},{d}]}},"CharacterBody":{{"radius":0.32,"height":{d},"max_slope_deg":50}}}}
        , .{ from[0], from[1] + walker_middle + 0.1, from[2], 2 * walker_middle }) });
        const camera = session.findEntityByName("Camera") orelse return error.NoCamera;
        var self = Scene{ .allocator = allocator, .tmp = tmp, .root = root, .session = session, .land = land, .cave = cave, .walker = walker, .camera = camera };
        self.follow();
        return self;
    }

    pub fn deinit(self: *Scene) void {
        self.session.deinit();
        self.allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn at(self: *Scene, entity: api.Entity) [3]f32 {
        const position = self.session.world.getComponent(entity, Transform).?.position;
        return .{ position[0], position[1], position[2] };
    }

    /// The camera behind the walker's shoulder.
    pub fn follow(self: *Scene) void {
        const back = wayAt(self.along - 0.6).at;
        const here = self.at(self.walker);
        const ahead = wayAt(self.along + 0.3).at;
        const eye = math.vec3(back[0], here[1] + 1.1, back[2]);
        const sight = math.normalize3(math.vec3(ahead[0], here[1] + 0.6, ahead[2]) - eye);
        const transform = self.session.world.getComponentMut(self.camera, Transform).?;
        transform.position = eye;
        transform.rotation = turnedTo(sight);
    }

    /// One tick on along the way. Answers whether there is any of it left.
    pub fn step(self: *Scene, speed: f32) !bool {
        const last: f32 = @floatFromInt(way.len - 1);
        const here = self.at(self.walker);
        var ahead = wayAt(self.along).at;
        while (self.along < last and @abs(ahead[0] - here[0]) + @abs(ahead[2] - here[2]) < 0.9) {
            self.along = @min(last, self.along + 0.02);
            ahead = wayAt(self.along).at;
        }
        const off = [2]f32{ ahead[0] - here[0], ahead[2] - here[2] };
        const far = @sqrt(off[0] * off[0] + off[1] * off[1]);
        const pace = @min(speed, far * 60) / @max(far, 1e-3);
        _ = self.session.physics.?.move(self.walker, math.vec3(off[0] * pace, 0, off[1] * pace));
        self.follow();
        try self.session.ops().step(1);
        return self.along < last or far > 0.3;
    }
};

/// The hillside as a project in the new folder `root`, open. The caller `deinit`s
/// the Session, and saves the scene if it is to stay.
pub fn open(allocator: Allocator, root: []const u8, options: Options) !*Session {
    {
        var project = try Project.createWithOptions(allocator, root, "empty", "Hillside", .{ .git = false });
        defer project.deinit();
        try write(allocator, &project, options);
        const climber = try climb.climberGlb(allocator);
        defer allocator.free(climber);
        try project.writeFile("assets/climber.glb", climber);
    }
    const session = try Session.open(allocator, std.testing.io, root);
    errdefer session.deinit();
    try session.loadDefaultScene();
    _ = try spawnLand(allocator, session, options);
    _ = try spawnCave(allocator, session, options);
    if (options.dressed) try hangSky(session);
    return session;
}

/// A clear morning, the sun on the side of the hill the way goes in at.
pub fn hangSky(session: *Session) !void {
    for (session.world.entitiesWith(components.LightComponent)) |light| session.world.destroyEntity(light);
    _ = try session.ops().spawn(.{
        .name = "Sun",
        .components_json =
        \\{"Transform":{},"Light":{"kind":"directional","color":[1,0.95,0.86,1],"intensity":3.2,"shadow_cascades":4,"shadow_distance":260}}
        ,
    });
    _ = try session.ops().spawn(.{
        .name = "Sky",
        .components_json =
        \\{"Environment":{"sky":"atmosphere","time_of_day":9.4,"sun_tilt":-42,"fog":"exponential","fog_color":[0.36,0.45,0.58,1],"fog_density":0.0012,"fog_height_falloff":0.004}}
        ,
    });
    const camera = session.findEntityByName("Camera") orelse return error.NoCamera;
    try session.world.setComponent(camera, components.PostProcess, .{ .ssao = 0.8, .ssao_radius = 0.9, .bloom = 0.12, .fxaa = true });
}

/// The rotation of a camera that looks along `sight`.
pub fn turnedTo(sight: math.Vec) math.Vec {
    const turn = std.math.atan2(-sight[0], -sight[2]);
    const lift = std.math.asin(std.math.clamp(sight[1], -1, 1));
    const half_turn = [2]f32{ @sin(turn * 0.5), @cos(turn * 0.5) };
    const half_lift = [2]f32{ @sin(lift * 0.5), @cos(lift * 0.5) };
    return .{ half_turn[1] * half_lift[0], half_turn[0] * half_lift[1], -half_turn[0] * half_lift[0], half_turn[1] * half_lift[1] };
}

pub fn spawnLand(allocator: Allocator, session: *Session, options: Options) !api.Entity {
    const text = try landJson(allocator, options);
    defer allocator.free(text);
    return session.ops().spawn(.{ .name = "Hillside", .components_json = text });
}

pub fn spawnCave(allocator: Allocator, session: *Session, options: Options) !api.Entity {
    const text = try caveJson(allocator, options);
    defer allocator.free(text);
    return session.ops().spawn(.{ .name = "Cave", .components_json = text });
}

// ─── The way through ────────────────────────────────────────────────────────

/// A place on the way through the hill: where one's feet are, and how wide it is.
pub const Stop = struct {
    at: [3]f32,
    radius: f32 = 2.3,
};

/// From the meadow to the valley behind the hill. The first and the last two are
/// out in the open.
pub const way = [_]Stop{
    .{ .at = .{ -17, 0, -16 } },
    .{ .at = .{ -16, 0, -5 } },
    .{ .at = .{ -16, -0.1, 3 }, .radius = 2.4 },
    .{ .at = .{ -15.4, -0.25, 11 }, .radius = 2.1 },
    .{ .at = .{ -13, -0.6, 20 }, .radius = 2.6 },
    .{ .at = .{ -8, -1, 30 }, .radius = 6.4 },
    .{ .at = .{ -1.5, -0.4, 40 }, .radius = 3.2 },
    .{ .at = .{ 4.5, 0.6, 50 }, .radius = 2 },
    .{ .at = .{ 7.5, 1.5, 61 }, .radius = 2.5 },
    .{ .at = .{ 4, 2.1, 72 }, .radius = 2.1 },
    .{ .at = .{ -1, 2.4, 82 }, .radius = 2.5 },
    .{ .at = .{ -3, 2.5, 90 }, .radius = 2.3 },
    .{ .at = .{ -4, 2.5, 100 } },
};
/// Where the hall's roof is open to the sky, and how high the hill is there.
const skylight = [2]f32{ -10.5, 33 };

/// The way at `along`, 0 at its first stop and one more at each after it: a smooth
/// line through all of them.
pub fn wayAt(along: f32) Stop {
    const last: f32 = @floatFromInt(way.len - 1);
    const place = std.math.clamp(along, 0, last);
    const first: usize = @intFromFloat(@min(@floor(place), last - 1));
    const share = place - @as(f32, @floatFromInt(first));
    const before = way[first -| 1];
    const here = way[first];
    const there = way[first + 1];
    const after = way[@min(first + 2, way.len - 1)];
    var out: Stop = undefined;
    for (&out.at, before.at, here.at, there.at, after.at) |*lane, one, two, three, four| lane.* = through(one, two, three, four, share);
    out.radius = through(before.radius, here.radius, there.radius, after.radius, share);
    return out;
}

/// Catmull and Rom's curve through `two` and `three`.
fn through(one: f32, two: f32, three: f32, four: f32, share: f32) f32 {
    const slope = (three - one) * 0.5;
    const slope_after = (four - two) * 0.5;
    const square = share * share;
    const cube = square * share;
    return (2 * cube - 3 * square + 1) * two + (cube - 2 * square + share) * slope + (3 * square - 2 * cube) * three + (cube - square) * slope_after;
}

// ─── The land ───────────────────────────────────────────────────────────────

/// A number from 0 to 1 for a point of a lattice.
fn chance(column: i32, row: i32, seed: u32) f32 {
    var state = @as(u32, @bitCast(column)) *% 0x9E37_79B1 ^ @as(u32, @bitCast(row)) *% 0x85EB_CA77 ^ seed *% 0xC2B2_AE3D;
    state = (state ^ (state >> 15)) *% 0x2C1B_3C6D;
    state = (state ^ (state >> 12)) *% 0x297A_2D39;
    return @as(f32, @floatFromInt((state ^ (state >> 15)) >> 8)) / 16777215.0;
}

/// Noise from -1 to 1 with a bump about every metre, repeating every `period` of
/// them where it isn't 0.
fn noise(x: f32, z: f32, seed: u32, period: i32) f32 {
    const column: i32 = @intFromFloat(@floor(x));
    const row: i32 = @intFromFloat(@floor(z));
    const across = ease(x - @floor(x));
    const down = ease(z - @floor(z));
    var corners: [4]f32 = undefined;
    for (&corners, 0..) |*corner, index| {
        var place = [2]i32{ column + @as(i32, @intCast(index & 1)), row + @as(i32, @intCast(index >> 1)) };
        if (period > 0) for (&place) |*lane| {
            lane.* = @mod(lane.*, period);
        };
        corner.* = chance(place[0], place[1], seed);
    }
    const top = corners[0] + (corners[1] - corners[0]) * across;
    const bottom = corners[2] + (corners[3] - corners[2]) * across;
    return (top + (bottom - top) * down) * 2 - 1;
}

/// Noise with finer noise on it, `octaves` in all.
fn rough(x: f32, z: f32, seed: u32, octaves: u32) f32 {
    var sum: f32 = 0;
    var share: f32 = 0.55;
    var wide: f32 = 1;
    for (0..octaves) |octave| {
        sum += noise(x * wide, z * wide, seed + @as(u32, @intCast(octave)), 0) * share;
        share *= 0.5;
        wide *= 2.03;
    }
    return sum;
}

fn ease(share: f32) f32 {
    const held = std.math.clamp(share, 0, 1);
    return held * held * (3 - 2 * held);
}

fn towards(from: f32, to: f32, share: f32) f32 {
    return from + (to - from) * share;
}

/// How high the land is at a place, in metres over the meadow's level.
pub fn landAt(x: f32, z: f32) f32 {
    // The meadow, and the valley behind the hill a little higher.
    var high = 1.5 * rough(x / 61, z / 61, 11, 3) + 2.5 * ease((z - 40) / 45);
    // The hill lies across the valley, steepest at its foot.
    const crest = 41 + 7 * noise(x / 90 + 0.13, 4.2, 23, 0) * ease(@abs(x + 6) / 60);
    const wide: f32 = if (z < crest) 40 else 46;
    const share = 1 - @abs(z - crest) / wide;
    if (share > 0) {
        const long = ease((230 - @abs(x)) / 150);
        const peak = 34 + 9 * noise(x / 70 + 0.4, 9.1, 29, 0);
        const flank = @sin(share * std.math.pi / 2.0);
        // Ribs of rock down its sides.
        const ribs = (1 - @abs(noise(x / 11, z / 26, 31, 0))) * 3.2 * share * (1 - share) * 4;
        high += (peak * flank + ribs - 1.2 * share) * long;
    }
    // Mountains stand around it all.
    const away = @sqrt(x * x + (z - 40) * (z - 40));
    const far = ease((away - 260) / 420);
    if (far > 0) {
        const ridge = 1 - @abs(rough(x / 260 + 3.7, z / 260 + 1.9, 41, 5)) * 1.7;
        high += far * (70 + 150 * ridge * ridge);
    }
    // Trodden ground before both mouths.
    for ([_][2]usize{ .{ 0, 2 }, .{ way.len - 3, way.len - 1 } }) |ends| {
        for (ends[0]..ends[1]) |index| {
            const near = nearestOn(way[index].at, way[index + 1].at, x, z);
            // Beside the hill it gives way to it at once, and in it there is none.
            const into: ?f32 = if (index == 1) near.share else if (index == way.len - 3) 1 - near.share else null;
            const keep = 1 - ease((near.away - 2.2) / @as(f32, if (into != null) 2.5 else 7));
            high = towards(high, near.height, if (into) |deep| @min(keep, 1 - ease(deep * 1.6 - 0.3)) else keep);
        }
    }
    // Level before the rock face, and a bank behind it as high as its ledge.
    const beside = 1 - ease((@abs(x) - 1.6) / 4);
    if (beside > 0 and z > -8 and z < 6) {
        const bank = std.math.clamp((z - 1) * 1.36, 0, 4.2);
        high = towards(high, bank, beside * ease((z + 8) / 5) * (1 - ease((z - 3) / 3)));
    }
    return high;
}

const Near = struct { away: f32, height: f32, share: f32 };

/// The nearest point of the line from `from` to `to` seen from above.
fn nearestOn(from: [3]f32, to: [3]f32, x: f32, z: f32) Near {
    const along = [2]f32{ to[0] - from[0], to[2] - from[2] };
    const share = std.math.clamp(((x - from[0]) * along[0] + (z - from[2]) * along[1]) / (along[0] * along[0] + along[1] * along[1]), 0, 1);
    const off = [2]f32{ x - from[0] - along[0] * share, z - from[2] - along[1] * share };
    return .{ .away = @sqrt(off[0] * off[0] + off[1] * off[1]), .height = towards(from[1], to[1], share), .share = share };
}

// ─── The cave ───────────────────────────────────────────────────────────────

/// Everything dug and piled up, in the volume's own space. Caller `deinit`s.
pub fn caveLog(allocator: Allocator) !EditLog {
    var log = EditLog.init(allocator);
    errdefer log.deinit();
    var random = std.Random.DefaultPrng.init(0xCA7E);
    const draw = random.random();
    // The passage: spheres every half a metre, three side by side with their lowest
    // points level, so that its floor is wide.
    const steps = (way.len - 1) * 16;
    for (0..steps + 1) |step| {
        const along = @as(f32, @floatFromInt(step)) / 16;
        const stop = wayAt(along);
        if (!within(stop.at[2])) continue;
        const beside = besideAt(along);
        for ([_]f32{ 0, -0.5, 0.5 }) |hand| {
            const radius = stop.radius * @as(f32, if (hand == 0) 1 else 0.72);
            const out = hand * stop.radius;
            try dig(&log, .{ stop.at[0] + beside[0] * out, stop.at[1] + radius, stop.at[2] + beside[1] * out }, radius);
        }
    }
    // Water hollowed its walls and its roof, pocket beside pocket with an edge
    // between them, and left its floor.
    for (0..steps * 5) |step| {
        const along = @as(f32, @floatFromInt(step)) / 80;
        const stop = wayAt(along);
        const size = (0.2 + 0.3 * draw.float(f32)) * @min(stop.radius, 4);
        const share = draw.float(f32);
        const hand: f32 = if (draw.boolean()) 1 else -1;
        const depth = 0.25 + 0.35 * draw.float(f32);
        if (!within(stop.at[2]) or stop.at[2] < 4 or stop.at[2] > 85) continue;
        const reach = 1.1 * stop.radius - (1 - depth) * size;
        // From straight down to straight up, from where it clears the floor on.
        const lowest = std.math.acos(std.math.clamp((stop.radius - size - 0.35) / reach, -1, 1));
        const turn = lowest + (std.math.pi - lowest) * share;
        const beside = besideAt(along);
        const out = hand * @sin(turn) * reach;
        try dig(&log, .{ stop.at[0] + beside[0] * out, stop.at[1] + stop.radius - @cos(turn) * reach, stop.at[2] + beside[1] * out }, size);
    }
    // Stones that fell lie along its walls, and stone grows from its roof.
    for (0..steps) |step| {
        const along = @as(f32, @floatFromInt(step)) / 16 + 0.03;
        const stop = wayAt(along);
        const size = 0.16 + 0.34 * draw.float(f32) * draw.float(f32);
        const hand: f32 = if (draw.boolean()) 1 else -1;
        const share = draw.float(f32);
        if (stop.at[2] < 5 or stop.at[2] > 84) continue;
        const beside = besideAt(along);
        const out = hand * stop.radius * (0.82 + 0.12 * share);
        try fill(&log, .{ stop.at[0] + beside[0] * out, stop.at[1] + 0.1 + 0.02 * stop.radius, stop.at[2] + beside[1] * out }, size);
        if (step % 3 != 0 or stop.radius > 4) continue;
        const aside = (share - 0.5) * stop.radius;
        const roof = stop.at[1] + stop.radius + @sqrt(stop.radius * stop.radius - aside * aside);
        try hang(&log, .{ stop.at[0] + beside[0] * aside, roof + 0.25, stop.at[2] + beside[1] * aside }, 0.5 + 0.7 * size, 0.13);
    }
    const hall = way[5];
    for (0..26) |_| {
        const turn = draw.float(f32) * 2 * std.math.pi;
        const away = @sqrt(draw.float(f32)) * 5.2;
        const long = 0.8 + 2.4 * draw.float(f32) * draw.float(f32);
        const at = [2]f32{ hall.at[0] + away * @cos(turn), hall.at[2] + away * @sin(turn) };
        const hole = [2]f32{ at[0] - skylight[0], at[1] - skylight[1] };
        if (hole[0] * hole[0] + hole[1] * hole[1] < 9) continue;
        try hang(&log, .{ at[0], hall.at[1] + hall.radius + @sqrt(hall.radius * hall.radius - away * away) + 0.5, at[1] }, long + 0.5, 0.12 + 0.13 * long);
    }
    // Pillars in the hall.
    for ([_][3]f32{ .{ -12.6, 29.5, 0.85 }, .{ -4.4, 33.5, 0.7 }, .{ -7.2, 25.2, 0.55 } }) |pillar| {
        for (0..22) |index| {
            const up = @as(f32, @floatFromInt(index)) * 0.62 - 1;
            // Wide where it meets the floor and the roof.
            const waist = 1 + 0.9 * @abs(up / 5.6 - 0.9);
            try fill(&log, .{ pillar[0] + 0.25 * @sin(up * 1.3 + pillar[1]), up, pillar[1] + 0.2 * @cos(up * 1.7) }, pillar[2] * waist);
        }
    }
    // The hole in its roof.
    var up: f32 = 9;
    while (up < 40) : (up += 0.8) {
        try dig(&log, .{ skylight[0] + 0.35 * @sin(up * 0.6), up, skylight[1] + 0.03 * up }, 1.7 + 0.25 * @sin(up * 1.1));
    }
    // The rock face.
    var face = try rock_face.rockLog(allocator);
    defer face.deinit();
    for (face.slice()) |edit| {
        var moved = edit;
        for (&moved.center, cave_at) |*lane, from| lane.* -= from;
        try log.append(moved);
    }
    return log;
}

/// Inside the hill, or at a mouth: out in the open there is nothing to dig.
fn within(z: f32) bool {
    return z > 0.5 and z < 90;
}

/// Which way is across the way there, seen from above.
fn besideAt(along: f32) [2]f32 {
    const before = wayAt(along - 0.05).at;
    const after = wayAt(along + 0.05).at;
    const ahead = [2]f32{ after[0] - before[0], after[2] - before[2] };
    const long = @sqrt(ahead[0] * ahead[0] + ahead[1] * ahead[1]);
    return .{ ahead[1] / long, -ahead[0] / long };
}

/// Stone hanging `long` metres down from `from`, `radius` round where it begins.
fn hang(log: *EditLog, from: [3]f32, long: f32, radius: f32) !void {
    for (0..12) |index| {
        const share = @as(f32, @floatFromInt(index)) / 11;
        try fill(log, .{ from[0], from[1] - long * share, from[2] }, radius * (1 - share) + 0.05);
    }
}

fn dig(log: *EditLog, at: [3]f32, radius: f32) !void {
    try log.append(.{ .op = .dig, .shape = .sphere, .center = local(at), .radius = radius });
}

fn fill(log: *EditLog, at: [3]f32, radius: f32) !void {
    try log.append(.{ .op = .fill, .shape = .sphere, .center = local(at), .radius = radius });
}

/// A place of the world in the volume's own space.
pub fn local(at: [3]f32) [3]f32 {
    return .{ at[0] - cave_at[0], at[1] - cave_at[1], at[2] - cave_at[2] };
}

// ─── The project's files ────────────────────────────────────────────────────

/// Write the land, the cave and what is on the ground into `project`.
pub fn write(allocator: Allocator, project: *const Project, options: Options) !void {
    const side = options.side;
    const bytes = try allocator.alloc(u8, @as(usize, side) * side * 2);
    defer allocator.free(bytes);
    const half = @as(f32, @floatFromInt(side - 1)) * 0.5;
    for (0..side) |row| for (0..side) |column| {
        const high = landAt(@as(f32, @floatFromInt(column)) - half, @as(f32, @floatFromInt(row)) - half);
        const sample: u16 = @intFromFloat(@round(std.math.clamp(level_sample + high / tall * 65535, 0, 65535)));
        std.mem.writeInt(u16, bytes[(row * side + column) * 2 ..][0..2], sample, .little);
    };
    try project.writeFile("assets/hillside.r16", bytes);
    var log = try caveLog(allocator);
    defer log.deinit();
    const text = try log.toJson(allocator);
    defer allocator.free(text);
    try project.writeFile("assets/cave.edits.json", text);
    try writeMask(allocator, project, options);
    if (options.dressed) try writeDress(allocator, project);
}

/// The land's components. Caller frees.
pub fn landJson(allocator: Allocator, options: Options) ![]u8 {
    const dressed = options.dressed;
    return std.fmt.allocPrint(allocator,
        \\{{"Transform":{{"position":[0,{d},0]}},
        \\"Terrain":{{"heightmap":"hillside.r16","size":{d},"height":{d},"material":"{s}"}},
        \\"TerrainMaterials":{{"materials":[
        \\{{"material":"{s}","tile":3.2,"slope_max":38,"slope_blend":9}},
        \\{{"material":"{s}","tile":4.5,"slope_min":37,"slope_blend":8}}{s}]}},
        \\"TerrainScatter":{{"rules":[
        \\{{"mesh":"cone","material":"{s}","density":0.016,"spacing":5,"slope_max":33,"on_material":1,"mask":"assets/path_mask.png","mask_channel":"green","scale":[3.1,9.5,3.1],"scale_jitter":0.35,"sink":0.3,"draw_distance":900,"seed":4,"solid":"trunk","trunk_width":0.5}},
        \\{{"mesh":"cone","material":"{s}","density":0.008,"spacing":4,"slope_max":36,"on_material":1,"mask":"assets/path_mask.png","mask_channel":"green","scale":[2,4.4,2],"scale_jitter":0.4,"sink":0.2,"draw_distance":600,"seed":9,"solid":"trunk","trunk_width":0.3}},
        \\{{"mesh":"sphere","material":"{s}","density":0.006,"spacing":4,"slope_max":46,"mask":"assets/path_mask.png","mask_channel":"blue","scale":[1.7,1.1,1.4],"scale_jitter":0.6,"sink":0.3,"tilt":0.6,"draw_distance":500,"seed":2,"solid":"whole"}}{s}]}}}}
    , .{
        land_y,
        options.side - 1,
        tall,
        if (dressed) "assets/materials/grass.json" else "#5d7a45",
        if (dressed) "assets/materials/grass.json" else "#5d7a45",
        if (dressed) "assets/materials/rock.json" else "#77736b",
        if (dressed) ",\n{\"material\":\"assets/materials/path.json\",\"tile\":2.4,\"mask\":\"assets/path_mask.png\"}" else "",
        if (dressed) "assets/materials/needles.json" else "#0b1c0a",
        if (dressed) "assets/materials/needles.json" else "#16300c",
        if (dressed) "assets/materials/rock.json" else "#77736b",
        if (dressed)
            \\,
            \\{"mesh":"cone","material":"#1f3309","density":8,"slope_max":36,"on_material":1,"scale":[0.022,0.19,0.022],"scale_jitter":0.7,"tilt":0.2,"draw_distance":32,"cast_shadows":false,"seed":12},
            \\{"mesh":"cone","material":"#2c4210","density":8,"slope_max":36,"on_material":1,"scale":[0.018,0.24,0.018],"scale_jitter":0.7,"tilt":0.2,"draw_distance":26,"cast_shadows":false,"seed":13},
            \\{"mesh":"cone","material":"#46430f","density":4,"slope_max":36,"on_material":1,"scale":[0.016,0.3,0.016],"scale_jitter":0.6,"tilt":0.2,"draw_distance":22,"cast_shadows":false,"seed":15}
        else
            "",
    });
}

/// The cave's. Caller frees.
pub fn caveJson(allocator: Allocator, options: Options) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\{{"Transform":{{"position":[{d},{d},{d}]}},
        \\"TerrainVolume":{{"size":[{d},{d},{d}],"resolution":16,"detail":{d},"lod_distance":{d},"cuts_terrain":true,"material":"{s}","edits":"assets/cave.edits.json"}}}}
    , .{ cave_at[0], cave_at[1], cave_at[2], cave_size[0], cave_size[1], cave_size[2], options.detail, options.lod_distance, if (options.dressed) "assets/materials/rock.json" else "#77736b" });
}

// ─── What it wears ──────────────────────────────────────────────────────────

const picture_side = 1024;

const Look = struct {
    name: []const u8,
    /// Dark and light, and what is mixed into some of it.
    dark: [3]f32,
    light: [3]f32,
    third: [3]f32,
    roughness: f32,
    /// How steep its bumps are.
    bumps: f32,
    /// How often it goes round a tree and up it; the ground says its own.
    often: [2]f32 = .{ 1, 1 },
};

const looks = [_]Look{
    .{ .name = "grass", .dark = .{ 58, 74, 32 }, .light = .{ 112, 128, 60 }, .third = .{ 128, 118, 70 }, .roughness = 0.95, .bumps = 5 },
    .{ .name = "rock", .dark = .{ 74, 70, 65 }, .light = .{ 148, 142, 132 }, .third = .{ 120, 104, 84 }, .roughness = 0.88, .bumps = 12 },
    .{ .name = "path", .dark = .{ 96, 82, 62 }, .light = .{ 164, 146, 116 }, .third = .{ 138, 132, 122 }, .roughness = 0.92, .bumps = 6 },
    .{ .name = "needles", .dark = .{ 20, 32, 20 }, .light = .{ 74, 98, 56 }, .third = .{ 88, 94, 46 }, .roughness = 1, .bumps = 7, .often = .{ 3, 2 } },
};

/// Pictures that repeat, each with its bumps.
fn writeDress(allocator: Allocator, project: *const Project) !void {
    const count = picture_side * picture_side;
    const heights = try allocator.alloc(f32, count);
    defer allocator.free(heights);
    const rgba = try allocator.alloc(u8, count * 4);
    defer allocator.free(rgba);
    for (looks, 0..) |look, which| {
        const seed: u32 = @intCast(100 + which * 20);
        if (which == 0) layBlades(heights, seed);
        for (0..picture_side) |row| for (0..picture_side) |column| {
            const place = [2]f32{ @as(f32, @floatFromInt(column)) / picture_side, @as(f32, @floatFromInt(row)) / picture_side };
            const index = row * picture_side + column;
            const high = switch (which) {
                0 => heights[index],
                // Cracks along the creases of two noises, over broad steps.
                1 => blk: {
                    const crease = @abs(repeating(place, 5, seed, 4));
                    const other = @abs(repeating(place, 11, seed + 9, 3));
                    break :blk 0.25 + 0.75 * @min(1, crease * 3.2) * (0.55 + 0.45 * @min(1, other * 2.6)) + 0.2 * repeating(place, 32, seed + 5, 4);
                },
                // Pebbles.
                2 => 0.35 + 0.65 * pebbles(place, 26, seed) + 0.1 * repeating(place, 48, seed + 3, 2),
                // Boughs over each other, dark under each one's ragged edge.
                else => blk: {
                    const bough = place[1] * 5 + 0.5 * repeating(place, 9, seed, 4) + 0.1 * noise(place[0] * 128, place[1] * 16, seed + 5, 16);
                    break :blk 0.1 + 0.9 * (bough - @floor(bough)) * (0.7 + 0.3 * noise(place[0] * 256, place[1] * 32, seed + 6, 32));
                },
            };
            heights[index] = high;
            const patch = ease(0.5 + 1.2 * repeating(place, 4, seed + 13, 3));
            const bright = std.math.clamp(high, 0, 1);
            for (0..3) |lane| {
                const base = towards(look.dark[lane], look.light[lane], bright);
                rgba[index * 4 + lane] = @intFromFloat(std.math.clamp(towards(base, look.third[lane] * (0.6 + 0.5 * bright), patch * 0.45), 0, 255));
            }
            rgba[index * 4 + 3] = 255;
        };
        try writePicture(allocator, project, look.name, "", picture_side, rgba);
        for (0..picture_side) |row| for (0..picture_side) |column| {
            const right = heights[row * picture_side + (column + 1) % picture_side] - heights[row * picture_side + (column + picture_side - 1) % picture_side];
            const below = heights[(row + 1) % picture_side * picture_side + column] - heights[(row + picture_side - 1) % picture_side * picture_side + column];
            // Green is up the picture.
            const lean: [4]f32 = math.normalize3(math.vec3(-right * look.bumps * 0.5, below * look.bumps * 0.5, 1));
            const index = (row * picture_side + column) * 4;
            for (0..3) |lane| rgba[index + lane] = @intFromFloat(@round((lean[lane] * 0.5 + 0.5) * 255));
        };
        try writePicture(allocator, project, look.name, "_normal", picture_side, rgba);
        var text: [256]u8 = undefined;
        var path: [64]u8 = undefined;
        try project.writeFile(
            try std.fmt.bufPrint(&path, "assets/materials/{s}.json", .{look.name}),
            try std.fmt.bufPrint(&text, "{{\"roughness\":{d},\"uv_scale\":[{d},{d}],\"base_color_texture\":\"assets/{s}.png\",\"normal_texture\":\"assets/{s}_normal.png\"}}", .{ look.roughness, look.often[0], look.often[1], look.name, look.name }),
        );
    }
}

/// Blades of grass over each other, as seen from above: how high each point lies.
fn layBlades(heights: []f32, seed: u32) void {
    @memset(heights, 0.1);
    for (0..24_000) |count| {
        const blade: i32 = @intCast(count);
        const long = 24 + 44 * chance(blade, 1, seed);
        const lies = 0.4 + 0.6 * chance(blade, 2, seed);
        const bend = 0.04 * (chance(blade, 3, seed) - 0.5);
        var turn = std.math.tau * chance(blade, 4, seed);
        var at = [2]f32{ picture_side * chance(blade, 5, seed), picture_side * chance(blade, 6, seed) };
        var gone: f32 = 0;
        while (gone < long) : (gone += 1) {
            const sight = [2]f32{ @cos(turn), @sin(turn) };
            // Its root is in the dark, and it ends in a point.
            const high = lies * (0.35 + 0.65 * gone / long);
            const wide = 2.4 * (1 - gone / long) + 0.6;
            var off: f32 = -2;
            while (off <= 2) : (off += 1) {
                if (@abs(off) > wide) continue;
                const column: usize = @intFromFloat(@mod(at[0] - sight[1] * off, picture_side));
                const row: usize = @intFromFloat(@mod(at[1] + sight[0] * off, picture_side));
                const height = &heights[row % picture_side * picture_side + column % picture_side];
                height.* = @max(height.*, high * (1 - 0.12 * @abs(off)));
            }
            at = .{ at[0] + sight[0], at[1] + sight[1] };
            turn += bend;
        }
    }
}

/// Where the path is, in red; where trees stand clear of it and of the mouths, in
/// green, and boulders in blue. A pixel a metre.
fn writeMask(allocator: Allocator, project: *const Project, options: Options) !void {
    const wide = options.side - 1;
    const mask = try allocator.alloc(u8, @as(usize, wide) * wide * 4);
    defer allocator.free(mask);
    const half = @as(f32, @floatFromInt(wide)) * 0.5;
    for (0..wide) |row| for (0..wide) |column| {
        const x = @as(f32, @floatFromInt(column)) + 0.5 - half;
        const z = @as(f32, @floatFromInt(row)) + 0.5 - half;
        var away: f32 = 1000;
        for ([_][2]usize{ .{ 0, 2 }, .{ way.len - 3, way.len - 1 } }) |ends| {
            for (ends[0]..ends[1]) |index| away = @min(away, nearestOn(way[index].at, way[index + 1].at, x, z).away);
        }
        // It winds off into the meadow, and into the valley.
        if (z < -16) away = @min(away, @abs(x + 17 - 9 * @sin((z + 16) / 31)));
        if (z > 100) away = @min(away, @abs(x + 4 + 12 * @sin((z - 100) / 37)));
        if (z > 0.5 and z < 87) away = 1000;
        var clear: f32 = 1000;
        for ([_]Stop{ way[2], way[way.len - 2] }) |mouth| clear = @min(clear, @sqrt((mouth.at[0] - x) * (mouth.at[0] - x) + (mouth.at[2] - z) * (mouth.at[2] - z)));
        const shades = [3]f32{
            1 - ease((away + 0.7 * noise(x / 1.7, z / 1.7, 77, 0) - 0.7) / 1.6),
            ease((@min(away - 6, clear - 17) + 3 * noise(x / 9, z / 9, 78, 0)) / 3),
            ease(@min(away - 2.5, clear - 5)),
        };
        const pixel = mask[(row * wide + column) * 4 ..][0..4];
        for (pixel[0..3], shades) |*lane, shade| lane.* = @intFromFloat(255 * shade);
        pixel[3] = 255;
    };
    try writePicture(allocator, project, "path", "_mask", wide, mask);
}

fn writePicture(allocator: Allocator, project: *const Project, name: []const u8, more: []const u8, side: u32, rgba: []const u8) !void {
    const bytes = try png.encodeRgba(allocator, side, side, rgba);
    defer allocator.free(bytes);
    var path: [64]u8 = undefined;
    try project.writeFile(try std.fmt.bufPrint(&path, "assets/{s}{s}.png", .{ name, more }), bytes);
}

/// `rough`, repeating where a picture does: `knots` bumps along each side.
fn repeating(place: [2]f32, knots: i32, seed: u32, octaves: u32) f32 {
    var sum: f32 = 0;
    var share: f32 = 0.55;
    var count = knots;
    for (0..octaves) |octave| {
        const wide: f32 = @floatFromInt(count);
        sum += noise(place[0] * wide, place[1] * wide, seed + @as(u32, @intCast(octave)), count) * share;
        share *= 0.5;
        count *= 2;
    }
    return sum;
}

/// Round stones, `knots` along each side: 1 on the top of one, 0 between them.
fn pebbles(place: [2]f32, knots: i32, seed: u32) f32 {
    const wide: f32 = @floatFromInt(knots);
    const x = place[0] * wide;
    const z = place[1] * wide;
    const column: i32 = @intFromFloat(@floor(x));
    const row: i32 = @intFromFloat(@floor(z));
    var nearest: f32 = 4;
    for (0..9) |index| {
        const cell = [2]i32{ column + @as(i32, @intCast(index % 3)) - 1, row + @as(i32, @intCast(index / 3)) - 1 };
        const held = [2]i32{ @mod(cell[0], knots), @mod(cell[1], knots) };
        const middle = [2]f32{ @as(f32, @floatFromInt(cell[0])) + chance(held[0], held[1], seed), @as(f32, @floatFromInt(cell[1])) + chance(held[0], held[1], seed + 1) };
        const size = 0.55 + 0.45 * chance(held[0], held[1], seed + 2);
        const off = [2]f32{ x - middle[0], z - middle[1] };
        nearest = @min(nearest, (off[0] * off[0] + off[1] * off[1]) / (size * size));
    }
    return @sqrt(@max(0, 1 - nearest * 1.6));
}
