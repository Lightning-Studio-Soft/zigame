//! A six-island box. Change one thing at a time and check the full finding
//! list. In particular, two equally large islands are still two pieces.
const std = @import("std");
const testing = std.testing;
const check = @import("check.zig");
const report = @import("report.zig");
const space = @import("space.zig");
const coat = @import("coat.zig");
const places = @import("places.zig");
const Fault = enum { clean, hole, pieces, turned, valley, jump, bald, cut, shaved };

fn box(arena: std.mem.Allocator, fault: Fault, config: places.Config) !report.Report {
    const corners = [_]space.Point{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 1, 0, 1 }, .{ 1, 1, 1 }, .{ 0, 1, 1 } };
    const faces = [_][4]usize{ .{ 4, 5, 6, 7 }, .{ 3, 2, 1, 0 }, .{ 0, 1, 5, 4 }, .{ 7, 6, 2, 3 }, .{ 1, 2, 6, 5 }, .{ 4, 7, 3, 0 } };
    var vertices: std.ArrayList(report.Vertex) = .empty;
    var triangles: std.ArrayList(report.Face) = .empty;
    for (0..if (fault == .pieces) @as(usize, 2) else 1) |piece| {
        for (faces, 0..) |face, index| {
            if (fault == .hole and index == 0) continue;
            const start = vertices.items.len;
            const normal = space.unit(space.cross(space.sub(corners[face[1]], corners[face[0]]), space.sub(corners[face[2]], corners[face[0]])));
            for (face, 0..) |corner, offset| {
                const point = space.add(space.scale(corners[corner], 0.05), .{ space.number(piece), 0, 0 });
                const uv: [2]f64 = if (fault == .pieces or fault == .valley) .{ 0, 0 } else .{ (space.number(index * 40 + 4) + if (offset == 1 or offset == 2) @as(f64, 24) else 0) / 512, (4 + if (offset >= 2) @as(f64, 24) else 0) / 512 };
                try vertices.append(arena, .{ .point = point, .normal = if (index == 0 and fault == .turned) space.scale(normal, -1) else normal, .uv = uv });
            }
            if (fault == .valley and index == 0) {
                try vertices.append(arena, .{ .point = .{ 0.025, 0.025, 0.01 }, .normal = normal });
                for (0..4) |offset| try triangles.append(arena, .{ start + offset, start + (offset + 1) % 4, start + 4 });
            } else {
                try triangles.append(arena, .{ start, start + 1, start + 2 });
                try triangles.append(arena, .{ start, start + 2, start + 3 });
            }
        }
    }
    const part: report.Part = .{ .name = "Skin", .vertices = vertices.items, .faces = triangles.items };
    // One texture pixel per surface sample. The patch stays clear of cuts.
    const pixels = try arena.alloc(u8, 512 * 512 * 4);
    @memset(pixels, 128);
    for (0..32) |row| for (0..256) |column| {
        const spot = row >= 9 and row < 23 and column >= 9 and column < 23;
        const alpha: u8 = if (fault == .shaved) 0 else if (spot and fault == .jump) 80 else if (spot and fault == .bald) 0 else 255;
        pixels[(row * 512 + column) * 4 ..][0..4].* = .{ if (fault == .cut and column < 34) 255 else 128, 128, 128, alpha };
    };
    const map = @import("../image/png.zig").Image{ .width = 512, .height = 512, .rgba = pixels };
    const maps: ?coat.Maps = switch (fault) {
        .clean, .jump, .bald, .shaved => .{ .long = if (fault == .bald) 0.003 else 0.03, .shape = map },
        .cut => .{ .long = 0.03, .color = map },
        else => null,
    };
    return (try check.inspect(arena, config, &.{part}, maps)).report;
}
fn only(fault: Fault, what: []const u8) !void {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const result = try box(scratch.allocator(), fault, .{});
    if (result.findings.len != @as(usize, @intFromBool(fault != .clean))) for (result.findings) |row| {
        std.debug.print("{s}: {s} {d}\n", .{ @tagName(fault), row.what, row.value });
    };
    try testing.expectEqual(@as(usize, @intFromBool(fault != .clean)), result.findings.len);
    if (fault == .clean) return;
    try testing.expectEqualStrings(what, result.findings[0].what);
    try testing.expectEqual(1, result.failed);
    try testing.expect(result.findings[0].where.len > 0);
    if (fault == .pieces) try testing.expectEqualStrings("skipped (no fur)", result.fur);
}
test "creature samples shared UV diagonals once, giving exactly six five-centimetre squares" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const result = try box(scratch.allocator(), .shaved, .{});
    try testing.expectEqual(1, result.findings.len);
    try testing.expectEqualStrings("bald spots", result.findings[0].what);
    try testing.expectApproxEqAbs(@as(f64, 150), result.findings[0].value, 1e-8);
}
test "creature clean closed skin and continuous coat" {
    try only(.clean, "");
}
test "creature hole" {
    try only(.hole, "holes");
}
test "creature two equal unjoined pieces" {
    try only(.pieces, "pieces that are not joined");
}
test "creature turned faces" {
    try only(.turned, "faces lit from the wrong side");
}
test "creature sharp valley" {
    try only(.valley, "sharp valleys");
}
test "creature abrupt length change" {
    try only(.jump, "abrupt length change");
}
test "creature bald spot" {
    try only(.bald, "bald spots");
}
test "creature step across a cut" {
    try only(.cut, "step across cuts in dye");
}
test "creature every declared place is accounted for, including overlaps and zeroes" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const config = places.Config{ .bare = &.{
        .{ .name = "first", .at = space.zero, .reach = @splat(1) },
        .{ .name = "second", .at = space.zero, .reach = @splat(1) },
    } };
    const result = try box(scratch.allocator(), .bald, config);
    try testing.expectEqual(0, result.failed);
    try testing.expectEqual(2, result.excused.len);
    try testing.expect(result.excused[0].bald_cm2 > 1);
    try testing.expectEqual(0, result.excused[1].bald_cm2);
    try testing.expectEqual(1, (try box(scratch.allocator(), .turned, config)).failed);
}
test "creature declarations refuse bad radii, unknown keys and unsafe paths" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try testing.expectError(error.InvalidPlace, places.parse(arena,
        \\{"bare":[{"name":"sole","at":[0,0,0],"reach":[1,0,1]}]}
    ));
    try testing.expectError(error.UnknownField, places.parse(arena, "{\"typo\":true}"));
    try testing.expectError(error.InvalidFurMapPath, places.parse(arena, "{\"shape\":\"assets/../bad.png\"}"));
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena, places.schema, .{});
    const limits = schema.object.get("properties").?.object.get("limits").?.object.get("properties").?.object;
    inline for (@typeInfo(places.Limits).@"struct".field_names) |field| {
        const value = limits.get(field).?.object.get("default").?;
        const expected: f64 = if (value == .integer) @floatFromInt(value.integer) else value.float;
        try testing.expectEqual(expected, @field(places.Limits{}, field));
    }
    try testing.expect(@import("../assets/usage.zig").describes("assets/pet.glb.creature.json", "assets/pet.glb"));
}

test "creature a single-pixel map on skin without UV cuts has no seam percentile" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const part: report.Part = .{
        .name = "Single",
        .vertices = &.{
            .{ .point = space.zero, .normal = .{ 0, 0, 1 }, .uv = .{ 0, 0 } },
            .{ .point = .{ 0.001, 0, 0 }, .normal = .{ 0, 0, 1 }, .uv = .{ 0.01, 0 } },
            .{ .point = .{ 0, 0.001, 0 }, .normal = .{ 0, 0, 1 }, .uv = .{ 0, 0.01 } },
        },
        .faces = &.{.{ 0, 1, 2 }},
    };
    var pixel = [_]u8{ 128, 128, 128, 255 };
    const seen = try check.inspect(scratch.allocator(), .{}, &.{part}, .{ .long = 0.03, .shape = .{ .width = 1, .height = 1, .rgba = &pixel } });
    try testing.expectEqual(0, seen.report.findings.len);
    try testing.expectEqualStrings("checked", seen.report.fur);
    try testing.expectEqual(1, seen.report.skipped.len);
    try testing.expect(std.mem.indexOf(u8, seen.report.skipped[0], "No cuts") != null);
}
