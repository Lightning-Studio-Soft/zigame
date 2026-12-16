//! Tests for field_access.zig — generic field reads and writes through descriptors.
const std = @import("std");
const component_meta = @import("component_meta.zig");
const field_access = @import("field_access.zig");

const Vec = @Vector(4, f32);

const Kind = enum(u8) { alpha = 0, beta = 1, gamma = 2 };

const Sample = struct {
    speed: f32 = 1.5,
    count: i32 = -7,
    small: u8 = 200,
    wide: i64 = -1,
    active: bool = true,
    position: Vec = .{ 1, 2, 3, 0 },
    tint: Vec = .{ 0.5, 0.25, 0.125, 1 },
    label: [8]u8 = @splat(0),
    label_len: u8 = 0,
    path: [8]u8 = @splat(0),
    kind: Kind = .beta,
    target: u32 = 42,
};

const specs = [_]component_meta.FieldDescriptor{
    .{ .name = "speed", .field_type = .float },
    .{ .name = "count", .field_type = .int },
    .{ .name = "small", .field_type = .int },
    .{ .name = "wide", .field_type = .int },
    .{ .name = "active", .field_type = .bool },
    .{ .name = "position", .field_type = .vec3 },
    .{ .name = "tint", .field_type = .color },
    .{ .name = "label", .field_type = .string, .len_field = "label_len" },
    .{ .name = "path", .field_type = .string },
    .{ .name = "kind", .field_type = .enum_field },
    .{ .name = "target", .field_type = .entity },
};

const meta = component_meta.describe(Sample, .{ .name = "Sample" }, &specs);

fn descriptor(name: []const u8) *const component_meta.FieldDescriptor {
    return meta.field(name).?;
}

test "float read and write through the descriptor" {
    var sample = Sample{};
    const ptr: [*]u8 = @ptrCast(&sample);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), field_access.readFloat(ptr, descriptor("speed")), 1e-9);
    field_access.writeFloat(ptr, descriptor("speed"), 2.25);
    try std.testing.expectEqual(@as(f32, 2.25), sample.speed);
}

test "int read and write honours width and signedness" {
    var sample = Sample{};
    const ptr: [*]u8 = @ptrCast(&sample);
    try std.testing.expectEqual(@as(i64, -7), field_access.readInt(ptr, descriptor("count")));
    try std.testing.expectEqual(@as(i64, 200), field_access.readInt(ptr, descriptor("small")));
    try std.testing.expectEqual(@as(i64, -1), field_access.readInt(ptr, descriptor("wide")));

    try field_access.writeInt(ptr, descriptor("count"), 123456);
    try std.testing.expectEqual(@as(i32, 123456), sample.count);
    try field_access.writeInt(ptr, descriptor("small"), 255);
    try std.testing.expectEqual(@as(u8, 255), sample.small);
    try std.testing.expectError(error.IntOutOfRange, field_access.writeInt(ptr, descriptor("small"), 256));
    try std.testing.expectError(error.IntOutOfRange, field_access.writeInt(ptr, descriptor("small"), -1));
    try std.testing.expectError(error.IntOutOfRange, field_access.writeInt(ptr, descriptor("count"), 1 << 40));
    try field_access.writeInt(ptr, descriptor("wide"), 1 << 40);
    try std.testing.expectEqual(@as(i64, 1 << 40), sample.wide);
}

test "bool read and write" {
    var sample = Sample{};
    const ptr: [*]u8 = @ptrCast(&sample);
    try std.testing.expect(field_access.readBool(ptr, descriptor("active")));
    field_access.writeBool(ptr, descriptor("active"), false);
    try std.testing.expect(!sample.active);
}

test "vector lanes read and write; unused lanes are zeroed" {
    var sample = Sample{};
    const ptr: [*]u8 = @ptrCast(&sample);
    const lanes = field_access.readLanes(ptr, descriptor("position"));
    try std.testing.expectEqual([4]f32{ 1, 2, 3, 0 }, lanes);

    field_access.writeLanes(ptr, descriptor("position"), .{ 4, 5, 6, 99 });
    try std.testing.expectEqual(Vec{ 4, 5, 6, 0 }, sample.position);

    field_access.writeLanes(ptr, descriptor("tint"), .{ 1, 0, 0, 0.5 });
    try std.testing.expectEqual(Vec{ 1, 0, 0, 0.5 }, sample.tint);
}

test "string with a length field" {
    var sample = Sample{};
    const ptr: [*]u8 = @ptrCast(&sample);
    try std.testing.expectEqualStrings("", field_access.readString(ptr, descriptor("label")));
    try field_access.writeString(ptr, descriptor("label"), "cube");
    try std.testing.expectEqualStrings("cube", field_access.readString(ptr, descriptor("label")));
    try std.testing.expectEqual(@as(u8, 4), sample.label_len);
    try std.testing.expectEqual(@as(u8, 0), sample.label[4]);
    try std.testing.expectError(error.StringTooLong, field_access.writeString(ptr, descriptor("label"), "12345678"));
    try field_access.writeString(ptr, descriptor("label"), "1234567");
    try std.testing.expectEqualStrings("1234567", sample.label[0..sample.label_len]);
}

test "string without a length field is NUL-terminated" {
    var sample = Sample{};
    const ptr: [*]u8 = @ptrCast(&sample);
    try field_access.writeString(ptr, descriptor("path"), "a.lua");
    try std.testing.expectEqualStrings("a.lua", field_access.readString(ptr, descriptor("path")));
    try field_access.writeString(ptr, descriptor("path"), "");
    try std.testing.expectEqualStrings("", field_access.readString(ptr, descriptor("path")));
}

test "enum by index and by name" {
    var sample = Sample{};
    const ptr: [*]u8 = @ptrCast(&sample);
    try std.testing.expectEqual(@as(?usize, 1), field_access.readEnumIndex(ptr, descriptor("kind")));
    try std.testing.expectEqualStrings("beta", field_access.readEnumName(ptr, descriptor("kind")).?);
    try field_access.writeEnumName(ptr, descriptor("kind"), "gamma");
    try std.testing.expectEqual(Kind.gamma, sample.kind);
    try std.testing.expectError(error.UnknownVariant, field_access.writeEnumName(ptr, descriptor("kind"), "Gamma"));
    try std.testing.expectError(error.UnknownVariant, field_access.writeEnumIndex(ptr, descriptor("kind"), 3));
}

test "entity read and write" {
    var sample = Sample{};
    const ptr: [*]u8 = @ptrCast(&sample);
    try std.testing.expectEqual(@as(u32, 42), field_access.readEntity(ptr, descriptor("target")));
    field_access.writeEntity(ptr, descriptor("target"), 7);
    try std.testing.expectEqual(@as(u32, 7), sample.target);
}

test "default bytes reproduce T{}" {
    const defaults = meta.default_bytes.?;
    try std.testing.expectEqual(@sizeOf(Sample), defaults.len);
    var sample: Sample = undefined;
    @memcpy(std.mem.asBytes(&sample), defaults);
    try std.testing.expectEqual(@as(f32, 1.5), sample.speed);
    try std.testing.expectEqual(Kind.beta, sample.kind);
    try std.testing.expectEqual(Vec{ 0.5, 0.25, 0.125, 1 }, sample.tint);
    try std.testing.expectEqualStrings("beta", field_access.readEnumName(defaults.ptr, descriptor("kind")).?);
}
