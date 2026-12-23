//! **Whose turn it is to look** (docs/NETWORKING.md → "Who is told"): the rays
//! of one snapshot, shared between the players, so that nobody is blind because
//! others have much to look at.
//!
//! The players take turns, one thing each, and a snapshot begins with the
//! player after the one who had the last turn of the snapshot before. Of a
//! player's things the one that waited longest comes first, somebody's player
//! four times as soon as a crate; of those that waited as long, the nearest.
//! A thing right before them (`sight.near`), and one nobody can say the size
//! of, takes no ray at all.
//!
//! A turn is a few rays (`sight.rays_a_turn`), so a thing in plain view is seen
//! in its first one. One that is not goes to the end of the line for the other
//! ways to look at it, and where the rays end it goes on with those of the next
//! snapshot: until all were tried nothing is said of it, and a client keeps what
//! it has.
const std = @import("std");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const relevance = @import("relevance.zig");
const sight = @import("sight.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const sync = @import("state_sync.zig");

const Allocator = std.mem.Allocator;
const Entity = sparse_set.Entity;
const Scene = relevance.Scene;
const Size = sight.Size;
const Viewer = relevance.Viewer;

/// Rays the host casts a snapshot, for all its clients.
pub const rays_a_snapshot: u32 = 2048;
/// How much sooner somebody's player comes up again than another thing.
const player_weight: i64 = 4;
/// Ticks a thing never looked at counts as having waited: what just appeared
/// comes before what was looked at a moment ago.
const new_waited: i64 = 60;

const Pair = struct {
    thing: Entity,
    size: Size,
    /// Turns it had in this snapshot.
    turns: u8 = 0,
    waited: i64,
    distance: f32,

    fn order(_: void, one: Pair, other: Pair) std.math.Order {
        if (one.turns != other.turns) return std.math.order(one.turns, other.turns);
        if (one.waited != other.waited) return std.math.order(other.waited, one.waited);
        if (one.distance != other.distance) return std.math.order(one.distance, other.distance);
        return std.math.order(one.thing, other.thing);
    }
};

const Line = std.PriorityQueue(Pair, void, Pair.order);

pub const Turns = struct {
    allocator: Allocator,
    /// The things to look at, a line for each player.
    lines: std.ArrayList(Line) = .empty,
    /// The slot that had the last turn.
    last: u8 = 0,

    pub fn init(allocator: Allocator) Turns {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Turns) void {
        for (self.lines.items) |*line| line.deinit(self.allocator);
        self.lines.deinit(self.allocator);
    }

    /// **One snapshot's looking**, with `budget` rays for all of them.
    pub fn take(self: *Turns, scene: *const Scene, viewers: []const *Viewer, budget: u32) error{OutOfMemory}!void {
        if (scene.physics == null or viewers.len == 0) return;
        while (self.lines.items.len < viewers.len) try self.lines.append(self.allocator, .empty);
        for (self.lines.items) |*line| line.clearRetainingCapacity();
        const world = scene.world;
        for (world.entitiesWith(components.Replicated)) |thing| {
            const replicated = world.getComponent(thing, components.Replicated) orelse continue;
            if (!scene.sight and !replicated.sight) continue;
            // A tree is seen as one; of what is told for its parts, each is.
            if (relevance.rootOf(world, thing) == thing and !relevance.isForParts(world, thing)) try self.lineUp(scene, viewers, thing);
        }
        try self.share(scene, viewers, budget);
    }

    /// `thing` into the lines of those for whom only their eyes can tell.
    fn lineUp(self: *Turns, scene: *const Scene, viewers: []const *Viewer, thing: Entity) error{OutOfMemory}!void {
        const tick = scene.tick;
        const weight: i64 = if (sync.ownerSlot(scene.world, thing) != 0) player_weight else 1;
        // Looked up once for all of them.
        var measured = false;
        var size: ?Size = null;
        for (viewers, self.lines.items[0..viewers.len]) |viewer, *line| {
            if (viewer.sight.looks.getPtr(thing)) |known| {
                if (!known.isDue(tick)) continue;
            }
            // As if they had it: what is a little past their edge comes in soon.
            const by = switch (relevance.question(scene, viewer, thing, true)) {
                .sees => |asked| asked.by,
                else => continue,
            };
            if (!measured) size = Size.of(scene.space(), thing);
            measured = true;
            const known = try viewer.sight.of(scene.allocator, scene.world, thing, tick, new_waited);
            const eyes = viewer.eyesIn(scene, by);
            if (if (size) |*told| eyes.isNear(told) else true) {
                known.asked = askedAt(known, thing, tick);
                known.saw(tick);
                continue;
            }
            const away = math.length3(size.?.middle - eyes.places[0])[0];
            try line.push(self.allocator, .{
                .thing = thing,
                .size = size.?,
                .waited = known.waited(tick) *| weight,
                .distance = if (away >= 0) away else std.math.inf(f32),
            });
        }
    }

    fn share(self: *Turns, scene: *const Scene, viewers: []const *Viewer, budget: u32) error{OutOfMemory}!void {
        const tick = scene.tick;
        var rays = budget;
        var at: usize = 0;
        for (viewers, 1..) |viewer, after| {
            if (viewer.slot == self.last) at = after % viewers.len;
        }
        var done: usize = 0;
        while (rays > 0 and done < viewers.len) : (at = (at + 1) % viewers.len) {
            const line = &self.lines.items[at];
            var pair = line.pop() orelse {
                done += 1;
                continue;
            };
            done = 0;
            const viewer = viewers[at];
            self.last = viewer.slot;
            const known = viewer.sight.looks.getPtr(pair.thing) orelse continue;
            const first = pair.turns == 0;
            if (first) known.asked = askedAt(known, pair.thing, tick);
            const eyes = viewer.eyesIn(scene, viewer.player orelse continue);
            if (sight.turn(scene.space(), eyes, pair.thing, &pair.size, known, first, tick, &rays)) continue;
            pair.turns += 1;
            try line.push(self.allocator, pair);
        }
    }

    /// The first askings of a scene's things fall together, the next do not.
    fn askedAt(known: *const sight.Look, thing: Entity, tick: u64) i64 {
        const now: i64 = @intCast(tick);
        return if (known.waited(tick) == new_waited) now - @as(i64, @intCast(thing % sight.ask_every)) else now;
    }
};

test {
    _ = @import("sight_turns_tests.zig");
}
