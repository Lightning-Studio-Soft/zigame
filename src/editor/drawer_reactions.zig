//! The Reactions card's rows in the inspect drawer: two
//! dropdowns and a value per row, the target pickers, and the row table's add /
//! remove / move, each committed through `ops.setComponent`. Methods of
//! `InspectDrawer`, re-declared there.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");
const context_mod = @import("context.zig");
const reactions_editor = @import("reactions_editor.zig");
const validate = @import("../project/validate.zig");
const scene_set = @import("../scene/scene_set.zig");
const Entity = api.Entity;
const ComponentMeta = component_meta.ComponentMeta;
const log = @import("../util/log.zig").scoped(.inspect);

const inspect_drawer = @import("inspect_drawer.zig");
const drawer_field_rows = @import("drawer_field_rows.zig");
const drawer_fields = @import("drawer_fields.zig");
const drawer_rules = @import("drawer_rules.zig");
const drawer_widgets = @import("drawer_widgets.zig");
const row_height = inspect_drawer.row_height;
const control_height = inspect_drawer.control_height;
const max_component_bytes = inspect_drawer.max_component_bytes;
const InspectDrawer = inspect_drawer.InspectDrawer;
const stage = drawer_field_rows.stage;
const rowSlotKey = drawer_field_rows.rowSlotKey;
const rowLabel = drawer_field_rows.rowLabel;
const reaction_field_ids = drawer_field_rows.reaction_field_ids;
const value_margin = drawer_fields.value_margin;
const recordPlayEdit = drawer_rules.recordPlayEdit;
const fieldTooltip = drawer_widgets.fieldTooltip;
const fieldDropdownTagged = drawer_widgets.fieldDropdownTagged;
const textFieldEx = drawer_widgets.textFieldEx;

// ─── Reactions: two dropdowns and a value ───────────────────────────────
//  What each column MEANS is
// `editor/reactions_editor.zig`; this is the drawing, the commit and the
// caption. Every control commits the WHOLE table through
// `ops.setComponent`, because `applyRows` replaces a row table rather than
// appending to it — so a row edit is exactly as atomic as a field edit.

/// **The `reactions` row table, as a block of labelled rows.**
pub fn drawReactions(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    table: *const component_meta.RowsDescriptor,
    card: usize,
    column: f32,
) void {
    const theme = ds.tokens.current;
    const ptr = session.world.getComponentByMeta(entity, meta) orelse return;
    const count = field_access.rowCount(ptr, table);
    // The first block drawn this frame owns the tags (see `tagged_row_now`).
    const tagged = !self.tagged_block_used;
    self.tagged_block_used = true;
    self.tagged_block = tagged;
    defer self.tagged_block = false;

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
        dvui.labelNoFmt(@src(), reactions_editor.block_title, .{}, .{
            .id_extra = card,
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.muted) },
            .gravity_y = 0.5,
        });
        ds.spacer(@src());
        const full = count >= table.capacity;
        var add_plan = ds.iconButton(@src(), "add_reaction", ds.icons.plus)
            .variant(.ghost)
            .size(.sm)
            .idExtra(card)
            .disabled(full);
        if (self.tagged_block) add_plan = add_plan.tag(reactions_editor.add_tag);
        const added = add_plan.draw();
        if (table.tooltip.len > 0) fieldTooltip(@src(), card, head_rect, table.tooltip);
        if (added and !full) self.commitRowTable(session, entity, meta, table, count, .add);
    }

    if (count == 0) {
        // Wrapped (`theme_dvui.words`): at 13 px the sentence is wider than
        // the drawer's narrowest card.
        theme_dvui.words(@src(), "Nothing yet. Add a reaction to make this do something.", .{
            .id_extra = card,
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.weak) },
            .padding = ds.paddingXY(0, layout.snap(theme.space_2xs)),
        });
        return;
    }

    var row_index: usize = 0;
    while (row_index < count) : (row_index += 1) {
        // ⚠ Only the FIRST row of the FIRST block carries tags: a dvui tag
        // has to be unique within a frame, an entity may hold several
        // components with reactions, and a scenario drives row 1.
        self.tagged_row_now = tagged and row_index == 0;
        if (!self.drawReactionRow(session, entity, meta, table, card, row_index, column)) return;
    }
    self.tagged_row_now = false;
}

