//! `zigame check` for animation state machines (docs/RENDERING.md →
//! "Animation" → "State machines"): the file a character names, every name
//! the machine is written with, asked of what has to have it — the machine
//! itself (its states and parameters), the model (its clips and trees) and
//! the character (its `Animator`, its layers). A machine that names nothing
//! real stands still, and a character that stays idle does not say why.
//!
//! An **error** is something that cannot work as written (a file that is not
//! there or does not read, a transition to no state, a condition on no
//! parameter, a clip the model lacks, a layer the character lacks); a
//! **warning** plays, but not as it reads (a parameter twice, a trigger read
//! with an operator, a start state the machine lacks, an effect or a bone an
//! event names that is not there). An unknown name comes with the nearest
//! real one.
//!
//! A machine shared by a crowd is checked once for itself and once for each
//! model it plays on; each character for what is its own.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const project_mod = @import("project.zig");
const asset_path = @import("../assets/asset_path.zig");
const gltf = @import("../assets/gltf.zig");
const machine_mod = @import("../animation/states_machine.zig");
const condition_mod = @import("../animation/states_condition.zig");
const layer_names = @import("../animation/layer_names.zig");
const layer_check = @import("layer_check.zig");
const effects_check = @import("effects_check.zig");
const event_name = @import("../effects/event_name.zig");
const behaviour = @import("behaviour.zig");
const Nearest = @import("../util/nearest_name.zig").Nearest;

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Machine = machine_mod.Machine;

/// Check the state machine of every entity in `world`. `collector` has
/// `add(severity, path, line, comptime fmt, args)`.
pub fn check(allocator: Allocator, collector: anytype, project: *const project_mod.Project, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    var seen: Seen = .{};
    defer seen.deinit(allocator);
    var loaded: layer_check.Loaded = .{};
    defer loaded.deinit();
    for (world.entitiesWith(components.AnimationStates)) |entity| {
        const states = world.getComponent(entity, components.AnimationStates) orelse continue;
        var buffer: [96]u8 = undefined;
        const label = labelOf(world, entity, &buffer);
        const path = states.getMachine();
        if (path.len == 0) {
            try collector.add(.err, rel, null, "{s}: AnimationStates names no machine: set machine to a file under assets/ (assets/animations/hero.states.json)", .{label});
            continue;
        }
        const machine = (try seen.machine(allocator, collector, project, rel, label, path)) orelse continue;
        try checkCharacter(collector, world, entity, states, machine, .{ .rel = rel, .label = label, .path = path });

        const renderer = world.getComponent(entity, components.MeshRenderer) orelse continue;
        const mesh = asset_path.parseRef(renderer.getMesh()).path;
        if (asset_path.kindOf(mesh) != .gltf) continue;
        if (!try seen.firstPair(allocator, path, mesh)) continue;
        const model = (try loaded.get(allocator, project, mesh)) orelse continue;
        try checkClips(collector, world, entity, machine, model, .{ .rel = rel, .label = label, .path = path }, mesh);
        if (behaviour.of(project.manifest()).animations_play_effects) try checkBones(collector, machine, model, .{ .rel = rel, .label = label, .path = path }, mesh);
    }
}

/// Where a finding is, for its message.
const Where = struct { rel: []const u8, label: []const u8, path: []const u8 };

