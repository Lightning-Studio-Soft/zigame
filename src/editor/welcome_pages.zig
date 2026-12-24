//! **The New project and Examples pages** of the welcome sheet (`welcome.zig`).
//!
//! Each is a card that takes the height the sheet leaves under its actions.
//! With nothing opened yet the first page holds one button instead of an empty list
//! (`drawFirst`): it makes a game, with no form before it.
//! New project: Create on the page's heading, so it is on screen at every
//! window size; Name and Location side by side when there is room, with where
//! Create will put the project under them; then the template gallery in a box
//! of its own that scrolls inside the height that is left. Examples: the finished
//! example games, each with **Open a copy** (`Welcome.openExample`).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const templates = @import("../project/templates.zig");
const recent = @import("recent.zig");
const welcome = @import("welcome.zig");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");

const Welcome = welcome.Welcome;
const FieldResult = welcome.FieldResult;
const wrapped = welcome.wrapped;
const textField = welcome.textField;
const fieldLabel = welcome.fieldLabel;
const prettyTemplateName = welcome.prettyTemplateName;
const template_tags = welcome.template_tags;
const example_tags = welcome.example_tags;
const tags = welcome.tags;
const path_capacity = welcome.path_capacity;

/// Below this column width the Name and Location fields stack.
const side_by_side_fields_width: f32 = 520;
/// A `md` design-system button's height (`button.targetHeight(.md)`, which the
/// design system does not export).
const action_height: f32 = 32;

/// The least a gallery keeps however short the window: about one row of
/// cards. Below it the whole sheet scrolls instead.
const gallery_least_height: f32 = 4 * 28;

/// A gallery's height: what the rest of the page leaves (`Welcome.roomFor`),
/// never under `gallery_least_height`.
fn galleryHeight(sheet: *const Welcome, holder_id: dvui.Id) f32 {
    return layout.snapDown(@max(gallery_least_height, sheet.roomFor(holder_id)));
}

/// A page's heading with **Back** before it (Esc does the same).
/// The row is `row_height` tall and the caller closes it: the page's own
/// action, if it has one, goes at its end, where it stays on screen however
/// short the window.
fn pageTitle(sheet: *Welcome, key: usize, text: []const u8, row_height: f32) *dvui.BoxWidget {
    const theme = ds.tokens.current;
    const row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
        .expand = .horizontal,
        .id_extra = key,
        .min_size_content = .{ .w = 0, .h = row_height },
    });
    if (ds.button(@src(), "Back").variant(.ghost).size(.sm).icon("arrow-left", ds.icons.arrow_left).iconFirst().gravityY(0.5).tag(tags.back).draw()) {
        sheet.goTo(.home);
    }
    const font = ds.fontSemibold(theme.font_size_lg);
    dvui.labelNoFmt(@src(), text, .{}, .{
        .font = font,
        .color_text = .{ .color = theme.text_primary },
        .padding = dvui.Rect.all(0),
        .margin = .{ .y = layout.snapDown(@max(0, (row_height - font.textHeight()) / 2)) },
    });
    return row;
}

/// **The first page of somebody who has opened nothing yet**: one button that makes a
/// game and opens it, with where it goes said before the press.
pub fn drawFirst(sheet: *Welcome) void {
    const theme = ds.tokens.current;
    var card = ds.card(@src()).variant(.filled).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
    defer card.deinit();
    dvui.labelNoFmt(@src(), "Make your first game", .{}, .{
        .font = ds.fontSemibold(theme.font_size_lg),
        .color_text = .{ .color = theme.text_primary },
        .padding = dvui.Rect.all(0),
    });
    wrapped(@src(), 0, "It opens an empty world, and you say what goes in it. Pick a name later.", ds.font(theme.font_size_md), theme.text_secondary);
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer row.deinit();
        if (ds.button(@src(), "Make my first game").variant(.filled).size(.md).tag(tags.first_game).draw()) sheet.makeFirstGame();
    }
    if (sheet.focus_first) if (dvui.tagGet(tags.first_game)) |button| {
        sheet.focus_first = false;
        dvui.focusWidget(button.id, null, null);
    };
    sheet.drawStatusAt(.create);
    if (sheet.firstGame()) |place| {
        var short_buffer: [path_capacity]u8 = undefined;
        var line_buffer: [path_capacity + 64]u8 = undefined;
        const short = recent.shortPath(&short_buffer, place.path, sheet.home_dir);
        const line = std.fmt.bufPrint(&line_buffer, "It is saved in {s}.", .{short}) catch short;
        wrapped(@src(), 1, line, ds.font(theme.font_size_md), theme.text_muted);
    }
    wrapped(@src(), 2, "Or look around first: Examples has finished games to play and take apart.", ds.font(theme.font_size_md), theme.text_muted);
}

