//! Per-frame state the shell hands to its panes while drawing, plus the one
//! piece of state every pane and every direct-manipulation tool shares: the
//! **selection**.
//!
//! `Selection` lives here rather than in `inspect_drawer.zig` because three
//! independent readers need it: the drawer (its primary entity's component
//! cards), the preview (the outline per selected entity and the gizmo's
//! centroid) and the chat pane (the turn context's selection label). Keeping it
//! in the shared context file means none of them has to import another pane.
const std = @import("std");
const platform = @import("../platform/window_sdl3.zig");
const World = @import("../ecs/world.zig").World;
const play_changes = @import("../ops/play_changes.zig");
const frame_phases = @import("frame_phases.zig");

pub const Entity = @import("../ecs/sparse_set.zig").Entity;

/// Everything a pane may need from the frame loop. Built by `game.runWindowed`,
/// passed by pointer through `Shell.draw`.
pub const Context = struct {
    /// The OS window (title-bar drag regions, relative mouse, min size).
    window: *platform.Window,
    /// Seconds since the window opened (SDL performance counter).
    now: f64,
    /// Seconds since the previous frame, clamped so a stall cannot teleport things.
    dt: f32,
    /// The seconds the game is told passed (`runtime/frame_clock.zig`): what this
    /// frame's steps are counted from, once the panes have read its input.
    game_seconds: f64 = 1.0 / 60.0,
    /// True during the layout-settle pass, the one that sees this frame's events.
    /// Input is handled there; the visible pass only renders.
    settle_pass: bool,
    /// A text entry had keyboard focus last frame, so single-key shortcuts
    /// (WASD fly camera) must stay off.
    text_input_active: bool,
    /// The chat composer has nothing typed in it. With the pointer back over
    /// the picture, that is the preview's cue to take the keyboard: someone who
    /// typed nothing should not have to click the viewport before `W` switches
    /// the gizmo again. A composer with text in it
    /// keeps focus — it is being written in. So does the one the tour points at
    /// with "Type it here" (`Tour.caret_lent`), which counts as not empty.
    composer_empty: bool = true,
    /// Smoothed frames per second, for the preview's captions.
    fps: f32,
    /// Smoothed frame time in milliseconds.
    frame_ms: f32,
    /// Where the frame loop bills each pane's share of the UI passes
    /// (`frame_phases.zig`), or null: every test, which has no window clock.
    frame_phases: ?*frame_phases.FramePhases = null,
};

/// What is selected: an ordered set with one **primary**.
///
/// The primary is the entity a single click landed on (or the last one added by
/// Shift/Ctrl-click, or the first of a box select). It is what the inspect
/// drawer shows and what "local space" orients the gizmo by; the whole set is
/// what a gizmo drag moves, about the set's centroid.
///
/// Fixed capacity, no allocation: a `Selection` is a field of the preview pane,
/// which lives in the heap-allocated `ProjectRuntime`, and a box select that
/// covers more than `capacity` entities keeps the first `capacity` (reported by
/// `overflowed`) instead of growing under a drag.
pub const Selection = struct {
    /// Most entities one selection holds. 512 × 4 bytes = 2 KB.
    pub const capacity: usize = 512;

    entities: [capacity]Entity = @splat(0),
    len: usize = 0,
    /// Index into `entities[0..len]` of the primary; meaningless while empty.
    primary_index: usize = 0,
    /// The last `add`/`addMany` had more entities than `capacity` held.
    overflowed: bool = false,

    /// How many entities are selected.
    pub fn count(self: *const Selection) usize {
        return self.len;
    }

    /// True with nothing selected.
    pub fn isEmpty(self: *const Selection) bool {
        return self.len == 0;
    }

    /// The entity the drawer shows and the gizmo orients by, or null when empty.
    pub fn primary(self: *const Selection) ?Entity {
        if (self.len == 0) return null;
        return self.entities[@min(self.primary_index, self.len - 1)];
    }

    /// Every selected entity, in selection order.
    pub fn slice(self: *const Selection) []const Entity {
        return self.entities[0..self.len];
    }

    /// Position of `entity` in the set, or null.
    pub fn indexOf(self: *const Selection, entity: Entity) ?usize {
        for (self.entities[0..self.len], 0..) |candidate, index| {
            if (candidate == entity) return index;
        }
        return null;
    }

    /// True when `entity` is part of the selection.
    pub fn isSelected(self: *const Selection, entity: Entity) bool {
        return self.indexOf(entity) != null;
    }

    /// Deselect everything.
    pub fn clear(self: *Selection) void {
        self.len = 0;
        self.primary_index = 0;
        self.overflowed = false;
    }

    /// Replace the whole selection with `entity` (null clears) — a plain click.
    pub fn set(self: *Selection, entity: ?Entity) void {
        self.clear();
        if (entity) |live| self.add(live);
    }

    /// Add `entity` and make it primary (Shift-click). Already selected: it only
    /// becomes primary. Full: `overflowed` is set and nothing is added.
    pub fn add(self: *Selection, entity: Entity) void {
        if (self.indexOf(entity)) |index| {
            self.primary_index = index;
            return;
        }
        if (self.len == capacity) {
            self.overflowed = true;
            return;
        }
        self.entities[self.len] = entity;
        self.primary_index = self.len;
        self.len += 1;
    }

    /// Add every entity of `list` in order (a box select). The first one added
    /// becomes primary, matching "the set you dragged over, read left to right".
    pub fn addMany(self: *Selection, list: []const Entity) void {
        const first = self.len;
        for (list) |entity| self.add(entity);
        if (self.len > first) self.primary_index = first;
    }

    /// Drop `entity` from the set, keeping the order of the rest.
    pub fn remove(self: *Selection, entity: Entity) void {
        const index = self.indexOf(entity) orelse return;
        var cursor = index;
        while (cursor + 1 < self.len) : (cursor += 1) self.entities[cursor] = self.entities[cursor + 1];
        self.len -= 1;
        if (self.len == 0) {
            self.primary_index = 0;
        } else if (self.primary_index >= self.len) {
            self.primary_index = self.len - 1;
        } else if (self.primary_index > index) {
            self.primary_index -= 1;
        }
    }

    /// Ctrl-click: remove when present, add (as primary) when not.
    pub fn toggle(self: *Selection, entity: Entity) void {
        if (self.isSelected(entity)) self.remove(entity) else self.add(entity);
    }

    /// Drop every entity that no longer exists (destroyed, or a scene reloaded
    /// without it). Play and Stop do not change anything here: ids survive the
    /// snapshot.
    pub fn validate(self: *Selection, world: *const World) void {
        var index: usize = 0;
        while (index < self.len) {
            if (world.isAlive(self.entities[index])) {
                index += 1;
            } else {
                self.remove(self.entities[index]);
            }
        }
    }
};

