//! `zigame.nav.*` beyond `find_path` (docs/NAVIGATION.md → "Asking"): send an
//! agent somewhere, hear how it does, and ask about the ground it walks on.
//!
//! A place is `{ x =, y =, z = }` or an entity. What a script asks while the
//! game plays is part of the game, so a replay and another machine are answered
//! alike; a read-only line (a watch, the agent's `eval`) only looks on.
//!
//! Whose way it is about comes from `opts.entity`, or from the entity the way
//! begins at: its size, what it can do and what ground costs it. `opts.radius`,
//! `height`, `jump_far`, `jump_up` and `drop` say otherwise.
const std = @import("std");
const zlua = @import("zlua");
const core = @import("../core.zig");
const bindings = @import("bindings.zig");
const ScriptRuntime = @import("runtime.zig").ScriptRuntime;

const Lua = zlua.Lua;
const Entity = core.ecs.Entity;
const NavAgent = core.components.NavAgent;
const questions = core.navmesh.questions;
const Place = questions.Place;
const Who = questions.Who;
const Questions = questions.Questions;
const Errand = core.navmesh.errand.Errand;

const raise = bindings.raise;
const refuseReadOnly = bindings.refuseReadOnly;
const entityArg = bindings.entityArg;
const vec3Arg = bindings.vec3Arg;
const tableNumber = bindings.tableNumber;
const tableString = bindings.tableString;

/// Corners of one way a script is given.
const most_corners = 256;
/// Those a spot can be hidden from.
const most_watchers = 16;
/// The largest number an option takes, in metres.
const most_metres = 10_000;

/// Put the functions on the table at the top of the stack.
pub fn install(lua: *Lua) void {
    bindings.setFn(lua, "go_to", goTo);
    bindings.setFn(lua, "stop", stop);
    bindings.setFn(lua, "state", state);
    bindings.setFn(lua, "nearest", nearest);
    bindings.setFn(lua, "route", route);
    bindings.setFn(lua, "distance", distance);
    bindings.setFn(lua, "can_reach", canReach);
    bindings.setFn(lua, "random", random);
    bindings.setFn(lua, "best_spot", bestSpot);
}

// ─── Arguments ─────────────────────────────────────────────────────────────

/// A place: `{ x =, y =, z = }`, an entity handle or an entity's id.
fn placeArg(self: *ScriptRuntime, lua: *Lua, index: i32) Place {
    const absolute = lua.absIndex(index);
    switch (lua.typeOf(absolute)) {
        .number => {},
        .table => {
            _ = lua.pushString("id");
            const kind = lua.getTableRaw(absolute);
            lua.pop(1);
            if (kind != .number) {
                const value = vec3Arg(lua, absolute);
                return .{ .point = .{ value[0], value[1], value[2] } };
            }
        },
        else => raise(lua, "expected a place, {{x=, y=, z=}} or an entity, got {s}", .{lua.typeNameIndex(absolute)}),
    }
    const entity = entityArg(lua, absolute);
    if (!self.world.isAlive(entity)) raise(lua, "no entity {d}", .{entity});
    return .{ .entity = entity };
}

/// The options table at `index`, or null without one.
fn optsArg(lua: *Lua, index: i32) ?i32 {
    if (lua.isNoneOrNil(index)) return null;
    if (lua.typeOf(index) != .table) raise(lua, "expected a table of options, got {s}", .{lua.typeNameIndex(index)});
    return lua.absIndex(index);
}

/// An option in metres.
fn metres(lua: *Lua, opts: ?i32, key: [:0]const u8) ?f32 {
    const value = tableNumber(lua, opts orelse return null, key) orelse return null;
    if (!(value >= 0 and value <= most_metres)) raise(lua, "{s} must be between 0 and {d} metres (got {d})", .{ key, most_metres, value });
    return @floatCast(value);
}

/// Whose way it is about: `opts.entity`, or whoever it begins at.
fn whoArg(self: *ScriptRuntime, lua: *Lua, opts: ?i32, begins: Place) Who {
    var who: Who = .{
        .entity = if (begins == .entity) begins.entity else null,
        .radius = metres(lua, opts, "radius") orelse 0,
        .height = metres(lua, opts, "height") orelse 0,
        .jump_far = metres(lua, opts, "jump_far"),
        .jump_up = metres(lua, opts, "jump_up"),
        .drop = metres(lua, opts, "drop"),
    };
    if (opts) |table| if (placeOption(self, lua, table, "entity")) |given| {
        if (given != .entity) raise(lua, "entity must be an entity", .{});
        who.entity = given.entity;
    };
    return who;
}

