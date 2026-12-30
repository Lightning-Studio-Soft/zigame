//! **Direct manipulation on the picture**: the gizmo's frame, drag, finish and cancel
//! (`gizmo.zig` is its pure maths), a game screen's edit handles, the selection outline,
//! and the overlay lines the gizmo and the debug draw add over the picture.
//!
//! Methods of `PreviewPane`, re-declared on it (`preview_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const theme_dvui = @import("theme_dvui.zig");
const api = @import("../ops/api.zig");
const edit_trail = @import("../ops/edit_trail.zig");
const edit_trail_ops = @import("../ops/edit_trail_ops.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const gizmo_mod = @import("gizmo.zig");
const screen_edit = @import("screen_edit.zig");
const screen_layout = @import("../ui/layout.zig");
const editor_settings = @import("../project/editor_settings.zig");
const debug_draw = @import("../debug_draw/debug_draw.zig");
const debug_draw_file = @import("../project/debug_draw_file.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const context_mod = @import("context.zig");
const Context = context_mod.Context;
const log = @import("../util/log.zig").scoped(.preview);
const notice_bytes: usize = context_mod.DirectEdits.caption_bytes;
const preview_pane = @import("preview_pane.zig");
const PreviewPane = preview_pane.PreviewPane;
const Lanes = preview_pane.Lanes;
const applyDragToWorld = preview_pane.applyDragToWorld;
const writeTransformTo = preview_pane.writeTransformTo;

pub fn refreshScreenLayout(self: *PreviewPane) void {
    self.screen_nodes.clearRetainingCapacity();
    const session = self.scene.session;
    const rect = self.content_rect orelse return;
    if (session.play_state != .stopped or screen_layout.rootOf(&session.world) == null or rect.w < 1 or rect.h < 1) return;
    screen_layout.layout(self.allocator, &session.world, .{ .width = @intFromFloat(rect.w), .height = @intFromFloat(rect.h), .theme = &session.theme }, &self.screen_nodes) catch {
        self.screen_nodes.clearRetainingCapacity();
    };
}

pub fn beginScreenEdit(self: *PreviewPane, ctx: *Context, rect: dvui.Rect.Physical, pos: dvui.Point.Physical, mod: dvui.enums.Mod) void {
    const point: screen_edit.Point = .{ pos.x - rect.x, pos.y - rect.y };
    const nodes = self.screen_nodes.items;
    const session = self.scene.session;
    const scale = rect.h / screen_layout.reference_height;
    var resize = false;
    var picked = screen_edit.pick(nodes, point);
    if (self.drawer.state.selected()) |selected| {
        if (screen_edit.find(nodes, selected)) |index| {
            if (screen_layout.boxOf(&session.world, selected)) |box| {
                if (mod.alt()) {
                    const area = screen_edit.anchorArea(nodes, index, box, &session.theme, scale);
                    if (screen_edit.pickAnchor(area, point)) |anchor| {
                        if (self.writeScreenBox(selected, nodes[index].kind, screen_edit.reanchor(box, anchor, area, screen_edit.parentFlow(&session.world, nodes, index), scale))) self.recordDirectEdit("Changed widget anchor");
                        return;
                    }
                }
                resize = screen_edit.contains(screen_edit.resizeHandle(nodes[index].rect), point);
                if (resize) picked = selected;
            }
        }
    }
    if (!resize) self.handleClick(ctx, rect, pos, if (mod.shift()) .lshift else .none);
    const entity = picked orelse return;
    const index = screen_edit.find(nodes, entity) orelse return;
    const box = screen_layout.boxOf(&session.world, entity) orelse return;
    self.screen_drag = .{ .entity = entity, .kind = nodes[index].kind, .start = point, .box = box, .rect = nodes[index].rect, .parent = screen_edit.parentRect(nodes, index), .flow = screen_edit.parentFlow(&session.world, nodes, index), .scale = scale, .resizing = resize or self.gizmo.mode == .scale };
}

pub fn applyScreenDrag(self: *PreviewPane, point: screen_edit.Point) void {
    const drag = &(self.screen_drag orelse return);
    if (@abs(point[0] - drag.start[0]) < inspect_drawer.click_slop and @abs(point[1] - drag.start[1]) < inspect_drawer.click_slop and !drag.changed) return;
    const box = drag.update(point, self.snapping);
    if (self.writeScreenBox(drag.entity, drag.kind, box)) self.screen_drag.?.changed = true;
}

pub fn writeScreenBox(self: *PreviewPane, entity: api.Entity, kind: screen_layout.Kind, box: screen_layout.Box) bool {
    var buffer: [512]u8 = undefined;
    const json = screen_edit.fieldsJson(box, &buffer) catch return false;
    self.scene.session.ops().setComponent(.{ .entity = entity, .component = kind.componentName(), .fields_json = json }) catch |err| {
        self.setNotice(@errorName(err));
        return false;
    };
    self.still_revision +%= 1;
    return true;
}

pub fn drawScreenHandles(self: *PreviewPane, view: dvui.Rect.Physical) void {
    const clip = dvui.clip(view);
    defer dvui.clipSet(clip);
    const nodes = self.screen_nodes.items;
    const accent = ds.tokens.current.accent;
    if (self.snapping and self.screen_drag != null) {
        const spacing = @max(4, screen_edit.grid_step * view.h / screen_layout.reference_height);
        var x: f32 = 0;
        while (x < view.w) : (x += spacing) {
            const line: dvui.Rect.Physical = .{ .x = @round(view.x + x), .y = view.y, .w = 1, .h = view.h };
            line.fill(.{}, .{ .color = .{ .color = theme_dvui.overlayAccent(0.15) } });
        }
        var y: f32 = 0;
        while (y < view.h) : (y += spacing) {
            const line: dvui.Rect.Physical = .{ .x = view.x, .y = @round(view.y + y), .w = view.w, .h = 1 };
            line.fill(.{}, .{ .color = .{ .color = theme_dvui.overlayAccent(0.15) } });
        }
    }
    for (self.drawer.state.selection.slice()) |entity| {
        const index = screen_edit.find(nodes, entity) orelse continue;
        const node = nodes[index];
        const outline: dvui.Rect.Physical = .{ .x = view.x + node.rect.x, .y = view.y + node.rect.y, .w = node.rect.w, .h = node.rect.h };
        outline.stroke(.{}, .{ .thickness = 2, .color = .{ .color = accent }, .closed = true });
        const box = screen_layout.boxOf(&self.scene.session.world, entity) orelse continue;
        const grip = screen_edit.resizeHandle(node.rect);
        const handle: dvui.Rect.Physical = .{ .x = view.x + grip.x, .y = view.y + grip.y, .w = grip.w, .h = grip.h };
        handle.fill(.{}, .{ .color = .{ .color = accent } });
        const area = screen_edit.anchorArea(nodes, index, box, &self.scene.session.theme, view.h / screen_layout.reference_height);
        inline for (std.meta.tags(screen_layout.Anchor)) |anchor| {
            const point = screen_edit.anchorPoint(area, anchor);
            const mark: dvui.Rect.Physical = .{ .x = @round(view.x + point[0]) - 4, .y = @round(view.y + point[1]) - 4, .w = 8, .h = 8 };
            mark.stroke(.{}, .{ .thickness = if (anchor == box.anchor) 2 else 1, .color = .{ .color = if (anchor == box.anchor) accent else theme_dvui.overlayAccent(0.5) }, .closed = true });
        }
    }
}

/// A thin accent box around EVERY selected entity's on-screen bounds
/// (`inspect_drawer.projectEntity`: its box, or its pick sphere) — drawn every frame, unlike the
/// fading overlay bar, so the selection stays visible while the pointer
/// is elsewhere. The primary is drawn at full strength, the rest of a
/// multi-selection thinner and dimmer, so "which one does the drawer
/// edit" is readable without opening it.
pub fn drawSelectionOutline(self: *PreviewPane) void {
    const rect = self.content_rect orelse return;
    if (rect.w <= 1 or rect.h <= 1) return;
    if (self.screen_nodes.items.len > 0) return self.drawScreenHandles(rect);
    // Hidden with the gizmo while a capturing game screen is up
    // (`pictureBelongsToGame`); the selection itself is kept.
    if (self.pictureBelongsToGame()) return;
    const selection = &self.drawer.state.selection;
    if (selection.isEmpty()) return;
    const primary = selection.primary();
    const matrices = self.scene.cameraMatrices(rect.w / rect.h);
    const accent = ds.tokens.current.accent;
    // An outline is a projected box or sphere, so an entity half
    // off the left edge projects to a box that reaches past it — over the
    // chat pane, which is not this pane's to draw on (seen live). Clip to
    // the picture and restore, exactly as the drawer's own scroll does.
    const outer_clip = dvui.clip(rect);
    defer dvui.clipSet(outer_clip);
    for (selection.slice()) |entity| {
        const box = inspect_drawer.projectEntity(&self.scene.session.world, entity, matrices.view, matrices.proj, rect.w, rect.h) orelse continue;
        const outline: dvui.Rect.Physical = .{ .x = rect.x + box.x, .y = rect.y + box.y, .w = box.w, .h = box.h };
        const is_primary = primary != null and primary.? == entity;
        outline.stroke(dvui.CornerRect.Physical.round(4), .{
            .thickness = if (is_primary) 2 else 1,
            // Ink OVER THE PICTURE, translucent on purpose — the one
            // documented exception to "never compose the accent yourself"
            // (`theme_dvui.overlayAccent`).
            .color = .{ .color = if (is_primary) accent else theme_dvui.overlayAccent(0.55) },
            .closed = true,
        });
    }
}

/// The camera bundle the gizmo works in: the same matrices picking uses
/// (`PreviewScene.cameraMatrices`), plus the viewport size. Pointer
/// positions handed to `gizmo` are pane-relative pixels.
pub fn gizmoView(self: *PreviewPane, rect: dvui.Rect.Physical) gizmo_mod.View {
    const matrices = self.scene.cameraMatrices(rect.w / rect.h);
    // The rect is physical pixels; the gizmo's sizes are logical ones, so
    // it needs the display's scale to draw a handle the size it means.
    const scale = dvui.windowNaturalScale();
    return .{
        .view = matrices.view,
        .proj = matrices.proj,
        .width = rect.w,
        .height = rect.h,
        .scale = if (scale > 0) scale else 1,
    };
}

/// Where the gizmo sits this frame, or null when there is nothing to show:
/// no selection, `Mode.none`, or a selection whose entities have no
/// `Transform` (a light picked from the drawer's list, say).
///
/// **During a drag the handles keep the captured BASIS and follow the live
/// ORIGIN**. The basis has to be the press-time one
/// or a local-space rotation would turn its own axes under the pointer; the
/// origin has to be the live centroid or the object slides out from under
/// the handles that are moving it. It used to answer with the whole
/// captured frame, so the gizmo stayed at the press position for the length
/// of the gesture and `Gizmo.endDrag` clearing the drag is what appeared to
/// "release" it onto the entity — read as a broken gizmo, though the
/// transform was right the whole time (`gizmo_follow_tests.zig` measures
/// it in pixels).
///
/// ⚠ The DRAG MATHS are not this: `applyGizmoDrag` reads
/// `Gizmo.dragFrame()` straight, so what a gesture computes — and therefore
/// snapping, Esc-restore and a replayed recording — is untouched by
/// anything drawn here.
pub fn gizmoFrame(self: *PreviewPane, view: gizmo_mod.View) ?gizmo_mod.Frame {
    if (self.gizmo.mode == .none) return null;
    // No handles over a game screen that has the input: they could not be
    // grabbed (the click is the screen's) and they drew over the menu.
    if (self.pictureBelongsToGame()) return null;
    const origin = self.selectionCentroid() orelse return null;
    if (self.gizmo.dragFrame()) |captured| {
        var live = captured;
        live.origin = origin;
        // The handles are sized in world metres per screen pixel, so a
        // frame moved towards or away from the camera has to be
        // re-measured or the arrows grow and shrink as it goes.
        live.unit = view.worldPerPixel(origin);
        return live;
    }
    const world = &self.scene.session.world;
    const selection = &self.drawer.state.selection;
    // Scale is always local: scaling a rotated object along a world axis is
    // a shear, which a `Transform` cannot hold (`gizmo.Space`).
    const local = self.gizmo.space == .local or self.gizmo.mode == .scale;
    if (local) {
        if (selection.primary()) |primary| {
            if (world.hasComponent(primary, Transform)) {
                // The axes a person sees the object drawn on: its composed
                // rotation, not the one its parent leaves it holding.
                return gizmo_mod.Frame.local(origin, world_matrices.transformOf(world, primary).rotation, view);
            }
        }
    }
    return gizmo_mod.Frame.world(origin, view);
}

/// **What the handles are drawn around**: the selection's composed
/// centroid, or null when nothing in it has a `Transform`.
///
/// Composed with every ancestor: a child's own `Transform` is relative to
/// its parent, so the handles used to sit metres from the thing they move
/// the moment anything was parented.
pub fn selectionCentroid(self: *const PreviewPane) ?math.Vec {
    const world = &self.scene.session.world;
    var total = math.vec3(0, 0, 0);
    var count: usize = 0;
    for (self.drawer.state.selection.slice()) |entity| {
        if (!world.hasComponent(entity, Transform)) continue;
        total += world_matrices.transformOf(world, entity).position;
        count += 1;
    }
    if (count == 0) return null;
    return math.vec3(total[0], total[1], total[2]) / math.splat3(@as(f32, @floatFromInt(count)));
}

/// The centroid of the selection, for an orbit's pivot. Falls back to the
/// last pivot used, so `Alt + drag` with nothing selected keeps turning
/// around whatever it was turning around.
pub fn selectionPivot(self: *PreviewPane) math.Vec {
    const world = &self.scene.session.world;
    var total = math.vec3(0, 0, 0);
    var count: usize = 0;
    for (self.drawer.state.selection.slice()) |entity| {
        if (!world.hasComponent(entity, Transform)) continue;
        total += world_matrices.transformOf(world, entity).position;
        count += 1;
    }
    if (count == 0) return self.orbit_pivot;
    const centre = math.vec3(total[0], total[1], total[2]) / math.splat3(@floatFromInt(count));
    return centre;
}

/// **The snapping steps, from the LIVE manifest, every frame** — not read
/// once from disk. `set_snap_settings` (the `/settings` sheet's Apply, the
/// agent's tool, `zigame snap` through this session) replaces the parsed
/// manifest in memory, so the next Ctrl-drag snaps to the new step with no
/// reopen. It is three map lookups on a value that is already parsed; the
/// read is lenient (`editor_settings.snapOf`), so a hand-edited bad step is
/// its default rather than a divide by zero.
pub fn loadSnap(self: *PreviewPane) void {
    self.gizmo.snap = editor_settings.snapOf(self.scene.session.project.manifest().editor);
}

/// Snapshot every selected entity's `Transform` at the press. A drag
/// re-applies its delta to these, never to the live values.
pub fn captureDragStart(self: *PreviewPane) void {
    const world = &self.scene.session.world;
    self.drag_count = 0;
    self.drag_delta = null;
    for (self.drawer.state.selection.slice()) |entity| {
        if (self.drag_count == self.drag_entities.len) break;
        if (!world.hasComponent(entity, Transform)) continue;
        self.drag_entities[self.drag_count] = entity;
        // ⚠ **WORLD, not local.** The gizmo's pivot and basis are world
        // values (the composed centroid), and `gizmo.applyDelta` computes
        // `pivot + rotate(q, start.position - pivot)` — so a LOCAL start
        // mixed the two spaces. Translation happened to survive a parent
        // with no rotation or scale; a rotate or a scale of anything
        // parented away from the origin did not, which is the gate's
        // "move Pile as one" and "rotate a parented crate".
        self.drag_start[self.drag_count] = world_matrices.transformOf(world, entity);
        self.drag_count += 1;
    }
}

pub fn dragSelectionValid(self: *const PreviewPane) bool {
    if (self.gizmo.mode == .none or self.drag_count == 0) return false;
    const selection = &self.drawer.state.selection;
    var transforms: usize = 0;
    for (selection.slice()) |entity| {
        if (self.scene.session.world.hasComponent(entity, Transform)) transforms += 1;
    }
    if (transforms != self.drag_count) return false;
    for (self.drag_entities[0..self.drag_count]) |entity| {
        if (!self.scene.session.world.hasComponent(entity, Transform)) return false;
        if (std.mem.indexOfScalar(api.Entity, selection.slice(), entity) == null) return false;
    }
    return true;
}

/// One frame of a drag: ask the gizmo where it stands, apply that to every
/// captured transform, and write each through `ops.setComponent` — so
/// scripts, physics and the agent's own view all react while the pointer is
/// still down.
pub fn applyGizmoDrag(self: *PreviewPane, view: gizmo_mod.View, pixel_x: f32, pixel_y: f32) void {
    const delta = self.gizmo.dragDelta(view, pixel_x, pixel_y, self.snapping) orelse return;
    const frame = self.gizmo.dragFrame() orelse return;
    self.drag_delta = delta;
    applyDragToWorld(
        self.scene.session,
        self.drag_entities[0..self.drag_count],
        self.drag_start[0..self.drag_count],
        frame,
        delta,
        // The session's list, which the drawer's field edits land in too,
        // so one Keep card offers both (`keep_play_changes`).
        &self.scene.session.play_changes,
    );
}

/// Release: one caption, one checkpoint. A drag that never moved (a click
/// that landed on a handle) writes nothing at all.
pub fn finishGizmoDrag(self: *PreviewPane) void {
    defer {
        self.gizmo.endDrag();
        self.drag_count = 0;
        self.drag_delta = null;
    }
    const delta = self.drag_delta orelse return;
    if (delta.isIdentity()) return;

    var buffer: [notice_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    const world = &self.scene.session.world;
    const primary = self.drawer.state.selection.primary();
    const name = if (primary) |entity| world.getName(entity) orelse "" else "";
    gizmo_mod.writeCaption(&writer, delta, name, self.drag_count) catch {};
    const caption = writer.buffered();
    if (caption.len == 0) return;

    if (self.drag_count == 1) noteDragOnTrail(self, delta);
    // While the scene is playing the world is a snapshot Stop throws away,
    // so a drag is offered back by the Keep card instead of committed.
    self.recordDirectEdit(caption);
}

/// One entity moved or scaled by the gizmo: what the lane was and is now, on
/// the copy's edit trail just before the caption that joins it
/// (docs/HISTORY.md → "The edit trail"), so the agent hears "moved Player to
/// (3, 0, 1) (was (0, 0, 0))". A turn, or several entities, is told by its
/// caption alone.
fn noteDragOnTrail(self: *PreviewPane, delta: gizmo_mod.Delta) void {
    const session = self.scene.session;
    const entity = self.drag_entities[0];
    const field: []const u8 = switch (delta) {
        .translate => "position",
        .scale => "scale",
        .rotate => return,
    };
    const now = session.world.getComponent(entity, Transform) orelse return;
    const before = world_matrices.localOf(&session.world, entity, self.drag_start[0]);
    const was = if (delta == .translate) before.position else before.scale;
    const is = if (delta == .translate) now.position else now.scale;
    var was_text: [64]u8 = undefined;
    var is_text: [64]u8 = undefined;
    edit_trail_ops.recordPerson(session, .{
        .entity = entity,
        .name = session.world.getName(entity) orelse "",
        .component = "Transform",
        .field = field,
        .old = edit_trail.formatVec3(&was_text, was[0], was[1], was[2]),
        .new = edit_trail.formatVec3(&is_text, is[0], is[1], is[2]),
    });
}

/// Esc during a drag: re-apply the identity delta to every captured
/// transform, which is exactly the start values, and drop the drag.
pub fn cancelGizmoDrag(self: *PreviewPane) void {
    const all = Lanes{ .position = true, .rotation = true, .scale = true };
    for (self.drag_entities[0..self.drag_count], self.drag_start[0..self.drag_count]) |entity, start| {
        // `drag_start` is the WORLD transform captured at the press, so the
        // restore goes back through `localOf` exactly as the drag does.
        const local = world_matrices.localOf(&self.scene.session.world, entity, start);
        writeTransformTo(self.scene.session, entity, local, all, &self.scene.session.play_changes);
    }
    self.gizmo.endDrag();
    self.drag_count = 0;
    self.drag_delta = null;
    self.setNotice("Drag cancelled");
}

/// Write a `Transform` through `ops.setComponent` as a partial update, built
/// by the engine's own serializer from the component's registered
/// descriptors — the drawer's rule, so a drag can never invent a format the
/// agent's tools do not already speak.
pub fn writeTransform(self: *PreviewPane, entity: api.Entity, value: Transform, lanes: Lanes) void {
    writeTransformTo(self.scene.session, entity, value, lanes, &self.scene.session.play_changes);
}

/// Build this frame's gizmo geometry into `overlay` and hand it to the
/// renderer. Called from the settle pass only: `renderScene` runs between
/// the two passes, so the batch has to be final before it.
///
/// The whole overlay is one `Batch` — the gizmo, and the construction grid
/// while `Ctrl` is held. Nothing selected, or `Mode.none`, and the batch is
/// empty, which the renderer answers with no pass at all.
pub fn buildOverlay(self: *PreviewPane, rect: dvui.Rect.Physical) void {
    self.overlay.reset();
    self.scene.renderer.overlay_batch = &self.overlay;
    if (rect.w <= 1 or rect.h <= 1) return;
    const view = self.gizmoView(rect);
    // The debug draw first, so the gizmo is drawn over it.
    self.buildDebugDraw(view);
    const frame = self.gizmoFrame(view) orelse return;
    // The construction grid is snapping FEEDBACK, so it only belongs on
    // screen when a drag could be snapped: Ctrl during a box select is
    // "add to the selection", not "snap", and a grid on the back wall then
    // is noise (seen live).
    if (self.snapping and self.box_origin == null) {
        gizmo_mod.buildSnapGrid(&self.overlay, frame, view, self.gizmo.snap) catch |err| {
            log.err("snap grid: {s}", .{@errorName(err)});
        };
    }
    const active = if (self.gizmo.drag) |drag| drag.handle else null;
    gizmo_mod.build(&self.overlay, self.gizmo.mode, frame, view, self.gizmo.hover, active) catch |err| {
        log.err("gizmo: {s}", .{@errorName(err)});
    };
}

/// **This frame's debug-draw lines**, for
/// the layers the session has on, seen through the camera the picture is
/// drawn with. Strokes are the display's scale in physical pixels, rounded
/// to a whole one, so a collider is the same weight at 175 % as at 100 %.
pub fn buildDebugDraw(self: *PreviewPane, view: gizmo_mod.View) void {
    const session = self.scene.session;
    if (!session.debug_draw.nav_mesh) self.scene.debug.builder.ground.letGo();
    if (!session.debug_draw.any()) return;
    const stroke = @max(1, @round(view.scale));
    const camera = debug_draw.View.init(view.view, view.proj, view.width, view.height).withStroke(stroke);
    _ = self.scene.debug.builder.build(&self.overlay, .{
        .world = &session.world,
        .physics = session.physics,
        .chunks = &session.procgen.registry,
        .models = &session.animation_library,
        .toggles = session.debug_draw,
        .view = camera,
        .net = session.netView(),
        .ground_looks = debug_draw.ground_looks_a_frame,
    }) catch |err| log.err("debug draw: {s}", .{@errorName(err)});
}

/// **The debug-draw layers are the project's** (`project/debug_draw_file.zig`),
/// and the session is where every door
/// reads them: put the project's into it once, then keep the file in step
/// with whatever changed them since — the menu or the agent's
/// `set_debug_draw`. A fresh project, and any other, opens with none: one
/// set per person used to follow them into every project, and every
/// screenshot an agent took there carried its lines. A host that keeps no
/// preferences (no `settings_store`: most tests) persists nothing.
pub fn syncDebugDraw(self: *PreviewPane) void {
    if (self.settings_store == null) return;
    const session = self.scene.session;
    if (!self.debug_draw_loaded) {
        self.debug_draw_loaded = true;
        self.debug_draw_saved = debug_draw_file.read(&session.project, self.allocator);
        _ = session.ops().setDebugDraw(.{ .only = self.debug_draw_saved }) catch |err| log.warn("debug draw not restored ({s})", .{@errorName(err)});
        return;
    }
    if (session.debug_draw.eql(self.debug_draw_saved)) return;
    self.debug_draw_saved = session.debug_draw;
    debug_draw_file.write(&session.project, self.allocator, session.debug_draw) catch |err| {
        log.warn("debug draw not kept for this project ({s})", .{@errorName(err)});
    };
}
