//! The inspect drawer's small widgets: tooltips and dividers, the value wraps that
//! tag a field for a harness, the dropdowns, the row buttons and icons, the drop
//! line, and `textFieldEx`, the text entry every value box is drawn with.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const list_find = @import("list_find.zig");
const long_list = @import("drawer_long_list.zig");
const import_card = @import("import_card.zig");
const theme_dvui = @import("theme_dvui.zig");
const scene_set = @import("../scene/scene_set.zig");
/// Only for `noteTextWidth`: what a field shows and how wide that is, so the
/// layout lint can say "this box is narrower than its value" (`ui_lint.clipped`).
const ui_dump = @import("ui_dump.zig");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const scene_tree = @import("scene_tree.zig");
const Entity = api.Entity;
const ComponentMeta = component_meta.ComponentMeta;

const inspect_drawer = @import("inspect_drawer.zig");
const drawer_fields = @import("drawer_fields.zig");
const drawer_layout = @import("drawer_layout.zig");
const row_height = inspect_drawer.row_height;
const indent_step = inspect_drawer.indent_step;
const row_button_width = inspect_drawer.row_button_width;
const control_height = inspect_drawer.control_height;
const add_limit = inspect_drawer.add_limit;
const tree_script_error_tag = inspect_drawer.tree_script_error_tag;
const mixed_text = inspect_drawer.mixed_text;
const value_margin = drawer_fields.value_margin;
const writeNumberTextFitting = drawer_fields.writeNumberTextFitting;
const text_caret_slack = drawer_layout.text_caret_slack;
const lane_padding_x = drawer_layout.lane_padding_x;
const lane_content_floor = drawer_layout.lane_content_floor;

/// A field's `FieldDescriptor.tooltip` on hover. `ds.tooltip` cannot be given an
/// `id_extra`, and every field row shares one call site, so this themes
/// `dvui.tooltip` directly rather than colliding ids.
pub fn fieldTooltip(src: std.builtin.SourceLocation, key: usize, over: dvui.Rect.Physical, text: []const u8) void {
    const theme = ds.tokens.current;
    dvui.tooltip(src, .{ .active_rect = over }, "{s}", .{text}, .{
        .id_extra = key,
        .color_fill = .{ .color = theme.surface_2 },
        .background = true,
        .corners = dvui.CornerRect.round(theme.radius_md),
        .border = dvui.Rect.all(theme.border_width),
        .color_border = .{ .color = theme.border },
        .color_text = .{ .color = theme_dvui.onGlass(.primary) },
        .font = ds.font(theme.font_size_md),
        .padding = ds.paddingXY(theme.space_sm, theme.space_3xs),
        .max_size_content = .{ .w = 260, .h = dvui.max_float_safe },
    });
}

pub fn divider(src: std.builtin.SourceLocation) void {
    const theme = ds.tokens.current;
    var line = dvui.box(src, .{}, .{
        .expand = .horizontal,
        // A hairline is the one thing that MUST be a whole physical pixel: at
        // 175 % an unsnapped one is two grey rows instead of one, and it pushes
        // everything under it — here the whole property panel — three quarters
        // of a pixel off the grid.
        .min_size_content = .{ .w = 0, .h = layout.snap(theme.border_width) },
        .background = true,
        .color_fill = .{ .color = theme.border_subtle },
    });
    line.deinit();
}

/// **The box a value widget sits in**, so that a checkbox, a slider and a
/// vector row start where a text entry and a dropdown start (`value_margin`)
/// and share the row's centre line. dvui gives its own input widgets that
/// margin in their `defaults`; the design system's builders expose no door for
/// either, so this is the editor's side of "one left edge per card".
///
/// The caller owns the returned box and must `deinit` it.
/// `valueWrap` with the row's TAG on it (`import_card.rowTag`), so a scenario
/// can aim at one sidecar key by name. `field` is comptime because a tag is a
/// comptime string.
pub fn taggedValueWrap(src: std.builtin.SourceLocation, key: usize, field: import_card.Field) *dvui.BoxWidget {
    const tag = switch (field) {
        inline else => |known| comptime import_card.rowTag(known),
    };
    return dvui.box(src, .{ .dir = .horizontal }, .{
        .id_extra = key,
        .expand = .horizontal,
        .margin = .{ .x = layout.snap(value_margin), .w = layout.snap(value_margin) },
        .gravity_y = 0.5,
        .tag = tag,
    });
}

/// How tall the "+N more" chip beside a multi-selection's name is, in logical
/// pixels: on the 4 px grid and a whole number of physical pixels at 1.75, so
/// centred in a `control_height` row its edges land on the grid too.
pub const chip_height: f32 = 20;

/// The side of `ds.checkbox`'s `sm` box, in logical pixels (dvui-ds
/// `checkbox.boxSize(.sm)`), which the indeterminate state is drawn over.
const checkbox_sm_side: f32 = 16;

