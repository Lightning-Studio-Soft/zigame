//! The inspect drawer's scene tree, drawn: the add palette the `+` opens, the
//! filter, the rows (windowed by arithmetic), a row's eye / lock / menu buttons and
//! tag chip, click and drag selection, reparenting by a drop, the right-click
//! menu, rename, the tree's keys, duplicate and delete. Methods of
//! `InspectDrawer`, re-declared there. The model is `scene_tree.zig`; the pure
//! rules are `drawer_rules.zig`.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const motion = @import("motion.zig");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const keyboard_focus = @import("keyboard_focus.zig");
const scene_set = @import("../scene/scene_set.zig");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const scene_tree = @import("scene_tree.zig");
const tag_chip = @import("tag_chip.zig");
const tag_colors = @import("../project/tag_colors.zig");
const entity_filter = @import("../scene/entity_filter.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const context_mod = @import("context.zig");
const Context = context_mod.Context;
const Selection = context_mod.Selection;
const World = world_mod.World;
const Entity = api.Entity;
const FieldDescriptor = component_meta.FieldDescriptor;
const ComponentMeta = component_meta.ComponentMeta;
const SceneTree = scene_tree.SceneTree;
const log = @import("../util/log.zig").scoped(.inspect);

const inspect_drawer = @import("inspect_drawer.zig");
const drawer_fields = @import("drawer_fields.zig");
const drawer_layout = @import("drawer_layout.zig");
const drawer_rules = @import("drawer_rules.zig");
const drawer_widgets = @import("drawer_widgets.zig");
const row_height = inspect_drawer.row_height;
const indent_step = inspect_drawer.indent_step;
const row_button_width = inspect_drawer.row_button_width;
const double_click_seconds = inspect_drawer.double_click_seconds;
const click_slop = inspect_drawer.click_slop;
const select_matches_tag = inspect_drawer.select_matches_tag;
const tree_filter_tag = inspect_drawer.tree_filter_tag;
const tree_filter_clear_tag = inspect_drawer.tree_filter_clear_tag;
const select_tagged_tag = inspect_drawer.select_tagged_tag;
const select_layer_tag = inspect_drawer.select_layer_tag;
const matchedRows = inspect_drawer.matchedRows;
const withTag = inspect_drawer.withTag;
const InspectDrawer = inspect_drawer.InspectDrawer;
const row_menu_id = inspect_drawer.row_menu_id;
const count_text_max = drawer_fields.count_text_max;
const subjectText = drawer_fields.subjectText;
const visibleRowWindow = drawer_layout.visibleRowWindow;
const scrollToRow = drawer_layout.scrollToRow;
const PaletteEntry = drawer_rules.PaletteEntry;
const palette = drawer_rules.palette;
const palette_json_bytes = drawer_rules.palette_json_bytes;
const spawnJson = drawer_rules.spawnJson;
const ClickModifiers = drawer_rules.ClickModifiers;
const applyRowClick = drawer_rules.applyRowClick;
const visibleJson = drawer_rules.visibleJson;
const recordPlayEdit = drawer_rules.recordPlayEdit;
const rowMenuTarget = drawer_rules.rowMenuTarget;
const followTarget = drawer_rules.followTarget;
const followSettled = drawer_rules.followSettled;
const dropTargetRow = drawer_rules.dropTargetRow;
const palette_under_tag = drawer_rules.palette_under_tag;
const palette_at_root_tag = drawer_rules.palette_at_root_tag;
const paletteRowPhrases = drawer_rules.paletteRowPhrases;
const reparentTargets = drawer_rules.reparentTargets;
const paletteIcon = drawer_rules.paletteIcon;
const verticalSpace = drawer_widgets.verticalSpace;
const horizontalSpace = drawer_widgets.horizontalSpace;
const rowMenuButton = drawer_widgets.rowMenuButton;
const sceneHeaderTag = drawer_widgets.sceneHeaderTag;
const drawSceneIcon = drawer_widgets.drawSceneIcon;
const drawKindIcon = drawer_widgets.drawKindIcon;
const drawScriptErrorMark = drawer_widgets.drawScriptErrorMark;
const rowHoveredLast = drawer_widgets.rowHoveredLast;
const rowHoverStore = drawer_widgets.rowHoverStore;
const paintDropLine = drawer_widgets.paintDropLine;
const textFieldEx = drawer_widgets.textFieldEx;
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const setBuffer = drawer_widgets.setBuffer;
const trimmed = drawer_widgets.trimmed;

/// The add palette: one `ops.spawn` per row, parented to the primary
/// selection when there is one, placed at `placement` (the origin until the
/// preview sets a look point), and selected afterwards.
pub fn drawPalette(self: *InspectDrawer, session: *Session) void {
    const theme = ds.tokens.current;
    // `space_sm`, not `space_xs`: 6 px gaps put every block after the
    // first off the 4 px grid, which the palette never showed because no
    // lint ever opened it (`palette_row_tests.zig` does now).
    var wrap = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{
        .expand = .horizontal,
        .padding = ds.paddingXY(theme.space_md, theme.space_sm),
    });
    defer wrap.deinit();

    const on_a_screen = @import("../ui/layout.zig").rootOf(&session.world) != null;
    var offered: usize = 0;
    for (palette) |entry| offered += @intFromBool(entry.screen_space or !on_a_screen);
    // In a low window the search stands beside the title: a line of its own
    // would leave half an entry.
    const crowded = search_field.crowds(offered);
    {
        var head = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer head.deinit();
        dvui.labelNoFmt(@src(), "Add", .{}, .{
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.muted) },
            .gravity_y = 0.5,
        });
        if (crowded) drawPaletteSearch(self, offered, true) else ds.spacer(@src());
        if (ds.iconButton(@src(), "palette_close", ds.icons.x).variant(.ghost).size(.sm).draw()) {
            self.palette_open = false;
        }
    }

    // **Where the new entity goes, said before it is made and changeable.**
    // The palette parented everything under the primary selection, and the
    // only warning was a header that said "Add under X" — read after the
    // fact, if at all: the gate run made six crates children of a Pile
    // without meaning to. The destination is a choice of its own now, and
    // the choice is remembered. Stacked, not side by side: "under" carries
    // an entity's name, and two options on one line ran out of drawer.
    {
        var row = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer row.deinit();
        var caption: [64]u8 = undefined;
        const selected_name: ?[]const u8 = if (self.state.selected()) |entity| session.world.getName(entity) orelse "the selection" else null;
        const phrases = paletteRowPhrases(&caption, selected_name, self.palette_at_root);
        if (selected_name == null) {
            // Nothing selected: no choice to make, one line.
            dvui.labelNoFmt(@src(), phrases[0], .{}, .{
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.muted) },
                .gravity_y = 0.5,
            });
        } else {
            // Two places, one phrase each; the dot says which (the
            // choice is remembered across opens).
            // Each in a tagged box: `ds.radio` takes no tag, and a gate
            // presses a control by its tag, not by where it happens to be.
            {
                var under = dvui.box(@src(), .{}, .{ .tag = palette_under_tag });
                defer under.deinit();
                if (ds.radio(@src(), !self.palette_at_root, phrases[0]).size(.sm).draw()) self.palette_at_root = false;
            }
            {
                var at_root = dvui.box(@src(), .{}, .{ .tag = palette_at_root_tag });
                defer at_root.deinit();
                if (ds.radio(@src(), self.palette_at_root, phrases[1]).size(.sm).draw()) self.palette_at_root = true;
            }
        }
    }

    if (!crowded) drawPaletteSearch(self, offered, false);

    // The same height the tree's list gets. In a low window that is one of the
    // tree's rows, and an entry has two lines.
    const list_height = if (crowded) @max(self.tree_list_height, low_palette_list) else self.tree_list_height;
    var list = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = list_height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = list_height },
        .background = true,
        .color_fill = .{ .color = theme.surface_0 },
        .corners = dvui.CornerRect.round(theme.radius_md),
        // Snapped, or the list of rows starts a quarter pixel in at 175 %
        // and every row's icon and button inherits the fraction.
        .border = dvui.Rect.all(layout.snap(theme.border_width)),
        .color_border = .{ .color = theme.border_subtle },
    });
    defer list.deinit();
    var scroll = ds.scrollArea(@src()).expand(.both).draw();
    defer scroll.deinit();
    if (scroll.sa.scroll) |*container| self.chrome.tree_list = container.data().contentRectScale().r;

    const query = self.palette_search.text();
    var left = list_find.order(query, PaletteEntry, &palette, paletteWords);
    var count: usize = 0;
    var counted = left;
    while (counted.next()) |index| count += @intFromBool(palette[index].screen_space or !on_a_screen);
    const taken = self.palette_search.settle(count);
    if (count == 0) search_field.nothing(@src(), "entry", query);
    var position: usize = 0;
    while (left.next()) |index| {
        const entry = palette[index];
        if (on_a_screen and !entry.screen_space) continue;
        const strip = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = index, .expand = .horizontal });
        self.palette_search.mark(position, strip.data());
        const clicked = self.drawPaletteRow(entry, index);
        strip.deinit();
        if (clicked or taken == position) return self.spawnFromPalette(session, entry);
        position += 1;
    }
}

