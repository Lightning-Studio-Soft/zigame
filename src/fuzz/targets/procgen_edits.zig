//! Fuzz target: a terrain/planet edit log (`*.edits.json`,
//! `procgen/edits.zig`) — a project and save file recording every dig, fill
//! and smooth. What loads is inspected, written back to JSON, loaded again
//! and written again: the bytes must not move.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const edits_mod = @import("../../procgen/edits.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const EditLog = edits_mod.EditLog;

/// A procedural terrain edit log (`procgen/edits.zig`).
pub const target = Target{
    .name = "procgen_edits",
    .format = .json,
    .run = runEdits,
    .dictionary = &.{
        "version", "edits", "op", "dig",    "fill",         "smooth", "shape",
        "sphere",  "box",   "at", "radius", "half_extents",
    },
};

fn runEdits(allocator: Allocator, input: []const u8) anyerror!void {
    var log = EditLog.init(allocator);
    defer log.deinit();
    try log.loadJson(input);

    for (log.slice()) |edit| {
        if (edit.problem() != null) {
            return common.oracle("procgen_edits: loaded an edit that fails edit.problem()", input, "");
        }
        _ = edit.shapeDistance(.{ 0, 0, 0 });
        _ = edit.bounds(1.0);
    }
    _ = log.digest();

    const first = try log.toJson(allocator);
    defer allocator.free(first);

    var again = EditLog.init(allocator);
    defer again.deinit();
    again.loadJson(first) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("procgen_edits: the engine refused the edit log it wrote", first, err);
    };
    const second = try again.toJson(allocator);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) {
        return common.oracle("procgen_edits: re-encoding wrote different bytes", first, second);
    }
}