/// **An indeterminate checkbox**: the design system's checkbox has two states,
/// and a field the selected entities disagree on needs a third. It is painted
/// here, over the checkbox's own (empty) box — a greyed square of the `sm` box's
/// size with a dash across it — centred on `cell`, the box the checkbox is the
/// only child of: the checkbox pads its box evenly on every side, so the two
/// share a centre. Every edge is snapped to a whole physical pixel.
pub fn drawIndeterminate(cell: dvui.RectScale) void {
    const theme = ds.tokens.current;
    const scale = cell.s;
    if (!(scale > 0) or cell.r.w <= 0 or cell.r.h <= 0) return;
    const center = cell.r.center();
    const side = @round(checkbox_sm_side * scale);
    const square: dvui.Rect.Physical = .{
        .x = @round(center.x - side / 2),
        .y = @round(center.y - side / 2),
        .w = side,
        .h = side,
    };
    square.fill(dvui.CornerRect.Physical.round(theme.radius_sm * scale), .{
        .color = .{ .color = theme_dvui.onGlass(.weak) },
        .fade = 1.0,
    });
    const dash_width = @round(side / 2);
    const dash_height = @max(1, @round(2 * scale));
    const dash: dvui.Rect.Physical = .{
        .x = square.x + @round((side - dash_width) / 2),
        .y = square.y + @round((side - dash_height) / 2),
        .w = dash_width,
        .h = dash_height,
    };
    dash.fill(.{}, .{ .color = .{ .color = theme.surface_0 } });
}

pub fn valueWrap(src: std.builtin.SourceLocation, key: usize, expand: dvui.Options.Expand) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal }, .{
        .id_extra = key,
        .expand = expand,
        .margin = .{ .x = layout.snap(value_margin), .w = layout.snap(value_margin) },
        .gravity_y = 0.5,
    });
}

/// **One dropdown of the property grid**, at the height and margin every other
/// value widget has.
///
/// ⚠ It reaches `dvui.dropdown` rather than `ds.dropdown` for the same reason
/// `fieldTooltip` and `drawKindIcon` reach past their builders: the design
/// system's builder exposes style, size, placeholder and `id_extra` and no door
/// for a METRIC. Its own padding gives a `sm` dropdown a 32.3 px height — a
/// third of a pixel at 175 %, which put the dropdown's bottom, the next field
/// row and the whole card under it off the physical grid. Every colour, radius,
/// border and font here is still a token; only the two numbers a token cannot
/// know are the editor's. When `ds.dropdown` takes a height, this goes back to
/// one line.
/// **The tag on each CHOICE of whichever dropdown is open**, `menu-item-<n>`.
///
/// dvui draws a dropdown's choices in a floating menu whose items carry no tag,
/// so a headless test could only reach "load scene" by computing where the menu
/// landed — arithmetic over `drop_adjust`, the item height and the font, i.e. a
/// test that agrees with a broken layout. Every picker in the drawer goes
/// through `fieldDropdown`, only one dropdown can be open at a time (dvui closes
/// the others), and a tag has to be unique within a frame — so one set of tags
/// serves all of them, and `dvui.tagGet("menu-item-3")` is the fourth entry of
/// the menu that is open right now.
pub const max_tagged_items: usize = add_limit;
pub const item_tags = blk: {
    // One comptimePrint per tag: the quota grows with the list.
    @setEvalBranchQuota(max_tagged_items * 400);
    var out: [max_tagged_items][:0]const u8 = undefined;
    for (0..max_tagged_items) |index| {
        out[index] = std.fmt.comptimePrint("menu-item-{d}", .{index});
    }
    break :blk out;
};

pub fn fieldDropdown(
    src: std.builtin.SourceLocation,
    key: usize,
    choice: *usize,
    entries: []const []const u8,
    placeholder: []const u8,
    inside_cell: bool,
) bool {
    return fieldDropdownTagged(src, key, choice, entries, placeholder, inside_cell, null);
}

/// **What each entry of a picker is, beyond its label.** Both slices are
/// parallel to `entries` and either may be empty.
pub const EntryInfo = struct {
    /// One sentence per entry, shown while the pointer rests on it. The
    /// Add-component picker fills it from `ComponentMeta.description`, which is
    /// the same sentence `docs/PROJECT_FORMAT.md`, the agent's schema and the
    /// field tooltips use — one source.
    tooltips: []const []const u8 = &.{},
    /// True where the entry is a GROUP HEADING rather than a choice: it draws
    /// as a caption, cannot be picked, and never becomes the dropdown's label.
    headings: []const bool = &.{},
    /// **The selected entities disagree on this value**: the dropdown shows no
    /// choice — the greyed dash, dvui's placeholder — and any entry picked is a
    /// write, even the one the primary already has.
    mixed: bool = false,
    /// The words people use for each entry that its name, its heading and its
    /// tooltip lack (`ComponentMeta.also`). Only the search of a long list reads
    /// them.
    also: []const []const u8 = &.{},
    /// Entry 0 is what the closed dropdown says ("Add component"), not a choice:
    /// a long list leaves it out.
    invitation: bool = false,
    /// What a long list's search says while it is empty, and what it calls one
    /// entry when nothing is left.
    placeholder: []const u8 = "Search",
    noun: []const u8 = "choice",

    pub fn tooltipAt(self: EntryInfo, index: usize) []const u8 {
        if (index >= self.tooltips.len) return "";
        return self.tooltips[index];
    }

    pub fn alsoAt(self: EntryInfo, index: usize) []const u8 {
        if (index >= self.also.len) return "";
        return self.also[index];
    }

    pub fn isHeading(self: EntryInfo, index: usize) bool {
        if (index >= self.headings.len) return false;
        return self.headings[index];
    }
};