/// An entry's two lines, whole.
const low_palette_list: f32 = 64;

fn drawPaletteSearch(self: *InspectDrawer, offered: usize, beside_title: bool) void {
    self.palette_search.draw(@src(), offered, .{ .tag = inspect_drawer.palette_search_tag, .clear_tag = inspect_drawer.palette_search_clear_tag, .placeholder = "Search what to add", .in_row = beside_title });
}

/// What the search reads of an entry.
fn paletteWords(entry: *const PaletteEntry) list_find.Entry {
    return .{ .name = entry.title, .group = if (entry.screen_space) "Screen" else "Scene", .about = entry.hint, .also = entry.also };
}

pub fn drawPaletteRow(self: *InspectDrawer, entry: PaletteEntry, index: usize) bool {
    _ = self;
    const theme = ds.tokens.current;
    var hovered = false;
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
        .id_extra = index,
        .tag = switch (entry.kind) {
            .screen => "palette.screen",
            .panel => "palette.panel",
            .text => "palette.text",
            .button => "palette.button",
            .bar => "palette.bar",
            .image => "palette.image",
            .save_slots => "palette.save_slots",
            .continue_button => "palette.continue",
            .level_select => "palette.level_select",
            .volume_setting => "palette.volume",
            .fullscreen_setting => "palette.fullscreen",
            .credits => "palette.credits",
            inline else => |kind| "palette." ++ @tagName(kind),
        },
        .expand = .horizontal,
        .background = rowHoveredLast(index + 0x200),
        .color_fill = .{ .color = theme.surface_2 },
        .padding = ds.paddingXY(theme.space_sm, theme.space_2xs),
    });
    drawKindIcon(index, paletteIcon(entry.kind), theme_dvui.onGlass(.muted));
    var text = dvui.box(@src(), .{ .dir = .vertical }, .{ .id_extra = index, .expand = .horizontal });
    dvui.labelNoFmt(@src(), entry.title, .{}, .{
        .id_extra = index,
        .font = ds.fontMedium(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.primary) },
    });
    dvui.labelNoFmt(@src(), entry.hint, .{}, .{
        .id_extra = index,
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.weak) },
    });
    text.deinit();
    const clicked = dvui.clicked(row.data(), .{ .hovered = &hovered });
    row.deinit();
    rowHoverStore(index + 0x200, hovered);
    return clicked;
}

/// One palette click: `spawn` with the entry's JSON, then select the result.
pub fn spawnFromPalette(self: *InspectDrawer, session: *Session, entry: PaletteEntry) void {
    var json_buffer: [palette_json_bytes]u8 = undefined;
    const payload = spawnJson(entry, self.placement, &json_buffer) catch |err| {
        log.err("palette {s}: {s}", .{ entry.title, @errorName(err) });
        return;
    };
    var name_buffer: [world_mod.Name.max_len + 1]u8 = undefined;
    const name = hierarchy.uniqueName(&session.world, entry.base_name, &name_buffer);
    var parent = self.paletteParent();
    if (entry.screen_space) {
        const ui_layout = @import("../ui/layout.zig");
        if (entry.kind == .screen) {
            // A screen file has exactly one root. Adding it twice should
            // select the existing root, not create an invisible second one.
            if (ui_layout.rootOf(&session.world)) |root| {
                self.state.select(root);
                self.palette_open = false;
                return;
            }
            parent = null;
        } else {
            if (parent == null or ui_layout.kindOf(&session.world, parent.?) == null) {
                parent = ui_layout.rootOf(&session.world);
            }
            if (parent == null) {
                parent = session.ops().spawn(.{ .name = "Screen", .components_json = "{\"Screen\":{\"name\":\"screen\"}}" }) catch |err| {
                    log.err("screen root: {s}", .{@errorName(err)});
                    return;
                };
            }
        }
    }
    const spawned = session.ops().spawn(.{
        .name = name,
        .components_json = payload,
        .parent = parent,
    }) catch |err| {
        log.err("spawn {s}: {s}", .{ entry.title, @errorName(err) });
        return;
    };
    if (parent) |live| {
        self.tree.reveal(session.allocator, &session.world, live) catch {};
        self.tree.setExpanded(session.allocator, live, true) catch {};
    }
    self.state.select(spawned);
    self.range_anchor = spawned;
    self.palette_open = false;
    if (parent) |live| {
        self.noteEdit("Added {s} under {s}", .{ name, session.world.getName(live) orelse "the selection" });
    } else {
        self.noteEdit("Added {s} at the scene root", .{name});
    }
}

/// **Where the palette's next spawn goes**: under the primary selection, or
/// at the scene root when the toggle says so (or nothing is selected).
pub fn paletteParent(self: *const InspectDrawer) ?Entity {
    if (self.palette_at_root) return null;
    return self.state.selected();
}

