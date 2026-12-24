//! One field's row in an inspect-drawer card: the label, the value widget for
//! each field type (number, int, bool, lanes, string, enum, entity), the Script
//! fields, and the commit — a partial JSON built by the engine's serializer and
//! sent through `ops.setComponent`, for one entity or the whole set — plus the
//! edit records (`Edit`, `FieldEdit`) the drawer hands the chat's context.
//! Methods of `InspectDrawer`, re-declared there.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const euler = @import("../math/euler.zig");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
/// Only for `noteTextWidth`: what a field shows and how wide that is, so the
/// layout lint can say "this box is narrower than its value" (`ui_lint.clipped`).
const ui_dump = @import("ui_dump.zig");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const edit_trail = @import("../ops/edit_trail.zig");
const edit_trail_ops = @import("../ops/edit_trail_ops.zig");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");
const serialization = @import("../scene/serialization.zig");
const context_mod = @import("context.zig");
const reactions_editor = @import("reactions_editor.zig");
const Entity = api.Entity;
const FieldDescriptor = component_meta.FieldDescriptor;
const ComponentMeta = component_meta.ComponentMeta;
const log = @import("../util/log.zig").scoped(.inspect);

const inspect_drawer = @import("inspect_drawer.zig");
const drawer_fields = @import("drawer_fields.zig");
const drawer_layout = @import("drawer_layout.zig");
const drawer_multi = @import("drawer_multi.zig");
const drawer_rules = @import("drawer_rules.zig");
const drawer_widgets = @import("drawer_widgets.zig");
const row_height = inspect_drawer.row_height;
const control_height = inspect_drawer.control_height;
const max_component_bytes = inspect_drawer.max_component_bytes;
const max_string_bytes = inspect_drawer.max_string_bytes;
const json_buffer_bytes = inspect_drawer.json_buffer_bytes;
const TextSlot = inspect_drawer.TextSlot;
const InspectDrawer = inspect_drawer.InspectDrawer;
const scalar_field_tag = inspect_drawer.scalar_field_tag;
const mixed_text = inspect_drawer.mixed_text;
const lane_field_tags = inspect_drawer.lane_field_tags;
const widgetFor = drawer_fields.widgetFor;
const fieldLabel = drawer_fields.fieldLabel;
const value_margin = drawer_fields.value_margin;
const measureColumn = drawer_fields.measureColumn;
const columnWidthIn = drawer_fields.columnWidthIn;
const rowLayout = drawer_fields.rowLayout;
const labelWanted = drawer_fields.labelWanted;
const isQuaternionField = drawer_fields.isQuaternionField;
const laneCount = drawer_fields.laneCount;
const shownLanes = drawer_fields.shownLanes;
const lane_names = drawer_fields.lane_names;
const color_lane_names = drawer_fields.color_lane_names;
const number_text_max = drawer_fields.number_text_max;
const writeExactNumberText = drawer_fields.writeExactNumberText;
const widestNumberText = drawer_fields.widestNumberText;
const writeNumberText = drawer_fields.writeNumberText;
const writeIntText = drawer_fields.writeIntText;
const widestIntText = drawer_fields.widestIntText;
const parseNumberText = drawer_fields.parseNumberText;
const committedNumber = drawer_fields.committedNumber;
const committedInt = drawer_fields.committedInt;
const number_filter = drawer_fields.number_filter;
const integer_filter = drawer_fields.integer_filter;
const count_text_max = drawer_fields.count_text_max;
const subjectText = drawer_fields.subjectText;
const lane_label_width = drawer_layout.lane_label_width;
const lane_caption_gap = drawer_layout.lane_caption_gap;
const laneFieldSpaceIn = drawer_layout.laneFieldSpaceIn;
const laneGap = drawer_layout.laneGap;
const colorSwatchOuter = drawer_layout.colorSwatchOuter;
const colorSwatchInner = drawer_layout.colorSwatchInner;
const laneWidths = drawer_layout.laneWidths;
const ranged_field_width = drawer_layout.ranged_field_width;
const slider_min_width = drawer_layout.slider_min_width;
const sharedBy = drawer_multi.sharedBy;
const mixedLanes = drawer_multi.mixedLanes;
const copyField = drawer_multi.copyField;
const setShownLane = drawer_multi.setShownLane;
const committedMixedNumber = drawer_multi.committedMixedNumber;
const committedMixedInt = drawer_multi.committedMixedInt;
const setSubjectText = drawer_multi.setSubjectText;
const fieldEditKeySet = drawer_multi.fieldEditKeySet;
const recordPlayEdit = drawer_rules.recordPlayEdit;
const fieldTooltip = drawer_widgets.fieldTooltip;
const drawIndeterminate = drawer_widgets.drawIndeterminate;
const valueWrap = drawer_widgets.valueWrap;
const fieldDropdownRich = drawer_widgets.fieldDropdownRich;
const isPrefabLink = drawer_widgets.isPrefabLink;
const textFieldEx = drawer_widgets.textFieldEx;
const textFieldWanted = drawer_widgets.textFieldWanted;
const setBuffer = drawer_widgets.setBuffer;
const trimmed = drawer_widgets.trimmed;

/// **The fields a SCRIPT declared**, drawn through the ordinary field path.
///
/// A `zigame.fields { speed = { 5, min = 0, max = 20, desc = "…" } }` at
/// the top of a Lua file becomes `FieldDescriptor`s of that entity's
/// `Script` (`scripting/script_fields.zig`), and every widget in this grid
/// is chosen from a descriptor — so a slider with the declared range, the
/// declared description as its tooltip and one checkpoint per commit all
/// come for free. What did NOT come for free is being asked for: the card
/// drew `meta.fields` only, so a script's fields reached the scene file,
/// the schema and the digest and never the drawer.
///
/// ⚠ The descriptors are **copied** before anything is drawn. They are the
/// registry's, keyed by the script's path, and a hot reload rebuilds that
/// table — a slice held across a commit is a slice into a list that may
/// have moved (the trap `script_fields.Saved` was written for).
pub fn drawScriptFields(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    index: usize,
    column: f32,
) void {
    const ptr = session.world.getComponentByMeta(entity, meta) orelse return;
    const declared = session.registry.extraFields(meta, ptr);
    if (declared.len == 0) return;
    var copies: [script_field_max]FieldDescriptor = undefined;
    const count = @min(declared.len, copies.len);
    @memcpy(copies[0..count], declared[0..count]);
    for (copies[0..count], 0..) |*descriptor, extra_index| {
        const live = session.world.getComponentByMeta(entity, meta) orelse return;
        // Past the plain fields' key space, so a script field and a
        // metadata field of the same card can never share a widget id.
        const key = index * 256 + script_field_key_base + extra_index;
        self.drawField(session, entity, meta, descriptor, live, key, column);
    }
    // **Whose fields these are.** Without it the card shows `Speed` and
    // `Dash Time` under `Path` and `Enabled` with nothing to say they came
    // out of a file — and the answer to "why did my slider disappear" is
    // that the file changed.
    const source = if (meta.field("path")) |path_field|
        field_access.readString(session.world.getComponentByMeta(entity, meta) orelse return, path_field)
    else
        "";
    if (source.len == 0) return;
    var caption_buffer: [max_string_bytes + 24]u8 = undefined;
    const caption = std.fmt.bufPrint(&caption_buffer, "declared by {s}", .{source}) catch return;
    dvui.labelNoFmt(@src(), caption, .{ .ellipsize = true }, .{
        .id_extra = index,
        .expand = .horizontal,
        .font = ds.font(ds.tokens.current.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.weak) },
    });
}

