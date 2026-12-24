//! The navigation of one level: its ground, kept up with the world, and the
//! agents on it (docs/NAVIGATION.md).
//!
//! It lives beside the world, not in it: a scene holds what a level is made of
//! and what its agents were told, and everything here is worked out from that.
//! A level with no agent, no `NavMesh` that builds ahead and no question about
//! it costs nothing.
const std = @import("std");
const jobs = @import("../util/jobs.zig");
const components = @import("../components/mod.zig");
const reactions = @import("../components/reactions.zig");
const world_mod = @import("../ecs/world.zig");
const sources_mod = @import("sources.zig");
const grounds_mod = @import("grounds.zig");
const agents_mod = @import("agents.zig");
const placed_mod = @import("placed.zig");
const fold_mod = @import("fold.zig");
const questions = @import("questions.zig");
const rewind = @import("rewind.zig");
const Rules = @import("rules.zig").Rules;
const Lay = @import("lay.zig").Lay;
const Told = @import("told.zig").Told;

/// Ticks between two looks at the ground that is built ahead: a tile somebody
/// asked for within `keep_ticks` stays.
const ahead_every = grounds_mod.keep_ticks / 2;

const Allocator = std.mem.Allocator;
const World = world_mod.World;
pub const Sources = sources_mod.Sources;
pub const Grounds = grounds_mod.Grounds;
pub const Agents = agents_mod.Agents;
pub const Reader = sources_mod.Reader;

/// What the ticks took, by the host's clock: for a bench, never for a
/// decision.
pub const Time = struct {
    last_ns: u64 = 0,
    worst_ns: u64 = 0,
    total_ns: u64 = 0,
    ticks: u64 = 0,

    pub fn add(self: *Time, nanoseconds: u64) void {
        self.last_ns = nanoseconds;
        // The first tick builds what the level begins with.
        if (self.ticks > 0) self.worst_ns = @max(self.worst_ns, nanoseconds);
        self.total_ns += if (self.ticks > 0) nanoseconds else 0;
        self.ticks += 1;
    }

    /// Milliseconds a tick, without the first.
    pub fn mean(self: *const Time) f64 {
        if (self.ticks < 2) return 0;
        return @as(f64, @floatFromInt(self.total_ns)) / @as(f64, @floatFromInt(self.ticks - 1)) / 1e6;
    }
};

/// How many tiles of ground may be built at a time.
pub const Pace = struct {
    /// In the tick a level begins with.
    at_first: usize = grounds_mod.tiles_at_first,
    /// In every other tick.
    a_tick: usize = grounds_mod.tiles_a_tick,
    /// How often in that first tick everybody's way is looked for again, once
    /// more of the ground is there. The rest is left to the ticks after it.
    rounds: usize = 512,
    /// For the questions of one tick, over those.
    asked: usize = questions.tiles_a_tick,
    /// For those of somebody who looks on, each time.
    looked: usize = questions.tiles_a_look,
};

/// How much ground the questions of one tick have had built.
pub const Asked = struct {
    tick: u64 = 0,
    tiles: usize = 0,

    pub fn left(self: *const Asked, most: usize, now: u64) usize {
        return most -| if (self.tick == now) self.tiles else 0;
    }

    pub fn note(self: *Asked, now: u64, built: usize) void {
        self.tiles = built + if (self.tick == now) self.tiles else 0;
        self.tick = now;
    }
};

