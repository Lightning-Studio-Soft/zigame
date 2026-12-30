//! **Host-authoritative state sync** (docs/NETWORKING.md → "State sync"): the
//! third sync model beside `lockstep.zig` and `rollback.zig`, for a game whose
//! simulation does not roll back cheaply — physics at scale.
//!
//! The **host** simulates everything, taking each client's input frames a
//! fixed delay after that client pressed them (enough to cover the trip), and
//! many times a second sends each client a **snapshot**: what changed about
//! each `Replicated` entity since the last state that client acknowledged,
//! quantised through the registry (`replication.zig`), the most important
//! first when there is more than a snapshot may carry (a priority
//! accumulator: the entity's own `priority`, how near it is to that client's
//! player, how long since it was last sent). Of replicated entities that appear
//! or go every client is told, reliably (`roster.zig`).
//!
//! A **client** simulates only its own player — the entities under the
//! `PlayerSlot` it plays — from its own input at once (prediction), and draws
//! everything else about 100 ms in the past, blended between the two
//! snapshots around that moment (a jitter buffer and interpolation), carried
//! forward at its last velocity for at most a quarter second when snapshots
//! stop coming. When a snapshot says where the host had its player after a
//! given input, the client compares that with where it had predicted it after
//! the same input: the difference is the **correction** — measured, and
//! smoothed in over the next ticks rather than snapped.
//!
//! **What a client runs** (the authority rule, `stripForClient`): the host is
//! the game, so on a client every entity that is not its own player's keeps
//! only what draws it and what it collides with. Scripts are switched off, the
//! behaviour components and the physics drivers (`ActiveRagdoll`, `Grab`,
//! `Vehicle`, `Buoyancy`, `CharacterBody`) are removed, a replicated dynamic
//! body turns into a kinematic trigger (it moves where the snapshots say and
//! pushes nothing: being shoved by where something WAS 200 ms ago is a worse
//! error than the host's shove arriving as a correction — until it rests near
//! the player and is predicted, `state_sync_client.zig`), and
//! a `Breakable` cannot break from a local contact — the host breaks it, and
//! the client shatters its copy when the host's loses its body.
//!
//! This file holds what both ends share: the options, the numbers, the message
//! formats. `state_sync_host.zig` and `state_sync_client.zig` are the two ends.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const component_registry = @import("../ecs/component_registry.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const math = @import("../math/vec.zig");
const physics_mod = @import("../physics/physics.zig");
const input_frame_mod = @import("input_frame.zig");
const session_mod = @import("session.zig");
const channel_mod = @import("channel.zig");
const Shelf = @import("shelf.zig").Shelf;
const Stripped = @import("../story/timeline_cast.zig").Stripped;

const World = world_mod.World;
const ComponentRegistry = component_registry.ComponentRegistry;
const Entity = sparse_set.Entity;
const null_entity = sparse_set.null_entity;
const InputFrame = input_frame_mod.InputFrame;
const Shape = input_frame_mod.Shape;

pub const host = @import("state_sync_host.zig");
pub const client = @import("state_sync_client.zig");
pub const Host = host.Host;
pub const Client = client.Client;
/// Which entities a client has at all (interest management).
pub const relevance = @import("relevance.zig");
/// "Did this hit, as the attacker saw it": the players' pose history.
pub const lag_comp = @import("lag_comp.zig");
/// The characters of that history that are met bone by bone.
pub const past_figures = @import("past_figures.zig");
pub const shot_log = @import("shot_log.zig");

/// A tick, in seconds.
pub const tick_seconds: f32 = 1.0 / 60.0;
/// Frames one input message carries (the newest last), so a lost datagram
/// costs nothing unless this many in a row are lost.
pub const input_redundancy: usize = 12;
/// Ticks of frames a side keeps.
pub const frame_ring: usize = 256;

