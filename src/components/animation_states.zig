//! **AnimationStates** — a character's animation state machine
//! (docs/RENDERING.md → "Animation" → "State machines"): which state each of
//! its layers is in, for how long, the transition running, and the values of
//! the parameters its transitions read.
//!
//! The machine itself (states, transitions, events, the parameters it
//! declares) is a file under `assets/` that any number of characters share,
//! named by `machine` — the way a `MeshRenderer` names a material file
//! (`animation/states_file.zig`). This component is the per-character half:
//! small, so a crowd that shares one machine carries only where each is.
//!
//! Everything the machine needs to resume is a field — the state, the time in
//! it and the transition running — so a save, a rollback, a replay and the
//! network resume in the middle of a transition. What the tick remembers
//! besides (the transitions taken lately, for the report) is runtime state.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const animation_layers = @import("animation_layers.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;

/// Bytes of a name (a state's, a layer's, a parameter's), the NUL included.
pub const name_capacity: usize = 32;

/// Bytes of the machine file's path, the NUL included.
pub const path_capacity: usize = 128;

/// Parameter values one character holds.
pub const max_parameters: usize = 16;

/// Machine layers one character runs: the `Animator`'s and one per
/// `AnimationLayers` row.
pub const max_machine_layers: usize = animation_layers.max_layers + 1;

/// Transitions the report keeps.
pub const history_capacity: usize = 8;

/// A parameter's value on this character. A parameter the machine declares
/// and this character does not list has the machine's own value.
pub const Parameter = struct {
    name: [name_capacity]u8 = @splat(0),
    name_len: u8 = 0,
    /// A number; 1 or 0 for a bool; 1 for a trigger fired and not yet taken.
    value: f32 = 0,

    pub fn getName(self: *const Parameter) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn setName(self: *Parameter, text: []const u8) void {
        self.name_len = store(&self.name, text);
    }
};

/// Where one layer's machine is.
pub const LayerState = struct {
    /// The layer: "" for the `Animator`, else an `AnimationLayers` row's name.
    layer: [name_capacity]u8 = @splat(0),
    layer_len: u8 = 0,
    /// The state it is in.
    state: [name_capacity]u8 = @splat(0),
    state_len: u8 = 0,
    /// Seconds in that state.
    time: f32 = 0,

    /// **The running transition**: the state it is leaving ("" when none
    /// runs), that state's clip time, the transition's length and how long
    /// it has run.
    from: [name_capacity]u8 = @splat(0),
    from_len: u8 = 0,
    from_time: f32 = 0,
    fade: f32 = 0,
    fade_time: f32 = 0,

    /// Runtime only (never serialised): a step has seen this row since it
    /// was loaded. The first step after a load gives the `Animator` back the
    /// cross-fade it does not keep in a file.
    started: bool = false,
    /// Runtime only: steps the machine leaves this layer alone for, asked again
    /// every step by the time line that plays its own clips on it. When nobody
    /// asks any more the layer fades back to its state.
    held_steps: u8 = 0,

    pub fn getLayer(self: *const LayerState) []const u8 {
        return self.layer[0..self.layer_len];
    }

    pub fn setLayer(self: *LayerState, text: []const u8) void {
        self.layer_len = store(&self.layer, text);
    }

    pub fn getState(self: *const LayerState) []const u8 {
        return self.state[0..self.state_len];
    }

    pub fn setState(self: *LayerState, text: []const u8) void {
        self.state_len = store(&self.state, text);
    }

    pub fn getFrom(self: *const LayerState) []const u8 {
        return self.from[0..self.from_len];
    }

    pub fn setFrom(self: *LayerState, text: []const u8) void {
        self.from_len = store(&self.from, text);
    }

    /// How far the running transition has come, 0 (all the old state) to 1
    /// (all the new one); 1 when none runs.
    pub fn fadeWeight(self: *const LayerState) f32 {
        if (self.from_len == 0 or !(self.fade > 0)) return 1;
        return std.math.clamp(self.fade_time / self.fade, 0, 1);
    }
};

