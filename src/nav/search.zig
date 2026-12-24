//! Ways over a navigation mesh: the cheapest one between two places, pulled
//! straight, and the small questions a walker asks at every step
//! (docs/NAVIGATION.md → "Paths").
//!
//! A* over the polygons (Hart, Nilsson, Raphael 1968), each entered where the
//! straight line to the goal crosses its edge; then the funnel (Lee and
//! Preparata 1984) for the corners a taut string through them would touch.
//!
//! A search that comes to a tile that is not built says which one it needs and
//! answers with the best it has: the way so far.
const std = @import("std");
const settings_mod = @import("settings.zig");
const mesh_mod = @import("mesh.zig");
const link_mod = @import("link.zig");
const target_mod = @import("target.zig");

const Allocator = std.mem.Allocator;
const Mesh = mesh_mod.Mesh;
pub const Ref = mesh_mod.Ref;
pub const Spot = mesh_mod.Spot;
pub const Target = target_mod.Target;
pub const Sight = target_mod.Sight;
pub const Look = target_mod.Look;
pub const Abilities = link_mod.Abilities;

/// Kinds of ground a level can have, the closed one (0) and plain ground (1) among them.
pub const max_areas = 64;

/// What a walker pays for each kind of ground, and what it can do beside walking.
pub const Filter = struct {
    /// The price of a metre. Zero or less is ground never set foot on.
    costs: [max_areas]f32 = @splat(1),
    abilities: Abilities = .none,

    pub fn cost(self: *const Filter, area: u8) f32 {
        return self.costs[@min(area, max_areas - 1)];
    }

    pub fn walks(self: *const Filter, area: u8) bool {
        return area != 0 and self.cost(area) > 0;
    }

    /// The kinds of ground it sets foot on, a bit each.
    pub fn areas(self: *const Filter) u64 {
        var bits: u64 = 0;
        for (self.costs[1..], 1..) |price, area| {
            if (price > 0) bits |= @as(u64, 1) << @intCast(area);
        }
        return bits;
    }

    /// The least a metre can cost, so that the guess of what is left is never too high.
    fn cheapest(self: *const Filter) f32 {
        var least = std.math.inf(f32);
        for (self.costs[1..]) |price| {
            if (price > 0) least = @min(least, price);
        }
        return if (std.math.isInf(least)) 1 else least;
    }
};

/// One polygon of a way, with how it is entered.
pub const Leg = struct {
    ref: Ref,
    /// The ends of the edge it is entered over, seen by the walker; for a link
    /// both are where the link lands.
    left: [3]f32,
    right: [3]f32,
    /// The link taken to get here, or `none`.
    link: Ref = .none,
    backwards: bool = false,
};

pub const Outcome = enum {
    /// The way goes all the way.
    found,
    /// It ends at the reachable place nearest to the goal.
    partial,
    /// The start is on no ground this walker may use.
    nowhere,
};

pub const Route = struct {
    outcome: Outcome,
    /// The polygons from the start's to the end's. Good until the next search.
    legs: []const Leg = &.{},
    end: [3]f32 = .{ 0, 0, 0 },
    /// What it costs: metres times the price of the ground.
    cost: f32 = 0,
    /// Tiles that would have to be built to know better: a way all the way may
    /// lead over them, or beside one that was found a cheaper one.
    wanted: []const [2]i32 = &.{},
    /// Polygons looked at.
    visited: u32 = 0,
    more: More = .none,

    /// Where it begins, of all the places it might have, or null when it does not.
    pub fn start(self: *const Route) ?Spot {
        return if (self.legs.len == 0) null else .{ .ref = self.legs[0].ref, .point = self.legs[0].left };
    }
};

/// What there may be beyond the end of a way that does not get to the goal.
pub const More = enum {
    /// Nothing: all that can be reached was looked at, or tiles are missing.
    none,
    /// It ends as far ahead as it was to go. The rest is looked for on the way.
    ahead,
    /// The search gave up before it had looked at everything.
    unknown,
};

/// A polygon somebody gets to: where it is entered, and after how many metres.
pub const Reached = struct { ref: Ref, point: [3]f32, metres: f32 };

pub const Limits = struct {
    /// Polygons looked at before the search settles for the best so far.
    visits: u32 = 8192,
    /// Polygons looked at without getting nearer to the goal, before the search
    /// gives up; and the same once tiles are missing, where each of them means
    /// another search.
    patience: u32 = 2048,
    detour: u32 = 512,
    /// Tiles asked for in one search. With 0 it keeps to the ground that is built.
    tiles: u32 = 12,
    /// Tiles looked at in all. Only a search that `keeps` its place counts them.
    ground: u32 = std.math.maxInt(u32),
    /// The way may end this many metres from its start...
    ahead: f32 = std.math.inf(f32),
    /// ...at a place that is nearer to the goal than this.
    below: f32 = 0,
};