/// Everything in the machine that does not depend on who plays it. Reported
/// against the machine's own file.
pub fn checkMachine(collector: anytype, machine: *const Machine, path: []const u8) error{OutOfMemory}!void {
    if (machine.stateList().len == 0) {
        try collector.add(.err, path, null, "the machine has no states: add one with a name and a clip", .{});
        return;
    }
    for (machine.parameterList(), 0..) |*parameter, index| {
        const name = parameter.getName();
        if (name.len == 0) try collector.add(.err, path, null, "parameter {d} has no name", .{index + 1});
        if (condition_mod.isReserved(name)) try collector.add(.err, path, null, "a parameter may not be called \"{s}\": time, progress and finished are the machine's own words", .{name});
        for (machine.parameterList()[0..index]) |*earlier| {
            if (name.len > 0 and std.mem.eql(u8, earlier.getName(), name)) {
                try collector.add(.warn, path, null, "two parameters are called \"{s}\"; the first is used", .{name});
                break;
            }
        }
    }
    for (machine.stateList(), 0..) |*state, index| {
        const name = state.getName();
        if (name.len == 0) try collector.add(.err, path, null, "state {d} has no name", .{index + 1});
        for (machine.stateList()[0..index]) |*earlier| {
            if (name.len > 0 and std.mem.eql(u8, earlier.getName(), name)) {
                try collector.add(.err, path, null, "two states are called \"{s}\"; a state's name is the whole machine's, even on two layers", .{name});
                break;
            }
        }
    }
    for (machine.transitionList(), 1..) |*transition, number| {
        const to = machine.findState(transition.getTo());
        if (to == null) {
            var hint = Hint.of(machine.nearestState(transition.getTo()));
            try collector.add(.err, path, null, "transition {d} goes to \"{s}\", which is no state{s}", .{ number, transition.getTo(), hint.text() });
        }
        if (!transition.fromAny()) {
            if (machine.findState(transition.getFrom())) |from| {
                if (to != null and !std.mem.eql(u8, from.getLayer(), to.?.getLayer())) {
                    try collector.add(.err, path, null, "transition {d} goes from \"{s}\" on {f} to \"{s}\" on {f}: a transition stays on its layer", .{ number, from.getName(), LayerName{ .name = from.getLayer() }, to.?.getName(), LayerName{ .name = to.?.getLayer() } });
                }
            } else if (transition.from_len == 0) {
                try collector.add(.err, path, null, "transition {d} has no from: write a state's name, or * for any", .{number});
            } else {
                var hint = Hint.of(machine.nearestState(transition.getFrom()));
                try collector.add(.err, path, null, "transition {d} leaves \"{s}\", which is no state{s}", .{ number, transition.getFrom(), hint.text() });
            }
        }
        try checkWhen(collector, machine, transition.getWhen(), path, number);
    }
    for (machine.eventList(), 1..) |*event, number| {
        if (machine.findState(event.getState()) != null) continue;
        var hint = Hint.of(machine.nearestState(event.getState()));
        try collector.add(.err, path, null, "event {d} (\"{s}\") is in \"{s}\", which is no state{s}", .{ number, event.getName(), event.getState(), hint.text() });
    }
}

fn checkWhen(collector: anytype, machine: *const Machine, when: []const u8, path: []const u8, number: usize) error{OutOfMemory}!void {
    _ = condition_mod.validate(when) catch |err| {
        return collector.add(.err, path, null, "transition {d}: \"{s}\" does not read: {s}", .{ number, when, condition_mod.describe(err) });
    };
    var conditions = condition_mod.Iterator.init(when);
    while (conditions.next() catch null) |condition| {
        if (condition.subject != .parameter) continue;
        const parameter = machine.findParameter(condition.name) orelse {
            var hint = Hint.of(machine.nearestParameter(condition.name));
            try collector.add(.err, path, null, "transition {d} reads \"{s}\", which is no parameter{s}; it is never taken", .{ number, condition.name, hint.text() });
            continue;
        };
        if (parameter.kind == .trigger and condition.op != .truthy) {
            try collector.add(.warn, path, null, "transition {d} reads the trigger \"{s}\" with {s}: a trigger is written alone, and is spent when taken", .{ number, condition.name, condition.op.text() });
        }
    }
}

