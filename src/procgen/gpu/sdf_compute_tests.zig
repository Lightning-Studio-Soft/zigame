const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const sdf_compute = @import("sdf_compute.zig");

test "GpuSdfParams is 32 bytes" {
    try expectEqual(@as(usize, 32), @sizeOf(sdf_compute.GpuSdfParams));
}

test "GpuSdfParams default padding is zero" {
    const params = sdf_compute.GpuSdfParams{
        .origin_x = 1.0,
        .origin_y = 2.0,
        .origin_z = 3.0,
        .cell_size = 0.5,
        .resolution = 32,
        .seed = 42,
    };
    try expectEqual(@as(u32, 0), params._pad0);
    try expectEqual(@as(u32, 0), params._pad1);
}

test "GpuSdfParams fields are accessible" {
    const params = sdf_compute.GpuSdfParams{
        .origin_x = -100.0,
        .origin_y = -100.0,
        .origin_z = -100.0,
        .cell_size = 6.25,
        .resolution = 64,
        .seed = -7,
    };
    try expectEqual(@as(f32, -100.0), params.origin_x);
    try expectEqual(@as(f32, 6.25), params.cell_size);
    try expectEqual(@as(u32, 64), params.resolution);
    try expectEqual(@as(i32, -7), params.seed);
}

test "SDF_EVAL_PRELUDE is non-empty and contains expected keywords" {
    const prelude = sdf_compute.SDF_EVAL_PRELUDE;
    try expect(prelude.len > 100);
    try expect(std.mem.indexOf(u8, prelude, "sdf_distance") != null);
    try expect(std.mem.indexOf(u8, prelude, "@compute") != null);
    try expect(std.mem.indexOf(u8, prelude, "SdfParams") != null);
    try expect(std.mem.indexOf(u8, prelude, "@group(0)") != null);
}

test "composeSdfShader concatenates user code + prelude" {
    const user_sdf =
        \\fn sdf_distance(p: vec3f) -> f32 {
        \\    return length(p) - 100.0;
        \\}
    ;
    const result = try sdf_compute.composeSdfShader(std.testing.allocator, user_sdf);
    defer std.testing.allocator.free(result);

    // Should start with user code
    try expect(std.mem.startsWith(u8, result, "fn sdf_distance"));

    // Should end with the prelude (which contains @compute entry point)
    try expect(std.mem.indexOf(u8, result, "@compute") != null);

    // Total length = user + newline + prelude
    try expectEqual(user_sdf.len + 1 + sdf_compute.SDF_EVAL_PRELUDE.len, result.len);
}

test "composeSdfShader separates user code with newline" {
    const user_sdf = "fn sdf_distance(p: vec3f) -> f32 { return 0.0; }";
    const result = try sdf_compute.composeSdfShader(std.testing.allocator, user_sdf);
    defer std.testing.allocator.free(result);

    // The separator newline should be at the join point
    try expectEqual(@as(u8, '\n'), result[user_sdf.len]);
}

// ─── The composed shader, on a device ────────────────────────────────────────
//
// Everything above is about a STRING: `composeSdfShader` concatenates, and four
// tests said so while the shader the engine actually compiled had no
// `sdf_distance` in it at all. A concatenation nobody feeds to a GPU proves
// nothing about the GPU. These three ask wgpu.

const wgpu = @import("wgpu");
const gpu_test_helper = @import("../../gpu/gpu_test_helper.zig");

const GpuTestDevice = gpu_test_helper.GpuTestDevice;
const ErrorScope = gpu_test_helper.ErrorScope;

const SPHERE_SDF =
    \\fn sdf_distance(p: vec3f) -> f32 {
    \\    return length(p) - 5.0;
    \\}
;

/// Hand `source` to wgpu as a compute shader inside an error scope and answer
/// how many validation errors it raised. **A broken shader comes back with a
/// NON-NULL module**, so this — not `orelse` — is how a WGSL string is checked.
fn shaderErrors(gpu: GpuTestDevice, source: []const u8) usize {
    const scope = ErrorScope.push(gpu.device, gpu.instance);
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = wgpu.WGPUStringView{ .data = source.ptr, .length = source.len },
    };
    const desc = wgpu.WGPUShaderModuleDescriptor{
        .nextInChain = @ptrCast(&wgsl),
        .label = wgpu.WGPUStringView{ .data = "sdf_compose_check", .length = 17 },
    };
    const module = wgpu.wgpuDeviceCreateShaderModule(gpu.device, &desc);
    if (module != null) wgpu.wgpuShaderModuleRelease(module);
    return scope.pop();
}

test "the composed SDF shader holds the user's body and wgpu compiles it" {
    const gpu = try GpuTestDevice.shared();

    const composed = try sdf_compute.composeSdfShader(std.testing.allocator, SPHERE_SDF);
    defer std.testing.allocator.free(composed);

    // The body is in the source…
    try expect(std.mem.indexOf(u8, composed, "return length(p) - 5.0;") != null);
    // …and so is the prelude's entry point, which is what calls it.
    try expect(std.mem.indexOf(u8, composed, "fn main(") != null);
    // …and the identifier the prelude needs resolves, which is the whole point:
    // the prelude ALONE is a shader with "no definition in scope for
    // identifier: `sdf_distance`" and wgpu says so.
    try expectEqual(@as(usize, 0), shaderErrors(gpu, composed));
}

test "the shader check can say no: the prelude alone, and a body with a typo" {
    const gpu = try GpuTestDevice.shared();

    // What `SdfEvaluator.init` used to compile — the prelude with the user's
    // function DISCARDED. If this ever reads 0, the check above is worthless.
    try expect(shaderErrors(gpu, sdf_compute.SDF_EVAL_PRELUDE) > 0);

    // …and a body that is not WGSL at all.
    const broken = try sdf_compute.composeSdfShader(
        std.testing.allocator,
        "fn sdf_distance(p: vec3f) -> f32 { return lenght(p) - 5.0; }",
    );
    defer std.testing.allocator.free(broken);
    try expect(shaderErrors(gpu, broken) > 0);
}

test "SdfEvaluator.init compiles the body it was given, not the prelude alone" {
    const gpu = try GpuTestDevice.shared();

    const scope = ErrorScope.push(gpu.device, gpu.instance);
    var evaluator = try sdf_compute.SdfEvaluator.init(
        gpu.device,
        gpu.queue,
        gpu.instance,
        std.testing.allocator,
        SPHERE_SDF,
    );
    defer evaluator.deinit();
    // Red before the fix: one "no definition in scope for identifier:
    // `sdf_distance`" from the shader module, and the process aborted on it
    // outside a scope.
    try expectEqual(@as(usize, 0), scope.pop());
    try expect(evaluator.pipeline.handle != null);
    try expect(evaluator.pipeline.bind_group_layout != null);
}
