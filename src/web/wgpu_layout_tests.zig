//! The wasm32 layouts the WebGPU bridge is built against (docs/WEB.md -> "The WebGPU bridge").
//!
//! The layout assertions only mean something compiled FOR wasm32: `node tools/web/check.mjs`
//! (or `node tools/web/zig-test-wasi.mjs src/web/wgpu_layout.zig`) runs this file that way,
//! under Node's WASI. It is part of the web `wgpu` module, not of the engine, so `test:all`
//! does not contain it (the allow-list in `test_reachability_tests.zig` says so); compiled
//! for any other target the layout tests skip and the hash test still runs.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu.zig");
const layout = @import("wgpu_layout.zig");

fn requireWasm32() !void {
    if (builtin.cpu.arch != .wasm32) return error.SkipZigTest;
}

fn find(name: []const u8) ?layout.Struct {
    for (layout.structs) |item| {
        if (std.mem.eql(u8, item.name, name)) return item;
    }
    return null;
}

fn offsetIn(item: layout.Struct, field: []const u8) ?u32 {
    for (item.fields) |candidate| {
        if (std.mem.eql(u8, candidate.name, field)) return candidate.offset;
    }
    return null;
}

test "pointers and size_t are 4 bytes and u64 is 8-aligned, as the bridge ABI says" {
    try requireWasm32();
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(usize));
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(wgpu.WGPUBuffer));
    // WGPUStringView = { ptr u32, len u32 }.
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(wgpu.WGPUStringView));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(wgpu.WGPUStringView, "length"));
    // Chained structs = { next u32, sType u32 }.
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(wgpu.WGPUChainedStruct));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(wgpu.WGPUChainedStruct, "sType"));
    // WGPUFlags are u64: `usage` is padded out to the next 8-byte boundary.
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(wgpu.WGPUBufferDescriptor, "usage"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(wgpu.WGPUBufferDescriptor, "size"));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(wgpu.WGPUBufferDescriptor));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(wgpu.WGPUBufferDescriptor));
}

test "the target-sized macros are wasm32's (WGPU_STRLEN is SIZE_MAX = 2^32 - 1)" {
    try requireWasm32();
    try std.testing.expectEqual(@as(u64, 0xFFFF_FFFF), wgpu.WGPU_STRLEN);
    try std.testing.expectEqual(@as(u64, 0xFFFF_FFFF), wgpu.WGPU_WHOLE_MAP_SIZE);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), wgpu.WGPU_WHOLE_SIZE);
}

test "the canvas surface source is Emscripten's: chain, then the selector" {
    try requireWasm32();
    const Selector = wgpu.WGPUEmscriptenSurfaceSourceCanvasHTMLSelector;
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Selector));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(Selector, "selector"));
    try std.testing.expectEqual(@as(c_int, 0x00040000), wgpu.WGPUSType_EmscriptenSurfaceSourceCanvasHTMLSelector);
}

test "the layout table holds every extern struct with the compiler's own offsets" {
    try requireWasm32();
    try std.testing.expect(layout.structs.len >= 100);
    const pipeline = find("WGPURenderPipelineDescriptor") orelse return error.MissingStruct;
    try std.testing.expectEqual(@as(u32, @sizeOf(wgpu.WGPURenderPipelineDescriptor)), pipeline.size);
    inline for (@typeInfo(wgpu.WGPURenderPipelineDescriptor).@"struct".field_names) |field_name| {
        try std.testing.expectEqual(@as(?u32, @offsetOf(wgpu.WGPURenderPipelineDescriptor, field_name)), offsetIn(pipeline, field_name));
    }
    // The web addition is in the table too: the bridge reads the selector through it.
    const selector = find("WGPUEmscriptenSurfaceSourceCanvasHTMLSelector") orelse return error.MissingStruct;
    try std.testing.expectEqual(@as(?u32, 8), offsetIn(selector, "selector"));
}

test "the layout hash changes when one field moves, and not otherwise" {
    const fields = [_]layout.Field{ .{ .name = "nextInChain", .offset = 0 }, .{ .name = "usage", .offset = 16 } };
    const moved = [_]layout.Field{ .{ .name = "nextInChain", .offset = 0 }, .{ .name = "usage", .offset = 8 } };
    const constants = [_]layout.Constant{.{ .name = "WGPUBufferUsage_CopyDst", .value = 8 }};
    const original = [_]layout.Struct{.{ .name = "WGPUBufferDescriptor", .size = 40, .alignment = 8, .fields = &fields }};
    const again = [_]layout.Struct{.{ .name = "WGPUBufferDescriptor", .size = 40, .alignment = 8, .fields = &fields }};
    const drifted = [_]layout.Struct{.{ .name = "WGPUBufferDescriptor", .size = 40, .alignment = 8, .fields = &moved }};
    try std.testing.expectEqual(layout.hashTables(&original, &constants), layout.hashTables(&again, &constants));
    try std.testing.expect(layout.hashTables(&original, &constants) != layout.hashTables(&drifted, &constants));
    const renumbered = [_]layout.Constant{.{ .name = "WGPUBufferUsage_CopyDst", .value = 16 }};
    try std.testing.expect(layout.hashTables(&original, &constants) != layout.hashTables(&original, &renumbered));
}
