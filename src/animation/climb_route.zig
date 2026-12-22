//! **The climb**: the route the climber of `climb_fixture.zig` takes up the
//! cliff — one limb at a time to the next hold, the body after them, its
//! hands onto the ledge's top, its feet after them, and up to stand on top —
//! and what every tick of it measures. The gate's three runs share it: the
//! core one against a raycaster over the cliff's own triangles
//! (`MeshRock`), the Session one against Jolt's mesh collider, and the one
//! that draws it (docs/RENDERING.md → "Limb IK").
//!
//! The route moves a character the way a script would: `findNear` for a
//! limb, the entity's `Transform` for the body, `Animator` for the clip. The
//! limbs, their plants and steps, the body's follow and the look are limb
//! IK's own.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const system = @import("system.zig");
const climb = @import("climb_fixture.zig");
const library_mod = @import("library.zig");
const layers_mod = @import("layers.zig");
const limb_ik = @import("limb_ik.zig");
const world_matrices = @import("../scene/world_matrices.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Vec = math.Vec;
const LimbIk = components.LimbIk;

/// The climber's limbs, in their row order.
pub const Which = enum(u8) { left_hand, right_hand, left_foot, right_foot };

/// One step of the route.
pub const Move = union(enum) {
    /// A limb finds the top of a hold.
    hold: struct { limb: Which, hold: usize },
    /// A limb finds a flat top near a point: the floor or the ledge.
    top: struct { limb: Which, at: [3]f32 },
    /// The body (the entity) goes to a place, at `body_speed`.
    body: [3]f32,
    /// A limb lets go.
    release: Which,
    /// The `Animator` plays a clip.
    clip: []const u8,
};

/// How far from the face the climber's entity hangs.
const out: f32 = 0.12;
const top = climb.height;

/// The route, from standing on the floor to standing on the ledge.
pub const route = [_]Move{
    .{ .top = .{ .limb = .left_foot, .at = .{ 0.1, 0, 0.2 } } },
    .{ .top = .{ .limb = .right_foot, .at = .{ -0.1, 0, 0.2 } } },
    .{ .hold = .{ .limb = .right_hand, .hold = 4 } },
    .{ .hold = .{ .limb = .left_hand, .hold = 3 } },
    .{ .hold = .{ .limb = .right_foot, .hold = 0 } },
    .{ .hold = .{ .limb = .left_foot, .hold = 1 } },
    .{ .hold = .{ .limb = .left_hand, .hold = 5 } },
    .{ .body = .{ 0, 0.25, out } },
    .{ .hold = .{ .limb = .right_foot, .hold = 2 } },
    .{ .hold = .{ .limb = .left_foot, .hold = 3 } },
    .{ .body = .{ 0, 0.55, out } },
    .{ .hold = .{ .limb = .right_hand, .hold = 6 } },
    .{ .hold = .{ .limb = .left_hand, .hold = 7 } },
    .{ .hold = .{ .limb = .right_foot, .hold = 8 } },
    .{ .body = .{ 0, 0.85, out } },
    .{ .hold = .{ .limb = .right_foot, .hold = 4 } },
    .{ .hold = .{ .limb = .left_foot, .hold = 5 } },
    .{ .top = .{ .limb = .right_hand, .at = .{ -0.2, top, 0.5 } } },
    .{ .top = .{ .limb = .left_hand, .at = .{ 0.2, top, 0.5 } } },
    .{ .body = .{ 0, 1.15, out } },
    .{ .hold = .{ .limb = .right_foot, .hold = 6 } },
    .{ .hold = .{ .limb = .left_foot, .hold = 7 } },
    .{ .body = .{ 0, 1.45, out } },
    // Over the ledge: up and in, the feet onto the top, the hands off it.
    .{ .body = .{ 0, 1.65, 0.2 } },
    .{ .top = .{ .limb = .left_foot, .at = .{ 0.07, top, 0.6 } } },
    .{ .top = .{ .limb = .right_foot, .at = .{ -0.07, top, 0.65 } } },
    .{ .release = .left_hand },
    .{ .release = .right_hand },
    .{ .clip = "Idle" },
    // Up to stand on the top, and a step on along it.
    .{ .body = .{ 0, top, 0.6 } },
    .{ .top = .{ .limb = .left_foot, .at = .{ 0.1, top, 0.85 } } },
    .{ .body = .{ 0, top, 0.75 } },
    .{ .top = .{ .limb = .right_foot, .at = .{ -0.1, top, 0.85 } } },
};

/// Where the body speeds along the route, metres a second.
pub const body_speed: f32 = 0.5;
/// The longest a limb may take to plant before the route counts it late.
pub const plant_within: f32 = 2;

/// The climber's `LimbIk`: two hands with fingers, two feet, the hips to
/// follow with, and the head and eyes to look.
pub fn limbIk() LimbIk {
    var ik = LimbIk{ .body_reach = 0.3, .body_speed = 1.5 };
    ik.setBody("Hips");
    ik.setLookBones("Neck 30, Head 50, LeftEye 25, RightEye 25");
    const hands = [_]struct { name: []const u8, pad: [3]f32, pole: [3]f32, fingers: []const u8 }{
        .{ .name = "LeftHand", .pad = climb.left_knuckles, .pole = .{ 0.5, -1, -0.4 }, .fingers = climb.left_fingers },
        .{ .name = "RightHand", .pad = climb.right_knuckles, .pole = .{ -0.5, -1, -0.4 }, .fingers = climb.right_fingers },
    };
    for (hands) |hand| {
        const limb = ik.add(hand.name, hand.name).?;
        // Gripping with the knuckles: the palm lies behind the hold, not
        // past it into the rock.
        limb.pad = vec(hand.pad);
        limb.pole = vec(hand.pole);
        limb.setFingers(hand.fingers);
        limb.fade = 0.25;
        limb.step_time = 0.35;
        limb.step_height = 0.08;
        // The widest bone of the arm: the hand, 9 cm across.
        limb.radius = 0.045;
    }
    // The knees point out and up: out to the sides on the face (a knee
    // pointed at the rock goes through it), up toward the chest when a
    // foot comes onto the ledge beside the hands.
    const feet = [_]struct { name: []const u8, pole: [3]f32 }{
        .{ .name = "LeftFoot", .pole = .{ 1, 1, -0.4 } },
        .{ .name = "RightFoot", .pole = .{ -1, 1, -0.4 } },
    };
    for (feet) |foot| {
        const limb = ik.add(foot.name, foot.name).?;
        // On its toes, as a climber stands on a hold.
        limb.pad = vec(climb.toes);
        limb.pole = vec(foot.pole);
        limb.fade = 0.25;
        limb.step_time = 0.35;
        limb.step_height = 0.08;
        // The widest bone of the leg: the thigh, 12 cm across.
        limb.radius = 0.06;
    }
    return ik;
}

fn vec(lanes: [3]f32) Vec {
    return math.vec3(lanes[0], lanes[1], lanes[2]);
}

/// Where a move sends its limb, and along what it casts there.
fn aim(move: Move) ?struct { limb: Which, point: Vec, cast: Vec } {
    switch (move) {
        .hold => |hold| {
            // A foot stands on the front of a hold, so its toes stay off the
            // face behind it.
            const foot = hold.limb == .left_foot or hold.limb == .right_foot;
            const there = climb.holdTopAt(climb.holds[hold.hold], if (foot) 0.75 else 0.45);
            // Down onto the top and in toward the face, from in front of the
            // rock: a hold whose top tilts into the face would put a ray cast
            // along its normal behind the face.
            return .{ .limb = hold.limb, .point = vec(there.point), .cast = math.vec3(0, -0.14, 0.14) };
        },
        .top => |flat| return .{ .limb = flat.limb, .point = vec(flat.at), .cast = math.vec3(0, -0.3, 0) },
        else => return null,
    }
}

/// Plays the route on a climber, one tick at a time: `drive` before each
/// tick writes what the move wants; it moves on when the limb has planted,
/// the body has arrived, or `plant_within` has passed (counted `late`).
pub const Driver = struct {
    move: usize = 0,
    started: bool = false,
    clock: f32 = 0,
    from: Vec = .{ 0, 0, 0, 0 },
    /// Limbs that had not planted by `plant_within`.
    late: u32 = 0,

    /// Whether the whole route is played.
    pub fn done(self: *const Driver) bool {
        return self.move >= route.len;
    }

    /// Write what the move wants before the next tick of `dt` seconds.
    pub fn drive(self: *Driver, world: *World, entity: Entity, dt: f32) void {
        while (!self.done()) {
            const move = route[self.move];
            const ik = world.getComponentMut(entity, LimbIk) orelse return;
            switch (move) {
                .hold, .top => {
                    const wanted = aim(move).?;
                    const limb = &ik.limbs[@backingInt(wanted.limb)];
                    if (!self.started) {
                        limb.findNear(wanted.point, wanted.cast);
                        ik.lookAt(wanted.point, 1);
                        self.start(world, entity);
                        return;
                    }
                    if (limb.planted and !limb.stepping()) {
                        self.next();
                        continue;
                    }
                    if (self.clock > plant_within) {
                        self.late += 1;
                        self.next();
                        continue;
                    }
                },
                .body => |place| {
                    if (!self.started) self.start(world, entity);
                    const transform = world.getComponentMut(entity, components.Transform) orelse return;
                    const to = vec(place);
                    const distance = math.length3(to - self.from)[0];
                    const progress = if (distance > 0) std.math.clamp((self.clock + dt) * body_speed / distance, 0, 1) else 1;
                    const eased = progress * progress * (3 - 2 * progress);
                    transform.position = math.lerp(self.from, to, eased);
                    if (progress >= 1) self.next();
                },
                .release => |which| {
                    ik.limbs[@backingInt(which)].release();
                    self.next();
                    continue;
                },
                .clip => |name| {
                    if (world.getComponentMut(entity, components.Animator)) |animator| animator.setClip(name);
                    self.next();
                    continue;
                },
            }
            self.clock += dt;
            return;
        }
    }

    fn start(self: *Driver, world: *World, entity: Entity) void {
        self.started = true;
        self.clock = 0;
        if (world.getComponent(entity, components.Transform)) |transform| self.from = transform.position;
    }

    fn next(self: *Driver) void {
        self.move += 1;
        self.started = false;
        self.clock = 0;
    }
};

/// What the climb measured over every tick: each planted contact's distance
/// from its surface, its drift and its palm's angle, by hands and by feet.
pub const Tally = struct {
    /// Ticks read.
    frames: u32 = 0,
    /// Ticks in which a limb was planted and shown in full.
    samples: u32 = 0,
    /// Of those, the ones with no surface under the contact.
    no_surface: u32 = 0,
    surface_max: f32 = 0,
    drift_max: f32 = 0,
    /// The largest palm and sole angles of contacts that lie flat (not
    /// perched: `perch` 0), degrees.
    hand_palm_max: f32 = 0,
    foot_sole_max: f32 = 0,
    /// Samples of a perched contact (its end bone turned less than flat,
    /// where flat would pass it through the rock), and their largest angle.
    perched: u32 = 0,
    perched_angle_max: f32 = 0,
    /// The most fingers of one hand that touched, and its ticks.
    fingers_touching_max: u8 = 0,
    reach_max: f32 = 0,
    /// The body's largest offset from where the entity has it, metres.
    body_offset_max: f32 = 0,
    /// The worst sample of each measure, to find it on the route.
    worst_surface: Worst = .{},
    worst_drift: Worst = .{},
    worst_palm: Worst = .{},
    worst_sole: Worst = .{},
    /// The moves (a bit each) in which a sample went past the gate's limits:
    /// a centimetre off the surface, a millimetre of drift, 5° of palm or sole.
    surface_moves: u64 = 0,
    drift_moves: u64 = 0,
    angle_moves: u64 = 0,

    /// The worst tick of one measure: what it read, when, and which limb.
    pub const Worst = struct {
        value: f32 = 0,
        frame: u32 = 0,
        move: u32 = 0,
        limb: u32 = 0,
        reach: f32 = 0,
        gap: f32 = 0,

        fn note(self: *Worst, value: f32, at: Worst) void {
            if (!(value > self.value)) return;
            self.* = at;
            self.value = value;
        }

        /// `value` scaled by `unit`, then where it was.
        pub fn print(self: *const Worst, writer: *std.Io.Writer, unit: f32) std.Io.Writer.Error!void {
            try writer.print("{d:.2} (frame {d}, move {d}, limb {d}, reach {d:.3}, gap {d:.1} mm)", .{ self.value * unit, self.frame, self.move, self.limb, self.reach, self.gap * 1000 });
        }
    };

    /// Read the limbs after a tick of route move `move`.
    pub fn add(self: *Tally, world: *const World, entity: Entity, move: usize) void {
        defer self.frames += 1;
        const ik = world.getComponent(entity, LimbIk) orelse return;
        self.body_offset_max = @max(self.body_offset_max, math.length3(ik.offset)[0]);
        const bit = @as(u64, 1) << @intCast(@min(move, 63));
        for (ik.list(), 0..) |*limb, index| {
            if (!limb.planted or limb.stepping() or limb.shown < 1 or limb.missing) continue;
            const at = Worst{ .frame = self.frames, .move = @intCast(move), .limb = @intCast(index), .reach = limb.reach_ratio, .gap = limb.gap };
            self.samples += 1;
            if (std.math.isNan(limb.surface)) {
                self.no_surface += 1;
                self.surface_moves |= bit;
            } else {
                self.surface_max = @max(self.surface_max, @abs(limb.surface));
                self.worst_surface.note(@abs(limb.surface), at);
                if (@abs(limb.surface) >= 0.01) self.surface_moves |= bit;
            }
            self.drift_max = @max(self.drift_max, limb.drift);
            self.worst_drift.note(limb.drift, at);
            if (limb.drift >= 0.001) self.drift_moves |= bit;
            self.reach_max = @max(self.reach_max, limb.reach_ratio);
            const hand = index < 2;
            if (limb.palm >= 0 and limb.perch > 0) {
                self.perched += 1;
                self.perched_angle_max = @max(self.perched_angle_max, limb.palm);
            } else if (limb.palm >= 0) {
                if (hand) {
                    self.hand_palm_max = @max(self.hand_palm_max, limb.palm);
                    self.worst_palm.note(limb.palm, at);
                } else {
                    self.foot_sole_max = @max(self.foot_sole_max, limb.palm);
                    self.worst_sole.note(limb.palm, at);
                }
                if (limb.palm >= 5) self.angle_moves |= bit;
            }
            if (hand) self.fingers_touching_max = @max(self.fingers_touching_max, limb.touching);
        }
    }

    /// One line of it, for a test's log and the report.
    pub fn print(self: *const Tally, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d} planted samples ({d} with no surface): surface max {d:.2} mm, drift max {d:.3} mm/frame, palm max {d:.2} deg, sole max {d:.2} deg, perched {d} (up to {d:.1} deg), fingers touching max {d}, reach max {d:.3}, body offset max {d:.3} m", .{
            self.samples,          self.no_surface,        self.surface_max * 1000,
            self.drift_max * 1000, self.hand_palm_max,     self.foot_sole_max,
            self.perched,          self.perched_angle_max, self.fingers_touching_max,
            self.reach_max,        self.body_offset_max,
        });
    }

    /// Where the worst samples were, and the moves past the limits.
    pub fn printWorst(self: *const Tally, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll("worst surface ");
        try self.worst_surface.print(writer, 1000);
        try writer.writeAll(" mm; drift ");
        try self.worst_drift.print(writer, 1000);
        try writer.writeAll(" mm; palm ");
        try self.worst_palm.print(writer, 1);
        try writer.writeAll(" deg; sole ");
        try self.worst_sole.print(writer, 1);
        try writer.writeAll(" deg\n");
        const lists = [_]struct { name: []const u8, moves: u64 }{
            .{ .name = "surface", .moves = self.surface_moves },
            .{ .name = "drift", .moves = self.drift_moves },
            .{ .name = "angle", .moves = self.angle_moves },
        };
        for (lists) |list| {
            try writer.print("moves past the {s} limit:", .{list.name});
            for (0..64) |move| {
                if (list.moves & (@as(u64, 1) << @intCast(move)) != 0) try writer.print(" {d}", .{move});
            }
            try writer.writeAll("\n");
        }
    }
};

