//! **`/input` — every action, what pushes it, and what it reads right now**
//! (docs/PROJECT_FORMAT.md → "Input").
//!
//! A transient sheet like `/assets`: it opens on a command,
//! answers one question — *what is bound to what, and did that key arrive* —
//! and closes. Glass on the free area, centred on what the drawer has left of
//! the picture.
//!
//! Everything it shows comes from **one op**, `ops.getInputMap`, which is the
//! same answer `zigame input ls` and the agent's `get_input_map` tool get, and
//! everything it writes goes out through `ops.setInputMap`, which writes
//! `project.json` and reads it straight back. So a rebind here, a rebind on the
//! command line and a rebind by the agent are one thing.
//!
//! Two things it does that a list of bindings cannot:
//!
//! - **the live value**. Each action's bar lights up while the action is
//!   pushed, which is the only way to answer "is my controller even arriving".
//!   The number is the session's own (`ActionMap.value` over the script
//!   snapshot) — the same one `get_input_map` reports, read without allocating,
//!   because it is read every frame the sheet is open.
//! - **rebinding by pressing the thing**. Click a binding, press a key or a
//!   gamepad button, and that is the new binding. Nobody types `Left Shift`.
//! - **the controllers, and a Test rumble each**. The host's pads are listed
//!   by name (`Session.haptics`, the same device the game's rumble reaches);
//!   a button shakes one through the `rumble` op — a trace row, no checkpoint
//!   — and the project's rumble switch sits beside them (docs/PROJECT_FORMAT.md
//!   → "Rumble").
//! - **local play**, for a game with more than one player here: the join
//!   screen's switch, the keyboard's hands and their labels, and what takes a
//!   seat (`input_sheet_local_play.zig`).
//!
//! The pure half — the rows, the filter, what a captured key becomes — is at
//! the top and is what the tests drive. The draw is below it.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const api = @import("../ops/api.zig");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const action_map = @import("../runtime/action_map.zig");
const haptics = @import("../runtime/haptics.zig");
const HostInput = @import("../runtime/input_map.zig").HostInput;
const drawer = @import("inspect_drawer.zig");
const local_play = @import("input_sheet_local_play.zig");
const settings_rows = @import("settings_rows.zig");
const Session = @import("../ops/ops.zig").Session;
const log = @import("../util/log.zig").scoped(.input);

const Allocator = std.mem.Allocator;

/// The tag the sheet's panel carries, for tests and for `zigame ui dump`.
pub const sheet_tag = "input-sheet";
/// The filter field's tag.
pub const filter_tag = "input-filter";
/// The button that clears it.
pub const filter_clear_tag = "input-filter-clear";
/// What the list scrolls in.
pub const view_tag = "input-view";
/// The FIRST binding chip drawn, which is the one a scenario clicks (a dvui tag
/// has to be unique within a frame).
pub const first_binding_tag = "input-binding";
/// The first action's "add a binding" chip.
pub const first_add_tag = "input-add-binding";
/// The "Reset to defaults" button.
pub const reset_tag = "input-reset";
/// The banner that says a key is being waited for.
pub const listening_tag = "input-listening";

/// What a Test rumble button asks for: strong enough to feel on any pad,
/// short enough not to annoy.
pub const test_strength: f32 = 0.6;
pub const test_seconds: f32 = 0.4;
/// The Controllers card (drawn only when the host has a device at all).
pub const controllers_tag = "input-controllers";
/// The project's rumble switch (`input.haptics`) on that card.
pub const haptics_tag = "input-haptics";
/// The line that says there is nothing to test.
pub const no_controller_tag = "input-no-controller";
/// How many people play at this machine, on the Controllers card.
pub const local_players_tag = "input-local-players";
/// Controllers the card lists; `haptics.max_pad`, the highest number a
/// rumble may name.
pub const max_listed_pads: usize = haptics.max_pad;
/// One tag per pad's Test rumble button, counted from 1 like the pads (a
/// dvui tag has to outlive the frame, so they are spelled out).
pub const rumble_tags = [max_listed_pads][]const u8{
    "input-test-rumble-1", "input-test-rumble-2", "input-test-rumble-3", "input-test-rumble-4",
    "input-test-rumble-5", "input-test-rumble-6", "input-test-rumble-7", "input-test-rumble-8",
};
/// The same, for the player each pad drives.
pub const player_tags = [max_listed_pads][]const u8{
    "input-player-1", "input-player-2", "input-player-3", "input-player-4",
    "input-player-5", "input-player-6", "input-player-7", "input-player-8",
};

/// Sheet size, logical pixels. Wide enough for an action's name, its bindings
/// and its live bar on one line.
pub const sheet_width: f32 = 620;
pub const sheet_height: f32 = 560;

/// The cell key of the Controllers card, past every action card's (a
/// project declares as many actions as it likes, so not a count of them).
const controllers_cell: usize = std.math.maxInt(u32);
/// Bindings of one source kind, per action.
pub const max_bindings: usize = action_map.max_bindings;
/// Longest binding name.
pub const max_binding_len: usize = action_map.max_binding_len;
/// Longest action name.
pub const max_name_len: usize = action_map.max_name_len;
/// Longest description a row keeps.
pub const max_desc_len: usize = 63;
/// The filter field's storage.
pub const filter_bytes: usize = 48;
/// Below this the live bar is drawn cold: a resting stick is never exactly
/// zero, and a bar that twitches at rest says nothing.
pub const lit_threshold: f32 = 0.05;

/// One source's bindings, as fixed bytes — the sheet is a field of the preview
/// pane and a refresh must not allocate.
pub const Names = struct {
    text: [max_bindings][max_binding_len + 1]u8 = @splat(@splat(0)),
    lengths: [max_bindings]u8 = @splat(0),
    count: u8 = 0,

    pub fn get(self: *const Names, index: usize) []const u8 {
        if (index >= self.count) return "";
        return self.text[index][0..self.lengths[index]];
    }

    pub fn add(self: *Names, name: []const u8) void {
        if (self.count >= max_bindings or name.len == 0) return;
        const taken = @min(name.len, max_binding_len);
        @memcpy(self.text[self.count][0..taken], name[0..taken]);
        self.lengths[self.count] = @intCast(taken);
        self.count += 1;
    }

    /// Replace binding `index` with `name`, or append when `index` is past the
    /// end — what a rebind and an "add a binding" both do.
    pub fn put(self: *Names, index: usize, name: []const u8) void {
        if (index >= self.count) return self.add(name);
        const taken = @min(name.len, max_binding_len);
        @memset(&self.text[index], 0);
        @memcpy(self.text[index][0..taken], name[0..taken]);
        self.lengths[index] = @intCast(taken);
    }

    /// Every name as slices into this struct, valid while it is not written to.
    pub fn slice(self: *const Names, out: *[max_bindings][]const u8) []const []const u8 {
        for (0..self.count) |index| out[index] = self.get(index);
        return out[0..self.count];
    }
};

