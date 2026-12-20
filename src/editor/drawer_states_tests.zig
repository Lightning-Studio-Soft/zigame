//! The AnimationStates card's State line: its words for a stopped scene, a
//! layer mid-transition, and a machine that cannot be read.
const std = @import("std");
const drawer_states = @import("drawer_states.zig");
const components = @import("../components/mod.zig");
const animation = @import("../animation/animation.zig");
const states_tests = @import("../animation/states_tests.zig");

const machine_mod = animation.states_machine;

fn hero() !machine_mod.Machine {
    var machine: machine_mod.Machine = .{};
    var diag: machine_mod.Diag = .{};
    try machine_mod.parse(std.testing.allocator, states_tests.hero_json, &machine, &diag);
    return machine;
}

test "the State line says where each layer starts before the machine has run" {
    const machine = try hero();
    var states: components.AnimationStates = .{};
    states.setMachine(states_tests.hero_path);
    var buffer: [drawer_states.max_line]u8 = undefined;
    try std.testing.expectEqualStrings("starts in Idle · Arms: starts in Rest", drawer_states.summary(&buffer, &states, &machine));
}

test "the State line gives each layer's state and seconds, and a running transition's progress" {
    const machine = try hero();
    var states: components.AnimationStates = .{};
    states.setMachine(states_tests.hero_path);
    const base = states.addLayer("").?;
    base.setState("Walk");
    base.time = 1.2;
    const arms = states.addLayer("Arms").?;
    arms.setState("Rest");
    arms.setFrom("Attack");
    arms.fade = 0.2;
    arms.fade_time = 0.05;
    var buffer: [drawer_states.max_line]u8 = undefined;
    try std.testing.expectEqualStrings("Walk 1.2 s · Arms: Attack → Rest 25%", drawer_states.summary(&buffer, &states, &machine));
    try std.testing.expectEqualStrings("the machine file cannot be read (zigame check says why)", drawer_states.summary(&buffer, &states, null));
}