test "selection: a plain click replaces, shift-click adds, ctrl-click toggles" {
    var selection: Selection = .{};
    try std.testing.expect(selection.isEmpty());
    try std.testing.expectEqual(@as(?Entity, null), selection.primary());

    selection.set(7);
    try std.testing.expectEqual(@as(usize, 1), selection.count());
    try std.testing.expectEqual(@as(?Entity, 7), selection.primary());

    selection.add(9);
    try std.testing.expectEqual(@as(usize, 2), selection.count());
    try std.testing.expectEqual(@as(?Entity, 9), selection.primary());
    try std.testing.expect(selection.isSelected(7));

    // Toggling an already-selected entity removes it and repairs the primary.
    selection.toggle(9);
    try std.testing.expectEqual(@as(usize, 1), selection.count());
    try std.testing.expectEqual(@as(?Entity, 7), selection.primary());

    // Toggling an unselected one adds it as primary.
    selection.toggle(4);
    try std.testing.expectEqual(@as(?Entity, 4), selection.primary());

    // A plain click on a third entity replaces the whole set.
    selection.set(11);
    try std.testing.expectEqual(@as(usize, 1), selection.count());
    try std.testing.expect(!selection.isSelected(7));

    selection.set(null);
    try std.testing.expect(selection.isEmpty());
}

test "selection: adding an entity twice only moves the primary" {
    var selection: Selection = .{};
    selection.add(1);
    selection.add(2);
    selection.add(3);
    selection.add(1);
    try std.testing.expectEqual(@as(usize, 3), selection.count());
    try std.testing.expectEqual(@as(?Entity, 1), selection.primary());
    // Order is preserved: the re-add did not move the entity to the end.
    try std.testing.expectEqualSlices(Entity, &.{ 1, 2, 3 }, selection.slice());
}

test "selection: remove keeps order and repairs the primary index" {
    var selection: Selection = .{};
    selection.addMany(&.{ 1, 2, 3, 4 });
    // addMany makes the FIRST of the batch primary.
    try std.testing.expectEqual(@as(?Entity, 1), selection.primary());
    selection.add(3);
    try std.testing.expectEqual(@as(?Entity, 3), selection.primary());
    selection.remove(2);
    try std.testing.expectEqualSlices(Entity, &.{ 1, 3, 4 }, selection.slice());
    // 3 moved from index 2 to index 1 and is still the primary.
    try std.testing.expectEqual(@as(?Entity, 3), selection.primary());
    selection.remove(3);
    try std.testing.expectEqualSlices(Entity, &.{ 1, 4 }, selection.slice());
    try std.testing.expectEqual(@as(?Entity, 4), selection.primary());
}

test "selection: capacity is a ceiling, not a crash" {
    var selection: Selection = .{};
    var entity: Entity = 0;
    while (entity < Selection.capacity + 5) : (entity += 1) selection.add(entity + 1);
    try std.testing.expectEqual(Selection.capacity, selection.count());
    try std.testing.expect(selection.overflowed);
}

