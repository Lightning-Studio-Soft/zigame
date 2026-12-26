//! **The editing commands**: the direct-edit checkpoints, camera bookmarks, framing, select
//! all, delete, duplicate, drop to the ground, save, undo and redo.
//!
//! Methods of `PreviewPane`, re-declared on it (`preview_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const dvui = @import("dvui");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const edit_trail_ops = @import("../ops/edit_trail_ops.zig");
const checkpoint_ops = @import("../ops/checkpoint_ops.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const gizmo_mod = @import("gizmo.zig");
const editor_settings = @import("../project/editor_settings.zig");
const camera_sheet_mod = @import("camera_sheet.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const context_mod = @import("context.zig");
const Context = context_mod.Context;
const log = @import("../util/log.zig").scoped(.preview);
const notice_bytes: usize = context_mod.DirectEdits.caption_bytes;
const preview_pane = @import("preview_pane.zig");
const PreviewPane = preview_pane.PreviewPane;
const scene_path_bytes = preview_pane.scene_path_bytes;
const savedNotice = preview_pane.savedNotice;
const sceneBounds = preview_pane.sceneBounds;
const framingPitch = preview_pane.framingPitch;
const historyActionCaption = preview_pane.historyActionCaption;
const commitDirectEdit = preview_pane.commitDirectEdit;

/// One direct edit, told three ways: the status strip's note, the three
/// lines the agent's turn context carries, and — while the scene is
/// stopped — one `.direct_edit` checkpoint `Ctrl+Z` can revert. Every verb
/// in the editor that changes the scene by hand ends here, so "what did I
/// just do" is answered in the same words everywhere.
///
/// Playing, there is no checkpoint: the world is a snapshot Stop throws
/// away, and what was tuned is offered back by the Keep card instead.
pub fn recordDirectEdit(self: *PreviewPane, caption: []const u8) void {
    self.recordDirectEditKeyed(caption, 0);
}

/// The same, with the identity that makes repeats of ONE edit coalesce: a
/// slider dragged for a second, or a lane retyped twice, is one checkpoint
/// carrying the last value rather than "3 edits"
/// (`inspect_drawer.fieldEditKey`).
pub fn recordDirectEditKeyed(self: *PreviewPane, caption: []const u8, key: u64) void {
    if (caption.len == 0) return;
    self.direct_edits.note(caption);
    // On the copy's edit trail, which the agent hears on its next call
    // (docs/HISTORY.md → "The edit trail"); a field write recorded just
    // before under the same key gains this caption rather than a new entry.
    edit_trail_ops.recordPerson(self.scene.session, .{ .caption = caption, .key = key });
    self.setNotice(caption);
    // ⚠ NEVER on the frame that made the edit. A `.direct_edit` checkpoint
    // is three git processes — 131 ms at its fastest, 193 ms on average
    // (the ops stream measured it) — and a person adding five cubes from
    // the palette would feel every one of them. The edit is already in the
    // world; the commit follows once the burst stops (`flushCheckpoint`),
    // and the status strip says "saving…" until it has.
    if (self.scene.session.play_state != .stopped) return;
    self.pending.add(caption, key, self.now);
}

/// **An action that is already in the history**: an undo, a redo, the Keep
/// card. The strip says it and the agent's context ring remembers it — but
/// nothing is committed, because the op made its own commit.
///
/// The ring is how "what did I just do" is answered without a tool call,
/// and it used to hold only the edits that MADE history, never the ones
/// that moved through it: a person who undid three things and redid one
/// asked the agent what happened and the agent could see none of it.
pub fn recordHistoryAction(self: *PreviewPane, caption: []const u8) void {
    if (caption.len == 0) return;
    self.direct_edits.note(caption);
    edit_trail_ops.recordPerson(self.scene.session, .{ .caption = caption, .kind = .history });
    self.setNotice(caption);
}

/// Commit whatever the pending burst holds, as ONE checkpoint. Called from
/// the frame loop after `checkpoint_quiet_seconds` of quiet, and eagerly by
/// anything that must not see a half-written history: Play, `Ctrl+S`, undo,
/// redo and every history card.
pub fn flushCheckpoint(self: *PreviewPane) void {
    var buffer: [notice_bytes]u8 = undefined;
    const caption = self.pending.take(&buffer) orelse return;
    self.checkpoint(caption);
}

/// The burst's checkpoint once the editor's window is gone; the scene is in its
/// file already (`closing_question.zig`).
pub fn commitLastEdit(self: *PreviewPane) void {
    var buffer: [notice_bytes]u8 = undefined;
    const caption = self.pending.take(&buffer) orelse return;
    const session = self.scene.session;
    const result = checkpoint_ops.commitFiles(session, self.allocator, .{ .summary = caption, .kind = .direct_edit }, "") catch |err| {
        log.err("checkpoint: {s}", .{@errorName(err)});
        return;
    };
    Session.freeCheckpointResult(self.allocator, result);
}

pub fn checkpoint(self: *PreviewPane, caption: []const u8) void {
    commitDirectEdit(self.scene.session, self.allocator, caption);
}

/// **`Ctrl+N`**: the editor camera jumps to saved view N, and the preview
/// shows the editor camera (a view recalled behind the game camera would
/// look like the key did nothing).
pub fn recallBookmark(self: *PreviewPane, slot: u8) void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    var buffer: [notice_bytes]u8 = undefined;
    const list = camera_sheet_mod.readList(self.scene.session, arena.allocator()) catch {
        self.setNotice("The saved camera views could not be read");
        return;
    };
    const bookmark = list.atSlot(slot) orelse {
        self.setNotice(std.fmt.bufPrint(&buffer, "No camera view {d} yet: Ctrl+Shift+{d} saves this one", .{ slot, slot }) catch "No camera view there yet");
        return;
    };
    camera_sheet_mod.applyTo(bookmark, &self.scene.editor_camera);
    self.scene.active_camera = .editor;
    self.still_revision +%= 1;
    self.setNotice(std.fmt.bufPrint(&buffer, "Camera view {d}: {s}", .{ slot, bookmark.name }) catch "Camera view");
}

/// **`Ctrl+Shift+N`** (and the sheet's save buttons): the view on screen
/// becomes saved view N — its name kept when it had one, `View N` when it
/// did not — through `set_camera_bookmark`, as one direct edit.
pub fn saveBookmark(self: *PreviewPane, slot: u8) void {
    const camera = camera_sheet_mod.viewCamera(&self.scene);
    var request: [320]u8 = undefined;
    const json = camera_sheet_mod.requestJson(&request, slot, camera) orelse return;
    var buffer: [notice_bytes]u8 = undefined;
    self.scene.session.ops().setCameraBookmark(json) catch {
        self.setNotice(std.fmt.bufPrint(&buffer, "Camera view {d} could not be saved", .{slot}) catch "The view could not be saved");
        return;
    };
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const list = camera_sheet_mod.readList(self.scene.session, arena.allocator()) catch editor_settings.List{};
    const name = if (list.atSlot(slot)) |saved| saved.name else "";
    self.recordDirectEdit(std.fmt.bufPrint(&buffer, "Saved the view as camera view {d}: {s}", .{ slot, name }) catch "Saved the camera view");
    if (self.camera_sheet.open) self.camera_sheet.refresh(self.scene.session, self.allocator);
}

/// **``Ctrl+` ``**: the status strip's `logs` toggle. Closing it drops the
/// per-system table the perf line asked for, as the button does.
pub fn toggleLogs(self: *PreviewPane) void {
    self.show_logs = !self.show_logs;
    self.log_view = .all;
    if (!self.show_logs) self.show_perf_table = false;
}

pub fn setGizmoMode(self: *PreviewPane, mode: gizmo_mod.Mode, caption: []const u8) void {
    self.gizmo.setMode(mode);
    self.setNotice(caption);
}

/// `F`: fit the selection's bounding sphere. With nothing selected it frames
/// the scene, which is what someone pressing it expects.
pub fn frameSelection(self: *PreviewPane) void {
    const selection = &self.drawer.state.selection;
    if (selection.isEmpty()) return self.frameScene();
    const bounds = self.boundsOf(selection.slice()) orelse return self.frameScene();
    self.frameBounds(bounds);
    self.setNotice("Framed the selection");
}

/// Frame a sphere **into the part of the pane you can see**. The drawer
/// covers the right edge rather than resizing the pane, so a plain
/// `frameSphere` centres what you asked for behind it: the camera is pulled
/// back by how much of the picture is hidden and then panned left by half
/// that, which puts the object in the middle of what is left.
pub fn frameBounds(self: *PreviewPane, bounds: Bounds) void {
    const hidden = self.hiddenWidth();
    const rect = self.content_rect;
    const visible: f32 = if (rect) |live| @max(live.w - hidden, 1) else 1;
    const fit: f32 = if (rect) |live| std.math.clamp(live.w / visible, 1, 2) else 1;
    self.scene.editor_camera.frameSphere(bounds.center, bounds.radius * fit);
    if (hidden <= 0) return;
    const live = rect orelse return;
    const view = self.gizmoView(live);
    // `panScreen` moves the CAMERA, so the picture goes the other way: a
    // negative dx walks the object left, out from under the drawer.
    self.scene.editor_camera.panScreen(-hidden * 0.5, 0, view.worldPerPixel(bounds.center));
}

/// How many physical pixels of the pane the drawer is covering right now.
pub fn hiddenWidth(self: *const PreviewPane) f32 {
    const rect = self.content_rect orelse return 0;
    return @min(self.drawer.coverWidth() * dvui.windowNaturalScale(), @max(rect.w - 1, 0));
}

/// Frame one entity — what a double click in the scene tree (and its row
/// menu's Frame) asks for, answered by the same `F` path.
pub fn frameEntity(self: *PreviewPane, entity: api.Entity) void {
    const bounds = self.boundsOf(&.{entity}) orelse return;
    self.frameBounds(bounds);
    var buffer: [notice_bytes]u8 = undefined;
    const name = self.scene.session.world.getName(entity) orelse "the entity";
    self.setNotice(std.fmt.bufPrint(&buffer, "Framed {s}", .{name}) catch "Framed");
}

/// `Home`: fit **what the scene is made of** — and look at it from above
/// the horizon.
///
/// Two things were wrong and both were about the ground. `boundsOf` takes
/// the centroid of every pick sphere and then the farthest surface from it,
/// and the sandbox's `Ground` is a 10 m `plane` whose sphere is 7.07 m
/// across: three crates a metre apart were framed as if they were an
/// eight-metre object, from three times as far back as they needed
/// (`sceneBounds` unions the real boxes instead, and leaves the ground out
/// when there is anything else to look at). And the fly camera keeps
/// whatever direction it was pointing, which after a session of dragging
/// gizmos is usually level with the floor — so `Home` answered with the
/// scene edge-on, a stripe of ground across the middle
/// (`framingPitch` tips it down 30° when it is within a few degrees of the
/// ground plane, and leaves any deliberate angle alone).
pub fn frameScene(self: *PreviewPane) void {
    const bounds = sceneBounds(&self.scene.session.world) orelse return;
    self.scene.editor_camera.pitch = framingPitch(self.scene.editor_camera.pitch);
    self.frameBounds(bounds);
    self.setNotice("Framed the scene");
}

pub const Bounds = struct { center: math.Vec, radius: f32 };

/// A sphere around every pickable entity in `entities`: the centroid of
/// their pick spheres, then the farthest surface from it. Null when none of
/// them has one (an empty scene, or a selection of lights).
pub fn boundsOf(self: *PreviewPane, entities: []const api.Entity) ?Bounds {
    const world = &self.scene.session.world;
    var total = math.vec3(0, 0, 0);
    var count: usize = 0;
    for (entities) |entity| {
        const sphere = inspect_drawer.entitySphere(world, entity) orelse continue;
        total += sphere.center;
        count += 1;
    }
    if (count == 0) return null;
    const center = total / math.splat3(@floatFromInt(count));
    var radius: f32 = 0.25;
    for (entities) |entity| {
        const sphere = inspect_drawer.entitySphere(world, entity) orelse continue;
        radius = @max(radius, math.length3(sphere.center - center)[0] + sphere.radius);
    }
    return .{ .center = center, .radius = radius };
}

/// `Ctrl+A`: every entity picking can reach — the drawn ones. Lights and
/// cameras stay out, exactly as they do for a click.
pub fn selectAllPickable(self: *PreviewPane) void {
    const world = &self.scene.session.world;
    const selection = &self.drawer.state.selection;
    selection.clear();
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        const sphere = inspect_drawer.entitySphere(world, entity) orelse continue;
        if (sphere.ground) continue;
        selection.add(entity);
    }
    if (!selection.isEmpty()) selection.primary_index = 0;
    var buffer: [notice_bytes]u8 = undefined;
    self.setNotice(std.fmt.bufPrint(&buffer, "Selected {d}", .{selection.count()}) catch "Selected");
}

