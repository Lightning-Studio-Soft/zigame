const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const gpu_generator = @import("gpu_generator.zig");
const sdf_compute = @import("sdf_compute.zig");

test "GpuTerrainGenerator module compiles cleanly" {
    // Verify the module's types are accessible
    _ = gpu_generator.GpuTerrainGenerator;
}

test "composeSdfShader produces valid concatenation for planet SDF" {
    const planet_wgsl =
        \\fn sdf_distance(p: vec3f) -> f32 {
        \\    let center = vec3f(0.0, 0.0, 0.0);
        \\    let radius = 500.0;
        \\    return length(p - center) - radius;
        \\}
    ;

    const result = try sdf_compute.composeSdfShader(std.testing.allocator, planet_wgsl);
    defer std.testing.allocator.free(result);

    // Should contain the user function
    try expect(std.mem.indexOf(u8, result, "fn sdf_distance") != null);
    try expect(std.mem.indexOf(u8, result, "radius = 500.0") != null);

    // Should also contain the engine prelude entry point
    try expect(std.mem.indexOf(u8, result, "@compute") != null);
    try expect(std.mem.indexOf(u8, result, "fn main") != null);
}

test "composeSdfShader works with minimal SDF function" {
    const minimal_sdf = "fn sdf_distance(p: vec3f) -> f32 { return p.y; }";
    const result = try sdf_compute.composeSdfShader(std.testing.allocator, minimal_sdf);
    defer std.testing.allocator.free(result);

    try expect(result.len == minimal_sdf.len + 1 + sdf_compute.SDF_EVAL_PRELUDE.len);
}

test "composeSdfShader preserves user code exactly" {
    const user_sdf =
        \\// Custom terrain with noise
        \\fn hash(p: vec3f) -> f32 {
        \\    return fract(sin(dot(p, vec3f(12.9898, 78.233, 45.164))) * 43758.5453);
        \\}
        \\fn sdf_distance(p: vec3f) -> f32 {
        \\    return length(p) - 100.0 + hash(p) * 5.0;
        \\}
    ;
    const result = try sdf_compute.composeSdfShader(std.testing.allocator, user_sdf);
    defer std.testing.allocator.free(result);

    // First N bytes should be exactly the user code
    try expect(std.mem.startsWith(u8, result, user_sdf));
}