pub fn distance(from: [3]f32, to: [3]f32) f32 {
    const x = to[0] - from[0];
    const y = to[1] - from[1];
    const z = to[2] - from[2];
    return @sqrt(x * x + y * y + z * z);
}

pub fn flatDistance(from: [3]f32, to: [3]f32) f32 {
    const x = to[0] - from[0];
    const z = to[2] - from[2];
    return @sqrt(x * x + z * z);
}

const no_node: u32 = std.math.maxInt(u32);

/// A key for a tile that is not built, among the refs of polygons: no ref has a
/// salt of 0, which are the bits left clear here.
fn unbuiltKey(tile: [2]i32) u64 {
    const x: u64 = @as(u32, @bitCast(tile[0])) & 0x3_ffff;
    const z: u64 = @as(u32, @bitCast(tile[1])) & 0x3_ffff;
    return x << 18 | z;
}

const Node = struct {
    leg: Leg,
    parent: u32,
    /// Where the polygon is entered.
    point: [3]f32,
    cost: f32,
    /// `cost` and the guess of what is left.
    total: f32,
    /// The same as if all that is left cost what the ground here does: which of
    /// two ways into one polygon is the better one. What the cheapest ground of
    /// a level costs says nothing about that.
    worth: f32,
    /// Its place in the heap, or `no_node` when it is not in it.
    at: u32,
    area: u8,
    /// Set for a tile that is not built: there is no polygon behind this node.
    unbuilt: ?[2]i32 = null,
};

/// How far a search has got.
const Trial = struct {
    start: [3]f32 = .{ 0, 0, 0 },
    /// The node nearest to the goal, and how near that is.
    best: u32 = 0,
    nearest: f32 = std.math.inf(f32),
    /// The cheapest way there that it knows of: its last node, the end it leads
    /// to, what it costs, and that with what the end counts for on top.
    last: u32 = no_node,
    end: u8 = 0,
    cost: f32 = 0,
    least: f32 = std.math.inf(f32),
    visited: u32 = 0,
    /// `visited` when it last got nearer.
    last_gain: u32 = 0,
    /// Ground was left out because it had looked at enough of it.
    short: bool = false,

    /// What it says at a limit. There may be a cheaper way than one it knows,
    /// but that one leads there.
    fn givenUp(self: *const Trial) Ended {
        return if (self.last != no_node) .found else .tired;
    }
};

/// Why a search stopped.
pub const Ended = enum {
    /// It has only had its share for now, and goes on.
    going,
    found,
    /// Far enough ahead.
    ahead,
    /// It waits for tiles.
    missing,
    /// It has reached a limit.
    tired,
    /// There is nothing left to look at.
    all,
};