/// One row. Returns false when the row's own commit changed the table (the
/// caller must stop walking it: the count and the bytes have both moved).
pub fn drawReactionRow(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    table: *const component_meta.RowsDescriptor,
    card: usize,
    row_index: usize,
    column: f32,
) bool {
    const theme = ds.tokens.current;
    const ptr = session.world.getComponentByMeta(entity, meta) orelse return false;
    var row = reactions_editor.readRow(ptr, table, row_index);
    const key_base = reaction_field_ids + card * 4096 + row_index * 64;
    const count = field_access.rowCount(ptr, table);

    var frame = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = key_base,
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.surface_1 },
        .corners = dvui.CornerRect.round(theme.radius_sm),
        .padding = ds.paddingXY(layout.snap(theme.space_xs), layout.snap(theme.space_xs)),
    });
    defer frame.deinit();

    // The row's own header: which row it is, and the three verbs that are
    // about the TABLE rather than about a column.
    //
    // ⚠ `space_2xs` (4), never `space_3xs`: the design system's `3xs` is
    // **2**, which is off the editor's 4 px grid and puts every button
    // after it on a half physical pixel at 175 % (`ui_lint.grid`,
    // `ui_lint.snapped`).
    {
        var head = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
            .id_extra = key_base,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = row_height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = row_height },
        });
        defer head.deinit();
        var number_buffer: [24]u8 = undefined;
        const number = std.fmt.bufPrint(&number_buffer, "{d}", .{row_index + 1}) catch "1";
        dvui.labelNoFmt(@src(), number, .{}, .{
            .id_extra = key_base,
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme_dvui.onGlass(.weak) },
            .gravity_y = 0.5,
        });
        ds.spacer(@src());
        var up_plan = ds.iconButton(@src(), "reaction_up", ds.icons.chevron_up)
            .variant(.ghost)
            .size(.sm)
            .idExtra(key_base)
            .disabled(row_index == 0);
        if (self.tagged_row_now) up_plan = up_plan.tag(reactions_editor.up_tag);
        if (up_plan.draw() and row_index > 0) {
            self.commitRowTable(session, entity, meta, table, row_index, .move_up);
            return false;
        }
        var down_plan = ds.iconButton(@src(), "reaction_down", ds.icons.chevron_down)
            .variant(.ghost)
            .size(.sm)
            .idExtra(key_base)
            .disabled(row_index + 1 >= count);
        if (self.tagged_row_now) down_plan = down_plan.tag(reactions_editor.down_tag);
        if (down_plan.draw() and row_index + 1 < count) {
            self.commitRowTable(session, entity, meta, table, row_index, .move_down);
            return false;
        }
        var remove_plan = ds.iconButton(@src(), "reaction_remove", ds.icons.x)
            .variant(.ghost)
            .size(.sm)
            .idExtra(key_base);
        if (self.tagged_row_now) remove_plan = remove_plan.tag(reactions_editor.remove_tag);
        if (remove_plan.draw()) {
            self.commitRowTable(session, entity, meta, table, row_index, .remove);
            return false;
        }
    }

    // ⚠ **The labelled rows live in their own box, under the row header.**
    // The label column is a property of THEM, and "1 ⌃ ⌄ ×" is not one of
    // them — with the two as siblings, "every row's value starts at the
    // same x" had to be true of the header too, which it never can be
    // (`ui_lint.column`; the component cards are split for the same
    // reason).
    var body = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = key_base,
        .expand = .horizontal,
    });
    defer body.deinit();

    // `on` — which event runs this row.
    var on_choice: usize = @backingInt(row.on);
    if (self.rowDropdown(
        key_base + 1,
        "On",
        column,
        &on_choice,
        &reactions_editor.kind_labels,
        if (self.tagged_row_now) reactions_editor.on_tag else null,
    )) {
        row.on = @fromBackingInt(@as(u8, @intCast(on_choice)));
        self.commitRow(session, entity, meta, table, row_index, &row, .on);
        return false;
    }

    // …and, for `custom` and `variable`, WHICH one.
    if (reactions_editor.wantsEventName(row.on)) {
        if (self.rowTextField(key_base + 2, "Event", column, meta, row_index, .event, row.getEvent(), "", if (self.tagged_row_now) reactions_editor.event_tag else null)) |typed| {
            reactions_editor.setText(&row.event, &row.event_len, typed);
            self.commitRow(session, entity, meta, table, row_index, &row, .event);
            return false;
        }
    }

    // `do` — what happens.
    var do_choice: usize = @backingInt(row.do);
    if (self.rowDropdown(
        key_base + 3,
        "Do",
        column,
        &do_choice,
        &reactions_editor.action_labels,
        if (self.tagged_row_now) reactions_editor.do_tag else null,
    )) {
        row.do = @fromBackingInt(@as(u8, @intCast(do_choice)));
        // A target written for the old action means nothing under the new
        // one — `coins` is not a scene path — so changing the verb clears
        // it rather than leaving a diagnostic nobody asked for.
        reactions_editor.setText(&row.target, &row.target_len, "");
        reactions_editor.setText(&row.value, &row.value_len, "");
        self.commitRow(session, entity, meta, table, row_index, &row, .do);
        return false;
    }

    if (!self.drawReactionTarget(session, entity, meta, table, key_base, row_index, &row, column)) return false;

    // The value, typed by the action — and absent when the action has none.
    if (reactions_editor.valueKind(row.do) != .none) {
        if (self.rowTextField(
            key_base + 8,
            reactions_editor.valueLabel(row.do),
            column,
            meta,
            row_index,
            .value,
            row.getValue(),
            reactions_editor.valuePlaceholder(row.do),
            if (self.tagged_row_now) reactions_editor.value_tag else null,
        )) |typed| {
            reactions_editor.setText(&row.value, &row.value_len, typed);
            self.commitRow(session, entity, meta, table, row_index, &row, .value);
            return false;
        }
    }

    // **What is wrong with this row, in `zigame check`'s own words.**
    var problem_buffer: [reactions_editor.problem_bytes]u8 = undefined;
    const context = self.rowContext(session, entity);
    const problem = reactions_editor.problemText(&problem_buffer, context, &row);
    if (problem.len > 0) {
        const base = if (reactions_editor.problemIsError(context, &row)) theme.destructive else theme.warning;
        // The wash holds one box, so nothing reads the note as a row of the card
        // with a value of its own to put on the column (`ui_lint`'s column).
        var note = dvui.box(@src(), .{ .dir = .vertical }, .{
            .id_extra = key_base,
            .expand = .horizontal,
            .background = true,
            .color_fill = .{ .color = theme.statusWash(base) },
            .corners = dvui.CornerRect.round(theme.radius_sm),
            .padding = ds.paddingXY(layout.snap(theme.space_xs), layout.snap(theme.space_2xs)),
            .tag = if (self.tagged_row_now) reactions_editor.problem_tag else null,
        });
        defer note.deinit();
        var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer line.deinit();
        const font = ds.font(theme.font_size_md);
        const mark = layout.snap(theme.icon_sm);
        {
            // The mark stands at the first line, however many follow: a lead as
            // high as the note, with the mark at its top.
            var lead = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .vertical,
                .min_size_content = .{ .w = mark, .h = 0 },
            });
            defer lead.deinit();
            if (ds.Source.namedIcon("reaction_problem", ds.icons.circle_alert).resolveToTvg()) |icon| {
                dvui.icon(@src(), icon.name, icon.bytes, .{
                    .fill_color = .{ .color = base },
                    .stroke_color = .{ .color = base },
                }, .{
                    .min_size_content = .{ .w = mark, .h = mark },
                    .margin = .{ .y = layout.snap(dvui.LabelWidget.defaults.paddingGet().y + @max(0, (font.lineHeight() - mark) / 2)) },
                });
            }
        }
        // Wrapped: the sentence says what to do, and its end is the part that does.
        theme_dvui.words(@src(), problem, .{
            .id_extra = key_base,
            .expand = .horizontal,
            .font = font,
            .color_text = .{ .color = theme.onStatusSoft(base) },
        });
    }
    return true;
}

