//! **A lost device never panics inside wgpu-native** (docs/RENDERING.md →
//! "GPU errors"). Once a device is lost, wgpu-native's `wgpuQueueSubmit` is
//! fatal whatever it is handed, so every pass's submit goes through
//! `submit.submitEncoder`, which drops it; a readback says it cannot read
//! instead of waiting on work that never ran. Found on a Windows CI runner
//! under WARP: memory ran short, the device was lost, and an editor test's
//! frame was submitted anyway (`Error in wgpuQueueSubmit: … Parent device is
//! lost`, exit code 9, the whole test binary gone).
//!
//! The loss is stood in for through `gpu_errors.reportLost`, the door the
//! callback uses; the shared device itself stays fine.
const std = @import("std");
const wgpu = @import("wgpu");
const gpu_errors = @import("gpu_errors.zig");
const headless = @import("headless.zig");
const hud = @import("hud.zig");
const hud_dvui = @import("hud_dvui.zig");
const compute = @import("compute.zig");
const world_renderer = @import("world_renderer.zig");

const allocator = std.testing.allocator;

fn loseTheDevice() void {
    gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    gpu_errors.reportLost(wgpu.WGPUDeviceLostReason_Unknown, "the driver was reset");
}

test "after a lost device the HUD drops its frame's submit instead of handing it to wgpu-native" {
    const device = try headless.sharedDevice();
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch |err| {
        std.debug.print("no HUD overlay ({s}); skipping\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
    defer overlay.destroy();
    var target = try world_renderer.ColorTarget.create(device.device, 64, 48);
    defer target.deinit();
    const items = [_]hud.Item{.{
        .text = "Score 128",
        .x = 4,
        .y = 4,
        .align_x = 0,
        .align_y = 0,
        .size_px = 16,
        .color = .{ 1, 1, 1, 1 },
        .font = "sans",
    }};

    loseTheDevice();
    defer gpu_errors.resetForTest();
    overlay.draw(target.view, target.width, target.height, &items);
    try std.testing.expectEqual(@as(u32, 1), gpu_errors.droppedSubmits());
}

test "a readback after a lost device is an error, never a wait or stale pixels" {
    const device = try headless.sharedDevice();
    var target = try world_renderer.ColorTarget.create(device.device, 16, 8);
    defer target.deinit();

    loseTheDevice();
    defer gpu_errors.resetForTest();
    const pixels = headless.readback(allocator, device.instance, device.device, device.queue, &target) catch |err| {
        try std.testing.expectEqual(error.DeviceLost, err);
        return;
    };
    allocator.free(pixels);
    std.debug.print("a readback after a lost device returned {d} bytes\n", .{pixels.len});
    return error.TestUnexpectedResult;
}

test "a buffer mapped after a lost device is nothing to read" {
    const device = try headless.sharedDevice();
    const buffer = compute.createReadbackBuffer(device.device, "lost_readback", 16);
    defer wgpu.wgpuBufferRelease(buffer);

    loseTheDevice();
    defer gpu_errors.resetForTest();
    if (compute.mapBufferSync(device.instance, buffer, 16)) |_| {
        wgpu.wgpuBufferUnmap(buffer);
        std.debug.print("a buffer mapped after a lost device gave its bytes\n", .{});
        return error.TestUnexpectedResult;
    }
}
