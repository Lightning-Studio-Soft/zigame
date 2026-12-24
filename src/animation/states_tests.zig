//! Animation state machines in the tick (docs/RENDERING.md → "Animation" →
//! "State machines"): where a machine starts, the transitions it takes and in
//! what order, triggers, one-shots, a machine on a layer, events, and the
//! state a save and a rollback carry. The rig is `puppet_fixture.zig`.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const components = @import("../components/mod.zig");
const digest = @import("../harness/digest.zig");
const save = @import("../save/save.zig");
const system = @import("system.zig");
const layers = @import("layers.zig");
const states = @import("states.zig");
const machine_mod = @import("states_machine.zig");
const library_mod = @import("library.zig");
const puppet = @import("puppet_fixture.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const testing = std.testing;
/// A power of two, so a time of so many steps is exact.
const step: f32 = 1.0 / 64.0;

/// The machine the tests run: Idle, Walk and Run on the `Animator` by
/// `speed`, Jump from anywhere on a trigger, and an attack on the Arms layer.
/// Puppet clips: Stand, Walk and Lunge last 1 s, Slash 0.5 s.
pub const hero_json =
    \\{
    \\  "parameters": [
    \\    { "name": "speed" },
    \\    { "name": "grounded", "kind": "bool", "value": 1 },
    \\    { "name": "jump", "kind": "trigger" },
    \\    { "name": "attack", "kind": "trigger" }
    \\  ],
    \\  "states": [
    \\    { "name": "Idle", "clip": "Stand" },
    \\    { "name": "Walk", "clip": "Walk" },
    \\    { "name": "Run", "clip": "Walk", "speed": 2 },
    \\    { "name": "Jump", "clip": "Lunge", "loop": false },
    \\    { "name": "Rest", "layer": "Arms", "clip": "" },
    \\    { "name": "Attack", "layer": "Arms", "clip": "Slash", "loop": false }
    \\  ],
    \\  "transitions": [
    \\    { "from": "Idle", "to": "Walk", "when": "speed > 0.1", "fade": 0.2 },
    \\    { "from": "Walk", "to": "Idle", "when": "speed <= 0.1", "fade": 0.2 },
    \\    { "from": "Walk", "to": "Run", "when": "speed > 3" },
    \\    { "from": "Run", "to": "Walk", "when": "speed <= 3" },
    \\    { "from": "*", "to": "Jump", "when": "jump, grounded", "fade": 0.1 },
    \\    { "from": "Jump", "to": "Idle", "when": "finished" },
    \\    { "from": "Rest", "to": "Attack", "when": "attack", "fade": 0.05 },
    \\    { "from": "Attack", "to": "Rest", "when": "finished", "fade": 0.2 }
    \\  ],
    \\  "events": [
    \\    { "state": "Walk", "time": 0.5, "name": "step" },
    \\    { "state": "Attack", "time": 0.25, "name": "hit" },
    \\    { "state": "Jump", "name": "takeoff" }
    \\  ]
    \\}
;

pub const hero_path = "assets/animations/hero.states.json";

/// The puppet in a world with the hero machine, the library that reads both.
const Stage = struct {
    project: puppet.PuppetProject,
    library: library_mod.Library,
    world: World,
    entity: Entity,
    heard: Heard = .{},

    /// What the event hook was told, in order.
    const Heard = struct {
        count: u32 = 0,
        names: [16][16]u8 = @splat(@splat(0)),
        layered: [16]bool = @splat(false),

        fn note(ctx: *anyopaque, _: Entity, event_name: []const u8, _: []const u8, layer: ?[]const u8) void {
            const self: *Heard = @ptrCast(@alignCast(ctx));
            if (self.count < self.names.len) {
                const length = @min(event_name.len, 15);
                @memcpy(self.names[self.count][0..length], event_name[0..length]);
                self.layered[self.count] = layer != null;
            }
            self.count += 1;
        }

        fn name(self: *const Heard, index: usize) []const u8 {
            return std.mem.sliceTo(&self.names[index], 0);
        }
    };

    fn init() !*Stage {
        const self = try testing.allocator.create(Stage);
        errdefer testing.allocator.destroy(self);
        self.* = .{
            .project = try puppet.PuppetProject.init(),
            .library = library_mod.Library.init(testing.allocator),
            .world = World.init(testing.allocator),
            .entity = undefined,
        };
        self.library.setRoot(self.project.root());
        try putMachine(&self.library, hero_json);
        self.entity = try spawn(&self.world);
        return self;
    }

    fn deinit(self: *Stage) void {
        self.world.deinit();
        self.library.deinit();
        self.project.deinit();
        testing.allocator.destroy(self);
    }

    fn tick(self: *Stage, dt: f32) void {
        system.tickWith(&self.world, .{ .library = &self.library, .on_event = .{ .ctx = &self.heard, .call = Heard.note } }, dt);
    }

    fn ticks(self: *Stage, count: usize) void {
        for (0..count) |_| self.tick(step);
    }

    fn machine(self: *Stage) *components.AnimationStates {
        return self.world.getComponentMut(self.entity, components.AnimationStates).?;
    }

    fn state(self: *Stage, layer: []const u8) []const u8 {
        return self.machine().findLayer(layer).?.getState();
    }

    fn set(self: *Stage, name: []const u8, value: f32) void {
        _ = self.machine().setParameter(name, value);
    }

    fn animator(self: *Stage) *components.Animator {
        return self.world.getComponentMut(self.entity, components.Animator).?;
    }

    fn arms(self: *Stage) *components.AnimationLayer {
        return self.world.getComponentMut(self.entity, components.AnimationLayers).?.find("Arms").?;
    }
};

fn putMachine(library: *library_mod.Library, json: []const u8) !void {
    var machine: machine_mod.Machine = .{};
    var diag: machine_mod.Diag = .{};
    machine_mod.parse(testing.allocator, json, &machine, &diag) catch |err| {
        std.debug.print("the test machine does not read: {s}\n", .{diag.message()});
        return err;
    };
    try library.machines.put(testing.allocator, hero_path, machine);
}

fn spawn(world: *World) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, components.Transform, .{});
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/puppet.glb");
    try world.setComponent(entity, components.MeshRenderer, renderer);
    try world.setComponent(entity, components.Animator, .{});
    var stack = components.AnimationLayers{};
    stack.add("Arms", "").?.setBones("Spine");
    try world.setComponent(entity, components.AnimationLayers, stack);
    var machine = components.AnimationStates{};
    machine.setMachine(hero_path);
    try world.setComponent(entity, components.AnimationStates, machine);
    // In a save, as a game's player character is.
    try world.setComponent(entity, components.Persist, .{});
    return entity;
}

