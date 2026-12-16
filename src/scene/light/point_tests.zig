const std = @import("std");
const expect = std.testing.expect;
const PointLight = @import("point.zig").PointLight;
const LightKind = @import("light.zig").LightKind;
const math = @import("../../math/vec.zig");

test "PointLight default toGpu" {
    const l = PointLight{};
    const gpu = l.toGpu();
    try expect(gpu.dir_w == @as(f32, @floatFromInt(@backingInt(LightKind.point))));
    try expect(gpu.pos_w == 10.0); // default range
}

test "PointLight as Light interface" {
    const l = PointLight{};
    const iface = l.light();
    const gpu = iface.toGpu();
    try expect(gpu.dir_w == 1.0); // point = 1
}

test "PointLight custom position" {
    const l = PointLight{
        .position = math.vec3(3, 5, 7),
        .range = 20.0,
    };
    const gpu = l.toGpu();
    try expect(gpu.pos_x == 3.0);
    try expect(gpu.pos_y == 5.0);
    try expect(gpu.pos_z == 7.0);
    try expect(gpu.pos_w == 20.0);
}