/// Which list of an action a binding is in. It is the shape `set_input_map`
/// takes, so a rebind writes exactly one of its six lists.
pub const SourceList = enum {
    keys,
    negative_keys,
    mouse,
    buttons,
    negative_buttons,
    axes,

    /// The caption the row shows in front of the chips.
    pub fn title(self: SourceList) []const u8 {
        return switch (self) {
            .keys => "Keys",
            .negative_keys => "Keys (−)",
            .mouse => "Mouse",
            .buttons => "Buttons",
            .negative_buttons => "Buttons (−)",
            .axes => "Axes",
        };
    }

    /// Whether a captured input of this kind belongs in this list.
    pub fn takes(self: SourceList, captured: Captured) bool {
        return switch (self) {
            .keys, .negative_keys => captured == .key,
            .mouse => captured == .mouse,
            .buttons, .negative_buttons => captured == .button,
            .axes => captured == .axis,
        };
    }
};

/// What the sheet caught while it was listening.
pub const Captured = enum { key, mouse, button, axis };

/// One action, as `ops.getInputMap` reported it.
pub const Row = struct {
    name_text: [max_name_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    kind: api.InputActionKind = .digital,
    desc_text: [max_desc_len + 1]u8 = @splat(0),
    desc_len: u8 = 0,
    keys: Names = .{},
    negative_keys: Names = .{},
    mouse: Names = .{},
    buttons: Names = .{},
    negative_buttons: Names = .{},
    axes: Names = .{},
    dead_zone: f32 = 0.15,
    invert: bool = false,
    scale: f32 = 1,
    /// What the action reads right now, refreshed every frame the sheet draws.
    value: f32 = 0,

    pub fn name(self: *const Row) []const u8 {
        return self.name_text[0..self.name_len];
    }

    pub fn description(self: *const Row) []const u8 {
        return self.desc_text[0..self.desc_len];
    }

    pub fn list(self: *Row, which: SourceList) *Names {
        return switch (which) {
            .keys => &self.keys,
            .negative_keys => &self.negative_keys,
            .mouse => &self.mouse,
            .buttons => &self.buttons,
            .negative_buttons => &self.negative_buttons,
            .axes => &self.axes,
        };
    }

    pub fn listConst(self: *const Row, which: SourceList) *const Names {
        return switch (which) {
            .keys => &self.keys,
            .negative_keys => &self.negative_keys,
            .mouse => &self.mouse,
            .buttons => &self.buttons,
            .negative_buttons => &self.negative_buttons,
            .axes => &self.axes,
        };
    }

    /// How many bindings this action has at all — a row with none is the one
    /// worth noticing, so it says so rather than drawing an empty line.
    pub fn bindingCount(self: *const Row) usize {
        var total: usize = 0;
        for (std.meta.tags(SourceList)) |which| total += self.listConst(which).count;
        return total;
    }

    /// Whether the action is being pushed right now.
    pub fn lit(self: *const Row) bool {
        return @abs(self.value) >= lit_threshold;
    }
};

/// **Does this row survive the filter?** Every word of it, whatever the case, is
/// in the action's name, its description or one of its bindings — so "pad" finds
/// what a gamepad pushes and "space" finds what the space bar does.
pub fn matches(row: *const Row, filter: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, filter, " \t");
    while (words.next()) |word| {
        if (!holds(row, word)) return false;
    }
    return true;
}

fn holds(row: *const Row, word: []const u8) bool {
    if (list_find.foundIn(word, &.{&.{ row.name(), row.description() }})) return true;
    for (std.meta.tags(SourceList)) |which| {
        const names = row.listConst(which);
        for (0..names.count) |index| {
            if (list_find.foundIn(word, &.{&.{names.get(index)}})) return true;
        }
    }
    return false;
}

/// How many rows survive `filter`.
pub fn visibleCount(rows: []const Row, filter: []const u8) usize {
    var count: usize = 0;
    for (rows) |*row| {
        if (matches(row, filter)) count += 1;
    }
    return count;
}

/// Which binding is waiting for a press.
pub const Slot = struct {
    row: usize,
    which: SourceList,
    /// The binding's index in that list, or `.count` for "a new one".
    index: usize,
};

/// **What a captured press means for a slot.** A key pressed while a GAMEPAD
/// list is listening is not that list's business — the answer is to put it
/// where it belongs, which is what a person meant by pressing it.
///
/// ```zig
/// const target = input_sheet.listFor(.keys, .button); // .buttons
/// ```
pub fn listFor(asked: SourceList, captured: Captured) SourceList {
    if (asked.takes(captured)) return asked;
    // The negative half of a list stays negative: somebody rebinding "left"
    // pressing a d-pad direction means the negative BUTTON, not the positive.
    const negative = asked == .negative_keys or asked == .negative_buttons;
    return switch (captured) {
        .key => if (negative) .negative_keys else .keys,
        .mouse => .mouse,
        .button => if (negative) .negative_buttons else .buttons,
        .axis => .axes,
    };
}

/// What a dvui key code is called in the map — SDL's own spelling, which is
/// what `project.json` holds and what the hosts report.
///
/// ```zig
/// const name = input_sheet.keyName(.left_shift); // "Left Shift"
/// ```
pub fn keyName(code: dvui.enums.Key) []const u8 {
    return switch (code) {
        .space => "Space",
        .enter, .kp_enter => "Return",
        .escape => "Escape",
        .tab => "Tab",
        .backspace => "Backspace",
        .delete => "Delete",
        .left => "Left",
        .right => "Right",
        .up => "Up",
        .down => "Down",
        .home => "Home",
        .end => "End",
        .page_up => "PageUp",
        .page_down => "PageDown",
        .left_shift => "Left Shift",
        .right_shift => "Right Shift",
        .left_control => "Left Ctrl",
        .right_control => "Right Ctrl",
        .left_alt => "Left Alt",
        .right_alt => "Right Alt",
        else => upperName(code),
    };
}

/// A letter, a digit or a function key: SDL spells them in upper case, and
/// `@tagName` gives them in lower.
fn upperName(code: dvui.enums.Key) []const u8 {
    // One static table, because a name has to outlive the frame that captured
    // it and nothing here allocates.
    return switch (code) {
        .a => "A",
        .b => "B",
        .c => "C",
        .d => "D",
        .e => "E",
        .f => "F",
        .g => "G",
        .h => "H",
        .i => "I",
        .j => "J",
        .k => "K",
        .l => "L",
        .m => "M",
        .n => "N",
        .o => "O",
        .p => "P",
        .q => "Q",
        .r => "R",
        .s => "S",
        .t => "T",
        .u => "U",
        .v => "V",
        .w => "W",
        .x => "X",
        .y => "Y",
        .z => "Z",
        .zero => "0",
        .one => "1",
        .two => "2",
        .three => "3",
        .four => "4",
        .five => "5",
        .six => "6",
        .seven => "7",
        .eight => "8",
        .nine => "9",
        else => @tagName(code),
    };
}

