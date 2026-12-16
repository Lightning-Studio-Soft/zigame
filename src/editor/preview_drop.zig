//! **Files dropped on the picture** (docs/ASSETS.md -> "The editor's half"): the hover
//! hint, the target entity and point, the import, and the outline and pill drawn while a
//! drag is over the pane (`asset_drop.zig` is the pure half).
//!
//! Methods of `PreviewPane`, re-declared on it (`preview_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const import_mod = @import("../assets/import.zig");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const motion = @import("motion.zig");
const layout = @import("layout.zig");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const inspect_drawer = @import("inspect_drawer.zig");
const asset_drop = @import("asset_drop.zig");
const math = @import("../math/vec.zig");
const context_mod = @import("context.zig");
const log = @import("../util/log.zig").scoped(.preview);
const notice_bytes: usize = context_mod.DirectEdits.caption_bytes;
const preview_pane = @import("preview_pane.zig");
const PreviewPane = preview_pane.PreviewPane;
const drop_pill_tag = preview_pane.drop_pill_tag;
const pillWidth = preview_pane.pillWidth;

/// **A file drag is over the window** — called once a frame by the platform
/// backend with whatever SDL reported (`ds.drop`), and by the gate test with
/// synthetic paths, so the same code runs headless and live.
///
/// `point` is in physical pixels; null means the drag has left. `paths` is
/// what is being dragged WHEN THE PLATFORM SAYS: on Windows a hovering drag
/// carries a position and nothing else (`IDropTarget::DragOver` hands over
/// no data object), so the pill shows the invitation until the drop itself.
pub fn dropHover(self: *PreviewPane, paths: []const []const u8, point: ?dvui.Point.Physical) void {
    const inside = if (point) |where| blk: {
        const rect = self.viewport_rect orelse break :blk false;
        break :blk rect.contains(where);
    } else false;
    if (!inside) {
        if (self.drop_point != null) self.still_revision +%= 1;
        self.drop_point = null;
        self.drop_hint_len = 0;
        return;
    }
    self.drop_point = point;
    self.drop_ok = paths.len == 0 or asset_drop.anyImportable(paths);
    var buffer: [asset_drop.max_hint_len]u8 = undefined;
    const hint = asset_drop.hintFor(&buffer, .{
        .paths = paths,
        .target_name = self.dropTargetName(paths, point.?),
        .projection = if (self.scene.session.hasOrthographicCamera()) .orthographic else .perspective,
    });
    const length = @min(hint.len, self.drop_hint.len);
    @memcpy(self.drop_hint[0..length], hint[0..length]);
    self.drop_hint_len = length;
    // The picture changed under the glass, so the panels over it re-blur.
    self.still_revision +%= 1;
}

/// The sentence the hover pill is showing.
pub fn dropHintText(self: *const PreviewPane) []const u8 {
    return self.drop_hint[0..self.drop_hint_len];
}

/// **The drop itself**: one `import_asset` per file, each with the world
/// point under the pointer and, for the kinds that attach to one, the
/// entity under it.
///
/// One checkpoint per file, made by the op (`ImportAssetRequest.checkpoint`)
/// — so Undo takes back the file, the entity and the scene edit together,
/// and two files dropped at once are two undos, which is what a person who
/// dropped the wrong one of them wants. The pane only records the caption
/// for the status strip and the agent's context ring, exactly as it does
/// for an undo or a Keep.
pub fn dropFiles(self: *PreviewPane, paths: []const []const u8, point: dvui.Point.Physical) void {
    defer {
        self.drop_point = null;
        self.drop_hint_len = 0;
    }
    if (paths.len == 0) return;
    // A pending burst must not end up inside the import's own commit.
    self.flushCheckpoint();

    const place: ?[3]f32 = if (self.content_rect) |picture| blk: {
        const where = self.dropWorldPoint(picture, point);
        break :blk .{ where[0], where[1], where[2] };
    } else null;

    var imported: u32 = 0;
    var refused: u32 = 0;
    for (paths) |path| {
        const kind = asset_drop.kindOf(path);
        if (kind == .unknown) {
            refused += 1;
            continue;
        }
        const target: ?api.Entity = if (kind.attaches()) self.dropTargetEntity(point) else null;
        const result = self.scene.session.ops().importAsset(self.allocator, .{
            .source_path = path,
            .place = if (kind.placed() and target == null) place else null,
            .target = target,
        }) catch |err| {
            log.err("import {s}: {s}", .{ path, @errorName(err) });
            var buffer: [notice_bytes]u8 = undefined;
            self.setNotice(std.fmt.bufPrint(&buffer, "{s} could not be imported ({s})", .{
                std.fs.path.basename(path),
                @errorName(err),
            }) catch "The file could not be imported");
            continue;
        };
        defer Session.freeImportResult(self.allocator, result);
        imported += 1;
        // What just arrived becomes the selection, so the drawer is already
        // showing it — including its Import settings card.
        if (result.entity) |entity| self.drawer.state.select(entity);
        self.noteImport(result);
    }
    if (imported == 0 and refused > 0) {
        self.setNotice("The engine reads " ++ import_mod.extensions_text);
    }
    if (imported > 0) {
        // Anything the sheet is showing is out of date the moment a file
        // lands, and a person who dropped one while it was open is watching
        // the list.
        if (self.assets.open) self.assets.refresh(self.scene.session, self.allocator);
        self.still_revision +%= 1;
    }
}