/// The scene tree: the fallback when picking cannot reach something (a
/// light, a camera, an entity smaller than the pointer), and the only place
/// the hierarchy, the eye and the lock are visible.
///
/// The model is `scene_tree.SceneTree` and was rebuilt at the top of `draw`;
/// everything here is layout and events.
pub fn drawTree(self: *InspectDrawer, ctx: *Context, session: *Session) void {
    const theme = ds.tokens.current;
    var wrap = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .expand = .horizontal,
        .padding = ds.paddingXY(layout.snap(theme.space_md), layout.snap(theme.space_sm)),
    });
    defer wrap.deinit();

    self.chip_rect_len = 0;
    self.layer_chips_now = scene_tree.Filter.parse(trimmed(&self.search)).kind == .layer;
    {
        // The filter, and — while it filters — a button that selects every
        // row it matched, so "all the enemies" is a word and one click.
        var filter_row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer filter_row.deinit();
        // Esc clears the words. Without any it is left alone, and the filter keeps
        // the keyboard as it always did.
        if (self.filter_focused and self.search[0] != 0 and search_field.takeEscape()) self.search = @splat(0);
        self.filter_focused = search_field.draw(@src(), &self.search, .{ .placeholder = "Name, #id, @Tag, %layer, :Component", .tag = tree_filter_tag, .clear_tag = tree_filter_clear_tag }).focused;
        const matched = matchedRows(self.tree.rowSlice());
        if (self.tree.filtering and matched > 0) {
            var caption: [24]u8 = undefined;
            const text = std.fmt.bufPrint(&caption, "Select {d}", .{matched}) catch "Select";
            if (ds.button(@src(), text).variant(.ghost).size(.sm).tag(select_matches_tag).gravityY(0.5).draw()) {
                _ = self.selectMatches();
            }
        }
    }

    // Sized from the drawer, not from a constant: `draw` worked out how
    // many whole rows this window can afford before anything here was
    // built (`treeListHeight`).
    const list_height = self.tree_list_height;
    var list = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = list_height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = list_height },
        .background = true,
        .color_fill = .{ .color = theme.surface_0 },
        .corners = dvui.CornerRect.round(theme.radius_md),
        // Snapped, or the list of rows starts a quarter pixel in at 175 %
        // and every row's icon and button inherits the fraction.
        .border = dvui.Rect.all(layout.snap(theme.border_width)),
        .color_border = .{ .color = theme.border_subtle },
    });
    defer list.deinit();
    // The CONTENT rect, not the border one: the context widget is a child of
    // this box, and a child given the border rect hangs a pixel of border
    // outside its own parent (`ui_lint.contained`). Right-clicking the
    // hairline frame is not a gesture anybody makes.
    const list_rect = list.data().contentRectScale().r;

    var scroll = ds.scrollArea(@src()).expand(.both).draw();
    // What a person can actually SEE of the tree, which is the number the
    // "never fewer than three rows" ruling is about (`DrawerMeasure`).
    if (scroll.sa.scroll) |*container| self.chrome.tree_list = container.data().contentRectScale().r;
    if (self.restore_tree_scroll) {
        self.restore_tree_scroll = false;
        scroll.sa.si.viewport.y = self.tree_scroll_y;
    }
    const rows = self.tree.rowSlice();
    // A keyboard move can put the primary outside the window; nudge the
    // viewport before the window is computed so the row it lands on is the
    // row that gets drawn.
    // The primary may also have changed from OUTSIDE the tree since the
    // last frame — a palette add, a click in the viewport, an undo, the
    // agent's `select` — and a selection nobody can see is the same problem
    // an arrow key off the bottom of the list is.
    if (followTarget(self.followed_primary, self.state.selected())) |target| {
        self.followed_primary = target;
        self.follow_primary = true;
    }
    if (self.follow_primary) {
        const primary = self.state.selected();
        const index = if (primary) |live| self.tree.rowIndexOf(live) else null;
        if (index) |row_index| {
            const showing = scroll.sa.si.viewport.y;
            const height = scroll.sa.si.viewport.h;
            const wanted = scrollToRow(showing, height, row_index, rows.len);
            scroll.sa.si.viewport.y = wanted;
            // ⚠ **Keep asking until the write survives.** dvui forgets a
            // scroll area's data a frame after it stops drawing, so on the
            // frame the palette closes and the tree comes back the area has
            // no measured size and no virtual size, and the container's
            // deinit clamps our offset straight back to 0. Clearing the
            // flag there scrolled nowhere and never tried again — a palette
            // add left its brand-new row off the bottom of the list.
            if (followSettled(height, showing, wanted)) self.follow_primary = false;
        } else {
            self.follow_primary = false;
        }
    }
    const window = visibleRowWindow(scroll.sa.si.viewport.y, scroll.sa.si.viewport.h, rows.len);
    // Two spacers stand in for the rows that are not drawn, so the scroll
    // area's own content height — and therefore the scrollbar — matches the
    // whole tree rather than the window.
    verticalSpace(@src(), @as(f32, @floatFromInt(window.first)) * row_height);
    self.last_row_bottom = null;
    for (rows[window.first..window.last], window.first..) |row, index| {
        self.drawTreeRow(ctx, session, row, index);
    }
    // Under the last row, inside the list: a drop there is the end of the
    // scene roots (`SceneTree.placementAtEnd`).
    if (self.last_row_bottom) |bottom| {
        const pointer = dvui.currentWindow().mouse_pt;
        if (self.chrome.tree_list.contains(pointer) and pointer.y > bottom) self.hover_past_end_next = true;
    }
    verticalSpace(@src(), @as(f32, @floatFromInt(rows.len - window.last)) * row_height);
    if (rows.len == 0) {
        dvui.labelNoFmt(@src(), "nothing matches this filter", .{}, .{
            .padding = ds.paddingXY(theme.space_sm, theme.space_xs),
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.weak) },
        });
    }
    self.tree_scroll_y = scroll.sa.si.viewport.y;
    scroll.deinit();

    // ⚠ **The row menu's `dvui.context` must live OUTSIDE the scroll area,
    // and there is exactly one for the whole list.** `dvui.context` turns
    // the physical rect it is given into parent coordinates with the
    // parent's `contentRectScale`, and `WidgetData` then places the widget
    // with the parent's `screenRectScale`. For every ordinary widget those
    // two are inverses — but `ScrollContainerWidget.screenRectScale`
    // subtracts `frame_viewport` first, so inside a scrolled list the
    // context widget's HIT rect ends up `viewport.y` pixels above the row
    // it was built from. One `dvui.context` per row therefore worked on an
    // unscrolled tree and was completely dead on a scrolled one: right-click
    // opened nothing, and the `⋯` button (a real child of the row) kept
    // working, which is exactly what the gate run reported (measured live
    // 2026-09-04 — a 6-row tree answered every row, the same tree scrolled
    // answered none).
    //
    // The list box is a plain `dvui.box`, so its two scales agree; the row
    // the menu acts on is the one the pointer is over, which the tree
    // already knows geometrically (`hover_entity_next`, the same answer the
    // drag's drop target uses and for the same reason).
    {
        const context_menu = dvui.context(@src(), .{ .rect = list_rect }, .{});
        defer context_menu.deinit();
        if (context_menu.activePoint()) |point| {
            self.row_menu_target = rowMenuTarget(self.row_menu_target, self.hover_entity_next orelse self.hover_entity);
            if (self.row_menu_target) |entity| {
                // It fades in (docs/EDITOR.md → "Motion"); a pick closes it on the click.
                const fade = motion.fadeIn("row_context_menu", .menu);
                defer fade.restore();
                var floating = dvui.floatingMenu(@src(), .{ .from = dvui.Rect.Natural.fromPoint(point) }, .{});
                defer floating.deinit();
                self.drawRowMenu(ctx, session, entity, row_menu_id, floating);
            }
        } else {
            self.row_menu_target = null;
        }
    }

    // The drop target is whichever row the pointer was over as the frame
    // ended, so it is read a frame late — on purpose: the release event
    // belongs to the row that captured the press.
    self.finishDrag(session);
    self.hover_entity = self.hover_entity_next;
    self.hover_entity_next = null;
    self.hover_zone = self.hover_zone_next;
    self.hover_zone_next = .on;
    self.hover_past_end = self.hover_past_end_next;
    self.hover_past_end_next = false;
    // What the NEXT frame paints: the row a drop would land ON, or the
    // gap it would land IN — never both, and neither until the press has
    // travelled far enough to be a drag (a click on a row's top quarter
    // must not flash a line). A frame late for the same reason, and null
    // the moment the drag ends.
    const dragging = self.dragUnderWay();
    const in_gap = self.hover_past_end or self.hover_zone != .on;
    self.drag_target = if (dragging and !in_gap) dropTargetRow(self.drag_source, self.hover_entity) else null;
    self.drag_line = if (dragging and in_gap)
        scene_tree.dropLine(&self.tree, &session.world, self.hover_entity, self.hover_zone, self.hover_past_end)
    else
        null;
}

/// A left press on a row has travelled `click_slop` or more: a drag.
pub fn dragUnderWay(self: *const InspectDrawer) bool {
    if (self.drag_source == null) return false;
    const pointer = dvui.currentWindow().mouse_pt;
    return @abs(pointer.x - self.drag_start.x) + @abs(pointer.y - self.drag_start.y) >= click_slop;
}

