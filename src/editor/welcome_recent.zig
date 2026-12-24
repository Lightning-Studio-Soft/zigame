//! **The Recent projects page** of the welcome sheet (`welcome.zig`): the
//! projects this person opened, newest first, one line each — name, short
//! path, when — in a box of their own that takes the height the window has
//! left and scrolls inside it, so the actions above never scroll away.
//!
//! The ones whose folder is gone, or no longer a project, are not listed with
//! them: they fold into ONE line under the list ("20 recent projects can't be
//! found", Show / Remove all). Show eases a small box open under that line
//! with each of them, its reason, **Locate…** (pick the folder it moved to)
//! and its remove button. Once the list is long a search field filters it, by
//! every word, in the name or the path.
//!
//! A row that goes — removed, filtered, folded — eases out of its own height
//! and fades, and one that comes back eases in (`Welcome.ease`); a row's hover
//! and press ease their fill. Removing a row forgets it: the folder is never
//! touched.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const recent = @import("recent.zig");
const welcome = @import("welcome.zig");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const search_field = @import("search_field.zig");

const Welcome = welcome.Welcome;

/// From this many projects that can be found, the page offers a search.
pub const search_threshold: usize = 8;
/// Rows the list keeps on screen however short the window: below this the
/// whole sheet scrolls instead.
const min_visible_rows: f32 = 2.5;
/// Rows the opened "can't be found" box shows before it scrolls inside.
const max_gone_rows: f32 = 3;
/// Widest the search field gets.
const search_width: f32 = 240;

/// **One row's height**: an `sm` control (the remove button) and a hair of
/// padding above and below, so two hovered rows don't touch.
pub fn rowHeight() f32 {
    return layout.control_height + 2 * ds.tokens.current.space_3xs;
}

/// Each row, by its index in `Welcome.rows` (a test clicks them).
pub const row_tags = tagList("welcome-recent-");
/// Each row's remove button.
pub const remove_tags = tagList("welcome-remove-");
/// Each gone row's **Locate…** button.
pub const locate_tags = tagList("welcome-locate-");

