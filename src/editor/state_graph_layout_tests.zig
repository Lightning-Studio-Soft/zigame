//! The state graph's layout: nothing overlaps whatever the machine's shape,
//! the same file lays out the same every time, a new state moves little, and
//! a `when` is written short.
const std = @import("std");
const layout = @import("state_graph_layout.zig");
const animation = @import("../animation/animation.zig");
const states_tests = @import("../animation/states_tests.zig");

const machine_mod = animation.states_machine;
const Machine = machine_mod.Machine;
const Graph = layout.Graph;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn parse(json: []const u8) !Machine {
    var machine: Machine = .{};
    var diag: machine_mod.Diag = .{};
    try machine_mod.parse(allocator, json, &machine, &diag);
    return machine;
}

fn laidOut(machine: *const Machine) !Graph {
    return layout.build(allocator, machine, layout.Measure.fixed(), .{});
}

fn nodeNamed(graph: *const Graph, machine: *const Machine, name: []const u8) layout.Node {
    for (graph.nodes) |node| {
        if (node.kind == .state and std.mem.eql(u8, machine.stateList()[node.state].getName(), name)) return node;
    }
    @panic("no such state in the graph");
}

fn onGrid(value: f32) bool {
    return @mod(value, layout.grid) == 0;
}

fn expectOnGrid(rect: layout.Rect) !void {
    if (!onGrid(rect.x) or !onGrid(rect.y) or !onGrid(rect.w) or !onGrid(rect.h)) {
        std.debug.print("off the grid: {d},{d} {d}x{d}\n", .{ rect.x, rect.y, rect.w, rect.h });
        return error.OffTheGrid;
    }
}

test "state_graph: the hero machine: two lanes, the entry first, Any state apart, nothing overlapping" {
    const machine = try parse(states_tests.hero_json);
    var graph = try laidOut(&machine);
    defer graph.deinit(allocator);

    try expectEqual(@as(usize, 2), graph.lanes.len);
    try expectEqualStrings("", graph.lanes[0].layer);
    try expectEqualStrings("Arms", graph.lanes[1].layer);
    // Six states and the Animator's "Any state".
    try expectEqual(@as(usize, 7), graph.nodes.len);
    try expectEqual(@as(usize, 8), graph.edges.len);
    try expectEqual(@as(usize, 0), graph.unshown);

    const idle = nodeNamed(&graph, &machine, "Idle");
    const walk = nodeNamed(&graph, &machine, "Walk");
    const run = nodeNamed(&graph, &machine, "Run");
    const jump = nodeNamed(&graph, &machine, "Jump");
    const rest = nodeNamed(&graph, &machine, "Rest");
    try expect(idle.entry and rest.entry and !walk.entry);
    try expectEqual(@as(u16, 0), idle.column);
    try expectEqual(@as(u16, 2), walk.column);
    try expectEqual(@as(u16, 4), run.column);
    try expectEqual(@as(u16, 2), jump.column);
    try expectEqual(@as(u16, 0), rest.column);
    var any: ?layout.Node = null;
    for (graph.nodes) |node| {
        if (node.kind == .any) any = node;
    }
    try expectEqual(@as(u16, 0), any.?.column);
    try expect(any.?.rect.y > idle.rect.y);
    // The Arms lane is under the Animator's.
    try expect(rest.rect.y > graph.lanes[0].area.bottom());
    // …and both lanes' tiles are the graph's width, though Arms is narrower.
    for (graph.lanes) |lane| try std.testing.expectApproxEqAbs(graph.width, lane.area.right(), 0.01);

    // From "*" and the walk's way back are told apart.
    const from_any = graph.edges[graph.edgeOfTransition(4).?];
    try expect(from_any.any);
    try expect(graph.edges[graph.edgeOfTransition(1).?].back);
    try expect(!graph.edges[graph.edgeOfTransition(0).?].back);
    try expectEqualStrings("jump, grounded", from_any.text);
    try expectEqualStrings("speed > 0.1", graph.edges[graph.edgeOfTransition(0).?].text);

    const found = try layout.overlaps(allocator, &graph);
    try expectEqual(@as(usize, 0), found.total());
    for (graph.nodes) |node| try expectOnGrid(node.rect);
    for (graph.edges) |edge| try expectOnGrid(edge.label);
}