/// The status-strip line and the agent's context entry for one import: the
/// op's own caption, plus what it decided (a deduplicated file, a scaled
/// model, a detected sheet).
pub fn noteImport(self: *PreviewPane, result: api.ImportResult) void {
    var buffer: [notice_bytes]u8 = undefined;
    const name = std.fs.path.basename(result.asset_path);
    const caption = if (result.deduplicated)
        std.fmt.bufPrint(&buffer, "{s} was already in the project", .{name}) catch "Already in the project"
    else if (result.entity_name.len > 0)
        std.fmt.bufPrint(&buffer, "Imported {s} as {s}", .{ name, result.entity_name }) catch "Imported it"
    else
        std.fmt.bufPrint(&buffer, "Imported {s}", .{name}) catch "Imported it";
    // The op committed its own checkpoint, so this records the action
    // rather than queueing another one.
    self.recordHistoryAction(caption);
    // A warning is the more useful line, so it wins the strip: "read as
    // centimetres and scaled by 0.01" is what a person needs to see.
    if (result.warnings.len > 0) self.setNotice(result.warnings[0]);
}

/// The entity under a drop point, or null. A ground plane is skipped for
/// the same reason picking prefers anything else: a picture dropped on the
/// floor means "put it here", not "repaint the floor".
pub fn dropTargetEntity(self: *PreviewPane, point: dvui.Point.Physical) ?api.Entity {
    const rect = self.content_rect orelse return null;
    const entity = self.pickEntityAt(rect, point) orelse return null;
    const sphere = inspect_drawer.entitySphere(&self.scene.session.world, entity) orelse return null;
    if (sphere.ground) return null;
    return entity;
}

/// The name of the entity the hint should mention, or "" — only for the
/// kinds that attach to one, so a model's pill never names a crate it will
/// not touch.
pub fn dropTargetName(self: *PreviewPane, paths: []const []const u8, point: dvui.Point.Physical) []const u8 {
    if (paths.len != 1) return "";
    if (!asset_drop.kindOf(paths[0]).attaches()) return "";
    const entity = self.dropTargetEntity(point) orelse return "";
    return self.scene.session.world.getName(entity) orelse "";
}

/// **The world point under the pointer.** The first surface a camera ray
/// enters, so a model dropped onto a table stands ON the table; failing
/// that the ground plane (`y = 0` in 3-D, `z = 0` under an orthographic
/// camera, which is where a 2-D scene's sprites live); failing that the
/// point the editor camera is looking at, which is where the add palette
/// puts a new cube.
pub fn dropWorldPoint(self: *PreviewPane, rect: dvui.Rect.Physical, point: dvui.Point.Physical) math.Vec {
    if (rect.w <= 1 or rect.h <= 1) return self.scene.editor_camera.lookPoint();
    const matrices = self.scene.cameraMatrices(rect.w / rect.h);
    const ray = inspect_drawer.rayThroughPixel(
        matrices.view,
        matrices.proj,
        rect.w,
        rect.h,
        point.x - rect.x,
        point.y - rect.y,
    );
    if (inspect_drawer.rayHit(&self.scene.session.world, ray)) |distance| {
        return ray.origin + ray.direction * math.splat(distance);
    }
    // ⚠ A runtime `@Vector` index is not comptime known, so the axis is a
    // comptime branch rather than a variable (the same shape
    // `inspect_drawer.entityBounds` needs).
    if (self.scene.session.hasOrthographicCamera()) {
        if (planeCross(ray, 2)) |landed| return landed;
    } else {
        if (planeCross(ray, 1)) |landed| return landed;
    }
    return self.scene.editor_camera.lookPoint();
}

