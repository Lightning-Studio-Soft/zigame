//! The field -> widget mapping (pure): `widgetFor` is the whole table and it is
//! exhaustive over `FieldType`, so an unmapped type is a compile error. Also the
//! measured label column (`measureColumn`, `columnWidthIn`, `rowLayout`) and the
//! number text every value box shows and reads back (`writeNumberText`,
//! `parseNumberText`, `committedNumber`). Re-exported by `inspect_drawer.zig`.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const euler = @import("../math/euler.zig");
const layout = @import("layout.zig");
const component_meta = @import("../ecs/component_meta.zig");
const FieldDescriptor = component_meta.FieldDescriptor;
const ComponentMeta = component_meta.ComponentMeta;

const drawer_layout = @import("drawer_layout.zig");
const drawer_widgets = @import("drawer_widgets.zig");
const laneCellsWidth = drawer_layout.laneCellsWidth;
const fieldRowWidth = drawer_layout.fieldRowWidth;
const setBuffer = drawer_widgets.setBuffer;

// ─── 2. Field → widget mapping ──────────────────────────────────────────────

/// Which editor a `FieldDescriptor` gets. Exhaustive over `FieldType`: a new
/// field type does not compile until it is mapped here.
pub const Widget = enum {
    /// Float with no range: a typed number box.
    number,
    /// Float with both bounds: a slider beside the number box.
    number_range,
    /// Integer with no range.
    integer,
    /// Integer with both bounds.
    integer_range,
    /// Bool: a checkbox.
    toggle,
    /// vec2 / vec3 / vec4: one number box per meaningful lane.
    vector,
    /// color: four number boxes and a swatch.
    color,
    /// Fixed-capacity string: a text field, committed on Enter or blur.
    text,
    /// Enum: a dropdown of the variant names.
    choice,
    /// Entity id: a dropdown over the scene's entities, plus "none".
    entity_ref,
};

/// True when both bounds are finite, i.e. the value can be dragged on a track.
pub fn hasRange(descriptor: *const FieldDescriptor) bool {
    return std.math.isFinite(descriptor.min) and std.math.isFinite(descriptor.max) and descriptor.max > descriptor.min;
}

/// The mapping. This is the whole inspector: everything else is layout.
pub fn widgetFor(descriptor: *const FieldDescriptor) Widget {
    return switch (descriptor.field_type) {
        .float => if (hasRange(descriptor)) .number_range else .number,
        .int => if (hasRange(descriptor)) .integer_range else .integer,
        .bool => .toggle,
        .vec2, .vec3, .vec4 => .vector,
        .color => .color,
        .string => .text,
        .enum_field => .choice,
        .entity => .entity_ref,
    };
}

/// Human label for a field: the descriptor's display name, or its field name.
pub fn fieldLabel(descriptor: *const FieldDescriptor) []const u8 {
    return if (descriptor.display_name.len > 0) descriptor.display_name else descriptor.name;
}

/// **The margin dvui puts around a text entry and a dropdown** (`Rect.all(4)`
/// in both widgets' `defaults`), given to every OTHER kind of value widget as
/// well. That is what makes "one left edge per card" true for a checkbox, a
/// slider and a vector row too, without reaching into the design system: the
/// value column is the label column plus the row's gap plus this.
pub const value_margin: f32 = 4;

/// **Widest a measured label column may grow to**, before the card's own lanes
/// are taken into account. A name stops taking room from the values it names at
/// some point, and a column past a third of the drawer is that point.
pub const field_label_max_width: f32 = 132;

