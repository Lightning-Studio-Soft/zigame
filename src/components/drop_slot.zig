//! **DropSlot** — where a dragged thing may be put, and what that does (docs/UI.md ->
//! "Drag and drop").
//!
//! ```json
//! "List": { "items": "worn" },
//! "DropSlot": { "accepts": "{drag.slot} = {item.place}; {drag.level} <= {Level.value}",
//!   "keeps": "place" }
//! ```
//!
//! On a `List` each row is a slot, and with `"does": "move"` the room under them is one
//! too; on any other widget it is the whole of that. Between two lists the tables change
//! by themselves; the event `drop` then says what was done.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const reactions = @import("reactions.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;

/// What a drop does to the tables of the two rows.
pub const Does = enum {
    /// What was dragged and what is there change places: a bag, what is worn.
    swap,
    /// The row leaves its list and takes the place of the one it is put on, which moves on:
    /// an order.
    move,
    /// The slot takes the values and the row keeps its own: a spell on an action bar.
    copy,
    /// Nothing: a script or a row does it.
    none,
};

pub const DropSlot = struct {
    /// What must be so for it to be put here, as `ShowWhen` says it; empty takes all.
    accepts: [ui_common.max_text_len + 1]u8 = @splat(0),
    accepts_len: u8 = 0,
    does: Does = .swap,
    /// The values that belong to the place and stay when the thing goes: `place, key`.
    keeps: ui_common.SourceText = @splat(0),
    keeps_len: u8 = 0,
    /// The value that says how many it is: two of the same thing become one row.
    adds: ui_common.SourceText = @splat(0),
    adds_len: u8 = 0,
    /// How many at most, a number or `{drag.stack}`; empty is no limit.
    most: ui_common.SourceText = @splat(0),
    most_len: u8 = 0,
    /// What happens on `drop`, and on `refuse`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    pub fn getAccepts(self: *const DropSlot) []const u8 {
        return self.accepts[0..self.accepts_len];
    }

    pub fn setAccepts(self: *DropSlot, line: []const u8) void {
        ui_common.setString(&self.accepts, &self.accepts_len, line);
    }

    pub fn getKeeps(self: *const DropSlot) []const u8 {
        return self.keeps[0..self.keeps_len];
    }

    pub fn setKeeps(self: *DropSlot, names: []const u8) void {
        ui_common.setString(&self.keeps, &self.keeps_len, names);
    }

    pub fn getAdds(self: *const DropSlot) []const u8 {
        return self.adds[0..self.adds_len];
    }

    pub fn setAdds(self: *DropSlot, name: []const u8) void {
        ui_common.setString(&self.adds, &self.adds_len, name);
    }

    pub fn getMost(self: *const DropSlot) []const u8 {
        return self.most[0..self.most_len];
    }

    pub fn setMost(self: *DropSlot, line: []const u8) void {
        ui_common.setString(&self.most, &self.most_len, line);
    }

    /// Whether the value called `name` stays at the place.
    pub fn stays(self: *const DropSlot, name: []const u8) bool {
        return isAmong(self.getKeeps(), name);
    }
};

/// Whether `name` is one of `names`, which commas or spaces part.
pub fn isAmong(names: []const u8, name: []const u8) bool {
    var each = std.mem.tokenizeAny(u8, names, ", ");
    while (each.next()) |one| if (std.mem.eql(u8, one, name)) return true;
    return false;
}

pub const fields = [_]FieldDescriptor{
    .{ .name = "accepts", .display_name = "Accepts", .field_type = .string, .len_field = "accepts_len", .tooltip = "What must be so for a thing to be put here, as ShowWhen says it: {drag.slot} = {item.place}; {drag.level} <= {Level.value}. {drag.…} is the thing, {item.…} the row it is put on. Empty takes everything." },
    .{ .name = "does", .display_name = "Does", .field_type = .enum_field, .tooltip = "What a drop does to the two tables: swap (the two change places, when each fits where the other was), move (the row leaves its list and takes the place of the one it is put on, which moves on), copy (the slot takes its values, the row keeps them) or none (a script does it)." },
    .{ .name = "keeps", .display_name = "Keeps", .field_type = .string, .len_field = "keeps_len", .tooltip = "The values that belong to the place and stay when the thing goes, such as place, key." },
    .{ .name = "adds", .display_name = "Adds", .field_type = .string, .len_field = "adds_len", .tooltip = "The value that says how many it is (count): two rows that are the same but for it become one, and Shift takes half." },
    .{ .name = "most", .display_name = "Most", .field_type = .string, .len_field = "most_len", .tooltip = "How many are one row at most: a number or {drag.stack}; the rest stays where it was. Empty is no limit." },
};

pub const rows = [_]component_meta.RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(DropSlot, .{
    .name = "DropSlot",
    .category = "UI",
    .description = "Where a Draggable may be put: each row of a List, or the widget it is beside. accepts is the rule for what goes where. Between lists the rows swap, move, copy or add up by themselves, without a script; the event drop follows, or refuse when the rule says no, with {drag.name} for the thing.",
    .also = "inventory equip equipment hotbar drag and drop",
}, &fields, &rows);

test {
    _ = @import("draggable_tests.zig");
}
