const std = @import("std");
const expect = std.testing.expect;
const gpu_types = @import("gpu_types.zig");
const math = @import("../math/vec.zig");
const zm = @import("zmath");

test "InstanceData size is 176 bytes" {
    try expect(@sizeOf(gpu_types.InstanceData) == 176);
}

test "SceneUniforms size is 144 bytes" {
    try expect(@sizeOf(gpu_types.SceneUniforms) == 144);
}

test "SpriteInstance size is 80 bytes" {
    try expect(@sizeOf(gpu_types.SpriteInstance) == 80);
}

test "SpriteInstance.init lays out center/right/up/uv/color" {
    const inst = gpu_types.SpriteInstance.init(
        math.vec3(1, 2, 3),
        math.vec3(0.5, 0, 0),
        math.vec3(0, 0.25, 0),
        true,
        .{ 0.25, 0.5 },
        .{ 0.5, 0.5 },
        math.vec4(1, 0.5, 0.25, 1),
    );
    try expect(inst.center[0] == 1.0 and inst.center[1] == 2.0 and inst.center[2] == 3.0);
    try expect(inst.center[3] == 1.0); // billboard flag
    try expect(inst.right[0] == 0.5);
    try expect(inst.up[1] == 0.25);
    try expect(inst.uv_rect[0] == 0.25 and inst.uv_rect[2] == 0.5);
    try expect(inst.color[1] == 0.5);

    const flat = gpu_types.SpriteInstance.init(math.vec3(0, 0, 0), math.vec3(1, 0, 0), math.vec3(0, 1, 0), false, .{ 0, 0 }, .{ 1, 1 }, math.vec4(1, 1, 1, 1));
    try expect(flat.center[3] == 0.0);
}

test "InstanceData identity has unit model matrix" {
    const inst = gpu_types.InstanceData.identity();
    // Column 0 should be (1,0,0,0)
    try expect(inst.model_c0[0] == 1.0);
    try expect(inst.model_c0[1] == 0.0);
    try expect(inst.model_c0[2] == 0.0);
    try expect(inst.model_c0[3] == 0.0);
    // Column 3 should be (0,0,0,1) (translation)
    try expect(inst.model_c3[0] == 0.0);
    try expect(inst.model_c3[1] == 0.0);
    try expect(inst.model_c3[2] == 0.0);
    try expect(inst.model_c3[3] == 1.0);
}

test "InstanceData fromMatrix preserves translation" {
    var model = zm.identity();
    model[3] = math.vec4(5, 10, 15, 1);
    const inst = gpu_types.InstanceData.fromMatrix(model, .{
        .albedo = math.vec4(1, 0, 0, 1),
        .metallic = 0.8,
        .roughness = 0.3,
    });
    // In column-major, column 3 stores translation
    try expect(inst.model_c3[0] == 5.0);
    try expect(inst.model_c3[1] == 10.0);
    try expect(inst.model_c3[2] == 15.0);
    try expect(inst.material[0] == 1.0); // albedo R
    try expect(inst.material[3] == 1.0); // alpha (default)
    try expect(inst.normal_c0[3] == 0.8); // metallic
    try expect(inst.normal_c1[3] == 0.3); // roughness
    try expect(inst.normal_c2[3] == 0.0); // occlusion strength: no map of it
}

test "InstanceData carries the receive-shadows flag" {
    const lit = gpu_types.InstanceData.fromMatrix(zm.identity(), .{});
    try expect(lit.flags[0] == 1.0);
    const unlit = gpu_types.InstanceData.fromMatrixWithFlags(zm.identity(), .{}, .{ .receive_shadows = false });
    try expect(unlit.flags[0] == 0.0);
}

test "InstanceData carries whose it is beside whether it is lit, apart from the weather it turns away" {
    var inst = gpu_types.InstanceData.fromMatrixWithFlags(zm.identity(), .{ .unlit = true, .second_uv = 15, .turned_away = 127 }, .{ .fade = -1 });
    const others = inst.flags[0];
    try expect(inst.flags[1] == 1);
    inst.setReceiver(1023);
    try expect(inst.flags[0] == others and inst.flags[1] == 1 + 2 * 1023);
}

test "InstanceData carries the maps of the second UV layout beside the shadow bit and the fade" {
    const inst = gpu_types.InstanceData.fromMatrixWithFlags(zm.identity(), .{ .second_uv = 0b1010, .occlusion = 0.5 }, .{ .fade = 1 });
    try expect(inst.flags[0] == 1 + 255 * 2 + 0b1010 * 512);
    try expect(inst.normal_c2[3] == 0.5);
}
