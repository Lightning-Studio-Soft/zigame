//! **Finishing a command encoder and submitting it** — the three calls every
//! pass of every frame ends with, and the two releases that belong to them.
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const gpu_errors = @import("gpu_errors.zig");
const passes = @import("passes.zig");

/// Finish `encoder` into a command buffer, submit it to `queue`, and release
/// BOTH handles. The submit consumes the recorded work, not the handles: the
/// encoder and the command buffer are still the caller's objects afterwards,
/// and wgpu-native keeps every one that is never released in its registry for
/// the life of the process (docs/TESTING.md).
///
/// A GPU error reported since the last submit (or a lost device) drops the
/// command buffer instead: wgpu-native's `wgpuQueueSubmit` of an invalid one
/// is fatal, callback or not, and the next frame records afresh
/// (`gpu_errors.takeSuspect`; docs/RENDERING.md → "GPU errors"). So is
/// every submit after a lost device, whatever it holds.
///
/// ⚠ **The one door to `wgpuQueueSubmit`**: `submit_scan_tests.zig` fails on
/// any other call in src/.
pub fn submitEncoder(queue: wgpu.WGPUQueue, encoder: wgpu.WGPUCommandEncoder, label: []const u8) void {
    _ = submitEncoderChecked(queue, encoder, label);
}

/// `submitEncoder`, and whether the work reached the queue: false when it was
/// dropped. A caller that reads the work's result back (a copy it maps) reads
/// nothing on false: the buffer holds no result of this work, and after a lost
/// device a map never completes as it should.
pub fn submitEncoderChecked(queue: wgpu.WGPUQueue, encoder: wgpu.WGPUCommandEncoder, label: []const u8) bool {
    const command = wgpu.wgpuCommandEncoderFinish(encoder, &wgpu.WGPUCommandBufferDescriptor{
        .nextInChain = null,
        .label = .{ .data = label.ptr, .length = label.len },
    });
    const submitted = !gpu_errors.takeSuspect();
    if (submitted) {
        wgpu.wgpuQueueSubmit(queue, 1, &command);
        passes.arrived(encoder);
    }
    wgpu.wgpuCommandBufferRelease(command);
    wgpu.wgpuCommandEncoderRelease(encoder);
    return submitted;
}

/// Let `encoder` go with what was recorded in it, which goes on from work that was refused.
/// The errors its recording met go with it: left behind, they would have whatever is submitted
/// next dropped, and that is another's sound work.
pub fn drop(encoder: wgpu.WGPUCommandEncoder) void {
    _ = gpu_errors.takeSuspect();
    wgpu.wgpuCommandEncoderRelease(encoder);
}

/// `submitEncoder`, and the queue's index of the submission, which
/// `wgpuDevicePoll` waits for (`pane_test_harness`'s pacing); null when the
/// work was dropped. The browser's queue has no index (its glue has no
/// `wgpuQueueSubmitForIndex`): there it submits and returns null.
pub fn submitEncoderForIndex(queue: wgpu.WGPUQueue, encoder: wgpu.WGPUCommandEncoder, label: []const u8) ?wgpu.WGPUSubmissionIndex {
    if (builtin.cpu.arch.isWasm()) {
        _ = submitEncoderChecked(queue, encoder, label);
        return null;
    }
    const command = wgpu.wgpuCommandEncoderFinish(encoder, &wgpu.WGPUCommandBufferDescriptor{
        .nextInChain = null,
        .label = .{ .data = label.ptr, .length = label.len },
    });
    const index: ?wgpu.WGPUSubmissionIndex = if (gpu_errors.takeSuspect()) null else wgpu.wgpuQueueSubmitForIndex(queue, 1, &command);
    if (index != null) passes.arrived(encoder);
    wgpu.wgpuCommandBufferRelease(command);
    wgpu.wgpuCommandEncoderRelease(encoder);
    return index;
}

test {
    _ = @import("submit_tests.zig");
    _ = @import("submit_scan_tests.zig");
    _ = @import("device_lost_tests.zig");
    _ = @import("gpu_errors.zig");
}
