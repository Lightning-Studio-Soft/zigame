//! Questions about the ground (docs/NAVIGATION.md → "Asking"): the nearest
//! place to stand, the way there and how long it is, a place nearby, a spot
//! that is hidden or sees somebody.
//!
//! A question of the game is part of the game: the ground it needs is built
//! there and then, so that it has the same answer in the same tick on every
//! machine. Somebody who only looks on, such as a tool or a watch, asks a
//! navigation of their own, and the game goes on as if nobody had asked.
const std = @import("std");
const jobs = @import("../util/jobs.zig");
const components = @import("../components/mod.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const world_mod = @import("../ecs/world.zig");
const mesh_mod = @import("mesh.zig");
const tile_mod = @import("tile.zig");
const islands = @import("islands.zig");
const search = @import("search.zig");
const system = @import("system.zig");
const settings_mod = @import("settings.zig");
const link_mod = @import("link.zig");
const walker_mod = @import("walker.zig");
const Gait = @import("gait.zig").Gait;

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Navigation = system.Navigation;
const Reader = system.Reader;
const Mesh = mesh_mod.Mesh;
const Spot = mesh_mod.Spot;
pub const Turn = search.Turn;
pub const Outcome = search.Outcome;

/// Tiles the questions of one tick can have built.
pub const tiles_a_tick = 128;
/// Tiles one question of somebody who looks on can have built.
pub const tiles_a_look = 4096;
/// Metres up and down in which ground is looked for.
const reach_up: f32 = 4;
/// Spots looked at for one question, and lines of sight drawn.
const most_spots = 1024;
const most_lines = 1024;
/// What a tile that is made again adds to `Questions.looked`: as many polygons
/// are looked at in about that time.
const looked_a_tile = 2000;

/// Somebody, or a point in the world.
pub const Place = union(enum) {
    point: [3]f32,
    entity: Entity,
};

/// Whose way it is about. What is left out is as the entity has it, or as the
/// level's `NavMesh` says.
pub const Who = struct {
    entity: ?Entity = null,
    radius: f32 = 0,
    height: f32 = 0,
    jump_far: ?f32 = null,
    jump_up: ?f32 = null,
    drop: ?f32 = null,
};

/// Whether nothing solid is on the line between two points, whoever is in `ignore` aside.
pub const Eyes = struct {
    context: *anyopaque,
    clear: *const fn (context: *anyopaque, from: [3]f32, to: [3]f32, ignore: []const Entity) bool,
};

/// What is to be true of a spot, and which of those that are is the best.
pub const Wish = struct {
    /// Metres of way it may be off.
    radius: f32 = 20,
    /// Those who must not see it, and somebody who must be seen from it.
    hidden_from: []const Place = &.{},
    sees: ?Place = null,
    /// How far off it may be, in a straight line, from the one it sees, or else
    /// the first it is hidden from, or else where the way there begins.
    range: [2]f32 = .{ 0, std.math.inf(f32) },
    prefer: Prefer = .near,
    /// Metres it keeps from where other agents stand or go.
    apart: f32 = 1,
};

pub const Prefer = enum(u8) {
    /// The shortest way there.
    near = 0,
    /// The farthest from the one it is about.
    far = 1,
    /// The nearest to them.
    close = 2,
};

pub const Found = struct {
    place: [3]f32,
    /// Metres of way there.
    metres: f32,
};

/// The way from one place to another.
pub const Route = struct {
    outcome: Outcome,
    /// Where it begins and ends on the ground.
    start: [3]f32 = .{ 0, 0, 0 },
    end: [3]f32 = .{ 0, 0, 0 },
    metres: f32 = 0,
    /// Its corners, the last of them the end. A corner with a link is where that
    /// is taken.
    turns: []const Turn = &.{},
    /// Where the ground nearest to the goal is, when there is any near it.
    goal: ?[3]f32 = null,
    /// More ground would have to be built to know for certain than one question may.
    short: bool = false,
    /// So far off that somebody who walks there looks for the way in stretches.
    far: bool = false,
    /// The mesh it is on, for whoever wants to know more.
    ground: u8 = 0,
};

pub const Questions = struct {
    navigation: *Navigation,
    world: *const World,
    reader: *const Reader,
    pool: *jobs.Pool,
    /// Somebody who looks on: the ground is as the level stands now.
    looks_on: bool = false,
    /// Tiles that can still be built.
    left: usize = 0,
    short: bool = false,
    /// Polygons looked at so far: what the answers took, alike on any machine.
    looked: u64 = 0,

    /// Ask as the game does.
    pub fn ofGame(navigation: *Navigation, world: *const World, reader: *const Reader, pool: *jobs.Pool) Allocator.Error!Questions {
        try navigation.begin(world, reader);
        return .{ .navigation = navigation, .world = world, .reader = reader, .pool = pool, .left = navigation.asked.left(navigation.pace.asked, navigation.now) };
    }

    /// Ask as somebody who looks on. `navigation` is one no agent walks on.
    pub fn ofOnlooker(navigation: *Navigation, world: *const World, reader: *const Reader, pool: *jobs.Pool) Allocator.Error!Questions {
        try navigation.catchUp(world, reader);
        return .{ .navigation = navigation, .world = world, .reader = reader, .pool = pool, .looks_on = true, .left = navigation.pace.looked };
    }

    // ─── The ground ──────────────────────────────────────────────────────────

    /// What a question is asked with: a mesh and what its ground costs.
    pub const View = struct {
        ground: u8,
        mesh: *const Mesh,
        filter: search.Filter,
        size: settings_mod.AgentSize,
    };

    pub fn viewFor(self: *Questions, who: *const Who) Allocator.Error!View {
        const navigation = self.navigation;
        const rules = &navigation.rules;
        const matrix = &self.reader.layers;
        var gait: Gait = if (who.entity) |entity| .of(self.world, matrix, rules, entity) else .{ .size = rules.size, .mask = rules.mask };
        if (who.radius > 0) gait.size.radius = who.radius;
        if (who.height > 0) gait.size.height = who.height;
        if (who.jump_far) |metres| gait.abilities.jump_far = @max(metres, 0);
        if (who.jump_up) |metres| gait.abilities.jump_up = @max(metres, 0);
        if (who.drop) |metres| gait.abilities.drop = @max(metres, 0);
        var costs: []const u8 = "";
        if (who.entity) |entity| if (self.world.getComponent(entity, components.NavAgent)) |agent| {
            costs = agent.getCosts();
        };
        const ground = try navigation.grounds.groundFor(gait.size, gait.mask, gait.leaps(rules), navigation.now);
        if (self.looks_on) try navigation.grounds.shed(ground);
        return .{
            .ground = ground,
            .mesh = &navigation.grounds.at(ground).mesh,
            .filter = .{ .costs = navigation.sources.areas.prices(costs), .abilities = gait.abilities },
            .size = gait.size,
        };
    }

    /// Have tiles built, as many as may still be.
    fn ensure(self: *Questions, ground: u8, places: []const [2]i32) Allocator.Error!usize {
        const navigation = self.navigation;
        const missing = try navigation.grounds.ensure(&navigation.sources, self.pool, ground, places, navigation.now, self.left);
        const built = @min(missing, self.left);
        self.left -= built;
        if (built < missing) self.short = true;
        if (!self.looks_on) navigation.asked.note(navigation.now, built);
        if (built > 0 or navigation.placing.behind) try navigation.placing.update(self.world, &self.reader.lay, &navigation.grounds, navigation.now);
        return built;
    }

    fn ensureRound(self: *Questions, view: *const View, place: [3]f32, reach: [3]f32) Allocator.Error!void {
        const settings = &view.mesh.settings;
        for (place) |lane| if (!(@abs(lane) <= settings_mod.max_coordinate)) return;
        const own = [2]i32{ settings.tileOf(place[0]), settings.tileOf(place[2]) };
        const low = [2]i32{ settings.tileOf(place[0] - reach[0]), settings.tileOf(place[2] - reach[2]) };
        const high = [2]i32{ settings.tileOf(place[0] + reach[0]), settings.tileOf(place[2] + reach[2]) };
        // Ring by ring from its own tile: what may not be built any more is the farthest.
        var ring: i32 = 0;
        while (ring <= 8) : (ring += 1) {
            var places: [64][2]i32 = undefined;
            var count: usize = 0;
            var z = @max(low[1], own[1] - ring);
            while (z <= @min(high[1], own[1] + ring)) : (z += 1) {
                var x = @max(low[0], own[0] - ring);
                while (x <= @min(high[0], own[0] + ring)) : (x += 1) {
                    const off: i32 = @intCast(@max(@abs(x - own[0]), @abs(z - own[1])));
                    if (off != ring) continue;
                    places[count] = .{ x, z };
                    count += 1;
                }
            }
            if (count > 0) _ = try self.ensure(view.ground, places[0..count]);
        }
    }

    /// Have all the ground between two corners built, x and z in the world, or
    /// as much of it as still may be. Answers the tiles that is.
    pub fn cover(self: *Questions, view: *const View, low: [2]f32, high: [2]f32) Allocator.Error!islands.Part {
        const settings = &view.mesh.settings;
        const first = self.reader.lay.on(.{ low[0], 0, low[1] });
        const last = self.reader.lay.on(.{ high[0], 0, high[1] });
        const part: islands.Part = .{
            settings.tileOf(held(first[0])),
            settings.tileOf(held(first[2])),
            settings.tileOf(held(last[0])),
            settings.tileOf(held(last[2])),
        };
        var places: [256][2]i32 = undefined;
        var count: usize = 0;
        var z = part[1];
        while (z <= part[3] and self.left > 0) : (z += 1) {
            var x = part[0];
            while (x <= part[2]) : (x += 1) {
                places[count] = .{ x, z };
                count += 1;
                if (count < places.len) continue;
                _ = try self.ensure(view.ground, &places);
                count = 0;
                if (self.left == 0) break;
            }
        }
        _ = try self.ensure(view.ground, places[0..count]);
        return part;
    }

    /// Tiles a side of the square `coverRound` has built.
    pub const round_side = 40;

    /// Have the ground round `eye` built, the nearest first, or as much of it
    /// as still may be: a square of `round_side` tiles, in the part of the
    /// level nearest to the eye.
    pub fn coverRound(self: *Questions, view: *const View, eye: [3]f32) Allocator.Error!void {
        const settings = &view.mesh.settings;
        const navigation = self.navigation;
        const ground = navigation.grounds.at(view.ground);
        const box = navigation.sources.extent(ground.mask) orelse return;
        const metres = settings.tileSize() * round_side;
        const seen_from = self.reader.lay.on(eye);
        var first: [2]i32 = undefined;
        var last: [2]i32 = undefined;
        var middle: [2]i32 = undefined;
        for (0..2) |lane| {
            const low = held(box.min[lane * 2]);
            const high = held(box.max[lane * 2]);
            const near = held(seen_from[lane * 2]);
            const from = @max(@min(near - metres / 2, high - metres), low);
            first[lane] = settings.tileOf(from);
            last[lane] = @min(settings.tileOf(@min(from + metres, high)), first[lane] + round_side - 1);
            middle[lane] = settings.tileOf(near);
        }
        const square = first ++ last;
        if (self.left > 0 and !navigation.placing.behind and ground.hasRound(square)) {
            for (ground.round.slots.items) |slot| ground.mesh.touchSlot(slot, navigation.now);
            return;
        }
        const Near = struct {
            place: [2]i32,
            away: i64,

            fn before(_: void, left: @This(), right: @This()) bool {
                if (left.away != right.away) return left.away < right.away;
                if (left.place[1] != right.place[1]) return left.place[1] < right.place[1];
                return left.place[0] < right.place[0];
            }
        };
        var buffer: [round_side * round_side]Near = undefined;
        var count: usize = 0;
        var z = first[1];
        while (z <= last[1]) : (z += 1) {
            var x = first[0];
            while (x <= last[0]) : (x += 1) {
                const off = [2]i64{ @as(i64, x) - middle[0], @as(i64, z) - middle[1] };
                buffer[count] = .{ .place = .{ x, z }, .away = off[0] * off[0] + off[1] * off[1] };
                count += 1;
            }
        }
        const list = buffer[0..count];
        std.mem.sort(Near, list, {}, Near.before);
        var at: usize = 0;
        while (at < list.len and self.left > 0) {
            var places: [16][2]i32 = undefined;
            const some = @min(places.len, list.len - at);
            for (places[0..some], list[at..][0..some]) |*place, *one| place.* = one.place;
            _ = try self.ensure(view.ground, places[0..some]);
            at += some;
        }
        if (at == list.len) try ground.noteRound(navigation.grounds.allocator, square);
    }

    fn held(metres: f32) f32 {
        const most = settings_mod.max_coordinate;
        return if (metres >= -most) @min(metres, most) else -most;
    }

    // ─── Places ──────────────────────────────────────────────────────────────

    /// The ground somebody stands on, or that is nearest to a point.
    pub fn standsOn(self: *Questions, view: *const View, place: Place, within: f32) Allocator.Error!?Spot {
        const feet = self.feetOf(place) orelse return null;
        return self.spotAt(view, place, feet, @min(@max(within, 0.05), 60), reach_up);
    }

    /// Where somebody's feet are in the world, or null when they are gone.
    pub fn placeOf(self: *const Questions, place: Place) ?[3]f32 {
        return self.inWorld(self.feetOf(place) orelse return null);
    }

    /// Where somebody's feet are, on the mesh.
    fn feetOf(self: *const Questions, place: Place) ?[3]f32 {
        const point = switch (place) {
            .point => |point| point,
            .entity => |entity| point: {
                if (!self.world.isAlive(entity)) return null;
                if (!self.looks_on) if (self.navigation.agents.walkerOf(entity)) |walker| if (walker.lift != null) return walker.place;
                const position = hierarchy.worldTransform(self.world, entity).position;
                break :point [3]f32{ position[0], position[1] - Gait.feetUnder(self.world, entity), position[2] };
            },
        };
        const placed = self.reader.lay.on(point);
        for (placed) |lane| if (!(@abs(lane) <= settings_mod.max_coordinate)) return null;
        return placed;
    }

    fn inWorld(self: *const Questions, place: [3]f32) [3]f32 {
        return self.reader.lay.off(place);
    }

    /// Where somebody looks from, in the world: nine tenths up a body, a point as it is.
    fn eyeOf(self: *const Questions, place: Place, height: f32) ?[3]f32 {
        switch (place) {
            .point => |point| return point,
            .entity => |entity| {
                if (!self.world.isAlive(entity)) return null;
                const position = hierarchy.worldTransform(self.world, entity).position;
                var eye = [3]f32{ position[0], position[1] - Gait.feetUnder(self.world, entity), position[2] };
                if (self.world.getComponent(entity, components.CharacterBody)) |body| {
                    eye[1] += Gait.heightOf(body) * 0.9;
                } else if (self.world.hasComponent(entity, components.NavAgent)) eye[1] += height * 0.9;
                return eye;
            },
        }
    }

    /// The ground of these kinds for somebody who is sent to a place, whose feet
    /// are at `feet`: within `reach` metres along the ground, and `up` or down,
    /// of it or of the sides of a solid thing.
    fn targetAt(self: *Questions, view: *const View, place: Place, feet: [3]f32, reach: f32, up: f32, areas: u64) Allocator.Error!?search.Target {
        const sight = self.sightOn(view);
        const near = sight.reachTo(entityOf(place), feet, .{ reach, up, reach });
        try self.ensureRound(view, feet, near);
        return search.Target.at(view.mesh, feet, entityOf(place), near, areas, sight);
    }

    /// The nearest of it.
    fn spotAt(self: *Questions, view: *const View, place: Place, feet: [3]f32, reach: f32, up: f32) Allocator.Error!?Spot {
        const target = try self.targetAt(view, place, feet, reach, up, view.filter.areas()) orelse return null;
        return target.spot;
    }

    fn sightOn(self: *const Questions, view: *const View) search.Sight {
        return .{ .world = self.world, .sources = &self.navigation.sources, .mask = self.navigation.grounds.at(view.ground).mask };
    }

    /// The nearest place to stand, within `within` metres of a place or of the
    /// sides of a solid thing.
    pub fn nearest(self: *Questions, who: *const Who, place: Place, within: f32) Allocator.Error!?[3]f32 {
        const view = try self.viewFor(who);
        const feet = self.feetOf(place) orelse return null;
        const reach = @min(@max(within, 0.05), 60);
        const spot = try self.spotAt(&view, place, feet, reach, @max(reach, reach_up)) orelse return null;
        const near = self.sightOn(&view).reachTo(entityOf(place), feet, @splat(reach));
        if (search.flatDistance(spot.point, feet) > @max(near[0], near[2])) return null;
        return self.inWorld(spot.point);
    }

    // ─── Ways ────────────────────────────────────────────────────────────────

    /// Have the tiles built again that a search went over and whose ways off
    /// the edges are shorter than bodies leap by now. False when there was none.
    fn renew(self: *Questions, view: *const View, searcher: *const search.Searcher) Allocator.Error!bool {
        const grounds = &self.navigation.grounds;
        if (self.left == 0 or grounds.at(view.ground).due.count() == 0) return false;
        var places: [64][2]i32 = undefined;
        var count: usize = 0;
        for (searcher.nodes.items) |*node| {
            const tile = view.mesh.tileOf(node.leg.ref) orelse continue;
            const place = [2]i32{ tile.x, tile.z };
            if (!grounds.isOutgrown(view.ground, place)) continue;
            for (places[0..count]) |known| {
                if (known[0] == place[0] and known[1] == place[1]) break;
            } else {
                places[count] = place;
                count += 1;
                if (count == places.len) break;
            }
        }
        return count > 0 and try self.ensure(view.ground, places[0..count]) > 0;
    }

    /// Which way a question is about: the first that is found, or the cheapest
    /// of all, for which more ground has to be built.
    const Which = enum { any, cheapest };

    /// Look for the way, and have the ground built that it may lead over. It
    /// begins at whichever end of `starts` it takes least from.
    fn find(self: *Questions, view: *const View, starts: *const search.Target, goal: *const search.Target, which: Which) Allocator.Error!search.Route {
        const searcher = &self.navigation.agents.searchers[0];
        var limits: search.Limits = .{ .tiles = 24, .patience = 8192, .detour = 8192, .visits = 65536 };
        for (0..64) |_| {
            const way = try searcher.findFrom(view.mesh, &view.filter, starts, goal, limits);
            self.looked += way.visited;
            if (try self.renew(view, searcher)) continue;
            if (way.more == .unknown) self.short = true;
            if (way.wanted.len == 0 or (way.outcome == .found and which == .any)) return way;
            // The list is the searcher's own: building does not search.
            if (try self.ensure(view.ground, way.wanted) == 0) {
                if (way.outcome == .found) return way;
                break;
            }
        } else self.short = true;
        // No more may be built now: the best way over the ground there is.
        limits.tiles = 0;
        const way = try searcher.findFrom(view.mesh, &view.filter, starts, goal, limits);
        self.looked += way.visited;
        return way;
    }

    /// Whether any way leads from one place to another. Has no more ground
    /// built than it takes to find one.
    pub fn reaches(self: *Questions, who: *const Who, from: Place, to: Place, within: f32) Allocator.Error!bool {
        self.short = false;
        const view = try self.viewFor(who);
        const begins = self.feetOf(from) orelse return false;
        const ends = self.feetOf(to) orelse return false;
        const reach = @min(@max(within, 0.05), 60);
        const starts = try self.targetAt(&view, from, begins, reach, reach_up, view.filter.areas()) orelse return false;
        const goal = try self.targetAt(&view, to, ends, reach, reach_up, view.filter.areas()) orelse return false;
        return (try self.find(&view, &starts, &goal, .any)).outcome == .found;
    }

    /// The cheapest way from one place to another. `out` holds its corners.
    pub fn route(self: *Questions, who: *const Who, from: Place, to: Place, within: f32, out: []Turn) Allocator.Error!Route {
        self.short = false;
        const view = try self.viewFor(who);
        const nowhere: Route = .{ .outcome = .nowhere, .ground = view.ground };
        const begins = self.feetOf(from) orelse return nowhere;
        const ends = self.feetOf(to) orelse return nowhere;
        const reach = @min(@max(within, 0.05), 60);
        const starts = try self.targetAt(&view, from, begins, reach, reach_up, view.filter.areas()) orelse return .{ .outcome = .nowhere, .ground = view.ground, .short = self.short };
        const goal = try self.targetAt(&view, to, ends, reach, reach_up, view.filter.areas());
        const target: search.Target = goal orelse .{ .spot = .{ .ref = .none, .point = ends } };
        const found = try self.find(&view, &starts, &target, .cheapest);
        const start = (found.start() orelse starts.spot).point;
        const turns = search.straighten(view.mesh, found.legs, start, found.end, out);
        const metres = search.lengthOf(view.mesh, start, turns);
        for (turns) |*turn| turn.point = self.inWorld(turn.point);
        return .{
            .outcome = found.outcome,
            .start = self.inWorld(start),
            .end = self.inWorld(found.end),
            .metres = metres,
            .turns = turns,
            .goal = if (goal == null) null else self.inWorld(if (found.outcome == .found) found.end else target.spot.point),
            .short = self.short,
            .far = walker_mod.isFar(view.mesh, start, target.spot.point),
            .ground = view.ground,
        };
    }

    /// Whether somebody who walks there looks for the way in stretches.
    pub fn isFar(self: *const Questions, view: *const View, from: Place, to: Place) bool {
        const begins = self.feetOf(from) orelse return false;
        return walker_mod.isFar(view.mesh, begins, self.feetOf(to) orelse return false);
    }

    /// Why there is no way there, or none all the way.
    pub const Reason = union(enum) {
        /// There is no ground within reach of where it begins, or of where it goes.
        no_start,
        no_goal,
        /// There is a way for somebody who takes this link, or sets foot on
        /// this kind of ground.
        link: Taken,
        area: []const u8,
        /// The ground is in two pieces that no leap joins, and this is where
        /// they come nearest.
        gap: islands.Gap,
        /// More would have to be looked at to say.
        unknown,

        pub const Taken = struct { link: link_mod.Link, backwards: bool };
    };

    /// Metres of the widest gap somebody is told to jump over.
    pub const most_leap: f32 = 6;

    /// Say why the way from one place to another does not get there. Costs far
    /// more than asking for the way did.
    pub fn whyNot(self: *Questions, who: *const Who, from: Place, to: Place, within: f32) Allocator.Error!Reason {
        self.short = false;
        const view = try self.viewFor(who);
        const reach = @min(@max(within, 0.05), 60);
        const begins = self.feetOf(from) orelse return .no_start;
        const ends = self.feetOf(to) orelse return .no_goal;
        const starts = try self.targetAt(&view, from, begins, reach, reach_up, view.filter.areas()) orelse return if (self.short) .unknown else .no_start;
        const goal = try self.targetAt(&view, to, ends, reach, reach_up, std.math.maxInt(u64)) orelse return if (self.short) .unknown else .no_goal;
        // Somebody who can do all there is to do on this mesh.
        var able = view;
        able.filter = .{ .costs = @splat(1), .abilities = .{ .jump_far = 1e6, .jump_up = 1e6, .drop = 1e6 } };
        const allocator = self.navigation.agents.searchers[0].allocator;
        // What hangs together with the goal first: in a big level the ground one
        // question may look at runs out.
        var there = try self.reached(&able, &.{ .spot = goal.foot orelse goal.spot }, 200);
        defer there.deinit(allocator);
        const closed = self.sawAll();
        const found = try self.find(&able, &starts, &goal, .any);
        const start = found.start() orelse starts.spot;
        if (found.outcome == .found) {
            for (found.legs) |*leg| {
                if (view.mesh.linkOf(leg.link)) |link| {
                    if (!view.filter.abilities.takes(link, leg.backwards)) return .{ .link = self.taken(link, leg.backwards) };
                }
                const area = view.mesh.areaOf(leg.ref);
                if (!view.filter.walks(area)) return .{ .area = self.navigation.sources.areas.nameOf(area) };
            }
            return .unknown;
        }
        // With all of that seen, no more of the level would make a way to it.
        if (self.short and !closed) return .unknown;
        // Then the ground round the place nearest to the goal, and round the start.
        const most = 2048;
        const last: Spot = if (found.legs.len > 0) .{ .ref = found.legs[found.legs.len - 1].ref, .point = found.end } else start;
        var here = try self.reached(&able, &.{ .spot = last }, 200);
        defer here.deinit(allocator);
        here.shrinkRetainingCapacity(@min(here.items.len, most));
        {
            var rest = try self.reached(&able, &.{ .spot = start }, 1000);
            defer rest.deinit(allocator);
            try here.appendSlice(allocator, rest.items[0..@min(rest.items.len, most)]);
        }
        const sides = [2][]const search.Reached{ here.items, there.items[0..@min(there.items.len, 2 * most)] };
        const gap = try islands.gapBetween(allocator, view.mesh, sides[0], sides[1]) orelse return .unknown;
        if (try self.leapOver(&view, &gap, sides)) |leap| return .{ .link = leap };
        return .{ .gap = .{ .from = self.inWorld(gap.from), .to = self.inWorld(gap.to) } };
    }

    fn taken(self: *const Questions, link: *const link_mod.Link, backwards: bool) Reason.Taken {
        var shown = link.*;
        shown.from = self.inWorld(link.from);
        shown.to = self.inWorld(link.to);
        return .{ .link = shown, .backwards = backwards };
    }

    /// The leap from one piece of ground to the other, near where they come
    /// nearest, that somebody would need. The mesh only has those its agents
    /// may take; the two tiles are made again for one who takes any.
    fn leapOver(self: *Questions, view: *const View, gap: *const islands.Gap, sides: [2][]const search.Reached) Allocator.Error!?Reason.Taken {
        const room = view.size.radius * 2;
        if (gap.across() > most_leap + room) return null;
        const high = @abs(gap.up()) + 0.1;
        const leaps: settings_mod.Leaps = .{ .far = @min(gap.across(), most_leap), .up = high, .drop = high };
        var arena: std.heap.ArenaAllocator = .init(self.navigation.agents.searchers[0].allocator);
        defer arena.deinit();
        const settings = &view.mesh.settings;
        var best: ?Reason.Taken = null;
        var nearest_off = std.math.inf(f32);
        for ([2][3]f32{ gap.from, gap.to }) |place| {
            self.looked += looked_a_tile;
            const links = try self.navigation.grounds.linksWith(arena.allocator(), &self.navigation.sources, self.pool, view.ground, .{ settings.tileOf(place[0]), settings.tileOf(place[2]) }, leaps);
            for (links) |*link| for ([2]bool{ false, true }) |backwards| {
                if (backwards and !link.both) continue;
                const ends = [2][3]f32{ link.start(backwards), link.end(backwards) };
                const off = search.flatDistance(ends[0], gap.from) + search.flatDistance(ends[1], gap.to);
                if (off >= nearest_off) continue;
                for (ends, sides) |end, side| {
                    if (!isAmong(view.mesh, end, side)) break;
                } else {
                    nearest_off = off;
                    best = self.taken(link, backwards);
                }
            };
        }
        return best;
    }

    fn isAmong(mesh: *const Mesh, place: [3]f32, list: []const search.Reached) bool {
        const spot = mesh.nearest(place, .{ 0.3, 0.3, 0.3 }) orelse return false;
        for (list) |*one| if (one.ref.eql(spot.ref)) return true;
        return false;
    }

    /// Every polygon within `reach` metres of walking from any of `starts`.
    fn reached(self: *Questions, view: *const View, starts: *const search.Target, reach: f32) Allocator.Error!std.ArrayList(search.Reached) {
        const searcher = &self.navigation.agents.searchers[0];
        var list: std.ArrayList(search.Reached) = .empty;
        errdefer list.deinit(searcher.allocator);
        while (true) {
            list.clearRetainingCapacity();
            try searcher.flood(view.mesh, &view.filter, starts, reach, .{ .visits = 16384, .tiles = 64 }, &list);
            self.looked += list.items.len;
            if (try self.renew(view, searcher)) continue;
            if (searcher.wanted.items.len == 0) return list;
            if (try self.ensure(view.ground, searcher.wanted.items) == 0) return list;
        }
    }

    /// Whether `reached` just now came to the end of the ground everywhere.
    fn sawAll(self: *const Questions) bool {
        const searcher = &self.navigation.agents.searchers[0];
        return !searcher.trial.short and searcher.wanted.items.len == 0;
    }

    /// The same round a place, for who wanders there: without the lid of a chest,
    /// which leads nowhere.
    fn reachedRound(self: *Questions, view: *const View, starts: *const search.Target, reach: f32) Allocator.Error!std.ArrayList(search.Reached) {
        if (starts.count > 0) {
            const allocator = self.navigation.agents.searchers[0].allocator;
            var nearest_piece = try self.reached(view, &.{ .spot = starts.spot }, reach);
            defer nearest_piece.deinit(allocator);
            if (self.sawAll() and !holdsOther(nearest_piece.items, starts)) {
                var others = try self.reached(view, &starts.rest(), reach);
                if (squareMetresOf(view.mesh, others.items) > squareMetresOf(view.mesh, nearest_piece.items)) return others;
                others.deinit(allocator);
            }
        }
        return self.reached(view, starts, reach);
    }

    // ─── Spots ───────────────────────────────────────────────────────────────

    /// A place that is no more than `radius` metres of walking away, each as
    /// likely as the next. `draws` are three numbers from 0 to below 1.
    pub fn random(self: *Questions, who: *const Who, place: Place, radius: f32, draws: [3]f32) Allocator.Error!?Found {
        const view = try self.viewFor(who);
        const feet = self.feetOf(place) orelse return null;
        const starts = try self.targetAt(&view, place, feet, 2, reach_up, view.filter.areas()) orelse return null;
        const reach = @min(@max(radius, 0), 500);
        const allocator = self.navigation.agents.searchers[0].allocator;
        var list = try self.reachedRound(&view, &starts, reach);
        defer list.deinit(allocator);
        const total = squareMetresOf(view.mesh, list.items);
        if (!(total > 0)) return null;
        var wanted = @min(@max(draws[0], 0), 1) * total;
        const chosen = for (list.items) |*one| {
            const area = view.mesh.squareMetresOf(one.ref);
            if (wanted < area) break one;
            wanted -= area;
        } else &list.items[list.items.len - 1];
        const inside = pointIn(view.mesh, chosen.ref, draws[1], draws[2]);
        // No farther into it than the way there leaves.
        const off = search.distance(chosen.point, inside);
        const share = if (off > 0) @min(1, @max(reach - chosen.metres, 0) / off) else 1;
        var point: [3]f32 = undefined;
        for (&point, chosen.point, inside) |*lane, begins, ends| lane.* = begins + (ends - begins) * share;
        const on = view.mesh.closestIn(chosen.ref, point) orelse point;
        return .{ .place = self.inWorld(on), .metres = chosen.metres + off * share };
    }

    /// The best of the spots round `place` for which a wish is true.
    pub fn bestSpot(self: *Questions, who: *const Who, place: Place, wish: *const Wish, eyes: ?Eyes) Allocator.Error!?Found {
        const view = try self.viewFor(who);
        const feet = self.feetOf(place) orelse return null;
        const starts = try self.targetAt(&view, place, feet, 2, reach_up, view.filter.areas()) orelse return null;
        const allocator = self.navigation.agents.searchers[0].allocator;
        const reach = @min(@max(wish.radius, 0.5), 200);
        var list = try self.reachedRound(&view, &starts, reach);
        defer list.deinit(allocator);

        const about: Place = wish.sees orelse if (wish.hidden_from.len > 0) wish.hidden_from[0] else place;
        const middle = self.feetOf(about) orelse return null;
        var others: std.ArrayList([3]f32) = .empty;
        defer others.deinit(allocator);
        if (wish.apart > 0) try self.collectOthers(allocator, who.entity, &others);

        var spots: std.ArrayList(Candidate) = .empty;
        defer spots.deinit(allocator);
        // Points of one grid over the whole level: the same spots whoever asks.
        const spacing = @max(@ceil(reach / 24) * 0.5, 0.5);
        for (list.items) |*one| {
            if (spots.items.len >= most_spots) break;
            try self.collect(allocator, &view, one, wish, spacing, reach, middle, others.items, &spots);
        }
        std.mem.sort(Candidate, spots.items, {}, Candidate.before);

        var lines: u32 = 0;
        for (spots.items) |*spot| {
            const seen = try self.passes(spot.point, &view, place, wish, eyes, &lines);
            if (seen) return .{ .place = self.inWorld(spot.point), .metres = spot.metres };
            if (lines >= most_lines) return null;
        }
        return null;
    }

    const Candidate = struct {
        point: [3]f32,
        metres: f32,
        score: f32,

        fn before(_: void, left: Candidate, right: Candidate) bool {
            if (left.score != right.score) return left.score < right.score;
            if (left.point[2] != right.point[2]) return left.point[2] < right.point[2];
            if (left.point[0] != right.point[0]) return left.point[0] < right.point[0];
            return left.point[1] < right.point[1];
        }
    };

    /// The spots of a polygon that are where the wish wants one.
    fn collect(self: *const Questions, allocator: Allocator, view: *const View, one: *const search.Reached, wish: *const Wish, spacing: f32, reach: f32, middle: [3]f32, others: []const [3]f32, spots: *std.ArrayList(Candidate)) Allocator.Error!void {
        _ = self;
        var buffer: [tile_mod.max_corners][3]f32 = undefined;
        const corners = view.mesh.cornersOf(one.ref, &buffer);
        if (corners.len == 0) return;
        var low = [2]f32{ corners[0][0], corners[0][2] };
        var high = low;
        for (corners) |corner| {
            low = .{ @min(low[0], corner[0]), @min(low[1], corner[2]) };
            high = .{ @max(high[0], corner[0]), @max(high[1], corner[2]) };
        }
        var row = @ceil(low[1] / spacing);
        while (row * spacing < high[1]) : (row += 1) {
            var column = @ceil(low[0] / spacing);
            while (column * spacing < high[0]) : (column += 1) {
                const over = [3]f32{ column * spacing, one.point[1], row * spacing };
                if (!view.mesh.contains(one.ref, over)) continue;
                const point = view.mesh.closestIn(one.ref, over) orelse continue;
                const metres = one.metres + search.distance(one.point, point);
                if (metres > reach) continue;
                // Close together near by and farther apart far off, or those near
                // by would be all there is time for.
                const stride: f32 = if (metres <= spacing * 8) 1 else if (metres <= spacing * 20) 2 else 4;
                if (@mod(row, stride) != 0 or @mod(column, stride) != 0) continue;
                const off = search.distance(point, middle);
                if (off < wish.range[0] or off > wish.range[1]) continue;
                for (others) |other| {
                    if (search.distance(point, other) < wish.apart) break;
                } else {
                    if (spots.items.len >= most_spots) return;
                    try spots.append(allocator, .{ .point = point, .metres = metres, .score = switch (wish.prefer) {
                        .near => metres,
                        .far => -off,
                        .close => off,
                    } });
                }
            }
        }
    }

    /// Where the other agents stand and where they go.
    fn collectOthers(self: *const Questions, allocator: Allocator, own: ?Entity, others: *std.ArrayList([3]f32)) Allocator.Error!void {
        for (self.world.entitiesWith(components.NavAgent)) |entity| {
            if (own != null and own.? == entity) continue;
            const agent = self.world.getComponent(entity, components.NavAgent) orelse continue;
            if (!agent.enabled) continue;
            if (self.feetOf(.{ .entity = entity })) |feet| try others.append(allocator, feet);
            const points = agent.path();
            if (agent.target != world_mod.null_entity or agent.next_point >= points.len) continue;
            const point = points[agent.next_point].position;
            if (self.feetOf(.{ .point = .{ point[0], point[1], point[2] } })) |goal| try others.append(allocator, goal);
        }
    }

    /// Whether what a wish says about who sees whom is true at a spot.
    fn passes(self: *const Questions, spot: [3]f32, view: *const View, asker: Place, wish: *const Wish, eyes: ?Eyes, lines: *u32) Allocator.Error!bool {
        if (wish.hidden_from.len == 0 and wish.sees == null) return true;
        const look = eyes orelse return false;
        const height = view.size.height;
        const stands = self.inWorld(spot);
        const head = [3]f32{ stands[0], stands[1] + height * 0.9, stands[2] };
        const chest = [3]f32{ stands[0], stands[1] + height * 0.5, stands[2] };
        const own: Entity = if (asker == .entity) asker.entity else world_mod.null_entity;
        if (wish.sees) |seen| {
            const eye = self.eyeOf(seen, height) orelse return false;
            lines.* += 1;
            if (!look.clear(look.context, head, eye, &.{ own, entityOf(seen) })) return false;
        }
        for (wish.hidden_from) |other| {
            const eye = self.eyeOf(other, height) orelse continue;
            for ([2][3]f32{ head, chest }) |part| {
                lines.* += 1;
                if (look.clear(look.context, eye, part, &.{ own, entityOf(other) })) return false;
            }
        }
        return true;
    }
};

fn entityOf(place: Place) Entity {
    return switch (place) {
        .point => world_mod.null_entity,
        .entity => |entity| entity,
    };
}

/// Whether an end of a place that is not its first is in a piece of the ground.
fn holdsOther(piece: []const search.Reached, ends: *const search.Target) bool {
    for (ends.others[0..ends.count]) |*other| for (piece) |*one| if (one.ref.eql(other.spot.ref)) return true;
    return false;
}

fn squareMetresOf(mesh: *const Mesh, list: []const search.Reached) f32 {
    var total: f32 = 0;
    for (list) |*one| total += mesh.squareMetresOf(one.ref);
    return total;
}

/// A point in a polygon, each as likely as the next.
fn pointIn(mesh: *const Mesh, ref: mesh_mod.Ref, draw: f32, other_draw: f32) [3]f32 {
    var buffer: [tile_mod.max_corners][3]f32 = undefined;
    const corners = mesh.cornersOf(ref, &buffer);
    var wanted = @min(@max(draw, 0), 1) * mesh.squareMetresOf(ref);
    var point = corners[0];
    for (corners[1 .. corners.len - 1], corners[2..], 0..) |one, other, index| {
        const area = mesh_mod.squareMetres(corners[0], one, other);
        if (wanted > area and index + 3 < corners.len) {
            wanted -= area;
            continue;
        }
        // Across the triangle by the root, so that its narrow end gets no more than its share.
        const away = @sqrt(if (area > 0) @min(wanted / area, 1) else 0);
        const along = @min(@max(other_draw, 0), 1);
        for (&point, corners[0], one, other) |*lane, apex, left, right| lane.* = apex + (left + (right - left) * along - apex) * away;
        break;
    }
    return point;
}

test {
    _ = @import("questions_tests.zig");
}