/// The memory of a search, kept from one to the next. One a thread.
pub const Searcher = struct {
    allocator: Allocator,
    nodes: std.ArrayList(Node) = .empty,
    heap: std.ArrayList(u32) = .empty,
    /// Node by polygon: an open table, an entry in use when its stamp is this search's.
    table: []Entry = &.{},
    stamp: u32 = 0,
    legs: std.ArrayList(Leg) = .empty,
    wanted: std.ArrayList([2]i32) = .empty,
    trial: Trial = .{},
    /// For a search that is broken off and goes on where it was (`far.zig`):
    /// whether it is one, where it came to tiles that are not built, and the
    /// slots of those it looked at.
    keeps: bool = false,
    edges: std.AutoArrayHashMapUnmanaged(Edge, void) = .empty,
    looked: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    /// The polygons beside the tile it enters.
    beside: std.ArrayList(u32) = .empty,

    const Entry = struct { key: u64 = 0, stamp: u32 = 0, node: u32 = 0 };
    /// A polygon a way leads from into a tile that is not built.
    const Edge = struct { node: u32, tile: [2]i32 };

    pub fn init(allocator: Allocator) Searcher {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Searcher) void {
        self.nodes.deinit(self.allocator);
        self.heap.deinit(self.allocator);
        self.allocator.free(self.table);
        self.legs.deinit(self.allocator);
        self.wanted.deinit(self.allocator);
        self.edges.deinit(self.allocator);
        self.looked.deinit(self.allocator);
        self.beside.deinit(self.allocator);
        self.* = undefined;
    }

    fn reset(self: *Searcher) Allocator.Error!void {
        self.nodes.clearRetainingCapacity();
        self.heap.clearRetainingCapacity();
        self.legs.clearRetainingCapacity();
        self.wanted.clearRetainingCapacity();
        self.edges.clearRetainingCapacity();
        self.looked.clearRetainingCapacity();
        self.trial = .{};
        if (self.table.len == 0) {
            self.table = try self.allocator.alloc(Entry, 1024);
            @memset(self.table, .{});
        }
        self.stamp +%= 1;
        if (self.stamp == 0) {
            @memset(self.table, .{});
            self.stamp = 1;
        }
    }

    fn slotFor(table: []const Entry, stamp: u32, key: u64) usize {
        const mask = table.len - 1;
        var at: usize = @intCast((key *% 0x9e37_79b9_7f4a_7c15) >> 40);
        at &= mask;
        while (table[at].stamp == stamp and table[at].key != key) at = (at + 1) & mask;
        return at;
    }

    fn nodeOf(self: *const Searcher, key: u64) ?u32 {
        const at = slotFor(self.table, self.stamp, key);
        return if (self.table[at].stamp == self.stamp) self.table[at].node else null;
    }

    fn remember(self: *Searcher, key: u64, node: u32) Allocator.Error!void {
        if (self.nodes.items.len * 2 >= self.table.len) {
            const bigger = try self.allocator.alloc(Entry, self.table.len * 2);
            @memset(bigger, .{});
            for (self.table) |entry| {
                if (entry.stamp == self.stamp) bigger[slotFor(bigger, self.stamp, entry.key)] = entry;
            }
            self.allocator.free(self.table);
            self.table = bigger;
        }
        self.table[slotFor(self.table, self.stamp, key)] = .{ .key = key, .stamp = self.stamp, .node = node };
    }

    /// True when a node goes before another: the lower total, then the one nearer
    /// the goal, then the older, so that a search is the same on every machine.
    fn sooner(self: *const Searcher, left: u32, right: u32) bool {
        const one = &self.nodes.items[left];
        const other = &self.nodes.items[right];
        if (one.total != other.total) return one.total < other.total;
        if (one.cost != other.cost) return one.cost > other.cost;
        return left < right;
    }

    fn set(self: *Searcher, at: usize, node: u32) void {
        self.heap.items[at] = node;
        self.nodes.items[node].at = @intCast(at);
    }

    fn rise(self: *Searcher, from: usize) void {
        var at = from;
        const node = self.heap.items[at];
        while (at > 0) {
            const parent = (at - 1) / 2;
            if (!self.sooner(node, self.heap.items[parent])) break;
            self.set(at, self.heap.items[parent]);
            at = parent;
        }
        self.set(at, node);
    }

    fn sink(self: *Searcher, from: usize) void {
        var at = from;
        const node = self.heap.items[at];
        while (true) {
            var child = at * 2 + 1;
            if (child >= self.heap.items.len) break;
            if (child + 1 < self.heap.items.len and self.sooner(self.heap.items[child + 1], self.heap.items[child])) child += 1;
            if (!self.sooner(self.heap.items[child], node)) break;
            self.set(at, self.heap.items[child]);
            at = child;
        }
        self.set(at, node);
    }

    fn push(self: *Searcher, node: u32) Allocator.Error!void {
        try self.heap.append(self.allocator, node);
        self.rise(self.heap.items.len - 1);
    }

    fn pop(self: *Searcher) ?u32 {
        if (self.heap.items.len == 0) return null;
        const first = self.heap.items[0];
        self.nodes.items[first].at = no_node;
        const last = self.heap.pop().?;
        if (self.heap.items.len == 0) return first;
        self.heap.items[0] = last;
        self.sink(0);
        return first;
    }

    /// The cheapest way from a place on the mesh to where it is to lead.
    pub fn find(self: *Searcher, mesh: *const Mesh, filter: *const Filter, start: Spot, target: *const Target, limits: Limits) Allocator.Error!Route {
        return self.findFrom(mesh, filter, &.{ .spot = start }, target, limits);
    }

    /// The same from whichever end of a place it takes least from.
    pub fn findFrom(self: *Searcher, mesh: *const Mesh, filter: *const Filter, starts: *const Target, target: *const Target, limits: Limits) Allocator.Error!Route {
        var begun = try self.begin(mesh, filter, starts.spot, target);
        for (starts.others[0..starts.count]) |*other| begun = try self.beginAt(mesh, filter, other, target) or begun;
        if (!begun) return .{ .outcome = .nowhere, .end = starts.spot.point };
        const ended = try self.go(mesh, filter, target, &limits, std.math.maxInt(u32));
        return self.answer(mesh, target, ended);
    }

    /// Begin a search. False when the start is on no ground this walker may use.
    pub fn begin(self: *Searcher, mesh: *const Mesh, filter: *const Filter, start: Spot, target: *const Target) Allocator.Error!bool {
        try self.reset();
        self.trial.start = start.point;
        return self.beginAt(mesh, filter, &.{ .spot = start, .more = 0 }, target);
    }

    /// Let the way begin here as well.
    fn beginAt(self: *Searcher, mesh: *const Mesh, filter: *const Filter, start: *const Target.End, target: *const Target) Allocator.Error!bool {
        const spot = start.spot;
        const area = mesh.areaOf(spot.ref);
        if (!filter.walks(area)) return false;
        const metre = filter.cost(area);
        const cost = start.more * metre;
        const end = target.endIn(spot.ref);
        const rest = if (end) |number| target.to(number, spot.point) else target.from(spot.point);
        const worth = cost + rest * metre;
        const taken = try self.offer(@bitCast(spot.ref), .{
            .leg = .{ .ref = spot.ref, .left = spot.point, .right = spot.point },
            .parent = no_node,
            .point = spot.point,
            .cost = cost,
            .total = if (end != null and target.count == 0) worth else cost + target.from(spot.point) * filter.cheapest(),
            .worth = worth,
            .at = no_node,
            .area = area,
        });
        if (end) |number| if (taken) |begun| self.note(target, begun, number, metre);
        return true;
    }

    /// Note that a node is in the polygon of an end.
    fn note(self: *Searcher, target: *const Target, index: u32, number: u8, metre: f32) void {
        const node = &self.nodes.items[index];
        if (node.worth >= self.trial.least) return;
        self.trial.last = index;
        self.trial.end = number;
        self.trial.cost = node.cost + distance(node.point, target.endAt(number).spot.point) * metre;
        self.trial.least = node.worth;
    }

    /// Look on until there is an answer, or `until` polygons were looked at in all.
    pub fn go(self: *Searcher, mesh: *const Mesh, filter: *const Filter, target: *const Target, limits: *const Limits, until: u32) Allocator.Error!Ended {
        const price = filter.cheapest();
        const trial = &self.trial;
        while (trial.visited < until) {
            const index = self.pop() orelse {
                if (trial.last != no_node) return .found;
                break;
            };
            const node = self.nodes.items[index];
            // Nothing that is left leads there for less.
            if (trial.last != no_node and node.total >= trial.least) return .found;
            if (node.unbuilt) |tile| {
                if (limits.tiles == 0) continue;
                if (self.keeps) {
                    if (mesh.has(tile[0], tile[1])) {
                        try self.enter(mesh, filter, target, price, tile);
                        continue;
                    }
                    if (self.looked.count() + self.wanted.items.len >= limits.ground) {
                        trial.short = true;
                        continue;
                    }
                }
                try self.ask(tile, node.point, target.toward(node.point), mesh, limits.tiles);
                if (self.wanted.items.len >= limits.tiles) break;
                continue;
            }
            trial.visited += 1;
            if (self.keeps) try self.looked.put(self.allocator, node.leg.ref.slot, {});
            const left = target.nearestIn(mesh, node.leg.ref, node.point).away;
            if (left < trial.nearest) {
                if (left < trial.nearest - 0.01) trial.last_gain = trial.visited;
                trial.nearest = left;
                trial.best = index;
            }
            if (left < limits.below and flatDistance(node.point, trial.start) >= limits.ahead) {
                trial.best = index;
                return .ahead;
            }
            // Before it may stop: one that goes on would never get past this one.
            try self.expand(mesh, filter, index, target, price);
            const idle = trial.visited - trial.last_gain;
            // With a tile to wait for the search goes on only a little: the
            // answer is about to change anyway.
            if (self.wanted.items.len > 0 and idle >= @min(limits.patience, 64)) break;
            if (trial.visited >= limits.visits or idle >= limits.patience) return trial.givenUp();
        } else return .going;
        if (self.wanted.items.len == 0) return if (trial.short) .tired else .all;
        return if (trial.visited - trial.last_gain >= limits.detour) trial.givenUp() else .missing;
    }

    /// Go on with a search that waited for tiles, now that they are built. One
    /// that is not is done without.
    pub fn goOn(self: *Searcher, mesh: *const Mesh, filter: *const Filter, target: *const Target) Allocator.Error!void {
        const price = filter.cheapest();
        for (self.wanted.items) |tile| try self.enter(mesh, filter, target, price, tile);
        self.wanted.clearRetainingCapacity();
    }

    /// A tile is there now: look into it from every polygon beside it.
    fn enter(self: *Searcher, mesh: *const Mesh, filter: *const Filter, target: *const Target, price: f32, tile: [2]i32) Allocator.Error!void {
        self.beside.clearRetainingCapacity();
        var at: usize = 0;
        while (at < self.edges.count()) {
            const edge = self.edges.keys()[at];
            if (edge.tile[0] != tile[0] or edge.tile[1] != tile[1]) {
                at += 1;
                continue;
            }
            self.edges.swapRemoveAt(at);
            try self.beside.append(self.allocator, edge.node);
        }
        for (self.beside.items) |node| try self.expand(mesh, filter, node, target, price);
    }

    /// Every polygon within `reach` metres of walking from any end of a place,
    /// the nearest first, and the tiles that would have to be built to know of
    /// more in `wanted`.
    pub fn flood(self: *Searcher, mesh: *const Mesh, filter: *const Filter, starts: *const Target, reach: f32, limits: Limits, out: *std.ArrayList(Reached)) Allocator.Error!void {
        try self.reset();
        for (0..@as(usize, starts.count) + 1) |number| {
            const start = starts.endAt(number).spot;
            if (!filter.walks(mesh.areaOf(start.ref))) continue;
            _ = try self.offer(@bitCast(start.ref), .{
                .leg = .{ .ref = start.ref, .left = start.point, .right = start.point },
                .parent = no_node,
                .point = start.point,
                .cost = 0,
                .total = 0,
                .worth = 0,
                .at = no_node,
                .area = 0,
            });
        }
        while (self.pop()) |index| {
            const node = self.nodes.items[index];
            if (node.unbuilt) |tile| {
                try self.want(tile, limits.tiles);
                continue;
            }
            try out.append(self.allocator, .{ .ref = node.leg.ref, .point = node.point, .metres = node.cost });
            if (out.items.len >= limits.visits) {
                self.trial.short = true;
                return;
            }
            var ways = mesh.ways(node.leg.ref) orelse continue;
            while (ways.next()) |way| {
                var next: Node = .{
                    .leg = .{ .ref = way.to, .left = way.left, .right = way.right },
                    .parent = index,
                    .point = closestOnEdge(node.point, way.left, way.right),
                    .cost = node.cost,
                    .total = 0,
                    .worth = 0,
                    .at = no_node,
                    .area = 0,
                    .unbuilt = if (way.to.isNone()) way.unbuilt else null,
                };
                if (next.unbuilt == null and !filter.walks(mesh.areaOf(way.to))) continue;
                if (way.link.isNone()) {
                    next.cost += distance(node.point, next.point);
                } else {
                    const link = mesh.linkOf(way.link) orelse continue;
                    if (!filter.abilities.takes(link, way.backwards)) continue;
                    const from = link.start(way.backwards);
                    next.cost += distance(node.point, from) + distance(from, way.left);
                }
                if (next.cost > reach) {
                    self.trial.short = true;
                    continue;
                }
                next.total = next.cost;
                next.worth = next.cost;
                _ = try self.offer(if (next.unbuilt) |tile| unbuiltKey(tile) else @bitCast(way.to), next);
            }
        }
    }

    fn expand(self: *Searcher, mesh: *const Mesh, filter: *const Filter, index: u32, target: *const Target, price: f32) Allocator.Error!void {
        const node = self.nodes.items[index];
        const metre = filter.cost(node.area);
        const goal = target.toward(node.point);
        var ways = mesh.ways(node.leg.ref) orelse return;
        while (ways.next()) |way| {
            if (way.to.isNone()) {
                if (!way.link.isNone()) {
                    const link = mesh.linkOf(way.link) orelse continue;
                    if (!filter.abilities.takes(link, way.backwards)) continue;
                }
                const point = crossingPoint(node.point, goal, way.left, way.right);
                const cost = node.cost + distance(node.point, point) * metre;
                const total = cost + target.from(point) * price;
                if (self.keeps) try self.edges.put(self.allocator, .{ .node = index, .tile = way.unbuilt }, {});
                _ = try self.offer(unbuiltKey(way.unbuilt), .{
                    .leg = .{ .ref = .none, .left = way.left, .right = way.right },
                    .parent = index,
                    .point = point,
                    .cost = cost,
                    .total = total,
                    .worth = total,
                    .at = no_node,
                    .area = 0,
                    .unbuilt = way.unbuilt,
                });
                continue;
            }
            if (node.parent != no_node and way.to.eql(self.nodes.items[node.parent].leg.ref) and way.link.isNone()) continue;
            const area = mesh.areaOf(way.to);
            if (!filter.walks(area)) continue;
            var point: [3]f32 = undefined;
            var cost = node.cost;
            if (way.link.isNone()) {
                point = crossingPoint(node.point, goal, way.left, way.right);
                cost += distance(node.point, point) * metre;
            } else {
                const link = mesh.linkOf(way.link) orelse continue;
                if (!filter.abilities.takes(link, way.backwards)) continue;
                point = way.left;
                const from = link.start(way.backwards);
                cost += distance(node.point, from) * metre + distance(from, point) * price + link.cost;
            }
            const end = target.endIn(way.to);
            const rest = if (end) |number| target.to(number, point) else target.from(point);
            const worth = cost + rest * filter.cost(area);
            const taken = try self.offer(@bitCast(way.to), .{
                .leg = .{ .ref = way.to, .left = way.left, .right = way.right, .link = way.link, .backwards = way.backwards },
                .parent = index,
                .point = point,
                .cost = cost,
                // From one end it may go on to another that is there for less.
                .total = if (end == null) cost + rest * price else if (target.count == 0) worth else cost + target.from(point) * price,
                .worth = worth,
                .at = no_node,
                .area = area,
            });
            if (end) |number| if (taken) |entered| self.note(target, entered, number, filter.cost(area));
        }
    }

    /// Take a node in and answer its number, or null when the one known for its
    /// polygon is as good. A worse one stays behind for those that were reached
    /// from it: what they cost is true of no other way.
    fn offer(self: *Searcher, key: u64, node: Node) Allocator.Error!?u32 {
        const known = self.nodeOf(key);
        // A millimetre better is no reason to walk a part of the mesh again.
        if (known) |old| if (node.worth >= self.nodes.items[old].worth - 1e-3) return null;
        const index: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.allocator, node);
        try self.remember(key, index);
        const at = if (known) |old| self.nodes.items[old].at else no_node;
        if (at == no_node) {
            try self.push(index);
            return index;
        }
        // The old one was not looked at yet: this one is in its place.
        self.nodes.items[known.?].at = no_node;
        self.set(at, index);
        self.rise(at);
        self.sink(self.nodes.items[index].at);
        return index;
    }

    /// Ask for a tile, and for those behind it on the straight line to the goal:
    /// most of them will be needed too.
    fn ask(self: *Searcher, tile: [2]i32, from: [3]f32, goal: [3]f32, mesh: *const Mesh, most: u32) Allocator.Error!void {
        try self.want(tile, most);
        const side = mesh.settings.tileSize();
        const away = flatDistance(from, goal);
        const steps: u32 = @intFromFloat(@min(@ceil(away / (side * 0.5)), 8));
        var step: u32 = 1;
        while (step <= steps) : (step += 1) {
            const share = @min(1, @as(f32, @floatFromInt(step)) * side * 0.5 / @max(away, 1e-3));
            const x = mesh.settings.tileOf(from[0] + (goal[0] - from[0]) * share);
            const z = mesh.settings.tileOf(from[2] + (goal[2] - from[2]) * share);
            if (!mesh.has(x, z)) try self.want(.{ x, z }, most);
        }
    }

    fn want(self: *Searcher, tile: [2]i32, most: u32) Allocator.Error!void {
        if (self.wanted.items.len >= most) return;
        for (self.wanted.items) |known| if (known[0] == tile[0] and known[1] == tile[1]) return;
        try self.wanted.append(self.allocator, tile);
    }

    /// The way as far as the search has got.
    pub fn answer(self: *Searcher, mesh: *const Mesh, target: *const Target, ended: Ended) Allocator.Error!Route {
        const found = ended == .found;
        const trial = &self.trial;
        const last = &self.nodes.items[if (found) trial.last else trial.best];
        self.legs.clearRetainingCapacity();
        var at = if (found) trial.last else trial.best;
        while (at != no_node) : (at = self.nodes.items[at].parent) try self.legs.append(self.allocator, self.nodes.items[at].leg);
        std.mem.reverse(Leg, self.legs.items);
        return .{
            .outcome = if (found) .found else .partial,
            .legs = self.legs.items,
            .end = if (found) target.endAt(trial.end).spot.point else target.nearestIn(mesh, last.leg.ref, last.point).point,
            .cost = if (found) trial.cost else last.cost,
            .wanted = if (ended == .missing or found) self.wanted.items else &.{},
            .visited = trial.visited,
            .more = switch (ended) {
                .found, .missing, .all => .none,
                .ahead => .ahead,
                .tired, .going => .unknown,
            },
        };
    }
};

