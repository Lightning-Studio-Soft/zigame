//! **Rays that meet a character's parts** (docs/PHYSICS.md → "A character that
//! falls"): while a `Ragdoll` plays its clips it has no bodies in the
//! simulation. A ray or a sphere's sweep that comes near one reads the pose it
//! is drawn in and meets the shape of each part of it, so a shot names the
//! bone it hit and one between the legs goes on. Its capsule is left out of
//! such a query (`covers`); an overlap still finds the capsule.
//!
//! So a character nobody shoots at costs nothing, and one that is shot at
//! costs its pose once a tick.
const std = @import("std");
const math = @import("../math/vec.zig");
const body_sample = @import("../animation/body_sample.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const body_plan = @import("body_plan.zig");
const glue = @import("jolt_glue.zig");
const jolt_skeletons = @import("jolt_skeletons.zig");
const jolt_world = @import("jolt_world.zig");
const types = @import("types.zig");

const Vec = math.Vec;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const JoltWorld = jolt_world.JoltWorld;
const Record = jolt_skeletons.Record;
const RaycastHit = types.RaycastHit;
const QueryFilter = types.QueryFilter;
const max_parts = body_plan.max_parts;

/// Most characters one ray through everything meets.
pub const most_hits = 16;

/// Whether body `body_id` is what carries a character whose parts are met
/// instead of it.
pub fn covers(self: *const JoltWorld, body_id: u32) bool {
    if (self.skeletons.carriers.count() == 0 or self.skeletons.isStale()) return false;
    const reference = self.body_to_entity.get(body_id) orelse return false;
    if (reference.part != types.no_part) return false;
    const carried = self.skeletons.carriers.get(reference.entity) orelse return false;
    const record = self.skeletons.records.get(carried.entity) orelse return false;
    return meetsPose(self, record);
}

/// Whether a query meets the parts of `record` where its pose has them, and not
/// its capsule. One that became another model since the last step is met as its
/// capsule until the next.
fn meetsPose(self: *const JoltWorld, record: *const Record) bool {
    return posesParts(record) and !isAnother(self, record);
}

fn posesParts(record: *const Record) bool {
    return record.hits and record.mode != .limp;
}

fn isAnother(self: *const JoltWorld, record: *const Record) bool {
    const library = self.skeletons.library orelse return false;
    return jolt_skeletons.isAnother(library, self.skeletons.world orelse return false, record);
}

/// Whether a ray meets the parts of the character `entity` is or carries, in
/// its pose or lying, and not its capsule.
pub fn meetsParts(self: *const JoltWorld, entity: Entity) bool {
    if (self.skeletons.records.count() == 0 or self.skeletons.isStale()) return false;
    const record = self.skeletons.find(entity) orelse return false;
    return record.mode == .limp or meetsPose(self, record);
}

/// Where a ray, or a sphere of `radius`, first meets a part of the character
/// `entity`, were it drawn at `matrix` in `pose`, each part in the model's
/// frame: one as it was some ticks ago.
pub fn posed(self: *JoltWorld, entity: Entity, matrix: math.Mat, pose: *const [max_parts]body_plan.Place, origin: Vec, direction: Vec, max_distance: f32, radius: f32) ?RaycastHit {
    if (self.skeletons.isStale()) return null;
    const record = self.skeletons.find(entity) orelse return null;
    const way = wayOf(direction, max_distance) orelse return null;
    return meetIn(record, body_plan.Frame.of(matrix), pose, origin, way, max_distance, radius, max_distance);
}

/// `hit`, or a part of a character when one is nearer.
pub fn nearer(self: *JoltWorld, hit: ?RaycastHit, origin: Vec, direction: Vec, max_distance: f32, radius: f32, filter: QueryFilter) ?RaycastHit {
    if (self.skeletons.order.items.len == 0 or self.skeletons.isStale()) return hit;
    const way = wayOf(direction, max_distance) orelse return hit;
    var best = hit;
    for (self.skeletons.order.items) |record| {
        const within = if (best) |found| found.distance else max_distance;
        const met = meet(self, record, origin, way, max_distance, radius, filter, within) orelse continue;
        if (best == null or met.distance < best.?.distance) best = met;
    }
    return best;
}

/// The nearest part of each character on the way of a ray, into `out`.
pub fn all(self: *JoltWorld, origin: Vec, direction: Vec, max_distance: f32, filter: QueryFilter, out: []RaycastHit) usize {
    if (self.skeletons.order.items.len == 0 or self.skeletons.isStale()) return 0;
    const way = wayOf(direction, max_distance) orelse return 0;
    var count: usize = 0;
    for (self.skeletons.order.items) |record| {
        const met = meet(self, record, origin, way, max_distance, 0, filter, max_distance) orelse continue;
        if (count < out.len) {
            out[count] = met;
            count += 1;
            continue;
        }
        // Full: the farthest gives way.
        var farthest: usize = 0;
        for (out[0..count], 0..) |*held, index| if (held.distance > out[farthest].distance) {
            farthest = index;
        };
        if (count > 0 and met.distance < out[farthest].distance) out[farthest] = met;
    }
    return count;
}

/// Of `hits`, nearest first, one for each character: the ray went in at its
/// arm and out at its chest, and hit it once.
pub fn onePerBody(hits: []RaycastHit) usize {
    var count: usize = 0;
    for (0..hits.len) |index| {
        const hit = hits[index];
        const again = hit.part != types.no_part and for (hits[0..count]) |*earlier| {
            if (earlier.part != types.no_part and earlier.owner == hit.owner) break true;
        } else false;
        if (again) continue;
        hits[count] = hit;
        count += 1;
    }
    return count;
}

fn wayOf(direction: Vec, max_distance: f32) ?Vec {
    const length = math.length3(direction)[0];
    if (!(length > 1e-6) or !(max_distance > 0)) return null;
    return direction * math.splat3(max_distance / length);
}

/// Where a ray (or a sphere of `radius`) along `way`, `max_distance` long,
/// first meets a part of `record`, no farther than `within`.
fn meet(self: *JoltWorld, record: *Record, origin: Vec, way: Vec, max_distance: f32, radius: f32, filter: QueryFilter, within: f32) ?RaycastHit {
    if (!posesParts(record) or !filter.include_characters or filter.walls_only) return null;
    if (filter.layer_mask & (@as(u32, 1) << @intCast(record.layer)) == 0) return null;
    for (filter.ignore) |skipped| if (skipped == record.entity or skipped == record.carrier) return null;
    const world = self.skeletons.world orelse return null;
    if (!world.isAlive(record.entity)) return null;
    const frame = body_plan.Frame.of(world_matrices.worldOf(world, record.entity));
    // Far from anywhere its limbs reach: no pose is read.
    if (!record.entry.isNear(frame, origin, way, within, radius)) return null;
    return meetIn(record, frame, poseOf(self, record) orelse return null, origin, way, max_distance, radius, within);
}

/// `meet` for a character drawn in `frame` and `pose`.
fn meetIn(record: *Record, frame: body_plan.Frame, pose: *const [max_parts]body_plan.Place, origin: Vec, way: Vec, max_distance: f32, radius: f32, within: f32) ?RaycastHit {
    const plan = &record.entry.plan;
    var best: ?RaycastHit = null;
    var nearest = within / max_distance;
    for (plan.list(), 0..) |*part, index| {
        const place = frame.place(pose[index]);
        const middle_of_part = place.point(part.middle * math.splat3(record.scale));
        const thick = part.farthest() * record.scale + radius;
        const along = std.math.clamp(math.dot3(middle_of_part - origin, way)[0] / math.dot3(way, way)[0], 0, 1);
        if (math.length3(origin + way * math.splat3(along) - middle_of_part)[0] > thick) continue;
        const shape = jolt_skeletons.shapeOf(record, index) catch continue;
        var fraction: f32 = 0;
        var point: [3]f32 = undefined;
        var normal: [3]f32 = undefined;
        const at = [3]f32{ place.at[0], place.at[1], place.at[2] };
        const turn: [4]f32 = place.turn;
        const from = [3]f32{ origin[0], origin[1], origin[2] };
        const step = [3]f32{ way[0], way[1], way[2] };
        if (!glue.JPC_ZG_Shape_Cast(@ptrCast(shape), &at, &turn, &from, &step, radius, &fraction, &point, &normal)) continue;
        if (fraction > nearest or (best != null and fraction >= nearest)) continue;
        nearest = fraction;
        best = .{
            .entity = record.carrier,
            .point = math.vec3(point[0], point[1], point[2]),
            .normal = math.vec3(normal[0], normal[1], normal[2]),
            .distance = max_distance * fraction,
            .part = @intCast(index),
            .owner = record.entity,
        };
    }
    return best;
}

/// The pose `record` is in, in the model's frame: read once until the
/// animation moves on. Null when its model is another by now.
fn poseOf(self: *JoltWorld, record: *Record) ?*const [max_parts]body_plan.Place {
    const library = self.skeletons.library orelse return null;
    if (isAnother(self, record)) return null;
    if (record.posed) |*held| if (held.tick == library.ticks) return &held.places;
    const world = self.skeletons.world orelse return null;
    const mesh = body_sample.meshOf(world, record.entity) orelse return null;
    const loaded = library.get(mesh) orelse return null;
    record.posed = .{
        .tick = library.ticks,
        .places = body_sample.placesOf(library.frameAllocator(), world, record.entity, loaded, record.entry, .shown) orelse return null,
    };
    return &record.posed.?.places;
}

/// Where `record`'s parts are in the world, in the pose it is drawn in.
pub fn placesNow(self: *JoltWorld, record: *Record) ?[max_parts]body_plan.Place {
    const pose = poseOf(self, record) orelse return null;
    const frame = body_plan.Frame.of(world_matrices.worldOf(self.skeletons.world orelse return null, record.entity));
    var out: [max_parts]body_plan.Place = @splat(.{});
    for (0..record.entry.plan.count) |index| out[index] = frame.place(pose[index]);
    return out;
}

test {
    _ = @import("jolt_part_queries_tests.zig");
}