pub fn drawNewProject(sheet: *Welcome, column_width: f32) void {
    const theme = ds.tokens.current;
    var card = ds.card(@src()).variant(.filled).gap(theme.space_sm).padding(theme.space_md).expand(.both).draw();
    defer card.deinit();
    {
        // **Create sits on the page's heading**, so it is on screen at every
        // window size, with the gallery scrolling under it.
        const title = pageTitle(sheet, 0, "New project", action_height);
        defer title.deinit();
        ds.spacer(@src());
        if (ds.button(@src(), "Create").variant(.filled).size(.md).icon("plus", ds.icons.plus).iconFirst().gravityY(0.5).tag(tags.create).draw()) {
            sheet.createProject();
        }
    }

    var name: FieldResult = undefined;
    var location: FieldResult = .{ .enter_pressed = false, .focused = false, .id = .zero };
    {
        // The fields and what is said about them are one section: a page's
        // sections are not the rows of one form (`ui_lint` column).
        var form = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer form.deinit();
        // Name and Location side by side when there is room: two rows of
        // the window's height back for the gallery.
        const side_by_side = column_width >= side_by_side_fields_width;
        {
            var fields = dvui.box(@src(), .{ .dir = if (side_by_side) .horizontal else .vertical, .gap = theme.space_md, .equal_space = side_by_side }, .{ .expand = .horizontal });
            defer fields.deinit();
            {
                var column = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .expand = .horizontal });
                defer column.deinit();
                fieldLabel(0, "Name");
                name = textField(@src(), 1, &sheet.name_buffer, "My Game");
                if (sheet.focus_name) {
                    // The field the refusal is about takes the keyboard; dvui
                    // scrolls a focused widget into view on the next frame.
                    sheet.focus_name = false;
                    dvui.focusWidget(name.id, null, null);
                }
            }
            {
                var column = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .expand = .horizontal });
                defer column.deinit();
                if (sheet.fixed_folder) |folder| {
                    fieldLabel(1, "Folder");
                    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
                    defer row.deinit();
                    var short_buffer: [path_capacity]u8 = undefined;
                    // The path takes what the button (as wide as it measured last
                    // frame) leaves, so a long one is cut instead of pushing the
                    // button out of the column.
                    const cell_src = @src();
                    const cell_width = if (dvui.minSizeGet(dvui.parentGet().extendId(cell_src, 0))) |size| size.w else 0;
                    const path_width = layout.snapDown(@max(0, row.data().contentRect().w - cell_width - theme.space_sm));
                    // A path: it may be cut at the end of a narrow column.
                    theme_dvui.oneLine(@src(), recent.shortPath(&short_buffer, folder, sheet.home_dir), .{}, .{
                        .font = ds.font(theme.font_size_md),
                        .color_text = .{ .color = theme.text_secondary },
                        .min_size_content = .{ .w = path_width, .h = 0 },
                        .max_size_content = .{ .w = path_width, .h = dvui.max_float_safe },
                        .padding = dvui.Rect.all(0),
                        .margin = .{ .y = layout.snapDown(@max(0, (action_height - ds.font(theme.font_size_md).textHeight()) / 2)) },
                    });
                    var cell = dvui.box(cell_src, .{ .dir = .horizontal }, .{});
                    defer cell.deinit();
                    if (ds.button(@src(), "Change").variant(.outlined).size(.md).draw()) sheet.changeFolder();
                } else {
                    fieldLabel(1, "Location");
                    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
                    defer row.deinit();
                    // The field takes what Browse… (as wide as it measured
                    // last frame) leaves: a field's least width is a dozen
                    // letters, which in a narrow window cut the button.
                    const browse_src = @src();
                    const browse_width = if (dvui.minSizeGet(dvui.parentGet().extendId(browse_src, 0))) |size| size.w else 0;
                    const field_width = layout.snapDown(@max(0, row.data().contentRect().w - browse_width - theme.space_sm));
                    {
                        var cell = dvui.box(@src(), .{ .dir = .vertical }, .{
                            .expand = .horizontal,
                            .max_size_content = .{ .w = field_width, .h = dvui.max_float_safe },
                        });
                        defer cell.deinit();
                        location = textField(@src(), 2, &sheet.location_buffer, "~");
                    }
                    var cell = dvui.box(browse_src, .{ .dir = .horizontal }, .{ .gravity_y = 0.5 });
                    defer cell.deinit();
                    if (ds.button(@src(), "Browse…").variant(.outlined).size(.md).disabled(sheet.asking != null).tag(tags.browse_location).draw()) {
                        sheet.pick(.location);
                    }
                }
            }
        }
        {
            // Where Create puts it, under the fields that say it. Always one
            // line, so typing a name moves nothing under it; a path longer
            // than the line (a deep home, a projects folder on a shared
            // drive) loses its middle (`elideMiddle`), so the line keeps where
            // the path starts and ends in the folder Create makes. It may
            // still be cut at the end in a window too narrow for even that.
            var hint_buffer: [path_capacity + 64]u8 = undefined;
            var short_buffer: [path_capacity]u8 = undefined;
            var shown_buffer: [hint_buffer.len + ellipsis.len]u8 = undefined;
            const planned = sheet.plannedPath(sheet.allocator);
            defer if (planned) |path| sheet.allocator.free(path);
            const location_text = sheet.locationText();
            var keep: usize = 0;
            const hint = if (planned) |path| hint: {
                const short = recent.shortPath(&short_buffer, path, sheet.home_dir);
                keep = "Creates ".len + rootLength(short);
                break :hint std.fmt.bufPrint(&hint_buffer, "Creates {s}", .{short}) catch path;
            } else if (location_text.len > 0) hint: {
                keep = "Creates a new folder in ".len + rootLength(location_text);
                break :hint std.fmt.bufPrint(&hint_buffer, "Creates a new folder in {s}", .{location_text}) catch "Creates a new folder there";
            } else "Pick a location for the new folder";
            const hint_width = layout.snapDown(@max(0, form.data().contentRect().w));
            const font = ds.font(theme.font_size_md);
            const shown = elideMiddle(&shown_buffer, hint, keep, hint_width, TextWidth{ .font = font });
            theme_dvui.oneLine(@src(), shown, .{}, .{
                .font = font,
                .color_text = .{ .color = theme.text_muted },
                .min_size_content = .{ .w = hint_width, .h = 0 },
                .max_size_content = .{ .w = hint_width, .h = dvui.max_float_safe },
                .padding = dvui.Rect.all(0),
            });
        }
        sheet.drawStatusAt(.name);
        sheet.drawStatusAt(.location);
        sheet.drawStatusAt(.create);
    }

    {
        // **The gallery takes the height that is left and scrolls inside
        // it**, so the fields above never scroll away. A row of
        // cards is as many as keep each above `min_card_content_width`
        // (`templatesPerRow`): four in the 420 logical px a 1280 px window
        // at 175 % gave the old form broke every description inside words.
        const holder_src = @src();
        const height = galleryHeight(sheet, dvui.parentGet().extendId(holder_src, 0));
        var holder = dvui.box(holder_src, .{ .dir = .vertical }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
            .tag = tags.gallery,
        });
        defer holder.deinit();
        var scroll = ds.scrollArea(@src()).expand(.both).draw();
        defer scroll.deinit();
        var gallery = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer gallery.deinit();
        const per_row = templatesPerRow(gallery.data().contentRect().w, templates.all.len);
        var first: usize = 0;
        while (first < templates.all.len) {
            const last = @min(first + per_row, templates.all.len);
            var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .id_extra = first,
                .expand = .horizontal,
            });
            // Every row's cards are the width of a FULL row's share, so a
            // short last row leaves its slack at the end instead of drawing
            // two fat cards under four thin ones.
            const card_width = templateCardWidth(row.data().contentRect().w, per_row);
            for (templates.all[first..last], first..) |template, index| {
                if (drawTemplateCard(sheet, template, index, card_width)) sheet.selectTemplate(index);
            }
            row.deinit();
            first = last;
        }
    }

    if (name.enter_pressed or location.enter_pressed) sheet.createProject();
}

