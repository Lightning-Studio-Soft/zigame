//! **`nav_report` and `nav_route`** (docs/NAVIGATION.md → "Seeing it"): what of
//! a level can be walked on and how its agents do, and the way from one place
//! to another or why there is none.
//!
//! Both look on: they ask a navigation of their own (`nav_ops.ask`), so a game
//! plays on as if nobody had asked.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const nav_ops = @import("nav_ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const components = @import("../components/mod.zig");
const navmesh = @import("../nav/navmesh.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Entity = api.Entity;
const NavAgent = components.NavAgent;
const Errand = navmesh.errand.Errand;
const Questions = navmesh.questions.Questions;
const Place = navmesh.questions.Place;
const Who = navmesh.questions.Who;
const Turn = navmesh.questions.Turn;
const Stretch = navmesh.map.Stretch;
const Mark = navmesh.map.Mark;

/// Tiles a side of the biggest square one report looks at.
const most_side = 40;
/// Reasons looked for in one report, and the polygons looked at for them, about
/// a tenth of a second: each costs far more than a way does. The others are
/// counted, and whoever is asked about by name is told all.
const most_reasons = 24;
const most_looked = 120_000;
/// Agents whose ways a map shows, and corners of one way.
const most_ways = 64;
const most_corners = 512;
/// Metres round a way that a map shows.
const margin = 3;

fn fail(comptime what: []const u8, detail: []const u8, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

fn isSane(place: [3]f32) bool {
    for (place) |lane| if (!(@abs(lane) <= navmesh.settings.max_coordinate)) return false;
    return true;
}

// ─── The report ────────────────────────────────────────────────────────────

/// One size of agent: its mesh and the part of it that is looked at.
const Look = struct {
    view: Questions.View,
    part: navmesh.islands.Part = .{ 0, 0, -1, -1 },
    /// Its corners in the world, x and z.
    low: [2]f32 = .{ 0, 0 },
    high: [2]f32 = .{ 0, 0 },
    islands: navmesh.islands.Islands = .{},
    agents: u32 = 0,
    /// The sum of where they stand.
    middle: [2]f64 = .{ 0, 0 },
};

/// `nav_report`.
pub fn report(session: *Session, allocator: Allocator, request: api.NavReportRequest) api.Error!api.NavReport {
    const world = &session.world;
    if (request.entity) |entity| try expectAgent(session, "nav_report", entity);
    if (request.near) |place| if (!isSane(place)) return fail("nav_report", "near is no place in the world", error.InvalidField);
    if (!(request.reach >= 1 and request.reach <= 500)) return fail("nav_report", "reach is from 1 to 500 metres", error.InvalidField);

    const arena_state = try api.newArena(allocator);
    errdefer api.freeArena(arena_state);
    const arena = arena_state.allocator();
    const playing = session.play_state != .stopped;
    // The voxel worlds and height maps of a session nothing has pumped yet.
    if (!playing) procgen_ops.sync(session);
    var ask = nav_ops.ask(session, true) catch |err| return fail("nav_report", @errorName(err), error.OutOfMemory);

    // A mesh for each size of agent.
    var looks: std.ArrayList(Look) = .empty;
    const everybody = world.entitiesWith(NavAgent);
    const agents = if (request.entity) |*entity| entity[0..1] else everybody;
    const mesh_of = try arena.alloc(u32, agents.len);
    for (agents, mesh_of) |entity, *number| {
        const view = try ask.viewFor(&.{ .entity = entity });
        number.* = for (looks.items, 0..) |*look, index| {
            if (look.view.ground == view.ground) break @intCast(index);
        } else new: {
            try looks.append(arena, .{ .view = view });
            break :new @intCast(looks.items.len - 1);
        };
        const look = &looks.items[number.*];
        const place = ask.placeOf(.{ .entity = entity }) orelse continue;
        look.agents += 1;
        for (&look.middle, seen(ask.reader.lay, place)) |*sum, lane| sum.* += lane;
    }
    if (looks.items.len == 0) try looks.append(arena, .{ .view = try ask.viewFor(&.{}) });

    var result: api.NavReport = .{ .arena = arena_state, .playing = playing, .agent_count = @intCast(everybody.len) };
    for (looks.items) |*look| if (try cover(&ask, look, &request)) {
        result.cut = true;
    };
    for (looks.items) |*look| look.islands = try navmesh.islands.find(arena, look.view.mesh, look.part);

    const rows = try arena.alloc(api.NavAgentRow, agents.len);
    var stretches: std.ArrayList(Stretch) = .empty;
    var marks: std.ArrayList(Mark) = .empty;
    var teller: Teller = .{ .session = session, .ask = &ask, .arena = arena, .playing = playing, .full = request.entity != null, .stretches = &stretches, .marks = &marks };
    // One goal far off can take all the ground there is to build: those come last.
    for ([_]bool{ false, true }) |far| for (agents, mesh_of, rows, 0..) |entity, number, *row, index| {
        const look = &looks.items[number];
        if (teller.goesFar(entity, look) != far) continue;
        // The map shows one mesh: the first.
        teller.draws = request.map.out != null and number == 0 and index < most_ways;
        row.* = try teller.tell(entity, look);
        row.mesh = number + 1;
        result.unexplained += @intFromBool(row.unexplained);
        const state = for (api.nav_states, 0..) |name, at| {
            if (name.ptr == row.state.ptr) break at;
        } else unreachable;
        result.states[state] += 1;
    };
    std.mem.sort(api.NavAgentRow, rows, {}, worseFirst);
    result.agents = rows;

    const meshes = try arena.alloc(api.NavMeshRow, looks.items.len);
    for (looks.items, meshes) |*look, *row| row.* = try meshRow(arena, &ask, look);
    result.meshes = meshes;
    const time = &session.nav.time;
    result.mean_ms = time.mean();
    result.worst_ms = @as(f64, @floatFromInt(time.worst_ns)) / 1e6;
    result.ticks = time.ticks;
    if (request.map.out != null) result.map = try drawMap("nav_report", session, arena, &ask, &looks.items[0].view, &request.map, looks.items[0].low, looks.items[0].high, stretches.items, marks.items);
    return result;
}

/// Those who can't get there first, of them those with a reason, and then as the
/// level has them.
fn worseFirst(_: void, left: api.NavAgentRow, right: api.NavAgentRow) bool {
    if (left.trouble != right.trouble) return left.trouble;
    if (left.unexplained != right.unexplained) return right.unexplained;
    return left.entity < right.entity;
}

/// Have the ground built that a report is about. Answers whether the level
/// goes on past it.
fn cover(ask: *Questions, look: *Look, request: *const api.NavReportRequest) api.Error!bool {
    const mask = ask.navigation.grounds.at(look.view.ground).mask;
    const lay = ask.reader.lay;
    const side = look.view.mesh.settings.tileSize() * most_side;
    var cut = false;
    if (request.near) |place| {
        const reach = @min(request.reach, side * 0.5);
        const middle = seen(lay, place);
        cut = reach < request.reach;
        look.low = .{ middle[0] - reach, middle[1] - reach };
        look.high = .{ middle[0] + reach, middle[1] + reach };
    } else {
        const box = ask.navigation.sources.extent(mask) orelse return false;
        look.low = seen(lay, lay.off(box.min));
        look.high = seen(lay, lay.off(box.max));
        for (&look.low, &look.high, look.middle, 0..) |*low, *high, sum, lane| {
            // A tile has all storeys in it, however high a side view goes.
            if (high.* - low.* <= side or (lay.flat and lane == 1)) continue;
            cut = true;
            // Round its agents, or the middle of it without any.
            const middle: f32 = if (look.agents > 0) @floatCast(sum / @as(f64, @floatFromInt(look.agents))) else (low.* + high.*) * 0.5;
            low.* = @max(low.*, @min(middle - side * 0.5, high.* - side));
            high.* = low.* + side;
        }
        // Somebody on top of it has a head too.
        if (lay.flat) {
            look.low = .{ look.low[0] - 0.5, look.low[1] - 0.5 };
            look.high = .{ look.high[0] + 0.5, look.high[1] + look.view.size.height + 0.5 };
        }
    }
    look.part = try ask.cover(&look.view, look.low, look.high);
    return cut or ask.left == 0;
}

fn meshRow(arena: Allocator, ask: *const Questions, look: *const Look) Allocator.Error!api.NavMeshRow {
    const mesh = look.view.mesh;
    const size = &mesh.settings.size;
    const lay = ask.reader.lay;
    // The ground of a side view counts as a metre deep.
    const share = if (lay.flat) 1 / mesh.settings.sideDepth() else 1;
    var row: api.NavMeshRow = .{
        .radius = size.radius,
        .height = size.height,
        .step_height = size.step,
        .max_slope_deg = size.max_slope_deg,
        .agents = look.agents,
        .tiles = 0,
        .polygons = 0,
        .square_metres = 0,
        .bytes = mesh.memory(),
        .links = @splat(0),
        .islands = &.{},
        .island_count = @intCast(look.islands.list.len),
    };
    const part = &look.part;
    for (mesh.slots.items) |*slot| {
        if (slot.used and slot.tile.x >= part[0] and slot.tile.z >= part[1] and slot.tile.x <= part[2] and slot.tile.z <= part[3]) row.tiles += 1;
    }
    var links = mesh.links();
    while (links.next()) |link| {
        const at = seen(lay, lay.off(link.from));
        if (at[0] >= look.low[0] and at[1] >= look.low[1] and at[0] <= look.high[0] and at[1] <= look.high[1]) row.links[@backingInt(link.kind)] += 1;
    }
    const islands = try arena.alloc(api.NavIslandRow, @min(look.islands.list.len, api.max_nav_islands));
    for (look.islands.list, 0..) |*island, index| {
        row.polygons += island.polygons;
        row.square_metres += island.square_metres * share;
        if (index < islands.len) islands[index] = .{
            .square_metres = island.square_metres * share,
            .place = lay.off(island.place),
            .low = lay.off(island.low),
            .high = lay.off(island.high),
            .links = island.links,
        };
    }
    row.islands = islands;
    return row;
}

/// What a map shows of a place: x and z from above, x and y of a side view.
fn seen(lay: navmesh.lay.Lay, place: [3]f32) [2]f32 {
    return .{ place[0], place[if (lay.flat) 1 else 2] };
}

/// Tells how one agent after another does.
const Teller = struct {
    session: *Session,
    ask: *Questions,
    arena: Allocator,
    playing: bool,
    /// Every place an agent was given, not only those it can't reach.
    full: bool,
    draws: bool = false,
    stretches: *std.ArrayList(Stretch),
    marks: *std.ArrayList(Mark),
    reasons: u32 = 0,
    looked: u64 = 0,

    const state_ready = api.nav_states[6];
    const state_cut_off = api.nav_states[7];

    fn goesFar(self: *const Teller, entity: Entity, look: *const Look) bool {
        const agent = self.session.world.getComponent(entity, NavAgent).?;
        const errand: Errand = .of(&self.session.world, entity, agent);
        var legs: [Errand.max_legs]Errand.Leg = undefined;
        for (errand.legs(entity, agent.next_point, &legs)) |*leg| if (self.ask.isFar(&look.view, leg.from, leg.to)) return true;
        return false;
    }

    fn tell(self: *Teller, entity: Entity, look: *const Look) api.Error!api.NavAgentRow {
        const session = self.session;
        const world = &session.world;
        const agent = world.getComponent(entity, NavAgent).?;
        const who: Who = .{ .entity = entity };
        const errand: Errand = .of(world, entity, agent);
        const spot = try self.ask.standsOn(&look.view, .{ .entity = entity }, navmesh.walker.reachOf(look.view.size.radius, 0));
        const reach = navmesh.walker.reachOf(look.view.size.radius, agent.stop_distance);
        const feet = self.ask.placeOf(.{ .entity = entity }) orelse [3]f32{ 0, 0, 0 };
        var row: api.NavAgentRow = .{
            .entity = entity,
            .name = try self.arena.dupe(u8, world.getName(entity) orelse ""),
            .state = api.nav_states[0],
            .why = "",
            .place = feet,
            .island = if (spot) |found| look.islands.of(found.ref) else 0,
        };
        const walker = if (self.playing) session.nav.agents.walkerOf(entity) else null;
        const lost = "it is not on walkable ground, and there is none near it";
        var facing: [2]f32 = .{ 0, 0 };
        if (walker) |own| {
            row.state = api.nav_states[@backingInt(own.state)];
            row.why = navmesh.words.holdup(own.holdup);
            row.left = own.toGo();
            facing = own.facing;
            if (own.goal) |goal| row.goal = self.ask.reader.lay.off(goal.place);
        }
        if (spot == null) row.why = lost;
        // Where it is to go, and whether it gets there.
        var legs: [Errand.max_legs]Errand.Leg = undefined;
        const ways = errand.legs(entity, agent.next_point, &legs);
        const looks = !self.playing or self.full or self.draws;
        var places: std.ArrayList(api.NavPlaceRow) = .empty;
        const turns = try self.arena.alloc(Turn, if (looks and ways.len > 0) most_corners else 0);
        if (looks) for (ways, 0..) |*leg, index| {
            // While it plays a map shows the way it is on, and no more.
            if (index > 0 and self.playing and !self.full) break;
            const way = try self.ask.route(&who, leg.from, leg.to, reach, turns);
            const reached = way.outcome == .found;
            // What it walks in stretches is not cut off because this can't see to its end.
            const beyond = !reached and way.short and way.far;
            const goal = self.ask.placeOf(leg.to) orelse continue;
            if (self.draws) try self.draw(&way, goal);
            if (index == 0 and row.goal == null) {
                row.goal = goal;
                row.left = way.metres + if (beyond) navmesh.search.distance(way.end, goal) else 0;
            }
            if (reached and !self.full) continue;
            const why = if (reached) "" else try self.reasonFor(&who, leg.from, leg.to, reach, beyond);
            try places.append(self.arena, .{ .place = goal, .reached = reached, .metres = way.metres, .why = why });
            if (why.ptr == navmesh.words.too_far.ptr) continue;
            if (!reached and row.why.len == 0) row.why = why;
        };
        row.places = places.items;
        const halted = navmesh.errand.paceOf(errand.speed orelse agent.speed) == 0;
        if (walker) |own| {
            if (own.holdup == .halted and !halted) row.why = navmesh.words.speaks;
            // It knows that there is no way; this says why.
            if (own.holdup == .no_way and spot != null) {
                if (row.places.len > 0 and row.places[0].why.len > 0) {
                    if (row.places[0].why.ptr != navmesh.words.too_far.ptr) row.why = row.places[0].why;
                } else if (own.goal) |goal| {
                    const to: Place = if (errand.follows) |target| .{ .entity = target } else .{ .point = self.ask.reader.lay.off(goal.place) };
                    row.why = try self.reasonFor(&who, .{ .entity = entity }, to, reach, false);
                }
            }
            row.trouble = own.state == .stuck or switch (own.holdup) {
                .off_ground, .no_way, .blocked => true,
                .none, .ground, .doorway, .waiting, .halted => false,
            };
        } else {
            row.trouble = row.why.len > 0;
            if (ways.len > 0) row.state = if (row.trouble) state_cut_off else state_ready;
            if (halted and ways.len > 0 and !row.trouble) row.why = navmesh.words.holdup(.halted);
        }
        // Who is asked about by name was told all that can be said.
        row.unexplained = !self.full and row.why.ptr == navmesh.words.no_way.ptr;
        if (self.draws) try self.marks.append(self.arena, .{
            .place = self.ask.reader.lay.on(feet),
            .facing = facing,
            .radius = look.view.size.radius,
            .height = look.view.size.height,
            .kind = if (row.trouble) .hindered else .agent,
        });
        return row;
    }

    fn reasonFor(self: *Teller, who: *const Who, from: Place, to: Place, reach: f32, beyond: bool) api.Error![]const u8 {
        if (!self.full and (self.reasons >= most_reasons or self.looked >= most_looked)) return if (beyond) navmesh.words.too_far else navmesh.words.no_way;
        self.reasons += 1;
        const before = self.ask.looked;
        defer self.looked += self.ask.looked - before;
        return sayWhy(self.ask, self.arena, who, from, to, reach, beyond);
    }

    fn draw(self: *Teller, way: *const navmesh.questions.Route, goal: [3]f32) Allocator.Error!void {
        try addStretches(self.arena, self.ask, way, self.stretches);
        try self.marks.append(self.arena, .{ .place = self.ask.reader.lay.on(goal), .radius = 0.25, .kind = .goal });
    }
};

/// Why no way leads there, in a sentence. `beyond` when it is longer than one
/// question can look at.
fn sayWhy(ask: *Questions, arena: Allocator, who: *const Who, from: Place, to: Place, reach: f32, beyond: bool) Allocator.Error![]const u8 {
    const why = try ask.whyNot(who, from, to, reach);
    if (beyond and why == .unknown) return navmesh.words.too_far;
    const view = try ask.viewFor(who);
    var out: std.Io.Writer.Allocating = .init(arena);
    navmesh.words.reason(&out.writer, &why, &view.size, &view.filter.abilities) catch return error.OutOfMemory;
    return out.written();
}

/// The parts of a way, in the places of the mesh, for a map.
fn addStretches(arena: Allocator, ask: *const Questions, way: *const navmesh.questions.Route, list: *std.ArrayList(Stretch)) Allocator.Error!void {
    if (way.outcome == .nowhere) return;
    const lay = ask.reader.lay;
    const mesh = &ask.navigation.grounds.at(way.ground).mesh;
    var at = lay.on(way.start);
    for (way.turns) |*turn| {
        const corner = lay.on(turn.point);
        try list.append(arena, .{ .from = at, .to = corner });
        at = corner;
        const link = mesh.linkOf(turn.link) orelse continue;
        const end = link.end(turn.backwards);
        try list.append(arena, .{ .from = at, .to = end, .leaves = true });
        at = end;
    }
}

// ─── The way ───────────────────────────────────────────────────────────────

/// `nav_route`.
pub fn route(session: *Session, allocator: Allocator, request: api.NavRouteRequest) api.Error!api.NavRoute {
    const world = &session.world;
    if (request.entity) |entity| if (!world.isAlive(entity)) return fail("nav_route", "no such entity", error.NotFound);
    if (request.target) |entity| if (!world.isAlive(entity)) return fail("nav_route", "no such target", error.NotFound);
    if ((request.to == null) == (request.target == null)) return fail("nav_route", "say where it goes: to (a place) or target (an entity), one of the two", error.InvalidField);
    if (request.from == null and request.entity == null) return fail("nav_route", "say where it begins: from (a place) or entity (who walks)", error.InvalidField);
    inline for (.{ request.from, request.to }) |given| if (given) |place| if (!isSane(place)) return fail("nav_route", "from and to are places in the world", error.InvalidField);
    const lengths = [_]?f32{ request.radius, request.height, request.jump_far, request.jump_up, request.drop, request.within };
    for (lengths) |given| if (given) |metres| if (!(metres >= 0 and metres <= 1000)) return fail("nav_route", "radius, height, jump_far, jump_up, drop and within are metres, from 0 up", error.InvalidField);

    const arena_state = try api.newArena(allocator);
    errdefer api.freeArena(arena_state);
    const arena = arena_state.allocator();
    if (session.play_state == .stopped) procgen_ops.sync(session);
    var ask = nav_ops.ask(session, true) catch |err| return fail("nav_route", @errorName(err), error.OutOfMemory);

    const who: Who = .{
        .entity = request.entity,
        .radius = request.radius,
        .height = request.height,
        .jump_far = request.jump_far,
        .jump_up = request.jump_up,
        .drop = request.drop,
    };
    const from: Place = if (request.from) |place| .{ .point = place } else .{ .entity = request.entity.? };
    const to: Place = if (request.to) |place| .{ .point = place } else .{ .entity = request.target.? };
    const way = try ask.route(&who, from, to, request.within, try arena.alloc(Turn, most_corners));
    const mesh = &ask.navigation.grounds.at(way.ground).mesh;
    var result: api.NavRoute = .{ .arena = arena_state, .reached = way.outcome == .found, .metres = way.metres };
    if (way.outcome != .nowhere) {
        result.from = way.start;
        result.to = way.end;
    }
    var corners: std.ArrayList(api.NavCorner) = .empty;
    for (way.turns) |*turn| {
        try corners.append(arena, .{ .place = turn.point, .how = "walk" });
        const link = mesh.linkOf(turn.link) orelse continue;
        try corners.append(arena, .{ .place = ask.reader.lay.off(link.end(turn.backwards)), .how = api.nav_link_kinds[@backingInt(link.kindOf(turn.backwards))] });
    }
    result.corners = corners.items;
    if (!result.reached) result.why = try sayWhy(&ask, arena, &who, from, to, request.within, way.short and way.far);
    if (request.map.out != null) {
        const view = try ask.viewFor(&who);
        const lay = ask.reader.lay;
        var stretches: std.ArrayList(Stretch) = .empty;
        try addStretches(arena, &ask, &way, &stretches);
        const start = ask.placeOf(from) orelse way.start;
        const goal = ask.placeOf(to) orelse way.end;
        const marks = [_]Mark{
            .{ .place = lay.on(goal), .radius = 0.25, .kind = .goal },
            .{ .place = lay.on(start), .radius = view.size.radius, .height = view.size.height, .kind = if (result.reached) .agent else .hindered },
        };
        var low = seen(lay, start);
        var high = low;
        for (corners.items) |*corner| reachTo(&low, &high, seen(lay, corner.place));
        reachTo(&low, &high, seen(lay, goal));
        low = .{ low[0] - margin, low[1] - margin };
        high = .{ high[0] + margin, high[1] + margin };
        _ = try ask.cover(&view, low, high);
        result.map = try drawMap("nav_route", session, arena, &ask, &view, &request.map, low, high, stretches.items, &marks);
    }
    return result;
}

fn reachTo(low: *[2]f32, high: *[2]f32, place: [2]f32) void {
    for (low, high, place) |*least, *most, lane| {
        least.* = @min(least.*, lane);
        most.* = @max(most.*, lane);
    }
}

// ─── The map ───────────────────────────────────────────────────────────────

/// Draw the ground between two corners (as `seen`) into a file.
fn drawMap(comptime what: []const u8, session: *Session, arena: Allocator, ask: *const Questions, view: *const Questions.View, request: *const api.NavMapRequest, low: [2]f32, high: [2]f32, stretches: []const Stretch, marks: []const Mark) api.Error!api.NavMap {
    const out = request.out.?;
    const outside = request.allow_outside_project and std.fs.path.isAbsolute(out);
    if (!outside and !std.ascii.endsWithIgnoreCase(out, ".png")) return fail(what ++ ": the map's path must end in .png", out, error.InvalidField);
    const absolute = if (outside) try session.allocator.dupe(u8, out) else try session.resolveInside(out);
    defer session.allocator.free(absolute);
    const lay = ask.reader.lay;
    const origin = lay.origin;
    var sheet: navmesh.map.Sheet = .{
        .low = .{ low[0] + origin[0], low[1] + origin[2] },
        .high = .{ high[0] + origin[0], high[1] + origin[2] },
        .stretches = stretches,
        .marks = marks,
    };
    if (lay.flat) {
        sheet.from_the_side = true;
        sheet.low[1] = low[1] + origin[1];
        sheet.high[1] = high[1] + origin[1];
    } else if (request.floor) |floor| {
        // A person's eyes are above the floor and the next storey's are not.
        sheet.from = floor + origin[1] - 1;
        sheet.to = floor + origin[1] + view.size.height;
    }
    var picture = try navmesh.map.draw(session.allocator, view.mesh, &sheet);
    defer picture.deinit();
    const encoded = picture.encode() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(what ++ ": draw the map", @errorName(err), error.RenderFailed),
    };
    defer session.allocator.free(encoded);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(absolute)) |dir| {
        cwd.createDirPath(session.io, dir) catch |err| return fail(what ++ ": create the map's folder", @errorName(err), error.IoFailed);
    }
    cwd.writeFile(session.io, .{ .sub_path = absolute, .data = encoded }) catch |err| return fail(what ++ ": write the map", @errorName(err), error.IoFailed);
    return .{
        .path = try arena.dupe(u8, out),
        .width = picture.width,
        .height = picture.height,
        .from_the_side = lay.flat,
        .upper_left = .{ low[0], if (lay.flat) high[1] else low[1] },
        .lower_right = .{ high[0], if (lay.flat) low[1] else high[1] },
    };
}

fn expectAgent(session: *const Session, comptime what: []const u8, entity: Entity) api.Error!void {
    if (!session.world.isAlive(entity)) return fail(what, "no such entity", error.NotFound);
    if (!session.world.hasComponent(entity, NavAgent)) return fail(what, "the entity has no NavAgent", error.InvalidComponent);
}

// ─── The vtable's doors ────────────────────────────────────────────────────

/// The `navReport` op: `Session.ops()` calls it through the vtable.
pub fn opNavReport(ctx: *anyopaque, allocator: Allocator, request: api.NavReportRequest) api.Error!api.NavReport {
    return report(@ptrCast(@alignCast(ctx)), allocator, request);
}

/// The `navRoute` op: `Session.ops()` calls it through the vtable.
pub fn opNavRoute(ctx: *anyopaque, allocator: Allocator, request: api.NavRouteRequest) api.Error!api.NavRoute {
    return route(@ptrCast(@alignCast(ctx)), allocator, request);
}
