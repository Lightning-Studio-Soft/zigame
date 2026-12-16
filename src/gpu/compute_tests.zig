//! ⚠ This file was in the build by no path at all until 2026-09-06: nothing
//! reached `gpu/compute.zig` (the engine module's `gpu` namespace is not walked
//! by `refAllDecls`), so its four tests had never compiled — and they do not,
//! as written: translate-c gives the `WGPU*_Constant`s type `c_int` while the
//! struct FIELDS they are compared with are `c_uint`, which production code
//! never notices because assigning a comptime-known constant coerces. Every
//! expectation below names the field's own type.
const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const compute = @import("compute.zig");
const wgpu = @import("wgpu");

/// `expected` as the type of `actual` — the translate-c `c_int` vs `c_uint`
/// mismatch above, in one place.
///
/// ⚠ `@as` will not do it: by the time the constant is an `anytype` PARAMETER
/// it is a runtime `c_int` value, and c_int -> c_uint is not a coercion. The
/// cast has to be explicit.
fn expectField(expected: anytype, actual: anytype) !void {
    try expectEqual(@as(@TypeOf(actual), @intCast(expected)), actual);
}

test "storageBufferEntry sets correct binding and type for read-write" {
    const entry = compute.storageBufferEntry(3, false);
    try expectEqual(@as(u32, 3), entry.binding);
    try expectField(wgpu.WGPUShaderStage_Compute, entry.visibility);
    try expectField(wgpu.WGPUBufferBindingType_Storage, entry.buffer.type);
}

test "storageBufferEntry sets correct type for read-only" {
    const entry = compute.storageBufferEntry(1, true);
    try expectEqual(@as(u32, 1), entry.binding);
    try expectField(wgpu.WGPUBufferBindingType_ReadOnlyStorage, entry.buffer.type);
}

test "uniformBufferEntry sets correct binding and type" {
    const entry = compute.uniformBufferEntry(0);
    try expectEqual(@as(u32, 0), entry.binding);
    try expectField(wgpu.WGPUShaderStage_Compute, entry.visibility);
    try expectField(wgpu.WGPUBufferBindingType_Uniform, entry.buffer.type);
}

test "bufferBindGroupEntry fills all fields correctly" {
    // Use a dummy handle value — we're only testing struct construction
    const dummy_buf: wgpu.WGPUBuffer = @ptrFromInt(0xDEAD);
    const entry = compute.bufferBindGroupEntry(2, dummy_buf, 256);
    try expectEqual(@as(u32, 2), entry.binding);
    try expectEqual(dummy_buf, entry.buffer);
    try expectEqual(@as(u64, 0), entry.offset);
    try expectEqual(@as(u64, 256), entry.size);
    try expect(entry.sampler == null);
    try expect(entry.textureView == null);
}