/// What the character itself brings: an `Animator` for the states on it, the
/// layers the machine plays on, the parameters and states it names.
fn checkCharacter(collector: anytype, world: *const World, entity: Entity, states: *const components.AnimationStates, machine: *const Machine, where: Where) error{OutOfMemory}!void {
    var names: [components.animation_states_mod.max_machine_layers][]const u8 = undefined;
    const stack = world.getComponent(entity, components.AnimationLayers);
    for (machine.layerNames(&names)) |layer| {
        if (layer.len == 0) {
            if (world.getComponent(entity, components.Animator) == null) {
                try collector.add(.err, where.rel, null, "{s}: the machine {s} plays states on the Animator, which this entity lacks", .{ where.label, where.path });
            }
            continue;
        }
        if (stack) |rows| if (rowNamed(rows, layer)) continue;
        var nearest = Nearest.init(layer);
        if (stack) |rows| for (rows.list()) |*row| nearest.consider(row.getName());
        var hint = Hint.of(nearest.best);
        try collector.add(.err, where.rel, null, "{s}: the machine {s} plays states on the layer \"{s}\", which this entity's AnimationLayers lacks{s}", .{ where.label, where.path, layer, hint.text() });
    }
    for (states.parameterList()) |*parameter| {
        if (machine.findParameter(parameter.getName()) != null) continue;
        var hint = Hint.of(machine.nearestParameter(parameter.getName()));
        try collector.add(.err, where.rel, null, "{s}: AnimationStates sets \"{s}\", which {s} does not declare{s}", .{ where.label, parameter.getName(), where.path, hint.text() });
    }
    for (states.layerList()) |*row| {
        if (machine.findState(row.getState()) != null) continue;
        var hint = Hint.of(machine.nearestState(row.getState()));
        try collector.add(.warn, where.rel, null, "{s}: AnimationStates starts {f} in \"{s}\", which {s} does not have{s}; it starts in the layer's first state", .{ where.label, LayerName{ .name = row.getLayer() }, row.getState(), where.path, hint.text() });
    }
}

fn rowNamed(stack: *const components.AnimationLayers, name: []const u8) bool {
    for (stack.list()) |*row| {
        if (std.mem.eql(u8, row.getName(), name)) return true;
    }
    return false;
}

/// Each state's clip, asked of the model (a clip of it, or a tree the entity
/// or a child of it holds).
fn checkClips(collector: anytype, world: *const World, entity: Entity, machine: *const Machine, model: *const gltf.Model, where: Where, mesh: []const u8) error{OutOfMemory}!void {
    for (machine.stateList()) |*state| {
        const clip = state.getClip();
        if (clip.len == 0 or layer_names.plays(world, entity, model, clip)) continue;
        var hint = Hint.of(layer_names.nearestClip(model, clip));
        try collector.add(.err, where.rel, null, "{s}: the state \"{s}\" of {s} plays \"{s}\", which is no clip of {s} and no BlendTree on this entity or a child of it{s}", .{ where.label, state.getName(), where.path, clip, mesh, hint.text() });
    }
}

/// The bones its events play effects on, asked of the model: an effect whose
/// bone is not there plays at the character's own place, which is no error.
fn checkBones(collector: anytype, machine: *const Machine, model: *const gltf.Model, where: Where, mesh: []const u8) error{OutOfMemory}!void {
    for (machine.eventList(), 1..) |*event, number| {
        const named = event_name.read(event.getName()) orelse continue;
        if (named.bone.len == 0 or layer_names.hasBone(model, named.bone)) continue;
        var hint = Hint.of(layer_names.nearestBone(model, named.bone));
        try collector.add(.warn, where.rel, null, "{s}: event {d} of {s} plays \"{s}\" on the bone \"{s}\", which {s} does not have{s}; it plays at the character's own place", .{ where.label, number, where.path, named.effect, named.bone, mesh, hint.text() });
    }
}

/// The effects its events play. A warning: a game may call an event of its own
/// so.
fn checkEffects(allocator: Allocator, collector: anytype, project: *const project_mod.Project, machine: *const Machine, path: []const u8) error{OutOfMemory}!void {
    if (!behaviour.of(project.manifest()).animations_play_effects) return;
    for (machine.eventList(), 1..) |*event, number| {
        const named = event_name.read(event.getName()) orelse continue;
        var buffer: [24]u8 = undefined;
        try effects_check.checkEvent(allocator, collector, project, path, std.fmt.bufPrint(&buffer, "event {d}", .{number}) catch "an event", named.effect);
    }
}

