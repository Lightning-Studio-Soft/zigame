//! **The `animation_states` op**: where one character's animation state
//! machine is (docs/RENDERING.md → "Animation" → "State machines"): each
//! layer's state, its time and any running fade, the parameters as the
//! character has them, and the transitions it took over the last frames. It
//! reads; it never steps the machine or loads a scene.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const animation = @import("../animation/animation.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const AnimationStates = components.AnimationStates;
const Machine = animation.Machine;
const max_layers = components.animation_states_mod.max_machine_layers;

/// `animation_states`: the report on `request.entity`'s machine. The caller
/// frees it with `freeAnimationStates`.
pub fn report(session: *Session, allocator: Allocator, request: api.AnimationStatesRequest) api.Error!api.AnimationStatesReport {
    if (!session.world.isAlive(request.entity)) {
        log.err("animation_states: no entity {d}", .{request.entity});
        return error.NotFound;
    }
    const states = session.world.getComponent(request.entity, AnimationStates) orelse {
        log.err("animation_states: entity {d} has no AnimationStates", .{request.entity});
        return error.InvalidComponent;
    };
    const machine = session.animation_library.machine(states.getMachine());

    var result: api.AnimationStatesReport = .{ .entity = request.entity, .loaded = machine != null, .frame = states.steps };
    errdefer freeAnimationStates(allocator, result);
    result.name = try allocator.dupe(u8, session.world.getName(request.entity) orelse "");
    result.machine = try allocator.dupe(u8, states.getMachine());
    result.rows = try rowsOf(allocator, states, machine);
    result.parameters = try parametersOf(allocator, states, machine);
    const taken = try takenOf(allocator, states, machine, request.frames);
    result.taken = taken.list;
    result.older = taken.older;
    return result;
}

/// Every layer row the character has, then the machine's layers it has not
/// entered yet (where each will start).
fn rowsOf(allocator: Allocator, states: *const AnimationStates, machine: ?*const Machine) Allocator.Error![]api.AnimationStateRow {
    var layer_names: [max_layers][]const u8 = undefined;
    const waiting = if (machine) |found| found.layerNames(&layer_names) else layer_names[0..0];
    var count: usize = states.layerList().len;
    for (waiting) |layer| {
        if (findRow(states, layer) == null) count += 1;
    }

    const rows = try allocator.alloc(api.AnimationStateRow, count);
    @memset(rows, .{});
    errdefer freeRows(allocator, rows);
    for (states.layerList(), 0..) |*row, index| {
        const state = if (machine) |found| found.findState(row.getState()) else null;
        rows[index] = .{
            .time = row.time,
            .fade = row.fadeWeight(),
        };
        rows[index].layer = try allocator.dupe(u8, row.getLayer());
        rows[index].state = try allocator.dupe(u8, row.getState());
        rows[index].clip = try allocator.dupe(u8, if (state) |known| known.getClip() else "");
        rows[index].from = try allocator.dupe(u8, row.getFrom());
    }
    var next = states.layerList().len;
    for (waiting) |layer| {
        if (findRow(states, layer) != null) continue;
        const start = machine.?.firstStateOf(layer).?;
        rows[next] = .{ .started = false };
        rows[next].layer = try allocator.dupe(u8, layer);
        rows[next].state = try allocator.dupe(u8, start.getName());
        rows[next].clip = try allocator.dupe(u8, start.getClip());
        next += 1;
    }
    return rows;
}

fn findRow(states: *const AnimationStates, layer: []const u8) ?*const components.AnimationLayerState {
    for (states.layerList()) |*row| {
        if (std.mem.eql(u8, row.getLayer(), layer)) return row;
    }
    return null;
}