/// One selectable template card. Returns true when clicked.
fn drawTemplateCard(sheet: *Welcome, template: templates.Template, index: usize, width: f32) bool {
    const theme = ds.tokens.current;
    const selected = index == sheet.template;
    const key = cardKey(index);
    const hovered_before = welcome.hoveredLast(key);
    const fill_target = if (selected) theme.accentSoft() else if (hovered_before) theme.surface_3 else theme.surface_2;
    var frame = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = index,
        .tag = template_tags[index],
        .expand = .vertical,
        .min_size_content = .{ .w = width, .h = 0 },
        .max_size_content = .{ .w = width, .h = dvui.max_float_safe },
        .background = true,
        // A selected template is a tonal surface with a SOLID accent ring:
        // the accent at an alpha over a near-black card is the navy the
        // design system ruled out (dvui-ds `d800c43`). Both ease.
        .color_fill = .{ .color = sheet.easeColor(key, "fill", fill_target) },
        .color_border = .{ .color = sheet.easeColor(key, "border", if (selected) theme.accent else theme.border) },
        // ⚠ `ds.border`, not `Rect.all`: a 1 logical px border is 1.75
        // physical, so a card 26 logical px wider than its content is a
        // HALF physical pixel wider than a whole number — and the next
        // card in the row starts on it.
        .border = ds.border(theme.border_width),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.paddingXY(theme.space_md, theme.space_md),
    });
    // A tab stop, so the keyboard reaches every card: Enter or Space picks
    // it (`dvui.clicked` answers the activate key) and the editor's ring
    // shows where the keyboard is (the first-hour walk, 2026-12-05).
    dvui.tabIndexSet(frame.data().id, null, frame.data().borderRectScale().r);
    var hovered = false;
    const clicked = dvui.clicked(frame.data(), .{ .hovered = &hovered });
    welcome.setHovered(key, hovered);
    var title_buffer: [64]u8 = undefined;
    // ⚠ **Wrapped, like the description under it.** A card is one of N equal
    // shares of the row, so its width shrinks every time a template is
    // added — and a one-line title in a fixed-width card is a title that
    // gets cut off (`ui_lint.elided`, 2026-09-06).
    wrapped(
        @src(),
        index,
        prettyTemplateName(&title_buffer, template.name),
        ds.fontMedium(theme.font_size_md),
        if (selected) theme.text_primary else theme.text_secondary,
    );
    // On the SELECTED card's tonal fill the neutral ladder fails (the
    // description 4.10:1, the controls line 2.19:1 — `contrast_tests.zig`'s
    // highlight rule): the fill's own ink instead.
    wrapped(@src(), index, template.description, ds.font(theme.font_size_sm), if (selected) theme.accentOnSoft() else theme.text_secondary);
    // The keys, on their own quieter line, so the gallery answers "what do
    // I press?" without opening anything. A template that binds nothing
    // (`empty`) leaves `controls` empty and gets no line at all.
    if (template.controls.len > 0) {
        var controls_buffer: [192]u8 = undefined;
        const line = std.fmt.bufPrint(&controls_buffer, "Controls: {s}", .{template.controls}) catch template.controls;
        wrapped(@src(), index, line, ds.font(theme.font_size_sm), if (selected) theme.accentOnSoft() else theme.text_muted);
    }
    frame.deinit();
    return clicked;
}