pub fn fieldDropdownTagged(
    src: std.builtin.SourceLocation,
    key: usize,
    choice: *usize,
    entries: []const []const u8,
    placeholder: []const u8,
    inside_cell: bool,
    tag: ?[]const u8,
) bool {
    return fieldDropdownRich(src, key, choice, entries, placeholder, inside_cell, tag, .{});
}

/// **The drawer's dropdown.** Up to ten choices open as dvui's menu; more than
/// that open with a search on top of them (`drawer_long_list.zig`), which finds a
/// choice by its name, its heading, its tooltip and `info.also`. An entry keeps
/// its number, and so its `item_tags`, whatever is typed.
pub fn fieldDropdownRich(
    src: std.builtin.SourceLocation,
    key: usize,
    choice: *usize,
    entries: []const []const u8,
    placeholder: []const u8,
    inside_cell: bool,
    tag: ?[]const u8,
    info: EntryInfo,
) bool {
    const theme = ds.tokens.current;
    if (entries.len == 0) return false;
    if (choice.* >= entries.len) choice.* = entries.len - 1;
    const font = ds.font(theme.font_size_md);
    const edge = layout.snap(theme.border_width);
    // Snapped DOWN, then the content takes what is left — the same arithmetic
    // and the same reason as `textFieldEx`: `ds.paddingXY` rounds an inset UP
    // to a whole physical pixel, so a padding derived from the height no longer
    // reproduces that height, and the dropdown came out 28.23 logical (0.4 of a
    // physical pixel at 175 %) with the field row and every row under it
    // inheriting the fraction.
    const line = font.textHeight();
    const pad_y = layout.snapDown(@max(0, (control_height - line - 2 * edge) / 2));
    const content_h = @max(line, control_height - 2 * pad_y - 2 * edge);
    _ = placeholder;
    const options: dvui.Options = .{
        .id_extra = key,
        .tag = tag,
        .color_fill = .{ .color = theme.surface_2 },
        .color_border = .{ .color = theme.border_input },
        .border = dvui.Rect.all(edge),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .color_text = .{ .color = theme_dvui.onGlass(.primary) },
        .padding = ds.paddingXY(layout.snap(theme.space_md), pad_y),
        .margin = if (inside_cell) .{} else dvui.Rect.all(layout.snap(value_margin)),
        .font = font,
        // ⚠ No height clamp. `DropdownWidget` splits the options between an
        // outer menu and an inner item, and a `max_size_content.h` reaches the
        // INNER one — the dropdown then draws 13 px tall with its own content
        // rect at zero height, which the layout rules cannot see and a person
        // cannot miss. The height comes from the padding above, and only from
        // there.
        .min_size_content = .{ .w = 160, .h = content_h },
        // ⚠ Centred, and its own top or bottom edge is off the grid at 175 %
        // either way: `DropdownWidget` derives its height from the FONT's line
        // box (13.371 logical = 23.4 physical) and takes no `min_size_content.h`
        // — moving it to the top of the cell only moves the fraction from the
        // top edge to the bottom one. Centred is the better-looking half of an
        // equal trade; the fix belongs in the design system (see the ds request
        // list).
        .gravity_y = 0.5,
    };
    // ⚠ **Not `dvui.dropdown`** — the same widget, opened by hand, so each
    // CHOICE can carry a tag (`item_tags`). dvui's one-call helper draws the
    // choices through `addChoiceLabel`, which passes no tag, and a menu nothing
    // can name is a menu no headless test can click.
    var dropped: dvui.DropdownWidget = undefined;
    // Mixed: no selected index, so dvui draws its PLACEHOLDER — the dash, at
    // its own greyed opacity — where the choice's name would be.
    if (info.mixed) {
        dropped.init(src, .{ .selected_index = null, .placeholder = mixed_text }, options);
    } else {
        dropped.init(src, .{ .selected_index = choice.*, .label = entries[choice.*] }, options);
    }
    // What the dropdown shows, in the dump: the choice's name, or the dash.
    ui_dump.noteText(dropped.data().id.asU64(), if (info.mixed) mixed_text else entries[choice.*]);
    var picked = false;
    if (list_find.needed(long_list.choicesIn(entries, &info))) {
        // Too many to read at a glance: the same list under a search.
        if (long_list.draw(&dropped, choice.*, entries, &info)) |index| {
            choice.* = index;
            picked = true;
        }
    } else if (dropped.dropped()) {
        for (entries, 0..) |entry, index| {
            if (info.isHeading(index)) {
                // A heading is not a choice: it is a caption between them, so
                // it takes no menu item, answers no click and can never become
                // the dropdown's own label.
                dvui.labelNoFmt(@src(), entry, .{}, .{
                    .id_extra = index,
                    .font = ds.fontMedium(theme.font_size_md),
                    .color_text = .{ .color = theme.accent },
                    .padding = ds.paddingXY(layout.snap(theme.space_md), layout.snap(theme.space_2xs)),
                });
                continue;
            }
            var item = dropped.addChoice();
            defer item.deinit();
            dvui.labelNoFmt(@src(), entry, .{}, item.data().options.strip().override(item.style()).override(.{
                .tag = if (index < max_tagged_items) item_tags[index] else null,
            }));
            const tooltip = info.tooltipAt(index);
            if (tooltip.len > 0) {
                // The same tooltip a field label gets, over the menu item: what
                // a component IS belongs beside the name you are choosing, not
                // in a doc you have to go and find.
                fieldTooltip(@src(), index, item.data().rectScale().r, tooltip);
            }
            if (item.activeRect() != null) {
                dropped.close();
                choice.* = index;
                picked = true;
            }
        }
    }
    dropped.deinit();
    return picked;
}

