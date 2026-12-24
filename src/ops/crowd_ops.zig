//! **The crowd's ops and its place in the frame** (docs/SCALE.md): four ops over `Session.crowds` — `crowd_stats`,
//! `crowd_spawn`, `crowd_damage`, `crowd_query` — and the two calls the Session
//! makes every frame: `tick` (playing) and `sync` (stopped, so the preview
//! draws the starting units and a drawer edit rebuilds the crowd at once).
//!
//! Units are live state, like injected input: a spawn or a kill changes the
//! digest and nothing on disk, so none of these makes a checkpoint. Every death
//! a step or a `crowd_damage` makes becomes a `crowd_death` trace row (capped
//! per crowd per step by `crowd.max_death_rows`, the last row saying how many
//! more), which is how a test proves a turret killed what it aimed at.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const crowd = @import("../crowd/crowd.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const components = @import("../components/mod.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;

/// One frame of every crowd while playing, then its deaths into the trace
/// and its attacks onto what they reached.
pub fn tick(session: *Session, dt: f32) void {
    session.crowds.ground_hook = @import("procgen_ops.zig").crowdGroundHook(session);
    session.crowds.tick(&session.world, dt) catch |err| {
        log.warn("crowd tick skipped ({s})", .{@errorName(err)});
    };
    drainDeaths(session);
    applyAttacks(session);
}

/// Every attack a step made is damage to the target's `Health` by the rule a
/// `Hitbox` or a `Projectile` deals it by (`Health.applyDamage`): refused
/// inside the invulnerability window (give a base `invulnerable: 0` for a
/// crowd's steady damage), then a `hit` about the target from the crowd's
/// entity — and a `death` when it falls — whose rows, listeners and trace
/// rows run next frame. Queued for NEXT frame's drain: the crowd steps after
/// the behaviours drained this one, and this frame's queue is cleared when
/// the next begins.
fn applyAttacks(session: *Session) void {
    const attacks = session.crowds.attacks.items;
    if (attacks.len == 0) return;
    for (attacks) |attack| {
        if (!session.world.isAlive(attack.entity)) continue;
        const health = session.world.getComponentMut(attack.entity, components.Health) orelse continue;
        if (!health.vulnerable() or !(attack.damage > 0)) continue;
        health.current = @max(0, health.current - attack.damage);
        health.shield = health.invulnerable;
        const died = health.current <= 0;
        if (died) health.dead = true;
        session.bus.emitNextFrame(.{ .kind = .hit, .source = attack.entity, .other = attack.crowd, .number = attack.damage });
        if (died) session.bus.emitNextFrame(.{ .kind = .death, .source = attack.entity, .other = attack.crowd, .number = 0 });
    }
    session.crowds.attacks.clearRetainingCapacity();
}

/// Keep the crowds in step with a stopped world: made, rebuilt and dropped as
/// the components say, their starting units in place.
pub fn sync(session: *Session) void {
    session.crowds.ground_hook = @import("procgen_ops.zig").crowdGroundHook(session);
    session.crowds.sync(&session.world) catch |err| {
        log.warn("crowd sync skipped ({s})", .{@errorName(err)});
    };
}

/// Lay the world around the crowds again (`Crowds.layAgain`), the edited
/// ground with it.
pub fn layAgain(session: *Session) void {
    session.crowds.ground_hook = @import("procgen_ops.zig").crowdGroundHook(session);
    session.crowds.layAgain(&session.world) catch |err| {
        log.warn("the crowds see the world as it is from the next step on ({s})", .{@errorName(err)});
    };
}