/// The knobs of one match (both ends).
pub const Options = struct {
    /// Ticks between two snapshots to a client: 2 is thirty a second.
    snapshot_interval: u32 = 2,
    /// Bytes one snapshot may carry (null: a thirtieth of the project's
    /// `net.bytes_per_second`, 1,000 unless it says so); what does not fit
    /// waits, by priority. What a client is told of who appeared (`roster.zig`)
    /// comes out of the same budget, and leaves the snapshot a quarter of it at
    /// least.
    snapshot_budget: ?usize = null,
    /// How far in the past a client draws the others, milliseconds.
    interpolation_ms: f32 = 100,
    /// The longest a client carries an entity forward when its snapshots
    /// stop, milliseconds.
    extrapolation_ms: f32 = 250,
    /// How much of what is left of a correction one tick takes in.
    correction_rate: f32 = 0.2,
    /// The most one tick moves a predicted player to correct it, metres.
    correction_step_max: f32 = 0.05,
    /// Further off than this, metres, a thing was put elsewhere by the host (a
    /// respawn, a portal): it is there at once, and does not slide. One drawn
    /// from the snapshots may go this far and twice what its speed makes.
    correction_jump: f32 = 3,
    /// Distance from a client's player at which an entity's priority halves.
    priority_distance: f32 = 10,
    /// Ticks of each client's frames the host holds before it starts (null:
    /// from the jitter).
    input_delay: ?u32 = null,
    /// A prop (a body dynamic on the host) this close to the own player, in
    /// metres, is simulated by the client in the present; 0 never.
    prediction_radius: f32 = 1.5,
    /// The furthest a lag-compensated query looks back for a client, ms
    /// (`lag_comp.zig`): its view lag — a round trip, the input buffer and the
    /// interpolation, about 540 ms at 150 ms each way — is held to this. Null:
    /// the project's `net.rewind_max_ms`: 500 unless it says so, 700 with fair
    /// hits.
    rewind_max_ms: ?f32 = null,
};

/// What one end did, in one shape (the host's and a client's numbers).
pub const Stats = struct {
    // ── the host ──
    snapshots_sent: u64 = 0,
    entries_sent: u64 = 0,
    /// Frames a client's slot needed that had not arrived (the last one was held).
    late_inputs: u64 = 0,
    spawns_sent: u64 = 0,
    despawns_sent: u64 = 0,
    /// The input delay the host holds for its clients, ticks (the largest).
    input_delay: u32 = 0,
    /// Lag-compensated queries that looked into the past (`lag_comp.zig`).
    rewinds: u64 = 0,
    /// With `net.fair_hits`: how the players' blows came out (`judge.zig`).
    hits: shot_log.Tally = .{},
    // ── relevance (`relevance.zig`) ──
    /// Replicated entities a client has: the host's mean over its clients
    /// and the most any one has (at the last snapshot); a client's own.
    relevant: u32 = 0,
    relevant_max: u32 = 0,
    /// Entities that left a client's relevance and came back: the host, told
    /// to every client; a client, heard.
    relevance_leaves: u64 = 0,
    relevance_enters: u64 = 0,
    // ── a client ──
    snapshots_received: u64 = 0,
    /// Entity states rebuilt from snapshots.
    entries_decoded: u64 = 0,
    /// Entries that could not be read: of an entity not told of here yet, or
    /// against a baseline that is gone (then the snapshot is not acknowledged).
    entries_skipped: u64 = 0,
    /// Corrections of the own player: how many, the largest and their sum, cm.
    corrections: u64 = 0,
    correction_max_cm: f64 = 0,
    correction_sum_cm: f64 = 0,
    /// The client tick the largest correction was about.
    correction_max_tick: u64 = 0,
    /// The largest correction of any one part of the own player, cm.
    part_correction_max_cm: f64 = 0,
    /// Frames an entity was carried forward past its newest snapshot.
    extrapolated_frames: u64 = 0,
    /// The largest step an entity drawn from the snapshots was drawn making
    /// that its velocity does not explain, cm (a pop).
    pop_max_cm: f64 = 0,
    /// The largest jump fresher data asked of one, smoothed away instead, cm.
    snap_max_cm: f64 = 0,
    /// Interpolation delay, summed over frames (ms) and the frames.
    interpolation_ms_sum: f64 = 0,
    interpolation_frames: u64 = 0,
    spawns_received: u64 = 0,
    despawns_received: u64 = 0,
    /// Props brought to the present near the player, and sent back.
    promotions: u64 = 0,
    demotions: u64 = 0,
    /// Corrections of those props: how many, the largest, cm.
    prop_corrections: u64 = 0,
    prop_correction_max_cm: f64 = 0,

    /// The mean correction, cm.
    pub fn correctionMeanCm(self: *const Stats) f64 {
        return if (self.corrections == 0) 0 else self.correction_sum_cm / @as(f64, @floatFromInt(self.corrections));
    }

    /// The mean interpolation delay, ms.
    pub fn interpolationMs(self: *const Stats) f64 {
        return if (self.interpolation_frames == 0) 0 else self.interpolation_ms_sum / @as(f64, @floatFromInt(self.interpolation_frames));
    }

    /// Lag-compensated queries a simulated second, over `ticks`.
    pub fn rewindsPerSecond(self: *const Stats, ticks: u64) f64 {
        if (ticks == 0) return 0;
        return @as(f64, @floatFromInt(self.rewinds)) / (@as(f64, @floatFromInt(ticks)) * @as(f64, tick_seconds));
    }
};

