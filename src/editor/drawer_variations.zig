//! **The Spawner card's Variations rows** in the inspect drawer
//! (docs/EDITOR.md → "Spawners"): one block per row, saying what each copy
//! gets its own value of (`Field`, a `Component.field` or `velocity`) and
//! between what (`Min`, `Max`, one number box a lane of that field), and
//! whether one draw serves every lane (`Uniform`). A row is written back as
//! the whole table through `set_component`, which refuses a field that names
//! nothing (`spawner_ops.refuseBadRows`), so a new row starts as a harmless
//! one: the template's own scale, between itself and itself. Methods of
//! `InspectDrawer`, re-declared there.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const math = @import("../math/vec.zig");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const serialization = @import("../scene/serialization.zig");
const context_mod = @import("context.zig");
const log = @import("../util/log.zig").scoped(.inspect);

const inspect_drawer = @import("inspect_drawer.zig");
const drawer_field_rows = @import("drawer_field_rows.zig");
const drawer_fields = @import("drawer_fields.zig");
const drawer_layout = @import("drawer_layout.zig");
const drawer_rules = @import("drawer_rules.zig");
const drawer_widgets = @import("drawer_widgets.zig");

const spawner_layout = components.spawner_mod.layout;
const Spawner = components.Spawner;
const Variation = spawner_layout.Variation;
const Entity = api.Entity;
const ComponentMeta = component_meta.ComponentMeta;
const InspectDrawer = inspect_drawer.InspectDrawer;
const row_height = inspect_drawer.row_height;
const control_height = inspect_drawer.control_height;
const rowLabel = drawer_field_rows.rowLabel;
const textFieldEx = drawer_widgets.textFieldEx;
const fieldTooltip = drawer_widgets.fieldTooltip;

/// The row table this block draws (`Spawner.variations`).
pub const table_name = spawner_layout.rows_descriptor.name;
pub const block_title = "Variations";
/// dvui tags on the first row's controls, for a test's mouse.
pub const add_tag = "variation-add";
pub const remove_tag = "variation-remove";
pub const field_tag = "variation-field";
pub const min_tag = "variation-min";
pub const max_tag = "variation-max";
pub const uniform_tag = "variation-uniform";

/// Ids of this block's controls, clear of the fields' and the reactions'.
const variation_ids: usize = drawer_field_rows.reaction_field_ids + 0x20000;
/// The whole table as JSON: eight rows of a 63-character field and two
/// four-lane vectors fit with room to spare.
const json_bytes: usize = 4096;

const Column = enum { field, min, max, uniform };

/// **The `variations` table, as a block of labelled rows**, under the
/// Spawner's fields.
pub fn drawVariations(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    table: *const component_meta.RowsDescriptor,
    card: usize,
    column: f32,
) void {
    const theme = ds.tokens.current;
    const spawner = session.world.getComponent(entity, Spawner) orelse return;
    const count: usize = @min(spawner.variation_count, spawner_layout.max_variations);

    var block = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = card,
        .expand = .horizontal,
        .padding = ds.paddingEach(layout.snap(theme.space_xs), 0, 0, 0),
    });
    defer block.deinit();

    {
        var head = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
            .id_extra = card,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = row_height },
        });
        defer head.deinit();
        const head_rect = head.data().rectScale().r;
        dvui.labelNoFmt(@src(), block_title, .{}, .{
            .id_extra = card,
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.muted) },
            .gravity_y = 0.5,
        });
        ds.spacer(@src());
        const full = count >= spawner_layout.max_variations;
        const added = ds.iconButton(@src(), "add_variation", ds.icons.plus)
            .variant(.ghost)
            .size(.sm)
            .idExtra(card)
            .disabled(full)
            .tag(add_tag)
            .draw();
        fieldTooltip(@src(), card, head_rect, table.tooltip);
        if (added and !full) {
            addRow(self, session, entity, meta);
            return;
        }
    }

    if (count == 0) {
        // Wrapped (`theme_dvui.words`): wider than the drawer's narrowest card.
        theme_dvui.words(@src(), "Every copy is its template. Add a row to give each one its own speed, size or colour.", .{
            .id_extra = card,
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.weak) },
            .padding = ds.paddingXY(0, layout.snap(theme.space_2xs)),
        });
        return;
    }
    for (0..count) |row_index| {
        if (!drawRow(self, session, entity, meta, card, row_index, column)) return;
    }
}

