//! Exercise the same strict declarations reader project validation calls.
const std = @import("std");
const places = @import("../../creature/places.zig");
pub const target = @import("../fuzz.zig").Target{
    .name = "creature",
    .format = .json,
    .run = run,
    .dictionary = &.{ "bare", "at", "reach", "both", "name", "limits", "part", "long", "shape", "color", "drawing" },
};
fn run(allocator: std.mem.Allocator, input: []const u8) anyerror!void {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const config = try places.parse(scratch.allocator(), input);
    for (config.bare) |region| _ = region.contains(region.at);
}