/// **The card's label column, measured.** The widest label the card will
/// draw, in the font it draws them in, rounded up to the 4 px grid and
/// snapped to a physical pixel.
///
/// It used to be a flat 62 px with a `max_size_content` clamp, and the
/// inspector answered "Projecti…", "Ortho Si…", "Cast Sh…", "Receive …",
/// "Bouncin…", "Linear D…" — six fields whose NAME was hidden by the panel
/// that exists to name them. A column is as wide as what goes in it.
pub fn fieldColumnWidth(self: *InspectDrawer, meta: *const ComponentMeta) f32 {
    const measured = measureColumn(&.{meta});
    return columnWidthIn(self.rowWidth(), measured.widest, measured.lanes, dvui.windowNaturalScale());
}

/// **The label column for the whole panel**: `fieldColumnWidth` widened to
/// every component this entity carries, so one x runs down the inspector
/// instead of one per card. The ceiling is still the narrower of a third of
/// the drawer and what leaves the WIDEST vector row its usable lanes, so a
/// panel holding a colour keeps four readable lanes.
pub fn panelColumnWidth(self: *InspectDrawer, session: *Session, set: []const Entity) f32 {
    const scale = dvui.windowNaturalScale();
    const row_width = self.rowWidth();
    var column: f32 = 0;
    for (session.registry.allMetas()) |*meta| {
        // The cards that are DRAWN: every component of one entity, or the
        // components a whole selection shares.
        if (!sharedBy(&session.world, meta, set)) continue;
        if (isPrefabLink(meta)) continue;
        // ⚠ **The widest CARD COLUMN, not the widest label with the most
        // lanes.** Each card's own ceiling already knows what its widest
        // vector row needs, and taking the max of the two INPUTS instead
        // (the longest name anywhere, the most lanes anywhere) applies a
        // colour row's four-lane ceiling to a card that has no vector in it
        // — which is how "Receive Shadows" came back cut to 84 px on an
        // entity that also had a Light. Taking the max of the ANSWERS keeps
        // every card's names whole; the widest card is the one that decides.
        const measured = measureColumn(&.{meta});
        column = @max(column, columnWidthIn(row_width, measured.widest, measured.lanes, scale));
    }
    return column;
}

pub fn drawField(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    descriptor: *const FieldDescriptor,
    ptr: [*]const u8,
    key: usize,
    column: f32,
) void {
    const theme = ds.tokens.current;
    const lanes: usize = switch (widgetFor(descriptor)) {
        .vector, .color => laneCount(descriptor),
        else => 0,
    };
    // A name that does not fit the column, or lanes that do not fit beside
    // it, move to a line of their own (`rowLayout`): never cut, never
    // crushed.
    var shape = rowLayout(labelWanted(descriptor), column, lanes, self.rowWidth());
    // …and so does a TEXT value wider than the room beside the column: it
    // takes the whole line under its label, like lanes that do not fit, so
    // a package behaviour's path (`packages/<name>/scripts/<file>.lua`)
    // is shown whole rather than cut (`ui_lint.clipped`). Text that
    // fitted before is laid out exactly as before.
    if (shape != .lanes_below and widgetFor(descriptor) == .text) {
        const room = self.rowWidth() - column - theme.space_2xs;
        if (textFieldWanted(field_access.readString(ptr, descriptor)) > room) shape = .lanes_below;
    }
    // …and so does a vector whose number has no spelling short enough for
    // the lane it would get beside the column: a FollowCamera's -100 at the
    // drawer's floor (`drawer_layout.laneTextRoomBeside`). Lanes whose
    // numbers fit stay where they were.
    if (shape != .lanes_below and widgetFor(descriptor) == .vector and !lanesFitBeside(descriptor, ptr, column, self.rowWidth())) shape = .lanes_below;
    // An override of this entity's prefab: the label says so in the
    // accent, the colour the card above lists it in (same font, so the
    // measured column still fits it).
    const overridden = self.fieldIsOverride(meta, descriptor);
    if (overridden) self.prefab_marks_drawn += 1;
    var stack: ?*dvui.BoxWidget = null;
    // Declared BEFORE the row's own `defer`, so the row closes first.
    defer if (stack) |box| box.deinit();
    var label_rect: dvui.Rect.Physical = .{};
    if (shape != .inline_row) {
        stack = dvui.box(@src(), .{ .dir = .vertical }, .{ .id_extra = key, .expand = .horizontal });
        var line = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = key,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = row_height },
        });
        label_rect = line.data().rectScale().r;
        drawFieldLabel(descriptor, key, overridden);
        line.deinit();
    }
    // The gap is `space_2xs` and NOT `space_xs`: every value widget carries
    // dvui's 4 px input margin (`value_margin`), so 4 + 4 is the 8 px that
    // shows, and both numbers are on the 4 px grid the lint measures.
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
        .id_extra = key,
        .expand = .horizontal,
        // One height for every row of the card, whatever is in it, so a
        // label and its field share a centre line and the row below starts
        // on a pixel rather than wherever a font left it.
        .min_size_content = .{ .w = 0, .h = row_height },
    });
    defer row.deinit();

    // The label cell — empty under a label that moved up, so the value
    // keeps the value column's left edge; absent when the lanes take the
    // whole line.
    if (shape != .lanes_below) {
        var label_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = key,
            // `column` is MEASURED (`fieldColumnWidth`) — wide enough for
            // the widest label in this card that `rowLayout` keeps in it.
            .min_size_content = .{ .w = column, .h = row_height },
            .max_size_content = .{ .w = column, .h = dvui.max_float_safe },
            .gravity_y = 0.5,
        });
        if (shape == .inline_row) {
            label_rect = label_box.data().rectScale().r;
            drawFieldLabel(descriptor, key, overridden);
        }
        label_box.deinit();
    }
    if (descriptor.tooltip.len > 0) fieldTooltip(@src(), key, label_rect, descriptor.tooltip);

    self.tagged_field_now = self.fieldIsTagged(meta, descriptor);
    self.mixed_now = if (self.edit_set.len > 1)
        mixedLanes(&session.world, meta, descriptor, self.edit_set)
    else
        .{};
    switch (widgetFor(descriptor)) {
        .number, .number_range => self.drawFloat(session, entity, meta, descriptor, ptr, key),
        .integer, .integer_range => self.drawInt(session, entity, meta, descriptor, ptr, key),
        .toggle => self.drawBool(session, entity, meta, descriptor, ptr, key),
        .vector, .color => self.drawLanes(session, entity, meta, descriptor, ptr, key),
        .text => self.drawString(session, entity, meta, descriptor, ptr, key),
        .choice => self.drawEnum(session, entity, meta, descriptor, ptr, key),
        .entity_ref => self.drawEntityRef(session, entity, meta, descriptor, ptr, key),
    }
}

