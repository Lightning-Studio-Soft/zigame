//! **An animation state machine, as data** (docs/RENDERING.md → "Animation" →
//! "State machines"): the parameters it reads, its states, the transitions
//! between them and the events at a time in a state. A machine file is this
//! struct's JSON — `assets/animations/hero.states.json`, named by a character's
//! `AnimationStates.machine` — read by the same field walker a scene's
//! components are (`scene/serialization.zig`), so its keys, its value
//! conventions and its error messages are a component's:
//!
//! ```json
//! {
//!   "parameters": [ { "name": "speed" }, { "name": "jump", "kind": "trigger" } ],
//!   "states": [
//!     { "name": "Idle", "clip": "Idle" },
//!     { "name": "Walk", "clip": "Walk" },
//!     { "name": "Jump", "clip": "Jump", "loop": false }
//!   ],
//!   "transitions": [
//!     { "from": "Idle", "to": "Walk", "when": "speed > 0.1" },
//!     { "from": "Walk", "to": "Idle", "when": "speed <= 0.1" },
//!     { "from": "*", "to": "Jump", "when": "jump", "fade": 0.1 },
//!     { "from": "Jump", "to": "Idle", "when": "finished" }
//!   ],
//!   "events": [ { "state": "Walk", "time": 0.5, "name": "step" } ]
//! }
//! ```
//!
//! A state plays on a **layer**: "" (the default) is the `Animator`, any other
//! name an `AnimationLayers` row. The states of one layer are that layer's
//! machine, and the first of them listed is where it starts. It is never put
//! on an entity, so a crowd sharing one machine carries none of it: the
//! per-character half is `components/animation_states.zig`.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const serialization = @import("../scene/serialization.zig");
const formats = @import("../project/formats.zig");
const Nearest = @import("../util/nearest_name.zig").Nearest;

const FieldDescriptor = component_meta.FieldDescriptor;
const RowsDescriptor = component_meta.RowsDescriptor;

/// Bytes of a name, the NUL included (a state's, a layer's, a parameter's).
pub const name_capacity: usize = 32;
/// Bytes of a clip's or a tree's name, the NUL included.
pub const clip_capacity: usize = 64;
/// Bytes of a transition's `when`, the NUL included.
pub const when_capacity: usize = 128;
/// Bytes of an event's name, the NUL included: room for an effect and the
/// bone it moves with (`effect:magic/slash@mixamorig:RightHand`).
pub const event_capacity: usize = 96;

pub const max_parameters: usize = 16;
pub const max_states: usize = 32;
pub const max_transitions: usize = 64;
pub const max_events: usize = 32;

/// Largest machine file read.
pub const max_bytes: usize = 128 * 1024;

/// What a `from` names to mean every state of the layer.
pub const any_state = "*";

/// What a parameter holds.
pub const ParameterKind = enum(u8) {
    /// A number.
    float = 0,
    /// A whole number: a value set is rounded.
    int = 1,
    /// true or false (1 or 0).
    bool = 2,
    /// Fired by a script, it waits until a transition takes it.
    trigger = 3,
};

pub const Parameter = struct {
    name: [name_capacity]u8 = @splat(0),
    name_len: u8 = 0,
    kind: ParameterKind = .float,
    /// Its value on a character that has not set it.
    value: f32 = 0,

    pub fn getName(self: *const Parameter) []const u8 {
        return self.name[0..self.name_len];
    }
};

pub const State = struct {
    name: [name_capacity]u8 = @splat(0),
    name_len: u8 = 0,
    /// "" for the `Animator`, else an `AnimationLayers` row's name.
    layer: [name_capacity]u8 = @splat(0),
    layer_len: u8 = 0,
    /// A clip of the model or a `BlendTree`'s name; "" plays nothing (a
    /// layer's bones go back to what is under it).
    clip: [clip_capacity]u8 = @splat(0),
    clip_len: u8 = 0,
    speed: f32 = 1,
    loop: bool = true,

    pub fn getName(self: *const State) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn getLayer(self: *const State) []const u8 {
        return self.layer[0..self.layer_len];
    }

    pub fn getClip(self: *const State) []const u8 {
        return self.clip[0..self.clip_len];
    }
};