/// The arm and leg bones whose boxes `Clearance` measures against the rock.
pub const segments = [_][]const u8{
    "LeftUpperArm", "LeftForearm", "LeftHand", "RightUpperArm", "RightForearm", "RightHand",
    "LeftThigh",    "LeftShin",    "LeftFoot", "RightThigh",    "RightShin",    "RightFoot",
};

/// How far apart `Clearance` samples a box, metres.
pub const clearance_spacing: f32 = 0.01;

/// How deep each arm and leg of the climber went into the rock: every bone of
/// `segments` as the skin draws it (its box, on its joint as the solved pose
/// has it), sampled through its volume every `clearance_spacing`, each sample's
/// depth in the rock as the cliff's triangles and holds bound it
/// (`climb.depthInRock`). Read every tick, limbs planted or not.
pub const Clearance = struct {
    /// The deepest sample of each bone, and when.
    deepest: [segments.len]Deep = @splat(.{}),
    /// The moves (a bit each) in which a bone went deeper than `limit`.
    moves: u64 = 0,
    /// Frames measured.
    frames: u32 = 0,
    /// The hands on the ledge's top against their shoulders.
    mantle: Mantle = .{},
    /// How deep a point lies in the rock (0 outside it), metres.
    depth_of: *const fn ([3]f32) f32 = climb.depthInRock,
    /// Rock that has to be asked about a whole box at a time, instead.
    rock: ?Rock = null,

    /// Rock no formula says the shape of (`ops/climb_voxel_fixture.zig`).
    pub const Rock = struct {
        ctx: *anyopaque,
        /// The deepest point of a box (`centre` and `half` from its joint at
        /// rest) placed by `matrix`; anything no deeper than `at_least` may be
        /// answered as 0.
        deepest: *const fn (ctx: *anyopaque, centre: [3]f32, half: [3]f32, matrix: math.Mat, at_least: f32) Sample,
    };

    /// A point in a bone's box, and how deep in the rock it is.
    pub const Sample = struct { depth: f32 = 0, at: [3]f32 = .{ 0, 0, 0 } };

    /// How deep a bone may go: a quarter of the thinnest arm or leg box (the
    /// forearm's 7 cm), the skin's slack, not a limb through rock.
    pub const limit: f32 = 0.0175;

    /// One bone's deepest sample.
    pub const Deep = struct {
        depth: f32 = 0,
        frame: u32 = 0,
        move: u32 = 0,
        /// Where (world).
        at: [3]f32 = .{ 0, 0, 0 },
    };

    /// Read the climber's pose after a tick of route move `move`: its plan
    /// with the limbs the tick solved, evaluated in `allocator`.
    pub fn add(self: *Clearance, allocator: std.mem.Allocator, world: *const World, entity: Entity, entry: *const library_mod.Entry, move: usize) !void {
        defer self.frames += 1;
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const model = &entry.model;
        const plan = layers_mod.planOf(scratch, world, entity, model) orelse return;
        var pose = try layers_mod.evaluate(scratch, model, &plan);
        const bones = try limb_ik.worldOf(scratch, model, &pose);
        const to_world = math.mul(entry.import_root, world_matrices.worldOf(world, entity));
        for (segments, 0..) |name, index| {
            const node = limb_ik.nodeNamed(model, name) orelse continue;
            const spec = climb.nodes[node];
            const placed = math.mul(bones[node], to_world);
            const found = if (self.rock) |rock|
                rock.deepest(rock.ctx, spec.box_centre, spec.box_half, placed, @min(self.deepest[index].depth, limit))
            else
                deepestOf(spec.box_centre, spec.box_half, placed, self.depth_of);
            if (found.depth >= limit) self.moves |= @as(u64, 1) << @intCast(@min(move, 63));
            if (!(found.depth > self.deepest[index].depth)) continue;
            self.deepest[index] = .{ .depth = found.depth, .frame = self.frames, .move = @intCast(move), .at = found.at };
        }
        const ik = world.getComponent(entity, LimbIk) orelse return;
        const shoulders = [_][]const u8{ "LeftUpperArm", "RightUpperArm" };
        const limbs = ik.list();
        for (limbs[0..@min(shoulders.len, limbs.len)], 0..) |*hand, index| {
            const shoulder = limb_ik.nodeNamed(model, shoulders[index]) orelse continue;
            const placed = math.mul(math.vec4(0, 0, 0, 1), math.mul(bones[shoulder], to_world));
            self.mantle.add(hand, placed[1]);
        }
    }

    /// The deepest of all bones.
    pub fn worst(self: *const Clearance) f32 {
        var most: f32 = 0;
        for (self.deepest) |deep| most = @max(most, deep.depth);
        return most;
    }

    /// Each bone's deepest, in millimetres, and the moves past `limit`.
    pub fn print(self: *const Clearance, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll("deepest in the rock (mm):");
        for (segments, self.deepest) |name, deep| {
            if (deep.depth > 0) {
                try writer.print(" {s} {d:.1} (move {d});", .{ name, deep.depth * 1000, deep.move });
            } else try writer.print(" {s} 0.0;", .{name});
        }
        try writer.writeAll("\nmoves past the clearance limit:");
        for (0..64) |move| {
            if (self.moves & (@as(u64, 1) << @intCast(move)) != 0) try writer.print(" {d}", .{move});
        }
        try writer.writeAll("\n");
    }

    /// The deepest sample of a box (`centre` and `half` from its joint at
    /// rest) placed by its joint's world matrix `matrix`.
    fn deepestOf(centre: [3]f32, half: [3]f32, matrix: math.Mat, depth_of: *const fn ([3]f32) f32) Sample {
        var counts: [3]u32 = undefined;
        for (0..3) |lane| counts[lane] = @max(1, @as(u32, @intFromFloat(@ceil(2 * half[lane] / clearance_spacing))));
        var best: f32 = 0;
        var best_at: [3]f32 = .{ 0, 0, 0 };
        for (0..counts[0] + 1) |across| {
            for (0..counts[1] + 1) |up| {
                for (0..counts[2] + 1) |deep| {
                    const steps = [3]f32{ @floatFromInt(across), @floatFromInt(up), @floatFromInt(deep) };
                    var local: [3]f32 = undefined;
                    for (0..3) |lane| local[lane] = centre[lane] - half[lane] + 2 * half[lane] * steps[lane] / @as(f32, @floatFromInt(counts[lane]));
                    const placed = math.mul(math.vec4(local[0], local[1], local[2], 1), matrix);
                    const point = [3]f32{ placed[0], placed[1], placed[2] };
                    const depth = depth_of(point);
                    if (depth > best) {
                        best = depth;
                        best_at = point;
                    }
                }
            }
        }
        return .{ .depth = best, .at = best_at };
    }
};

