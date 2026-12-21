//! What the state graph reads of a character: where each layer is, the
//! cross-fade and its transition, the parameters and the last events, from
//! the demo made by hand and from a real session as `Session.advance` runs it.
const std = @import("std");
const live_mod = @import("state_graph_live.zig");
const demo = @import("state_graph_demo.zig");
const fixture_mod = @import("../ops/animation_states_ops_tests.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "state_graph: the demo is caught 40% of the way from Idle to Walk, attacking on the arms" {
    const machine = try demo.machine(allocator);
    try expectEqual(@as(usize, 8), machine.stateList().len);
    try expectEqual(@as(usize, 12), machine.transitionList().len);
    const live = demo.live();

    const base = live_mod.whereOf(&machine, &live, "").?;
    try expectEqualStrings("Walk", machine.stateList()[base.state].getName());
    try expectEqualStrings("Idle", machine.stateList()[base.from.?].getName());
    try expectEqual(@as(?usize, 0), base.transition);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), base.fade, 0.001);
    try expect(base.started);

    const arms = live_mod.whereOf(&machine, &live, "Arms").?;
    try expectEqualStrings("Attack", machine.stateList()[arms.state].getName());
    try expectEqual(@as(?usize, null), arms.from);
    try expectEqual(@as(?usize, null), arms.transition);

    // A machine file drawn on its own starts in each layer's first state.
    const still = live_mod.whereOf(&machine, null, "Arms").?;
    try expectEqualStrings("Rest", machine.stateList()[still.state].getName());
    try expect(!still.started);
    try expectEqual(@as(?live_mod.Where, null), live_mod.whereOf(&machine, &live, "Legs"));
}

test "state_graph: a fade the history does not name is the first transition between the two, or from any state" {
    const machine = try demo.machine(allocator);
    var live: live_mod.Live = .{};
    const row = live.states.addLayer("").?;
    row.setState("Fall");
    row.setFrom("Walk");
    row.fade = 0.2;
    row.fade_time = 0.05;
    row.started = true;
    // No Walk → Fall in the file: the "*" one (index 6).
    try expectEqual(@as(?usize, 6), live_mod.whereOf(&machine, &live, "").?.transition);
    row.setState("Idle");
    row.setFrom("Fall");
    try expectEqual(@as(?usize, 7), live_mod.whereOf(&machine, &live, "").?.transition);
}

test "state_graph: parameters read as the character has them, or the machine's defaults" {
    const machine = try demo.machine(allocator);
    const live = demo.live();
    var buffer: [32]u8 = undefined;

    const speed = live_mod.parameterOf(&machine, &live, 0);
    try expectEqualStrings("speed", speed.name);
    try expect(speed.set);
    try expectEqualStrings("1.40", live_mod.valueText(&buffer, speed));

    const grounded = live_mod.parameterOf(&machine, &live, 1);
    try expect(!grounded.set);
    try expectEqualStrings("true", live_mod.valueText(&buffer, grounded));

    const jump = live_mod.parameterOf(&machine, null, 2);
    try expectEqualStrings("—", live_mod.valueText(&buffer, jump));
    try expectEqualStrings("false", live_mod.valueText(&buffer, live_mod.parameterOf(&machine, null, 4)));
}

test "state_graph: the live highlight follows Session.advance from Idle into Walk, and lists the events told" {
    var fixture = try fixture_mod.Fixture.init(fixture_mod.walk_then_attack);
    defer fixture.deinit();
    const session = fixture.session;
    const machine = session.animation_library.machine(@import("../animation/states_tests.zig").hero_path).?;
    var live: live_mod.Live = .{};

    try expect(live_mod.liveOf(session, fixture.hero, &live));
    try expect(!live.playing);
    try expectEqualStrings("Idle", machine.stateList()[live_mod.whereOf(machine, &live, "").?.state].getName());

    try session.ops().setPlayState(.playing);
    frames(session, 4);
    try expect(live_mod.liveOf(session, fixture.hero, &live));
    try expect(live.playing);
    const crossing = live_mod.whereOf(machine, &live, "").?;
    try expectEqualStrings("Walk", machine.stateList()[crossing.state].getName());
    try expectEqualStrings("Idle", machine.stateList()[crossing.from.?].getName());
    try expectEqual(@as(?usize, 0), crossing.transition);
    try expect(crossing.fade > 0 and crossing.fade < 1);

    // Frame 50: past the fade, the attack on the arms (fired on frame 30),
    // and the two events it told, newest first.
    frames(session, 46);
    try expect(live_mod.liveOf(session, fixture.hero, &live));
    const walking = live_mod.whereOf(machine, &live, "").?;
    try expectEqualStrings("Walk", machine.stateList()[walking.state].getName());
    try expectEqual(@as(?usize, null), walking.from);
    try expectEqualStrings("Attack", machine.stateList()[live_mod.whereOf(machine, &live, "Arms").?.state].getName());
    try expectEqual(@as(usize, 2), live.event_count);
    try expectEqualStrings("hit", live.eventList()[0].getName());
    try expectEqualStrings("Arms", live.eventList()[0].getLayer());
    try expectEqualStrings("step", live.eventList()[1].getName());

    // Frame 70: the half-second slash has finished and the arms fade back
    // to Rest along "Attack → Rest" (transition 7).
    frames(session, 20);
    try expect(live_mod.liveOf(session, fixture.hero, &live));
    const resting = live_mod.whereOf(machine, &live, "Arms").?;
    try expectEqualStrings("Rest", machine.stateList()[resting.state].getName());
    try expectEqual(@as(?usize, 7), resting.transition);

    // Stop puts the world back: the graph is where it starts, with no events.
    try session.ops().setPlayState(.stopped);
    try expect(live_mod.liveOf(session, fixture.hero, &live));
    try expectEqual(@as(usize, 0), live.event_count);
    try expectEqualStrings("Idle", machine.stateList()[live_mod.whereOf(machine, &live, "").?.state].getName());
}

/// `count` host frames of a 60 Hz display, one `Session.advance` each.
fn frames(session: anytype, count: usize) void {
    for (0..count) |_| _ = session.advance(1.0 / 60.0);
}