/// One transition the machine took, for the report (runtime only).
pub const Taken = struct {
    /// The character's step count when it was taken (`AnimationStates.steps`).
    step: u32 = 0,
    /// Its row in `layers`.
    row: u8 = 0,
    /// Its row in the machine's `transitions`.
    transition: u16 = 0,
    from: [name_capacity]u8 = @splat(0),
    from_len: u8 = 0,
    to: [name_capacity]u8 = @splat(0),
    to_len: u8 = 0,

    pub fn getFrom(self: *const Taken) []const u8 {
        return self.from[0..self.from_len];
    }

    pub fn getTo(self: *const Taken) []const u8 {
        return self.to[0..self.to_len];
    }
};

const parameter_fields = [_]FieldDescriptor{
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "A parameter the machine declares." },
    .{ .name = "value", .display_name = "Value", .field_type = .float, .min = -1.0e9, .max = 1.0e9, .speed = 0.1, .tooltip = "Its value on this character: a number, 1 or 0 for a bool, 1 for a trigger fired and not yet taken." },
};

const layer_fields = [_]FieldDescriptor{
    .{ .name = "layer", .display_name = "Layer", .field_type = .string, .len_field = "layer_len", .tooltip = "Empty for the Animator, else an AnimationLayers row's name." },
    .{ .name = "state", .display_name = "State", .field_type = .string, .len_field = "state_len", .tooltip = "The state this layer is in. Set by the engine; write one to start a character there." },
    // A range past a million: replication sends it whole (`quantize.boundedBits`), not in 60 ms steps.
    .{ .name = "time", .display_name = "Time", .field_type = .float, .min = 0.0, .max = 1.0e7, .speed = 0.1, .omit_default = true, .tooltip = "Seconds in that state. Set by the engine." },
    .{ .name = "from", .display_name = "Leaving", .field_type = .string, .len_field = "from_len", .omit_default = true, .tooltip = "The state the running transition is leaving (empty: none runs). Set by the engine." },
    .{ .name = "from_time", .display_name = "Leaving Time", .field_type = .float, .min = -1.0e6, .max = 1.0e6, .speed = 0.1, .omit_default = true, .tooltip = "Seconds into the clip of the state being left. Set by the engine." },
    .{ .name = "fade", .display_name = "Fade", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .omit_default = true, .tooltip = "The running transition's length in seconds. Set by the engine." },
    .{ .name = "fade_time", .display_name = "Fade Time", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .omit_default = true, .tooltip = "Seconds the running transition has run. Set by the engine." },
};