/// **The Examples page**: one card per finished example game, each with
/// **Open a copy** (`openExample`), in a gallery that scrolls inside the
/// height that is left.
pub fn drawExamples(sheet: *Welcome) void {
    const theme = ds.tokens.current;
    var card = ds.card(@src()).variant(.filled).gap(theme.space_sm).padding(theme.space_md).expand(.both).draw();
    defer card.deinit();
    pageTitle(sheet, 1, "Examples", layout.control_height).deinit();
    var location_buffer: [path_capacity + 160]u8 = undefined;
    const explanation = std.fmt.bufPrint(&location_buffer, "Finished small games to open, play and take apart. Open a copy puts a fresh one in {s}; the example itself never changes.", .{if (sheet.locationText().len > 0) sheet.locationText() else "the Location of the New project page"}) catch "Finished small games to open, play and take apart.";
    wrapped(@src(), 0, explanation, ds.font(theme.font_size_md), theme.text_muted);
    sheet.drawStatusAt(.examples);
    const holder_src = @src();
    const height = galleryHeight(sheet, dvui.parentGet().extendId(holder_src, 0));
    var holder = dvui.box(holder_src, .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
        .tag = tags.gallery,
    });
    defer holder.deinit();
    var scroll = ds.scrollArea(@src()).expand(.both).draw();
    defer scroll.deinit();
    var gallery = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{ .expand = .horizontal });
    defer gallery.deinit();
    const count = templates.examples.len;
    const per_row = templatesPerRow(gallery.data().contentRect().w, count);
    var first: usize = 0;
    while (first < count) {
        const last = @min(first + per_row, count);
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
            .id_extra = first,
            .expand = .horizontal,
        });
        const card_width = templateCardWidth(row.data().contentRect().w, per_row);
        for (templates.examples[first..last], first..) |example, index| {
            if (drawExampleCard(example, index, card_width)) sheet.openExample(index);
        }
        row.deinit();
        first = last;
    }
}

