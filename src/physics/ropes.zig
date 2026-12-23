//! **Ropes and cables** (docs/PHYSICS.md → "Ropes and cables"): a `Rope`
//! component becomes a chain of capsule links between its entity's anchor
//! and its target, built as ordinary runtime entities before the frame's
//! `sync`, so either engine gives them bodies and the `Joint`s hold them.
//!
//! The chain: link 0 hangs from the anchor on a `distance` joint whose slack
//! is the winch's — the part of the rope's length that is not a whole link —
//! every other link hangs from the one before it on a `point` joint (a
//! springy `distance` one when `stiffness` asks), and the target gets a
//! `point` joint to the last link (written only when it has none). Winching
//! changes `length`: links nearest the anchor are wound in (their collider
//! off, their tube hidden, parked at the anchor) or paid out again, and the
//! first link out keeps the fractional slack. A hook that moves without a
//! body of its own is followed: the world anchor is re-based when it moves.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const Transform = @import("../math/transform.zig").Transform;

const World = world_mod.World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const null_entity = @import("../ecs/sparse_set.zig").null_entity;
const Rope = components.Rope;
const Joint = components.Joint;
const log = @import("../util/log.zig").scoped(.physics);

/// Most links one rope is built from.
pub const max_segments = components.rope_mod.max_segments;

/// **The mark on a link** — a hidden side-table component (unregistered:
/// never saved, never in the schema or the digest) that says which rope an
/// entity is a link of, so the 3D joint builder can give its constraint the
/// solver iterations a chain needs.
pub const Link = struct {
    rope: Entity,
    index: u8,
};

/// Solver iterations a link's constraint asks Jolt for (the system's
/// defaults are 10 and 2): a chain of 125 g links holding a 5 kg crate
/// converges with these where it crept 5 cm/s without them.
pub const solver_velocity_steps: u32 = 32;
pub const solver_position_steps: u32 = 16;

/// How far the first link's measured length may lag its slack before the
/// winch stalls for a frame (it pays in only as fast as the chain follows).
pub const winch_lag: f32 = 0.05;

/// One rope's links.
pub const Built = struct {
    links: [max_segments]Entity = @splat(null_entity),
    count: u8 = 0,
    /// One link's length, metres.
    piece: f32 = 0,
    /// How many links are out (the rest are wound in, nearest the anchor).
    out: u8 = 0,
    /// The first link's slack on the winch.
    slack: f32 = 0,
    /// The length paid out so far: follows `Rope.length` at `winch_speed`.
    length: f32 = 0,
    /// The world anchor the chain was last based on.
    anchor: math.Vec = math.vec3_zero,
    /// Whether the anchor entity has a body the first link can hold to.
    anchored_to_body: bool = false,
    target: Entity = null_entity,
    wrote_target_joint: bool = false,
    seen: bool = false,
};

/// The ropes' state for one host: the links each built rope owns.
pub const State = struct {
    allocator: std.mem.Allocator,
    built: std.AutoHashMapUnmanaged(Entity, Built) = .empty,
    warned_target_joint: bool = false,

    /// No rope built.
    pub fn init(allocator: std.mem.Allocator) State {
        return .{ .allocator = allocator };
    }

    /// Free the records (the link entities are the world's).
    pub fn deinit(self: *State) void {
        self.built.deinit(self.allocator);
    }

    /// Keep the table in `memory` from here on: where a physics world that can
    /// go back keeps what goes back with it (`PhysicsWorld.memory`). What is in
    /// it moves along.
    pub fn standIn(self: *State, memory: std.mem.Allocator) error{OutOfMemory}!void {
        const moved = try self.built.clone(memory);
        self.built.deinit(self.allocator);
        self.built = moved;
        self.allocator = memory;
    }

    /// Stop and a scene load drop the links with the world; forget them.
    pub fn reset(self: *State) void {
        self.built.clearRetainingCapacity();
        self.warned_target_joint = false;
    }
};

/// Before the frame's `sync`: build what is new, winch what changed, take
/// away what is gone.
pub fn beforeSync(state: *State, world: *World, dt: f32) void {
    var records = state.built.valueIterator();
    while (records.next()) |record| record.seen = false;

    for (world.entitiesWith(Rope)) |entity| {
        const rope = world.getComponentMut(entity, Rope) orelse continue;
        if (world.getComponent(entity, Transform) == null) continue;
        if (!rope.enabled) {
            if (state.built.getPtr(entity)) |record| unbuild(world, record);
            _ = state.built.remove(entity);
            rope.built = false;
            rope.segment_count = 0;
            continue;
        }
        var record = state.built.getPtr(entity);
        // The links are gone (a snapshot restored under a running kit), or
        // the rope was re-shaped: build again.
        if (record != null and (!world.isAlive(record.?.links[0]) or record.?.count != clampSegments(rope.segments) or record.?.target != rope.target)) {
            unbuild(world, record.?);
            _ = state.built.remove(entity);
            record = null;
        }
        if (record == null) {
            const made = build(state, world, entity, rope.*) catch |err| {
                log.warn("entity {d}: no rope ({s})", .{ entity, @errorName(err) });
                continue;
            };
            state.built.put(state.allocator, entity, made) catch continue;
            record = state.built.getPtr(entity);
        }
        const live = record.?;
        live.seen = true;
        winch(world, entity, rope.*, live, dt);
        rope.built = true;
        rope.segment_count = live.out;
        rope.slack = live.slack;
    }

    var stale: std.ArrayList(Entity) = .empty;
    defer stale.deinit(state.allocator);
    var entries = state.built.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.seen) continue;
        stale.append(state.allocator, entry.key_ptr.*) catch continue;
    }
    for (stale.items) |entity| {
        if (state.built.getPtr(entity)) |record| unbuild(world, record);
        _ = state.built.remove(entity);
    }
}

