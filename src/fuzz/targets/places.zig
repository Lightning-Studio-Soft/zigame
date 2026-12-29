//! Fuzz the binary instance grid.
const std = @import("std");
const places = @import("../../assets/places.zig");
const fuzz = @import("../fuzz.zig");

pub const target = fuzz.Target{
    .name = "places",
    .format = .binary,
    .run = run,
    .dictionary = &.{"ZPLC"},
};

fn run(allocator: std.mem.Allocator, input: []const u8) anyerror!void {
    var grid = try places.parse(allocator, input);
    defer grid.deinit(allocator);
    for (grid.cells) |cell| _ = grid.inCell(cell);
}