pub const Transition = struct {
    /// A state's name, or `*` for any state of the layer `to` is on.
    from: [name_capacity]u8 = @splat(0),
    from_len: u8 = 0,
    to: [name_capacity]u8 = @splat(0),
    to_len: u8 = 0,
    /// The conditions, all of which must hold (`states_condition.zig`):
    /// `speed > 2, grounded, !crouch, jump, finished, time > 0.5`. Empty
    /// holds at once.
    when: [when_capacity]u8 = @splat(0),
    when_len: u8 = 0,
    /// Seconds the cross-fade into `to` takes; 0 cuts.
    fade: f32 = 0.15,

    pub fn getFrom(self: *const Transition) []const u8 {
        return self.from[0..self.from_len];
    }

    pub fn getTo(self: *const Transition) []const u8 {
        return self.to[0..self.to_len];
    }

    pub fn getWhen(self: *const Transition) []const u8 {
        return self.when[0..self.when_len];
    }

    pub fn fromAny(self: *const Transition) bool {
        return std.mem.eql(u8, self.getFrom(), any_state);
    }
};

pub const Event = struct {
    state: [name_capacity]u8 = @splat(0),
    state_len: u8 = 0,
    /// Seconds into the state; a looping clip's comes round again each
    /// time the clip does.
    time: f32 = 0,
    /// What a script's `animation_event` listener and a reaction row hear.
    name: [event_capacity]u8 = @splat(0),
    name_len: u8 = 0,

    pub fn getState(self: *const Event) []const u8 {
        return self.state[0..self.state_len];
    }

    pub fn getName(self: *const Event) []const u8 {
        return self.name[0..self.name_len];
    }
};

pub const Machine = struct {
    parameters: [max_parameters]Parameter = @splat(.{}),
    parameter_count: u8 = 0,
    states: [max_states]State = @splat(.{}),
    state_count: u8 = 0,
    transitions: [max_transitions]Transition = @splat(.{}),
    transition_count: u8 = 0,
    events: [max_events]Event = @splat(.{}),
    event_count: u8 = 0,

    pub fn parameterList(self: *const Machine) []const Parameter {
        return self.parameters[0..@min(self.parameter_count, max_parameters)];
    }

    pub fn stateList(self: *const Machine) []const State {
        return self.states[0..@min(self.state_count, max_states)];
    }

    pub fn transitionList(self: *const Machine) []const Transition {
        return self.transitions[0..@min(self.transition_count, max_transitions)];
    }

    pub fn eventList(self: *const Machine) []const Event {
        return self.events[0..@min(self.event_count, max_events)];
    }

    /// The parameter called `name`, or null.
    pub fn findParameter(self: *const Machine, name: []const u8) ?*const Parameter {
        for (self.parameterList()) |*parameter| {
            if (std.mem.eql(u8, parameter.getName(), name)) return parameter;
        }
        return null;
    }

    /// The state called `name`, or null.
    pub fn findState(self: *const Machine, name: []const u8) ?*const State {
        for (self.stateList()) |*state| {
            if (std.mem.eql(u8, state.getName(), name)) return state;
        }
        return null;
    }

    /// Where the machine of `layer` starts: its first state listed.
    pub fn firstStateOf(self: *const Machine, layer: []const u8) ?*const State {
        for (self.stateList()) |*state| {
            if (std.mem.eql(u8, state.getLayer(), layer)) return state;
        }
        return null;
    }

    /// The parameter a wrong `name` most likely meant, or null.
    pub fn nearestParameter(self: *const Machine, name: []const u8) ?[]const u8 {
        var nearest = Nearest.init(name);
        for (self.parameterList()) |*parameter| nearest.consider(parameter.getName());
        return nearest.best;
    }

    /// The state a wrong `name` most likely meant, or null.
    pub fn nearestState(self: *const Machine, name: []const u8) ?[]const u8 {
        var nearest = Nearest.init(name);
        for (self.stateList()) |*state| nearest.consider(state.getName());
        return nearest.best;
    }

    /// Whether any state plays on `layer`.
    pub fn hasLayer(self: *const Machine, layer: []const u8) bool {
        return self.firstStateOf(layer) != null;
    }

    /// The layer a wrong `name` most likely meant, or null.
    pub fn nearestLayer(self: *const Machine, name: []const u8) ?[]const u8 {
        var nearest = Nearest.init(name);
        for (self.stateList()) |*state| {
            if (state.layer_len > 0) nearest.consider(state.getLayer());
        }
        return nearest.best;
    }

    /// The layers the machine plays on, each once, in the order their first
    /// state is listed, into `out`.
    pub fn layerNames(self: *const Machine, out: [][]const u8) [][]const u8 {
        var count: usize = 0;
        for (self.stateList()) |*state| {
            const layer = state.getLayer();
            for (out[0..count]) |seen| {
                if (std.mem.eql(u8, seen, layer)) break;
            } else {
                if (count == out.len) break;
                out[count] = layer;
                count += 1;
            }
        }
        return out[0..count];
    }
};