test "a machine starts each of its layers in that layer's first state, playing its clip" {
    const stage = try Stage.init();
    defer stage.deinit();
    stage.tick(step);
    try testing.expectEqualStrings("Idle", stage.state(""));
    try testing.expectEqualStrings("Rest", stage.state("Arms"));
    try testing.expectEqualStrings("Stand", stage.animator().getClip());
    try testing.expectEqualStrings("", stage.arms().getClip());
    try testing.expectApproxEqAbs(step, stage.machine().findLayer("").?.time, 1e-6);
    // Nothing fades at the start.
    try testing.expectEqual(@as(f32, 1), stage.animator().fadeWeight());
    try testing.expectEqual(@as(u8, 0), stage.machine().history_count);
}

test "a time line holds a layer: the state waits under its clip and is back, faded, when it lets go" {
    const stage = try Stage.init();
    defer stage.deinit();
    stage.set("speed", 1);
    stage.ticks(30);
    try testing.expectEqualStrings("Walk", stage.state(""));
    const waited = stage.machine().findLayer("").?.time;
    // Asked again every step, as `story/clip_track.zig` does, with its own clip on.
    for (0..20) |_| {
        stage.machine().findLayer("").?.held_steps = 2;
        stage.animator().setClip("Bow");
        stage.tick(step);
    }
    try testing.expectEqualStrings("Bow", stage.animator().getClip());
    try testing.expectEqualStrings("Walk", stage.state(""));
    try testing.expectEqual(waited, stage.machine().findLayer("").?.time);
    // A layer nobody holds goes on.
    try testing.expect(stage.machine().findLayer("Arms").?.time > waited);
    // Let go: one step of grace, then its own clip fades in over the other.
    stage.ticks(2);
    try testing.expectEqualStrings("Walk", stage.animator().getClip());
    try testing.expectEqualStrings("Bow", stage.animator().getFromClip());
    try testing.expectApproxEqAbs(@as(f32, 0.2), stage.animator().fade, 1e-6);
    try testing.expectEqualStrings("Walk", stage.state(""));
}