fn placeOption(self: *ScriptRuntime, lua: *Lua, table: i32, key: [:0]const u8) ?Place {
    const kind = lua.getField(table, key);
    defer lua.pop(1);
    return if (kind == .nil) null else placeArg(self, lua, -1);
}

/// The ground, ready to be asked.
fn ground(self: *ScriptRuntime, lua: *Lua) Questions {
    const hook = self.nav_hook orelse raise(lua, "zigame.nav needs a running level", .{});
    return hook.ask(hook.ctx, self.read_only) orelse raise(lua, "out of memory", .{});
}

fn agentArg(self: *ScriptRuntime, lua: *Lua, index: i32) Entity {
    const entity = entityArg(lua, index);
    if (!self.world.hasComponent(entity, NavAgent)) raise(lua, "entity {d} has no NavAgent: add one to send it anywhere", .{entity});
    return entity;
}

fn pushPlace(lua: *Lua, place: [3]f32) void {
    bindings.pushVec3(lua, core.math.vec3(place[0], place[1], place[2]));
}

fn outOfMemory(lua: *Lua) noreturn {
    raise(lua, "out of memory", .{});
}

// ─── Agents ────────────────────────────────────────────────────────────────

/// `zigame.nav.go_to(entity, place [, { speed =, stop_distance = }])`: send an
/// agent to a place, or have it follow an entity.
fn goTo(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.nav.go_to");
    const self = ScriptRuntime.fromState(lua);
    const entity = agentArg(self, lua, 1);
    const place = placeArg(self, lua, 2);
    const opts = optsArg(lua, 3);
    const speed = metres(lua, opts, "speed");
    const stop_distance = metres(lua, opts, "stop_distance");
    if (place == .point) for (place.point) |lane| if (!(@abs(lane) <= core.navmesh.settings.max_coordinate)) raise(lua, "zigame.nav.go_to: that is no place in the world", .{});
    const agent = self.world.getComponentMut(entity, NavAgent).?;
    switch (place) {
        .point => |point| agent.goTo(point),
        .entity => |target| {
            agent.target = target;
            if (self.nav_hook) |hook| hook.sent(hook.ctx, entity, target);
        },
    }
    agent.enabled = true;
    if (speed) |given| agent.speed = @min(given, 200);
    if (stop_distance) |given| agent.stop_distance = @min(given, 1000);
    return 0;
}

/// `zigame.nav.stop(entity)`: it stands still and forgets where it was going,
/// the points of a patrol included.
fn stop(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.nav.stop");
    const self = ScriptRuntime.fromState(lua);
    const entity = agentArg(self, lua, 1);
    const agent = self.world.getComponentMut(entity, NavAgent).?;
    agent.target = core.ecs.null_entity;
    agent.point_count = 0;
    agent.next_point = 0;
    // Without points of its own it would walk those of a Mover beside it.
    if (self.world.getComponent(entity, core.components.Mover)) |mover| {
        if (mover.enabled and mover.mode == .waypoints) self.world.getComponentMut(entity, core.components.Mover).?.enabled = false;
    }
    return 0;
}

/// `zigame.nav.state(entity)` -> `{ state =, why =, left =, goal =, link =,
/// next_point = }`, or nil without a `NavAgent`.
fn state(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const agent = self.world.getComponent(entity, NavAgent) orelse {
        lua.pushNil();
        return 1;
    };
    const walker = if (self.nav_hook) |hook| hook.walker(hook.ctx, entity) else null;
    lua.createTable(0, 6);
    const errand: Errand = .of(self.world, entity, agent);
    const waits = agent.enabled and (errand.follows != null or errand.points.len > 0);
    _ = lua.pushString(if (walker) |own| @tagName(own.state) else if (waits) "finding" else "idle");
    lua.setField(-2, "state");
    if (walker) |own| {
        if (own.holdup != .none) {
            _ = lua.pushString(@tagName(own.holdup));
            lua.setField(-2, "why");
        }
        if (own.goal) |goal| {
            // The level moves under a traveller; the walker's places do not.
            const lay: core.navmesh.lay.Lay = if (self.nav_hook) |hook| hook.lay(hook.ctx) else .{};
            pushPlace(lua, lay.off(goal.place));
            lua.setField(-2, "goal");
        }
        if (own.crossing) |crossing| {
            _ = lua.pushString(@tagName(crossing.kind));
            lua.setField(-2, "link");
        }
    }
    lua.pushNumber(if (walker) |own| own.toGo() else 0);
    lua.setField(-2, "left");
    if (errand.follows == null and errand.points.len > 0) {
        lua.pushInteger(@as(i64, agent.next_point) + 1);
        lua.setField(-2, "next_point");
    }
    return 1;
}

// ─── The ground ────────────────────────────────────────────────────────────