pub const Navigation = struct {
    sources: Sources,
    grounds: Grounds,
    agents: Agents,
    placing: placed_mod.Placing,
    rules: Rules = .{},
    /// Ticks since the level's navigation began.
    now: u64 = 0,
    started: bool = false,
    /// Where the level lay in the last tick.
    lay: Lay = .{},
    time: Time = .{},
    pace: Pace = .{},
    /// What questions had built this tick.
    asked: Asked = .{},
    /// In a match that can go back: whether anybody still does, and the memory
    /// that is copied for it, from the first tick on that navigates.
    goes_back: bool = false,
    standing: ?*rewind.Standing = null,
    /// Bytes that memory holds.
    room: usize = rewind.capacity,

    /// `shared` is memory the job pool's threads may use at once.
    pub fn init(allocator: Allocator, shared: Allocator) Navigation {
        return .{
            .sources = .init(allocator, shared),
            .grounds = .init(allocator, shared),
            .agents = .init(allocator, shared),
            .placing = .init(allocator),
        };
    }

    pub fn deinit(self: *Navigation) void {
        const outside = self.grounds.outside;
        self.agents.deinit();
        self.placing.deinit();
        self.grounds.deinit();
        self.sources.deinit();
        if (self.standing) |standing| standing.destroy(outside);
        self.* = undefined;
    }

    // ─── A match that goes back a few ticks (`rewind.zig`) ───────────────────

    /// The first tick of such a match, on every machine: the level is new.
    pub fn startRewinding(self: *Navigation) void {
        self.goes_back = true;
        self.reset();
    }

    /// The match is over and its saves are gone. The agents go on, and the next
    /// `reset` gives the memory back.
    pub fn stopRewinding(self: *Navigation) void {
        self.goes_back = false;
        if (!self.started) self.reset();
    }

    /// More changes in it than its memory holds: no save would be whole.
    pub fn outgrown(self: *const Navigation) bool {
        const standing = self.standing orelse return false;
        return self.goes_back and standing.block.spilled;
    }

    /// Bytes that whoever lent this its memory has not lent: the ground, and in
    /// a match that can go back everything that changes.
    pub fn sharedMemory(self: *const Navigation) usize {
        const moves = if (self.standing) |standing| standing.block.liveBytes() else 0;
        return self.grounds.stats().memory + self.sources.sharedMemory() + moves;
    }

    /// Before the first allocation of such a match.
    fn stand(self: *Navigation) Allocator.Error!void {
        if (!self.goes_back or self.standing != null) return;
        self.blankIn(try .create(self.grounds.outside, self.room));
    }

    /// Free everything, and be a new one in `standing`, or where any other game
    /// has it. What was set from outside stays, and what the threads work in.
    fn blankIn(self: *Navigation, standing: ?*rewind.Standing) void {
        const outside = self.grounds.outside;
        self.agents.letGo();
        self.placing.deinit();
        self.grounds.letGo();
        self.sources.deinit();
        if (standing) |own| own.empty();
        if (self.standing) |old| if (old != standing) old.destroy(outside);
        const memory = if (standing) |own| own.allocator() else outside;
        var made: Navigation = .init(memory, self.grounds.shared);
        if (standing) |own| made.agents.ways = own.allocator();
        made.sources.outside = outside;
        made.grounds.outside = outside;
        made.grounds.arenas = self.grounds.arenas;
        made.grounds.most = self.grounds.most;
        made.grounds.most_pieces = self.grounds.most_pieces;
        made.agents.searchers = self.agents.searchers;
        made.agents.near = self.agents.near;
        made.agents.far.limits = self.agents.far.limits;
        made.pace = self.pace;
        made.goes_back = self.goes_back;
        made.standing = standing;
        made.room = self.room;
        self.* = made;
    }

    /// Forget the level: another scene, or the same one from its start.
    pub fn reset(self: *Navigation) void {
        if (self.standing) |standing| return self.blankIn(if (self.goes_back) standing else null);
        self.agents.reset();
        self.placing.reset();
        self.placing.far.clearRetainingCapacity();
        self.grounds.reset();
        self.sources.reset();
        self.rules = .{};
        self.now = 0;
        self.started = false;
        self.lay = .{};
        self.time = .{};
        self.asked = .{};
    }

    /// After `reset`, from a saved game: what these agents had told, each by the id
    /// it has now.
    pub fn recall(self: *Navigation, world: *const World, list: []const Told) Allocator.Error!void {
        if (list.len == 0) return;
        try self.stand();
        for (list) |*told| try self.agents.recall(world, told);
    }

    /// Look at the level for the first question about it, when no agent has
    /// had it looked at before. Until all of it was seen no ground is built, and
    /// none from what was let go of since the last tick.
    pub fn begin(self: *Navigation, world: *const World, reader: *const Reader) Allocator.Error!void {
        try self.stand();
        if (self.started and self.sources.started) return self.sources.refresh(world, reader);
        if (!self.started) self.now += 1;
        try self.follow(world, reader);
        try self.placing.update(world, &reader.lay, &self.grounds, self.now);
        self.started = true;
    }

    /// Take in the level as it stands now, for somebody who looks on. No agent
    /// walks on such a navigation, and none of it is part of the game.
    pub fn catchUp(self: *Navigation, world: *const World, reader: *const Reader) Allocator.Error!void {
        self.started = true;
        // Long enough for every change to have settled.
        self.now += grounds_mod.keep_ticks;
        _ = self.takeRules(world, reader);
        try self.sources.updateAll(world, reader);
        try self.grounds.mark(self.sources.changes.items, self.now);
        self.sources.changes.clearRetainingCapacity();
        try self.placing.update(world, &reader.lay, &self.grounds, self.now);
        try self.grounds.trim(self.now);
    }

    /// What the agents are about to do and the ground they do it on, as one
    /// number: two runs that agree on it go on alike. Null without an agent.
    pub fn digest(self: *const Navigation) ?u64 {
        if (self.agents.walkers.items.len == 0) return null;
        var hasher = fold_mod.Hasher.init(self.now);
        fold_mod.fold(&hasher, self.grounds.digest());
        self.agents.digest(&hasher);
        return hasher.final();
    }

    /// True when the level has anything to navigate for.
    pub fn isNeeded(self: *const Navigation, world: *const World) bool {
        if (self.started or world.entitiesWith(components.NavAgent).len > 0) return true;
        for (world.entitiesWith(components.NavMesh)) |entity| {
            const own = world.getComponent(entity, components.NavMesh) orelse continue;
            if (own.ahead > 0) return true;
        }
        return false;
    }

    /// What the level says about its navigation now. Answers whether the ground
    /// it wants built ahead is another.
    fn takeRules(self: *Navigation, world: *const World, reader: *const Reader) bool {
        const rules = Rules.of(world, &reader.layers, &reader.lay);
        const another = rules.cell != self.grounds.cell or reader.lay.flat != self.grounds.flat;
        if (another and self.grounds.list.items.len > 0) {
            // Other cells are another mesh altogether.
            self.agents.reset();
            self.placing.reset();
            self.grounds.reset();
        }
        self.grounds.cell = rules.cell;
        self.grounds.flat = reader.lay.flat;
        const moved = rules.ahead != self.rules.ahead or !std.meta.eql(rules.middle, self.rules.middle);
        self.rules = rules;
        return moved;
    }

    /// The ground catches up with the level.
    fn follow(self: *Navigation, world: *const World, reader: *const Reader) Allocator.Error!void {
        const moved = self.takeRules(world, reader);
        const rules = self.rules;
        try self.sources.update(world, reader);
        try self.grounds.mark(self.sources.changes.items, self.now);
        self.sources.changes.clearRetainingCapacity();
        if (rules.ahead > 0 and (moved or self.now % ahead_every == 1)) {
            if (self.grounds.list.items.len == 0) _ = try self.grounds.groundFor(rules.size, rules.mask, .{}, self.now);
            try self.grounds.wantAhead(rules.middle, rules.ahead, self.now);
        }
    }

    /// One tick: the ground catches up with the level, and every agent takes a step.
    pub fn tick(self: *Navigation, ctx: *reactions.Context, reader: *const Reader, pool: *jobs.Pool, dt: f32) Allocator.Error!void {
        if (dt <= 0 or !self.isNeeded(ctx.world)) return;
        try self.stand();
        const first = !self.started;
        self.started = true;
        self.now += 1;
        try self.follow(ctx.world, reader);
        const frame: agents_mod.Frame = .{
            .ctx = ctx,
            .dt = dt,
            .now = self.now,
            .pool = pool,
            .layers = &reader.layers,
            .solids = &self.sources,
            .rules = self.rules,
            .lay = reader.lay,
            .shifted = !first and !std.meta.eql(self.lay, reader.lay),
            .placing = &self.placing,
            .engaged = reader.engaged,
        };
        try self.agents.look(&frame, &self.grounds);
        self.lay = reader.lay;
        try self.placing.update(ctx.world, &reader.lay, &self.grounds, self.now);
        var left: usize = if (first) self.pace.at_first else self.pace.a_tick;
        // A level that has just begun builds until its agents can set out.
        for (0..if (first) @max(self.pace.rounds, 1) else 1) |_| {
            const planned = try self.agents.plan(&frame, &self.grounds);
            const built = try self.grounds.build(&self.sources, pool, self.now, left);
            left -= built;
            if (left == 0 or (planned == 0 and built == 0)) break;
        }
        try self.agents.walk(&frame, &self.grounds);
        try self.grounds.trim(self.now);
    }
};