test "a parameter takes the transition whose conditions hold, and the clip cross-fades over its fade" {
    const stage = try Stage.init();
    defer stage.deinit();
    stage.ticks(30);
    stage.set("speed", 1);
    stage.tick(step);
    try testing.expectEqualStrings("Walk", stage.state(""));
    try testing.expectEqualStrings("Walk", stage.animator().getClip());
    try testing.expectEqualStrings("Stand", stage.animator().getFromClip());
    try testing.expectApproxEqAbs(@as(f32, 0.2), stage.animator().fade, 1e-6);
    try testing.expectApproxEqAbs(step, stage.animator().time, 1e-6);
    const row = stage.machine().findLayer("").?;
    try testing.expectEqualStrings("Idle", row.getFrom());
    try testing.expectEqual(step, row.fade_time);
    try testing.expectApproxEqAbs(step / 0.2, row.fadeWeight(), 1e-5);

    // The transition's fields go back to rest with the fade.
    stage.ticks(12);
    try testing.expectEqualStrings("", stage.machine().findLayer("").?.getFrom());
    try testing.expectEqual(@as(f32, 0), stage.machine().findLayer("").?.fade_time);
    try testing.expectEqualStrings("", stage.animator().getFromClip());

    // Back below the line: back to Idle.
    stage.set("speed", 0);
    stage.tick(step);
    try testing.expectEqualStrings("Idle", stage.state(""));
    var taken: [components.animation_states_mod.history_capacity]components.AnimationStatesTaken = undefined;
    const recent = stage.machine().recent(&taken);
    try testing.expectEqual(@as(usize, 2), recent.len);
    try testing.expectEqualStrings("Idle", recent[0].getFrom());
    try testing.expectEqualStrings("Walk", recent[0].getTo());
    try testing.expectEqual(@as(u16, 0), recent[0].transition);
    try testing.expectEqualStrings("Walk", recent[1].getFrom());
    try testing.expectEqualStrings("Idle", recent[1].getTo());
    try testing.expectEqual(@as(u32, 13), recent[1].step - recent[0].step);
}

test "a state on the same clip keeps its clock: Walk to Run is a change of speed, not a cut" {
    const stage = try Stage.init();
    defer stage.deinit();
    stage.set("speed", 1);
    stage.ticks(31);
    try testing.expectEqualStrings("Walk", stage.state(""));
    const before = stage.animator().time;
    stage.set("speed", 4);
    stage.tick(step);
    try testing.expectEqualStrings("Run", stage.state(""));
    try testing.expectEqualStrings("Walk", stage.animator().getClip());
    try testing.expectApproxEqAbs(before + 2 * step, stage.animator().time, 1e-5);
    try testing.expectEqualStrings("", stage.animator().getFromClip());
    try testing.expectEqualStrings("", stage.machine().findLayer("").?.getFrom());
}

