const std = @import("std");
const wgpu = @import("wgpu");
const device = @import("device.zig");

test "window settings use supported presentation modes when vsync is disabled" {
    const fifo: wgpu.WGPUPresentMode = wgpu.WGPUPresentMode_Fifo;
    const immediate: wgpu.WGPUPresentMode = wgpu.WGPUPresentMode_Immediate;
    const mailbox: wgpu.WGPUPresentMode = wgpu.WGPUPresentMode_Mailbox;
    try std.testing.expectEqual(fifo, device.choosePresentMode(true, &.{ immediate, mailbox, fifo }));
    try std.testing.expectEqual(immediate, device.choosePresentMode(false, &.{ fifo, mailbox, immediate }));
    try std.testing.expectEqual(mailbox, device.choosePresentMode(false, &.{ fifo, mailbox }));
    try std.testing.expectEqual(fifo, device.choosePresentMode(false, &.{fifo}));
    try std.testing.expectEqual(fifo, device.choosePresentMode(false, &.{}));
}

test "a transparent window's swapchain is premultiplied where the surface offers it, else the default" {
    const opaque_mode: wgpu.WGPUCompositeAlphaMode = wgpu.WGPUCompositeAlphaMode_Opaque;
    const premultiplied: wgpu.WGPUCompositeAlphaMode = wgpu.WGPUCompositeAlphaMode_Premultiplied;
    const auto: wgpu.WGPUCompositeAlphaMode = wgpu.WGPUCompositeAlphaMode_Auto;
    // A Vulkan surface on Wayland offers both (Mesa's lavapipe does).
    try std.testing.expectEqual(premultiplied, device.chooseAlphaMode(true, &.{ opaque_mode, premultiplied }));
    // A surface with no premultiplied alpha (X11 without an ARGB visual): opaque, square corners.
    try std.testing.expectEqual(auto, device.chooseAlphaMode(true, &.{opaque_mode}));
    try std.testing.expectEqual(auto, device.chooseAlphaMode(true, &.{}));
    // A window that did not ask (the game runner's, X11's, Windows', macOS'): as it always was.
    try std.testing.expectEqual(auto, device.chooseAlphaMode(false, &.{ opaque_mode, premultiplied }));
}

test "the editor's window asks for a transparent surface only when borderless on Wayland" {
    const platform = @import("../platform/window_sdl3.zig");
    try std.testing.expect(platform.transparentSurface(.linux, false, "wayland"));
    try std.testing.expect(!platform.transparentSurface(.linux, false, "x11"));
    try std.testing.expect(!platform.transparentSurface(.linux, false, null));
    // ZIGAME_BORDERED: the OS frame, an opaque window inside it.
    try std.testing.expect(!platform.transparentSurface(.linux, true, "wayland"));
    try std.testing.expect(!platform.transparentSurface(.windows, false, "windows"));
    try std.testing.expect(!platform.transparentSurface(.macos, false, "cocoa"));
}

test "the window device asks for Vulkan first on Windows and Linux, and falls back to any backend" {
    // Startup (docs/TESTING.md -> "Targets": under a second). Asking wgpu for
    // "any" adapter enumerated Vulkan, D3D12 and GL just to pick Vulkan: on
    // the RTX 4080 the gpu phase of `zigame run`'s startup was 812-867 ms,
    // and 495-516 ms asking for Vulkan by name. A machine with no Vulkan
    // adapter still gets one: the second request asks for any.
    const vulkan: wgpu.WGPUBackendType = wgpu.WGPUBackendType_Vulkan;
    const any: wgpu.WGPUBackendType = wgpu.WGPUBackendType_Undefined;
    const d3d12: wgpu.WGPUBackendType = wgpu.WGPUBackendType_D3D12;
    try std.testing.expectEqualSlices(wgpu.WGPUBackendType, &.{ vulkan, any }, device.adapterPreference(.windows, null).slice());
    try std.testing.expectEqualSlices(wgpu.WGPUBackendType, &.{ vulkan, any }, device.adapterPreference(.linux, null).slice());
    // macOS has Metal and nothing else worth asking for.
    try std.testing.expectEqualSlices(wgpu.WGPUBackendType, &.{any}, device.adapterPreference(.macos, null).slice());
    // `ZIGAME_BACKEND` still decides when set, and is not second-guessed.
    try std.testing.expectEqualSlices(wgpu.WGPUBackendType, &.{d3d12}, device.adapterPreference(.windows, "d3d12").slice());
    try std.testing.expectEqualSlices(wgpu.WGPUBackendType, &.{vulkan}, device.adapterPreference(.linux, "vulkan").slice());
    try std.testing.expectEqualSlices(wgpu.WGPUBackendType, &.{ vulkan, any }, device.adapterPreference(.windows, "nonsense").slice());
}

test "a surface that gives no texture is named in words, each reason its own" {
    const timeout = device.acquireStatusName(@intCast(wgpu.WGPUSurfaceGetCurrentTextureStatus_Timeout));
    const outdated = device.acquireStatusName(@intCast(wgpu.WGPUSurfaceGetCurrentTextureStatus_Outdated));
    const lost = device.acquireStatusName(@intCast(wgpu.WGPUSurfaceGetCurrentTextureStatus_Lost));
    try std.testing.expect(std.mem.startsWith(u8, timeout, "timeout"));
    try std.testing.expect(std.mem.startsWith(u8, outdated, "outdated"));
    try std.testing.expect(std.mem.startsWith(u8, lost, "lost"));
    try std.testing.expectEqualStrings("an unknown status", device.acquireStatusName(99));
}

test "macOS's occluded window (wgpu-native's own status) is named, not called unknown" {
    // The first macOS run, with the screen locked, logged "an unknown status".
    const occluded = device.acquireStatusName(@intCast(wgpu.WGPUSurfaceGetCurrentTextureStatus_Occluded));
    try std.testing.expect(std.mem.startsWith(u8, occluded, "occluded"));
}

test "a window whose graphics card is busy asks for its next picture again, and isn't set up anew" {
    // Every host calls `resize` after a frame that got no image. That waits for the card with no limit: the window stood
    // still for as long as the card was busy, and answered nobody.
    const asks_again = !@import("builtin").os.tag.isDarwin(); // No image in time has other reasons there.
    var gpu: device.GpuDevice = undefined;
    gpu.timeouts = 0;
    gpu.last_acquire_failure = 0;
    try std.testing.expect(!gpu.waitsForCard());
    for (0..device.GpuDevice.patience) |_| {
        gpu.gaveNone(@intCast(wgpu.WGPUSurfaceGetCurrentTextureStatus_Timeout));
        try std.testing.expectEqual(asks_again, gpu.waitsForCard());
    }
    // A surface that no longer fits its window is set up anew at once, whatever came before.
    gpu.gaveNone(@intCast(wgpu.WGPUSurfaceGetCurrentTextureStatus_Outdated));
    try std.testing.expect(!gpu.waitsForCard());
}
