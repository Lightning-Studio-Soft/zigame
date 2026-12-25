//! **Animation state machines in the tick** (docs/RENDERING.md → "Animation"
//! → "State machines"): every character with `AnimationStates` steps its
//! machine once a tick, first thing in `animation.tickWith`, so the clips it
//! chooses play from this very tick.
//!
//! A step, for each layer the machine plays on (the `Animator`, or an
//! `AnimationLayers` row by name):
//!
//!   1. the transitions: those from `*` first, then the current state's own,
//!      each in the file's order; the first whose conditions all hold is
//!      taken (one a step), and the triggers it read are spent;
//!   2. taking one writes the new state's clip, speed, loop and the
//!      transition's fade to the layer (or the `Animator`), whose own tick
//!      then cross-fades — the machine adds no blending of its own. A state
//!      whose clip is the one already playing keeps its clock;
//!   3. the time in the state moves on by `dt`, and so does the transition;
//!   4. the events of the state whose time falls in this step are told.
//!
//! The machine never touches a layer's `weight`: a script or the scene sets it.
//! Everything that decides the next step is a field of `AnimationStates`,
//! the `Animator` and `AnimationLayers` — but the `Animator`'s cross-fade,
//! which 1.0.0 kept out of a file: the first step after a load gives it back
//! from the machine's own row (`resumeFade`).
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const components = @import("../components/mod.zig");
const asset_path = @import("../assets/asset_path.zig");
const gltf = @import("../assets/gltf.zig");
const body_pose = @import("body_pose.zig");
const library_mod = @import("library.zig");
const layers_mod = @import("layers.zig");
const machine_mod = @import("states_machine.zig");
const condition_mod = @import("states_condition.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const AnimationStates = components.AnimationStates;
const LayerState = components.AnimationLayerState;
const Machine = machine_mod.Machine;
const State = machine_mod.State;
const Transition = machine_mod.Transition;

/// Told each event of a state as its time comes: the character, the event's
/// name, the state's, and the layer's (null for the `Animator`).
pub const EventHook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, entity: Entity, name: []const u8, state: []const u8, layer: ?[]const u8) void,
};

/// Step every character's machine by `dt`. Machines come from `library`
/// (none: nothing steps); `on_event` hears the events.
pub fn step(world: *World, library: ?*library_mod.Library, on_event: ?EventHook, dt: f32) void {
    const lib = library orelse return;
    if (dt == 0) return;
    const store = world.getStore(component_meta.typeId(AnimationStates)) orelse return;
    if (store.entities().len == 0) return;
    for (world.entitiesWith(AnimationStates)) |entity| {
        // One that lies limp stays in the state it fell in.
        if (body_pose.holdOf(world, entity) == .limp) continue;
        stepOne(world, entity, lib, on_event, dt);
    }
}

/// The machine `states` runs, or null when it names none that reads.
pub fn machineOf(library: *library_mod.Library, states: *const AnimationStates) ?*const Machine {
    return library.machine(states.getMachine());
}