test "from any state comes first, and a trigger waits until a transition takes it" {
    const stage = try Stage.init();
    defer stage.deinit();
    stage.set("grounded", 0);
    stage.set("jump", 1);
    stage.set("speed", 1);
    stage.tick(step);
    // Not grounded: Jump cannot be taken; Idle's own Walk is.
    try testing.expectEqualStrings("Walk", stage.state(""));
    stage.ticks(5);
    try testing.expectEqual(@as(f32, 1), stage.machine().findParameter("jump").?.value);
    stage.set("grounded", 1);
    stage.tick(step);
    try testing.expectEqualStrings("Jump", stage.state(""));
    try testing.expectEqualStrings("Lunge", stage.animator().getClip());
    try testing.expect(!stage.animator().loop);
    // Taken, the trigger is spent: its row is gone.
    try testing.expect(stage.machine().findParameter("jump") == null);
    // From any state never goes to the state it is in.
    stage.set("jump", 1);
    stage.ticks(3);
    try testing.expectEqualStrings("Jump", stage.state(""));
    try testing.expectEqual(4 * step, stage.machine().findLayer("").?.time);

    // Both hold from Idle, its own Walk (speed > 0.1) and "*" to Jump (the
    // trigger, on the ground): from any state is tried first.
    const both = try Stage.init();
    defer both.deinit();
    both.set("speed", 1);
    both.set("jump", 1);
    both.tick(step);
    try testing.expectEqualStrings("Jump", both.state(""));
}

test "a one-shot state is finished when its clip has played, and the next transition follows" {
    const stage = try Stage.init();
    defer stage.deinit();
    stage.set("jump", 1);
    stage.tick(step);
    try testing.expectEqualStrings("Jump", stage.state(""));
    // Lunge lasts 1 s, 64 steps: the step after the 64th in it is when it
    // has played through.
    stage.ticks(63);
    try testing.expectEqualStrings("Jump", stage.state(""));
    stage.tick(step);
    try testing.expectEqualStrings("Idle", stage.state(""));
    // Jump -> Idle names no fade: the default 0.15 s cross-fades from Lunge.
    try testing.expectEqualStrings("Lunge", stage.animator().getFromClip());
    try testing.expectEqualStrings("Jump", stage.machine().findLayer("").?.getFrom());
}

test "a machine on a layer plays its clip on that layer and hands the bones back when it is over" {
    const stage = try Stage.init();
    defer stage.deinit();
    stage.ticks(10);
    stage.set("attack", 1);
    stage.tick(step);
    try testing.expectEqualStrings("Attack", stage.state("Arms"));
    try testing.expectEqualStrings("Idle", stage.state(""));
    try testing.expectEqualStrings("Slash", stage.arms().getClip());
    try testing.expectApproxEqAbs(@as(f32, 0.05), stage.arms().fade, 1e-6);
    try testing.expect(!stage.arms().loop);
    // The weight stays the layer's own.
    try testing.expectEqual(@as(f32, 1), stage.arms().weight);
    // Slash lasts 0.5 s, 32 steps; then the layer fades back to nothing.
    stage.ticks(32);
    try testing.expectEqualStrings("Rest", stage.state("Arms"));
    try testing.expectEqualStrings("", stage.arms().getClip());
    try testing.expectEqualStrings("Slash", stage.arms().getFromClip());
}

test "events are told at their time in the state, once, and again each round of a looping clip" {
    const stage = try Stage.init();
    defer stage.deinit();
    stage.set("jump", 1);
    stage.tick(step);
    // An event at 0 is told as the state begins.
    try testing.expectEqual(@as(u32, 1), stage.heard.count);
    try testing.expectEqualStrings("takeoff", stage.heard.name(0));
    try testing.expect(!stage.heard.layered[0]);
    stage.ticks(64);
    try testing.expectEqualStrings("Idle", stage.state(""));
    try testing.expectEqual(@as(u32, 1), stage.heard.count);

    // Walk's step at 0.5 s comes round with the 1 s clip: at 0.5 and 1.5.
    stage.set("speed", 1);
    stage.ticks(32);
    try testing.expectEqual(@as(u32, 1), stage.heard.count);
    stage.tick(step);
    try testing.expectEqual(@as(u32, 2), stage.heard.count);
    try testing.expectEqualStrings("step", stage.heard.name(1));
    stage.ticks(63);
    try testing.expectEqual(@as(u32, 2), stage.heard.count);
    stage.tick(step);
    try testing.expectEqual(@as(u32, 3), stage.heard.count);

    // A layer's event says which layer.
    stage.set("attack", 1);
    stage.ticks(17);
    try testing.expectEqual(@as(u32, 4), stage.heard.count);
    try testing.expectEqualStrings("hit", stage.heard.name(3));
    try testing.expect(stage.heard.layered[3]);
}