/// **The label column for a card whose widest label TEXT measures `widest`
/// and whose widest vector row draws `lanes` lanes.**
///
/// A dvui label pads itself (`LabelWidget.defaults`, 6 px a side) and asks for
/// text-plus-padding, so the column pays for that too — measuring only the
/// glyphs is how a 53 px label ended up in a 44 px column, elided again by a
/// narrower number. The ceiling is whichever is smaller: the flat
/// `field_label_max_width`, or what leaves the card's own widest vector row its
/// narrowest usable lanes (`laneCellsWidth`). Rounded UP to the 4 px grid, so
/// the value column is on the grid too, and snapped to a physical pixel.
/// The widest label and the most lanes over a set of components — the two
/// numbers `columnWidthFor` needs, measured in the font the labels are drawn in.
pub fn measureColumn(metas: []const *const ComponentMeta) struct { widest: f32, lanes: usize } {
    const theme = ds.tokens.current;
    const font = ds.font(theme.font_size_md);
    var widest: f32 = 0;
    var lanes: usize = 0;
    for (metas) |meta| {
        for (meta.fields) |*descriptor| {
            widest = @max(widest, font.textSize(fieldLabel(descriptor)).w);
            lanes = @max(lanes, laneCount(descriptor));
        }
    }
    return .{ .widest = widest, .lanes = lanes };
}

pub fn columnWidthFor(widest: f32, lanes: usize, scale: f32) f32 {
    return columnWidthIn(fieldRowWidth(), widest, lanes, scale);
}

/// `columnWidthFor` in a field row `row_width` logical pixels wide — the row a
/// drawer narrower than `width` really gives (`fieldRowWidthAt`).
pub fn columnWidthIn(row_width: f32, widest: f32, lanes: usize, scale: f32) f32 {
    const grid: f32 = 4;
    const padding = dvui.LabelWidget.defaults.paddingGet();
    const wanted = widest + padding.x + padding.w;
    const ceiling = @max(grid, @min(field_label_max_width, row_width - laneCellsWidth(lanes)));
    // UP to the grid for what the labels want, DOWN to it for the ceiling: a
    // column rounded up past its ceiling is the elision it exists to prevent.
    const wanted_on_grid = @ceil(@max(wanted, grid) / grid) * grid;
    const ceiling_on_grid = @max(grid, @floor(ceiling / grid) * grid);
    return layout.snapAt(@min(wanted_on_grid, ceiling_on_grid), scale);
}

/// **How one property row is laid out**, given what its label asks for and
/// what the panel's label column and field row hold (`rowLayout`).
pub const RowLayout = enum {
    /// Label in the column, value beside it — the grid.
    inline_row,
    /// The label does not fit the column: it gets a line of its own ABOVE the
    /// value, and the value stays at the value column's left edge, exactly
    /// where it would have been beside it.
    label_above,
    /// The row's lanes do not fit beside the column (the panel's column was
    /// widened by another card): the label goes above and the lanes take the
    /// whole row under it.
    lanes_below,
};

/// **A name is never cut, and a lane is never crushed** (2026-09-24). The label
/// column is one per panel and capped by each card's widest vector row
/// (`columnWidthIn`), so a narrow drawer — or a card whose colour row leaves
/// the column 44 px — used to ELIDE long names: Material's "Metallic
/// Roughness Texture" and PostProcess's "Chromatic Aberration" were cut even
/// at 360, and at the 320 floor every name longer than the column was. Now a
/// label wider than
/// the column goes on its own line above its value (`label_above`), and a
/// vector row whose lanes the column leaves no room for (another card widened
/// it) puts its lanes on the whole line under its label (`lanes_below`).
/// Everything that fitted before is laid out exactly as before.
///
/// `label_wanted` is the label's text plus a dvui label's padding (the same
/// number `columnWidthIn` measures), `lanes` the row's lane count (0 for a
/// scalar) and `row_width` the field row (`fieldRowWidthAt`).
pub fn rowLayout(label_wanted: f32, column: f32, lanes: usize, row_width: f32) RowLayout {
    const slack: f32 = 0.25;
    const lanes_fit = lanes == 0 or column <= row_width - laneCellsWidth(lanes) + slack;
    if (!lanes_fit) return .lanes_below;
    if (label_wanted > column + slack) return .label_above;
    return .inline_row;
}

