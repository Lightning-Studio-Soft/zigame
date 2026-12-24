//! The agents of a level: who there is, where each wants to go, the ways they
//! look for and the steps they take (docs/NAVIGATION.md → "Agents").
//!
//! A tick has five parts. What agents are told is read from the world; those
//! that need a way get one, a set number a tick, in the order they asked; each
//! works out how it wants to go on; who goes first at each doorway is settled;
//! each chooses its step among the others. The three that are heavy run on the
//! job pool, an agent writing only itself, and everything the world or the
//! event bus hears of happens in one order, so a tick is the same on any number
//! of threads.
const std = @import("std");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const jobs = @import("../util/jobs.zig");
const components = @import("../components/mod.zig");
const reactions = @import("../components/reactions.zig");
const mover_mod = @import("../components/mover.zig");
const nav_agent = @import("../components/nav_agent.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const layers = @import("../physics/layers.zig");
const world_mod = @import("../ecs/world.zig");
const Transform = @import("../math/transform.zig").Transform;
const settings_mod = @import("settings.zig");
const Lay = @import("lay.zig").Lay;
const Engaged = @import("engaged.zig").Engaged;
const avoid = @import("avoid.zig");
const search = @import("search.zig");
const link_mod = @import("link.zig");
const grounds_mod = @import("grounds.zig");
const walker_mod = @import("walker.zig");
const Far = @import("far.zig").Far;
const others_mod = @import("others.zig");
const doorways_mod = @import("doorways.zig");
const crossing_mod = @import("crossing.zig");
const sharing = @import("sharing.zig");
const fold_mod = @import("fold.zig");
const Placing = @import("placed.zig").Placing;
const Sources = @import("sources.zig").Sources;
const Rules = @import("rules.zig").Rules;
const Gait = @import("gait.zig").Gait;
const errand_mod = @import("errand.zig");
const Errand = errand_mod.Errand;
const told_mod = @import("told.zig");
const Told = told_mod.Told;
const Stood = told_mod.Stood;

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const null_entity = world_mod.null_entity;
const NavAgent = nav_agent.NavAgent;
const Grounds = grounds_mod.Grounds;
const Walker = walker_mod.Walker;
const View = walker_mod.View;
const Pair = avoid.Pair;
const log = @import("../util/log.zig").scoped(.nav);

/// Metres a film may have moved somebody who goes on over the link they were on.
const stays_near: f32 = 1;
/// Metres from where the level began past which a place on the ground is rounded
/// by up to 3 cm, which is more than a body stays clear of a wall by: 500 km.
const farthest: f32 = 1 << 19;
const never = walker_mod.never;

/// Parts the parallel work is cut into, whatever the number of threads.
const most_parts = jobs.max_threads;
/// Agents worked out in one part at least.
const grain = 24;
/// Searches in one tick, and polygons looked at after which no more begin.
const searches_a_tick = 48;
const visits_a_tick = 16384;
/// Ticks without getting on after which an agent looks for another way, and
/// after which it says it is stuck.
const look_again_after = 120;
const stuck_after = 300;
/// Ticks after which a way is looked at again when the level has changed since.
const refresh_after = 90;
/// Seconds it stands before a door that does not open, beside those it takes to.
const longest_wait: f32 = 10;
/// How far it has to get, in metres, to count as getting on.
const getting_on: f32 = 0.5;
/// Who comes this near to the body of whoever it follows is there.
const beside: f32 = 0.2;

/// What the host hands over for one tick.
pub const Frame = struct {
    ctx: *reactions.Context,
    dt: f32,
    /// Ticks since the level began.
    now: u64,
    pool: *jobs.Pool,
    layers: *const layers.Matrix,
    solids: *const Sources,
    rules: Rules = .{},
    /// Where the level lies on the mesh.
    lay: Lay = .{},
    /// It is another one than a tick ago: everything in the world was moved.
    shifted: bool = false,
    placing: *const Placing,
    /// Whom a film or a conversation has now.
    engaged: Engaged = .{},
};

/// Prices and abilities agents share.
const Prices = struct {
    costs: [nav_agent.max_costs_len + 1]u8 = @splat(0),
    costs_len: u8 = 0,
    abilities: link_mod.Abilities = .none,
    /// No others have this number, nor had it: whoever has others now notices.
    serial: u32 = 0,
    /// When somebody last had them.
    used_at: u64 = 0,
    /// The table of the kinds of ground when `filter` was worked out.
    areas: u32 = std.math.maxInt(u32),
    filter: search.Filter = .{},
};

/// Somebody nobody steers, such as the player.
const Bystander = struct { place: [3]f32, rest: Pair = .{ 0, 0 }, velocity: Pair = .{ 0, 0 }, seen: u64 };

pub const Agents = struct {
    allocator: Allocator,
    /// Where the ways stand, which the workers grow: memory any thread may use.
    ways: Allocator,
    walkers: std.ArrayList(Walker) = .empty,
    numbers: std.AutoArrayHashMapUnmanaged(Entity, u32) = .empty,
    /// The walkers of this tick, in the order of the world.
    order: std.ArrayList(u32) = .empty,
    /// The world's revision when they were read last.
    looked_at: u64 = 0,
    warned_far: bool = false,
    asking: std.ArrayList(u32) = .empty,
    prices: std.ArrayList(Prices) = .empty,
    /// How many different ones there have been.
    priced: u32 = 0,
    searchers: [most_parts]search.Searcher,
    /// How far one of them looks, and the long look for those it was not enough for.
    near: search.Limits = .{},
    far: Far,
    others: others_mod.Others = .{},
    users: std.ArrayList(sharing.User) = .empty,
    bystanders: std.AutoArrayHashMapUnmanaged(Entity, Bystander) = .empty,
    doorways: doorways_mod.Doorways = .{},
    /// Ways looked for since the level began, and the polygons looked at for
    /// them: what the agents cost, counted, so the same on every machine.
    searches: u64 = 0,
    visits: u64 = 0,

    pub fn init(allocator: Allocator, shared: Allocator) Agents {
        return .{ .allocator = allocator, .ways = shared, .searchers = @splat(.init(shared)), .far = .init(allocator) };
    }

    pub fn deinit(self: *Agents) void {
        self.letGo();
        for (&self.searchers) |*searcher| searcher.deinit();
        self.* = undefined;
    }

    /// Free all of it but what the threads work in. Nothing is left to ask.
    pub fn letGo(self: *Agents) void {
        for (self.walkers.items) |*walker| walker.deinit(self.ways);
        self.walkers.deinit(self.allocator);
        self.numbers.deinit(self.allocator);
        self.order.deinit(self.allocator);
        self.asking.deinit(self.allocator);
        self.prices.deinit(self.allocator);
        self.far.deinit();
        self.others.deinit(self.allocator);
        self.users.deinit(self.allocator);
        self.bystanders.deinit(self.allocator);
        self.doorways.deinit(self.allocator);
    }

    pub fn reset(self: *Agents) void {
        for (self.walkers.items) |*walker| walker.deinit(self.ways);
        self.walkers.clearRetainingCapacity();
        self.numbers.clearRetainingCapacity();
        self.order.clearRetainingCapacity();
        self.prices.clearRetainingCapacity();
        self.priced = 0;
        self.bystanders.clearRetainingCapacity();
        self.doorways.reset();
        self.far.forget();
        self.searches = 0;
        self.visits = 0;
        self.warned_far = false;
    }

    /// Where everybody is and what they are about to do, for the state digest.
    pub fn digest(self: *const Agents, hasher: *fold_mod.Hasher) void {
        for (self.order.items) |number| self.walkers.items[number].digest(hasher);
        for (self.walkers.items) |*walker| if (walker.held) walker.digest(hasher);
        self.far.digest(hasher);
        self.doorways.digest(hasher);
    }

    /// Null for one that does not go its own way, as while a film has it.
    pub fn walkerOf(self: *const Agents, entity: Entity) ?*Walker {
        const walker = self.knownOf(entity) orelse return null;
        return if (walker.held) null else walker;
    }

    fn knownOf(self: *const Agents, entity: Entity) ?*Walker {
        const number = self.numbers.get(entity) orelse return null;
        return &self.walkers.items[number];
    }

    // ─── What they are told ──────────────────────────────────────────────────

    /// Read every agent from the world: its size, its numbers, where it stands
    /// and where it is to go.
    pub fn look(self: *Agents, frame: *const Frame, grounds: *Grounds) Allocator.Error!void {
        const world: *World = frame.ctx.world;
        const looked_before = self.looked_at;
        self.forgetReborn(world);
        self.order.clearRetainingCapacity();
        for (world.entitiesWith(NavAgent)) |entity| {
            self.loseTarget(world, entity, looked_before);
            const agent = world.getComponent(entity, NavAgent) orelse continue;
            if (!agent.enabled) continue;
            if (frame.engaged.moves(entity)) {
                self.hold(frame, entity);
                continue;
            }
            const transform = worldTransform(world, entity) orelse continue;
            if (!isSane(.{ transform.position[0], transform.position[1], transform.position[2] })) continue;
            const number = try self.numberOf(entity);
            const walker = &self.walkers.items[number];
            const was = walker.place;
            walker.seen = frame.now;
            try self.order.append(self.allocator, number);
            try self.measure(frame, grounds, walker, agent, &transform);
            if (!self.warned_far and !(@max(@abs(walker.place[0]), @abs(walker.place[2])) <= farthest)) {
                self.warned_far = true;
                log.warn("entity {d} is {d:.0} km from where the level began: past {d:.0} km agents get stuck at walls and steps, as places on the ground are rounded by 3 cm there", .{ entity, search.flatDistance(.{ 0, 0, 0 }, walker.place) / 1000, @floor(farthest / 1000 / 100) * 100 });
            }
            self.direct(frame, walker, agent);
            if (walker.held) self.takeUp(frame, walker, was);
            if (frame.engaged.halts(entity)) walker.orders.speed = 0;
            try grounds.wantRound(walker.ground, walker.place, walker.radius + 1, frame.now);
        }
        self.forgetGone(frame);
    }

    fn numberOf(self: *Agents, entity: Entity) Allocator.Error!u32 {
        const found = try self.numbers.getOrPut(self.allocator, entity);
        if (found.found_existing) return found.value_ptr.*;
        errdefer _ = self.numbers.swapRemove(entity);
        const number: u32 = @intCast(self.walkers.items.len);
        try self.walkers.append(self.allocator, .{ .entity = entity });
        found.value_ptr.* = number;
        return number;
    }

    /// A film has it, or it fell: it is in nobody's way and goes nowhere. What it was
    /// about, and what it has told, it knows for later.
    fn hold(self: *Agents, frame: *const Frame, entity: Entity) void {
        const walker = self.knownOf(entity) orelse return;
        walker.seen = frame.now;
        // Who falls lets go of the ladder, and lands where the jump did not lead.
        if (walker.crossing != null and frame.engaged.fells(entity)) {
            walker.crossing = null;
            if (walker.state == .crossing) walker.state = .walking;
        }
        if (walker.held) return;
        walker.held = true;
        stop(frame, walker);
        walker.commanded = false;
        walker.velocity = .{ 0, 0 };
        walker.asked = .{ 0, 0 };
        walker.next = .{ 0, 0 };
        walker.line = .{};
        walker.over = null;
        walker.turnstile = .{};
        walker.exit = null;
        walker.behind = others_mod.no_walker;
        walker.forget();
    }

    /// It goes on with what it was about from where it stands now, and looks for the
    /// way anew. What it has told it tells again only once it was taken away from
    /// there, as after a push (`judge`). Who is still on a ladder goes on climbing.
    fn takeUp(self: *Agents, frame: *const Frame, walker: *Walker, was: [3]f32) void {
        walker.held = false;
        const by = search.distance(was, walker.place);
        const crossing = if (by < stays_near) walker.crossing else null;
        self.moved(walker);
        walker.anchor = walker.place;
        walker.anchor_at = frame.now;
        walker.slow = 0;
        walker.crossing = crossing orelse return;
        walker.state = .crossing;
        if (by > 0.01 or walker.body == .character) walker.crossing.?.goOnFrom(walker.place, walker.orders.speed);
    }

    /// After `reset`, from a saved game: this one has told that already. One that stands
    /// elsewhere than it says has not.
    pub fn recall(self: *Agents, world: *const World, told: *const Told) Allocator.Error!void {
        const agent = world.getComponent(told.entity, NavAgent) orelse return;
        if (told.stood) |*stood| if (!stood.isStill(&(Stood.of(world, told.entity) orelse return))) return;
        const errand: Errand = .of(world, told.entity, agent);
        const walker = &self.walkers.items[try self.numberOf(told.entity)];
        const key = if (errand.follows != null) keyOfTarget(agent.target) else keyOf(errand.points);
        walker.trip = .{
            .key = key,
            .points = if (errand.follows != null) 0 else key,
            .stop = .{ .index = agent.next_point, .reverse = told.reverse, .finished = told.finished },
            .waiting = if (errand.points.len > 1) @min(told.waiting, @max(errand.wait, 0)) else 0,
        };
        walker.told_arrived = told.arrived;
        walker.arrived_away = told.away;
        walker.told_stuck = told.stuck;
        if (told.arrived) walker.state = .arrived;
        walker.held = true;
        // It is no other one than the save tells of.
        self.looked_at = world.write_revision;
    }

    /// Let go of everybody whose id was handed to somebody else since the last
    /// look (`World.bornAfter`): an enemy made in the tick another one fell has
    /// not walked anywhere yet, nor waited, and may be of another height.
    fn forgetReborn(self: *Agents, world: *const World) void {
        for (self.walkers.items) |*walker| {
            const entity = walker.entity;
            if (!world.bornAfter(entity, self.looked_at)) continue;
            walker.deinit(self.ways);
            walker.* = .{ .entity = entity };
        }
        var at = self.bystanders.count();
        while (at > 0) {
            at -= 1;
            if (world.bornAfter(self.bystanders.keys()[at], self.looked_at)) self.bystanders.swapRemoveAt(at);
        }
        self.looked_at = world.write_revision;
    }

    /// Before a save: what only the births of now tell is written down. A world
    /// that goes back does not know them all any more (`World.bornAfter`).
    pub fn noteBirths(self: *Agents, world: *const World) void {
        for (self.walkers.items) |*walker| {
            const target = (world.getComponent(walker.entity, NavAgent) orelse continue).target;
            if (isAnother(world, walker, target, self.looked_at)) walker.lost_target = true;
        }
        self.forgetReborn(world);
    }

    /// Whether the one on the id of whom it follows was made since then.
    fn isAnother(world: *const World, walker: *const Walker, target: Entity, looked_before: u64) bool {
        if (target == null_entity or walker.trip.key != keyOfTarget(target)) return false;
        return walker.lost_target or world.bornAfter(target, looked_before);
    }

    /// Whom it followed is no more: it has no target from here on, for the id
    /// may be anybody's soon, or is already.
    fn loseTarget(self: *const Agents, world: *World, entity: Entity, looked_before: u64) void {
        const target = (world.getComponent(entity, NavAgent) orelse return).target;
        if (target == null_entity) return;
        if (world.isAlive(target)) {
            const walker = self.knownOf(entity) orelse return;
            if (!isAnother(world, walker, target, looked_before)) return;
        }
        world.getComponentMut(entity, NavAgent).?.target = null_entity;
    }

    /// A script sends `entity` after `target`, who may have been made in this
    /// tick and have the id of whom it followed till now.
    pub fn sendAfter(self: *Agents, world: *const World, entity: Entity, target: Entity) void {
        const walker = self.knownOf(entity) orelse return;
        if (walker.lost_target or world.bornAfter(target, self.looked_at)) walker.trip.key = 0;
    }

    fn stop(frame: *const Frame, walker: *const Walker) void {
        if (!walker.commanded or !frame.ctx.world.hasComponent(walker.entity, components.CharacterBody)) return;
        _ = frame.ctx.moveCharacter(walker.entity, .{ 0, 0, 0, 0 });
    }

    /// Let go of agents that are gone or switched off. Their bodies stand still.
    fn forgetGone(self: *Agents, frame: *const Frame) void {
        if (self.order.items.len == self.walkers.items.len) return;
        var number: usize = 0;
        while (number < self.walkers.items.len) {
            const walker = &self.walkers.items[number];
            if (walker.seen == frame.now) {
                number += 1;
                continue;
            }
            stop(frame, walker);
            _ = self.numbers.swapRemove(walker.entity);
            walker.deinit(self.ways);
            _ = self.walkers.swapRemove(number);
            if (number < self.walkers.items.len) {
                const last: u32 = @intCast(self.walkers.items.len);
                self.numbers.getPtr(self.walkers.items[number].entity).?.* = @intCast(number);
                for (self.order.items) |*known| if (known.* == last) {
                    known.* = @intCast(number);
                };
            }
        }
    }

    /// Its size, the mesh for it, and where its feet are.
    fn measure(self: *Agents, frame: *const Frame, grounds: *Grounds, walker: *Walker, agent: *const NavAgent, transform: *const Transform) Allocator.Error!void {
        const gait: Gait = .of(frame.ctx.world, frame.layers, &frame.rules, walker.entity);
        const size = gait.size;
        const body = if (frame.ctx.physics == null) null else frame.ctx.world.getComponent(walker.entity, components.CharacterBody);
        walker.body = if (body == null) .transform else .character;
        walker.grounded = if (body) |own| own.grounded else true;
        const ground = try grounds.groundFor(size, gait.mask, gait.leaps(&frame.rules), frame.now);
        if (ground != walker.ground or walker.radius != size.radius) {
            walker.ground = ground;
            walker.radius = size.radius;
            walker.spot = .{ .ref = .none, .point = walker.place };
            walker.forget();
        }
        walker.height = size.height;
        walker.filter = try self.filterFor(frame, agent.getCosts(), &gait.abilities);
        walker.orders = .{
            .speed = errand_mod.paceOf(agent.speed),
            .acceleration = @min(@max(agent.acceleration, 0.1), 10000),
            .turn_speed = @max(agent.turn_speed, 0),
            // In a side view there is nowhere to step aside, and what is drawn
            // is not turned about.
            .facing = if (frame.lay.flat) .none else agent.facing,
            .stop = @max(agent.stop_distance, 0),
            .avoid = agent.avoid and !frame.lay.flat,
            .priority = agent.priority,
            .over_ground = agent.overGround(),
        };

        const position = onMesh(frame, transform.position);
        const rest = frame.lay.rest(.{ transform.position[0], transform.position[1], transform.position[2] }, position);
        const went: Pair = .{ position[0] - walker.place[0] + (rest[0] - walker.rest[0]), position[2] - walker.place[2] + (rest[1] - walker.rest[1]) };
        if (gait.feet) |under| {
            const place = [3]f32{ position[0], position[1] - under, position[2] };
            if (walker.lift != null and walker.body == .character) {
                walker.velocity = went / @as(Pair, @splat(frame.dt));
                // Put somewhere else, not walked there. What a film did `takeUp` sees to.
                if (!walker.held and avoid.lengthOf(walker.velocity) > @max(walker.orders.speed, 5) * 4) self.moved(walker);
            }
            walker.lift = under;
            walker.place = place;
            walker.rest = rest;
        } else if (walker.lift) |lift| {
            const place = [3]f32{ position[0], position[1] - lift, position[2] };
            const by = search.distance(.{ 0, 0, 0 }, .{ went[0], place[1] - walker.place[1], went[1] });
            if (by > 0.01) {
                // Over a link of the game's own the game takes it, bit by bit.
                const rides = by < 1 and walker.crossing != null and walker.crossing.?.kind == .custom;
                if (!rides and !walker.held) self.moved(walker);
                walker.place = place;
                walker.rest = rest;
            }
            // From here on it is carried as high as it is told, up or down.
            if (walker.orders.over_ground) |told| walker.lift = told else noteOver(frame.ctx.world, walker);
        } else {
            walker.place = .{ position[0], position[1] - (walker.orders.over_ground orelse 0), position[2] };
            walker.rest = rest;
        }
        // Somebody else may have turned it: a script while it stood, the floor
        // under it. It turns on from there.
        const looks = facingOf(transform.rotation);
        if (avoid.dot(walker.looks, looks) < 0.9999) {
            walker.looks = looks;
            walker.facing = looks;
        }
    }

    /// It was put somewhere else: what it knew about where it is is void.
    fn moved(_: *Agents, walker: *Walker) void {
        walker.spot = .{ .ref = .none, .point = walker.place };
        walker.velocity = .{ 0, 0 };
        walker.asked = .{ 0, 0 };
        walker.crossing = null;
        if (walker.state == .crossing) walker.state = .walking;
        walker.forget();
        walker.planned_at = never;
        walker.new_goal = true;
    }

    /// The place in the table of what the ground costs somebody and what they
    /// can do. One that nobody has any more is used again: a script may change
    /// these every tick.
    fn filterFor(self: *Agents, frame: *const Frame, costs: []const u8, abilities: *const link_mod.Abilities) Allocator.Error!u16 {
        var free: ?usize = null;
        const number = for (self.prices.items, 0..) |*known, index| {
            if (std.meta.eql(known.abilities, abilities.*) and std.mem.eql(u8, known.costs[0..known.costs_len], costs)) break index;
            // Whoever had them a tick ago may ask for them yet.
            if (free == null and known.used_at + 1 < frame.now) free = index;
        } else made: {
            const index = free orelse self.prices.items.len;
            if (index == std.math.maxInt(u16)) return 0;
            if (free == null) _ = try self.prices.addOne(self.allocator);
            const own = &self.prices.items[index];
            self.priced +%= 1;
            own.* = .{ .abilities = abilities.*, .costs_len = @intCast(costs.len), .serial = self.priced };
            @memcpy(own.costs[0..costs.len], costs);
            break :made index;
        };
        const entry = &self.prices.items[number];
        entry.used_at = frame.now;
        const areas = &frame.solids.areas;
        if (entry.areas != areas.revision) {
            entry.areas = areas.revision;
            entry.filter = .{ .costs = areas.prices(entry.costs[0..entry.costs_len]), .abilities = entry.abilities };
        }
        return @intCast(number);
    }

    /// Where it is to go now.
    fn direct(self: *Agents, frame: *const Frame, walker: *Walker, agent: *const NavAgent) void {
        const world = frame.ctx.world;
        const errand: Errand = .of(world, walker.entity, agent);
        const points = errand.points;
        const loop = errand.loop;
        const wait = errand.wait;
        const follows = errand.follows != null;
        if (errand.speed) |speed| walker.orders.speed = speed;
        const key = if (follows) keyOfTarget(agent.target) else keyOf(points);
        if (key != walker.trip.key and frame.shifted and !follows and isOnTheWayTo(frame, walker, points)) {
            walker.trip.key = key;
            walker.trip.points = key;
        }
        const elsewhere = !follows and agent.next_point != walker.trip.stop.index;
        // Its patrol was over, and it is told to go round again.
        const again = !follows and walker.trip.stop.finished and loop != .once;
        if (key != walker.trip.key or elsewhere or again) {
            // Other points begin at the first, unless it is told which. After a
            // chase, or from a saved game, a patrol goes on where it was.
            const known = &walker.trip;
            const goes_on = follows or elsewhere or known.points == 0 or (known.points == key and !again);
            walker.trip = .{
                .key = key,
                .points = if (follows) known.points else key,
                .stop = .{ .index = if (goes_on) agent.next_point else 0 },
            };
            walker.lost_target = false;
            walker.told_stuck = false;
            walker.told_arrived = false;
            walker.arrived_away = 0;
            walker.anchor_at = frame.now;
            walker.planned_at = never;
            walker.new_goal = true;
            if (walker.state == .arrived or walker.state == .stuck) walker.state = .finding;
        }
        if (follows) {
            const place = self.placeOf(frame, agent.target) orelse {
                walker.goal = null;
                return;
            };
            walker.goal = .{ .place = place, .target = agent.target };
            walker.orders.touch = self.touchOf(frame, walker, agent.target);
            return;
        }
        if (points.len == 0) {
            walker.goal = null;
            return;
        }
        const trip = &walker.trip;
        trip.count = @intCast(points.len);
        trip.loop = loop;
        trip.wait = wait;
        if (trip.stop.index >= points.len) trip.stop.index = 0;
        noteStop(world, walker);
        const place = onMesh(frame, points[trip.stop.index].position);
        walker.goal = if (isSane(place)) .{ .place = place, .number = trip.stop.index } else null;
        const last = points.len == 1 or (loop == .once and trip.stop.index + 1 == points.len);
        walker.orders.passes = !last and wait <= 0;
    }

    /// Where somebody stands, for whoever follows them.
    fn placeOf(self: *const Agents, frame: *const Frame, entity: Entity) ?[3]f32 {
        if (self.walkerOf(entity)) |walker| if (walker.lift != null) return walker.place;
        const transform = worldTransform(frame.ctx.world, entity) orelse return null;
        var place = onMesh(frame, transform.position);
        place[1] -= Gait.feetUnder(frame.ctx.world, entity);
        return if (isSane(place)) place else null;
    }

    /// How near a walker comes to `other` before the two bodies touch: 0 when it
    /// goes through them.
    fn touchOf(self: *const Agents, frame: *const Frame, walker: *const Walker, other: Entity) f32 {
        const world = frame.ctx.world;
        const agent = self.walkerOf(other);
        // In a side view agents go through each other.
        if (agent != null and frame.lay.flat) return 0;
        const body = world.getComponent(other, components.CharacterBody);
        const radius = if (agent) |them| them.radius else if (body) |them| them.radius else return 0;
        const goes_round = walker.orders.avoid and (agent == null or agent.?.orders.avoid);
        const own = world.getComponent(walker.entity, components.CharacterBody);
        // Physics lets neither into the other (`collide_characters`).
        const is_stopped = walker.body == .character and own != null and own.?.collide_characters and
            body != null and body.?.collide_characters;
        return if (goes_round or is_stopped) walker.radius + radius + beside else 0;
    }

    // ─── Ways ────────────────────────────────────────────────────────────────

    fn viewOf(self: *const Agents, frame: *const Frame, grounds: *const Grounds, walker: *const Walker) View {
        const prices = &self.prices.items[walker.filter];
        const ground = grounds.at(walker.ground);
        return .{
            .mesh = &ground.mesh,
            .sight = .{ .world = frame.ctx.world, .sources = frame.solids, .mask = ground.mask },
            .filter = &prices.filter,
            .prices = prices.serial,
            .users = self.users.items,
            .now = frame.now,
            .dt = frame.dt,
        };
    }

    /// Whether a walker needs a way, or a better one.
    fn needsWay(walker: *const Walker, view: *const View) bool {
        const goal = walker.goal orelse return false;
        if (walker.state == .crossing or walker.trip.waiting > 0) return false;
        const mesh = view.mesh;
        // First the ground it stands on.
        if (!mesh.has(mesh.settings.tileOf(walker.place[0]), mesh.settings.tileOf(walker.place[2]))) return false;
        if (walker.planned_at == never or walker.priced != view.prices) return true;
        const since = view.now - walker.planned_at;
        const moved_by = search.distance(goal.place, walker.sought);
        if (moved_by > 0.02) {
            if (goal.target == null_entity) return true;
            const away = search.flatDistance(walker.place, goal.place);
            // What somebody does who is stretches away hardly matters yet, but
            // who is all but there has to know just where they stand.
            const slack = if (walker.more == .ahead) away * 0.25 else @min(@max((away - walker.stopsAt()) * 0.1, 0.05), 5);
            if (moved_by > slack and since >= @as(u64, if (away < 6) 8 else 20)) return true;
        }
        if (walker.wanted_count > 0) {
            for (walker.wanted[0..walker.wanted_count]) |tile| {
                if (!mesh.has(tile[0], tile[1])) break;
            } else return true;
        }
        const seeks = walker.seeks_at != never;
        if (!seeks and walker.nearsEnd(mesh) and since >= 20) return true;
        if (walker.revision != mesh.revision) {
            const legs = walker.legs.items;
            for (legs[@min(walker.at, legs.len)..@min(legs.len, walker.at + 12)]) |*leg| if (mesh.polygonOf(leg.ref) == null) return true;
            // The next stretch is looked for soon enough. A tile where none was
            // makes no way shorter that was found: the search asks for those that could.
            const changed = walker.outcome != .found or mesh.changed_at > walker.revision;
            if (changed and !seeks and walker.more != .ahead and since >= @as(u64, if (walker.far) 3 * refresh_after else refresh_after)) return true;
        }
        const queues = walker.turnstile.queues or walker.behind != others_mod.no_walker;
        if (walker.state == .walking and !queues and view.now - walker.anchor_at >= look_again_after and since >= look_again_after) return true;
        return false;
    }

    const Work = struct {
        agents: *Agents,
        frame: *const Frame,
        grounds: *const Grounds,
        list: []const u32,

        fn plan(self: *Work, part: u32, start: usize, end: usize) void {
            for (self.list[start..end]) |number| {
                const walker = &self.agents.walkers.items[number];
                const view = self.agents.viewOf(self.frame, self.grounds, walker);
                if (walker.spot.ref.isNone() or view.mesh.polygonOf(walker.spot.ref) == null) walker.stand(&view);
                walker.plan(&view, &self.agents.searchers[part], self.agents.ways, &self.agents.near);
            }
        }

        fn think(self: *Work, part: u32, start: usize, end: usize) void {
            for (self.list[start..end]) |number| {
                const walker = &self.agents.walkers.items[number];
                const view = self.agents.viewOf(self.frame, self.grounds, walker);
                walker.think(&view, &self.agents.searchers[part], self.agents.ways);
            }
        }

        fn steer(self: *Work, _: u32, start: usize, end: usize) void {
            for (self.list[start..end]) |number| {
                const walker = &self.agents.walkers.items[number];
                if (walker.state == .crossing) continue;
                const view = self.agents.viewOf(self.frame, self.grounds, walker);
                walker.steer(&view, &self.agents.others, self.agents.walkers.items);
            }
        }
    };

    fn partsFor(count: usize, least: usize) u32 {
        return @min(jobs.partitionsFor(count, least), most_parts);
    }

    /// Look for the ways that are asked for, the longest wait first, and ask
    /// for the tiles they need. Answers how many were looked for.
    pub fn plan(self: *Agents, frame: *const Frame, grounds: *Grounds) Allocator.Error!usize {
        self.asking.clearRetainingCapacity();
        for (self.order.items) |number| {
            const walker = &self.walkers.items[number];
            const view = self.viewOf(frame, grounds, walker);
            if (walker.asked_at == never and needsWay(walker, &view)) {
                // What took a long look will take one again.
                if (walker.far and walker.planned_at != never) walker.seek(frame.now) else walker.ask(frame.now);
            }
            if (walker.asked_at == never) continue;
            // While that goes on it does not look for itself all the time.
            if (walker.seeks_at != never and walker.planned_at != never and frame.now - walker.planned_at < 20) continue;
            try self.asking.append(self.allocator, number);
        }
        const Older = struct {
            fn before(walkers: []const Walker, left: u32, right: u32) bool {
                return walkers[left].asked_at < walkers[right].asked_at;
            }
        };
        std.mem.sort(u32, self.asking.items, @as([]const Walker, self.walkers.items), Older.before);
        var visits: u32 = 0;
        var done: usize = 0;
        const most = @min(self.asking.items.len, searches_a_tick);
        while (done < most and visits < visits_a_tick) {
            const list = self.asking.items[done..@min(most, done + 2 * most_parts)];
            var work: Work = .{ .agents = self, .frame = frame, .grounds = grounds, .list = list };
            frame.pool.run(list.len, partsFor(list.len, 2), &work, Work.plan);
            // Without memory for the tiles they wait for they ask again.
            errdefer for (list) |number| {
                self.walkers.items[number].planned_at = never;
            };
            for (list) |number| {
                const walker = &self.walkers.items[number];
                visits += walker.visited;
                for (walker.wanted[0..walker.wanted_count]) |tile| try grounds.want(walker.ground, tile[0], tile[1], frame.now);
            }
            done += list.len;
        }
        self.searches += done;
        self.visits += visits;
        return done + @intFromBool(try self.lookFar(frame, grounds));
    }

    /// Go on with the long look, for whoever has waited longest for one.
    /// Answers whether that got anywhere.
    fn lookFar(self: *Agents, frame: *const Frame, grounds: *Grounds) Allocator.Error!bool {
        const walker = self.seeker(frame.now) orelse {
            self.far.rest(frame.now);
            return false;
        };
        const view = self.viewOf(frame, grounds, walker);
        self.visits += try self.far.step(walker, &view, grounds, self.ways) orelse return false;
        return true;
    }

    fn seeker(self: *Agents, now: u64) ?*Walker {
        if (self.walkerOf(self.far.entity)) |walker| {
            if (walker.seen == now and walker.goal != null and self.far.isFor(walker)) return walker;
        }
        var first: ?*Walker = null;
        for (self.order.items) |number| {
            const walker = &self.walkers.items[number];
            if (walker.seeks_at == never or walker.goal == null) continue;
            if (first == null or walker.seeks_at < first.?.seeks_at) first = walker;
        }
        return first;
    }

    // ─── Steps ───────────────────────────────────────────────────────────────

    /// Everybody goes one tick on.
    pub fn walk(self: *Agents, frame: *const Frame, grounds: *const Grounds) Allocator.Error!void {
        const count = self.order.items.len;
        if (count == 0) return;
        self.users.clearRetainingCapacity();
        for (self.order.items) |number| if (sharing.User.of(&self.walkers.items[number], frame.now)) |user| try self.users.append(self.allocator, user);
        var work: Work = .{ .agents = self, .frame = frame, .grounds = grounds, .list = self.order.items };
        frame.pool.run(count, partsFor(count, grain), &work, Work.think);
        try self.doorways.arrange(self.allocator, self.walkers.items, self.order.items, frame.now);
        try self.gather(frame);
        frame.pool.run(count, partsFor(count, grain), &work, Work.steer);
        for (self.order.items) |number| {
            const walker = &self.walkers.items[number];
            const view = self.viewOf(frame, grounds, walker);
            self.act(frame, &view, walker);
        }
    }

    /// Note where everybody stands.
    fn gather(self: *Agents, frame: *const Frame) Allocator.Error!void {
        const others = &self.others;
        others.marks.clearRetainingCapacity();
        if (frame.lay.flat) return others.sort();
        var widest: f32 = 2;
        for (self.order.items) |number| {
            const walker = &self.walkers.items[number];
            widest = @max(widest, walker.range());
            if (!walker.orders.avoid) continue;
            try others.marks.append(self.allocator, .{
                .place = walker.place,
                .velocity = walker.velocity,
                .radius = walker.radius,
                .height = walker.height,
                .walker = number,
                .entity = walker.entity,
            });
        }
        const world = frame.ctx.world;
        const some_lie = for (world.entitiesWith(components.Ragdoll)) |entity| {
            if (world.getComponent(entity, components.Ragdoll).?.state == .limp) break true;
        } else false;
        for (world.entitiesWith(components.CharacterBody)) |entity| {
            if (nav_agent.isWalking(world, entity) and !frame.engaged.moves(entity)) continue;
            // Who lies on the ground has no capsule there: a way goes over them.
            if (some_lie and components.ragdoll_mod.lies(world, entity)) continue;
            const body = world.getComponent(entity, components.CharacterBody) orelse continue;
            const place = self.placeOf(frame, entity) orelse continue;
            const position = (worldTransform(world, entity) orelse continue).position;
            const rest = frame.lay.rest(.{ position[0], position[1], position[2] }, place);
            const known = try self.bystanders.getOrPut(self.allocator, entity);
            const by = known.value_ptr;
            var velocity: Pair = .{ 0, 0 };
            if (known.found_existing and by.seen + 1 == frame.now) velocity = .{ (place[0] - by.place[0] + (rest[0] - by.rest[0])) / frame.dt, (place[2] - by.place[2] + (rest[1] - by.rest[1])) / frame.dt };
            if (avoid.lengthOf(velocity) > 100) velocity = .{ 0, 0 };
            by.* = .{ .place = place, .rest = rest, .velocity = velocity, .seen = frame.now };
            try others.marks.append(self.allocator, .{
                .place = place,
                .velocity = velocity,
                .radius = body.radius,
                .height = Gait.heightOf(body),
                .walker = others_mod.no_walker,
                .entity = entity,
            });
        }
        var at = self.bystanders.count();
        while (at > 0) {
            at -= 1;
            if (self.bystanders.values()[at].seen != frame.now) self.bystanders.swapRemoveAt(at);
        }
        others.cell = widest;
        others.sort();
    }

    /// Take the step in the world, and say what came of it.
    fn act(self: *Agents, frame: *const Frame, view: *const View, walker: *Walker) void {
        if (walker.takes) |corner| self.take(frame, view, walker, &corner);
        if (walker.crossing != null) return self.cross(frame, view, walker);
        self.judge(frame, view, walker);
        switch (walker.body) {
            .character => {
                const still = walker.next[0] == 0 and walker.next[1] == 0;
                // One with nowhere to go is left to whoever else moves it.
                if (walker.goal != null or !still or walker.commanded) {
                    _ = frame.ctx.moveCharacter(walker.entity, .{ walker.next[0], 0, walker.next[1], 0 });
                    walker.asked = walker.next;
                    walker.commanded = walker.goal != null or !still;
                }
            },
            .transform => if (!walker.spot.ref.isNone()) {
                const first = walker.lift == null;
                walker.lift = walker.lift orelse walker.orders.over_ground orelse lift: {
                    // Where it was put says how high it is carried over the ground.
                    const over = walker.place[1] - walker.spot.point[1];
                    break :lift if (over > 0 and over <= walker.height) over else 0;
                };
                if (first) noteOver(frame.ctx.world, walker);
                const from = walker.place;
                walker.place = walker.spot.point;
                const step: Pair = .{ walker.place[0] - from[0] - walker.rest[0], walker.place[2] - from[2] - walker.rest[1] };
                const went = step / @as(Pair, @splat(frame.dt));
                // Far from the origin a place is rounded by more than a slow step
                // is long: from rest nobody would ever get going there. Under a
                // floating origin its `Transform` holds what the place can't.
                const rounding = std.math.floatEps(f32) * @max(@abs(from[0]), @abs(from[2])) / frame.dt;
                const is_free = avoid.lengthOf(went - walker.next) <= rounding;
                walker.velocity = if (first) .{ 0, 0 } else if (is_free) walker.next else went;
                walker.rest = if (is_free and frame.lay.isMoved()) walker.next * @as(Pair, @splat(frame.dt)) - step else .{ 0, 0 };
                put(frame, walker);
            },
        }
        self.turn(frame, walker);
    }

    /// What its state is now, and the events that go with it.
    fn judge(self: *Agents, frame: *const Frame, view: *const View, walker: *Walker) void {
        const bus = frame.ctx.bus;
        const goal = walker.goal orelse {
            walker.state = .idle;
            walker.holdup = .none;
            return;
        };
        const trip = &walker.trip;
        if (trip.waiting > 0) {
            walker.holdup = .waiting;
            trip.waiting -= frame.dt;
            if (trip.waiting > 0) return;
            trip.waiting = 0;
            return goOn(frame, walker);
        }
        // Back from a little way off it does not arrive a second time.
        if (walker.told_arrived and walker.state != .arrived and walker.knowsItsEnd() and walker.hasLeft(1)) walker.told_arrived = false;
        if (walker.there or (walker.crowded and !walker.fallsShort())) {
            if (walker.state == .arrived) return;
            walker.state = .arrived;
            walker.holdup = .none;
            walker.told_stuck = false;
            walker.arrived_away = walker.fromGoal();
            if (walker.told_arrived) return;
            walker.told_arrived = true;
            bus.emitAbout(.arrived, walker.entity, goal.target, @floatFromInt(goal.number));
            if (goal.target != null_entity or trip.count <= 1) return;
            if (trip.wait > 0) {
                trip.waiting = trip.wait;
                walker.holdup = .waiting;
                return;
            }
            return goOn(frame, walker);
        }
        if (walker.isAtRest()) {
            if (!walker.setsOut(self.walkers.items)) return;
            walker.state = .walking;
            walker.anchor_at = frame.now;
        }

        const mesh = view.mesh;
        if (!mesh.has(mesh.settings.tileOf(walker.place[0]), mesh.settings.tileOf(walker.place[2])) or walker.planned_at == never) {
            walker.state = .finding;
            walker.holdup = .ground;
            return;
        }
        if (walker.spot.ref.isNone() or !walker.hasWay()) {
            walker.holdup = if (walker.spot.ref.isNone()) .off_ground else .no_way;
            // In the air, but on its way down.
            const falls = walker.body == .character and !walker.grounded and frame.now - walker.anchor_at < stuck_after;
            if (falls or walker.asked_at != never or walker.seeks_at != never or walker.wanted_count > 0) {
                walker.state = .finding;
                return;
            }
            return giveUp(frame, walker);
        }
        const at_end = walker.wanted_count == 0 and (walker.crowded or walker.left <= walker.orders.stop * 0.5 + 0.15);
        if (at_end and (walker.outcome == .partial or walker.isLeftBehind())) {
            if (walker.seeks_at != never or walker.more == .ahead) {
                // How it goes on is still being looked for.
                walker.state = .finding;
                walker.holdup = .ground;
                walker.anchor_at = frame.now;
                return;
            }
            if (walker.outcome == .partial) {
                // As near as it gets.
                walker.holdup = .no_way;
                walker.arrived_away = walker.fromGoal();
                return giveUp(frame, walker);
            }
        }
        if (walker.orders.speed == 0) {
            // It stands because it was told to, and has its way for later.
            walker.state = .walking;
            walker.holdup = .halted;
            walker.slow = 0;
            walker.anchor = walker.place;
            walker.anchor_at = frame.now;
            return;
        }
        // Who waits for others gets on for as long as they do.
        const waits = walker.turnstile.held or walker.turnstile.queues or walker.line.waits() or walker.lines_up;
        if (walker.behind != others_mod.no_walker) walker.anchor_at = @max(walker.anchor_at, self.walkers.items[walker.behind].anchor_at);
        if (waits) walker.anchor_at = @max(walker.anchor_at, walker.turnstile.moved_at, walker.line.moved_at);
        // Who creeps gets on as well.
        const on = @min(getting_on, walker.orders.speed);
        if (search.flatDistance(walker.place, walker.anchor) > on and walker.turnstile.getsOn(walker.stretch, on)) {
            walker.anchor = walker.place;
            walker.anchor_at = frame.now;
            // Back from a little way off it is not stuck a second time.
            if (!walker.fallsShort() or walker.hasLeft(1)) walker.told_stuck = false;
            walker.state = .walking;
        }
        walker.holdup = if (waits) .doorway else .none;
        const slow = avoid.lengthOf(walker.velocity) < walker.orders.speed * 0.15;
        walker.slow = if (slow) walker.slow +| 1 else 0;
        if (frame.now - walker.anchor_at < stuck_after) {
            if (walker.state != .stuck) walker.state = .walking;
            if (walker.slow > 30 and !waits) walker.holdup = .blocked;
            return;
        }
        walker.holdup = .blocked;
        giveUp(frame, walker);
    }

    fn giveUp(frame: *const Frame, walker: *Walker) void {
        walker.state = .stuck;
        if (walker.told_stuck) return;
        walker.told_stuck = true;
        frame.ctx.bus.emitNamed(.custom, nav_agent.stuck_event, walker.entity, 0);
    }

    /// On to the next point of its patrol.
    fn goOn(frame: *const Frame, walker: *Walker) void {
        const trip = &walker.trip;
        const next = mover_mod.after(trip.loop, trip.count, trip.stop);
        if (next.turned) frame.ctx.bus.emitAbout(.loop, walker.entity, null_entity, 0);
        if (next.stop.finished) {
            trip.stop.finished = true;
            walker.holdup = .none;
            return;
        }
        trip.stop = next.stop;
        noteStop(frame.ctx.world, walker);
        walker.told_arrived = false;
        walker.arrived_away = 0;
        walker.state = .walking;
        walker.holdup = .none;
        walker.anchor_at = frame.now;
        walker.planned_at = never;
        walker.new_goal = true;
    }

    // ─── Links ───────────────────────────────────────────────────────────────

    fn take(self: *Agents, frame: *const Frame, view: *const View, walker: *Walker, corner: *const search.Turn) void {
        walker.takes = null;
        const link = view.mesh.linkOf(corner.link) orelse return;
        // Of two who come to its two ends in one tick only one gets on.
        if (sharing.isMet(walker, link, corner.backwards, self.walkers.items, self.order.items, frame.now)) return;
        walker.line = .{};
        walker.over = null;
        const gravity = if (frame.ctx.physics) |physics| physics.gravity else 9.81;
        const scale = if (frame.ctx.world.getComponent(walker.entity, components.CharacterBody)) |body| body.gravity_scale else 1;
        walker.crossing = .begin(link, corner.backwards, walker.place, walker.orders.speed, gravity * scale);
        walker.crossing.?.onward = walker.onward;
        walker.at = @min(walker.at + corner.leg, @as(u32, @intCast(walker.legs.items.len -| 1)));
        walker.state = .crossing;
        walker.holdup = .none;
        frame.ctx.bus.emitNamed(.custom, nav_agent.link_event, walker.entity, @floatFromInt(@backingInt(walker.crossing.?.kind)));
    }

    /// One tick on a link.
    fn cross(self: *Agents, frame: *const Frame, view: *const View, walker: *Walker) void {
        const crossing = &walker.crossing.?;
        const halted = walker.orders.speed == 0;
        const holds_on = !halted and sharing.holdsOn(walker, self.users.items);
        walker.holdup = if (halted) .halted else if (holds_on) .doorway else .none;
        // It gets on, and who stands behind it waits for that (`judge`).
        if (crossing.kind != .door and !halted and !holds_on) walker.anchor_at = frame.now;
        if (crossing.kind == .door and !halted) switch (doorWay(frame, view, walker, crossing)) {
            .straight => {},
            .ground => return goOnWalking(frame, walker),
            .shut => {
                if (walker.body == .character) _ = frame.ctx.moveCharacter(walker.entity, .{ 0, 0, 0, 0 });
                walker.velocity = .{ 0, 0 };
                walker.asked = .{ 0, 0 };
                return;
            },
        };
        const speed = if (holds_on) 0 else walker.orders.speed;
        const motion = crossing.step(walker.place, if (walker.body == .character) walker.grounded else null, speed, frame.dt);
        const across: Pair = .{ crossing.to[0] - walker.place[0], crossing.to[2] - walker.place[2] };
        switch (walker.body) {
            .character => {
                _ = frame.ctx.moveCharacter(walker.entity, .{ motion.velocity[0], 0, motion.velocity[1], 0 });
                walker.asked = motion.velocity;
                if (motion.lift) |lift| _ = frame.ctx.jumpCharacter(walker.entity, lift);
                walker.commanded = true;
            },
            .transform => if (crossing.kind == .custom) {
                walker.velocity = .{ 0, 0 };
            } else {
                walker.velocity = .{ (motion.place[0] - walker.place[0]) / frame.dt, (motion.place[2] - walker.place[2]) / frame.dt };
                walker.place = motion.place;
                put(frame, walker);
            },
        }
        if (avoid.lengthOf(across) > 0.05) {
            walker.next = across * @as(Pair, @splat(1 / avoid.lengthOf(across)));
            self.turn(frame, walker);
        }
        if (motion.outcome == .going) return;
        if (motion.outcome == .over) walker.over = sharing.gotOff(crossing);
        walker.crossing = null;
        walker.state = .walking;
        walker.anchor = walker.place;
        walker.anchor_at = frame.now;
        walker.spot = .{ .ref = .none, .point = walker.place };
        if (motion.outcome == .failed) {
            walker.planned_at = never;
            giveUp(frame, walker);
        } else if (walker.at < walker.legs.items.len) {
            const spot = view.mesh.closestIn(walker.legs.items[walker.at].ref, walker.place);
            if (spot) |point| walker.spot = .{ .ref = walker.legs.items[walker.at].ref, .point = point };
        }
    }

    /// Off a link and on over the ground, by a way that is looked for anew.
    fn goOnWalking(frame: *const Frame, walker: *Walker) void {
        walker.crossing = null;
        walker.state = .walking;
        walker.holdup = .none;
        walker.anchor = walker.place;
        walker.anchor_at = frame.now;
        walker.planned_at = never;
    }

    /// Open the door of a link. Once it is out of the way the ground goes on
    /// through it, and everybody walks there as through any doorway; where no
    /// ground is found the link is walked straight.
    fn doorWay(frame: *const Frame, view: *const View, walker: *Walker, crossing: *crossing_mod.Crossing) enum { shut, ground, straight } {
        const entity: Entity = std.math.cast(Entity, crossing.owner) orelse return .straight;
        const door = frame.ctx.world.getComponentMut(entity, components.Door);
        // The host of a match opens its doors itself, and a client sees them open.
        if (door == null and !frame.placing.isFar(entity)) return .straight;
        walker.holdup = .doorway;
        const is_open = if (door) |own| own.open and (own.settled or own.progress > 0.95) else false;
        if (!is_open) {
            if (door) |own| {
                if (own.enabled) own.open = true;
                if (own.open and !own.settled) walker.anchor_at = frame.now;
            } else if (goesOn(view, walker, crossing)) return .ground;
            crossing.waited += frame.dt;
            // A door that stays shut is no way. A heavy gate takes its time.
            const opens_in = if (door) |own| math.length3(own.move)[0] / @max(own.speed, 0.01) else 0;
            if (crossing.waited > longest_wait + opens_in) {
                goOnWalking(frame, walker);
                giveUp(frame, walker);
            }
            return .shut;
        }
        if (goesOn(view, walker, crossing)) return .ground;
        crossing.opened += frame.dt;
        return if (crossing.opened < 1.5) .shut else .straight;
    }

    /// Whether the ground leads straight on to the other side. The ground
    /// it waits on was built again when the door moved.
    fn goesOn(view: *const View, walker: *Walker, crossing: *const crossing_mod.Crossing) bool {
        walker.stand(view);
        return search.sight(view.mesh, view.filter, walker.spot, crossing.to) >= 1;
    }

    // ─── Looking ─────────────────────────────────────────────────────────────

    /// Turn it to where it goes, or to its target.
    fn turn(self: *Agents, frame: *const Frame, walker: *Walker) void {
        _ = self;
        const orders = &walker.orders;
        if (orders.facing == .none) return;
        var toward = walker.next;
        const target = if (walker.goal) |goal| goal.target else null_entity;
        const at_target = target != null_entity and (orders.facing == .target or walker.isAtRest());
        if (at_target) {
            const place = walker.goal.?.place;
            toward = .{ place[0] - walker.place[0], place[2] - walker.place[2] };
        } else {
            if (walker.isStanding()) return;
            // Hardly moving, or making room for who gets on a link first, it
            // looks where it wants to go, not where it is pushed.
            const looks_on = walker.lines_up or avoid.lengthOf(toward) < orders.speed * 0.3;
            if (walker.crossing == null and looks_on) toward = walker.aim;
            // Before a link it watches those who come over it.
            if (walker.line.waits() and !walker.line.outside) toward = walker.line.along();
        }
        const length = avoid.lengthOf(toward);
        if (length < 1e-3) return;
        const wanted = toward * @as(Pair, @splat(1 / length));
        const before = walker.facing;
        walker.facing = turned(before, wanted, if (orders.turn_speed > 0) orders.turn_speed * frame.dt else 180);
        if (walker.facing[0] == before[0] and walker.facing[1] == before[1]) return;
        const world: *World = frame.ctx.world;
        const parent = world.getParent(walker.entity);
        const rotation = rotationOf(walker.facing);
        const transform = world.getComponentMut(walker.entity, Transform) orelse return;
        transform.rotation = if (parent) |above| zm.qmul(rotation, zm.inverse(hierarchy.worldTransform(world, above).rotation)) else rotation;
        walker.looks = if (parent == null) walker.facing else facingOf(hierarchy.worldTransform(world, walker.entity).rotation);
    }
};

/// A place in the world as the mesh has it.
fn onMesh(frame: *const Frame, place: math.Vec) [3]f32 {
    return frame.lay.on(.{ place[0], place[1], place[2] });
}

/// Whether these are still its points, moved along with everything else.
fn isOnTheWayTo(frame: *const Frame, walker: *const Walker, points: []const mover_mod.Point) bool {
    const goal = walker.goal orelse return false;
    const index = walker.trip.stop.index;
    if (goal.target != null_entity or walker.trip.count != points.len or index >= points.len) return false;
    return search.distance(goal.place, onMesh(frame, points[index].position)) < 0.25;
}

/// Write on the component which point it walks to.
fn noteStop(world: *World, walker: *const Walker) void {
    const agent = world.getComponent(walker.entity, NavAgent) orelse return;
    if (agent.next_point == walker.trip.stop.index) return;
    world.getComponentMut(walker.entity, NavAgent).?.next_point = walker.trip.stop.index;
}

/// Write on the component how high it is carried: where it is does not say so
/// when a saved game finds it on a ladder, or when it is switched on in the air.
fn noteOver(world: *World, walker: *const Walker) void {
    const agent = world.getComponent(walker.entity, NavAgent) orelse return;
    if (agent.over_ground >= 0) return;
    world.getComponentMut(walker.entity, NavAgent).?.over_ground = walker.lift orelse return;
}

/// Put the entity where its walker is. One that stands is not written to, for
/// others look again at whatever was.
fn put(frame: *const Frame, walker: *const Walker) void {
    const world: *World = frame.ctx.world;
    var place = frame.lay.off(.{ walker.place[0], walker.place[1] + (walker.lift orelse 0), walker.place[2] });
    place[0] += walker.rest[0];
    place[2] += walker.rest[1];
    // How far to the front it is drawn is its own.
    if (frame.lay.flat) place[2] = (worldTransform(world, walker.entity) orelse return).position[2];
    const local = if (world.getParent(walker.entity)) |parent| zm.mul(math.vec4(place[0], place[1], place[2], 1), zm.inverse(hierarchy.worldMatrix(world, parent))) else math.vec3(place[0], place[1], place[2]);
    const position = (world.getComponent(walker.entity, Transform) orelse return).position;
    const there: math.Vec = .{ local[0], local[1], local[2], position[3] };
    if (@reduce(.And, position == there)) return;
    world.getComponentMut(walker.entity, Transform).?.position = there;
}

fn worldTransform(world: *const World, entity: Entity) ?Transform {
    const own = world.getComponent(entity, Transform) orelse return null;
    return if (world.getParent(entity) == null) own.* else hierarchy.worldTransform(world, entity);
}

/// False for a place that is no number, or farther off than a level reaches.
fn isSane(place: [3]f32) bool {
    for (place) |lane| if (!(@abs(lane) <= settings_mod.max_coordinate)) return false;
    return true;
}

/// A number for somebody who is followed, and for no list of points.
fn keyOfTarget(target: Entity) u64 {
    return @as(u64, target) | 1 << 63;
}

/// A number for a list of points, to notice when it is another one.
fn keyOf(points: []const mover_mod.Point) u64 {
    if (points.len == 0) return 0;
    var hasher = std.hash.Wyhash.init(points.len);
    for (points) |*point| {
        const place = [3]f32{ point.position[0], point.position[1], point.position[2] };
        hasher.update(std.mem.asBytes(&place));
    }
    return hasher.final() | 1;
}

/// The way something turned by `rotation` looks (its own −z), on the ground.
fn facingOf(rotation: math.Vec) Pair {
    const x = -2 * (rotation[0] * rotation[2] + rotation[1] * rotation[3]);
    const z = -(1 - 2 * (rotation[0] * rotation[0] + rotation[1] * rotation[1]));
    const length = avoid.lengthOf(.{ x, z });
    return if (length > 1e-3) .{ x / length, z / length } else .{ 0, -1 };
}

/// Standing upright and looking along `facing`. Only roots: the same on every machine.
fn rotationOf(facing: Pair) math.Vec {
    // A turn by `angle` about y looks along (−sin, −cos). The greater of the two
    // numbers comes from the root: where 1 and the cosine all but cancel out,
    // rounding leaves nothing of the smaller one.
    const cosine = -facing[1];
    const sine = -facing[0];
    if (cosine >= 0) {
        const half = @sqrt((1 + cosine) * 0.5);
        return math.vec4(0, sine / (2 * half), 0, half);
    }
    const half = std.math.copysign(@sqrt((1 - cosine) * 0.5), sine);
    return math.vec4(0, half, 0, sine / (2 * half));
}

/// `from` turned towards `to` by `degrees` at most, both of length one.
fn turned(from: Pair, to: Pair, degrees: f32) Pair {
    if (degrees >= 180) return to;
    const cosine = settings_mod.cosDegrees(@min(degrees, 90));
    if (avoid.dot(from, to) >= cosine and degrees < 90) return to;
    const sine = settings_mod.sinDegrees(@min(degrees, 90));
    const left = from[0] * to[1] - from[1] * to[0] >= 0;
    const turn_sine = if (left) sine else -sine;
    const result: Pair = .{ from[0] * cosine - from[1] * turn_sine, from[0] * turn_sine + from[1] * cosine };
    const length = avoid.lengthOf(result);
    return result * @as(Pair, @splat(1 / length));
}

test {
    _ = @import("agents_tests.zig");
    _ = @import("halted_tests.zig");
    _ = @import("rest_tests.zig");
}