test "state_graph: an arrow ends on the side of its target and starts on the side of its source" {
    const machine = try parse(states_tests.hero_json);
    var graph = try laidOut(&machine);
    defer graph.deinit(allocator);
    for (graph.edges) |edge| {
        const from = graph.nodes[edge.from].rect;
        const to = graph.nodes[edge.to].rect;
        const first = edge.points[0];
        const last = edge.points[edge.points.len - 1];
        if (edge.back) {
            try expectEqual(from.x, first.x);
            try expectEqual(to.right(), last.x);
        } else {
            try expectEqual(from.right(), first.x);
            try expectEqual(to.x, last.x);
        }
        try expect(first.y > from.y and first.y < from.bottom());
        try expect(last.y > to.y and last.y < to.bottom());
    }
}

test "state_graph: the same file lays out the same every time" {
    const machine = try parse(states_tests.hero_json);
    var one = try laidOut(&machine);
    defer one.deinit(allocator);
    var two = try laidOut(&machine);
    defer two.deinit(allocator);
    try expectEqual(one.width, two.width);
    try expectEqual(one.height, two.height);
    for (one.nodes, two.nodes) |a, b| try expectEqual(a.rect, b.rect);
    for (one.edges, two.edges) |a, b| {
        try expectEqual(a.label, b.label);
        try std.testing.expectEqualSlices(layout.Point, a.points, b.points);
    }
}

const hero_with_crouch =
    \\{
    \\  "parameters": [
    \\    { "name": "speed" }, { "name": "grounded", "kind": "bool", "value": 1 },
    \\    { "name": "jump", "kind": "trigger" }, { "name": "attack", "kind": "trigger" },
    \\    { "name": "crouch", "kind": "bool" }
    \\  ],
    \\  "states": [
    \\    { "name": "Idle", "clip": "Stand" },
    \\    { "name": "Walk", "clip": "Walk" },
    \\    { "name": "Run", "clip": "Walk", "speed": 2 },
    \\    { "name": "Jump", "clip": "Lunge", "loop": false },
    \\    { "name": "Rest", "layer": "Arms", "clip": "" },
    \\    { "name": "Attack", "layer": "Arms", "clip": "Slash", "loop": false },
    \\    { "name": "Crouch", "clip": "Crouch" }
    \\  ],
    \\  "transitions": [
    \\    { "from": "Idle", "to": "Walk", "when": "speed > 0.1", "fade": 0.2 },
    \\    { "from": "Walk", "to": "Idle", "when": "speed <= 0.1", "fade": 0.2 },
    \\    { "from": "Walk", "to": "Run", "when": "speed > 3" },
    \\    { "from": "Run", "to": "Walk", "when": "speed <= 3" },
    \\    { "from": "*", "to": "Jump", "when": "jump, grounded", "fade": 0.1 },
    \\    { "from": "Jump", "to": "Idle", "when": "finished" },
    \\    { "from": "Rest", "to": "Attack", "when": "attack", "fade": 0.05 },
    \\    { "from": "Attack", "to": "Rest", "when": "finished", "fade": 0.2 },
    \\    { "from": "Idle", "to": "Crouch", "when": "crouch" },
    \\    { "from": "Crouch", "to": "Idle", "when": "!crouch" }
    \\  ]
    \\}
;