/// Where the straight line to the goal crosses an edge, or the end of the edge
/// it passes nearest to.
fn crossingPoint(from: [3]f32, goal: [3]f32, left: [3]f32, right: [3]f32) [3]f32 {
    const way_x = goal[0] - from[0];
    const way_z = goal[2] - from[2];
    const edge_x = left[0] - right[0];
    const edge_z = left[2] - right[2];
    const across = way_x * edge_z - way_z * edge_x;
    var share: f32 = undefined;
    if (@abs(across) > 1e-9) {
        share = (way_z * (right[0] - from[0]) - way_x * (right[2] - from[2])) / across;
        // Behind the walker the line runs away from the goal: take the nearest point instead.
        const ahead = (edge_z * (right[0] - from[0]) - edge_x * (right[2] - from[2])) / across;
        if (!(ahead >= 0)) share = nearestShare(from, goal, left, right);
    } else share = nearestShare(from, goal, left, right);
    const held = @min(@max(share, 0), 1);
    var point: [3]f32 = undefined;
    for (&point, left, right) |*lane, one, other| lane.* = other + (one - other) * held;
    return point;
}

/// The place on an edge that makes the way round by it shortest, near enough:
/// the ends weighed by how far off each side of it lies.
fn nearestShare(from: [3]f32, goal: [3]f32, left: [3]f32, right: [3]f32) f32 {
    const edge_x = left[0] - right[0];
    const edge_z = left[2] - right[2];
    const length = edge_x * edge_x + edge_z * edge_z;
    if (!(length > 0)) return 0;
    const one = ((from[0] - right[0]) * edge_x + (from[2] - right[2]) * edge_z) / length;
    const other = ((goal[0] - right[0]) * edge_x + (goal[2] - right[2]) * edge_z) / length;
    return (one + other) * 0.5;
}