const parameter_fields = [_]FieldDescriptor{
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "What transitions and scripts call it (speed, grounded, jump)." },
    .{ .name = "kind", .display_name = "Kind", .field_type = .enum_field, .tooltip = "float, int, bool, or trigger: fired by a script, it waits until a transition takes it." },
    .{ .name = "value", .display_name = "Value", .field_type = .float, .min = -1.0e9, .max = 1.0e9, .speed = 0.1, .tooltip = "Its value on a character that has not set it (1 or 0 for a bool)." },
};

const state_fields = [_]FieldDescriptor{
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "What transitions, events and scripts call this state; unique in the machine." },
    .{ .name = "layer", .display_name = "Layer", .field_type = .string, .len_field = "layer_len", .tooltip = "Empty for the Animator, else an AnimationLayers row's name. A layer's first state listed is where it starts." },
    .{ .name = "clip", .display_name = "Clip", .field_type = .string, .len_field = "clip_len", .tooltip = "A clip of the model or a BlendTree's name. Empty plays nothing." },
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = -10.0, .max = 10.0, .speed = 0.01, .tooltip = "Playback speed in this state." },
    .{ .name = "loop", .display_name = "Loop", .field_type = .bool, .tooltip = "Start the clip again at its end; off, it holds the last pose and is finished." },
};

const transition_fields = [_]FieldDescriptor{
    .{ .name = "from", .display_name = "From", .field_type = .string, .len_field = "from_len", .tooltip = "A state, or * for any state of the layer To is on (never To itself)." },
    .{ .name = "to", .display_name = "To", .field_type = .string, .len_field = "to_len", .tooltip = "The state it goes to." },
    .{ .name = "when", .display_name = "When", .field_type = .string, .len_field = "when_len", .tooltip = "Conditions, all of which must hold, separated by commas: speed > 2, grounded, !crouch, jump (a trigger), finished, time > 0.5, progress >= 0.9. Empty: at once." },
    .{ .name = "fade", .display_name = "Fade", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Seconds of cross-fade into To; 0 cuts." },
};

const event_fields = [_]FieldDescriptor{
    .{ .name = "state", .display_name = "State", .field_type = .string, .len_field = "state_len", .tooltip = "The state it happens in." },
    .{ .name = "time", .display_name = "Time", .field_type = .float, .min = 0.0, .max = 1.0e6, .speed = 0.01, .tooltip = "Seconds into the state; a looping clip's comes round again with the clip." },
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "What an animation_event listener and a reaction row hear (step, hit)." },
};

const rows = [_]RowsDescriptor{
    .{ .name = "parameters", .display_name = "Parameters", .row_name = "Parameter", .count_field = "parameter_count", .fields = &parameter_fields, .tooltip = "What the transitions read, and scripts set." },
    .{ .name = "states", .display_name = "States", .row_name = "State", .count_field = "state_count", .fields = &state_fields, .tooltip = "Each a clip or a tree on a layer." },
    .{ .name = "transitions", .display_name = "Transitions", .row_name = "Transition", .count_field = "transition_count", .fields = &transition_fields, .tooltip = "From * first, then the state's own, each in this order: the first whose conditions hold is taken." },
    .{ .name = "events", .display_name = "Events", .row_name = "Event", .count_field = "event_count", .fields = &event_fields, .tooltip = "Names heard at a time in a state." },
};

/// The file's description: what the field walker reads it with. Not a
/// registered component; a machine never sits on an entity.
pub const meta = component_meta.describeWithRows(Machine, .{
    .name = "AnimationMachine",
    .category = "Animation",
    .description = "An animation state machine file: parameters, states, transitions and events.",
}, &.{}, &rows);

