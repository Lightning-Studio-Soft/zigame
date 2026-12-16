//! **What a person tuned while the scene was playing**.
//!
//! Stop restores the world from the play snapshot exactly as it always has, so
//! anything tuned while the game ran — a slider in the drawer, a gizmo drag, a
//! component added or taken off — is gone unless it was written down. This is
//! where it is written down: `Session.play_changes`, one fixed-capacity list
//! per play session. The editor records into it (the drawer and the gizmo are
//! the only writers: a script's own writes are the game, not a person's
//! tuning), and three ops read and settle it — `list_play_changes`,
//! `keep_play_changes` (re-apply the list to the stopped scene as ONE `edit:`
//! checkpoint) and `discard_play_changes`.
//!
//! It lives in the core tier, beside the ops, because Keep is an op: the chat
//! pane's Keep card, the MCP tool and a test all reach the same list through
//! the same function. `editor/context.zig` re-exports the types under their
//! old names.
//!
//! Repeats coalesce: a slider dragged for three seconds, or a gizmo writing a
//! `Transform` every frame, is ONE entry, replaced in place, keyed by the
//! entity, the component and the first field name in the update. Two different
//! fields of the same component stay two entries, so neither is lost.
const std = @import("std");

pub const Entity = @import("../ecs/sparse_set.zig").Entity;

/// What a recorded play-mode edit does when it is re-applied: write some
/// fields of a component (`ops.setComponent`), or take the component off the
/// entity (`ops.removeComponent` — the drawer's `×`).
pub const PlayEditKind = enum { set, remove };

/// One component change made while the scene was playing.
pub const PlayEdit = struct {
    /// Longest component name kept.
    pub const name_bytes: usize = 40;
    /// Longest partial update kept. A `Transform` write (three vectors) is ~110
    /// bytes; anything past this is dropped rather than truncated, because half
    /// a JSON object is not a smaller edit, it is a broken one.
    pub const json_bytes: usize = 256;

    entity: Entity = 0,
    kind: PlayEditKind = .set,
    component: [name_bytes]u8 = @splat(0),
    component_len: usize = 0,
    fields_json: [json_bytes]u8 = @splat(0),
    json_len: usize = 0,

    /// The component's registered name ("RigidBody").
    pub fn componentName(self: *const PlayEdit) []const u8 {
        return self.component[0..self.component_len];
    }

    /// The partial update `set_component` takes; "" for a removal.
    pub fn json(self: *const PlayEdit) []const u8 {
        return self.fields_json[0..self.json_len];
    }
};

/// Everything a person changed while the scene was playing, in order.
pub const PlayEditLog = struct {
    /// Distinct (entity, component, field) edits kept in one play session.
    pub const capacity: usize = 64;

    entries: [capacity]PlayEdit = @splat(.{}),
    len: usize = 0,
    /// More distinct edits were made than `capacity` held; the extra ones were
    /// applied to the live world (they always are) but are not in this list.
    overflowed: bool = false,
    /// **Which scene the edits were made in** (`sceneKey` of its path), so a
    /// load of ANOTHER scene forgets them rather than offering to apply level
    /// one's entity ids to level two (`Session.loadSceneFile`). 0 is "none
    /// yet".
    scene: u64 = 0,

    pub fn count(self: *const PlayEditLog) usize {
        return self.len;
    }

    pub fn isEmpty(self: *const PlayEditLog) bool {
        return self.len == 0;
    }

    pub fn slice(self: *const PlayEditLog) []const PlayEdit {
        return self.entries[0..self.len];
    }

    /// Forget every entry. The scene it was made in is kept: a cleared list is
    /// still the list of that play session.
    pub fn clear(self: *PlayEditLog) void {
        self.len = 0;
        self.overflowed = false;
    }

    /// Record (or replace) one write. Silently ignores a component name or a
    /// JSON body too large to keep — the edit still reached the live world, it
    /// simply cannot be offered back.
    pub fn record(self: *PlayEditLog, entity: Entity, component: []const u8, fields_json: []const u8) void {
        if (component.len > PlayEdit.name_bytes or fields_json.len > PlayEdit.json_bytes) return;
        const key = firstJsonKey(fields_json);
        for (self.entries[0..self.len]) |*entry| {
            if (entry.entity != entity) continue;
            if (entry.kind != .set) continue;
            if (!std.mem.eql(u8, entry.componentName(), component)) continue;
            if (!std.mem.eql(u8, firstJsonKey(entry.json()), key)) continue;
            writeEdit(entry, entity, .set, component, fields_json);
            return;
        }
        if (self.len == capacity) {
            self.overflowed = true;
            return;
        }
        writeEdit(&self.entries[self.len], entity, .set, component, fields_json);
        self.len += 1;
    }

    /// Record a component **taken off** an entity while playing (the drawer's
    /// `×`). Every earlier write to the same component is dropped first: the
    /// component is gone, so re-applying a field of it on Keep would put it
    /// back with defaults and then remove it — two edits that describe a state
    /// nobody asked for. The removal is what happened, and it is what is kept.
    pub fn recordRemoval(self: *PlayEditLog, entity: Entity, component: []const u8) void {
        if (component.len > PlayEdit.name_bytes) return;
        self.forget(entity, component);
        if (self.len == capacity) {
            self.overflowed = true;
            return;
        }
        writeEdit(&self.entries[self.len], entity, .remove, component, "");
        self.len += 1;
    }

    /// Drop every entry about (entity, component), keeping the order of the rest.
    fn forget(self: *PlayEditLog, entity: Entity, component: []const u8) void {
        var index: usize = 0;
        while (index < self.len) {
            const entry = &self.entries[index];
            if (entry.entity != entity or !std.mem.eql(u8, entry.componentName(), component)) {
                index += 1;
                continue;
            }
            var cursor = index;
            while (cursor + 1 < self.len) : (cursor += 1) self.entries[cursor] = self.entries[cursor + 1];
            self.len -= 1;
        }
    }
};

/// **The identity of a scene path**, for `PlayEditLog.scene`: an FNV-1a hash
/// of the project-relative path, never 0 (which means "no scene"). A hash
/// rather than a copy so the log stays a fixed-size value with no allocation.
pub fn sceneKey(path: ?[]const u8) u64 {
    const text = path orelse return 0;
    const key = std.hash.Fnv1a_64.hash(text);
    return if (key == 0) 1 else key;
}

fn writeEdit(entry: *PlayEdit, entity: Entity, kind: PlayEditKind, component: []const u8, fields_json: []const u8) void {
    entry.entity = entity;
    entry.kind = kind;
    @memcpy(entry.component[0..component.len], component);
    entry.component_len = component.len;
    @memcpy(entry.fields_json[0..fields_json.len], fields_json);
    entry.json_len = fields_json.len;
}

/// The first key of a flat JSON object (`{"position": …}` → `position`), or ""
/// when there is none. Not a parser: the drawer and the gizmo both build these
/// objects with the engine's own serializer, so the first quoted run after the
/// opening brace IS the first key.
fn firstJsonKey(text: []const u8) []const u8 {
    const open = std.mem.indexOfScalar(u8, text, '"') orelse return "";
    const rest = text[open + 1 ..];
    const close = std.mem.indexOfScalar(u8, rest, '"') orelse return "";
    return rest[0..close];
}

test {
    _ = @import("play_changes_tests.zig");
}
