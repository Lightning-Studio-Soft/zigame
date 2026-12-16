//! The hand-written half of the wasm32 `wgpu` module (`src/web/wgpu.zig` is the generated half
//! and re-exports the two declarations below). Everything here exists because the browser is
//! not wgpu-native (docs/WEB.md -> "The WebGPU bridge"):
//!
//! - **The canvas surface source.** A page has no window handle; a surface is a `<canvas>`
//!   named by a CSS selector, chained onto `WGPUSurfaceDescriptor` the way Emscripten's
//!   `webgpu.h` spells it (same struct, same `sType` value), so a host written against either
//!   header makes the same call.
//! - **The heap the bridge writes into.** WebGPU answers in JS objects; C callers expect
//!   bytes in their own memory (an adapter's name, a surface's format list, a mapped buffer's
//!   contents, a callback's message). The bridge asks the module for that memory through
//!   `zigame_wgpu_alloc` / `zigame_wgpu_free`, so it never guesses at free space.
//! - **The layout handshake.** `zigame_wgpu_layout_hash` is the hash of every struct offset
//!   and constant the bridge's generated `web/wgpu-layout.js` was made from; the bridge
//!   refuses to start on a mismatch instead of reading a moved field as garbage.
//!
//! The exports are only emitted for a wasm target: the native declaration test compiles this
//! file too, and a native binary has no business exporting a wasm heap.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu.zig");
const layout = @import("wgpu_layout.zig");

/// The chained struct naming the `<canvas>` a surface draws into (Emscripten's
/// `WGPUEmscriptenSurfaceSourceCanvasHTMLSelector`): chain it onto a
/// `WGPUSurfaceDescriptor` with `sType = WGPUSType_EmscriptenSurfaceSourceCanvasHTMLSelector`
/// and `selector = "#zigame"`.
pub const WGPUEmscriptenSurfaceSourceCanvasHTMLSelector = extern struct {
    chain: wgpu.WGPUChainedStruct = .{},
    selector: wgpu.WGPUStringView = .{},
};

/// Emscripten's `sType` for the canvas selector (outside every range webgpu.h and
/// wgpu-native's own `sType`s use).
pub const WGPUSType_EmscriptenSurfaceSourceCanvasHTMLSelector: c_int = 0x00040000;

comptime {
    if (builtin.cpu.arch.isWasm()) _ = exports;
}

/// The bytes before every `zigame_wgpu_alloc` block: its total size, so `free` needs only
/// the address the bridge was given.
const header_size = 16;

const exports = struct {
    /// `size` bytes, 16-aligned, for the bridge to fill; 0 when memory is exhausted.
    export fn zigame_wgpu_alloc(size: usize) usize {
        const total = size + header_size;
        const block = std.heap.wasm_allocator.alignedAlloc(u8, .@"16", total) catch return 0;
        std.mem.writeInt(usize, block[0..@sizeOf(usize)], total, .little);
        return @intFromPtr(block.ptr) + header_size;
    }

    /// Give back a block from `zigame_wgpu_alloc` (0 is ignored).
    export fn zigame_wgpu_free(address: usize) void {
        if (address == 0) return;
        const start: [*]align(16) u8 = @ptrFromInt(address - header_size);
        const total = std.mem.readInt(usize, start[0..@sizeOf(usize)], .little);
        std.heap.wasm_allocator.free(start[0..total]);
    }

    /// The hash `web/wgpu-layout.js` carries as `layoutHash` (see `wgpu_layout.zig`).
    export fn zigame_wgpu_layout_hash() u32 {
        return layout.hash;
    }
};