/// `Delete`: destroy the whole selection, then one checkpoint.
pub fn deleteSelection(self: *PreviewPane, ctx: *Context) void {
    _ = ctx;
    // The world change AND the caption are the drawer's: it deletes the
    // selection and everything under it, deepest first
    // (`scene/hierarchy.subtree`), and writes down "Deleted 3 entities"
    // whether the verb came from this key or from a row menu. `draw`
    // drains it into `recordDirectEdit` at the end of the frame.
    self.drawer.deleteSelection(self.scene.session);
}

/// `Ctrl+D`: `ops.duplicate` — the same door the CLI's `zigame scene
/// duplicate` and the agent's tool use, so a copy made with the mouse and
/// one made with a sentence are the same operation. The copies replace the
/// selection, which is what makes "duplicate five times in a row" work.
pub fn duplicateSelection(self: *PreviewPane) void {
    // The world change and the caption are both the drawer's, so a copy
    // made with Ctrl+D and one made from the tree's row menu are one
    // behaviour (`draw` drains the caption into `recordDirectEdit`).
    self.drawer.duplicateSelection(self.scene.session);
}

/// `End`: drop each selected entity straight down until its lowest point
/// rests on the first surface below it.
///
/// ⚠ It does NOT use the picker's bounding spheres. The sandbox's `Ground`
/// is a `plane` whose sphere is 7.07 m across and centred on the origin, so
/// a crate standing on it starts inside that sphere and `raySphere` answers
/// with the sphere's UNDERSIDE — `End` put the crate 6 m under the floor
/// (gate run 2026-09-04). `inspect_drawer.dropToSurface` tests each mesh as
/// the shape it is, casts from the caster's own bottom, ignores anything it
/// is already inside, and refuses to move anything further than
/// `inspect_drawer.max_drop`.
pub fn dropSelection(self: *PreviewPane) void {
    const selection = &self.drawer.state.selection;
    // A key that answers with nothing on screen reads as a dead key: the
    // gate run spent four captures deciding whether `End` was bound at all.
    if (selection.isEmpty()) return self.setNotice("Nothing is selected to drop");
    const world = &self.scene.session.world;
    var dropped: usize = 0;
    var resting: usize = 0;
    for (selection.slice()) |entity| {
        switch (inspect_drawer.dropToSurface(world, entity, selection.slice())) {
            .nothing => {},
            .resting => resting += 1,
            .fall => |distance| {
                const transform = world.getComponent(entity, Transform) orelse continue;
                var next = transform.*;
                // The drop is measured in WORLD space, so the metres come
                // off the world position and the LOCAL one is what gets
                // written — otherwise dropping a crate inside a rotated
                // `Pile` moved it along the parent's Y, not the ground's.
                var wanted = world_matrices.transformOf(world, entity);
                wanted.position = wanted.position - math.vec3(0, distance, 0);
                next.position = world_matrices.localOf(world, entity, wanted).position;
                self.writeTransform(entity, next, .{ .position = true });
                dropped += 1;
            },
        }
    }
    if (dropped == 0) {
        if (resting > 0) return self.setNotice("Already resting on the surface below");
        return self.setNotice("Nothing below the selection to land on");
    }
    var buffer: [notice_bytes]u8 = undefined;
    const caption = std.fmt.bufPrint(&buffer, "Dropped {d} onto the surface below", .{dropped}) catch "Dropped the selection";
    self.recordDirectEdit(caption);
}