/// One example: its name, what it is, what it grew from, and **Open a
/// copy**. Returns true when that button was pressed.
fn drawExampleCard(example: templates.Template, index: usize, width: f32) bool {
    const theme = ds.tokens.current;
    var frame = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = index,
        .expand = .vertical,
        .min_size_content = .{ .w = width, .h = 0 },
        .max_size_content = .{ .w = width, .h = dvui.max_float_safe },
        .background = true,
        .color_fill = .{ .color = theme.surface_2 },
        .color_border = .{ .color = theme.border },
        .border = ds.border(theme.border_width),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.paddingXY(theme.space_md, theme.space_md),
    });
    defer frame.deinit();
    var title_buffer: [64]u8 = undefined;
    wrapped(@src(), index, prettyTemplateName(&title_buffer, example.name), ds.fontMedium(theme.font_size_md), theme.text_primary);
    wrapped(@src(), index, example.description, ds.font(theme.font_size_sm), theme.text_secondary);
    var base_buffer: [64]u8 = undefined;
    var grown_buffer: [96]u8 = undefined;
    const grown = std.fmt.bufPrint(&grown_buffer, "Grown from {s}", .{prettyTemplateName(&base_buffer, example.based_on)}) catch example.based_on;
    wrapped(@src(), index, grown, ds.font(theme.font_size_sm), theme.text_muted);
    return ds.button(@src(), "Open a copy")
        .variant(.outlined)
        .size(.sm)
        .icon("copy", ds.icons.copy)
        .iconFirst()
        .idExtra(index)
        .tag(example_tags[index])
        .draw();
}

/// **Narrowest a template card's CONTENT may be**, in logical pixels.
///
/// A card holds a pretty name, a one-line description and a "Controls:" line,
/// all wrapped. Under this the wrap starts landing inside words rather than
/// between them, which the live drive found at 175 % on a 1280 px window and no
/// layout rule can report (the text is not cut off — it is broken).
/// `templatesPerRow` chooses the number of columns that keeps every card above
/// it, down to one. 150 at an 11 px body, 180 at 13 px: the same words per line.
pub const min_card_content_width: f32 = 180;

/// How many template cards fit one row of `row_width` while every card clears
/// `min_card_content_width` — the whole gallery when it fits, one when nothing
/// does. `drawNewProject` then draws `ceil(count / per_row)` rows.
pub fn templatesPerRow(row_width: f32, count: usize) usize {
    if (count <= 1) return 1;
    var per_row = count;
    while (per_row > 1) : (per_row -= 1) {
        if (templateCardWidth(row_width, per_row) >= min_card_content_width) break;
    }
    return per_row;
}

