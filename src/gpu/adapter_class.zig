//! **What this process renders on**: whether it is a graphics card of its own,
//! for the settings that choose their cost by it (`rendering.air_quality`'s
//! `auto`), and the adapter's kind and driver, for what one of them cannot draw.
//! Each host's device says what adapter it took as it takes it: wgpu-native
//! answers this for an adapter alone, and panics when a device is asked
//! (`wgpuDeviceGetAdapterInfo` is not there).
const std = @import("std");
const wgpu = @import("wgpu");
const software_surface = @import("software_surface.zig");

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

    /// Whether a hard sun is drawn faster without a soft one's rays in the shader (`LitVariant.lean`). On an M5 a toon surface took a
    /// twentieth longer without them, and a plain one as long.
    /// Windows in software has the surface shader from before those (`software_surface.zig`), and no second one beside it.
    pub fn gainsByLean(self: Adapter) bool {
        return self.backend != wgpu.WGPUBackendType_Metal and !self.isWindowsSoftware();
    }

    /// Windows drawing in software: a processor that plays a card for Direct3D. A page is told that it is
    /// drawn in software and not by what, so what draws there is taken for that one.
    pub fn isWindowsSoftware(self: Adapter) bool {
        return self.type == wgpu.WGPUAdapterType_CPU and (self.backend == wgpu.WGPUBackendType_D3D12 or self.backend == wgpu.WGPUBackendType_WebGPU);
    }

    /// Mesa drawing in software on Linux. It makes no texture read that only pixels past the edge of their triangle wait for, so what
    /// those tell the drawn pixels beside them (`dpdx`) is wrong wherever it hangs on a read under a condition.
    pub fn readsForDrawnPixelsOnly(self: Adapter) bool {
        return self.type == wgpu.WGPUAdapterType_CPU and self.backend == wgpu.WGPUBackendType_Vulkan;
    }
};

var kind = std.atomic.Value(wgpu.WGPUAdapterType).init(wgpu.WGPUAdapterType_Unknown);
var driver = std.atomic.Value(wgpu.WGPUBackendType).init(wgpu.WGPUBackendType_Undefined);

/// A device was made on this adapter: what whoever opens one says, before the first renderer on it.
pub fn madeOn(adapter: Adapter) void {
    software_surface.driver.store(if (adapter.isWindowsSoftware()) .windows_software else .other, .release);
    note(adapter);
}

/// From now on everything is chosen as for this adapter, but for the surface shader: that goes by what the device was made on.
/// So a test sees what another one is given.
pub fn note(adapter: Adapter) void {
    kind.store(adapter.type, .release);
    driver.store(adapter.backend, .release);
}

/// A device was made on `adapter`, which says itself what it is.
pub fn noteOf(adapter: wgpu.WGPUAdapter) void {
    var info: wgpu.WGPUAdapterInfo = .{};
    if (wgpu.wgpuAdapterGetInfo(adapter, &info) != wgpu.WGPUStatus_Success) return;
    defer wgpu.wgpuAdapterInfoFreeMembers(info);
    madeOn(.{ .type = info.adapterType, .backend = info.backendType });
}

/// The adapter this process draws on; one of no known kind while nobody has said, and in a page that
/// is not drawn in software.
pub fn current() Adapter {
    return .{ .type = kind.load(.acquire), .backend = driver.load(.acquire) };
}

/// **What the card is taken for** where a setting goes by whether it is one of its own: `ZIGAME_CARD`, which a headless
/// device reads (docs/TESTING.md → "CI"). So a machine whose graphics are built into the processor tests what a card of its
/// own is given. A driver's faults and how long it compiles go by the adapter there is.
pub const Taken = enum(u8) {
    /// Unset: for what it is.
    itself,
    /// `own`: for a card of its own.
    own,
    /// `shared`: for one inside the processor.
    shared,

    /// What a value of `ZIGAME_CARD` names; null for one it does not know, which the device refuses.
    pub fn parse(value: ?[]const u8) ?Taken {
        const name = value orelse return .itself;
        if (std.mem.eql(u8, name, "own")) return .own;
        if (std.mem.eql(u8, name, "shared")) return .shared;
        return null;
    }
};