pub const AnimationStates = struct {
    /// The machine: a file under `assets/` (`assets/animations/hero.states.json`).
    machine: [path_capacity]u8 = @splat(0),
    machine_len: u8 = 0,
    /// The parameters this character has set.
    parameters: [max_parameters]Parameter = @splat(.{}),
    parameter_count: u8 = 0,
    /// Where each layer's machine is, one row a layer.
    layers: [max_machine_layers]LayerState = @splat(.{}),
    layer_count: u8 = 0,

    /// Runtime only: steps taken, and the last transitions (a ring).
    steps: u32 = 0,
    history: [history_capacity]Taken = @splat(.{}),
    history_count: u8 = 0,
    history_next: u8 = 0,

    pub fn getMachine(self: *const AnimationStates) []const u8 {
        return self.machine[0..self.machine_len];
    }

    pub fn setMachine(self: *AnimationStates, text: []const u8) void {
        self.machine_len = store(&self.machine, text);
    }

    /// The parameters set, as written.
    pub fn parameterList(self: *const AnimationStates) []const Parameter {
        return self.parameters[0..@min(self.parameter_count, max_parameters)];
    }

    /// The row of the parameter `name`, or null.
    pub fn findParameter(self: *AnimationStates, name: []const u8) ?*Parameter {
        for (self.parameters[0..@min(self.parameter_count, max_parameters)]) |*parameter| {
            if (std.mem.eql(u8, parameter.getName(), name)) return parameter;
        }
        return null;
    }

    /// Set `name` to `value`, adding its row; false when every row is taken.
    pub fn setParameter(self: *AnimationStates, name: []const u8, value: f32) bool {
        if (self.findParameter(name)) |parameter| {
            parameter.value = value;
            return true;
        }
        if (self.parameter_count >= max_parameters) return false;
        const parameter = &self.parameters[self.parameter_count];
        parameter.* = .{ .value = value };
        parameter.setName(name);
        self.parameter_count += 1;
        return true;
    }

    /// Take `name`'s row away (a trigger once a transition took it).
    pub fn dropParameter(self: *AnimationStates, name: []const u8) void {
        const count = @min(self.parameter_count, max_parameters);
        for (self.parameters[0..count], 0..) |*parameter, index| {
            if (!std.mem.eql(u8, parameter.getName(), name)) continue;
            std.mem.copyForwards(Parameter, self.parameters[index .. count - 1], self.parameters[index + 1 .. count]);
            self.parameters[count - 1] = .{};
            self.parameter_count = @intCast(count - 1);
            return;
        }
    }

    /// The layer rows, as written.
    pub fn layerList(self: *const AnimationStates) []const LayerState {
        return self.layers[0..@min(self.layer_count, max_machine_layers)];
    }

    /// The same, to change.
    pub fn layerListMut(self: *AnimationStates) []LayerState {
        return self.layers[0..@min(self.layer_count, max_machine_layers)];
    }

    /// The row of `layer` ("" for the `Animator`), or null.
    pub fn findLayer(self: *AnimationStates, layer: []const u8) ?*LayerState {
        for (self.layerListMut()) |*row| {
            if (std.mem.eql(u8, row.getLayer(), layer)) return row;
        }
        return null;
    }

    /// Append a row for `layer` (null past `max_machine_layers`).
    pub fn addLayer(self: *AnimationStates, layer: []const u8) ?*LayerState {
        if (self.layer_count >= max_machine_layers) return null;
        const row = &self.layers[self.layer_count];
        row.* = .{};
        row.setLayer(layer);
        self.layer_count += 1;
        return row;
    }

    /// Note a transition for the report.
    pub fn remember(self: *AnimationStates, taken: Taken) void {
        self.history[self.history_next % history_capacity] = taken;
        self.history_next = @intCast((self.history_next + 1) % history_capacity);
        if (self.history_count < history_capacity) self.history_count += 1;
    }

    /// The transitions remembered, oldest first, into `out`.
    pub fn recent(self: *const AnimationStates, out: *[history_capacity]Taken) []const Taken {
        const count: usize = @min(self.history_count, history_capacity);
        const first = (self.history_next + history_capacity - count) % history_capacity;
        for (0..count) |index| out[index] = self.history[(first + index) % history_capacity];
        return out[0..count];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "machine", .display_name = "Machine", .field_type = .string, .len_field = "machine_len", .tooltip = "The state machine: a JSON file under assets/ (assets/animations/hero.states.json) that any number of characters share." },
};

pub const rows = [_]RowsDescriptor{
    .{
        .name = "parameters",
        .display_name = "Parameters",
        .row_name = "Parameter",
        .count_field = "parameter_count",
        .fields = &parameter_fields,
        .tooltip = "Values this character gives the machine's parameters (zigame.animation.set_param); one not listed has the machine's own.",
    },
    .{
        .name = "layers",
        .display_name = "Layers",
        .row_name = "Layer",
        .count_field = "layer_count",
        .fields = &layer_fields,
        .tooltip = "Where each layer's machine is: its state, the time in it and a transition running. Set by the engine.",
    },
};

pub const meta = component_meta.describeWithRows(AnimationStates, .{
    .name = "AnimationStates",
    .category = "Animation",
    .description = "Runs an animation state machine file on this character: states that play clips or blend trees, transitions on parameters with cross-fades, and events at a time in a state.",
}, &fields, &rows);

fn store(buffer: []u8, text: []const u8) u8 {
    const length = @min(text.len, buffer.len - 1);
    @memcpy(buffer[0..length], text[0..length]);
    @memset(buffer[length..], 0);
    return @intCast(length);
}

test {
    _ = @import("animation_states_tests.zig");
}