/// What a field's label asks for: its text in the face labels are drawn in,
/// plus a dvui label's own padding — `columnWidthIn`'s `wanted` — rounded up
/// to whole physical pixels the way dvui's `snap_to_pixels` rounds the
/// label's own min size. Unrounded, a 44.2 px "Intensity" passed
/// `rowLayout`'s quarter-pixel slack into a 44 px column at 1.0 and was then
/// drawn asking for 45: cut by a pixel. Only callable inside a frame.
pub fn labelWanted(descriptor: *const FieldDescriptor) f32 {
    const theme = ds.tokens.current;
    const padding = dvui.LabelWidget.defaults.paddingGet();
    const raw = ds.font(theme.font_size_md).textSize(fieldLabel(descriptor)).w + padding.x + padding.w;
    const scale = dvui.windowNaturalScale();
    if (!(scale > 0)) return raw;
    return @ceil(raw * scale - 0.001) / scale;
}

/// **A rotation, shown as degrees rather than as four quaternion lanes.** The
/// flag is the component author's (`FieldDescriptor.quaternion`, set on
/// `Transform.rotation`); the storage is untouched, so the scene file, the Lua
/// API and `zigame scene` all still hold `x, y, z, w`.
pub fn isQuaternionField(descriptor: *const FieldDescriptor) bool {
    return descriptor.quaternion and descriptor.field_type == .vec4;
}

/// How many lanes a vector row DRAWS: three for a quaternion (X, Y, Z degrees),
/// otherwise one per meaningful lane of the stored value. **Three is also what
/// keeps the property grid honest** — a four-lane row put its captions at four
/// x that no three-lane row shares, and its W lane was narrow enough to read
/// "0.9(".
pub fn laneCount(descriptor: *const FieldDescriptor) usize {
    if (isQuaternionField(descriptor)) return 3;
    return descriptor.field_type.lanes();
}

/// Three degree lanes in the four-lane shape the row draws from; the fourth is
/// never read, and zero is what the stored quaternion's unused lane would be.
pub fn shownLanes(angles: euler.Degrees) [4]f32 {
    return .{ angles[0], angles[1], angles[2], 0 };
}

/// Axis captions for the lanes of a vector-like field.
pub const lane_names = [4][]const u8{ "X", "Y", "Z", "W" };
pub const color_lane_names = [4][]const u8{ "R", "G", "B", "A" };

/// Longest text a number field holds. `{d}` on an `f32` never needs 24 bytes.
pub const number_text_max: usize = 24;

/// **The exact value, in the fewest characters that read it back.** What a
/// field shows the moment it takes the keyboard, so a person can read the
/// number the world actually holds and retype it without losing a digit.
///
/// The rounded spelling (`writeNumberText`) is what a field shows at rest — it
/// has to fit a lane of a `vec3` in a 360 px drawer — and rounding is fine to
/// LOOK at and fatal to EDIT: `Transform.position.y = 0.9017979` displayed
/// `0.9018`, and focus seeded the edit buffer from what was displayed, so
/// glancing at the field and clicking away wrote four digits off the value
/// (gate run 2026-09-04).
///
/// Both `{d}` and `{e}` round-trip exactly on this pin; the shorter one wins,
/// with `{d}` breaking the tie because a decimal reads more like a number than
/// a mantissa. `{d}` is the one that can be 40 characters (`3.4028235e38`
/// prints every zero), which is exactly when `{e}` is picked instead.
pub fn writeExactNumberText(buffer: []u8, value: f32) []const u8 {
    var decimal_work: [80]u8 = undefined;
    var scientific_work: [80]u8 = undefined;
    const decimal = std.fmt.bufPrint(&decimal_work, "{d}", .{value}) catch "";
    const scientific = std.fmt.bufPrint(&scientific_work, "{e}", .{value}) catch "";
    const fits_decimal = decimal.len > 0 and decimal.len < number_text_max;
    const fits_scientific = scientific.len > 0 and scientific.len < number_text_max;
    if (fits_decimal and (!fits_scientific or decimal.len <= scientific.len)) return writeFieldText(buffer, decimal);
    if (fits_scientific) return writeFieldText(buffer, scientific);
    // Nothing exact fits (no finite f32 does this): fall back to the rounded
    // spelling rather than render an empty field.
    return writeNumberText(buffer, value);
}

