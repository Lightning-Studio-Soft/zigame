//! `GpuMeshParams` and the WGSL struct it is uploaded into, checked against
//! each other.
//!
//! ⚠ These are the tests that were on disk while the two layouts DISAGREED:
//! "GpuMeshParams is 32 bytes" passed the whole time, and the WGSL struct was
//! 48 (`origin: vec3f` is 16-byte aligned, and two scalars sat in front of it),
//! so wgpu refused every bind group and aborted the process. A size assert is
//! not a layout assert — the last test below reads the shader's own text and
//! walks it field by field.
const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const mesh_compute = @import("mesh_compute.zig");

const shader = @embedFile("../../shaders/compute/surface_nets.wgsl");

test "GpuMeshParams is 32 bytes" {
    try expectEqual(@as(usize, 32), @sizeOf(mesh_compute.GpuMeshParams));
}

test "GpuMeshParams default padding is zero" {
    const params = mesh_compute.GpuMeshParams{
        .resolution = 32,
        .cell_size = 1.0,
        .origin_x = 0.0,
        .origin_y = 0.0,
        .origin_z = 0.0,
        .iso_level = 0.0,
    };
    try expectEqual(@as(u32, 0), params._pad0);
    try expectEqual(@as(u32, 0), params._pad1);
}

test "GpuMeshParams fields are accessible" {
    const params = mesh_compute.GpuMeshParams{
        .resolution = 64,
        .cell_size = 0.5,
        .origin_x = -16.0,
        .origin_y = -16.0,
        .origin_z = -16.0,
        .iso_level = 0.1,
    };
    try expectEqual(@as(u32, 64), params.resolution);
    try expectEqual(@as(f32, 0.5), params.cell_size);
    try expectEqual(@as(f32, -16.0), params.origin_x);
    try expectEqual(@as(f32, 0.1), params.iso_level);
}

test "GpuMeshResult deinit frees allocated memory" {
    const vertices = try std.testing.allocator.alloc(f32, 18); // 3 vertices * 6 floats
    const indices = try std.testing.allocator.alloc(u32, 3);

    // Fill with test data
    for (vertices, 0..) |*v, i| v.* = @floatFromInt(i);
    indices[0] = 0;
    indices[1] = 1;
    indices[2] = 2;

    var result = mesh_compute.GpuMeshResult{
        .vertices = vertices,
        .indices = indices,
        .vertex_count = 3,
        .index_count = 3,
        .allocator = std.testing.allocator,
    };

    // deinit should free without leaking
    result.deinit();
}

test "GpuMeshResult empty state" {
    var result = mesh_compute.GpuMeshResult{
        .vertices = try std.testing.allocator.alloc(f32, 0),
        .indices = try std.testing.allocator.alloc(u32, 0),
        .vertex_count = 0,
        .index_count = 0,
        .allocator = std.testing.allocator,
    };
    defer result.deinit();

    try expectEqual(@as(u32, 0), result.vertex_count);
    try expectEqual(@as(u32, 0), result.index_count);
    try expectEqual(@as(usize, 0), result.vertices.len);
    try expectEqual(@as(usize, 0), result.indices.len);
}

test "Surface Nets WGSL shader is non-empty and contains expected entry points" {
    try expect(shader.len > 500);
    try expect(std.mem.indexOf(u8, shader, "count_vertices") != null);
    try expect(std.mem.indexOf(u8, shader, "emit_triangles") != null);
    try expect(std.mem.indexOf(u8, shader, "MeshParams") != null);
    try expect(std.mem.indexOf(u8, shader, "cell_vertex_map") != null);
    try expect(std.mem.indexOf(u8, shader, "atomicAdd") != null);
}

// ─── The two layouts, walked field by field ─────────────────────────────────

/// One field of a WGSL struct, as written in the shader.
const WgslField = struct {
    name: []const u8,
    type_name: []const u8,

    /// WGSL's alignment and size for the handful of types these params use.
    /// **`vec3f` is 16-byte aligned and 12 bytes long** — the whole trap in two
    /// numbers.
    fn layout(self: WgslField) !struct { alignment: usize, size: usize } {
        if (std.mem.eql(u8, self.type_name, "f32")) return .{ .alignment = 4, .size = 4 };
        if (std.mem.eql(u8, self.type_name, "u32")) return .{ .alignment = 4, .size = 4 };
        if (std.mem.eql(u8, self.type_name, "i32")) return .{ .alignment = 4, .size = 4 };
        if (std.mem.eql(u8, self.type_name, "vec3f")) return .{ .alignment = 16, .size = 12 };
        if (std.mem.eql(u8, self.type_name, "vec4f")) return .{ .alignment = 16, .size = 16 };
        std.debug.print("wgsl type this test does not know: {s}\n", .{self.type_name});
        return error.UnknownWgslType;
    }
};

