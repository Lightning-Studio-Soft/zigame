//! **The slot picker** — a `SaveSlots` widget turned into buttons, and the
//! buttons' presses turned into loads and deletes (docs/UI.md → "Saved games:
//! the slot picker").
//!
//! Pure: the Session hands in the saves (`list_saves`, newest first) and a
//! revision number, and this file makes ordinary `Panel`/`Button`/`Text`
//! entities under each `SaveSlots` of a SHOWN screen's world. Everything else
//! is what already exists: the layout places them (a `SaveSlots` stacks its
//! rows top down), the focus walk reaches them by position, the pointer hovers
//! them, the painter draws them and the lint measures them. None of it is in
//! the screen's file — a screen open in the editor has no rows, and the layout
//! draws a placeholder where they will go.
//!
//! Three rules that are not obvious:
//!
//!  - **Row ids go up in list order.** The layout walks siblings by entity id,
//!    and a destroyed id is recycled last-in first-out, so rebuilding a list
//!    would draw it upside down. `build` takes every id it needs first, sorts
//!    them, and hands them out in order.
//!  - **The load is the widget's; what follows is a reaction row.** A pick asks
//!    the host for the load (the same `SaveRequest` a `load_game` row makes) and
//!    then runs the `SaveSlots`' own `click` rows, so hiding the title and
//!    showing the HUD is authored exactly like the Play button's.
//!  - **A delete is asked twice, and the second press must come later.** The
//!    first press turns the row into a question; a press on the confirm at
//!    least `confirm_frames` later deletes. A double-click lands inside that
//!    window and does nothing, which is the point.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const save_slots_mod = @import("../components/save_slots.zig");
const ui_common = @import("../components/ui_common.zig");
const reactions = @import("../components/reactions.zig");
const event_bus = @import("../components/event_bus.zig");
const strings_mod = @import("strings.zig");

pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const null_entity = sparse_set.null_entity;
pub const SaveSlots = save_slots_mod.SaveSlots;
pub const no_row = save_slots_mod.no_row;
pub const max_slot_len = save_slots_mod.max_slot_len;

/// UI frames a delete's question must be up before a press may answer it: a
/// sixth of a second at 60 Hz. A double-click is faster than that; a person
/// who has read "Delete slot?" and pressed again is not.
pub const confirm_frames: u16 = 10;

/// The most saves a refresh looks at: a list shows at most this many, and
/// `latest` wants the first readable one among them.
pub const max_listed: usize = save_slots_mod.max_rows_limit;

/// How many `SaveSlots` one screen may hold before the rest are ignored.
const max_widgets: usize = 16;

/// One save, as the picker shows it. The Session fills these in from
/// `list_saves`; the strings are borrowed for the length of one `refresh`.
pub const Slot = struct {
    slot: []const u8,
    /// The scene it was made in (`scenes/main.json`).
    scene: []const u8 = "",
    /// Simulated seconds of play.
    playtime: f64 = 0,
    /// The file's modified time, seconds since the epoch; 0 when unknown.
    /// Never in the save itself — its bytes are deterministic.
    written_at: i64 = 0,
    /// The file is there but cannot be read.
    damaged: bool = false,
};

/// What `refresh` builds from.
pub const Source = struct {
    /// Newest first, the order `list_saves` answers in.
    slots: []const Slot,
    /// The Session's save-list revision: a widget built from another one is
    /// stale.
    revision: u32,
    /// For a `row_text` that is `@key`.
    strings: ?*const strings_mod.Table = null,
};

// ─── The words on a row ────────────────────────────────────────────────────

/// Fill `{slot}`, `{scene}`, `{playtime}` and `{when}` in `template` from one
/// save. Any other `{name}` is left as written, so a game variable still
/// resolves through the button's own binding pass afterwards; a brace that is
/// not closed before the next one opens is a plain brace.
pub fn format(template: []const u8, slot: Slot, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var index: usize = 0;
    while (index < template.len) {
        const byte = template[index];
        if (byte == '{') {
            const rest = template[index + 1 ..];
            const close = std.mem.indexOfAny(u8, rest, "{}");
            if (close) |offset| {
                if (rest[offset] == '}') {
                    const name = rest[0..offset];
                    if (writePlaceholder(&writer, name, slot)) {
                        index += offset + 2;
                        continue;
                    }
                }
            }
        }
        writer.writeByte(byte) catch break;
        index += 1;
    }
    return writer.buffered();
}