/// The machine's parameters with this character's values, then any the
/// character sets that the machine does not declare.
fn parametersOf(allocator: Allocator, states: *const AnimationStates, machine: ?*const Machine) Allocator.Error![]api.AnimationStateParameter {
    const declared: []const animation.states_machine.Parameter = if (machine) |found| found.parameterList() else &.{};
    var count: usize = declared.len;
    for (states.parameterList()) |*parameter| {
        if (machine == null or machine.?.findParameter(parameter.getName()) == null) count += 1;
    }

    const list = try allocator.alloc(api.AnimationStateParameter, count);
    @memset(list, .{});
    errdefer freeParameters(allocator, list);
    for (declared, 0..) |*parameter, index| {
        const set = setValue(states, parameter.getName());
        list[index] = .{
            .kind = @tagName(parameter.kind),
            .value = set orelse if (parameter.kind == .trigger) 0 else parameter.value,
            .set = set != null,
        };
        list[index].name = try allocator.dupe(u8, parameter.getName());
    }
    var next = declared.len;
    for (states.parameterList()) |*parameter| {
        if (machine != null and machine.?.findParameter(parameter.getName()) != null) continue;
        list[next] = .{ .kind = "undeclared", .value = parameter.value, .set = true };
        list[next].name = try allocator.dupe(u8, parameter.getName());
        next += 1;
    }
    return list;
}

fn setValue(states: *const AnimationStates, name: []const u8) ?f32 {
    for (states.parameterList()) |*parameter| {
        if (std.mem.eql(u8, parameter.getName(), name)) return parameter.value;
    }
    return null;
}

const Taken = struct { list: []api.AnimationStateTaken, older: u32 };

/// The transitions kept, the newest first, that were taken in the last
/// `frames` frames.
fn takenOf(allocator: Allocator, states: *const AnimationStates, machine: ?*const Machine, frames: u32) Allocator.Error!Taken {
    var kept: [components.animation_states_mod.history_capacity]components.AnimationStatesTaken = undefined;
    const oldest_first = states.recent(&kept);
    var count: usize = 0;
    for (oldest_first) |taken| {
        if (states.steps -% taken.step < frames) count += 1;
    }

    const list = try allocator.alloc(api.AnimationStateTaken, count);
    @memset(list, .{});
    errdefer freeTaken(allocator, list);
    var next: usize = 0;
    var index = oldest_first.len;
    while (index > 0) {
        index -= 1;
        const taken = oldest_first[index];
        const ago = states.steps -% taken.step;
        if (ago >= frames) continue;
        list[next] = .{ .frame = taken.step, .frames_ago = ago };
        const layer = if (taken.row < states.layerList().len) states.layerList()[taken.row].getLayer() else "";
        list[next].layer = try allocator.dupe(u8, layer);
        list[next].from = try allocator.dupe(u8, taken.getFrom());
        list[next].to = try allocator.dupe(u8, taken.getTo());
        const when = if (machine) |found| whenOf(found, taken.transition) else "";
        list[next].when = try allocator.dupe(u8, when);
        next += 1;
    }
    return .{ .list = list, .older = @intCast(oldest_first.len - count) };
}

fn whenOf(machine: *const Machine, transition: u16) []const u8 {
    const list = machine.transitionList();
    return if (transition < list.len) list[transition].getWhen() else "";
}

fn freeRows(allocator: Allocator, rows: []const api.AnimationStateRow) void {
    for (rows) |row| {
        allocator.free(row.layer);
        allocator.free(row.state);
        allocator.free(row.clip);
        allocator.free(row.from);
    }
    allocator.free(rows);
}

fn freeParameters(allocator: Allocator, list: []const api.AnimationStateParameter) void {
    for (list) |parameter| allocator.free(parameter.name);
    allocator.free(list);
}

fn freeTaken(allocator: Allocator, list: []const api.AnimationStateTaken) void {
    for (list) |taken| {
        allocator.free(taken.layer);
        allocator.free(taken.from);
        allocator.free(taken.to);
        allocator.free(taken.when);
    }
    allocator.free(list);
}

/// Free an `animation_states` report (any part of it that was made).
pub fn freeAnimationStates(allocator: Allocator, result: api.AnimationStatesReport) void {
    allocator.free(result.name);
    allocator.free(result.machine);
    freeRows(allocator, result.rows);
    freeParameters(allocator, result.parameters);
    freeTaken(allocator, result.taken);
}

/// Vtable adapter for `Ops.animationStates`.
pub fn opAnimationStates(ctx: *anyopaque, allocator: Allocator, request: api.AnimationStatesRequest) api.Error!api.AnimationStatesReport {
    const self: *Session = @ptrCast(@alignCast(ctx));
    return report(self, allocator, request);
}