/// A blank box `height` logical pixels tall (the tree's virtual-scroll padding).
pub fn verticalSpace(src: std.builtin.SourceLocation, height: f32) void {
    if (height <= 0) return;
    var box = dvui.box(src, .{}, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
    });
    box.deinit();
}

/// A blank box `width` logical pixels wide (a row's indent, or a missing button).
pub fn horizontalSpace(src: std.builtin.SourceLocation, id_extra: usize, width_px: f32) void {
    if (width_px <= 0) return;
    var box = dvui.box(src, .{}, .{
        .id_extra = id_extra,
        .min_size_content = .{ .w = width_px, .h = 0 },
        .max_size_content = .{ .w = width_px, .h = dvui.max_float_safe },
    });
    box.deinit();
}

/// A tree row's type glyph. `ds.icon` has no `id_extra` and every row shares one
/// call site, so this reaches `dvui.icon` directly — the same reason
/// `fieldTooltip` below does.
/// **The tree row's `⋯` handle**, drawn as `ds.icons.ellipsis` in a square the
/// size of the eye and the lock beside it. Answers the rect the row menu should
/// hang from, or null when it is not open.
///
/// `dvui.menuItemIcon` rather than `ds.iconButton`: the handle has to BE the
/// menu item, or the menu has nothing to anchor to and nothing to keep open.
pub fn rowMenuButton(index: usize) ?dvui.Rect.Natural {
    const theme = ds.tokens.current;
    const source = ds.Source.namedIcon("tree_row_menu", ds.icons.ellipsis);
    const resolved = source.resolveToTvg() orelse return null;
    const size = layout.snap(theme.icon_sm);
    const pad = layout.snapDown(@max(0, (control_height - size) / 2));
    return dvui.menuItemIcon(@src(), resolved.name, resolved.bytes, .{ .submenu = true }, .{
        .id_extra = index,
        .min_size_content = .{ .w = size, .h = size },
        .padding = ds.padding(pad),
        .margin = dvui.Rect.all(0),
        .corners = dvui.CornerRect.round(theme.radius_sm),
        .color_text = .{ .color = theme_dvui.onGlass(.weak) },
        .gravity_y = 0.5,
    });
}

/// The `Prefab` link component: shown as the drawer's prefab card, never as a
/// card of its own and never in the label column's measure.
pub fn isPrefabLink(meta: *const ComponentMeta) bool {
    return meta.type_id == components.prefab_meta.type_id;
}

/// One tag per scene header (`tree.scene.0` is the base), comptime because a
/// dvui tag must outlive the frame.
pub fn sceneHeaderTag(group: u8) []const u8 {
    const tags = comptime blk: {
        @setEvalBranchQuota(20_000);
        var list: [scene_set.max_loaded][]const u8 = undefined;
        for (0..scene_set.max_loaded) |index| list[index] = "tree.scene." ++ std.fmt.comptimePrint("{d}", .{index});
        break :blk list;
    };
    return tags[@min(group, scene_set.max_loaded - 1)];
}

pub fn drawSceneIcon(id_extra: usize, color: dvui.Color) void {
    const resolved = ds.Source.namedIcon("tree_kind_scene", ds.icons.layers).resolveToTvg() orelse return;
    const size = layout.snap(ds.tokens.current.icon_sm);
    dvui.icon(@src(), resolved.name, resolved.bytes, .{
        .fill_color = .{ .color = color },
        .stroke_color = .{ .color = color },
    }, .{
        .id_extra = id_extra,
        .min_size_content = .{ .w = size, .h = size },
        .gravity_y = 0.5,
    });
}

pub fn drawKindIcon(id_extra: usize, kind: scene_tree.IconKind, color: dvui.Color) void {
    const source = switch (kind) {
        .camera => ds.Source.namedIcon("tree_kind_camera", ds.icons.camera),
        .light => ds.Source.namedIcon("tree_kind_light", ds.icons.lightbulb),
        .particles => ds.Source.namedIcon("tree_kind_particles", ds.icons.sparkles),
        .sprite => ds.Source.namedIcon("tree_kind_sprite", ds.icons.image),
        .mesh => ds.Source.namedIcon("tree_kind_mesh", ds.icons.box),
        .label => ds.Source.namedIcon("tree_kind_label", ds.icons.case_sensitive),
        .audio => ds.Source.namedIcon("tree_kind_audio", ds.icons.volume_2),
        .empty => ds.Source.namedIcon("tree_kind_empty", ds.icons.square_dashed),
        .prefab => ds.Source.namedIcon("tree_kind_prefab", ds.icons.component),
        .environment => ds.Source.namedIcon("tree_kind_environment", ds.icons.cloud_sun),
    };
    const resolved = source.resolveToTvg() orelse return;
    const size = layout.snap(ds.tokens.current.icon_sm);
    dvui.icon(@src(), resolved.name, resolved.bytes, .{
        .fill_color = .{ .color = color },
        .stroke_color = .{ .color = color },
    }, .{
        .id_extra = id_extra,
        .min_size_content = .{ .w = size, .h = size },
        .gravity_y = 0.5,
    });
}