/// Whether every number of a vector row has a spelling that fits the lane it
/// gets beside the label column — the spelling the lane itself would pick
/// (`writeNumberTextFitting`, in the body face the number is drawn in), of the
/// value it shows (a rotation's degrees, not its quaternion). Only callable
/// inside a frame: it measures glyphs.
fn lanesFitBeside(descriptor: *const FieldDescriptor, ptr: [*]const u8, column: f32, row_width: f32) bool {
    const raw = field_access.readLanes(ptr, descriptor);
    const shown = if (isQuaternionField(descriptor)) shownLanes(euler.degreesFromQuat(raw)) else raw;
    const count = laneCount(descriptor);
    const room = drawer_layout.laneTextRoomBeside(row_width, column, count);
    const font = ds.font(ds.tokens.current.font_size_md);
    for (0..count) |lane| {
        var buffer: [number_text_max]u8 = @splat(0);
        const text = drawer_fields.writeNumberTextFitting(&buffer, shown[lane], room, font);
        if (font.textSize(text).w > room + 0.25) return false;
    }
    return true;
}

/// A field's name, as the grid draws it — in its column, or on the line
/// above its value (`rowLayout`).
pub fn drawFieldLabel(descriptor: *const FieldDescriptor, key: usize, overridden: bool) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(@src(), fieldLabel(descriptor), .{}, .{
        .id_extra = key,
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = if (overridden) theme.accent else theme_dvui.onGlass(.muted) },
        .gravity_y = 0.5,
    });
}

pub fn drawFloat(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    descriptor: *const FieldDescriptor,
    ptr: [*]const u8,
    key: usize,
) void {
    const stored: f32 = @floatCast(field_access.readFloat(ptr, descriptor));
    // Several selected and they disagree: the box shows a dash, and ANY
    // value put in it — typed, or dragged on the slider, which sits at the
    // primary's value — is a write to all of them, even one that happens
    // to equal the primary's.
    const mixed = self.mixed_now.any();
    var value = stored;
    var touched = false;
    if (widgetFor(descriptor) == .number_range) {
        const low: f32 = @floatCast(descriptor.min);
        const high: f32 = @floatCast(descriptor.max);
        var fraction = std.math.clamp((stored - low) / (high - low), 0, 1);
        // The wrapper is what carries the value column's margin and the
        // row's centre line: `ds.slider` has no door for either, and a
        // slider hard against the top of a 28 px row is eight pixels above
        // the label naming it (`ui_lint.row_centre`).
        // ⚠ **The slider yields width first** (ruled 2026-09-05). A
        // `ds.slider` asks for 160 logical px, so the row's minimum was
        // label + 160 + the number box — more than a 360 px drawer's field
        // row has. dvui does not shrink a horizontal box that runs off: it
        // gives each child `min(min_size, what is left)` in order, and the
        // number box is LAST, so the whole shortfall came out of the value
        // and `45` drew as `4⁝`. `max_size_content` caps what a widget
        // reports as its minimum (`WidgetData.minSizeSetAndRefresh`), so
        // this makes the SLIDER the child that gives way; it still expands
        // into everything the box does not take.
        var track = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = key,
            .expand = .horizontal,
            .margin = .{ .x = layout.snap(value_margin), .w = layout.snap(value_margin) },
            .gravity_y = 0.5,
            .max_size_content = .{ .w = slider_min_width, .h = dvui.max_float_safe },
        });
        if (ds.slider(@src(), &fraction).size(.sm).idExtra(key).expand(.horizontal).draw()) {
            value = low + fraction * (high - low);
            touched = true;
        }
        track.deinit();
    }
    const low: ?f32 = if (std.math.isFinite(descriptor.min)) @floatCast(descriptor.min) else null;
    const high: ?f32 = if (std.math.isFinite(descriptor.max)) @floatCast(descriptor.max) else null;
    if (self.numberField(key, stored, .{
        .low = low,
        .high = high,
        .shares_row = widgetFor(descriptor) == .number_range,
        .tag = if (self.tagged_field_now) scalar_field_tag else null,
        .mixed = mixed,
    })) |typed| {
        value = typed;
        touched = true;
    }
    if (value != stored or (mixed and touched)) {
        var staging: [max_component_bytes]u8 align(16) = undefined;
        const bytes = stage(&staging, meta, ptr) orelse return;
        field_access.writeFloat(bytes, descriptor, value);
        var value_text: [number_text_max]u8 = @splat(0);
        self.commit(session, entity, meta, descriptor, bytes, .{
            .value = writeExactNumberText(&value_text, value),
        });
    }
}

/// What a caller may vary about one number field.
const NumberOpts = struct {
    /// Bounds a typed value is clamped to, or null for unbounded.
    low: ?f32 = null,
    high: ?f32 = null,
    /// Draw as a vector LANE: fill the fixed-width cell around it rather
    /// than sizing to its own text (`FieldOpts.fill_cell`).
    fill_cell: bool = false,
    /// No horizontal margin inside its cell (`FieldOpts.flush_cell`): a
    /// colour row's four lanes.
    flush_cell: bool = false,
    /// **This field SHARES its row with a slider.** Two children that both
    /// expand split the leftover between them, and half of an odd number of
    /// logical pixels is a quarter of a physical one at 175 % — so the
    /// number box sat off the grid on every ranged field. The box takes a
    /// fixed, snapped width instead and the slider takes the rest.
    shares_row: bool = false,
    /// A dvui tag, for a test's mouse (`FieldOpts.tag`).
    tag: ?[]const u8 = null,
    /// **The selected entities disagree on this value**: the box is empty
    /// with a greyed dash for its placeholder, taking the keyboard seeds
    /// nothing, and any number typed is written (`committedMixedNumber`).
    mixed: bool = false,
};

