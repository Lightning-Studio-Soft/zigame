//! **The debug-draw menu**:
//! the tool bar's bug chip opens it, hung from the chip like the `⋯` menu, and
//! each row is one layer's checkbox — colliders, triggers, character probes,
//! the camera frustum, light and audio ranges, waypoints, contact points.
//!
//! The layers are searched by typing, by name and by what each one draws; Enter
//! switches the one the keys are on. In a low window the rows scroll.
//!
//! It draws and answers; it changes nothing itself. A ticked box comes back as
//! the new set, and the pane hands that to `ops.setDebugDraw` — the same op
//! the agent's `set_debug_draw` calls — so the preview, a screenshot and the
//! agent's `get_debug_draw` can never disagree about what is on.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const toggles_mod = @import("../debug_draw/toggles.zig");

const Toggles = toggles_mod.Toggles;
const Layer = toggles_mod.Layer;

/// The menu's width in logical pixels.
pub const width: f32 = 244;
/// The glass panel's tag, and each row's (`debug-draw-colliders`, …), so a
/// test finds a row by name rather than by a coordinate.
pub const menu_tag = "preview-debug-menu";
/// The search over the rows, and its clear button.
pub const search_tag = "preview-debug-search";
pub const search_clear_tag = "preview-debug-search-clear";

/// The tag of one layer's row: `debug-draw-<layer>`.
pub fn rowTag(layer: Layer) []const u8 {
    return switch (layer) {
        inline else => |tag| "debug-draw-" ++ @tagName(tag),
    };
}

/// Rows the menu holds: one per layer.
pub const rows: usize = toggles_mod.layer_count;

/// dvui's `LabelWidget` pads its text by this much on every side.
const label_padding: f32 = 6;
/// `ds.checkbox`'s `sm` box, and the padding round the box and its label.
const checkbox_box: f32 = 16;

/// **One row's height, as `ds.checkbox` lays it out**: its label's line plus
/// dvui's label padding, inside the checkbox's own padding — taller than a
/// control height, which is what the first version of this menu assumed, and
/// the eighth row was cut off (the fixture showed it). Rounded UP to a whole
/// physical pixel at `scale`: dvui lays every row out on the pixel grid, so
/// eight rows of 30.3 logical pixels at 175 % are eight rows of 53 physical,
/// and a panel sized in unrounded logical pixels came out four short.
pub fn rowHeight(scale: f32) f32 {
    const theme = ds.tokens.current;
    const label = ds.font(theme.font_size_md).textSize("Ag").h + 2 * label_padding;
    const logical = @max(layout.control_height, @max(checkbox_box, label) + 2 * theme.space_3xs);
    if (!(scale > 0)) return @ceil(logical);
    return @ceil(logical * scale) / scale;
}

/// The rows' column as this frame will lay it out: `measured` — the column's
/// own min size from the LAST frame (`dvui.minSizeGet`), which is the truth —
/// or, on the first frame, the estimate from `rowHeight`. The estimate alone
/// is not enough: a label's line box is rasterised per scale, and at 175 % a
/// row came out a pixel or two taller than any model of it, so the panel was
/// short and dvui squeezed the last row (the fixture and the row check caught
/// it). Measuring is how dvui itself sizes a box: one frame behind.
pub fn columnHeight(scale: f32, measured: ?f32) f32 {
    if (measured) |value| {
        if (std.math.isFinite(value) and value > 0) return value;
    }
    const count: f32 = @floatFromInt(rows);
    return count * rowHeight(scale) + (count - 1) * rowGap(scale);
}

/// The panel's height: the search, the rows' column, the padding and the glass
/// edges.
pub fn height(scale: f32, glass_edges: f32, measured: ?f32) f32 {
    const padding = layout.snapAt(ds.tokens.current.space_2xs, scale);
    return search_field.height() + rowGap(scale) + columnHeight(scale, measured) + 2 * padding + glass_edges;
}