/// **A runtime error, in the tree**:
/// the row of an entity whose script failed since the last Stop carries the
/// alert in the error colour, so the entity is found where the person is
/// looking without a search. The session's own list decides, so the row lights
/// the frame the failure is recorded and goes dark at Stop.
pub fn drawScriptErrorMark(session: *Session, entity: Entity, id_extra: usize) void {
    const failures = session.scriptErrors();
    var failed = false;
    for (failures) |failure| {
        if (failure.entity == entity) failed = true;
    }
    if (!failed) return;
    const resolved = ds.Source.namedIcon("tree_script_error", ds.icons.circle_alert).resolveToTvg() orelse return;
    const color = ds.tokens.current.destructive;
    const size = layout.snap(ds.tokens.current.icon_sm);
    dvui.icon(@src(), resolved.name, resolved.bytes, .{
        .fill_color = .{ .color = color },
        .stroke_color = .{ .color = color },
    }, .{
        .id_extra = id_extra,
        .min_size_content = .{ .w = size, .h = size },
        .gravity_y = 0.5,
        .tag = if (failures[0].entity == entity) tree_script_error_tag else null,
    });
}

/// Entity-list row hover, remembered a frame (the fill is painted before this
/// frame's hover is known) — the pattern `welcome.zig` uses for its recent rows.
pub fn rowHoveredLast(index: usize) bool {
    const key: dvui.Id = @fromBackingInt(@intCast(0x5100 + index));
    return dvui.dataGetPtrDefault(null, key, "_zg_hover", bool, false).*;
}

pub fn rowHoverStore(index: usize, hovered: bool) void {
    const key: dvui.Id = @fromBackingInt(@intCast(0x5100 + index));
    dvui.dataGetPtrDefault(null, key, "_zg_hover", bool, false).* = hovered;
}

/// **The insertion line of a drop between rows**: the accent colour along the
/// row's top or bottom edge, inside the row (the neighbour drawn after it
/// cannot paint over it), starting where a row at the line's depth draws its
/// icon — so an indented line reads "as a child" and a flush one "beside".
/// Painted, not a widget: it is feedback during a drag, and nothing may click
/// it. Every edge on a whole physical pixel (`layout.snap`).
pub fn paintDropLine(row_rect: dvui.Rect.Physical, line: scene_tree.DropLine) void {
    const theme = ds.tokens.current;
    const scale = dvui.windowNaturalScale();
    const thickness = layout.snap(drop_line_width) * scale;
    const depth: f32 = @floatFromInt(line.depth);
    const inset = @round((theme.space_2xs + depth * indent_step + row_button_width) * scale);
    const top = switch (line.edge) {
        .top => row_rect.y,
        .bottom => row_rect.y + row_rect.h - thickness,
    };
    const rect: dvui.Rect.Physical = .{
        .x = @round(row_rect.x + inset),
        .y = @round(top),
        .w = @max(0, @round(row_rect.w - inset)),
        .h = thickness,
    };
    rect.fill(.{}, .{ .color = .{ .color = theme.accent } });
}

/// How thick the insertion line is, in logical pixels.
const drop_line_width: f32 = 2;

/// What a text field reported this frame.
pub const FieldResult = struct {
    enter_pressed: bool,
    focused: bool,
};

/// A single-line field styled like the design system's `textInput` but
/// reporting Enter and focus, which the drawer needs to commit on blur. (The DS
/// builder draws only; `welcome.zig` keeps its own copy for the same reason.)
pub fn textField(
    src: std.builtin.SourceLocation,
    id_extra: usize,
    buffer: []u8,
    placeholder: []const u8,
) FieldResult {
    return textFieldEx(src, id_extra, buffer, .{ .placeholder = placeholder });
}

