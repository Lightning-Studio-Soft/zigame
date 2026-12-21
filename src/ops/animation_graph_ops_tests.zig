//! The `animation_graph` op with a stand-in painter (the real one is the
//! editor's and needs a GPU: `editor/state_graph_png_tests.zig`): what it
//! refuses, where the PNG goes, the numbers it answers, and the last events
//! the machines told.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const png = @import("../image/png.zig");
const graph_ops = @import("animation_graph_ops.zig");
const states_tests = @import("../animation/states_tests.zig");
const fixture_mod = @import("animation_states_ops_tests.zig");

const Session = ops_mod.Session;
const Fixture = fixture_mod.Fixture;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// Paints a 6 x 4 picture and says what it was asked.
const StandIn = struct {
    asked: ?graph_ops.Subject = null,
    scale: f32 = 0,

    fn painter(self: *StandIn) graph_ops.Painter {
        return .{ .ctx = self, .paint = paint };
    }

    fn paint(ctx: *anyopaque, gpa: std.mem.Allocator, session: *Session, subject: graph_ops.Subject, scale: f32) anyerror!graph_ops.Painted {
        _ = session;
        const self: *StandIn = @ptrCast(@alignCast(ctx));
        self.asked = subject;
        self.scale = scale;
        const pixels = try gpa.alloc(u8, 6 * 4 * 4);
        @memset(pixels, 200);
        return .{ .pixels = pixels, .width = 6, .height = 4, .states = 6, .transitions = 8, .where = try gpa.dupe(u8, "starts in Idle") };
    }
};

test "state_graph: animation_graph names one subject, a file inside the project and a .png" {
    var fixture = try Fixture.init("");
    defer fixture.deinit();
    var stand_in: StandIn = .{};
    fixture.session.graph_painter = stand_in.painter();
    const ops = fixture.session.ops();
    try expectError(error.InvalidField, ops.animationGraph(allocator, .{}));
    try expectError(error.InvalidField, ops.animationGraph(allocator, .{ .entity = fixture.hero, .file = states_tests.hero_path }));
    try expectError(error.InvalidField, ops.animationGraph(allocator, .{ .file = "../elsewhere.states.json" }));
    try expectError(error.NotFound, ops.animationGraph(allocator, .{ .file = "assets/animations/none.states.json" }));
    try expectError(error.NotFound, ops.animationGraph(allocator, .{ .entity = 9999 }));
    try expectError(error.InvalidField, ops.animationGraph(allocator, .{ .entity = fixture.hero, .out = "graph.txt" }));
    try expectError(error.InvalidField, ops.animationGraph(allocator, .{ .entity = fixture.hero, .scale = 9 }));
    try expectEqual(@as(?graph_ops.Subject, null), stand_in.asked);
}

test "state_graph: with no painter the graph is not supported, and says so" {
    var fixture = try Fixture.init("");
    defer fixture.deinit();
    try expectError(error.NotSupported, fixture.session.ops().animationGraph(allocator, .{ .entity = fixture.hero }));
}

test "state_graph: a character's graph goes to .zigame/graphs/<name>.png with the layout's numbers" {
    var fixture = try Fixture.init("");
    defer fixture.deinit();
    var stand_in: StandIn = .{};
    fixture.session.graph_painter = stand_in.painter();
    const result = try fixture.session.ops().animationGraph(allocator, .{ .entity = fixture.hero, .scale = 1.75 });
    defer Session.freeAnimationGraph(allocator, result);
    try expectEqualStrings(".zigame/graphs/Hero.png", result.path);
    try expectEqualStrings(states_tests.hero_path, result.machine);
    try expectEqualStrings("starts in Idle", result.where);
    try expectEqual(@as(u32, 6), result.width);
    try expectEqual(@as(u32, 8), result.transitions);
    try expectEqual(@as(f32, 1.75), stand_in.scale);
    try expectEqual(fixture.hero, stand_in.asked.?.entity);

    const absolute = try fixture.session.project.resolve(allocator, result.path);
    defer allocator.free(absolute);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, absolute, allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    var image = try png.decode(allocator, bytes);
    defer image.deinit(allocator);
    try expectEqual(@as(u32, 6), image.width);
    try expectEqual(@as(u32, 4), image.height);

    // A machine file, by its name.
    const file = try fixture.session.ops().animationGraph(allocator, .{ .file = states_tests.hero_path });
    defer Session.freeAnimationGraph(allocator, file);
    try expectEqualStrings(".zigame/graphs/hero.png", file.path);
    try expectEqualStrings(states_tests.hero_path, stand_in.asked.?.file);
}

test "state_graph: the event log keeps the newest of each character and run, newest first" {
    var events: graph_ops.EventLog = .{};
    for (0..graph_ops.EventLog.capacity + 3) |index| {
        events.note(if (index % 2 == 0) 1 else 2, 1, @intCast(index), "step", "Walk", "");
    }
    events.note(1, 2, 0, "hit", "Attack", "Arms");
    var out: [4]graph_ops.EventLog.Note = undefined;
    const ones = events.recent(1, 1, 1000, &out);
    try expectEqual(@as(usize, 4), ones.len);
    try expect(ones[0].step > ones[1].step);
    // Told after the frame asked about: not yet.
    try expectEqual(@as(usize, 0), events.recent(1, 1, 0, &out).len);
    const next_run = events.recent(1, 2, 10, &out);
    try expectEqual(@as(usize, 1), next_run.len);
    try expectEqualStrings("hit", next_run[0].getName());
    try expectEqualStrings("Arms", next_run[0].getLayer());
}

test "state_graph: a machine's events reach the session's log as the game plays" {
    var fixture = try Fixture.init(fixture_mod.walk_then_attack);
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);
    fixture.ticks(70);
    const states = fixture.session.world.getComponent(fixture.hero, @import("../components/mod.zig").AnimationStates).?;
    var out: [8]graph_ops.EventLog.Note = undefined;
    const heard = fixture.session.animation_events.recent(fixture.hero, fixture.session.runs, states.steps, &out);
    try expectEqual(@as(usize, 2), heard.len);
    try expectEqualStrings("hit", heard[0].getName());
    try expectEqualStrings("Attack", heard[0].getState());
    try expectEqualStrings("Arms", heard[0].getLayer());
    try expectEqualStrings("step", heard[1].getName());
}
