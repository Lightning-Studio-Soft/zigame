const std = @import("std");
const format = @import("format.zig");
const compile = @import("compile.zig").compile;
const Extent = @import("extent.zig").Extent;
const testing = std.testing;

fn extentsOf(arena: std.mem.Allocator, text: []const u8) ![]const Extent {
    var why: format.Diag = .{};
    const definition = format.parse(arena, text, &why) catch |err| {
        std.debug.print("{s}\n", .{why.message()});
        return err;
    };
    const compiled = try compile(arena, definition);
    const out = try arena.alloc(Extent, compiled.emitters.len);
    for (out, compiled.emitters) |*slot, *emitter| slot.* = emitter.extent;
    return out;
}

test "effects: where particles are is known before one is drawn: still, thrown up, or spread out" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const extents = try extentsOf(memory.allocator(),
        \\{"length": 1, "loop": true, "emitters": [
        \\  {"name": "still", "rate": 10, "life": 2, "size": 0.5, "shape": {"kind": "point"}, "speed": 0, "offset": [0, 3, 0]},
        \\  {"name": "thrown", "rate": 10, "life": 2, "size": 0.5, "shape": {"kind": "point"}, "speed": 4, "spread": 0},
        \\  {"name": "wide", "rate": 10, "life": 2, "size": 0.5, "shape": {"kind": "box", "size": [8, 8, 8]}, "speed": 0},
        \\  {"name": "short", "rate": 10, "life": [0.01, 2], "size": 0.5, "shape": {"kind": "point"}, "speed": 0},
        \\  {"name": "small", "rate": 10, "life": 2, "size": 0.5, "shape": {"kind": "point"}, "speed": 0, "by_speed": {"speed": [1, 2], "size": [0.2, 1]}}]}
    );
    errdefer for (extents) |*one| std.debug.print("{any}\n", .{one.*});
    const still, const thrown, const wide, const short, const small = extents[0..5].*;
    try testing.expectApproxEqAbs(@as(f32, 3), still.middle[1], 1e-3);
    try testing.expect(still.wide < 1e-2);
    try testing.expectApproxEqAbs(@as(f32, 0.5), still.across, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0.25), still.covers, 0.02);
    // Two seconds at four metres a second: on average half way.
    try testing.expectApproxEqAbs(@as(f32, 4), thrown.middle[1], 0.4);
    try testing.expectApproxEqAbs(@as(f32, 8), thrown.end[1], 0.5);
    try testing.expect(thrown.wide > 1.5 and thrown.wide < 3);
    // Four metres to each side of its middle.
    try testing.expect(wide.wide > 2.8 and wide.wide < 5.2);
    // As small as what lies still is.
    try testing.expectApproxEqAbs(@as(f32, 0.1), small.across, 1e-3);
    // Nobody lives in its places for half of the time.
    try testing.expect(short.covers < 0.17 and short.covers > 0.08);
}

test "effects: what bursts out of a rocket is where the rocket ends" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const extents = try extentsOf(memory.allocator(),
        \\{"length": 1, "loop": true, "emitters": [
        \\  {"name": "rocket", "rate": 1, "life": 2, "size": 0.2, "shape": {"kind": "point"}, "speed": 10, "spread": 0},
        \\  {"name": "burst", "parent": {"emitter": "rocket", "on": "death", "count": 60}, "life": 1, "size": 0.2, "shape": {"kind": "point"}, "speed": 0}]}
    );
    try testing.expectApproxEqAbs(@as(f32, 20), extents[1].middle[1], 1.5);
    try testing.expectApproxEqAbs(@as(f32, 10), extents[0].middle[1], 1);
}