/// Keys the sheet must NOT capture as a binding: they are how a person leaves.
pub fn isEscapeKey(code: dvui.enums.Key) bool {
    return code == .escape;
}

// ─── The sheet ──────────────────────────────────────────────────────────────

/// What the sheet asked the pane to do.
pub const Outcome = union(enum) {
    none,
    close,
    /// One action was rebound; the caption is for the status strip and the
    /// checkpoint.
    rebound: []const u8,
    /// The whole map went back to the engine's defaults.
    reset,
};

pub const InputSheet = struct {
    open: bool = false,
    /// One per action, as many as the map has, on `rows_allocator`
    /// (`deinit`); `row_count` of them hold the map as last read.
    rows: []Row = &.{},
    row_count: usize = 0,
    rows_allocator: ?Allocator = null,
    filter: [filter_bytes]u8 = @splat(0),
    /// The sheet has just opened: the search asks for the keyboard. Not as a page
    /// of Settings, whose arrow keys go through the pages.
    focus_filter: bool = false,
    filter_rect: ?dvui.Rect.Physical = null,
    header_rect: ?dvui.Rect.Physical = null,
    scroll: dvui.ScrollInfo = .{},
    /// The binding waiting for a press, or null.
    listening: ?Slot = null,
    /// Optional borrowed host snapshot; null uses the editor's SDL input.
    device_input: ?*const HostInput = null,
    previous_devices: HostInput = .{},
    /// A caption for the strip, written by the last write.
    caption: [96]u8 = @splat(0),
    caption_len: usize = 0,
    /// The pad the last Test rumble was for (0-based), and what it reached —
    /// shown beside that pad's button, because "did it arrive" is the whole
    /// question a person is asking when they press it.
    tested_pad: ?usize = null,
    tested: api.RumbleResult = .{ .connected = 0, .delivered = 0, .muted = false, .frame = 0 },
    /// A page of Settings too narrow for an action on one line: what has no room
    /// beside the rest goes on a line under it, and nothing is cut.
    narrow: bool = false,
    /// A page with room for all of that but the action's description, which is
    /// on a line of its own there.
    description_under: bool = false,
    /// The Local play card's fields (`input_sheet_local_play.zig`).
    local_play: local_play.Card = .{},
    /// The project's settings revision the rows were read at
    /// (`Session.settingsRevision`): when it moves — a hand edit of
    /// `project.json`, the agent's `set_input_map`, an undo — the rows are
    /// read again, so the sheet never shows a binding the file no longer has.
    seen_revision: u32 = 0,

    /// Free the rows (the preview pane's `deinit`).
    pub fn deinit(self: *InputSheet) void {
        if (self.rows_allocator) |allocator| allocator.free(self.rows);
        self.rows = &.{};
        self.row_count = 0;
        self.rows_allocator = null;
    }

    /// Open the sheet and read the map (the `/input` command and the F1 row
    /// both land here).
    pub fn show(self: *InputSheet, session: *Session, allocator: Allocator, filter: []const u8) void {
        self.open = true;
        self.listening = null;
        self.filter_rect = null;
        self.header_rect = null;
        self.scroll = .{};
        // The card's fields start from the map: nothing half typed survives
        // a close.
        self.local_play = .{};
        theme_dvui.fillField(&self.filter, filter);
        self.focus_filter = true;
        self.refresh(session, allocator);
    }

    /// Re-read the map through `ops.getInputMap` — on open, and after every
    /// write, so what the sheet shows is what is on disk rather than what it
    /// hoped it wrote.
    pub fn refresh(self: *InputSheet, session: *Session, allocator: Allocator) void {
        self.seen_revision = session.settingsRevision();
        const list = session.ops().getInputMap(allocator) catch |err| {
            log.warn("/input: {s}", .{@errorName(err)});
            return;
        };
        defer Session.freeInputMap(allocator, list);
        self.row_count = 0;
        if (list.len > self.rows.len) {
            const grown = allocator.alloc(Row, list.len) catch {
                log.warn("/input: no memory for {d} actions", .{list.len});
                return;
            };
            self.deinit();
            self.rows = grown;
            self.rows_allocator = allocator;
        }
        for (list) |action| {
            var row: Row = .{};
            const taken = @min(action.name.len, max_name_len);
            @memcpy(row.name_text[0..taken], action.name[0..taken]);
            row.name_len = @intCast(taken);
            const described = @min(action.description.len, max_desc_len);
            @memcpy(row.desc_text[0..described], action.description[0..described]);
            row.desc_len = @intCast(described);
            row.kind = action.kind;
            row.dead_zone = action.dead_zone;
            row.invert = action.invert;
            row.scale = action.scale;
            row.value = action.value;
            for (action.keys) |name| row.keys.add(name);
            for (action.negative_keys) |name| row.negative_keys.add(name);
            for (action.mouse) |name| row.mouse.add(name);
            for (action.buttons) |name| row.buttons.add(name);
            for (action.negative_buttons) |name| row.negative_buttons.add(name);
            for (action.axes) |name| row.axes.add(name);
            self.rows[self.row_count] = row;
            self.row_count += 1;
        }
    }

    /// **The live values, without allocating.** Refreshing the whole map every
    /// frame would be ~200 allocations a frame for a transient sheet; the
    /// NUMBER is read straight off the session's own action map over the same
    /// script snapshot `get_input_map` computes it from, so the two agree by
    /// construction (`input_sheet_tests.zig` pins that).
    pub fn refreshValues(self: *InputSheet, session: *Session) void {
        const scripts = session.scripts orelse {
            for (self.rows[0..self.row_count]) |*row| row.value = 0;
            return;
        };
        for (self.rows[0..self.row_count]) |*row| {
            row.value = session.input_map.value(&scripts.input, row.name());
        }
    }

    pub fn slice(self: *const InputSheet) []const Row {
        return self.rows[0..self.row_count];
    }

    /// Forget the words of the search. True when there were some: Esc does this
    /// before it closes anything.
    pub fn clearFilter(self: *InputSheet) bool {
        const had = self.filter[0] != 0;
        self.filter = @splat(0);
        return had;
    }

    /// The first action the sheet lists, which is the one a scenario rebinds.
    pub fn firstActionName(self: *const InputSheet) []const u8 {
        const filter = std.mem.sliceTo(&self.filter, 0);
        for (self.rows[0..self.row_count]) |*row| {
            if (matches(row, filter)) return row.name();
        }
        return "";
    }

    /// Whether a binding is waiting for a press.
    pub fn isListening(self: *const InputSheet) bool {
        return self.listening != null;
    }

    /// Whether any action reads as pushed right now — what the live bars show.
    pub fn anyActionLit(self: *const InputSheet) bool {
        for (self.rows[0..self.row_count]) |*row| {
            if (row.lit()) return true;
        }
        return false;
    }

    fn note(self: *InputSheet, comptime format: []const u8, args: anytype) []const u8 {
        const text = std.fmt.bufPrint(&self.caption, format, args) catch "Rebound an action";
        self.caption_len = text.len;
        return self.caption[0..self.caption_len];
    }

    /// **Write one list of one action** through `ops.setInputMap`, then read
    /// the whole map back. One call, one `project.json` write, one checkpoint.
    fn writeList(self: *InputSheet, session: *Session, allocator: Allocator, row_index: usize, which: SourceList, bound: []const u8) ?[]const u8 {
        if (row_index >= self.row_count) return null;
        const row = &self.rows[row_index];
        var storage: [max_bindings][]const u8 = @splat("");
        const names = row.list(which).slice(&storage);
        var request: api.SetInputMapRequest = .{ .action = row.name() };
        switch (which) {
            .keys => request.keys = names,
            .negative_keys => request.negative_keys = names,
            .mouse => request.mouse = names,
            .buttons => request.buttons = names,
            .negative_buttons => request.negative_buttons = names,
            .axes => request.axes = names,
        }
        session.ops().setInputMap(request) catch |err| {
            log.err("/input: {s}: {s}", .{ row.name(), @errorName(err) });
            return null;
        };
        // ⚠ The caption names what was JUST bound, not the last entry of the
        // list: rebinding the first of `D, Right` to `J` left "Bound
        // Horizontal to Right" in the history, which names a key nobody
        // pressed.
        const caption = self.note("Bound {s} to {s}", .{ row.name(), bound });
        self.refresh(session, allocator);
        return caption;
    }

    /// **Put every action back the way the engine ships it.** One
    /// `set_input_map` per default action, then a re-read.
    fn resetToDefaults(self: *InputSheet, session: *Session, allocator: Allocator) []const u8 {
        for (action_map.defaults.table) |row| {
            session.ops().setInputMap(.{
                .action = row.name,
                .kind = if (row.kind == .axis) .axis else .digital,
                .keys = row.keys,
                .negative_keys = row.negative_keys,
                .mouse = row.mouse,
                .buttons = row.buttons,
                .negative_buttons = row.negative_buttons,
                .axes = row.axes,
                .dead_zone = row.dead_zone,
                .invert = false,
                .scale = 1,
                .description = row.description,
            }) catch |err| log.err("/input reset: {s}: {s}", .{ row.name, @errorName(err) });
        }
        self.refresh(session, allocator);
        return self.note("Reset the input map to the defaults", .{});
    }

    /// **Take the press the sheet is waiting for.** Runs before any widget
    /// draws, so a key meant as a binding never also runs a shortcut.
    fn captureKey(self: *InputSheet, session: *Session, allocator: Allocator) ?[]const u8 {
        const slot = self.listening orelse return null;
        for (dvui.events()) |*event| {
            if (event.handled) continue;
            switch (event.evt) {
                .key => |key| {
                    if (key.action != .down) continue;
                    event.handled = true;
                    if (isEscapeKey(key.code)) {
                        self.listening = null;
                        return null;
                    }
                    const target = listFor(slot.which, .key);
                    if (slot.row >= self.row_count) return null;
                    const bound = keyName(key.code);
                    self.rows[slot.row].list(target).put(slot.index, bound);
                    self.listening = null;
                    return self.writeList(session, allocator, slot.row, target, bound);
                },
                .mouse => |mouse| {
                    if (slot.which != .mouse or mouse.action != .press) continue;
                    const bound: []const u8 = switch (mouse.button) {
                        .left => "left",
                        .right => "right",
                        .middle => "middle",
                        else => continue,
                    };
                    event.handled = true;
                    return self.captureBinding(session, allocator, slot, .mouse, bound);
                },
                else => {},
            }
        }
        return null;
    }

    // ─── The draw ───────────────────────────────────────────────────────────

    /// Claim a pending binding before its host draws navigation or controls.
    pub fn prepareInput(self: *InputSheet, session: *Session, allocator: Allocator, host_navigation: []const ?dvui.Rect.Physical) ?[]const u8 {
        // Search, Reset, close and host navigation cancel capture. Keep the
        // press available for those controls, including during mouse capture.
        for ([_][]const ?dvui.Rect.Physical{ &.{ self.filter_rect, self.header_rect }, host_navigation }) |areas| {
            for (areas) |area| {
                const rect = area orelse continue;
                for (dvui.events()) |event| {
                    if (!event.handled and event.evt == .mouse and event.evt.mouse.action == .press and rect.contains(event.evt.mouse.p)) self.listening = null;
                }
            }
        }
        var current: HostInput = .{};
        if (self.device_input) |supplied| {
            current = supplied.*;
        } else if (!@import("builtin").is_test) {
            @import("../runtime/sdl_keys.zig").collectHeld(&current);
        }
        defer self.previous_devices = current;
        const captured = self.captureKey(session, allocator);
        if (captured != null) return captured;
        const slot = self.listening orelse return null;
        for (action_map.gamepad_buttons) |button| {
            if (current.contains(button) and !self.previous_devices.contains(button))
                return self.captureBinding(session, allocator, slot, .button, button);
        }
        for (action_map.gamepad_axes) |axis| {
            const value = current.axis(axis);
            if (@abs(value) < 0.5 or @abs(self.previous_devices.axis(axis)) >= 0.5) continue;
            const negative_slot = slot.which == .negative_keys or slot.which == .negative_buttons;
            var buffer: [32]u8 = undefined;
            const bound = if ((value < 0) != negative_slot) std.fmt.bufPrint(&buffer, "-{s}", .{axis}) catch continue else axis;
            return self.captureBinding(session, allocator, slot, .axis, bound);
        }
        return null;
    }

    fn captureBinding(self: *InputSheet, session: *Session, allocator: Allocator, slot: Slot, captured: Captured, bound: []const u8) ?[]const u8 {
        self.listening = null;
        if (slot.row >= self.row_count) return null;
        const target = listFor(slot.which, captured);
        self.rows[slot.row].list(target).put(slot.index, bound);
        return self.writeList(session, allocator, slot.row, target, bound);
    }

    /// One frame of the sheet on the free area, and what it asked for.
    pub fn draw(
        self: *InputSheet,
        session: *Session,
        allocator: Allocator,
        free: dvui.Rect,
        scene: ds.GlassSceneHandle,
        sheet_rect: dvui.Rect,
    ) Outcome {
        _ = free;
        const theme = ds.tokens.current;
        const captured = self.prepareInput(session, allocator, &.{});

        var sheet = ds.glass(@src())
            .rect(sheet_rect)
            .scene(scene)
            .tag(sheet_tag)
            .gap(0)
            .padding(layout.snap(theme.space_lg))
            .radius(theme.radius_lg)
            .draw();
        defer sheet.deinit();
        // A placed glass panel does not focus itself, so every key would go on
        // reaching whatever had the keyboard before the sheet opened.
        theme_dvui.focusGlassOnPress(sheet);
        // **Esc forgets the words and then closes it** when nothing is being bound
        // (`prepareInput` has already taken an Escape that cancels a rebind).
        // Before any widget draws: the field would eat it.
        if (self.listening == null) {
            for (dvui.events()) |*event| {
                if (event.handled or event.evt != .key) continue;
                const key = event.evt.key;
                if (key.action != .down or key.code != .escape) continue;
                event.handled = true;
                if (!self.clearFilter()) return .close;
            }
        }

        return self.drawContents(session, allocator, true, captured);
    }

    /// The shared binding editor, hosted by /input or the Settings Input tab.
    pub fn drawContents(self: *InputSheet, session: *Session, allocator: Allocator, show_close: bool, captured: ?[]const u8) Outcome {
        const theme = ds.tokens.current;
        // The map moved under the sheet: read it again — but not while a
        // binding waits for a press, whose slot names a row as it is now.
        if (self.listening == null and session.settingsRevision() != self.seen_revision) self.refresh(session, allocator);
        self.refreshValues(session);
        var outcome: Outcome = if (captured) |caption| .{ .rebound = caption } else .none;
        // As a page of Settings it keeps that page's column: words start where
        // its title does, and nothing is wider than another page's cards.
        const hosted = !show_close;
        self.narrow = hosted and settings_rows.pageWidth() < one_line_width;
        self.description_under = hosted and settings_rows.narrow();
        self.local_play.narrow = self.narrow;
        const words_x: f32 = if (hosted) settings_rows.textColumn() - settings_rows.text_inset else 0;
        const right: f32 = if (hosted) settings_rows.gutter() else 0;
        {
            // ⚠ **A cell of last frame's height, rounded up.** A row whose
            // height comes from a FONT cannot be on the pixel grid, and every
            // edge below it inherits the fraction — the whole list of cards was
            // 0.1 of a physical pixel off at 175 % because the title's line box
            // is not whole (`layout.snappedRow`, the same trick the chat's
            // cards use).
            var cell = layout.snappedRow(@src(), 0);
            defer cell.deinit();
            // Exactly one control height, capped: `min_size_content` alone is
            // a FLOOR, so the title's line box pushed the row 1.1 logical px
            // taller than the buttons in it and both of them then sat half a
            // pixel above its centre line (`ui_lint.row_centre`).
            var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
                .padding = .{ .x = words_x, .w = right },
            });
            defer header.deinit();
            self.header_rect = header.data().rectScale().r;
            if (show_close) dvui.labelNoFmt(@src(), "Input", .{}, .{
                .font = ds.fontMedium(theme.font_size_lg),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
            var count_buffer: [40]u8 = undefined;
            const filter = std.mem.sliceTo(&self.filter, 0);
            const shown = visibleCount(self.slice(), filter);
            dvui.labelNoFmt(
                @src(),
                std.fmt.bufPrint(&count_buffer, "{d} action{s}", .{ shown, if (shown == 1) "" else "s" }) catch "",
                .{},
                .{
                    .font = ds.font(theme.font_size_md),
                    .color_text = .{ .color = theme_dvui.onGlass(.muted) },
                    .gravity_y = 0.5,
                },
            );
            ds.spacer(@src());
            if (ds.button(@src(), if (self.narrow) "Reset" else "Reset to defaults")
                .variant(.outlined)
                .size(.sm)
                .tag(reset_tag)
                .draw())
            {
                outcome = .{ .rebound = self.resetToDefaults(session, allocator) };
            }
            if (show_close and ds.iconButton(@src(), "close_input", ds.icons.x).tag("input-close").variant(.ghost).draw()) return .close;
        }

        {
            var field = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .min_size_content = .{ .h = layout.snap(40) },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(40) },
                .margin = .{ .w = right },
                .tag = filter_tag,
            });
            defer field.deinit();
            self.filter_rect = field.data().rectScale().r;
            const answer = search_field.draw(@src(), &self.filter, .{
                .clear_tag = filter_clear_tag,
                .placeholder = "Find an action or binding",
                .focus_now = self.focus_filter and show_close,
            });
            if (answer.focused or !show_close) self.focus_filter = false;
            if (answer.changed) {
                self.listening = null;
                self.scroll.scrollToOffset(.vertical, 0);
            }
        }

        if (self.listening != null) {
            var banner = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
                .expand = .horizontal,
                .background = true,
                .color_fill = .{ .color = theme.statusWash(theme.accent) },
                .corners = dvui.CornerRect.round(theme.radius_sm),
                .min_size_content = .{ .h = layout.snap(layout.control_height) - 2 * layout.snap(theme.space_2xs) },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = if (self.narrow) dvui.max_float_safe else layout.snap(layout.control_height) - 2 * layout.snap(theme.space_2xs) },
                .padding = ds.paddingXY(layout.snap(theme.space_sm), layout.snap(theme.space_2xs)),
                .margin = .{ .y = layout.snap(theme.space_sm), .h = layout.snap(theme.space_sm) },
                .tag = listening_tag,
            });
            defer banner.deinit();
            const prompt = if (self.listening.?.which == .mouse) "Press a mouse button. Escape cancels." else "Press a key, button or move a stick. Escape cancels.";
            const said: dvui.Options = .{
                .expand = .horizontal,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme.onStatusSoft(theme.accent) },
                .gravity_y = 0.5,
            };
            if (self.narrow) theme_dvui.words(@src(), prompt, said) else dvui.labelNoFmt(@src(), prompt, .{}, said);
        }

        var scroll = dvui.scrollArea(@src(), .{
            .scroll_info = &self.scroll,
            .frame_viewport = .{ .x = 0, .y = layout.snapDown(self.scroll.viewport.y) },
            .vertical_bar = .auto_overlay,
        }, .{ .expand = .both, .background = false, .color_text = .{ .color = theme_dvui.onGlass(.weak) }, .tag = view_tag });
        defer scroll.deinit();
        // ⚠ `space_sm` (8), never `space_xs`: the design system's `xs` is **6**,
        // which is off the editor's 4 px grid and off a whole physical pixel at
        // 175 % — and every card below inherits the fraction (`ui_lint.grid`,
        // `ui_lint.snapped`).
        var list = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            .padding = ds.paddingEach(0, if (hosted) right else layout.snap(theme.space_sm), layout.snap(theme.space_sm), 0),
        });
        defer list.deinit();
        if (hosted) settings_rows.lead();

        // The host's controllers first: a sheet that answers "is my
        // controller arriving" should say which controllers there are. A
        // session with no device (a test, a headless host) has no card.
        if (session.haptics) |device| {
            if (self.drawControllers(session, allocator, device)) |caption| outcome = .{ .rebound = caption };
        }
        // Then the join screen's: the keyboard's hands and what takes a seat,
        // for a game with more than one player here.
        if (local_play.shown(&session.input_map)) {
            if (self.local_play.draw(session)) |caption| outcome = .{ .rebound = caption };
        } else {
            // Gone from the sheet (the agent set one player): no field of it
            // has the keyboard any more.
            self.local_play = .{ .narrow = self.narrow };
        }

        const filter = std.mem.sliceTo(&self.filter, 0);
        if (self.row_count > 0 and visibleCount(self.slice(), filter) == 0) search_field.nothing(@src(), "action", search_field.textOf(filter));
        var first_chip = true;
        for (self.rows[0..self.row_count], 0..) |*row, row_index| {
            if (!matches(row, filter)) continue;
            if (self.drawRow(session, allocator, row, row_index, &first_chip)) |caption| {
                outcome = .{ .rebound = caption };
            }
        }
        return outcome;
    }

    /// One action: its name, its kind, its live bar, its bindings and its
    /// numbers.
    fn drawRow(
        self: *InputSheet,
        session: *Session,
        allocator: Allocator,
        row: *Row,
        row_index: usize,
        first_chip: *bool,
    ) ?[]const u8 {
        const theme = ds.tokens.current;
        // The same snapped cell as the header, for the same reason: a card's
        // height is its content's and its content's is its fonts', so without
        // it every card after the first starts on a fraction.
        var cell = layout.snappedRow(@src(), row_index);
        defer cell.deinit();
        var card = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
            .id_extra = row_index,
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.surface_2 },
            .corners = dvui.CornerRect.round(theme.radius_md),
            .padding = ds.paddingXY(layout.snap(theme.space_sm), layout.snap(theme.space_sm)),
        });
        defer card.deinit();

        {
            var head = headLine(@src(), row_index);
            defer head.deinit();
            const named: dvui.Options = .{
                .id_extra = row_index,
                .expand = if (self.narrow) .horizontal else null,
                .font = ds.fontMedium(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            };
            if (self.narrow) {
                // A game's own name for an action can be longer than a narrow page.
                theme_dvui.oneLine(@src(), row.name(), .{}, named);
                head.deinit();
                describe(row, row_index);
                head = headLine(@src(), row_index);
            } else dvui.labelNoFmt(@src(), row.name(), .{}, named);
            dvui.labelNoFmt(@src(), if (row.kind == .axis) "axis" else "digital", .{}, .{
                .id_extra = row_index,
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = theme_dvui.onGlass(.weak) },
                .gravity_y = 0.5,
            });
            if (row.description().len > 0 and !self.narrow and !self.description_under) {
                dvui.labelNoFmt(@src(), row.description(), .{ .ellipsize = true }, .{
                    .id_extra = row_index,
                    .expand = .horizontal,
                    .font = ds.font(theme.font_size_md),
                    .color_text = .{ .color = theme_dvui.onGlass(.muted) },
                    .gravity_y = 0.5,
                });
            } else {
                ds.spacer(@src());
            }
            // The live bar: what this action reads RIGHT NOW.
            const bar_width = if (self.narrow) live_bar_width / 2 else live_bar_width;
            var meter = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .id_extra = row_index,
                .min_size_content = .{ .w = bar_width, .h = live_bar_height },
                .max_size_content = .{ .w = bar_width, .h = live_bar_height },
                .gravity_y = 0.5,
                .background = true,
                .color_fill = .{ .color = theme.surface_3 },
                .corners = dvui.CornerRect.round(theme.radius_sm),
            });
            const fraction = std.math.clamp(@abs(row.value), 0, 1);
            var lit = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .id_extra = row_index,
                .min_size_content = .{ .w = bar_width * fraction, .h = live_bar_height },
                .max_size_content = .{ .w = bar_width * fraction, .h = live_bar_height },
                .background = true,
                .color_fill = .{ .color = if (row.lit()) theme.accent else theme.surface_3 },
                .corners = dvui.CornerRect.round(theme.radius_sm),
            });
            lit.deinit();
            meter.deinit();
            var value_buffer: [16]u8 = undefined;
            dvui.labelNoFmt(
                @src(),
                std.fmt.bufPrint(&value_buffer, "{d:.2}", .{row.value}) catch "",
                .{},
                .{
                    .id_extra = row_index,
                    .font = ds.fontMono(theme.font_size_sm),
                    .color_text = .{ .color = if (row.lit()) theme.accent else theme_dvui.onGlass(.weak) },
                    .min_size_content = .{ .w = value_width, .h = 0 },
                    .max_size_content = .{ .w = value_width, .h = dvui.max_float_safe },
                    .gravity_y = 0.5,
                },
            );
        }

        if (self.description_under and !self.narrow) describe(row, row_index);

        var written: ?[]const u8 = null;
        // ⚠ **The binding lanes live in their own box, under the header row.**
        // The card's label column is a property of the LANES, and the header —
        // a name, a kind, a description and a meter — is not one of them; with
        // the two as siblings, "every row's value starts at the same x" had to
        // be true of the header as well, which it never can be
        // (`ui_lint.column`; the property grid's cards are split for exactly
        // this reason).
        var lanes = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
            .id_extra = row_index,
            .expand = .horizontal,
        });
        defer lanes.deinit();
        var lane: usize = 0;
        for (std.meta.tags(SourceList)) |which| {
            const names = row.listConst(which);
            // An empty list is not drawn, except for `keys`, which is where a
            // person adds the first binding of an action that has none.
            if (names.count == 0 and which != .keys) continue;
            lane += 1;
            // On a narrow page the caption is over its values.
            var line = dvui.box(@src(), .{ .dir = if (self.narrow) .vertical else .horizontal, .gap = theme.space_2xs }, .{
                .id_extra = row_index * 16 + lane,
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
            });
            defer line.deinit();
            dvui.labelNoFmt(@src(), which.title(), .{}, .{
                .id_extra = row_index * 16 + lane,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.weak) },
                .min_size_content = .{ .w = lane_label_width, .h = 0 },
                .max_size_content = .{ .w = lane_label_width, .h = dvui.max_float_safe },
                .gravity_y = self.beside(),
            });
            // Each source has one value column. Binding widths can differ;
            // their add buttons are not separate columns of the action table.
            var bindings = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .expand = .horizontal });
            defer bindings.deinit();
            // A box does not know its width on its first frame.
            const given = bindings.data().contentRect().w;
            const room = if (given > 0) given else dvui.max_float_safe;
            // The names, then the button that adds one: those that have no room
            // beside the others stand on a line under them.
            var index: usize = 0;
            while (index <= names.count) {
                const first = index;
                var together = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .id_extra = first });
                defer together.deinit();
                var used: f32 = 0;
                while (index <= names.count) : (index += 1) {
                    const adds = index == names.count;
                    const waiting = if (self.listening) |slot|
                        slot.row == row_index and slot.which == which and slot.index == index
                    else
                        false;
                    const text = if (adds) "" else if (waiting) "…" else names.get(index);
                    used += if (adds) layout.control_height else settings_rows.buttonWidth(text);
                    if (index > first and used > room + 0.01) break;
                    used += theme.space_2xs;
                    if (adds) {
                        var add = ds.iconButton(@src(), "add_binding", ds.icons.plus)
                            .variant(.ghost)
                            .size(.sm)
                            .idExtra(row_index * 128 + lane * 16 + 15);
                        if (lane == 1 and row_index == 0) add = add.tag(first_add_tag);
                        if (add.draw()) self.listening = .{ .row = row_index, .which = which, .index = names.count };
                        continue;
                    }
                    var chip = ds.button(@src(), text)
                        .variant(if (waiting) .filled else .outlined)
                        .size(.sm)
                        .idExtra(row_index * 128 + lane * 16 + index);
                    if (first_chip.*) {
                        chip = chip.tag(first_binding_tag);
                        first_chip.* = false;
                    }
                    if (chip.draw()) self.listening = .{ .row = row_index, .which = which, .index = index };
                }
            }
        }

        // The numbers that shape an analogue source. A digital action has no
        // dead zone to speak of, so it does not pretend to.
        if (row.kind == .axis) {
            var line = dvui.box(@src(), .{ .dir = if (self.narrow) .vertical else .horizontal, .gap = theme.space_2xs }, .{
                .id_extra = row_index,
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
            });
            defer line.deinit();
            // The same caption column the lanes above use, so the numbers line
            // is a row of this table rather than a sentence beside it.
            dvui.labelNoFmt(@src(), "Analogue", .{}, .{
                .id_extra = row_index,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.weak) },
                .min_size_content = .{ .w = lane_label_width, .h = 0 },
                .max_size_content = .{ .w = lane_label_width, .h = dvui.max_float_safe },
                .gravity_y = self.beside(),
            });
            const shape: dvui.Options = .{
                .id_extra = row_index,
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = theme_dvui.onGlass(.weak) },
                .gravity_y = self.beside(),
            };
            var numbers: [64]u8 = undefined;
            if (self.narrow) {
                dvui.labelNoFmt(@src(), std.fmt.bufPrint(&numbers, "dead zone {d:.2}", .{row.dead_zone}) catch "", .{}, shape);
                dvui.labelNoFmt(@src(), std.fmt.bufPrint(&numbers, "scale {d:.2}", .{row.scale}) catch "", .{}, shape);
            } else dvui.labelNoFmt(@src(), std.fmt.bufPrint(&numbers, "dead zone {d:.2}  ·  scale {d:.2}", .{ row.dead_zone, row.scale }) catch "", .{}, shape);
            var inverted = row.invert;
            if (ds.checkbox(@src(), &inverted).size(.sm).idExtra(row_index).label("invert").draw()) {
                session.ops().setInputMap(.{ .action = row.name(), .invert = inverted }) catch |err| {
                    log.err("/input: {s}: {s}", .{ row.name(), @errorName(err) });
                };
                written = self.note("Set {s} invert {s}", .{ row.name(), if (inverted) "on" else "off" });
                self.refresh(session, allocator);
            }
        }
        return written;
    }

    /// **The Controllers card**: the rumble switch, then one line per pad the
    /// host has — its number, its name, the player it drives and a Test rumble
    /// button. The button is the `rumble` op on that pad and the player the
    /// `controllers` op (nothing written to disk, so no checkpoint); the switch
    /// and the number of players are `set_input_map` (project.json, so a direct
    /// edit, returned as a caption like a rebind).
    fn drawControllers(self: *InputSheet, session: *Session, allocator: Allocator, device: haptics.Device) ?[]const u8 {
        const theme = ds.tokens.current;
        // The same snapped cell the action cards sit in, keyed past them.
        var cell = layout.snappedRow(@src(), controllers_cell);
        defer cell.deinit();
        var card = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.surface_2 },
            .corners = dvui.CornerRect.round(theme.radius_md),
            .padding = ds.paddingXY(layout.snap(theme.space_sm), layout.snap(theme.space_sm)),
            .tag = controllers_tag,
        });
        defer card.deinit();

        // Read once a frame: the SDL device re-reads its list when asked.
        const count = @min(device.count(), max_listed_pads);
        session.refreshControllers();
        const players = session.localPlayers();
        var written: ?[]const u8 = null;
        {
            // Exactly one control height: the checkbox's box plus its label's
            // line box is not a whole number of pixels, and every line below
            // would inherit the fraction (the sheet's own header caps itself
            // for the same reason).
            var head = cappedLine(@src());
            defer head.deinit();
            dvui.labelNoFmt(@src(), "Controllers", .{}, .{
                .font = ds.fontMedium(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
            if (self.narrow) {
                head.deinit();
                head = cappedLine(@src());
            }
            var count_buffer: [24]u8 = undefined;
            dvui.labelNoFmt(@src(), std.fmt.bufPrint(&count_buffer, "{d} connected", .{count}) catch "", .{}, .{
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.muted) },
                .gravity_y = 0.5,
            });
            if (self.narrow) {
                head.deinit();
                head = cappedLine(@src());
            } else ds.spacer(@src());
            const said = session.input_map.local_players;
            var players_buffer: [16]u8 = undefined;
            const text = if (said == 1) "1 player" else std.fmt.bufPrint(&players_buffer, "{d} players", .{said}) catch "Players";
            if (ds.button(@src(), text)
                .variant(.outlined)
                .size(.sm)
                .tag(local_players_tag)
                .draw())
            {
                const wanted: u8 = if (said >= most_players_by_click) 1 else said + 1;
                session.ops().setInputMap(.{ .action = "", .local_players = wanted }) catch |err| {
                    log.err("/input: local players: {s}", .{@errorName(err)});
                };
                written = self.note("Set {d} {s} at this machine", .{ wanted, if (wanted == 1) "player" else "players" });
                self.refresh(session, allocator);
            }
            if (self.narrow) {
                head.deinit();
                head = cappedLine(@src());
            }
            // The checkbox carries no tag of its own, so a box around it does.
            var switch_box = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5, .tag = haptics_tag });
            defer switch_box.deinit();
            var on = session.input_map.haptics;
            if (ds.checkbox(@src(), &on).size(.sm).label("Rumble").draw()) {
                session.ops().setInputMap(.{ .action = "", .haptics = on }) catch |err| {
                    log.err("/input: rumble switch: {s}", .{@errorName(err)});
                };
                written = self.note("Turned rumble {s}", .{if (on) "on" else "off"});
                self.refresh(session, allocator);
            }
        }

        // ⚠ The pad lines live in their own box, under the header — the same
        // split the action cards make, and for the same reason: "every row's
        // value starts at the same x" is a property of the lanes, and a header
        // with a title, a count and a switch is not one of them
        // (`ui_lint.column`).
        var lanes = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer lanes.deinit();
        if (count == 0) {
            var line = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .tag = no_controller_tag,
            });
            defer line.deinit();
            theme_dvui.words(@src(), "No controller connected. Plug one in to test its rumble.", .{
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.muted) },
                .gravity_y = 0.5,
            });
            return written;
        }

        for (0..count) |index| {
            var line = dvui.box(@src(), .{ .dir = if (self.narrow) .vertical else .horizontal, .gap = theme.space_2xs }, .{
                .id_extra = index,
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
            });
            defer line.deinit();
            // The lanes' caption column, so a pad line reads as a row of the
            // same table the bindings are.
            const number = session.controllers.numberOf(device.id(index).handle) orelse index + 1;
            var number_buffer: [8]u8 = undefined;
            dvui.labelNoFmt(@src(), std.fmt.bufPrint(&number_buffer, "Pad {d}", .{number}) catch "Pad", .{}, .{
                .id_extra = index,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.weak) },
                .min_size_content = .{ .w = lane_label_width, .h = 0 },
                .max_size_content = .{ .w = lane_label_width, .h = dvui.max_float_safe },
                .gravity_y = self.beside(),
            });
            var name_buffer: [haptics.max_name_len + 1]u8 = undefined;
            const name = device.name(index, &name_buffer);
            dvui.labelNoFmt(@src(), if (name.len == 0) "Controller" else name, .{ .ellipsize = true }, .{
                .id_extra = index,
                .expand = .horizontal,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = self.beside(),
            });
            if (self.tested_pad == index) {
                dvui.labelNoFmt(@src(), testedText(self.tested), .{}, .{
                    .id_extra = index,
                    .font = ds.font(theme.font_size_md),
                    .color_text = .{ .color = if (self.tested.delivered > 0) theme.accent else theme_dvui.onGlass(.muted) },
                    .gravity_y = self.beside(),
                });
            }
            self.drawPlayer(session, allocator, index, number, players);
            if (ds.button(@src(), "Test rumble")
                .variant(.outlined)
                .size(.sm)
                .idExtra(index)
                .tag(rumble_tags[index])
                .draw())
            {
                self.tested_pad = index;
                self.tested = session.ops().rumble(.{
                    .low = test_strength,
                    .high = test_strength,
                    .seconds = test_seconds,
                    .pad = @intCast(number),
                }) catch |err| blk: {
                    log.err("/input: test rumble: {s}", .{@errorName(err)});
                    break :blk .{ .connected = 0, .delivered = 0, .muted = false, .frame = 0 };
                };
            }
        }
        return written;
    }

    /// Where a line's words stand in it: beside the others in the middle, and on a
    /// narrow page, where the line is a column, in their turn. In a column dvui lays
    /// what is centred over the rest.
    fn beside(self: *const InputSheet) f32 {
        return if (self.narrow) 0 else 0.5;
    }

    /// The player controller `number` drives. With more than one at this machine
    /// it is a button: a click gives the controller to the next.
    fn drawPlayer(self: *const InputSheet, session: *Session, allocator: Allocator, index: usize, number: usize, players: u8) void {
        const player: u8 = if (players == 1 or number > session.controllers.count) 1 else session.controllers.rows[number - 1].player;
        var buffer: [16]u8 = undefined;
        const text = if (player == 0) "Nobody" else std.fmt.bufPrint(&buffer, "Player {d}", .{player}) catch "Player";
        if (players == 1) return dvui.labelNoFmt(@src(), text, .{}, .{
            .id_extra = index,
            .font = ds.font(ds.tokens.current.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.muted) },
            .gravity_y = self.beside(),
            .tag = player_tags[index],
        });
        // One width for "Player 1", "Player 2" and "Nobody", so the buttons line up.
        var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = index,
            .min_size_content = .{ .w = player_width, .h = 0 },
            .gravity_y = self.beside(),
        });
        defer cell.deinit();
        if (!ds.button(@src(), text).variant(.outlined).size(.sm).expand(.horizontal).tag(player_tags[index]).draw()) return;
        const moved = session.ops().controllers(allocator, .{
            .controller = @intCast(number),
            .player = if (player >= players) 0 else player + 1,
        }) catch |err| return log.err("/input: controller {d}: {s}", .{ number, @errorName(err) });
        Session.freeControllers(allocator, moved);
    }
};