fn stepOne(world: *World, entity: Entity, library: *library_mod.Library, on_event: ?EventHook, dt: f32) void {
    const states = world.getComponentMut(entity, AnimationStates) orelse return;
    const machine = machineOf(library, states) orelse return;
    const model: ?*const gltf.Model = if (animatedMesh(world, entity)) |mesh| (if (library.get(mesh)) |entry| &entry.model else null) else null;
    states.steps +%= 1;

    // A row for every layer the machine plays on, each starting in its
    // layer's first state.
    var names: [components.animation_states_mod.max_machine_layers][]const u8 = undefined;
    for (machine.layerNames(&names)) |layer| {
        if (states.findLayer(layer) != null) continue;
        const row = states.addLayer(layer) orelse break;
        enter(world, entity, row, machine.firstStateOf(layer).?, null, 0);
        row.started = true;
    }

    var spent: Spent = .{};
    for (states.layerListMut(), 0..) |*row, row_index| {
        if (row.held_steps > 0) {
            // A time line plays its own clips on this layer
            // (`story/clip_track.zig`): the state waits, its clock too.
            row.held_steps -= 1;
            if (row.held_steps > 0) continue;
            if (currentState(machine, row)) |back| enter(world, entity, row, back, null, held_fade);
        }
        var current = currentState(machine, row) orelse blk: {
            // A state the file no longer has (or none yet): the layer's
            // first, at once. A layer the machine no longer plays on is
            // left as it is.
            const first = machine.firstStateOf(row.getLayer()) orelse continue;
            enter(world, entity, row, first, null, 0);
            row.started = true;
            break :blk first;
        };
        if (!row.started) {
            row.started = true;
            resumeFade(world, entity, row, machine, current);
        }
        const reading = Reading{ .machine = machine, .states = states, .row = row, .state = current, .duration = durationOf(world, entity, model, current) };
        if (pick(machine, row, current, &reading)) |index| {
            const transition = &machine.transitions[index];
            spent.note(machine, transition.getWhen());
            const to = machine.findState(transition.getTo()).?;
            var taken = components.AnimationStatesTaken{ .step = states.steps, .row = @intCast(row_index), .transition = @intCast(index) };
            taken.from_len = copyName(&taken.from, current.getName());
            taken.to_len = copyName(&taken.to, to.getName());
            states.remember(taken);
            enter(world, entity, row, to, current, transition.fade);
            current = to;
        }

        const before = row.time;
        row.time += dt;
        if (row.from_len > 0) {
            const leaving = machine.findState(row.getFrom());
            row.from_time += (if (leaving) |state| state.speed else 1) * dt;
            row.fade_time += dt;
            if (row.fade_time >= row.fade) clearTransition(row);
        }
        if (on_event) |hook| tellEvents(hook, entity, machine, row, current, durationOf(world, entity, model, current), before);
    }
    for (spent.names[0..spent.count]) |name| states.dropParameter(name);
}

/// Seconds a character takes back to its state from a time line's last clip.
const held_fade: f32 = 0.2;

/// The state `row` is in, when the machine has it on that layer.
fn currentState(machine: *const Machine, row: *const LayerState) ?*const State {
    const state = machine.findState(row.getState()) orelse return null;
    return if (std.mem.eql(u8, state.getLayer(), row.getLayer())) state else null;
}

/// What the conditions of one layer's transitions read this step.
pub const Reading = struct {
    machine: *const Machine,
    states: *const AnimationStates,
    row: *const LayerState,
    state: *const State,
    /// Seconds the state's clip lasts, or null (a tree, no model).
    duration: ?f32,

    /// The value `condition` compares, or null when it names nothing.
    pub fn value(self: *const Reading, condition: condition_mod.Condition) ?f32 {
        return switch (condition.subject) {
            .time => self.row.time,
            .progress => self.progress(),
            .finished => if (self.progress() >= 1) 1 else 0,
            .parameter => parameterValue(self.machine, self.states, condition.name),
        };
    }

    /// How much of the state's clip has played: 1 is once through, and a
    /// clip that does not loop stops there.
    pub fn progress(self: *const Reading) f32 {
        const length = self.duration orelse return 0;
        if (!(length > 0)) return 0;
        const played = self.row.time * @abs(self.state.speed) / length;
        return if (self.state.loop) played else @min(played, 1);
    }
};

/// A parameter's value on this character: its own, else the machine's;
/// null for a name the machine does not declare.
pub fn parameterValue(machine: *const Machine, states: *const AnimationStates, name: []const u8) ?f32 {
    const declared = machine.findParameter(name) orelse return null;
    for (states.parameterList()) |*parameter| {
        if (std.mem.eql(u8, parameter.getName(), name)) return parameter.value;
    }
    return if (declared.kind == .trigger) 0 else declared.value;
}