fn writePlaceholder(writer: *std.Io.Writer, name: []const u8, slot: Slot) bool {
    if (std.mem.eql(u8, name, "slot")) {
        writer.writeAll(slot.slot) catch {};
    } else if (std.mem.eql(u8, name, "scene")) {
        writer.writeAll(sceneName(slot.scene)) catch {};
    } else if (std.mem.eql(u8, name, "playtime")) {
        writePlaytime(writer, slot.playtime) catch {};
    } else if (std.mem.eql(u8, name, "when")) {
        writeWhen(writer, slot.written_at) catch {};
    } else return false;
    return true;
}

/// `scenes/main.json` → `main`: what a person calls the level.
pub fn sceneName(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return base;
    return base[0..dot];
}

/// `m:ss` under an hour, `h:mm:ss` from there. Floored: a save never claims a
/// second that was not played.
fn writePlaytime(writer: *std.Io.Writer, seconds: f64) !void {
    // lossyCast: a damaged save's 1e20 is a big number, not a panic that keeps
    // the game off its own title screen.
    const whole: u64 = if (std.math.isFinite(seconds) and seconds > 0) std.math.lossyCast(u64, @floor(seconds)) else 0;
    const hours = whole / 3600;
    const minutes = (whole / 60) % 60;
    const secs = whole % 60;
    if (hours > 0) {
        try writer.print("{d}:{d:0>2}:{d:0>2}", .{ hours, minutes, secs });
    } else {
        try writer.print("{d}:{d:0>2}", .{ minutes, secs });
    }
}

/// `YYYY-MM-DD HH:MM`, UTC, from the file's modified time; nothing at all when
/// the time is unknown. UTC because the engine carries no time-zone table; a
/// game that wants "3 minutes ago" computes it in a script.
fn writeWhen(writer: *std.Io.Writer, seconds: i64) !void {
    if (seconds <= 0) return;
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = @intCast(seconds) };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    try writer.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
    });
}

/// A template, or the line its `@key` names in the strings table.
fn lineOf(text: []const u8, strings: ?*const strings_mod.Table) []const u8 {
    const key = strings_mod.keyOf(text) orelse return text;
    const table = strings orelse return text;
    return table.lookup(key) orelse text;
}

// ─── Making the rows ───────────────────────────────────────────────────────

/// Whether any `SaveSlots` in `world` was built from another revision (or not
/// at all). Cheap: one walk over one component store.
pub fn needsRefresh(world: *const World, revision: u32) bool {
    for (world.entitiesWith(SaveSlots)) |entity| {
        const widget = world.getComponent(entity, SaveSlots) orelse continue;
        if (!widget.expanded or widget.revision != revision) return true;
    }
    return false;
}

/// **Rebuild every stale `SaveSlots` in `world`** from `source`. `focus` is
/// the screen's focus; the answer is where it should be afterwards — the same
/// row and button when that row is still there, the row above when it went,
/// `null_entity` when nothing is left, and `focus` itself when it was not on a
/// row this call rebuilt.
pub fn refresh(world: *World, source: Source, focus: Entity) !Entity {
    var widgets: [max_widgets]Entity = undefined;
    const count = gather(world, &widgets);
    var result = focus;
    for (widgets[0..count]) |entity| {
        const widget = world.getComponent(entity, SaveSlots) orelse continue;
        if (widget.expanded and widget.revision == source.revision) continue;
        const kept = widget.rowOf(focus);
        clear(world, entity);
        try build(world, entity, source);
        if (kept) |place| result = focusAfter(world, entity, place.index, place.delete);
    }
    return result;
}

/// Every `SaveSlots` entity, ascending, so two screens with two widgets are
/// rebuilt in the same order every time.
fn gather(world: *const World, out: []Entity) usize {
    var count: usize = 0;
    for (world.entitiesWith(SaveSlots)) |entity| {
        if (count >= out.len) break;
        out[count] = entity;
        count += 1;
    }
    std.mem.sort(Entity, out[0..count], {}, ascending);
    return count;
}

fn ascending(_: void, left: Entity, right: Entity) bool {
    return left < right;
}