test "an event's time falls in exactly one step, and a looping one in one step a round" {
    try testing.expect(states.falls(0, 0, 0.1, null));
    try testing.expect(!states.falls(0.1, 0, 0.1, null));
    try testing.expect(states.falls(0.1, 0.1, 0.2, null));
    try testing.expect(!states.falls(0.5, 1.0, 1.1, null));
    try testing.expect(states.falls(0.5, 1.45, 1.55, 1.0));
    try testing.expect(!states.falls(0.5, 1.55, 1.65, 1.0));
    try testing.expect(states.falls(0.5, 2.5, 2.6, 1.0));
}

test "a state the file no longer has sends its layer to the layer's first state" {
    const stage = try Stage.init();
    defer stage.deinit();
    stage.set("speed", 1);
    stage.ticks(3);
    try testing.expectEqualStrings("Walk", stage.state(""));
    // The file changes on disk: Walk is now Stroll.
    const renamed = try std.mem.replaceOwned(u8, testing.allocator, hero_json, "\"Walk\", \"clip\"", "\"Stroll\", \"clip\"");
    defer testing.allocator.free(renamed);
    try putMachine(&stage.library, renamed);
    stage.tick(step);
    try testing.expectEqualStrings("Idle", stage.state(""));
}

test "a condition that names nothing never holds" {
    const stage = try Stage.init();
    defer stage.deinit();
    const json = try std.mem.replaceOwned(u8, testing.allocator, hero_json, "speed > 0.1", "!sped");
    defer testing.allocator.free(json);
    try putMachine(&stage.library, json);
    stage.ticks(5);
    try testing.expectEqualStrings("Idle", stage.state(""));
}

/// Walking, half way into Walk -> Idle on the Animator and Rest -> Attack on
/// the Arms: a transition running on both.
fn midTransition(stage: *Stage) void {
    stage.set("speed", 1);
    stage.ticks(40);
    stage.set("speed", 0);
    stage.set("attack", 1);
    stage.ticks(2);
}

/// Everything a later tick can show: the state digest, and the pose itself.
fn fingerprint(stage: *Stage, registry: *const ComponentRegistry) !u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.asBytes(&digest.worldDigest(&stage.world, registry)));
    const entry = stage.library.get("assets/puppet.glb").?;
    const plan = layers.planOf(stage.library.frameAllocator(), &stage.world, stage.entity, &entry.model).?;
    var pose = try layers.evaluate(testing.allocator, &entry.model, &plan);
    defer pose.deinit(testing.allocator);
    hasher.update(std.mem.sliceAsBytes(pose.rotations));
    hasher.update(std.mem.sliceAsBytes(pose.translations));
    return hasher.final();
}