/// The target row (or rows): an entity picker, a variable picker, a
/// component-and-field pair, or a text field — whichever the action needs
/// (`reactions_editor.targetKind`). Returns false when it committed.
pub fn drawReactionTarget(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    table: *const component_meta.RowsDescriptor,
    key_base: usize,
    row_index: usize,
    row: *reactions_editor.Row,
    column: f32,
) bool {
    const parts = reactions_editor.splitTarget(row.getTarget());
    const kind = reactions_editor.targetKind(row.do);
    switch (kind) {
        .entity, .component_field, .component => {
            // Which entity the row acts on. Empty is "the one this event
            // was about", which is the useful default and the first entry.
            self.fillRowEntities(session);
            const named = if (kind == .entity) row.getTarget() else parts.entity;
            var choice = self.row_picker.indexOf(named) orelse 0;
            if (self.rowDropdown(
                key_base + 4,
                reactions_editor.targetLabel(row.do),
                column,
                &choice,
                self.row_picker.slice(),
                if (self.tagged_row_now) reactions_editor.target_tag else null,
            )) {
                const picked = if (choice == 0) "" else self.row_picker.names[choice];
                if (kind == .entity) {
                    reactions_editor.setText(&row.target, &row.target_len, picked);
                } else {
                    var buffer: [reactions_editor.reactions.max_target_len + 1]u8 = undefined;
                    const composed = reactions_editor.composeFieldTarget(&buffer, picked, parts.component, parts.field);
                    reactions_editor.setText(&row.target, &row.target_len, composed);
                }
                self.commitRow(session, entity, meta, table, row_index, row, .target);
                return false;
            }
            if (kind == .entity) return true;

            // The component. Every REGISTERED one, because that is what
            // `check` requires — a row may name a component of something
            // the game spawns later.
            self.fillRowComponents(session);
            var component_choice = self.row_picker_two.indexOf(parts.component) orelse 0;
            if (self.rowDropdown(
                key_base + 5,
                "Component",
                column,
                &component_choice,
                self.row_picker_two.slice(),
                if (self.tagged_row_now) reactions_editor.component_tag else null,
            )) {
                const picked = if (component_choice == 0) "" else self.row_picker_two.names[component_choice];
                var buffer: [reactions_editor.reactions.max_target_len + 1]u8 = undefined;
                // A field of the old component is not a field of the new
                // one, so picking a component starts the field again.
                const composed = reactions_editor.composeFieldTarget(&buffer, parts.entity, picked, "");
                reactions_editor.setText(&row.target, &row.target_len, composed);
                self.commitRow(session, entity, meta, table, row_index, row, .component);
                return false;
            }
            if (kind == .component) return true;

            // …and the field of it.
            self.fillRowFields(session, parts.component);
            var field_choice = self.row_picker_two.indexOf(parts.field) orelse 0;
            if (self.rowDropdown(
                key_base + 6,
                "Field",
                column,
                &field_choice,
                self.row_picker_two.slice(),
                if (self.tagged_row_now) reactions_editor.field_tag else null,
            )) {
                const picked = if (field_choice == 0) "" else self.row_picker_two.names[field_choice];
                var buffer: [reactions_editor.reactions.max_target_len + 1]u8 = undefined;
                const composed = reactions_editor.composeFieldTarget(&buffer, parts.entity, parts.component, picked);
                reactions_editor.setText(&row.target, &row.target_len, composed);
                self.commitRow(session, entity, meta, table, row_index, row, .field);
                return false;
            }
            return true;
        },
        .variable => {
            self.fillRowVariables(session);
            var choice = self.row_picker.indexOf(row.getTarget()) orelse 0;
            if (self.rowDropdown(
                key_base + 4,
                "Variable",
                column,
                &choice,
                self.row_picker.slice(),
                if (self.tagged_row_now) reactions_editor.target_tag else null,
            )) {
                const picked = if (choice == 0) "" else self.row_picker.names[choice];
                reactions_editor.setText(&row.target, &row.target_len, picked);
                self.commitRow(session, entity, meta, table, row_index, row, .target);
                return false;
            }
            return true;
        },
        .sound, .scene, .slot, .event_name, .screen, .level, .context => {
            if (self.rowTextField(
                key_base + 4,
                reactions_editor.targetLabel(row.do),
                column,
                meta,
                row_index,
                .target,
                row.getTarget(),
                "",
                if (self.tagged_row_now) reactions_editor.target_tag else null,
            )) |typed| {
                reactions_editor.setText(&row.target, &row.target_len, typed);
                self.commitRow(session, entity, meta, table, row_index, row, .target);
                return false;
            }
            return true;
        },
        // `rumble`: player 1's controller, nothing to pick or type.
        .none => return true,
    }
}