test "selection: validate drops destroyed entities" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const first = try world.createEntity();
    const second = try world.createEntity();
    const third = try world.createEntity();

    var selection: Selection = .{};
    selection.addMany(&.{ first, second, third });
    selection.add(third);
    world.destroyEntity(second);
    selection.validate(&world);
    try std.testing.expectEqualSlices(Entity, &.{ first, third }, selection.slice());
    try std.testing.expectEqual(@as(?Entity, third), selection.primary());

    world.destroyEntity(third);
    world.destroyEntity(first);
    selection.validate(&world);
    try std.testing.expect(selection.isEmpty());
    try std.testing.expectEqual(@as(?Entity, null), selection.primary());
}

/// The last few **direct edits** a person made with the mouse, in the words the
/// checkpoint used ("Moved Crate 3 by (1.50, 0.00, 0.00)").
///
/// Phase 7's third principle: the mouse and the agent see the same thing. The
/// chat pane appends these to the next turn's context block next to the
/// selection label, so asking "what did I just do" is answered from words the
/// engine already wrote, with no screenshot and no guessing.
pub const DirectEdits = struct {
    /// How many captions the agent is told about. Three is what fits in a
    /// context block without crowding out the selection and the screenshot.
    pub const capacity: usize = 3;
    /// Longest caption kept; `gizmo.writeCaption`'s longest form is well under.
    pub const caption_bytes: usize = 96;

    buffers: [capacity][caption_bytes]u8 = @splat(@splat(0)),
    lengths: [capacity]usize = @splat(0),
    /// Captions recorded ever; `get` reads the last `capacity` of them.
    total: usize = 0,

    /// Record one caption, dropping the oldest. Longer than `caption_bytes` is
    /// truncated rather than refused: a caption is a hint, never a payload.
    pub fn note(self: *DirectEdits, caption: []const u8) void {
        const slot = self.total % capacity;
        const length = @min(caption.len, caption_bytes);
        @memcpy(self.buffers[slot][0..length], caption[0..length]);
        self.lengths[slot] = length;
        self.total += 1;
    }

    /// How many captions are available (at most `capacity`).
    pub fn count(self: *const DirectEdits) usize {
        return @min(self.total, capacity);
    }

    /// The `index`-th most RECENT caption (0 = newest), or null.
    pub fn get(self: *const DirectEdits, index: usize) ?[]const u8 {
        if (index >= self.count()) return null;
        const slot = (self.total + capacity - 1 - index) % capacity;
        return self.buffers[slot][0..self.lengths[slot]];
    }

    pub fn clear(self: *DirectEdits) void {
        self.total = 0;
        self.lengths = @splat(0);
    }
};

/// **The play-mode edit log moved to the core tier** (`ops/play_changes.zig`)
/// when Keep became an op (`keep_play_changes`): the Session owns the list now,
/// so the chat pane's Keep card, the MCP tool and a test all settle the same
/// one. These names are the editor's, kept so the drawer and the gizmo read as
/// they always have.
pub const PlayEditKind = play_changes.PlayEditKind;
/// One component change made while the scene was playing.
pub const PlayEdit = play_changes.PlayEdit;
/// Everything a person changed while the scene was playing, in order.
pub const PlayEditLog = play_changes.PlayEditLog;

test "direct edits keep the last three captions, newest first" {
    var edits: DirectEdits = .{};
    try std.testing.expectEqual(@as(usize, 0), edits.count());
    try std.testing.expect(edits.get(0) == null);

    edits.note("Moved Crate by (1.00, 0.00, 0.00)");
    edits.note("Rotated Crate by 45 degrees about Y");
    try std.testing.expectEqual(@as(usize, 2), edits.count());
    try std.testing.expectEqualStrings("Rotated Crate by 45 degrees about Y", edits.get(0).?);
    try std.testing.expectEqualStrings("Moved Crate by (1.00, 0.00, 0.00)", edits.get(1).?);

    edits.note("Scaled Crate x1.50");
    edits.note("Moved Ball by (0.00, 2.00, 0.00)");
    try std.testing.expectEqual(@as(usize, 3), edits.count());
    try std.testing.expectEqualStrings("Moved Ball by (0.00, 2.00, 0.00)", edits.get(0).?);
    try std.testing.expectEqualStrings("Scaled Crate x1.50", edits.get(1).?);
    try std.testing.expectEqualStrings("Rotated Crate by 45 degrees about Y", edits.get(2).?);
    // The oldest fell off.
    try std.testing.expect(edits.get(3) == null);

    edits.clear();
    try std.testing.expectEqual(@as(usize, 0), edits.count());
}

test "a caption longer than the buffer is truncated, not refused" {
    var edits: DirectEdits = .{};
    // `**` is gone from the language on this Zig; build the long string with
    // `@splat` into an array and pass a slice of it.
    const long: [DirectEdits.caption_bytes + 40]u8 = @splat('x');
    edits.note(&long);
    try std.testing.expectEqual(DirectEdits.caption_bytes, edits.get(0).?.len);
}
