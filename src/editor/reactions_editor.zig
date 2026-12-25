//! **The reactions row editor's model** — what two dropdowns and a value mean.
//!
//! A `ComponentMeta.rows` table called `reactions` is four rows of five columns
//! (`on`, `event`, `do`, `target`, `value`); the drawer draws each row as a
//! small block of labelled controls and commits the WHOLE table back through
//! `ops.setComponent`, because `applyRows` replaces a table rather than
//! appending to it.
//!
//! Everything a person can get wrong about a row is decided here and nowhere
//! else:
//!
//! - **what a target IS** depends on the action (`targetKind`): a variable
//!   name, an entity, `Component.field`, a clip, a scene file, a save slot or
//!   an event name — so the drawer can offer a picker instead of a text field
//!   for four of the eight kinds, and a person never types `Component.field`
//!   by hand;
//! - **whether the row carries a value at all** (`valueKind`): `destroy` and
//!   `load_scene` do not, and a Value field under them is a field that can only
//!   be filled in wrongly;
//! - **what the checkpoint says** (`rowCaption`), in the same shape as every
//!   other direct edit: *Set Gate Trigger reaction 1 to load scene
//!   scenes/win.json*;
//! - **what is wrong with the row** — and that answer comes from
//!   `project/validate.zig`, which is what `zigame check` asks too. One source:
//!   an inline diagnostic under a row and a `check` error cannot disagree.
//!
//! There is no dvui in this file. The drawing is `inspect_drawer.drawReactions`,
//! which owns the property grid's label column, its text slots and its
//! `set_component` door; this is the half that can be tested without a GPU.
const std = @import("std");
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");
const serialization = @import("../scene/serialization.zig");
const validate = @import("../project/validate.zig");
const event_bus = @import("../components/event_bus.zig");

pub const reactions = components.reactions;
pub const Row = components.Reaction;
pub const Action = reactions.Action;
pub const Kind = event_bus.Kind;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// The block's own heading in the property grid.
pub const block_title = "Reactions";

/// Tags the row editor puts on its controls, so a headless scenario can aim a
/// real mouse at them. Only the FIRST row is tagged (a tag has to be unique in
/// a frame), which is the row every test drives.
pub const on_tag = "reaction-on";
pub const do_tag = "reaction-do";
pub const target_tag = "reaction-target";
pub const value_tag = "reaction-value";
pub const event_tag = "reaction-event";
pub const component_tag = "reaction-component";
pub const field_tag = "reaction-field";
pub const add_tag = "reaction-add";
pub const remove_tag = "reaction-remove";
pub const up_tag = "reaction-up";
pub const down_tag = "reaction-down";
pub const problem_tag = "reaction-problem";

// A dropdown's own CHOICES are tagged by `inspect_drawer.item_tags` — dvui
// draws them in a floating menu that carries no tag of its own, and only one
// dropdown in the editor can be open at a time, so one set of tags serves every
// picker here (docs/TESTING.md → "In the editor").

/// Which column of a row an edit touched. The checkpoint key is derived from
/// it, so dragging one column does not replace another column's pending edit.
pub const Column = enum { on, event, do, target, component, field, value, rows };

// ─── What a row's columns mean ─────────────────────────────────────────────
//
// The answers live in `components/reaction_columns.zig` since the project's
// generated agent guide prints the same table (Phase 16, "The project teaches
// the agent"): one source, so the drawer and the agent cannot disagree. Every
// name is re-exported here unchanged.

const columns = @import("../components/reaction_columns.zig");

pub const TargetKind = columns.TargetKind;
pub const targetKind = columns.targetKind;
pub const targetLabel = columns.targetLabel;
pub const ValueKind = columns.ValueKind;
pub const valueKind = columns.valueKind;
pub const valueLabel = columns.valueLabel;
pub const valuePlaceholder = columns.valuePlaceholder;
pub const actionLabel = columns.actionLabel;
pub const action_labels = columns.action_labels;
pub const kind_labels = columns.kind_labels;
pub const wantsEventName = columns.wantsEventName;
pub const targetPlaceholder = columns.targetPlaceholder;