pub const ParseError = error{
    /// Not JSON, or not a JSON object.
    InvalidJson,
    /// A key or value is not one a machine has; `Diag` says which.
    InvalidField,
    OutOfMemory,
};

/// Events a machine was read without: there is no room for their names. The
/// character moves all the same, and nothing hears of these.
pub const LeftOut = struct {
    count: usize = 0,
    /// The first of them: its number in the file, from 1, how its name begins
    /// and how many letters it has.
    number: usize = 0,
    begins: [event_capacity]u8 = undefined,
    begins_len: usize = 0,
    letters: usize = 0,

    fn note(self: *LeftOut, number: usize, name: []const u8) void {
        self.count += 1;
        if (self.count > 1) return;
        self.number = number;
        self.letters = name.len;
        var end = @min(name.len, self.begins.len);
        // Never half a letter.
        while (end > 0 and end < name.len and name[end] & 0xC0 == 0x80) end -= 1;
        @memcpy(self.begins[0..end], name[0..end]);
        self.begins_len = end;
    }

    /// "event 3 ("effect:...") is left out: ...", after the machine's path.
    pub fn format(self: *const LeftOut, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const cut: []const u8 = if (self.begins_len < self.letters) "..." else "";
        try writer.print("event {d} (\"{s}{s}\") is left out: its name is {d} letters long, and the most is {d}", .{ self.number, self.begins[0..self.begins_len], cut, self.letters, event_capacity - 1 });
        if (self.count > 1) try writer.print(" ({d} more {s} too)", .{ self.count - 1, if (self.count == 2) "is" else "are" });
    }
};

/// What went wrong, in the scene loader's words.
pub const Diag = struct {
    inner: serialization.Diag = .{},
    buffer: [160]u8 = undefined,
    length: usize = 0,
    /// What a machine that did read was read without.
    left_out: LeftOut = .{},

    pub fn message(self: *const Diag) []const u8 {
        if (self.length > 0) return self.buffer[0..self.length];
        return self.inner.message();
    }

    fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.buffer, fmt, args) catch return;
        self.length = written.len;
    }
};

/// Take the events with a name there is no room for out of `document`: one
/// long name is not the whole character standing still.
fn leaveOutLongNames(document: std.json.Value, left_out: *LeftOut) void {
    const events = document.object.getPtr("events") orelse return;
    if (events.* != .array) return;
    const list = &events.array;
    var kept: usize = 0;
    for (list.items, 1..) |event, number| {
        const name: std.json.Value = if (event == .object) event.object.get("name") orelse .null else .null;
        if (name == .string and name.string.len >= event_capacity) {
            left_out.note(number, name.string);
            continue;
        }
        list.items[kept] = event;
        kept += 1;
    }
    list.shrinkRetainingCapacity(kept);
}

/// Parse a machine file into `out`. An event whose name there is no room for
/// is left out, and `diag.left_out` says which.
pub fn parse(allocator: std.mem.Allocator, json: []const u8, out: *Machine, diag: *Diag) ParseError!void {
    diag.length = 0;
    diag.inner = .{};
    diag.left_out = .{};
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diag.set("not valid JSON ({s})", .{@errorName(err)});
            return error.InvalidJson;
        },
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        diag.set("expected a JSON object with parameters, states, transitions and events", .{});
        return error.InvalidJson;
    }
    const document = formats.today(parsed.arena.allocator(), .machine, parsed.value) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        var words: [256]u8 = undefined;
        diag.set("{s}", .{formats.why(&words, .machine, parsed.value, err)});
        return error.InvalidJson;
    };
    leaveOutLongNames(document, &diag.left_out);
    out.* = .{};
    serialization.applyComponentJsonDiag(&meta, @ptrCast(out), document, &diag.inner) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidField,
    };
}

/// A machine as its file, every key in the description's order. Caller frees.
pub fn encode(allocator: std.mem.Allocator, machine: *const Machine) error{OutOfMemory}![]u8 {
    var copy = machine.*;
    return formats.stamp(allocator, .machine, try serialization.componentToJson(allocator, &meta, @ptrCast(&copy)));
}

test {
    _ = @import("states_machine_tests.zig");
}
