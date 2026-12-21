//! **What the state graph shows** (docs/EDITOR.md → "The state graph"): a
//! machine, and for a character the live half — which state each layer is in
//! and for how long, a running cross-fade and its transition, the parameters
//! as the character has them, and the last events the machine told. Read from
//! a `Session` every frame (the sheet), once (the PNG door), or made by hand
//! (`state_graph_demo.zig`, the fixtures). Nothing here draws.
const std = @import("std");
const components = @import("../components/mod.zig");
const animation = @import("../animation/animation.zig");
const graph_ops = @import("../ops/animation_graph_ops.zig");
const Session = @import("../ops/ops.zig").Session;

const Entity = @import("../ops/api.zig").Entity;
const AnimationStates = components.AnimationStates;
const LayerState = components.AnimationLayerState;
const Machine = animation.Machine;
const machine_mod = animation.states_machine;
pub const EventNote = graph_ops.EventLog.Note;

/// How many of the last events the graph lists.
pub const max_events: usize = 6;

/// A character's machine as it is this frame.
pub const Live = struct {
    /// The character's own half: parameters, each layer's row, the last
    /// transitions (a copy: the world may change under a long draw).
    states: AnimationStates = .{},
    /// Whether the scene is playing (stopped, a layer shows where it starts).
    playing: bool = false,
    /// Playing, but held on this frame (Pause, or `--frames` from the CLI).
    paused: bool = false,
    events: [max_events]EventNote = undefined,
    event_count: usize = 0,

    pub fn eventList(self: *const Live) []const EventNote {
        return self.events[0..self.event_count];
    }
};

/// What one graph is of.
pub const Picture = struct {
    /// Null when the file cannot be read: the sheet says so.
    machine: ?*const Machine,
    /// The character's name, or the file's stem.
    title: []const u8,
    /// The machine file.
    path: []const u8,
    /// Null for a machine file drawn as it starts.
    live: ?*const Live = null,
};

/// A character's live half, or null when it has no `AnimationStates`.
pub fn liveOf(session: *Session, entity: Entity, out: *Live) bool {
    const states = session.world.getComponent(entity, AnimationStates) orelse return false;
    out.* = .{ .states = states.*, .playing = session.play_state != .stopped, .paused = session.play_state == .paused };
    out.event_count = session.animation_events.recent(entity, session.runs, states.steps, &out.events).len;
    return true;
}

/// Where one layer is: the state, seconds in it, and a running cross-fade.
pub const Where = struct {
    /// The state's index in the machine (`Machine.stateList()`).
    state: usize,
    time: f32 = 0,
    /// Whether the machine has run on this layer (false: where it starts).
    started: bool = false,
    /// The state being left, while a cross-fade runs.
    from: ?usize = null,
    /// How far the cross-fade has come, 0 to 1.
    fade: f32 = 1,
    /// The transition being crossed (`Machine.transitionList()`), when known.
    transition: ?usize = null,
};

/// Where `layer` is in `machine` for `live` (null live: where it starts).
pub fn whereOf(machine: *const Machine, live: ?*const Live, layer: []const u8) ?Where {
    const start = machine.firstStateOf(layer) orelse return null;
    const entry = indexOf(machine, start);
    const found = live orelse return .{ .state = entry };
    for (found.states.layerList(), 0..) |*row, row_index| {
        if (!std.mem.eql(u8, row.getLayer(), layer)) continue;
        const state = machine.findState(row.getState()) orelse return .{ .state = entry };
        var where: Where = .{ .state = indexOf(machine, state), .time = row.time, .started = true };
        if (row.getFrom().len > 0) {
            if (machine.findState(row.getFrom())) |from| {
                where.from = indexOf(machine, from);
                where.fade = row.fadeWeight();
                where.transition = crossing(machine, &found.states, row_index, row);
            }
        }
        return where;
    }
    return .{ .state = entry };
}

/// The transition a row is crossing: the last one taken into its state from
/// the state it leaves, else the first in the file that goes there from it
/// (or from "*").
fn crossing(machine: *const Machine, states: *const AnimationStates, row_index: usize, row: *const LayerState) ?usize {
    var history: [components.animation_states_mod.history_capacity]components.animation_states_mod.Taken = undefined;
    const taken_list = states.recent(&history);
    var back = taken_list.len;
    while (back > 0) {
        back -= 1;
        // Newest first: the list is oldest first.
        const taken = taken_list[back];
        if (taken.row != row_index) continue;
        if (!std.mem.eql(u8, taken.getTo(), row.getState())) continue;
        if (taken.transition < machine.transitionList().len) return taken.transition;
    }
    var any: ?usize = null;
    for (machine.transitionList(), 0..) |*transition, index| {
        if (!std.mem.eql(u8, transition.getTo(), row.getState())) continue;
        if (std.mem.eql(u8, transition.getFrom(), row.getFrom())) return index;
        if (transition.fromAny() and any == null) any = index;
    }
    return any;
}

fn indexOf(machine: *const Machine, state: *const machine_mod.State) usize {
    return (@intFromPtr(state) - @intFromPtr(machine.stateList().ptr)) / @sizeOf(machine_mod.State);
}

/// A parameter as the graph lists it.
pub const Parameter = struct {
    name: []const u8,
    kind: machine_mod.ParameterKind,
    value: f32,
    /// The character set it (false: the machine's default).
    set: bool,
};

/// Parameter `index` of `machine` as `live` has it (null live: the default).
pub fn parameterOf(machine: *const Machine, live: ?*const Live, index: usize) Parameter {
    const declared = &machine.parameterList()[index];
    var parameter: Parameter = .{
        .name = declared.getName(),
        .kind = declared.kind,
        .value = if (declared.kind == .trigger) 0 else declared.value,
        .set = false,
    };
    const found = live orelse return parameter;
    for (found.states.parameterList()) |*own| {
        if (std.mem.eql(u8, own.getName(), parameter.name)) {
            parameter.value = own.value;
            parameter.set = true;
        }
    }
    return parameter;
}

/// A parameter's value as words: `2.4`, `3`, `true`, `set` (a trigger
/// waiting to be taken) or `—`.
pub fn valueText(buffer: []u8, parameter: Parameter) []const u8 {
    return switch (parameter.kind) {
        .float => std.fmt.bufPrint(buffer, "{d:.2}", .{parameter.value}) catch "?",
        .int => std.fmt.bufPrint(buffer, "{d:.0}", .{parameter.value}) catch "?",
        .bool => if (parameter.value != 0) "true" else "false",
        .trigger => if (parameter.value != 0) "set" else "—",
    };
}

test {
    _ = @import("state_graph_live_tests.zig");
}
