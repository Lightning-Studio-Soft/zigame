//! `AnimationStates`: its rows and the helpers the tick and the scripts use.
const std = @import("std");
const animation_states = @import("animation_states.zig");

const testing = std.testing;
const AnimationStates = animation_states.AnimationStates;

test "AnimationStates: a parameter is set, found, changed and dropped by name" {
    var states = AnimationStates{};
    try testing.expect(states.setParameter("speed", 2));
    try testing.expect(states.setParameter("jump", 1));
    try testing.expect(states.setParameter("speed", 3));
    try testing.expectEqual(@as(usize, 2), states.parameterList().len);
    try testing.expectEqual(@as(f32, 3), states.findParameter("speed").?.value);
    states.dropParameter("speed");
    try testing.expectEqual(@as(usize, 1), states.parameterList().len);
    try testing.expectEqualStrings("jump", states.parameterList()[0].getName());
    try testing.expect(states.findParameter("speed") == null);
    // Past the rows, a new one is refused; an old one still changes.
    for (0..animation_states.max_parameters - 1) |index| {
        var name: [8]u8 = undefined;
        try testing.expect(states.setParameter(try std.fmt.bufPrint(&name, "p{d}", .{index}), 0));
    }
    try testing.expect(!states.setParameter("one_more", 1));
    try testing.expect(states.setParameter("jump", 0));
}

test "AnimationStates: a layer row each, and the transitions remembered oldest first" {
    var states = AnimationStates{};
    states.setMachine("assets/animations/hero.states.json");
    try testing.expectEqualStrings("assets/animations/hero.states.json", states.getMachine());
    _ = states.addLayer("").?;
    const arms = states.addLayer("Arms").?;
    arms.setState("Attack");
    try testing.expectEqualStrings("Attack", states.findLayer("Arms").?.getState());
    try testing.expect(states.findLayer("Legs") == null);
    try testing.expectEqual(@as(f32, 1), arms.fadeWeight());
    arms.setFrom("Rest");
    arms.fade = 0.2;
    arms.fade_time = 0.05;
    try testing.expectApproxEqAbs(@as(f32, 0.25), arms.fadeWeight(), 1e-6);

    for (0..animation_states.history_capacity + 3) |index| states.remember(.{ .step = @intCast(index) });
    var out: [animation_states.history_capacity]animation_states.Taken = undefined;
    const recent = states.recent(&out);
    try testing.expectEqual(animation_states.history_capacity, recent.len);
    try testing.expectEqual(@as(u32, 3), recent[0].step);
    try testing.expectEqual(@as(u32, animation_states.history_capacity + 2), recent[recent.len - 1].step);
}

test "AnimationStates: a new character's component is all defaults, and small" {
    const states = AnimationStates{};
    try testing.expectEqual(@as(usize, 0), states.layerList().len);
    try testing.expectEqual(@as(usize, 0), states.parameterList().len);
    // A crowd sharing a machine carries this much each, no more.
    try testing.expect(@sizeOf(AnimationStates) < 4096);
}