/// Where the Zig `GpuMeshParams` field called `name` starts.
///
/// `@offsetOf` wants a comptime name and the WGSL walk has a runtime one, so
/// the field list is walked `inline` to get from one to the other.
fn zigOffset(name: []const u8) !usize {
    // ⚠ `@typeInfo(T).@"struct"` has `field_names` on this compiler, not
    // `fields` (`std.lang.Type.Struct`); `core.zig` uses `decl_names` next door
    // for the same reason.
    inline for (@typeInfo(mesh_compute.GpuMeshParams).@"struct".field_names) |field_name| {
        if (std.mem.eql(u8, field_name, name)) return @offsetOf(mesh_compute.GpuMeshParams, field_name);
    }
    std.debug.print("GpuMeshParams has no field called {s}" ++ [_]u8{10}, .{name});
    return error.NoSuchZigField;
}

/// The fields of `struct <name>` in `source`, in order.
fn wgslStruct(source: []const u8, name: []const u8, out: []WgslField) ![]const WgslField {
    var needle_buffer: [64]u8 = undefined;
    const needle = try std.fmt.bufPrint(&needle_buffer, "struct {s} {{", .{name});
    const start = std.mem.indexOf(u8, source, needle) orelse return error.StructNotFound;
    const body_start = start + needle.len;
    const body_end = std.mem.indexOfScalarPos(u8, source, body_start, '}') orelse return error.StructNotClosed;

    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, source[body_start..body_end], '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r,");
        if (line.len == 0 or std.mem.startsWith(u8, line, "//")) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (count == out.len) return error.TooManyFields;
        out[count] = .{
            .name = std.mem.trim(u8, line[0..colon], " \t"),
            .type_name = std.mem.trim(u8, line[colon + 1 ..], " \t,"),
        };
        count += 1;
    }
    return out[0..count];
}

test "the WGSL MeshParams and the Zig GpuMeshParams have the same layout" {
    var buffer: [16]WgslField = undefined;
    const fields = try wgslStruct(shader, "MeshParams", &buffer);

    // The Zig struct spells a `vec3f` as three floats, so the names differ by
    // that much and nothing else.
    const expected_names = [_][]const u8{ "origin", "cell_size", "resolution", "iso_level", "_pad0", "_pad1" };
    try expectEqual(expected_names.len, fields.len);

    var offset: usize = 0;
    var struct_alignment: usize = 1;
    for (fields, expected_names) |field, expected| {
        try std.testing.expectEqualStrings(expected, field.name);
        const layout = try field.layout();
        struct_alignment = @max(struct_alignment, layout.alignment);
        offset = std.mem.alignForward(usize, offset, layout.alignment);

        // Every WGSL field lands where the Zig field of the same name does…
        if (std.mem.eql(u8, field.name, "origin")) {
            try expectEqual(offset, try zigOffset("origin_x"));
            try expectEqual(offset + 4, try zigOffset("origin_y"));
            try expectEqual(offset + 8, try zigOffset("origin_z"));
        } else {
            try expectEqual(offset, try zigOffset(field.name));
        }
        offset += layout.size;
    }

    // …and the struct is the same SIZE, which is what wgpu compares when it
    // binds the buffer ("bound with size 32 where the shader expects 48").
    const wgsl_size = std.mem.alignForward(usize, offset, struct_alignment);
    try expectEqual(@sizeOf(mesh_compute.GpuMeshParams), wgsl_size);
}

test "the layout check can say no: the order this struct used to be written in" {
    // `resolution, cell_size, origin, iso_level, _pad` — 32 bytes on the Zig
    // side, 48 in WGSL, and every field but the first two reading the wrong
    // memory. If the walk above cannot fail this, it cannot pass anything.
    const broken =
        \\struct MeshParams {
        \\    resolution: u32,
        \\    cell_size: f32,
        \\    origin: vec3f,
        \\    iso_level: f32,
        \\    _pad: u32,
        \\}
    ;
    var buffer: [16]WgslField = undefined;
    const fields = try wgslStruct(broken, "MeshParams", &buffer);
    try expectEqual(@as(usize, 5), fields.len);

    var offset: usize = 0;
    var struct_alignment: usize = 1;
    for (fields) |field| {
        const layout = try field.layout();
        struct_alignment = @max(struct_alignment, layout.alignment);
        offset = std.mem.alignForward(usize, offset, layout.alignment);
        if (std.mem.eql(u8, field.name, "origin")) {
            // Pushed to 16 by the two scalars in front of it — the defect, in
            // one number.
            try expectEqual(@as(usize, 16), offset);
            try expect(offset != try zigOffset("origin_x"));
        }
        offset += layout.size;
    }
    try expectEqual(@as(usize, 48), std.mem.alignForward(usize, offset, struct_alignment));
    try expect(std.mem.alignForward(usize, offset, struct_alignment) != @sizeOf(mesh_compute.GpuMeshParams));
}

test "the struct reader finds nothing when there is nothing to find" {
    var buffer: [16]WgslField = undefined;
    try std.testing.expectError(error.StructNotFound, wgslStruct(shader, "NoSuchStruct", &buffer));
}