fn clampSegments(segments: u8) u8 {
    return @intCast(@min(@max(@as(usize, segments), 1), max_segments));
}

/// The rope's world anchor: its entity's position plus the anchor, turned.
fn anchorOf(world: *const World, entity: Entity, rope: Rope) math.Vec {
    const own = world_matrices.transformOf(world, entity);
    return own.position + math.rotate(own.rotation, rope.anchor);
}

fn targetAnchorOf(world: *const World, rope: Rope) ?math.Vec {
    if (rope.target == null_entity or !world.isAlive(rope.target)) return null;
    if (world.getComponent(rope.target, Transform) == null) return null;
    const other = world_matrices.transformOf(world, rope.target);
    return other.position + math.rotate(other.rotation, rope.target_anchor);
}

/// The links, from the anchor toward the target (or straight down).
fn build(state: *State, world: *World, entity: Entity, rope: Rope) !Built {
    const count = clampSegments(rope.segments);
    const piece = @max(rope.length, 0.05) / @as(f32, @floatFromInt(count));
    const anchor = anchorOf(world, entity, rope);
    var direction = math.vec3(0, -1, 0);
    if (targetAnchorOf(world, rope)) |far| {
        const span = far - anchor;
        const size = @sqrt(span[0] * span[0] + span[1] * span[1] + span[2] * span[2]);
        if (size > 1.0e-3) direction = span * math.splat(1 / size);
    }
    // A link stands on its own +Y; its top (toward the anchor) is +Y, so
    // +Y has to point back along the rope.
    const rotation = rotationFromTo(math.vec3(0, 1, 0), -direction);
    const radius = @max(rope.radius, 0.005);
    const link_mass = @max(rope.mass, 0.001) / @as(f32, @floatFromInt(count));

    var made = Built{
        .count = count,
        .piece = piece,
        .anchor = anchor,
        .length = @max(rope.length, 0.05),
        .anchored_to_body = world.getComponent(entity, components.RigidBody) != null and world.getComponent(entity, components.Collider) != null,
        .target = rope.target,
    };
    errdefer unbuild(world, &made);
    for (0..count) |index| {
        const along = (@as(f32, @floatFromInt(index)) + 0.5) * piece;
        const link = try world.createNamedEntity("Rope link");
        made.links[index] = link;
        try world.setComponent(link, Link, .{ .rope = entity, .index = @intCast(index) });
        try world.setComponent(link, Transform, .{
            .position = anchor + direction * math.splat(along),
            .rotation = rotation,
            .scale = math.vec3(radius * 2, piece, radius * 2),
        });
        try world.setComponent(link, components.RigidBody, .{ .mass = link_mass, .friction = 0.6, .restitution = 0.05, .linear_damping = 0.1, .angular_damping = 0.3 });
        try world.setComponent(link, components.Collider, .{ .shape = .capsule, .radius = radius, .height = @max(piece, radius * 2 + 0.001) });
        var renderer = components.MeshRenderer{};
        renderer.setMesh("cylinder");
        renderer.setMaterial(rope.getMaterial());
        try world.setComponent(link, components.MeshRenderer, renderer);
        // Every link's joint is written by `winch`, which knows which are out.
    }
    _ = state;
    return made;
}