/// A labelled dropdown on the property grid's own label column.
pub fn rowDropdown(
    self: *InspectDrawer,
    key: usize,
    label: []const u8,
    column: f32,
    choice: *usize,
    entries: []const []const u8,
    tag: ?[]const u8,
) bool {
    _ = self;
    const theme = ds.tokens.current;
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
        .id_extra = key,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = row_height },
    });
    defer row.deinit();
    rowLabel(@src(), key, label, column);
    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = key,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = control_height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = control_height },
        .margin = .{ .x = layout.snap(value_margin), .w = layout.snap(value_margin) },
        .gravity_y = 0.5,
    });
    const changed = fieldDropdownTagged(@src(), key, choice, entries, "", true, tag);
    cell.deinit();
    return changed;
}

/// A labelled text field. Returns the committed text (on Enter or on losing
/// focus) when it differs from what is stored, else null.
pub fn rowTextField(
    self: *InspectDrawer,
    key: usize,
    label: []const u8,
    column: f32,
    meta: *const ComponentMeta,
    row_index: usize,
    which: reactions_editor.Column,
    stored: []const u8,
    /// Shown while the field is empty ("" for none).
    placeholder: []const u8,
    tag: ?[]const u8,
) ?[]const u8 {
    const theme = ds.tokens.current;
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
        .id_extra = key,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = row_height },
    });
    defer row.deinit();
    rowLabel(@src(), key, label, column);
    const slot = self.slotForKey(rowSlotKey(meta, row_index, which)) orelse {
        dvui.labelNoFmt(@src(), stored, .{}, .{
            .id_extra = key,
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.muted) },
            .gravity_y = 0.5,
        });
        return null;
    };
    if (!slot.editing) slot.set(stored);
    const result = textFieldEx(@src(), key, &slot.buffer, .{ .tag = tag, .placeholder = placeholder });
    const typed = slot.text();
    const should_commit = result.enter_pressed or (slot.editing and !result.focused);
    slot.editing = result.focused;
    if (!should_commit or std.mem.eql(u8, typed, stored)) return null;
    return typed;
}

