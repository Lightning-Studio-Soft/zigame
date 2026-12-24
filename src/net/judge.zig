//! **Whom a player's blow meets, as that player saw it** (docs/NETWORKING.md →
//! "Fair hits", the project's `net.fair_hits`).
//!
//! A player sees the others a moment late, so by the time the host runs their
//! shot the target is elsewhere. `lag_comp.History` knows where everything that
//! is sent stood; a `Judge` asks it for one slot's blow, on the host, inside
//! its step. Three kinds of things meet a blow in three ways:
//!
//! - **what the player saw late** (other players, enemies, moving doors, all
//!   that is sent) counts where it was on their screen, and only there;
//! - **a loose body** counts there or where it is: near their player a client
//!   moves it itself, in the present;
//! - **the rest** (their own body, walls, all that is not sent) is asked of the
//!   world as it is.
//!
//! A character with a `Ragdoll` is met by its bones, posed as it was on that
//! screen (`past_figures.zig`): while it plays its clips by whatever flies in a
//! line, and once it lies by a sphere and a box too.
//!
//! **Cover.** What looking back adds is fair to the shooter and can be unfair
//! to the one who ran behind a wall in time. So a player who is hit only where
//! they were, and not where they are, is spared when nothing of them could be
//! reached for the last `Fair.cover_ticks`: not from where the blow came from,
//! and not from the body of whoever struck it. A blow that meets them where
//! they are always counts, wall or not: that is the game's own rule.
//!
//! **Bounded.** How far back a slot looks is the host's to say
//! (`state_sync_host.lookBack`); nothing here goes beyond it. Every answer is a
//! function of the world, its written past and the step's view lags, so the
//! replay of a host's frames judges alike. Nothing is moved, nothing restored.
const std = @import("std");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const physics_mod = @import("../physics/physics.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const lag_comp = @import("lag_comp.zig");
const past_figures = @import("past_figures.zig");
const pose_shapes = @import("pose_shapes.zig");
const shot_log = @import("shot_log.zig");
const volume = @import("../components/volume.zig");
const World = @import("../ecs/world.zig").World;

const Entity = sparse_set.Entity;
const PhysicsWorld = physics_mod.PhysicsWorld;
const Filter = physics_mod.QueryFilter;
const RaycastHit = physics_mod.RaycastHit;
const History = lag_comp.History;
const Pose = lag_comp.Pose;
const Vec = math.Vec;
const V3 = [3]f32;

/// Ticks between two looks at whether someone was behind cover.
const cover_step: u32 = 3;
/// How far from its middle a body is looked at, in parts of its half size: a
/// hand's breadth at the edge that sticks out is no reason to be hit.
const edge: f32 = 0.8;
/// Things judged in the past one ray goes through before what is behind them.
const max_through: usize = 16;
/// A script's `ignore` list, and what a ray goes through on top of it.
const max_ignored: usize = 32 + max_through;
/// Hits one query looks at.
const max_hits: usize = 64;
/// The most things one overlap meets (`zigame.physics.overlap_sphere`).
const max_met: usize = 128;
/// Half the depth of a box in a world without depth, metres.
const flat_half: f32 = 1e6;

/// How a thing meets a blow.
const Stance = enum { present, past, either };

/// A blow at one thing, before it counts.
const Meeting = struct {
    pose: *const Pose,
    /// Whether it is met where it is, too.
    now: bool,
};

pub const Judge = struct {
    history: *History,
    world: *const World,
    physics: ?*PhysicsWorld,
    /// Whose blow it is.
    slot: u8,
    /// Everything judged in the past where that player saw it, by entity.
    seen: []const Pose,
    /// A 2D world: depth is no distance.
    flat: bool,

    /// The judge of `slot`'s blows in this step, or null when there is nothing
    /// to look back to (the project does not ask for it, the slot plays on the
    /// host itself, nothing is written down yet): then the world as it is
    /// decides.
    pub fn open(history: ?*History, world: *const World, physics: ?*PhysicsWorld, slot: u8) error{OutOfMemory}!?Judge {
        const found = history orelse return null;
        const seen = try found.seenBy(slot) orelse return null;
        found.rewinds += 1;
        return .{
            .history = found,
            .world = world,
            .physics = physics,
            .slot = slot,
            .seen = seen,
            .flat = if (physics) |simulation| simulation.engine() == .two_d else false,
        };
    }

    // ─── What scripts ask ────────────────────────────────────────────────

    /// The first thing a ray (`radius` 0) or a moving sphere meets.
    pub fn cast(self: *Judge, origin: Vec, direction: Vec, max_distance: f32, radius: f32, filter: Filter) ?RaycastHit {
        const line = self.lineOf(origin, direction, max_distance) orelse return null;
        // First what is asked of the world as it is, and on the way there who
        // of the others stands in the line now.
        var ignored: [max_ignored]Entity = undefined;
        var ignored_count = @min(filter.ignore.len, 32);
        @memcpy(ignored[0..ignored_count], filter.ignore[0..ignored_count]);
        var now: [max_through]Entity = undefined;
        var now_count: usize = 0;
        var solid: ?RaycastHit = null;
        while (true) {
            var narrowed = filter;
            narrowed.ignore = ignored[0..ignored_count];
            const crowded = now_count == max_through;
            if (crowded) narrowed.walls_only = true;
            const hit = self.castNow(origin, direction, max_distance, radius, narrowed) orelse break;
            if (crowded or self.stanceOf(hit.entity) != .past) {
                solid = hit;
                break;
            }
            now[now_count] = hit.entity;
            ignored[ignored_count] = hit.entity;
            now_count += 1;
            ignored_count += 1;
        }
        var best = solid;
        var met: ?Meeting = null;
        var spared: ?struct { distance: f32, meeting: Meeting, hidden: u32 } = null;
        for (self.seen) |*pose| {
            if (!self.canMeet(pose, filter, true)) continue;
            const hit = self.castThen(pose, line, radius) orelse continue;
            if (best) |nearer| if (hit.distance >= nearer.distance) continue;
            // The first it meets now is all it meets now.
            const meeting = Meeting{ .pose = pose, .now = now_count > 0 and now[0] == pose.entity };
            if (self.behindCover(line.from, meeting, filter.layer_mask)) |hidden| {
                if (spared == null or hit.distance < spared.?.distance) spared = .{ .distance = hit.distance, .meeting = meeting, .hidden = hidden };
                continue;
            }
            best = hit;
            met = meeting;
        }
        const kind: shot_log.Kind = if (radius > 0) .sweep else .ray;
        const end = if (best) |hit| arrayOf(hit.point) else line.to;
        if (met) |meeting| {
            self.note(kind, if (meeting.now) .both else .looked_back, line.from, end, meeting.pose.entity, 0);
        } else if (spared != null and (best == null or spared.?.distance < best.?.distance)) {
            self.note(kind, .covered, line.from, end, spared.?.meeting.pose.entity, spared.?.hidden);
        } else if (now_count > 0) {
            self.note(kind, .elsewhere, line.from, end, now[0], 0);
        } else self.note(kind, .missed, line.from, end, sparse_set.null_entity, 0);
        return best;
    }

    /// Everything a ray goes through, the nearest first.
    pub fn castAll(self: *Judge, origin: Vec, direction: Vec, max_distance: f32, filter: Filter, out: []RaycastHit) usize {
        const line = self.lineOf(origin, direction, max_distance) orelse return 0;
        const simulation = self.physics orelse return 0;
        var found: [max_hits]RaycastHit = undefined;
        var now: [max_hits]Entity = undefined;
        var now_count: usize = 0;
        var kept: usize = 0;
        for (found[0..simulation.raycastAll(origin, direction, max_distance, filter, &found)]) |hit| {
            if (self.stanceOf(hit.entity) == .past) {
                now[now_count] = hit.entity;
                now_count += 1;
            } else insertByDistance(out, &kept, hit);
        }
        var judged = false;
        for (self.seen) |*pose| {
            if (!self.canMeet(pose, filter, true)) continue;
            const hit = self.castThen(pose, line, 0) orelse continue;
            const meeting = Meeting{ .pose = pose, .now = contains(now[0..now_count], pose.entity) };
            if (pose.loose) {
                // Once, where it is met first.
                const twin = for (out[0..kept], 0..) |other, index| {
                    if (other.entity == pose.entity) break index;
                } else null;
                if (twin) |index| {
                    if (out[index].distance <= hit.distance) continue;
                    std.mem.copyForwards(RaycastHit, out[index .. kept - 1], out[index + 1 .. kept]);
                    kept -= 1;
                }
            }
            judged = true;
            if (self.behindCover(line.from, meeting, filter.layer_mask)) |hidden| {
                self.note(.ray, .covered, line.from, arrayOf(hit.point), pose.entity, hidden);
                continue;
            }
            self.note(.ray, if (meeting.now) .both else .looked_back, line.from, arrayOf(hit.point), pose.entity, 0);
            insertByDistance(out, &kept, hit);
        }
        if (!judged) {
            if (now_count > 0) self.note(.ray, .elsewhere, line.from, line.to, now[0], 0) else self.note(.ray, .missed, line.from, line.to, sparse_set.null_entity, 0);
        }
        return kept;
    }

    /// Everything a sphere touches.
    pub fn sphere(self: *Judge, centre: Vec, radius: f32, filter: Filter, out: []Entity) usize {
        const simulation = self.physics orelse return 0;
        var found: [max_met]Entity = undefined;
        const count = simulation.overlapSphere(centre, radius, filter, &found);
        return self.meet(.sphere, .{ .centre = self.flattened(centre), .half = .{ radius, radius, radius } }, .{ .ball = radius }, found[0..count], filter, out);
    }

    /// Everything a box touches.
    pub fn box(self: *Judge, centre: Vec, half: Vec, rotation: math.Quat, filter: Filter, out: []Entity) usize {
        const simulation = self.physics orelse return 0;
        var found: [max_met]Entity = undefined;
        const count = simulation.overlapBox(centre, half, rotation, filter, &found);
        var extent = arrayOf(half);
        if (self.flat) extent[2] = flat_half;
        return self.meet(.box, .{ .centre = self.flattened(centre), .half = extent }, .{ .turned = rotation }, found[0..count], filter, out);
    }

    const Around = struct { centre: V3, half: V3 };
    const Form = union(enum) { ball: f32, turned: [4]f32 };

    /// A sphere or a box, asked whether a shape touches it.
    const Volume = struct {
        around: Around,
        form: Form,

        pub fn touches(self: Volume, shaped: Pose) bool {
            return switch (self.form) {
                .ball => |radius| lag_comp.sphereOverlaps(shaped, self.around.centre, radius),
                .turned => |rotation| pose_shapes.boxTouches(shaped, self.around.centre, self.around.half, rotation),
            };
        }
    };

    fn meet(self: *Judge, kind: shot_log.Kind, around: Around, form: Form, found: []const Entity, filter: Filter, out: []Entity) usize {
        var now: [max_met]Entity = undefined;
        var now_count: usize = 0;
        var kept: usize = 0;
        for (found) |entity| {
            if (self.stanceOf(entity) == .past) {
                now[now_count] = entity;
                now_count += 1;
            } else if (kept < out.len) {
                out[kept] = entity;
                kept += 1;
            }
        }
        const asked = Volume{ .around = around, .form = form };
        for (self.seen) |*pose| {
            if (!self.canMeet(pose, filter, false)) continue;
            const meeting = Meeting{ .pose = pose, .now = contains(now[0..now_count], pose.entity) };
            if (!self.touchedThen(pose, asked)) {
                if (meeting.now) self.note(kind, .elsewhere, around.centre, around.centre, pose.entity, 0);
                continue;
            }
            if (contains(out[0..kept], pose.entity)) continue;
            if (self.behindCover(around.centre, meeting, filter.layer_mask)) |hidden| {
                self.note(kind, .covered, around.centre, around.centre, pose.entity, hidden);
                continue;
            }
            if (kept == out.len) break;
            self.note(kind, if (meeting.now) .both else .looked_back, around.centre, around.centre, pose.entity, 0);
            out[kept] = pose.entity;
            kept += 1;
        }
        return kept;
    }

    // ─── What behaviours ask ─────────────────────────────────────────────

    /// **`volume.gather` as this player saw it**: who stands in `where`, by the
    /// entity's own position, in entity order. `from` is where the blow comes
    /// from, `striker` what strikes (never met itself).
    pub fn standing(self: *Judge, kind: shot_log.Kind, where: volume.Box, tag: []const u8, from: Vec, striker: Entity, out: []Entity) usize {
        var count: usize = 0;
        var entities = self.world.entityIterator();
        while (entities.next()) |candidate| {
            if (count == out.len) break;
            if (candidate == striker) continue;
            if (!volume.matchesTag(self.world, candidate, tag)) continue;
            const transform = self.world.getComponent(candidate, components.Transform) orelse continue;
            const now = where.holds(transform.position);
            const pose = lag_comp.poseIn(self.seen, candidate) orelse {
                if (now) append(out, &count, candidate);
                continue;
            };
            const then = pose.there and where.holds(.{ pose.at[0], pose.at[1], pose.at[2], 0 });
            switch (self.stanceIn(pose)) {
                .present => if (now) append(out, &count, candidate),
                .either => if (now or then) append(out, &count, candidate),
                .past => {
                    if (!now and !then) continue;
                    // Only what can be hurt is worth a line in the log.
                    const told = self.world.getComponent(candidate, components.Health) != null;
                    const middle = arrayOf(where.centre);
                    if (!then) {
                        if (told) self.note(kind, .elsewhere, arrayOf(from), middle, candidate, 0);
                        continue;
                    }
                    if (self.behindCover(arrayOf(from), .{ .pose = pose, .now = now }, ~@as(u32, 0))) |hidden| {
                        if (told) self.note(kind, .covered, arrayOf(from), middle, candidate, hidden);
                        continue;
                    }
                    if (told) self.note(kind, if (now) .both else .looked_back, arrayOf(from), middle, candidate, 0);
                    append(out, &count, candidate);
                },
            }
        }
        return count;
    }

    // ─── The three ways ──────────────────────────────────────────────────

    /// How `entity` meets a query about shapes.
    fn stanceOf(self: *const Judge, entity: Entity) Stance {
        const pose = lag_comp.poseIn(self.seen, entity) orelse return .present;
        // A shape only the engine knows is asked where it is.
        if (pose.shape == .none and pose.bones == .none) return .present;
        return self.stanceIn(pose);
    }

    fn stanceIn(self: *const Judge, pose: *const Pose) Stance {
        if (pose.slot == self.slot) return .present;
        // Its number was given again since: another thing, just made.
        if (pose.birth != self.world.entity_table.birth(pose.entity)) return .present;
        return if (pose.loose) .either else .past;
    }

    /// Whether a query with `filter` may meet `pose` in the past: along a `line`,
    /// or by asking who is somewhere.
    fn canMeet(self: *const Judge, pose: *const Pose, filter: Filter, line: bool) bool {
        const by_bones = pose.bones == .all or (line and pose.bones == .lines);
        if (!pose.there or (pose.shape == .none and !by_bones) or self.stanceIn(pose) == .present) return false;
        if (!self.world.isAlive(pose.entity)) return false;
        if (contains(filter.ignore, pose.entity)) return false;
        if (pose.trigger and !filter.include_triggers) return false;
        // One that lies is bodies like any other, as it is in the present.
        const is_character = if (by_bones) pose.bones == .lines else pose.character;
        if (is_character and !filter.include_characters) return false;
        if (filter.walls_only and !pose.wall) return false;
        if (filter.layer_mask == ~@as(u32, 0)) return true;
        return filter.layer_mask & (if (by_bones) self.layerOfParts(pose.entity) else self.layerOf(pose.entity)) != 0;
    }

    /// The layer a character's parts are on: its `Ragdoll`'s, or what carries it.
    fn layerOfParts(self: *const Judge, carrier: Entity) u32 {
        const owner = components.ragdoll_mod.below(self.world, carrier) orelse return self.layerOf(carrier);
        const named = self.world.getComponent(owner, components.Ragdoll).?.getLayer();
        return if (named.len > 0) self.bitOf(named) else self.layerOf(carrier);
    }

    fn layerOf(self: *const Judge, entity: Entity) u32 {
        const name: []const u8 = if (self.world.getComponent(entity, components.Collider)) |collider|
            collider.layer[0..collider.layer_len]
        else if (self.world.getComponent(entity, components.CharacterBody)) |character|
            character.layer[0..character.layer_len]
        else
            "";
        return self.bitOf(name);
    }

    fn bitOf(self: *const Judge, layer: []const u8) u32 {
        const matrix = (self.physics orelse return 1).layerMatrix();
        return @as(u32, 1) << @intCast(@min(matrix.indexOf(layer) orelse 0, 31));
    }

    // ─── Cover ───────────────────────────────────────────────────────────

    /// How long, in ticks, whom the blow meets had been out of reach by the
    /// host's own picture, when that spares them; null when the blow counts.
    fn behindCover(self: *Judge, from: V3, meeting: Meeting, layer_mask: u32) ?u32 {
        if (meeting.now or meeting.pose.slot == 0) return null;
        const simulation = self.physics orelse return null;
        const fair = self.history.fair orelse return null;
        const newest = self.history.newest orelse return null;
        // A query for the players' layer alone passes every wall, and says
        // nothing about which of them is cover: then all are.
        const mask = if (layer_mask & 1 != 0) layer_mask else ~@as(u32, 0);
        const body = self.ownMiddle(newest);
        var back: u32 = 0;
        while (true) : (back += cover_step) {
            const ago = @min(back, fair.cover_ticks);
            const poses = self.history.posesAt(newest -| ago) orelse return null;
            // Not there yet, or somebody else then: nothing to hide behind.
            const pose = lag_comp.poseIn(poses, meeting.pose.entity) orelse return null;
            if (pose.birth != meeting.pose.birth) return null;
            if (self.inTheOpen(simulation, from, pose, poses, mask)) return null;
            if (body) |middle| if (self.inTheOpen(simulation, middle, pose, poses, mask)) return null;
            if (ago == fair.cover_ticks) return ago;
        }
    }

    /// The middle of the body of the player who strikes, as the host has it.
    fn ownMiddle(self: *const Judge, newest: u64) ?V3 {
        const poses = self.history.posesAt(newest) orelse return null;
        for (poses) |*pose| {
            if (pose.slot == self.slot and pose.shape != .none) return self.shapeOf(pose).centre;
        }
        return null;
    }

    /// Whether a straight line from `from` gets to any part of `pose`, with the
    /// moving walls (a door) where `poses` has them.
    fn inTheOpen(self: *const Judge, simulation: *PhysicsWorld, from_place: V3, pose: *const Pose, poses: []const Pose, layer_mask: u32) bool {
        var from = from_place;
        if (self.flat) from[2] = 0;
        const shaped = self.shapeOf(pose);
        const extent = pose_shapes.extentOf(shaped);
        const way = lag_comp.sub(shaped.centre, from);
        const level = @sqrt(way[0] * way[0] + way[2] * way[2]);
        // To the side of the line, level with the ground. In a flat world the
        // sides are up and down.
        const side: V3 = if (self.flat or !(level > 1e-3)) .{ 0, 0, 0 } else .{ -way[2] / level * extent.across * edge, 0, way[0] / level * extent.across * edge };
        const up: V3 = .{ 0, extent.up * edge, 0 };
        const points = [_]V3{
            shaped.centre,
            lag_comp.add(shaped.centre, up),
            lag_comp.sub(shaped.centre, up),
            lag_comp.add(shaped.centre, side),
            lag_comp.sub(shaped.centre, side),
        };
        for (points[0..if (self.flat) 3 else 5]) |point| {
            if (self.isFree(simulation, from, point, poses, layer_mask)) return true;
        }
        return false;
    }

    fn isFree(self: *const Judge, simulation: *PhysicsWorld, from: V3, to: V3, poses: []const Pose, layer_mask: u32) bool {
        const way = lag_comp.sub(to, from);
        const distance = @sqrt(lag_comp.dot(way, way));
        if (!(distance > 1e-3)) return true;
        const unit = lag_comp.scaled(way, 1 / distance);
        var hits: [max_hits]RaycastHit = undefined;
        const count = simulation.raycastAll(vecOf(from), vecOf(unit), distance, .{ .walls_only = true, .layer_mask = layer_mask }, &hits);
        for (hits[0..count]) |hit| {
            // A wall that moves is asked below, where it was; a body a player
            // carries is no wall.
            if (lag_comp.poseIn(self.seen, hit.entity)) |moving| {
                if (moving.wall or moving.slot != 0) continue;
            }
            return false;
        }
        for (poses) |*pose| {
            if (!pose.wall or layer_mask != ~@as(u32, 0) and layer_mask & self.layerOf(pose.entity) == 0) continue;
            const hit = lag_comp.rayPose(self.shapeOf(pose), from, unit) orelse continue;
            if (hit.distance < distance) return false;
        }
        return true;
    }

    // ─── Shapes and lines ────────────────────────────────────────────────

    const Line = struct { from: V3, unit: V3, length: f32, to: V3 };

    /// A script's ray, or null for one that goes nowhere.
    fn lineOf(self: *const Judge, origin: Vec, direction: Vec, max_distance: f32) ?Line {
        const from = self.flattened(origin);
        const way = self.flattened(direction);
        const size = @sqrt(lag_comp.dot(way, way));
        if (!(size > 0) or !std.math.isFinite(size) or !(max_distance > 0)) return null;
        for (from) |lane| if (!std.math.isFinite(lane)) return null;
        const unit = lag_comp.scaled(way, 1 / size);
        const length = @min(max_distance, 1e6);
        return .{ .from = from, .unit = unit, .length = length, .to = lag_comp.add(from, lag_comp.scaled(unit, length)) };
    }

    fn castNow(self: *Judge, origin: Vec, direction: Vec, max_distance: f32, radius: f32, filter: Filter) ?RaycastHit {
        const simulation = self.physics orelse return null;
        if (radius > 0) return simulation.sphereCast(origin, radius, direction, max_distance, filter);
        return simulation.raycastFiltered(origin, direction, max_distance, filter);
    }

    fn castThen(self: *const Judge, pose: *const Pose, line: Line, radius: f32) ?RaycastHit {
        if (pose.bones != .none) return self.castBones(pose, line, radius);
        const shaped = self.shapeOf(pose);
        const hit = (if (radius > 0)
            pose_shapes.sweep(shaped, line.from, line.unit, line.length, radius, self.flat)
        else
            pose_shapes.ray(shaped, line.from, line.unit, line.length)) orelse return null;
        return .{ .entity = hit.entity, .point = vecOf(hit.point), .normal = vecOf(hit.normal), .distance = hit.distance };
    }

    /// Where a line first meets a bone of what `pose` carried, posed as it was
    /// on that player's screen.
    fn castBones(self: *const Judge, pose: *const Pose, line: Line, radius: f32) ?RaycastHit {
        const simulation = self.physics orelse return null;
        const library = self.history.models orelse return null;
        const view = self.history.figuresAt(self.seenAt(pose) orelse return null) orelse return null;
        var best: ?RaycastHit = null;
        for (past_figures.under(view.older, pose.entity)) |*figure| {
            const hit = past_figures.meet(library.frameAllocator(), self.world, simulation, library, &view, figure, vecOf(line.from), vecOf(line.unit), line.length, radius) orelse continue;
            if (best == null or hit.distance < best.?.distance) best = hit;
        }
        return best;
    }

    fn touchedThen(self: *const Judge, pose: *const Pose, asked: Volume) bool {
        if (pose.bones != .all) return asked.touches(self.shapeOf(pose));
        const library = self.history.models orelse return false;
        const view = self.history.figuresAt(self.seenAt(pose) orelse return false) orelse return false;
        return past_figures.touches(library.frameAllocator(), self.world, library, &view, pose.entity, asked);
    }

    /// The tick (fractional) this player's screen had `pose` at.
    fn seenAt(self: *const Judge, pose: *const Pose) ?f64 {
        const others = self.history.viewTick(self.slot) orelse return null;
        return @max(others - @as(f64, @floatFromInt(pose.late)), 0);
    }

    /// `pose` as the geometry takes it: without depth in a flat world.
    fn shapeOf(self: *const Judge, pose: *const Pose) Pose {
        var shaped = pose.*;
        if (!self.flat) return shaped;
        shaped.centre[2] = 0;
        if (shaped.shape == .box) shaped.shape.box[2] = flat_half;
        return shaped;
    }

    fn flattened(self: *const Judge, vector: Vec) V3 {
        var lanes = arrayOf(vector);
        if (self.flat) lanes[2] = 0;
        return lanes;
    }

    // ─── The log ─────────────────────────────────────────────────────────

    fn note(self: *Judge, kind: shot_log.Kind, verdict: shot_log.Verdict, from: V3, to: V3, target: Entity, hidden_for: u32) void {
        const log = self.history.log orelse return;
        var shot = shot_log.Shot{
            .tick = self.history.newest orelse 0,
            .slot = self.slot,
            .kind = kind,
            .verdict = verdict,
            .lag = self.history.lagOf(self.slot),
            .from = from,
            .to = to,
            .target = target,
            .hidden_for = hidden_for,
        };
        if (lag_comp.poseIn(self.seen, target)) |pose| {
            shot.birth = pose.birth;
            if (pose.there) shot.then = pose.*;
            const newest = self.history.posesAt(shot.tick) orelse &.{};
            if (lag_comp.poseIn(newest, target)) |now| shot.now = now.*;
        }
        log.note(shot);
    }
};

fn append(out: []Entity, count: *usize, entity: Entity) void {
    out[count.*] = entity;
    count.* += 1;
}

fn contains(list: []const Entity, entity: Entity) bool {
    return std.mem.indexOfScalar(Entity, list, entity) != null;
}

/// Put `hit` among `out[0..count]`, the nearest first; the farthest falls off
/// when there is no room.
fn insertByDistance(out: []RaycastHit, count: *usize, hit: RaycastHit) void {
    var index = count.*;
    while (index > 0 and out[index - 1].distance > hit.distance) index -= 1;
    if (index == out.len) return;
    if (count.* < out.len) count.* += 1;
    std.mem.copyBackwards(RaycastHit, out[index + 1 .. count.*], out[index .. count.* - 1]);
    out[index] = hit;
}

fn arrayOf(vector: Vec) V3 {
    const lanes: [4]f32 = vector;
    return lanes[0..3].*;
}

fn vecOf(vector: V3) Vec {
    return .{ vector[0], vector[1], vector[2], 0 };
}

test {
    _ = @import("judge_bones_tests.zig");
    _ = @import("judge_tests.zig");
}