/// **Several scenes loaded**: the tree groups the roots by scene,
/// the base first, under one header row each. Null with one scene — the
/// plain tree every one-scene project has always had.
pub fn sceneGrouping(self: *InspectDrawer, session: *const Session) ?scene_tree.Grouping {
    const set = &session.scene_set;
    if (set.count < 2) return null;
    for (set.slice(), 0..) |*loaded, index| self.scene_names[index] = loaded.getPath();
    return .{
        .names = self.scene_names[0..set.count],
        .active = set.indexOfSerial(set.active) orelse 0,
        .ctx = session,
        .groupOf = sceneGroupOf,
    };
}

pub fn sceneGroupOf(ctx: *const anyopaque, entity: Entity) usize {
    const session: *const Session = @ptrCast(@alignCast(ctx));
    const serial = scene_set.ownerOf(&session.scene_set, &session.world, entity);
    return session.scene_set.indexOfSerial(serial) orelse 0;
}

/// **A scene's header row**: which file the rows under it are in, and —
/// accented, "new here" — whether it is the edit target. A click makes it
/// the target (`set_active_scene`, the same op the agent calls): what the
/// palette, a drop or a paste makes next goes into this scene's file.
pub fn drawSceneHeaderRow(self: *InspectDrawer, session: *Session, row: scene_tree.Row, index: usize) void {
    const theme = ds.tokens.current;
    var box = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
        .id_extra = index,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = row_height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = row_height },
        .background = true,
        .color_fill = .{ .color = theme.surface_1 },
        .padding = ds.paddingXY(theme.space_2xs, 0),
        .tag = sceneHeaderTag(row.scene),
    });
    const ink = if (row.active_scene) theme.accent else theme_dvui.onGlass(.muted);
    drawSceneIcon(index, ink);
    dvui.labelNoFmt(@src(), row.name, .{}, .{
        .id_extra = index,
        .expand = .horizontal,
        .font = ds.fontMedium(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.primary) },
        .gravity_y = 0.5,
    });
    if (row.active_scene) {
        dvui.labelNoFmt(@src(), "new here", .{}, .{
            .id_extra = index,
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme.accent },
            .gravity_y = 0.5,
        });
    }
    const click = dvui.clickedEx(box.data(), .{});
    box.deinit();
    if (click == null or row.active_scene) return;
    session.ops().setActiveScene(row.name) catch return;
    self.scene_target_changed = true;
}

/// One row: indent, disclosure triangle, type icon, name (or its rename
/// field), id, eye, lock, and the `⋯` menu — then the row's own click,
/// claimed **after** those widgets so a button press is not also a select.
pub fn drawTreeRow(
    self: *InspectDrawer,
    ctx: *Context,
    session: *Session,
    row: scene_tree.Row,
    index: usize,
) void {
    if (row.scene_header) return self.drawSceneHeaderRow(session, row, index);
    const theme = ds.tokens.current;
    const in_set = self.state.selection.isSelected(row.entity);
    const primary = self.state.selected() == row.entity;
    // ⚠ **A selected row is a MIX, not the accent at an alpha.** The accent
    // painted at a low alpha over a near-black surface composites to the
    // same murky navy whatever the accent is — the design system measured
    // every candidate blue landing within a few points of `#1B2839`
    // (dvui-ds `d800c43`). The two derived tonal surfaces keep the hue and
    // lift the luminance, and the primary takes the brighter of them so the
    // row the cards below EDIT is still the loudest in the list.
    const fill = if (primary)
        theme.accentSoftHover()
    else if (in_set)
        theme.accentSoft()
    else
        theme.surface_2;

    // While a row is being dragged, the row it would land under is drawn as
    // the drop target: a stronger fill and an accent outline. Without it the
    // gesture is invisible — the gate run could not tell a drag that was
    // about to reparent from one that was about to do nothing.
    const is_drop_target = self.drag_target == row.entity;
    var hovered = false;
    // The gap is `space_2xs` and not `space_3xs`: 2 logical pixels is 3.5
    // physical at 175 %, so every child after the first sat half a pixel off
    // the grid and the eye, the lock and the `⋯` inherited it.
    var box = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
        .id_extra = index,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = row_height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = row_height },
        .background = in_set or is_drop_target or rowHoveredLast(index),
        .color_fill = .{ .color = if (is_drop_target) theme.accentSoftHover() else fill },
        .border = if (is_drop_target) dvui.Rect.all(theme.border_width) else .{},
        .color_border = .{ .color = theme.accent },
        .corners = if (is_drop_target) dvui.CornerRect.round(theme.radius_sm) else .{},
        .padding = ds.paddingXY(theme.space_2xs, 0),
    });
    const row_rect = box.data().borderRectScale().r;

    horizontalSpace(@src(), index, @as(f32, @floatFromInt(row.depth)) * indent_step);

    if (row.has_children) {
        const toggled = if (row.expanded)
            ds.iconButton(@src(), "tree_open", ds.icons.chevron_down).variant(.ghost).size(.sm).idExtra(index).draw()
        else
            ds.iconButton(@src(), "tree_shut", ds.icons.chevron_right).variant(.ghost).size(.sm).idExtra(index).draw();
        if (toggled) self.tree.toggleExpanded(session.allocator, row.entity) catch {};
    } else {
        horizontalSpace(@src(), index + 0x1000, row_button_width);
    }

    // ⚠ **On the tonal surface, in the tonal ink.** The primary row's fill
    // is `accentSoftHover()`, and the accent on top of it is the one
    // pairing the design system's contrast table does not list — the ink
    // for a tonal surface is `accentOnSoft()`, measured at 4.5:1 or better
    // (dvui-ds `d800c43`).
    const name_color = if (primary)
        theme.accentOnSoft()
    else if (row.matched)
        theme_dvui.onGlass(.primary)
    else
        // Kept only because something under it matched the filter.
        theme_dvui.onGlass(.muted);
    drawKindIcon(index, row.icon, if (row.visible) name_color else theme_dvui.onGlass(.weak));

    if (self.rename_entity == row.entity) {
        self.drawRenameField(session, row.entity, index);
    } else {
        // A Spawner is one row for all its copies: "Balls ×500".
        var label_buffer: [160]u8 = undefined;
        const shown_name = if (row.name.len > 0) row.name else "(unnamed)";
        const label = if (row.copies > 0) std.fmt.bufPrint(&label_buffer, "{s} ×{d}", .{ shown_name, row.copies }) catch shown_name else shown_name;
        dvui.labelNoFmt(@src(), label, .{}, .{
            .id_extra = index,
            .expand = .horizontal,
            .font = if (primary) ds.fontMedium(theme.font_size_md) else ds.font(theme.font_size_md),
            .color_text = .{ .color = if (row.visible) name_color else theme_dvui.onGlass(.weak) },
            .gravity_y = 0.5,
        });
    }

    drawScriptErrorMark(session, row.entity, index);
    self.drawRowChip(session, row, index);

    var id_buffer: [12]u8 = undefined;
    const id_text = std.fmt.bufPrint(&id_buffer, "{d}", .{row.entity}) catch "?";
    dvui.labelNoFmt(@src(), id_text, .{}, .{
        .id_extra = index,
        .font = ds.fontMono(theme.font_size_sm),
        // The name's rule, for the id beside it: on a tonal fill, the
        // tonal ink. The quiet grey read 1.86:1 on the primary row
        // (4.27:1 in the high-contrast theme), which `contrast_tests.zig`
        // found — no table listed the pairing.
        .color_text = .{ .color = if (in_set) theme.accentOnSoft() else theme_dvui.onGlass(.weak) },
        .gravity_y = 0.5,
    });

    // The eye writes `MeshRenderer.visible` through `ops.setComponent`, so
    // hiding something in the tree is the same edit the agent would make and
    // lands in the scene file.
    if (row.hideable) {
        const toggled = if (row.visible)
            ds.iconButton(@src(), "tree_eye", ds.icons.eye).variant(.ghost).size(.sm).idExtra(index).draw()
        else
            ds.iconButton(@src(), "tree_eye_off", ds.icons.eye_off).variant(.ghost).size(.sm).idExtra(index).draw();
        if (toggled) self.setVisible(session, row.entity, !row.visible);
    } else {
        horizontalSpace(@src(), index + 0x2000, row_button_width);
    }

    // The lock is the tree's own state, not the scene's: it only stops the
    // preview's picker offering the entity.
    const lock_toggled = if (row.locked)
        ds.iconButton(@src(), "tree_lock", ds.icons.lock).variant(.ghost).size(.sm).idExtra(index).draw()
    else
        ds.iconButton(@src(), "tree_unlock", ds.icons.lock_open).variant(.ghost).size(.sm).idExtra(index).draw();
    if (lock_toggled) self.tree.toggleLocked(session.allocator, row.entity) catch {};

    {
        var menu = dvui.menu(@src(), .horizontal, .{ .id_extra = index, .gravity_y = 0.5 });
        defer menu.deinit();
        // ⚠ **An ICON, not the character `⋯`.** U+22EF is not in the UI
        // face, so every tree row drew dvui's missing-glyph box — a hollow
        // rectangle where the row menu's handle should be, plainly visible
        // in `tests/ui/drawer@1.75.png`. `ds.icons.ellipsis` is the same
        // mark as a vector, at the size and the square the row's other icon
        // buttons use (`control_height`, `icon_sm`), so the three buttons
        // at the end of a row finally match.
        if (rowMenuButton(index)) |from| {
            // It fades in (docs/EDITOR.md → "Motion"); a pick closes it on the click.
            const fade = motion.fadeIn("row_menu", .menu);
            defer fade.restore();
            var floating = dvui.floatingMenu(@src(), .{ .from = from }, .{});
            defer floating.deinit();
            self.drawRowMenu(ctx, session, row.entity, index, floating);
        }
    }

    // Before `clickedEx` claims it: a left press on the row body is the
    // start of a possible drag-to-reparent.
    self.notePress(row.entity, row_rect);
    const click = dvui.clickedEx(box.data(), .{ .hovered = &hovered });
    box.deinit();
    // Over the row and everything in it, so nothing it holds hides it.
    if (self.drag_line) |line| {
        if (line.entity == row.entity) paintDropLine(row_rect, line);
    }
    if (index + 1 == self.tree.rowSlice().len) self.last_row_bottom = row_rect.y + row_rect.h;
    rowHoverStore(index, hovered);
    // ⚠ The drop target is decided GEOMETRICALLY, never from `hovered`.
    // dvui reports hover for the widget holding the mouse CAPTURE and for
    // no other, so during a drag-to-reparent (the source row captured on
    // press) the source row claimed to be hovered all the way and the drop
    // target was always itself — `finishDrag`'s `target == source` guard
    // then made the whole gesture a silent no-op. `hovered` still drives
    // the row's own highlight, which is what it is for.
    const pointer = dvui.currentWindow().mouse_pt;
    if (row_rect.contains(pointer)) {
        self.hover_entity_next = row.entity;
        self.hover_zone_next = scene_tree.dropZone(row_rect.y, row_rect.h, pointer.y);
    }
    // Right-click is NOT handled here: one `dvui.context` for the whole
    // list sits outside the scroll area (`drawTree`, and the ⚠ there says
    // why a per-row one cannot work).

    if (click) |event| self.selectFromRow(ctx, session, row.entity, event);
}