// ─── Reading and writing one row ───────────────────────────────────────────

/// A copy of row `index` of `table`, or the default row when the index is past
/// the count. The copy is on the caller's stack on purpose: an edit commits
/// through `ops.setComponent`, which can move the component's bytes.
pub fn readRow(ptr: [*]const u8, table: *const RowsDescriptor, index: usize) Row {
    var row: Row = .{};
    if (index >= field_access.rowCount(ptr, table)) return row;
    if (table.stride != @sizeOf(Row)) return row;
    @memcpy(std.mem.asBytes(&row), field_access.rowPtr(ptr, table, index)[0..@sizeOf(Row)]);
    return row;
}

/// Write a row back into a **staged copy** of the component's bytes.
pub fn writeRow(bytes: [*]u8, table: *const RowsDescriptor, index: usize, row: *const Row) void {
    if (table.stride != @sizeOf(Row)) return;
    if (index >= table.capacity) return;
    @memcpy(field_access.rowPtrMut(bytes, table, index)[0..@sizeOf(Row)], std.mem.asBytes(row));
}

/// Set one of the three text columns, truncating at the column's capacity
/// rather than refusing — a person typing into a field is not making an error.
pub fn setText(buffer: []u8, length: *u8, text: []const u8) void {
    const room = buffer.len - 1;
    const taken = @min(text.len, room);
    @memcpy(buffer[0..taken], text[0..taken]);
    @memset(buffer[taken..], 0);
    length.* = @intCast(taken);
}

/// Append a row of defaults, or false when the table is full.
pub fn addRow(bytes: [*]u8, table: *const RowsDescriptor) bool {
    const count = field_access.rowCount(bytes, table);
    if (count >= table.capacity) return false;
    field_access.clearRow(bytes, table, count);
    field_access.setRowCount(bytes, table, count + 1);
    return true;
}

/// Take row `index` out, sliding the rest up. The freed tail is blanked so the
/// component's bytes — and so the scene file and the state digest — are the
/// same whichever row was removed.
pub fn removeRow(bytes: [*]u8, table: *const RowsDescriptor, index: usize) bool {
    const count = field_access.rowCount(bytes, table);
    if (index >= count or table.stride != @sizeOf(Row)) return false;
    var at = index;
    while (at + 1 < count) : (at += 1) {
        const next = readRow(bytes, table, at + 1);
        writeRow(bytes, table, at, &next);
    }
    field_access.setRowCount(bytes, table, count - 1);
    for (count - 1..table.capacity) |slot| field_access.clearRow(bytes, table, slot);
    return true;
}

/// Swap row `index` with the one above (`.up`) or below (`.down`).
pub const Direction = enum { up, down };

pub fn moveRow(bytes: [*]u8, table: *const RowsDescriptor, index: usize, direction: Direction) bool {
    const count = field_access.rowCount(bytes, table);
    if (index >= count) return false;
    const other = switch (direction) {
        .up => if (index == 0) return false else index - 1,
        .down => if (index + 1 >= count) return false else index + 1,
    };
    const here = readRow(bytes, table, index);
    const there = readRow(bytes, table, other);
    writeRow(bytes, table, index, &there);
    writeRow(bytes, table, other, &here);
    return true;
}

/// Compose a `Component.field` target out of the three things a person picked:
/// an entity (empty for "this one"), a component and a field.
///
/// ```zig
/// var buffer: [reactions.max_target_len + 1]u8 = undefined;
/// const target = reactions_editor.composeFieldTarget(&buffer, "Counter", "Label", "text");
/// // "Counter/Label.text"
/// ```
pub fn composeFieldTarget(buffer: []u8, entity: []const u8, component: []const u8, field: []const u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    if (entity.len > 0) {
        writer.writeAll(entity) catch return buffer[0..0];
        writer.writeByte('/') catch return buffer[0..0];
    }
    writer.writeAll(component) catch return buffer[0..0];
    if (field.len > 0) {
        writer.writeByte('.') catch return buffer[0..0];
        writer.writeAll(field) catch return buffer[0..0];
    }
    return writer.buffered();
}

