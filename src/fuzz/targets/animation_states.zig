//! Fuzz target: an animation state machine (`*.states.json`,
//! `animation/states_machine.zig`) — a project asset every character that
//! names it reads, and `zigame check` reads. What parses is walked the way the
//! step and the check walk it: each layer's first state, every transition's
//! states and `when`, every event's state, the nearest-name hints. Encoded and
//! read again, it gives the same bytes.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const states_machine = @import("../../animation/states_machine.zig");
const states_condition = @import("../../animation/states_condition.zig");
const components = @import("../../components/mod.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const Machine = states_machine.Machine;

/// A character's `*.states.json` (`animation/states_machine.zig`).
pub const target = Target{
    .name = "animation_states",
    .format = .json,
    .run = runStates,
    .dictionary = &.{
        "parameters", "states",   "transitions", "events",
        "name",       "kind",     "value",       "float",
        "int",        "bool",     "trigger",     "layer",
        "clip",       "speed",    "loop",        "from",
        "to",         "when",     "fade",        "state",
        "time",       "progress", "finished",    "*",
        "&&",         "!",        "not ",        ">=",
        "<=",         "==",       "!=",          "Idle",
        "Walk",       "Arms",     "true",        "false",
    },
};

fn runStates(allocator: Allocator, input: []const u8) anyerror!void {
    // A machine is tens of KiB: on the heap, as the library keeps it.
    const machine = try allocator.create(Machine);
    defer allocator.destroy(machine);
    var diag: states_machine.Diag = .{};
    try states_machine.parse(allocator, input, machine, &diag);
    try walk(machine);

    const first = try states_machine.encode(allocator, machine);
    defer allocator.free(first);
    const again = try allocator.create(Machine);
    defer allocator.destroy(again);
    states_machine.parse(allocator, first, again, &diag) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("animation_states: the engine does not read the machine it wrote", first, err);
    };
    const second = try states_machine.encode(allocator, again);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("animation_states: re-encoding wrote different bytes", first, second);
}

/// What the step and `zigame check` read of a machine, on any machine at all.
fn walk(machine: *const Machine) !void {
    var names: [components.animation_states_mod.max_machine_layers][]const u8 = undefined;
    for (machine.layerNames(&names)) |layer| {
        const start = machine.firstStateOf(layer) orelse
            return common.oracle("animation_states: a layer the machine lists has no first state", layer, "");
        _ = start.getClip();
    }
    for (machine.stateList()) |*state| {
        if (machine.findState(state.getName()) == null)
            return common.oracle("animation_states: a state is not found by its own name", state.getName(), "");
        _ = machine.hasLayer(state.getLayer());
    }
    for (machine.parameterList()) |*parameter| {
        if (machine.findParameter(parameter.getName()) == null)
            return common.oracle("animation_states: a parameter is not found by its own name", parameter.getName(), "");
    }
    for (machine.transitionList()) |*transition| {
        if (!transition.fromAny()) lookUpState(machine, transition.getFrom());
        lookUpState(machine, transition.getTo());
        var conditions = states_condition.Iterator.init(transition.getWhen());
        while (conditions.next() catch null) |condition| {
            if (condition.subject != .parameter) continue;
            if (machine.findParameter(condition.name) == null) _ = machine.nearestParameter(condition.name);
        }
        _ = states_condition.validate(transition.getWhen()) catch {};
    }
    for (machine.eventList()) |*event| {
        lookUpState(machine, event.getState());
        _ = event.getName();
    }
    _ = machine.nearestLayer("Arm");
}

/// A state by name, and the nearest one when there is none: `zigame check`'s hint.
fn lookUpState(machine: *const Machine, name: []const u8) void {
    if (machine.findState(name) == null) _ = machine.nearestState(name);
}