/// Destroy everything under a widget and forget its rows. A `SaveSlots` owns
/// its children: anything authored under one is replaced by its rows.
fn clear(world: *World, entity: Entity) void {
    destroyDescendants(world, entity);
    const widget = world.getComponentMut(entity, SaveSlots) orelse return;
    widget.shown = @splat(.{});
    widget.shown_count = 0;
    widget.empty_entity = null_entity;
    widget.armed = no_row;
    widget.armed_frames = 0;
    widget.collapsed = false;
    widget.expanded = false;
}

fn destroyDescendants(world: *World, entity: Entity) void {
    var children: [world_mod.Children.max_children]Entity = undefined;
    const list = world.getChildren(entity) orelse return;
    const count = list.len;
    @memcpy(children[0..count], list);
    for (children[0..count]) |child| {
        destroyDescendants(world, child);
        world.destroyEntity(child);
    }
}

/// The saves one widget shows: the newest `max_rows` of a list, or the newest
/// readable one for `latest`.
fn choose(widget: *const SaveSlots, slots: []const Slot, out: *[max_listed]Slot) usize {
    switch (widget.mode) {
        .latest => {
            for (slots) |slot| {
                if (slot.damaged) continue;
                out[0] = slot;
                return 1;
            }
            return 0;
        },
        .list => {
            const limit = @min(@as(usize, @max(widget.max_rows, 1)), max_listed, slots.len);
            @memcpy(out[0..limit], slots[0..limit]);
            return limit;
        },
    }
}

fn build(world: *World, entity: Entity, source: Source) !void {
    // A copy: adding components below may grow the stores, and the words are
    // read throughout.
    const widget = world.getComponent(entity, SaveSlots).?.*;
    var chosen: [max_listed]Slot = undefined;
    const count = choose(&widget, source.slots, &chosen);
    const owner_name = world.getName(entity) orelse "SaveSlots";

    if (count == 0) {
        const empty_line = widget.getEmptyText();
        var empty_entity: Entity = null_entity;
        if (widget.mode == .list and empty_line.len != 0) {
            empty_entity = try world.createEntity();
            var name_buffer: [world_mod.Name.max_len + 1]u8 = undefined;
            try world.setName(empty_entity, joinName(&name_buffer, owner_name, ".empty"));
            try world.setParent(empty_entity, entity);
            var text = components.Text{
                .text_align = .center,
                .wrap = false,
                .size = .{ 100, 100, 0, 0 },
            };
            text.setText(empty_line);
            ui_common.setString(&text.color, &text.color_len, "muted");
            try world.setComponent(empty_entity, components.Text, text);
        }
        const updated = world.getComponentMut(entity, SaveSlots).?;
        updated.empty_entity = empty_entity;
        updated.collapsed = empty_entity == null_entity;
        updated.expanded = true;
        updated.revision = source.revision;
        return;
    }

    const has_delete = widget.mode == .list and widget.getDeleteText().len != 0;
    const per_row: usize = if (widget.mode == .latest) 1 else if (has_delete) 3 else 2;
    var ids: [max_listed * 3]Entity = undefined;
    const needed = count * per_row;
    for (ids[0..needed]) |*id| id.* = try world.createEntity();
    std.mem.sort(Entity, ids[0..needed], {}, ascending);

    var shown: [max_listed]save_slots_mod.Shown = @splat(.{});
    const row_line = lineOf(widget.getRowText(), source.strings);
    for (chosen[0..count], 0..) |slot, index| {
        var row = &shown[index];
        const slot_len = @min(slot.slot.len, max_slot_len);
        @memcpy(row.slot[0..slot_len], slot.slot[0..slot_len]);
        row.slot_len = @intCast(slot_len);
        row.damaged = slot.damaged;
        const taken = ids[index * per_row ..][0..per_row];
        var name_buffer: [world_mod.Name.max_len + 1]u8 = undefined;

        if (widget.mode == .latest) {
            row.load = taken[0];
            try world.setName(row.load, joinName(&name_buffer, slot.slot, ".continue"));
            try world.setParent(row.load, entity);
            try world.setComponent(row.load, components.Button, rowButton(row_line, slot, .{ 100, 100 }, .center));
            continue;
        }

        row.container = taken[0];
        try world.setName(row.container, joinName(&name_buffer, slot.slot, ".row"));
        try world.setParent(row.container, entity);
        var panel = components.Panel{ .padding = 0, .border = 0, .radius = 0, .layout = .absolute };
        panel.setColor("none");
        ui_common.setString(&panel.border_color, &panel.border_color_len, "none");
        try world.setComponent(row.container, components.Panel, panel);

        row.load = taken[1];
        try world.setName(row.load, joinName(&name_buffer, slot.slot, ""));
        try world.setParent(row.load, row.container);
        try world.setComponent(row.load, components.Button, rowButton(row_line, slot, .{ if (has_delete) load_share else 100, 100 }, .center));

        if (has_delete) {
            row.delete = taken[2];
            try world.setName(row.delete, joinName(&name_buffer, slot.slot, ".delete"));
            try world.setParent(row.delete, row.container);
            var button = components.Button{
                .anchor = .right,
                .pivot = .right,
                .size = .{ delete_share, 100, 0, 0 },
                .width_mode = .percent,
                .height_mode = .percent,
            };
            button.setLabel(widget.getDeleteText());
            ui_common.setString(&button.text_color, &button.text_color_len, "danger");
            try world.setComponent(row.delete, components.Button, button);
        }
    }

    const updated = world.getComponentMut(entity, SaveSlots).?;
    updated.shown = shown;
    updated.shown_count = @intCast(count);
    updated.expanded = true;
    updated.revision = source.revision;
}

