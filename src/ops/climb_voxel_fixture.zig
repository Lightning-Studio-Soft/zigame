//! **The climber's cliff as voxel rock** (docs/RENDERING.md → "Limb IK"): a
//! `TerrainVolume` whose edit log piles up a wall of boulders that leans out as
//! the cliff of `animation/climb_fixture.zig` does, with a knob where each of
//! its holds is and hollows in the ledge and the floor. The route of
//! `animation/climb_route.zig` is climbed on it unchanged; what the climber
//! touches is what the mesher makes of the log in cells of 6.6 cm, so no hold, no
//! edge and no face is quite where the log says.
//!
//! `Run` plays it through a Session: every ray limb IK casts is Jolt's against
//! the chunks that stand, a camera swings around the climber at 2.5 to 6 m, so
//! the levels of the rock around it keep changing, and how deep a limb is in the
//! rock is measured against the triangles that are solid on that very tick
//! (`SolidRock`).
const std = @import("std");
const ops_mod = @import("ops.zig");
const api = @import("api.zig");
const components = @import("../components/mod.zig");
const climb = @import("../animation/climb_fixture.zig");
const route = @import("../animation/climb_route.zig");
const chunk_join = @import("../procgen/chunk_join.zig");
const chunk_world = @import("../procgen/chunk_world.zig");
const edits_mod = @import("../procgen/edits.zig");
const planet = @import("../procgen/planet.zig");
const math = @import("../math/vec.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Allocator = std.mem.Allocator;
const Edit = edits_mod.Edit;
const EditLog = edits_mod.EditLog;

/// The tick, seconds.
pub const dt: f32 = 1.0 / 60.0;

// ─── The rock ───────────────────────────────────────────────────────────────

/// How far apart the boulders of the face are, and how big.
const boulder_step: f32 = 0.24;
const boulder: f32 = 0.45;
/// Where the strip along the ledge's edge begins, which leans out furthest.
const strip_from: f32 = 2.24;
/// A knob's half sizes: 15 cm across, 9 cm high, 12 cm deep, 8 of them out of the
/// face.
const knob_half = [3]f32{ 0.075, 0.045, 0.06 };
const knob_out: f32 = 0.08;
/// How far in front of the face the route's ray meets a knob's top: the mesher
/// rounds the corner between the two.
const knob_tread: f32 = 0.035;
/// How high a foot steps: over the unevenness of the ledge's edge.
const foot_step: f32 = 0.16;
/// How far a hollow of the ground curves: a foot is stiff, and 22 cm long.
const hollow: f32 = 3;
/// And the saddle in the ledge's edge.
const saddle: f32 = 2;

/// How far out the ledge's edge is, before the mesher rounds it.
pub fn lipZ(x: f32) ?f32 {
    if (!(@abs(x) <= climb.half_width)) return null;
    return climb.faceZ(x, stripMiddle());
}

fn stripMiddle() f32 {
    return (strip_from + climb.height) * 0.5;
}

/// The log of the rock. Caller `deinit`s.
pub fn rockLog(allocator: Allocator) !EditLog {
    var log = EditLog.init(allocator);
    errdefer log.deinit();
    const height = climb.height;
    // Hollows a couple of centimetres deep in the floor: nothing to stand on is
    // level. The rock stands on what they leave.
    for ([_][3]f32{ .{ -0.1, -0.02, 0.16 }, .{ 0.2, -0.015, 0.26 } }) |low| {
        try log.append(ball(.dig, .{ low[0], low[1] + hollow, low[2] }, hollow));
    }
    // What the face is the front of, 2 cm higher than the climber's ledge is.
    const inner = height + 0.02;
    try log.append(box(.fill, .{ 0, inner * 0.5 - 0.2, 1.85 }, .{ 1.3, inner * 0.5 + 0.2, 1.05 }));
    // Boulders side by side, each as far out as the cliff's face is there.
    var row: usize = 0;
    var up: f32 = 0;
    while (up < strip_from) : (up += boulder_step) {
        // The highest ones stay under the ledge.
        const radius = @min(boulder, height - 0.05 - up);
        var across: f32 = -1.2 + if (row % 2 == 1) boulder_step * 0.5 else 0;
        while (across <= 1.2) : (across += boulder_step) {
            try log.append(ball(.fill, .{ across, up, climb.faceZ(across, up) + radius }, radius));
        }
        row += 1;
    }
    // The strip under the ledge's edge.
    var across: f32 = -1.2;
    while (across <= 1.2) : (across += boulder_step) {
        try log.append(box(.fill, .{ across, (strip_from + inner) * 0.5, climb.faceZ(across, stripMiddle()) + 0.3 }, .{ boulder_step * 0.55, (inner - strip_from) * 0.5, 0.3 }));
    }
    for (climb.holds) |hold| {
        // Its top is where the route's ray, coming down and in at 45 degrees,
        // is still in front of the face.
        const aimed = climb.holdTopAt(hold, 0.45).point;
        const face = climb.faceZ(hold.x, hold.y);
        const top = aimed[1] + @max(0, aimed[2] - (face - knob_tread));
        try log.append(box(.fill, .{ hold.x, top - knob_half[1], face - knob_out + knob_half[2] }, knob_half));
    }
    // Its edge is worn down where the climber comes over it, and the ledge has a
    // hollow and a rise behind that.
    try log.append(ball(.dig, .{ 0, height - 0.01 + saddle, 0.36 }, saddle));
    try log.append(ball(.dig, .{ -0.13, inner - 0.015 + hollow, 0.9 }, hollow));
    try log.append(ball(.fill, .{ 0.05, inner + 0.02 - 0.5, 1.05 }, 0.5));
    return log;
}

fn box(op: edits_mod.Op, center: [3]f32, half: [3]f32) Edit {
    return .{ .op = op, .shape = .box, .center = center, .half_extents = half };
}

fn ball(op: edits_mod.Op, center: [3]f32, radius: f32) Edit {
    return .{ .op = op, .shape = .sphere, .center = center, .radius = radius };
}

/// Level ground at 0, for the log to pile up on.
const floor_graph =
    \\{"surface": "floor", "materials": ["#6f6a63"], "nodes": [{"name": "floor", "kind": "constant", "value": 0}]}
;
/// The volume: cells of 6.6 cm where it is finest.
const rock_json =
    \\{"Transform":{},"TerrainVolume":{"size":[16,16,16],"resolution":16,"detail":4,"max_height":4,"seamless":true,"graph":"assets/floor.gen.json","edits":"assets/rock.edits.json"}}
;

// ─── The run ────────────────────────────────────────────────────────────────

/// Whose rock it is: this file's own volume, or a landscape with `rockLog` in it.
/// The foot of the rock is the world's origin.
pub const Stand = struct {
    /// Write what it is made of into the project.
    write: *const fn (allocator: Allocator, project: *const Project) anyerror!void = writeRock,
    /// Put it into the scene. Answers the entity whose ground is climbed.
    spawn: *const fn (allocator: Allocator, session: *Session) anyerror!api.Entity = spawnRock,
    /// Where that entity stands.
    at: [3]f32 = .{ 0, 0, 0 },
};

fn writeRock(allocator: Allocator, project: *const Project) anyerror!void {
    try project.writeFile("assets/floor.gen.json", floor_graph);
    var log = try rockLog(allocator);
    defer log.deinit();
    const text = try log.toJson(allocator);
    defer allocator.free(text);
    try project.writeFile("assets/rock.edits.json", text);
}

fn spawnRock(_: Allocator, session: *Session) anyerror!api.Entity {
    return session.ops().spawn(.{ .name = "Rock", .components_json = rock_json });
}

/// The climb through a Session. Made in place (`init`): the clearance points at
/// the rock.
pub const Run = struct {
    allocator: Allocator,
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    rock: api.Entity,
    climber: api.Entity,
    camera: api.Entity,
    solid: SolidRock,
    driver: route.Driver = .{},
    tally: route.Tally = .{},
    clearance: route.Clearance = .{},
    frames: u32 = 0,
    /// Whether how deep it is in the rock is measured, which takes most of the
    /// time.
    measured: bool = true,
    /// How often the ground around the climber became other ground.
    changes: u32 = 0,
    lists: u64 = 0,

    /// The project, its rock and the climber at its foot.
    pub fn init(self: *Run, allocator: Allocator) !void {
        return self.initAt(allocator, .{});
    }

    /// `init`, on the rock of `stand`.
    pub fn initAt(self: *Run, allocator: Allocator, stand: Stand) !void {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "climb" });
        errdefer allocator.free(root);
        {
            var project = try Project.createWithOptions(allocator, root, "empty", "Climb", .{ .git = false });
            defer project.deinit();
            const climber_glb = try climb.climberGlb(allocator);
            defer allocator.free(climber_glb);
            try project.writeFile("assets/climber.glb", climber_glb);
            try stand.write(allocator, &project);
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const rock = try stand.spawn(allocator, session);
        const climber = try session.ops().spawn(.{
            .name = "Climber",
            .components_json =
            \\{"Transform":{"position":[0,0,0.12]},"MeshRenderer":{"mesh":"assets/climber.glb"},"Animator":{"clip":"Hang","fade":0.4}}
            ,
        });
        var limbs = route.limbIk();
        for (limbs.listMut()[2..4]) |*foot| foot.step_height = foot_step;
        try session.world.setComponent(climber, components.LimbIk, limbs);
        const camera = session.findEntityByName("Camera") orelse return error.NoCamera;
        self.* = .{
            .allocator = allocator,
            .tmp = tmp,
            .root = root,
            .session = session,
            .rock = rock,
            .climber = climber,
            .camera = camera,
            .solid = .{ .allocator = allocator, .at = .{ stand.at[0], stand.at[1], stand.at[2], 0 } },
        };
        self.clearance.rock = .{ .ctx = &self.solid, .deepest = SolidRock.deepestIn };
        self.clearance.mantle.ledge = .{ .within = 0.05, .level = 0.8, .lip = lipZ };
        self.placeCamera();
        try session.ops().setPlayState(.playing);
    }

    /// Free the project and all of it.
    pub fn deinit(self: *Run) void {
        self.solid.deinit();
        self.session.deinit();
        self.allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Around the climber's back at 2.5 to 6 m, from one side to the other.
    fn placeCamera(self: *Run) void {
        const seconds = @as(f32, @floatFromInt(self.frames)) * dt;
        const angle = 0.9 * @sin(seconds * 0.7);
        const away = 4.25 + 1.75 * @sin(seconds * 1.1);
        const climber = self.session.world.getComponent(self.climber, components.Transform).?.position;
        const at = self.session.world.getComponentMut(self.camera, components.Transform).?;
        at.position = climber + math.vec3(@sin(angle) * away, 1.4, 0.3 - @cos(angle) * away);
    }

    /// One tick of the route, and what it measures.
    pub fn step(self: *Run) !void {
        const session = self.session;
        self.placeCamera();
        self.driver.drive(&session.world, self.climber, dt);
        session.tick(dt);
        self.tally.add(&session.world, self.climber, self.driver.move);
        const instance = session.procgen.registry.get(self.rock) orelse return error.NoRock;
        if (instance.world.lists != self.lists) self.changes += 1;
        self.lists = instance.world.lists;
        self.frames += 1;
        if (!self.measured) return;
        try self.solid.follow(&instance.world);
        const entry = session.animation_library.get("assets/climber.glb") orelse return error.NoClimber;
        try self.clearance.add(self.allocator, &session.world, self.climber, entry, self.driver.move);
    }

    /// The whole route (at most a minute of it), and a second on top.
    pub fn play(self: *Run) !void {
        try self.playTo(route.route.len);
        for (0..60) |_| try self.step();
    }

    /// The route up to where `move` begins.
    pub fn playTo(self: *Run, move: usize) !void {
        while (!self.driver.done() and self.driver.move < move and self.frames < 60 * 60) try self.step();
    }

    /// The climber's `LimbIk` now.
    pub fn ik(self: *Run) *const components.LimbIk {
        return self.session.world.getComponent(self.climber, components.LimbIk).?;
    }
};

// ─── How deep a limb is in it ───────────────────────────────────────────────

const Vec = math.Vec;

/// The triangles that are solid around the climber, for the distance to the
/// nearest of them.
pub const SolidRock = struct {
    allocator: Allocator,
    /// Where the volume stands.
    at: Vec = @splat(0),
    /// The triangles of each chunk near the climber, kept while they are the same.
    chunks: std.AutoArrayHashMapUnmanaged(u64, Piece) = .empty,
    /// All of them, and which of them are in each cell of the grid:
    /// `starts[cell]..starts[cell + 1]` of `members`.
    triangles: std.ArrayList(Triangle) = .empty,
    starts: []u32 = &.{},
    members: std.ArrayList(u32) = .empty,
    /// The list of leaves and the builds they were taken from.
    lists: u64 = std.math.maxInt(u64),
    revision: u64 = std.math.maxInt(u64),

    const Piece = struct { version: u32, signature: u64, triangles: []Triangle };
    const Triangle = struct { corners: [3]Vec, normal: Vec, middle: Vec, radius: f32 };

    /// Where the climber comes.
    const low = [3]f32{ -1.5, -0.5, -1.0 };
    const cell: f32 = 0.1;
    const cells = [3]usize{ 30, 54, 38 };
    /// As far as a point in the rock is told from one in the open.
    const sure: f32 = 0.06;

    fn deinit(self: *SolidRock) void {
        for (self.chunks.values()) |piece| self.allocator.free(piece.triangles);
        self.chunks.deinit(self.allocator);
        self.triangles.deinit(self.allocator);
        self.allocator.free(self.starts);
        self.members.deinit(self.allocator);
    }

    /// Take the ground as `world` has it solid now.
    fn follow(self: *SolidRock, world: *planet.ChunkWorld) !void {
        if (world.lists == self.lists and world.revision == self.revision) return;
        var region = edits_mod.Box{ .min = undefined, .max = undefined };
        const at: [4]f32 = self.at;
        for (0..3) |axis| {
            region.min[axis] = low[axis] - at[axis];
            region.max[axis] = region.min[axis] + cell * @as(f32, @floatFromInt(cells[axis]));
        }
        var keys: std.ArrayList(planet.ChunkKey) = .empty;
        defer keys.deinit(self.allocator);
        for (world.wantedChunks()) |key| {
            var reach = world.chunkBox(key);
            const more = chunk_join.Cover.reachOf(world, key);
            for (0..3) |axis| {
                reach.min[axis] -= more;
                reach.max[axis] += more;
            }
            if (reach.intersects(region)) try keys.append(self.allocator, key);
        }
        try world.ensureJoined(keys.items);
        const cover = try world.seams.wanted(world);
        var before = self.chunks;
        self.chunks = .empty;
        defer {
            for (before.values()) |piece| self.allocator.free(piece.triangles);
            before.deinit(self.allocator);
        }
        self.triangles.clearRetainingCapacity();
        for (keys.items) |key| {
            const chunk = world.chunkAt(key) orelse continue;
            const place = cover.placeOf(chunk);
            if (place.signature == 0) continue;
            const kept = if (before.getPtr(key.pack())) |piece| piece.version == chunk.version and piece.signature == place.signature else false;
            const triangles = if (kept)
                before.fetchSwapRemove(key.pack()).?.value.triangles
            else blk: {
                var mesh = (try chunk_join.join(cover, chunk, &place.around)) orelse continue;
                defer mesh.deinit();
                break :blk try self.trianglesOf(&mesh);
            };
            errdefer self.allocator.free(triangles);
            try self.chunks.put(self.allocator, key.pack(), .{ .version = chunk.version, .signature = place.signature, .triangles = triangles });
            try self.triangles.appendSlice(self.allocator, triangles);
        }
        try self.sort();
        self.lists = world.lists;
        self.revision = world.revision;
    }

    fn trianglesOf(self: *SolidRock, mesh: *const planet.ChunkMesh) ![]Triangle {
        var list: std.ArrayList(Triangle) = .empty;
        errdefer list.deinit(self.allocator);
        const indices = mesh.solid();
        var first: usize = 0;
        while (first + 2 < indices.len) : (first += 3) {
            var triangle: Triangle = undefined;
            for (&triangle.corners, indices[first..][0..3]) |*corner, index| {
                const vertex = mesh.vertices[index];
                corner.* = Vec{ vertex.px, vertex.py, vertex.pz, 0 } + self.at;
            }
            const across = math.cross3(triangle.corners[1] - triangle.corners[0], triangle.corners[2] - triangle.corners[0]);
            const length = @sqrt(dot(across, across));
            if (!(length > 1e-12)) continue;
            triangle.normal = across / @as(Vec, @splat(length));
            triangle.middle = (triangle.corners[0] + triangle.corners[1] + triangle.corners[2]) / @as(Vec, @splat(3));
            triangle.radius = 0;
            for (triangle.corners) |corner| {
                const out = corner - triangle.middle;
                triangle.radius = @max(triangle.radius, @sqrt(dot(out, out)));
            }
            try list.append(self.allocator, triangle);
        }
        return list.toOwnedSlice(self.allocator);
    }

    /// Which cells each triangle is in.
    fn sort(self: *SolidRock) !void {
        const count = cells[0] * cells[1] * cells[2];
        if (self.starts.len == 0) self.starts = try self.allocator.alloc(u32, count + 1);
        @memset(self.starts, 0);
        for (self.triangles.items) |*triangle| {
            var walk = Walk.over(triangle) orelse continue;
            while (walk.next()) |index| self.starts[index + 1] += 1;
        }
        for (1..count + 1) |index| self.starts[index] += self.starts[index - 1];
        try self.members.resize(self.allocator, self.starts[count]);
        const filled = try self.allocator.dupe(u32, self.starts[0..count]);
        defer self.allocator.free(filled);
        for (self.triangles.items, 0..) |*triangle, number| {
            var walk = Walk.over(triangle) orelse continue;
            while (walk.next()) |index| {
                self.members.items[filled[index]] = @intCast(number);
                filled[index] += 1;
            }
        }
    }

    /// Every cell a triangle's box is in.
    const Walk = struct {
        from: [3]usize,
        to: [3]usize,
        at: [3]usize,
        done: bool = false,

        fn over(triangle: *const Triangle) ?Walk {
            const least: [4]f32 = @min(@min(triangle.corners[0], triangle.corners[1]), triangle.corners[2]);
            const most: [4]f32 = @max(@max(triangle.corners[0], triangle.corners[1]), triangle.corners[2]);
            var walk: Walk = .{ .from = undefined, .to = undefined, .at = undefined };
            for (0..3) |axis| {
                const first = @floor((least[axis] - low[axis]) / cell);
                const last = @floor((most[axis] - low[axis]) / cell);
                const end: f32 = @floatFromInt(cells[axis] - 1);
                if (last < 0 or first > end) return null;
                walk.from[axis] = @intFromFloat(@max(first, 0));
                walk.to[axis] = @intFromFloat(@min(last, end));
            }
            walk.at = walk.from;
            return walk;
        }

        fn next(self: *Walk) ?usize {
            if (self.done) return null;
            const index = (self.at[2] * cells[1] + self.at[1]) * cells[0] + self.at[0];
            for (0..3) |axis| {
                if (self.at[axis] < self.to[axis]) {
                    self.at[axis] += 1;
                    return index;
                }
                self.at[axis] = self.from[axis];
            }
            self.done = true;
            return index;
        }
    };

    /// How deep `point` is in the rock: the way to its surface, below zero out in
    /// the open. Looked for `within` metres: past that it is out in the open.
    pub fn depth(self: *const SolidRock, point: Vec, within: f32) f32 {
        if (self.starts.len == 0) return -within;
        const place: [4]f32 = point;
        var from: [3]usize = undefined;
        var to: [3]usize = undefined;
        for (0..3) |axis| {
            const first = @floor((place[axis] - within - low[axis]) / cell);
            const last = @floor((place[axis] + within - low[axis]) / cell);
            const end: f32 = @floatFromInt(cells[axis] - 1);
            if (!(last >= 0 and first <= end)) return -within;
            from[axis] = @intFromFloat(@max(first, 0));
            to[axis] = @intFromFloat(@min(last, end));
        }
        var nearest = within;
        // Which side it is on: of the triangles that are as near, the one that is
        // looked at least edge-on says it.
        var side: f32 = 0;
        for (from[2]..to[2] + 1) |deep| for (from[1]..to[1] + 1) |up| {
            const line = (deep * cells[1] + up) * cells[0];
            for (self.members.items[self.starts[line + from[0]]..self.starts[line + to[0] + 1]]) |number| {
                const triangle = &self.triangles.items[number];
                const off = point - triangle.middle;
                const reach = nearest + triangle.radius + 1e-5;
                if (dot(off, off) > reach * reach) continue;
                const away = point - nearestOn(&triangle.corners, point);
                const distance = @sqrt(dot(away, away));
                if (distance > nearest + 1e-5) continue;
                const facing = dot(away, triangle.normal);
                const said = if (distance > 1e-7) facing / distance else @as(f32, 1);
                if (side == 0 or distance < nearest - 1e-5 or @abs(said) > @abs(side)) side = if (said == 0) 1e-6 else said;
                nearest = @min(nearest, distance);
            }
        };
        return if (side < 0) nearest else -nearest;
    }

    /// `route.Clearance.Rock`'s question. The depth of a point changes by no more
    /// than the way to another, so a part of the box whose middle is not deep
    /// enough for that is done with.
    fn deepestIn(ctx: *anyopaque, centre: [3]f32, half: [3]f32, matrix: math.Mat, at_least: f32) route.Clearance.Sample {
        const self: *SolidRock = @ptrCast(@alignCast(ctx));
        const Part = struct { centre: [3]f32, half: [3]f32 };
        var parts: [64]Part = undefined;
        parts[0] = .{ .centre = centre, .half = half };
        var count: usize = 1;
        var best = route.Clearance.Sample{ .depth = @max(at_least, 0) };
        var found = false;
        while (count > 0) {
            count -= 1;
            const part = parts[count];
            const placed = math.mul(math.vec4(part.centre[0], part.centre[1], part.centre[2], 1), matrix);
            const point = Vec{ placed[0], placed[1], placed[2], 0 };
            const reach = @sqrt(part.half[0] * part.half[0] + part.half[1] * part.half[1] + part.half[2] * part.half[2]);
            const deep = self.depth(point, @max(reach - best.depth, sure));
            if (deep > best.depth) {
                best = .{ .depth = deep, .at = .{ point[0], point[1], point[2] } };
                found = true;
            }
            // Half a millimetre is as well as it needs to be known.
            if (deep + reach <= best.depth + 0.0005) continue;
            var longest: usize = 0;
            for (1..3) |axis| if (part.half[axis] > part.half[longest]) {
                longest = axis;
            };
            if (count + 2 > parts.len) continue;
            for ([_]f32{ -0.5, 0.5 }) |way| {
                var piece = part;
                piece.half[longest] *= 0.5;
                piece.centre[longest] += part.half[longest] * way;
                parts[count] = piece;
                count += 1;
            }
        }
        return if (found) best else .{};
    }
};

inline fn dot(one: Vec, other: Vec) f32 {
    return @reduce(.Add, one * other);
}

/// The point of a triangle nearest to `point` (Ericson, Real-Time Collision
/// Detection, 5.1.5: which corner, edge or face it is over).
fn nearestOn(corners: *const [3]Vec, point: Vec) Vec {
    const one = corners[1] - corners[0];
    const two = corners[2] - corners[0];
    const from_first = point - corners[0];
    const first_one = dot(one, from_first);
    const first_two = dot(two, from_first);
    if (first_one <= 0 and first_two <= 0) return corners[0];
    const from_second = point - corners[1];
    const second_one = dot(one, from_second);
    const second_two = dot(two, from_second);
    if (second_one >= 0 and second_two <= second_one) return corners[1];
    const third_weight = first_one * second_two - second_one * first_two;
    if (third_weight <= 0 and first_one >= 0 and second_one <= 0) return corners[0] + one * @as(Vec, @splat(first_one / (first_one - second_one)));
    const from_third = point - corners[2];
    const third_one = dot(one, from_third);
    const third_two = dot(two, from_third);
    if (third_two >= 0 and third_one <= third_two) return corners[2];
    const second_weight = third_one * first_two - first_one * third_two;
    if (second_weight <= 0 and first_two >= 0 and third_two <= 0) return corners[0] + two * @as(Vec, @splat(first_two / (first_two - third_two)));
    const first_weight = second_one * third_two - third_one * second_two;
    const along = second_two - second_one;
    const back = third_one - third_two;
    if (first_weight <= 0 and along >= 0 and back >= 0) return corners[1] + (corners[2] - corners[1]) * @as(Vec, @splat(along / (along + back)));
    const whole = 1 / (first_weight + second_weight + third_weight);
    return corners[0] + one * @as(Vec, @splat(second_weight * whole)) + two * @as(Vec, @splat(third_weight * whole));
}