// ─── Messages ────────────────────────────────────────────────────────────────
//
// sync_input (client → host, unreliable, every client tick):
//   u64 newest client tick | u8 count | count × frame (oldest first; a bit per
//   digital action, then 16 bits per axis action: the map's own length,
//   `input_frame.Shape.encode`; `redundancyFor` the count)
//   | u32 newest fully read snapshot seq + 1 (0: none) | u32 the 32 before it
//   | count × u8 view lag: how far behind its own tick the client drew the
//   others when that frame was pressed, quarter ticks (`lag_comp.zig`)
// actions (client → host, unreliable): what its player started and the host has
//   not decided yet (`actions.encode`)
// snapshot (host → client, unreliable): a bit stream
//   varint seq | varint host tick | varint last applied client tick + 1 (0: none)
//   | what the host decided of the client's actions (`actions.Inbox.writeAnswers`)
//   | bit: its scene's clock follows, f32 seconds (`scene_clock.zig`)
//   | varint entries | entries: varint host id, varint baseline (0: the
//   default record; to `host.max_baseline_age`: seq − baseline seq; above, the
//   default record too, of the thing `host.referenceTo` says), varint payload
//   bits, payload
// roster (host → client, reliable): the next bytes of one stream, who appears
//   and who goes (`roster.zig`, a thing's description in `description.zig`)
// roster_ack (client → host, reliable): varint, how many entries it has read
// loaded (client → host, reliable): its game went to another scene, the
//   `LoadedMessage`

/// **A client's game went to another scene** (docs/NETWORKING.md → "The next
/// level"): the how manieth time, and which scene (`scene_record.keyOf`).
pub const LoadedMessage = struct {
    load: u32,
    key: u64,

    pub const len: usize = 4 + 8;

    pub fn encode(self: LoadedMessage) [len]u8 {
        var bytes: [len]u8 = undefined;
        std.mem.writeInt(u32, bytes[0..4], self.load, .little);
        std.mem.writeInt(u64, bytes[4..12], self.key, .little);
        return bytes;
    }

    pub fn decode(bytes: []const u8) ?LoadedMessage {
        if (bytes.len != len) return null;
        return .{ .load = std.mem.readInt(u32, bytes[0..4], .little), .key = std.mem.readInt(u64, bytes[4..12], .little) };
    }
};

/// The input message's fixed part: tick, count, the two ack words.
pub const input_header_len: usize = 8 + 1 + 4 + 4;

/// Frames an input message repeats for frames of `shape`: `input_redundancy`,
/// or as many as one message holds (a map of many actions).
pub fn redundancyFor(shape: Shape) usize {
    const room = channel_mod.max_message_len - input_header_len;
    return std.math.clamp(room / (shape.wireLen() + 1), 1, input_redundancy);
}

/// The longest input message for frames of `shape`.
pub fn inputMessageMax(shape: Shape) usize {
    return input_header_len + redundancyFor(shape) * (shape.wireLen() + 1);
}

