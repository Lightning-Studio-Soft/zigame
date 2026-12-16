//! `Label` as the registry sees it. The inspector, scene JSON, the JSON
//! Schema and the Lua `self:get`/`self:set` bindings are all generic over these
//! descriptors, so what is asserted here is the metadata and the anchor maths —
//! there is no per-component serialization code to test.
const std = @import("std");
const components = @import("mod.zig");
const field_access = @import("../ecs/field_access.zig");
const serialization = @import("../scene/serialization.zig");

const Label = components.Label;
const Anchor = components.Anchor;

test "Label defaults are the ones docs/HUD.md documents" {
    const label = Label{};
    try std.testing.expectEqualStrings("", label.getText());
    try std.testing.expectEqual(@as(f32, 28), label.size);
    try std.testing.expectEqual(@as(f32, 1), label.color[0]);
    try std.testing.expectEqual(@as(f32, 1), label.color[3]);
    try std.testing.expectEqual(Anchor.top_left, label.anchor);
    try std.testing.expectEqual(@as(f32, 0), label.offset[0]);
    try std.testing.expectEqual(@as(f32, 0), label.offset[1]);
    try std.testing.expect(label.visible);
    // The default is the empty name, which reads as `sans`.
    try std.testing.expectEqualStrings("", label.getFont());
    try std.testing.expectEqualStrings(components.builtin_sans, label.fontName());
}

test "Label text round-trips and truncates at the buffer" {
    var label = Label{};
    label.setText("Score: 3");
    try std.testing.expectEqualStrings("Score: 3", label.getText());

    // Zig master dropped `**`; the long text is a splat.
    const long: [400]u8 = @splat('x');
    label.setText(&long);
    try std.testing.expectEqual(@as(usize, 255), label.getText().len);
    try std.testing.expectEqual(@as(u8, 0), label.text[255]);
}

test "the anchor fractions place both the screen point and the text box" {
    // 0 / 0.5 / 1 on each axis, in enum order.
    const expected_x = [_]f32{ 0, 0.5, 1, 0, 0.5, 1, 0, 0.5, 1 };
    const expected_y = [_]f32{ 0, 0, 0, 0.5, 0.5, 0.5, 1, 1, 1 };
    // Zig master: `@typeInfo(E).@"enum"` carries `field_names`/`field_values`,
    // not a `fields` array (the shape `component_meta.describe` reads too).
    inline for (@typeInfo(Anchor).@"enum".field_values, 0..) |value, index| {
        const anchor: Anchor = @fromBackingInt(value);
        try std.testing.expectEqual(expected_x[index], anchor.fractionX());
        try std.testing.expectEqual(expected_y[index], anchor.fractionY());
    }
}

test "the descriptors cover every field, with a tooltip each" {
    // `describe` already fails to compile on a name or type mismatch; what it
    // cannot catch is a field nobody exposed, which would be invisible to the
    // inspector, scene files and the schema alike.
    try std.testing.expectEqual(
        // `text_len` and `font_len` are the two strings' length fields, and
        // `display`/`display_len`/`resolved` are the runtime substitution of a
        // `{name}` binding — state, not scene data (variables.zig).
        @typeInfo(Label).@"struct".field_names.len - 5,
        components.label_mod.fields.len,
    );
    for (components.label_mod.fields) |field| {
        try std.testing.expect(field.tooltip.len > 0);
        try std.testing.expect(field.display_name.len > 0);
    }
}

test "the enums are named for scene JSON, lowercase and in tag order" {
    const meta = components.label_meta;
    try expectEnumNames(meta.field("anchor").?, &.{
        "top_left",    "top",    "top_right",
        "left",        "center", "right",
        "bottom_left", "bottom", "bottom_right",
    });
}

test "the font is a NAME, so a project font can be one" {
    const meta = components.label_meta;
    const descriptor = meta.field("font").?;
    try std.testing.expectEqual(@import("../ecs/component_meta.zig").FieldType.string, descriptor.field_type);

    var label = Label{};
    // Empty reads as the engine's sans face.
    try std.testing.expectEqualStrings(components.builtin_sans, label.fontName());
    label.setFont("mono");
    try std.testing.expectEqualStrings("mono", label.fontName());
    // Any other name is a project font; the HUD resolves it, the component just
    // carries it.
    label.setFont("Pixel");
    try std.testing.expectEqualStrings("Pixel", label.getFont());

    // Longer than the buffer is cut, not overflowed, and stays NUL-terminated.
    const long: [components.label_mod.max_font_len + 20]u8 = @splat('x');
    label.setFont(&long);
    try std.testing.expectEqual(components.label_mod.max_font_len, label.getFont().len);
    try std.testing.expectEqual(@as(u8, 0), label.font[components.label_mod.max_font_len]);
}

