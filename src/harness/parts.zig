//! **What is timed inside a system's slice of a step** (docs/TESTING.md →
//! "Why is it slow?"). A slice of the tick has the work of others in it: a
//! project's native code and the fights run with the built-in behaviours, the
//! ground of a procedural world is made before physics, cloth moves with the
//! particles. Each of these is timed for itself, so that nobody is told that
//! the behaviours are slow when it is their own code that is. And so is what
//! the processor makes for a picture (`picture_work.zig`), where drawing the
//! models would be told to be slow for the waves of a lake.
//!
//! The clock is read for a part only where there is one: a game without any
//! pays nothing for this.
const std = @import("std");
const bench = @import("bench.zig");
const steady = @import("steady.zig");
const Name = @import("frame_history.zig").Name;

const Allocator = std.mem.Allocator;

pub const Kind = enum {
    /// A native system of the project (docs/PROJECT_FORMAT.md → "Native
    /// code"), by its name.
    native,
    /// Every `FightStage`, and what a fight has on the screen.
    fights,
    /// What a `Planet`, a `TerrainVolume` or a `Terrain` makes as the game
    /// moves over it.
    ground,
    /// The `Mover`s, which go before physics.
    movers,
    /// The `NavAgent`s, with the ground that is built for them to walk on
    /// (docs/NAVIGATION.md).
    navigation,
    /// What the labels and the screens show, filled in.
    texts,
    /// A saved game being written.
    saving,
    cloth,
    /// The rings and the drops on water one sees into, and who wades in it
    /// (`Water.ripples`).
    ripples,
    /// Everything an effect file plays (docs/EFFECTS.md), seen or not.
    effects,
    /// Things that only turn (`Spinner`).
    spinners,
    // Of a picture, from here on.
    /// Those the processor moves: each one turned to the camera, sorted and
    /// sent, with the trails and the ribbons.
    drawn_particles,
    /// What the effects of the picture are made ready with: which it shows,
    /// the lights they throw, their beams and ribbons. The graphics card does
    /// the rest of them.
    drawn_effects,
    /// The waves of a `Water`, point by point.
    waves,
    /// Which pieces of the ground a picture has, and what grows on them.
    drawn_ground,
    drawn_cloth,
    /// The bones of each model an `Animator` moves, and the corners a `Morph`
    /// or a `BlendShapes` does.
    poses,
    /// `Sprite`s, and the tiles of a `Tilemap`.
    sprites,
    drawn_crowds,
    decals,
    /// The pictures a `ReflectionProbe` takes for itself.
    probes,
    /// The `air` of an `Environment` and its full sky: which lights and clouds
    /// of fog there are, and the tables of a new sky.
    air,
    /// What moved and which light changed, found out for the rays of an
    /// Environment's `bounced_light`.
    bounced_light,
    /// What was read from the disk, handed to the graphics card: the larger
    /// levels of the textures, and models.
    loading,

    /// The system it runs with.
    pub fn system(self: Kind) bench.System {
        return switch (self) {
            .native, .fights => .behaviours,
            .ground, .movers, .navigation => .physics,
            .texts, .saving => .animation,
            .cloth, .ripples, .effects => .particles,
            .spinners => .audio,
            .drawn_particles, .drawn_effects, .waves, .drawn_ground, .drawn_cloth, .poses, .sprites, .drawn_crowds, .decals, .probes, .air, .bounced_light, .loading => .render,
        };
    }
};

pub const Part = struct {
    kind: Kind,
    /// Of a native system. Empty for the others.
    name: Name = .{},
    /// The last steps, one after the other and round again, in nanoseconds.
    last_ns: [steady.frames]u64 = @splat(0),
    /// The step that goes on, or that ended last.
    step_ns: u64 = 0,
    /// The same of the frame: a window's may have several steps.
    frame_ns: u64 = 0,
};

pub const Parts = struct {
    rows: std.ArrayList(Part) = .empty,
    /// Steps counted since the last `reset`.
    steps: u64 = 0,

    pub fn deinit(self: *Parts, allocator: Allocator) void {
        self.rows.deinit(allocator);
        self.* = .{};
    }

    pub fn reset(self: *Parts) void {
        self.rows.clearRetainingCapacity();
        self.steps = 0;
    }

    /// `of_same_frame`: a window's frame goes on, and this is one step more.
    pub fn beginStep(self: *Parts, of_same_frame: bool) void {
        for (self.rows.items) |*part| {
            part.step_ns = 0;
            if (!of_same_frame) part.frame_ns = 0;
        }
    }

    /// More of a step's time. Without memory for a new one it stays in its
    /// system's.
    pub fn add(self: *Parts, allocator: Allocator, kind: Kind, name: []const u8, ns: u64) void {
        const wanted: Name = .of(name);
        const part = for (self.rows.items) |*part| {
            if (part.kind == kind and std.mem.eql(u8, part.name.slice(), wanted.slice())) break part;
        } else new: {
            self.rows.append(allocator, .{ .kind = kind, .name = wanted }) catch return;
            break :new &self.rows.items[self.rows.items.len - 1];
        };
        part.step_ns += ns;
        part.frame_ns += ns;
    }

    /// The step ended, and counts.
    pub fn endStep(self: *Parts) void {
        const place: usize = @intCast(self.steps % steady.frames);
        self.steps += 1;
        for (self.rows.items) |*part| part.last_ns[place] = part.step_ns;
    }

    /// What `part` takes a step, in milliseconds: the last second's, but for
    /// the steps it stood out in.
    pub fn ms(self: *const Parts, part: *const Part) f64 {
        const held: usize = @intCast(@min(self.steps, steady.frames));
        var costs: [steady.frames]u64 = undefined;
        var counts: [steady.frames]bool = undefined;
        for (costs[0..held], 0..) |*cost, index| cost.* = part.last_ns[@intCast((self.steps - held + index) % steady.frames)];
        steady.mark(costs[0..held], self.steps <= steady.frames, counts[0..held]);
        return steady.mean(costs[0..held], counts[0..held]) / std.time.ns_per_ms;
    }

    /// The part of `system` that took the most of the last frame. Null: none
    /// ran in it.
    pub fn dearest(self: *const Parts, system: bench.System) ?*const Part {
        var found: ?*const Part = null;
        for (self.rows.items) |*part| {
            if (part.kind.system() != system or part.frame_ns == 0) continue;
            if (found == null or part.frame_ns > found.?.frame_ns) found = part;
        }
        return found;
    }
};

/// Where a part's time goes, and what tells it.
pub const Timing = struct {
    parts: *Parts,
    allocator: Allocator,
    clock: bench.Clock,

    /// Null: there is nothing to time, and the clock is not read.
    pub fn begin(self: Timing, there_is_any: bool) ?i96 {
        return if (there_is_any) self.clock.now() else null;
    }

    pub fn end(self: Timing, kind: Kind, name: []const u8, began: ?i96) void {
        const from = began orelse return;
        self.parts.add(self.allocator, kind, name, @intCast(@max(self.clock.now() - from, 0)));
    }
};

test {
    _ = @import("parts_tests.zig");
}