/// **The row's chip**: the tag in
/// its colour — or, under a `%layer` filter, the collision layer in the
/// neutral tone. A click selects every entity with that tag (on that
/// layer); Ctrl-click adds them to the selection.
pub fn drawRowChip(self: *InspectDrawer, session: *Session, row: scene_tree.Row, index: usize) void {
    const text: []const u8, const colors: tag_chip.Colors = if (self.layer_chips_now) blk: {
        const layer = row.layer orelse return;
        break :blk .{ layer, tag_chip.layerColors() };
    } else blk: {
        if (row.tag.len == 0) return;
        break :blk .{ row.tag, tag_chip.tagColors(tag_colors.resolve(session.project.manifest().editor, row.tag).rgb) };
    };
    const chip = tag_chip.drawChip(index, text, colors);
    if (self.chip_rect_len < self.chip_rects.len) {
        self.chip_rects[self.chip_rect_len] = .{ .entity = row.entity, .rect = chip.rect };
        self.chip_rect_len += 1;
    }
    if (!chip.clicked) return;
    if (self.layer_chips_now) {
        _ = self.selectOnLayer(&session.world, text, chip.ctrl, row.entity);
    } else {
        _ = self.selectTagged(&session.world, text, chip.ctrl, row.entity);
    }
}

/// **Select every entity whose `Tag` is exactly `tag`** — the chip's
/// click and the row menu's "Select all tagged …". `additive` keeps what
/// was selected (Ctrl); `primary`, when it is one of them, stays the
/// primary so the drawer keeps showing the row that was clicked. Answers
/// how many carry the tag.
pub fn selectTagged(self: *InspectDrawer, world: *const World, tag: []const u8, additive: bool, primary: ?Entity) usize {
    var found: [Selection.capacity]Entity = undefined;
    var count: usize = 0;
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        const carried = entity_filter.tagOf(world, entity) orelse continue;
        if (!std.mem.eql(u8, carried, tag)) continue;
        if (count == found.len) break;
        found[count] = entity;
        count += 1;
    }
    self.selectSet(found[0..count], additive, primary);
    return count;
}

/// **Select every entity on the collision layer `layer`** (a `Collider`'s
/// or a `CharacterBody`'s; `default` is the empty one). Same rules as
/// `selectTagged`.
pub fn selectOnLayer(self: *InspectDrawer, world: *const World, layer: []const u8, additive: bool, primary: ?Entity) usize {
    var found: [Selection.capacity]Entity = undefined;
    var count: usize = 0;
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        const on = entity_filter.layerOf(world, entity) orelse continue;
        if (!std.mem.eql(u8, on, layer)) continue;
        if (count == found.len) break;
        found[count] = entity;
        count += 1;
    }
    self.selectSet(found[0..count], additive, primary);
    return count;
}

/// **Select every row the filter matched** — the filter row's "Select N"
/// button. The dimmed rows (kept only as the path to a match) stay out.
/// In row order; the first is the primary. Answers how many.
pub fn selectMatches(self: *InspectDrawer) usize {
    var found: [Selection.capacity]Entity = undefined;
    var count: usize = 0;
    for (self.tree.rowSlice()) |row| {
        if (!row.matched) continue;
        if (count == found.len) break;
        found[count] = row.entity;
        count += 1;
    }
    if (count == 0) return 0;
    const first = found[0];
    self.selectSet(found[0..count], false, first);
    return count;
}

/// Replace (or, `additive`, extend) the selection with `entities` in id
/// order, `primary` made the primary when it is one of them.
pub fn selectSet(self: *InspectDrawer, entities: []Entity, additive: bool, primary: ?Entity) void {
    std.mem.sort(Entity, entities, {}, std.sort.asc(Entity));
    const selection = &self.state.selection;
    if (!additive) selection.clear();
    selection.addMany(entities);
    if (primary) |wanted| {
        if (std.mem.indexOfScalar(Entity, entities, wanted) != null) selection.add(wanted);
    }
    if (selection.primary()) |now| self.range_anchor = now;
}

/// **Colour a tag** — the row menu's swatches: one `set_tag_color` and
/// one direct edit, so it is an `edit:` checkpoint like any other change
/// a person makes by hand. `color` null goes back to the automatic one.
pub fn colourTag(self: *InspectDrawer, session: *Session, tag: []const u8, color: ?[]const u8) void {
    session.ops().setTagColor(.{ .tag = tag, .color = color }) catch |err| {
        log.err("tag colour {s}: {s}", .{ tag, @errorName(err) });
        return;
    };
    if (color) |name| {
        self.noteEdit("Coloured the {s} tag {s}", .{ tag, name });
    } else {
        self.noteEdit("Gave the {s} tag its automatic colour", .{tag});
    }
}