/// One editable number: the text is written by `writeNumberText` into a
/// buffer this file owns, and the value comes back on Enter or on losing
/// focus — the same rule the string field follows, and the reason the pill
/// can never render empty. Returns the committed value, or null.
///
/// Only one number field can hold the keyboard, so one buffer serves the
/// whole inspector: every field that is not being typed into renders
/// straight from the world, which is also what makes an agent's edit show
/// up under the pointer while you look at it.
pub fn numberField(self: *InspectDrawer, key: usize, stored: f32, opts: NumberOpts) ?f32 {
    const low = opts.low;
    const high = opts.high;
    var scratch: [number_text_max]u8 = @splat(0);
    const editing = self.number_key != null and self.number_key.? == key;
    const buffer: []u8 = if (editing) &self.number_buffer else blk: {
        // Mixed: no number is THE number, so the box holds nothing and its
        // placeholder — the greyed dash — is what shows.
        if (opts.mixed) break :blk &scratch;
        // The whole buffer goes to dvui (typing has to be able to grow past
        // what is rendered), so what the buffer HOLDS must be exactly what
        // `writeNumberText` returned — nothing after the NUL. Asserted here
        // rather than assumed: discarding this slice is what walked a
        // stored 0.9017979 one digit per focus/blur round trip.
        const shown = writeNumberText(&scratch, stored);
        std.debug.assert(std.mem.eql(u8, trimmed(&scratch), shown));
        break :blk &scratch;
    };
    // **The widest thing this box can be asked to show**, so it is sized
    // for that and not for whatever is in it right now: the exact spelling
    // it swaps to the moment it takes the keyboard, with room for a minus.
    var widest_scratch: [number_text_max + 1]u8 = @splat(0);
    const widest = widestNumberText(&widest_scratch, stored);
    const result = textFieldEx(@src(), number_field_ids + key, buffer, .{
        .filter = number_filter,
        .fill_cell = opts.fill_cell,
        .flush_cell = opts.flush_cell,
        .fixed_width = if (opts.shares_row) ranged_field_width else null,
        // A box that can grow is sized to its value; a lane, which cannot,
        // re-spells the value to fit instead. Never while it is being typed
        // in — the edit buffer is the person's, not ours.
        .min_text = if (opts.fill_cell) "" else widest,
        .fit_value = if (opts.fill_cell and !editing and !opts.mixed) stored else null,
        // …and a box that should have had room but whose row did not give it
        // (a ranged field's box comes last, after the slider) re-spells only
        // then: Cloth's Stretch Compliance at the drawer's floor.
        .fit_when_squeezed = if (!opts.fill_cell and !editing and !opts.mixed) stored else null,
        .tag = opts.tag,
        .placeholder = if (opts.mixed) mixed_text else "",
        .mixed = opts.mixed,
    });
    const typed = trimmed(buffer);
    if (result.focused and !editing) {
        // The field just took the keyboard: keep typing in our own buffer
        // from here, seeded with **the exact value**, not with the rounded
        // characters the field was showing. A person who opens a field is
        // reading or retyping the number, and both need every digit
        // (`writeExactNumberText`). A MIXED field has no one value to
        // seed, so it opens empty and the first digit is the new value.
        setBuffer(&self.number_buffer, if (opts.mixed) "" else writeExactNumberText(&scratch, stored));
        self.number_key = key;
        return null;
    }
    if (!editing) return null;
    const done = result.enter_pressed or !result.focused;
    if (!result.focused) self.number_key = null;
    if (!done) return null;
    const committed = (if (opts.mixed)
        committedMixedNumber(typed, low, high)
    else
        committedNumber(typed, stored, low, high)) orelse return null;
    // A clamped value has to replace the text as well, or the field goes on
    // showing what was typed while the world holds the bound.
    const asked = parseNumberText(typed) orelse committed;
    if (asked != committed and self.number_key != null) {
        setBuffer(&self.number_buffer, writeNumberText(&scratch, committed));
    }
    return committed;
}

/// The same for an integer field.
pub fn intField(self: *InspectDrawer, key: usize, stored: i64, descriptor: *const FieldDescriptor, mixed: bool) ?i64 {
    var scratch: [number_text_max]u8 = @splat(0);
    const editing = self.number_key != null and self.number_key.? == key;
    const buffer: []u8 = if (editing) &self.number_buffer else blk: {
        // Mixed: empty, and the placeholder dash shows (`numberField`).
        if (mixed) break :blk &scratch;
        const shown = writeIntText(&scratch, stored);
        std.debug.assert(std.mem.eql(u8, trimmed(&scratch), shown));
        break :blk &scratch;
    };
    // An integer shows exactly what it stores, so the only text it can grow
    // by is a sign (`widestIntText`) — but it is still a measurement and
    // not a constant, so `Priority = -2147483648` gets its own box.
    var widest_scratch: [number_text_max + 1]u8 = @splat(0);
    const result = textFieldEx(@src(), number_field_ids + key, buffer, .{
        .filter = integer_filter,
        .min_text = widestIntText(&widest_scratch, stored),
        .tag = if (self.tagged_field_now) scalar_field_tag else null,
        .placeholder = if (mixed) mixed_text else "",
        .mixed = mixed,
    });
    const typed = trimmed(buffer);
    if (result.focused and !editing) {
        setBuffer(&self.number_buffer, typed);
        self.number_key = key;
        return null;
    }
    if (!editing) return null;
    const done = result.enter_pressed or !result.focused;
    if (!result.focused) self.number_key = null;
    if (!done) return null;
    const low: ?i64 = if (std.math.isFinite(descriptor.min)) @intFromFloat(descriptor.min) else null;
    const high: ?i64 = if (std.math.isFinite(descriptor.max)) @intFromFloat(descriptor.max) else null;
    if (mixed) return committedMixedInt(typed, low, high);
    return committedInt(typed, stored, low, high);
}

pub fn drawInt(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    descriptor: *const FieldDescriptor,
    ptr: [*]const u8,
    key: usize,
) void {
    const stored = field_access.readInt(ptr, descriptor);
    const mixed = self.mixed_now.any();
    const value = self.intField(key, stored, descriptor, mixed) orelse return;
    // A mixed field writes whatever was typed, even the primary's value.
    if (!mixed and value == stored) return;
    var staging: [max_component_bytes]u8 align(16) = undefined;
    const bytes = stage(&staging, meta, ptr) orelse return;
    field_access.writeInt(bytes, descriptor, value) catch return;
    var value_text: [number_text_max]u8 = @splat(0);
    self.commit(session, entity, meta, descriptor, bytes, .{ .value = writeIntText(&value_text, value) });
}