/// Where `ray` crosses the plane `axis = 0`, in front of its origin, or
/// null. `axis` is comptime because a `@Vector` cannot be indexed by a
/// runtime value.
pub fn planeCross(ray: inspect_drawer.Ray, comptime axis: usize) ?math.Vec {
    const along = ray.direction[axis];
    if (@abs(along) <= 1e-6) return null;
    const distance = -ray.origin[axis] / along;
    if (distance <= 0) return null;
    var landed = ray.origin + ray.direction * math.splat(distance);
    landed[axis] = 0;
    return landed;
}

/// The F1 / `?` sheet: every row of `editor/shortcuts.table`, grouped. A
/// transient sheet over the preview, closed
/// by Esc, F1 again, or its own button.
/// **The picture's edge, in accent, while a file is hovering.** Drawn over
/// `ds.previewFrame`'s own hairline rather than instead of it, so the line
/// a person is already looking at is the one that lights up — and so the
/// design system keeps owning what the frame looks like at rest.
///
/// Two physical pixels, not one: at rest the hairline is the thinnest thing
/// on screen, and a target that is the same weight as the frame does not
/// read as a state change.
pub fn drawDropOutline(self: *PreviewPane, rect: dvui.Rect.Physical) void {
    if (self.drop_point == null) return;
    const theme = ds.tokens.current;
    const scale = dvui.windowNaturalScale();
    const thickness = @max(2, @round(2 * scale));
    const inset = thickness / 2;
    const edge: dvui.Rect.Physical = .{
        .x = rect.x + inset,
        .y = rect.y + inset,
        .w = @max(0, rect.w - thickness),
        .h = @max(0, rect.h - thickness),
    };
    // Accent for a file the engine reads, destructive for one it does not:
    // the colour says the answer before the pill spells it.
    const color = if (self.drop_ok) theme.accent else theme.destructive;
    edge.stroke(dvui.CornerRect.Physical.round(theme.preview_radius * scale), .{
        .thickness = thickness,
        .color = .{ .color = color },
        .closed = true,
    });
}

/// The sentence the drop will act on, on a glass pill at the bottom of the
/// free area — where the status pills already are, so a person's eye is
/// there.
pub fn drawDropPill(self: *PreviewPane, free: dvui.Rect, scene: ds.GlassSceneHandle) void {
    // It fades in (docs/EDITOR.md → "Motion"); its words go with the drag,
    // so it does not linger after it.
    const shown = self.drop_point != null and self.drop_hint_len != 0;
    const presence = motion.present("drop_pill", shown, .menu);
    if (!shown) return;
    const fade = ds.appear(presence orelse return);
    defer fade.end();
    const theme = ds.tokens.current;
    const scale = dvui.windowNaturalScale();
    const text = self.dropHintText();
    const width = pillWidth(text, false, true, scale) + 2 * theme.space_md;
    const height = layout.control_height + 2 * theme.space_2xs;
    const rect: dvui.Rect = .{
        .x = layout.snap(free.x + (free.w - width) / 2),
        .y = layout.snap(free.y + free.h * 0.62),
        .w = width,
        .h = height,
    };
    var panel = ds.glass(@src())
        .rect(rect)
        .scene(scene)
        .tag(drop_pill_tag)
        .padding(layout.snap(theme.space_2xs))
        .radius(height / 2)
        .draw();
    defer panel.deinit();
    // ⚠ One NAME per icon: dvui caches the converted TinyVG under the name,
    // so the same name with two different SVGs draws the wrong mesh (and
    // logs a parse error every frame).
    var pill_plan = ds.pill(@src(), text).tone(if (self.drop_ok) .accent else .danger);
    pill_plan = if (self.drop_ok)
        pill_plan.icon("drop_accept", ds.icons.download)
    else
        pill_plan.icon("drop_refuse", ds.icons.circle_alert);
    _ = pill_plan.draw();
}