/// How far the boxes the two graphs share moved, at most.
fn largestMove(machine_a: *const Machine, a: *const Graph, machine_b: *const Machine, b: *const Graph) !f32 {
    var largest: f32 = 0;
    for (a.nodes) |node| {
        if (node.kind != .state) continue;
        const name = machine_a.stateList()[node.state].getName();
        const moved = nodeNamed(b, machine_b, name);
        try expectEqual(node.column, moved.column);
        largest = @max(largest, @max(@abs(moved.rect.x - node.rect.x), @abs(moved.rect.y - node.rect.y)));
    }
    return largest;
}

test "state_graph: adding a state moves little: every other state keeps its column, and none moves far" {
    const before_machine = try parse(states_tests.hero_json);
    var before = try laidOut(&before_machine);
    defer before.deinit(allocator);
    const after_machine = try parse(hero_with_crouch);
    var after = try laidOut(&after_machine);
    defer after.deinit(allocator);

    const crouch = nodeNamed(&after, &after_machine, "Crouch");
    try expectEqual(@as(u16, 2), crouch.column);
    const largest = try largestMove(&before_machine, &before, &after_machine, &after);
    // At most one box and its gap: the column Crouch joins makes room.
    try std.testing.expect(largest <= 72);
    try expectEqual(@as(usize, 0), (try layout.overlaps(allocator, &after)).total());
}

test "state_graph: a transition from a state to itself is an arc over its box, its pill above the arc" {
    const machine = try parse(
        \\{
        \\  "parameters": [ { "name": "again", "kind": "trigger" } ],
        \\  "states": [ { "name": "Idle", "clip": "Idle" }, { "name": "Swing", "clip": "Swing", "loop": false } ],
        \\  "transitions": [
        \\    { "from": "Idle", "to": "Swing", "when": "again" },
        \\    { "from": "Swing", "to": "Swing", "when": "again" },
        \\    { "from": "Swing", "to": "Idle", "when": "finished" }
        \\  ]
        \\}
    );
    var graph = try laidOut(&machine);
    defer graph.deinit(allocator);
    const loop = graph.edges[graph.edgeOfTransition(1).?];
    try expect(loop.self_loop);
    const box = graph.nodes[loop.from].rect;
    try expectEqual(@as(usize, 4), loop.points.len);
    try expectEqual(box.y, loop.points[0].y);
    try expectEqual(box.y, loop.points[3].y);
    try expect(loop.label.bottom() <= box.y - (layout.Metrics{}).loop_height);
    try expectEqual(@as(usize, 0), (try layout.overlaps(allocator, &graph)).total());
}

test "state_graph: a transition that names no state, or crosses layers, is counted and not drawn" {
    const machine = try parse(
        \\{
        \\  "states": [ { "name": "Idle" }, { "name": "Rest", "layer": "Arms" } ],
        \\  "transitions": [
        \\    { "from": "Idle", "to": "Nowhere" },
        \\    { "from": "Nobody", "to": "Idle" },
        \\    { "from": "Rest", "to": "Idle" }
        \\  ]
        \\}
    );
    var graph = try laidOut(&machine);
    defer graph.deinit(allocator);
    try expectEqual(@as(usize, 0), graph.edges.len);
    try expectEqual(@as(usize, 3), graph.unshown);
}

test "state_graph: a when is written short" {
    var buffer: [256]u8 = undefined;
    try expectEqualStrings("speed > 0.1, grounded", layout.shortWhen(&buffer, "speed>0.1&&grounded"));
    try expectEqualStrings("!crouch, time >= 2", layout.shortWhen(&buffer, " not crouch , time>=2 "));
    try expectEqualStrings("always", layout.shortWhen(&buffer, ""));
    // One that does not read is shown as written.
    try expectEqualStrings("speed >", layout.shortWhen(&buffer, "speed >"));
}

fn setText(buffer: []u8, length: *u8, text: []const u8) void {
    @memcpy(buffer[0..text.len], text);
    length.* = @intCast(text.len);
}