/// A corner of a straightened way.
pub const Turn = struct {
    point: [3]f32,
    /// The link that begins here, or `none`.
    link: Ref = .none,
    backwards: bool = false,
    /// The leg that is entered at or after this corner.
    leg: u32,
};

/// Positive when `second` is left of `first`, both seen from `from`.
fn cross(from: [3]f32, first: [3]f32, second: [3]f32) f32 {
    return (first[0] - from[0]) * (second[2] - from[2]) - (first[2] - from[2]) * (second[0] - from[0]);
}

fn same(one: [3]f32, other: [3]f32) bool {
    const x = one[0] - other[0];
    const z = one[2] - other[2];
    return x * x + z * z < 1e-6;
}

/// Metres from an edge at which a line that begins there is on it.
const on_edge: f32 = 0.01;

/// The corners of the shortest line through `legs` from `start`, which is in the
/// first one's polygon, to `end` in the last one's. Fills `out` and returns the
/// part used; the last corner is `end` when there was room for all of them.
pub fn straighten(mesh: *const Mesh, legs: []const Leg, start: [3]f32, end: [3]f32, out: []Turn) []Turn {
    var count: usize = 0;
    var apex = start;
    var left = start;
    var right = start;
    var left_leg: usize = 0;
    var right_leg: usize = 0;
    var index: usize = 1;
    while (index <= legs.len and count < out.len) : (index += 1) {
        // Past the last polygon the end closes the funnel; a link does the same where it begins.
        const last = index == legs.len;
        const link = if (last) null else mesh.linkOf(legs[index].link);
        const closes = last or !legs[index].link.isNone();
        const next_left = if (last) end else if (link) |found| found.start(legs[index].backwards) else legs[index].left;
        const next_right = if (last) end else if (link) |found| found.start(legs[index].backwards) else legs[index].right;
        // Standing on the edge it goes over, it may leave it any way it likes:
        // the two ends would lie in opposite directions and say nothing.
        if (!closes and same(apex, left) and same(apex, right) and distanceToEdge(apex, next_left, next_right) < on_edge) continue;

        if (cross(apex, right, next_right) >= 0) {
            if (same(apex, right) or cross(apex, left, next_right) < 0) {
                right = next_right;
                right_leg = index;
            } else {
                // The right side has crossed the left one: the string bends round the left end.
                out[count] = .{ .point = left, .leg = @intCast(left_leg) };
                count += 1;
                apex = left;
                index = left_leg;
                right = apex;
                left = apex;
                right_leg = index;
                continue;
            }
        }
        if (cross(apex, left, next_left) <= 0) {
            // Where a link begins, and at the end, both sides are one point: the right one is there by now.
            if (same(apex, left) or same(right, next_left) or cross(apex, right, next_left) > 0) {
                left = next_left;
                left_leg = index;
            } else {
                out[count] = .{ .point = right, .leg = @intCast(right_leg) };
                count += 1;
                apex = right;
                index = right_leg;
                left = apex;
                right = apex;
                left_leg = index;
                continue;
            }
        }
        if (!closes) continue;
        out[count] = .{ .point = next_left, .leg = @intCast(@min(index, legs.len - 1)) };
        if (last) return clean(out[0 .. count + 1], start);
        out[count].link = legs[index].link;
        out[count].backwards = legs[index].backwards;
        count += 1;
        apex = legs[index].left;
        left = apex;
        right = apex;
        left_leg = index;
        right_leg = index;
    }
    return clean(out[0..count], start);
}

