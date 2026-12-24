//! **Variables** — the game's own numbers: score, lives, keys, coins.
//!
//! One component, on one entity (the templates call it `Game`), holding a small
//! table of named values with a description each. It is the thing a `Label`
//! binds to (`"Coins: {coins} / {total}"`), the thing a reaction adds to, the
//! thing `zigame.vars.get/set/add` reads and writes, and the thing the
//! `set_variable` / `get_variables` ops and the `t.var(name)` test call answer
//! from — one place, so a number is never kept in two.
//!
//! Exactly one `Variables` per scene: a second one is a `zigame check` error,
//! because "which one is the score in?" has no good answer. The lookup below
//! always takes the lowest entity id, so even a broken scene behaves the same
//! way twice.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const letters = @import("../util/letters.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Longest variable name (`coins`, `lives_left`).
pub const max_name_len: usize = 23;
/// Longest text a variable can hold.
pub const max_text_len: usize = 47;
/// Longest description.
pub const max_description_len: usize = 63;
/// How many variables one scene may hold.
pub const capacity: usize = 16;

/// What a variable holds. The kind decides which of `number`, `text` and `flag`
/// is the value; the other two keep whatever they had, so switching a variable
/// from a number to a word and back does not lose either.
pub const Kind = enum(u8) {
    number = 0,
    text = 1,
    flag = 2,
};

/// One named value.
pub const Variable = struct {
    name: [max_name_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    kind: Kind = .number,
    number: f64 = 0,
    text: [max_text_len + 1]u8 = @splat(0),
    text_len: u8 = 0,
    flag: bool = false,
    description: [max_description_len + 1]u8 = @splat(0),
    description_len: u8 = 0,

    /// The variable's name.
    pub fn getName(self: *const Variable) []const u8 {
        return self.name[0..self.name_len];
    }

    /// Set the name (cut at `max_name_len`).
    pub fn setName(self: *Variable, value: []const u8) void {
        writeInto(&self.name, &self.name_len, value);
    }

    /// The text value.
    pub fn getText(self: *const Variable) []const u8 {
        return self.text[0..self.text_len];
    }

    /// Set the text value (cut at `max_text_len`).
    pub fn setText(self: *Variable, value: []const u8) void {
        writeInto(&self.text, &self.text_len, value);
    }

    /// What the person wrote about what this number is for.
    pub fn getDescription(self: *const Variable) []const u8 {
        return self.description[0..self.description_len];
    }

    /// Write the variable the way a `Label` binding shows it: a whole number
    /// without a decimal point, anything else at its shortest round-trip, a
    /// word as itself, a flag as `true`/`false`.
    pub fn format(self: *const Variable, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.kind) {
            .number => try formatNumber(writer, self.number),
            .text => try writer.writeAll(self.getText()),
            .flag => try writer.writeAll(if (self.flag) "true" else "false"),
        }
    }
};

fn writeInto(buffer: []u8, length: *u8, value: []const u8) void {
    const kept = letters.whole(value, buffer.len - 1);
    @memcpy(buffer[0..kept.len], kept);
    @memset(buffer[kept.len..], 0);
    length.* = @intCast(kept.len);
}

/// A score of 10 reads `10`, never `1e1` and never `10.0`; 0.5 reads `0.5`.
pub fn formatNumber(writer: *std.Io.Writer, value: f64) std.Io.Writer.Error!void {
    if (!std.math.isFinite(value)) return writer.writeAll("0");
    if (@floor(value) == value and @abs(value) < 1e15) {
        return writer.print("{d}", .{@as(i64, @intFromFloat(value))});
    }
    return writer.print("{d}", .{value});
}

pub const Variables = struct {
    vars: [capacity]Variable = @splat(.{}),
    var_count: u8 = 0,

    /// The variable by that name, or null.
    pub fn find(self: *Variables, name: []const u8) ?*Variable {
        const used = @min(self.var_count, capacity);
        for (self.vars[0..used]) |*row| {
            if (std.mem.eql(u8, row.getName(), name)) return row;
        }
        return null;
    }

    /// The variable by that name, read-only.
    pub fn get(self: *const Variables, name: []const u8) ?*const Variable {
        const used = @min(self.var_count, capacity);
        for (self.vars[0..used]) |*row| {
            if (std.mem.eql(u8, row.getName(), name)) return row;
        }
        return null;
    }

    /// Every variable in use.
    pub fn all(self: *const Variables) []const Variable {
        return self.vars[0..@min(self.var_count, capacity)];
    }

    /// Add a variable with this name, or return the one already there. Null
    /// when the table is full.
    pub fn declare(self: *Variables, name: []const u8) ?*Variable {
        if (self.find(name)) |row| return row;
        if (self.var_count >= capacity) return null;
        const row = &self.vars[self.var_count];
        row.* = .{};
        row.setName(name);
        self.var_count += 1;
        return row;
    }
};