const words = [_][]const u8{ "speed > 0.1", "jump", "!grounded", "finished", "", "time > 0.5, speed <= 3, grounded", "hurt, health <= 0, !shielded, progress >= 0.9", "a" };
const layer_choices = [_][]const u8{ "", "Arms", "Face" };

/// A machine of a random shape: up to 32 states over up to three layers, up
/// to 64 transitions from a state, from "*" or to itself, names of any length.
fn randomMachine(random: std.Random) Machine {
    var machine: Machine = .{};
    const layer_count = random.intRangeAtMost(usize, 1, layer_choices.len);
    const state_count = random.intRangeAtMost(usize, 1, machine_mod.max_states);
    for (0..state_count) |index| {
        const state = &machine.states[index];
        var name_buffer: [24]u8 = undefined;
        const stretch = random.intRangeAtMost(usize, 0, 18);
        const name = std.fmt.bufPrint(&name_buffer, "S{d}{s}", .{ index, ("abcdefghijklmnopqrstuvwxyz")[0..stretch] }) catch unreachable;
        setText(&state.name, &state.name_len, name);
        setText(&state.layer, &state.layer_len, layer_choices[if (index == 0) 0 else random.uintLessThan(usize, layer_count)]);
        const clip = ("WalkCycleForwardLong")[0..random.uintLessThan(usize, 20)];
        setText(&state.clip, &state.clip_len, clip);
        state.loop = random.boolean();
        state.speed = if (random.boolean()) 1 else 2;
    }
    machine.state_count = @intCast(state_count);
    const transition_count = random.uintAtMost(usize, machine_mod.max_transitions);
    for (0..transition_count) |index| {
        const transition = &machine.transitions[index];
        const to = random.uintLessThan(usize, state_count);
        const to_state = &machine.states[to];
        setText(&transition.to, &transition.to_len, to_state.getName());
        const roll = random.uintLessThan(u8, 10);
        if (roll == 0) {
            setText(&transition.from, &transition.from_len, machine_mod.any_state);
        } else if (roll == 1) {
            setText(&transition.from, &transition.from_len, to_state.getName());
        } else {
            // A state of the same layer, most of the time.
            var from = random.uintLessThan(usize, state_count);
            var tries: usize = 0;
            while (!std.mem.eql(u8, machine.states[from].getLayer(), to_state.getLayer()) and tries < 8) : (tries += 1) {
                from = random.uintLessThan(usize, state_count);
            }
            setText(&transition.from, &transition.from_len, machine.states[from].getName());
        }
        const when = words[random.uintLessThan(usize, words.len)];
        setText(&transition.when, &transition.when_len, when);
    }
    machine.transition_count = @intCast(transition_count);
    return machine;
}

test "state_graph: nothing overlaps, whatever the machine's shape: 3000 random machines" {
    var prng = std.Random.DefaultPrng.init(0x57a7e_6a9);
    const random = prng.random();
    var largest_area: f32 = 0;
    for (0..3000) |round| {
        const machine = randomMachine(random);
        var graph = layout.build(allocator, &machine, layout.Measure.fixed(), .{}) catch |err| {
            std.debug.print("machine {d} would not lay out: {s}\n", .{ round, @errorName(err) });
            return err;
        };
        defer graph.deinit(allocator);
        const found = try layout.overlaps(allocator, &graph);
        if (found.total() != 0) {
            std.debug.print("machine {d}: {d} boxes and {d} crossings overlap\n", .{ round, found.boxes, found.crossings });
            return error.Overlap;
        }
        for (graph.nodes) |node| try expectOnGrid(node.rect);
        for (graph.edges) |edge| try expectOnGrid(edge.label);
        try expect(graph.width > 0 and graph.height > 0);
        // Every edge drawn or counted.
        const drawn_or_not = graph.edges.len + graph.unshown;
        try expectEqual(@as(usize, machine.transition_count), drawn_or_not);
        largest_area = @max(largest_area, graph.width * graph.height);
    }
    try expect(largest_area > 0);
}
