//! A definition made ready: how many particles it makes, when, and how much
//! room they need.
const std = @import("std");
const compile_mod = @import("compile.zig");
const format = @import("format.zig");
const params = @import("params.zig");
const definition_mod = @import("definition.zig");
const testing = std.testing;

fn ready(arena: std.mem.Allocator, text: []const u8) !*compile_mod.Compiled {
    var diag: format.Diag = .{};
    const definition = format.parse(arena, text, &diag) catch |err| {
        std.debug.print("refused: {s}\n", .{diag.message()});
        return err;
    };
    return compile_mod.compile(arena, definition);
}

/// Every birth of the first `steps` steps of emitter `index`.
fn births(compiled: *const compile_mod.Compiled, index: usize, steps: u32) u32 {
    var state: compile_mod.Birth.State = .{};
    var total: u32 = 0;
    for (0..steps) |step| total += compiled.emitters[index].birth.take(&state, @intCast(step), 5, 0);
    return total;
}

test "effects: a rate makes that many a second, and a burst that many at once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const compiled = try ready(arena.allocator(),
        \\{"length": 2, "emitters": [
        \\  {"name": "steady", "rate": 30},
        \\  {"name": "burst", "burst": 25, "at": 0.5},
        \\  {"name": "again", "burst": 10, "burst_every": 0.5},
        \\  {"name": "ramp", "rate": 60, "rate_over_time": [0, 1]}
        \\]}
    );
    try testing.expectApproxEqAbs(@as(f32, 60), @as(f32, @floatFromInt(births(compiled, 0, 120))), 1);
    try testing.expectEqual(@as(u32, 0), births(compiled, 1, 30));
    try testing.expectEqual(@as(u32, 25), births(compiled, 1, 31));
    try testing.expectEqual(@as(u32, 25), births(compiled, 1, 600));
    try testing.expectEqual(@as(u32, 40), births(compiled, 2, 120));
    // Half the area under the ramp, half the particles.
    try testing.expectApproxEqAbs(@as(f32, 60), @as(f32, @floatFromInt(births(compiled, 3, 120))), 2);
}

test "effects: a looping effect starts its time line again" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const compiled = try ready(arena.allocator(),
        \\{"length": 1, "loop": true, "emitters": [
        \\  {"name": "puff", "burst": 3, "at": 0.25},
        \\  {"name": "steady", "rate": 10}
        \\]}
    );
    try testing.expectEqual(@as(u32, 9), births(compiled, 0, 180));
    try testing.expectApproxEqAbs(@as(f32, 30), @as(f32, @floatFromInt(births(compiled, 1, 180))), 1);
    try testing.expectEqual(compile_mod.forever, compiled.duration(true));
}

test "effects: there is room for every particle that can be alive, and not much more" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const compiled = try ready(arena.allocator(),
        \\{"length": 4, "loop": true, "emitters": [
        \\  {"name": "steady", "rate": 100, "life": [0.5, 2]},
        \\  {"name": "rocket", "burst": 2, "life": 1},
        \\  {"name": "sparks", "parent": {"emitter": "rocket", "count": 50}, "life": 2},
        \\  {"name": "smoke", "parent": {"emitter": "rocket", "on": "alive", "rate": 20}, "life": 1.5},
        \\  {"name": "few", "rate": 100, "life": 2, "most": 16}
        \\]}
    );
    const steady = compiled.emitters[0].places;
    try testing.expect(steady >= 200 and steady <= 210);
    // A rocket's place is kept until its sparks are gone: 3 s, in a loop of 4.
    try testing.expectEqual(@as(u32, 4), compiled.emitters[1].places);
    try testing.expectEqual(@as(u32, 200), compiled.emitters[2].places);
    try testing.expectEqual(@as(u32, 4 * 31), compiled.emitters[3].places);
    try testing.expectEqual(@as(u32, 16), compiled.emitters[4].places);
    // Parents come before their children.
    try testing.expectEqual(@as(u8, 0), compiled.emitters[compiled.order[0]].generation);
    try testing.expectEqual(@as(u8, 1), compiled.emitters[compiled.order[4]].generation);
}

test "effects: an effect is over when the last thing it started is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const compiled = try ready(arena.allocator(),
        \\{"length": 1, "emitters": [
        \\  {"name": "shell", "burst": 1, "life": 1},
        \\  {"name": "sparks", "parent": {"emitter": "shell"}, "life": 2}
        \\], "decals": [{"name": "mark", "stays": 2}]}
    );
    // Born by 1 s at the latest, 1 s of shell, 2 s of sparks.
    try testing.expectEqual(@as(u32, 240 + 2), compiled.duration(false));
}

