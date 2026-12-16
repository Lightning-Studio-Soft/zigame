//! **The one place the WebGPU bridge's struct offsets come from.** Every extern struct the
//! `wgpu` module declares (size, alignment, the byte offset of each field), every `WGPU*_*`
//! integer constant and the handful of `WGPU_*` limit macros — computed by the compiler for
//! whatever target this is compiled for. `wgpu_layout_gen.zig`, compiled for wasm32, prints it
//! as `web/wgpu-layout.js`, the table the JS reads descriptors through; nothing in the bridge
//! types an offset by hand.
//!
//! Two guards keep the table and the module in step (docs/WEB.md -> "The layout rule"):
//! `node tools/web/gen-wgpu.mjs --check` fails when the checked-in JS differs from what the
//! current module produces, and `hash` — exported by every wasm build as
//! `zigame_wgpu_layout_hash` — must equal the JS's `layoutHash`, or the bridge refuses to
//! start with a sentence instead of drawing garbage.
const std = @import("std");
const wgpu = @import("wgpu.zig");

/// One field of an extern struct: its name and byte offset.
pub const Field = struct { name: []const u8, offset: u32 };

/// One extern struct as the target lays it out.
pub const Struct = struct { name: []const u8, size: u32, alignment: u32, fields: []const Field };

/// One integer constant (`WGPUTextureFormat_BGRA8Unorm`, `WGPUBufferUsage_CopyDst`, ...).
pub const Constant = struct { name: []const u8, value: i128 };

/// The `WGPU_*` macros the bridge needs, target-sized (`WGPU_STRLEN` is `SIZE_MAX`).
pub const macro_names = [_][]const u8{
    "WGPU_ARRAY_LAYER_COUNT_UNDEFINED",
    "WGPU_COPY_STRIDE_UNDEFINED",
    "WGPU_DEPTH_SLICE_UNDEFINED",
    "WGPU_LIMIT_U32_UNDEFINED",
    "WGPU_LIMIT_U64_UNDEFINED",
    "WGPU_MIP_LEVEL_COUNT_UNDEFINED",
    "WGPU_QUERY_SET_INDEX_UNDEFINED",
    "WGPU_STRLEN",
    "WGPU_WHOLE_MAP_SIZE",
    "WGPU_WHOLE_SIZE",
};

/// A type name: `WGPU` + an upper-case letter, no underscore (`WGPUBufferDescriptor`).
fn isTypeName(name: []const u8) bool {
    return name.len > 4 and std.mem.startsWith(u8, name, "WGPU") and std.ascii.isUpper(name[4]) and
        std.mem.indexOfScalar(u8, name, '_') == null;
}

/// A constant name: `WGPU<Type>_<Value>` (`WGPUTextureFormat_BGRA8Unorm`).
fn isConstantName(name: []const u8) bool {
    return name.len > 4 and std.mem.startsWith(u8, name, "WGPU") and std.ascii.isUpper(name[4]) and
        std.mem.indexOfScalar(u8, name, '_') != null;
}

/// Every extern struct, in declaration order.
pub const structs: []const Struct = blk: {
    @setEvalBranchQuota(2_000_000);
    var list: []const Struct = &.{};
    for (@typeInfo(wgpu).@"struct".decl_names) |name| {
        if (!isTypeName(name)) continue;
        const value = @field(wgpu, name);
        if (@TypeOf(value) != type) continue;
        const info = @typeInfo(value);
        if (info != .@"struct" or info.@"struct".layout != .@"extern") continue;
        var fields: []const Field = &.{};
        for (info.@"struct".field_names) |field_name| {
            fields = fields ++ [_]Field{.{ .name = field_name, .offset = @offsetOf(value, field_name) }};
        }
        list = list ++ [_]Struct{.{ .name = name, .size = @sizeOf(value), .alignment = @alignOf(value), .fields = fields }};
    }
    break :blk list;
};

/// Every integer `WGPU*_*` constant, in declaration order, then `macro_names`.
pub const constants: []const Constant = blk: {
    @setEvalBranchQuota(2_000_000);
    var list: []const Constant = &.{};
    for (@typeInfo(wgpu).@"struct".decl_names) |name| {
        if (!isConstantName(name)) continue;
        const value = @field(wgpu, name);
        switch (@typeInfo(@TypeOf(value))) {
            .int, .comptime_int => list = list ++ [_]Constant{.{ .name = name, .value = value }},
            else => {},
        }
    }
    for (macro_names) |name| list = list ++ [_]Constant{.{ .name = name, .value = @field(wgpu, name) }};
    break :blk list;
};

/// The hash of this module's tables (`hashTables(structs, constants)`), computed at compile
/// time for the target: what `zigame_wgpu_layout_hash` answers.
pub const hash: u32 = blk: {
    @setEvalBranchQuota(20_000_000);
    break :blk hashTables(structs, constants);
};

/// FNV-1a over every name, size, alignment, offset and value, in order. Equal hashes mean
/// the JS table and the module agree on every byte the bridge reads.
pub fn hashTables(struct_list: []const Struct, constant_list: []const Constant) u32 {
    var state: u32 = 0x811c9dc5;
    for (struct_list) |item| {
        state = mixText(state, item.name);
        state = mixNumber(state, item.size);
        state = mixNumber(state, item.alignment);
        for (item.fields) |field| {
            state = mixText(state, field.name);
            state = mixNumber(state, field.offset);
        }
    }
    for (constant_list) |item| {
        const bits: u128 = @bitCast(item.value);
        state = mixText(state, item.name);
        state = mixNumber(state, @truncate(bits));
        state = mixNumber(state, @truncate(bits >> 64));
    }
    return state;
}

fn mixByte(state: u32, byte: u8) u32 {
    return (state ^ byte) *% 0x01000193;
}

fn mixText(state: u32, text: []const u8) u32 {
    var next = state;
    for (text) |byte| next = mixByte(next, byte);
    return mixByte(next, 0);
}

fn mixNumber(state: u32, number: u64) u32 {
    var next = state;
    var shift: u7 = 0;
    while (shift < 64) : (shift += 8) next = mixByte(next, @truncate(number >> @intCast(shift)));
    return next;
}

/// Write the table as the ES module `web/wgpu-layout.js`. Integers beyond 2^53 are BigInts.
pub fn writeJs(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(
        \\// GENERATED by tools/web/gen-wgpu.mjs from src/web/wgpu_layout.zig compiled for wasm32 — do not
        \\// edit. Every extern struct of the wasm32 `wgpu` module ($size, $align, then each field's byte
        \\// offset) and every WGPU constant. The bridge (web/zigame-webgpu.js) reads descriptors ONLY
        \\// through this table and refuses a module whose zigame_wgpu_layout_hash() differs from
        \\// layoutHash (docs/WEB.md -> "The layout rule").
        \\
    );
    try writer.print("export const layoutHash = 0x{x:0>8};\n\nexport const structs = {{\n", .{hash});
    for (structs) |item| {
        try writer.print("  {s}: {{ $size: {d}, $align: {d}", .{ item.name, item.size, item.alignment });
        for (item.fields) |field| try writer.print(", {s}: {d}", .{ field.name, field.offset });
        try writer.writeAll(" },\n");
    }
    try writer.writeAll("};\n\nexport const constants = {\n");
    for (constants) |item| {
        const big = item.value > (1 << 53) or item.value < -(1 << 53);
        try writer.print("  {s}: {d}{s},\n", .{ item.name, item.value, if (big) "n" else "" });
    }
    try writer.writeAll("};\n");
}

test {
    _ = @import("wgpu_layout_tests.zig");
}
