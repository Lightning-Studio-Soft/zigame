//! **Contexts: what a button does depends on what the player is doing**
//! (docs/PROJECT_FORMAT.md -> "Contexts"). A project names them in
//! `input.contexts` and its actions say which they belong to; an action with
//! none is always on. A context that is on takes its actions' inputs from the
//! ones below it, so Space is the horn while driving and the jump on foot.
//!
//! Which are ON is the game's own state, kept in its world
//! (`components/input_context.zig`), so a save, a rollback and a peer of a
//! match all have it. This file is the rows, and the rule that makes a set of
//! them the set that counts (`Contexts.settle`).
const std = @import("std");
const action_map = @import("action_map.zig");

/// The most contexts a project names.
pub const max_contexts: usize = 16;
/// How far apart priorities may be.
pub const max_priority: i16 = 100;

/// Contexts, a bit each by their place in the list.
pub const Set = u16;

pub const Context = struct {
    name: action_map.Text(action_map.max_name_len) = .{},
    /// The higher one that is on has an input both want.
    priority: i16 = 0,
    /// On when play starts.
    on: bool = false,
    /// While it is on, every context of a lower priority is off.
    alone: bool = false,
    /// On by itself while a screen has the input, and off while none does.
    menus: bool = false,
};

/// Every context a project names.
pub const Contexts = struct {
    rows: [max_contexts]Context = @splat(.{}),
    count: u8 = 0,
    /// `input.contexts` held a row that cannot be one (said by `zigame check`);
    /// the others are kept.
    invalid: bool = false,

    pub fn slice(self: *const Contexts) []const Context {
        return self.rows[0..self.count];
    }

    /// Where `name` is in the list (case-insensitive), or null.
    pub fn find(self: *const Contexts, name: []const u8) ?usize {
        for (self.slice(), 0..) |*row, index| {
            if (std.ascii.eqlIgnoreCase(row.name.slice(), name)) return index;
        }
        return null;
    }

    /// The contexts a comma-separated list names; `unknown` is told of a name
    /// the project has none of.
    pub fn named(self: *const Contexts, list: []const u8, unknown: ?*bool) Set {
        var set: Set = 0;
        var names = std.mem.tokenizeAny(u8, list, ", ");
        while (names.next()) |name| {
            if (self.find(name)) |index| set |= bit(index) else if (unknown) |flag| flag.* = true;
        }
        return set;
    }

    /// Those that are on when play starts.
    pub fn starting(self: *const Contexts) Set {
        var set: Set = 0;
        for (self.slice(), 0..) |*row, index| {
            if (row.on) set |= bit(index);
        }
        return set;
    }

    /// Those a screen with the input turns on.
    pub fn menuSet(self: *const Contexts) Set {
        var set: Set = 0;
        for (self.slice(), 0..) |*row, index| {
            if (row.menus) set |= bit(index);
        }
        return set;
    }

    /// Whether an action of the contexts `of` is a menu's, on while a screen
    /// has the input.
    pub fn isForMenus(self: *const Contexts, of: Set) bool {
        return of != 0 and of & self.menuSet() != 0;
    }

    /// **The set that counts**, from the one the game asked for: the menus'
    /// follow the screens, and a context that wants to be alone turns off
    /// every one below it.
    pub fn settle(self: *const Contexts, asked: Set, menu_up: bool) Set {
        const menus = self.menuSet();
        var set = asked & ~menus;
        if (menu_up) set |= menus;
        var floor: i32 = std.math.minInt(i32);
        for (self.slice(), 0..) |*row, index| {
            if (row.alone and set & bit(index) != 0) floor = @max(floor, row.priority);
        }
        for (self.slice(), 0..) |*row, index| {
            if (row.priority < floor) set &= ~bit(index);
        }
        return set;
    }

    /// The priority of an action of the contexts `of` while `on` are on: its
    /// highest one's, and 0 for an action that is always on.
    pub fn priorityOf(self: *const Contexts, of: Set, on: Set) i32 {
        if (of == 0) return 0;
        var highest: i32 = std.math.minInt(i32);
        for (self.slice(), 0..) |*row, index| {
            if (of & on & bit(index) != 0) highest = @max(highest, row.priority);
        }
        return highest;
    }

    /// The row called `name`, added when there is none; null when the name
    /// cannot be one or the list is full.
    pub fn ensure(self: *Contexts, name: []const u8) ?*Context {
        if (self.find(name)) |index| return &self.rows[index];
        if (!nameIsValid(name) or self.count == max_contexts) return null;
        const row = &self.rows[self.count];
        row.* = .{};
        row.name.set(name);
        self.count += 1;
        return row;
    }

    /// Take the `index`th out; `without` is what it does to a set.
    pub fn remove(self: *Contexts, index: usize) void {
        if (index >= self.count) return;
        std.mem.copyForwards(Context, self.rows[index .. self.count - 1], self.rows[index + 1 .. self.count]);
        self.count -= 1;
    }
};

/// `set` once the context at `index` is gone and the ones after it moved up.
pub fn without(set: Set, index: usize) Set {
    const below = bit(index) - 1;
    return (set & below) | ((set >> 1) & ~below);
}

pub fn bit(index: usize) Set {
    return @as(Set, 1) << @intCast(index);
}

/// A context's name is one word: letters, digits, `_`, `-` and `.`, so a list
/// of them needs no quotes.
pub fn nameIsValid(name: []const u8) bool {
    if (name.len == 0 or name.len > action_map.max_name_len) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "_-.", byte) == null) return false;
    }
    return true;
}

/// **`input.contexts` into `contexts`**: a name, or `{"name": "driving",
/// "priority": 1, "on": false, "alone": true, "menus": false}` each. False when
/// a row cannot be one; the others are kept.
pub fn read(contexts: *Contexts, list: []const std.json.Value) bool {
    contexts.* = .{};
    var valid = true;
    for (list) |item| {
        const name = switch (item) {
            .string => |text| text,
            .object => |object| if (object.get("name")) |found| switch (found) {
                .string => |text| text,
                else => "",
            } else "",
            else => "",
        };
        if (contexts.find(name) != null) {
            valid = false;
            continue;
        }
        const row = contexts.ensure(name) orelse {
            valid = false;
            continue;
        };
        const object = switch (item) {
            .object => |object| object,
            else => continue,
        };
        if (object.get("priority")) |found| switch (found) {
            .integer => |number| if (number >= -max_priority and number <= max_priority) {
                row.priority = @intCast(number);
            } else {
                valid = false;
            },
            else => valid = false,
        };
        inline for (.{ "on", "alone", "menus" }) |field| {
            if (object.get(field)) |found| switch (found) {
                .bool => |flag| @field(row, field) = flag,
                else => valid = false,
            };
        }
    }
    return valid;
}

test {
    _ = @import("action_context_tests.zig");
}