fn tagList(comptime prefix: []const u8) [recent.max_entries][]const u8 {
    const list = comptime blk: {
        @setEvalBranchQuota(100_000);
        var made: [recent.max_entries][]const u8 = undefined;
        for (&made, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("{s}{d}", .{ prefix, index });
        break :blk made;
    };
    return list;
}

/// The page: a card filling what the sheet left for it.
pub fn drawRecentCard(sheet: *Welcome) void {
    const theme = ds.tokens.current;
    var card = ds.card(@src()).variant(.filled).gap(theme.space_sm).padding(theme.space_md).expand(.both).draw();
    defer card.deinit();

    const listed = sheet.listedCount();
    const gone = sheet.goneCount();
    const found = listed - gone;
    const searching = found >= search_threshold or sheet.searchText().len > 0;

    // Every row's two presences are eased every frame, drawn or not, so a row
    // that comes back starts from where it went (`Welcome.ease` keeps them).
    var in_list: [recent.max_entries]f32 = @splat(0);
    var in_gone: [recent.max_entries]f32 = @splat(0);
    var list_height: f32 = 0;
    var gone_rows: f32 = 0;
    for (sheet.rows, 0..) |row, index| {
        if (index >= recent.max_entries) break;
        const shown = sheet.rowShown(index);
        const id = welcome.rowId(row.key);
        in_list[index] = sheet.ease(id, "list", if (shown and row.found == .present) 1 else 0, ds.motion.normal);
        in_gone[index] = sheet.ease(id, "gone", if (shown and row.found != .present) 1 else 0, ds.motion.normal);
        list_height += presenceHeight(in_list[index]);
        if (shown and row.found != .present) gone_rows += 1;
    }

    // **The list and the opened group share the height the rest of the page
    // leaves** (`roomFor`, last frame's measures, with the group as it was
    // drawn then). The group takes up to `max_gone_rows` rows of it but leaves
    // the list its least; the list takes what the group leaves. Both ease.
    const holder_src = @src();
    const holder_id = dvui.parentGet().extendId(holder_src, 0);
    const gone_key = dvui.parentGet().extendId(@src(), 0);
    const gone_before = dvui.dataGet(null, gone_key, "_zg_drawn", f32) orelse 0;
    const shared = sheet.roomFor(holder_id) + gone_before;
    const least = @min(list_height, min_visible_rows * rowHeight());
    const gone_wanted = if (sheet.show_gone and gone > 0) @min(gone_rows, max_gone_rows) * rowHeight() else 0;
    const gone_target = layout.snapDown(@max(@min(gone_wanted, rowHeight()), @min(gone_wanted, shared - least)));
    const gone_box = layout.snap(sheet.ease(gone_key, "gone-box", gone_target, ds.motion.normal));
    // The folded line eases out too when the last of its rows goes, still
    // saying how many there were.
    const gone_line = sheet.ease(gone_key, "gone-line", if (gone > 0) 1 else 0, ds.motion.normal);
    if (gone > 0) dvui.dataSet(null, gone_key, "_zg_count", gone);
    const gone_said = if (gone > 0) gone else dvui.dataGet(null, gone_key, "_zg_count", usize) orelse 0;
    const group_drawn = gone_line >= 0.001 or gone_box >= 0.5;
    dvui.dataSet(null, gone_key, "_zg_drawn", if (group_drawn and gone_box >= 0.5) gone_box else 0);

    drawTitle(sheet, searching);
    sheet.drawStatusAt(.recent);

    if (list_height >= 0.5) {
        // The list takes the height the rest of the page leaves, at least two
        // and a half rows (fewer only when there are fewer), and scrolls
        // inside it: a wheel over it never moves the actions.
        const height = layout.snapDown(@max(least, @min(list_height, shared - gone_box)));
        var holder = dvui.box(holder_src, .{ .dir = .vertical }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
            .tag = welcome.tags.recent_list,
        });
        defer holder.deinit();
        var scroll = ds.scrollArea(@src()).expand(.both).draw();
        defer scroll.deinit();
        var list = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer list.deinit();
        for (sheet.rows, 0..) |row, index| {
            if (index >= recent.max_entries) break;
            drawPresence(sheet, index, in_list[index], row.found == .present and sheet.rowShown(index));
        }
    } else if (listed == 0) {
        welcome.wrapped(@src(), 0, "Nothing here yet. The games you create or open are listed here.", ds.font(theme.font_size_md), theme.text_muted);
    } else if (found == 0) {
        welcome.wrapped(@src(), 2, "None of the projects opened here before is where it was.", ds.font(theme.font_size_md), theme.text_muted);
    } else {
        var quoted: [welcome.search_capacity + 48]u8 = undefined;
        const text = std.fmt.bufPrint(&quoted, "No recent project matches \u{201c}{s}\u{201d}. Press Esc to see them all.", .{sheet.searchText()}) catch "No recent project matches. Press Esc to see them all.";
        welcome.wrapped(@src(), 1, text, ds.font(theme.font_size_md), theme.text_muted);
    }

    if (group_drawn) drawGoneGroup(sheet, gone_said, gone > 0, gone_line, gone_box, &in_gone);
}

/// "Recent projects", and the search once the list is long.
fn drawTitle(sheet: *Welcome, searching: bool) void {
    const theme = ds.tokens.current;
    const font = ds.fontSemibold(theme.font_size_lg);
    const height = if (searching) search_field.height() else layout.snapUp(font.textHeight());
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_md }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = height },
    });
    defer row.deinit();
    dvui.labelNoFmt(@src(), "Recent projects", .{}, .{
        .font = font,
        .color_text = .{ .color = theme.text_primary },
        .padding = dvui.Rect.all(0),
        .margin = .{ .y = layout.snapDown(@max(0, (height - font.textHeight()) / 2)) },
    });
    if (!searching) return;
    ds.spacer(@src());
    const width = layout.snapDown(@min(search_width, row.data().contentRect().w / 2));
    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .min_size_content = .{ .w = width, .h = 0 },
        .max_size_content = .{ .w = width, .h = dvui.max_float_safe },
    });
    defer cell.deinit();
    const answer = search_field.draw(@src(), &sheet.search_buffer, .{
        .tag = welcome.tags.search,
        .clear_tag = welcome.tags.search_clear,
        .walks = true,
    });
    // The keys are on a row while there are words, and once an arrow is pressed.
    if (answer.changed) sheet.search_at = if (sheet.searchText().len > 0) 0 else null;
    sheet.search_at = search_field.step(sheet.search_at, answer.steps, sheet.foundCount());
    sheet.search_follow = answer.changed or answer.steps != 0;
    if (answer.entered) sheet.openFound(sheet.search_at orelse 0);
}