/// What an action is for, on lines of its own.
fn describe(row: *const Row, row_index: usize) void {
    if (row.description().len == 0) return;
    theme_dvui.words(@src(), row.description(), .{
        .id_extra = row_index,
        .font = ds.font(ds.tokens.current.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.muted) },
    });
}

/// A line of an action's head.
fn headLine(src: std.builtin.SourceLocation, row_index: usize) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal, .gap = ds.tokens.current.space_sm }, .{
        .id_extra = row_index,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = layout.control_height },
    });
}

/// A line of a card's head that is exactly one control tall.
fn cappedLine(src: std.builtin.SourceLocation) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal, .gap = ds.tokens.current.space_sm }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = layout.control_height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
    });
}

/// The most players the card's button counts to; a project may say more.
const most_players_by_click = 4;
/// Room for any of a player button's labels, logical pixels.
const player_width: f32 = 80;

/// What the last Test rumble reached, in a person's words.
pub fn testedText(result: api.RumbleResult) []const u8 {
    if (result.muted) return "muted by the switch";
    if (result.delivered == 0) return "no motors";
    return "sent";
}

/// The live bar's size, logical pixels — on the 4 px grid, and an even number
/// of them, so it lands on a physical pixel at 175 %.
const live_bar_width: f32 = 64;
/// From this width on a page of Settings has room for a line of an action, or of a
/// controller, as the sheet of its own has it.
const one_line_width: f32 = 400;
/// ⚠ **12, not 8.** A 28 px row is 49 physical pixels at 175 %, which is ODD,
/// so a child centred in it lands on a half pixel unless its own height is odd
/// too: 8 logical is 14 physical (even, ✗), 12 is 21 (odd, ✓). The same parity
/// rule that put the editor's icon scale on 12/16/20.
const live_bar_height: f32 = 12;
/// The value readout's fixed width, so a row does not shift as `0.00` becomes
/// `-1.00`.
const value_width: f32 = 36;
/// The bindings' caption column.
pub const lane_label_width: f32 = 84;

test {
    _ = @import("input_sheet_tests.zig");
    _ = @import("input_sheet_local_play.zig");
}