/// The content width `drawNewProject` hands each of `count` template cards,
/// given `row_width` (the horizontal box's `contentRect().w`), so every card
/// fits the row with no overflow.
///
/// `drawTemplateCard`'s box passes this value as `min/max_size_content.w`,
/// which dvui measures as CONTENT size and then adds the card's own padding
/// and border on top — so a per-card share of `row_width` has to leave room for
/// that overhead, or the last card in the row quietly overflows off the edge.
/// `welcome_tests.zig` checks the invariant this function exists to hold:
/// `count` cards at this width, plus their chrome and the gaps between them,
/// sum to at most `row_width`.
pub fn templateCardWidth(row_width: f32, count: usize) f32 {
    const theme = ds.tokens.current;
    const n: f32 = @floatFromInt(count);
    const chrome = 2 * (theme.space_md + theme.border_width);
    const share = @max(0, (row_width - theme.space_sm * (n - 1)) / n - chrome);
    // ⚠ **Snapped DOWN.** An equal share of a row is a fraction three times out
    // of four, and each card's left edge is the sum of the ones before it.
    // Rounding each card down leaves the slack at the END of the row, where no
    // edge follows it.
    //
    // Outside a frame there is no window scale to snap against and the raw share
    // is the answer — this is a `pub fn` with a unit test on it.
    if (dvui.current_window == null) return share;
    return layout.snapDown(share);
}

/// The id a template card's hover and eased colours are kept under.
fn cardKey(index: usize) dvui.Id {
    return @fromBackingInt(@intCast(std.hash.Wyhash.hash(0x63617264, std.mem.asBytes(&index))));
}

/// What stands for the cut middle of a line (`elideMiddle`).
pub const ellipsis = "…";

/// **`text` on one line no wider than `width`**: itself when it fits, else
/// with its middle cut to "…". The first `keep` bytes stay (where a path is
/// rooted) and as much of the end as fits (the folder it names); when not even
/// they fit, the end alone after "…"; when nothing does, "…" and the last
/// part of the path. `measure.of(text)` is a text's width (`TextWidth` in a
/// frame). Written into `buffer` (`text.len + ellipsis.len` bytes; a smaller
/// one gives `text` back).
pub fn elideMiddle(buffer: []u8, text: []const u8, keep: usize, width: f32, measure: anytype) []const u8 {
    if (measure.of(text) <= width) return text;
    if (buffer.len < text.len + ellipsis.len) return text;
    const head = text[0..@min(keep, text.len)];
    if (fitEnd(buffer, text, head, width, measure)) |fitted| return fitted;
    if (fitEnd(buffer, text, "", width, measure)) |fitted| return fitted;
    const last = if (std.mem.lastIndexOfAny(u8, text, "/\\")) |separator| text.len - separator - 1 else text.len;
    return joinEnd(buffer, "", text, last);
}

/// `head`, "…" and the most of `text`'s end that fits `width` after them;
/// null when not even one byte of the end does.
fn fitEnd(buffer: []u8, text: []const u8, head: []const u8, width: f32, measure: anytype) ?[]const u8 {
    // The most bytes of the end known to fit is `low` (0: none known); the
    // width only grows with the count, so halve the rest.
    var low: usize = 0;
    var high: usize = text.len - head.len;
    while (low < high) {
        const middle = low + (high - low + 1) / 2;
        if (measure.of(joinEnd(buffer, head, text, middle)) <= width) low = middle else high = middle - 1;
    }
    if (low == 0) return null;
    return joinEnd(buffer, head, text, low);
}

/// `head`, "…" and the last `count` bytes of `text`, started on a whole
/// character.
fn joinEnd(buffer: []u8, head: []const u8, text: []const u8, count: usize) []const u8 {
    var start = text.len - @min(count, text.len);
    while (start < text.len and (text[start] & 0xC0) == 0x80) start += 1;
    const end = text[start..];
    @memcpy(buffer[0..head.len], head);
    @memcpy(buffer[head.len..][0..ellipsis.len], ellipsis);
    @memcpy(buffer[head.len + ellipsis.len ..][0..end.len], end);
    return buffer[0 .. head.len + ellipsis.len + end.len];
}

/// How much of `path`'s start says where it is rooted ("~/", "D:\", "/"),
/// kept when the middle of a line is cut; 0 when it starts with a name.
pub fn rootLength(path: []const u8) usize {
    const separator = std.mem.indexOfAny(u8, path, "/\\") orelse return 0;
    return if (separator <= 2) separator + 1 else 0;
}

/// A text's width in `font`, logical pixels, as dvui's label measures it
/// before it cuts one (`elideMiddle`'s `measure`).
const TextWidth = struct {
    font: dvui.Font,

    fn of(self: TextWidth, text: []const u8) f32 {
        return self.font.textSize(text).w;
    }
};