/// `Ctrl+S`: the same `save_scene` op the agent and the CLI call.
///
/// ⚠ The path goes in as **our own copy**. `Session.scene_path` is the
/// session's buffer, and `ops.saveScene` re-remembers whatever it is given;
/// handing it back its own allocation freed the slice out from under this
/// function (and under the op's own log line) — `Ctrl+S` segfaulted, or the
/// strip said `Saved UUUU…` (gate run 2026-09-04).
pub fn saveScene(self: *PreviewPane) void {
    // Anything that reads or rewrites the history sees a settled one.
    self.flushCheckpoint();
    const open = self.scene.session.scene_path orelse {
        self.setNotice("No scene file open");
        return;
    };
    var path_buffer: [scene_path_bytes]u8 = undefined;
    if (open.len > path_buffer.len) {
        self.setNotice("Save failed (the scene path is too long)");
        return;
    }
    const path = path_buffer[0..open.len];
    @memcpy(path, open);
    self.scene.session.ops().saveScene(path) catch |err| {
        log.err("save: {s}", .{@errorName(err)});
        self.setNotice("Save failed (see the log drawer)");
        return;
    };
    var buffer: [notice_bytes]u8 = undefined;
    self.setNotice(savedNotice(&buffer, path));
}

/// `Ctrl+Z`: exactly what the chat pane's Undo button calls, so the key and
/// the click are one behaviour.
pub fn undo(self: *PreviewPane) void {
    // Undo the edit that was just made, not the one before it.
    self.flushCheckpoint();
    const result = self.scene.session.undoLastCheckpoint(self.allocator) catch |err| {
        self.setNotice(switch (err) {
            error.NotAnAgentCheckpoint => "Nothing to undo",
            error.FileInTheWay => "A new file is in the way: move it or make a checkpoint, then undo (see the log drawer)",
            error.GitFailed => "Undo failed (see the log drawer)",
            else => "Undo failed",
        });
        return;
    };
    defer Session.freeUndoResult(self.allocator, result);
    // `caption()` peels whichever prefix git wrote — `agent: `, `edit: `,
    // and the `Revert "`/`Reapply "` wrappers around them — so the strip
    // says what MOVED rather than what the commit is called.
    var buffer: [notice_bytes]u8 = undefined;
    self.recordHistoryAction(historyActionCaption(&buffer, "Undid", result.caption()));
    noteAside(self, result.aside.names);
}