/// One row. False when its own commit changed the table, which ends the
/// block's frame (the rows below moved).
fn drawRow(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    card: usize,
    row_index: usize,
    column: f32,
) bool {
    const theme = ds.tokens.current;
    const spawner = session.world.getComponent(entity, Spawner) orelse return false;
    var row = spawner.variations[row_index];
    const key_base = variation_ids + card * 4096 + row_index * 64;
    const tagged = row_index == 0;

    var frame = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = key_base,
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.surface_1 },
        .corners = dvui.CornerRect.round(theme.radius_sm),
        .padding = ds.paddingXY(layout.snap(theme.space_xs), layout.snap(theme.space_xs)),
    });
    defer frame.deinit();

    {
        var head = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
            .id_extra = key_base,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = row_height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = row_height },
        });
        defer head.deinit();
        var number_buffer: [24]u8 = undefined;
        dvui.labelNoFmt(@src(), std.fmt.bufPrint(&number_buffer, "{d}", .{row_index + 1}) catch "1", .{}, .{
            .id_extra = key_base,
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme_dvui.onGlass(.weak) },
            .gravity_y = 0.5,
        });
        ds.spacer(@src());
        var remove_plan = ds.iconButton(@src(), "variation_remove", ds.icons.x)
            .variant(.ghost)
            .size(.sm)
            .idExtra(key_base);
        if (tagged) remove_plan = remove_plan.tag(remove_tag);
        const removed = remove_plan.draw();
        if (removed) {
            removeRow(self, session, entity, meta, row_index);
            return false;
        }
    }

    var body = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = key_base,
        .expand = .horizontal,
    });
    defer body.deinit();

    if (fieldRow(self, key_base + 1, column, row_index, meta, row.getField(), if (tagged) field_tag else null)) |typed| {
        row.setField(typed);
        writeRow(self, session, entity, meta, row_index, &row, .field);
        return false;
    }
    var reason: spawner_layout.Reason = .{};
    const target = spawner_layout.resolveTarget(&session.registry, row.getField(), &reason);
    if (target == null) {
        // A stored row always named something (`set_component` refuses one
        // that does not); a component taken off the project since is said here.
        var note = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
            .id_extra = key_base,
            .expand = .horizontal,
            .background = true,
            .color_fill = .{ .color = theme.statusWash(theme.destructive) },
            .corners = dvui.CornerRect.round(theme.radius_sm),
            .padding = ds.paddingXY(layout.snap(theme.space_xs), layout.snap(theme.space_2xs)),
        });
        defer note.deinit();
        theme_dvui.words(@src(), reason.text(), .{
            .id_extra = key_base,
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme.onStatusSoft(theme.destructive) },
        });
    }
    const lanes: usize = if (target) |found| switch (found) {
        .velocity => 3,
        .field => |field| @max(field.descriptor.field_type.lanes(), 1),
    } else 4;
    if (laneRow(self, key_base + 2, "Min", column, &row.min, lanes, if (tagged) min_tag else null)) {
        writeRow(self, session, entity, meta, row_index, &row, .min);
        return false;
    }
    if (laneRow(self, key_base + 3, "Max", column, &row.max, lanes, if (tagged) max_tag else null)) {
        writeRow(self, session, entity, meta, row_index, &row, .max);
        return false;
    }
    if (lanes > 1) {
        var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
            .id_extra = key_base + 4,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = row_height },
        });
        defer line.deinit();
        rowLabel(@src(), key_base + 4, "Uniform", column);
        // On the value column, with the margins `valueWrap` gives every value widget.
        var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = key_base + 4,
            .gravity_y = 0.5,
            .margin = .{ .x = layout.snap(drawer_fields.value_margin), .w = layout.snap(drawer_fields.value_margin) },
            .tag = if (tagged) uniform_tag else null,
        });
        const flipped = ds.checkbox(@src(), &row.uniform).size(.sm).idExtra(key_base + 4).draw();
        cell.deinit();
        if (flipped) {
            writeRow(self, session, entity, meta, row_index, &row, .uniform);
            return false;
        }
    }
    return true;
}