pub fn drawBool(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    descriptor: *const FieldDescriptor,
    ptr: [*]const u8,
    key: usize,
) void {
    // Mixed is INDETERMINATE: drawn as a filled box with a dash, and a
    // click turns it ON for the whole set — so it starts from off.
    const mixed = self.mixed_now.any();
    var value = if (mixed) false else field_access.readBool(ptr, descriptor);
    var wrap = valueWrap(@src(), key, .horizontal);
    // Tag the checkbox's own fitted cell, as scalar and vector controls
    // already do. The expanding value column is wider than its hit area.
    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .tag = if (self.tagged_field_now) scalar_field_tag else null,
    });
    const changed = ds.checkbox(@src(), &value).size(.sm).idExtra(key).draw();
    // What the box shows, in the dump: `on`, `off`, or the dash.
    ui_dump.noteText(cell.data().id.asU64(), if (mixed and !changed) mixed_text else if (value) "on" else "off");
    if (mixed and !changed) drawIndeterminate(cell.data().contentRectScale());
    cell.deinit();
    wrap.deinit();
    if (!changed) return;
    var staging: [max_component_bytes]u8 align(16) = undefined;
    const bytes = stage(&staging, meta, ptr) orelse return;
    field_access.writeBool(bytes, descriptor, value);
    self.commit(session, entity, meta, descriptor, bytes, .{ .value = if (value) "on" else "off" });
}

pub fn drawLanes(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    descriptor: *const FieldDescriptor,
    ptr: [*]const u8,
    key: usize,
) void {
    const theme = ds.tokens.current;
    const raw = field_access.readLanes(ptr, descriptor);
    // A rotation is STORED as a quaternion and SHOWN as three degree lanes
    // (`descriptor.quaternion`, `math/euler.zig`): the view converts on the
    // way in and on the way out, and the scene file never sees degrees.
    const is_quaternion = isQuaternionField(descriptor);
    const stored = if (is_quaternion) shownLanes(euler.degreesFromQuat(raw)) else raw;
    var lanes = stored;
    const count = laneCount(descriptor);
    const is_color = descriptor.field_type == .color;

    // The group is a value widget like any other: the same left edge, the
    // same centre line. Its own children are the lanes, `laneGap` apart.
    var group = dvui.box(@src(), .{ .dir = .horizontal, .gap = laneGap() }, .{
        .id_extra = key,
        .expand = .horizontal,
        .margin = .{ .x = layout.snap(value_margin), .w = layout.snap(value_margin) },
        .gravity_y = 0.5,
    });
    defer group.deinit();

    if (is_color) {
        // A colour the selected entities disagree on has no one swatch: it
        // is drawn EMPTY — the frame and nothing in it — beside lanes whose
        // mixed ones say so with a dash.
        const mixed_colour = self.mixed_now.any();
        var swatch = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = key,
            // Sized so the OUTER box is whole physical pixels: 20 + two
            // 1 px borders is 38.5 physical at 175 %, and every lane to
            // its right inherited the half pixel.
            .min_size_content = .{ .w = colorSwatchInner(dvui.windowNaturalScale()), .h = colorSwatchInner(dvui.windowNaturalScale()) },
            .gravity_y = 0.5,
            .background = !mixed_colour,
            .color_fill = .{ .color = colorOf(lanes) },
            .corners = dvui.CornerRect.round(theme.radius_sm),
            .border = dvui.Rect.all(theme.border_width),
            .color_border = .{ .color = theme.border_strong },
        });
        swatch.deinit();
    }

    // Which lane of THIS row holds the keyboard, if any — the one allowed
    // to be wider than its neighbours while it is being read or retyped.
    var focused_lane: ?usize = null;
    if (self.number_key) |editing| {
        if (editing >= key * 8 and editing < key * 8 + count) focused_lane = editing - key * 8;
    }
    // ⚠ **The span comes from dvui, not from arithmetic.** The gaps and
    // margins dvui puts around a label and a text entry are not ours to
    // predict — an estimate that was 12 px per lane short squeezed the
    // last lane of a `vec3` to two thirds of its neighbours. The group is
    // `expand = .horizontal`, so its rect is the row's remaining width on
    // every frame after the layout has settled; `laneFieldSpace` is only
    // the first frame's estimate.
    const measured = group.data().contentRect().w;
    const group_span = if (measured > 1) measured else laneFieldSpaceIn(self.rowWidth());
    // ⚠ **A colour's swatch is IN the group**, and it and the gap after it
    // are not the lanes' to divide. Dividing the whole group gave four
    // lanes 26 px more than there was, and dvui's answer to an overflowing
    // row is to give the LAST child what is left: a Light's A lane drew as
    // a 3 px box (found by `drawer_multi_tests.zig`'s lint, 2026-09-24).
    const span = if (is_color) @max(0, group_span - colorSwatchOuter(dvui.windowNaturalScale()) - laneGap()) else group_span;
    const widths = laneWidths(span, count, focused_lane, dvui.windowNaturalScale());

    var changed: ?usize = null;
    for (0..count) |lane| {
        const names = if (is_color) color_lane_names else lane_names;
        // One cell per lane, exactly the width the row budgeted, holding
        // the caption and the number box. The caption lives INSIDE the
        // cell so that everything dvui adds around it is paid for out of
        // the lane's own budget rather than out of the next lane's; the
        // cell is also what carries the tag, so a test measures the budget
        // rather than whatever the entry made of it.
        var cell = dvui.box(@src(), .{ .dir = .horizontal, .gap = lane_caption_gap }, .{
            .id_extra = key * 8 + lane,
            .min_size_content = .{ .w = widths[lane], .h = control_height },
            .max_size_content = .{ .w = widths[lane], .h = dvui.max_float_safe },
            .tag = if (self.tagged_field_now) lane_field_tags[lane] else null,
        });
        // ⚠ **No padding.** A dvui label pads itself 6 px a side, and in a
        // caption whose content is pinned to `lane_label_width` those
        // twelve pixels are pure loss: they come out of the number beside
        // it, which is the one thing in the cell that cannot grow. Twelve
        // of a lane's ~40 px of text is the difference between `-1235` and
        // `-1e3` (measured at 175 %, 2026-09-05). The caption owns its
        // glyph; the cell owns the spacing (`lane_caption_gap`), and
        // `laneCellsWidth` reserves exactly this.
        dvui.labelNoFmt(@src(), names[lane], .{}, .{
            .id_extra = key * 8 + lane,
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme_dvui.onGlass(.weak) },
            .padding = .{},
            .min_size_content = .{ .w = lane_label_width, .h = 0 },
            .max_size_content = .{ .w = lane_label_width, .h = dvui.max_float_safe },
            .gravity_y = 0.5,
        });
        const committed = self.numberField(key * 8 + lane, lanes[lane], .{
            .low = if (is_color) 0 else null,
            .high = if (is_color) 1 else null,
            .fill_cell = true,
            .flush_cell = is_color,
            .mixed = self.mixed_now.lane(lane),
        });
        cell.deinit();
        if (committed) |typed| {
            lanes[lane] = typed;
            changed = lane;
        }
    }
    const edited_lane = changed orelse return;
    var staging: [max_component_bytes]u8 align(16) = undefined;
    const bytes = stage(&staging, meta, ptr) orelse return;
    // ⚠ A degree lane is committed through the QUATERNION, so the other two
    // lanes are re-derived from it on the next frame. Typing 359.99 into Y
    // stores the rotation that names and the lane then reads −0.01; at a
    // pole, Z collapses into Y. Both are the honest answer for what was
    // stored, and the alternative — remembering the typed triple — makes the
    // field disagree with the scene file.
    field_access.writeLanes(bytes, descriptor, if (is_quaternion)
        euler.quatFromDegrees(.{ lanes[0], lanes[1], lanes[2] })
    else
        lanes);
    var value_text: [number_text_max]u8 = @splat(0);
    self.commit(session, entity, meta, descriptor, bytes, .{
        .lane = edited_lane,
        .value = writeExactNumberText(&value_text, lanes[edited_lane]),
        .color = is_color,
        .number = lanes[edited_lane],
    });
}