/// How a row is split, in percent of its width. The load button is CENTRED,
/// with the delete hanging off its right: a list in a centred menu then lines
/// its slots up under the menu's other buttons, which is also what makes
/// `ui_down` from Play land on the first slot rather than skip the list for a
/// button straight below it (the focus walk charges twice for sideways).
/// Percentages, so no window size can make the two overlap: 26..74 and 76..100.
const load_share: f32 = 48;
const delete_share: f32 = 24;

fn rowButton(template: []const u8, slot: Slot, size: [2]f32, anchor: components.Anchor) components.Button {
    var button = components.Button{
        .anchor = anchor,
        .pivot = anchor,
        .size = .{ size[0], size[1], 0, 0 },
        .width_mode = .percent,
        .height_mode = .percent,
        .enabled = !slot.damaged,
    };
    var buffer: [ui_common.max_text_len + 1]u8 = undefined;
    button.setLabel(rowWords(template, slot, &buffer));
    return button;
}

/// What a row says: its template filled in, or that it cannot be read.
fn rowWords(template: []const u8, slot: Slot, buffer: []u8) []const u8 {
    if (slot.damaged) return std.fmt.bufPrint(buffer, "{s} · cannot be read", .{slot.slot}) catch slot.slot;
    return format(template, slot, buffer);
}

fn joinName(buffer: []u8, head: []const u8, tail: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}{s}", .{ head, tail }) catch head;
}

/// Where the focus goes once a widget's rows were rebuilt under it.
fn focusAfter(world: *const World, entity: Entity, index: u8, on_delete: bool) Entity {
    const widget = world.getComponent(entity, SaveSlots) orelse return null_entity;
    const rows = widget.shownRows();
    if (rows.len == 0) return null_entity;
    const row = rows[@min(@as(usize, index), rows.len - 1)];
    if (on_delete and row.delete != null_entity) return row.delete;
    if (!row.damaged) return row.load;
    return row.delete;
}

// ─── Pressing ──────────────────────────────────────────────────────────────

/// What a frame of presses asked the host for, beyond the load (which goes
/// through the reaction context, like a `load_game` row's).
pub const Picked = struct {
    delete_buffer: [max_slot_len + 1]u8 = @splat(0),
    delete_len: u8 = 0,

    /// The slot to delete, or null.
    pub fn requestedDelete(self: *const Picked) ?[]const u8 {
        if (self.delete_len == 0) return null;
        return self.delete_buffer[0..self.delete_len];
    }

    fn setDelete(self: *Picked, slot: []const u8) void {
        const length = @min(slot.len, max_slot_len);
        @memcpy(self.delete_buffer[0..length], slot[0..length]);
        self.delete_len = @intCast(length);
    }
};