/// **What the start scene declares, for a row in another scene**: a level plays
/// with the start scene's `Variables` and names the levels of its `Levels`. Read
/// from the file the first time a row asks, and again once the file is another.
pub const StartScene = struct {
    /// Null while the start scene does not load.
    lists: ?validate.StartLists = null,
    path_hash: u64 = 0,
    nanos: i96 = 0,

    fn read(self: *StartScene, session: *Session) ?*const validate.StartLists {
        const path = session.project.resolve(session.allocator, session.project.defaultScenePath()) catch return null;
        defer session.allocator.free(path);
        const path_hash = std.hash.Wyhash.hash(0, path);
        const nanos = session.fileNanos(path);
        if (path_hash != self.path_hash or nanos != self.nanos) {
            self.lists = validate.readStartLists(session.allocator, &session.project, &session.registry) catch return null;
            self.path_hash = path_hash;
            self.nanos = nanos;
        }
        return if (self.lists) |*lists| lists else null;
    }
};

/// Everything judging a row of `entity` needs, from the live session and, in a
/// scene that is not the start scene, from the start scene's file: `zigame check`
/// judges a level by the same two.
pub fn rowContext(self: *InspectDrawer, session: *Session, entity: Entity) validate.RowContext {
    var variables = components.variables_mod.tableConst(&session.world);
    var levels = components.levels_mod.find(&session.world);
    var variables_elsewhere = false;
    const elsewhere = if (session.scene_path) |path| !scene_set.samePath(path, session.project.defaultScenePath()) else false;
    if (elsewhere and (variables == null or levels == null)) {
        if (self.start_scene.read(session)) |start| {
            if (variables == null) variables = if (start.variables) |*table| table else null;
            if (levels == null) levels = if (start.levels) |*list| list else null;
        } else variables_elsewhere = true;
    }
    return .{
        .project = &session.project,
        .registry = &session.registry,
        .world = &session.world,
        .variables = variables,
        .variables_elsewhere = variables_elsewhere,
        .levels = levels,
        .contexts = &session.input_map.contexts,
        .rumbles = &session.input_map.pads.rumbles,
        .entity = entity,
        .effects = &session.effects.library,
    };
}

/// "(this entity)" plus every named entity in the scene.
pub fn fillRowEntities(self: *InspectDrawer, session: *Session) void {
    self.row_picker.reset();
    self.row_picker.add(reactions_editor.this_entity);
    var iterator = session.world.entityIterator();
    while (iterator.next()) |candidate| {
        const name = session.world.getName(candidate) orelse continue;
        if (self.row_picker.indexOf(name) != null) continue;
        self.row_picker.add(name);
    }
}

/// Every component the registry knows, which is what `check` requires of a
/// `set_field` or an `enable` target.
pub fn fillRowComponents(self: *InspectDrawer, session: *Session) void {
    self.row_picker_two.reset();
    self.row_picker_two.add(reactions_editor.nothing_picked);
    for (session.registry.allMetas()) |*candidate| self.row_picker_two.add(candidate.name);
}