pub fn drawString(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    descriptor: *const FieldDescriptor,
    ptr: [*]const u8,
    key: usize,
) void {
    const stored = field_access.readString(ptr, descriptor);
    const slot = self.slotFor(meta, descriptor) orelse {
        dvui.labelNoFmt(@src(), stored, .{}, .{
            .id_extra = key,
            .font = ds.font(ds.tokens.current.font_size_md),
            .color_text = .{ .color = ds.tokens.current.text_secondary },
        });
        return;
    };
    // Not being typed in: the world owns the text, so an agent's edit shows.
    // Mixed: the entities' texts differ, so the field is empty with the
    // greyed dash for a placeholder, and only something TYPED is a write.
    const mixed = self.mixed_now.any();
    if (!slot.editing) slot.set(if (mixed) "" else stored);
    const result = textFieldEx(@src(), key + 32, &slot.buffer, .{
        .tag = if (self.tagged_field_now) scalar_field_tag else null,
        .placeholder = if (mixed) mixed_text else "",
        .mixed = mixed,
    });
    const typed = slot.text();
    const should_commit = result.enter_pressed or (slot.editing and !result.focused);
    slot.editing = result.focused;
    if (!should_commit) return;
    if (if (mixed) typed.len == 0 else std.mem.eql(u8, typed, stored)) return;
    var staging: [max_component_bytes]u8 align(16) = undefined;
    const bytes = stage(&staging, meta, ptr) orelse return;
    field_access.writeString(bytes, descriptor, typed) catch |err| {
        log.warn("{s}.{s}: {s}", .{ meta.name, descriptor.name, @errorName(err) });
        return;
    };
    self.commit(session, entity, meta, descriptor, bytes, .{ .value = typed });
}

pub fn drawEnum(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    descriptor: *const FieldDescriptor,
    ptr: [*]const u8,
    key: usize,
) void {
    const stored = field_access.readEnumIndex(ptr, descriptor) orelse 0;
    var choice = stored;
    // ⚠ **The dropdown's own height is not on the grid and cannot be made
    // to be.** `DropdownWidget` puts the caption in a label whose height is
    // the FONT's — 13.371 logical, 23.4 physical at 175 % — and refuses a
    // `min_size_content.h` (it reaches the inner menu item, which replaces
    // it), so no padding can make the total whole. The cell around it can:
    // a box of exactly one control height, with the dropdown centred in it,
    // stops the fraction here instead of handing it to this field's row,
    // the rows under it and the card's own bottom edge.
    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = key,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = control_height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = control_height },
        // The `value_margin` every other value widget carries moves OUT of
        // the dropdown and onto the cell, or the column's left edge would
        // be 4 px left of every field beside it (`ui_lint.column`).
        .margin = .{ .x = layout.snap(value_margin), .w = layout.snap(value_margin) },
        .gravity_y = 0.5,
    });
    // Mixed: a dropdown with NO choice (the greyed dash), and any pick is a
    // write to the whole set — even the primary's own variant.
    const mixed = self.mixed_now.any();
    const changed = fieldDropdownRich(
        @src(),
        key,
        &choice,
        descriptor.enum_names,
        "",
        true,
        if (self.tagged_field_now) scalar_field_tag else null,
        .{ .mixed = mixed },
    );
    cell.deinit();
    if (!changed) return;
    if (!mixed and choice == stored) return;
    var staging: [max_component_bytes]u8 align(16) = undefined;
    const bytes = stage(&staging, meta, ptr) orelse return;
    field_access.writeEnumIndex(bytes, descriptor, choice) catch return;
    self.commit(session, entity, meta, descriptor, bytes, .{
        .value = if (choice < descriptor.enum_names.len) descriptor.enum_names[choice] else "",
    });
}

pub fn drawEntityRef(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    descriptor: *const FieldDescriptor,
    ptr: [*]const u8,
    key: usize,
) void {
    const stored = field_access.readEntity(ptr, descriptor);
    const count = self.fillEntityChoices(&session.world);
    var choice: usize = 0;
    for (self.entity_ids[0..count], 0..) |candidate, index| {
        if (candidate == stored) choice = index;
    }
    const before = choice;
    const mixed = self.mixed_now.any();
    const changed = fieldDropdownRich(
        @src(),
        key,
        &choice,
        self.entity_names[0..count],
        "",
        false,
        if (self.tagged_field_now) scalar_field_tag else null,
        .{ .mixed = mixed, .placeholder = "Search entities", .noun = "entity" },
    );
    if (!changed or choice >= count) return;
    if (!mixed and choice == before) return;
    var staging: [max_component_bytes]u8 align(16) = undefined;
    const bytes = stage(&staging, meta, ptr) orelse return;
    field_access.writeEntity(bytes, descriptor, self.entity_ids[choice]);
    self.commit(session, entity, meta, descriptor, bytes, .{ .value = self.entity_names[choice] });
}

/// A stable text buffer for one string field, or null when every slot is
/// taken by another field this frame (never happens for the built-ins: the
/// pool holds one slot per string field of every component at once).
pub fn slotFor(self: *InspectDrawer, meta: *const ComponentMeta, descriptor: *const FieldDescriptor) ?*TextSlot {
    return self.slotForKey(slotKey(meta, descriptor));
}

pub fn slotForKey(self: *InspectDrawer, key: u64) ?*TextSlot {
    var free: ?*TextSlot = null;
    var oldest: ?*TextSlot = null;
    for (&self.text_slots) |*slot| {
        if (slot.key == key) {
            slot.used = self.frame;
            return slot;
        }
        if (slot.key == 0 and free == null) free = slot;
        if (oldest == null or slot.used < oldest.?.used) oldest = slot;
    }
    const claimed = free orelse oldest orelse return null;
    if (claimed.used == self.frame) return null;
    claimed.* = .{ .key = key, .used = self.frame };
    return claimed;
}