/// **A client's input message**: its newest tick, the frames before it in the
/// fixed encoding (`input_frame.Shape.encode`, the map's own length each),
/// its acks of the host's snapshots and each frame's view lag.
pub const InputMessage = struct {
    newest_tick: u64,
    count: usize = 0,
    ack_newest: ?u32 = null,
    ack_mask: u32 = 0,
    /// Each frame's view lag, quarter ticks (`lag_comp.zig`).
    view_lags: [input_redundancy]u8 = @splat(0),
    /// The frames, oldest first: `count` of `shape.wireLen()` bytes, one
    /// after another (a decoded message's are the bytes it was read from).
    frames: []const u8 = &.{},
    shape: Shape = .{},

    /// Frame `index`'s bytes.
    pub fn frameBytes(self: *const InputMessage, index: usize) []const u8 {
        const len = self.shape.wireLen();
        return self.frames[index * len ..][0..len];
    }

    pub fn encode(self: *const InputMessage, out: []u8) []const u8 {
        std.debug.assert(self.frames.len == self.count * self.shape.wireLen());
        std.debug.assert(out.len >= input_header_len + self.frames.len + self.count);
        std.mem.writeInt(u64, out[0..8], self.newest_tick, .little);
        out[8] = @intCast(self.count);
        var offset: usize = 9;
        @memcpy(out[offset..][0..self.frames.len], self.frames);
        offset += self.frames.len;
        std.mem.writeInt(u32, out[offset..][0..4], if (self.ack_newest) |seq| seq +% 1 else 0, .little);
        std.mem.writeInt(u32, out[offset + 4 ..][0..4], self.ack_mask, .little);
        offset += 8;
        @memcpy(out[offset..][0..self.count], self.view_lags[0..self.count]);
        return out[0 .. offset + self.count];
    }

    /// Read a client's message against this side's map (`shape`): each frame
    /// exactly the map's length, no bit past its last digital action. The
    /// frames stay in `bytes`.
    pub fn decode(bytes: []const u8, shape: Shape) error{Malformed}!InputMessage {
        if (bytes.len < input_header_len) return error.Malformed;
        var message = InputMessage{ .newest_tick = std.mem.readInt(u64, bytes[0..8], .little), .shape = shape };
        if (message.newest_tick == std.math.maxInt(u64)) return error.Malformed;
        message.count = bytes[8];
        if (message.count > input_redundancy or message.count > message.newest_tick + 1) return error.Malformed;
        const len = shape.wireLen();
        if (bytes.len != input_header_len + message.count * (len + 1)) return error.Malformed;
        var offset: usize = 9;
        message.frames = bytes[offset..][0 .. message.count * len];
        for (0..message.count) |index| try shape.checkBytes(message.frameBytes(index));
        offset += message.frames.len;
        const newest = std.mem.readInt(u32, bytes[offset..][0..4], .little);
        message.ack_newest = if (newest == 0) null else newest - 1;
        message.ack_mask = std.mem.readInt(u32, bytes[offset + 4 ..][0..4], .little);
        offset += 8;
        @memcpy(message.view_lags[0..message.count], bytes[offset..][0..message.count]);
        return message;
    }
};

// ─── Who owns what ───────────────────────────────────────────────────────────

/// The player slot an entity belongs to: its own `PlayerSlot`'s or its
/// nearest ancestor's, 0 for none.
pub fn ownerSlot(world: *const World, entity: Entity) u8 {
    var current: ?Entity = entity;
    var depth: usize = 0;
    while (current) |at| : (depth += 1) {
        if (depth > 64) return 0;
        if (world.getComponent(at, components.PlayerSlot)) |slot| return slot.slot;
        current = world.getParent(at);
    }
    return 0;
}

