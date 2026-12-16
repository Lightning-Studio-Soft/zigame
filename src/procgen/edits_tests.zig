//! The edit log: shapes, bounds, the JSON round trip and what the reader
//! refuses (docs/PROCGEN.md → "Editing").
const std = @import("std");
const edits_mod = @import("edits.zig");

const Edit = edits_mod.Edit;
const EditLog = edits_mod.EditLog;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "a sphere and a box measure signed distance: negative inside, zero on the surface" {
    const sphere = Edit{ .shape = .sphere, .center = .{ 1, 2, 3 }, .radius = 2 };
    try expectEqual(@as(f32, -2), sphere.shapeDistance(.{ 1, 2, 3 }));
    try std.testing.expectApproxEqAbs(@as(f32, 0), sphere.shapeDistance(.{ 3, 2, 3 }), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), sphere.shapeDistance(.{ 4, 2, 3 }), 1e-6);
    const box = Edit{ .shape = .box, .center = .{ 0, 0, 0 }, .half_extents = .{ 1, 2, 3 } };
    try expectEqual(@as(f32, -1), box.shapeDistance(.{ 0, 0, 0 }));
    try std.testing.expectApproxEqAbs(@as(f32, 0), box.shapeDistance(.{ 1, 0, 0 }), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2), box.shapeDistance(.{ 3, 0, 0 }), 1e-6);
}

test "an edit's bounds are its reach plus the margin, and boxes intersect as expected" {
    const sphere = Edit{ .shape = .sphere, .center = .{ 10, 0, 0 }, .radius = 2 };
    const bounds = sphere.bounds(0.5);
    try expectEqual(@as(f32, 7.5), bounds.min[0]);
    try expectEqual(@as(f32, 12.5), bounds.max[0]);
    try expect(bounds.intersects(.{ .min = .{ 12, -1, -1 }, .max = .{ 20, 1, 1 } }));
    try expect(!bounds.intersects(.{ .min = .{ 13, -1, -1 }, .max = .{ 20, 1, 1 } }));
}

test "the log refuses a shape with no size and a log past its cap" {
    var log = EditLog.init(allocator);
    defer log.deinit();
    try std.testing.expectError(error.InvalidEdit, log.append(.{ .radius = 0 }));
    try std.testing.expectError(error.InvalidEdit, log.append(.{ .shape = .box, .half_extents = .{ 1, -1, 1 } }));
    try std.testing.expectError(error.InvalidEdit, log.append(.{ .radius = 5000 }));
    try std.testing.expectError(error.InvalidEdit, log.append(.{ .center = .{ std.math.nan(f32), 0, 0 } }));
    try log.append(.{ .radius = 1 });
    try expectEqual(@as(usize, 1), log.count());
}

test "the log writes JSON and reads it back byte for byte, with the same digest" {
    var log = EditLog.init(allocator);
    defer log.deinit();
    try log.append(.{ .op = .dig, .shape = .sphere, .center = .{ 1.5, -2.25, 3.125 }, .radius = 2 });
    try log.append(.{ .op = .fill, .shape = .box, .center = .{ 0.1, 0.2, 0.3 }, .half_extents = .{ 1, 2, 3 } });
    try log.append(.{ .op = .smooth, .shape = .sphere, .center = .{ 0, 0, 0 }, .radius = 0.7 });
    const json = try log.toJson(allocator);
    defer allocator.free(json);
    try expect(std.mem.indexOf(u8, json, "\"op\": \"dig\"") != null);
    try expect(std.mem.indexOf(u8, json, "\"half_extents\": [1, 2, 3]") != null);

    var read = EditLog.init(allocator);
    defer read.deinit();
    try read.loadJson(json);
    try expectEqual(@as(usize, 3), read.count());
    try expectEqual(log.digest(), read.digest());
    for (log.slice(), read.slice()) |a, b| {
        try expectEqual(a.op, b.op);
        try expectEqual(a.shape, b.shape);
        try expectEqual(@as(u32, @bitCast(a.center[0])), @as(u32, @bitCast(b.center[0])));
        try expectEqual(@as(u32, @bitCast(a.radius)), @as(u32, @bitCast(b.radius)));
    }
    const again = try read.toJson(allocator);
    defer allocator.free(again);
    try std.testing.expectEqualStrings(json, again);

    // An empty log is a valid file too.
    var empty = EditLog.init(allocator);
    defer empty.deinit();
    const empty_json = try empty.toJson(allocator);
    defer allocator.free(empty_json);
    try read.loadJson(empty_json);
    try expectEqual(@as(usize, 0), read.count());
}

test "the reader refuses a bad file and leaves the log as it was" {
    var log = EditLog.init(allocator);
    defer log.deinit();
    try log.append(.{ .radius = 1 });
    try std.testing.expectError(error.InvalidEditLog, log.loadJson("not json"));
    try std.testing.expectError(error.InvalidEditLog, log.loadJson("{\"version\": 2, \"edits\": []}"));
    try std.testing.expectError(error.InvalidEditLog, log.loadJson("{\"edits\": [{\"op\": \"melt\", \"shape\": \"sphere\", \"at\": [0,0,0], \"radius\": 1}]}"));
    try std.testing.expectError(error.InvalidEditLog, log.loadJson("{\"edits\": [{\"op\": \"dig\", \"shape\": \"sphere\", \"at\": [0,0], \"radius\": 1}]}"));
    try std.testing.expectError(error.InvalidEditLog, log.loadJson("{\"edits\": [{\"op\": \"dig\", \"shape\": \"sphere\", \"at\": [0,0,0], \"radius\": 0}]}"));
    try expectEqual(@as(usize, 1), log.count());
}