/// A click on a row: plain replaces, Shift takes the range from the anchor,
/// Ctrl toggles — the same three rules the preview's picker follows, through
/// the same `Selection`. A second plain click within the double-click window
/// asks the camera to frame the entity.
pub fn selectFromRow(
    self: *InspectDrawer,
    ctx: *Context,
    session: *Session,
    entity: Entity,
    event: dvui.Event.EventTypes,
) void {
    _ = session;
    const mod: dvui.enums.Mod = switch (event) {
        .mouse => |mouse| mouse.mod,
        .key => |key| key.mod,
        else => .none,
    };
    const mods: ClickModifiers = .{ .shift = mod.shift(), .ctrl = @import("shortcuts.zig").primaryHeld(mod) };
    self.range_anchor = applyRowClick(&self.tree, &self.state.selection, self.range_anchor, entity, mods);
    if (mods.shift or mods.ctrl) return;
    const again = self.last_row_click_entity == entity and
        ctx.now - self.last_row_click_time <= double_click_seconds;
    self.last_row_click_time = ctx.now;
    self.last_row_click_entity = entity;
    if (again) self.focus_request = entity;
}

/// A left press on a row body: remember where a drag would have started.
pub fn notePress(self: *InspectDrawer, entity: Entity, row_rect: dvui.Rect.Physical) void {
    for (dvui.events()) |*event| {
        if (event.handled or event.evt != .mouse) continue;
        const mouse = event.evt.mouse;
        if (mouse.action != .press or mouse.button != .left) continue;
        if (!row_rect.contains(mouse.p)) continue;
        self.drag_source = entity;
        self.drag_start = mouse.p;
    }
}

/// Finish a drag: a left release that `clickedEx` did **not** report as a
/// click on the row it started on, far enough from the press to be a drag.
/// Everything selected (plus the dragged row itself) moves:
///
/// - dropped ON a different row (its middle half): under that row, through
///   `ops.reparent`, which keeps the world transform;
/// - dropped in the GAP above or below a row (its top or bottom quarter),
///   or under the last row: into that position among the siblings there
///   (`placeRows`) — a reorder, and a reparent too when the gap belongs to
///   another parent.
pub fn finishDrag(self: *InspectDrawer, session: *Session) void {
    const source = self.drag_source orelse return;
    for (dvui.events()) |*event| {
        if (event.evt != .mouse) continue;
        const mouse = event.evt.mouse;
        if (mouse.action != .release or mouse.button != .left) continue;
        self.drag_source = null;
        const travelled = @abs(mouse.p.x - self.drag_start.x) + @abs(mouse.p.y - self.drag_start.y);
        if (travelled < click_slop) return;
        // The dragged row comes along even when it was not selected, which
        // is what dragging one row out of a selection has to mean.
        var moving: [Selection.capacity + 1]Entity = undefined;
        var count: usize = 0;
        if (self.state.selection.isSelected(source)) {
            for (self.state.selection.slice()) |entity| {
                moving[count] = entity;
                count += 1;
            }
        } else {
            moving[count] = source;
            count += 1;
        }
        if (self.hover_past_end) {
            const placement = self.tree.placementAtEnd() orelse return;
            self.placeRows(session, moving[0..count], placement, true);
            return;
        }
        const target = self.hover_entity orelse return;
        if (self.hover_zone != .on) {
            const row_index = self.tree.rowIndexOf(target) orelse return;
            const placement = self.tree.placementAt(&session.world, row_index, self.hover_zone) orelse return;
            self.placeRows(session, moving[0..count], placement, false);
            return;
        }
        if (target == source) return;
        self.reparentTo(session, moving[0..count], target);
        return;
    }
}

/// **Put `moving` at a placement between rows** — one `ops.reparent` with
/// an `index` each, in the order the rows are on screen, each landing
/// right after the one before it, keeping every world transform. One
/// caption for the lot: "Moved Crate_3 above Crate_1".
pub fn placeRows(self: *InspectDrawer, session: *Session, moving: []const Entity, placement: scene_tree.Placement, at_end: bool) void {
    var ordered: [Selection.capacity + 1]Entity = undefined;
    const in_rows = self.inRowOrder(moving, ordered[0..moving.len]);
    var legal: [Selection.capacity + 1]Entity = undefined;
    const count = scene_tree.placementTargets(&session.world, placement, in_rows, legal[0..in_rows.len]);
    if (count == 0) return;
    // Both names while they are still where the caption says they were.
    var subject_buffer: [world_mod.Name.max_len + count_text_max]u8 = undefined;
    const subject = subjectText(&subject_buffer, session.world.getName(legal[0]) orelse "", count);
    const named = placement.anchorEntity() orelse placement.parent;
    const anchor_name = if (named) |entity| session.world.getName(entity) orelse "" else "";
    var caption_buffer: [context_mod.DirectEdits.caption_bytes]u8 = undefined;
    const caption = scene_tree.placementCaption(&caption_buffer, subject, placement, anchor_name, at_end);
    // Where each one was, so a drop into the gap they are already in is
    // not recorded as a move nobody made.
    var was_parent: [Selection.capacity + 1]?Entity = undefined;
    var was_index: [Selection.capacity + 1]?usize = undefined;
    for (legal[0..count], 0..) |entity, slot| {
        was_parent[slot] = session.world.getParent(entity);
        was_index[slot] = session.world.siblingIndex(entity);
    }

    var current = placement;
    for (legal[0..count]) |entity| {
        const index = current.indexFor(&session.world, entity);
        session.ops().reparent(.{
            .entity = entity,
            .parent = current.parent,
            .keep_world = true,
            .index = std.math.cast(u32, index) orelse std.math.maxInt(u32),
        }) catch |err| {
            log.err("reparent {d}: {s}", .{ entity, @errorName(err) });
            continue;
        };
        current.anchor = .{ .after = entity };
    }
    const moved = for (legal[0..count], 0..) |entity, slot| {
        if (session.world.getParent(entity) != was_parent[slot]) break true;
        if (session.world.siblingIndex(entity) != was_index[slot]) break true;
    } else false;
    if (!moved) return;
    if (placement.parent) |live| {
        self.tree.reveal(session.allocator, &session.world, live) catch {};
        self.tree.setExpanded(session.allocator, live, true) catch {};
    }
    self.noteEdit("{s}", .{caption});
}

/// `moving` sorted into the order its rows are on screen (entities with no
/// row keep their order, after the rest), into `out`.
pub fn inRowOrder(self: *const InspectDrawer, moving: []const Entity, out: []Entity) []Entity {
    @memcpy(out[0..moving.len], moving);
    const sorted = out[0..moving.len];
    const Order = struct {
        fn before(tree: *const SceneTree, left: Entity, right: Entity) bool {
            const left_row = tree.rowIndexOf(left) orelse std.math.maxInt(usize);
            const right_row = tree.rowIndexOf(right) orelse std.math.maxInt(usize);
            return left_row < right_row;
        }
    };
    std.sort.insertion(Entity, sorted, &self.tree, Order.before);
    return sorted;
}

