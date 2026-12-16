//! Prints `web/wgpu-layout.js` — the struct offsets and constants of the `wgpu` module as THIS
//! target lays them out. Compiled for wasm32-wasi and run under Node by
//! `node tools/web/gen-wgpu.mjs` (which also checks the file is current); compiled for any
//! other target it would print that target's layouts, which is why it is never run natively.
const std = @import("std");
const layout = @import("wgpu_layout.zig");

pub fn main(init: std.process.Init) !void {
    var buffer: [16 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try layout.writeJs(&stdout.interface);
    try stdout.interface.flush();
}