var taken = std.atomic.Value(Taken).init(.itself);

/// From now on the card counts as this. Returns what it counted as before.
pub fn take(as: Taken) Taken {
    return taken.swap(as, .acq_rel);
}

/// True on a card of its own; false on one inside the processor, on a
/// processor playing one, in the browser, and while nobody has said.
pub fn isOwnCard() bool {
    return switch (taken.load(.acquire)) {
        .itself => current().type == wgpu.WGPUAdapterType_DiscreteGPU,
        .own => true,
        .shared => false,
    };
}

test "a card is taken for the other kind when a run says so, and a misspelt word is refused" {
    const before = take(.itself);
    defer _ = take(before);
    const real = current();
    defer note(real);
    note(.{ .type = wgpu.WGPUAdapterType_IntegratedGPU, .backend = wgpu.WGPUBackendType_Vulkan });
    try std.testing.expect(!isOwnCard());
    _ = take(Taken.parse("own").?);
    try std.testing.expect(isOwnCard());
    // The driver is still the one there is.
    try std.testing.expect(current().type == wgpu.WGPUAdapterType_IntegratedGPU);
    note(.{ .type = wgpu.WGPUAdapterType_DiscreteGPU, .backend = wgpu.WGPUBackendType_Vulkan });
    _ = take(Taken.parse("shared").?);
    try std.testing.expect(!isOwnCard());
    _ = take(Taken.parse(null).?);
    try std.testing.expect(isOwnCard());
    for ([_][]const u8{ "", "discrete", "Own" }) |word| try std.testing.expectEqual(null, Taken.parse(word));
}

test "only a card of its own counts as one" {
    const said = take(.itself);
    defer _ = take(said);
    const before = current();
    defer note(before);
    note(.{ .type = wgpu.WGPUAdapterType_DiscreteGPU, .backend = wgpu.WGPUBackendType_D3D12 });
    try std.testing.expect(isOwnCard());
    for ([_]wgpu.WGPUAdapterType{ wgpu.WGPUAdapterType_IntegratedGPU, wgpu.WGPUAdapterType_CPU, wgpu.WGPUAdapterType_Unknown }) |other| {
        note(.{ .type = other, .backend = wgpu.WGPUBackendType_D3D12 });
        try std.testing.expect(!isOwnCard());
    }
}

test "all but Apple's cards gain by a lean shader, and Windows in software has none" {
    for ([_]wgpu.WGPUBackendType{ wgpu.WGPUBackendType_Vulkan, wgpu.WGPUBackendType_D3D12, wgpu.WGPUBackendType_WebGPU, wgpu.WGPUBackendType_Metal }, [_]bool{ true, true, true, false }) |backend, gains| {
        const card = Adapter{ .type = wgpu.WGPUAdapterType_IntegratedGPU, .backend = backend };
        try std.testing.expectEqual(gains, card.gainsByLean());
    }
    for ([_]wgpu.WGPUBackendType{ wgpu.WGPUBackendType_D3D12, wgpu.WGPUBackendType_WebGPU }) |backend| {
        try std.testing.expect(!(Adapter{ .type = wgpu.WGPUAdapterType_CPU, .backend = backend }).gainsByLean());
    }
}

test "a page drawn in software is taken for Windows' own driver, and one on a card is not" {
    const real = current();
    defer note(real);
    for ([_]wgpu.WGPUAdapterType{ wgpu.WGPUAdapterType_CPU, wgpu.WGPUAdapterType_Unknown }, [_]bool{ true, false }) |kind_of, software| {
        note(.{ .type = kind_of, .backend = wgpu.WGPUBackendType_WebGPU });
        try std.testing.expectEqual(software, current().isWindowsSoftware());
        try std.testing.expect(!isOwnCard() and !current().compilesSlowly() and !current().readsForDrawnPixelsOnly());
    }
}