/// Every queued death becomes one trace row on the crowd's entity AND emits
/// `"crowd_death"` onto the session bus and Lua listeners.
fn drainDeaths(session: *Session) void {
    for (session.crowds.deaths.items) |record| {
        const name = session.world.getName(record.entity) orelse "";
        if (record.more > 0) {
            session.event_log.recordFmt(.crowd_death, record.entity, name, "{{\"unit\":{d},\"x\":{d:.2},\"y\":{d:.2},\"z\":{d:.2},\"more\":{d}}}", .{ record.death.id, record.death.x, record.death.y, record.death.z, record.more });
        } else {
            session.event_log.recordFmt(.crowd_death, record.entity, name, "{{\"unit\":{d},\"x\":{d:.2},\"y\":{d:.2},\"z\":{d:.2}}}", .{ record.death.id, record.death.x, record.death.y, record.death.z });
        }
        var ev = components.event_bus.Event{
            .kind = .custom,
            .source = record.entity,
            .number = @floatFromInt(record.death.id),
            .from_script = true, // Rich Lua payload delivered directly below.
        };
        ev.setName("crowd_death");
        session.bus.emitNextFrame(ev);
        if (session.scripts) |scripts| {
            scripts.queueCrowdDeath(record.entity, record.death.id, record.death.x, record.death.y, record.death.z, record.more);
        }
    }
    session.crowds.deaths.clearRetainingCapacity();
}

/// The crowd on `entity`, made if the component is there and the table has
/// not caught up yet; `NotFound` for an entity without a `Crowd`.
fn instanceFor(session: *Session, what: []const u8, entity: api.Entity) api.Error!*crowd.Instance {
    if (!session.world.isAlive(entity)) {
        log.err("{s}: entity {d} is not in the scene", .{ what, entity });
        return error.NotFound;
    }
    if (session.crowds.instanceOf(entity)) |instance| return instance;
    sync(session);
    return session.crowds.instanceOf(entity) orelse {
        log.err("{s}: entity {d} has no Crowd component", .{ what, entity });
        return error.NotFound;
    };
}

fn finite3(values: [3]f32) bool {
    return std.math.isFinite(values[0]) and std.math.isFinite(values[1]) and std.math.isFinite(values[2]);
}

/// `crowd_stats`: every crowd, stopped or playing.
pub fn stats(session: *Session, allocator: Allocator) api.Error!api.CrowdStats {
    sync(session);
    const raw = session.crowds.stats(&session.world, allocator) catch return error.OutOfMemory;
    defer crowd.Crowds.freeStats(allocator, raw);
    const list = try allocator.alloc(api.CrowdStat, raw.len);
    errdefer allocator.free(list);
    var made: usize = 0;
    errdefer for (list[0..made]) |stat| allocator.free(stat.name);
    for (raw) |stat| {
        list[made] = .{
            .entity = stat.entity,
            .name = try allocator.dupe(u8, stat.name),
            .alive = stat.alive,
            .capacity = stat.capacity,
            .spawned = stat.spawned,
            .deaths = stat.deaths,
            .ticks = stat.ticks,
            .field_cells = stat.field_cells,
            .field_rebuilds = stat.field_rebuilds,
            .phase_ms = stat.phase_ms,
            .last_tick_ms = stat.last_tick_ms,
        };
        made += 1;
    }
    return .{ .threads = session.crowds.threadCount(), .crowds = list };
}

pub fn freeStats(allocator: Allocator, result: api.CrowdStats) void {
    for (result.crowds) |stat| allocator.free(stat.name);
    allocator.free(result.crowds);
}

/// `crowd_spawn`: units in a disc, up to the capacity.
pub fn spawn(session: *Session, request: api.CrowdSpawnRequest) api.Error!api.CrowdSpawnResult {
    if (request.count == 0) {
        log.err("crowd_spawn: count is at least 1", .{});
        return error.InvalidField;
    }
    if (!std.math.isFinite(request.radius) or request.radius < 0) {
        log.err("crowd_spawn: radius is metres, 0 or more", .{});
        return error.InvalidField;
    }
    const instance = try instanceFor(session, "crowd_spawn", request.entity);
    const centre: [3]f32 = request.position orelse blk: {
        const origin = world_matrices.positionOf(&session.world, request.entity);
        break :blk .{ origin[0], origin[1], origin[2] };
    };
    if (!finite3(centre)) {
        log.err("crowd_spawn: position must be finite", .{});
        return error.InvalidField;
    }
    const spawned = instance.sim.spawn(request.count, centre, request.radius);
    if (spawned < request.count) log.info("crowd_spawn: {d} of {d} fit under the crowd's capacity of {d}", .{ spawned, request.count, instance.sim.settings.capacity });
    return .{ .spawned = spawned, .alive = instance.sim.aliveCount() };
}