/// The `Field` text box: the committed text when it differs from `stored`.
fn fieldRow(self: *InspectDrawer, key: usize, column: f32, row_index: usize, meta: *const ComponentMeta, stored: []const u8, tag: ?[]const u8) ?[]const u8 {
    const theme = ds.tokens.current;
    var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
        .id_extra = key,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = row_height },
    });
    defer line.deinit();
    rowLabel(@src(), key, "Field", column);
    const slot = self.slotForKey(slotKey(meta, row_index)) orelse return null;
    if (!slot.editing) slot.set(stored);
    const result = textFieldEx(@src(), key, &slot.buffer, .{ .tag = tag, .placeholder = "Material.base_color" });
    const typed = slot.text();
    const should_commit = result.enter_pressed or (slot.editing and !result.focused);
    slot.editing = result.focused;
    if (!should_commit or std.mem.eql(u8, typed, stored)) return null;
    return typed;
}

/// The narrowest number box a lane may have beside the label column: the
/// lint's hit target (`ui_lint.min_hit_target`).
const min_lane_box: f32 = 24;

/// `Min` or `Max`: one number box a lane, laid out like a vector field's,
/// on the whole line under its label when the lanes would be narrower than
/// a hit target beside it (a colour's four at the drawer's floor), as a
/// vector field's `lanes_below` row. True when one was committed into `value`.
fn laneRow(self: *InspectDrawer, key: usize, label: []const u8, column: f32, value: *math.Vec, count: usize, tag: ?[]const u8) bool {
    const theme = ds.tokens.current;
    const box_beside = drawer_layout.laneTextRoomBeside(self.rowWidth(), column, count) + 2 * drawer_layout.lane_padding_x + 2 * theme.border_width;
    const below = box_beside < min_lane_box;
    var stack: ?*dvui.BoxWidget = null;
    // Declared BEFORE the line's own `defer`, so the line closes first.
    defer if (stack) |box| box.deinit();
    if (below) {
        stack = dvui.box(@src(), .{ .dir = .vertical }, .{ .id_extra = key, .expand = .horizontal });
        var label_line = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = key,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = row_height },
        });
        rowLabel(@src(), key, label, column);
        label_line.deinit();
    }
    var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
        .id_extra = key,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = row_height },
    });
    defer line.deinit();
    if (!below) rowLabel(@src(), key, label, column);
    var group = dvui.box(@src(), .{ .dir = .horizontal, .gap = drawer_layout.laneGap() }, .{
        .id_extra = key,
        .expand = .horizontal,
        .margin = .{ .x = layout.snap(drawer_fields.value_margin), .w = layout.snap(drawer_fields.value_margin) },
        .gravity_y = 0.5,
    });
    defer group.deinit();
    var focused_lane: ?usize = null;
    if (self.number_key) |editing| {
        if (editing >= key * 8 and editing < key * 8 + count) focused_lane = editing - key * 8;
    }
    // The span from dvui once laid out, as `drawLanes` measures it.
    const measured = group.data().contentRect().w;
    const span = if (measured > 1) measured else drawer_layout.laneFieldSpaceIn(self.rowWidth());
    const widths = drawer_layout.laneWidths(span, count, focused_lane, dvui.windowNaturalScale());
    // An array, so a lane is indexed at run time.
    var lanes: [4]f32 = value.*;
    var changed = false;
    for (0..count) |lane| {
        var cell = dvui.box(@src(), .{ .dir = .horizontal, .gap = drawer_layout.lane_caption_gap }, .{
            .id_extra = key * 8 + lane,
            .min_size_content = .{ .w = widths[lane], .h = control_height },
            .max_size_content = .{ .w = widths[lane], .h = dvui.max_float_safe },
            .tag = if (lane == 0) tag else null,
        });
        dvui.labelNoFmt(@src(), drawer_fields.lane_names[lane], .{}, .{
            .id_extra = key * 8 + lane,
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme_dvui.onGlass(.weak) },
            .padding = .{},
            .min_size_content = .{ .w = drawer_layout.lane_label_width, .h = 0 },
            .max_size_content = .{ .w = drawer_layout.lane_label_width, .h = dvui.max_float_safe },
            .gravity_y = 0.5,
        });
        const committed = self.numberField(key * 8 + lane, lanes[lane], .{ .fill_cell = true });
        cell.deinit();
        if (committed) |typed| {
            lanes[lane] = typed;
            changed = true;
        }
    }
    if (changed) value.* = lanes;
    return changed;
}

/// The text-slot key of one row's `Field`.
fn slotKey(meta: *const ComponentMeta, row_index: usize) u64 {
    var hasher = std.hash.Fnv1a_64.init();
    hasher.update(meta.name);
    hasher.update(".variations[");
    hasher.update(std.mem.asBytes(&row_index));
    hasher.update("].field");
    const key = hasher.final();
    return if (key == 0) 1 else key;
}

