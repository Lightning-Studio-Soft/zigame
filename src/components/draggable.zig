//! **Draggable** — a thing a person takes with the pointer or a pad and puts somewhere
//! else (docs/UI.md -> "Drag and drop").
//!
//! ```json
//! "List": { "items": "bag", "layout": "grid" },
//! "Draggable": { "when": "{item.bound} = false" },
//! "DropSlot": { "does": "swap", "adds": "count", "most": "20" }
//! ```
//!
//! On a `List` it is each of its rows, on any other widget that widget. While it is in the
//! hand its values are `{drag.name}` everywhere, which is what a `DropSlot` goes by.
const component_meta = @import("../ecs/component_meta.zig");
const reactions = @import("reactions.zig");
const show_when = @import("show_when.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;

/// What becomes of a thing that is let go where nothing takes it.
pub const Away = enum {
    /// It is where it was.
    stay,
    /// Its row is emptied: a spell dragged off an action bar.
    clear,
};

pub const Draggable = struct {
    /// What must be so for it to be taken, as `ShowWhen` says it; empty is always.
    when: [show_when.max_when_len + 1]u8 = @splat(0),
    when_len: u8 = 0,
    /// What it is called in the events; empty is its row's `id`, else its name.
    value: ui_common.SourceText = @splat(0),
    value_len: u8 = 0,
    away: Away = .stay,
    /// What happens on `drag` (it was taken) and on `discard` (it was let go where
    /// nothing takes it).
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    pub fn getWhen(self: *const Draggable) []const u8 {
        return self.when[0..self.when_len];
    }

    pub fn setWhen(self: *Draggable, line: []const u8) void {
        ui_common.setString(&self.when, &self.when_len, line);
    }

    pub fn getValue(self: *const Draggable) []const u8 {
        return self.value[0..self.value_len];
    }

    pub fn setValue(self: *Draggable, line: []const u8) void {
        ui_common.setString(&self.value, &self.value_len, line);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "when", .display_name = "When", .field_type = .string, .len_field = "when_len", .tooltip = "What must be so for it to be taken, as ShowWhen says it: {item.bound} = false. Empty is always; a row with nothing in it is never taken." },
    .{ .name = "value", .display_name = "Value", .field_type = .string, .len_field = "value_len", .tooltip = "What it is called in the events, such as {item.name}, 31 letters at most there. Empty is its row's id, else its name." },
    .{ .name = "away", .display_name = "Away", .field_type = .enum_field, .tooltip = "What becomes of it when it is let go where nothing takes it: stay (it is where it was) or clear (its row is emptied, as a spell dragged off an action bar)." },
};

pub const rows = [_]component_meta.RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Draggable, .{
    .name = "Draggable",
    .category = "UI",
    .description = "Beside a List: each of its rows can be dragged; beside any other widget: that. A mouse, a finger or a pad (west takes it, the focus carries it, accept puts it down) brings it to a DropSlot, on the same screen or another. {drag.name} is a value of what is in the hand. Events: drag, and discard when nothing takes it.",
    .also = "drag and drop inventory equip move",
}, &fields, &rows);

test {
    _ = @import("draggable_tests.zig");
}