test "effects: what the graphics card cannot do keeps its whole chain on the processor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const compiled = try ready(arena.allocator(),
        \\{"emitters": [
        \\  {"name": "stones", "burst": 4, "collide": "physics"},
        \\  {"name": "dust", "parent": {"emitter": "stones", "on": "hit"}},
        \\  {"name": "sparks", "burst": 40}
        \\]}
    );
    try testing.expect(compiled.emitters[0].on_processor);
    try testing.expect(compiled.emitters[1].on_processor);
    try testing.expect(!compiled.emitters[2].on_processor);
    try testing.expect(!compiled.plays);
    // What plays another effect is told to the engine at once: the same places
    // that are drawn, so not from the card, which answers a frame late.
    const played = try ready(arena.allocator(),
        \\{"emitters": [
        \\  {"name": "rocks", "burst": 4, "collide": "ground", "plays": {"effect": "explosion"}},
        \\  {"name": "smoke", "parent": {"emitter": "rocks", "on": "alive"}},
        \\  {"name": "sparks", "burst": 40}
        \\]}
    );
    try testing.expect(played.plays);
    try testing.expect(played.emitters[0].on_processor and played.emitters[1].on_processor);
    try testing.expect(!played.emitters[2].on_processor);
}

test "effects: hostile numbers stay inside every limit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const compiled = try ready(arena.allocator(),
        \\{"length": 600, "loop": true, "emitters": [
        \\  {"name": "a", "rate": 200000, "life": 120, "per_metre": 1000, "burst": 200000, "burst_every": 0.001},
        \\  {"name": "b", "parent": {"emitter": "a", "count": 1024}, "life": 120},
        \\  {"name": "c", "parent": {"emitter": "b", "count": 1024}, "life": 120, "collide": "physics"}
        \\]}
    );
    for (compiled.emitters) |*emitter| {
        try testing.expect(emitter.places >= 1 and emitter.places <= definition_mod.max_gpu_particles);
        try testing.expect(emitter.on_processor);
    }
}

test "effects: a table is read as its curve is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const compiled = try ready(arena.allocator(),
        \\{"emitters": [{"name": "a", "burst": 1, "size_over_life": [0, 1, 0], "color": ["#ff0000", "#0000ff00"]}]}
    );
    const table = &compiled.emitters[0].table;
    try testing.expectApproxEqAbs(@as(f32, 1), params.readTable(table, params.row_scale, 0.5)[0], 0.01);
    const end = params.readTable(table, params.row_color, 1);
    try testing.expectApproxEqAbs(@as(f32, 1), end[2], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), end[3], 1e-5);
}

test "effects: how fast a thing is multiplies what its age makes of it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const compiled = try ready(arena.allocator(),
        \\{"emitters": [
        \\  {"name": "sparks", "burst": 1, "size_over_life": [1, 0.5], "color": [[1, 0.5, 0.25, 1], [1, 0.5, 0.25, 0]],
        \\   "by_speed": {"speed": [2, 6], "size": [0.5, 1], "color": [[1, 0, 0, 0.5], [1, 1, 1, 1]], "glow": [0, 1, 4], "heat": 0.25}},
        \\  {"name": "plain", "burst": 1, "size_over_life": [1, 0.5], "color": [[1, 0.5, 0.25, 1], [1, 0.5, 0.25, 0]]},
        \\  {"name": "step", "burst": 1, "by_speed": {"speed": 3, "size": [1, 2]}}]}
    );
    const sparks = &compiled.emitters[0];
    const plain = &compiled.emitters[1];
    // As slow as the curves know, and slower: their start.
    for ([_]f32{ 0, 2 }) |speed| {
        const slow = params.lookAt(&sparks.params, &sparks.table, 0.5, speed);
        try testing.expectApproxEqAbs(@as(f32, 0.75 * 0.5), slow.scale[0], 1e-3);
        try testing.expectApproxEqAbs(@as(f32, 0), slow.scale[1], 1e-3);
        try testing.expectApproxEqAbs(@as(f32, 0.25), slow.scale[2], 1e-3);
        try testing.expectApproxEqAbs(@as(f32, 1), slow.color[0], 1e-3);
        try testing.expectApproxEqAbs(@as(f32, 0), slow.color[1], 1e-3);
        try testing.expectApproxEqAbs(@as(f32, 0.25), slow.color[3], 1e-3);
    }
    // As fast, and faster: their end, which here is its own look.
    for ([_]f32{ 6, 600 }) |speed| {
        const fast = params.lookAt(&sparks.params, &sparks.table, 0.5, speed);
        const own = params.lookAt(&plain.params, &plain.table, 0.5, speed);
        try testing.expectApproxEqAbs(own.scale[0], fast.scale[0], 1e-3);
        try testing.expectApproxEqAbs(@as(f32, 4), fast.scale[1], 1e-3);
        for (own.color, fast.color) |lane, other| try testing.expectApproxEqAbs(lane, other, 1e-3);
    }
    try testing.expectApproxEqAbs(@as(f32, 1), params.lookAt(&sparks.params, &sparks.table, 0, 4).scale[1], 0.05);
    // One speed instead of two is a step.
    const step = &compiled.emitters[2];
    try testing.expectApproxEqAbs(@as(f32, 1), params.lookAt(&step.params, &step.table, 0, 2.99).scale[0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 2), params.lookAt(&step.params, &step.table, 0, 3.01).scale[0], 1e-3);
}