pub const fields = [_]FieldDescriptor{};

const variable_fields = [_]FieldDescriptor{
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "What the variable is called; a Label binds to it as {name}." },
    .{ .name = "kind", .display_name = "Kind", .field_type = .enum_field, .tooltip = "Which value this variable holds: a number, a word, or a yes/no flag." },
    .{ .name = "number", .display_name = "Number", .field_type = .float, .speed = 1.0, .tooltip = "The value when the kind is number." },
    .{ .name = "text", .display_name = "Text", .field_type = .string, .len_field = "text_len", .tooltip = "The value when the kind is text." },
    .{ .name = "flag", .display_name = "Flag", .field_type = .bool, .tooltip = "The value when the kind is flag." },
    .{ .name = "description", .display_name = "Description", .field_type = .string, .len_field = "description_len", .tooltip = "What this number is for, shown in the drawer and read by the agent." },
};

pub const rows = [_]RowsDescriptor{
    .{
        .name = "vars",
        .display_name = "Variables",
        .row_name = "Variable",
        .count_field = "var_count",
        .fields = &variable_fields,
        .tooltip = "The game's named numbers, words and flags.",
    },
};

pub const meta = component_meta.describeWithRows(Variables, .{
    .name = "Variables",
    .category = "Game",
    .description = "The game's own numbers: score, lives, keys. One per scene; a Label shows one with {name}.",
    .also = "score coins counter",
}, &fields, &rows);

// ─── Finding the table ──────────────────────────────────────────────────────

/// The entity carrying the scene's `Variables`, or null. Always the lowest id,
/// so a scene that (wrongly) has two behaves the same way on every run.
pub fn owner(world: *const World) ?Entity {
    var found: ?Entity = null;
    for (world.entitiesWith(Variables)) |entity| {
        if (found == null or entity < found.?) found = entity;
    }
    return found;
}

/// How many `Variables` components the world holds (`zigame check` refuses two).
pub fn count(world: *const World) usize {
    return world.entitiesWith(Variables).len;
}

/// The scene's variable table, or null when the scene has none.
pub fn table(world: *World) ?*Variables {
    const entity = owner(world) orelse return null;
    return world.getComponentMut(entity, Variables);
}

/// The scene's variable table, read-only.
pub fn tableConst(world: *const World) ?*const Variables {
    const entity = owner(world) orelse return null;
    return world.getComponent(entity, Variables);
}

/// Whether the scene declares a variable called `name`.
pub fn isDeclared(world: *const World, name: []const u8) bool {
    const vars = tableConst(world) orelse return false;
    return vars.get(name) != null;
}

/// What a write did, for the caller to turn into a `variable` event.
pub const Change = struct {
    /// The entity holding the table (the event's source).
    entity: Entity,
    /// The value after the write, as a number (0 for text).
    number: f64,
    /// Whether the variable holds something else than before.
    different: bool,
};

/// Read a variable as a number (text reads as 0, a flag as 0 or 1).
pub fn getNumber(world: *const World, name: []const u8) ?f64 {
    const vars = tableConst(world) orelse return null;
    const row = vars.get(name) orelse return null;
    return switch (row.kind) {
        .number => row.number,
        .text => 0,
        .flag => if (row.flag) 1 else 0,
    };
}

/// Set a variable to a number. The variable must already be declared — a
/// reaction or a script naming one that is not is a typo, and `zigame check`
/// says so rather than the engine inventing it.
pub fn setNumber(world: *World, name: []const u8, value: f64) ?Change {
    const entity = owner(world) orelse return null;
    const vars = world.getComponentMut(entity, Variables) orelse return null;
    const row = vars.find(name) orelse return null;
    const different = row.kind != .number or row.number != value;
    row.kind = .number;
    row.number = value;
    return .{ .entity = entity, .number = value, .different = different };
}

/// Add to a number variable (the whole point of `add_to_variable`).
pub fn addNumber(world: *World, name: []const u8, delta: f64) ?Change {
    const current = getNumber(world, name) orelse return null;
    return setNumber(world, name, current + delta);
}

/// Set a variable to a word.
pub fn setText(world: *World, name: []const u8, value: []const u8) ?Change {
    const entity = owner(world) orelse return null;
    const vars = world.getComponentMut(entity, Variables) orelse return null;
    const row = vars.find(name) orelse return null;
    const different = row.kind != .text or !std.mem.eql(u8, row.getText(), letters.whole(value, max_text_len));
    row.kind = .text;
    row.setText(value);
    return .{ .entity = entity, .number = 0, .different = different };
}