/// The mantle: a hand on the ledge's top holds its lip while its shoulder is
/// below the edge (its forearm could only reach farther through the rock),
/// and goes onto the top only once the shoulder is over it.
pub const Mantle = struct {
    /// How far onto the top a hand may hold while its shoulder is below the
    /// edge, metres from the lip: its knuckles, a hand's length (8.5 cm) and
    /// a centimetre past the wrist over the edge.
    pub const lip_reach: f32 = 0.095;

    /// The ledge it goes over.
    ledge: Ledge = .{},
    /// Frames a hand held the top with its shoulder below the edge.
    below: u32 = 0,
    /// The farthest onto the top such a hand held, metres from the lip.
    below_most: f32 = 0,
    /// Frames a hand held the top past `lip_reach`, its shoulder over the
    /// edge.
    onto: u32 = 0,
    /// The lowest a shoulder was over the edge on such a frame, metres.
    onto_lowest: f32 = std.math.inf(f32),

    /// What a hand is on when it is on the ledge's top.
    pub const Ledge = struct {
        height: f32 = climb.height,
        /// How far from `height` its top is anywhere, and how level.
        within: f32 = 0.01,
        level: f32 = 0.95,
        /// How far out its edge is at `x`, or null beside it.
        lip: *const fn (x: f32) ?f32 = meshLip,

        fn meshLip(x: f32) ?f32 {
            return climb.meshFaceZ(x, climb.height);
        }
    };

    /// One frame of `hand`, whose shoulder is `shoulder_y` high (world).
    fn add(self: *Mantle, hand: *const components.LimbIkLimb, shoulder_y: f32) void {
        if (!hand.planted or hand.stepping()) return;
        if (hand.goal_normal[1] < self.ledge.level or @abs(hand.goal[1] - self.ledge.height) > self.ledge.within) return;
        const lip = self.ledge.lip(hand.goal[0]) orelse return;
        const onto = hand.goal[2] - lip;
        if (shoulder_y < self.ledge.height) {
            self.below += 1;
            self.below_most = @max(self.below_most, onto);
        } else if (onto > lip_reach) {
            self.onto += 1;
            self.onto_lowest = @min(self.onto_lowest, shoulder_y - self.ledge.height);
        }
    }

    /// What it measured, on one line.
    pub fn print(self: *const Mantle, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("mantle: {d} hand frames on the top with the shoulder below the edge, at most {d:.1} cm from the lip; {d} onto the top past {d:.1} cm with the shoulder over it (at least {d:.1} cm over)\n", .{ self.below, self.below_most * 100, self.onto, lip_reach * 100, if (self.onto > 0) self.onto_lowest * 100 else 0 });
    }
};

