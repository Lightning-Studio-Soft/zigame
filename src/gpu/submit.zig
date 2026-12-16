//! **Finishing a command encoder and submitting it** — the three calls every
//! pass of every frame ends with, and the two releases that belong to them.
const wgpu = @import("wgpu");

/// Finish `encoder` into a command buffer, submit it to `queue`, and release
/// BOTH handles. The submit consumes the recorded work, not the handles: the
/// encoder and the command buffer are still the caller's objects afterwards,
/// and wgpu-native keeps every one that is never released in its registry for
/// the life of the process (docs/TESTING.md).
pub fn submitEncoder(queue: wgpu.WGPUQueue, encoder: wgpu.WGPUCommandEncoder, label: []const u8) void {
    const command = wgpu.wgpuCommandEncoderFinish(encoder, &wgpu.WGPUCommandBufferDescriptor{
        .nextInChain = null,
        .label = .{ .data = label.ptr, .length = label.len },
    });
    wgpu.wgpuQueueSubmit(queue, 1, &command);
    wgpu.wgpuCommandBufferRelease(command);
    wgpu.wgpuCommandEncoderRelease(encoder);
}

test {
    _ = @import("submit_tests.zig");
}