/// What a caller may vary about one field.
pub const FieldOpts = struct {
    placeholder: []const u8 = "",
    /// Take the keyboard this frame (`F2` on a tree row). Focusing is
    /// idempotent, so a caller keeps asking until `FieldResult.focused`.
    focus_now: bool = false,
    /// Only these characters may be typed (a number field's digits).
    filter: ?[]const u8 = null,
    /// Fit inside a 22 px tree row: the design system's `sm` padding is 6 px
    /// top and bottom, which with a 12 px font needs 28 and leaves the text
    /// clipped out of sight in a row that is 22.
    compact: bool = false,
    /// A dvui `tag` for this widget, so a test can aim a real mouse at it
    /// (`pane_test_harness.moveToTag`). Null everywhere but the one field a
    /// harness asked for; a tag must be unique per frame.
    tag: ?[]const u8 = null,
    /// **Fill the cell it is in, whatever the text says.** A vector lane draws
    /// its entry inside a box of exactly the width the row budgeted, and the
    /// entry must take that width and no more.
    ///
    /// ⚠ Without it, a dvui text entry's minimum size grows with the text it
    /// holds and a horizontal box does not shrink its children — it overflows
    /// and its LAST child simply is not drawn. So a `vec3` whose X lane held
    /// `0.65175986` pushed the Z lane off the drawer's edge, and a `vec4` (a
    /// quaternion) lost its W lane every time (175 %, gate run 2026-09-04). A
    /// lane's width comes from the ROW, never from its content.
    fill_cell: bool = false,
    /// **Take exactly this width** rather than a share of what is left. Two
    /// expanding children of one row split the leftover in half, and half of an
    /// odd number is a quarter of a physical pixel at 175 %; a ranged field's
    /// number box takes a fixed width so the slider beside it absorbs the
    /// remainder instead.
    ///
    /// ⚠ It is a FLOOR that the field's own text can raise, never a ceiling —
    /// see `min_text`.
    fixed_width: ?f32 = null,
    /// **The widest text this field must be able to show**, whatever it happens
    /// to hold this frame. Measured at the field's own font and turned into a
    /// content-width floor, so the box is never narrower than its value.
    ///
    /// A number box is the case that needs it: it shows a rounded spelling at
    /// rest and the EXACT one the moment it takes the keyboard
    /// (`writeExactNumberText`), and a person may type a minus in front of
    /// either. Sizing to what is on screen right now would make the box jump
    /// on focus and clip on the way. `numberField` fills this in; a field with
    /// a unit would put the unit in it too.
    min_text: []const u8 = "",
    /// **Take what the row has left, however long the text or the hint is**: the
    /// field asks for `field_min_width` alone, so a button after it keeps its
    /// place (the console's line and its Watch).
    gives_way: bool = false,
    /// **Re-spell this number to fit the box, instead of growing the box.**
    ///
    /// The other half of the same ruling, for the one control that CANNOT
    /// grow: a vector lane's width comes from the row and never from its
    /// content (`fill_cell`), so when the value does not fit, the value gives
    /// way and `writeNumberTextFitting` picks the widest spelling that does.
    /// The room is the room the box really had LAST frame — the same trick
    /// `ds.snapHeightBox` plays with a measured height — so the first frame
    /// shows the ordinary spelling and every frame after it fits.
    ///
    /// ⚠ It REWRITES `buffer`, so a caller reads its own text back afterwards
    /// (`numberField` does). Null everywhere else: a field that can grow, grows.
    fit_value: ?f32 = null,
    /// **Re-spell this number only when its row squeezed the box.** A ranged
    /// field's box is the LAST child of its row (`fixed_width`): dvui gives a
    /// last child `min(its minimum, what is left)`, so at the drawer's floor
    /// Cloth's Stretch Compliance had 80 px for `0.000005`, which needs 83
    /// (`drawer_grid_tests`, 2026-12-05). Unlike `fit_value` the spelling it
    /// shows at rest is kept whenever it fits the room the box really had
    /// last frame; only a spelling that does not fit gives way, to the widest
    /// one that does (`5e-6`). Same caveats as `fit_value`.
    fit_when_squeezed: ?f32 = null,
    /// Select the whole text when the field takes focus, so the first letter
    /// typed REPLACES the old name instead of being inserted in front of it
    /// (`F2`, then "Pile", used to read "PileCube").
    select_on_focus: bool = false,
    /// **Sit flush against the cell's sides**: no horizontal margin, only the
    /// vertical one. A colour row fits FOUR lanes and a swatch into the span a
    /// `vec3` gives three, and at the drawer's width the text entry's own 4 px
    /// a side was what pushed each colour lane's box under the 24 px hit target
    /// (`ui_lint.hit_target`); the cell and the gap between cells already keep
    /// two lanes apart. Only meaningful with `fill_cell`.
    flush_cell: bool = false,
    /// **The value differs across the selected entities.** The caller hands
    /// in an empty buffer and `mixed_text` as the placeholder; this only makes
    /// the UI dump record the dash the field SHOWS rather than the empty text
    /// it holds, so a test reads the mixed state the way a person sees it.
    mixed: bool = false,
    /// **The face the value is drawn in**, when it is not the body's 13 px:
    /// a value spelled like code (a certificate's 40-digit thumbprint) is
    /// read in the mono face, whose 12 px fits it where the body's does not.
    font: ?dvui.Font = null,
};

