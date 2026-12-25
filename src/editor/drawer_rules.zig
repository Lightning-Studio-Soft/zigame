//! The add palette and the scene tree's row rules (pure): what the `+` button
//! offers and the JSON each entry spawns; what a plain / Shift / Ctrl click on a
//! tree row does to the selection; which of a dragged set may legally land under
//! a row; what the Delete button says and when it is armed. All unit-tested
//! without a frame. Re-exported by `inspect_drawer.zig`.

const std = @import("std");
const math = @import("../math/vec.zig");
const api = @import("../ops/api.zig");
const world_mod = @import("../ecs/world.zig");
const scene_tree = @import("scene_tree.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const context_mod = @import("context.zig");
const Selection = context_mod.Selection;
const World = world_mod.World;
const Entity = api.Entity;
const Vec = math.Vec;
const SceneTree = scene_tree.SceneTree;

const inspect_drawer = @import("inspect_drawer.zig");
const delete_arm_seconds = inspect_drawer.delete_arm_seconds;

// ─── 2b. The add palette ────────────────────────────────────────────────────

/// What the `+` button offers (the plan "Add, duplicate, delete,
/// focus"). Each entry is **one `ops.spawn`** with the sandbox template's own
/// values, so what a click makes is exactly what the agent, the CLI and a
/// hand-written scene file make.
pub const PaletteKind = enum {
    empty,
    cube,
    sphere,
    plane,
    sun,
    point_light,
    camera,
    sprite,
    label,
    effect,
    particles,
    sound,
    screen,
    panel,
    text,
    button,
    bar,
    image,
    save_slots,
    continue_button,
    level_select,
    volume_setting,
    fullscreen_setting,
    credits,
};

/// One starter object.
pub const PaletteEntry = struct {
    kind: PaletteKind,
    /// What the button says.
    title: []const u8,
    /// One line under it, so a non-developer knows what they are about to get.
    hint: []const u8,
    /// The words people use for it that its title and hint lack: what the search
    /// over the palette reads besides them.
    also: []const u8,
    /// The name the entity is spawned with, made unique against the scene by
    /// `hierarchy.uniqueName`.
    base_name: []const u8,
    /// Extra `Transform` fields, written straight after `position`.
    transform_json: []const u8 = "",
    /// The components besides `Transform`, e.g. `"MeshRenderer":{…}`.
    components_json: []const u8 = "",
    screen_space: bool = false,
};

/// The palette, in the order the roadmap lists it.
///
/// A new camera spawns **inactive**: a second active camera would silently take
/// over the game view, and "why is my game looking at the wrong place" is a much
/// worse first minute than ticking Active in the drawer.
pub const palette = [_]PaletteEntry{
    .{ .kind = .empty, .also = "group folder parent", .title = "Empty", .hint = "A group to parent things under", .base_name = "Empty" },
    .{
        .kind = .cube,
        .also = "block shape mesh",
        .title = "Cube",
        .hint = "1 m box",
        .base_name = "Cube",
        .components_json = "\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"blue\"}",
    },
    .{
        .kind = .sphere,
        .also = "shape mesh",
        .title = "Sphere",
        .hint = "0.5 m ball",
        .base_name = "Sphere",
        .components_json = "\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"orange\"}",
    },
    .{
        .kind = .plane,
        .also = "ground shape mesh",
        .title = "Plane",
        .hint = "10 m floor",
        .base_name = "Ground",
        .components_json = "\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"ground\",\"cast_shadows\":false}",
    },
    .{
        .kind = .sun,
        .also = "daylight",
        .title = "Sun",
        .hint = "Directional light, angled like the templates",
        .base_name = "Sun",
        .transform_json = ",\"rotation\":[-0.38268343,0,0,0.9238795]",
        .components_json = "\"Light\":{\"kind\":\"directional\",\"color\":[1,0.96,0.9,1],\"intensity\":2,\"cast_shadows\":true}",
    },
    .{
        .kind = .point_light,
        .also = "bulb torch",
        .title = "Point light",
        .hint = "A lamp, 10 m of range",
        .base_name = "Light",
        .components_json = "\"Light\":{\"kind\":\"point\",\"color\":[1,0.95,0.85,1],\"intensity\":5,\"range\":10,\"cast_shadows\":true}",
    },
    .{
        .kind = .camera,
        .also = "view",
        .title = "Camera",
        .hint = "Spawns inactive so it cannot steal the view",
        .base_name = "Camera",
        .components_json = "\"Camera\":{\"mode\":\"perspective\",\"fov\":50,\"near\":0.1,\"far\":1000,\"active\":false}",
    },
    .{
        .kind = .sprite,
        .also = "picture image 2d",
        .title = "Sprite",
        .hint = "A 1 m quad; drop a PNG on it later",
        .base_name = "Sprite",
        .components_json = "\"Sprite\":{}",
    },
    .{
        .kind = .label,
        .also = "hud words",
        .title = "Label",
        .hint = "One line of screen text",
        .base_name = "Label",
        .components_json = "\"Label\":{\"text\":\"Label\",\"size\":28,\"anchor\":\"top_left\",\"offset\":[24,24]}",
    },
    .{
        .kind = .effect,
        .also = "effects vfx magic explosion sparks",
        .title = "Effect",
        .hint = "A fire to start with: pick smoke, a hit or a spell",
        .base_name = "Effect",
        .components_json = "\"Effect\":{\"effect\":\"fire\"}",
    },
    .{
        .kind = .particles,
        .also = "emitter dust rain snow",
        .title = "Particles",
        .hint = "An emitter with the default burst",
        .base_name = "Particles",
        .components_json = "\"ParticleEmitter\":{}",
    },
    .{
        .kind = .sound,
        .also = "audio music noise",
        .title = "Sound",
        .hint = "An AudioSource waiting for a clip",
        .base_name = "Sound",
        .components_json = "\"AudioSource\":{}",
    },
    .{ .kind = .screen, .also = "page", .title = "Screen", .hint = "A root for a menu or HUD", .base_name = "Screen", .screen_space = true, .components_json = "\"Screen\":{\"name\":\"screen\"}" },
    .{ .kind = .panel, .also = "box container", .title = "Panel", .hint = "A background or a row of widgets", .base_name = "Panel", .screen_space = true, .components_json = "\"Panel\":{\"size\":[480,320],\"width_mode\":\"pixels\",\"height_mode\":\"pixels\"}" },
    .{ .kind = .text, .also = "label", .title = "Text", .hint = "Wrapping words, variables or translations", .base_name = "Text", .screen_space = true, .components_json = "\"Text\":{\"text\":\"Text\",\"size\":[320,64],\"width_mode\":\"pixels\",\"height_mode\":\"pixels\"}" },
    .{ .kind = .button, .also = "click press", .title = "Button", .hint = "A label and a reaction when pressed", .base_name = "Button", .screen_space = true, .components_json = "\"Button\":{\"label\":\"Button\",\"size\":[260,56]}" },
    .{ .kind = .bar, .also = "life", .title = "Bar", .hint = "Health or progress bound to a value", .base_name = "Bar", .screen_space = true, .components_json = "\"Bar\":{}" },
    .{ .kind = .image, .also = "picture logo", .title = "Image", .hint = "A texture placed on the screen", .base_name = "Image", .screen_space = true, .components_json = "\"Image\":{}" },
    // The slot picker (docs/UI.md -> "Saved games"): a pick loads the save and
    // closes the screen it is on; a `show_screen hud` row is the person's to add.
    .{ .kind = .save_slots, .also = "saved games", .title = "Save slots", .hint = "Every save, newest first: load or delete", .base_name = "Saves", .screen_space = true, .components_json = "\"SaveSlots\":{\"reactions\":[{\"on\":\"click\",\"do\":\"hide_screen\"}]}" },
    .{ .kind = .continue_button, .also = "load saved", .title = "Continue", .hint = "Loads the newest save; hidden until one exists", .base_name = "Continue", .screen_space = true, .components_json = "\"SaveSlots\":{\"mode\":\"latest\",\"row_text\":\"Continue\",\"size\":[260,0],\"reactions\":[{\"on\":\"click\",\"do\":\"hide_screen\"}]}" },
    // The finished game's widgets (docs/UI.md -> "The level select",
    // "Options", "Credits"): each fills itself in when its screen is shown.
    .{ .kind = .level_select, .also = "map", .title = "Level select", .hint = "The game's levels: open, locked, best times", .base_name = "Levels", .screen_space = true, .components_json = "\"LevelSelect\":{}" },
    .{ .kind = .volume_setting, .also = "sound audio option", .title = "Volume", .hint = "A volume the player sets, kept for them", .base_name = "Volume", .screen_space = true, .components_json = "\"Setting\":{\"setting\":\"volume.master\",\"label\":\"Volume\"}" },
    .{ .kind = .fullscreen_setting, .also = "window option", .title = "Full screen", .hint = "Full screen or a window, kept for the player", .base_name = "Fullscreen", .screen_space = true, .components_json = "\"Setting\":{\"setting\":\"fullscreen\",\"label\":\"Full screen\"}" },
    .{ .kind = .credits, .also = "authors thanks", .title = "Credits", .hint = "Every asset's author and licence, from credits.json", .base_name = "Credits", .screen_space = true, .components_json = "\"Credits\":{}" },
};

/// Room for the longest palette payload plus its `Transform`.
pub const palette_json_bytes = 512;

/// The `SpawnRequest.components_json` for one palette entry, with `placement`
/// (the gizmo stream's camera look point, once it has one) written into
/// `Transform.position`; null places it at the origin.
///
/// The whole payload is a plain JSON object, so the click and
/// `zigame scene spawn <name> '{…}'` differ in nothing but who typed it.
pub fn spawnJson(entry: PaletteEntry, placement: ?Vec, buffer: []u8) ![]const u8 {
    if (entry.screen_space) return std.fmt.bufPrint(buffer, "{{{s}}}", .{entry.components_json});
    const point = placement orelse math.vec3_zero;
    var writer: std.Io.Writer = .fixed(buffer);
    // `transform_json` opens with its own comma and lands inside the Transform
    // object, next to `position`.
    try writer.print("{{\"Transform\":{{\"position\":[{d},{d},{d}]{s}}}", .{
        point[0],
        point[1],
        point[2],
        entry.transform_json,
    });
    if (entry.components_json.len > 0) {
        try writer.writeAll(",");
        try writer.writeAll(entry.components_json);
    }
    try writer.writeAll("}");
    return writer.buffered();
}

/// Which modifier keys were down for a click on a tree row.
pub const ClickModifiers = struct {
    shift: bool = false,
    ctrl: bool = false,
};

/// What a click on a tree row does to the selection — the same three rules the
/// preview's picker follows, so "click, Shift-click, Ctrl-click" means one thing
/// in the whole editor:
///
/// - plain: replace the set with this entity, and start a range here;
/// - Ctrl: add it, or drop it if it was already in;
/// - Shift: take every visible row between the anchor and this one (and with no
///   anchor yet, behave like Ctrl-adding, so the first Shift-click is not a
///   surprise).
///
/// Returns the new range anchor. Pure: `InspectDrawer.selectFromRow` only turns
/// a dvui event into a `ClickModifiers`.
pub fn applyRowClick(
    tree: *const SceneTree,
    selection: *Selection,
    anchor: ?Entity,
    entity: Entity,
    mods: ClickModifiers,
) ?Entity {
    if (mods.ctrl) {
        selection.toggle(entity);
        return entity;
    }
    if (mods.shift) {
        const from = anchor orelse {
            selection.add(entity);
            return entity;
        };
        var buffer: [Selection.capacity]Entity = undefined;
        const count = tree.rangeBetween(from, entity, &buffer);
        selection.clear();
        selection.addMany(buffer[0..count]);
        // The row actually clicked is the primary, whichever end it is.
        selection.add(entity);
        // The anchor stays put, so dragging the shift-click back shrinks the
        // range instead of ratcheting it.
        return from;
    }
    selection.set(entity);
    return entity;
}

/// The eye's payload: a partial `set_component` on `MeshRenderer`, written the
/// way the engine's own serializer writes a bool so the drawer cannot invent a
/// format `applyComponentJson` does not parse.
pub fn visibleJson(visible_now: bool) []const u8 {
    return if (visible_now) "{\"visible\":true}" else "{\"visible\":false}";
}

/// Record one component write into the play-mode edit log — and only when the
/// scene is actually playing.
///
/// Stop restores the world from the play snapshot, so anything tuned while the
/// game ran is gone unless it was written down; the chat's **Keep** card
/// re-applies this list to the edit-mode scene as one checkpoint.
/// The gizmo records its drags the same way, into the
/// same log, so "I nudged the crate and turned the bounce down" comes back as
/// two changes on one card.
///
/// `.paused` counts as playing: pause freezes the tick, not the snapshot, so an
/// edit made while paused is lost at Stop exactly like one made while running.
///
/// A write goes in as a `set` entry (replayed as `ops.setComponent`) and a
/// component taken off with the header's `×` as a `remove` one (replayed as
/// `ops.removeComponent`) — `recordPlayRemoval` below. A set followed by a
/// remove of the same component leaves only the remove: the component is gone,
/// and putting it back with defaults just to delete it again is not what
/// happened (`context.PlayEditLog.recordRemoval`).
pub fn recordPlayEdit(
    play_log: ?*context_mod.PlayEditLog,
    play_state: api.PlayState,
    entity: Entity,
    component: []const u8,
    fields_json: []const u8,
) void {
    if (play_state == .stopped) return;
    const live = play_log orelse return;
    live.record(entity, component, fields_json);
}

/// The same, for a component **removed** while playing (the component header's
/// `×`). Kept beside `recordPlayEdit` so both call sites read alike.
pub fn recordPlayRemoval(
    play_log: ?*context_mod.PlayEditLog,
    play_state: api.PlayState,
    entity: Entity,
    component: []const u8,
) void {
    if (play_state == .stopped) return;
    const live = play_log orelse return;
    live.recordRemoval(entity, component);
}

/// Is the Delete button still armed? The first click arms it for
/// `delete_arm_seconds`; a second click inside that window destroys.
pub fn deleteArmed(now: f64, armed_at: f64) bool {
    return now - armed_at < delete_arm_seconds;
}

/// What the Delete button says: it deletes the whole selection, so it says how
/// many, and once armed it says so again rather than only turning red.
pub fn deleteCaption(buffer: []u8, count: usize, armed: bool) []const u8 {
    if (armed) {
        if (count == 1) return "Confirm delete";
        return std.fmt.bufPrint(buffer, "Confirm delete of {d}", .{count}) catch "Confirm delete";
    }
    if (count == 1) return "Delete entity";
    return std.fmt.bufPrint(buffer, "Delete {d} entities", .{count}) catch "Delete";
}

/// **Which row the tree's right-click menu acts on.** The row the pointer was
/// over when it opened, and then that row for as long as the menu is up: moving
/// the pointer over the rows behind an open menu must not retarget it, and a
/// menu opened over empty space below the last row has nothing to act on.
///
/// `current` is what was captured on a previous frame (null when the menu was
/// closed last frame), `hovered` the row under the pointer now.
pub fn rowMenuTarget(current: ?Entity, hovered: ?Entity) ?Entity {
    return current orelse hovered;
}

/// **When the tree scrolls itself to the selection.** `followed` is the primary
/// the tree last scrolled to, `primary` the one it holds now; a difference means
/// something outside the tree moved the selection — a palette add, a click in
/// the viewport, an undo, the agent — and the row has to be brought on screen.
/// Answers the entity to scroll to, or null for "nothing to do".
///
/// Clearing the selection is not a scroll (there is nowhere to go), and a click
/// on a row that is already visible costs nothing: `scrollToRow` only moves when
/// the row is off screen.
pub fn followTarget(followed: ?Entity, primary: ?Entity) ?Entity {
    const target = primary orelse return null;
    if (followed) |last| {
        if (last == target) return null;
    }
    return target;
}

/// Whether the tree may stop following the primary: the scroll area has
/// measured itself (`viewport_height` is real), and the offset it is ALREADY
/// showing is the one the row needs — i.e. last frame's write survived.
///
/// Until both hold, the follow is re-applied every frame. dvui forgets a scroll
/// area's data a frame after it stops drawing, so the frame a hidden list comes
/// back has no size and no virtual size and the container clamps any offset to
/// zero; a one-shot write lands exactly there and is lost.
pub fn followSettled(viewport_height: f32, showing: f32, wanted: f32) bool {
    return viewport_height > 1 and showing == wanted;
}

/// **Which row a drag is about to drop onto**, for the highlight: the row under
/// the pointer while a drag is under way, never the dragged row itself (dropping
/// something onto itself is the no-op `reparentTargets` already refuses), and
/// null when nothing is being dragged.
///
/// Only for the middle of a row. Over a row's top or bottom quarter the drop
/// goes BETWEEN rows and the gap gets an insertion line instead
/// (`scene_tree.dropLine`, painted by `paintDropLine`) — an order the scene
/// file keeps, as `"children"` / `"roots"` (docs/PROJECT_FORMAT.md).
pub fn dropTargetRow(source: ?Entity, hovered: ?Entity) ?Entity {
    const dragging = source orelse return null;
    const target = hovered orelse return null;
    if (target == dragging) return null;
    return target;
}

/// The palette's destination line: "under Pile" or "at the scene root".
pub fn paletteDestination(buffer: []u8, parent_name: []const u8) []const u8 {
    if (parent_name.len == 0) return "at the scene root";
    return std.fmt.bufPrint(buffer, "under {s}", .{parent_name}) catch "under the selection";
}

/// The tags on the palette's two destination radios.
pub const palette_under_tag = "palette.under";
pub const palette_at_root_tag = "palette.at_root";

/// The phrases the palette's destination row draws, left to right ("" for
/// none), for the selected entity's name (null: nothing selected).
///
/// With a selection the row is a CHOICE of two places, each said once — "under
/// Pile" and "at the scene root" — as two radios, and which one is chosen is
/// the radio's dot, not a second sentence. It used to be a destination line
/// plus a checkbox, and with the box ticked it read "at the scene root" beside
/// "at scene root" (live drive, 2026-09-24). `at_root` changes which radio is
/// on, never the words, so it is accepted and ignored here.
pub fn paletteRowPhrases(buffer: []u8, selected_name: ?[]const u8, at_root: bool) [2][]const u8 {
    _ = at_root;
    const name = selected_name orelse return .{ paletteDestination(buffer, ""), "" };
    return .{ paletteDestination(buffer, name), paletteDestination(buffer[0..0], "") };
}

/// Which of `moving` may legally become children of `target`, in order.
///
/// Dropped: the target itself, anything that is already the target's parent
/// (a no-op), and anything whose own subtree contains the target — that last one
/// is the cycle `World.setParent` would refuse anyway, and refusing it here is
/// how "drag Pile onto its own crate" quietly does nothing instead of logging an
/// error per entity. Writes into `out` (sized `moving.len`); returns the count.
pub fn reparentTargets(
    world: *const World,
    moving: []const Entity,
    target: ?Entity,
    out: []Entity,
) usize {
    var count: usize = 0;
    for (moving) |entity| {
        if (count == out.len) break;
        if (!world.isAlive(entity)) continue;
        if (target) |parent| {
            if (parent == entity) continue;
            if (hierarchy.isDescendant(world, entity, parent)) continue;
            if (world.getParent(entity) == parent) continue;
        } else if (world.getParent(entity) == null) {
            continue;
        }
        out[count] = entity;
        count += 1;
    }
    return count;
}

/// The row glyph for a palette entry, so the palette and the tree agree on what
/// a light or a camera looks like.
pub fn paletteIcon(kind: PaletteKind) scene_tree.IconKind {
    return switch (kind) {
        .empty => .empty,
        .cube, .sphere, .plane => .mesh,
        .sun, .point_light => .light,
        .camera => .camera,
        .sprite => .sprite,
        .label => .label,
        .effect, .particles => .particles,
        .sound => .audio,
        .screen, .panel, .text, .button, .bar, .image, .save_slots, .continue_button => .label,
        .level_select, .volume_setting, .fullscreen_setting, .credits => .label,
    };
}