fn expectEnumNames(
    descriptor: *const @import("../ecs/component_meta.zig").FieldDescriptor,
    expected: []const []const u8,
) !void {
    try std.testing.expectEqual(expected.len, descriptor.enum_names.len);
    for (expected, descriptor.enum_names) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "a field write through its descriptor lands on the struct" {
    // The path the inspector, `set_component` and Lua all take.
    var label = Label{};
    const bytes: [*]u8 = @ptrCast(&label);
    const size = components.label_meta.field("size").?;
    field_access.writeFloat(bytes, size, 42);
    try std.testing.expectEqual(@as(f32, 42), label.size);

    const text = components.label_meta.field("text").?;
    try field_access.writeString(bytes, text, "HP 100");
    try std.testing.expectEqualStrings("HP 100", label.getText());
    try std.testing.expectEqualStrings("HP 100", field_access.readString(bytes, text));
}

test "a Label round-trips through scene JSON unchanged" {
    var label = Label{
        .size = 36,
        .color = .{ 1, 0.75, 0.25, 1 },
        .anchor = .bottom_right,
        .offset = .{ -24, -16, 0, 0 },
        .visible = false,
    };
    label.setFont("mono");
    label.setText("Score: 3");

    const allocator = std.testing.allocator;
    const meta = &components.label_meta;
    const json = try serialization.componentToJson(allocator, meta, @ptrCast(std.mem.asBytes(&label)));
    defer allocator.free(json);

    var loaded = Label{};
    var diag: serialization.Diag = .{};
    try serialization.applyComponentJsonText(allocator, meta, @ptrCast(std.mem.asBytes(&loaded)), json, &diag);
    try std.testing.expectEqualStrings("Score: 3", loaded.getText());
    try std.testing.expectEqual(label.size, loaded.size);
    try std.testing.expectEqual(label.anchor, loaded.anchor);
    try std.testing.expectEqual(label.font, loaded.font);
    try std.testing.expectEqual(label.visible, loaded.visible);
    try std.testing.expectEqual(label.offset[0], loaded.offset[0]);
    try std.testing.expectEqual(label.offset[1], loaded.offset[1]);
    try std.testing.expectEqual(label.color[1], loaded.color[1]);

    // The same bytes produce the same JSON: nothing is lost in either direction.
    const again = try serialization.componentToJson(allocator, meta, @ptrCast(std.mem.asBytes(&loaded)));
    defer allocator.free(again);
    try std.testing.expectEqualStrings(json, again);
}

test "weight, outline and shadow are described, ranged fields that mean what Text's mean" {
    const meta = components.label_meta;
    // The weight is the same two-word vocabulary a `Text` widget has.
    try expectEnumNames(meta.field("weight").?, &.{ "regular", "bold" });
    // Outline and shadow are pixels at 1080p with the Text widget's range, so a
    // HUD line and a screen line are styled with the same numbers.
    for ([_][]const u8{ "outline", "shadow" }) |name| {
        const descriptor = meta.field(name).?;
        try std.testing.expectEqual(@import("../ecs/component_meta.zig").FieldType.float, descriptor.field_type);
        try std.testing.expectEqual(@as(f64, 0), descriptor.min);
        try std.testing.expectEqual(@as(f64, 16), descriptor.max);
        try std.testing.expect(descriptor.tooltip.len > 0);
    }
    // Each has its own colour — a Label is not themed, so its colours are RGBA.
    try std.testing.expectEqual(@import("../ecs/component_meta.zig").FieldType.color, meta.field("outline_color").?.field_type);
    try std.testing.expectEqual(@import("../ecs/component_meta.zig").FieldType.color, meta.field("shadow_color").?.field_type);

    // Off by default: an existing HUD looks exactly as it did.
    const label = Label{};
    try std.testing.expectEqual(components.label_mod.Weight.regular, label.weight);
    try std.testing.expectEqual(@as(f32, 0), label.outline);
    try std.testing.expectEqual(@as(f32, 0), label.shadow);
    try std.testing.expectEqual(@as(f32, 1), label.outline_color[3]);

    // A thickness out of range is refused by name, not clamped silently.
    const allocator = std.testing.allocator;
    var loaded = Label{};
    var diag: serialization.Diag = .{};
    try std.testing.expectError(error.InvalidValue, serialization.applyComponentJsonText(
        allocator,
        &components.label_meta,
        @ptrCast(std.mem.asBytes(&loaded)),
        "{\"outline\":40}",
        &diag,
    ));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "Label.outline") != null);

    // …and a styled label round-trips through scene JSON.
    var styled = Label{ .weight = .bold, .outline = 3, .outline_color = .{ 1, 0, 0, 1 }, .shadow = 4, .shadow_color = .{ 0, 0, 0, 0.5 } };
    styled.setText("HP");
    const json = try serialization.componentToJson(allocator, &components.label_meta, @ptrCast(std.mem.asBytes(&styled)));
    defer allocator.free(json);
    var back = Label{};
    try serialization.applyComponentJsonText(allocator, &components.label_meta, @ptrCast(std.mem.asBytes(&back)), json, &diag);
    try std.testing.expectEqual(styled.weight, back.weight);
    try std.testing.expectEqual(styled.outline, back.outline);
    try std.testing.expectEqual(styled.shadow, back.shadow);
    try std.testing.expectEqual(styled.outline_color[0], back.outline_color[0]);
    try std.testing.expectEqual(styled.shadow_color[3], back.shadow_color[3]);
}
