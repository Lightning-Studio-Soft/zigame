//! **Copies of a model put down by hand** (docs/EDITOR.md → "Placing copies"): a `ModelScatter`'s card has a button that
//! turns it on, and then a click in the picture puts a copy on the ground there and Shift with a click takes one away.
//! Each is the `copies` op's (`edit_copies`, `zigame copies`); a burst of them is one step of Undo. It is on for the one
//! entity that is selected, while the game is stopped, until Esc or the button.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const editor_motion = @import("motion.zig");
const drawer_widgets = @import("drawer_widgets.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const preview_pane = @import("preview_pane.zig");
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const log = @import("../util/log.zig").scoped(.preview);

const Entity = api.Entity;
const InspectDrawer = inspect_drawer.InspectDrawer;
const PreviewPane = preview_pane.PreviewPane;

/// The card's button, and the pill over the picture while it is on.
pub const button_tag = "copies.place";
pub const hint_tag = "preview.copies-hint";
const hint = "Click places a copy, Shift+click removes one, Esc ends";
/// How far away the ground may be.
const farthest = 10_000;

/// The last row of a `ModelScatter`'s card; nothing on any other.
pub fn drawRow(self: *InspectDrawer, session: *Session, entity: Entity, meta: *const component_meta.ComponentMeta, index: usize, column: f32) void {
    if (meta.type_id != components.typeId(components.ModelScatter)) return;
    const key = index * 256 + 253;
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = ds.tokens.current.space_2xs }, .{
        .id_extra = key,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = inspect_drawer.row_height },
    });
    defer row.deinit();
    // Under the values: the button's own words are its label.
    var label_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = key,
        .min_size_content = .{ .w = column, .h = inspect_drawer.row_height },
        .max_size_content = .{ .w = column, .h = dvui.max_float_safe },
        .gravity_y = 0.5,
    });
    label_box.deinit();
    var wrap = drawer_widgets.valueWrap(@src(), key, .horizontal);
    defer wrap.deinit();
    const is_on = self.placing_copies == entity;
    if (ds.button(@src(), if (is_on) "Done placing" else "Place by hand")
        .variant(if (is_on) .filled else .outlined)
        .size(.sm)
        .disabled(session.play_state != .stopped)
        .idExtra(key)
        .tag(button_tag)
        .gravityY(0.5)
        .draw()) self.placing_copies = if (is_on) null else entity;
}

/// Whose copies a click places now, or null. It ends here when the entity is not the one selected any more.
pub fn placingFor(self: *PreviewPane) ?Entity {
    const entity = self.drawer.placing_copies orelse return null;
    const session = self.scene.session;
    const selection = &self.drawer.state.selection;
    if (session.play_state == .stopped and selection.count() == 1 and selection.isSelected(entity) and
        session.world.hasComponent(entity, components.ModelScatter)) return entity;
    self.drawer.placing_copies = null;
    return null;
}

/// A click in the picture while it is on.
pub fn click(self: *PreviewPane, entity: Entity, rect: dvui.Rect.Physical, point: dvui.Point.Physical, removes: bool) void {
    const at = groundUnder(self, rect, point);
    const session = self.scene.session;
    // The burst's own checkpoint follows (`recordDirectEdit`): a commit would hold up the frame of every click.
    const result = session.ops().copies(self.allocator, if (removes)
        .{ .entity = entity, .nearest_only = true, .remove = .{ .center = at, .radius = api.CopiesRequest.reach }, .checkpoint = false }
    else
        .{ .entity = entity, .standing = true, .place = &.{.{ .position = at }}, .checkpoint = false }) catch |err| {
        log.err("place a copy: {s}", .{@errorName(err)});
        return self.setNotice("The copies could not be changed (see the log drawer)");
    };
    defer result.deinit();
    if (result.refused.len > 0) return self.setNotice(result.refused);
    if (result.placed + result.removed == 0) return self.setNotice("No copy stands there");
    var buffer: [preview_pane.notice_bytes]u8 = undefined;
    const name = session.world.getName(entity) orelse "copies";
    self.recordDirectEdit(std.fmt.bufPrint(&buffer, "{s} a copy of {s}", .{ if (removes) "Removed" else "Placed", name }) catch "Changed the copies of a model");
}

/// The first thing under the pointer: what is solid as it really is, a landscape too, and else what a dropped file
/// lands on.
fn groundUnder(self: *PreviewPane, rect: dvui.Rect.Physical, point: dvui.Point.Physical) [3]f32 {
    const landed = self.dropWorldPoint(rect, point);
    var at = [3]f32{ landed[0], landed[1], landed[2] };
    const physics = self.scene.session.physics orelse return at;
    const matrices = self.scene.cameraMatrices(rect.w / rect.h);
    const ray = inspect_drawer.rayThroughPixel(matrices.view, matrices.proj, rect.w, rect.h, point.x - rect.x, point.y - rect.y);
    const hit = physics.raycast(ray.origin, ray.direction, farthest) orelse return at;
    const met = inspect_drawer.rayHit(&self.scene.session.world, ray);
    if (met == null or hit.distance <= met.?) at = .{ hit.point[0], hit.point[1], hit.point[2] };
    return at;
}

/// What the clicks do, on a pill at the top of the picture.
pub fn drawHint(self: *PreviewPane, free: dvui.Rect, scene: ds.GlassSceneHandle) void {
    const shown = editor_motion.present("copies_hint", placingFor(self) != null, .menu) orelse return;
    const fade = ds.appear(shown);
    defer fade.end();
    const theme = ds.tokens.current;
    const width = preview_pane.pillWidth(hint, false, true, dvui.windowNaturalScale()) + 2 * theme.space_md;
    const height = layout.control_height + 2 * theme.space_2xs;
    var panel = ds.glass(@src())
        .rect(.{
            .x = layout.snap(free.x + (free.w - width) / 2),
            .y = layout.snap(free.y + theme.space_md - ds.anim.Appear.offset(shown.phase) / 2),
            .w = width,
            .h = height,
        })
        .scene(scene)
        .tag(hint_tag)
        .padding(layout.snap(theme.space_2xs))
        .radius(height / 2)
        .draw();
    defer panel.deinit();
    _ = ds.pill(@src(), hint).tone(.neutral).icon("copies_hint", ds.icons.mouse_pointer).draw();
}

test {
    _ = @import("preview_copies_tests.zig");
}