/// Leave out corners that are where the one before is: an edge met end on gives two.
fn clean(turns: []Turn, start: [3]f32) []Turn {
    var kept: usize = 0;
    var before = start;
    for (turns, 0..) |turn, index| {
        const last = index + 1 == turns.len;
        if (turn.link.isNone() and !last and same(turn.point, before)) continue;
        turns[kept] = turn;
        kept += 1;
        before = turn.point;
    }
    return turns[0..kept];
}

/// Metres along a straightened way, links by their straight line.
pub fn lengthOf(mesh: *const Mesh, start: [3]f32, turns: []const Turn) f32 {
    var total: f32 = 0;
    var at = start;
    for (turns) |turn| {
        total += distance(at, turn.point);
        at = turn.point;
        if (mesh.linkOf(turn.link)) |link| {
            total += distance(at, link.end(turn.backwards));
            at = link.end(turn.backwards);
        }
    }
    return total;
}

/// Polygons looked at in the small searches round a walker.
const near_most = 48;

/// Go from a place on the mesh towards a point beside it and stay on the mesh:
/// along a wall that is in the way, over the edges between polygons. The point
/// has to be near, a step or a few metres off.
pub fn slide(mesh: *const Mesh, filter: *const Filter, start: Spot, to: [3]f32) Spot {
    if (mesh.contains(start.ref, to)) return .{ .ref = start.ref, .point = mesh.closestIn(start.ref, to) orelse start.point };
    const middle = [3]f32{ (start.point[0] + to[0]) * 0.5, start.point[1], (start.point[2] + to[2]) * 0.5 };
    const reach = flatDistance(start.point, to) * 0.5 + 0.02;
    var queue: [near_most]Ref = undefined;
    queue[0] = start.ref;
    var count: usize = 1;
    var at: usize = 0;
    var best = start;
    var least = std.math.inf(f32);
    while (at < count) : (at += 1) {
        const ref = queue[at];
        const point = mesh.closestIn(ref, to) orelse continue;
        const away = flatDistance(point, to);
        if (away < least) {
            least = away;
            best = .{ .ref = ref, .point = point };
        }
        if (away == 0) return best;
        var ways = mesh.ways(ref) orelse continue;
        while (ways.next()) |way| {
            if (way.to.isNone() or !way.link.isNone() or count == queue.len) continue;
            if (!filter.walks(mesh.areaOf(way.to))) continue;
            if (distanceToEdge(middle, way.left, way.right) > reach) continue;
            const known = for (queue[0..count]) |seen| {
                if (seen.eql(way.to)) break true;
            } else false;
            if (known) continue;
            queue[count] = way.to;
            count += 1;
        }
    }
    return best;
}