/// **The widest text a number field holding `value` can be asked to show**:
/// the exact spelling (which is what appears the moment the field takes the
/// keyboard) with a leading minus in front of it, so a box sized from this can
/// never clip its own value and never resizes when it is focused or typed into.
///
/// The sign is added even to a value that has one already — the character it
/// costs is a pixel of slack, and a field that grows when a minus is typed is
/// the same defect one step later. A unit, when a descriptor ever carries one,
/// goes on the end here.
///
///   var scratch: [number_text_max + 1]u8 = @splat(0);
///   const widest = widestNumberText(&scratch, 45); // "-45"
pub fn widestNumberText(buffer: []u8, value: f32) []const u8 {
    var exact_work: [number_text_max]u8 = @splat(0);
    const exact = writeExactNumberText(&exact_work, value);
    if (exact.len + 1 > buffer.len) return writeFieldText(buffer, exact);
    buffer[0] = '-';
    @memcpy(buffer[1..][0..exact.len], exact);
    return buffer[0 .. exact.len + 1];
}

/// **The number, spelled to fit `budget` logical pixels of `font`.**
///
/// The same twelve spellings `writeNumberText` chooses from, picked by
/// MEASUREMENT rather than by counting characters: the first one that fits
/// wins, and if none does, the shortest does. A vector lane needs this because
/// a lane's width comes from the ROW and never from its content — it cannot
/// grow to fit its number, so the number is shortened to fit it. The stored
/// value is untouched, and focusing the field still shows every digit
/// (`writeExactNumberText`), which is the same bargain `writeNumberText`
/// already strikes with `number_display_max` — except that this one is a
/// measurement and that one is a constant.
///
/// ⚠ Measures glyphs, so it may only be called INSIDE a frame.
pub fn writeNumberTextFitting(buffer: []u8, value: f32, budget: f32, font: dvui.Font) []const u8 {
    if (!(budget > 0)) return writeNumberText(buffer, value);
    var work: [80]u8 = undefined;
    var tidy_work: [80]u8 = undefined;
    var keep: [number_text_max]u8 = undefined;
    var keep_len: usize = 0;
    var fitted = false;
    inline for (.{ "{d}", "{e}", "{d:.4}", "{d:.3}", "{d:.2}", "{d:.1}", "{d:.0}", "{e:.4}", "{e:.3}", "{e:.2}", "{e:.1}", "{e:.0}" }) |spec| {
        if (!fitted) {
            if (std.fmt.bufPrint(&work, spec, .{value})) |printed| {
                const text = tidyNumber(&tidy_work, printed);
                if (text.len > 0 and text.len <= number_text_max) {
                    const wide = font.textSize(text).w;
                    if (wide <= budget) {
                        @memcpy(keep[0..text.len], text);
                        keep_len = text.len;
                        fitted = true;
                    } else if (keep_len == 0 or text.len < keep_len) {
                        @memcpy(keep[0..text.len], text);
                        keep_len = text.len;
                    }
                }
            } else |_| {}
        }
    }
    if (keep_len == 0) return writeNumberText(buffer, value);
    return writeFieldText(buffer, keep[0..keep_len]);
}

