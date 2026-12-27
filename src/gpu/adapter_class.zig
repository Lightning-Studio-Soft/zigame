//! **What this process renders on**: whether it is a graphics card of its own,
//! for the settings that choose their cost by it (`rendering.air_quality`'s
//! `auto`), and the adapter's kind and driver, for what one of them cannot draw.
//! Each host's device says what adapter it took as it takes it: wgpu-native
//! answers this for an adapter alone, and panics when a device is asked
//! (`wgpuDeviceGetAdapterInfo` is not there).
const std = @import("std");
const wgpu = @import("wgpu");

/// An adapter's kind and what drives it.
pub const Adapter = struct {
    type: wgpu.WGPUAdapterType,
    backend: wgpu.WGPUBackendType,

    /// Whether the driver takes seconds of a processor for one large shader: on
    /// Direct3D 12 wgpu has each compiled by Microsoft's FXC, whatever the card.
    /// Such a one is given what a picture asks for first (`gpu/lit_ahead.zig`).
    pub fn compilesSlowly(self: Adapter) bool {
        return self.backend == wgpu.WGPUBackendType_D3D12;
    }

    /// Windows drawing in software: a processor that plays a card for Direct3D.
    pub fn isWindowsSoftware(self: Adapter) bool {
        return self.type == wgpu.WGPUAdapterType_CPU and self.backend == wgpu.WGPUBackendType_D3D12;
    }

    /// Mesa drawing in software on Linux. It makes no texture read that only pixels past the edge of their triangle wait for, so what
    /// those tell the drawn pixels beside them (`dpdx`) is wrong wherever it hangs on a read under a condition.
    pub fn readsForDrawnPixelsOnly(self: Adapter) bool {
        return self.type == wgpu.WGPUAdapterType_CPU and self.backend == wgpu.WGPUBackendType_Vulkan;
    }
};

var kind = std.atomic.Value(wgpu.WGPUAdapterType).init(wgpu.WGPUAdapterType_Unknown);
var driver = std.atomic.Value(wgpu.WGPUBackendType).init(wgpu.WGPUBackendType_Undefined);

/// A device was made on this adapter.
pub fn note(adapter: Adapter) void {
    kind.store(adapter.type, .release);
    driver.store(adapter.backend, .release);
}

/// The adapter this process draws on; one of no known kind in the browser and
/// while nobody has said.
pub fn current() Adapter {
    return .{ .type = kind.load(.acquire), .backend = driver.load(.acquire) };
}

/// True on a card of its own; false on one inside the processor, on a
/// processor playing one, in the browser, and while nobody has said.
pub fn isOwnCard() bool {
    return current().type == wgpu.WGPUAdapterType_DiscreteGPU;
}

test "only a card of its own counts as one" {
    const before = current();
    defer note(before);
    note(.{ .type = wgpu.WGPUAdapterType_DiscreteGPU, .backend = wgpu.WGPUBackendType_D3D12 });
    try std.testing.expect(isOwnCard());
    for ([_]wgpu.WGPUAdapterType{ wgpu.WGPUAdapterType_IntegratedGPU, wgpu.WGPUAdapterType_CPU, wgpu.WGPUAdapterType_Unknown }) |other| {
        note(.{ .type = other, .backend = wgpu.WGPUBackendType_D3D12 });
        try std.testing.expect(!isOwnCard());
    }
}
