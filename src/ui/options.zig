//! **What a drop-down has to choose from** (docs/UI.md -> "Values"): the options written
//! in its file, or the rows of a table. One way to ask for both, by their place.
const std = @import("std");
const components = @import("../components/mod.zig");
const data = @import("data.zig");
const strings_mod = @import("strings.zig");
const values = @import("values.zig");
const words = @import("words.zig");

const Dropdown = components.Dropdown;

pub const Options = struct {
    dropdown: *const Dropdown,
    /// The table its rows come from; null when they are written in the file, and when
    /// the table is not there yet.
    set: ?*const data.Set = null,

    pub fn of(dropdown: *const Dropdown, tables: ?*const data.Store) Options {
        if (dropdown.items_len == 0) return .{ .dropdown = dropdown };
        const store = tables orelse return .{ .dropdown = dropdown };
        return .{ .dropdown = dropdown, .set = store.find(dropdown.getItems()) };
    }

    pub fn count(self: Options) usize {
        if (self.dropdown.items_len == 0) return self.dropdown.getOptions().len;
        return if (self.set) |found| found.rows.items.len else 0;
    }

    /// What the option at `index` stands for; its words may be written into `buffer`.
    pub fn valueAt(self: Options, index: usize, scope: *const words.Scope, buffer: []u8) []const u8 {
        if (index >= self.count()) return "";
        if (self.set) |found| {
            var inner = inRow(scope, found, index);
            return words.into(buffer, self.dropdown.getItemValue(), &inner);
        }
        return self.dropdown.getOptions()[index].getValue();
    }

    /// The words the option at `index` shows, in `buffer` or borrowed.
    pub fn labelAt(self: Options, index: usize, scope: *const words.Scope, buffer: []u8) []const u8 {
        if (index >= self.count()) return "";
        if (self.set) |found| {
            var inner = inRow(scope, found, index);
            return words.into(buffer, strings_mod.spoken(scope.strings, self.dropdown.getItemLabel()), &inner);
        }
        return words.into(buffer, strings_mod.spoken(scope.strings, self.dropdown.getOptions()[index].getLabel()), scope);
    }

    /// The place of the option that stands for `value`.
    pub fn find(self: Options, value: data.Value, scope: *const words.Scope) ?usize {
        if (value == .none) return null;
        var buffer: [words.value_room]u8 = undefined;
        for (0..self.count()) |index| {
            if (values.says(value, self.valueAt(index, scope, &buffer))) return index;
        }
        return null;
    }

    fn inRow(scope: *const words.Scope, set: *const data.Set, index: usize) words.Scope {
        return .{ .row = &set.rows.items[index], .index = index, .outside = scope.outside, .strings = scope.strings };
    }
};

test {
    _ = @import("options_tests.zig");
}