/// **On a server what stands above a slot's told things is told of too**, though
/// it has no `Replicated`: a ragdoll's root, which does not move. The server
/// clears every slot and makes its things anew for who takes it (`server.zig`),
/// and else no client could know that the scene's root went, or what the new
/// parts are under. It is told to whoever is told of one of them, and each of
/// them is judged by itself, as in a match that a person hosts. Both ends ask
/// for this as their game enters a scene.
pub fn tellOfRoots(world: *World) error{OutOfMemory}!void {
    for (world.entitiesWith(components.PlayerSlot)) |entity| {
        if (world.getComponent(entity, components.Replicated) != null) continue;
        if (world.getParent(entity)) |above| if (ownerSlot(world, above) != 0) continue;
        var parts = relevance.Parts.under(world, entity);
        if (parts.next() == null) continue;
        world.setComponent(entity, components.Replicated, .{ .audience = .parts }) catch return error.OutOfMemory;
    }
}

/// **How a body moves, as the wire says it**, in m/s; null when nothing moving
/// answers to `entity`. A character on the ground goes up and down with its
/// ground: its own velocity still holds the tick of gravity that keeps it there,
/// and in the tick it lands the whole of its fall, and a client that hears
/// nothing newer from somebody who stands still would carry them into the floor.
pub fn wireVelocity(simulation: *physics_mod.PhysicsWorld, entity: Entity) ?[3]f32 {
    const velocity = simulation.getVelocity(entity) orelse return null;
    var says: [3]f32 = .{ velocity[0], velocity[1], velocity[2] };
    const ground = simulation.groundInfo(entity) orelse return says;
    if (ground.grounded) says[1] = @max(says[1], ground.velocity[1]);
    return says;
}

/// Ticks between two snapshots that carry a thing, as its own
/// `Replicated.rate` asks; 0: every snapshot may.
pub fn sendInterval(replicated: *const components.Replicated, snapshot_interval: u32) u32 {
    if (!(replicated.rate > 0)) return 0;
    const ticks: u32 = @intFromFloat(@round(1 / (tick_seconds * @max(replicated.rate, slowest_rate))));
    return if (ticks > snapshot_interval) ticks else 0;
}

/// A rate below this counts as this, times a second.
const slowest_rate: f32 = 0.1;
/// The most a thing is drawn behind the others for its own rate, ticks.
pub const max_later: u32 = 60;

/// **How many ticks behind the others a client draws a thing** that is sent
/// less often than there are snapshots: so many that one of it is known on
/// either side of the moment drawn, and it moves as smoothly as they do.
pub fn drawnLater(replicated: *const components.Replicated, snapshot_interval: u32) u32 {
    return @min(sendInterval(replicated, snapshot_interval) -| snapshot_interval, max_later);
}

/// A world point for `local_position` as `entity`'s local position (its
/// parent's world transform applied).
pub fn worldPoint(world: *const World, entity: Entity, local_position: [3]f32) [3]f32 {
    const parent = world.getParent(entity) orelse return local_position;
    const matrix = world_matrices.worldOf(world, parent);
    const rows: [4][4]f32 = .{ matrix[0], matrix[1], matrix[2], matrix[3] };
    var out: [3]f32 = undefined;
    for (&out, 0..) |*lane, column| {
        lane.* = local_position[0] * rows[0][column] + local_position[1] * rows[1][column] + local_position[2] * rows[2][column] + rows[3][column];
    }
    return out;
}

/// A world direction brought into `entity`'s parent's space (a velocity
/// carried forward on a local position).
pub fn localDirection(world: *const World, entity: Entity, direction: [3]f32) [3]f32 {
    const parent = world.getParent(entity) orelse return direction;
    const rotation = world_matrices.transformOf(world, parent).rotation;
    const inverse = math.vec4(-rotation[0], -rotation[1], -rotation[2], rotation[3]);
    const turned = math.rotate(inverse, math.vec3(direction[0], direction[1], direction[2]));
    return .{ turned[0], turned[1], turned[2] };
}

/// Components a client keeps on an entity that is not its own, besides the
/// ones in these categories: what draws it, what it sounds like, what it
/// collides with.
const kept_categories = [_][]const u8{ "Transform", "Rendering", "UI", "Audio", "Effects", "Animation", "General", "Prefab", "Game", "Network", "Scene", "Scripting" };
/// Physics components a client keeps on an entity that is not its own.
const kept_physics = [_][]const u8{ "RigidBody", "Collider", "Joint", "Rope", "Breakable" };
/// Behaviours a client keeps on an entity that is not its own (they drive
/// nothing another peer owns). What a level says about its walkable ground is
/// part of the level: a client asks for a way over the same ground as the host.
/// A `SpriteAnimator` only turns a picture's pages: every machine does that by
/// itself, `state` is what is worth sending.
const kept_behaviours = [_][]const u8{ "PlayerSlot", "FollowCamera", "Tag", "SpriteAnimator", "NavArea", "NavLink", "NavMesh" };

