//! Simple string tag for entity filtering/grouping.
//!
//! Its colour in the editor's scene tree is NOT a field here: it belongs to
//! the tag's word, project-wide (`project.json` → `editor.tag_colors`,
//! `project/tag_colors.zig`), so every entity with the word shares it and no
//! scene file carries an editor preference.
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

pub const Tag = struct {
    value: [32]u8 = @splat(0),
    len: u8 = 0,

    pub fn init(tag: []const u8) Tag {
        var t = Tag{};
        t.set(tag);
        return t;
    }

    pub fn set(self: *Tag, tag: []const u8) void {
        const copy_len = @min(tag.len, 31);
        @memcpy(self.value[0..copy_len], tag[0..copy_len]);
        self.value[copy_len] = 0;
        self.len = @intCast(copy_len);
    }

    pub fn slice(self: *const Tag) []const u8 {
        return self.value[0..self.len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "value", .display_name = "Tag", .field_type = .string, .len_field = "len", .tooltip = "Free-form label, up to 31 bytes." },
};

pub const meta = component_meta.describe(Tag, .{
    .name = "Tag",
    .category = "General",
    .description = "String tag for grouping and filtering entities. The scene tree draws it as a chip in the tag's colour, which belongs to the word project-wide (project.json editor.tag_colors, set_tag_color); a click on the chip selects every entity with the tag.",
    .also = "label group name",
}, &fields);
