const std = @import("std");
const expect = std.testing.expect;
const DirectionalLight = @import("directional.zig").DirectionalLight;
const LightKind = @import("light.zig").LightKind;

test "DirectionalLight default toGpu" {
    const l = DirectionalLight{};
    const gpu = l.toGpu();
    // kind should be directional (0)
    try expect(gpu.dir_w == @as(f32, @floatFromInt(@backingInt(LightKind.directional))));
    // intensity defaults to 1
    try expect(gpu.col_w == 1.0);
}

test "DirectionalLight as Light interface" {
    const l = DirectionalLight{};
    const iface = l.light();
    const gpu = iface.toGpu();
    try expect(gpu.dir_w == 0.0);
}

test "DirectionalLight custom color" {
    const l = DirectionalLight{
        .color = @import("../../math/vec.zig").vec3(1, 0, 0),
        .intensity = 2.5,
    };
    const gpu = l.toGpu();
    try expect(gpu.col_r == 1.0);
    try expect(gpu.col_g == 0.0);
    try expect(gpu.col_b == 0.0);
    try expect(gpu.col_w == 2.5);
}