/// Move `moving` under `parent` (null = the scene root) through
/// `ops.reparent`, one call each, keeping every world transform.
pub fn reparentTo(self: *InspectDrawer, session: *Session, moving: []const Entity, parent: ?Entity) void {
    var legal: [Selection.capacity + 1]Entity = undefined;
    var subject_buffer: [world_mod.Name.max_len + count_text_max]u8 = undefined;
    const count = reparentTargets(&session.world, moving, parent, legal[0..moving.len]);
    if (count == 0) return;
    // The caption names the entity while it still has a name here: "1
    // entity" is true and useless — "Parented Cube_5 under Pile" is what a
    // person recognises in the strip an hour later.
    const subject = subjectText(&subject_buffer, session.world.getName(legal[0]) orelse "", count);
    for (legal[0..count]) |entity| {
        session.ops().reparent(.{ .entity = entity, .parent = parent, .keep_world = true }) catch |err| {
            log.err("reparent {d}: {s}", .{ entity, @errorName(err) });
        };
    }
    if (parent) |live| {
        self.tree.reveal(session.allocator, &session.world, live) catch {};
        self.tree.setExpanded(session.allocator, live, true) catch {};
        self.noteEdit("Parented {s} under {s}", .{
            subject,
            session.world.getName(live) orelse "the parent",
        });
    } else {
        self.noteEdit("Moved {s} to the scene root", .{subject});
    }
}

/// Rename · Duplicate · Add child · Delete, shared by the `⋯` button and the
/// row's right-click menu.
pub fn drawRowMenu(
    self: *InspectDrawer,
    ctx: *Context,
    session: *Session,
    entity: Entity,
    index: usize,
    floating: *dvui.FloatingMenuWidget,
) void {
    self.row_menu_shown = entity;
    const item: dvui.Options = .{ .expand = .horizontal, .id_extra = index };
    if (dvui.menuItemLabel(@src(), "Rename", .{}, item) != null) {
        floating.close();
        self.beginRename(session, entity);
    }
    if (dvui.menuItemLabel(@src(), "Duplicate", .{}, item) != null) {
        floating.close();
        if (!self.state.selection.isSelected(entity)) self.state.select(entity);
        self.runDuplicate(session);
    }
    if (dvui.menuItemLabel(@src(), "Add child", .{}, item) != null) {
        floating.close();
        self.state.select(entity);
        self.palette_open = true;
    }
    // The same `ops.reparent` a drop performs, reachable without a drag —
    // "select the six, right-click Pile, Parent selection here".
    if (dvui.menuItemLabel(@src(), "Parent selection here", .{}, item) != null) {
        floating.close();
        var moving: [Selection.capacity]Entity = undefined;
        var count: usize = 0;
        for (self.state.selection.slice()) |selected_entity| {
            moving[count] = selected_entity;
            count += 1;
        }
        self.reparentTo(session, moving[0..count], entity);
    }
    if (dvui.menuItemLabel(@src(), "Move to scene root", .{}, item) != null) {
        floating.close();
        self.reparentTo(session, &.{entity}, null);
    }
    if (dvui.menuItemLabel(@src(), "Frame", .{}, item) != null) {
        floating.close();
        self.state.select(entity);
        self.focus_request = entity;
    }
    // Tags and layers: select the
    // row's whole group, and colour its tag.
    self.drawRowMenuGroups(session, entity, index, item, floating);
    if (dvui.menuItemLabel(@src(), "Delete", .{}, item) != null) {
        floating.close();
        if (!self.state.selection.isSelected(entity)) self.state.select(entity);
        self.runDelete(session);
    }
    _ = ctx;
}

/// The row menu's tag-and-layer part: "Select all tagged …", "Select all
/// on layer …" and the tag's colour swatches, each only when the row has
/// what it names.
pub fn drawRowMenuGroups(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    index: usize,
    item: dvui.Options,
    floating: *dvui.FloatingMenuWidget,
) void {
    // Copied out of the world before anything below writes to it.
    var tag_copy: [tag_colors.max_tag_bytes]u8 = undefined;
    const tag: ?[]const u8 = if (entity_filter.tagOf(&session.world, entity)) |carried| blk: {
        const kept = tag_copy[0..@min(carried.len, tag_copy.len)];
        @memcpy(kept, carried[0..kept.len]);
        break :blk kept;
    } else null;
    var caption: [96]u8 = undefined;
    if (tag) |word| {
        const text = std.fmt.bufPrint(&caption, "Select all tagged {s}", .{word}) catch "Select all tagged";
        if (dvui.menuItemLabel(@src(), text, .{}, withTag(item, select_tagged_tag)) != null) {
            floating.close();
            _ = self.selectTagged(&session.world, word, false, entity);
        }
    }
    if (entity_filter.layerOf(&session.world, entity)) |layer| {
        const text = std.fmt.bufPrint(&caption, "Select all on layer {s}", .{layer}) catch "Select all on layer";
        if (dvui.menuItemLabel(@src(), text, .{}, withTag(item, select_layer_tag)) != null) {
            floating.close();
            _ = self.selectOnLayer(&session.world, layer, false, entity);
        }
    }
    const word = tag orelse return;
    const theme = ds.tokens.current;
    const text = std.fmt.bufPrint(&caption, "Colour of {s}", .{word}) catch "Tag colour";
    dvui.labelNoFmt(@src(), text, .{}, .{
        .id_extra = index,
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.muted) },
        .padding = ds.paddingXY(layout.snap(theme.space_sm), layout.snap(theme.space_2xs)),
    });
    const choice = tag_chip.drawSwatches(tag_colors.resolve(session.project.manifest().editor, word)) orelse return;
    floating.close();
    switch (choice) {
        .automatic => self.colourTag(session, word, null),
        .named => |name| self.colourTag(session, word, name),
    }
}

/// Start typing a new name for `entity`, seeded with the current one.
pub fn beginRename(self: *InspectDrawer, session: *Session, entity: Entity) void {
    self.rename_entity = entity;
    setBuffer(&self.rename_buffer, session.world.getName(entity) orelse "");
    // The field has to be given the keyboard, or the letters typed into it
    // reach the preview's shortcut table instead (`F2`, then `i` closed the
    // drawer and `e` switched the gizmo mode — the gate run, 2026-09-04).
    self.rename_focus = true;
    self.state.select(entity);
}

/// The in-row name editor. Commits through `ops.rename` on Enter or on
/// losing focus, exactly like the entity card's name field.
pub fn drawRenameField(self: *InspectDrawer, session: *Session, entity: Entity, index: usize) void {
    const result = textFieldEx(@src(), index + 0x400, &self.rename_buffer, .{
        .placeholder = "Name",
        .focus_now = self.rename_focus,
        .select_on_focus = true,
        .compact = true,
    });
    if (result.focused) self.rename_focus = false;
    const typed = trimmed(&self.rename_buffer);
    // ⚠ Never commit while the field is still waiting for focus: on the
    // first frame `focused` is false because dvui applies the focus at the
    // end of it, and a commit there would be a no-op rename of a name
    // nobody had touched — but it would also close the editor.
    if (self.rename_focus) return;
    if (result.enter_pressed or !result.focused) {
        if (typed.len > 0) self.renameTo(session, entity, typed);
        if (result.enter_pressed) self.rename_entity = null;
    }
}

/// **The rename verb** — the row's field, the entity card's name field and
/// the tests all go through it, so one `ops.rename` and one caption serve
/// every door. A name that did not change does nothing at all.
pub fn renameTo(self: *InspectDrawer, session: *Session, entity: Entity, name: []const u8) void {
    const stored = session.world.getName(entity) orelse "";
    if (name.len == 0 or std.mem.eql(u8, name, stored)) return;
    // The old name is a slice into the ECS store the rename is about to
    // rewrite: copy it before the op, not after.
    var was: [world_mod.Name.max_len + 1]u8 = @splat(0);
    setBuffer(&was, stored);
    session.ops().rename(entity, name) catch |err| {
        log.err("rename {d}: {s}", .{ entity, @errorName(err) });
        return;
    };
    self.noteEdit("Renamed {s} to {s}", .{ trimmed(&was), name });
}