/// The climber on its start: the `Hang` clip, its limbs, at the cliff's foot.
pub const start: [3]f32 = .{ 0, 0, out };

/// The cliff's triangles, for a ray: a stand-in for a physics mesh collider
/// that has the same faces (the core gate's `Raycast`).
pub const MeshRock = struct {
    triangles: []const [3]Vec,
    allocator: std.mem.Allocator,

    /// The triangles of every primitive of `model`, placed by its nodes.
    pub fn init(allocator: std.mem.Allocator, model: *const gltf.Model) !MeshRock {
        var list: std.ArrayList([3]Vec) = .empty;
        errdefer list.deinit(allocator);
        for (model.primitives) |*primitive| {
            const vertices = primitive.mesh.vertices;
            const indices = primitive.mesh.indices;
            var corner: usize = 0;
            while (corner + 2 < indices.len) : (corner += 3) {
                var triangle: [3]Vec = undefined;
                for (0..3) |lane| {
                    const vertex = vertices[indices[corner + lane]];
                    triangle[lane] = math.mul(math.vec4(vertex.px, vertex.py, vertex.pz, 1), primitive.transform);
                    triangle[lane][3] = 0;
                }
                try list.append(allocator, triangle);
            }
        }
        return .{ .triangles = try list.toOwnedSlice(allocator), .allocator = allocator };
    }

    /// Free the triangles.
    pub fn deinit(self: *MeshRock) void {
        self.allocator.free(self.triangles);
    }

    /// The nearest triangle a ray hits, from either side, and its normal
    /// turned toward the ray's origin.
    pub fn cast(ctx: *anyopaque, origin: Vec, direction: Vec, max_distance: f32) ?system.RayHit {
        const self: *MeshRock = @ptrCast(@alignCast(ctx));
        var nearest = max_distance;
        var best: ?system.RayHit = null;
        for (self.triangles) |triangle| {
            const edge_one = triangle[1] - triangle[0];
            const edge_two = triangle[2] - triangle[0];
            const across = math.cross3(direction, edge_two);
            const determinant = math.dot3(edge_one, across)[0];
            if (@abs(determinant) < 1e-12) continue;
            const inverse = 1 / determinant;
            const from_corner = origin - triangle[0];
            const first = math.dot3(from_corner, across)[0] * inverse;
            if (first < 0 or first > 1) continue;
            const up = math.cross3(from_corner, edge_one);
            const second = math.dot3(direction, up)[0] * inverse;
            if (second < 0 or first + second > 1) continue;
            const distance = math.dot3(edge_two, up)[0] * inverse;
            if (distance < 0 or distance > nearest) continue;
            var normal = math.normalize3(math.cross3(edge_one, edge_two));
            if (math.dot3(normal, direction)[0] > 0) normal = -normal;
            nearest = distance;
            best = .{ .point = origin + direction * math.splat3(distance), .normal = normal };
        }
        return best;
    }
};

