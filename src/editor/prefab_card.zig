//! **The drawer's prefab card**.
//!
//! An entity that belongs to a prefab instance says so at the top of the
//! drawer: which prefab file, what THIS entity overrides — one row each, with
//! its own Revert — and the two whole-instance verbs, **Apply to prefab** and
//! **Revert instance**. The grid below marks the same overridden fields in the
//! accent colour, so the list and the fields agree at a glance.
//!
//! Everything here is drawing and words: the overrides come from
//! `prefab.describe` (the same answer `get_entity` gives the agent), and the
//! verbs are the `apply_prefab` / `revert_overrides` ops, run by the drawer
//! with one direct edit each.
//!
//! ⚠ **An instance root's placement is not listed.** Where an instance stands
//! (its root's `Transform.position` and `.rotation`) is an override in the
//! file, but it is never applied to the prefab and "Revert instance" keeps it,
//! so offering it as a row would invite the one revert nobody means: snapping
//! the whole instance back to the prefab's origin. `get_entity` still reports
//! it, and `revert_overrides` can still be asked for it by name.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const theme_dvui = @import("theme_dvui.zig");
const prefab = @import("../scene/prefab.zig");

/// The card, for tests and for `zigame ui dump`.
pub const card_tag = "prefab-card";
/// "Apply to prefab".
pub const apply_tag = "prefab.apply";
/// "Revert instance".
pub const revert_all_tag = "prefab.revert-all";
/// The search over the overrides, and its clear button.
pub const search_tag = "prefab.search";
pub const search_clear_tag = "prefab.search.clear";

/// Override rows the card lists before saying "and N more"; the search finds
/// the others.
pub const max_rows: usize = 12;

/// One tag per listed override's Revert button: `prefab.revert.0` … (a dvui
/// tag must be unique in a frame and outlive it, so they are comptime).
pub fn revertTag(index: usize) []const u8 {
    const tags = comptime blk: {
        @setEvalBranchQuota(100_000);
        var list: [max_rows][]const u8 = undefined;
        for (0..max_rows) |row| list[row] = std.fmt.comptimePrint("prefab.revert.{d}", .{row});
        break :blk list;
    };
    return tags[@min(index, max_rows - 1)];
}

/// What was pressed on the card this frame.
pub const Action = union(enum) {
    none,
    /// "Apply to prefab": the whole instance becomes its prefab's content.
    apply,
    /// "Revert instance": the whole instance back to its prefab, keeping
    /// where it stands.
    revert_all,
    /// One listed override's Revert: an index into `Info.marks`.
    revert: usize,
};

/// **Whether `mark` is listed.** Everything an entity overrides, except an
/// instance root's placement (see the file's ⚠).
pub fn listed(mark: prefab.Mark, is_root: bool) bool {
    if (!is_root or mark.kind != .changed) return true;
    if (!std.mem.eql(u8, mark.component, "Transform")) return true;
    return !(std.mem.eql(u8, mark.field, "position") or std.mem.eql(u8, mark.field, "rotation"));
}

/// How many of `info`'s marks the card lists.
pub fn listedCount(info: *const prefab.Info, is_root: bool) usize {
    var count: usize = 0;
    for (info.marks) |mark| {
        if (listed(mark, is_root)) count += 1;
    }
    return count;
}

/// Whether the field `component.field` of this entity is an override the
/// grid marks (the same rule the list follows).
pub fn fieldMarked(info: *const prefab.Info, is_root: bool, component: []const u8, field: []const u8) bool {
    for (info.marks) |mark| {
        if (mark.kind != .changed) continue;
        if (!std.mem.eql(u8, mark.component, component) or !std.mem.eql(u8, mark.field, field)) continue;
        return listed(mark, is_root);
    }
    return false;
}

/// **One override in words**: `MeshRenderer.material`, `Spinner (added)`,
/// `Collider (removed)`, `Name`.
pub fn markText(buffer: []u8, mark: prefab.Mark) []const u8 {
    return switch (mark.kind) {
        .changed => std.fmt.bufPrint(buffer, "{s}.{s}", .{ mark.component, mark.field }) catch mark.component,
        .added => std.fmt.bufPrint(buffer, "{s} (added)", .{mark.component}) catch mark.component,
        .removed => std.fmt.bufPrint(buffer, "{s} (removed)", .{mark.component}) catch mark.component,
        .renamed => "Name",
    };
}

/// The card's second line: how much this entity differs.
pub fn summaryText(buffer: []u8, count: usize) []const u8 {
    if (count == 0) return "Matches the prefab";
    if (count == 1) return "1 override";
    return std.fmt.bufPrint(buffer, "{d} overrides", .{count}) catch "Overrides";
}

/// What drawing the card produced: what was pressed, and where the card is
/// (the drawer's panel measures its cards).
pub const Drawn = struct {
    action: Action,
    rect: dvui.Rect.Physical,
};