/// Up / Down / Left / Right / Enter / F2 while the tree is on screen.
///
/// The decisions live in `scene_tree.SceneTree.handleKey`; this only turns
/// dvui events into them. It runs at the very end of the frame and skips
/// events something else already claimed, so a text entry, a number box and
/// the rename field all keep their own arrow keys. `ctx.text_input_active`
/// is the same gate `I` and Esc use in the preview.
pub fn handleTreeKeys(self: *InspectDrawer, ctx: *Context, session: *Session) void {
    if (self.rename_entity != null or self.palette_open or ctx.text_input_active) return;
    // **Only where the person is** (Phase 16): the keyboard is in the
    // drawer, or the pointer is over it. Everywhere else the arrows are
    // dvui's — the nearest control in that direction — and with the drawer
    // open they used to move the tree's selection from anywhere.
    if (!self.treeHasKeys()) return;
    for (dvui.events()) |*event| {
        if (event.handled or event.evt != .key) continue;
        const key = event.evt.key;
        if (key.action != .down and key.action != .repeat) continue;
        if (key.mod.control() or key.mod.command() or key.mod.has(.lalt) or key.mod.has(.ralt)) continue;
        const action: scene_tree.KeyAction = switch (key.code) {
            .up => .up,
            .down => .down,
            .left => .left,
            .right => .right,
            .enter, .kp_enter, .f2 => .rename,
            else => continue,
        };
        event.handled = true;
        const outcome = self.tree.handleKey(
            session.allocator,
            &session.world,
            &self.state.selection,
            action,
        ) catch continue;
        switch (outcome) {
            .none => {},
            .toggled => self.follow_primary = true,
            .moved => |entity| {
                self.range_anchor = entity;
                self.follow_primary = true;
            },
            .rename => |entity| self.beginRename(session, entity),
        }
    }
}

/// Whether the tree's keys are the person's: the keyboard is in the
/// drawer's panel, or the pointer is over the drawer.
pub fn treeHasKeys(self: *const InspectDrawer) bool {
    if (self.panel_id) |id| {
        if (keyboard_focus.inPanel(id)) return true;
    }
    return self.chrome.drawn and self.chrome.drawer.contains(dvui.currentWindow().mouse_pt);
}

/// The eye: one partial `set_component` on `MeshRenderer`.
pub fn setVisible(self: *InspectDrawer, session: *Session, entity: Entity, visible_now: bool) void {
    const fields_json = visibleJson(visible_now);
    session.ops().setComponent(.{
        .entity = entity,
        .component = "MeshRenderer",
        .fields_json = fields_json,
    }) catch |err| {
        log.err("visible {d}: {s}", .{ entity, @errorName(err) });
        return;
    };
    recordPlayEdit(&session.play_changes, session.play_state, entity, "MeshRenderer", fields_json);
    // The eye writes the scene file, so it is a checkpoint. The lock beside
    // it is not: that one is the tree's own view state.
    self.noteEdit("{s} {s}", .{
        if (visible_now) "Showed" else "Hid",
        session.world.getName(entity) orelse "an entity",
    });
}

/// `Ctrl+D` and the row menu: **one `ops.duplicate`** over the selection,
/// then the new roots are selected so the next drag moves the copies.
/// The rule it follows — subtrees, `_2`/`_3` names, a selected child of a
/// selected parent copied once — is written down and unit-tested in
/// `scene/hierarchy.zig` (`duplicatePlan`).
pub fn runDuplicate(self: *InspectDrawer, session: *Session) void {
    const roots = self.state.selection.slice();
    if (roots.len == 0) return;
    // Read the SOURCE's name before the copies replace the selection: what
    // a person duplicated is what they will look for in the strip, and
    // "Duplicated Cube_4" five times in a row coalesces into "Duplicated
    // Cube_4 x5" rather than the meaningless "Duplicated 2 entities".
    var subject_buffer: [world_mod.Name.max_len + count_text_max]u8 = undefined;
    const subject = if (self.duplicateChainSubject(roots)) |chained|
        chained
    else
        subjectText(&subject_buffer, session.world.getName(roots[0]) orelse "", roots.len);
    const allocator = session.allocator;
    const copies = session.ops().duplicate(allocator, roots) catch |err| {
        log.err("duplicate: {s}", .{@errorName(err)});
        return;
    };
    defer allocator.free(copies);
    if (copies.len == 0) return;
    self.noteEdit("Duplicated {s}", .{subject});
    self.rememberDuplicateChain(subject, copies);
    self.state.selection.clear();
    self.state.selection.addMany(copies);
    if (self.state.selection.primary()) |first| self.range_anchor = first;
}

/// True when `descriptor` is the field a harness asked to tag.
pub fn fieldIsTagged(self: *const InspectDrawer, meta: *const ComponentMeta, descriptor: *const FieldDescriptor) bool {
    const want = self.tag_field orelse return false;
    return std.mem.eql(u8, want.component, meta.name) and std.mem.eql(u8, want.field, descriptor.name);
}

/// The name a chained duplicate keeps: non-null when this press is copying
/// exactly one entity the LAST press produced, i.e. the person is pressing
/// `Ctrl+D` again on the crate they just copied.
pub fn duplicateChainSubject(self: *const InspectDrawer, roots: []const Entity) ?[]const u8 {
    if (roots.len != 1 or self.duplicate_subject_len == 0) return null;
    for (self.duplicate_chain[0..self.duplicate_chain_len]) |copy| {
        if (copy == roots[0]) return self.duplicate_subject[0..self.duplicate_subject_len];
    }
    return null;
}

/// Remember what this duplicate was called and what it produced, so the
/// next press can tell "again" from "something else".
pub fn rememberDuplicateChain(self: *InspectDrawer, subject: []const u8, copies: []const Entity) void {
    // ⚠ `subject` may BE this buffer: a chained press reuses the name the
    // last one stored (`duplicateChainSubject` returns a slice of it), and
    // `@memcpy` with aliasing arguments is illegal behaviour — a safety
    // build traps `@memcpy arguments alias` and the editor dies on the
    // SECOND `Ctrl+D` (found live 2026-09-05, not by any test).
    const length = @min(subject.len, self.duplicate_subject.len);
    const own: []const u8 = &self.duplicate_subject;
    if (subject.ptr != own.ptr) @memcpy(self.duplicate_subject[0..length], subject[0..length]);
    self.duplicate_subject_len = length;
    self.duplicate_chain_len = @min(copies.len, self.duplicate_chain.len);
    @memcpy(self.duplicate_chain[0..self.duplicate_chain_len], copies[0..self.duplicate_chain_len]);
}

/// `Delete` and the row menu: destroy the selection **and everything under
/// it**, deepest first. `World.destroyEntity` orphans children rather than
/// cascading, and a child left behind at the scene root is never what
/// "delete this" meant.
pub fn runDelete(self: *InspectDrawer, session: *Session) void {
    const doomed = self.state.selection.slice();
    if (doomed.len == 0) return;
    // The caption names what is about to go while it still exists.
    var subject_buffer: [world_mod.Name.max_len + count_text_max]u8 = undefined;
    const subject = subjectText(
        &subject_buffer,
        if (self.state.selection.primary()) |one| session.world.getName(one) orelse "" else "",
        doomed.len,
    );
    self.noteEdit("Deleted {s}", .{subject});
    const allocator = session.allocator;
    const order = hierarchy.subtree(allocator, &session.world, doomed) catch |err| {
        log.err("delete: {s}", .{@errorName(err)});
        return;
    };
    defer allocator.free(order);
    // `subtree` is parent-first, so deleting it back to front takes the
    // children before their parents.
    var index = order.len;
    while (index > 0) {
        index -= 1;
        session.ops().destroy(order[index]) catch |err| {
            log.err("destroy {d}: {s}", .{ order[index], @errorName(err) });
        };
    }
    self.state.selection.clear();
    self.range_anchor = null;
    self.rename_entity = null;
    self.delete_armed_at = -1000;
}