/// The one line the rows that can't be found fold into, and the box under it
/// that Show eases open to `height` (eased by the caller), scrolling inside
/// past it. One section, so the line is not read as a row of a form with the
/// title above it. The line itself is drawn at `line` of its height: it eases
/// out when the last of the `gone` rows goes, and takes no clicks then
/// (`live` false).
fn drawGoneGroup(sheet: *Welcome, gone: usize, live: bool, line: f32, height: f32, in_gone: *const [recent.max_entries]f32) void {
    const theme = ds.tokens.current;
    var section = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
    defer section.deinit();
    if (line >= 0.001) {
        const line_height = if (line >= 0.999) layout.control_height else layout.snapDown(layout.control_height * line);
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = line_height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = line_height },
        });
        defer row.deinit();
        const clip_before = dvui.clip(row.data().contentRectScale().r);
        defer dvui.clipSet(clip_before);
        const alpha_before = dvui.alpha(line);
        defer dvui.alphaSet(alpha_before);
        var count_buffer: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&count_buffer, "{d} recent project{s} can't be found", .{ gone, if (gone == 1) "" else "s" }) catch "Some recent projects can't be found";
        const font = ds.font(theme.font_size_md);
        dvui.labelNoFmt(@src(), text, .{}, .{
            .font = font,
            .color_text = .{ .color = theme.text_muted },
            .padding = dvui.Rect.all(0),
            .margin = .{ .y = layout.snapDown(@max(0, (layout.control_height - font.textHeight()) / 2)) },
        });
        if (ds.button(@src(), if (sheet.show_gone) "Hide" else "Show").variant(.ghost).size(.sm).disabled(!live).tag(welcome.tags.gone_toggle).draw()) {
            sheet.toggleGone();
        }
        if (ds.button(@src(), "Remove all").variant(.ghost).size(.sm).icon("trash", ds.icons.trash_2).iconFirst().disabled(!live).tag(welcome.tags.gone_remove_all).draw()) {
            sheet.removeGone();
        }
    }
    if (height < 0.5) return;
    var holder = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
        .tag = welcome.tags.gone_list,
    });
    defer holder.deinit();
    var scroll = ds.scrollArea(@src()).expand(.both).draw();
    defer scroll.deinit();
    var list = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
    defer list.deinit();
    for (sheet.rows, 0..) |row, index| {
        if (index >= recent.max_entries) break;
        drawPresence(sheet, index, in_gone[index], row.found != .present and sheet.rowShown(index));
    }
}

/// A row's height at `presence` of it, as `drawPresence` draws it.
fn presenceHeight(presence: f32) f32 {
    if (presence < 0.001) return 0;
    return if (presence >= 0.999) rowHeight() else layout.snapDown(rowHeight() * presence);
}

/// Row `index` at `presence` of its height (0 draws nothing), clipped and
/// faded to it. `live` is false while it eases out: it takes no clicks.
fn drawPresence(sheet: *Welcome, index: usize, presence: f32, live: bool) void {
    if (presence < 0.001) return;
    const height = presenceHeight(presence);
    var holder = dvui.box(@src(), .{ .dir = .vertical }, .{
        .id_extra = index,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
    });
    defer holder.deinit();
    const clip_before = dvui.clip(holder.data().contentRectScale().r);
    defer dvui.clipSet(clip_before);
    const alpha_before = dvui.alpha(presence);
    defer dvui.alphaSet(alpha_before);
    drawRow(sheet, index, live);
}