pub fn distanceToEdge(point: [3]f32, left: [3]f32, right: [3]f32) f32 {
    return flatDistance(closestOnEdge(point, left, right), point);
}

/// The point of an edge nearest to another, seen from above.
fn closestOnEdge(point: [3]f32, left: [3]f32, right: [3]f32) [3]f32 {
    const edge_x = right[0] - left[0];
    const edge_z = right[2] - left[2];
    const length = edge_x * edge_x + edge_z * edge_z;
    const share = if (length > 0) @min(@max(((point[0] - left[0]) * edge_x + (point[2] - left[2]) * edge_z) / length, 0), 1) else 0;
    return .{ left[0] + edge_x * share, left[1] + (right[1] - left[1]) * share, left[2] + edge_z * share };
}

/// How far of the straight line from a place on the mesh to a point can be
/// walked: 1 when all of it, less where a wall, a drop or ground the walker
/// avoids is in the way.
pub fn sight(mesh: *const Mesh, filter: *const Filter, start: Spot, to: [3]f32) f32 {
    var ref = start.ref;
    var share: f32 = 0;
    for (0..512) |_| {
        var ways = mesh.ways(ref) orelse return share;
        if (mesh.contains(ref, to)) return 1;
        // The way out the line takes: crossed from the inside, farthest along.
        var next: Ref = .none;
        var farthest = share;
        while (ways.next()) |way| {
            if (way.to.isNone() or !way.link.isNone()) continue;
            const hit = crossedAt(start.point, to, way.left, way.right) orelse continue;
            if (hit < farthest - 1e-6) continue;
            if (!filter.walks(mesh.areaOf(way.to))) continue;
            farthest = hit;
            next = way.to;
        }
        if (next.isNone()) return leavesAt(mesh, ref, start.point, to, share);
        ref = next;
        share = farthest;
    }
    return share;
}