/// The machines read so far by path (each checked once), and the machine and
/// model pairs whose clips are checked.
const Seen = struct {
    machines: std.StringHashMapUnmanaged(?*Machine) = .empty,
    pairs: std.StringHashMapUnmanaged(void) = .empty,

    fn deinit(self: *Seen, allocator: Allocator) void {
        var entries = self.machines.iterator();
        while (entries.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.*) |owned| allocator.destroy(owned);
        }
        self.machines.deinit(allocator);
        var pairs = self.pairs.keyIterator();
        while (pairs.next()) |key| allocator.free(key.*);
        self.pairs.deinit(allocator);
    }

    /// The machine at `path`, read and checked the first time it is named.
    fn machine(self: *Seen, allocator: Allocator, collector: anytype, project: *const project_mod.Project, rel: []const u8, label: []const u8, path: []const u8) error{OutOfMemory}!?*const Machine {
        if (self.machines.get(path)) |known| return known;
        const read = try readMachine(allocator, collector, project, rel, label, path);
        const key = try allocator.dupe(u8, path);
        self.machines.put(allocator, key, read) catch |err| {
            allocator.free(key);
            if (read) |one| allocator.destroy(one);
            return err;
        };
        if (read) |one| {
            try checkMachine(collector, one, path);
            try checkEffects(allocator, collector, project, one, path);
        }
        return read;
    }

    /// Whether `path` on `mesh` is met for the first time.
    fn firstPair(self: *Seen, allocator: Allocator, path: []const u8, mesh: []const u8) error{OutOfMemory}!bool {
        const key = try std.fmt.allocPrint(allocator, "{s}\x00{s}", .{ path, mesh });
        if (self.pairs.contains(key)) {
            allocator.free(key);
            return false;
        }
        self.pairs.put(allocator, key, {}) catch |err| {
            allocator.free(key);
            return err;
        };
        return true;
    }
};

fn readMachine(allocator: Allocator, collector: anytype, project: *const project_mod.Project, rel: []const u8, label: []const u8, path: []const u8) error{OutOfMemory}!?*Machine {
    if (asset_path.escapesProject(path)) {
        try collector.add(.err, rel, null, "{s}: AnimationStates names the machine \"{s}\", which is outside the project", .{ label, path });
        return null;
    }
    const bytes = project.readFile(allocator, path, machine_mod.max_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => {
            try collector.add(.err, rel, null, "{s}: AnimationStates names the machine \"{s}\", which is not there", .{ label, path });
            return null;
        },
        else => {
            try collector.add(.err, rel, null, "{s}: cannot read the machine {s} ({s})", .{ label, path, @errorName(err) });
            return null;
        },
    };
    defer allocator.free(bytes);
    const machine = try allocator.create(Machine);
    var diag: machine_mod.Diag = .{};
    machine_mod.parse(allocator, bytes, machine, &diag) catch |err| {
        allocator.destroy(machine);
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try collector.add(.err, path, null, "not an animation state machine: {s}", .{diag.message()});
        return null;
    };
    errdefer allocator.destroy(machine);
    if (diag.left_out.count > 0) try collector.add(.err, path, null, "{f}", .{&diag.left_out});
    return machine;
}

/// `the Animator` or `the layer "Arms"`, in a message.
const LayerName = struct {
    name: []const u8,

    pub fn format(self: LayerName, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.name.len == 0) return writer.writeAll("the Animator");
        try writer.print("the layer \"{s}\"", .{self.name});
    }
};

/// `, did you mean "Walk"?` in a message's middle, or nothing.
const Hint = struct {
    buffer: [128]u8 = undefined,
    length: usize = 0,

    fn of(nearest: ?[]const u8) Hint {
        var hint: Hint = .{};
        const name = nearest orelse return hint;
        const written = std.fmt.bufPrint(&hint.buffer, " (did you mean \"{s}\"?)", .{name}) catch return hint;
        hint.length = written.len;
        return hint;
    }

    fn text(self: *const Hint) []const u8 {
        return self.buffer[0..self.length];
    }
};

fn labelOf(world: *const World, entity: Entity, buffer: []u8) []const u8 {
    if (world.getName(entity)) |name| {
        return std.fmt.bufPrint(buffer, "\"{s}\" (id {d})", .{ name, entity }) catch "entity";
    }
    return std.fmt.bufPrint(buffer, "entity {d}", .{entity}) catch "entity";
}

test {
    _ = @import("states_check_tests.zig");
}
