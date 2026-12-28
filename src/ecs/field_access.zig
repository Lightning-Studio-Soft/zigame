//! Generic read/write of one component field through its `FieldDescriptor`.
//!
//! `ptr` is the start of the component's bytes (as the World's runtime stores
//! hand it out, aligned to the component's alignment); the descriptor supplies
//! the offset, size and storage convention (see `component_meta.zig`). This is
//! what the serializer, the schema defaults, the MCP `set_component` and the
//! inspector all go through, so a component type is never named here.
const std = @import("std");
const component_meta = @import("component_meta.zig");
const sparse_set = @import("sparse_set.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const Entity = sparse_set.Entity;

pub const Error = error{
    /// The value does not fit the field's integer width/signedness.
    IntOutOfRange,
    /// The string does not fit the buffer (max `capacity - 1` bytes).
    StringTooLong,
    /// The enum variant name is not one of `enum_names`.
    UnknownVariant,
    /// The descriptor's type does not support this accessor.
    WrongFieldType,
};

fn at(ptr: [*]const u8, descriptor: *const FieldDescriptor) [*]const u8 {
    return ptr + descriptor.offset;
}

fn atMut(ptr: [*]u8, descriptor: *const FieldDescriptor) [*]u8 {
    return ptr + descriptor.offset;
}

/// Read a `.float` field (f32 or f64) as f64.
pub fn readFloat(ptr: [*]const u8, descriptor: *const FieldDescriptor) f64 {
    const base = at(ptr, descriptor);
    return switch (descriptor.size) {
        8 => @as(*align(1) const f64, @ptrCast(base)).*,
        else => @as(*align(1) const f32, @ptrCast(base)).*,
    };
}

/// Write a `.float` field.
pub fn writeFloat(ptr: [*]u8, descriptor: *const FieldDescriptor, value: f64) void {
    const base = atMut(ptr, descriptor);
    switch (descriptor.size) {
        8 => @as(*align(1) f64, @ptrCast(base)).* = value,
        else => @as(*align(1) f32, @ptrCast(base)).* = @floatCast(value),
    }
}

/// Read a `.int` field (any width/signedness) as i64. Unsigned 64-bit values
/// above `maxInt(i64)` saturate.
pub fn readInt(ptr: [*]const u8, descriptor: *const FieldDescriptor) i64 {
    const base = at(ptr, descriptor);
    if (descriptor.signed) {
        return switch (descriptor.size) {
            1 => @as(*align(1) const i8, @ptrCast(base)).*,
            2 => @as(*align(1) const i16, @ptrCast(base)).*,
            8 => @as(*align(1) const i64, @ptrCast(base)).*,
            else => @as(*align(1) const i32, @ptrCast(base)).*,
        };
    }
    return switch (descriptor.size) {
        1 => @as(*align(1) const u8, @ptrCast(base)).*,
        2 => @as(*align(1) const u16, @ptrCast(base)).*,
        8 => @intCast(@min(@as(*align(1) const u64, @ptrCast(base)).*, std.math.maxInt(i64))),
        else => @as(*align(1) const u32, @ptrCast(base)).*,
    };
}

/// Write a `.int` field; the value must fit the field's width and signedness.
pub fn writeInt(ptr: [*]u8, descriptor: *const FieldDescriptor, value: i64) Error!void {
    const base = atMut(ptr, descriptor);
    if (descriptor.signed) {
        switch (descriptor.size) {
            1 => @as(*align(1) i8, @ptrCast(base)).* = std.math.cast(i8, value) orelse return error.IntOutOfRange,
            2 => @as(*align(1) i16, @ptrCast(base)).* = std.math.cast(i16, value) orelse return error.IntOutOfRange,
            8 => @as(*align(1) i64, @ptrCast(base)).* = value,
            else => @as(*align(1) i32, @ptrCast(base)).* = std.math.cast(i32, value) orelse return error.IntOutOfRange,
        }
        return;
    }
    switch (descriptor.size) {
        1 => @as(*align(1) u8, @ptrCast(base)).* = std.math.cast(u8, value) orelse return error.IntOutOfRange,
        2 => @as(*align(1) u16, @ptrCast(base)).* = std.math.cast(u16, value) orelse return error.IntOutOfRange,
        8 => @as(*align(1) u64, @ptrCast(base)).* = std.math.cast(u64, value) orelse return error.IntOutOfRange,
        else => @as(*align(1) u32, @ptrCast(base)).* = std.math.cast(u32, value) orelse return error.IntOutOfRange,
    }
}

/// Read a `.bool` field.
pub fn readBool(ptr: [*]const u8, descriptor: *const FieldDescriptor) bool {
    return at(ptr, descriptor)[0] != 0;
}

/// Write a `.bool` field.
pub fn writeBool(ptr: [*]u8, descriptor: *const FieldDescriptor, value: bool) void {
    atMut(ptr, descriptor)[0] = @intFromBool(value);
}

/// Read all four lanes of a vector-like field (`vec2`/`vec3`/`vec4`/`color`).
/// Only the first `descriptor.field_type.lanes()` are meaningful.
pub fn readLanes(ptr: [*]const u8, descriptor: *const FieldDescriptor) [4]f32 {
    return @as(*align(1) const [4]f32, @ptrCast(at(ptr, descriptor))).*;
}

/// Write a vector-like field: the meaningful lanes come from `value`, the rest
/// are zeroed so the stored bytes are deterministic.
pub fn writeLanes(ptr: [*]u8, descriptor: *const FieldDescriptor, value: [4]f32) void {
    var lanes = value;
    // Direct edits and interpolation may reach here without a reader.
    if (descriptor.bounded_lanes) {
        for (lanes[0..descriptor.field_type.lanes()]) |*lane| {
            if (!std.math.isFinite(lane.*)) return;
            lane.* = @floatCast(std.math.clamp(@as(f64, lane.*), descriptor.min, descriptor.max));
        }
    }
    for (descriptor.field_type.lanes()..4) |lane| lanes[lane] = 0;
    @as(*align(1) [4]f32, @ptrCast(atMut(ptr, descriptor))).* = lanes;
}

/// Read a `.string` field as a slice into the component's bytes.
pub fn readString(ptr: [*]const u8, descriptor: *const FieldDescriptor) []const u8 {
    const buffer = at(ptr, descriptor)[0..descriptor.capacity];
    if (descriptor.len_offset) |len_offset| {
        const len: usize = ptr[len_offset];
        return buffer[0..@min(len, descriptor.capacity)];
    }
    const nul = std.mem.indexOfScalar(u8, buffer, 0) orelse descriptor.capacity;
    return buffer[0..nul];
}

/// Write a `.string` field: copies the bytes, NUL-terminates and updates the
/// length field when there is one. Rejects strings longer than `capacity - 1`.
pub fn writeString(ptr: [*]u8, descriptor: *const FieldDescriptor, value: []const u8) Error!void {
    if (descriptor.capacity == 0 or value.len > descriptor.capacity - 1) return error.StringTooLong;
    const buffer = atMut(ptr, descriptor)[0..descriptor.capacity];
    @memcpy(buffer[0..value.len], value);
    @memset(buffer[value.len..], 0);
    if (descriptor.len_offset) |len_offset| {
        ptr[len_offset] = @intCast(value.len);
    }
}

/// Read an `.enum_field` as its variant index (tag values are 0..n-1), or null
/// when the stored tag is out of range.
pub fn readEnumIndex(ptr: [*]const u8, descriptor: *const FieldDescriptor) ?usize {
    const base = at(ptr, descriptor);
    const raw: u64 = switch (descriptor.size) {
        2 => @as(*align(1) const u16, @ptrCast(base)).*,
        4 => @as(*align(1) const u32, @ptrCast(base)).*,
        8 => @as(*align(1) const u64, @ptrCast(base)).*,
        else => base[0],
    };
    if (raw >= descriptor.enum_names.len) return null;
    return @intCast(raw);
}

/// Read an `.enum_field` as its variant name, or null when the tag is out of range.
pub fn readEnumName(ptr: [*]const u8, descriptor: *const FieldDescriptor) ?[]const u8 {
    const index = readEnumIndex(ptr, descriptor) orelse return null;
    return descriptor.enum_names[index];
}

/// Write an `.enum_field` by variant index.
pub fn writeEnumIndex(ptr: [*]u8, descriptor: *const FieldDescriptor, index: usize) Error!void {
    if (index >= descriptor.enum_names.len) return error.UnknownVariant;
    const base = atMut(ptr, descriptor);
    switch (descriptor.size) {
        2 => @as(*align(1) u16, @ptrCast(base)).* = @intCast(index),
        4 => @as(*align(1) u32, @ptrCast(base)).* = @intCast(index),
        8 => @as(*align(1) u64, @ptrCast(base)).* = @intCast(index),
        else => base[0] = @intCast(index),
    }
}

/// Write an `.enum_field` by variant name (exact match, or a word the variant
/// had before: `FieldDescriptor.word`).
pub fn writeEnumName(ptr: [*]u8, descriptor: *const FieldDescriptor, name: []const u8) Error!void {
    return writeEnumIndex(ptr, descriptor, descriptor.word(name) orelse return error.UnknownVariant);
}

// ─── Row tables (`RowsDescriptor`) ──────────────────────────────────────────

/// How many rows of a row table are in use. A stored count past the capacity is
/// clamped rather than trusted, so damaged bytes can never walk off the array.
pub fn rowCount(ptr: [*]const u8, rows: *const RowsDescriptor) usize {
    return @min(ptr[rows.count_offset], rows.capacity);
}

/// Set how many rows are in use (clamped to the capacity).
pub fn setRowCount(ptr: [*]u8, rows: *const RowsDescriptor, count: usize) void {
    ptr[rows.count_offset] = @intCast(@min(count, rows.capacity));
}

/// The bytes of one row; the row's own `FieldDescriptor`s are relative to it.
pub fn rowPtr(ptr: [*]const u8, rows: *const RowsDescriptor, index: usize) [*]const u8 {
    return ptr + rows.offset + index * rows.stride;
}

/// `rowPtr` for writing.
pub fn rowPtrMut(ptr: [*]u8, rows: *const RowsDescriptor, index: usize) [*]u8 {
    return ptr + rows.offset + index * rows.stride;
}

/// Reset one row to the row type's defaults — what "add a row" writes.
pub fn clearRow(ptr: [*]u8, rows: *const RowsDescriptor, index: usize) void {
    const target = rowPtrMut(ptr, rows, index);
    if (rows.default_row.len == rows.stride) {
        @memcpy(target[0..rows.stride], rows.default_row);
    } else {
        @memset(target[0..rows.stride], 0);
    }
}

/// Read an `.entity` field.
pub fn readEntity(ptr: [*]const u8, descriptor: *const FieldDescriptor) Entity {
    return @as(*align(1) const Entity, @ptrCast(at(ptr, descriptor))).*;
}

/// Write an `.entity` field.
pub fn writeEntity(ptr: [*]u8, descriptor: *const FieldDescriptor, entity: Entity) void {
    @as(*align(1) Entity, @ptrCast(atMut(ptr, descriptor))).* = entity;
}

test {
    _ = @import("field_access_tests.zig");
}

/// Whether the field holds the same value at `ptr` as at `default`, as the
/// file would spell it: a string by its text (not the bytes after it), a
/// float by value (so -0 is 0, as `writeNumber` writes it).
pub fn atDefault(descriptor: *const FieldDescriptor, ptr: [*]const u8, default: [*]const u8) bool {
    return switch (descriptor.field_type) {
        .float => readFloat(ptr, descriptor) == readFloat(default, descriptor),
        .int => readInt(ptr, descriptor) == readInt(default, descriptor),
        .bool => readBool(ptr, descriptor) == readBool(default, descriptor),
        .vec2, .vec3, .vec4, .color => blk: {
            const lanes = readLanes(ptr, descriptor);
            const want = readLanes(default, descriptor);
            for (lanes[0..descriptor.field_type.lanes()], want[0..descriptor.field_type.lanes()]) |a, b| {
                if (a != b) break :blk false;
            }
            break :blk true;
        },
        .string => std.mem.eql(u8, readString(ptr, descriptor), readString(default, descriptor)),
        .enum_field => std.mem.eql(u8, readEnumName(ptr, descriptor) orelse "", readEnumName(default, descriptor) orelse ""),
        .entity => readEntity(ptr, descriptor) == readEntity(default, descriptor),
    };
}