/// The single-line field every commit-on-Enter-or-blur editor in the drawer is
/// built from.
///
/// ⚠ **A text entry must be given room for a line of text.** dvui's
/// `TextEntryWidget` starts from `min_sizeM(defaultMWidth, 1)` and lets
/// `Options.override` REPLACE that whole `min_size_content`, then caps
/// `max_size_content` at the same value — so a caller passing `.{ .w = 46,
/// .h = 0 }` (what `numberOpts` did) got an 8 px-tall box that clipped its own
/// text away and rendered as an empty pill. Height comes from the font here,
/// never from a caller.
pub fn textFieldEx(
    src: std.builtin.SourceLocation,
    id_extra: usize,
    buffer: []u8,
    opts: FieldOpts,
) FieldResult {
    const theme = ds.tokens.current;
    const focus_key: dvui.Id = @fromBackingInt(@intCast(0x5200 + id_extra));
    const was_focused = dvui.dataGetPtrDefault(null, focus_key, "_zg_focus", bool, false);
    // A focus ring is the accent itself, not the accent at an alpha: the
    // composite of a translucent accent over a near-black input is the same
    // navy the design system ruled out for surfaces (dvui-ds `d800c43`), and a
    // ring nobody can see is the whole defect it exists to prevent.
    const border_color = if (was_focused.*) theme.accent else theme.border_input;

    var options = ds.textInput(src, buffer).size(.sm).expand(.horizontal).inputOpts(border_color);
    options.id_extra = id_extra;
    // A value is read like the body text beside it: the body size (13), not
    // the `sm` input's 12 — the control keeps `sm`'s height, the box below is
    // worked out from this font.
    options.font = opts.font orelse ds.font(theme.font_size_md);
    const line = options.fontGet().textHeight();
    // ⚠ **The height is computed, not taken from the token.** The design
    // system's `sm` input pads 6 a side for a 16 px line to make the 28 px
    // control its CSS spec promises; our face measures 15.6, so the box came
    // out 29.6 — an odd number of logical pixels, which is a fraction of a
    // physical one at 175 % and drags every row below it off the grid. Deriving
    // the padding from the line height keeps the control exactly
    // `control_height` and puts every edge back on a pixel.
    const edge = layout.snap(theme.border_width);
    const height = if (opts.compact) layout.snap(row_height - 2 * value_margin) else control_height;
    // ⚠ **Snap the padding, then derive the CONTENT from it — never the other
    // way round.** `ds.paddingXY` rounds every inset to a whole physical pixel
    // (dvui-ds `10d9d82`), so a padding computed to make the total exactly
    // `control_height` is rounded UP behind our back and the box comes out
    // 28.17 logical: 0.3 of a physical pixel at 175 %, inherited by the tree
    // list under it, by every row of that list and by every icon and button in
    // every row — 51 `snapped` findings from this one division. Rounding the
    // padding DOWN first and giving the content whatever is left keeps the
    // total exact and never squeezes the line box.
    const pad_y = layout.snapDown(@max(0, (height - line - 2 * edge) / 2));
    const content_h = @max(line, height - 2 * pad_y - 2 * edge);
    const pad_x: f32 = if (opts.fill_cell) lane_padding_x else text_pad_x;
    options.padding = ds.paddingXY(pad_x, pad_y);
    options.border = dvui.Rect.all(edge);
    // The same 4 px every other value widget is given (`value_margin`): dvui's
    // `TextEntryWidget.defaults` already says `Rect.all(4)`, and saying it here
    // makes the number the editor's rather than a default's.
    options.margin = dvui.Rect.all(layout.snap(value_margin));
    if (opts.fill_cell and opts.flush_cell) {
        options.margin = .{ .x = 0, .y = layout.snap(value_margin), .w = 0, .h = layout.snap(value_margin) };
    }
    if (opts.tag) |name| options.tag = name;
    // **What the text in this box actually measures**, in the font the box
    // draws it in. A number box is never narrower than its value
    // (`ui_lint.clipped`), and "its value" is the widest thing it can show —
    // which for a number field is the exact spelling it swaps to on focus,
    // with room for a minus sign (`FieldOpts.min_text`).
    const font = options.fontGet();
    // **The room the glyphs had last frame**, remembered on this widget's own
    // id: `contentRect` for a dvui text entry still contains the padding (the
    // entry hands that to its inner text layout), so the text area is the
    // content less the two insets. A box that cannot grow re-spells its number
    // to fit this (`FieldOpts.fit_value`); everything else only records it.
    const text_area = dvui.dataGetPtrDefault(
        null,
        dvui.parentGet().extendId(src, id_extra),
        "_zg_text_area",
        f32,
        0,
    );
    if (opts.fit_value) |value| {
        if (text_area.* > 0) _ = writeNumberTextFitting(buffer, value, text_area.*, font);
    } else if (opts.fit_when_squeezed) |value| {
        if (text_area.* > 0 and font.textSize(trimmed(buffer)).w > text_area.*) {
            _ = writeNumberTextFitting(buffer, value, text_area.*, font);
        }
    }
    const shown = trimmed(buffer);
    const shown_width = font.textSize(shown).w;
    const wanted_width = @max(
        shown_width,
        if (opts.min_text.len > 0) font.textSize(opts.min_text).w else 0,
    );
    // The floor is a CONTENT width, and the glyphs sit inside the padding, so
    // the padding is part of it.
    const text_floor = layout.snap(wanted_width + 2 * pad_x + text_caret_slack);
    if (opts.fill_cell) {
        // The floor is a couple of pixels, not `field_min_width`: the cell
        // around it is the width, and a minimum that does not fit is exactly
        // how the last lane got pushed out of the drawer. A LANE's width comes
        // from the row and never from its text, so `text_floor` is deliberately
        // not applied here — the row's budget wins, and a lane too narrow for
        // its value is `laneWidths`' problem, not this one's.
        options.min_size_content = .{ .w = lane_content_floor, .h = content_h };
        options.max_size_content = .{ .w = dvui.max_float_safe, .h = content_h };
    } else if (opts.fixed_width) |wide| {
        // ⚠ **A floor, not a constant.** The Spinner's Speed box was a flat 68
        // logical px however long its number, and drew `45` as `4⁝` at 175 %
        // (`tests/ui/drawer_end@1.75.png`). The text decides the width now, and
        // the slider beside it takes whatever is left — dvui hands an expanding
        // child `row - the min sizes of everything that does not expand`, so
        // the slider yields first by construction.
        const snapped = @max(layout.snap(wide), text_floor);
        options.expand = .none;
        options.min_size_content = .{ .w = snapped, .h = content_h };
        options.max_size_content = .{ .w = snapped, .h = content_h };
    } else if (opts.gives_way) {
        options.min_size_content = .{ .w = field_min_width, .h = content_h };
        options.max_size_content = .{ .w = field_min_width, .h = content_h };
    } else {
        options.min_size_content = .{ .w = @max(field_min_width, text_floor), .h = content_h };
        options.max_size_content = .{ .w = dvui.max_float_safe, .h = content_h };
    }

    var entry: dvui.TextEntryWidget = undefined;
    entry.init(src, .{
        .text = .{ .buffer = buffer },
        .placeholder = if (opts.placeholder.len > 0) opts.placeholder else null,
        .placeholder_color = theme_dvui.onGlass(.weak),
        .focus_border = false,
    }, options);
    if (opts.focus_now) {
        dvui.focusWidget(entry.data().id, null, null);
        if (opts.select_on_focus) entry.textLayout.selection.selectAll();
    }

    var enter_pressed = false;
    for (dvui.events()) |*event| {
        if (!entry.matchEvent(event)) continue;
        if (event.evt == .key) {
            const key = event.evt.key;
            const is_enter = key.code == .enter or key.code == .kp_enter;
            if (is_enter and (key.action == .down or key.action == .repeat)) {
                event.handle(@src(), entry.data());
                if (key.action == .down) enter_pressed = true;
                continue;
            }
        }
        entry.processEvent(event);
    }
    if (opts.filter) |allowed| entry.filterIn(allowed);
    entry.draw();
    // **Tell the dump what this field shows and how wide that is.** A lint rule
    // is pure arithmetic and has no font, so the one call site that HAS the
    // font measures once and writes the answer down (`ui_lint.clipped`).
    //
    // The width recorded is what the text needs OF THE WIDGET'S CONTENT RECT —
    // the glyphs plus the padding they sit inside — because the rule compares
    // it against that rect and dvui's capture cannot see an inset a widget
    // hands to a child (docs/TESTING.md → "the glyphs").
    //
    // A MIXED field is empty and shows its placeholder dash, and the dump says
    // so: "what does this field show" has one answer on screen and in a test.
    if (opts.mixed and shown.len == 0) {
        ui_dump.noteTextBox(entry.data().id.asU64(), mixed_text, font.textSize(mixed_text).w + 2 * pad_x, line + 2 * pad_y);
    } else {
        ui_dump.noteTextBox(entry.data().id.asU64(), shown, shown_width + 2 * pad_x, line + 2 * pad_y);
    }
    // …and remember the room the glyphs really had, for a box that has to
    // re-spell its value to fit (`FieldOpts.fit_value`).
    text_area.* = @max(0, entry.data().contentRect().w - 2 * pad_x);
    const focused = if (dvui.focusedWidgetId()) |id| entry.data().id == id else false;
    was_focused.* = focused;
    entry.deinit();
    return .{ .enter_pressed = enter_pressed, .focused = focused };
}