/// One row: name, short path, then when it was opened (or why it can't be
/// found, and **Locate…**), and the remove button.
fn drawRow(sheet: *Welcome, index: usize, live: bool) void {
    const theme = ds.tokens.current;
    const row = sheet.rows[index];
    const gone = row.found != .present;
    const id = welcome.rowId(row.key);
    const hovered_before = live and welcome.hoveredLast(id);
    const pressed_before = live and dvui.dataGetPtrDefault(null, id, "_zg_press", bool, false).*;
    const rest = theme.surface_3.opacity(0);
    const fill = if (pressed_before) theme.accentSoft() else if (hovered_before) theme.surface_3 else rest;
    var box = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
        .id_extra = index,
        .expand = .horizontal,
        .tag = row_tags[index],
        .min_size_content = .{ .w = 0, .h = layout.control_height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
        .padding = .{ .x = theme.space_sm, .w = theme.space_3xs, .y = theme.space_3xs, .h = theme.space_3xs },
        .background = true,
        .color_fill = .{ .color = sheet.easeColor(id, "fill", fill) },
        .corners = dvui.CornerRect.round(theme.radius_md),
    });
    if (live and !gone and sheet.search_at != null and sheet.search_at == sheet.foundPlace(index)) search_field.pointAt(box.data(), sheet.search_follow);
    if (live) dvui.tabIndexSet(box.data().id, null, box.data().borderRectScale().r);

    const name = if (row.entry.name.len > 0) row.entry.name else std.fs.path.basename(row.entry.path);
    var short_buffer: [welcome.path_capacity]u8 = undefined;
    const short = recent.shortPath(&short_buffer, row.entry.path, sheet.home_dir);
    var age_buffer: [48]u8 = undefined;
    const caption: []const u8 = switch (row.found) {
        .present => recent.describeAge(&age_buffer, row.entry.opened_at, sheet.now),
        .missing => "not found",
        .not_project => "not a project",
    };

    // The words share what the buttons at the end leave: the name up to half
    // (more when the path is short), the path the rest. Both are words that
    // may be cut with "…" at the end of a narrow row (a name, a path).
    const name_font = ds.fontMedium(theme.font_size_md);
    const small_font = ds.font(theme.font_size_sm);
    const tail_src = @src();
    const tail_id = dvui.parentGet().extendId(tail_src, index);
    const tail_width = if (dvui.minSizeGet(tail_id)) |size| size.w else 0;
    const available = @max(0, box.data().contentRect().w - tail_width - 2 * theme.space_sm);
    const name_natural = name_font.textSize(name).w;
    const path_natural = small_font.textSize(short).w;
    // A name that fits is given its width rounded UP to the pixel grid: rounded
    // down, dvui cuts it by the fraction (a 1.75 scale cut "Sky Climb 1" to
    // "Sky Clim…" in a row with room to spare).
    const name_cap = @max(available / 2, available - path_natural - theme.space_sm);
    const name_width = if (name_natural <= name_cap) layout.snapUp(name_natural) else layout.snapDown(name_cap);
    const path_width = layout.snapDown(@max(0, available - name_width - theme.space_sm));
    const name_color = sheet.easeColor(id, "name", if (gone) theme.text_secondary else if (hovered_before) theme.accent else theme.text_primary);
    theme_dvui.oneLine(@src(), name, .{}, .{
        .id_extra = index,
        .font = name_font,
        .color_text = .{ .color = name_color },
        .padding = dvui.Rect.all(0),
        .min_size_content = .{ .w = name_width, .h = 0 },
        .max_size_content = .{ .w = name_width, .h = dvui.max_float_safe },
        .margin = .{ .y = centred(name_font) },
    });
    theme_dvui.oneLine(@src(), short, .{}, .{
        .id_extra = index,
        .font = small_font,
        .color_text = .{ .color = if (gone) theme.text_ghost else theme.text_muted },
        .padding = dvui.Rect.all(0),
        .min_size_content = .{ .w = path_width, .h = 0 },
        .max_size_content = .{ .w = path_width, .h = dvui.max_float_safe },
        .margin = .{ .y = centred(small_font) },
    });

    var located = false;
    var removed = false;
    {
        var tail = dvui.box(tail_src, .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .id_extra = index });
        defer tail.deinit();
        // The quieter red is a TOKEN, not the loud one at an alpha: a colour
        // at 0.8 over a near-black surface is a different hue, not the same
        // colour turned down (dvui-ds `d800c43`).
        dvui.labelNoFmt(@src(), caption, .{}, .{
            .id_extra = index,
            .font = small_font,
            .color_text = .{ .color = if (gone) theme.destructive_muted else theme.text_muted },
            .padding = dvui.Rect.all(0),
            .margin = .{ .y = centred(small_font) },
        });
        if (gone) {
            located = ds.button(@src(), "Locate…").variant(.ghost).size(.sm).disabled(!live or sheet.asking != null).idExtra(index).tag(locate_tags[index]).draw();
        }
        var wrap = dvui.box(@src(), .{}, .{ .id_extra = index });
        const wrap_rect = wrap.data().rectScale().r;
        removed = ds.iconButton(@src(), "x", ds.icons.x).variant(.ghost).size(.sm).disabled(!live).idExtra(index).tag(remove_tags[index]).draw();
        wrap.deinit();
        if (live) ds.tooltip(@src(), wrap_rect).text("Remove from this list (the folder stays where it is)").draw();
    }

    // After the buttons, so a click on one is theirs and not the row's.
    var hovered = false;
    const clicked = live and dvui.clicked(box.data(), .{ .hovered = &hovered });
    if (live) {
        welcome.setHovered(id, hovered);
        dvui.dataGetPtrDefault(null, id, "_zg_press", bool, false).* = dvui.captured(box.data().id);
    }
    box.deinit();

    if (!live) return;
    if (removed) {
        sheet.removeRecent(index);
    } else if (located) {
        sheet.pick(.{ .locate = index });
    } else if (clicked) {
        sheet.openRecent(index);
    }
}

/// The top margin that centres a line of `font` in a control's height.
fn centred(font: dvui.Font) f32 {
    return layout.snapDown(@max(0, (layout.control_height - font.textHeight()) / 2));
}