/// `zigame.nav.nearest(place [, opts])` -> the nearest `{ x, y, z }` to stand
/// on, or nil when none is within `opts.within` metres (4).
fn nearest(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const place = placeArg(self, lua, 1);
    const opts = optsArg(lua, 2);
    const who = whoArg(self, lua, opts, place);
    const within = metres(lua, opts, "within") orelse 4;
    var ask = ground(self, lua);
    const found = ask.nearest(&who, place, within) catch outOfMemory(lua);
    if (found) |spot| pushPlace(lua, spot) else lua.pushNil();
    return 1;
}

const Asked = struct {
    from: questions.Place,
    to: questions.Place,
    who: questions.Who,
    within: f32,
    ask: Questions,
};

/// `from, to [, opts]`, which every question about a way begins with.
fn askArgs(lua: *Lua) Asked {
    const self = ScriptRuntime.fromState(lua);
    const from = placeArg(self, lua, 1);
    const to = placeArg(self, lua, 2);
    const opts = optsArg(lua, 3);
    const who = whoArg(self, lua, opts, from);
    const within = metres(lua, opts, "within") orelse 2;
    return .{ .from = from, .to = to, .who = who, .within = within, .ask = ground(self, lua) };
}

const Way = struct {
    ask: Questions,
    route: questions.Route,
};

fn find(lua: *Lua, turns: []questions.Turn) Way {
    const asked = askArgs(lua);
    var way: Way = .{ .ask = asked.ask, .route = undefined };
    way.route = way.ask.route(&asked.who, asked.from, asked.to, asked.within, turns) catch outOfMemory(lua);
    return way;
}

/// `zigame.nav.route(from, to [, opts])` -> an array of `{ x, y, z, how = }`,
/// whether it gets all the way there, and its metres; nil when `from` is on no
/// ground. `how` says how a corner is reached from the one before: `walk`,
/// `jump`, `drop`, `climb`, `ladder`, `door` or `custom`.
fn route(lua: *Lua) i32 {
    var turns: [most_corners]questions.Turn = undefined;
    const way = find(lua, &turns);
    if (way.route.outcome == .nowhere) {
        lua.pushNil();
        return 1;
    }
    const mesh = &way.ask.navigation.grounds.at(way.route.ground).mesh;
    lua.createTable(@intCast(way.route.turns.len), 0);
    var count: i32 = 0;
    for (way.route.turns) |*turn| {
        count += 1;
        pushCorner(lua, turn.point, "walk", count);
        const link = mesh.linkOf(turn.link) orelse continue;
        count += 1;
        pushCorner(lua, way.ask.reader.lay.off(link.end(turn.backwards)), @tagName(link.kindOf(turn.backwards)), count);
    }
    lua.pushBoolean(way.route.outcome == .found);
    lua.pushNumber(way.route.metres);
    return 3;
}

fn pushCorner(lua: *Lua, place: [3]f32, how: [:0]const u8, number: i32) void {
    pushPlace(lua, place);
    _ = lua.pushString(how);
    lua.setField(-2, "how");
    lua.setIndexRaw(-2, number);
}

/// `zigame.nav.distance(from, to [, opts])` -> metres on foot, or nil when no
/// way leads all the way there.
fn distance(lua: *Lua) i32 {
    var turns: [most_corners]questions.Turn = undefined;
    const way = find(lua, &turns);
    if (way.route.outcome == .found) lua.pushNumber(way.route.metres) else lua.pushNil();
    return 1;
}

/// `zigame.nav.can_reach(from, to [, opts])` -> whether a way leads there.
fn canReach(lua: *Lua) i32 {
    var asked = askArgs(lua);
    lua.pushBoolean(asked.ask.reaches(&asked.who, asked.from, asked.to, asked.within) catch outOfMemory(lua));
    return 1;
}

/// `zigame.nav.random(place, radius [, opts])` -> a `{ x, y, z }` no more than
/// `radius` metres of walking away, and how far that is; nil when `place` is on
/// no ground. Every place is as likely as the next. It draws from
/// `math.random`, so a replay goes to the same ones.
fn random(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.nav.random");
    const self = ScriptRuntime.fromState(lua);
    const place = placeArg(self, lua, 1);
    const radius = lua.checkNumber(2);
    if (!(radius >= 0 and radius <= most_metres)) raise(lua, "zigame.nav.random: radius must be between 0 and {d} metres", .{most_metres});
    const who = whoArg(self, lua, optsArg(lua, 3), place);
    var draws: [3]f32 = undefined;
    if (lua.getGlobal("math") != .table) raise(lua, "zigame.nav.random: there is no math library", .{});
    for (&draws) |*draw| {
        _ = lua.getField(-1, "random");
        lua.call(.{ .args = 0, .results = 1 });
        // Rounding to an f32 must not make it a whole one.
        draw.* = @min(@as(f32, @floatCast(lua.toNumber(-1) catch 0)), 0.999999);
        lua.pop(1);
    }
    lua.pop(1);
    var ask = ground(self, lua);
    return pushFound(lua, ask.random(&who, place, @floatCast(radius), draws) catch outOfMemory(lua));
}

