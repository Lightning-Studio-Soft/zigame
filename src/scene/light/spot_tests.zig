const std = @import("std");
const expect = std.testing.expect;
const SpotLight = @import("spot.zig").SpotLight;
const LightKind = @import("light.zig").LightKind;
const math = @import("../../math/vec.zig");

test "SpotLight default toGpu" {
    const l = SpotLight{};
    const gpu = l.toGpu();
    try expect(gpu.dir_w == @as(f32, @floatFromInt(@backingInt(LightKind.spot))));
    try expect(gpu.param_x == 0.9); // inner cone
    try expect(gpu.param_y == 0.7); // outer cone
}

test "SpotLight as Light interface" {
    const l = SpotLight{};
    const iface = l.light();
    const gpu = iface.toGpu();
    try expect(gpu.dir_w == 2.0); // spot = 2
}

test "SpotLight custom values" {
    const l = SpotLight{
        .position = math.vec3(1, 2, 3),
        .direction = math.vec3(0, -1, 0),
        .intensity = 3.0,
        .range = 15.0,
        .inner_cone = 0.95,
        .outer_cone = 0.8,
    };
    const gpu = l.toGpu();
    try expect(gpu.pos_x == 1.0);
    try expect(gpu.pos_y == 2.0);
    try expect(gpu.pos_z == 3.0);
    try expect(gpu.col_w == 3.0);
    try expect(gpu.pos_w == 15.0);
    try expect(gpu.param_x == 0.95);
    try expect(gpu.param_y == 0.8);
}