/// The three parts of a `Name/Component.field` (or `Component.field`, or
/// `Component`) target, so the pickers can start where the row already is.
pub const TargetParts = struct {
    entity: []const u8 = "",
    component: []const u8 = "",
    field: []const u8 = "",
};

pub fn splitTarget(target: []const u8) TargetParts {
    var parts: TargetParts = .{};
    var rest = target;
    if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        parts.entity = rest[0..slash];
        rest = rest[slash + 1 ..];
    }
    if (std.mem.lastIndexOfScalar(u8, rest, '.')) |dot| {
        parts.component = rest[0..dot];
        parts.field = rest[dot + 1 ..];
        return parts;
    }
    parts.component = rest;
    return parts;
}

// ─── The whole table as JSON ───────────────────────────────────────────────

/// Bytes the reactions table needs as JSON: four rows of five columns, the
/// longest of which is 47 characters, plus the keys and the punctuation.
pub const json_bytes: usize = 1024;

/// `{"reactions": [ … ]}` for a staged copy of the component — exactly what
/// `applyRows` parses, written by the engine's own serializer so the drawer can
/// never invent a spelling the scene file does not already use.
pub fn tableJson(buffer: []u8, table: *const RowsDescriptor, bytes: [*]const u8) ?[]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var stringify: serialization.Stringify = .{ .writer = &writer };
    stringify.beginObject() catch return null;
    stringify.objectField(table.name) catch return null;
    serialization.writeRows(&stringify, table, bytes) catch return null;
    stringify.endObject() catch return null;
    return writer.buffered();
}

// ─── What the checkpoint says ──────────────────────────────────────────────

/// The caption for an edit to one column of one row, in the shape every other
/// direct edit uses: *Set Gate Trigger reaction 1 to load scene
/// scenes/win.json*.
///
/// ```zig
/// var buffer: [96]u8 = undefined;
/// const caption = reactions_editor.rowCaption(&buffer, "Gate", "Trigger", 0, &row, .do);
/// ```
pub fn rowCaption(
    buffer: []u8,
    entity: []const u8,
    component: []const u8,
    index: usize,
    row: *const Row,
    column: Column,
) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writeCaption(&writer, entity, component, index, row, column) catch {};
    return writer.buffered();
}

fn writeCaption(
    writer: *std.Io.Writer,
    entity: []const u8,
    component: []const u8,
    index: usize,
    row: *const Row,
    column: Column,
) std.Io.Writer.Error!void {
    try writer.print("Set {s} {s} reaction {d} to ", .{ entity, component, index + 1 });
    switch (column) {
        .on, .event => {
            try writer.print("fire on {s}", .{@tagName(row.on)});
            if (wantsEventName(row.on) and row.getEvent().len > 0) {
                try writer.print(" \"{s}\"", .{row.getEvent()});
            }
        },
        else => try writeAction(writer, row),
    }
}