/// Set a variable to a flag.
pub fn setFlag(world: *World, name: []const u8, value: bool) ?Change {
    const entity = owner(world) orelse return null;
    const vars = world.getComponentMut(entity, Variables) orelse return null;
    const row = vars.find(name) orelse return null;
    const different = row.kind != .flag or row.flag != value;
    row.kind = .flag;
    row.flag = value;
    return .{ .entity = entity, .number = if (value) 1 else 0, .different = different };
}

// ─── `{name}` substitution ──────────────────────────────────────────────────

/// What one `{...}` in a template turned into.
pub const Substitution = enum { substituted, unknown, malformed };

/// Substitute `{name}` in `template` from the scene's variables, writing into
/// `out` and answering the part of it that was written.
///
/// The rules, each of them deliberate:
///
/// - a name the scene does not declare is left **exactly as written**
///   (`{coinz}` stays `{coinz}`), because a HUD that silently shows nothing is
///   how a typo survives a playtest — `zigame check` names it as well;
/// - `{{` is a literal `{`, so a label can still show a brace;
/// - an unclosed `{` is left alone;
/// - text past `out`'s capacity is cut between two letters, never wrapped.
pub fn resolve(world: *const World, template: []const u8, out: []u8) []const u8 {
    const vars = tableConst(world);
    var writer: std.Io.Writer = .fixed(out);
    var index: usize = 0;
    while (index < template.len) {
        const char = template[index];
        if (char != '{') {
            writer.writeByte(char) catch break;
            index += 1;
            continue;
        }
        if (index + 1 < template.len and template[index + 1] == '{') {
            writer.writeByte('{') catch break;
            index += 2;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, template, index + 1, '}') orelse {
            writer.writeByte(char) catch break;
            index += 1;
            continue;
        };
        const name = template[index + 1 .. close];
        const row = if (vars) |found| found.get(name) else null;
        if (row) |variable| {
            variable.format(&writer) catch break;
        } else {
            writer.writeAll(template[index .. close + 1]) catch break;
        }
        index = close + 1;
    }
    return letters.whole(writer.buffered(), out.len);
}

/// **The host's own names in a line** (`{action:jump}`): `template` with every
/// `{name}` that `lookup` answers replaced, in `out`. `{{` and every other name
/// stay as they are, for `resolve`. An answer is whole or not there at all.
pub fn substitute(
    template: []const u8,
    ctx: *anyopaque,
    lookup: *const fn (ctx: *anyopaque, name: []const u8, buffer: []u8) ?[]const u8,
    out: []u8,
) []const u8 {
    var writer: std.Io.Writer = .fixed(out);
    var from: usize = 0;
    var index: usize = 0;
    while (index < template.len) {
        if (template[index] != '{') {
            index += 1;
            continue;
        }
        if (index + 1 < template.len and template[index + 1] == '{') {
            index += 2;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, template, index + 1, '}') orelse break;
        var buffer: [256]u8 = undefined;
        if (lookup(ctx, template[index + 1 .. close], &buffer)) |answer| {
            writer.writeAll(template[from..index]) catch return letters.whole(writer.buffered(), out.len);
            if (answer.len > out.len - writer.buffered().len) return writer.buffered();
            writer.writeAll(answer) catch return writer.buffered();
            from = close + 1;
        }
        index = close + 1;
    }
    writer.writeAll(template[from..]) catch {};
    return letters.whole(writer.buffered(), out.len);
}

/// True when the text holds at least one `{name}` binding (`{{` does not count).
pub fn hasBinding(template: []const u8) bool {
    var index: usize = 0;
    while (index < template.len) : (index += 1) {
        if (template[index] != '{') continue;
        if (index + 1 < template.len and template[index + 1] == '{') {
            index += 1;
            continue;
        }
        if (std.mem.indexOfScalarPos(u8, template, index + 1, '}') != null) return true;
    }
    return false;
}

/// Call `found` with every `{name}` in the template, in order. `zigame check`
/// uses it to name a binding no variable answers.
pub fn forEachBinding(template: []const u8, context: anytype, comptime found: fn (@TypeOf(context), []const u8) void) void {
    var index: usize = 0;
    while (index < template.len) {
        if (template[index] != '{') {
            index += 1;
            continue;
        }
        if (index + 1 < template.len and template[index + 1] == '{') {
            index += 2;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, template, index + 1, '}') orelse {
            index += 1;
            continue;
        };
        found(context, template[index + 1 .. close]);
        index = close + 1;
    }
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("variables_tests.zig");
}