test "saved in the middle of a transition and loaded, a character plays on as it would have" {
    const stage = try Stage.init();
    defer stage.deinit();
    var registry = ComponentRegistry.init(testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    midTransition(stage);
    try testing.expect(stage.machine().findLayer("").?.from_len > 0);
    try testing.expect(stage.arms().fade_left > 0);
    try testing.expect(stage.animator().from_clip_len > 0);
    const text = try save.write(testing.allocator, &stage.world, &registry, .{});
    defer testing.allocator.free(text);
    var lived: [30]u64 = undefined;
    for (&lived) |*one| {
        stage.tick(step);
        one.* = try fingerprint(stage, &registry);
    }
    // Onto a world that has played on to somewhere else, as a load does: to
    // Walk, a clip whose name is not as long as the one loaded (Stand), so
    // what the Animator saw last is given back whole or not at all.
    stage.set("speed", 1);
    stage.ticks(20);
    try testing.expectEqualStrings("Walk", stage.animator().getClip());
    _ = try save.read(testing.allocator, &stage.world, &registry, text);
    for (lived, 0..) |one, index| {
        stage.tick(step);
        if (one != try fingerprint(stage, &registry)) {
            std.debug.print("tick {d} after the load differs\n", .{index});
            return error.TestUnexpectedResult;
        }
    }
}

test "rolled back to the middle of a transition, a character replays to the bit" {
    const stage = try Stage.init();
    defer stage.deinit();
    var registry = ComponentRegistry.init(testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    midTransition(stage);
    var snapshot = try WorldSnapshot.capture(testing.allocator, &stage.world);
    defer snapshot.deinit(testing.allocator);
    var first: [40]u64 = undefined;
    for (&first, 0..) |*one, index| {
        if (index == 3) stage.set("jump", 1);
        stage.tick(step);
        one.* = try fingerprint(stage, &registry);
    }
    try snapshot.restore(&stage.world);
    for (first, 0..) |one, index| {
        if (index == 3) stage.set("jump", 1);
        stage.tick(step);
        try testing.expectEqual(one, try fingerprint(stage, &registry));
    }
}

fn sameComponent(world: *const World, comptime T: type, meta: *const @import("../ecs/component_meta.zig").ComponentMeta, one: Entity, other: Entity) !void {
    const first = digest.componentDigest(meta, @ptrCast(world.getComponent(one, T).?));
    const second = digest.componentDigest(meta, @ptrCast(world.getComponent(other, T).?));
    try testing.expectEqual(first, second);
}

test "two characters given the same parameters on the same steps digest the same" {
    const stage = try Stage.init();
    defer stage.deinit();
    const twin = try spawn(&stage.world);
    var registry = ComponentRegistry.init(testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    for (0..90) |index| {
        if (index == 5) for ([_]Entity{ stage.entity, twin }) |one| {
            _ = stage.world.getComponentMut(one, components.AnimationStates).?.setParameter("speed", 4);
        };
        if (index == 50) for ([_]Entity{ stage.entity, twin }) |one| {
            _ = stage.world.getComponentMut(one, components.AnimationStates).?.setParameter("attack", 1);
        };
        stage.tick(step);
    }
    try sameComponent(&stage.world, components.AnimationStates, &components.animation_states_meta, stage.entity, twin);
    try sameComponent(&stage.world, components.Animator, &components.animator_meta, stage.entity, twin);
    try sameComponent(&stage.world, components.AnimationLayers, &components.animation_layers_meta, stage.entity, twin);
    try testing.expectEqualStrings("Run", stage.state(""));
}

test "a character with no AnimationStates ticks as it did beside one that has a machine" {
    const stage = try Stage.init();
    defer stage.deinit();
    const plain = try stage.world.createEntity();
    try stage.world.setComponent(plain, components.Transform, .{});
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/puppet.glb");
    try stage.world.setComponent(plain, components.MeshRenderer, renderer);
    var animator = components.Animator{};
    animator.setClip("Stand");
    try stage.world.setComponent(plain, components.Animator, animator);
    var alone = World.init(testing.allocator);
    defer alone.deinit();
    const by_itself = try alone.createEntity();
    try alone.setComponent(by_itself, components.Transform, .{});
    try alone.setComponent(by_itself, components.MeshRenderer, renderer);
    try alone.setComponent(by_itself, components.Animator, animator);
    for (0..20) |_| {
        stage.tick(step);
        system.tickWith(&alone, .{ .library = &stage.library }, step);
    }
    const with = stage.world.getComponent(plain, components.Animator).?.*;
    const without = alone.getComponent(by_itself, components.Animator).?.*;
    try testing.expectEqualSlices(u8, std.mem.asBytes(&without), std.mem.asBytes(&with));
}