/// The predicate a row performs, in a person's words. Shared by the caption and
/// by the row's own summary line.
pub fn writeAction(writer: *std.Io.Writer, row: *const Row) std.Io.Writer.Error!void {
    const target = row.getTarget();
    const value = row.getValue();
    switch (row.do) {
        .destroy => {
            if (target.len == 0) try writer.writeAll("destroy itself") else try writer.print("destroy {s}", .{target});
        },
        .set_field => try writer.print("set {s} to {s}", .{ target, value }),
        .add_to_variable => try writer.print("add {s} to {s}", .{ if (value.len == 0) "1" else value, target }),
        .set_variable => try writer.print("set {s} to {s}", .{ target, value }),
        .play_sound => try writer.print("play sound {s}", .{target}),
        .show_text => {
            if (target.len == 0) {
                try writer.print("show \"{s}\"", .{value});
            } else {
                try writer.print("show \"{s}\" on {s}", .{ value, target });
            }
        },
        .load_scene => {
            // The mode in words; a replace says nothing extra.
            const mode = @import("../components/reactions.zig").parseSceneMode(value) orelse .replace;
            switch (mode) {
                .replace => try writer.print("load scene {s}", .{target}),
                .additive => try writer.print("load {s} under this scene", .{target}),
                .unload => try writer.print("unload {s}", .{target}),
                .swap => try writer.print("swap this scene for {s}", .{target}),
            }
        },
        .emit_event => try writer.print("emit {s}", .{target}),
        .enable => try writer.print("enable {s}", .{target}),
        .disable => try writer.print("disable {s}", .{target}),
        .save_game => try writer.print("save the game to {s}", .{if (target.len == 0) "quick" else target}),
        .load_game => try writer.print("load the game from {s}", .{if (target.len == 0) "quick" else target}),
        .show_screen => try writer.print("show the {s} screen", .{target}),
        .hide_screen => {
            if (target.len == 0) try writer.writeAll("hide this screen") else try writer.print("hide the {s} screen", .{target});
        },
        .toggle_screen => try writer.print("toggle the {s} screen", .{target}),
        .quit_game => try writer.writeAll("quit the game"),
        .rumble => {
            if (value.len == 0) try writer.writeAll("rumble the controller") else try writer.print("rumble the controller at {s}", .{value});
        },
        .start_level => {
            if (target.len == 0) try writer.writeAll("continue the game") else try writer.print("start level {s}", .{target});
        },
        .complete_level => try writer.writeAll("complete the level"),
        .leave_level => try writer.writeAll("leave the level for the menu"),
        .host_game => {
            if (target.len == 0) try writer.writeAll("host a multiplayer game") else try writer.print("host a game on port {s}", .{target});
        },
        .join_game => {
            if (target.len == 0) try writer.writeAll("join a multiplayer game") else try writer.print("join game at {s}", .{target});
        },
        .leave_game => try writer.writeAll("leave the multiplayer game"),
        .enter_context => try writer.print("turn the {s} controls on", .{target}),
        .leave_context => try writer.print("turn the {s} controls off", .{target}),
        .pad_light => if (value.len == 0) try writer.writeAll("give the controller its own light back") else try writer.print("light the controller {s}", .{value}),
        .cue => {
            try writer.print("play cue {s}", .{target});
            if (std.mem.eql(u8, value, "other")) try writer.writeAll(" on the other one");
        },
        .type_text => try writer.print("type \"{s}\"", .{value}),
        .type_key => try writer.print("press {s} in the field", .{value}),
        .ask => try writer.print("ask \"{s}\"", .{value}),
        .play_effect => if (target.len == 0) try writer.writeAll("play its own effect") else try writer.print("play the {s} effect", .{target}),
        .play_timeline, .stop_timeline, .skip_timeline => {
            const verb = @tagName(row.do)[0..4];
            if (target.len == 0) try writer.print("{s} its time line", .{verb}) else try writer.print("{s} the time line {s}", .{ verb, target });
        },
        .start_talk, .stop_talk => {
            const verb = if (row.do == .start_talk) "start" else "stop";
            if (target.len == 0) try writer.print("{s} its conversation", .{verb}) else try writer.print("{s} the conversation {s}", .{ verb, target });
        },
        .start_quest => try writer.print("start the quest {s}", .{target}),
    }
}

/// The caption for adding, removing or reordering a row — the three verbs that
/// are about the TABLE rather than about one column.
pub fn tableCaption(
    buffer: []u8,
    entity: []const u8,
    component: []const u8,
    index: usize,
    what: enum { added, removed, moved_up, moved_down },
) []const u8 {
    return switch (what) {
        .added => std.fmt.bufPrint(buffer, "Added a reaction to {s} {s}", .{ entity, component }),
        .removed => std.fmt.bufPrint(buffer, "Removed {s} {s} reaction {d}", .{ entity, component, index + 1 }),
        .moved_up => std.fmt.bufPrint(buffer, "Moved {s} {s} reaction {d} up", .{ entity, component, index + 1 }),
        .moved_down => std.fmt.bufPrint(buffer, "Moved {s} {s} reaction {d} down", .{ entity, component, index + 1 }),
    } catch buffer[0..0];
}