/// The core run: the cliff's triangles, a climber on its start, and the route
/// to play against a model library of the fixture's project. The core gate
/// and the pictures play it.
pub const Climb = struct {
    project: climb.ClimbProject,
    library: library_mod.Library,
    world: World,
    climber: Entity,
    rock: MeshRock,
    driver: Driver = .{},
    tally: Tally = .{},
    clearance: Clearance = .{},
    frames: u32 = 0,

    /// The tick, seconds.
    pub const dt: f32 = 1.0 / 60.0;

    /// Make it in place (the library and the rock are pointed at).
    pub fn init(self: *Climb, allocator: std.mem.Allocator) !void {
        self.* = .{ .project = try climb.ClimbProject.init(), .library = undefined, .world = undefined, .climber = undefined, .rock = undefined };
        errdefer self.project.deinit();
        self.library = library_mod.Library.init(allocator);
        errdefer self.library.deinit();
        self.library.setRoot(self.project.root());
        const cliff = self.library.get("assets/cliff.glb") orelse return error.NoCliff;
        self.rock = try MeshRock.init(allocator, &cliff.model);
        errdefer self.rock.deinit();
        self.world = World.init(allocator);
        errdefer self.world.deinit();
        const rock_entity = try self.world.createNamedEntity("Cliff");
        try self.world.setComponent(rock_entity, components.Transform, .{});
        var rock_renderer = components.MeshRenderer{};
        rock_renderer.setMesh("assets/cliff.glb");
        try self.world.setComponent(rock_entity, components.MeshRenderer, rock_renderer);
        self.climber = try self.world.createNamedEntity("Climber");
        try self.world.setComponent(self.climber, components.Transform, .{ .position = vec(start) });
        var renderer = components.MeshRenderer{};
        renderer.setMesh("assets/climber.glb");
        try self.world.setComponent(self.climber, components.MeshRenderer, renderer);
        var animator = components.Animator{ .fade = 0.4 };
        animator.setClip("Hang");
        try self.world.setComponent(self.climber, components.Animator, animator);
        try self.world.setComponent(self.climber, components.LimbIk, limbIk());
    }

    /// Free the world, the rock, the library and the project.
    pub fn deinit(self: *Climb) void {
        self.world.deinit();
        self.rock.deinit();
        self.library.deinit();
        self.project.deinit();
    }

    /// One tick of the route: the driver's writes, the animation tick, the
    /// tally and the clearance.
    pub fn step(self: *Climb) !void {
        self.driver.drive(&self.world, self.climber, dt);
        const hooks = system.Hooks{ .library = &self.library, .raycast = .{ .ctx = &self.rock, .cast = MeshRock.cast } };
        system.tickWith(&self.world, hooks, dt);
        self.tally.add(&self.world, self.climber, self.driver.move);
        try self.measureClearance();
        self.frames += 1;
    }

    /// Ticks with nothing new from the route (the body stays, no limb is sent
    /// anywhere) until every limb that has somewhere to be is planted there,
    /// or a second has passed: a moment to look at.
    pub fn settle(self: *Climb) !void {
        const hooks = system.Hooks{ .library = &self.library, .raycast = .{ .ctx = &self.rock, .cast = MeshRock.cast } };
        for (0..60) |_| {
            system.tickWith(&self.world, hooks, dt);
            try self.measureClearance();
            self.frames += 1;
            const settled = for (self.ik().list()) |*limb| {
                if (limb.mode != .free and (!limb.planted or limb.stepping() or limb.shown < 1)) break false;
            } else true;
            if (settled) return;
        }
    }

    fn measureClearance(self: *Climb) !void {
        const entry = self.library.get("assets/climber.glb") orelse return error.NoClimber;
        try self.clearance.add(self.world.allocator, &self.world, self.climber, entry, self.driver.move);
    }

    /// The whole route (at most a minute of it), and a second on top.
    pub fn play(self: *Climb) !void {
        while (!self.driver.done() and self.frames < 60 * 60) try self.step();
        for (0..60) |_| try self.step();
    }

    /// The climber's `LimbIk` now.
    pub fn ik(self: *Climb) *const LimbIk {
        return self.world.getComponent(self.climber, LimbIk).?;
    }
};