/// **Draw the card** for `info` (the drawer's primary entity) and answer what
/// was pressed. `playing` disables Apply: a prefab is written from the scene,
/// not from a moment of play (the op refuses it too). `search` is over the
/// overrides, once there are many.
pub fn draw(info: *const prefab.Info, is_root: bool, playing: bool, search: *search_field.Search) Drawn {
    const theme = ds.tokens.current;
    var action: Action = .none;
    var card = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.surface_2 },
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.paddingXY(theme.space_sm, theme.space_sm),
        .tag = card_tag,
    });
    defer card.deinit();
    const rect = card.data().rectScale().r;

    {
        var head = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
        });
        defer head.deinit();
        glyph();
        dvui.labelNoFmt(@src(), "Prefab", .{}, .{
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.primary) },
            .gravity_y = 0.5,
        });
        ds.spacer(@src());
        // The FILE: what Apply writes, and what every other instance reads.
        dvui.labelNoFmt(@src(), info.source, .{ .ellipsize = true }, .{
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme_dvui.onGlass(.muted) },
            .gravity_y = 0.5,
        });
    }

    const count = listedCount(info, is_root);
    {
        var line = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
        });
        defer line.deinit();
        var summary_buffer: [32]u8 = undefined;
        const summary = if (info.problem.len > 0) info.problem else summaryText(&summary_buffer, count);
        dvui.labelNoFmt(@src(), summary, .{ .ellipsize = true }, .{
            .expand = .horizontal,
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = if (info.problem.len > 0) theme.destructive else theme_dvui.onGlass(.muted) },
            .gravity_y = 0.5,
        });
    }

    // ⚠ **The override rows, and the buttons, each in a box of their own.**
    // Rows stacked directly in one container are one grid to the layout lint
    // (`ui_lint.column`): the header's title, a row's Revert and the second
    // button would each be asked to share a left edge. The override rows ARE
    // a grid (their Reverts line up) and are measured as one; the header and
    // the buttons are not, and are not.
    search.draw(@src(), count, .{ .tag = search_tag, .clear_tag = search_clear_tag, .placeholder = "Search overrides" });
    if (count > 0) {
        var rows = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer rows.deinit();
        const query = search.text();
        var left: usize = 0;
        for (info.marks) |mark| left += @intFromBool(listed(mark, is_root) and isFound(query, mark));
        // Enter reverts nothing: it is not the key for an edit nobody asked for.
        _ = search.settle(@min(left, max_rows));
        var shown: usize = 0;
        for (info.marks, 0..) |mark, index| {
            if (!listed(mark, is_root) or !isFound(query, mark)) continue;
            if (shown == max_rows) break;
            if (overrideRow(mark, shown, search)) action = .{ .revert = index };
            shown += 1;
        }
        if (left == 0) search_field.nothing(@src(), "override", query);
        if (left > shown) {
            var more_buffer: [80]u8 = undefined;
            theme_dvui.words(@src(), std.fmt.bufPrint(&more_buffer, "and {d} more: type a name above to find one", .{left - shown}) catch "and more", .{
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.muted) },
            });
        }
    }

    {
        var footer = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer footer.deinit();
        var buttons = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
        });
        defer buttons.deinit();
        if (ds.button(@src(), "Apply to prefab")
            .tag(apply_tag)
            .variant(.outlined)
            .size(.sm)
            .disabled(playing or info.problem.len > 0)
            .icon("prefab_apply", ds.icons.arrow_up_to_line)
            .iconFirst()
            .draw()) action = .apply;
        if (ds.button(@src(), "Revert instance")
            .tag(revert_all_tag)
            .variant(.ghost)
            .size(.sm)
            .disabled(info.problem.len > 0)
            .icon("prefab_revert_all", ds.icons.undo_2)
            .iconFirst()
            .draw()) action = .revert_all;
    }
    return .{ .action = action, .rect = rect };
}

/// Whether the search leaves an override: by the words its row says.
fn isFound(query: []const u8, mark: prefab.Mark) bool {
    var buffer: [96]u8 = undefined;
    return list_find.matches(query, .{ .name = markText(&buffer, mark) });
}

/// One listed override: its words and its own Revert. True when pressed.
fn overrideRow(mark: prefab.Mark, index: usize, search: *const search_field.Search) bool {
    const theme = ds.tokens.current;
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
        .id_extra = index,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = layout.control_height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
    });
    defer row.deinit();
    search.mark(index, row.data());
    var text_buffer: [96]u8 = undefined;
    dvui.labelNoFmt(@src(), markText(&text_buffer, mark), .{ .ellipsize = true }, .{
        .id_extra = index,
        .expand = .horizontal,
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme.accent },
        .gravity_y = 0.5,
    });
    return ds.iconButton(@src(), "prefab_revert", ds.icons.undo_2)
        .idExtra(index)
        .tag(revertTag(index))
        .variant(.ghost)
        .size(.sm)
        .gravityY(0.5)
        .draw();
}

/// The card's glyph: the same one the tree gives an instance root.
fn glyph() void {
    const source = ds.Source.namedIcon("prefab_card_glyph", ds.icons.component);
    const resolved = source.resolveToTvg() orelse return;
    const size = layout.snap(ds.tokens.current.icon_sm);
    dvui.icon(@src(), resolved.name, resolved.bytes, .{
        .fill_color = .{ .color = ds.tokens.current.accent },
        .stroke_color = .{ .color = ds.tokens.current.accent },
    }, .{
        .min_size_content = .{ .w = size, .h = size },
        .gravity_y = 0.5,
    });
}

test {
    _ = @import("prefab_card_tests.zig");
}