/// Where along the line it crosses an edge from the inside, if it does.
fn crossedAt(from: [3]f32, to: [3]f32, left: [3]f32, right: [3]f32) ?f32 {
    const way_x = to[0] - from[0];
    const way_z = to[2] - from[2];
    const edge_x = left[0] - right[0];
    const edge_z = left[2] - right[2];
    const across = way_x * edge_z - way_z * edge_x;
    if (!(across > 1e-12)) return null;
    const along = ((right[0] - from[0]) * edge_z - (right[2] - from[2]) * edge_x) / across;
    const beside = ((right[0] - from[0]) * way_z - (right[2] - from[2]) * way_x) / across;
    if (beside < -1e-4 or beside > 1 + 1e-4 or along < -1e-4) return null;
    return @min(@max(along, 0), 1);
}

/// How far along the line the polygon it ends in is left.
fn leavesAt(mesh: *const Mesh, ref: Ref, from: [3]f32, to: [3]f32, at_least: f32) f32 {
    const end = mesh.closestIn(ref, to) orelse return at_least;
    const way_x = to[0] - from[0];
    const way_z = to[2] - from[2];
    const length = way_x * way_x + way_z * way_z;
    if (!(length > 0)) return 1;
    // Halve the line until the last point still over the polygon is known to a centimetre.
    var low = at_least;
    var high = @min(1, @max(at_least, ((end[0] - from[0]) * way_x + (end[2] - from[2]) * way_z) / length) + 0.05);
    for (0..16) |_| {
        const middle = (low + high) * 0.5;
        const point = [3]f32{ from[0] + way_x * middle, from[1], from[2] + way_z * middle };
        if (mesh.contains(ref, point)) low = middle else high = middle;
    }
    return low;
}