/// **One UI frame of the picker**, after the screen's own reaction rows ran
/// over `events` (this frame's drained queue). A click on a row asks for its
/// load and runs the widget's `click` rows; a click on a delete asks the
/// question or, once it has been up `confirm_frames`, answers it; a focus
/// landing anywhere else or `back` takes the question back.
pub fn react(ctx: *reactions.Context, events: []const event_bus.Event, back: bool) Picked {
    var picked = Picked{};
    const world = ctx.world;
    var widgets: [max_widgets]Entity = undefined;
    const count = gather(world, &widgets);
    if (count == 0) return picked;

    for (widgets[0..count]) |entity| {
        const widget = world.getComponentMut(entity, SaveSlots) orelse continue;
        if (widget.armed != no_row) widget.armed_frames +|= 1;
    }

    for (events) |event| switch (event.kind) {
        .focus => for (widgets[0..count]) |entity| {
            const widget = world.getComponent(entity, SaveSlots) orelse continue;
            if (widget.armed == no_row) continue;
            if (widget.shownRows()[widget.armed].delete == event.source) continue;
            disarm(world, entity);
        },
        .click => {
            const hit = findRow(world, widgets[0..count], event.source) orelse continue;
            const widget = world.getComponent(hit.widget, SaveSlots) orelse continue;
            const row = widget.shownRows()[hit.index];
            if (hit.delete) {
                if (widget.armed == hit.index) {
                    if (widget.armed_frames < confirm_frames) continue;
                    picked.setDelete(row.getSlot());
                    disarm(world, hit.widget);
                } else {
                    for (widgets[0..count]) |other| disarm(world, other);
                    arm(world, hit.widget, hit.index);
                }
                continue;
            }
            if (row.damaged or widget.armed == hit.index) continue;
            for (widgets[0..count]) |other| disarm(world, other);
            var slot_buffer: [max_slot_len + 1]u8 = undefined;
            const slot = slot_buffer[0..row.slot_len];
            @memcpy(slot, row.getSlot());
            ctx.requestSave(slot, true);
            // The widget's own rows, as if IT had been clicked: whatever the
            // person authored to follow a pick (hide this screen, show the HUD).
            const pick = event_bus.Event{ .kind = .click, .source = hit.widget };
            reactions.runFor(ctx, &pick);
        },
        else => {},
    };

    if (back) {
        for (widgets[0..count]) |entity| disarm(world, entity);
    }
    return picked;
}

const Hit = struct { widget: Entity, index: u8, delete: bool };

fn findRow(world: *const World, widgets: []const Entity, entity: Entity) ?Hit {
    for (widgets) |candidate| {
        const widget = world.getComponent(candidate, SaveSlots) orelse continue;
        const place = widget.rowOf(entity) orelse continue;
        return .{ .widget = candidate, .index = place.index, .delete = place.delete };
    }
    return null;
}

/// Ask "Delete slot?": the row's words become the question (and stop being a
/// load), the delete becomes the confirm.
fn arm(world: *World, entity: Entity, index: u8) void {
    const widget = world.getComponentMut(entity, SaveSlots) orelse return;
    const row = widget.shownRows()[index];
    widget.armed = index;
    widget.armed_frames = 0;
    const prompt = widget.getPromptText();
    const confirm = widget.getConfirmText();
    var buffer: [ui_common.max_text_len + 1]u8 = undefined;
    const question = format(prompt, .{ .slot = row.getSlot() }, &buffer);
    if (world.getComponentMut(row.load, components.Button)) |load| {
        ui_common.setString(&widget.kept_label, &widget.kept_label_len, load.getLabel());
        load.setLabel(question);
        load.enabled = false;
        ui_common.setString(&load.text_color, &load.text_color_len, "danger");
    }
    if (world.getComponentMut(row.delete, components.Button)) |delete| {
        delete.setLabel(confirm);
        ui_common.setString(&delete.color, &delete.color_len, "danger");
        ui_common.setString(&delete.text_color, &delete.text_color_len, "text");
    }
}

/// Take the question back: the row reads and loads as it did.
fn disarm(world: *World, entity: Entity) void {
    const widget = world.getComponentMut(entity, SaveSlots) orelse return;
    if (widget.armed == no_row) return;
    const index = widget.armed;
    widget.armed = no_row;
    widget.armed_frames = 0;
    if (index >= widget.shown_count) return;
    const row = widget.shownRows()[index];
    if (world.getComponentMut(row.load, components.Button)) |load| {
        load.setLabel(widget.kept_label[0..widget.kept_label_len]);
        load.enabled = !row.damaged;
        load.text_color_len = 0;
    }
    widget.kept_label_len = 0;
    if (world.getComponentMut(row.delete, components.Button)) |delete| {
        delete.setLabel(widget.getDeleteText());
        delete.color_len = 0;
        ui_common.setString(&delete.text_color, &delete.text_color_len, "danger");
    }
}

test {
    _ = @import("save_slots_tests.zig");
}