/// Whether a client keeps the component on an entity that is not its own.
pub fn isKept(meta_name: []const u8, category: []const u8) bool {
    for (kept_behaviours) |name| {
        if (std.mem.eql(u8, name, meta_name)) return true;
    }
    if (std.mem.eql(u8, category, "Physics")) {
        for (kept_physics) |name| {
            if (std.mem.eql(u8, name, meta_name)) return true;
        }
        return false;
    }
    for (kept_categories) |name| {
        if (std.mem.eql(u8, name, category)) return true;
    }
    return false;
}

/// A body the host simulates, drawn on a client from the snapshots: moved
/// where they say (kinematic) and pushing nothing (a trigger), so the client's
/// own player is never shoved by where something WAS — the host's push
/// arrives as a correction instead.
pub fn proxyBody(body: *components.RigidBody) void {
    body.motion = .kinematic;
    body.is_trigger = true;
}

/// The same body simulated by the client (a predicted prop): dynamic and solid.
pub fn predictedBody(body: *components.RigidBody) void {
    body.motion = .dynamic;
    body.is_trigger = false;
}

/// **The authority rule, on one entity of a client's world** that is not the
/// client's own: its scripts off, its behaviours and physics drivers gone (to
/// `shelf`, when there is one, for the actions that need them), a replicated
/// dynamic body a kinematic trigger (`proxyBody`), a `Breakable` that no local
/// contact breaks. A film still knows how tall they are and which way they face.
pub fn stripForClient(world: *World, registry: *const ComponentRegistry, entity: Entity, replicated: bool, shelf: ?*Shelf) void {
    Stripped.note(world, entity);
    if (shelf) |kept| kept.put(world, registry, entity) else for (registry.allMetas()) |*meta| {
        if (!world.hasComponentByMeta(entity, meta)) continue;
        if (isKept(meta.name, meta.category)) continue;
        world.removeComponentByMeta(entity, meta);
    }
    hush(world, entity, replicated);
}

/// **The half of the rule that is about what a client keeps**: it is here, and
/// does nothing by itself. Twice is as good as once, so it is said again after
/// whatever may have woken something (an action that switched a script on).
pub fn hush(world: *World, entity: Entity, replicated: bool) void {
    if (world.getComponentMut(entity, components.ScriptComponent)) |script| script.enabled = false;
    if (world.getComponentMut(entity, components.SpriteAnimator)) |animator| {
        // What follows from the end of a clip is the host's.
        animator.reaction_count = 0;
        const sent = if (world.getComponent(entity, components.Replicated)) |spec| spec.sends("Sprite", "frame") else false;
        // The host turns the pages here: the clips would turn them back.
        if (sent) world.removeComponent(entity, components.SpriteAnimator);
    }
    if (replicated) {
        if (world.getComponentMut(entity, components.RigidBody)) |body| {
            if (body.motion == .dynamic) proxyBody(body);
        }
    }
    if (world.getComponentMut(entity, components.Breakable)) |breakable| breakable.threshold = 1.0e9;
}

test {
    _ = @import("state_sync_tests.zig");
    _ = @import("scene_clock_tests.zig");
    _ = @import("state_sync_part.zig");
    _ = @import("story_share.zig");
    _ = @import("story_match_tests.zig");
    _ = @import("story_copies_tests.zig");
    _ = @import("story_absent_tests.zig");
    _ = @import("story_quests_tests.zig");
    _ = @import("evening_scene_tests.zig");
    _ = @import("next_level_tests.zig");
    _ = @import("weather_match_tests.zig");
    _ = relevance;
    _ = lag_comp;
    _ = past_figures;
}