/// What makes two commits the SAME edit: one column of one row of one
/// component of one entity. A dropdown reopened and re-picked replaces the
/// pending checkpoint instead of counting beside it, exactly as a dragged
/// slider does (`inspect_drawer.fieldEditKey`).
pub fn editKey(entity: u32, component: []const u8, index: usize, column: Column) u64 {
    var hash = std.hash.Wyhash.init(0xC0FFEE);
    hash.update(std.mem.asBytes(&entity));
    hash.update(component);
    const row: u64 = index;
    hash.update(std.mem.asBytes(&row));
    hash.update(@tagName(column));
    // Never zero: `noteEditKeyed` reads 0 as "this edit has no identity".
    return hash.final() | 1;
}

// ─── What is wrong with a row ──────────────────────────────────────────────

pub const RowProblem = validate.RowProblem;
pub const RowContext = validate.RowContext;

/// The first thing wrong with a row, as one sentence, or an empty slice when
/// the row is fine. **The rules are `zigame check`'s own**
/// (`validate.diagnoseReactionRow`), so the inline diagnostic under a row in
/// the drawer and the error `check` prints are the same judgement.
///
/// ```zig
/// var buffer: [reactions_editor.problem_bytes]u8 = undefined;
/// const message = reactions_editor.problemText(&buffer, ctx, &row);
/// if (message.len > 0) drawDiagnostic(message);
/// ```
pub const problem_bytes: usize = validate.max_problem_bytes;

pub fn problemText(buffer: []u8, ctx: RowContext, row: *const Row) []const u8 {
    var found: [validate.max_row_problems]RowProblem = undefined;
    const count = validate.diagnoseReactionRow(ctx, row, &found);
    if (count == 0) return buffer[0..0];
    var writer: std.Io.Writer = .fixed(buffer);
    // Capitalised: it is a sentence under the row, not a clause after a
    // component name the way `check` prints it.
    writer.writeAll("This reaction ") catch return buffer[0..0];
    found[0].write(&writer) catch return buffer[0..0];
    return writer.buffered();
}

/// Whether the first problem is an error (as against a warning about a name
/// that may only exist once the game is running).
pub fn problemIsError(ctx: RowContext, row: *const Row) bool {
    var found: [validate.max_row_problems]RowProblem = undefined;
    const count = validate.diagnoseReactionRow(ctx, row, &found);
    return count > 0 and found[0].severity == .err;
}

// ─── The pickers ───────────────────────────────────────────────────────────

/// How many entries one picker holds. The entity list is capped much lower than
/// the property grid's entity reference field (4096): a reaction row names a
/// landmark, and a dropdown of four thousand is not a picker.
pub const max_choices: usize = 96;

/// A frame's worth of dropdown entries. The strings are **borrowed** — from the
/// registry (which outlives the process) or from the world's own name storage
/// (which outlives the frame) — so a picker allocates nothing and is a small
/// field of the drawer rather than a list.
pub const Picker = struct {
    names: [max_choices][]const u8 = @splat(""),
    len: usize = 0,

    pub fn reset(self: *Picker) void {
        self.len = 0;
    }

    pub fn add(self: *Picker, name: []const u8) void {
        if (self.len == max_choices) return;
        self.names[self.len] = name;
        self.len += 1;
    }

    pub fn slice(self: *const Picker) []const []const u8 {
        return self.names[0..self.len];
    }

    /// Where `name` is in the list, or null. `""` matches the first entry when
    /// that entry is the "(this entity)" placeholder, which is what an empty
    /// target means.
    pub fn indexOf(self: *const Picker, name: []const u8) ?usize {
        for (self.names[0..self.len], 0..) |candidate, index| {
            if (std.mem.eql(u8, candidate, name)) return index;
        }
        return null;
    }
};

/// The label the entity picker's first entry carries: an empty target means
/// "whatever this event was about", which is the useful default.
pub const this_entity = "(this entity)";

/// The label a component or field picker shows when nothing is chosen yet.
pub const nothing_picked = "(pick one)";

test {
    _ = @import("reactions_editor_tests.zig");
}