/// Whether every condition of `when` holds. One that does not read never
/// holds (`zigame check` names it).
pub fn conditionsHold(when: []const u8, reading: *const Reading) bool {
    var conditions = condition_mod.Iterator.init(when);
    while (true) {
        const condition = (conditions.next() catch return false) orelse return true;
        const value = reading.value(condition) orelse return false;
        if (!condition_mod.holds(condition, value)) return false;
    }
}

/// The transition `row` takes from `current` this step: from `*` first, then
/// its own, each in the file's order.
fn pick(machine: *const Machine, row: *const LayerState, current: *const State, reading: *const Reading) ?usize {
    for ([_]bool{ true, false }) |from_any| {
        for (machine.transitionList(), 0..) |*transition, index| {
            if (transition.fromAny() != from_any) continue;
            const to = machine.findState(transition.getTo()) orelse continue;
            if (!std.mem.eql(u8, to.getLayer(), row.getLayer())) continue;
            if (from_any) {
                if (to == current) continue;
            } else if (!std.mem.eql(u8, transition.getFrom(), current.getName())) continue;
            if (conditionsHold(transition.getWhen(), reading)) return index;
        }
    }
    return null;
}

/// Into `to`: its clip, speed and loop on the layer, with `fade`; the row
/// keeps where the transition is. `from` null: the start, a cut.
fn enter(world: *World, entity: Entity, row: *LayerState, to: *const State, from: ?*const State, fade: f32) void {
    // The same clip keeps its clock, unless the state starts itself again.
    const restart = from == to;
    var same_clip = false;
    var old_time: f32 = 0;
    if (row.layer_len == 0) {
        if (world.getComponentMut(entity, components.Animator)) |animator| {
            same_clip = std.mem.eql(u8, animator.getClip(), to.getClip());
            old_time = animator.time;
            animator.setClip(to.getClip());
            animator.speed = to.speed;
            animator.loop = to.loop;
            animator.fade = fade;
            if (!same_clip or restart) animator.time = 0;
        }
    } else if (world.getComponentMut(entity, components.AnimationLayers)) |stack| {
        if (stack.find(row.getLayer())) |layer| {
            same_clip = std.mem.eql(u8, layer.getClip(), to.getClip());
            old_time = layer.time;
            layer.setClip(to.getClip());
            layer.speed = to.speed;
            layer.loop = to.loop;
            layer.fade = fade;
            if (!same_clip or restart) layer.time = 0;
        }
    }
    if (from != null and fade > 0 and !same_clip) {
        row.setFrom(from.?.getName());
        row.from_time = old_time;
        row.fade = fade;
        row.fade_time = 0;
    } else clearTransition(row);
    row.setState(to.getName());
    row.time = 0;
}

/// No transition running: every field of one at its default, so a file and a
/// digest of a machine at rest do not depend on what it did before.
fn clearTransition(row: *LayerState) void {
    row.setFrom("");
    row.from_time = 0;
    row.fade = 0;
    row.fade_time = 0;
}