/// The characters a number field shows for `value`. **The one place the
/// inspector turns a number into text**, so a test reads exactly what the
/// field renders — the drawer used to hand the value to `dvui.textEntryNumber`
/// and let it format into a private buffer, and when the pill turned out to be
/// empty on screen (every `.float`/`.int`/`.vec3` field, 2026-09-04) there was
/// nothing in this repo a test could have caught it with.
pub fn writeNumberText(buffer: []u8, value: f32) []const u8 {
    // Formatted in scratch, never in `buffer`: the candidates below overwrite
    // one another, and a shorter print over a longer one leaves the difference
    // behind. `writeFieldText` is what finally lands it. `{d}` on an f32 near
    // the top of the range is 40 characters, so the scratch is not
    // `number_text_max`.
    var work: [80]u8 = undefined;
    var tidy_work: [80]u8 = undefined;
    var keep: [number_text_max]u8 = undefined;
    var keep_len: usize = 0;

    // Twelve spellings of the same number, most informative first: the exact
    // decimal, the exact scientific, then decimals and finally mantissas that
    // give up digits. **The first one that fits the column wins**, and if none
    // does, the shortest does — `{e:.0}` is never more than six characters, so
    // every finite f32 ends up inside `number_display_max`.
    //
    // Why it matters that a long value is SHORTENED at all: a `vec3` gets three
    // of these plus their captions in a 360 px drawer, and dvui does not shrink
    // a horizontal box that overflows — it pushes the last child off the edge.
    // A `Transform.position` of 0.65175986 took the whole Z lane with it (seen
    // live, 2026-09-04). The stored value is untouched either way: a field only
    // writes when someone types in it (`committedNumber`).
    inline for (.{ "{d}", "{e}", "{d:.4}", "{d:.3}", "{d:.2}", "{d:.1}", "{d:.0}", "{e:.4}", "{e:.3}", "{e:.2}", "{e:.1}", "{e:.0}" }) |spec| {
        if (keep_len == 0 or keep_len > number_display_max) {
            if (std.fmt.bufPrint(&work, spec, .{value})) |printed| {
                const text = tidyNumber(&tidy_work, printed);
                if (text.len > 0 and text.len <= number_text_max and (keep_len == 0 or text.len < keep_len)) {
                    @memcpy(keep[0..text.len], text);
                    keep_len = text.len;
                }
            } else |_| {}
        }
    }
    return writeFieldText(buffer, keep[0..keep_len]);
}

/// Trailing zeros off a formatted number's mantissa, written into `out`:
/// `1.5000` → `1.5`, `9.0000e-1` → `9e-1`, `-0.0000` → `-0`, `30` → `30`.
/// Returns `text` unchanged when there is nothing to trim or `out` is too small.
fn tidyNumber(out: []u8, text: []const u8) []const u8 {
    const split = std.mem.indexOfScalar(u8, text, 'e') orelse text.len;
    var mantissa = text[0..split];
    if (std.mem.indexOfScalar(u8, mantissa, '.') == null) return text;
    mantissa = std.mem.trimEnd(u8, std.mem.trimEnd(u8, mantissa, "0"), ".");
    // `0.0000` trims to nothing, and a field must never render blank.
    if (mantissa.len == 0 or std.mem.eql(u8, mantissa, "-")) return text;
    const exponent = text[split..];
    const total = mantissa.len + exponent.len;
    if (total > out.len) return text;
    @memcpy(out[0..mantissa.len], mantissa);
    @memcpy(out[mantissa.len..][0..exponent.len], exponent);
    return out[0..total];
}

/// Put `text` into a field buffer and **zero everything after it**, returning
/// the slice the buffer now holds — i.e. `trimmed(buffer)` and the return value
/// are the same characters, always.
///
/// ⚠ That invariant is the whole point. A field buffer is NUL-terminated, and
/// the drawer hands dvui the WHOLE buffer while a test reads the returned
/// slice; the two disagreed the moment a shorter print landed over the front of
/// a longer one. `Transform.position.y = 0.9017979` rendered `0.9018979` (the
/// rounded `0.9018` over the exact `0.9017979`, leaving `979` behind), and
/// because focus seeds the edit buffer from what the field SHOWS, every
/// focus/blur round trip committed the stale tail back into the scene:
/// 0.9017979 → 0.9018979 → 0.9019979, on disk (gate run, 2026-09-04).
fn writeFieldText(buffer: []u8, text: []const u8) []const u8 {
    if (buffer.len == 0) return "";
    setBuffer(buffer, text);
    return buffer[0..@min(text.len, buffer.len - 1)];
}

/// Longest number a field shows before it is rounded to fit the column.
pub const number_display_max: usize = 8;

/// The same for an integer field — through `writeFieldText`, so an integer
/// field's buffer carries the same "text then zeros" invariant a float's does.
pub fn writeIntText(buffer: []u8, value: i64) []const u8 {
    var work: [number_text_max]u8 = undefined;
    const text = std.fmt.bufPrint(&work, "{d}", .{value}) catch "";
    return writeFieldText(buffer, text);
}

