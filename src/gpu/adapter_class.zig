//! **Whether this process renders on a graphics card of its own**, for the
//! settings that choose their cost by it (`rendering.air_quality`'s `auto`).
//! Each host's device says what adapter it took as it takes it: wgpu-native
//! answers this for an adapter alone, and panics when a device is asked
//! (`wgpuDeviceGetAdapterInfo` is not there).
const std = @import("std");
const wgpu = @import("wgpu");

var own_card = std.atomic.Value(bool).init(false);

/// A device was made on an adapter of this type.
pub fn note(adapter_type: wgpu.WGPUAdapterType) void {
    own_card.store(adapter_type == wgpu.WGPUAdapterType_DiscreteGPU, .release);
}

/// True on a card of its own; false on one inside the processor, on a
/// processor playing one, in the browser, and while nobody has said.
pub fn isOwnCard() bool {
    return own_card.load(.acquire);
}

test "only a card of its own counts as one" {
    const before = isOwnCard();
    defer own_card.store(before, .release);
    note(wgpu.WGPUAdapterType_DiscreteGPU);
    try std.testing.expect(isOwnCard());
    for ([_]wgpu.WGPUAdapterType{ wgpu.WGPUAdapterType_IntegratedGPU, wgpu.WGPUAdapterType_CPU, wgpu.WGPUAdapterType_Unknown }) |other| {
        note(other);
        try std.testing.expect(!isOwnCard());
    }
}