/// The gap between two rows: on the 4 px grid (`ui_lint` → grid), which the
/// 2 px the `⋯` menu's buttons use is not once the rows are checkboxes.
pub fn rowGap(scale: f32) f32 {
    return layout.snapAt(ds.tokens.current.space_2xs, scale);
}

/// What a frame of the menu answered: the new set when a box was ticked or
/// cleared (null otherwise), and the rows' column, whose min size sizes the
/// next frame's panel (`columnHeight`).
pub const Drawn = struct {
    changed: ?Toggles,
    column: dvui.Id,
};

/// What the search reads of a layer: "collision" finds the colliders by what
/// they are described as.
fn entryOf(layer: *const Layer) list_find.Entry {
    return .{ .name = layer.label(), .about = layer.description(), .place = @tagName(layer.*) };
}

/// Draw the search and the rows inside an already-open panel.
pub fn drawRows(current: Toggles, search: *search_field.Search) Drawn {
    var result: ?Toggles = null;
    const scale = dvui.windowNaturalScale();
    const row_height = rowHeight(scale);
    search.draw(@src(), rows, .{ .tag = search_tag, .clear_tag = search_clear_tag, .placeholder = "Search layers" });
    var scroll = ds.scrollArea(@src()).expand(.both).draw();
    defer scroll.deinit();
    var column = dvui.box(@src(), .{ .dir = .vertical, .gap = rowGap(scale) }, .{ .expand = .horizontal });
    defer column.deinit();
    const layers = std.meta.tags(Layer);
    var left = list_find.order(search.text(), Layer, layers, entryOf);
    const taken = search.settle(left.count());
    var position: usize = 0;
    while (left.next()) |index| : (position += 1) {
        const layer = layers[index];
        // The keys' row, as wide as the menu: the cell in it is not.
        const strip = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = index, .expand = .horizontal });
        defer strip.deinit();
        search.mark(position, strip.data());
        var on = current.get(layer);
        // `ds.checkbox` has no tag door: the tag goes on a cell exactly one
        // control high (the pattern `settings_sheet.zig` uses), which is where
        // a person clicks anyway.
        // Not expanded: the cell is the box and its label, so its middle — where
        // a test aims — is on the control.
        var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = index,
            .min_size_content = .{ .w = 0, .h = row_height },
            .tag = rowTag(layer),
        });
        var toggled = ds.checkbox(@src(), &on)
            .size(.sm)
            .idExtra(index)
            .label(layer.label())
            .draw();
        cell.deinit();
        if (taken == position) {
            on = !on;
            toggled = true;
        }
        if (toggled) {
            var changed = result orelse current;
            changed.set(layer, on);
            result = changed;
        }
    }
    if (position == 0) search_field.nothing(@src(), "layer", search.text());
    return .{ .changed = result, .column = column.data().id };
}

/// The chip's tooltip: what is on, in words, or how to turn something on.
pub fn tooltip(buffer: []u8, current: Toggles) []const u8 {
    if (!current.any()) return "Debug draw: colliders, triggers, probes, ranges, contacts";
    var list: [toggles_mod.max_list_len]u8 = undefined;
    return std.fmt.bufPrint(buffer, "Debug draw: {s}", .{current.format(&list)}) catch "Debug draw";
}

test "every layer has a row tag of its own" {
    var seen: [rows][]const u8 = undefined;
    for (std.meta.tags(Layer), 0..) |layer, index| {
        seen[index] = rowTag(layer);
        try std.testing.expect(std.mem.startsWith(u8, seen[index], "debug-draw-"));
        for (seen[0..index]) |earlier| try std.testing.expect(!std.mem.eql(u8, earlier, seen[index]));
    }
}

test "the tooltip says what is on" {
    var buffer: [96]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, tooltip(&buffer, .{}), "colliders") != null);
    try std.testing.expectEqualStrings("Debug draw: colliders,contacts", tooltip(&buffer, .{ .colliders = true, .contacts = true }));
}
