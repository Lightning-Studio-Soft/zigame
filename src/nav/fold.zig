//! What navigation adds to the state digest (docs/TESTING.md →
//! "Determinism"), folded value by value: neither padding nor an address
//! shows, and a number counts the same on every machine.
const std = @import("std");

pub const Hasher = std.hash.Wyhash;

/// Every NaN is this one.
const no_number: u32 = 0x7fc0_0000;

/// Fold in a number, an enum, an optional, or an array or struct of them.
pub fn fold(hasher: *Hasher, value: anytype) void {
    const Value = @TypeOf(value);
    switch (@typeInfo(Value)) {
        .bool => hasher.update(&.{@intFromBool(value)}),
        .int => |int| {
            const wide: u64 = if (int.signedness == .signed) @bitCast(@as(i64, value)) else value;
            hasher.update(std.mem.asBytes(&wide));
        },
        .float => {
            // Minus nothing is nothing.
            const bits: u32 = if (value != value) no_number else @bitCast(@as(f32, value) + 0);
            hasher.update(std.mem.asBytes(&bits));
        },
        .@"enum" => fold(hasher, @backingInt(value)),
        .optional => if (value) |held| {
            hasher.update(&.{1});
            fold(hasher, held);
        } else hasher.update(&.{0}),
        .array => for (value) |item| fold(hasher, item),
        .vector => |vector| fold(hasher, @as([vector.len]vector.child, value)),
        .@"struct" => |shape| if (shape.layout == .@"packed")
            fold(hasher, @as(shape.backing_integer.?, @bitCast(value)))
        else inline for (shape.field_names) |name| fold(hasher, @field(value, name)),
        else => @compileError("navigation folds no " ++ @typeName(Value)),
    }
}

const testing = std.testing;

fn foldOf(value: anytype) u64 {
    var hasher = Hasher.init(7);
    fold(&hasher, value);
    return hasher.final();
}

test "navmesh digest: values count, and neither padding nor the sign of nothing does" {
    const Mixed = struct { small: u8, wide: u64, way: @Vector(2, f32), maybe: ?u16 };
    var left: [2]Mixed = undefined;
    @memset(std.mem.asBytes(&left[0]), 0xaa);
    @memset(std.mem.asBytes(&left[1]), 0x55);
    for (&left) |*one| {
        one.small = 3;
        one.wide = 9;
        one.way = .{ 0, 1 };
        one.maybe = null;
    }
    try testing.expectEqual(foldOf(left[0]), foldOf(left[1]));
    left[1].way[0] = -0.0;
    try testing.expectEqual(foldOf(left[0]), foldOf(left[1]));
    left[1].maybe = 0;
    try testing.expect(foldOf(left[0]) != foldOf(left[1]));
    // As wide as it is on a machine of 64 bits.
    try testing.expectEqual(foldOf(@as(u32, 5)), foldOf(@as(u64, 5)));
    try testing.expectEqual(foldOf(std.math.nan(f32)), foldOf(-std.math.nan(f32)));
}