/// **The widest text an integer field holding `value` can be asked to show** —
/// its digits with a minus in front, whether or not it has one. The integer
/// twin of `widestNumberText`, and the same rule: a box is measured from its
/// value, never from a constant.
pub fn widestIntText(buffer: []u8, value: i64) []const u8 {
    var work: [number_text_max]u8 = @splat(0);
    const text = writeIntText(&work, value);
    if (text.len + 1 > buffer.len) return writeFieldText(buffer, text);
    buffer[0] = '-';
    @memcpy(buffer[1..][0..text.len], text);
    return buffer[0 .. text.len + 1];
}

/// What a number field's text means, or null when it is not a number. **Empty
/// is null, never zero**: a field cleared mid-edit must not commit a 0 over
/// the value someone is in the middle of retyping.
pub fn parseNumberText(text: []const u8) ?f32 {
    const body = std.mem.trim(u8, text, " \t\r\n");
    if (body.len == 0) return null;
    const value = std.fmt.parseFloat(f32, body) catch return null;
    if (!std.math.isFinite(value)) return null;
    return value;
}

/// The same for an integer field.
pub fn parseIntText(text: []const u8) ?i64 {
    const body = std.mem.trim(u8, text, " \t\r\n");
    if (body.len == 0) return null;
    return std.fmt.parseInt(i64, body, 10) catch null;
}

/// **What a number field commits**, given the text it holds and the value the
/// world holds: null means "write nothing". The whole rule, pure, so a hundred
/// focus/blur round trips can be run in a test without a window:
///
///  1. The text is still the one `writeNumberText` rendered — nobody typed —
///     so a click into a field and out of it must not write a ROUNDED value
///     back over the exact one it is displaying (`0.9017979` shows as
///     `0.9018`; committing that would lose four digits per glance).
///  2. It does not parse (empty, mid-edit, `banana`, `inf`): write nothing.
///  3. Otherwise clamp to the descriptor's bounds and write, unless the result
///     is what is already stored.
pub fn committedNumber(typed: []const u8, stored: f32, low: ?f32, high: ?f32) ?f32 {
    var shown: [number_text_max]u8 = @splat(0);
    if (std.mem.eql(u8, typed, writeNumberText(&shown, stored))) return null;
    const value = parseNumberText(typed) orelse return null;
    var clamped = value;
    if (low) |bound| clamped = @max(clamped, bound);
    if (high) |bound| clamped = @min(clamped, bound);
    if (clamped == stored) return null;
    return clamped;
}

/// The same rule for an integer field.
pub fn committedInt(typed: []const u8, stored: i64, low: ?i64, high: ?i64) ?i64 {
    const value = parseIntText(typed) orelse return null;
    var clamped = value;
    if (low) |bound| clamped = @max(clamped, bound);
    if (high) |bound| clamped = @min(clamped, bound);
    if (clamped == stored) return null;
    return clamped;
}

/// The characters a number field accepts. Anything else is dropped as it is
/// typed, the way `dvui.textEntryNumber` filtered.
pub const number_filter = "1234567890+-.e";
pub const integer_filter = "1234567890+-";

/// Longest text `countText` writes.
pub const count_text_max: usize = 24;

/// "6 entities" / "1 entity" — how a caption counts what an edit touched.
pub fn countText(buffer: []u8, count: usize) []const u8 {
    return std.fmt.bufPrint(buffer, "{d} entit{s}", .{ count, if (count == 1) "y" else "ies" }) catch "the selection";
}

/// What an edit's caption calls what it acted on: the entity's own name when
/// there is exactly one, and a count otherwise. `buffer` must outlive the
/// slice, and the name is copied into it — the caller is usually about to
/// destroy or rename the entity the name belongs to.
pub fn subjectText(buffer: []u8, name: []const u8, count: usize) []const u8 {
    if (count != 1 or name.len == 0) return countText(buffer, count);
    const length = @min(name.len, buffer.len);
    @memcpy(buffer[0..length], name[0..length]);
    return buffer[0..length];
}