/// `crowd_damage`: hurt or kill in a sphere; the deaths are trace rows now.
pub fn damage(session: *Session, request: api.CrowdDamageRequest) api.Error!api.CrowdDamageResult {
    if (!std.math.isFinite(request.radius) or !(request.radius > 0)) {
        log.err("crowd_damage: radius is metres, more than 0", .{});
        return error.InvalidField;
    }
    if (!std.math.isFinite(request.amount) or request.amount < 0) {
        log.err("crowd_damage: amount is health, 0 or more (0 kills)", .{});
        return error.InvalidField;
    }
    if (!finite3(request.position)) {
        log.err("crowd_damage: position must be finite", .{});
        return error.InvalidField;
    }
    const instance = try instanceFor(session, "crowd_damage", request.entity);
    const before = instance.sim.aliveCount();
    const affected = crowd.queries.damage(&instance.sim, .{ .sphere = .{ .centre = request.position, .radius = request.radius } }, request.amount);
    instance.sim.reap() catch return error.OutOfMemory;
    session.crowds.takeDeaths(instance) catch return error.OutOfMemory;
    drainDeaths(session);
    const alive = instance.sim.aliveCount();
    return .{ .affected = affected, .killed = before - alive, .alive = alive };
}

/// `crowd_query`: the units in a sphere, the first `max` with their rows.
pub fn query(session: *Session, allocator: Allocator, request: api.CrowdQueryRequest) api.Error!api.CrowdQueryResult {
    if (!std.math.isFinite(request.radius) or !(request.radius > 0)) {
        log.err("crowd_query: radius is metres, more than 0", .{});
        return error.InvalidField;
    }
    if (!finite3(request.position)) {
        log.err("crowd_query: position must be finite", .{});
        return error.InvalidField;
    }
    const instance = try instanceFor(session, "crowd_query", request.entity);
    const rows = try allocator.alloc(u32, request.max);
    defer allocator.free(rows);
    var total: u32 = 0;
    const written = crowd.queries.collect(&instance.sim, .{ .sphere = .{ .centre = request.position, .radius = request.radius } }, rows, &total);
    const units = try allocator.alloc(api.CrowdUnit, written);
    for (rows[0..written], units) |row, *unit| {
        const copy = instance.sim.units.row(row);
        unit.* = .{ .id = copy.id, .x = copy.x, .y = copy.y, .z = copy.z, .health = copy.health };
    }
    return .{ .count = total, .units = units };
}

pub fn freeQuery(allocator: Allocator, result: api.CrowdQueryResult) void {
    allocator.free(result.units);
}

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Release a `crowd_stats` answer.
pub fn freeCrowdStats(allocator: Allocator, result: api.CrowdStats) void {
    freeStats(allocator, result);
}

/// Release a `crowd_query` answer.
pub fn freeCrowdQuery(allocator: Allocator, result: api.CrowdQueryResult) void {
    freeQuery(allocator, result);
}

// ─── Crowds (docs/SCALE.md): the vtable's doors ─────────────────────

/// The `crowdStats` op: `Session.ops()` calls it through the vtable.
pub fn opCrowdStats(ctx: *anyopaque, allocator: Allocator) api.Error!api.CrowdStats {
    return stats(from(ctx), allocator);
}

/// The `crowdSpawn` op: `Session.ops()` calls it through the vtable.
pub fn opCrowdSpawn(ctx: *anyopaque, request: api.CrowdSpawnRequest) api.Error!api.CrowdSpawnResult {
    return spawn(from(ctx), request);
}

/// The `crowdDamage` op: `Session.ops()` calls it through the vtable.
pub fn opCrowdDamage(ctx: *anyopaque, request: api.CrowdDamageRequest) api.Error!api.CrowdDamageResult {
    return damage(from(ctx), request);
}

/// The `crowdQuery` op: `Session.ops()` calls it through the vtable.
pub fn opCrowdQuery(ctx: *anyopaque, allocator: Allocator, request: api.CrowdQueryRequest) api.Error!api.CrowdQueryResult {
    return query(from(ctx), allocator, request);
}
