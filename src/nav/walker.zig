//! One agent on its way over the mesh: what it was told, where it is, the way
//! it found and the step it takes next (docs/NAVIGATION.md → "Agents").
//!
//! Everything here reads the mesh and the other walkers and writes only the
//! walker itself, so that hundreds are worked out side by side.
const std = @import("std");
const math = @import("../math/vec.zig");
const mesh_mod = @import("mesh.zig");
const search = @import("search.zig");
const avoid = @import("avoid.zig");
const others_mod = @import("others.zig");
const doorways = @import("doorways.zig");
const manners = @import("manners.zig");
const crossing_mod = @import("crossing.zig");
const link_mod = @import("link.zig");
const sharing = @import("sharing.zig");
const nav_agent = @import("../components/nav_agent.zig");
const mover_mod = @import("../components/mover.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const fold_mod = @import("fold.zig");

const fold = fold_mod.fold;
const Hasher = fold_mod.Hasher;
const Allocator = std.mem.Allocator;
pub const Entity = sparse_set.Entity;
pub const Pair = avoid.Pair;
const Mesh = mesh_mod.Mesh;
const Spot = mesh_mod.Spot;
const Leg = search.Leg;
const Turn = search.Turn;
const Filter = search.Filter;
const Searcher = search.Searcher;
const Others = others_mod.Others;

/// What an agent is doing.
pub const State = enum(u8) {
    /// It has nowhere to go.
    idle = 0,
    /// Its way is being looked for, or the ground under it being built.
    finding = 1,
    walking = 2,
    /// On a jump, a ladder, a door.
    crossing = 3,
    arrived = 4,
    /// There is no way there, or it can't get on.
    stuck = 5,
};

/// Why it stands still while it wants to walk, for `nav_agent` and the debug layer.
pub const Holdup = enum(u8) {
    none = 0,
    /// The ground under it or on its way is not built yet.
    ground = 1,
    /// It is not on walkable ground, and there is none near it.
    off_ground = 2,
    /// The ground it stands on does not lead to where it was sent.
    no_way = 3,
    /// Others come through the doorway it wants to take.
    doorway = 4,
    /// Others, or something the mesh does not know, are in its way.
    blocked = 5,
    /// It waits at a point of its patrol.
    waiting = 6,
    /// Its speed is 0.
    halted = 7,
};

/// What it was told, copied from its component every tick.
pub const Orders = struct {
    speed: f32 = 3.5,
    acceleration: f32 = 14,
    /// Degrees a second; 0 turns at once.
    turn_speed: f32 = 540,
    facing: nav_agent.Facing = .travel,
    stop: f32 = 0.3,
    /// How near its body and that of whoever it follows let it come; 0 when it
    /// follows nobody.
    touch: f32 = 0,
    avoid: bool = true,
    priority: i32 = 0,
    /// How high it is carried over the ground, when that is known.
    over_ground: ?f32 = null,
    /// It goes on after this place without stopping.
    passes: bool = false,
};

/// How a body is moved.
pub const Body = enum(u8) {
    /// Its `Transform` is put where it steps, on the ground.
    transform,
    /// Its `CharacterBody` is told how fast to walk.
    character,
};

/// The tick of what has not been asked or done.
pub const never: u64 = std.math.maxInt(u64);

/// Tiles it can wait for: those its search came to, and so many round its goal.
pub const most_wanted = 15;
const most_round = 4;
/// The way to a goal farther off than this many tiles is found in stretches of
/// that length: only the ground round the next one has to be built.
pub const stretch_tiles: f32 = 15;

/// Whether the way to a goal is found in stretches.
pub fn isFar(mesh: *const Mesh, from: [3]f32, goal: [3]f32) bool {
    return search.distance(from, goal) > 1.25 * stretch_tiles * mesh.settings.tileSize();
}

/// Metres from the place somebody is sent to within which ground is still at it.
pub fn reachOf(radius: f32, stop_distance: f32) f32 {
    return @max(radius + 1, @min(stop_distance, 4));
}

/// Metres of way it looks ahead for a doorway, and the longest one it measures.
/// A gate for two is no longer than the last: behind that it is a corridor.
const look_ahead: f32 = 6;
const longest_stretch: f32 = 40;
const longest_gate: f32 = 5;
/// Legs of a way the string is pulled through at once.
const window_legs = 32;
/// Seconds ahead it keeps clear of others, and of walls.
const horizon: f32 = 1.2;
const wall_horizon: f32 = 0.2;
/// Metres it keeps between itself and another beside the two radii.
const elbow_room: f32 = 0.05;
/// Seconds in which two that overlap come apart.
const parting: f32 = 0.12;
/// Metres from the line between two polygons at which it walks on both.
const on_line: f32 = 0.02;

/// Metres somebody who arrived can be pushed before it walks back.
const pushed_off: f32 = 0.25;
/// Walls it looks at beside it.
const most_walls = avoid.max_planes - avoid.max_neighbours;

/// The mesh and prices of one walker.
pub const View = struct {
    mesh: *const Mesh,
    /// What is in its way, to see a goal past it.
    sight: ?search.Sight = null,
    filter: *const Filter,
    /// The number of these prices, which no others of the level have.
    prices: u32 = 0,
    /// Everybody who is on a link or in line for one.
    users: []const sharing.User = &.{},
    now: u64,
    dt: f32,
};

pub const Walker = struct {
    entity: Entity = sparse_set.null_entity,
    /// The tick it was last met in the world.
    seen: u64 = 0,
    orders: Orders = .{},
    body: Body = .transform,
    ground: u8 = 0,
    /// Where in the table is what the ground costs it and how it can leap, and
    /// the number of those its way was looked for with.
    filter: u16 = 0,
    priced: u32 = 0,
    radius: f32 = 0.4,
    height: f32 = 1.8,

    /// Its feet, and where they were a tick ago.
    place: [3]f32 = .{ 0, 0, 0 },
    before: [3]f32 = .{ 0, 0, 0 },
    /// What `place` leaves out of where it is (`Lay.rest`).
    rest: Pair = .{ 0, 0 },
    /// How high the `Transform` is over the feet, once it is known.
    lift: ?f32 = null,
    grounded: bool = true,
    spot: Spot = .{ .ref = .none, .point = .{ 0, 0, 0 } },
    /// Metres a second on the ground, as it really went.
    velocity: Pair = .{ 0, 0 },
    /// The same as its body was last asked for. A step or a slope takes some of
    /// it, and it does not start from rest again because of that.
    asked: Pair = .{ 0, 0 },
    /// The way it looks, of length one; nothing before it is known.
    facing: Pair = .{ 0, 0 },
    /// The same as the world had it afterwards: another one there now means that
    /// somebody else turned it.
    looks: Pair = .{ 0, 0 },

    state: State = .idle,
    holdup: Holdup = .none,
    goal: ?Goal = null,
    trip: Trip = .{},
    /// Whom it follows is somebody else by now, on the same id (`Agents.noteBirths`).
    lost_target: bool = false,
    /// The link it is on, its place in line before one, and the one it has just
    /// got off, until it is clear of its end.
    crossing: ?crossing_mod.Crossing = null,
    line: sharing.Line = .{},
    over: ?crossing_mod.Crossing = null,
    /// The first corner of its way past the link it comes to next.
    onward: [3]f32 = .{ 0, 0, 0 },
    /// Its body was told to move and has to be told to stop.
    commanded: bool = false,
    /// A film has it, or it is out of a saved game: it is in nobody's way and goes
    /// nowhere until it takes up again what it was about (`Agents.takeUp`).
    held: bool = false,

    /// The way: polygons from where it is to where it goes. `at` is the one it is in.
    legs: std.ArrayList(Leg) = .empty,
    at: u32 = 0,
    end: [3]f32 = .{ 0, 0, 0 },
    outcome: search.Outcome = .nowhere,
    more: search.More = .none,
    /// The place it last looked for a way to, and the one its way leads to.
    sought: [3]f32 = .{ 0, 0, 0 },
    leads_to: [3]f32 = .{ 0, 0, 0 },
    /// The place nearest to its goal that it was at or on its way to. The next
    /// stretch ends nearer still, so that it never walks to and fro.
    closest: [3]f32 = .{ 0, 0, 0 },
    /// The mesh as it was then.
    revision: u64 = 0,
    /// The tick the way was looked for, or `never` when there is none for this goal.
    planned_at: u64 = never,
    /// The tick it asked for a way on, or `never`.
    asked_at: u64 = never,
    wanted: [most_wanted][2]i32 = undefined,
    wanted_count: u8 = 0,
    visited: u32 = 0,
    /// The tick it asked for a long look (`far.zig`), or `never`; and whether
    /// its way took one, so that the next one will too.
    seeks_at: u64 = never,
    far: bool = false,
    /// It has another goal than the last way was looked for.
    new_goal: bool = true,

    /// Where it last got on, to know when it does not.
    anchor: [3]f32 = .{ 0, 0, 0 },
    anchor_at: u64 = 0,
    /// Ticks it has been much slower than it wants to.
    slow: u16 = 0,
    /// It touches somebody who stands where it wants to be.
    crowded: bool = false,
    /// The walker it stands behind, who can't get on either, or `no_walker`.
    behind: u32 = others_mod.no_walker,
    told_stuck: bool = false,
    /// It said that it arrived at this goal, and how far from it that was.
    told_arrived: bool = false,
    arrived_away: f32 = 0,
    /// Ticks since it last touched somebody who keeps it from getting nearer.
    alone: u16 = 0,

    // ─── Worked out every tick ───────────────────────────────────────────────

    /// The corner it walks to, and how far off that is.
    corner: [3]f32 = .{ 0, 0, 0 },
    away: f32 = 0,
    /// The link that begins there, when it is near enough to take it.
    takes: ?Turn = null,
    /// The kind of link it is about to take: it lets somebody get on first who
    /// is nearer or has not left the place where that begins.
    boards: ?link_mod.Kind = null,
    lines_up: bool = false,
    /// Metres of way left.
    left: f32 = 0,
    there: bool = false,
    /// It would be there if it were not for a wall in between.
    hidden: bool = false,
    /// How it would walk if nobody else were there.
    aim: Pair = .{ 0, 0 },
    next: Pair = .{ 0, 0 },
    stretch: ?doorways.Stretch = null,
    turnstile: doorways.Turnstile = .{},
    /// The doorway it just came out of.
    exit: ?doorways.Exit = null,

    pub const Goal = struct {
        place: [3]f32,
        /// Which point of a patrol; 0 for a target.
        number: u8 = 0,
        target: Entity = sparse_set.null_entity,
    };

    /// How far it is with the points it was given.
    pub const Trip = struct {
        /// Tells one list of points, or one target, from the next.
        key: u64 = 0,
        /// The list of points it last walked, which it goes back to after a chase.
        points: u64 = 0,
        stop: mover_mod.Stop = .{},
        count: u8 = 0,
        loop: mover_mod.Loop = .loop,
        wait: f32 = 0,
        /// Seconds left to stand at the point it came to.
        waiting: f32 = 0,
    };

    pub fn deinit(self: *Walker, shared: Allocator) void {
        self.legs.deinit(shared);
        self.* = undefined;
    }

    /// Where it is and what it is about to do, for the state digest.
    pub fn digest(self: *const Walker, hasher: *Hasher) void {
        inline for (.{
            "entity",     "ground",       "place",     "velocity", "asked",      "facing",   "state",        "goal",      "trip",
            "crossing",   "commanded",    "at",        "end",      "planned_at", "asked_at", "anchor",       "anchor_at", "slow",
            "told_stuck", "told_arrived", "turnstile", "exit",     "more",       "closest",  "seeks_at",     "far",       "new_goal",
            "filter",     "priced",       "sought",    "leads_to", "outcome",    "alone",    "arrived_away", "looks",     "line",
            "over",       "onward",
        }) |name| fold(hasher, @field(self, name));
        fold(hasher, self.legs.items.len);
        for (self.legs.items) |*leg| fold(hasher, leg.ref);
        fold(hasher, self.wanted_count);
        for (self.wanted[0..self.wanted_count]) |tile| fold(hasher, tile);
    }

    pub fn hasWay(self: *const Walker) bool {
        return self.at < self.legs.items.len;
    }

    /// Ask for a way, once: the first to ask is the first to get one.
    pub fn ask(self: *Walker, now: u64) void {
        if (self.asked_at == never) self.asked_at = now;
    }

    /// Ask for a long look, in the same way.
    pub fn seek(self: *Walker, now: u64) void {
        if (self.seeks_at == never) self.seeks_at = now;
    }

    pub fn forget(self: *Walker) void {
        self.legs.clearRetainingCapacity();
        self.at = 0;
        self.outcome = .nowhere;
        self.more = .none;
        self.asked_at = never;
        self.seeks_at = never;
        self.far = false;
        self.wanted_count = 0;
        self.takes = null;
        self.stretch = null;
    }

    /// Someone who does not want to be anywhere else now.
    pub fn isStanding(self: *const Walker) bool {
        return switch (self.state) {
            .idle, .arrived => true,
            .stuck => self.holdup != .blocked,
            .finding, .walking, .crossing => false,
        };
    }

    /// Told to stand before it got to where it was sent, by a speed of 0. It is
    /// as much in the way of the others as a pillar.
    pub fn isHalted(self: *const Walker) bool {
        return self.orders.speed == 0 and !self.isAtRest();
    }

    /// True when its way ends before the goal, and nothing it knows of leads on.
    pub fn fallsShort(self: *const Walker) bool {
        return self.outcome == .partial and self.hasWay() and self.more != .ahead and self.wanted_count == 0;
    }

    /// True for one who stands where it was sent, or as near to that as it gets.
    pub fn isAtRest(self: *const Walker) bool {
        return switch (self.state) {
            .arrived => true,
            .stuck => self.holdup == .no_way and self.fallsShort(),
            .idle, .finding, .walking, .crossing => false,
        };
    }

    /// True when its way leads to where its goal was, and that is somewhere
    /// else now: the next way is still being looked for.
    pub fn isLeftBehind(self: *const Walker) bool {
        const goal = self.goal orelse return false;
        return self.outcome == .found and search.distance(self.leads_to, goal.place) > 0.5;
    }

    /// The speed its next step starts from: what it asked its body for, unless
    /// something else moves the body.
    pub fn going(self: *const Walker) Pair {
        return if (self.body == .character and self.commanded) self.asked else self.velocity;
    }

    /// Metres to where it was sent, or to the nearest ground to it that it gets to.
    pub fn fromGoal(self: *const Walker) f32 {
        const goal = self.goal orelse return 0;
        if (self.fallsShort()) return search.flatDistance(self.place, self.end);
        const to_end = if (self.outcome == .found and !self.isLeftBehind()) search.flatDistance(self.place, self.end) else std.math.inf(f32);
        return @min(search.flatDistance(self.place, goal.place), to_end);
    }

    /// Metres it still has to go: along its way, and past the end of a stretch as the crow flies.
    pub fn toGo(self: *const Walker) f32 {
        const goal = self.goal orelse return 0;
        return if (self.more == .ahead) self.left + search.distance(self.end, goal.place) else self.left;
    }

    /// Metres from where it comes to rest at which it stops: as it was told, and
    /// no nearer to whoever it follows than the two bodies let it.
    pub fn stopsAt(self: *const Walker) f32 {
        return if (self.fallsShort()) self.orders.stop else @max(self.orders.stop, self.orders.touch);
    }

    /// Whether its way tells how near to its goal it gets. Before that a goal beside
    /// the ground seems farther off than where it arrived.
    pub fn knowsItsEnd(self: *const Walker) bool {
        return self.outcome == .found or (self.planned_at != never and self.wanted_count == 0);
    }

    /// Farther from the goal than where it arrived, by more than `margin` metres.
    pub fn hasLeft(self: *const Walker, margin: f32) bool {
        if (self.goal == null) return false;
        const stop = self.stopsAt();
        return self.fromGoal() > @max(stop, self.arrived_away) + @max(margin, stop * 0.15);
    }

    /// At rest where it was sent, or near enough to stay there.
    fn isSettled(self: *const Walker) bool {
        return self.isAtRest() and !self.hasLeft(pushed_off);
    }

    /// Whether to set out again, from rest: it was pushed off, whoever it follows
    /// went behind a wall, or those who stood round the place have gone.
    pub fn setsOut(self: *const Walker, walkers: []const Walker) bool {
        if (!self.isSettled() or (self.hidden and self.state == .arrived)) return true;
        return self.alone % 60 == 59 and self.fromGoal() > self.stopsAt() + 0.25 and !self.fitsNoNearer(walkers);
    }

    // ─── Where it is ─────────────────────────────────────────────────────────

    /// Find the place on the mesh under its feet.
    pub fn stand(self: *Walker, view: *const View) void {
        const mesh = view.mesh;
        const step = mesh.settings.size.step;
        if (mesh.polygonOf(self.spot.ref) != null) {
            const spot = search.slide(mesh, view.filter, self.spot, self.place);
            const rise = @abs(spot.point[1] - self.place[1]);
            const near = if (self.grounded) step + 0.6 else @max(self.height, 1.5);
            if (search.flatDistance(spot.point, self.place) <= self.radius + 0.15 and rise <= near) {
                self.spot = spot;
                return;
            }
        }
        const reach = self.radius + 1;
        const areas = view.filter.areas();
        self.spot = mesh.nearestOf(self.place, .{ reach, @max(self.height, 1.5), reach }, areas) orelse
            mesh.nearestOf(self.place, .{ reach * 3, @max(self.height, 1.5) * 2, reach * 3 }, areas) orelse
            .{ .ref = .none, .point = self.place };
    }

    // ─── The way ─────────────────────────────────────────────────────────────

    /// Look for a way to its goal.
    pub fn plan(self: *Walker, view: *const View, searcher: *Searcher, shared: Allocator, limits: *const search.Limits) void {
        const first = self.planned_at == never;
        self.asked_at = never;
        self.wanted_count = 0;
        self.visited = 0;
        self.planned_at = view.now;
        self.priced = view.prices;
        self.revision = view.mesh.revision;
        if (self.new_goal) {
            self.new_goal = false;
            self.seeks_at = never;
            self.far = false;
            self.closest = self.place;
        }
        const goal = self.goal orelse return;
        self.sought = goal.place;
        if (self.spot.ref.isNone()) return;
        const mesh = view.mesh;
        var own = self.limitsFor(mesh, limits);
        own.tiles = most_wanted - most_round;
        const end = self.target(view);
        var route = searcher.find(mesh, view.filter, self.spot, &end, own) catch {
            // There was no memory for it: it asks again.
            self.planned_at = never;
            return;
        };
        self.visited = route.visited;
        // To a place without ground there is no way to find, only one near it.
        if (route.more == .unknown and end.spot.ref.isNone() and own.ahead == std.math.inf(f32)) route.more = .none;
        if (route.more == .unknown) {
            // There may be a way round that this did not get to see. Until that
            // is known, the one it has is better than one to a dead end.
            self.seek(view.now);
            if (!first and self.hasWay() and (self.outcome == .found or self.more == .ahead)) return;
        } else {
            self.seeks_at = never;
            self.far = false;
        }
        for (route.wanted) |tile| self.want(tile);
        if (self.wanted_count > 0 and route.outcome == .partial and !first and self.outcome == .found) {
            // It has a way. While the ground for a cheaper one is built it goes
            // on by the best it knows, and not to the end of half a way.
            own.tiles = 0;
            const visited = route.visited;
            route = searcher.find(mesh, view.filter, self.spot, &end, own) catch {
                self.planned_at = never;
                return;
            };
            self.visited = visited + route.visited;
            route.more = .none;
        }
        self.take(&route, shared);
        if (route.more != .none) return;
        // Of what is not built round something solid there may be ground on this
        // side of it.
        if (end.round != null or route.outcome != .found) self.wantRound(mesh, goal.place, end.round orelse .{ 0, 0, 0 });
    }

    /// The ground at its goal, or no polygon where there is none.
    pub fn target(self: *const Walker, view: *const View) search.Target {
        const goal = &self.goal.?;
        const near = reachOf(self.radius, self.orders.stop);
        var reach: [3]f32 = .{ near, 4, near };
        if (view.sight) |*sight| reach = sight.reachTo(goal.target, goal.place, reach);
        return search.Target.at(view.mesh, goal.place, goal.target, reach, view.filter.areas(), view.sight) orelse
            .{ .spot = .{ .ref = .none, .point = goal.place }, .round = reach };
    }

    /// The limits of a search for its way: one to a far goal ends a stretch ahead.
    pub fn limitsFor(self: *Walker, mesh: *const Mesh, limits: *const search.Limits) search.Limits {
        var own = limits.*;
        const goal = self.goal.?.place;
        const tile = mesh.settings.tileSize();
        if (search.distance(self.place, goal) < search.distance(self.closest, goal)) self.closest = self.place;
        if (!isFar(mesh, self.place, goal)) return own;
        own.ahead = stretch_tiles * tile;
        own.below = search.distance(self.closest, goal) - tile;
        return own;
    }

    /// Take a way that was found.
    pub fn take(self: *Walker, route: *const search.Route, shared: Allocator) void {
        self.legs.clearRetainingCapacity();
        self.at = 0;
        self.outcome = route.outcome;
        self.more = route.more;
        self.end = route.end;
        self.leads_to = self.sought;
        if (route.more == .ahead) self.closest = route.end;
        self.legs.appendSlice(shared, route.legs) catch {
            self.outcome = .nowhere;
            self.planned_at = never;
        };
    }

    /// Whether the next stretch of its way is due.
    pub fn nearsEnd(self: *const Walker, mesh: *const Mesh) bool {
        return self.more == .ahead and self.left < stretch_tiles * 0.5 * mesh.settings.tileSize();
    }

    /// Ask for the tiles round a place that are not built.
    fn wantRound(self: *Walker, mesh: *const Mesh, place: [3]f32, reach: [3]f32) void {
        const settings = &mesh.settings;
        const last = [2]i32{ settings.tileOf(place[0] + reach[0]), settings.tileOf(place[2] + reach[2]) };
        var z = settings.tileOf(place[2] - reach[2]);
        while (z <= last[1]) : (z += 1) {
            var x = settings.tileOf(place[0] - reach[0]);
            // One that is never built is not worth waiting for.
            while (x <= last[0]) : (x += 1) if (settings.hasTile(x, z) and !mesh.has(x, z)) self.want(.{ x, z });
        }
    }

    fn want(self: *Walker, tile: [2]i32) void {
        if (self.wanted_count == most_wanted) return;
        for (self.wanted[0..self.wanted_count]) |known| if (known[0] == tile[0] and known[1] == tile[1]) return;
        self.wanted[self.wanted_count] = tile;
        self.wanted_count += 1;
    }

    /// The last of the next legs of its way that it is on. Who walks along the
    /// line between two polygons is in both of them: going by the earlier one,
    /// the way would lead to a corner that is behind it by now.
    fn legUnder(self: *const Walker, mesh: *const Mesh) ?usize {
        const near = self.legs.items[self.at..@min(self.legs.items.len, self.at + 16)];
        var on: ?usize = for (near, 0..) |*leg, index| {
            if (leg.ref.eql(self.spot.ref)) break index;
        } else null;
        if (on != null and !mesh.isAtEdge(self.spot, on_line)) return self.at + on.?;
        // Only over an edge the two share: polygons that meet in a corner may do
        // so in a gap it does not fit through.
        var ways = mesh.ways(self.spot.ref) orelse return null;
        while (ways.next()) |way| {
            if (way.to.isNone() or !way.link.isNone()) continue;
            if (search.distanceToEdge(self.spot.point, way.left, way.right) > on_line) continue;
            const first = if (on) |index| index + 1 else 0;
            for (near[first..], first..) |*leg, index| {
                // A link is taken where it begins, not walked past.
                if (index > 0 and !leg.link.isNone()) break;
                if (leg.ref.eql(way.to)) on = index;
            }
        }
        return if (on) |index| self.at + index else null;
    }

    /// Keep `at` on the leg it stands in; pushed off its way, find the short way back to it.
    fn follow(self: *Walker, view: *const View, searcher: *Searcher, shared: Allocator) void {
        if (!self.hasWay()) return;
        if (self.legUnder(view.mesh)) |leg| {
            self.at = @intCast(leg);
            return;
        }
        const legs = self.legs.items;
        const aim = @min(self.at + 2, legs.len - 1);
        const goal: search.Target = .{ .spot = .{ .ref = legs[aim].ref, .point = middle(legs[aim].left, legs[aim].right) } };
        const back = searcher.find(view.mesh, view.filter, self.spot, &goal, .{ .visits = 64, .patience = 48, .tiles = 1 }) catch return self.ask(view.now);
        if (back.outcome != .found) return self.ask(view.now);
        self.legs.replaceRange(shared, 0, aim + 1, back.legs) catch return self.ask(view.now);
        self.at = 0;
    }

    // ─── The step ────────────────────────────────────────────────────────────

    /// Work out where it is, where its way goes on and how fast it wants to walk there.
    pub fn think(self: *Walker, view: *const View, searcher: *Searcher, shared: Allocator) void {
        self.boards = null;
        self.lines_up = false;
        // On a link it is off the ground, and its way goes on where that ends.
        if (self.crossing) |*crossing| {
            self.corner = crossing.to;
            self.away = search.flatDistance(self.place, crossing.to);
            self.stretch = null;
            return;
        }
        self.takes = null;
        // It loses its place in line unless it still comes to that link.
        const line = self.line;
        self.line = .{};
        if (self.over) |*over| if (!sharing.stillLeaves(self, over, view.dt)) {
            self.over = null;
        };
        self.there = false;
        self.hidden = false;
        self.aim = .{ 0, 0 };
        self.corner = self.place;
        self.away = 0;
        const had_ground = !self.spot.ref.isNone();
        self.stand(view);
        const goal = self.goal orelse return;
        self.corner = goal.place;
        self.away = search.flatDistance(self.place, goal.place);
        if (self.spot.ref.isNone()) {
            self.stretch = null;
            return;
        }
        // Fallen onto the ground, or the ground has come to it: from here there may be a way.
        if (!had_ground and !self.hasWay()) self.ask(view.now);
        self.follow(view, searcher, shared);
        self.there = self.isThere(view, &goal);
        // Who settled at the edge of a crowd stands there as well.
        const settled = self.isSettled();
        if (self.there or settled or !self.hasWay()) {
            self.left = if (settled and self.state == .stuck) self.fromGoal() else 0;
            self.stretch = null;
            return;
        }

        var buffer: [6]Turn = undefined;
        var corners = self.cornersAhead(view, &buffer);
        if (corners.len > 1 and view.now +% self.entity & 7 == 0 and self.cut(view, searcher, shared, corners)) corners = self.cornersAhead(view, &buffer);
        if (corners.len == 0) return;
        const legs = self.legs.items;
        const whole = self.at + window_legs >= legs.len;
        const end = self.windowEnd();
        self.left = search.lengthOf(view.mesh, self.place, corners);
        const final = corners[corners.len - 1].point;
        const ends_here = whole and search.flatDistance(final, end) < 1e-3;
        if (!ends_here) self.left += search.distance(final, self.end);
        // Told to stand it is not going through any doorway. One that it stands in
        // it keeps, or those who come the other way would be let in.
        const passes = self.orders.speed > 0 or (self.turnstile.state == .goes and self.turnstile.entered);
        const looks = view.now +% self.entity & 3 == 0 or self.turnstile.state != .none or self.at == 0;
        if (!passes) self.stretch = null else if (looks) self.stretch = self.doorwayAhead(view, corners);
        self.pace(view, corners, ends_here, &line);
        const stretch = if (self.stretch) |*found| found else return;
        if (!self.turnstile.knows(stretch, self.radius)) {
            stretch.mouths = self.measure(view, corners, stretch);
        } else if (self.turnstile.side == 0) self.turnstile.side = self.waitingSide(view, &self.turnstile.mouth);
    }

    /// Where the part of its way that is pulled straight ends.
    fn windowEnd(self: *const Walker) [3]f32 {
        const legs = self.legs.items;
        if (self.at + window_legs >= legs.len) return self.end;
        const last = &legs[self.at + window_legs - 1];
        return middle(last.left, last.right);
    }

    fn cornersAhead(self: *const Walker, view: *const View, buffer: []Turn) []Turn {
        const legs = self.legs.items;
        const window = legs[self.at..@min(legs.len, self.at + window_legs)];
        return search.straighten(view.mesh, window, self.spot.point, self.windowEnd(), buffer);
    }

    /// Leave out a corner it can see past. A way is found from polygon to
    /// polygon and may bend where nothing is but the corner of one, and all who
    /// come by would squeeze round it.
    fn cut(self: *Walker, view: *const View, searcher: *Searcher, shared: Allocator, corners: []const Turn) bool {
        if (!corners[0].link.isNone()) return false;
        const corner = &corners[1];
        const number = self.at + corner.leg - @intFromBool(!corner.link.isNone());
        if (number >= self.legs.items.len) return false;
        const straight = search.distance(self.spot.point, corner.point);
        if (search.distance(self.spot.point, corners[0].point) + search.distance(corners[0].point, corner.point) < straight + 0.001) return false;
        if (search.sight(view.mesh, view.filter, self.spot, corner.point) < 1) return false;
        const goal: search.Target = .{ .spot = .{ .ref = self.legs.items[number].ref, .point = corner.point } };
        const route = searcher.find(view.mesh, view.filter, self.spot, &goal, .{ .visits = 64, .patience = 48, .tiles = 1 }) catch return false;
        // Not over dearer ground: the way goes round that for a reason.
        const metre = view.filter.cost(view.mesh.areaOf(self.spot.ref));
        if (route.outcome != .found or route.cost > straight * metre * 1.02 + 0.02) return false;
        self.legs.replaceRange(shared, 0, number + 1, route.legs) catch return false;
        self.at = 0;
        return true;
    }

    /// The two ends of a stretch as the ground has them, not as its way cuts them.
    fn measure(self: *const Walker, view: *const View, corners: []const Turn, stretch: *const doorways.Stretch) ?[2]doorways.Mouth {
        var inward: [4][3]f32 = undefined;
        var backward: [4][3]f32 = undefined;
        for (&inward, &backward, 0..) |*in, *back, index| {
            const further = self.radius * 0.5 * @as(f32, @floatFromInt(index));
            in.* = self.onTheWay(corners, stretch.begins + further);
            back.* = self.onTheWay(corners, stretch.ends - further);
        }
        // Room for one, or for three, and what the cells of the ground round it to.
        const most = self.radius * @as(f32, if (stretch.tight) 6 else 2) + 2 * view.mesh.settings.cell;
        const looker: doorways.Looker = .{ .view = view, .radius = self.radius, .height = self.height };
        const first = doorways.mouthAt(looker, &inward, stretch.enters, most) orelse return null;
        const last = doorways.mouthAt(looker, &backward, -stretch.leaves, most) orelse return null;
        return .{ first, last };
    }

    /// The side of a doorway to wait on: the one it comes from, unless there is
    /// no ground there.
    fn waitingSide(self: *const Walker, view: *const View, mouth: *const doorways.Mouth) f32 {
        const reach = self.radius + 0.5;
        const from = view.mesh.nearestOf(mouth.place, .{ reach, self.height, reach }, view.filter.areas()) orelse return 1;
        const own: f32 = if (mouth.beside(self.place) >= 0) 1 else -1;
        for ([_]f32{ own, -own }) |side| {
            const place = manners.waitingPlace(mouth, doorways.holdingDistance(self), self.radius, side);
            if (search.sight(view.mesh, view.filter, from, place) >= 1) return side;
        }
        return own;
    }

    /// The speed it wants. `line` is its place in line a tick ago.
    fn pace(self: *Walker, view: *const View, corners: []const Turn, ends_here: bool, line: *const sharing.Line) void {
        // A corner it all but stands on says nothing about the way to go.
        var turn = corners[0];
        for (corners) |corner| {
            turn = corner;
            if (!corner.link.isNone() or search.flatDistance(self.place, corner.point) > 0.01) break;
        }
        self.corner = turn.point;
        const to: Pair = .{ turn.point[0] - self.place[0], turn.point[2] - self.place[2] };
        const away = avoid.lengthOf(to);
        self.away = away;
        var fast = self.orders.speed;
        const ahead = self.linkAhead(view, corners);
        const room = if (ahead) |*link| sharing.roomBefore(self, line, view, link) else null;
        if (room) |metres| {
            // Others go first. From before a narrow stretch, and out of it, the
            // doorway sends it.
            if (!self.line.outside) {
                const way = ahead.?.way;
                if (way < metres) {
                    self.aim = sharing.stepBack(self, metres - way);
                    return;
                }
                fast = @min(fast, self.braking(way - metres));
            }
        } else if (!turn.link.isNone()) {
            const kind = if (view.mesh.linkOf(turn.link)) |link| link.kindOf(turn.backwards) else .custom;
            if (sharing.isAboutTo(self)) self.boards = kind;
            if (fast > 0 and away <= 0.12 + fast * view.dt * 1.5) self.takes = turn;
            if (!kind.isRun()) fast = @min(fast, self.braking(away));
        }
        if (ends_here and !self.orders.passes) {
            // It comes to rest a little nearer than it was told, or it never would be there.
            const stop = self.stopsAt();
            var early = stop - @min(stop * 0.3, 0.15);
            if (corners.len > 1) {
                // And past the last corner, for before it a wall may be in between;
                // but never nearer to whoever it follows than the two bodies let it.
                const last = search.flatDistance(corners[corners.len - 2].point, corners[corners.len - 1].point);
                early = @min(early, @max(last - 0.2, self.orders.touch));
            }
            fast = @min(fast, self.braking(self.left - early));
        }
        self.aim = if (away > 1e-4) to * @as(Pair, @splat(fast / away)) else .{ 0, 0 };
    }

    /// The first link on the part of its way that is pulled straight.
    fn linkAhead(self: *Walker, view: *const View, corners: []const Turn) ?sharing.Ahead {
        var way: f32 = 0;
        var before = self.place;
        for (corners, 1..) |*corner, next| {
            way += search.flatDistance(before, corner.point);
            if (corner.link.isNone()) {
                before = corner.point;
                continue;
            }
            self.onward = if (next < corners.len) corners[next].point else self.end;
            const link = view.mesh.linkOf(corner.link) orelse return null;
            return .{ .link = link, .backwards = corner.backwards, .way = way, .before = before };
        }
        return null;
    }

    /// The most speed from which it can still stop within `room` metres.
    fn braking(self: *const Walker, room: f32) f32 {
        return @sqrt(2 * self.orders.acceleration * @max(room, 0));
    }

    /// Whether it is as near to its goal as it was told to come, on this side
    /// of any wall.
    fn isThere(self: *Walker, view: *const View, goal: *const Goal) bool {
        const stop = @max(self.orders.stop, self.orders.touch, 0.05);
        const found = self.outcome == .found and search.distance(self.leads_to, goal.place) < 0.05;
        const from_end = search.flatDistance(self.place, self.end);
        if (found and from_end <= stop and @abs(self.end[1] - self.place[1]) <= self.height) {
            // Between two places nearer than its radius no wall has room.
            if (from_end <= self.radius or self.goesStraightOn(view, from_end)) return true;
        }
        const away = search.flatDistance(self.place, goal.place);
        if (away > stop or @abs(goal.place[1] - self.place[1]) > self.height + 0.5) return false;
        if (search.sight(view.mesh, view.filter, self.spot, goal.place) > 0.95) return true;
        // Close by it is enough to see it: at a wall there is no ground, and
        // round a corner the body of whoever it follows is in its way.
        const close = away <= @max(self.radius + 0.5, self.orders.touch);
        // From farther off only who came to rest looks, now and then.
        if (!close and (self.state != .arrived or view.now +% self.entity & 7 != 0)) return false;
        if (view.sight) |sight| {
            const look: search.Look = .{ .sight = sight, .place = goal.place, .own = goal.target, .eyes = self.height * 0.9 };
            self.hidden = !look.sees(self.place);
        }
        return close and !self.hidden;
    }

    /// Whether its way leads straight to its end, which is `away` metres off:
    /// `pace` lets it come to rest where it does.
    fn goesStraightOn(self: *const Walker, view: *const View, away: f32) bool {
        var buffer: [6]Turn = undefined;
        var length: f32 = 0;
        var from = self.place;
        for (self.cornersAhead(view, &buffer)) |*corner| {
            if (!corner.link.isNone()) return false;
            length += search.flatDistance(from, corner.point);
            from = corner.point;
        }
        return search.flatDistance(from, self.end) < 1e-3 and length < away + 0.01;
    }

    // ─── Among others ────────────────────────────────────────────────────────

    /// The farthest off somebody can be and still matter to its next step.
    pub fn range(self: *const Walker) f32 {
        return @min(self.radius * 2 + 1 + self.orders.speed * horizon, 12);
    }

    /// Turn what it wants into the step it takes: past walls and the others.
    pub fn steer(self: *Walker, view: *const View, others: *const Others, walkers: []const Walker) void {
        var planes: [avoid.max_planes]avoid.Plane = undefined;
        var walls = self.wallPlanes(view, &planes);
        if (self.lanePlane()) |plane| {
            walls = @min(walls, most_walls - 1);
            planes[walls] = plane;
            walls += 1;
        }
        const speed = self.going();
        var count = walls;
        var taken = false;
        self.crowded = false;
        self.behind = others_mod.no_walker;

        var aim = self.aimAtDoorway();
        if (self.orders.avoid) {
            var buffer: [avoid.max_neighbours]others_mod.Near = undefined;
            const around = others.near(self.place, self.height, self.range(), self.entity, &buffer);
            if (self.boards != null) for (around) |*near| {
                if (near.mark.walker == others_mod.no_walker) continue;
                const room = sharing.roomToBoard(self, &walkers[near.mark.walker]) orelse continue;
                self.lines_up = true;
                self.behind = near.mark.walker;
                aim = if (self.away < room) sharing.stepBack(self, room - self.away) else avoid.capped(aim, self.braking(self.away - room));
                break;
            };
            aim = manners.bend(self, view, aim, around, walkers, &self.behind);
            if (manners.asideFor(self, aim, around, walkers)) |step| aim = step;
            for (around) |*near| {
                const mark = near.mark;
                if (mark.entity == (if (self.goal) |goal| goal.target else sparse_set.null_entity) and mark.walker == others_mod.no_walker) {
                    // It walks straight up to whoever it follows, and gives way
                    // to them only once the two bodies all but meet.
                    if (self.orders.stop > self.radius + mark.radius and near.distance > square(self.orders.touch)) continue;
                }
                const other = if (mark.walker == others_mod.no_walker) null else &walkers[mark.walker];
                if (other) |them| self.crowded = self.crowded or self.isKeptOffBy(view, them, near.distance);
                taken = taken or self.isTakenBy(view, mark, other, near.distance);
                const room = self.radius + mark.radius + self.elbowRoom();
                planes[count] = avoid.planeFor(
                    .{ mark.place[0] - self.place[0], mark.place[2] - self.place[2] },
                    speed,
                    speed - mark.velocity,
                    room,
                    manners.horizonFor(self, mark.velocity, horizon),
                    parting,
                    if (other) |them| self.shareWith(them, near.distance < room * room) else .all,
                );
                count += 1;
            }
        }
        // A tick changes its speed only so much.
        const wish = speed + avoid.capped(aim - speed, self.orders.acceleration * view.dt);
        // `setsOut` looks once in a second of them: it begins again, and never ends.
        self.alone = if (self.crowded or taken or self.alone >= 60 * 1000 - 1) 0 else self.alone + 1;
        // It settles where the crowd ends, or where it can't get on for a
        // while. Still walking up to them it has not come to the end of them.
        if (self.crowded and !self.isAtRest()) {
            if (avoid.lengthOf(self.velocity) > self.orders.speed * 0.25) self.crowded = false;
            if (self.slow < 45) self.crowded = self.crowded and self.fitsNoNearer(walkers);
        }
        if (taken) self.crowded = true;
        self.next = avoid.choose(planes[0..count], walls, wish, self.orders.speed);
        if (self.body == .transform) {
            const step = self.next * @as(Pair, @splat(view.dt)) + self.rest;
            const to = [3]f32{ self.place[0] + step[0], self.place[1], self.place[2] + step[1] };
            self.spot = search.slide(view.mesh, view.filter, self.spot, to);
        }
    }

    /// True when somebody who got there before it stands between it and the
    /// place both come to rest at: it gets no nearer.
    fn isKeptOffBy(self: *const Walker, view: *const View, them: *const Walker, squared: f32) bool {
        if (!them.isAtRest() or squared > square((self.radius + them.radius) * 1.2 + 0.05)) return false;
        const goal = self.goal orelse return false;
        if (!sharePlace(self, them)) return false;
        const place = if (self.fallsShort()) self.end else goal.place;
        const to_goal: Pair = .{ place[0] - self.place[0], place[2] - self.place[2] };
        const to_them: Pair = .{ them.place[0] - self.place[0], them.place[2] - self.place[2] };
        return avoid.dot(to_goal, to_them) > 0.5 * avoid.lengthOf(to_goal) * avoid.lengthOf(to_them) and self.isBeside(view, them.place);
    }

    /// True when a stranger stands on the very place it goes to, right before it.
    fn isTakenBy(self: *const Walker, view: *const View, mark: *const others_mod.Mark, them: ?*const Walker, squared: f32) bool {
        const both = self.radius + mark.radius;
        if (squared > square(both * 1.2 + 0.05) or !self.hasWay() or self.more == .ahead or self.isLeftBehind()) return false;
        const stays = if (them) |other|
            other.isHalted() or (other.isStanding() and !sharePlace(self, other))
        else
            manners.stands(mark.velocity);
        if (!stays) return false;
        const at_end = search.flatDistance(mark.place, self.end) < both - @max(self.orders.stop, 0.05) and @abs(mark.place[1] - self.end[1]) <= self.height;
        return at_end and self.isBeside(view, mark.place);
    }

    /// Whether the ground goes on up to somebody it all but touches: no wall
    /// is between them. They may stand nearer to one than it gets.
    fn isBeside(self: *const Walker, view: *const View, place: [3]f32) bool {
        const nearest = search.slide(view.mesh, view.filter, self.spot, place).point;
        return search.flatDistance(nearest, place) <= self.radius + view.mesh.settings.cell;
    }

    /// True when those who got there before it fill the ground up to where it is.
    fn fitsNoNearer(self: *const Walker, walkers: []const Walker) bool {
        var count: usize = 1;
        for (walkers) |*other| if (other.isAtRest() and other.entity != self.entity and sharePlace(self, other)) {
            count += 1;
        };
        if (count == 1) return false;
        return self.fromGoal() <= self.stopsAt() + self.radius + manners.crowdRadius(count, self.radius);
    }

    /// The room it keeps beside its own; none when it can't get on.
    fn elbowRoom(self: *const Walker) f32 {
        return elbow_room * (1 - @min(@as(f32, @floatFromInt(self.slow)) / 20, 1));
    }

    /// How it would walk if nobody else were there, as far as the doorway ahead
    /// or behind lets it.
    fn aimAtDoorway(self: *const Walker) Pair {
        const turnstile = &self.turnstile;
        const mouth = &turnstile.mouth;
        const right = manners.rightOf(mouth.into);
        const beside = mouth.beside(self.place);
        if (turnstile.leaves) {
            // Straight out, in the middle of its lane: the left one of who comes in.
            const lane = if (turnstile.lane) -@max(mouth.half * 0.5, self.radius) else 0;
            const aside = @min(@max((lane - beside) * 3, -1.5), 1.5);
            return avoid.capped(mouth.into * @as(Pair, @splat(-self.orders.speed)) + right * @as(Pair, @splat(aside)), self.orders.speed);
        }
        if (turnstile.held) return self.heldBack(mouth, right, beside);
        var aim = self.aim;
        const stretch = if (self.stretch) |*found| found else return aim;
        if (turnstile.queues) aim = avoid.capped(aim, self.braking(stretch.begins - doorways.holdingDistance(self)));
        const missing = self.laneFrom(mouth) - beside;
        if (turnstile.lane and missing > 0) aim += right * @as(Pair, @splat(@min(missing * 4, 2)));
        return avoid.capped(aim, self.orders.speed);
    }

    /// How it walks while others come through the doorway ahead: to its place
    /// beside the way in, and out of the way of those who come out.
    fn heldBack(self: *const Walker, mouth: *const doorways.Mouth, right: Pair, beside: f32) Pair {
        const before = mouth.before(self.place);
        // Out of the doorway first, the way it came.
        if (before < self.radius) return mouth.into * @as(Pair, @splat(-self.orders.speed));
        const to: Pair = .{ self.corner[0] - self.place[0], self.corner[2] - self.place[2] };
        const away = avoid.lengthOf(to);
        var aim: Pair = if (away > 0.1) to * @as(Pair, @splat(@min(self.orders.speed, self.braking(away - 0.1)) / away)) else .{ 0, 0 };
        const missing = manners.laneOf(self.radius) - beside * self.turnstile.side;
        if (missing > 0 and before < manners.lane_length) {
            aim = right * @as(Pair, @splat(self.turnstile.side * @min(missing * 4, 2)));
        }
        return avoid.capped(aim, self.orders.speed);
    }

    /// Where the lane of a gate begins, in metres to the right of its middle.
    fn laneFrom(self: *const Walker, mouth: *const doorways.Mouth) f32 {
        return @min(self.radius, mouth.half * 0.9);
    }

    /// Keeps who waits off the way of those who come out, and who goes through a
    /// gate with two lanes in its own.
    fn lanePlane(self: *const Walker) ?avoid.Plane {
        const turnstile = &self.turnstile;
        if (!turnstile.held and !(turnstile.lane and !turnstile.leaves)) return null;
        const mouth = &turnstile.mouth;
        const before = mouth.before(self.place);
        if (before > manners.lane_length or (turnstile.held and before < self.radius)) return null;
        const side = if (turnstile.held) turnstile.side else 1;
        const outward = manners.rightOf(mouth.into) * @as(Pair, @splat(side));
        const room = mouth.beside(self.place) * side - (if (turnstile.held) manners.laneOf(self.radius) else self.laneFrom(mouth));
        return .{ .point = outward * @as(Pair, @splat(-@max(room, 0) / wall_horizon)), .normal = outward };
    }

    /// Its part in keeping clear of another, who may be nearer than it wants anybody.
    pub fn shareWith(self: *const Walker, other: *const Walker, touches: bool) avoid.Share {
        // Whoever can't move, or only along its link, leaves all of it to the others.
        if (other.orders.speed == 0 or other.state == .crossing) return .all;
        const mine = &self.turnstile;
        const theirs = &other.turnstile;
        // At a doorway the one who gives way may have the wall at its back. Once
        // two touch there whoever goes first makes room as well.
        const squeezed = touches and mine.state != .none and theirs.state != .none;
        // Whoever does not give way does not wait for room either. Who waits for
        // its turn lets the others by, however much it matters.
        if (self.orders.priority != other.orders.priority and manners.hasTurnBefore(self, other) == null) {
            if (self.orders.priority < other.orders.priority) return .all;
            return if (squeezed) .{ .push = 0.5, .room = 1 } else .none;
        }
        if (self.isStanding() != other.isStanding()) {
            // Who stands keeps its place from who wants the same one, and
            // makes room for who can't get by. The way up to it is free.
            const passer = if (self.isStanding()) other else self;
            // Who waits for a doorway or a link stands about as well.
            const waits = passer.turnstile.state == .waits or passer.line.waits();
            const stander: f32 = if (sharePlace(self, other)) 0 else if (waits) 0.5 else if (passer.slow > 10) 1 else 0.3;
            return if (self.isStanding()) .{ .push = stander, .room = 0 } else .{ .push = 1 - stander, .room = 1 };
        }
        // Through a doorway goes before everybody round it, who waits before a
        // link lets everybody by, and of two who want the same way the nearer
        // goes first.
        const first = if ((mine.state == .goes) != (theirs.state == .goes))
            mine.state == .goes
        else if (self.line.waits() != other.line.waits())
            other.line.waits()
        else if (manners.sameWay(self, other)) manners.isBefore(self, other) else return .even;
        if (!first) return .yielding(0.9);
        var share: avoid.Share = .yielding(0.1);
        if (squeezed) share.push = 0.5;
        return share;
    }

    /// Half planes that keep its next step off the edges of the ground.
    fn wallPlanes(self: *const Walker, view: *const View, planes: *[avoid.max_planes]avoid.Plane) usize {
        if (self.spot.ref.isNone()) return 0;
        var buffer: [24]Mesh.Border = undefined;
        const reach = self.orders.speed * wall_horizon + 0.1;
        // Its place on the ground: a body may be a little off it.
        const point = self.spot.point;
        const found = view.mesh.borders(self.spot.ref, point, reach, view.filter.areas(), &buffer);
        var count: usize = 0;
        const back: Pair = .{ point[0] - self.place[0], point[2] - self.place[2] };
        const off = avoid.lengthOf(back);
        if (off > 1e-3) {
            const inward = back * @as(Pair, @splat(1 / off));
            planes[count] = .{ .point = inward * @as(Pair, @splat(@min(off / wall_horizon, 0.5))), .normal = inward };
            count += 1;
        }
        for (found) |*border| {
            if (count == most_walls) break;
            const along: Pair = .{ border.to[0] - border.from[0], border.to[1] - border.from[1] };
            const length = avoid.lengthOf(along);
            if (length < 1e-4) continue;
            const from: Pair = .{ point[0] - border.from[0], point[2] - border.from[1] };
            const beside = avoid.dot(from, along) / length;
            // Only while it is beside the wall: past its end the way is free.
            if (beside < 0 or beside > length) continue;
            const inward: Pair = .{ -along[1] / length, along[0] / length };
            const room = avoid.dot(from, inward);
            // What it is behind of is no wall to it: it came round a corner of it.
            if (room < -1e-3) continue;
            planes[count] = .{ .point = inward * @as(Pair, @splat(-@max(room, 0) / wall_horizon)), .normal = inward };
            count += 1;
        }
        return count;
    }

    /// The place so many metres on along its way, as far as its corners tell.
    fn onTheWay(self: *const Walker, corners: []const Turn, metres: f32) [3]f32 {
        var from = self.spot.point;
        var rest = @max(metres, 0);
        for (corners) |corner| {
            const length = search.flatDistance(from, corner.point);
            if (rest < length) {
                const share = rest / length;
                return .{
                    from[0] + (corner.point[0] - from[0]) * share,
                    from[1] + (corner.point[1] - from[1]) * share,
                    from[2] + (corner.point[2] - from[2]) * share,
                };
            }
            rest -= length;
            from = corner.point;
            if (!corner.link.isNone()) break;
        }
        return from;
    }

    /// Which way its way goes over a body's width, so many metres on.
    fn wayFrom(self: *const Walker, corners: []const Turn, metres: f32) Pair {
        const from = self.onTheWay(corners, metres);
        const to = self.onTheWay(corners, metres + self.radius * 2);
        const along: Pair = .{ to[0] - from[0], to[2] - from[2] };
        const length = avoid.lengthOf(along);
        return if (length > 1e-3) along * @as(Pair, @splat(1 / length)) else .{ 0, 0 };
    }

    /// The doorway ahead, and which way it goes in and comes out: as it goes
    /// inside, for right before one it may turn round, or, when that is too
    /// short to tell, round its middle.
    fn doorwayAhead(self: *const Walker, view: *const View, corners: []const Turn) ?doorways.Stretch {
        var stretch = self.narrowAhead(view, corners) orelse return null;
        const body = self.radius * 2;
        const short = stretch.ends - stretch.begins < body;
        const middle_from = (stretch.begins + stretch.ends) * 0.5 - self.radius;
        stretch.enters = self.wayFrom(corners, if (short) middle_from else stretch.begins);
        stretch.leaves = if (short) stretch.enters else self.wayFrom(corners, stretch.ends - body);
        return stretch;
    }

    /// The next stretch of its way that is too narrow for two, or, when there
    /// is none, for four.
    fn narrowAhead(self: *const Walker, view: *const View, corners: []const Turn) ?doorways.Stretch {
        const mesh = view.mesh;
        const legs = self.legs.items;
        const pace_length = mesh.settings.cell;
        var from = self.spot.point;
        var walked: f32 = 0;
        var leg: usize = self.at;
        // One for the narrow places, one for those with room for two or three.
        var narrow: ?doorways.Stretch = null;
        var tight: ?doorways.Stretch = null;
        // The tight one has ended.
        var past = false;
        look: for (corners) |corner| {
            const length = search.flatDistance(from, corner.point);
            var along = pace_length * 0.5;
            while (along < length) : (along += pace_length) {
                const at = walked + along;
                if (at > (if (narrow == null) look_ahead else longest_stretch)) break :look;
                const share = along / length;
                const point = [3]f32{
                    from[0] + (corner.point[0] - from[0]) * share,
                    from[1] + (corner.point[1] - from[1]) * share,
                    from[2] + (corner.point[2] - from[2]) * share,
                };
                for (leg..@min(leg + 4, legs.len)) |number| if (mesh.contains(legs[number].ref, point)) {
                    leg = number;
                    break;
                };
                // A wider spot between two doors too short to wait in is part of them.
                const room = mesh.roomAt(legs[leg].ref, point);
                if (room == .narrow) {
                    if (narrow == null) narrow = .{ .first = point, .last = point, .begins = at, .ends = at, .tight = false };
                    narrow.?.last = point;
                    narrow.?.ends = at;
                } else if (narrow) |*stretch| {
                    if (at - stretch.ends > self.radius * 2) break :look;
                }
                if (past or narrow != null) continue;
                if (room != .wide) {
                    if (tight == null) tight = .{ .first = point, .last = point, .begins = at, .ends = at, .tight = true };
                    tight.?.last = point;
                    tight.?.ends = at;
                } else if (tight) |*stretch| past = at - stretch.ends > self.radius * 2;
            }
            walked += length;
            from = corner.point;
            if (!corner.link.isNone()) break;
        }
        if (narrow) |stretch| return stretch;
        const stretch = tight orelse return null;
        // One that goes on past what it looked at may be any length.
        return if (past and stretch.ends - stretch.begins <= longest_gate) stretch else null;
    }
};

fn square(value: f32) f32 {
    return value * value;
}

/// Two who come to rest at one place: where both were sent, or where the ways of
/// both end before it.
pub fn sharePlace(one: *const Walker, other: *const Walker) bool {
    const mine = one.goal orelse return false;
    const theirs = other.goal orelse return false;
    const short = one.fallsShort();
    if (short != other.fallsShort()) return false;
    if (short) return search.distance(one.end, other.end) < @max(0.5, one.radius + other.radius);
    if (mine.target != sparse_set.null_entity and mine.target == theirs.target) return true;
    return search.distance(mine.place, theirs.place) < 0.5;
}

fn middle(left: [3]f32, right: [3]f32) [3]f32 {
    return .{ (left[0] + right[0]) * 0.5, (left[1] + right[1]) * 0.5, (left[2] + right[2]) * 0.5 };
}
