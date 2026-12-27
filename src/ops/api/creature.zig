//! The model check owns the strings and findings in its answer.
const std = @import("std");
const api = @import("../api.zig");

pub const Request = struct {
    model: ?[]const u8 = null,
    entity: ?api.Entity = null,
    out: []const u8 = ".zigame/creature",
};
pub const Result = struct {
    arena: *std.heap.ArenaAllocator,
    report: @import("../../creature/report.zig").Report,
    pub fn deinit(self: Result) void {
        api.freeArena(self.arena);
    }
};
pub fn unsupported(_: *anyopaque, _: std.mem.Allocator, _: Request) api.Error!Result {
    return error.NotSupported;
}