/// The strip is a short line, with the names at its end: /history has the rest.
fn noteAside(self: *PreviewPane, names: []const u8) void {
    if (names.len == 0) return;
    var buffer: [notice_bytes * 2]u8 = undefined;
    self.setNotice(std.fmt.bufPrint(&buffer, "Kept aside, in no checkpoint (see /history): {s}", .{names}) catch "Files that are in no checkpoint are kept aside: see /history");
}

/// `Ctrl+Y` / `Ctrl+Shift+Z`: `Session.redoLastUndo`, the inverse of the
/// key above. Both refusals it can give are things a person can act on, so
/// both are said in words rather than logged.
pub fn redo(self: *PreviewPane) void {
    self.flushCheckpoint();
    const result = self.scene.session.redoLastUndo(self.allocator) catch |err| {
        self.setNotice(switch (err) {
            error.NotAnUndo => "Nothing to redo",
            error.WorkingTreeDirty => "Save or undo your edits first, then redo",
            error.FileInTheWay => "A new file is in the way: move it away, then redo (see the log drawer)",
            error.GitFailed => "Redo failed (see the log drawer)",
            else => "Redo failed",
        });
        return;
    };
    defer Session.freeRedoResult(self.allocator, result);
    var buffer: [notice_bytes]u8 = undefined;
    self.recordHistoryAction(historyActionCaption(&buffer, "Redid", result.caption()));
    noteAside(self, result.aside.names);
}