/// Write one field as a partial `set_component` update, through the engine's
/// own serializer so the JSON is exactly what `applyComponentJson` parses.
/// `bytes` is a staged copy of the component with the new value in it;
/// `edit` is what the caption will say about it.
pub fn commit(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    meta: *const ComponentMeta,
    descriptor: *const FieldDescriptor,
    bytes: [*]const u8,
    edit: FieldEdit,
) void {
    // Several selected: the same field, to every one of them.
    if (self.edit_set.len > 1) return self.commitSet(session, meta, descriptor, bytes, edit);
    var buffer: [json_buffer_bytes]u8 = undefined;
    const fields_json = fieldJson(&buffer, descriptor, bytes) orelse return;
    // What it was, for the edit trail's old -> new.
    var was_buffer: [json_buffer_bytes]u8 = undefined;
    const was_json = if (session.world.getComponentByMeta(entity, meta)) |live| fieldJson(&was_buffer, descriptor, live) else null;
    session.ops().setComponent(.{
        .entity = entity,
        .component = meta.name,
        .fields_json = fields_json,
    }) catch |err| {
        log.err("{s}.{s}: {s}", .{ meta.name, descriptor.name, @errorName(err) });
        return;
    };
    recordPlayEdit(&session.play_changes, session.play_state, entity, meta.name, fields_json);
    // On the copy's edit trail under the caption's own key, so the caption
    // below joins it as one entry (docs/HISTORY.md → "The edit trail").
    var was_text: [96]u8 = undefined;
    var is_text: [96]u8 = undefined;
    edit_trail_ops.recordPerson(session, .{
        .key = fieldEditKey(entity, meta, descriptor, edit.lane),
        .entity = entity,
        .name = session.world.getName(entity) orelse "",
        .component = meta.name,
        .field = descriptor.name,
        .old = if (was_json) |json| edit_trail.valueText(&was_text, edit_trail.fieldValue(json)) else "",
        .new = edit_trail.valueText(&is_text, edit_trail.fieldValue(fields_json)),
    });
    // ⚠ **A field edit is a checkpoint too.** Everything the tree does
    // (the eye, a rename, a reparent, Delete) recorded one and the
    // component cards did not, so typing `2.5` into `Transform.position.x`
    // changed the world, changed no history, and rode into whatever
    // unrelated edit came next — `edit: Hid Cube_3` carried a position
    // change nobody had asked it to (gate run 2026-09-04). One caption per
    // committed field, through the same `takeEdit` door every other verb
    // uses.
    var caption_buffer: [context_mod.DirectEdits.caption_bytes]u8 = undefined;
    var caption_writer = std.Io.Writer.fixed(&caption_buffer);
    writeFieldCaption(&caption_writer, session.world.getName(entity) orelse "an entity", meta, descriptor, edit);
    self.noteEditKeyed(caption_writer.buffered(), fieldEditKey(entity, meta, descriptor, edit.lane));
}

/// **One field committed while several entities are selected**: written to
/// EVERY entity the cards edit, each through its own `ops.setComponent`
/// (and its own play-mode record), as ONE caption — "Set 3 entities'
/// Light.intensity to 2" — so it is one checkpoint and one `Ctrl+Z`.
///
/// `source` is the primary's staged copy with the new value in it. A whole
/// field is copied from it; a vector LANE is set on each entity's own
/// vector instead (`setShownLane`), because typing into X must not also
/// write the primary's Y and Z over everybody else's.
pub fn commitSet(
    self: *InspectDrawer,
    session: *Session,
    meta: *const ComponentMeta,
    descriptor: *const FieldDescriptor,
    source: [*]const u8,
    edit: FieldEdit,
) void {
    var written: usize = 0;
    var last: Entity = 0;
    for (self.edit_set) |target| {
        // Re-read per entity: the previous write may have moved the store.
        const ptr = session.world.getComponentByMeta(target, meta) orelse continue;
        var staging: [max_component_bytes]u8 align(16) = undefined;
        const bytes = stage(&staging, meta, ptr) orelse continue;
        if (edit.lane) |lane_index| {
            setShownLane(bytes, descriptor, lane_index, edit.number);
        } else {
            copyField(bytes, source, descriptor) catch |err| {
                log.warn("{s}.{s} on {d}: {s}", .{ meta.name, descriptor.name, target, @errorName(err) });
                continue;
            };
        }
        var buffer: [json_buffer_bytes]u8 = undefined;
        const fields_json = fieldJson(&buffer, descriptor, bytes) orelse continue;
        session.ops().setComponent(.{
            .entity = target,
            .component = meta.name,
            .fields_json = fields_json,
        }) catch |err| {
            log.err("{s}.{s} on {d}: {s}", .{ meta.name, descriptor.name, target, @errorName(err) });
            continue;
        };
        recordPlayEdit(&session.play_changes, session.play_state, target, meta.name, fields_json);
        written += 1;
        last = target;
    }
    if (written == 0) return;
    var subject_buffer: [world_mod.Name.max_len + count_text_max]u8 = undefined;
    const subject = if (written == 1)
        subjectText(&subject_buffer, session.world.getName(last) orelse "an entity", 1)
    else
        setSubjectText(&subject_buffer, written);
    var caption_buffer: [context_mod.DirectEdits.caption_bytes]u8 = undefined;
    var caption_writer = std.Io.Writer.fixed(&caption_buffer);
    writeFieldCaption(&caption_writer, subject, meta, descriptor, edit);
    self.noteEditKeyed(caption_writer.buffered(), fieldEditKeySet(self.edit_set, meta, descriptor, edit.lane));
}

/// `{"<field>": <value>}` for one field of a staged component, written by the
/// engine's own serializer so it is exactly what `applyComponentJson` parses.
/// Null when it does not fit `buffer`.
fn fieldJson(buffer: []u8, descriptor: *const FieldDescriptor, bytes: [*]const u8) ?[]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var stringify: serialization.Stringify = .{ .writer = &writer };
    stringify.beginObject() catch return null;
    stringify.objectField(descriptor.name) catch return null;
    serialization.writeField(&stringify, descriptor, bytes) catch return null;
    stringify.endObject() catch return null;
    return writer.buffered();
}

/// One direct edit the drawer made, on its way to the status strip, the
/// agent's context and a checkpoint (`InspectDrawer.takeEdit`).
pub const Edit = struct {
    /// What happened, in a person's words ("Hid Cube_3").
    caption: []const u8,
    /// Non-zero when a repeat of the same edit must REPLACE this one in the
    /// pending checkpoint rather than count beside it (`fieldEditKey`).
    key: u64 = 0,
};

/// What one committed field is called, and what makes two commits the SAME
/// edit. A slider dragged for a second writes a `set_component` every frame;
/// they are one checkpoint, not sixty (`PendingCheckpoint.add`).
pub const FieldEdit = struct {
    /// The lane of a vector or colour field, or null for a scalar.
    lane: ?usize = null,
    /// The new value in the words a caption uses ("2.5", "on", "Player").
    value: []const u8 = "",
    /// `R`/`G`/`B`/`A` rather than `X`/`Y`/`Z`/`W` for a colour's lanes.
    color: bool = false,
    /// The lane's new value **in the units the row shows** (degrees for a
    /// rotation) — what a set edit writes into each entity's own vector, so the
    /// lanes nobody typed into stay each entity's own (`setShownLane`).
    number: f32 = 0,
};

