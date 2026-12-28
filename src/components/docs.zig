//! **Each component documents itself.** The `description` on a component and
//! the `tooltip` on every field are written once, in the component's own file,
//! and this is where they turn into the table in `docs/PROJECT_FORMAT.md`.
//!
//! Same source, four readers: the drawer's tooltips, the Add-component palette,
//! the JSON Schema the agent reads (`schema.zig`), and this table. `zigame docs
//! components` prints it (and `--write <file>` replaces the marked block in a
//! file); `docs_tests.zig` embeds the doc and fails when it has drifted, so the
//! table cannot go stale without a red test.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");

pub const ComponentMeta = component_meta.ComponentMeta;
pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;

/// The line that opens the generated block in a Markdown file.
pub const begin_marker = "<!-- generated: components (zigame docs components) -->";
/// The line that closes it.
pub const end_marker = "<!-- /generated -->";

/// The whole table, ready to paste between the markers. Caller frees.
pub fn componentTable(allocator: std.mem.Allocator, metas: []const ComponentMeta) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    writeComponentTable(&out.writer, metas) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Write the table: one row per component, in registry order (which is the
/// order a scene file lists them in).
pub fn writeComponentTable(writer: *std.Io.Writer, metas: []const ComponentMeta) std.Io.Writer.Error!void {
    try writer.writeAll("| Component | What it is | Fields (type, default, range) |\n");
    try writer.writeAll("| --- | --- | --- |\n");
    for (metas) |*meta| {
        try writer.print("| `{s}` | ", .{meta.name});
        try writeCellText(writer, meta.description);
        try writer.writeAll(" | ");
        var first = true;
        for (meta.fields) |*field| {
            if (!first) try writer.writeAll("<br>");
            first = false;
            try writeField(writer, field, meta.default_bytes);
        }
        for (meta.rows) |*table| {
            if (!first) try writer.writeAll("<br>");
            first = false;
            if (table.numbers) {
                try writer.print("`{s}` up to {d} numbers", .{ table.name, table.capacity });
            } else {
                try writer.print("`{s}` up to {d} {s} rows", .{ table.name, table.capacity, table.row_name });
            }
            if (table.tooltip.len != 0) {
                try writer.writeAll(" — ");
                try writeCellText(writer, table.tooltip);
            }
        }
        if (first) try writer.writeAll("—");
        try writer.writeAll(" |\n");
    }
}

/// Text inside a table cell: a `|` would end the column, and a newline would
/// end the row, so both are neutralised. Everything else is the author's words
/// exactly as the drawer shows them.
fn writeCellText(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |char| {
        switch (char) {
            '|' => try writer.writeAll("\\|"),
            '\n', '\r' => try writer.writeByte(' '),
            else => try writer.writeByte(char),
        }
    }
}

fn writeField(writer: *std.Io.Writer, field: *const FieldDescriptor, defaults: ?[]const u8) std.Io.Writer.Error!void {
    try writer.print("`{s}` {s}", .{ field.name, typeName(field) });
    if (defaults) |bytes| {
        if (bytes.len >= field.offset + field.size) {
            try writer.writeAll(" ");
            try writeDefault(writer, field, bytes.ptr);
        }
    }
    const has_min = std.math.isFinite(field.min);
    const has_max = std.math.isFinite(field.max);
    if (has_min or has_max) {
        try writer.writeAll(" (");
        if (has_min) try writer.print("{d}", .{field.min}) else try writer.writeAll("…");
        try writer.writeAll("…");
        if (has_max) try writer.print("{d}", .{field.max});
        try writer.writeAll(")");
    }
    // The tooltip IS the documentation: the same words the drawer shows on
    // hover and the JSON Schema gives the agent.
    if (field.tooltip.len != 0) {
        try writer.writeAll(" — ");
        try writeCellText(writer, field.tooltip);
    }
}

/// The word the table uses for a field's type.
pub fn typeName(field: *const FieldDescriptor) []const u8 {
    return switch (field.field_type) {
        .float => "number",
        .int => "int",
        .bool => "bool",
        .vec2 => "vec2",
        .vec3 => "vec3",
        .vec4 => "vec4",
        .color => "color",
        .string => "string",
        .enum_field => "enum",
        .entity => "entity",
    };
}

fn writeDefault(writer: *std.Io.Writer, field: *const FieldDescriptor, defaults: [*]const u8) std.Io.Writer.Error!void {
    switch (field.field_type) {
        .float => {
            // An `f32` field is printed AS an f32: widening 0.1 to f64 first
            // spells it 0.10000000149011612, and a table nobody can read is
            // not documentation.
            const value = field_access.readFloat(defaults, field);
            if (field.size == 4) try writeNumber(writer, @as(f32, @floatCast(value))) else try writeNumber(writer, value);
        },
        .int => try writer.print("{d}", .{field_access.readInt(defaults, field)}),
        .bool => try writer.writeAll(if (field_access.readBool(defaults, field)) "true" else "false"),
        .vec2, .vec3, .vec4, .color => {
            const lanes = field_access.readLanes(defaults, field);
            try writer.writeAll("[");
            for (lanes[0..field.field_type.lanes()], 0..) |lane, index| {
                if (index != 0) try writer.writeAll(",");
                try writeNumber(writer, lane);
            }
            try writer.writeAll("]");
        },
        .string => {
            const text = field_access.readString(defaults, field);
            if (text.len == 0) try writer.writeAll("\"\"") else try writer.print("\"{s}\"", .{text});
        },
        .enum_field => try writer.print("`{s}`", .{field_access.readEnumName(defaults, field) orelse "?"}),
        .entity => try writer.writeAll("none"),
    }
}

fn writeNumber(writer: *std.Io.Writer, value: anytype) std.Io.Writer.Error!void {
    const number: f64 = @floatCast(value);
    if (!std.math.isFinite(number)) return writer.writeAll("0");
    if (@floor(number) == number and @abs(number) < 1e15) {
        return writer.print("{d}", .{@as(i64, @intFromFloat(number))});
    }
    // Print at the stored precision, the same rule the scene writer follows.
    return writer.print("{d}", .{value});
}

/// The generated block inside `text`, or null when the markers are missing.
/// The slice starts after the opening marker's newline and ends before the
/// closing marker.
pub fn generatedBlock(text: []const u8) ?[]const u8 {
    const begin = std.mem.indexOf(u8, text, begin_marker) orelse return null;
    const after = begin + begin_marker.len;
    const body_start = (std.mem.indexOfScalarPos(u8, text, after, '\n') orelse return null) + 1;
    const end = std.mem.indexOfPos(u8, text, body_start, end_marker) orelse return null;
    return text[body_start..end];
}

/// Replace the generated block of `text` with `table`. Caller frees.
pub fn replaceBlock(allocator: std.mem.Allocator, text: []const u8, table: []const u8) !?[]u8 {
    const body = generatedBlock(text) orelse return null;
    const start = @intFromPtr(body.ptr) - @intFromPtr(text.ptr);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll(text[0..start]);
    try out.writer.writeAll(table);
    try out.writer.writeAll(text[start + body.len ..]);
    return try out.toOwnedSlice();
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("docs_tests.zig");
}
