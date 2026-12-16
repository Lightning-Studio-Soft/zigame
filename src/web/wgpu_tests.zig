//! The checked-in wasm32 `wgpu` module (`src/web/wgpu.zig`) against the native one zwgpu
//! translates from the pinned wgpu-native archive at build time. They are two translations of
//! the same headers for two targets, so everything but the sizes must agree: the same types,
//! the same fields in the same order, the same constants, the same function names. A zwgpu
//! bump that changes `webgpu.h` fails here until `node tools/web/gen-wgpu.mjs` is run
//! (docs/WEB.md -> "The WebGPU bridge").
//!
//! Native only (it needs the native `wgpu` module), so it lives in `test:all`, which is handed
//! the web module as the SEPARATE module `wgpu_web` (build.zig): never `@import` its files from
//! `src/`, because a web build makes it the engine's `wgpu` and a file belongs to one module
//! only ("file exists in modules 'wgpu' and 'zigame'"). This test never analyses one of the
//! web module's FUNCTIONS: each is `extern "wgpu"`, and a native binary
//! that references one — even through `@TypeOf` — is linked against a library called `wgpu`
//! ("DLL import library for -lwgpu not found"). Their signatures are the header's text, which
//! `node tools/web/gen-wgpu.mjs --check` compares, and the wasm imports, which the bridge
//! checks against its own table (`node tools/web/check.mjs`).
const std = @import("std");
const native = @import("wgpu");
const web = @import("wgpu_web");

const Kind = enum { type_name, constant, function, other };

fn kindOf(name: []const u8) Kind {
    if (name.len > 4 and std.mem.startsWith(u8, name, "wgpu") and std.ascii.isUpper(name[4])) return .function;
    if (name.len <= 4 or !std.mem.startsWith(u8, name, "WGPU") or !std.ascii.isUpper(name[4])) return .other;
    return if (std.mem.indexOfScalar(u8, name, '_') == null) .type_name else .constant;
}

/// The last `.`-separated segment of a type's name: the same C type is
/// `wgpu.struct_WGPUX` in one module and `web.wgpu.struct_WGPUX` in the other. An anonymous
/// union or struct is numbered by its position in the whole translation (`union_unnamed_3`
/// natively, `union_unnamed_1` on wasm32, where libc declares fewer), so its number is
/// dropped and `expectSameType` compares its fields instead.
fn shortTypeName(comptime T: type) []const u8 {
    const full = @typeName(T);
    const dot = std.mem.lastIndexOfScalar(u8, full, '.') orelse return full;
    const short = full[dot + 1 ..];
    if (std.mem.indexOf(u8, short, "_unnamed_")) |at| return short[0 .. at + "_unnamed".len];
    return short;
}

/// The same C type in both translations: the same name, and for an anonymous aggregate the
/// same fields of the same types.
fn expectSameType(comptime Native: type, comptime Web: type) !void {
    try std.testing.expectEqualStrings(shortTypeName(Native), shortTypeName(Web));
    if (comptime std.mem.indexOf(u8, shortTypeName(Native), "_unnamed") == null) return;
    const native_names, const web_names = switch (@typeInfo(Native)) {
        .@"union" => .{ @typeInfo(Native).@"union".field_names, @typeInfo(Web).@"union".field_names },
        .@"struct" => .{ @typeInfo(Native).@"struct".field_names, @typeInfo(Web).@"struct".field_names },
        else => return,
    };
    try std.testing.expectEqual(native_names.len, web_names.len);
    inline for (native_names, web_names) |native_name, web_name| {
        try std.testing.expectEqualStrings(native_name, web_name);
        try expectSameType(@FieldType(Native, native_name), @FieldType(Web, web_name));
    }
}

fn countKinds(comptime Module: type) [4]usize {
    var counts: [4]usize = @splat(0);
    for (@typeInfo(Module).@"struct".decl_names) |name| counts[@backingInt(kindOf(name))] += 1;
    return counts;
}

test "the wasm32 wgpu module declares every native type, constant and function" {
    @setEvalBranchQuota(4_000_000);
    var missing: usize = 0;
    inline for (@typeInfo(native).@"struct".decl_names) |name| {
        const kind = comptime kindOf(name);
        if (kind != .other and !@hasDecl(web, name)) {
            std.debug.print("src/web/wgpu.zig lacks {s} (regenerate: node tools/web/gen-wgpu.mjs)\n", .{name});
            missing += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), missing);
    // And nothing beyond them but the two web additions.
    const native_counts = comptime countKinds(native);
    const web_counts = comptime countKinds(web);
    try std.testing.expectEqual(native_counts[@backingInt(Kind.type_name)] + 1, web_counts[@backingInt(Kind.type_name)]);
    try std.testing.expectEqual(native_counts[@backingInt(Kind.constant)] + 1, web_counts[@backingInt(Kind.constant)]);
    try std.testing.expectEqual(native_counts[@backingInt(Kind.function)], web_counts[@backingInt(Kind.function)]);
}

test "every extern struct has the same fields in the same order, every constant the same value" {
    @setEvalBranchQuota(4_000_000);
    var structs: usize = 0;
    var constants: usize = 0;
    inline for (@typeInfo(native).@"struct".decl_names) |name| {
        switch (comptime kindOf(name)) {
            .type_name => {
                const Native = @field(native, name);
                if (@TypeOf(Native) == type and @typeInfo(Native) == .@"struct" and @typeInfo(Native).@"struct".layout == .@"extern") {
                    const native_info = @typeInfo(Native).@"struct";
                    const web_info = @typeInfo(@field(web, name)).@"struct";
                    try std.testing.expectEqual(native_info.field_names.len, web_info.field_names.len);
                    inline for (native_info.field_names, web_info.field_names, native_info.field_types, web_info.field_types) |native_name, web_name, native_type, web_type| {
                        try std.testing.expectEqualStrings(native_name, web_name);
                        try expectSameType(native_type, web_type);
                    }
                    structs += 1;
                }
            },
            .constant => {
                const value = @field(native, name);
                switch (@typeInfo(@TypeOf(value))) {
                    .int, .comptime_int => {
                        try std.testing.expectEqual(@as(i128, value), @as(i128, @field(web, name)));
                        constants += 1;
                    },
                    else => {},
                }
            },
            else => {},
        }
    }
    try std.testing.expect(structs >= 100);
    try std.testing.expect(constants >= 600);
}