/// A new row that changes nothing yet: the template's own scale (one
/// metre a side without one), between itself and itself.
fn addRow(self: *InspectDrawer, session: *Session, entity: Entity, meta: *const ComponentMeta) void {
    var staged = (session.world.getComponent(entity, Spawner) orelse return).*;
    const count = staged.variation_count;
    if (count >= spawner_layout.max_variations) return;
    var row: Variation = .{ .uniform = true };
    row.setField("Transform.scale");
    const scale = if (session.world.getComponent(staged.prefab, components.Transform)) |shape| shape.scale else math.vec3(1, 1, 1);
    row.min = .{ scale[0], scale[1], scale[2], 0 };
    row.max = row.min;
    staged.variations[count] = row;
    staged.variation_count = count + 1;
    var caption_buffer: [context_mod.DirectEdits.caption_bytes]u8 = undefined;
    const caption = std.fmt.bufPrint(&caption_buffer, "Add a variation to {s}", .{session.world.getName(entity) orelse "a spawner"}) catch "Add a variation";
    writeTable(self, session, entity, meta, &staged, caption, 0);
}

fn removeRow(self: *InspectDrawer, session: *Session, entity: Entity, meta: *const ComponentMeta, row_index: usize) void {
    var staged = (session.world.getComponent(entity, Spawner) orelse return).*;
    const count: usize = staged.variation_count;
    if (row_index >= count) return;
    var at = row_index;
    while (at + 1 < count) : (at += 1) staged.variations[at] = staged.variations[at + 1];
    // The freed tail is blank, so the bytes are the same whichever row went.
    for (count - 1..spawner_layout.max_variations) |slot| staged.variations[slot] = .{};
    staged.variation_count = @intCast(count - 1);
    var caption_buffer: [context_mod.DirectEdits.caption_bytes]u8 = undefined;
    const caption = std.fmt.bufPrint(&caption_buffer, "Remove variation {d} from {s}", .{ row_index + 1, session.world.getName(entity) orelse "a spawner" }) catch "Remove a variation";
    writeTable(self, session, entity, meta, &staged, caption, 0);
}

fn writeRow(self: *InspectDrawer, session: *Session, entity: Entity, meta: *const ComponentMeta, row_index: usize, row: *const Variation, column: Column) void {
    var staged = (session.world.getComponent(entity, Spawner) orelse return).*;
    staged.variations[row_index] = row.*;
    var caption_buffer: [context_mod.DirectEdits.caption_bytes]u8 = undefined;
    const caption = std.fmt.bufPrint(&caption_buffer, "Set {s} Spawner variation {d} {s}", .{
        session.world.getName(entity) orelse "a spawner",
        row_index + 1,
        @tagName(column),
    }) catch "Set a variation";
    // Typing the same column of the same row again is the same edit.
    var hasher = std.hash.Fnv1a_64.init();
    hasher.update(std.mem.asBytes(&entity));
    hasher.update(std.mem.asBytes(&row_index));
    hasher.update(@tagName(column));
    writeTable(self, session, entity, meta, &staged, caption, hasher.final() | 1);
}

/// The one door every variation edit goes out through: the table as JSON,
/// `ops.setComponent` (which refuses a row naming no field), the play-mode
/// edit log and one checkpoint.
fn writeTable(self: *InspectDrawer, session: *Session, entity: Entity, meta: *const ComponentMeta, staged: *const Spawner, caption: []const u8, key: u64) void {
    const table = for (meta.rows) |*found| {
        if (std.mem.eql(u8, found.name, table_name)) break found;
    } else return;
    var buffer: [json_bytes]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var stringify: serialization.Stringify = .{ .writer = &writer };
    stringify.beginObject() catch return;
    stringify.objectField(table_name) catch return;
    serialization.writeRows(&stringify, table, @ptrCast(staged)) catch return;
    stringify.endObject() catch return;
    const fields_json = writer.buffered();
    session.ops().setComponent(.{
        .entity = entity,
        .component = meta.name,
        .fields_json = fields_json,
    }) catch |err| {
        log.err("{s}.{s}: {s}", .{ meta.name, table_name, @errorName(err) });
        return;
    };
    drawer_rules.recordPlayEdit(&session.play_changes, session.play_state, entity, meta.name, fields_json);
    self.noteEditKeyed(caption, key);
}