/// A row's first step in this world: a loaded scene or save, which may also
/// have landed on a world that played on (a load applies onto the live
/// components). The layer plays the row's state as written (a cut, when it
/// plays something else), and the `Animator`, which keeps its cross-fade and
/// what it last saw out of a file (1.0.0's format), gets both from the row: no
/// fade from a clip it played before the load, the row's own when one runs. A
/// layer keeps its own (`AnimationLayers.from_clip`, `fade_left`).
fn resumeFade(world: *World, entity: Entity, row: *const LayerState, machine: *const Machine, current: *const State) void {
    if (row.layer_len != 0) {
        const stack = world.getComponentMut(entity, components.AnimationLayers) orelse return;
        const layer = stack.find(row.getLayer()) orelse return;
        if (std.mem.eql(u8, layer.getClip(), current.getClip())) return;
        layer.setClip(current.getClip());
        layer.speed = current.speed;
        layer.loop = current.loop;
        return;
    }
    const animator = world.getComponentMut(entity, components.Animator) orelse return;
    if (!std.mem.eql(u8, animator.getClip(), current.getClip())) {
        animator.setClip(current.getClip());
        animator.speed = current.speed;
        animator.loop = current.loop;
    }
    const clip = animator.getClip();
    @memcpy(animator.seen_clip[0..clip.len], clip);
    animator.seen_clip_len = @intCast(clip.len);
    animator.seen_time = animator.time;
    animator.seen_loop = animator.loop;
    animator.seen_speed = animator.speed;
    animator.from_clip_len = 0;
    if (row.from_len == 0) return;
    const leaving = machine.findState(row.getFrom()) orelse return;
    const from_clip = leaving.getClip();
    if (from_clip.len == 0 or from_clip.len >= animator.from_clip.len) return;
    @memcpy(animator.from_clip[0..from_clip.len], from_clip);
    animator.from_clip_len = @intCast(from_clip.len);
    animator.from_time = row.from_time;
    animator.from_loop = leaving.loop;
    animator.from_speed = leaving.speed;
    animator.fade = row.fade;
    animator.fade_elapsed = row.fade_time;
}

/// The events of `state` whose time falls in [before, row.time): each is
/// told once a step; a looping clip's come round again with the clip.
fn tellEvents(hook: EventHook, entity: Entity, machine: *const Machine, row: *const LayerState, state: *const State, duration: ?f32, before: f32) void {
    const period: ?f32 = if (state.loop and duration != null and duration.? > 0 and @abs(state.speed) > 0) duration.? / @abs(state.speed) else null;
    for (machine.eventList()) |*event| {
        if (!std.mem.eql(u8, event.getState(), state.getName())) continue;
        if (!falls(event.time, before, row.time, period)) continue;
        hook.call(hook.ctx, entity, event.getName(), state.getName(), if (row.layer_len == 0) null else row.getLayer());
    }
}

/// Whether `at` (or, every `period`, a time after it) lies in [from, to).
pub fn falls(at: f32, from: f32, to: f32, period: ?f32) bool {
    if (at >= to) return false;
    if (at >= from) return true;
    const every = period orelse return false;
    const rounds = @ceil((from - at) / every);
    return at + rounds * every < to;
}

/// Seconds the state's clip lasts on `model`: null for a tree, a missing
/// clip or no model.
fn durationOf(world: *const World, entity: Entity, model: ?*const gltf.Model, state: *const State) ?f32 {
    const loaded = model orelse return null;
    if (layers_mod.treeEntity(world, entity, state.getClip()) != null) return null;
    const clip = loaded.findAnimation(state.getClip()) orelse return null;
    return clip.duration;
}

/// The triggers taken this step, spent once every layer has read them.
const Spent = struct {
    names: [machine_mod.max_parameters][]const u8 = undefined,
    count: usize = 0,

    fn note(self: *Spent, machine: *const Machine, when: []const u8) void {
        var conditions = condition_mod.Iterator.init(when);
        while (conditions.next() catch null) |condition| {
            if (condition.subject != .parameter or condition.op != .truthy) continue;
            const parameter = machine.findParameter(condition.name) orelse continue;
            if (parameter.kind != .trigger or self.count == self.names.len) continue;
            self.names[self.count] = parameter.getName();
            self.count += 1;
        }
    }
};

/// The model file `entity` draws, or null for a primitive mesh or none.
fn animatedMesh(world: *const World, entity: Entity) ?[]const u8 {
    const renderer = world.getComponent(entity, components.MeshRenderer) orelse return null;
    return if (asset_path.isAssetRef(renderer.getMesh())) renderer.getMesh() else null;
}

fn copyName(buffer: []u8, text: []const u8) u8 {
    const length = @min(text.len, buffer.len - 1);
    @memcpy(buffer[0..length], text[0..length]);
    @memset(buffer[length..], 0);
    return @intCast(length);
}

test {
    _ = @import("states_tests.zig");
}