/// "Set Cube_2 Transform.position.x to 2.5" — the caption a committed field
/// edit carries into the status strip, the agent's context and the checkpoint.
/// Names the ENTITY, because "Set position.x" in a scene of six crates says
/// nothing about which one moved.
pub fn writeFieldCaption(
    writer: *std.Io.Writer,
    name: []const u8,
    meta: *const ComponentMeta,
    descriptor: *const FieldDescriptor,
    edit: FieldEdit,
) void {
    writer.print("Set {s} {s}.{s}", .{ name, meta.name, descriptor.name }) catch return;
    if (edit.lane) |lane| {
        const names = if (edit.color) color_lane_names else lane_names;
        if (lane < names.len) writer.print(".{s}", .{lowerLane(names[lane])}) catch return;
    }
    if (edit.value.len > 0) writer.print(" to {s}", .{edit.value}) catch return;
}

/// `X` → `x`. The lane captions are drawn upper case and read lower case in a
/// sentence, which is also how `Transform.position.x` is spelled everywhere
/// else (the scene file, the Lua API, `zigame scene`).
fn lowerLane(name: []const u8) []const u8 {
    return switch (name[0]) {
        'X' => "x",
        'Y' => "y",
        'Z' => "z",
        'W' => "w",
        'R' => "r",
        'G' => "g",
        'B' => "b",
        'A' => "a",
        else => name,
    };
}

/// The identity of one editable field: two writes that share it are the same
/// edit, coalesced into one checkpoint however many frames a drag took.
pub fn fieldEditKey(entity: Entity, meta: *const ComponentMeta, descriptor: *const FieldDescriptor, lane: ?usize) u64 {
    var hasher = std.hash.Fnv1a_64.init();
    hasher.update(std.mem.asBytes(&entity));
    hasher.update(meta.name);
    hasher.update(".");
    hasher.update(descriptor.name);
    const lane_byte: u8 = if (lane) |value| @intCast(@min(value, 3) + 1) else 0;
    hasher.update(&.{lane_byte});
    const key = hasher.final();
    return if (key == 0) 1 else key;
}

/// Copy a component's bytes into `staging` so one field can be changed without
/// touching the world. Null when the component is bigger than the buffer.
pub fn stage(staging: []u8, meta: *const ComponentMeta, ptr: [*]const u8) ?[*]u8 {
    if (meta.size > staging.len) {
        log.err("{s} is {d} bytes, over the inspector's staging buffer", .{ meta.name, meta.size });
        return null;
    }
    @memcpy(staging[0..meta.size], ptr[0..meta.size]);
    return staging.ptr;
}

fn slotKey(meta: *const ComponentMeta, descriptor: *const FieldDescriptor) u64 {
    var hasher = std.hash.Fnv1a_64.init();
    hasher.update(meta.name);
    hasher.update(".");
    hasher.update(descriptor.name);
    const key = hasher.final();
    return if (key == 0) 1 else key;
}

/// The text-slot key for one reaction row's `event`, `target` or `value`. The
/// same pool as the string fields — a slot is claimed while a row's field has
/// the keyboard and given back the moment another field wants one.
pub fn rowSlotKey(meta: *const ComponentMeta, row_index: usize, which: reactions_editor.Column) u64 {
    var hasher = std.hash.Fnv1a_64.init();
    hasher.update(meta.name);
    hasher.update(".reactions[");
    hasher.update(std.mem.asBytes(&row_index));
    hasher.update("].");
    hasher.update(@tagName(which));
    const key = hasher.final();
    return if (key == 0) 1 else key;
}

/// One label on the property grid's own column, for a control that is not a
/// component FIELD (a reaction row's `On`, `Do`, `Target`, `Value`) — so a row
/// of the row editor starts on the same x as every field above it.
pub fn rowLabel(src: std.builtin.SourceLocation, key: usize, text: []const u8, column: f32) void {
    const theme = ds.tokens.current;
    var box = dvui.box(src, .{ .dir = .horizontal }, .{
        .id_extra = key,
        .min_size_content = .{ .w = column, .h = row_height },
        .max_size_content = .{ .w = column, .h = dvui.max_float_safe },
        .gravity_y = 0.5,
    });
    defer box.deinit();
    dvui.labelNoFmt(@src(), text, .{}, .{
        .id_extra = key,
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.muted) },
        .gravity_y = 0.5,
    });
}

fn colorOf(lanes: [4]f32) dvui.Color {
    return .{
        .r = channel(lanes[0]),
        .g = channel(lanes[1]),
        .b = channel(lanes[2]),
        .a = channel(lanes[3]),
    };
}

fn channel(value: f32) u8 {
    return @intFromFloat(std.math.clamp(value, 0, 1) * 255.0);
}

/// Options for a box whose edge is a **rule** rather than a frame.
///
/// ⚠ dvui draws a NON-UNIFORM border as one big rect with the background
/// painted on top, so a box that has one and no background makes it force a
/// background on: `borderAndBackground … forcing background on` every frame
/// (5,502 lines in one session, and a stray hairline where the fill should be).
/// Pairing them here means a caller cannot write the broken half.
pub fn edgeOpts(edge: dvui.Rect, fill: dvui.Color, rule: dvui.Color) dvui.Options {
    return .{
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = fill },
        .border = edge,
        .color_border = .{ .color = rule },
    };
}

/// Where the number fields' `id_extra` values start. Every `textFieldEx` call
/// site shares one id space (the focus flag is stored under `0x5200 + id`), so
/// the string fields (`key + 32`), the rename row (`0x400 + row`) and the
/// numbers must not overlap.
const number_field_ids: usize = 0x8000;
/// Where the reaction rows' widget ids start — clear of the numbers, the string
/// fields (`key + 32`) and the rename row. One row gets 64 of them, one card
/// 4096, which is far more than five columns and four rows ever need.
pub const reaction_field_ids: usize = 0x40000;
/// Where a script-declared field's key sits inside its card's 256, past every
/// metadata field (no built-in has 128) and inside the next card's base.
const script_field_key_base: usize = 128;
/// How many declared fields one `Script` may draw — `script_fields.max_fields`,
/// stated here because the components tier must not be imported for a number
/// (`drawer_behaviours_tests` draws a script that declares that many). 32 is
/// what the card's key space holds: field `i` keys `128 + i` and its text box
/// `160 + i`, both under the next card's 256, and its lanes `key * 8 + lane`
/// under the next card's `2048`.
const script_field_max: usize = 32;
/// Which field a harness wants to reach with a mouse (`InspectDrawer.tag_field`).
pub const TaggedField = struct {
    /// The component's registered name, e.g. "Transform".
    component: []const u8,
    /// The field's registered name, e.g. "position".
    field: []const u8,
};
