//! The long look (docs/NAVIGATION.md → "Far goals"). A search that has looked at
//! a few thousand polygons gives up, and that is not the end of it: the gate may
//! be at the far end of the wall. One walker at a time is looked for longer: so
//! many polygons a tick and no more, and where tiles are missing the search
//! waits for them and goes on where it was.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const search = @import("search.zig");
const mesh_mod = @import("mesh.zig");
const grounds_mod = @import("grounds.zig");
const walker_mod = @import("walker.zig");
const fold_mod = @import("fold.zig");

const Allocator = std.mem.Allocator;
const Entity = sparse_set.Entity;
const Mesh = mesh_mod.Mesh;
const Grounds = grounds_mod.Grounds;
const Walker = walker_mod.Walker;
const View = walker_mod.View;

const never = walker_mod.never;

/// Polygons looked at in one tick.
const polygons_a_tick = 2048;
/// Fewer than this many, and the next way needs no long look.
const short_look = 1024;
/// How often it begins again when the ground changed under it, or its walker
/// went on.
const most_tries = 4;
/// Ticks without a question before its memory goes back.
const idle_ticks = 600;
/// The longest it waits for a tile. Past the edge of the world none is built.
const longest_wait = 600;

pub const Far = struct {
    searcher: search.Searcher,
    /// How far it looks: nearly as much ground as is kept.
    limits: search.Limits = .{ .visits = 65536, .patience = std.math.maxInt(u32), .detour = std.math.maxInt(u32), .tiles = 16, .ground = 1920 },
    /// Whose way it looks for, or `null_entity`, and when that one asked.
    entity: Entity = sparse_set.null_entity,
    asked_at: u64 = never,
    start: mesh_mod.Spot = .{ .ref = .none, .point = .{ 0, 0, 0 } },
    goal: search.Target = .{ .spot = .{ .ref = .none, .point = .{ 0, 0, 0 } } },
    /// The place its walker was sent to when it began, and its prices.
    sought: [3]f32 = .{ 0, 0, 0 },
    prices: u32 = 0,
    own: search.Limits = .{},
    tries: u8 = 0,
    /// Since when it waits for tiles, or `never`.
    waits_since: u64 = never,
    used_at: u64 = 0,

    pub fn init(allocator: Allocator) Far {
        var searcher: search.Searcher = .init(allocator);
        searcher.keeps = true;
        return .{ .searcher = searcher };
    }

    pub fn deinit(self: *Far) void {
        self.searcher.deinit();
        self.* = undefined;
    }

    pub fn reset(self: *Far) void {
        self.entity = sparse_set.null_entity;
        self.asked_at = never;
        self.waits_since = never;
    }

    /// Whether this is the question it is at.
    pub fn isFor(self: *const Far, walker: *const Walker) bool {
        return self.entity == walker.entity and self.asked_at == walker.seeks_at;
    }

    /// Nobody asks.
    pub fn rest(self: *Far, now: u64) void {
        self.reset();
        if (now >= self.used_at + idle_ticks and self.searcher.nodes.capacity > 0) self.forget();
    }

    /// Begin anew, and give its memory back.
    pub fn forget(self: *Far) void {
        const allocator = self.searcher.allocator;
        self.searcher.deinit();
        self.* = .init(allocator);
    }

    /// Look on for a walker. Answers the polygons looked at, or null when it
    /// waits for tiles.
    pub fn step(self: *Far, walker: *Walker, view: *const View, grounds: *Grounds, shared: Allocator) Allocator.Error!?u32 {
        // On a link it is on no ground a way could begin at.
        if (walker.state == .crossing) return null;
        // Out of memory halfway through it begins anew.
        errdefer self.reset();
        const mesh = &grounds.at(walker.ground).mesh;
        self.used_at = view.now;
        if (!self.isFor(walker)) {
            self.entity = walker.entity;
            self.asked_at = walker.seeks_at;
            self.tries = 0;
            if (!try self.begin(walker, view)) return self.drop(walker);
        }
        // What it looked at stays until it is done.
        for (self.searcher.looked.keys()) |slot| mesh.touchSlot(slot, view.now);
        if (self.waits_since != never) {
            if (view.now - self.waits_since < longest_wait) for (self.searcher.wanted.items) |tile| {
                if (mesh.has(tile[0], tile[1])) continue;
                try self.want(walker, grounds, view.now);
                return null;
            };
            try self.searcher.goOn(mesh, view.filter, &self.goal);
            self.waits_since = never;
        }
        const before = self.searcher.trial.visited;
        const ended = try self.searcher.go(mesh, view.filter, &self.goal, &self.own, before + polygons_a_tick);
        const looked = self.searcher.trial.visited - before;
        switch (ended) {
            .going => {},
            .missing => {
                self.waits_since = view.now;
                try self.want(walker, grounds, view.now);
            },
            .found, .ahead, .tired, .all => try self.finish(walker, view, ended, shared),
        }
        return looked;
    }

    fn begin(self: *Far, walker: *Walker, view: *const View) Allocator.Error!bool {
        self.tries += 1;
        self.waits_since = never;
        const goal = walker.goal orelse return false;
        if (walker.spot.ref.isNone() or view.mesh.polygonOf(walker.spot.ref) == null) walker.stand(view);
        if (walker.spot.ref.isNone()) return false;
        self.start = walker.spot;
        self.goal = walker.target(view);
        self.sought = goal.place;
        self.prices = view.prices;
        self.own = walker.limitsFor(view.mesh, &self.limits);
        if (self.goal.spot.ref.isNone() and self.own.ahead == std.math.inf(f32)) {
            // The ground there has gone, or was let go: that comes first.
            walker.ask(view.now);
            return false;
        }
        return self.searcher.begin(view.mesh, view.filter, self.start, &self.goal);
    }

    fn want(self: *Far, walker: *const Walker, grounds: *Grounds, now: u64) Allocator.Error!void {
        for (self.searcher.wanted.items) |tile| try grounds.want(walker.ground, tile[0], tile[1], now);
    }

    fn drop(self: *Far, walker: *Walker) ?u32 {
        walker.seeks_at = never;
        self.reset();
        return 0;
    }

    /// Hand the way over, if it still leads from where its walker is.
    fn finish(self: *Far, walker: *Walker, view: *const View, ended: search.Ended, shared: Allocator) Allocator.Error!void {
        var route = try self.searcher.answer(view.mesh, &self.goal, ended);
        const holds = self.stillHolds(view.mesh, &route, ended);
        const is_near = search.flatDistance(walker.place, self.start.point) < 2;
        if ((!holds or !is_near) and self.tries < most_tries) {
            if (!try self.begin(walker, view)) _ = self.drop(walker);
            return;
        }
        // More than this is not looked at.
        if (route.more == .unknown) route.more = .none;
        walker.far = self.searcher.trial.visited > short_look;
        walker.seeks_at = never;
        walker.asked_at = never;
        walker.wanted_count = 0;
        walker.planned_at = view.now;
        walker.priced = self.prices;
        // If not, it asks again before long.
        walker.revision = if (holds) view.mesh.revision else 0;
        walker.sought = self.sought;
        if (holds) walker.take(&route, shared);
        self.reset();
    }

    /// Whether the ground it goes by is still what it was: under the way that
    /// was found, or everywhere it looked when there was none.
    fn stillHolds(self: *const Far, mesh: *const Mesh, route: *const search.Route, ended: search.Ended) bool {
        if (ended == .found or ended == .ahead) {
            for (route.legs) |*leg| if (mesh.polygonOf(leg.ref) == null) return false;
            return true;
        }
        for (self.searcher.nodes.items) |*node| {
            if (node.unbuilt == null and mesh.polygonOf(node.leg.ref) == null) return false;
        }
        return true;
    }

    pub fn digest(self: *const Far, hasher: *fold_mod.Hasher) void {
        inline for (.{ "entity", "asked_at", "tries", "waits_since" }) |name| fold_mod.fold(hasher, @field(self, name));
        if (self.entity != sparse_set.null_entity) fold_mod.fold(hasher, self.searcher.trial.visited);
    }
};

test {
    _ = @import("far_tests.zig");
}
