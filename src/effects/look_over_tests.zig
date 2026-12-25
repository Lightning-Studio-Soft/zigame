//! Pictures made by hand, and what is said of them.
const std = @import("std");
const look_over = @import("look_over.zig");
const Definition = @import("definition.zig").Definition;

const testing = std.testing;
const width = 80;
const height = 60;

fn paint(picture: []u8, left: usize, top: usize, right: usize, bottom: usize, light: u8) void {
    for (top..bottom) |row| for (left..right) |column| @memset(picture[(row * width + column) * 4 ..][0..3], light);
}

test "effects: a picture is measured against the same one without the effect" {
    const allocator = testing.allocator;
    var empty: [width * height * 4]u8 = @splat(40);
    var picture = empty;
    try testing.expect(!(try look_over.measure(allocator, &empty, &picture, width, height)).shows());
    paint(&picture, 20, 15, 40, 30, 255);
    const frame = try look_over.measure(allocator, &empty, &picture, width, height);
    try testing.expect(frame.shows());
    try testing.expectApproxEqAbs(@as(f32, 300.0 / 4800.0), frame.covered, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), frame.blown, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.25), frame.box[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), frame.box[2], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.25), frame.box[1], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), frame.box[3], 1e-5);
    // One stray spark in the corner does not make the box larger.
    paint(&picture, 78, 58, 79, 59, 200);
    const stray = try look_over.measure(allocator, &empty, &picture, width, height);
    try testing.expectApproxEqAbs(frame.box[2], stray.box[2], 1e-5);
    const both = look_over.together(&.{ frame, .{}, .{ .covered = 0.1, .box = .{ 0.1, 0.4, 0.3, 0.9 } } }).?;
    try testing.expectApproxEqAbs(@as(f32, 0.1), both[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.9), both[3], 1e-5);
    try testing.expect(look_over.together(&.{.{}}) == null);
}

test "effects: a picture is framed round the puff, not round the last chip that flew from it" {
    const allocator = testing.allocator;
    const empty: [width * height * 4]u8 = @splat(40);
    var picture = empty;
    paint(&picture, 50, 20, 62, 32, 160);
    const puff = try look_over.measure(allocator, &empty, &picture, width, height);
    // Four chips on their way to the left: a tenth of what there is to see.
    for (0..4) |number| paint(&picture, 4 + number * 10, 24, 6 + number * 10, 26, 160);
    const chips = try look_over.measure(allocator, &empty, &picture, width, height);
    try testing.expect(chips.box[2] - chips.box[0] < 2 * (puff.box[2] - puff.box[0]));
    try testing.expect(chips.box[0] <= puff.box[0] and chips.box[2] >= puff.box[2] - 0.02);
    // As many of them as there is of the puff: then they are what it is.
    for (0..8) |number| paint(&picture, 2 + number * 6, 18, 6 + number * 6, 34, 160);
    const crowd = try look_over.measure(allocator, &empty, &picture, width, height);
    try testing.expect(crowd.box[0] < 0.1);
}

test "effects: a picture is framed with the thin smoke that rises from a bright fire" {
    const allocator = testing.allocator;
    const empty: [width * height * 4]u8 = @splat(40);
    var picture = empty;
    paint(&picture, 33, 40, 47, 58, 255);
    // Twice as wide and hardly seen: next to nothing of the light, and yet
    // most of what there is.
    paint(&picture, 28, 6, 52, 30, 52);
    const frame = try look_over.measure(allocator, &empty, &picture, width, height);
    errdefer std.debug.print("framed from {d:.2} to {d:.2}\n", .{ frame.box[1], frame.box[3] });
    try testing.expect(frame.box[1] < 0.25);
    try testing.expect(frame.box[3] > 0.93);
}

test "effects: what goes on past the edge of a picture is seen to" {
    try testing.expect(!look_over.isCut(&.{ 0.1, 0.02, 0.9, 0.98 }));
    try testing.expect(look_over.isCut(&.{ 0.1, 0, 0.9, 0.98 }));
    try testing.expect(look_over.isCut(&.{ 0.1, 0.02, 1, 0.98 }));
    const allocator = testing.allocator;
    const empty: [width * height * 4]u8 = @splat(40);
    var picture = empty;
    paint(&picture, 30, 0, 50, 20, 255);
    const frame = try look_over.measure(allocator, &empty, &picture, width, height);
    try testing.expect(look_over.isCut(&frame.box));
}

test "effects: a strip ends with the first picture after the last that shows anything" {
    const gone: look_over.Frame = .{};
    const there: look_over.Frame = .{ .covered = 0.1 };
    const at = struct {
        fn at(frame: look_over.Frame, seconds: f32) look_over.Frame {
            var out = frame;
            out.seconds = seconds;
            return out;
        }
    }.at;
    try testing.expectEqual(@as(f32, 2), look_over.endOf(&.{ at(there, 0), at(there, 1), at(gone, 2), at(gone, 5), at(gone, 9) }));
    // It comes back after a while: that is waited for.
    try testing.expectEqual(@as(f32, 5), look_over.endOf(&.{ at(there, 0), at(gone, 1), at(there, 2), at(gone, 5), at(gone, 9) }));
    try testing.expectEqual(@as(f32, 9), look_over.endOf(&.{ at(gone, 0), at(gone, 1), at(gone, 5), at(there, 9) }));
    try testing.expectEqual(@as(f32, 9), look_over.endOf(&.{ at(there, 0), at(gone, 9) }));
}

fn holds(list: []const []const u8, words: []const u8) bool {
    for (list) |one| if (std.mem.find(u8, one, words) != null) return true;
    return false;
}

test "effects: the notes say what somebody would say who looks at it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const once: Definition = .{};
    const looped: Definition = .{ .loop = true };
    const good: look_over.Frame = .{ .seconds = 0.1, .covered = 0.1, .strong = 0.4, .box = .{ 0.3, 0.3, 0.7, 0.7 } };
    const empty: look_over.Frame = .{ .seconds = 1 };
    try testing.expectEqual(@as(usize, 0), (try look_over.notes(arena.allocator(), &once, &.{ good, good, empty }, true)).len);
    try testing.expect(holds(try look_over.notes(arena.allocator(), &once, &.{ empty, empty }, true), "nothing of it shows"));
    var late = good;
    late.seconds = 0.8;
    try testing.expect(holds(try look_over.notes(arena.allocator(), &once, &.{ empty, late, empty }, true), "before 0.80 s"));
    // Nobody waits for what goes on by itself: a rocket climbs first.
    try testing.expectEqual(@as(usize, 0), (try look_over.notes(arena.allocator(), &looped, &.{ empty, late, late }, false)).len);
    var blown = good;
    blown.blown = 0.8;
    try testing.expect(holds(try look_over.notes(arena.allocator(), &once, &.{ blown, empty }, true), "plain white"));
    var faint = good;
    faint.strong = 0.05;
    try testing.expect(holds(try look_over.notes(arena.allocator(), &once, &.{ faint, empty }, true), "faint"));
    try testing.expect(holds(try look_over.notes(arena.allocator(), &once, &.{ good, good }, false), "still going"));
    try testing.expect(holds(try look_over.notes(arena.allocator(), &looped, &.{ good, empty }, false), "nothing shows at the end"));
    try testing.expectEqual(@as(usize, 0), (try look_over.notes(arena.allocator(), &looped, &.{ good, good }, false)).len);
}
