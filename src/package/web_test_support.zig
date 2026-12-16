//! Test support for the web build (`web.zig`): WebAssembly binaries shaped like the web game
//! module — or like what it must not be — built byte by byte, so a test never needs a wasm
//! toolchain. Only the two sections `web.checkModule` reads (imports, exports) and a custom
//! section it must step over.
const std = @import("std");
const web = @import("web.zig");

const Allocator = std.mem.Allocator;

/// One export: a name and its kind (0 function, 1 table, 2 memory, 3 global).
pub const Export = struct { name: []const u8, kind: u8 = 0 };
/// One function import.
pub const Import = struct { module: []const u8, name: []const u8 };

fn appendLeb(allocator: Allocator, list: *std.ArrayList(u8), value: usize) !void {
    var rest = value;
    while (true) {
        const low: u8 = @intCast(rest & 0x7f);
        rest >>= 7;
        if (rest == 0) return list.append(allocator, low);
        try list.append(allocator, low | 0x80);
    }
}

fn appendName(allocator: Allocator, list: *std.ArrayList(u8), name: []const u8) !void {
    try appendLeb(allocator, list, name.len);
    try list.appendSlice(allocator, name);
}

fn appendSection(allocator: Allocator, out: *std.ArrayList(u8), id: u8, body: []const u8) !void {
    try out.append(allocator, id);
    try appendLeb(allocator, out, body.len);
    try out.appendSlice(allocator, body);
}

/// A WebAssembly binary with these function imports and these exports. Caller frees.
pub fn module(allocator: Allocator, imports: []const Import, exports: []const Export) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "\x00asm\x01\x00\x00\x00");

    var custom: std.ArrayList(u8) = .empty;
    defer custom.deinit(allocator);
    try appendName(allocator, &custom, "producers");
    try custom.appendSlice(allocator, "zigame test");
    try appendSection(allocator, &out, 0, custom.items);

    if (imports.len > 0) {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(allocator);
        try appendLeb(allocator, &body, imports.len);
        for (imports) |entry| {
            try appendName(allocator, &body, entry.module);
            try appendName(allocator, &body, entry.name);
            try body.appendSlice(allocator, &.{ 0, 0 });
        }
        try appendSection(allocator, &out, 2, body.items);
    }

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try appendLeb(allocator, &body, exports.len);
    for (exports, 0..) |entry, index| {
        try appendName(allocator, &body, entry.name);
        try body.append(allocator, entry.kind);
        try appendLeb(allocator, &body, index);
    }
    try appendSection(allocator, &out, 7, body.items);
    return out.toOwnedSlice(allocator);
}

/// The ABI's exports into `buffer`, less the one named `without` (`""` keeps them all), and
/// the WebGPU bridge's too when `with_bridge`.
pub fn abiExports(buffer: []Export, without: []const u8, with_bridge: bool) []const Export {
    var count: usize = 0;
    for (web.required_exports) |name| {
        if (std.mem.eql(u8, name, without)) continue;
        buffer[count] = .{ .name = name, .kind = if (std.mem.eql(u8, name, "memory")) 2 else 0 };
        count += 1;
    }
    if (with_bridge) {
        for (web.bridge_exports) |name| {
            buffer[count] = .{ .name = name };
            count += 1;
        }
    }
    return buffer[0..count];
}

/// A module the page can run: WASI and wgpu imports, every export it calls. Caller frees.
pub fn goodModule(allocator: Allocator) ![]u8 {
    var buffer: [32]Export = undefined;
    return module(allocator, &.{
        .{ .module = "wasi_snapshot_preview1", .name = "fd_write" },
        .{ .module = "wgpu", .name = "wgpuCreateInstance" },
    }, abiExports(&buffer, "", true));
}