fn pushFound(lua: *Lua, found: ?questions.Found) i32 {
    const spot = found orelse {
        lua.pushNil();
        return 1;
    };
    pushPlace(lua, spot.place);
    lua.pushNumber(spot.metres);
    return 2;
}

/// `zigame.nav.best_spot(place [, opts])` -> the best `{ x, y, z }` to go to
/// from `place`, and how far that is; nil when there is none. `opts`:
/// `hidden_from` (a place, or an array of them, that must not see it), `sees`
/// (a place that must be seen from it), `range` (`{ least, most }` metres from
/// the one it sees, or is hidden from), `prefer` (`near`, the shortest way, by
/// default; `far` from them; `close` to them), `radius` (metres of way, 20) and
/// `apart` (metres from other agents and where they go, 1).
fn bestSpot(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const place = placeArg(self, lua, 1);
    const opts = optsArg(lua, 2);
    var who = whoArg(self, lua, opts, place);
    // Here `radius` is how far to look, as for `random`.
    who.radius = 0;
    var wish: questions.Wish = .{};
    var watchers: [most_watchers]Place = undefined;
    if (opts) |table| {
        if (metres(lua, table, "radius")) |radius| wish.radius = radius;
        if (metres(lua, table, "apart")) |apart| wish.apart = apart;
        wish.sees = placeOption(self, lua, table, "sees");
        wish.hidden_from = watchersOption(self, lua, table, &watchers);
        rangeOption(lua, table, &wish.range);
        var buffer: [16]u8 = undefined;
        if (tableString(lua, table, "prefer", &buffer)) |name| {
            wish.prefer = std.meta.stringToEnum(questions.Prefer, name) orelse raise(lua, "prefer must be near, far or close (got {s})", .{name});
        }
    }
    const eyes = if (self.nav_hook) |hook| hook.eyes(hook.ctx) else null;
    if (eyes == null and (wish.sees != null or wish.hidden_from.len > 0))
        raise(lua, "zigame.nav.best_spot: who sees whom is asked of physics, which has bodies only while the level plays", .{});
    var ask = ground(self, lua);
    return pushFound(lua, ask.bestSpot(&who, place, &wish, eyes) catch outOfMemory(lua));
}

/// `hidden_from`: one place, or an array of them.
fn watchersOption(self: *ScriptRuntime, lua: *Lua, table: i32, out: *[most_watchers]Place) []const Place {
    const kind = lua.getField(table, "hidden_from");
    defer lua.pop(1);
    if (kind == .nil) return out[0..0];
    const given = lua.absIndex(-1);
    if (kind == .table) {
        // An array of places holds tables; a place holds numbers.
        const first = lua.getIndexRaw(given, 1);
        lua.pop(1);
        if (first == .table) {
            for (out, 1..) |*place, number| {
                const next = lua.getIndexRaw(given, @intCast(number));
                defer lua.pop(1);
                if (next == .nil) return out[0 .. number - 1];
                place.* = placeArg(self, lua, -1);
            }
            return out;
        }
        // An empty array hides from nobody.
        if (first == .nil and tableNumber(lua, given, "x") == null and tableNumber(lua, given, "id") == null) return out[0..0];
    }
    out[0] = placeArg(self, lua, given);
    return out[0..1];
}

/// `range`: `{ least, most }`, or a number that is the most.
fn rangeOption(lua: *Lua, table: i32, range: *[2]f32) void {
    if (metres(lua, table, "range")) |most| {
        range[1] = most;
        return;
    }
    const kind = lua.getField(table, "range");
    defer lua.pop(1);
    if (kind == .nil) return;
    if (kind != .table) raise(lua, "range must be {{least, most}} metres", .{});
    const given = lua.absIndex(-1);
    for (range, 1..) |*lane, number| {
        defer lua.pop(1);
        if (lua.getIndexRaw(given, @intCast(number)) != .number) continue;
        const value = lua.toNumber(-1) catch continue;
        if (!(value >= 0)) raise(lua, "range must be {{least, most}} metres, from 0 up", .{});
        lane.* = @floatCast(@min(value, most_metres));
    }
    if (range[0] > range[1]) raise(lua, "range must be {{least, most}} metres, the least first", .{});
}