/// The winch: how many links are out and what the first one's slack is,
/// from `length`; then every link's joint and the target's, as they need
/// to be now.
fn winch(world: *World, entity: Entity, rope: Rope, record: *Built, dt: f32) void {
    const count: usize = record.count;
    const piece = record.piece;
    // Toward the asked length at the winch's speed, never in one jump: a
    // metre cut out of a hanging chain is a violation the solver drags
    // closed over seconds, a centimetre a frame it closes at once.
    const wanted = @max(rope.length, 0.05);
    const step = @max(rope.winch_speed, 0.01) * @max(dt, 0);
    // Winding in stalls while the first link out is still catching up (its
    // measured length past the slack it was given): a winch under load pays
    // in only as fast as the chain follows.
    const lagging = blk: {
        if (record.out == 0 or record.out > record.count) break :blk false;
        const first = record.links[record.count - record.out];
        if (!world.isAlive(first)) break :blk false;
        const joint = world.getComponent(first, Joint) orelse break :blk false;
        break :blk joint.kind == .distance and joint.value > record.slack + winch_lag;
    };
    if (record.length < wanted) record.length = @min(record.length + step, wanted);
    if (record.length > wanted and !lagging) record.length = @max(record.length - step, wanted);
    var out: usize = @intFromFloat(@floor(record.length / piece + 1.0e-4));
    out = @min(@max(out, 1), count);
    const slack = @max(record.length - @as(f32, @floatFromInt(out)) * piece, 0);
    const wound = count - out;
    record.out = @intCast(out);
    record.slack = slack;

    // A hook with no body that moved: re-base the world anchor.
    const anchor = anchorOf(world, entity, rope);
    record.anchor = anchor;

    for (record.links[0..count], 0..) |link, index| {
        if (!world.isAlive(link)) continue;
        const is_out = index >= wound;
        if (world.getComponentMut(link, components.Collider)) |collider| collider.enabled = is_out;
        if (world.getComponentMut(link, components.MeshRenderer)) |renderer| renderer.visible = is_out;
        if (!is_out) {
            world.removeComponent(link, Joint);
            if (world.getComponentMut(link, Transform)) |transform| transform.position = anchor;
            continue;
        }
        const top = math.vec3(0, piece * 0.5, 0);
        var joint: Joint = undefined;
        if (index == wound and slack > 1.0e-3) {
            // The first link out hangs from the anchor with the winch's slack.
            joint = .{
                .kind = .distance,
                .target = if (record.anchored_to_body) entity else null_entity,
                .anchor = top,
                .target_anchor = if (record.anchored_to_body) rope.anchor else anchor,
                .min_distance = 0,
                .max_distance = slack,
                .spring_frequency = rope.stiffness,
            };
        } else if (index == wound) {
            // No slack: a ball joint at the anchor (a distance joint of no
            // length has no direction to hold along).
            joint = .{
                .kind = .point,
                .target = if (record.anchored_to_body) entity else null_entity,
                .anchor = top,
            };
        } else if (rope.stiffness > 0) {
            joint = .{
                .kind = .distance,
                .target = record.links[index - 1],
                .anchor = top,
                .target_anchor = math.vec3(0, -piece * 0.5, 0),
                .spring_frequency = rope.stiffness,
            };
        } else {
            joint = .{ .kind = .point, .target = record.links[index - 1], .anchor = top };
        }
        // Only a real change: a joint rewritten with the same numbers is not
        // rebuilt, and a runtime field (`value`) is kept.
        if (world.getComponent(link, Joint)) |existing| {
            var same = existing.*;
            same.value = joint.value;
            same.broken = joint.broken;
            same.reported = joint.reported;
            if (std.meta.eql(same, joint)) continue;
        }
        world.setComponent(link, Joint, joint) catch {};
    }

    // The target hangs from the last link.
    if (rope.target != null_entity and world.isAlive(rope.target) and world.getComponent(rope.target, components.RigidBody) != null) {
        const last = record.links[count - 1];
        if (world.getComponent(rope.target, Joint)) |existing| {
            if (existing.target != last and !record.wrote_target_joint) {
                // Its own joint: leave it, say so once.
                return;
            }
            if (existing.target == last) return;
        }
        world.setComponent(rope.target, Joint, .{ .kind = .point, .target = last, .anchor = rope.target_anchor }) catch return;
        record.wrote_target_joint = true;
    }
}

/// Destroy the links and take back the target's joint if the rope wrote it.
fn unbuild(world: *World, record: *Built) void {
    for (record.links[0..record.count]) |link| {
        if (link != null_entity and world.isAlive(link)) world.destroyEntity(link);
    }
    if (record.wrote_target_joint and record.target != null_entity and world.isAlive(record.target)) {
        world.removeComponent(record.target, Joint);
    }
    record.count = 0;
    record.wrote_target_joint = false;
}

/// The shortest rotation taking unit `from` to unit `to` (x, y, z, w).
pub fn rotationFromTo(from: math.Vec, to: math.Vec) math.Quat {
    const dot = from[0] * to[0] + from[1] * to[1] + from[2] * to[2];
    if (dot > 0.99999) return math.qidentity;
    if (dot < -0.99999) {
        // Opposite: half a turn about any axis at right angles.
        var axis = math.vec3(1, 0, 0);
        if (@abs(from[0]) > 0.9) axis = math.vec3(0, 0, 1);
        return math.quatFromAxisAngle(axis, std.math.pi);
    }
    const cross = math.vec3(
        from[1] * to[2] - from[2] * to[1],
        from[2] * to[0] - from[0] * to[2],
        from[0] * to[1] - from[1] * to[0],
    );
    const w = 1 + dot;
    const size = @sqrt(cross[0] * cross[0] + cross[1] * cross[1] + cross[2] * cross[2] + w * w);
    return .{ cross[0] / size, cross[1] / size, cross[2] / size, w / size };
}