/// Every field of the component a row named, or nothing when it named none.
pub fn fillRowFields(self: *InspectDrawer, session: *Session, component: []const u8) void {
    self.row_picker_two.reset();
    self.row_picker_two.add(reactions_editor.nothing_picked);
    const found = session.registry.getMetaByName(component) orelse return;
    for (found.fields) |*descriptor| self.row_picker_two.add(descriptor.name);
}

/// Every variable the scene declares, which is what an `add_to_variable`
/// row may name (`check` refuses any other).
pub fn fillRowVariables(self: *InspectDrawer, session: *Session) void {
    self.row_picker.reset();
    self.row_picker.add(reactions_editor.nothing_picked);
    const table = components.variables_mod.tableConst(&session.world) orelse return;
    for (table.vars[0..@min(table.var_count, table.vars.len)]) |*variable| {
        self.row_picker.add(variable.getName());
    }
}

/// **Write the whole table back**, with `row` at `row_index`, and record
/// one checkpoint captioned in the words the row now reads in.
pub fn commitRow(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    table: *const component_meta.RowsDescriptor,
    row_index: usize,
    row: *const reactions_editor.Row,
    which: reactions_editor.Column,
) void {
    const ptr = session.world.getComponentByMeta(entity, meta) orelse return;
    var staging: [max_component_bytes]u8 align(16) = undefined;
    const bytes = stage(&staging, meta, ptr) orelse return;
    reactions_editor.writeRow(bytes, table, row_index, row);
    var caption_buffer: [context_mod.DirectEdits.caption_bytes]u8 = undefined;
    const caption = reactions_editor.rowCaption(
        &caption_buffer,
        session.world.getName(entity) orelse "an entity",
        meta.name,
        row_index,
        row,
        which,
    );
    self.writeRowTable(session, entity, meta, table, bytes, caption, reactions_editor.editKey(entity, meta.name, row_index, which));
}

/// The three verbs that are about the table rather than about a column.
const TableVerb = enum { add, remove, move_up, move_down };

pub fn commitRowTable(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    table: *const component_meta.RowsDescriptor,
    row_index: usize,
    verb: TableVerb,
) void {
    const ptr = session.world.getComponentByMeta(entity, meta) orelse return;
    var staging: [max_component_bytes]u8 align(16) = undefined;
    const bytes = stage(&staging, meta, ptr) orelse return;
    const done = switch (verb) {
        .add => reactions_editor.addRow(bytes, table),
        .remove => reactions_editor.removeRow(bytes, table, row_index),
        .move_up => reactions_editor.moveRow(bytes, table, row_index, .up),
        .move_down => reactions_editor.moveRow(bytes, table, row_index, .down),
    };
    if (!done) return;
    var caption_buffer: [context_mod.DirectEdits.caption_bytes]u8 = undefined;
    const caption = reactions_editor.tableCaption(
        &caption_buffer,
        session.world.getName(entity) orelse "an entity",
        meta.name,
        row_index,
        switch (verb) {
            .add => .added,
            .remove => .removed,
            .move_up => .moved_up,
            .move_down => .moved_down,
        },
    );
    // No key: adding a row and removing one are separate edits, however
    // fast they follow each other.
    self.writeRowTable(session, entity, meta, table, bytes, caption, 0);
}

/// The one door every reaction edit goes out through: the table as JSON,
/// `ops.setComponent`, the play-mode edit log and one checkpoint.
pub fn writeRowTable(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    table: *const component_meta.RowsDescriptor,
    bytes: [*]const u8,
    caption: []const u8,
    key: u64,
) void {
    var buffer: [reactions_editor.json_bytes]u8 = undefined;
    const fields_json = reactions_editor.tableJson(&buffer, table, bytes) orelse {
        log.err("{s}.{s}: the table does not fit {d} bytes of JSON", .{ meta.name, table.name, buffer.len });
        return;
    };
    session.ops().setComponent(.{
        .entity = entity,
        .component = meta.name,
        .fields_json = fields_json,
    }) catch |err| {
        log.err("{s}.{s}: {s}", .{ meta.name, table.name, @errorName(err) });
        return;
    };
    recordPlayEdit(&session.play_changes, session.play_state, entity, meta.name, fields_json);
    self.noteEditKeyed(caption, key);
}