/// Narrowest a field may be squeezed to, in logical pixels. Three of them plus
/// their captions and the label column fit a 360 px drawer.
pub const field_min_width: f32 = 34;

/// A text field's inset from its border to its words, left and right (a
/// lane's is `lane_padding_x`). A read-only line whose words should start
/// where a field's do pads by this plus the border (`drawer_states`).
pub const text_pad_x: f32 = 10;

/// **The width a text field needs to show `text` whole**, margin to margin:
/// the glyphs in the field's face, its 10 px insets, the caret's slack, the
/// border and `value_margin` each side — what `textFieldEx` itself floors a
/// box at, so a row can tell before drawing whether the value fits beside the
/// label column (`drawField`).
pub fn textFieldWanted(text: []const u8) f32 {
    const theme = ds.tokens.current;
    const glyphs = ds.font(theme.font_size_md).textSize(text).w;
    return glyphs + 2 * text_pad_x + text_caret_slack + 2 * layout.snap(theme.border_width) + 2 * layout.snap(value_margin);
}

/// Overwrite a NUL-terminated field buffer with `text` (clipped to fit).
pub fn setBuffer(buffer: []u8, text: []const u8) void {
    @memset(buffer, 0);
    const count = @min(text.len, buffer.len - 1);
    @memcpy(buffer[0..count], text[0..count]);
}

/// The text a NUL-terminated buffer holds, without surrounding blanks.
pub fn trimmed(buffer: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, buffer, 0) orelse buffer.len;
    return std.mem.trim(u8, buffer[0..end], " \t\r\n");
}
